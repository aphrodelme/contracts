// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice USDC-like token: 6 decimals and an issuer blacklist that blocks sender, recipient and spender, with the
/// revert reason verified on Base (08 §11.3).
contract MockUSDC is ERC20 {
    mapping(address => bool) public isBlacklisted;

    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function blacklist(address who) external {
        isBlacklisted[who] = true;
    }

    function unBlacklist(address who) external {
        isBlacklisted[who] = false;
    }

    function _update(address from, address to, uint256 value) internal virtual override {
        require(!isBlacklisted[from] && !isBlacklisted[to] && !isBlacklisted[msg.sender], "Blacklistable: account is blacklisted");
        super._update(from, to, value);
    }
}

/// @notice Fee-on-transfer variant: burns `feeBps` of every transfer, so the recipient gets less than `amount`.
contract MockFeeToken is MockUSDC {
    uint256 public feeBps = 100;

    function setFeeBps(uint256 bps) external {
        feeBps = bps;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = value * feeBps / 10_000;
        super._update(from, address(0), fee);
        super._update(from, to, value - fee);
    }
}

/// @notice Token that calls back into a target during transfers, to test the reentrancy guard.
contract MockHookToken is MockUSDC {
    address public hookTarget;
    bytes public hookData;
    bool public lastHookOk;
    bytes public lastHookRet;

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        address t = hookTarget;
        if (t != address(0) && from != address(0) && to != address(0)) {
            hookTarget = address(0); // one shot
            (lastHookOk, lastHookRet) = t.call(hookData);
        }
    }
}
