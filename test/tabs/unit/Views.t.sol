// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AphrodelTabsBase} from "../AphrodelTabsBase.sol";
import {AphrodelTabs} from "../../../src/tabs/AphrodelTabs.sol";
import {IIdentityRegistry} from "../../../src/tabs/interfaces/ITabsIdentityRegistry.sol";
import {AphrodelTabsErrors as E} from "../../../src/tabs/AphrodelTabsErrors.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab, BondView} from "../../../src/tabs/AphrodelTabsTypes.sol";
import {MockIdentityRegistry} from "../mocks/MockIdentityRegistry.sol";
import {MockHookToken} from "../mocks/MockUSDC.sol";

/// @notice E3 unit tests: views (08 §6.6), hostile registry (F2), reentrancy, and economics fuzz (A7, G1).
contract ViewsTest is AphrodelTabsBase {
    uint256 internal bondId;

    function setUp() public override {
        super.setUp();
        bondId = _openBond(10_000e6);
    }

    // ---------------------------------------------------------------- hashing (08 §5)

    function test_domainSeparator() public view {
        assertEq(tw.domainSeparator(), _domain(address(tw), block.chainid));
        (, string memory name, string memory version, uint256 chainId, address verifying,,) = tw.eip712Domain();
        assertEq(name, "Aphrodel Tabs");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(verifying, address(tw));
    }

    function testFuzz_hashOpenTab(OpenTab memory t) public view {
        assertEq(tw.hashOpenTab(t), _openTabDigest(t, address(tw), block.chainid));
    }

    function testFuzz_hashReceipt(bytes32 id, uint128 cumulative) public view {
        assertEq(tw.hashReceipt(id, cumulative), _receiptDigest(id, cumulative, address(tw), block.chainid));
    }

    function testFuzz_tabId(uint256 b, uint256 n) public view {
        assertEq(tw.tabId(b, n), keccak256(abi.encode(b, n)));
    }

    // ---------------------------------------------------------------- free / getBond / getTab

    function test_free_and_getters() public {
        assertEq(tw.free(bondId), 10_000e6);
        assertEq(tw.free(999), 0, "unknown bond reads as empty");
        assertEq(tw.getBond(999).operator, address(0));
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.prank(operator);
        tw.requestWithdraw(bondId, 1_000e6);
        assertEq(tw.free(bondId), 10_000e6 - 1_010e6 - 1_000e6);
        assertEq(tw.getTab(id).max, 1_000e6);
        assertEq(uint8(tw.getTab(bytes32(0)).status), uint8(TabStatus.None));
    }

    // ---------------------------------------------------------------- checkBond

    function test_checkBond_fields() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 100e6);
        vm.prank(operator);
        tw.requestWithdraw(bondId, 500e6);
        BondView memory v = tw.checkBond(bondId);
        assertEq(v.operator, operator);
        assertEq(v.agentId, AGENT);
        assertEq(v.signer, signer);
        assertEq(v.signerEpoch, 1);
        assertEq(v.total, 10_000e6);
        assertEq(v.reserved, _r(900e6));
        assertEq(v.pendingWithdraw, 500e6);
        assertEq(v.free, 10_000e6 - _r(900e6) - 500e6);
        assertEq(v.withdrawReadyAt, T0 + 24 hours);
        assertEq(v.caps.maxPerTab, 1_000e6);
        assertEq(v.tabsOpened, 1);
        assertEq(v.tabsPaidInFull, 0);
        assertEq(v.tabsClaimed, 0);
        assertEq(v.totalPaid, 100e6);
        assertEq(v.totalClaimed, 0);
        assertTrue(v.operatorOwnsIdentity);
        assertTrue(v.signerIsAgentWallet);
    }

    function test_checkBond_revertsBondNotFound() public {
        vm.expectRevert(E.BondNotFound.selector);
        tw.checkBond(42);
    }

    /// I8: the flags follow the registry live.
    function test_checkBond_flagsFollowRegistry() public {
        reg.setWallet(AGENT, signer2);
        BondView memory v = tw.checkBond(bondId);
        assertTrue(v.operatorOwnsIdentity);
        assertFalse(v.signerIsAgentWallet);

        vm.prank(operator);
        tw.setSigner(bondId, signer2);
        assertTrue(tw.checkBond(bondId).signerIsAgentWallet);

        reg.transfer(AGENT, stranger); // clears the wallet, as on Base
        v = tw.checkBond(bondId);
        assertFalse(v.operatorOwnsIdentity);
        assertFalse(v.signerIsAgentWallet);
    }

    /// A revoked signer is never reported as the agent wallet, even when the wallet is unset (0 == 0).
    function test_checkBond_revokedSignerFlagFalse() public {
        reg.setWallet(AGENT, address(0));
        vm.prank(operator);
        tw.revokeSigner(bondId);
        assertFalse(tw.checkBond(bondId).signerIsAgentWallet);
    }

    /// F2: a reverting, gas-burning, return-bombing or malformed registry never makes a view revert.
    function test_checkBond_hostileRegistry() public {
        MockIdentityRegistry.Mode[6] memory modes = [
            MockIdentityRegistry.Mode.Revert,
            MockIdentityRegistry.Mode.BurnGas,
            MockIdentityRegistry.Mode.ReturnBomb,
            MockIdentityRegistry.Mode.Malformed,
            MockIdentityRegistry.Mode.DirtyAddress,
            MockIdentityRegistry.Mode.DirtyOwner
        ];
        for (uint256 i = 0; i < modes.length; i++) {
            reg.setMode(modes[i]);
            // a realistic eth_call budget
            (bool ok, bytes memory ret) =
                address(tw).staticcall{gas: 1_000_000}(abi.encodeCall(AphrodelTabs.checkBond, (bondId)));
            assertTrue(ok, "checkBond must not revert");
            BondView memory v = abi.decode(ret, (BondView));
            assertFalse(v.operatorOwnsIdentity);
            assertFalse(v.signerIsAgentWallet);
            assertEq(v.total, 10_000e6);
            assertEq(tw.maxNewTabNow(bondId, provider), 1_000e6, "maxNewTabNow does not read the registry");
        }
    }

    /// F2: the registry is read only in openBond and views; nothing else depends on it.
    function test_hostileRegistry_doesNotBlockTabsOrWithdrawals() public {
        bytes32 paid = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes32 rel = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes32 cl = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes32 ex = _openTab(bondId, provider, 1_000e6, 1 days);
        reg.setMode(MockIdentityRegistry.Mode.BurnGas);

        bytes32 late = _openTab(bondId, provider, 1_000e6, 1 days); // openTab does not read it either
        _pay(payer, paid, 1_000e6);
        vm.prank(provider);
        tw.release(rel);
        vm.prank(operator);
        tw.requestWithdraw(bondId, 100e6);
        vm.prank(operator);
        tw.setSigner(bondId, signer2);
        bytes memory rsig = _signReceipt(signerPk, cl, 10e6);
        vm.warp(T0 + 2 days);
        vm.prank(provider);
        tw.claim(cl, 10e6, rsig);
        vm.prank(operator);
        tw.completeWithdraw(bondId);
        vm.warp(T0 + 9 days);
        tw.expire(ex);
        tw.expire(late);
        assertEq(tw.getBond(bondId).reserved, 0);
    }

    // ---------------------------------------------------------------- maxNewTabNow

    function test_maxNewTabNow_cases() public {
        assertEq(tw.maxNewTabNow(999, provider), 0, "unknown bond");
        assertEq(tw.maxNewTabNow(bondId, address(0)), 0, "zero provider");
        assertEq(tw.maxNewTabNow(bondId, provider), 1_000e6, "per-tab cap binds");

        // free collateral binds
        uint256 small = _openBond(101e6);
        assertEq(tw.maxNewTabNow(small, provider), 100e6);

        // provider cap binds
        for (uint256 i = 0; i < 4; i++) {
            _openTab(bondId, provider, 1_000e6, 1 days);
        }
        _openTab(bondId, provider, 700e6, 1 days);
        assertEq(tw.maxNewTabNow(bondId, provider), 300e6);
        _openTab(bondId, provider, 300e6, 1 days);
        assertEq(tw.maxNewTabNow(bondId, provider), 0);

        // daily cap binds (5,000e6 used of 10,000e6, then 4,500e6 more by provider2)
        for (uint256 i = 0; i < 4; i++) {
            _openTab(bondId, provider2, 1_000e6, 1 days);
        }
        Caps memory c = _caps();
        c.maxNewPerDay = 9_500e6;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        assertEq(tw.maxNewTabNow(bondId, provider2), 500e6);
        c.maxNewPerDay = 9_000e6;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        assertEq(tw.maxNewTabNow(bondId, provider2), 0);

        // allowlist and revoked signer
        c.maxNewPerDay = 100_000e6;
        c.allowlistOnly = true;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        assertEq(tw.maxNewTabNow(bondId, makeAddr("p3")), 0);
        vm.prank(operator);
        tw.setAllowed(bondId, makeAddr("p3"), true);
        assertGt(tw.maxNewTabNow(bondId, makeAddr("p3")), 0);
        vm.prank(operator);
        tw.revokeSigner(bondId);
        assertEq(tw.maxNewTabNow(bondId, makeAddr("p3")), 0);
    }

    /// The value maxNewTabNow returns always opens, and one more unit never does.
    function testFuzz_maxNewTabNow_isTight(uint128 collateral, uint128 already) public {
        collateral = uint128(bound(collateral, 1, 5_000e6));
        uint256 b = _openBond(collateral);
        already = uint128(bound(already, 0, collateral));
        if (already > 0 && _r(already) <= collateral) {
            _openTab(b, provider2, already > 1_000e6 ? 1_000e6 : already, 1 days);
        }
        uint128 m = tw.maxNewTabNow(b, provider);
        if (m > 0) {
            _openTab(b, provider, m, 1 days);
        }
        OpenTab memory t = _ot(b, provider, m + 1, uint64(_now() + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        (bool ok,) = address(tw).call(abi.encodeCall(AphrodelTabs.openTab, (t, sig)));
        // one unit above the reported maximum never opens (when m is 0, a 1-unit tab must fail too)
        assertFalse(ok, "one more unit than maxNewTabNow must fail");
    }

    function testFuzz_reservationFor(uint256 x) public view {
        x = bound(x, 0, type(uint128).max);
        uint256 r = tw.reservationFor(x);
        assertEq(r, x + (x * 100 + 9_999) / 10_000);
        assertGe(r * 10_000, x * 10_100, "r(x) >= 1.01 x");
    }

    // ---------------------------------------------------------------- economics (A7, G1)

    /// A7: payout = due + ceil(due / 100) and never exceeds the reservation at claim time.
    function testFuzz_claimPayoutWithinReservation(uint128 max, uint128 paid, uint128 cumulative) public {
        max = uint128(bound(max, 1, 1_000e6));
        paid = uint128(bound(paid, 0, max - 1));
        cumulative = uint128(bound(cumulative, paid + 1, max));
        bytes32 id = _openTab(bondId, provider, max, 1 days);
        if (paid > 0) _pay(payer, id, paid);
        uint128 res = tw.getTab(id).reservation;
        assertEq(res, _r(max - paid), "A4");
        bytes memory rsig = _signReceipt(signerPk, id, cumulative);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id, cumulative, rsig);
        uint256 payout = usdc.balanceOf(provider) - before;
        uint256 due = cumulative - paid;
        assertEq(payout, due + (due * 100 + 9_999) / 10_000);
        assertLe(payout, res);
    }

    /// G1: defaulting always costs the operator more than paying costs the agent.
    function testFuzz_defaultCostsMoreThanPaying(uint256 due) public pure {
        due = bound(due, 1, type(uint128).max);
        uint256 claimCost = due + (due * 100 + 9_999) / 10_000;
        uint256 payCost = due + due * 20 / 10_000;
        assertGt(claimCost, payCost);
    }

    // ---------------------------------------------------------------- reentrancy

    /// A token that calls back into AphrodelTabs during a transfer is stopped by the guard.
    function test_reentrancy_blocked() public {
        MockHookToken ht = new MockHookToken();
        AphrodelTabs t2 = new AphrodelTabs(IERC20(address(ht)), IIdentityRegistry(address(reg)), treasury);
        ht.mint(operator, 1_000e6);
        vm.prank(operator);
        ht.approve(address(t2), type(uint256).max);
        vm.prank(operator);
        uint256 b = t2.openBond(AGENT, signer, _caps(), 100e6);
        ht.setHook(address(t2), abi.encodeCall(AphrodelTabs.deposit, (b, 1)));
        vm.prank(operator);
        t2.deposit(b, 10e6);
        assertFalse(ht.lastHookOk(), "re-entered deposit must fail");
        assertEq(bytes4(ht.lastHookRet()), AphrodelTabs.ReentrancyGuardReentrantCall.selector);
        assertEq(t2.getBond(b).total, 110e6);
        assertEq(ht.balanceOf(address(t2)), 110e6);
    }
}
