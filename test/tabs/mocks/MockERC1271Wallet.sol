// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice A contract signer that approves every signature through ERC-1271. AphrodelTabs must never accept it (08 §5).
contract MockERC1271Wallet {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return 0x1626ba7e;
    }
}
