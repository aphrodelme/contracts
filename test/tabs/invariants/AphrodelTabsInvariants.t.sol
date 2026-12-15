// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AphrodelTabs} from "../../../src/tabs/AphrodelTabs.sol";
import {IIdentityRegistry} from "../../../src/tabs/interfaces/ITabsIdentityRegistry.sol";
import {Caps, Bond, TabStatus, Tab} from "../../../src/tabs/AphrodelTabsTypes.sol";
import {MockIdentityRegistry} from "../mocks/MockIdentityRegistry.sol";
import {MockUSDC} from "../mocks/MockUSDC.sol";
import {AphrodelTabsHandler} from "./AphrodelTabsHandler.sol";

/// @notice E4: invariant campaign and deterministic deep run over the handler (09 test plan 2 and 3).
contract AphrodelTabsInvariants is Test {
    AphrodelTabs internal tw;
    MockUSDC internal usdc;
    MockIdentityRegistry internal reg;
    AphrodelTabsHandler internal h;
    address internal owner = address(0x0111);
    address internal treasury = address(0x7EA4);

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        reg = new MockIdentityRegistry();
        tw = new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(reg)), treasury);
        h = new AphrodelTabsHandler(tw, usdc, reg, owner, treasury);
        // start every run with two funded bonds so most calls meet live state
        h.openBond(0, 0, 10_000e6, 123_456, 1);
        h.openBond(1, 1, 10_000e6, 654_321, 1);

        targetContract(address(h));
        bytes4[] memory s = new bytes4[](32);
        uint256 k;
        // weights: repeat the selectors that drive tabs through their life
        for (uint256 i = 0; i < 5; i++) {
            s[k++] = AphrodelTabsHandler.openTab.selector;
        }
        for (uint256 i = 0; i < 3; i++) {
            s[k++] = AphrodelTabsHandler.pay.selector;
        }
        for (uint256 i = 0; i < 2; i++) {
            s[k++] = AphrodelTabsHandler.consume.selector;
            s[k++] = AphrodelTabsHandler.claim.selector;
            s[k++] = AphrodelTabsHandler.expire.selector;
            s[k++] = AphrodelTabsHandler.warp.selector;
        }
        s[k++] = AphrodelTabsHandler.release.selector;
        s[k++] = AphrodelTabsHandler.openBond.selector;
        s[k++] = AphrodelTabsHandler.deposit.selector;
        s[k++] = AphrodelTabsHandler.requestWithdraw.selector;
        s[k++] = AphrodelTabsHandler.cancelWithdraw.selector;
        s[k++] = AphrodelTabsHandler.completeWithdraw.selector;
        s[k++] = AphrodelTabsHandler.setSigner.selector;
        s[k++] = AphrodelTabsHandler.revokeSigner.selector;
        s[k++] = AphrodelTabsHandler.setCaps.selector;
        s[k++] = AphrodelTabsHandler.setAllowed.selector;
        s[k++] = AphrodelTabsHandler.toggleBlacklist.selector;
        s[k++] = AphrodelTabsHandler.directTransfer.selector;
        s[k++] = AphrodelTabsHandler.sweepFees.selector;
        s[k++] = AphrodelTabsHandler.toggleTreasuryBlacklist.selector;
        s[k++] = AphrodelTabsHandler.attack.selector;
        assembly {
            mstore(s, k)
        }
        targetSelector(StdInvariant.FuzzSelector({addr: address(h), selectors: s}));
    }

    // ================================================================= invariants (09 A to E)

    /// Every model check inside the handler (A7, A8, A10, B1 edges, B2, B4, B5, C1 to C6, D1 to D5, G2).
    function invariant_model() public view {
        assertEq(h.violations(), 0, h.firstViolation());
    }

    /// A1 (as an equality: collateral, accrued fees and direct transfers), A9, and fee conservation (D1).
    function invariant_A1_A9_conservation() public view {
        uint256 sum = _sumTotal();
        assertEq(usdc.balanceOf(address(tw)), sum + tw.feesAccrued() + h.ghostDirect(), "A1");
        assertEq(h.ghostDeposits() - h.ghostWithdrawals() - h.ghostClaims(), sum, "A9");
        assertEq(tw.feesAccrued(), h.ghostFees() - h.ghostSwept(), "fees: accrued = paid fees - swept");
    }

    /// A2, A3, A4, A5, A6, B3 and the status scan (no untouched tab changed status).
    function invariant_A2_to_A6_B3_tabs() public view {
        _checkTabs();
    }

    /// E2: constants and immutables never change.
    function invariant_E2_constants() public view {
        assertEq(tw.FEE_BPS(), 20);
        assertEq(tw.PENALTY_BPS(), 100);
        assertEq(tw.GRACE(), 24 hours);
        assertEq(tw.CLAIM_WINDOW(), 7 days);
        assertEq(tw.MAX_TERM(), 90 days);
        assertEq(tw.WITHDRAW_COOLDOWN(), 24 hours);
        assertEq(address(tw.token()), address(usdc));
        assertEq(address(tw.identity()), address(reg));
        assertEq(tw.treasury(), treasury);
    }

    // ================================================================= deterministic deep run (09 test plan 3)

    function test_deepRun() public {
        uint256 steps = 6_000;
        uint256 seed = 0x7AB0E11;
        for (uint256 i = 0; i < steps; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 a = uint256(keccak256(abi.encode(r, 1)));
            uint256 b = uint256(keccak256(abi.encode(r, 2)));
            uint256 c = uint256(keccak256(abi.encode(r, 3)));
            uint256 d = uint256(keccak256(abi.encode(r, 4)));
            uint256 w = r % 1000;
            if (w < 6) h.openBond(a, b, c, d, r >> 8);
            else if (w < 260) h.openTab(a, b, c, d, r >> 16);
            else if (w < 400) h.pay(a, b, c);
            else if (w < 500) h.consume(a, b);
            else if (w < 600) h.claim(a, b, c);
            else if (w < 660) h.release(a);
            else if (w < 740) h.expire(a, b);
            else if (w < 800) h.warp(a);
            else if (w < 830) h.deposit(a, b);
            else if (w < 860) h.requestWithdraw(a, b);
            else if (w < 870) h.cancelWithdraw(a);
            else if (w < 900) h.completeWithdraw(a, b);
            else if (w < 915) h.setSigner(a, b);
            else if (w < 922) h.revokeSigner(a);
            else if (w < 940) h.setCaps(a, b);
            else if (w < 955) h.setAllowed(a, b, c % 2 == 0);
            else if (w < 965) h.toggleBlacklist(a);
            else if (w < 970) h.directTransfer(a);
            else if (w < 985) h.sweepFees(a);
            else if (w < 990) h.toggleTreasuryBlacklist(a);
            else h.attack(a);
            if (i % 500 == 499) _checkAll();
        }
        _checkAll();

        uint256 settled = h.enteredCount(TabStatus.Settled);
        uint256 released = h.enteredCount(TabStatus.Released);
        uint256 claimed = h.enteredCount(TabStatus.Claimed);
        uint256 expired = h.enteredCount(TabStatus.Expired);
        console.log("deep run actions", steps);
        console.log("bonds", h.bondCount());
        console.log("tabs opened", h.enteredCount(TabStatus.Open));
        console.log("still open", h.openCount());
        console.log("settled", settled);
        console.log("released", released);
        console.log("claimed", claimed);
        console.log("expired", expired);
        console.log("ok openTab", h.okCalls("openTab"));
        console.log("failed openTab (expected by the model)", h.failedCalls("openTab"));
        console.log("ok pay", h.okCalls("pay"));
        console.log("ok claim", h.okCalls("claim"));
        console.log("failed claim (expected by the model)", h.failedCalls("claim"));
        console.log("ok completeWithdraw", h.okCalls("completeWithdraw"));
        console.log("ok sweepFees", h.okCalls("sweepFees"));
        console.log("failed sweepFees (expected by the model)", h.failedCalls("sweepFees"));
        console.log("fees paid / swept", h.ghostFees(), h.ghostSwept());
        console.log("ok attack rounds", h.okCalls("attack"));
        assertGt(settled, 0, "no Settled tab");
        assertGt(released, 0, "no Released tab");
        assertGt(claimed, 0, "no Claimed tab");
        assertGt(expired, 0, "no Expired tab");
        assertGt(h.okCalls("completeWithdraw"), 0, "no completed withdrawal");
        assertGt(h.okCalls("sweepFees"), 0, "no sweep");
    }

    // ================================================================= checks

    function _checkAll() internal view {
        invariant_model();
        invariant_A1_A9_conservation();
        _checkTabs();
        invariant_E2_constants();
    }

    function _sumTotal() internal view returns (uint256 s) {
        uint256 n = h.bondCount();
        for (uint256 i = 0; i < n; i++) {
            s += tw.getBond(h.bondIds(i)).total;
        }
    }

    function _checkTabs() internal view {
        uint256 nb = h.bondCount();
        uint256 np = h.providerCount();
        uint256 maxId = tw.bondCount();
        uint256[] memory reservedSum = new uint256[](maxId + 1);
        uint256[] memory openSum = new uint256[]((maxId + 1) * np);

        uint256 nt = h.tabCount();
        for (uint256 i = 0; i < nt; i++) {
            bytes32 id = h.tabIds(i);
            Tab memory t = tw.getTab(id);
            assertEq(uint8(t.status), uint8(h.lastStatus(id)), "B1: a tab changed status without being touched");
            assertLe(t.paid, t.max, "A6");
            if (t.status == TabStatus.Open) {
                assertLt(t.paid, t.max, "A6: a fully paid tab is still Open");
                uint256 rest = t.max - t.paid;
                assertEq(t.reservation, rest + (rest * 100 + 9_999) / 10_000, "A4");
                assertLe(t.dueAt, h.openedAt(id) + 90 days, "B3 / D5");
                reservedSum[t.bondId] += t.reservation;
                openSum[t.bondId * np + _providerIndex(t.provider, np)] += rest;
            } else {
                assertEq(t.reservation, 0, "a closed tab keeps a reservation");
            }
        }
        for (uint256 i = 0; i < nb; i++) {
            uint256 bid = h.bondIds(i);
            Bond memory b = tw.getBond(bid);
            assertEq(b.reserved, reservedSum[bid], "A2");
            assertLe(uint256(b.reserved) + b.pendingWithdraw, b.total, "A3");
            for (uint256 p = 0; p < np; p++) {
                assertEq(tw.openByProvider(bid, h.providers(p)), openSum[bid * np + p], "A5");
            }
        }
    }

    function _providerIndex(address p, uint256 np) internal view returns (uint256) {
        for (uint256 i = 0; i < np; i++) {
            if (h.providers(i) == p) return i;
        }
        revert("unknown provider");
    }
}
