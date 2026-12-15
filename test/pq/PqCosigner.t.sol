// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AphrodelPqCosigner, ISlhDsaVerifier, IQuantumCanary} from "../../src/pq/AphrodelPqCosigner.sol";
import {PqBase, ISafe141, MockSlh} from "./PqBase.sol";

/// @notice AphrodelPqCosigner as an owner of a real Safe 1.4.1 (PQ-COSIGNER.md invariants P1 to P7).
contract PqCosignerTest is PqBase {
    address internal constant PAYEE = address(0xBEEF);

    function setUp() public {
        vm.warp(1_800_000_000);
        _deploy();
        _guard(KEY);
    }

    function test_constructor_refusesZero() public {
        vm.expectRevert(AphrodelPqCosigner.ZeroAddress.selector);
        new AphrodelPqCosigner(ISlhDsaVerifier(address(0)), canary);
        vm.expectRevert(AphrodelPqCosigner.ZeroAddress.selector);
        new AphrodelPqCosigner(verifier, IQuantumCanary(address(0)));
    }

    function test_setup_makesTwoOfTwo() public view {
        assertEq(safe.getThreshold(), 2);
        assertTrue(safe.isOwner(address(cosigner)));
        assertEq(safe.getOwners().length, 2);
        assertEq(cosigner.keyOf(address(safe)), KEY);
    }

    /// P1: the ECDSA owner alone moves nothing.
    function test_ownerAlone_movesNothing() public {
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory sig = _ecdsa(h);
        vm.expectRevert(bytes("GS020"));
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sig);
    }

    function test_ownerAndKey_move() public {
        assertTrue(_execCosigned(KEY, PAYEE, 1 ether, ""));
        assertEq(PAYEE.balance, 1 ether);
    }

    function test_wrongKey_refused() public {
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory sigs = _sigs(h, _slh(KEY2, 1, h));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);
    }

    /// P2: a co-signature serves one hash only: another value, or the same transaction again, is refused.
    function test_cosignature_boundToHash() public {
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory inner = _slh(KEY, 1, h);
        bytes32 other = _hash(PAYEE, 2 ether, "");
        bytes memory forged = _sigs(other, inner);
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(PAYEE, 2 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), forged);

        bytes memory sigs = _sigs(h, inner);
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        vm.expectRevert(); // nonce moved: the old hash no longer matches, ECDSA recovers someone else
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);
    }

    /// P2: an approval names this co-signer and this Safe (another Safe under the same key cannot reuse it).
    function test_cosignature_boundToSafe() public {
        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory inner = _slh(KEY, 1, h);
        vm.prank(address(0x5AFE2));
        cosigner.setKey(KEY);
        vm.prank(address(0x5AFE2));
        assertEq(cosigner.isValidSignature(h, inner), bytes4(0xffffffff));
        vm.prank(address(safe));
        assertEq(cosigner.isValidSignature(h, inner), MAGIC);
    }

    /// P1 for ERC-1271: the Safe's fallback handler answers through the owners and the threshold, so the key is needed.
    function test_erc1271_needsTheKey() public {
        bytes32 dataHash = keccak256("an order to sign");
        bytes32 msgHash = safe.getMessageHash(abi.encode(dataHash));
        bytes memory full = _sigs(msgHash, _slh(KEY, 1, msgHash));
        assertEq(safe.isValidSignature(dataHash, full), MAGIC);
        bytes memory ownerOnly = _ecdsa(msgHash);
        vm.expectRevert(bytes("GS020"));
        safe.isValidSignature(dataHash, ownerOnly);
    }

    function test_legacyEmptyData_isInvalid() public {
        vm.prank(address(safe));
        assertEq(cosigner.isValidSignature(bytes(""), _slh(KEY, 1, keccak256(""))), bytes4(0xffffffff));
    }

    /// P3: while guarding, the Safe cannot replace its own key, even in a co-signed transaction.
    function test_setKey_refusedWhileGuarding() public {
        vm.prank(address(safe));
        vm.expectRevert(AphrodelPqCosigner.KeyGuarding.selector);
        cosigner.setKey(KEY2);

        bytes memory call = abi.encodeCall(AphrodelPqCosigner.setKey, (KEY2));
        bytes32 h = _hash(address(cosigner), 0, call);
        bytes memory sigs = _sigs(h, _slh(KEY, 1, h));
        vm.expectRevert(bytes("GS013"));
        safe.execTransaction(address(cosigner), 0, call, 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        assertEq(cosigner.keyOf(address(safe)), KEY);
    }

    function test_setKey_refusesZero() public {
        vm.prank(address(0x5AFE2));
        vm.expectRevert(AphrodelPqCosigner.ZeroKey.selector);
        cosigner.setKey(bytes32(0));
    }

    /// P3: rotation takes the current key's signature, once.
    function test_rotateKey() public {
        bytes memory sig = _slh(KEY, 2, keccak256(abi.encode(KEY2, uint64(0))));
        vm.prank(address(0xCAFE)); // anyone may send it
        cosigner.rotateKey(address(safe), KEY2, sig);
        assertEq(cosigner.keyOf(address(safe)), KEY2);
        assertEq(cosigner.rotations(address(safe)), 1);

        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.rotateKey(address(safe), KEY2, sig);

        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory oldKeySigs = _sigs(h, _slh(KEY, 1, h));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), oldKeySigs);
        assertTrue(_execCosigned(KEY2, PAYEE, 1 ether, ""));
    }

    /// P3: a rotation signature serves one rotation: A to B, B back to A, then A's old A-to-B signature is refused.
    function test_rotateKey_replayAcrossRotations() public {
        bytes memory aToB = _slh(KEY, 2, keccak256(abi.encode(KEY2, uint64(0))));
        cosigner.rotateKey(address(safe), KEY2, aToB);
        cosigner.rotateKey(address(safe), KEY, _slh(KEY2, 2, keccak256(abi.encode(KEY, uint64(1)))));
        assertEq(cosigner.keyOf(address(safe)), KEY);
        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.rotateKey(address(safe), KEY2, aToB);
    }

    function test_rotateKey_refusals() public {
        vm.expectRevert(AphrodelPqCosigner.NoKey.selector);
        cosigner.rotateKey(address(0x5AFE2), KEY2, new bytes(7856));
        vm.expectRevert(AphrodelPqCosigner.ZeroKey.selector);
        cosigner.rotateKey(address(safe), bytes32(0), new bytes(7856));
        bytes memory wrongAction = _slh(KEY, 1, keccak256(abi.encode(KEY2, uint64(0))));
        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.rotateKey(address(safe), KEY2, wrongAction);
        bytes memory byNewKey = _slh(KEY2, 2, keccak256(abi.encode(KEY2, uint64(0))));
        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.rotateKey(address(safe), KEY2, byNewKey);
    }

    // ------------------------------------------------------------------ exit

    /// P4: the way out for a lost key: announce, wait EXIT_NOTICE, remove the co-signer with the owner alone.
    function test_exit_removesCosignerAfterNotice() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        assertEq(cosigner.exitCount(address(safe)), 1);
        assertFalse(cosigner.exitOpen(address(safe)));

        bytes memory rm = _removeCosigner();
        bytes32 h = _hash(address(safe), 0, rm);
        bytes memory early = _sigs(h, _exitInner(address(safe), 0, rm));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, rm, 0, 0, 0, 0, address(0), payable(address(0)), early);

        vm.warp(block.timestamp + 7 days);
        assertTrue(cosigner.exitOpen(address(safe)));
        assertTrue(_execExit(address(safe), 0, rm));
        assertFalse(safe.isOwner(address(cosigner)));
        assertEq(safe.getThreshold(), 1);
        assertTrue(_execOwnerOnly(PAYEE, 1 ether, ""));
    }

    /// P5: an open exit approves the co-signer's removal and nothing else.
    function test_exit_approvesNothingElse() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 7 days);

        bytes32 h = _hash(PAYEE, 1 ether, "");
        bytes memory sigs = _sigs(h, _exitInner(PAYEE, 1 ether, ""));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(PAYEE, 1 ether, "", 0, 0, 0, 0, address(0), payable(address(0)), sigs);

        bytes memory rmOwner = abi.encodeCall(ISafe141.removeOwner, (address(cosigner), owner, 1));
        h = _hash(address(safe), 0, rmOwner);
        sigs = _sigs(h, _exitInner(address(safe), 0, rmOwner));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, rmOwner, 0, 0, 0, 0, address(0), payable(address(0)), sigs);

        bytes memory addOwner = abi.encodeCall(ISafe141.addOwnerWithThreshold, (address(0xBAD), 1));
        h = _hash(address(safe), 0, addOwner);
        sigs = _sigs(h, _exitInner(address(safe), 0, addOwner));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, addOwner, 0, 0, 0, 0, address(0), payable(address(0)), sigs);
    }

    /// P5: the removal must pay nothing: a gas refund to the caller is refused.
    function test_exit_refusesRefund() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 7 days);
        bytes memory rm = _removeCosigner();
        uint256 n = safe.nonce();
        bytes32 h = safe.getTransactionHash(address(safe), 0, rm, 0, 0, 0, 1 gwei, address(0), owner, n);
        bytes memory inner = abi.encode(address(safe), 0, rm, uint8(0), 0, 0, 1 gwei, address(0), owner, n);
        bytes memory sigs = _sigs(h, inner);
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, rm, 0, 0, 0, 1 gwei, address(0), payable(owner), sigs);
    }

    function test_exit_windowCloses() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 14 days);
        assertFalse(cosigner.exitOpen(address(safe)));
        bytes memory rm = _removeCosigner();
        bytes32 h = _hash(address(safe), 0, rm);
        bytes memory sigs = _sigs(h, _exitInner(address(safe), 0, rm));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, rm, 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        vm.prank(owner); // a lapsed exit can be announced again
        cosigner.announceExit(address(safe));
        assertEq(cosigner.exitCount(address(safe)), 2);
    }

    function test_announce_refusals() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(AphrodelPqCosigner.NotOwner.selector);
        cosigner.announceExit(address(safe));

        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.prank(owner);
        vm.expectRevert(AphrodelPqCosigner.ExitPending.selector);
        cosigner.announceExit(address(safe));

        address[] memory owners = new address[](1);
        owners[0] = owner;
        ISafe141 unguarded = _newSafe(owners, 1);
        vm.prank(owner);
        vm.expectRevert(AphrodelPqCosigner.NotGuarding.selector);
        cosigner.announceExit(address(unguarded));
    }

    /// P6: the key cancels an exit at any time, by its number.
    function test_cancelExit() public {
        vm.expectRevert(AphrodelPqCosigner.NoExit.selector);
        cosigner.cancelExit(address(safe), new bytes(7856));

        vm.prank(owner);
        cosigner.announceExit(address(safe));
        bytes memory wrongNumber = _slh(KEY, 3, bytes32(uint256(2)));
        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.cancelExit(address(safe), wrongNumber);
        bytes memory wrongKey = _slh(KEY2, 3, bytes32(uint256(1)));
        vm.expectRevert(AphrodelPqCosigner.BadSignature.selector);
        cosigner.cancelExit(address(safe), wrongKey);

        cosigner.cancelExit(address(safe), _slh(KEY, 3, bytes32(uint256(1))));
        assertEq(cosigner.exitAt(address(safe)), 0);
        vm.warp(block.timestamp + 7 days);
        assertFalse(cosigner.exitOpen(address(safe)));
    }

    /// P7: once the quantum canary trips, ECDSA proves nothing: no exit is announced or completed.
    function test_canary_closesExits() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 7 days);
        assertTrue(cosigner.exitOpen(address(safe)));
        canary.trip();
        assertFalse(cosigner.exitOpen(address(safe)));
        bytes memory rm = _removeCosigner();
        bytes32 h = _hash(address(safe), 0, rm);
        bytes memory sigs = _sigs(h, _exitInner(address(safe), 0, rm));
        vm.expectRevert(bytes("GS024"));
        safe.execTransaction(address(safe), 0, rm, 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        vm.warp(block.timestamp + 8 days);
        vm.prank(owner);
        vm.expectRevert(AphrodelPqCosigner.CanaryTripped.selector);
        cosigner.announceExit(address(safe));
        assertTrue(_execCosigned(KEY, PAYEE, 1 ether, "")); // the key still works
    }

    /// A new key set after the co-signer left clears whatever exit was pending, so re-adding it starts clean.
    function test_setKey_afterRemoval_clearsExit() public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 7 days);
        _execExit(address(safe), 0, _removeCosigner());
        assertEq(cosigner.exitAt(address(safe)), block.timestamp); // still recorded, in its window
        _guard(KEY2);
        assertEq(cosigner.exitAt(address(safe)), 0);
        assertFalse(cosigner.exitOpen(address(safe)));
        assertTrue(_execCosigned(KEY2, PAYEE, 1 ether, ""));
    }

    /// P5 fuzzed: with an open exit, a transaction is approved exactly when it is the plain, free removal of the co-signer.
    function testFuzz_exitPath_onlyExactRemoval(
        uint8 mutate,
        address to,
        uint256 value,
        uint8 operation,
        uint256 gasField,
        address addr,
        uint256 nonce
    ) public {
        vm.prank(owner);
        cosigner.announceExit(address(safe));
        vm.warp(block.timestamp + 7 days);
        mutate = uint8(bound(mutate, 0, 7));
        bytes memory data = _removeCosigner();
        address t = address(safe);
        uint256 v;
        uint8 op;
        uint256[3] memory gas;
        address gasToken;
        address refund;
        if (mutate == 1 && to != address(safe)) t = to;
        if (mutate == 2) v = bound(value, 1, type(uint128).max);
        if (mutate == 3) op = 1;
        if (mutate == 4) gas[bound(gasField, 0, 2)] = bound(gasField, 1, 1e18);
        if (mutate == 5 && addr != address(0)) gasToken = addr;
        if (mutate == 6 && addr != address(0)) refund = addr;
        if (mutate == 7 && addr != address(cosigner)) data = abi.encodeCall(ISafe141.removeOwner, (address(0x1), addr, 1));
        bytes memory inner = abi.encode(t, v, data, op, gas[0], gas[1], gas[2], gasToken, refund, nonce);
        bytes32 txHash = keccak256(
            abi.encode(
                0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8,
                t, v, keccak256(data), op, gas[0], gas[1], gas[2], gasToken, refund, nonce
            )
        );
        bytes32 h = keccak256(abi.encodePacked(bytes1(0x19), bytes1(0x01), safe.domainSeparator(), txHash));
        bool exact = t == address(safe) && v == 0 && op == 0 && gas[0] == 0 && gas[1] == 0 && gas[2] == 0
            && gasToken == address(0) && refund == address(0) && keccak256(data) == keccak256(_removeCosigner());
        vm.prank(address(safe));
        assertEq(cosigner.isValidSignature(h, inner) == MAGIC, exact);
        // the same fields under any other hash are never approved
        vm.prank(address(safe));
        assertEq(cosigner.isValidSignature(keccak256(abi.encode(h)), inner), bytes4(0xffffffff));
    }

    /// The key's approval message is fixed: action, chain, co-signer, Safe, subject (105 bytes).
    function test_message_layout() public view {
        bytes memory m = cosigner.message(1, address(safe), bytes32(uint256(7)));
        assertEq(m.length, 105);
        assertEq(uint8(m[0]), 1);
        assertEq(keccak256(m), keccak256(abi.encodePacked(uint8(1), block.chainid, address(cosigner), address(safe), uint256(7))));
    }
}
