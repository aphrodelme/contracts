// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AphrodelJobEscrow, IUSDG3009} from "../../src/jobs/AphrodelJobEscrow.sol";
import {IIdentityRegistry} from "../../src/interfaces/IExternal.sol";
import {DevUSDG} from "../mocks/DevUSDG.sol";
import {MockIdentityRegistry} from "../mocks/Mocks.sol";

/// @notice A USDG stand-in that can refuse transfers to one address (a frozen account), for the owed path.
contract FreezableToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public frozen;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function freeze(address a) external {
        frozen = a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        require(to != frozen, "frozen");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }

    function receiveWithAuthorization(address, address, uint256, uint256, uint256, bytes32, bytes calldata) external pure {
        revert("unused");
    }
}

contract JobEscrowTest is Test {
    AphrodelJobEscrow esc;
    DevUSDG usdg;
    MockIdentityRegistry reg;
    address treasury = makeAddr("treasury");
    address arbiter = makeAddr("arbiter");
    address agentOwner = makeAddr("agentOwner");
    address agentWallet = makeAddr("agentWallet");
    address stranger = makeAddr("stranger");
    address client;
    uint256 clientPk;
    uint256 agentId;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdg = new DevUSDG(address(this));
        reg = new MockIdentityRegistry();
        esc = new AphrodelJobEscrow(IUSDG3009(address(usdg)), IIdentityRegistry(address(reg)), treasury);
        (client, clientPk) = makeAddrAndKey("client");
        vm.prank(agentOwner);
        agentId = reg.register(agentOwner);
        vm.prank(agentOwner);
        reg.setAgentWallet(agentId, agentWallet);
        usdg.mint(client, 1_000e6);
        vm.prank(client);
        usdg.approve(address(esc), type(uint256).max);
    }

    function _terms(uint128 amount) internal view returns (AphrodelJobEscrow.Terms memory) {
        return AphrodelJobEscrow.Terms({
            agentId: agentId,
            amount: amount,
            deadline: uint40(block.timestamp + 3 days),
            reviewWindow: 1 days,
            arbiter: arbiter,
            termsHash: keccak256("summarise the filing"),
            salt: bytes32(uint256(1))
        });
    }

    function _open(uint128 amount) internal returns (bytes32 id, AphrodelJobEscrow.Terms memory t) {
        t = _terms(amount);
        vm.prank(client);
        id = esc.open(t);
    }

    function _deliver(bytes32 id) internal {
        vm.prank(agentWallet);
        esc.deliver(id, keccak256("result"), "ipfs://result");
    }

    // ------------------------------------------------------------------ open

    function test_open_holds_funds_under_a_known_id() public {
        AphrodelJobEscrow.Terms memory t = _terms(100e6);
        bytes32 expected = esc.jobIdOf(client, t);
        vm.prank(client);
        bytes32 id = esc.open(t);
        assertEq(id, expected);
        assertEq(usdg.balanceOf(address(esc)), 100e6);
        AphrodelJobEscrow.Job memory j = esc.getJob(id);
        assertEq(j.client, client);
        assertEq(uint8(j.status), uint8(AphrodelJobEscrow.Status.Open));
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.JobExists.selector);
        esc.open(t);
    }

    function test_open_bounds() public {
        AphrodelJobEscrow.Terms memory t = _terms(0);
        vm.startPrank(client);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t = _terms(1e6);
        t.deadline = uint40(block.timestamp);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t.deadline = uint40(block.timestamp + 91 days);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t = _terms(1e6);
        t.reviewWindow = 59 minutes;
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t.reviewWindow = 31 days;
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t = _terms(1e6);
        t.arbiter = client;
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.open(t);
        t = _terms(1e6);
        t.agentId = 999;
        vm.expectRevert();
        esc.open(t);
        vm.stopPrank();
    }

    function _authSig(AphrodelJobEscrow.Terms memory t, uint256 validBefore) internal view returns (bytes memory) {
        bytes32 nonce = esc.jobIdOf(client, t);
        bytes32 sh = keccak256(abi.encode(usdg.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), client, address(esc), uint256(t.amount), 0, validBefore, nonce));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(clientPk, keccak256(abi.encodePacked("\x19\x01", usdg.DOMAIN_SEPARATOR(), sh)));
        return abi.encodePacked(r, s, v);
    }

    function test_open_with_authorization_binds_the_terms() public {
        AphrodelJobEscrow.Terms memory t = _terms(50e6);
        bytes memory sig = _authSig(t, block.timestamp + 1 hours);
        // a relayer that changes the price breaks the signature
        AphrodelJobEscrow.Terms memory changed = _terms(60e6); // a copy: memory structs alias on assignment
        vm.prank(stranger);
        vm.expectRevert(DevUSDG.InvalidSignature.selector);
        esc.openWithAuthorization(client, changed, 0, block.timestamp + 1 hours, sig);
        // as signed, anyone may relay it
        vm.prank(stranger);
        bytes32 id = esc.openWithAuthorization(client, t, 0, block.timestamp + 1 hours, sig);
        assertEq(esc.getJob(id).client, client);
        assertEq(usdg.balanceOf(address(esc)), 50e6);
        // the same authorization cannot fund a second job
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.JobExists.selector);
        esc.openWithAuthorization(client, t, 0, block.timestamp + 1 hours, sig);
    }

    // ------------------------------------------------------------------ deliver, accept, release

    function test_only_the_agent_delivers_before_the_deadline() public {
        (bytes32 id,) = _open(10e6);
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.NotAgent.selector);
        esc.deliver(id, keccak256("r"), "");
        vm.prank(agentOwner);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.deliver(id, bytes32(0), "");
        vm.warp(block.timestamp + 3 days + 1);
        vm.prank(agentOwner);
        vm.expectRevert(AphrodelJobEscrow.TooLate.selector);
        esc.deliver(id, keccak256("r"), "");
    }

    function test_accept_pays_the_agent_wallet_less_the_fee() public {
        (bytes32 id,) = _open(100e6);
        _deliver(id);
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.NotClient.selector);
        esc.accept(id, 5);
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.accept(id, 6);
        vm.prank(client);
        esc.accept(id, 5);
        assertEq(usdg.balanceOf(agentWallet), 99.8e6);
        assertEq(usdg.balanceOf(treasury), 0.2e6);
        assertEq(usdg.balanceOf(address(esc)), 0);
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.BadState.selector);
        esc.accept(id, 5);
    }

    function test_payout_goes_to_the_owner_without_an_agent_wallet() public {
        vm.prank(agentOwner);
        reg.setAgentWallet(agentId, address(0));
        (bytes32 id,) = _open(10e6);
        vm.prank(agentOwner);
        esc.deliver(id, keccak256("r"), "");
        vm.prank(client);
        esc.accept(id, 4);
        assertEq(usdg.balanceOf(agentOwner), 9.98e6);
    }

    function test_release_after_review_window_by_anyone() public {
        (bytes32 id,) = _open(10e6);
        _deliver(id);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(AphrodelJobEscrow.TooEarly.selector);
        esc.releaseAfterReview(id);
        vm.warp(block.timestamp + 1);
        vm.prank(stranger);
        esc.releaseAfterReview(id);
        assertEq(usdg.balanceOf(agentWallet), 9.98e6);
    }

    // ------------------------------------------------------------------ refunds

    function test_decline_refunds_at_once() public {
        (bytes32 id,) = _open(10e6);
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.NotAgent.selector);
        esc.decline(id);
        vm.prank(agentOwner);
        esc.decline(id);
        assertEq(usdg.balanceOf(client), 1_000e6);
        assertEq(uint8(esc.getJob(id).status), uint8(AphrodelJobEscrow.Status.Refunded));
    }

    function test_refund_after_deadline_only_when_undelivered() public {
        (bytes32 id,) = _open(10e6);
        vm.expectRevert(AphrodelJobEscrow.TooEarly.selector);
        esc.refundExpired(id);
        vm.warp(block.timestamp + 3 days + 1);
        vm.prank(stranger);
        esc.refundExpired(id);
        assertEq(usdg.balanceOf(client), 1_000e6);

        bytes32 id2 = _openSalt(10e6, 2);
        _deliver(id2);
        vm.warp(block.timestamp + 4 days);
        vm.expectRevert(AphrodelJobEscrow.BadState.selector);
        esc.refundExpired(id2);
    }

    function _openSalt(uint128 amount, uint256 salt) internal returns (bytes32 id) {
        AphrodelJobEscrow.Terms memory t = _terms(amount);
        t.salt = bytes32(salt);
        vm.prank(client);
        id = esc.open(t);
    }

    // ------------------------------------------------------------------ disputes and the arbiter's bounds

    function test_dispute_needs_the_client_an_arbiter_and_the_window() public {
        (bytes32 id,) = _open(10e6);
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.BadState.selector);
        esc.dispute(id);
        _deliver(id);
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.NotClient.selector);
        esc.dispute(id);
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.TooLate.selector);
        esc.dispute(id);

        AphrodelJobEscrow.Terms memory t = _terms(10e6);
        t.arbiter = address(0);
        t.salt = bytes32(uint256(9));
        vm.prank(client);
        bytes32 id2 = esc.open(t);
        _deliver(id2);
        vm.prank(client);
        vm.expectRevert(AphrodelJobEscrow.NoArbiter.selector);
        esc.dispute(id2);
    }

    function test_arbiter_splits_only_its_disputed_job_within_its_window() public {
        (bytes32 id,) = _open(100e6);
        _deliver(id);
        vm.prank(arbiter);
        vm.expectRevert(AphrodelJobEscrow.BadState.selector);
        esc.resolve(id, 5_000);
        vm.prank(client);
        esc.dispute(id);
        vm.prank(stranger);
        vm.expectRevert(AphrodelJobEscrow.NotArbiter.selector);
        esc.resolve(id, 10_000);
        vm.prank(arbiter);
        vm.expectRevert(AphrodelJobEscrow.BadParams.selector);
        esc.resolve(id, 10_001);
        vm.prank(arbiter);
        esc.resolve(id, 7_000);
        // 70 to the agent side: 0.14 fee, 69.86 to the wallet; 30 back to the client
        assertEq(usdg.balanceOf(agentWallet), 69.86e6);
        assertEq(usdg.balanceOf(treasury), 0.14e6);
        assertEq(usdg.balanceOf(client), 930e6);
        assertEq(usdg.balanceOf(arbiter), 0);
        assertEq(usdg.balanceOf(address(esc)), 0);
    }

    function test_arbiter_window_lapses_to_an_even_split() public {
        (bytes32 id,) = _open(100e6);
        _deliver(id);
        vm.prank(client);
        esc.dispute(id);
        vm.warp(block.timestamp + 14 days);
        vm.expectRevert(AphrodelJobEscrow.TooEarly.selector);
        esc.resolveLapsed(id);
        vm.warp(block.timestamp + 1);
        vm.prank(arbiter);
        vm.expectRevert(AphrodelJobEscrow.TooLate.selector);
        esc.resolve(id, 10_000);
        vm.prank(stranger);
        esc.resolveLapsed(id);
        assertEq(usdg.balanceOf(agentWallet), 49.9e6);
        assertEq(usdg.balanceOf(treasury), 0.1e6);
        assertEq(usdg.balanceOf(client), 950e6);
    }

    // ------------------------------------------------------------------ a frozen payee does not block the job

    function test_failed_payout_is_owed_and_paid_later() public {
        FreezableToken tok = new FreezableToken();
        AphrodelJobEscrow e2 = new AphrodelJobEscrow(IUSDG3009(address(tok)), IIdentityRegistry(address(reg)), treasury);
        tok.mint(client, 10e6);
        vm.prank(client);
        tok.approve(address(e2), type(uint256).max);
        AphrodelJobEscrow.Terms memory t = _terms(10e6);
        vm.prank(client);
        bytes32 id = e2.open(t);
        vm.prank(agentWallet);
        e2.deliver(id, keccak256("r"), "");
        tok.freeze(agentWallet);
        vm.prank(client);
        e2.accept(id, 5);
        assertEq(e2.owed(agentWallet), 9.98e6);
        assertEq(e2.totalOwed(), 9.98e6);
        assertEq(tok.balanceOf(treasury), 0.02e6);
        vm.expectRevert(AphrodelJobEscrow.BadState.selector);
        e2.pay(agentWallet);
        tok.freeze(address(0));
        vm.prank(stranger);
        e2.pay(agentWallet);
        assertEq(tok.balanceOf(agentWallet), 9.98e6);
        assertEq(e2.totalOwed(), 0);
    }

    // ------------------------------------------------------------------ fuzz: every split conserves the amount

    function testFuzz_split_conserves(uint128 amount, uint16 share) public {
        amount = uint128(bound(amount, 1, 1_000e6));
        share = uint16(bound(share, 0, 10_000));
        AphrodelJobEscrow.Terms memory t = _terms(amount);
        vm.prank(client);
        bytes32 id = esc.open(t);
        _deliver(id);
        vm.prank(client);
        esc.dispute(id);
        uint256 before = usdg.balanceOf(client) + usdg.balanceOf(agentWallet) + usdg.balanceOf(treasury);
        vm.prank(arbiter);
        esc.resolve(id, share);
        uint256 afterAll = usdg.balanceOf(client) + usdg.balanceOf(agentWallet) + usdg.balanceOf(treasury);
        assertEq(afterAll - before, amount);
        assertEq(usdg.balanceOf(address(esc)), 0);
        uint256 agentSide = (uint256(amount) * share) / 10_000;
        assertLe(usdg.balanceOf(treasury), (agentSide * 20) / 10_000);
    }

    function testFuzz_release_fee_bound(uint128 amount) public {
        amount = uint128(bound(amount, 1, 1_000e6));
        (bytes32 id,) = _open(amount);
        _deliver(id);
        vm.prank(client);
        esc.accept(id, 3);
        assertEq(usdg.balanceOf(agentWallet) + usdg.balanceOf(treasury), amount);
        assertLe(usdg.balanceOf(treasury) * 10_000, uint256(amount) * 20);
    }
}
