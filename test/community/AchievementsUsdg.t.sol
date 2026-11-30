// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";

import {RewardPool} from "../../src/community/RewardPool.sol";
import {AphAchievements} from "../../src/community/AphAchievements.sol";
import {VerifiedAgentVerifier} from "../../src/community/verifiers/VerifiedAgentVerifier.sol";
import {AlwaysVerifier, MockAttestor, MockIdentity, MockToken} from "./utils/CommunityMocks.sol";

/// @notice The Achievement Board as deployed in USDG-only mode: rewards in a
/// 6-decimal USDG, `MAX_LOCK_BPS` 10,000 (AU-4), the pool's `aph` an address without code (AU-5, AU-I5), and the
/// "Verify your agent" achievement at 2 USDG x 100 through `VerifiedAgentVerifier` (AU-3), one payout per agent (AU-7).
abstract contract UsdgBoardBase is Test {
    uint256 internal constant T0 = 1_800_000_000;
    uint256 internal constant REWARD = 2e6;
    uint32 internal constant SLOTS = 100;
    uint8 internal constant KIND_AGENTS = 5;
    bytes32 internal constant RULES = keccak256("verify-your-agent");
    /// The pool's token label, as on 4663 (AphUnset); stored only, never called.
    address internal constant APH_CA = 0x1608B5C6510E07daEC9602A05f79C3fFa924523d;

    MockToken internal usdg;
    RewardPool internal pool;
    AphAchievements internal ach;
    MockIdentity internal idr;
    MockAttestor internal att;
    VerifiedAgentVerifier internal agentV;

    address internal admin = makeAddr("deployer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public virtual {
        vm.warp(T0);
        assertEq(APH_CA.code.length, 0, "label has no code here");
        usdg = new MockToken();
        address achAt = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        pool = new RewardPool(APH_CA, achAt, admin, 10_000, 48 hours);
        ach = new AphAchievements(address(pool));
        idr = new MockIdentity();
        att = new MockAttestor();
        agentV = new VerifiedAgentVerifier(address(idr), address(att));
        usdg.mint(admin, 1_000_000e6);
        vm.prank(admin);
        usdg.approve(address(pool), type(uint256).max);
    }

    function _fund(uint256 amount) internal {
        vm.prank(admin);
        pool.fund(address(usdg), amount);
    }

    function _verifyAgent() internal returns (uint256 id) {
        vm.prank(admin);
        id = ach.create(address(usdg), REWARD, SLOTS, uint64(block.timestamp + 90 days), KIND_AGENTS, address(agentV), RULES);
    }

    function _agent(uint256 agentId, address owner) internal {
        idr.set(agentId, owner);
        att.set(agentId, true);
    }

    function _claim(address who, uint256 id, uint256 agentId) internal returns (uint256) {
        vm.prank(who);
        return ach.claim(id, abi.encode(agentId));
    }
}

contract AchievementsUsdgTest is UsdgBoardBase {
    function test_usdg_wiring() public view {
        assertEq(pool.aph(), APH_CA);
        assertEq(pool.MAX_LOCK_BPS(), 10_000);
        assertEq(pool.CHECK_WINDOW(), 48 hours);
        assertEq(pool.achievements(), address(ach));
        assertEq(pool.admin(), admin);
    }

    /// AU-4, AU-I4: the whole free balance can be locked by one achievement, and no more.
    function test_full_lock_cap() public {
        _fund(200e6);
        assertEq(pool.lockCap(address(usdg)), 200e6);
        uint256 id = _verifyAgent();
        assertEq(id, 1);
        assertEq(pool.freeBalance(address(usdg)), 0);
        assertEq(pool.lockedBalance(address(usdg)), 200e6);
        assertEq(pool.achievementLocked(address(usdg)), 200e6);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(RewardPool.AboveLockCap.selector, 2e6, 0));
        ach.create(address(usdg), REWARD, 1, uint64(block.timestamp + 1 days), KIND_AGENTS, address(agentV), RULES);
    }

    /// AU-2: an empty pool cannot start an achievement (the owner funds first).
    function test_empty_pool_cannot_create() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(RewardPool.AboveLockCap.selector, 200e6, 0));
        ach.create(address(usdg), REWARD, SLOTS, uint64(block.timestamp + 90 days), KIND_AGENTS, address(agentV), RULES);
    }

    /// AU-I1, AU-I6 on mocks: one payout per agent, whoever owns it now.
    function test_one_payout_per_agent() public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        _agent(7, alice);
        assertEq(_claim(alice, id, 7), REWARD);
        assertEq(usdg.balanceOf(alice), REWARD);
        assertEq(ach.subjectClaimedBy(id, keccak256(abi.encode(uint256(7)))), alice);

        idr.set(7, bob); // the agent changes hands and is verified again by its new owner
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(AphAchievements.SubjectAlreadyClaimed.selector, alice));
        ach.claim(id, abi.encode(uint256(7)));

        _agent(8, bob);
        assertEq(_claim(bob, id, 8), REWARD);

        _agent(9, alice); // a second agent of the same wallet: one payout per wallet as well
        vm.prank(alice);
        vm.expectRevert(AphAchievements.AlreadyClaimed.selector);
        ach.claim(id, abi.encode(uint256(9)));
        assertEq(ach.achievementOf(id).paid, 2);
        assertEq(pool.lockedBalance(address(usdg)), 196e6);
    }

    /// AU-I2: a refused claim marks neither the wallet nor the agent.
    function test_refused_claim_marks_nothing() public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        idr.set(7, alice); // registered, not verified
        vm.prank(alice);
        vm.expectRevert(AphAchievements.ConditionNotMet.selector);
        ach.claim(id, abi.encode(uint256(7)));
        assertFalse(ach.claimed(id, alice));
        assertEq(ach.subjectClaimedBy(id, keccak256(abi.encode(uint256(7)))), address(0));
        vm.prank(bob); // not the owner
        vm.expectRevert(AphAchievements.ConditionNotMet.selector);
        ach.claim(id, abi.encode(uint256(7)));
        att.set(7, true);
        assertEq(_claim(alice, id, 7), REWARD);
    }

    /// Another encoding of the same agent is refused by the verifier, so the subject cannot be dodged.
    function test_other_encodings_refused() public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        _agent(7, alice);
        _claim(alice, id, 7);
        idr.set(7, bob);
        vm.startPrank(bob);
        vm.expectRevert(AphAchievements.ConditionNotMet.selector);
        ach.claim(id, abi.encodePacked(uint256(7), uint8(0)));
        vm.expectRevert(AphAchievements.ConditionNotMet.selector);
        ach.claim(id, abi.encodePacked(uint128(7)));
        vm.expectRevert(AphAchievements.ConditionNotMet.selector);
        ach.claim(id, "");
        vm.stopPrank();
    }

    /// AU-I3: claims with empty data stay limited per wallet only.
    function test_empty_data_not_keyed() public {
        _fund(10e6);
        AlwaysVerifier any = new AlwaysVerifier();
        vm.prank(admin);
        uint256 id = ach.create(address(usdg), 1e6, 3, uint64(block.timestamp + 1 days), 3, address(any), RULES);
        vm.prank(alice);
        ach.claim(id, "");
        vm.prank(bob);
        ach.claim(id, "");
        assertEq(ach.subjectClaimedBy(id, keccak256("")), address(0));
        assertEq(ach.achievementOf(id).paid, 2);
    }

    /// The subject is per achievement: the same agent claims a second achievement.
    function test_subject_scoped_to_achievement() public {
        _fund(400e6);
        uint256 a = _verifyAgent();
        _fund(200e6);
        uint256 b = _verifyAgent();
        _agent(7, alice);
        _claim(alice, a, 7);
        _claim(alice, b, 7);
        assertEq(usdg.balanceOf(alice), 2 * REWARD);
    }

    /// Unclaimed slots return to the free balance at close, never to the admin; books match the balance.
    function test_close_returns_unpaid_slots() public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        _agent(1, alice);
        _agent(2, bob);
        _agent(3, carol);
        _claim(alice, id, 1);
        _claim(bob, id, 2);
        _claim(carol, id, 3);
        vm.warp(block.timestamp + 90 days);
        vm.prank(alice);
        vm.expectRevert(AphAchievements.PastDeadline.selector);
        ach.claim(id, abi.encode(uint256(1)));
        uint256 adminBefore = usdg.balanceOf(admin);
        assertEq(ach.close(id), 97 * REWARD);
        assertEq(usdg.balanceOf(admin), adminBefore);
        assertEq(pool.freeBalance(address(usdg)), 194e6);
        assertEq(pool.lockedBalance(address(usdg)), 0);
        assertEq(usdg.balanceOf(address(pool)), pool.freeBalance(address(usdg)) + pool.lockedBalance(address(usdg)));
        vm.expectRevert(AphAchievements.AlreadyClosed.selector);
        ach.close(id);
    }

    /// Full board: exactly SLOTS agents are paid, the 101st is refused.
    function test_slots_fill_then_full() public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        for (uint256 i = 1; i <= SLOTS; ++i) {
            address w = address(uint160(0x1000 + i));
            _agent(i, w);
            _claim(w, id, i);
        }
        address late = address(0x9999);
        _agent(1000, late);
        vm.prank(late);
        vm.expectRevert(AphAchievements.Full.selector);
        ach.claim(id, abi.encode(uint256(1000)));
        assertEq(pool.lockedBalance(address(usdg)), 0);
        assertEq(usdg.balanceOf(address(pool)), 0);
    }

    /// AU-I5: the pool never calls its `aph` address; `fund` and `sync` work for USDG and ETH.
    function test_pool_never_touches_aph_label() public {
        _fund(5e6);
        usdg.mint(address(pool), 3e6); // sent without fund
        assertEq(pool.sync(address(usdg)), 3e6);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        pool.fund{value: 1 ether}(address(0), 1 ether);
        assertEq(pool.freeBalance(address(usdg)), 8e6);
        assertEq(pool.freeBalance(address(0)), 1 ether);
    }

    function testFuzz_claims_by_agent(uint8 owners, uint256 seed) public {
        _fund(200e6);
        uint256 id = _verifyAgent();
        uint256 n = bound(owners, 1, 40);
        uint256 paid;
        for (uint256 i; i < n; ++i) {
            uint256 agentId = uint256(keccak256(abi.encode(seed, i))) % 12 + 1; // agents repeat across owners
            address w = address(uint160(0x2000 + i));
            _agent(agentId, w);
            bool taken = ach.subjectClaimedBy(id, keccak256(abi.encode(agentId))) != address(0);
            vm.prank(w);
            if (taken) {
                vm.expectRevert();
                ach.claim(id, abi.encode(agentId));
            } else {
                ach.claim(id, abi.encode(agentId));
                ++paid;
            }
        }
        assertEq(ach.achievementOf(id).paid, paid);
        assertLe(paid, 12);
        assertEq(usdg.balanceOf(address(pool)), 200e6 - paid * REWARD);
    }
}

/// @notice Random claims, transfers, re-verifications, funding and closes on the USDG board.
contract UsdgBoardHandler is Test {
    RewardPool public pool;
    AphAchievements public ach;
    MockToken public usdg;
    MockIdentity public idr;
    MockAttestor public att;
    address public verifier;
    address public admin;

    uint256 public now_;
    uint256[] public ids;
    uint256 public ghostIn;
    uint256 public ghostPaid;
    uint256 public nClaims;
    uint256 public nSubjectRefusals;
    uint256 public nCloses;
    uint256 public doublePaid; // a subject paid twice: must stay 0
    mapping(uint256 id => mapping(uint256 agentId => uint256)) public payoutsOf;

    constructor(RewardPool p, AphAchievements a, MockToken u, MockIdentity i, MockAttestor t, address v, address adm) {
        (pool, ach, usdg, idr, att, verifier, admin) = (p, a, u, i, t, v, adm);
        now_ = block.timestamp;
    }

    function _who(uint256 s) internal pure returns (address) {
        return address(uint160(0x5000 + s % 8));
    }

    function fund(uint256 amount) external {
        amount = bound(amount, 1e6, 500e6);
        usdg.mint(admin, amount);
        vm.prank(admin);
        pool.fund(address(usdg), amount);
        ghostIn += amount;
    }

    function create(uint256 reward, uint256 slots, uint256 days_) external {
        reward = bound(reward, 1, 5e6);
        slots = bound(slots, 1, 20);
        days_ = bound(days_, 1, 30);
        if (reward * slots > pool.lockCap(address(usdg))) return;
        vm.prank(admin);
        ids.push(ach.create(address(usdg), reward, uint32(slots), uint64(now_ + days_ * 1 days), 5, verifier, bytes32(0)));
    }

    function setAgent(uint256 agentId, uint256 ownerSeed, bool verified) external {
        agentId = bound(agentId, 1, 10);
        idr.set(agentId, _who(ownerSeed));
        att.set(agentId, verified);
    }

    function claim(uint256 idSeed, uint256 agentId) external {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        agentId = bound(agentId, 1, 10);
        address w = idr.ownerOf(agentId);
        if (w == address(0)) return;
        address by = ach.subjectClaimedBy(id, keccak256(abi.encode(agentId)));
        vm.prank(w);
        try ach.claim(id, abi.encode(agentId)) returns (uint256 amount) {
            if (by != address(0) || payoutsOf[id][agentId] != 0) ++doublePaid;
            payoutsOf[id][agentId] += 1;
            ghostPaid += amount;
            ++nClaims;
        } catch {
            if (by != address(0)) ++nSubjectRefusals;
        }
    }

    function warp(uint256 secs) external {
        now_ += bound(secs, 1 hours, 10 days);
        vm.warp(now_);
    }

    function close(uint256 idSeed) external {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        try ach.close(id) {
            ++nCloses;
        } catch {}
    }
}

contract AchievementsUsdgInvariants is StdInvariant, UsdgBoardBase {
    UsdgBoardHandler internal h;

    function setUp() public override {
        super.setUp();
        h = new UsdgBoardHandler(pool, ach, usdg, idr, att, address(agentV), admin);
        targetContract(address(h));
    }

    /// Deterministic deep run: 3,000 weighted actions, every invariant checked along the way, and the states reached.
    function test_deep_run_reach() public {
        uint256 r = 0xA11CE;
        for (uint256 i; i < 3000; ++i) {
            r = uint256(keccak256(abi.encode(r, i)));
            uint256 pick = r % 100;
            if (pick < 8) h.fund(r >> 8);
            else if (pick < 18) h.create(r >> 8, r >> 40, r >> 72);
            else if (pick < 45) h.setAgent(r >> 8, r >> 40, (r >> 72) % 5 != 0);
            else if (pick < 88) h.claim(r >> 8, r >> 40);
            else if (pick < 96) h.warp(r >> 8);
            else h.close(r >> 8);
            if (i % 250 == 0) {
                invariant_one_payout_per_agent();
                invariant_books();
            }
        }
        invariant_one_payout_per_agent();
        invariant_books();
        emit log_named_uint("claims paid", h.nClaims());
        emit log_named_uint("same-agent refusals", h.nSubjectRefusals());
        emit log_named_uint("closes", h.nCloses());
        assertGt(h.nClaims(), 20);
        assertGt(h.nSubjectRefusals(), 20);
        assertGt(h.nCloses(), 0);
    }

    /// AU-I1: no agent is paid twice for one achievement.
    function invariant_one_payout_per_agent() public view {
        assertEq(h.doublePaid(), 0);
    }

    /// C-2 and AU-I4: books equal the balance, and everything in minus everything paid is what the pool holds.
    function invariant_books() public view {
        uint256 bal = usdg.balanceOf(address(pool));
        assertEq(pool.freeBalance(address(usdg)) + pool.lockedBalance(address(usdg)), bal);
        assertEq(h.ghostIn() - h.ghostPaid(), bal);
        assertEq(pool.achievementLocked(address(usdg)), pool.lockedBalance(address(usdg)));
    }
}
