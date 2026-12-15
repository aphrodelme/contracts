// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title KeylessAddress
/// @notice An Ethereum address whose private key nobody has ever known, made the way contracts are
///         deployed with Nick's method: pick a signature instead of a key and recover the signer.
/// @dev h = sha256("aphrodel/quantum-canary/v1/h\n" || label), s = sha256(".../s\n" || label) mod n,
///      and r = sha256(".../r\n" || label || "\n" || i) for the first i at which r is below the group
///      order and the x-coordinate of a curve point (ecrecover answers zero otherwise). The address is
///      ecrecover(h, 27, r, s), whose public key is Q = r^-1 (s R - h G) for the point R with x = r.
///      Its private key r^-1 (s k - h) needs k, the discrete log of R, and R came out of a hash: nobody
///      chose k, so nobody knows it. Anyone can recompute every value from the label.
library KeylessAddress {
    /// @notice Order of the secp256k1 group.
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    /// @notice v of the derivation signature (the even-y point R).
    uint8 internal constant V = 27;
    /// @notice Tries of r before giving up; half of all x-coordinates are on the curve.
    uint256 internal constant MAX_TRIES = 64;

    error NoPoint();

    function derive(string memory label)
        internal
        pure
        returns (address addr, bytes32 h, bytes32 r, bytes32 s, uint256 tries)
    {
        h = sha256(abi.encodePacked("aphrodel/quantum-canary/v1/h\n", label));
        s = bytes32(uint256(sha256(abi.encodePacked("aphrodel/quantum-canary/v1/s\n", label))) % N);
        if (s == 0) revert NoPoint();
        for (uint256 i = 0; i < MAX_TRIES; i++) {
            r = sha256(abi.encodePacked("aphrodel/quantum-canary/v1/r\n", label, "\n", i));
            if (r == 0 || uint256(r) >= N) continue;
            addr = ecrecover(h, V, r, s);
            if (addr != address(0)) return (addr, h, r, s, i + 1);
        }
        revert NoPoint();
    }
}

/// @title CanaryWatch
/// @notice The on-chain state of a quantum canary: an address whose ECDSA key nobody holds and whose ETH
///         is a public bounty. It trips, for good, on evidence that the key was used: a signature by the
///         canary over keccak256 of any message (from any chain), code at the canary (a 7702 delegation
///         needs a signed authorization), or its balance below the highest balance recorded. None of
///         them can happen without the canary's private key.
/// @dev No owner, no pause, no way to clear a trip. A signature is only accepted over keccak256 of a
///      message the caller supplies: a signature over a bare digest is no evidence, since anyone can
///      produce (digest, v, r, s) that recovers to a known public key for a digest they do not choose.
///      The balance mark only rises (`record`, `fund`), so deposits never trip it.
abstract contract CanaryWatch {
    uint8 public constant REASON_SIGNATURE = 1;
    uint8 public constant REASON_BALANCE = 2;
    uint8 public constant REASON_CODE = 3;

    /// @notice The canary address.
    address public immutable canary;

    /// @notice Highest balance of the canary recorded while quiet, in wei.
    uint256 public highWater;
    /// @notice Timestamp of the trip; zero while quiet.
    uint64 public trippedAt;
    /// @notice REASON_SIGNATURE, REASON_BALANCE or REASON_CODE; zero while quiet.
    uint8 public tripReason;
    /// @notice keccak256 of the signed message for a signature trip, else zero.
    bytes32 public evidence;

    event Recorded(uint256 highWater);
    event Funded(address indexed from, uint256 amount, uint256 highWater);
    event Tripped(uint8 indexed reason, bytes32 evidence, uint256 balance, uint256 highWater, address indexed by);

    error ZeroCanary();
    error AlreadyTripped();
    error Quiet();
    error NotCanarySignature();
    error ZeroValue();
    error TransferFailed();
    error KeyUsed();

    constructor(address canary_) {
        if (canary_ == address(0)) revert ZeroCanary();
        canary = canary_;
    }

    /// @notice True once any evidence has tripped the canary.
    function tripped() public view returns (bool) {
        return trippedAt != 0;
    }

    /// @notice Everything a page needs in one call.
    function status()
        external
        view
        returns (bool isTripped, uint8 reason, uint64 at, uint256 balance, uint256 mark, uint256 codeSize)
    {
        return (trippedAt != 0, tripReason, trippedAt, canary.balance, highWater, canary.code.length);
    }

    /// @notice Raises the mark to the canary's balance (anyone, while quiet). A no-op after a trip.
    function record() public {
        if (trippedAt != 0) return;
        uint256 balance = canary.balance;
        if (balance > highWater) {
            highWater = balance;
            emit Recorded(balance);
        }
    }

    /// @notice Adds to the bounty: forwards the ETH to the canary and raises the mark. Refused after a
    ///         trip, since the canary's key is then in someone's hands.
    function fund() external payable {
        if (trippedAt != 0) revert AlreadyTripped();
        if (msg.value == 0) revert ZeroValue();
        // Code at the canary is itself evidence: never hand ETH (or control) to it.
        if (canary.code.length != 0) revert KeyUsed();
        (bool ok,) = canary.call{value: msg.value}("");
        if (!ok) revert TransferFailed();
        record();
        emit Funded(msg.sender, msg.value, highWater);
    }

    /// @notice Trips on chain evidence: code at the canary, or its balance below the mark.
    function trip() external {
        if (trippedAt != 0) revert AlreadyTripped();
        uint8 reason;
        if (canary.code.length != 0) reason = REASON_CODE;
        else if (canary.balance < highWater) reason = REASON_BALANCE;
        else revert Quiet();
        _trip(reason, bytes32(0));
    }

    /// @notice Trips on a signature by the canary over keccak256(`message`): a raw transaction's signing
    ///         payload, an authorization, a personal_sign or typed-data preimage, from any chain.
    function tripBySignature(bytes calldata message, uint8 v, bytes32 r, bytes32 s) external {
        if (trippedAt != 0) revert AlreadyTripped();
        bytes32 digest = keccak256(message);
        if (ecrecover(digest, v, r, s) != canary) revert NotCanarySignature();
        _trip(REASON_SIGNATURE, digest);
    }

    function _trip(uint8 reason, bytes32 digest) private {
        trippedAt = uint64(block.timestamp);
        tripReason = reason;
        evidence = digest;
        emit Tripped(reason, digest, canary.balance, highWater, msg.sender);
    }
}

/// @title AphrodelQuantumCanary
/// @notice Aphrodel's public early warning for Q-day: a keyless address (KeylessAddress) holding a
///         bounty. If it ever moves or signs, an ECDSA key that nobody held has been recovered from its
///         public key, which is what a quantum computer running Shor's algorithm would do (or a break of
///         secp256k1 itself). The derivation is recomputed here, so the address is provably keyless.
contract AphrodelQuantumCanary is CanaryWatch {
    /// @notice The public label the canary is derived from.
    string public label;
    /// @notice The derivation signature: canary = ecrecover(derivationDigest, 27, derivationR, derivationS).
    bytes32 public immutable derivationDigest;
    bytes32 public immutable derivationR;
    bytes32 public immutable derivationS;
    /// @notice Values of r tried before one landed on the curve.
    uint256 public immutable derivationTries;

    constructor(string memory label_) CanaryWatch(_address(label_)) {
        (, bytes32 h, bytes32 r, bytes32 s, uint256 tries) = KeylessAddress.derive(label_);
        label = label_;
        derivationDigest = h;
        derivationR = r;
        derivationS = s;
        derivationTries = tries;
    }

    function _address(string memory label_) private pure returns (address addr) {
        (addr,,,,) = KeylessAddress.derive(label_);
    }
}
