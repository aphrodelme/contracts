// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

import {IIdentityRegistry} from "./interfaces/ITabsIdentityRegistry.sol";
import {AphrodelTabsErrors as E} from "./AphrodelTabsErrors.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab, BondView} from "./AphrodelTabsTypes.sol";

/// @title AphrodelTabs
/// @notice A postpaid tab for AI agents. An operator who owns an agent's ERC-8004 identity locks a stablecoin in a
/// bond; the agent's signer opens tabs with providers (each reserves its ceiling plus 1%), signs cumulative receipts
/// off-chain, and pays through this contract with a 0.2% fee paid by the payer. A tab still unpaid 24 hours after its
/// due time is claimable by its provider for the latest receipt minus payments, plus 1%, from the bond. Fees accrue
/// in the contract and anyone sweeps them to the treasury.
/// @dev USDG on Robinhood Chain for Aphrodel (release "tabs", update 17). The fee is Aphrodel's merchant fee of 20 bps.
/// No owner: the treasury is immutable, as in MerchantSplitterFactory. EIP-712 name "Aphrodel Tabs". The reentrancy
/// guard is inlined (same transient slot and error as OpenZeppelin 5.1+). No proxy, no pause, no setter.
contract AphrodelTabs is EIP712 {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- constants (08 §3)

    uint256 public constant FEE_BPS = 20;
    uint256 public constant PENALTY_BPS = 100;
    uint256 public constant BPS = 10_000;
    uint256 public constant GRACE = 24 hours;
    uint256 public constant CLAIM_WINDOW = 7 days;
    uint256 public constant MAX_TERM = 90 days;
    uint256 public constant WITHDRAW_COOLDOWN = 24 hours;
    uint256 public constant MIN_TERM = 1 hours;
    /// @dev Gas given to each registry read inside `checkBond`, so a registry that burns gas cannot make the view
    /// run out of gas. The real registry answers both reads in well under 20,000 gas (measured on the Base fork).
    uint256 public constant REGISTRY_READ_GAS = 100_000;

    bytes32 public constant OPEN_TAB_TYPEHASH = keccak256(
        "OpenTab(uint256 bondId,address provider,uint128 max,uint64 dueAt,uint256 nonce,uint32 signerEpoch,uint64 deadline)"
    );
    bytes32 public constant RECEIPT_TYPEHASH = keccak256("Receipt(bytes32 tabId,uint128 cumulative)");

    // ---------------------------------------------------------------- state

    IERC20 public immutable token;
    IIdentityRegistry public immutable identity;
    address public immutable treasury;
    /// @notice Fees collected by `pay` and not yet swept to the treasury (owner decision D1, 2026-11-22: the treasury
    /// address is kept out of the payment path, so a treasury the token issuer freezes cannot stop payments).
    uint256 public feesAccrued;

    /// @notice Id of the last bond opened; bond ids start at 1.
    uint256 public bondCount;

    mapping(uint256 bondId => Bond) internal _bonds;
    mapping(bytes32 tabId => Tab) internal _tabs;
    /// @notice Sum of (max - paid) over a provider's Open tabs on a bond.
    mapping(uint256 bondId => mapping(address provider => uint128)) public openByProvider;
    mapping(uint256 bondId => mapping(address provider => bool)) public allowed;
    mapping(uint256 bondId => mapping(uint256 nonce => bool)) public usedNonce;

    // ---------------------------------------------------------------- events (08 §8)

    event BondOpened(uint256 indexed bondId, address indexed operator, uint256 indexed agentId, address signer, Caps caps);
    event Deposited(uint256 indexed bondId, address indexed from, uint128 amount);
    event WithdrawRequested(uint256 indexed bondId, uint128 amount, uint64 readyAt);
    event WithdrawCancelled(uint256 indexed bondId, uint128 amount);
    event Withdrawn(uint256 indexed bondId, uint128 amount);
    event SignerSet(uint256 indexed bondId, address indexed signer, uint32 epoch);
    event SignerRevoked(uint256 indexed bondId, uint32 epoch);
    event CapsSet(uint256 indexed bondId, Caps caps);
    event AllowedSet(uint256 indexed bondId, address indexed provider, bool allowed);
    /// @dev `nonce` and `signer` go beyond the field list of 08 §8 so that `usedNonce` and `tab.signer` rebuild from
    /// logs alone, as 08 §8 requires (review finding I-05).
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
    event TreasurySet(address indexed treasury);
    event FeesSwept(address indexed treasury, uint256 amount);

    // ---------------------------------------------------------------- reentrancy guard

    /// @dev Same behaviour as OpenZeppelin's ReentrancyGuardTransient (5.1+), which the OpenZeppelin 5.0 vendored here
    /// lacks: one transient slot, cleared at the end of each guarded call.
    error ReentrancyGuardReentrantCall();

    bytes32 private constant REENTRANCY_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

    modifier nonReentrant() {
        bytes32 slot = REENTRANCY_SLOT;
        assembly ("memory-safe") {
            if tload(slot) {
                mstore(0x00, 0x3ee5aeb5) // ReentrancyGuardReentrantCall()
                revert(0x1c, 0x04)
            }
            tstore(slot, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    // ---------------------------------------------------------------- constructor

    constructor(IERC20 token_, IIdentityRegistry identity_, address treasury_) EIP712("Aphrodel Tabs", "1") {
        if (address(token_) == address(0) || address(identity_) == address(0) || treasury_ == address(0)) {
            revert E.ZeroAddress();
        }
        token = token_;
        identity = identity_;
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    // ---------------------------------------------------------------- operator (08 §6.1)

    /// @notice Open a bond for an ERC-8004 identity the caller owns, optionally with a first deposit.
    function openBond(uint256 agentId, address signer, Caps calldata caps, uint128 amount)
        external
        nonReentrant
        returns (uint256 bondId)
    {
        if (signer == address(0)) revert E.ZeroAddress();
        _checkCaps(caps);
        (bool ok, address idOwner) = _readAddress(abi.encodeCall(IIdentityRegistry.ownerOf, (agentId)), gasleft());
        if (!ok || idOwner != msg.sender) revert E.NotIdentityOwner();

        bondId = ++bondCount;
        Bond storage b = _bonds[bondId];
        b.operator = msg.sender;
        b.agentId = agentId;
        b.signer = signer;
        b.signerEpoch = 1;
        b.caps = caps;
        emit BondOpened(bondId, msg.sender, agentId, signer, caps);

        if (amount > 0) {
            _pull(msg.sender, amount);
            b.total = amount;
            emit Deposited(bondId, msg.sender, amount);
        }
    }

    /// @notice Add collateral to a bond. Anyone may deposit.
    function deposit(uint256 bondId, uint128 amount) external nonReentrant {
        Bond storage b = _bond(bondId);
        if (amount == 0) revert E.ZeroAmount();
        _pull(msg.sender, amount);
        b.total += amount;
        emit Deposited(bondId, msg.sender, amount);
    }

    /// @notice Take `amount` out of free collateral now; it pays out after the cooldown.
    function requestWithdraw(uint256 bondId, uint128 amount) external {
        Bond storage b = _operatorBond(bondId);
        if (b.pendingWithdraw != 0) revert E.WithdrawPending();
        if (amount == 0) revert E.ZeroAmount();
        if (amount > b.total - b.reserved - b.pendingWithdraw) revert E.InsufficientFree();
        uint64 readyAt = uint64(block.timestamp + WITHDRAW_COOLDOWN);
        b.pendingWithdraw = amount;
        b.withdrawReadyAt = readyAt;
        emit WithdrawRequested(bondId, amount, readyAt);
    }

    function cancelWithdraw(uint256 bondId) external {
        Bond storage b = _operatorBond(bondId);
        uint128 amount = b.pendingWithdraw;
        if (amount == 0) revert E.NoWithdraw();
        b.pendingWithdraw = 0;
        b.withdrawReadyAt = 0;
        emit WithdrawCancelled(bondId, amount);
    }

    function completeWithdraw(uint256 bondId) external nonReentrant {
        Bond storage b = _operatorBond(bondId);
        uint128 amount = b.pendingWithdraw;
        if (amount == 0) revert E.NoWithdraw();
        if (block.timestamp < b.withdrawReadyAt) revert E.CooldownActive();
        b.total -= amount;
        b.pendingWithdraw = 0;
        b.withdrawReadyAt = 0;
        emit Withdrawn(bondId, amount);
        token.safeTransfer(b.operator, amount);
    }

    /// @notice Set a new agent signer. Bumps the epoch, so no signature made before this opens a tab.
    function setSigner(uint256 bondId, address newSigner) external {
        Bond storage b = _operatorBond(bondId);
        if (newSigner == address(0)) revert E.ZeroAddress();
        uint32 epoch = b.signerEpoch + 1;
        b.signer = newSigner;
        b.signerEpoch = epoch;
        emit SignerSet(bondId, newSigner, epoch);
    }

    /// @notice Stop new tabs at once. Open tabs keep the signer stored at registration for receipts.
    function revokeSigner(uint256 bondId) external {
        Bond storage b = _operatorBond(bondId);
        uint32 epoch = b.signerEpoch + 1;
        b.signer = address(0);
        b.signerEpoch = epoch;
        emit SignerRevoked(bondId, epoch);
    }

    /// @notice Replace the caps. Caps only limit new tabs.
    function setCaps(uint256 bondId, Caps calldata caps) external {
        Bond storage b = _operatorBond(bondId);
        _checkCaps(caps);
        b.caps = caps;
        emit CapsSet(bondId, caps);
    }

    function setAllowed(uint256 bondId, address provider, bool isAllowed) external {
        _operatorBond(bondId);
        if (provider == address(0)) revert E.ZeroAddress();
        allowed[bondId][provider] = isAllowed;
        emit AllowedSet(bondId, provider, isAllowed);
    }

    // ---------------------------------------------------------------- provider (08 §6.2)

    /// @notice Register a tab the agent signed. Reserves `r(max)` of the bond's free collateral.
    function openTab(OpenTab calldata t, bytes calldata sig) external returns (bytes32 id) {
        if (msg.sender != t.provider) revert E.NotProvider();
        Bond storage b = _bond(t.bondId);
        address signer = b.signer;
        if (signer == address(0)) revert E.SignerRevoked();
        if (t.signerEpoch != b.signerEpoch) revert E.WrongEpoch();
        if (block.timestamp > t.deadline) revert E.SignatureExpired();
        if (!_validSig(signer, hashOpenTab(t), sig)) revert E.BadSignature();
        if (usedNonce[t.bondId][t.nonce]) revert E.NonceUsed();
        if (t.max == 0) revert E.ZeroAmount();

        Caps memory c = b.caps;
        if (t.max > c.maxPerTab) revert E.OverTabCap();
        if (t.dueAt <= block.timestamp || t.dueAt > block.timestamp + c.maxTerm) revert E.BadDueAt();
        if (c.allowlistOnly && !allowed[t.bondId][t.provider]) revert E.NotAllowed();
        uint256 openAfter = uint256(openByProvider[t.bondId][t.provider]) + t.max;
        if (openAfter > c.maxOpenPerProvider) revert E.OverProviderCap();
        uint64 today = uint64(block.timestamp / 1 days);
        uint256 newTodayAfter = (b.day == today ? uint256(b.newToday) : 0) + t.max;
        if (newTodayAfter > c.maxNewPerDay) revert E.OverDailyCap();
        uint256 res = _r(t.max);
        if (res > b.total - b.reserved - b.pendingWithdraw) revert E.InsufficientFree();

        usedNonce[t.bondId][t.nonce] = true;
        id = tabId(t.bondId, t.nonce);
        Tab storage tab = _tabs[id];
        tab.bondId = t.bondId;
        tab.provider = t.provider;
        tab.signer = signer;
        tab.max = t.max;
        tab.reservation = uint128(res);
        tab.dueAt = t.dueAt;
        tab.status = TabStatus.Open;

        b.reserved += uint128(res);
        openByProvider[t.bondId][t.provider] = uint128(openAfter);
        b.day = today;
        b.newToday = uint128(newTodayAfter);
        b.tabsOpened++;
        emit TabOpened(id, t.bondId, t.provider, t.max, t.dueAt, uint128(res), t.nonce, signer);
    }

    /// @notice End a tab without a claim. Settled if anything was paid, Released otherwise.
    function release(bytes32 id) external {
        Tab storage tab = _openTab(id);
        if (msg.sender != tab.provider) revert E.NotProvider();
        uint128 paidSoFar = tab.paid;
        tab.status = paidSoFar > 0 ? TabStatus.Settled : TabStatus.Released;
        _bonds[tab.bondId].reserved -= tab.reservation;
        tab.reservation = 0;
        openByProvider[tab.bondId][tab.provider] -= tab.max - paidSoFar;
        emit TabReleased(id, paidSoFar);
    }

    /// @notice Claim the unpaid part of the latest agent-signed receipt (capped at the ceiling), plus 1%, from the bond.
    function claim(bytes32 id, uint128 cumulative, bytes calldata receiptSig) external nonReentrant {
        Tab storage tab = _openTab(id);
        if (msg.sender != tab.provider) revert E.NotProvider();
        uint256 opensAt = uint256(tab.dueAt) + GRACE;
        if (block.timestamp < opensAt) revert E.TooEarly();
        if (block.timestamp >= opensAt + CLAIM_WINDOW) revert E.TooLate();
        if (!_validSig(tab.signer, hashReceipt(id, cumulative), receiptSig)) revert E.BadSignature();
        // a receipt above the ceiling pays the ceiling (owner decision D2, 2026-11-22)
        uint128 owed = cumulative > tab.max ? tab.max : cumulative;
        uint128 paid = tab.paid;
        if (owed <= paid) revert E.NothingDue();

        uint128 due = owed - paid;
        uint128 payout = uint128(_r(due));
        Bond storage b = _bonds[tab.bondId];
        tab.status = TabStatus.Claimed;
        b.reserved -= tab.reservation;
        tab.reservation = 0;
        b.total -= payout;
        openByProvider[tab.bondId][tab.provider] -= tab.max - paid;
        b.tabsClaimed++;
        b.totalClaimed += payout;
        emit TabClaimed(id, cumulative, due, payout);
        token.safeTransfer(tab.provider, payout);
    }

    // ---------------------------------------------------------------- payer (08 §6.3)

    /// @notice Pay `amount` toward a tab. The payer also pays a 0.25% fee on top: `amount + fee` comes into this
    /// contract, `amount` goes on to the provider, and the fee stays here until anyone calls `sweepFees`.
    function pay(bytes32 id, uint128 amount) external nonReentrant {
        Tab storage tab = _openTab(id);
        if (amount == 0) revert E.ZeroAmount();
        uint128 max = tab.max;
        if (amount > max - tab.paid) revert E.OverCeiling();

        uint128 fee = uint128(uint256(amount) * FEE_BPS / BPS);
        uint128 paidAfter = tab.paid + amount;
        uint128 newReservation = uint128(_r(max - paidAfter));
        Bond storage b = _bonds[tab.bondId];
        tab.paid = paidAfter;
        b.reserved -= tab.reservation - newReservation;
        tab.reservation = newReservation;
        openByProvider[tab.bondId][tab.provider] -= amount;
        b.totalPaid += amount;
        feesAccrued += fee;
        emit TabPaid(id, msg.sender, amount, fee, paidAfter);
        if (paidAfter == max) {
            tab.status = TabStatus.Settled;
            b.tabsPaidInFull++;
            emit TabSettled(id);
        }

        _pull(msg.sender, uint256(amount) + fee);
        token.safeTransfer(tab.provider, amount);
    }

    /// @notice Send every accrued fee to the current treasury. Anyone may call; collateral is never touched.
    function sweepFees() external nonReentrant {
        uint256 amount = feesAccrued;
        if (amount == 0) revert E.NoFees();
        feesAccrued = 0;
        address to = treasury;
        emit FeesSwept(to, amount);
        token.safeTransfer(to, amount);
    }

    // ---------------------------------------------------------------- anyone (08 §6.4)

    /// @notice End a tab whose claim window has passed. Its reservation returns to the bond.
    function expire(bytes32 id) external {
        Tab storage tab = _openTab(id);
        if (block.timestamp < uint256(tab.dueAt) + GRACE + CLAIM_WINDOW) revert E.TooEarly();
        tab.status = TabStatus.Expired;
        _bonds[tab.bondId].reserved -= tab.reservation;
        tab.reservation = 0;
        openByProvider[tab.bondId][tab.provider] -= tab.max - tab.paid;
        emit TabExpired(id);
    }

    // ---------------------------------------------------------------- views (08 §6.6)

    function free(uint256 bondId) external view returns (uint128) {
        Bond storage b = _bonds[bondId];
        return b.total - b.reserved - b.pendingWithdraw;
    }

    function getBond(uint256 bondId) external view returns (Bond memory) {
        return _bonds[bondId];
    }

    function getTab(bytes32 id) external view returns (Tab memory) {
        return _tabs[id];
    }

    function tabId(uint256 bondId, uint256 nonce) public pure returns (bytes32) {
        return keccak256(abi.encode(bondId, nonce));
    }

    /// @notice EIP-712 digest the agent signs to open a tab.
    function hashOpenTab(OpenTab calldata t) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    OPEN_TAB_TYPEHASH, t.bondId, t.provider, t.max, t.dueAt, t.nonce, t.signerEpoch, t.deadline
                )
            )
        );
    }

    /// @notice EIP-712 digest the agent signs for a cumulative receipt.
    function hashReceipt(bytes32 id, uint128 cumulative) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(RECEIPT_TYPEHASH, id, cumulative)));
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice Everything a provider checks before extending credit, plus two live identity flags. A reverting,
    /// gas-burning or malformed registry answer yields `false` for a flag and never reverts this view.
    function checkBond(uint256 bondId) external view returns (BondView memory v) {
        Bond storage b = _bond(bondId);
        v.operator = b.operator;
        v.agentId = b.agentId;
        v.signer = b.signer;
        v.signerEpoch = b.signerEpoch;
        v.total = b.total;
        v.reserved = b.reserved;
        v.pendingWithdraw = b.pendingWithdraw;
        v.free = b.total - b.reserved - b.pendingWithdraw;
        v.withdrawReadyAt = b.withdrawReadyAt;
        v.caps = b.caps;
        v.tabsOpened = b.tabsOpened;
        v.tabsPaidInFull = b.tabsPaidInFull;
        v.tabsClaimed = b.tabsClaimed;
        v.totalPaid = b.totalPaid;
        v.totalClaimed = b.totalClaimed;

        (bool ok, address a) =
            _readAddress(abi.encodeCall(IIdentityRegistry.ownerOf, (b.agentId)), REGISTRY_READ_GAS);
        v.operatorOwnsIdentity = ok && a == b.operator;
        if (b.signer != address(0)) {
            (ok, a) = _readAddress(abi.encodeCall(IIdentityRegistry.getAgentWallet, (b.agentId)), REGISTRY_READ_GAS);
            v.signerIsAgentWallet = ok && a == b.signer;
        }
    }

    /// @notice The largest ceiling a new tab from `provider` could have right now and pass every cap and the
    /// free-collateral check. 0 when no tab can be opened (unknown bond, revoked signer, not allowlisted, caps used).
    function maxNewTabNow(uint256 bondId, address provider) external view returns (uint128) {
        Bond storage b = _bonds[bondId];
        if (b.operator == address(0) || b.signer == address(0) || provider == address(0)) return 0;
        Caps memory c = b.caps;
        if (c.allowlistOnly && !allowed[bondId][provider]) return 0;

        uint256 open = openByProvider[bondId][provider];
        uint256 usedToday = b.day == uint64(block.timestamp / 1 days) ? b.newToday : 0;
        if (open >= c.maxOpenPerProvider || usedToday >= c.maxNewPerDay) return 0;

        uint256 m = c.maxPerTab;
        m = _min(m, c.maxOpenPerProvider - open);
        m = _min(m, c.maxNewPerDay - usedToday);
        m = _min(m, _maxCeilingFor(b.total - b.reserved - b.pendingWithdraw));
        return uint128(m);
    }

    /// @notice Reservation for an exposure of `x`: x plus a 1% penalty rounded up.
    function reservationFor(uint256 x) external pure returns (uint256) {
        return _r(x);
    }

    // ---------------------------------------------------------------- internal

    function _r(uint256 x) internal pure returns (uint256) {
        return x + (x * PENALTY_BPS + BPS - 1) / BPS;
    }

    /// @dev Largest x with r(x) <= f. r(x) >= x * 1.01, so floor(f / 1.01) is an upper bound; r adds at most one
    /// unit of rounding, so at most two steps down are needed.
    function _maxCeilingFor(uint256 f) internal pure returns (uint256 x) {
        x = f * BPS / (BPS + PENALTY_BPS);
        while (x > 0 && _r(x) > f) x--;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _bond(uint256 bondId) internal view returns (Bond storage b) {
        b = _bonds[bondId];
        if (b.operator == address(0)) revert E.BondNotFound();
    }

    function _operatorBond(uint256 bondId) internal view returns (Bond storage b) {
        b = _bond(bondId);
        if (msg.sender != b.operator) revert E.NotOperator();
    }

    function _openTab(bytes32 id) internal view returns (Tab storage tab) {
        tab = _tabs[id];
        if (tab.status != TabStatus.Open) revert E.TabNotOpen();
    }

    function _checkCaps(Caps calldata c) internal pure {
        if (
            c.maxPerTab == 0 || c.maxPerTab > c.maxOpenPerProvider || c.maxPerTab > c.maxNewPerDay
                || c.maxTerm < MIN_TERM || c.maxTerm > MAX_TERM
        ) revert E.BadCaps();
    }

    /// @dev EOA signatures only (08 §5): ERC-1271 is never consulted, and OpenZeppelin rejects high-s values.
    function _validSig(address signer, bytes32 digest, bytes calldata sig) internal pure returns (bool) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, sig); // OpenZeppelin 5.0: 65-byte signatures only, high s refused
        return err == ECDSA.RecoverError.NoError && recovered == signer;
    }

    /// @dev Pull exactly `amount` from `from`; a token that delivers a different amount reverts (F1).
    function _pull(address from, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), amount);
        if (token.balanceOf(address(this)) - before != amount) revert E.FeeOnTransfer();
    }

    /// @dev Static call to the identity registry that returns (false, 0) on a revert, short or malformed return
    /// data, or an out-of-gas inside the callee, and copies at most 32 bytes of return data (no return bomb).
    function _readAddress(bytes memory data, uint256 gasCap) internal view returns (bool ok, address a) {
        address target = address(identity);
        assembly ("memory-safe") {
            mstore(0x00, 0)
            let success := staticcall(gasCap, target, add(data, 0x20), mload(data), 0x00, 0x20)
            if and(success, gt(returndatasize(), 0x1f)) {
                let word := mload(0x00)
                if iszero(shr(160, word)) {
                    ok := 1
                    a := word
                }
            }
        }
    }
}
