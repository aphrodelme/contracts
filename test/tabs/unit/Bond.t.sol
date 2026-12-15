// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AphrodelTabsBase} from "../AphrodelTabsBase.sol";
import {AphrodelTabs} from "../../../src/tabs/AphrodelTabs.sol";
import {IIdentityRegistry} from "../../../src/tabs/interfaces/ITabsIdentityRegistry.sol";
import {AphrodelTabsErrors as E} from "../../../src/tabs/AphrodelTabsErrors.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab} from "../../../src/tabs/AphrodelTabsTypes.sol";
import {MockIdentityRegistry} from "../mocks/MockIdentityRegistry.sol";
import {MockFeeToken} from "../mocks/MockUSDC.sol";

/// @notice E3 unit tests: constructor, owner, and every operator function (08 §6.1, §7).
contract BondTest is AphrodelTabsBase {
    event BondOpened(uint256 indexed bondId, address indexed operator, uint256 indexed agentId, address signer, Caps caps);
    event Deposited(uint256 indexed bondId, address indexed from, uint128 amount);
    event WithdrawRequested(uint256 indexed bondId, uint128 amount, uint64 readyAt);
    event WithdrawCancelled(uint256 indexed bondId, uint128 amount);
    event Withdrawn(uint256 indexed bondId, uint128 amount);
    event SignerSet(uint256 indexed bondId, address indexed signer, uint32 epoch);
    event SignerRevoked(uint256 indexed bondId, uint32 epoch);
    event CapsSet(uint256 indexed bondId, Caps caps);
    event AllowedSet(uint256 indexed bondId, address indexed provider, bool allowed);
    event TreasurySet(address indexed treasury);

    // ---------------------------------------------------------------- constructor and constants

    function test_constructor_setsState() public view {
        assertEq(address(tw.token()), address(usdc));
        assertEq(address(tw.identity()), address(reg));
        assertEq(tw.treasury(), treasury);
        assertEq(tw.bondCount(), 0);
        assertEq(tw.FEE_BPS(), 20);
        assertEq(tw.PENALTY_BPS(), 100);
        assertEq(tw.BPS(), 10_000);
        assertEq(tw.GRACE(), 24 hours);
        assertEq(tw.CLAIM_WINDOW(), 7 days);
        assertEq(tw.MAX_TERM(), 90 days);
        assertEq(tw.WITHDRAW_COOLDOWN(), 24 hours);
        assertEq(tw.MIN_TERM(), 1 hours);
        assertEq(tw.OPEN_TAB_TYPEHASH(), OPEN_TAB_TYPEHASH);
        assertEq(tw.RECEIPT_TYPEHASH(), RECEIPT_TYPEHASH);
    }

    function test_constructor_emitsTreasurySet() public {
        vm.expectEmit(true, false, false, false);
        emit TreasurySet(treasury);
        new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(reg)), treasury);
    }

    function test_constructor_revertsZeroAddress() public {
        vm.expectRevert(E.ZeroAddress.selector);
        new AphrodelTabs(IERC20(address(0)), IIdentityRegistry(address(reg)), treasury);
        vm.expectRevert(E.ZeroAddress.selector);
        new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(0)), treasury);
        vm.expectRevert(E.ZeroAddress.selector);
        new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(reg)), address(0));
    }

    /// No owner: nothing can change the treasury, take funds or stop the contract.
    function test_noOwnerFunctions() public {
        (bool ok,) = address(tw).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok);
        (ok,) = address(tw).call(abi.encodeWithSignature("setTreasury(address)", stranger));
        assertFalse(ok);
        (ok,) = address(tw).call(abi.encodeWithSignature("transferOwnership(address)", stranger));
        assertFalse(ok);
        assertEq(tw.treasury(), treasury);
    }

    /// M-01 after D1, without an owner: a blacklisted treasury never halts pay; fees wait in the contract, and
    /// sweeping resumes once the issuer lifts the block. Collateral and payments are never affected.
    function test_blacklistedTreasury_doesNotStopPayments() public {
        uint256 id = _openBond(2_000e6);
        bytes32 tab = _openTab(id, provider, 1_000e6, 1 days);
        usdc.blacklist(treasury);
        _pay(payer, tab, 400e6);
        assertEq(tw.feesAccrued(), 0.8e6);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        tw.sweepFees();
        usdc.unBlacklist(treasury);
        tw.sweepFees();
        assertEq(usdc.balanceOf(treasury), 0.8e6);
    }

    /// E1: the owner holds no operator power over any bond.
    function test_owner_cannotTouchBonds() public {
        uint256 id = _openBond(1_000e6);
        vm.startPrank(owner);
        vm.expectRevert(E.NotOperator.selector);
        tw.requestWithdraw(id, 1);
        vm.expectRevert(E.NotOperator.selector);
        tw.setSigner(id, owner);
        vm.expectRevert(E.NotOperator.selector);
        tw.revokeSigner(id);
        vm.expectRevert(E.NotOperator.selector);
        tw.setCaps(id, _caps());
        vm.expectRevert(E.NotOperator.selector);
        tw.setAllowed(id, owner, true);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- openBond

    function test_openBond_success() public {
        uint256 balBefore = usdc.balanceOf(operator);
        vm.expectEmit(true, true, true, true, address(tw));
        emit BondOpened(1, operator, AGENT, signer, _caps());
        vm.expectEmit(true, true, false, true, address(tw));
        emit Deposited(1, operator, 500e6);
        uint256 id = _openBond(500e6);
        assertEq(id, 1, "ids start at 1");
        assertEq(tw.bondCount(), 1);

        Bond memory b = tw.getBond(id);
        assertEq(b.operator, operator);
        assertEq(b.agentId, AGENT);
        assertEq(b.signer, signer);
        assertEq(b.signerEpoch, 1);
        assertEq(b.total, 500e6);
        assertEq(b.reserved, 0);
        assertEq(b.pendingWithdraw, 0);
        assertEq(b.caps.maxPerTab, 1_000e6);
        assertEq(b.caps.maxOpenPerProvider, 5_000e6);
        assertEq(b.caps.maxNewPerDay, 10_000e6);
        assertEq(b.caps.maxTerm, 30 days);
        assertFalse(b.caps.allowlistOnly);
        assertEq(tw.free(id), 500e6);
        assertEq(usdc.balanceOf(address(tw)), 500e6);
        assertEq(usdc.balanceOf(operator), balBefore - 500e6);

        assertEq(_openBond(0), 2, "second bond for the same agent");
    }

    function test_openBond_zeroAmount() public {
        uint256 id = _openBond(0);
        assertEq(tw.getBond(id).total, 0);
        assertEq(usdc.balanceOf(address(tw)), 0);
    }

    /// C6
    function test_openBond_revertsNotIdentityOwner() public {
        vm.prank(stranger);
        vm.expectRevert(E.NotIdentityOwner.selector);
        tw.openBond(AGENT, signer, _caps(), 0);
        // unknown agent: the registry reverts ERC721NonexistentToken
        vm.prank(operator);
        vm.expectRevert(E.NotIdentityOwner.selector);
        tw.openBond(999, signer, _caps(), 0);
    }

    /// C6 / I8: the operator must own the identity at that block; after a transfer the new owner can open a bond and
    /// the old bond keeps its operator.
    function test_openBond_afterIdentityTransfer() public {
        uint256 id1 = _openBond(100e6);
        reg.transfer(AGENT, stranger);
        vm.prank(operator);
        vm.expectRevert(E.NotIdentityOwner.selector);
        tw.openBond(AGENT, signer, _caps(), 0);
        vm.prank(stranger);
        uint256 id2 = tw.openBond(AGENT, signer2, _caps(), 0);
        assertEq(tw.getBond(id2).operator, stranger);
        assertEq(tw.getBond(id1).operator, operator);
    }

    function test_openBond_hostileRegistry() public {
        MockIdentityRegistry.Mode[5] memory modes = [
            MockIdentityRegistry.Mode.Revert,
            MockIdentityRegistry.Mode.ReturnBomb,
            MockIdentityRegistry.Mode.Malformed,
            MockIdentityRegistry.Mode.DirtyAddress,
            MockIdentityRegistry.Mode.DirtyOwner
        ];
        for (uint256 i = 0; i < modes.length; i++) {
            reg.setMode(modes[i]);
            vm.prank(operator);
            vm.expectRevert(E.NotIdentityOwner.selector);
            tw.openBond(AGENT, signer, _caps(), 0);
        }
    }

    function test_openBond_revertsZeroAddressSigner() public {
        vm.prank(operator);
        vm.expectRevert(E.ZeroAddress.selector);
        tw.openBond(AGENT, address(0), _caps(), 0);
    }

    function test_openBond_revertsBadCaps() public {
        Caps[5] memory bad;
        for (uint256 i = 0; i < 5; i++) {
            bad[i] = _caps();
        }
        bad[0].maxPerTab = 0;
        bad[1].maxOpenPerProvider = bad[1].maxPerTab - 1;
        bad[2].maxNewPerDay = bad[2].maxPerTab - 1;
        bad[3].maxTerm = 1 hours - 1;
        bad[4].maxTerm = 90 days + 1;
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(operator);
            vm.expectRevert(E.BadCaps.selector);
            tw.openBond(AGENT, signer, bad[i], 0);
        }
    }

    function test_openBond_capsBoundariesAccepted() public {
        Caps memory c = _caps();
        c.maxTerm = 1 hours;
        c.maxOpenPerProvider = c.maxPerTab;
        c.maxNewPerDay = c.maxPerTab;
        _openBondCaps(0, c);
        c.maxTerm = 90 days;
        _openBondCaps(0, c);
    }

    /// F1
    function test_openBond_revertsFeeOnTransfer() public {
        MockFeeToken ft = new MockFeeToken();
        AphrodelTabs t2 = new AphrodelTabs(IERC20(address(ft)), IIdentityRegistry(address(reg)), treasury);
        ft.mint(operator, 1_000e6);
        vm.prank(operator);
        ft.approve(address(t2), type(uint256).max);
        vm.prank(operator);
        vm.expectRevert(E.FeeOnTransfer.selector);
        t2.openBond(AGENT, signer, _caps(), 100e6);
    }

    // ---------------------------------------------------------------- deposit

    function test_deposit_anyone() public {
        uint256 id = _openBond(100e6);
        vm.expectEmit(true, true, false, true, address(tw));
        emit Deposited(id, stranger, 50e6);
        vm.prank(stranger);
        tw.deposit(id, 50e6);
        assertEq(tw.getBond(id).total, 150e6);
        assertEq(usdc.balanceOf(address(tw)), 150e6);
    }

    function test_deposit_revertsBondNotFound() public {
        vm.prank(stranger);
        vm.expectRevert(E.BondNotFound.selector);
        tw.deposit(1, 1);
    }

    function test_deposit_revertsZeroAmount() public {
        uint256 id = _openBond(0);
        vm.prank(stranger);
        vm.expectRevert(E.ZeroAmount.selector);
        tw.deposit(id, 0);
    }

    /// F1
    function test_deposit_revertsFeeOnTransfer() public {
        MockFeeToken ft = new MockFeeToken();
        ft.setFeeBps(0);
        AphrodelTabs t2 = new AphrodelTabs(IERC20(address(ft)), IIdentityRegistry(address(reg)), treasury);
        ft.mint(operator, 1_000e6);
        vm.prank(operator);
        ft.approve(address(t2), type(uint256).max);
        vm.prank(operator);
        uint256 id = t2.openBond(AGENT, signer, _caps(), 100e6);
        ft.setFeeBps(1);
        vm.prank(operator);
        vm.expectRevert(E.FeeOnTransfer.selector);
        t2.deposit(id, 100e6);
    }

    // ---------------------------------------------------------------- withdrawals

    function test_requestWithdraw_success() public {
        uint256 id = _openBond(1_000e6);
        vm.expectEmit(true, false, false, true, address(tw));
        emit WithdrawRequested(id, 400e6, uint64(T0 + 24 hours));
        vm.prank(operator);
        tw.requestWithdraw(id, 400e6);
        Bond memory b = tw.getBond(id);
        assertEq(b.pendingWithdraw, 400e6);
        assertEq(b.withdrawReadyAt, T0 + 24 hours);
        assertEq(tw.free(id), 600e6, "the request leaves free collateral at once (I7)");
        assertEq(b.total, 1_000e6);
    }

    function test_requestWithdraw_reverts() public {
        uint256 id = _openBond(1_000e6);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.requestWithdraw(id, 1);
        vm.prank(operator);
        vm.expectRevert(E.BondNotFound.selector);
        tw.requestWithdraw(99, 1);
        vm.prank(operator);
        vm.expectRevert(E.ZeroAmount.selector);
        tw.requestWithdraw(id, 0);
        vm.prank(operator);
        vm.expectRevert(E.InsufficientFree.selector);
        tw.requestWithdraw(id, 1_000e6 + 1);
        vm.prank(operator);
        tw.requestWithdraw(id, 1);
        vm.prank(operator);
        vm.expectRevert(E.WithdrawPending.selector);
        tw.requestWithdraw(id, 1);
    }

    /// Withdrawals never touch reserved collateral (A3, mutant "withdraw allowed from reserved").
    function test_requestWithdraw_cannotTakeReserved() public {
        uint256 id = _openBond(1_000e6);
        _openTab(id, provider, 500e6, 1 days); // reserves 505e6
        assertEq(tw.free(id), 495e6);
        vm.prank(operator);
        vm.expectRevert(E.InsufficientFree.selector);
        tw.requestWithdraw(id, 495e6 + 1);
        vm.prank(operator);
        tw.requestWithdraw(id, 495e6);
        assertEq(tw.free(id), 0);
    }

    function test_cancelWithdraw() public {
        uint256 id = _openBond(1_000e6);
        vm.prank(operator);
        vm.expectRevert(E.NoWithdraw.selector);
        tw.cancelWithdraw(id);
        vm.prank(operator);
        tw.requestWithdraw(id, 300e6);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.cancelWithdraw(id);
        vm.expectEmit(true, false, false, true, address(tw));
        emit WithdrawCancelled(id, 300e6);
        vm.prank(operator);
        tw.cancelWithdraw(id);
        Bond memory b = tw.getBond(id);
        assertEq(b.pendingWithdraw, 0);
        assertEq(b.withdrawReadyAt, 0);
        assertEq(tw.free(id), 1_000e6);
    }

    function test_completeWithdraw() public {
        uint256 id = _openBond(1_000e6);
        vm.prank(operator);
        vm.expectRevert(E.NoWithdraw.selector);
        tw.completeWithdraw(id);
        vm.prank(operator);
        tw.requestWithdraw(id, 300e6);
        vm.warp(T0 + 24 hours - 1);
        vm.prank(operator);
        vm.expectRevert(E.CooldownActive.selector);
        tw.completeWithdraw(id);
        vm.warp(T0 + 24 hours);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.completeWithdraw(id);

        uint256 balBefore = usdc.balanceOf(operator);
        vm.expectEmit(true, false, false, true, address(tw));
        emit Withdrawn(id, 300e6);
        vm.prank(operator);
        tw.completeWithdraw(id);
        Bond memory b = tw.getBond(id);
        assertEq(b.total, 700e6);
        assertEq(b.pendingWithdraw, 0);
        assertEq(b.withdrawReadyAt, 0);
        assertEq(usdc.balanceOf(operator), balBefore + 300e6);
        assertEq(usdc.balanceOf(address(tw)), 700e6);
        // a new request is possible afterwards
        vm.prank(operator);
        tw.requestWithdraw(id, 700e6);
    }

    /// B4: a pending withdrawal is completable whatever tabs do later.
    function test_completeWithdraw_notEatenByLaterTabs() public {
        uint256 id = _openBond(1_000e6);
        vm.prank(operator);
        tw.requestWithdraw(id, 600e6);
        // free is now 400e6; a tab needing r(400e6) = 404e6 cannot open
        OpenTab memory t = _ot(id, provider, 400e6, uint64(_now() + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.InsufficientFree.selector);
        tw.openTab(t, sig);
        _openTab(id, provider, 396e6, 1 days); // r = 399.96e6
        vm.warp(T0 + 24 hours);
        vm.prank(operator);
        tw.completeWithdraw(id);
        assertEq(tw.getBond(id).total, 400e6);
    }

    // ---------------------------------------------------------------- signer

    function test_setSigner() public {
        uint256 id = _openBond(0);
        vm.expectEmit(true, true, false, true, address(tw));
        emit SignerSet(id, signer2, 2);
        vm.prank(operator);
        tw.setSigner(id, signer2);
        Bond memory b = tw.getBond(id);
        assertEq(b.signer, signer2);
        assertEq(b.signerEpoch, 2);
    }

    function test_setSigner_reverts() public {
        uint256 id = _openBond(0);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.setSigner(id, signer2);
        vm.prank(operator);
        vm.expectRevert(E.ZeroAddress.selector);
        tw.setSigner(id, address(0));
        vm.prank(operator);
        vm.expectRevert(E.BondNotFound.selector);
        tw.setSigner(5, signer2);
    }

    function test_revokeSigner() public {
        uint256 id = _openBond(0);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.revokeSigner(id);
        vm.expectEmit(true, false, false, true, address(tw));
        emit SignerRevoked(id, 2);
        vm.prank(operator);
        tw.revokeSigner(id);
        Bond memory b = tw.getBond(id);
        assertEq(b.signer, address(0));
        assertEq(b.signerEpoch, 2);
    }

    // ---------------------------------------------------------------- caps and allowlist

    function test_setCaps() public {
        uint256 id = _openBond(0);
        Caps memory c = _caps();
        c.maxPerTab = 10e6;
        c.allowlistOnly = true;
        vm.expectEmit(true, false, false, true, address(tw));
        emit CapsSet(id, c);
        vm.prank(operator);
        tw.setCaps(id, c);
        Bond memory b = tw.getBond(id);
        assertEq(b.caps.maxPerTab, 10e6);
        assertTrue(b.caps.allowlistOnly);
    }

    function test_setCaps_reverts() public {
        uint256 id = _openBond(0);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.setCaps(id, _caps());
        Caps memory c = _caps();
        c.maxPerTab = 0;
        vm.prank(operator);
        vm.expectRevert(E.BadCaps.selector);
        tw.setCaps(id, c);
    }

    /// Caps only limit new tabs; an open tab above a lowered cap stays Open and payable.
    function test_setCaps_doesNotTouchOpenTabs() public {
        uint256 id = _openBond(2_000e6);
        bytes32 tab = _openTab(id, provider, 1_000e6, 1 days);
        Caps memory c = _caps();
        c.maxPerTab = 1e6;
        vm.prank(operator);
        tw.setCaps(id, c);
        assertEq(uint8(_status(tab)), uint8(TabStatus.Open));
        _pay(payer, tab, 1_000e6);
        assertEq(uint8(_status(tab)), uint8(TabStatus.Settled));
    }

    function test_setAllowed() public {
        uint256 id = _openBond(0);
        vm.expectEmit(true, true, false, true, address(tw));
        emit AllowedSet(id, provider, true);
        vm.prank(operator);
        tw.setAllowed(id, provider, true);
        assertTrue(tw.allowed(id, provider));
        vm.prank(operator);
        tw.setAllowed(id, provider, false);
        assertFalse(tw.allowed(id, provider));
    }

    function test_setAllowed_reverts() public {
        uint256 id = _openBond(0);
        vm.prank(stranger);
        vm.expectRevert(E.NotOperator.selector);
        tw.setAllowed(id, provider, true);
        vm.prank(operator);
        vm.expectRevert(E.ZeroAddress.selector);
        tw.setAllowed(id, address(0), true);
        vm.prank(operator);
        vm.expectRevert(E.BondNotFound.selector);
        tw.setAllowed(3, provider, true);
    }
}
