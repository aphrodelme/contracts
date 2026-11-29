// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The APH token as launched on Pons V2 (fixed 1,000,000,000 supply, 18 decimals, no mint, no owner).
/// `burn` and `burnFrom` were found in the bytecode of a live Pons V2 token on 4663 (2026-11-08); the build must
/// confirm both on the real APH before deployment. Frozen in `docs/APH-BUILD-SPEC.md` section 2.
interface IAphToken {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function burn(uint256 amount) external;
    function burnFrom(address account, uint256 amount) external;
}

/// @notice One event for every APH burn in Aphrodel, so the burn page and the indexer read a single shape.
/// Sources: 1 rewards router (APH half), 2 check packs paid in APH, 3 verification paid in APH,
/// 4 buyback of the rewards router's ETH half.
interface IAphBurnEvents {
    event Burned(uint8 indexed source, uint256 amount);
}
