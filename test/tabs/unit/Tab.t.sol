// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AphrodelTabsBase} from "../AphrodelTabsBase.sol";
import {AphrodelTabs} from "../../../src/tabs/AphrodelTabs.sol";
import {IIdentityRegistry} from "../../../src/tabs/interfaces/ITabsIdentityRegistry.sol";
import {AphrodelTabsErrors as E} from "../../../src/tabs/AphrodelTabsErrors.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab} from "../../../src/tabs/AphrodelTabsTypes.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";
import {MockFeeToken} from "../mocks/MockUSDC.sol";

/// @notice E3 unit tests: provider, payer and permissionless functions (08 §6.2 to §6.4).
contract TabTest is AphrodelTabsBase {
    event TabOpened(
        bytes32 indexed tabId,
        uint256 indexed bondId,
        address indexed provider,
        uint128 max,
        uint64 dueAt,
        uint128 reservation,
        uint256 nonce,
        address signer
    );
    event TabPaid(bytes32 indexed tabId, address indexed payer, uint128 amount, uint128 fee, uint128 paidTotal);
    event TabSettled(bytes32 indexed tabId);
    event TabReleased(bytes32 indexed tabId, uint128 paid);
    event TabClaimed(bytes32 indexed tabId, uint128 cumulative, uint128 due, uint128 payout);
    event TabExpired(bytes32 indexed tabId);

    uint256 internal bondId;
    uint256 internal savedChainId;
    uint256 internal constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function setUp() public override {
        super.setUp();
        bondId = _openBond(10_000e6);
    }

    // ================================================================= openTab

    function test_openTab_success() public {
        OpenTab memory t = _ot(bondId, provider, 1_000e6, uint64(T0 + 7 days));
        bytes memory sig = _signOpen(signerPk, t);
        bytes32 expectedId = keccak256(abi.encode(bondId, t.nonce));
        vm.expectEmit(true, true, true, true, address(tw));
        emit TabOpened(expectedId, bondId, provider, 1_000e6, uint64(T0 + 7 days), 1_010e6, t.nonce, signer);
        vm.prank(provider);
        bytes32 id = tw.openTab(t, sig);
        assertEq(id, expectedId);
        assertEq(id, tw.tabId(bondId, t.nonce));

        Tab memory tab = tw.getTab(id);
        assertEq(tab.bondId, bondId);
        assertEq(tab.provider, provider);
        assertEq(tab.signer, signer);
        assertEq(tab.max, 1_000e6);
        assertEq(tab.paid, 0);
        assertEq(tab.reservation, 1_010e6);
        assertEq(tab.dueAt, T0 + 7 days);
        assertEq(uint8(tab.status), uint8(TabStatus.Open));

        Bond memory b = tw.getBond(bondId);
        assertEq(b.reserved, 1_010e6);
        assertEq(b.newToday, 1_000e6);
        assertEq(b.day, T0 / 1 days);
        assertEq(b.tabsOpened, 1);
        assertEq(tw.openByProvider(bondId, provider), 1_000e6);
        assertTrue(tw.usedNonce(bondId, t.nonce));
        assertEq(tw.free(bondId), 10_000e6 - 1_010e6);
    }

    /// C1: the caller must be the provider named in the signed message.
    function test_openTab_revertsNotProvider() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider2);
        vm.expectRevert(E.NotProvider.selector);
        tw.openTab(t, sig);
        // provider2 cannot rewrite the provider field either: the signature no longer matches
        t.provider = provider2;
        vm.prank(provider2);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
    }

    function test_openTab_revertsBondNotFound() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        t.bondId = 77;
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.BondNotFound.selector);
        tw.openTab(t, sig);
    }

    function test_openTab_revertsSignerRevoked() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        vm.prank(operator);
        tw.revokeSigner(bondId);
        t.signerEpoch = 2;
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.SignerRevoked.selector);
        tw.openTab(t, sig);
    }

    /// C3: after any signer change, a signature from an older epoch never opens a tab, even when the signer key is
    /// set again to the same address (mutant "missing epoch check").
    function test_openTab_revertsWrongEpoch_sameKeyReset() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(operator);
        tw.setSigner(bondId, signer); // same key, epoch 2
        vm.prank(provider);
        vm.expectRevert(E.WrongEpoch.selector);
        tw.openTab(t, sig);
    }

    function test_openTab_revertsWrongEpoch_afterRevokeAndRestore() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.startPrank(operator);
        tw.revokeSigner(bondId);
        tw.setSigner(bondId, signer);
        vm.stopPrank();
        vm.prank(provider);
        vm.expectRevert(E.WrongEpoch.selector);
        tw.openTab(t, sig);
        // a fresh signature at the new epoch works
        OpenTab memory t2 = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        assertEq(t2.signerEpoch, 3);
        bytes memory sig2 = _signOpen(signerPk, t2);
        vm.prank(provider);
        tw.openTab(t2, sig2);
    }

    /// C3: after a rotation, the old key cannot open tabs even with the new epoch.
    function test_openTab_oldKeyAfterRotation() public {
        vm.prank(operator);
        tw.setSigner(bondId, signer2);
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
        sig = _signOpen(signer2Pk, t);
        vm.prank(provider);
        bytes32 id = tw.openTab(t, sig);
        assertEq(tw.getTab(id).signer, signer2);
    }

    function test_openTab_revertsSignatureExpired() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        t.deadline = uint64(T0 - 1);
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.SignatureExpired.selector);
        tw.openTab(t, sig);
        t.deadline = uint64(T0); // deadline == now is accepted
        sig = _signOpen(signerPk, t);
        vm.prank(provider);
        tw.openTab(t, sig);
    }

    function test_openTab_revertsBadSignature_wrongKeyOrTampered() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signer2Pk, t);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);

        sig = _signOpen(signerPk, t);
        t.max = 2e6; // tampered after signing
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
        t.max = 1e6;
        t.dueAt += 1;
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
        t.dueAt -= 1;
        t.deadline += 1;
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
    }

    function test_openTab_revertsBadSignature_malformed() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        // high-s twin of a valid signature
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, _openTabDigest(t, address(tw), block.chainid));
        bytes memory highS = abi.encodePacked(r, bytes32(SECP_N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, highS);
        // wrong length (EIP-2098 64-byte form is not accepted)
        bytes memory short = new bytes(64);
        for (uint256 i = 0; i < 64; i++) {
            short[i] = sig[i];
        }
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, short);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, "");
    }

    /// 08 §5: ERC-1271 is never accepted, even for a contract signer that approves everything.
    function test_openTab_revertsBadSignature_erc1271Signer() public {
        MockERC1271Wallet w = new MockERC1271Wallet();
        vm.prank(operator);
        tw.setSigner(bondId, address(w));
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, sig);
    }

    /// C7: a signature for another chain id or another contract address is rejected.
    function test_openTab_revertsBadSignature_otherDomain() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory otherChain = _sign(signerPk, _openTabDigest(t, address(tw), block.chainid + 1));
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, otherChain);

        AphrodelTabs tw2 = new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(reg)), treasury);
        bytes memory otherContract = _sign(signerPk, _openTabDigest(t, address(tw2), block.chainid));
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, otherContract);

        // and a signature made for this chain stops working if the chain id changes (fork replay)
        // (the chain id is kept in storage: via-IR may re-read block.chainid after vm.chainId)
        bytes memory good = _signOpen(signerPk, t);
        savedChainId = block.chainid;
        vm.chainId(savedChainId + 5);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.openTab(t, good);
        vm.chainId(savedChainId);
        vm.prank(provider);
        tw.openTab(t, good);
    }

    /// C2 (mutant "nonce not marked")
    function test_openTab_revertsNonceUsed() public {
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        tw.openTab(t, sig);
        vm.prank(provider);
        vm.expectRevert(E.NonceUsed.selector);
        tw.openTab(t, sig);
        // a different message with the same nonce is rejected too
        t.max = 2e6;
        sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.NonceUsed.selector);
        tw.openTab(t, sig);
    }

    function test_openTab_sameNonceOtherBond() public {
        uint256 bond2 = _openBond(1_000e6);
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        bytes32 a = tw.openTab(t, sig);
        t.bondId = bond2;
        sig = _signOpen(signerPk, t);
        vm.prank(provider);
        bytes32 b = tw.openTab(t, sig);
        assertTrue(a != b);
    }

    function test_openTab_revertsZeroAmount() public {
        OpenTab memory t = _ot(bondId, provider, 0, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.ZeroAmount.selector);
        tw.openTab(t, sig);
    }

    /// D1
    function test_openTab_revertsOverTabCap() public {
        OpenTab memory t = _ot(bondId, provider, 1_000e6 + 1, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.OverTabCap.selector);
        tw.openTab(t, sig);
        _openTab(bondId, provider, 1_000e6, 1 days); // exactly the cap
    }

    /// D5
    function test_openTab_revertsBadDueAt() public {
        uint64[3] memory bad = [uint64(T0), uint64(T0 - 1), uint64(T0 + 30 days + 1)];
        for (uint256 i = 0; i < 3; i++) {
            OpenTab memory t = _ot(bondId, provider, 1e6, bad[i]);
            bytes memory sig = _signOpen(signerPk, t);
            vm.prank(provider);
            vm.expectRevert(E.BadDueAt.selector);
            tw.openTab(t, sig);
        }
        _openTab(bondId, provider, 1e6, 30 days); // exactly maxTerm
        _openTab(bondId, provider, 1e6, 1); // one second
    }

    /// D4
    function test_openTab_revertsNotAllowed() public {
        Caps memory c = _caps();
        c.allowlistOnly = true;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        OpenTab memory t = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.NotAllowed.selector);
        tw.openTab(t, sig);
        vm.prank(operator);
        tw.setAllowed(bondId, provider, true);
        vm.prank(provider);
        tw.openTab(t, sig);
        vm.prank(operator);
        tw.setAllowed(bondId, provider, false);
        OpenTab memory t2 = _ot(bondId, provider, 1e6, uint64(T0 + 1 days));
        sig = _signOpen(signerPk, t2);
        vm.prank(provider);
        vm.expectRevert(E.NotAllowed.selector);
        tw.openTab(t2, sig);
    }

    /// D2: the per-provider cap counts open ceilings net of payments.
    function test_openTab_revertsOverProviderCap() public {
        for (uint256 i = 0; i < 5; i++) {
            _openTab(bondId, provider, 1_000e6, 1 days);
        }
        assertEq(tw.openByProvider(bondId, provider), 5_000e6);
        OpenTab memory t = _ot(bondId, provider, 1, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.OverProviderCap.selector);
        tw.openTab(t, sig);
        // another provider is not affected
        _openTab(bondId, provider2, 1_000e6, 1 days);
        // a payment frees room for the provider
        _pay(payer, tw.tabId(bondId, 1), 1);
        vm.prank(provider);
        tw.openTab(t, sig);
    }

    /// D3: the daily cap sums ceilings registered in one UTC day and rolls at midnight UTC.
    function test_openTab_revertsOverDailyCap() public {
        Caps memory c = _caps();
        c.maxNewPerDay = 2_500e6;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        _openTab(bondId, provider, 1_000e6, 1 days);
        _openTab(bondId, provider2, 1_000e6, 1 days);
        OpenTab memory t = _ot(bondId, provider, 500e6 + 1, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.OverDailyCap.selector);
        tw.openTab(t, sig);
        // payments and releases do not refill the daily allowance
        bytes32 second = tw.tabId(bondId, 2);
        vm.prank(provider2);
        tw.release(second);
        vm.prank(provider);
        vm.expectRevert(E.OverDailyCap.selector);
        tw.openTab(t, sig);
        _openTab(bondId, provider, 500e6, 1 days); // exactly the rest of the day
        // next UTC day
        uint256 nextMidnight = (T0 / 1 days + 1) * 1 days;
        vm.warp(nextMidnight - 1);
        OpenTab memory t2 = _ot(bondId, provider, 1, uint64(nextMidnight + 1 days));
        sig = _signOpen(signerPk, t2);
        vm.prank(provider);
        vm.expectRevert(E.OverDailyCap.selector);
        tw.openTab(t2, sig);
        vm.warp(nextMidnight);
        vm.prank(provider);
        tw.openTab(t2, sig);
        assertEq(tw.getBond(bondId).newToday, 1);
        assertEq(tw.getBond(bondId).day, nextMidnight / 1 days);
    }

    function test_openTab_revertsInsufficientFree() public {
        uint256 small = _openBond(101e6); // r(100e6) = 101e6 exactly
        OpenTab memory t = _ot(small, provider, 100e6 + 1, uint64(T0 + 1 days));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(provider);
        vm.expectRevert(E.InsufficientFree.selector);
        tw.openTab(t, sig);
        _openTab(small, provider, 100e6, 1 days);
        assertEq(tw.free(small), 0);
    }

    // ================================================================= release

    function test_release_unpaid() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.expectEmit(true, false, false, true, address(tw));
        emit TabReleased(id, 0);
        vm.prank(provider);
        tw.release(id);
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Released));
        assertEq(tab.reservation, 0);
        assertEq(tw.getBond(bondId).reserved, 0);
        assertEq(tw.openByProvider(bondId, provider), 0);
        assertEq(tw.free(bondId), 10_000e6);
    }

    function test_release_partlyPaidIsSettled() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 300e6);
        vm.prank(provider);
        tw.release(id);
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Settled));
        assertEq(tab.paid, 300e6);
        assertEq(tw.getBond(bondId).reserved, 0);
        assertEq(tw.openByProvider(bondId, provider), 0, "mutant: openByProvider not reduced on release");
        assertEq(tw.getBond(bondId).tabsPaidInFull, 0);
    }

    function test_release_reverts() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.prank(stranger);
        vm.expectRevert(E.NotProvider.selector);
        tw.release(id);
        vm.prank(provider);
        vm.expectRevert(E.TabNotOpen.selector);
        tw.release(bytes32(uint256(123)));
        vm.prank(provider);
        tw.release(id);
        vm.prank(provider);
        vm.expectRevert(E.TabNotOpen.selector);
        tw.release(id);
    }

    // ================================================================= pay

    function test_pay_partial() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        uint256 provBefore = usdc.balanceOf(provider);
        uint256 payerBefore = usdc.balanceOf(payer);
        uint256 treasBefore = usdc.balanceOf(treasury);
        uint256 contractBefore = usdc.balanceOf(address(tw));
        vm.expectEmit(true, true, false, true, address(tw));
        emit TabPaid(id, payer, 400e6, 0.8e6, 400e6);
        _pay(payer, id, 400e6);

        // A8: exact amounts, from the payer; the fee accrues in the contract (D1); collateral untouched
        assertEq(usdc.balanceOf(provider), provBefore + 400e6);
        assertEq(usdc.balanceOf(treasury), treasBefore, "the treasury is not in the payment path");
        assertEq(tw.feesAccrued(), 0.8e6);
        assertEq(usdc.balanceOf(payer), payerBefore - 400.8e6);
        assertEq(usdc.balanceOf(address(tw)), contractBefore + 0.8e6);
        Bond memory b = tw.getBond(bondId);
        assertEq(b.total, 10_000e6);
        assertEq(b.totalPaid, 400e6);

        // A4 / B5: stays Open, reservation re-computed on the rest
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Open));
        assertEq(tab.paid, 400e6);
        assertEq(tab.reservation, _r(600e6));
        assertEq(b.reserved, _r(600e6), "mutant: reservation not reduced on pay");
        assertEq(tw.openByProvider(bondId, provider), 600e6);
    }

    function test_pay_inFullSettles() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 999e6);
        assertEq(uint8(_status(id)), uint8(TabStatus.Open), "B5: no close below the ceiling");
        vm.expectEmit(true, true, false, true, address(tw));
        emit TabPaid(id, payer, 1e6, 2_000, 1_000e6);
        vm.expectEmit(true, false, false, false, address(tw));
        emit TabSettled(id);
        _pay(payer, id, 1e6);
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Settled));
        assertEq(tab.reservation, 0);
        Bond memory b = tw.getBond(bondId);
        assertEq(b.reserved, 0);
        assertEq(b.tabsPaidInFull, 1);
        assertEq(b.totalPaid, 1_000e6);
        assertEq(tw.openByProvider(bondId, provider), 0);
        vm.prank(payer);
        vm.expectRevert(E.TabNotOpen.selector);
        tw.pay(id, 1);
    }

    function test_pay_feeRoundsDown() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 499);
        assertEq(tw.feesAccrued(), 0, "fee floor(499 * 20 / 10000) = 0");
        _pay(payer, id, 500);
        assertEq(tw.feesAccrued(), 1);
        _pay(payer, id, 1_000_000);
        assertEq(tw.feesAccrued(), 1 + 2_000);
    }

    function test_pay_anyoneAndInClaimWindow() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.warp(T0 + 1 days + 24 hours + 3 days); // inside the claim window
        _pay(stranger, id, 100e6);
        vm.warp(T0 + 1 days + 24 hours + 7 days + 5); // after the window, before anyone expires it
        _pay(operator, id, 900e6);
        assertEq(uint8(_status(id)), uint8(TabStatus.Settled));
    }

    function test_pay_reverts() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.prank(payer);
        vm.expectRevert(E.ZeroAmount.selector);
        tw.pay(id, 0);
        vm.prank(payer);
        vm.expectRevert(E.OverCeiling.selector);
        tw.pay(id, 1_000e6 + 1);
        _pay(payer, id, 600e6);
        vm.prank(payer);
        vm.expectRevert(E.OverCeiling.selector);
        tw.pay(id, 400e6 + 1);
        vm.prank(payer);
        vm.expectRevert(E.TabNotOpen.selector);
        tw.pay(bytes32(0), 1);
    }

    event FeesSwept(address indexed treasury, uint256 amount);

    /// D1: fees accrue in the contract; anyone sweeps all of them to the immutable treasury.
    function test_sweepFees_anyoneToTreasury() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 400e6);
        _pay(payer, id, 200e6);
        assertEq(tw.feesAccrued(), 1.2e6);
        uint256 contractBefore = usdc.balanceOf(address(tw));
        vm.expectEmit(true, false, false, true, address(tw));
        emit FeesSwept(treasury, 1.2e6);
        vm.prank(stranger);
        tw.sweepFees();
        assertEq(usdc.balanceOf(treasury), 1.2e6);
        assertEq(tw.feesAccrued(), 0);
        assertEq(usdc.balanceOf(address(tw)), contractBefore - 1.2e6);
        assertEq(tw.getBond(bondId).total, 10_000e6, "collateral untouched");
        assertEq(usdc.balanceOf(address(tw)), 10_000e6, "only collateral left");
    }

    function test_sweepFees_revertsNoFees() public {
        vm.expectRevert(E.NoFees.selector);
        tw.sweepFees();
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 399); // no fee
        vm.expectRevert(E.NoFees.selector);
        tw.sweepFees();
        _pay(payer, id, 400e6);
        tw.sweepFees();
        vm.expectRevert(E.NoFees.selector);
        tw.sweepFees(); // nothing left: a second sweep cannot reach collateral
        assertEq(usdc.balanceOf(address(tw)), 10_000e6);
    }

    /// D1 / M-01: a treasury the issuer freezes never stops payments; only the sweep waits until it is unfrozen.
    function test_sweepFees_blacklistedTreasury() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        usdc.blacklist(treasury);
        _pay(payer, id, 400e6);
        _pay(payer, id, 600e6);
        assertEq(uint8(_status(id)), uint8(TabStatus.Settled));
        assertEq(tw.feesAccrued(), 2e6);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        tw.sweepFees();
        assertEq(tw.feesAccrued(), 2e6, "fees stay accrued");
        usdc.unBlacklist(treasury);
        tw.sweepFees();
        assertEq(usdc.balanceOf(treasury), 2e6);
    }

    /// F1 on the fee leg: a token that starts taking a transfer fee after the deposit cannot leave accrued fees
    /// larger than what the contract received.
    function test_pay_revertsFeeOnTransferFee() public {
        MockFeeToken ft = new MockFeeToken();
        ft.setFeeBps(0);
        AphrodelTabs t2 = new AphrodelTabs(IERC20(address(ft)), IIdentityRegistry(address(reg)), treasury);
        ft.mint(operator, 10_000e6);
        ft.mint(payer, 10_000e6);
        vm.prank(operator);
        ft.approve(address(t2), type(uint256).max);
        vm.prank(payer);
        ft.approve(address(t2), type(uint256).max);
        vm.prank(operator);
        uint256 b = t2.openBond(AGENT, signer, _caps(), 2_000e6);
        OpenTab memory t = OpenTab({
            bondId: b,
            provider: provider,
            max: 1_000e6,
            dueAt: uint64(_now() + 1 days),
            nonce: 1,
            signerEpoch: 1,
            deadline: uint64(_now() + 1 hours)
        });
        bytes memory sig = _sign(signerPk, _openTabDigest(t, address(t2), block.chainid));
        vm.prank(provider);
        bytes32 id = t2.openTab(t, sig);
        ft.setFeeBps(1);
        vm.prank(payer);
        vm.expectRevert(E.FeeOnTransfer.selector);
        t2.pay(id, 400e6);
        assertEq(t2.feesAccrued(), 0);
    }

    /// I9: a blacklisted provider cannot be paid through the contract; the payment reverts and nothing changes.
    function test_pay_blacklistedProviderReverts() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        usdc.blacklist(provider);
        vm.prank(payer);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        tw.pay(id, 1e6);
        assertEq(tw.getTab(id).paid, 0);
    }

    // ================================================================= claim

    function test_claim_success() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 200e6);
        bytes memory rsig = _signReceipt(signerPk, id, 700e6);
        vm.warp(T0 + 1 days + 24 hours);
        uint256 provBefore = usdc.balanceOf(provider);
        uint256 treasBefore = usdc.balanceOf(treasury);
        // due = 500e6, payout = 505e6
        vm.expectEmit(true, false, false, true, address(tw));
        emit TabClaimed(id, 700e6, 500e6, 505e6);
        vm.prank(provider);
        tw.claim(id, 700e6, rsig);

        assertEq(usdc.balanceOf(provider), provBefore + 505e6);
        assertEq(usdc.balanceOf(treasury), treasBefore, "G2: no fee on claims");
        assertEq(tw.feesAccrued(), 0.4e6, "G2: only the earlier pay's fee");
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Claimed));
        assertEq(tab.reservation, 0);
        Bond memory b = tw.getBond(bondId);
        assertEq(b.total, 10_000e6 - 505e6);
        assertEq(b.reserved, 0);
        assertEq(b.tabsClaimed, 1);
        assertEq(b.totalClaimed, 505e6);
        assertEq(tw.openByProvider(bondId, provider), 0);
        assertEq(usdc.balanceOf(address(tw)), 10_000e6 - 505e6 + 0.4e6, "collateral left plus the accrued fee");
    }

    /// A7: the penalty is rounded up (mutant "penalty rounding down").
    function test_claim_penaltyRoundsUp() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, 101);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id, 101, rsig);
        assertEq(usdc.balanceOf(provider) - before, 103, "101 + ceil(1.01) = 103");
        bytes32 id2 = _openTab(bondId, provider, 1_000e6, 1 days);
        rsig = _signReceipt(signerPk, id2, 1);
        vm.warp(_now() + 2 days);
        before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id2, 1, rsig);
        assertEq(usdc.balanceOf(provider) - before, 2, "1 + ceil(0.01) = 2");
    }

    /// The full ceiling claims exactly the whole reservation.
    function test_claim_fullCeilingUsesWholeReservation() public {
        bytes32 id = _openTab(bondId, provider, 999_999, 1 days);
        uint128 res = tw.getTab(id).reservation;
        bytes memory rsig = _signReceipt(signerPk, id, 999_999);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id, 999_999, rsig);
        assertEq(usdc.balanceOf(provider) - before, res);
    }

    /// B2: claims open exactly at dueAt + GRACE and close exactly at dueAt + GRACE + CLAIM_WINDOW.
    function test_claim_windowBoundaries() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, 10e6);
        uint256 opensAt = T0 + 1 days + 24 hours;
        vm.warp(opensAt - 1);
        vm.prank(provider);
        vm.expectRevert(E.TooEarly.selector);
        tw.claim(id, 10e6, rsig);
        vm.warp(opensAt + 7 days);
        vm.prank(provider);
        vm.expectRevert(E.TooLate.selector);
        tw.claim(id, 10e6, rsig);
        vm.warp(opensAt + 7 days - 1);
        vm.prank(provider);
        tw.claim(id, 10e6, rsig);
    }

    function test_claim_atOpening() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, 10e6);
        vm.warp(T0 + 1 days + 24 hours);
        vm.prank(provider);
        tw.claim(id, 10e6, rsig);
    }

    /// C4
    function test_claim_revertsBadSignature() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes32 other = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.warp(T0 + 2 days);
        bytes memory wrongKey = _signReceipt(signer2Pk, id, 10e6);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.claim(id, 10e6, wrongKey);
        bytes memory otherTab = _signReceipt(signerPk, other, 10e6);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.claim(id, 10e6, otherTab);
        bytes memory good = _signReceipt(signerPk, id, 10e6);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.claim(id, 10e6 + 1, good); // amount changed after signing
    }

    /// I6: after a rotation, receipts for an existing tab are still checked against the signer stored at registration.
    function test_claim_usesSignerAtRegistration() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        vm.prank(operator);
        tw.setSigner(bondId, signer2);
        vm.warp(T0 + 2 days);
        bytes memory newKey = _signReceipt(signer2Pk, id, 10e6);
        vm.prank(provider);
        vm.expectRevert(E.BadSignature.selector);
        tw.claim(id, 10e6, newKey);
        vm.prank(operator);
        tw.revokeSigner(bondId);
        bytes memory oldKey = _signReceipt(signerPk, id, 10e6);
        vm.prank(provider);
        tw.claim(id, 10e6, oldKey);
        assertEq(uint8(_status(id)), uint8(TabStatus.Claimed));
    }

    /// D2 (owner, 2026-11-22): a receipt above the ceiling pays the ceiling, r(max - paid), never more.
    function test_claim_receiptAboveCeilingPaysCeiling() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 300e6);
        uint128 res = tw.getTab(id).reservation;
        bytes memory rsig = _signReceipt(signerPk, id, 1_000e6 + 1);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.expectEmit(true, false, false, true, address(tw));
        emit TabClaimed(id, 1_000e6 + 1, 700e6, 707e6);
        vm.prank(provider);
        tw.claim(id, 1_000e6 + 1, rsig);
        assertEq(usdc.balanceOf(provider) - before, 707e6, "r(max - paid)");
        assertEq(707e6, res, "exactly the whole reservation");
        assertEq(tw.getBond(bondId).total, 10_000e6 - 707e6);
        assertEq(tw.getBond(bondId).reserved, 0);
    }

    function test_claim_hugeReceiptPaysOnlyTheCeiling() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, type(uint128).max);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id, type(uint128).max, rsig);
        assertEq(usdc.balanceOf(provider) - before, 1_010e6);
        assertEq(tw.getBond(bondId).total, 10_000e6 - 1_010e6);
    }

    /// D2 does not create a claim on a fully paid ceiling: nothing is due once paid == max is impossible (Settled), and a
    /// receipt above the ceiling on a tab paid up to max - 1 pays only the last unit plus its penalty.
    function test_claim_aboveCeilingAfterNearlyFullPayment() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 1_000e6 - 1);
        bytes memory rsig = _signReceipt(signerPk, id, 5_000e6);
        vm.warp(T0 + 2 days);
        uint256 before = usdc.balanceOf(provider);
        vm.prank(provider);
        tw.claim(id, 5_000e6, rsig);
        assertEq(usdc.balanceOf(provider) - before, 2, "1 + ceil(0.01)");
    }

    function test_claim_revertsNothingDue() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 300e6);
        vm.warp(T0 + 2 days);
        bytes memory equal = _signReceipt(signerPk, id, 300e6);
        vm.prank(provider);
        vm.expectRevert(E.NothingDue.selector);
        tw.claim(id, 300e6, equal);
        bytes memory less = _signReceipt(signerPk, id, 100e6);
        vm.prank(provider);
        vm.expectRevert(E.NothingDue.selector);
        tw.claim(id, 100e6, less);
        bytes memory zero = _signReceipt(signerPk, id, 0);
        vm.prank(provider);
        vm.expectRevert(E.NothingDue.selector);
        tw.claim(id, 0, zero);
    }

    function test_claim_revertsNotProviderOrNotOpen() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, 10e6);
        vm.warp(T0 + 2 days);
        vm.prank(stranger);
        vm.expectRevert(E.NotProvider.selector);
        tw.claim(id, 10e6, rsig);
        vm.prank(operator);
        vm.expectRevert(E.NotProvider.selector);
        tw.claim(id, 10e6, rsig);
        vm.prank(provider);
        tw.claim(id, 10e6, rsig);
        vm.prank(provider);
        vm.expectRevert(E.TabNotOpen.selector);
        tw.claim(id, 10e6, rsig);
    }

    /// F3 / I9: a payout that reverts leaves the tab Open and all accounting unchanged; after the window anyone
    /// expires it and the reservation returns to the bond.
    function test_claim_blacklistedProviderLeavesTabOpen() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, id, 500e6);
        vm.warp(T0 + 2 days);
        usdc.blacklist(provider);
        Bond memory before = tw.getBond(bondId);
        vm.prank(provider);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        tw.claim(id, 500e6, rsig);
        Bond memory afterB = tw.getBond(bondId);
        assertEq(uint8(_status(id)), uint8(TabStatus.Open));
        assertEq(afterB.total, before.total);
        assertEq(afterB.reserved, before.reserved);
        assertEq(afterB.tabsClaimed, 0);
        vm.warp(T0 + 1 days + 24 hours + 7 days);
        vm.prank(stranger);
        tw.expire(id);
        assertEq(tw.getBond(bondId).reserved, 0);
    }

    // ================================================================= expire

    function test_expire() public {
        bytes32 id = _openTab(bondId, provider, 1_000e6, 1 days);
        _pay(payer, id, 100e6);
        uint256 endsAt = T0 + 1 days + 24 hours + 7 days;
        vm.warp(endsAt - 1);
        vm.prank(stranger);
        vm.expectRevert(E.TooEarly.selector);
        tw.expire(id);
        vm.warp(endsAt);
        uint256 treasBefore = usdc.balanceOf(treasury);
        vm.expectEmit(true, false, false, false, address(tw));
        emit TabExpired(id);
        vm.prank(stranger);
        tw.expire(id);
        Tab memory tab = tw.getTab(id);
        assertEq(uint8(tab.status), uint8(TabStatus.Expired));
        assertEq(tab.reservation, 0);
        assertEq(tw.getBond(bondId).reserved, 0);
        assertEq(tw.getBond(bondId).total, 10_000e6);
        assertEq(tw.openByProvider(bondId, provider), 0);
        assertEq(usdc.balanceOf(treasury), treasBefore, "G2");
        assertEq(tw.feesAccrued(), 0.2e6, "G2: only the pay's fee");
        vm.expectRevert(E.TabNotOpen.selector);
        tw.expire(id);
    }

    /// B3: a tab at the longest possible term is expirable 98 days after registration.
    function test_expire_maxTermBound() public {
        Caps memory c = _caps();
        c.maxTerm = 90 days;
        vm.prank(operator);
        tw.setCaps(bondId, c);
        bytes32 id = _openTab(bondId, provider, 1_000e6, 90 days);
        vm.warp(T0 + 98 days);
        tw.expire(id);
        assertEq(uint8(_status(id)), uint8(TabStatus.Expired));
    }

    /// B1: terminal states never change.
    function test_terminalStatesAreFinal() public {
        bytes32 settled = _openTab(bondId, provider, 10e6, 1 days);
        _pay(payer, settled, 10e6);
        bytes32 released = _openTab(bondId, provider, 10e6, 1 days);
        vm.prank(provider);
        tw.release(released);
        bytes32 claimed = _openTab(bondId, provider, 10e6, 1 days);
        bytes32 expired = _openTab(bondId, provider, 10e6, 1 days);
        bytes memory rsig = _signReceipt(signerPk, claimed, 5e6);
        vm.warp(T0 + 2 days);
        vm.prank(provider);
        tw.claim(claimed, 5e6, rsig);
        vm.warp(T0 + 9 days);
        tw.expire(expired);

        bytes32[4] memory ids = [settled, released, claimed, expired];
        for (uint256 i = 0; i < 4; i++) {
            TabStatus s = _status(ids[i]);
            vm.prank(payer);
            vm.expectRevert(E.TabNotOpen.selector);
            tw.pay(ids[i], 1);
            vm.prank(provider);
            vm.expectRevert(E.TabNotOpen.selector);
            tw.release(ids[i]);
            vm.prank(provider);
            vm.expectRevert(E.TabNotOpen.selector);
            tw.claim(ids[i], 5e6, rsig);
            vm.expectRevert(E.TabNotOpen.selector);
            tw.expire(ids[i]);
            assertEq(uint8(_status(ids[i])), uint8(s));
        }
        assertEq(tw.getBond(bondId).reserved, 0);
    }
}
