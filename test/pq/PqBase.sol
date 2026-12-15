// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AphrodelPqCosigner, ISlhDsaVerifier, IQuantumCanary} from "../../src/pq/AphrodelPqCosigner.sol";

interface ISafe141 {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures
    ) external payable returns (bool);
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view returns (bytes32);
    function nonce() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
    function isOwner(address) external view returns (bool);
    function domainSeparator() external view returns (bytes32);
    function addOwnerWithThreshold(address owner, uint256 threshold) external;
    function removeOwner(address prevOwner, address owner, uint256 threshold) external;
    function getMessageHash(bytes memory message) external view returns (bytes32);
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

interface IProxyFactory141 {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address);
}

/// @notice Stand-in for the SLH-DSA verifier in policy and fuzz tests (a real signature takes seconds in noble): a
///         "signature" is 7,856 bytes whose first word is a digest of the exact key, message and context, so these tests
///         still prove the co-signer binds every byte it asks to be signed. PqCosignerSlh.t.sol runs the real verifier.
contract MockSlhVerifier is ISlhDsaVerifier {
    function verify(bytes32 publicKey, bytes calldata message, bytes calldata context, bytes calldata signature)
        external
        pure
        returns (bool)
    {
        return signature.length == 7856 && bytes32(signature[:32]) == MockSlh.digest(publicKey, message, context);
    }
}

library MockSlh {
    function digest(bytes32 publicKey, bytes memory message, bytes memory context) internal pure returns (bytes32) {
        return keccak256(abi.encode("mock slh-dsa", publicKey, message, context));
    }

    function sign(bytes32 publicKey, bytes memory message, bytes memory context) internal pure returns (bytes memory) {
        return bytes.concat(digest(publicKey, message, context), new bytes(7856 - 32));
    }
}

contract MockCanary is IQuantumCanary {
    bool public tripped;

    function trip() external {
        tripped = true;
    }
}

/// @notice Safe 1.4.1 as deployed on Robinhood Chain 4663 (runtime bytecode read from the chain, vendored from the
///         post-quantum keys project's tests), etched at its canonical addresses, so these tests run the production Safe.
abstract contract PqBase is Test {
    address internal constant SAFE_141 = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant FACTORY_141 = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant FALLBACK_141 = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;
    bytes32 internal constant KEY = keccak256("aphrodel pq key 1");
    bytes32 internal constant KEY2 = keccak256("aphrodel pq key 2");
    bytes4 internal constant MAGIC = 0x1626ba7e;

    uint256 internal ownerKey = 0xA11CE;
    address internal owner;
    MockSlhVerifier internal verifier;
    MockCanary internal canary;
    AphrodelPqCosigner internal cosigner;
    ISafe141 internal safe;
    uint256 internal salt;

    function _etchSafes() internal {
        string memory json = vm.readFile("test/pq/vendor/safe-runtime.json");
        string[3] memory names = ["safe141", "proxyFactory141", "fallback141"];
        for (uint256 i = 0; i < names.length; i++) {
            address a = vm.parseJsonAddress(json, string.concat(".", names[i], ".address"));
            vm.etch(a, vm.parseJsonBytes(json, string.concat(".", names[i], ".code")));
        }
    }

    function _newSafe(address[] memory owners, uint256 threshold) internal returns (ISafe141 s) {
        bytes memory init = abi.encodeCall(
            ISafe141.setup, (owners, threshold, address(0), "", FALLBACK_141, address(0), 0, payable(address(0)))
        );
        s = ISafe141(IProxyFactory141(FACTORY_141).createProxyWithNonce(SAFE_141, init, salt++));
        vm.deal(address(s), 10 ether);
    }

    function _deploy() internal {
        _etchSafes();
        owner = vm.addr(ownerKey);
        verifier = new MockSlhVerifier();
        canary = new MockCanary();
        cosigner = new AphrodelPqCosigner(verifier, canary);
        address[] memory owners = new address[](1);
        owners[0] = owner;
        safe = _newSafe(owners, 1);
    }

    /// @dev An operator's 1-of-1 Safe becomes 2-of-2 with the co-signer: setKey, then addOwnerWithThreshold, each
    ///      signed by the ECDSA owner alone.
    function _guard(bytes32 key) internal {
        _execOwnerOnly(address(cosigner), 0, abi.encodeCall(AphrodelPqCosigner.setKey, (key)));
        _execOwnerOnly(address(safe), 0, abi.encodeCall(ISafe141.addOwnerWithThreshold, (address(cosigner), 2)));
    }

    function _hash(address to, uint256 value, bytes memory data) internal view returns (bytes32) {
        return safe.getTransactionHash(to, value, data, 0, 0, 0, 0, address(0), address(0), safe.nonce());
    }

    function _ecdsa(bytes32 hash) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, hash);
        return abi.encodePacked(r, s, v);
    }

    /// @dev The owner's ECDSA signature and the co-signer's contract signature (`inner`), sorted by owner address.
    function _sigs(bytes32 hash, bytes memory inner) internal view returns (bytes memory) {
        bytes memory e = _ecdsa(hash);
        bytes memory c = abi.encodePacked(bytes32(uint256(uint160(address(cosigner)))), uint256(130), uint8(0));
        bytes memory dyn = abi.encodePacked(inner.length, inner);
        return owner < address(cosigner) ? bytes.concat(e, c, dyn) : bytes.concat(c, e, dyn);
    }

    function _slh(bytes32 key, uint8 action, bytes32 subject) internal view returns (bytes memory) {
        return MockSlh.sign(key, cosigner.message(action, address(safe), subject), cosigner.CONTEXT());
    }

    function _execOwnerOnly(address to, uint256 value, bytes memory data) internal returns (bool) {
        return safe.execTransaction(
            to, value, data, 0, 0, 0, 0, address(0), payable(address(0)), _ecdsa(_hash(to, value, data))
        );
    }

    function _execCosigned(bytes32 key, address to, uint256 value, bytes memory data) internal returns (bool) {
        bytes32 h = _hash(to, value, data);
        return safe.execTransaction(
            to, value, data, 0, 0, 0, 0, address(0), payable(address(0)), _sigs(h, _slh(key, 1, h))
        );
    }

    /// @dev The exit path's "signature": the transaction itself.
    function _exitInner(address to, uint256 value, bytes memory data) internal view returns (bytes memory) {
        return abi.encode(to, value, data, uint8(0), 0, 0, 0, address(0), address(0), safe.nonce());
    }

    function _execExit(address to, uint256 value, bytes memory data) internal returns (bool) {
        bytes32 h = _hash(to, value, data);
        return safe.execTransaction(
            to, value, data, 0, 0, 0, 0, address(0), payable(address(0)), _sigs(h, _exitInner(to, value, data))
        );
    }

    function _removeCosigner() internal view returns (bytes memory) {
        // owners list is a linked list: the co-signer was added last, so it sits first, after the sentinel
        return abi.encodeCall(ISafe141.removeOwner, (address(0x1), address(cosigner), 1));
    }
}
