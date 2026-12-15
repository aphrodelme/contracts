// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console} from "forge-std/Test.sol";
import {AphrodelPqCosigner, ISlhDsaVerifier} from "../../src/pq/AphrodelPqCosigner.sol";
import {AphrodelSlhDsaVerifier as SlhDsaVerifier} from "../../src/pq/AphrodelSlhDsaVerifier.sol";
import {PqBase, MockCanary, ISafe141} from "./PqBase.sol";

/// @notice The co-signer with the real SLH-DSA-SHA2-128s verifier (the same source as the verifier deployed on 4663 and
///         46630) and signatures made by the noble post-quantum library 0.7.1 (services/scripts/pq-vectors.mts), in a
///         real Safe 1.4.1.
contract PqCosignerSlhTest is PqBase {
    address internal constant PAYEE = address(0xBEEF);
    string internal json;

    function setUp() public {
        vm.warp(1_800_000_000);
        json = vm.readFile("test/pq/vendor/pq-cosigner-vectors.json");
        _etchSafes();
        owner = vm.addr(ownerKey);
        canary = new MockCanary();
        cosigner = new AphrodelPqCosigner(ISlhDsaVerifier(address(new SlhDsaVerifier())), canary);
        address[] memory owners = new address[](1);
        owners[0] = owner;
        safe = _newSafe(owners, 1);
        _guard(vm.parseJsonBytes32(json, ".publicKey"));
    }

    function _vector(string memory name) internal view returns (bytes memory message, bytes memory signature) {
        message = vm.parseJsonBytes(json, string.concat(".", name, ".message"));
        signature = vm.parseJsonBytes(json, string.concat(".", name, ".signature"));
    }

    /// Prints what the vector script signs, so a changed layout is seen at once.
    function test_messagesMatchTheVectors() public view {
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory approve = cosigner.message(1, address(safe), h);
        bytes memory cancel = cosigner.message(3, address(safe), bytes32(uint256(1)));
        console.logBytes(approve);
        console.logBytes(cancel);
        (bytes memory m1,) = _vector("approve");
        (bytes memory m2,) = _vector("cancelExit");
        assertEq(approve, m1, "approve message");
        assertEq(cancel, m2, "cancel message");
    }

    function test_realSignature_movesTheSafe() public {
        (, bytes memory sig) = _vector("approve");
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory sigs = _sigs(h, sig);
        uint256 g = gasleft();
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        console.log("execTransaction with an SLH-DSA co-signature, gas", g - gasleft());
        assertEq(PAYEE.balance, 1 ether);
    }

    function test_realSignature_tamperedIsRefused() public {
        (, bytes memory sig) = _vector("approve");
        bytes32 h = _hash(PAYEE, 1 ether, "");
        for (uint256 i = 0; i < 4; i++) {
            bytes memory bad = bytes.concat(sig);
            uint256 at = [uint256(0), 16, 4000, 7855][i];
            bad[at] = bad[at] ^ 0x01;
            bytes memory sigs = _sigs(h, bad);
            vm.expectRevert(bytes("GS024"));
            safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        }
        bytes memory other = _sigs(_hash(PAYEE, 2 ether, ""), sig);
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(PAYEE, 2 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), other);
    }

    function test_realSignature_cancelsExit() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        (, bytes memory sig) = _vector("cancelExit");
        cosigner.cancelExit(address(safe), sig);
        assertEq(cosigner.exitAt(address(safe)), 0);
    }
}
