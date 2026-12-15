// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

import {AphrodelTabs} from "../../../src/tabs/AphrodelTabs.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab} from "../../../src/tabs/AphrodelTabsTypes.sol";
import {MockIdentityRegistry} from "../mocks/MockIdentityRegistry.sol";
import {MockUSDC} from "../mocks/MockUSDC.sol";

/// @notice Bounded actions for the invariant campaign and the deterministic deep run (09 test plan 2 and 3).
/// Every action predicts its own outcome from a model of the spec (08 §6) and records a violation when the contract
/// disagrees: a call that succeeds where the model says it must fail (a missing check), a call that fails where the
/// model says it must succeed (a wrong check), or money that moves by a different amount than the model.
/// Ghost totals feed A9; status edges are checked on every touched tab (B1) and all tabs are re-scanned by the checks.
contract AphrodelTabsHandler is CommonBase, StdUtils {
    uint256 internal constant GRACE = 24 hours;
    uint256 internal constant CLAIM_WINDOW = 7 days;
    uint256 internal constant COOLDOWN = 24 hours;

    AphrodelTabs public immutable tw;
    MockUSDC public immutable usdc;
    MockIdentityRegistry public immutable reg;
    address public immutable owner;

    address[] public operators; // operators[i] owns agent i + 1
    address[] public providers;
    address[] public payers;
    address[] public treasuries;
    uint256[] public signerPks;
    address public stranger;

    uint256 public clock;

    uint256[] public bondIds;
    bytes32[] public tabIds;
    bytes32[] public openList;
    mapping(bytes32 => uint256) internal openIndex; // index + 1 in openList

    mapping(uint256 => uint256) public bondSignerPk; // 0 when revoked
    mapping(uint256 => uint256) public nextNonce;
    mapping(bytes32 => uint256) public tabSignerPk;
    mapping(bytes32 => uint128) public receipt; // latest cumulative the agent signed
    mapping(bytes32 => TabStatus) public lastStatus;
    mapping(bytes32 => uint256) public openedAt;
    mapping(address => bool) public blacklisted;

    // ghosts
    uint256 public ghostDeposits;
    uint256 public ghostWithdrawals;
    uint256 public ghostClaims;
    uint256 public ghostDirect;
    uint256 public ghostFees;
    uint256 public ghostSwept;
    uint256[6] public entered; // tabs that entered each status
    mapping(bytes32 => uint256) public okCalls;
    mapping(bytes32 => uint256) public failedCalls;

    uint256 public violations;
    string public firstViolation;

    // per-step expectations (set by an action body, read by the step modifier)
    enum Kind {
        Neutral,
        Deposit,
        Withdraw,
        Claim,
        Pay,
        Direct,
        Sweep
    }

    uint256 internal expDelta;
    uint256 internal expFee;

    constructor(AphrodelTabs tw_, MockUSDC usdc_, MockIdentityRegistry reg_, address owner_, address treasury_) {
        tw = tw_;
        usdc = usdc_;
        reg = reg_;
        owner = owner_;
        clock = block.timestamp;
        treasuries.push(treasury_);
        treasuries.push(address(0x7EA5));
        treasuries.push(address(0x7EA6));
        stranger = address(0x5757);
        for (uint256 i = 0; i < 3; i++) {
            address op = address(uint160(0x0900 + i));
            operators.push(op);
            reg.setAgent(i + 1, op, op);
            _approve(op);
        }
        for (uint256 i = 0; i < 4; i++) {
            providers.push(address(uint160(0x0A00 + i)));
        }
        for (uint256 i = 0; i < 3; i++) {
            address p = address(uint160(0x0B00 + i));
            payers.push(p);
            _approve(p);
        }
        _approve(stranger);
        for (uint256 i = 0; i < 5; i++) {
            signerPks.push(0x5160 + i);
        }
    }

    // ================================================================= step bookkeeping

    modifier step(Kind k, bytes32 name) {
        vm.warp(clock);
        uint256 totBefore = _sumTotal();
        uint256 treasBefore = _treasuryBalance();
        uint256 balBefore = usdc.balanceOf(address(tw));
        uint256 feesBefore = tw.feesAccrued();
        expDelta = 0;
        expFee = 0;
        _;
        uint256 totAfter = _sumTotal();
        uint256 treasAfter = _treasuryBalance();
        uint256 balAfter = usdc.balanceOf(address(tw));
        uint256 feesAfter = tw.feesAccrued();
        // A10 / A8 / G2: collateral and fees move only where and by what the model says
        if (k == Kind.Neutral || k == Kind.Pay || k == Kind.Direct || k == Kind.Sweep) {
            if (totAfter != totBefore) _violate("A10: total changed outside deposit, withdraw or claim");
        }
        if (k == Kind.Deposit && totAfter != totBefore + expDelta) _violate("deposit moved a different amount");
        if ((k == Kind.Withdraw || k == Kind.Claim) && totAfter + expDelta != totBefore) {
            _violate("A10: withdraw or claim moved a different amount");
        }
        if (k == Kind.Pay) {
            // D1: the fee accrues in the contract; the treasury is not touched by pay
            if (feesAfter != feesBefore + expFee) _violate("A8: accrued fee differs from floor(amount * 20 / 10000)");
            if (balAfter != balBefore + expFee) _violate("A8: contract balance moved by other than the fee in pay");
            if (treasAfter != treasBefore) _violate("D1: pay touched the treasury");
        } else if (k == Kind.Sweep) {
            if (treasAfter != treasBefore + expDelta) _violate("sweep sent a different amount to the treasury");
            if (balAfter + expDelta != balBefore) _violate("sweep moved a different amount out of the contract");
            if (expDelta > 0 && feesAfter != 0) _violate("sweep left fees accrued");
            if (expDelta == 0 && feesAfter != feesBefore) _violate("failed sweep changed accrued fees");
        } else {
            if (treasAfter != treasBefore) _violate("G2: treasury earned outside pay and sweep");
            if (feesAfter != feesBefore) _violate("G2: fees accrued outside pay");
        }
        if (k == Kind.Direct) {
            if (balAfter != balBefore + expDelta) _violate("direct transfer accounting");
        } else if (k == Kind.Neutral) {
            if (balAfter != balBefore) _violate("contract balance changed in a neutral step");
        }
        name;
    }

    // ================================================================= operator actions

    function openBond(uint256 opSeed, uint256 pkSeed, uint256 amountSeed, uint256 capsSeed, uint256 mode)
        external
        step(Kind.Deposit, "openBond")
    {
        uint256 i = opSeed % operators.length;
        address op = operators[i];
        uint256 pk = signerPks[pkSeed % signerPks.length];
        uint128 amount = uint128(_bound(amountSeed, 0, 20_000e6));
        Caps memory c = _capsFrom(capsSeed);
        usdc.mint(op, amount);
        bool hostile = mode % 8 == 0;
        address caller = hostile ? stranger : op;
        if (hostile) usdc.mint(stranger, amount);
        bool ownsIdentity = !hostile && reg.ownerOf(i + 1) == op;
        vm.prank(caller);
        try tw.openBond(i + 1, vm.addr(pk), c, amount) returns (uint256 id) {
            if (!ownsIdentity) _violate("C6: openBond by a non-owner succeeded");
            bondIds.push(id);
            bondSignerPk[id] = pk;
            nextNonce[id] = 1;
            ghostDeposits += amount;
            expDelta = amount;
            okCalls["openBond"]++;
        } catch {
            if (ownsIdentity) _violate("openBond by the identity owner reverted");
            failedCalls["openBond"]++;
        }
    }

    function deposit(uint256 seed, uint256 amountSeed) external step(Kind.Deposit, "deposit") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        address who = payers[amountSeed % payers.length];
        uint128 amount = uint128(_bound(amountSeed, 1, 5_000e6));
        usdc.mint(who, amount);
        vm.prank(who);
        try tw.deposit(id, amount) {
            ghostDeposits += amount;
            expDelta = amount;
            okCalls["deposit"]++;
        } catch {
            _violate("deposit reverted");
        }
    }

    function requestWithdraw(uint256 seed, uint256 amountSeed) external step(Kind.Neutral, "requestWithdraw") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        Bond memory b = tw.getBond(id);
        uint256 freeNow = b.total - b.reserved - b.pendingWithdraw;
        uint128 amount;
        if (amountSeed % 5 == 0) amount = uint128(freeNow + 1);
        else amount = uint128(_bound(amountSeed, 1, freeNow == 0 ? 1 : freeNow));
        bool expected = b.pendingWithdraw == 0 && amount > 0 && amount <= freeNow;
        vm.prank(b.operator);
        try tw.requestWithdraw(id, amount) {
            if (!expected) _violate("requestWithdraw succeeded against the model (A3)");
            okCalls["requestWithdraw"]++;
        } catch {
            if (expected) _violate("requestWithdraw reverted against the model");
            failedCalls["requestWithdraw"]++;
        }
    }

    function cancelWithdraw(uint256 seed) external step(Kind.Neutral, "cancelWithdraw") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        Bond memory b = tw.getBond(id);
        vm.prank(b.operator);
        try tw.cancelWithdraw(id) {
            if (b.pendingWithdraw == 0) _violate("cancelWithdraw without a request succeeded");
            okCalls["cancelWithdraw"]++;
        } catch {
            if (b.pendingWithdraw != 0) _violate("cancelWithdraw reverted against the model");
            failedCalls["cancelWithdraw"]++;
        }
    }

    function completeWithdraw(uint256 seed, uint256 warpSeed) external step(Kind.Withdraw, "completeWithdraw") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[(seed % bondIds.length + _pendingOffset(seed)) % bondIds.length];
        Bond memory b = tw.getBond(id);
        if (b.pendingWithdraw > 0 && clock < b.withdrawReadyAt && warpSeed % 2 == 0) {
            clock = b.withdrawReadyAt;
            vm.warp(clock);
        }
        bool expected = b.pendingWithdraw > 0 && clock >= b.withdrawReadyAt;
        uint256 opBefore = usdc.balanceOf(b.operator);
        vm.prank(b.operator);
        try tw.completeWithdraw(id) {
            if (!expected) _violate("completeWithdraw succeeded against the model");
            if (usdc.balanceOf(b.operator) != opBefore + b.pendingWithdraw) _violate("withdraw paid a different amount");
            ghostWithdrawals += b.pendingWithdraw;
            expDelta = b.pendingWithdraw;
            okCalls["completeWithdraw"]++;
        } catch {
            // B4: a request past its cooldown always completes
            if (expected) _violate("B4: completeWithdraw after the cooldown reverted");
            failedCalls["completeWithdraw"]++;
        }
    }

    function setSigner(uint256 seed, uint256 pkSeed) external step(Kind.Neutral, "setSigner") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        uint256 pk = signerPks[pkSeed % signerPks.length];
        vm.prank(tw.getBond(id).operator);
        try tw.setSigner(id, vm.addr(pk)) {
            bondSignerPk[id] = pk;
            okCalls["setSigner"]++;
        } catch {
            _violate("setSigner reverted");
        }
    }

    function revokeSigner(uint256 seed) external step(Kind.Neutral, "revokeSigner") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        vm.prank(tw.getBond(id).operator);
        try tw.revokeSigner(id) {
            bondSignerPk[id] = 0;
            okCalls["revokeSigner"]++;
        } catch {
            _violate("revokeSigner reverted");
        }
    }

    function setCaps(uint256 seed, uint256 capsSeed) external step(Kind.Neutral, "setCaps") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        Caps memory c = _capsFrom(capsSeed);
        vm.prank(tw.getBond(id).operator);
        try tw.setCaps(id, c) {
            okCalls["setCaps"]++;
        } catch {
            _violate("setCaps with valid caps reverted");
        }
    }

    function setAllowed(uint256 seed, uint256 provSeed, bool flag) external step(Kind.Neutral, "setAllowed") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        vm.prank(tw.getBond(id).operator);
        try tw.setAllowed(id, providers[provSeed % providers.length], flag) {
            okCalls["setAllowed"]++;
        } catch {
            _violate("setAllowed reverted");
        }
    }

    // ================================================================= provider actions

    struct OpenArgs {
        uint256 id;
        address prov;
        uint256 mode;
        uint256 pk;
        bool expected;
    }

    /// modes: 0..6 valid signature from the current signer; 7 wrong key; 8 stale epoch; 9 replayed nonce.
    function openTab(uint256 seed, uint256 provSeed, uint256 maxSeed, uint256 termSeed, uint256 mode)
        external
        step(Kind.Neutral, "openTab")
    {
        if (bondIds.length == 0) return;
        OpenArgs memory a;
        a.id = bondIds[seed % bondIds.length];
        a.prov = providers[provSeed % providers.length];
        a.mode = mode % 10;
        Bond memory b = tw.getBond(a.id);

        OpenTab memory t;
        t.bondId = a.id;
        t.provider = a.prov;
        uint256 room = tw.maxNewTabNow(a.id, a.prov);
        if (room > 0 && maxSeed % 6 != 0) t.max = uint128(_bound(maxSeed, 1, room));
        else t.max = uint128(_bound(maxSeed, 0, uint256(b.caps.maxPerTab) + 10));
        uint256 term = termSeed % 17 == 0
            ? uint256(b.caps.maxTerm) + 1
            : _bound(termSeed, 1 hours, b.caps.maxTerm < 3 days ? b.caps.maxTerm : 3 days);
        t.dueAt = uint64(clock + term);
        t.signerEpoch = b.signerEpoch;
        t.deadline = uint64(clock + 1 hours);
        t.nonce = nextNonce[a.id];

        a.pk = bondSignerPk[a.id];
        bool validSig = a.pk != 0;
        if (a.mode == 7) {
            a.pk = signerPks[(seed % signerPks.length + 1) % signerPks.length];
            if (a.pk == bondSignerPk[a.id]) a.pk = 0xBAD;
            validSig = false;
        } else if (a.mode == 8) {
            if (b.signerEpoch == 1) {
                a.mode = 0;
            } else {
                t.signerEpoch = b.signerEpoch - 1;
                validSig = false;
            }
        } else if (a.mode == 9) {
            if (nextNonce[a.id] == 1) {
                a.mode = 0;
            } else {
                t.nonce = _bound(seed, 1, nextNonce[a.id] - 1);
                validSig = false;
            }
        }
        if (a.pk == 0) a.pk = signerPks[0]; // revoked: sign with any key, must fail on SignerRevoked
        bytes memory sig = _sign(a.pk, tw.hashOpenTab(t));

        a.expected = validSig && _openTabFits(b, t);
        vm.prank(a.prov);
        try tw.openTab(t, sig) returns (bytes32 tabId) {
            if (!a.expected) _violate("openTab succeeded against the model (C1, C2, C3 or D1 to D5)");
            nextNonce[a.id] = t.nonce + 1;
            tabIds.push(tabId);
            tabSignerPk[tabId] = bondSignerPk[a.id];
            openedAt[tabId] = clock;
            // half the time the agent uses part of the tab at once (a signed receipt the provider holds)
            if (termSeed % 2 == 0) receipt[tabId] = uint128(_bound(maxSeed >> 8, 1, t.max));
            _touch(tabId);
            okCalls["openTab"]++;
        } catch {
            if (a.expected) _violate("openTab reverted against the model");
            failedCalls["openTab"]++;
        }
    }

    function release(uint256 seed) external step(Kind.Neutral, "release") {
        (bool found, bytes32 id) = _pickOpen(seed, false);
        if (!found) return;
        Tab memory tab = tw.getTab(id);
        vm.prank(tab.provider);
        try tw.release(id) {
            TabStatus want = tab.paid > 0 ? TabStatus.Settled : TabStatus.Released;
            if (tw.getTab(id).status != want) _violate("release set the wrong status");
            _touch(id);
            okCalls["release"]++;
        } catch {
            _violate("release by the provider reverted");
        }
    }

    /// modes: 0..6 latest receipt; 7 forged by another key; 8 stale receipt; 9 above the ceiling (pays the ceiling, D2).
    function claim(uint256 seed, uint256 mode, uint256 warpSeed) external step(Kind.Claim, "claim") {
        (bool found, bytes32 id) = _pickOpen(seed, true);
        if (!found) return;
        Tab memory tab = tw.getTab(id);
        uint256 opensAt = uint256(tab.dueAt) + GRACE;
        if (clock < opensAt && warpSeed % 10 < 8) {
            clock = opensAt + _bound(warpSeed, 0, CLAIM_WINDOW - 1);
            vm.warp(clock);
        }
        mode = mode % 10;
        uint128 cumulative = receipt[id];
        uint256 pk = tabSignerPk[id];
        bool validKey = true;
        if (mode == 7) {
            pk = pk == signerPks[0] ? signerPks[1] : signerPks[0];
            validKey = false;
        } else if (mode == 8) {
            cumulative = cumulative / 2;
        } else if (mode == 9) {
            cumulative = tab.max + uint128(_bound(warpSeed, 1, 1e15));
        }
        bytes memory sig = _sign(pk, tw.hashReceipt(id, cumulative));
        bool inWindow = clock >= opensAt && clock < opensAt + CLAIM_WINDOW;
        uint128 owed = cumulative > tab.max ? tab.max : cumulative; // C4 / D2
        bool expected = inWindow && validKey && owed > tab.paid && !blacklisted[tab.provider];

        uint256 provBefore = usdc.balanceOf(tab.provider);
        vm.prank(tab.provider);
        try tw.claim(id, cumulative, sig) {
            if (!expected) _violate("claim succeeded against the model (B2 or C4)");
            uint256 due = owed - tab.paid;
            uint256 payout = due + (due * 100 + 9_999) / 10_000;
            if (usdc.balanceOf(tab.provider) != provBefore + payout) _violate("A7: claim paid a different amount");
            if (payout > tab.reservation) _violate("A7: claim paid more than the reservation");
            ghostClaims += payout;
            expDelta = payout;
            _touch(id);
            okCalls["claim"]++;
        } catch {
            if (expected) _violate("claim reverted against the model");
            failedCalls["claim"]++;
        }
    }

    function expire(uint256 seed, uint256 warpSeed) external step(Kind.Neutral, "expire") {
        (bool found, bytes32 id) = _pickOpen(seed, false);
        if (!found) return;
        Tab memory tab = tw.getTab(id);
        uint256 endsAt = uint256(tab.dueAt) + GRACE + CLAIM_WINDOW;
        if (clock < endsAt && warpSeed % 3 == 0) {
            clock = endsAt + warpSeed % 2 hours;
            vm.warp(clock);
        }
        bool expected = clock >= endsAt;
        vm.prank(stranger);
        try tw.expire(id) {
            if (!expected) _violate("B2: expire before the claim window closed");
            _touch(id);
            okCalls["expire"]++;
        } catch {
            if (expected) _violate("expire after the window reverted");
            failedCalls["expire"]++;
        }
    }

    // ================================================================= payer and agent actions

    function pay(uint256 seed, uint256 amountSeed, uint256 payerSeed) external step(Kind.Pay, "pay") {
        (bool found, bytes32 id) = _pickOpen(seed, false);
        if (!found) return;
        Tab memory tab = tw.getTab(id);
        uint128 remaining = tab.max - tab.paid;
        uint128 amount = amountSeed % 3 == 0 ? remaining : uint128(_bound(amountSeed, 1, remaining));
        address who = payers[payerSeed % payers.length];
        uint256 fee = uint256(amount) * 20 / 10_000;
        usdc.mint(who, uint256(amount) + fee);
        uint256 payerBefore = usdc.balanceOf(who);
        uint256 provBefore = usdc.balanceOf(tab.provider);
        // D1: a frozen treasury does not matter to pay; only a frozen provider does
        bool expected = !blacklisted[tab.provider];
        vm.prank(who);
        try tw.pay(id, amount) {
            if (!expected) _violate("pay to a blacklisted provider succeeded");
            if (usdc.balanceOf(tab.provider) != provBefore + amount) _violate("A8: provider got a different amount");
            if (payerBefore - usdc.balanceOf(who) != uint256(amount) + fee) _violate("A8: payer paid a different amount");
            Tab memory after_ = tw.getTab(id);
            bool full = tab.paid + amount == tab.max;
            if (full != (after_.status == TabStatus.Settled)) _violate("B5: pay closed a tab below its ceiling");
            if (!full && after_.status != TabStatus.Open) _violate("B5: pay left a partly paid tab not Open");
            if (receipt[id] < tab.paid + amount) receipt[id] = tab.paid + amount; // agents receipt what they pay for
            ghostFees += fee;
            expFee = fee;
            _touch(id);
            okCalls["pay"]++;
        } catch {
            if (expected) _violate("pay reverted against the model");
            failedCalls["pay"]++;
        }
    }

    /// The agent uses the service and signs a higher cumulative receipt (off-chain; only the handler's record moves).
    function consume(uint256 seed, uint256 amountSeed) external step(Kind.Neutral, "consume") {
        (bool found, bytes32 id) = _pickOpen(seed, false);
        if (!found) return;
        Tab memory tab = tw.getTab(id);
        uint256 next = uint256(receipt[id]) + _bound(amountSeed, 1, tab.max);
        receipt[id] = uint128(next > tab.max ? tab.max : next);
        okCalls["consume"]++;
    }

    // ================================================================= environment and attackers

    function warp(uint256 secs) external step(Kind.Neutral, "warp") {
        clock += _bound(secs, 1 minutes, 4 days);
        vm.warp(clock);
        okCalls["warp"]++;
    }

    function toggleBlacklist(uint256 provSeed) external step(Kind.Neutral, "toggleBlacklist") {
        address p = providers[provSeed % providers.length];
        if (blacklisted[p]) usdc.unBlacklist(p);
        else usdc.blacklist(p);
        blacklisted[p] = !blacklisted[p];
        okCalls["toggleBlacklist"]++;
    }

    /// Anyone sweeps accrued fees to the current treasury; it fails only with nothing accrued or a frozen treasury.
    function sweepFees(uint256 callerSeed) external step(Kind.Sweep, "sweepFees") {
        uint256 fees = tw.feesAccrued();
        address to = tw.treasury();
        bool expected = fees > 0 && !blacklisted[to];
        uint256 toBefore = usdc.balanceOf(to);
        vm.prank(payers[callerSeed % payers.length]);
        try tw.sweepFees() {
            if (!expected) _violate("sweepFees succeeded against the model");
            if (usdc.balanceOf(to) != toBefore + fees) _violate("sweep paid a different amount");
            ghostSwept += fees;
            expDelta = fees;
            okCalls["sweepFees"]++;
        } catch {
            if (expected) _violate("sweepFees reverted against the model");
            failedCalls["sweepFees"]++;
        }
    }

    /// The token issuer freezes or unfreezes the current treasury.
    function toggleTreasuryBlacklist(uint256) external step(Kind.Neutral, "toggleTreasuryBlacklist") {
        address t = tw.treasury();
        if (blacklisted[t]) usdc.unBlacklist(t);
        else usdc.blacklist(t);
        blacklisted[t] = !blacklisted[t];
        okCalls["toggleTreasuryBlacklist"]++;
    }

    function directTransfer(uint256 amountSeed) external step(Kind.Direct, "directTransfer") {
        uint256 amount = _bound(amountSeed, 1, 1_000e6);
        usdc.mint(stranger, amount);
        vm.prank(stranger);
        usdc.transfer(address(tw), amount);
        ghostDirect += amount;
        expDelta = amount;
        okCalls["directTransfer"]++;
    }

    /// C5 / E1: a stranger and the owner try every operator, provider and identity-gated call; all must revert.
    function attack(uint256 seed) external step(Kind.Neutral, "attack") {
        if (bondIds.length == 0) return;
        uint256 id = bondIds[seed % bondIds.length];
        address[2] memory who = [stranger, owner];
        for (uint256 i = 0; i < 2; i++) {
            if (who[i] == tw.getBond(id).operator) continue;
            vm.startPrank(who[i]);
            if (_ok(abi.encodeCall(AphrodelTabs.requestWithdraw, (id, 1)))) _violate("C5: requestWithdraw by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.cancelWithdraw, (id)))) _violate("C5: cancelWithdraw by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.completeWithdraw, (id)))) _violate("C5: completeWithdraw by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.setSigner, (id, who[i])))) _violate("C5: setSigner by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.revokeSigner, (id)))) _violate("C5: revokeSigner by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.setCaps, (id, _capsFrom(seed))))) _violate("C5: setCaps by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.setAllowed, (id, who[i], true)))) _violate("C5: setAllowed by non-operator");
            if (_ok(abi.encodeCall(AphrodelTabs.openBond, (1, who[i], _capsFrom(seed), 0)))) {
                _violate("C6: openBond without the identity");
            }
            (bool found, bytes32 tabId) = _pickOpen(seed, false);
            if (found) {
                bytes memory sig = _sign(tabSignerPk[tabId], tw.hashReceipt(tabId, receipt[tabId]));
                if (_ok(abi.encodeCall(AphrodelTabs.release, (tabId)))) _violate("C5: release by non-provider");
                if (_ok(abi.encodeCall(AphrodelTabs.claim, (tabId, receipt[tabId], sig)))) _violate("C5: claim by non-provider");
            }
            vm.stopPrank();
        }
        okCalls["attack"]++;
    }

    // ================================================================= views for the checks

    function bondCount() external view returns (uint256) {
        return bondIds.length;
    }

    function tabCount() external view returns (uint256) {
        return tabIds.length;
    }

    function openCount() external view returns (uint256) {
        return openList.length;
    }

    function providerCount() external view returns (uint256) {
        return providers.length;
    }

    function enteredCount(TabStatus s) external view returns (uint256) {
        return entered[uint8(s)];
    }

    // ================================================================= internals

    function _violate(string memory what) internal {
        if (violations == 0) firstViolation = what;
        violations++;
    }

    /// B1: record the touched tab's new status and check the edge.
    function _touch(bytes32 id) internal {
        TabStatus prev = lastStatus[id];
        TabStatus now_ = tw.getTab(id).status;
        if (prev == now_) return;
        bool legal = (prev == TabStatus.None && now_ == TabStatus.Open) || (prev == TabStatus.Open && now_ != TabStatus.None);
        if (!legal) _violate("B1: illegal status edge");
        lastStatus[id] = now_;
        entered[uint8(now_)]++;
        if (now_ == TabStatus.Open) {
            openList.push(id);
            openIndex[id] = openList.length;
        } else if (prev == TabStatus.Open) {
            uint256 idx = openIndex[id] - 1;
            bytes32 last = openList[openList.length - 1];
            openList[idx] = last;
            openIndex[last] = idx + 1;
            openList.pop();
            delete openIndex[id];
        }
    }

    /// Targeted picker: an Open tab, preferring (when asked) one whose receipt exceeds what was paid.
    function _pickOpen(uint256 seed, bool preferDue) internal view returns (bool, bytes32) {
        uint256 n = openList.length;
        if (n == 0) return (false, bytes32(0));
        uint256 start = seed % n;
        if (preferDue) {
            uint256 limit = n < 32 ? n : 32;
            for (uint256 i = 0; i < limit; i++) {
                bytes32 c = openList[(start + i) % n];
                if (receipt[c] > tw.getTab(c).paid) return (true, c);
            }
        }
        return (true, openList[start]);
    }

    function _pendingOffset(uint256 seed) internal view returns (uint256) {
        uint256 n = bondIds.length;
        for (uint256 i = 0; i < n; i++) {
            if (tw.getBond(bondIds[(seed % n + i) % n]).pendingWithdraw > 0) return i;
        }
        return 0;
    }

    function _openTabFits(Bond memory b, OpenTab memory t) internal view returns (bool) {
        if (bondSignerPk[t.bondId] == 0) return false;
        if (t.max == 0 || t.max > b.caps.maxPerTab) return false;
        if (t.dueAt <= clock || t.dueAt > clock + b.caps.maxTerm) return false;
        if (b.caps.allowlistOnly && !tw.allowed(t.bondId, t.provider)) return false;
        if (uint256(tw.openByProvider(t.bondId, t.provider)) + t.max > b.caps.maxOpenPerProvider) return false;
        uint256 used = b.day == clock / 1 days ? b.newToday : 0;
        if (used + t.max > b.caps.maxNewPerDay) return false;
        uint256 r = uint256(t.max) + (uint256(t.max) * 100 + 9_999) / 10_000;
        return r <= b.total - b.reserved - b.pendingWithdraw;
    }

    function _capsFrom(uint256 seed) internal pure returns (Caps memory c) {
        c.maxPerTab = uint128(_bound(seed, 1e6, 2_000e6));
        c.maxOpenPerProvider = uint128(uint256(c.maxPerTab) * (1 + (seed >> 32) % 3));
        c.maxNewPerDay = uint128(uint256(c.maxPerTab) * (1 + (seed >> 64) % 5));
        c.maxTerm = uint32(_bound(seed >> 96, 1 hours, 30 days));
        c.allowlistOnly = (seed >> 128) % 5 == 0;
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _ok(bytes memory data) internal returns (bool ok) {
        (ok,) = address(tw).call(data);
    }

    function _approve(address who) internal {
        vm.prank(who);
        usdc.approve(address(tw), type(uint256).max);
    }

    function _sumTotal() internal view returns (uint256 s) {
        for (uint256 i = 0; i < bondIds.length; i++) {
            s += tw.getBond(bondIds[i]).total;
        }
    }

    function _treasuryBalance() internal view returns (uint256 s) {
        for (uint256 i = 0; i < treasuries.length; i++) {
            s += usdc.balanceOf(treasuries[i]);
        }
    }
}
