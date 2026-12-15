// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice The two reads AphrodelTabs makes on the ERC-8004 IdentityRegistry.
/// Verified on Base 8453 against `IdentityRegistryUpgradeable` 2.0.0 (implementation
/// 0x7274e874ca62410a93bd8bf61c69d8045e399c02 behind proxy 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432,
/// Sourcify exact match): `ownerOf` is the ERC-721 getter and reverts `ERC721NonexistentToken(id)` for an
/// unknown id; `getAgentWallet` returns `address(0)` for an unknown id, after `unsetAgentWallet`, and after
/// any transfer of the identity (the registry clears it in `_update`).
interface IIdentityRegistry {
    function ownerOf(uint256 agentId) external view returns (address);
    function getAgentWallet(uint256 agentId) external view returns (address);
}
