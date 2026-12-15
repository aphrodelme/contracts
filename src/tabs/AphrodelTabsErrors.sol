// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Every named revert of AphrodelTabs (08 §9). `OverCeiling` stays for `pay` (an amount above `max - paid`) even
/// though 08 §9 lists it as removed with review D2: D2 removed it from `claim` only. Kept in a library because the spec gives the error
/// `SignerRevoked` and the event `SignerRevoked` the same name, which one contract scope cannot declare twice.
/// Both still appear under that name in AphrodelTabs's ABI.
library AphrodelTabsErrors {
    error NotOperator();
    error NotIdentityOwner();
    error NotProvider();
    error BondNotFound();
    error TabNotOpen();
    error SignerRevoked();
    error WrongEpoch();
    error BadSignature();
    error SignatureExpired();
    error NonceUsed();
    error ZeroAmount();
    error OverTabCap();
    error OverProviderCap();
    error OverDailyCap();
    error BadDueAt();
    error NotAllowed();
    error InsufficientFree();
    error TooEarly();
    error TooLate();
    error OverCeiling();
    error NothingDue();
    error WithdrawPending();
    error NoWithdraw();
    error CooldownActive();
    error BadCaps();
    error ZeroAddress();
    error FeeOnTransfer();
    error NoFees();
}
