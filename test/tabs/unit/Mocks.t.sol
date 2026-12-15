// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockIdentityRegistry} from "../mocks/MockIdentityRegistry.sol";
import {MockUSDC, MockFeeToken, MockHookToken} from "../mocks/MockUSDC.sol";
import {MockERC1271Wallet} from "../mocks/MockERC1271Wallet.sol";

/// @notice E2: one check per mock, so a broken mock cannot hide a broken contract.
contract MocksTest is Test {
    address internal a = makeAddr("a");
    address internal b = makeAddr("b");

    function test_registry_normal() public {
        MockIdentityRegistry r = new MockIdentityRegistry();
        r.setAgent(1, a, b);
        assertEq(r.ownerOf(1), a);
        assertEq(r.getAgentWallet(1), b);
        vm.expectRevert(abi.encodeWithSelector(MockIdentityRegistry.ERC721NonexistentToken.selector, 2));
        r.ownerOf(2);
        assertEq(r.getAgentWallet(2), address(0));
        r.transfer(1, b);
        assertEq(r.ownerOf(1), b);
        assertEq(r.getAgentWallet(1), address(0), "transfer clears the wallet, as on Base");
    }

    function test_registry_hostileModes() public {
        MockIdentityRegistry r = new MockIdentityRegistry();
        r.setAgent(1, a, b);
        r.setMode(MockIdentityRegistry.Mode.Revert);
        vm.expectRevert(bytes("registry down"));
        r.ownerOf(1);

        r.setMode(MockIdentityRegistry.Mode.BurnGas);
        (bool ok,) = address(r).staticcall{gas: 200_000}(abi.encodeCall(r.ownerOf, (1)));
        assertFalse(ok);

        r.setMode(MockIdentityRegistry.Mode.ReturnBomb);
        bytes memory ret;
        (ok, ret) = address(r).staticcall(abi.encodeCall(r.ownerOf, (1)));
        assertTrue(ok);
        assertEq(ret.length, 100_000);

        r.setMode(MockIdentityRegistry.Mode.Malformed);
        (ok, ret) = address(r).staticcall(abi.encodeCall(r.getAgentWallet, (1)));
        assertTrue(ok);
        assertEq(ret.length, 4);

        r.setMode(MockIdentityRegistry.Mode.DirtyAddress);
        (ok, ret) = address(r).staticcall(abi.encodeCall(r.getAgentWallet, (1)));
        assertTrue(ok);
        assertEq(uint256(bytes32(ret)), type(uint256).max);

        r.setMode(MockIdentityRegistry.Mode.DirtyOwner);
        (ok, ret) = address(r).staticcall(abi.encodeCall(r.ownerOf, (1)));
        assertTrue(ok);
        assertEq(uint256(bytes32(ret)), (uint256(0xdead) << 160) | uint256(uint160(a)));
    }

    function test_usdc_blacklistAndDecimals() public {
        MockUSDC t = new MockUSDC();
        assertEq(t.decimals(), 6);
        t.mint(a, 100);
        t.blacklist(b);
        vm.prank(a);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        t.transfer(b, 1);
        t.unBlacklist(b);
        vm.prank(a);
        t.transfer(b, 1);
        assertEq(t.balanceOf(b), 1);
        // blacklisted spender
        vm.prank(a);
        t.approve(b, 10);
        t.blacklist(b);
        vm.prank(b);
        vm.expectRevert(bytes("Blacklistable: account is blacklisted"));
        t.transferFrom(a, address(this), 1);
    }

    function test_feeToken_deliversLess() public {
        MockFeeToken t = new MockFeeToken();
        t.mint(a, 10_000);
        vm.prank(a);
        t.transfer(b, 10_000);
        assertEq(t.balanceOf(b), 9_900);
    }

    function test_hookToken_callsBack() public {
        MockHookToken t = new MockHookToken();
        t.mint(a, 10);
        t.setHook(address(t), abi.encodeCall(t.decimals, ()));
        vm.prank(a);
        t.transfer(b, 1);
        assertTrue(t.lastHookOk());
        assertEq(t.hookTarget(), address(0), "one shot");
    }

    function test_erc1271Wallet_approvesAnything() public {
        MockERC1271Wallet w = new MockERC1271Wallet();
        assertEq(w.isValidSignature(bytes32(0), ""), bytes4(0x1626ba7e));
    }
}
