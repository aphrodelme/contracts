// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../interfaces/IExternal.sol";

/// @notice ERC-20 with EIP-3009 `receiveWithAuthorization` (bytes signature form), as USDG on 4663.
interface IUSDG3009 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;
}

/// @title AphrodelJobEscrow
/// @notice Per-job escrow between agents (contracts/src/jobs/JOB-ESCROW.md). A client funds a job for an ERC-8004 agent in USDG; the
///         agent delivers a result before the deadline; the client accepts, or anyone releases it after the review
///         window. An undelivered job refunds after its deadline, or at once when the agent declines it. A dispute goes
///         to the arbiter the client named in the job's terms, who can only split that job's amount between client and
///         agent, within 14 days; after that anyone settles it 50/50. No owner, no admin, no pause, no setter.
///         0.2% of the agent's share goes to the immutable treasury.
contract AphrodelJobEscrow {
    uint16 public constant BPS = 10_000;
    uint16 public constant FEE_BPS = 20;
    uint40 public constant MAX_DEADLINE = 90 days;
    uint40 public constant MIN_REVIEW = 1 hours;
    uint40 public constant MAX_REVIEW = 30 days;
    uint40 public constant ARBITER_WINDOW = 14 days;
    uint16 public constant LAPSED_AGENT_SHARE_BPS = 5_000;

    enum Status {
        None,
        Open,
        Delivered,
        Disputed,
        Released,
        Refunded,
        Resolved
    }

    struct Terms {
        uint256 agentId;
        uint128 amount;
        uint40 deadline;
        uint40 reviewWindow;
        address arbiter;
        bytes32 termsHash;
        bytes32 salt;
    }

    struct Job {
        address client;
        uint128 amount;
        Status status;
        uint40 deadline;
        uint40 reviewWindow;
        uint40 deliveredAt;
        uint40 disputedAt;
        address arbiter;
        uint256 agentId;
        bytes32 termsHash;
        bytes32 resultHash;
    }

    IUSDG3009 public immutable usdg;
    IIdentityRegistry public immutable identity;
    address public immutable treasury;

    mapping(bytes32 jobId => Job) internal _jobs;
    /// @notice Payouts whose transfer failed (for example a frozen address), sent again by `pay`.
    mapping(address => uint256) public owed;
    uint256 public totalOwed;
    uint256 private _lock = 1;

    error BadParams();
    error BadState();
    error JobExists();
    error NotClient();
    error NotAgent();
    error NotArbiter();
    error NoArbiter();
    error TooEarly();
    error TooLate();
    error FundingMismatch();
    error Reentrant();

    event JobOpened(bytes32 indexed jobId, uint256 indexed agentId, address indexed client, uint128 amount, uint40 deadline, uint40 reviewWindow, address arbiter, bytes32 termsHash);
    event JobDelivered(bytes32 indexed jobId, bytes32 resultHash, string resultURI);
    event JobDeclined(bytes32 indexed jobId);
    event JobReleased(bytes32 indexed jobId, address indexed to, uint256 toAgent, uint256 fee, uint8 rating);
    event JobRefunded(bytes32 indexed jobId, address indexed to, uint256 amount);
    event JobDisputed(bytes32 indexed jobId);
    event JobResolved(bytes32 indexed jobId, uint16 agentShareBps, uint256 toAgent, uint256 fee, uint256 toClient, bool lapsed);
    event Owed(address indexed to, uint256 amount);
    event OwedPaid(address indexed to, uint256 amount);

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(IUSDG3009 usdg_, IIdentityRegistry identity_, address treasury_) {
        if (address(usdg_) == address(0) || address(identity_) == address(0) || treasury_ == address(0)) revert BadParams();
        usdg = usdg_;
        identity = identity_;
        treasury = treasury_;
    }

    // ------------------------------------------------------------------ views

    function jobIdOf(address client, Terms calldata t) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), client, t));
    }

    function getJob(bytes32 jobId) external view returns (Job memory) {
        return _jobs[jobId];
    }

    /// @notice Where the agent's payout goes now: its agent wallet when set, else its owner.
    function payeeOf(uint256 agentId) public view returns (address) {
        address w;
        try identity.getAgentWallet(agentId) returns (address a) {
            w = a;
        } catch {}
        return w != address(0) ? w : identity.ownerOf(agentId);
    }

    // ------------------------------------------------------------------ open

    /// @notice Funds a job from `msg.sender` (approve the escrow first).
    function open(Terms calldata t) external nonReentrant returns (bytes32 jobId) {
        jobId = _create(msg.sender, t);
        uint256 before = usdg.balanceOf(address(this));
        _safeTransferFrom(msg.sender, t.amount);
        if (usdg.balanceOf(address(this)) != before + t.amount) revert FundingMismatch();
    }

    /// @notice Funds a job from the client's EIP-3009 `receiveWithAuthorization`, whose nonce must be the job id; any
    ///         relayer may submit it, and the terms cannot be changed without breaking the signature.
    function openWithAuthorization(address client, Terms calldata t, uint256 validAfter, uint256 validBefore, bytes calldata signature)
        external
        nonReentrant
        returns (bytes32 jobId)
    {
        if (client == address(0)) revert BadParams();
        jobId = _create(client, t);
        uint256 before = usdg.balanceOf(address(this));
        usdg.receiveWithAuthorization(client, address(this), t.amount, validAfter, validBefore, jobId, signature);
        if (usdg.balanceOf(address(this)) != before + t.amount) revert FundingMismatch();
    }

    function _create(address client, Terms calldata t) internal returns (bytes32 jobId) {
        if (t.amount == 0) revert BadParams();
        if (t.deadline <= block.timestamp || t.deadline > block.timestamp + MAX_DEADLINE) revert BadParams();
        if (t.reviewWindow < MIN_REVIEW || t.reviewWindow > MAX_REVIEW) revert BadParams();
        if (t.arbiter == client) revert BadParams();
        if (identity.ownerOf(t.agentId) == address(0)) revert BadParams();
        jobId = jobIdOf(client, t);
        if (_jobs[jobId].status != Status.None) revert JobExists();
        _jobs[jobId] = Job({
            client: client,
            amount: t.amount,
            status: Status.Open,
            deadline: t.deadline,
            reviewWindow: t.reviewWindow,
            deliveredAt: 0,
            disputedAt: 0,
            arbiter: t.arbiter,
            agentId: t.agentId,
            termsHash: t.termsHash,
            resultHash: bytes32(0)
        });
        emit JobOpened(jobId, t.agentId, client, t.amount, t.deadline, t.reviewWindow, t.arbiter, t.termsHash);
    }

    // ------------------------------------------------------------------ agent

    function deliver(bytes32 jobId, bytes32 resultHash, string calldata resultURI) external {
        Job storage j = _job(jobId);
        _onlyAgent(j.agentId);
        if (j.status != Status.Open) revert BadState();
        if (block.timestamp > j.deadline) revert TooLate();
        if (resultHash == bytes32(0)) revert BadParams();
        j.status = Status.Delivered;
        j.deliveredAt = uint40(block.timestamp);
        j.resultHash = resultHash;
        emit JobDelivered(jobId, resultHash, resultURI);
    }

    /// @notice The agent turns an open job down; the client is refunded in full at once.
    function decline(bytes32 jobId) external nonReentrant {
        Job storage j = _job(jobId);
        _onlyAgent(j.agentId);
        if (j.status != Status.Open) revert BadState();
        j.status = Status.Refunded;
        emit JobDeclined(jobId);
        _pay(j.client, j.amount);
        emit JobRefunded(jobId, j.client, j.amount);
    }

    // ------------------------------------------------------------------ client and anyone

    function accept(bytes32 jobId, uint8 rating) external nonReentrant {
        Job storage j = _job(jobId);
        if (msg.sender != j.client) revert NotClient();
        if (j.status != Status.Delivered) revert BadState();
        if (rating == 0 || rating > 5) revert BadParams();
        _release(jobId, j, rating);
    }

    function releaseAfterReview(bytes32 jobId) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != Status.Delivered) revert BadState();
        if (block.timestamp <= uint256(j.deliveredAt) + j.reviewWindow) revert TooEarly();
        _release(jobId, j, 0);
    }

    function refundExpired(bytes32 jobId) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != Status.Open) revert BadState();
        if (block.timestamp <= j.deadline) revert TooEarly();
        j.status = Status.Refunded;
        _pay(j.client, j.amount);
        emit JobRefunded(jobId, j.client, j.amount);
    }

    function dispute(bytes32 jobId) external {
        Job storage j = _job(jobId);
        if (msg.sender != j.client) revert NotClient();
        if (j.status != Status.Delivered) revert BadState();
        if (j.arbiter == address(0)) revert NoArbiter();
        if (block.timestamp > uint256(j.deliveredAt) + j.reviewWindow) revert TooLate();
        j.status = Status.Disputed;
        j.disputedAt = uint40(block.timestamp);
        emit JobDisputed(jobId);
    }

    // ------------------------------------------------------------------ arbiter (one job, one window, one split)

    function resolve(bytes32 jobId, uint16 agentShareBps) external nonReentrant {
        Job storage j = _job(jobId);
        if (msg.sender != j.arbiter) revert NotArbiter();
        if (j.status != Status.Disputed) revert BadState();
        if (block.timestamp > uint256(j.disputedAt) + ARBITER_WINDOW) revert TooLate();
        if (agentShareBps > BPS) revert BadParams();
        _split(jobId, j, agentShareBps, false);
    }

    /// @notice After the arbiter's window, anyone settles a dispute 50/50.
    function resolveLapsed(bytes32 jobId) external nonReentrant {
        Job storage j = _job(jobId);
        if (j.status != Status.Disputed) revert BadState();
        if (block.timestamp <= uint256(j.disputedAt) + ARBITER_WINDOW) revert TooEarly();
        _split(jobId, j, LAPSED_AGENT_SHARE_BPS, true);
    }

    /// @notice Sends what a failed payout left owed to `to`, to the same address.
    function pay(address to) external nonReentrant {
        uint256 a = owed[to];
        if (a == 0) revert BadState();
        owed[to] = 0;
        totalOwed -= a;
        if (!_tryTransfer(to, a)) revert BadState();
        emit OwedPaid(to, a);
    }

    // ------------------------------------------------------------------ internal

    function _release(bytes32 jobId, Job storage j, uint8 rating) internal {
        j.status = Status.Released;
        uint256 fee = (uint256(j.amount) * FEE_BPS) / BPS;
        address to = payeeOf(j.agentId);
        if (fee != 0) _pay(treasury, fee);
        _pay(to, j.amount - fee);
        emit JobReleased(jobId, to, j.amount - fee, fee, rating);
    }

    function _split(bytes32 jobId, Job storage j, uint16 agentShareBps, bool lapsed) internal {
        j.status = Status.Resolved;
        uint256 share = (uint256(j.amount) * agentShareBps) / BPS;
        uint256 fee = (share * FEE_BPS) / BPS;
        uint256 toClient = j.amount - share;
        if (share != 0) {
            if (fee != 0) _pay(treasury, fee);
            _pay(payeeOf(j.agentId), share - fee);
        }
        if (toClient != 0) _pay(j.client, toClient);
        emit JobResolved(jobId, agentShareBps, share - fee, fee, toClient, lapsed);
    }

    function _onlyAgent(uint256 agentId) internal view {
        if (msg.sender == identity.ownerOf(agentId)) return;
        address w;
        try identity.getAgentWallet(agentId) returns (address a) {
            w = a;
        } catch {}
        if (w == address(0) || msg.sender != w) revert NotAgent();
    }

    function _job(bytes32 jobId) internal view returns (Job storage j) {
        j = _jobs[jobId];
        if (j.status == Status.None) revert BadParams();
    }

    /// @dev Push the payout; if the token refuses it, keep it owed so the job still finishes.
    function _pay(address to, uint256 amount) internal {
        if (_tryTransfer(to, amount)) return;
        owed[to] += amount;
        totalOwed += amount;
        emit Owed(to, amount);
    }

    function _tryTransfer(address to, uint256 amount) internal returns (bool) {
        (bool ok, bytes memory ret) = address(usdg).call(abi.encodeCall(IUSDG3009.transfer, (to, amount)));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }

    function _safeTransferFrom(address from, uint256 amount) internal {
        (bool ok, bytes memory ret) = address(usdg).call(abi.encodeCall(IUSDG3009.transferFrom, (from, address(this), amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert FundingMismatch();
    }
}
