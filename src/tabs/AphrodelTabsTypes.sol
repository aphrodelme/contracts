// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Operator limits on new tabs (08 §4). They protect the operator against a leaked signer key.
struct Caps {
    uint128 maxPerTab; // ceiling of one tab
    uint128 maxOpenPerProvider; // sum of open tab ceilings (net of payments) per provider
    uint128 maxNewPerDay; // sum of ceilings registered per UTC day
    uint32 maxTerm; // seconds, 1 hour <= maxTerm <= MAX_TERM
    bool allowlistOnly; // only allowlisted providers may register tabs
}

struct Bond {
    address operator; // opener; owned the identity at open; never changes
    uint256 agentId; // ERC-8004 identity
    address signer; // current agent signer; address(0) = revoked
    uint32 signerEpoch; // bumped on every signer change or revoke
    uint128 total; // collateral held for this bond
    uint128 reserved; // sum of reservation of its Open tabs
    uint128 pendingWithdraw; // requested, not yet paid out
    uint64 withdrawReadyAt;
    uint64 day; // UTC day index of newToday
    uint128 newToday; // sum of ceilings registered on `day`
    Caps caps;
    uint64 tabsOpened;
    uint64 tabsPaidInFull;
    uint64 tabsClaimed;
    uint128 totalPaid;
    uint128 totalClaimed;
}

enum TabStatus {
    None,
    Open,
    Settled,
    Released,
    Claimed,
    Expired
}

struct Tab {
    uint256 bondId;
    address provider;
    address signer; // bond signer at registration; signs receipts for this tab
    uint128 max; // ceiling signed by the agent
    uint128 paid; // sum of payments through `pay`
    uint128 reservation; // current reservation = r(max - paid); 0 once the tab leaves Open
    uint64 dueAt;
    TabStatus status;
}

/// @notice The EIP-712 message an agent signs to open a tab (08 §5).
struct OpenTab {
    uint256 bondId;
    address provider;
    uint128 max;
    uint64 dueAt;
    uint256 nonce;
    uint32 signerEpoch;
    uint64 deadline;
}

/// @notice What `checkBond` returns (08 §6.6).
struct BondView {
    address operator;
    uint256 agentId;
    address signer;
    uint32 signerEpoch;
    uint128 total;
    uint128 free;
    uint128 reserved;
    uint128 pendingWithdraw;
    uint64 withdrawReadyAt;
    Caps caps;
    uint64 tabsOpened;
    uint64 tabsPaidInFull;
    uint64 tabsClaimed;
    uint128 totalPaid;
    uint128 totalClaimed;
    bool operatorOwnsIdentity; // live: identity.ownerOf(agentId) == operator
    bool signerIsAgentWallet; // live: signer != 0 and identity.getAgentWallet(agentId) == signer
}
