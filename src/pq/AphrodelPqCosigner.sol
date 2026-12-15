// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev The public, ownerless SLH-DSA-SHA2-128s (FIPS 205) verifier already on Robinhood Chain.
interface ISlhDsaVerifier {
    function verify(bytes32 publicKey, bytes calldata message, bytes calldata context, bytes calldata signature)
        external
        view
        returns (bool);
}

/// @dev A quantum canary: true once an address whose ECDSA key nobody holds has been spent or otherwise tripped.
interface IQuantumCanary {
    function tripped() external view returns (bool);
}

/// @dev The parts of a Safe (1.3.0, 1.4.1) the co-signer reads.
interface ISafeOwners {
    function isOwner(address owner) external view returns (bool);
    function domainSeparator() external view returns (bytes32);
}

/// @title AphrodelPqCosigner
/// @notice A post-quantum co-signer that sits in a Safe as one of its owners. While it is an owner and the Safe's
///         threshold counts it (an operator's 1-of-1 Safe becomes 2-of-2), no Safe transaction and no ERC-1271
///         signature of the Safe is valid without an SLH-DSA-SHA2-128s signature from the Safe's key: ECDSA alone,
///         however it was obtained, moves nothing. One deployment serves every Safe; each Safe sets its own key.
///         No owner, no admin, no fee. Release "pq-approvals", update 18 (PQ-COSIGNER.md here).
/// @dev Being an owner rather than a guard is what lets it protect Aphrodel accounts: their Safe has the Safe7579
///      adapter as a module and as its fallback handler, and both answer only through the Safe's own owners and
///      threshold, which now include this contract.
///
///      Signed message, context CONTEXT, 105 bytes: action (1) || chainId (32) || this (20) || safe (20) || subject (32).
///      ACTION_APPROVE: subject is the hash the Safe asks its owners about (a Safe transaction hash, or a Safe message
///      hash for ERC-1271). ACTION_ROTATE: subject is keccak256(abi.encode(newKey, rotations)). ACTION_CANCEL_EXIT:
///      subject is the exit's number.
///
///      Way out when the key is lost: any other owner announces an exit; after EXIT_NOTICE, and for EXIT_WINDOW, the
///      co-signer approves exactly one kind of transaction without the key, the Safe removing this co-signer as an owner
///      (to the Safe, no value, a plain call, no gas refund). The key cancels an exit at any time. Once the quantum
///      canary has tripped, exits are refused: ECDSA is then no evidence of anything.
contract AphrodelPqCosigner {
    bytes public constant CONTEXT = "aphrodel/pq-cosigner/v1";
    uint256 public constant SLH_SIGNATURE_BYTES = 7856;
    uint64 public constant EXIT_NOTICE = 7 days;
    uint64 public constant EXIT_WINDOW = 7 days;
    uint8 public constant ACTION_APPROVE = 1;
    uint8 public constant ACTION_ROTATE = 2;
    uint8 public constant ACTION_CANCEL_EXIT = 3;
    string public constant VERSION = "1";

    /// @dev ERC-1271 as Safe 1.3.0 and 1.4.1 call it on contract owners: isValidSignature(bytes,bytes).
    bytes4 internal constant LEGACY_MAGIC = 0x20c13b0b;
    /// @dev ERC-1271: isValidSignature(bytes32,bytes).
    bytes4 internal constant MAGIC = 0x1626ba7e;
    bytes4 internal constant INVALID = 0xffffffff;
    /// @dev keccak256("SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)")
    bytes32 internal constant SAFE_TX_TYPEHASH = 0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8;
    /// @dev removeOwner(address,address,uint256)
    bytes4 internal constant REMOVE_OWNER = 0xf8dc5dd9;

    ISlhDsaVerifier public immutable verifier;
    IQuantumCanary public immutable canary;

    /// @notice Each Safe's SLH-DSA public key (PK.seed high 16 bytes || PK.root low 16 bytes); zero when not set.
    mapping(address safe => bytes32) public keyOf;
    /// @notice How many times the Safe's key was rotated with the old key's signature.
    mapping(address safe => uint64) public rotations;
    /// @notice When the pending exit may complete; zero when none is pending.
    mapping(address safe => uint64) public exitAt;
    /// @notice How many exits the Safe has had announced; the pending one is number `exitCount`.
    mapping(address safe => uint64) public exitCount;

    event KeySet(address indexed safe, bytes32 key);
    event KeyRotated(address indexed safe, bytes32 oldKey, bytes32 newKey, uint64 rotation);
    event ExitAnnounced(address indexed safe, address indexed by, uint64 number, uint64 readyAt);
    event ExitCancelled(address indexed safe, uint64 number);

    error ZeroAddress();
    error ZeroKey();
    error KeyGuarding();
    error NoKey();
    error BadSignature();
    error NotOwner();
    error NotGuarding();
    error ExitPending();
    error NoExit();
    error CanaryTripped();

    constructor(ISlhDsaVerifier verifier_, IQuantumCanary canary_) {
        if (address(verifier_) == address(0) || address(canary_) == address(0)) revert ZeroAddress();
        verifier = verifier_;
        canary = canary_;
    }

    // ------------------------------------------------------------------ keys

    /// @notice Sets the calling Safe's key. Refused while this co-signer is an owner of the Safe and a key is set:
    ///         then only the key itself rotates it (`rotateKey`). Clears any pending exit.
    function setKey(bytes32 key) external {
        if (key == bytes32(0)) revert ZeroKey();
        if (keyOf[msg.sender] != bytes32(0) && _isOwner(msg.sender, address(this))) revert KeyGuarding();
        keyOf[msg.sender] = key;
        if (exitAt[msg.sender] != 0) {
            exitAt[msg.sender] = 0;
            emit ExitCancelled(msg.sender, exitCount[msg.sender]);
        }
        emit KeySet(msg.sender, key);
    }

    /// @notice Replaces `safe`'s key with `newKey`, on the current key's signature (anyone may send it).
    function rotateKey(address safe, bytes32 newKey, bytes calldata signature) external {
        bytes32 key = keyOf[safe];
        if (key == bytes32(0)) revert NoKey();
        if (newKey == bytes32(0)) revert ZeroKey();
        uint64 n = rotations[safe];
        if (!_verify(key, ACTION_ROTATE, safe, keccak256(abi.encode(newKey, n)), signature)) revert BadSignature();
        rotations[safe] = n + 1;
        keyOf[safe] = newKey;
        emit KeyRotated(safe, key, newKey, n + 1);
    }

    // ------------------------------------------------------------------ exit

    /// @notice Starts the way out for a lost key: callable by any other owner of `safe` while this co-signer guards it
    ///         and the canary has not tripped. The key holder sees it (Aphrodel alerts on it) and can cancel it.
    function announceExit(address safe) external {
        if (canary.tripped()) revert CanaryTripped();
        if (keyOf[safe] == bytes32(0) || !_isOwner(safe, address(this))) revert NotGuarding();
        if (msg.sender == address(this) || !_isOwner(safe, msg.sender)) revert NotOwner();
        if (exitAt[safe] != 0 && block.timestamp < uint256(exitAt[safe]) + EXIT_WINDOW) revert ExitPending();
        uint64 number = exitCount[safe] + 1;
        uint64 readyAt = uint64(block.timestamp) + EXIT_NOTICE;
        exitCount[safe] = number;
        exitAt[safe] = readyAt;
        emit ExitAnnounced(safe, msg.sender, number, readyAt);
    }

    /// @notice Cancels `safe`'s pending exit on the key's signature over its number (anyone may send it).
    function cancelExit(address safe, bytes calldata signature) external {
        if (exitAt[safe] == 0) revert NoExit();
        uint64 number = exitCount[safe];
        if (!_verify(keyOf[safe], ACTION_CANCEL_EXIT, safe, bytes32(uint256(number)), signature)) revert BadSignature();
        exitAt[safe] = 0;
        emit ExitCancelled(safe, number);
    }

    // ------------------------------------------------------------------ ERC-1271

    /// @notice What Safe 1.3.0 and 1.4.1 ask a contract owner: `data` is the encoded transaction or message whose
    ///         keccak256 the owners sign.
    function isValidSignature(bytes calldata data, bytes calldata signature) external view returns (bytes4) {
        if (data.length == 0) return INVALID;
        return _approves(msg.sender, keccak256(data), signature) ? LEGACY_MAGIC : INVALID;
    }

    /// @notice ERC-1271 over a hash (Safe 1.5 and later).
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        return _approves(msg.sender, hash, signature) ? MAGIC : INVALID;
    }

    /// @notice True when the exit path would approve `hash` for `safe` now (for wallets and pages).
    function exitOpen(address safe) public view returns (bool) {
        uint64 at = exitAt[safe];
        return at != 0 && block.timestamp >= at && block.timestamp < uint256(at) + EXIT_WINDOW && !canary.tripped();
    }

    /// @notice The bytes the key signs, under CONTEXT.
    function message(uint8 action, address safe, bytes32 subject) public view returns (bytes memory) {
        return abi.encodePacked(action, block.chainid, address(this), safe, subject);
    }

    // ------------------------------------------------------------------ internal

    function _approves(address safe, bytes32 hash, bytes calldata signature) internal view returns (bool) {
        if (signature.length == SLH_SIGNATURE_BYTES) {
            bytes32 key = keyOf[safe];
            return key != bytes32(0) && _verify(key, ACTION_APPROVE, safe, hash, signature);
        }
        return _approvesExit(safe, hash, signature);
    }

    /// @dev `signature` carries the Safe transaction: abi.encode(to, value, data, operation, safeTxGas, baseGas,
    ///      gasPrice, gasToken, refundReceiver, nonce). Approved only when it is the Safe removing this co-signer, in a
    ///      plain call that pays nothing, and it hashes to `hash` under the Safe's own domain.
    function _approvesExit(address safe, bytes32 hash, bytes calldata signature) internal view returns (bool) {
        if (!exitOpen(safe) || signature.length < 320) return false;
        (
            address to,
            uint256 value,
            bytes memory data,
            uint8 operation,
            uint256 safeTxGas,
            uint256 baseGas,
            uint256 gasPrice,
            address gasToken,
            address refundReceiver,
            uint256 nonce
        ) = abi.decode(signature, (address, uint256, bytes, uint8, uint256, uint256, uint256, address, address, uint256));
        if (to != safe || value != 0 || operation != 0) return false;
        if (safeTxGas != 0 || baseGas != 0 || gasPrice != 0 || gasToken != address(0) || refundReceiver != address(0)) {
            return false;
        }
        if (data.length != 100 || bytes4(data) != REMOVE_OWNER) return false;
        address removed;
        assembly ("memory-safe") {
            removed := mload(add(data, 68))
        }
        if (removed != address(this)) return false;
        bytes32 txHash = keccak256(
            abi.encode(
                SAFE_TX_TYPEHASH, to, value, keccak256(data), operation, safeTxGas, baseGas, gasPrice, gasToken, refundReceiver, nonce
            )
        );
        return hash == keccak256(abi.encodePacked(bytes1(0x19), bytes1(0x01), ISafeOwners(safe).domainSeparator(), txHash));
    }

    function _verify(bytes32 key, uint8 action, address safe, bytes32 subject, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        if (signature.length != SLH_SIGNATURE_BYTES) return false;
        return verifier.verify(key, message(action, safe, subject), CONTEXT, signature);
    }

    /// @dev isOwner on something that may not be a Safe: false unless it answers true.
    function _isOwner(address safe, address who) internal view returns (bool) {
        if (safe.code.length == 0) return false;
        (bool ok, bytes memory ret) = safe.staticcall(abi.encodeCall(ISafeOwners.isOwner, (who)));
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }
}
