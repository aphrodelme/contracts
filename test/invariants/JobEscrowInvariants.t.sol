// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {AphrodelJobEscrow, IUSDG3009} from "../../src/jobs/AphrodelJobEscrow.sol";
import {IIdentityRegistry} from "../../src/interfaces/IExternal.sol";
import {DevUSDG} from "../mocks/DevUSDG.sol";
import {MockIdentityRegistry} from "../mocks/Mocks.sol";

/// @notice Random job lifecycles across three clients and three agents (contracts/src/jobs/JOB-ESCROW.md, I1-I6). Ghost totals record
///         what each party received; flags record any illegal observation and must stay false.
contract JobEscrowHandler is Test {
    AphrodelJobEscrow public esc;
    DevUSDG public usdg;
    MockIdentityRegistry public reg;
    address public treasury;
    address public arbiter = address(0xA4B1);

    address[3] public clients;
    uint256[3] public agentIds;
    address[3] public agentWallets;
    bytes32[] public jobIds;
    uint256 internal saltN;

    // ghosts
    uint256 public ghostFunded; // sum of amounts opened
    uint256 public ghostFinalAmount; // sum of amounts of jobs in a final state
    uint256 public ghostPaidOut; // sum of all transfers out of escrow, to anyone, plus owed credited
    uint256 public ghostAgentGross; // agent shares (before fee) of released and resolved jobs
    mapping(bytes32 => uint8) public lastStatus;
    mapping(bytes32 => bool) public everFinal;

    bool public flagFinalChanged; // I3
    bool public flagArbiterOutOfBounds; // I5
    bool public flagWrongRecipient; // I6

    constructor(AphrodelJobEscrow esc_, DevUSDG usdg_, MockIdentityRegistry reg_, address treasury_) {
        esc = esc_;
        usdg = usdg_;
        reg = reg_;
        treasury = treasury_;
        for (uint256 i; i < 3; i++) {
            clients[i] = address(uint160(0xC100 + i));
            agentWallets[i] = address(uint160(0xA600 + i));
            address owner = address(uint160(0x0E00 + i));
            vm.prank(owner);
            agentIds[i] = reg.register(owner);
            vm.prank(owner);
            reg.setAgentWallet(agentIds[i], agentWallets[i]);
            usdg_.mint(clients[i], 1_000_000e6);
            vm.prank(clients[i]);
            usdg_.approve(address(esc_), type(uint256).max);
        }
    }

    function jobCount() external view returns (uint256) {
        return jobIds.length;
    }

    function _pick(uint256 seed) internal view returns (bytes32 id, AphrodelJobEscrow.Job memory j) {
        if (jobIds.length == 0) return (bytes32(0), j);
        id = jobIds[seed % jobIds.length];
        j = esc.getJob(id);
    }

    function _outSnapshot() internal view returns (uint256) {
        uint256 s = usdg.balanceOf(treasury) + esc.totalOwed();
        for (uint256 i; i < 3; i++) s += usdg.balanceOf(clients[i]) + usdg.balanceOf(agentWallets[i]);
        return s;
    }

    function _track(bytes32 id, uint256 outBefore) internal {
        AphrodelJobEscrow.Job memory j = esc.getJob(id);
        uint8 st = uint8(j.status);
        if (everFinal[id] && st != lastStatus[id]) flagFinalChanged = true;
        if (st >= uint8(AphrodelJobEscrow.Status.Released) && !everFinal[id]) {
            everFinal[id] = true;
            ghostFinalAmount += j.amount;
        }
        lastStatus[id] = st;
        ghostPaidOut += _outSnapshot() - outBefore;
    }

    // ------------------------------------------------------------------ actions

    function open(uint256 c, uint256 a, uint128 amount, bool withArbiter) external {
        c = c % 3;
        amount = uint128(bound(amount, 1, 50_000e6));
        AphrodelJobEscrow.Terms memory t = AphrodelJobEscrow.Terms({
            agentId: agentIds[a % 3],
            amount: amount,
            deadline: uint40(block.timestamp + 2 days),
            reviewWindow: 1 days,
            arbiter: withArbiter ? arbiter : address(0),
            termsHash: keccak256(abi.encode(saltN)),
            salt: bytes32(++saltN)
        });
        vm.prank(clients[c]);
        bytes32 id = esc.open(t);
        jobIds.push(id);
        ghostFunded += amount;
        lastStatus[id] = uint8(AphrodelJobEscrow.Status.Open);
    }

    function deliver(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Open || block.timestamp > j.deadline) return;
        uint256 i = _agentIndex(j.agentId);
        uint256 before = _outSnapshot();
        vm.prank(agentWallets[i]);
        esc.deliver(id, keccak256(abi.encode(id)), "");
        _track(id, before);
    }

    function accept(uint256 seed, uint8 rating) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Delivered) return;
        uint256 i = _agentIndex(j.agentId);
        uint256 walletBefore = usdg.balanceOf(agentWallets[i]);
        uint256 before = _outSnapshot();
        vm.prank(j.client);
        esc.accept(id, uint8(bound(rating, 1, 5)));
        ghostAgentGross += j.amount;
        if (usdg.balanceOf(agentWallets[i]) <= walletBefore) flagWrongRecipient = true;
        _track(id, before);
    }

    function release(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Delivered || block.timestamp <= uint256(j.deliveredAt) + j.reviewWindow) return;
        uint256 before = _outSnapshot();
        esc.releaseAfterReview(id);
        ghostAgentGross += j.amount;
        _track(id, before);
    }

    function decline(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Open) return;
        uint256 clientBefore = usdg.balanceOf(j.client);
        uint256 before = _outSnapshot();
        vm.prank(agentWallets[_agentIndex(j.agentId)]);
        esc.decline(id);
        if (usdg.balanceOf(j.client) != clientBefore + j.amount) flagWrongRecipient = true;
        _track(id, before);
    }

    function refund(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Open || block.timestamp <= j.deadline) return;
        uint256 clientBefore = usdg.balanceOf(j.client);
        uint256 before = _outSnapshot();
        esc.refundExpired(id);
        if (usdg.balanceOf(j.client) != clientBefore + j.amount) flagWrongRecipient = true;
        _track(id, before);
    }

    function dispute(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Delivered || j.arbiter == address(0)) return;
        if (block.timestamp > uint256(j.deliveredAt) + j.reviewWindow) return;
        uint256 before = _outSnapshot();
        vm.prank(j.client);
        esc.dispute(id);
        _track(id, before);
    }

    function resolve(uint256 seed, uint16 share) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0)) return;
        share = uint16(bound(share, 0, 10_000));
        bool allowed = j.status == AphrodelJobEscrow.Status.Disputed && block.timestamp <= uint256(j.disputedAt) + esc.ARBITER_WINDOW();
        uint256 before = _outSnapshot();
        vm.prank(arbiter);
        try esc.resolve(id, share) {
            if (!allowed) flagArbiterOutOfBounds = true;
            ghostAgentGross += (uint256(j.amount) * share) / 10_000;
        } catch {
            if (allowed) flagArbiterOutOfBounds = true;
        }
        if (usdg.balanceOf(arbiter) != 0) flagArbiterOutOfBounds = true;
        _track(id, before);
    }

    function resolveLapsed(uint256 seed) external {
        (bytes32 id, AphrodelJobEscrow.Job memory j) = _pick(seed);
        if (id == bytes32(0) || j.status != AphrodelJobEscrow.Status.Disputed || block.timestamp <= uint256(j.disputedAt) + esc.ARBITER_WINDOW()) return;
        uint256 before = _outSnapshot();
        esc.resolveLapsed(id);
        ghostAgentGross += (uint256(j.amount) * 5_000) / 10_000;
        _track(id, before);
    }

    /// @notice A stranger tries every state change on a random job; none may succeed.
    function strangerPokes(uint256 seed, uint16 share) external {
        (bytes32 id,) = _pick(seed);
        if (id == bytes32(0)) return;
        address s = address(0xBAD);
        uint256 before = _outSnapshot();
        vm.startPrank(s);
        try esc.deliver(id, keccak256("x"), "") { flagWrongRecipient = true; } catch {}
        try esc.accept(id, 5) { flagWrongRecipient = true; } catch {}
        try esc.dispute(id) { flagWrongRecipient = true; } catch {}
        try esc.resolve(id, share) { flagArbiterOutOfBounds = true; } catch {}
        try esc.decline(id) { flagWrongRecipient = true; } catch {}
        vm.stopPrank();
        if (_outSnapshot() != before) flagWrongRecipient = true;
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    function _agentIndex(uint256 agentId) internal view returns (uint256) {
        for (uint256 i; i < 3; i++) if (agentIds[i] == agentId) return i;
        revert("unknown agent");
    }
}

contract JobEscrowInvariants is StdInvariant, Test {
    AphrodelJobEscrow esc;
    DevUSDG usdg;
    JobEscrowHandler h;
    address treasury = address(0x7EA5);

    function setUp() public {
        vm.warp(1_800_000_000);
        // the handler mints in its constructor, so it is the token's owner: predict its address first
        address handlerAt = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        usdg = new DevUSDG(handlerAt);
        MockIdentityRegistry reg = new MockIdentityRegistry();
        esc = new AphrodelJobEscrow(IUSDG3009(address(usdg)), IIdentityRegistry(address(reg)), treasury);
        h = new JobEscrowHandler(esc, usdg, reg, treasury);
        require(address(h) == handlerAt, "handler address");
        targetContract(address(h));
    }

    function _liveAmount() internal view returns (uint256 s) {
        uint256 n = h.jobCount();
        for (uint256 i; i < n; i++) {
            AphrodelJobEscrow.Job memory j = esc.getJob(h.jobIds(i));
            if (j.status == AphrodelJobEscrow.Status.Open || j.status == AphrodelJobEscrow.Status.Delivered || j.status == AphrodelJobEscrow.Status.Disputed) s += j.amount;
        }
    }

    /// I1: the escrow holds every live job's amount and everything owed.
    function invariant_I1_solvent() public view {
        assertGe(usdg.balanceOf(address(esc)), _liveAmount() + esc.totalOwed());
    }

    /// I2: final jobs paid out exactly their amounts, no more and no less.
    function invariant_I2_conserved() public view {
        assertEq(h.ghostPaidOut(), h.ghostFinalAmount());
        assertEq(usdg.balanceOf(address(esc)) - esc.totalOwed(), h.ghostFunded() - h.ghostFinalAmount());
    }

    /// I3: a final state never changes.
    function invariant_I3_final() public view {
        assertFalse(h.flagFinalChanged());
    }

    /// I4: the treasury holds at most 0.2% of the agent shares paid out.
    function invariant_I4_fee_bound() public view {
        assertLe(usdg.balanceOf(treasury) * 10_000, h.ghostAgentGross() * 20);
    }

    /// I5 and I6: the arbiter acts only inside its bounds; strangers move nothing; refunds reach the client.
    function invariant_I5_I6_bounds() public view {
        assertFalse(h.flagArbiterOutOfBounds());
        assertFalse(h.flagWrongRecipient());
    }
}
