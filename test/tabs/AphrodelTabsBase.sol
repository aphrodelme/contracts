// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AphrodelTabs} from "../../src/tabs/AphrodelTabs.sol";
import {IIdentityRegistry} from "../../src/tabs/interfaces/ITabsIdentityRegistry.sol";
import {AphrodelTabsErrors as E} from "../../src/tabs/AphrodelTabsErrors.sol";
import {Caps, Bond, TabStatus, Tab, OpenTab, BondView} from "../../src/tabs/AphrodelTabsTypes.sol";
import {MockIdentityRegistry} from "./mocks/MockIdentityRegistry.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @notice Shared fixture: a AphrodelTabs over a USDC-like mock and a mock ERC-8004 registry, with signing helpers that
/// build the EIP-712 digests independently of the contract (so the contract's hashing is checked against 08 §5).
abstract contract AphrodelTabsBase is Test {
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant OPEN_TAB_TYPEHASH = keccak256(
        "OpenTab(uint256 bondId,address provider,uint128 max,uint64 dueAt,uint256 nonce,uint32 signerEpoch,uint64 deadline)"
    );
    bytes32 internal constant RECEIPT_TYPEHASH = keccak256("Receipt(bytes32 tabId,uint128 cumulative)");

    uint256 internal constant T0 = 1_700_000_000; // a fixed start time (14 Nov 2023, mid-day UTC)
    uint256 internal constant AGENT = 7;

    MockUSDC internal usdc;
    MockIdentityRegistry internal reg;
    AphrodelTabs internal tw;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal operator = makeAddr("operator");
    address internal provider = makeAddr("provider");
    address internal provider2 = makeAddr("provider2");
    address internal payer = makeAddr("payer");
    address internal stranger = makeAddr("stranger");

    uint256 internal signerPk = 0xA11CE;
    address internal signer;
    uint256 internal signer2Pk = 0xB0B;
    address internal signer2;

    uint256 internal nextNonce = 1;

    function setUp() public virtual {
        vm.warp(T0);
        signer = vm.addr(signerPk);
        signer2 = vm.addr(signer2Pk);
        usdc = new MockUSDC();
        reg = new MockIdentityRegistry();
        tw = new AphrodelTabs(IERC20(address(usdc)), IIdentityRegistry(address(reg)), treasury);
        reg.setAgent(AGENT, operator, signer);

        _fundAndApprove(operator, 1_000_000e6);
        _fundAndApprove(payer, 1_000_000e6);
        _fundAndApprove(stranger, 1_000_000e6);
    }

    // ---------------------------------------------------------------- setup helpers

    function _fundAndApprove(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(tw), type(uint256).max);
    }

    function _caps() internal pure returns (Caps memory) {
        return Caps({
            maxPerTab: 1_000e6,
            maxOpenPerProvider: 5_000e6,
            maxNewPerDay: 10_000e6,
            maxTerm: 30 days,
            allowlistOnly: false
        });
    }

    function _openBond(uint128 amount) internal returns (uint256 bondId) {
        vm.prank(operator);
        bondId = tw.openBond(AGENT, signer, _caps(), amount);
    }

    function _openBondCaps(uint128 amount, Caps memory c) internal returns (uint256 bondId) {
        vm.prank(operator);
        bondId = tw.openBond(AGENT, signer, c, amount);
    }

    // ---------------------------------------------------------------- EIP-712 (independent of the contract)

    function _domain(address verifying, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("Aphrodel Tabs"), keccak256("1"), chainId, verifying));
    }

    function _openTabDigest(OpenTab memory t, address verifying, uint256 chainId) internal pure returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(OPEN_TAB_TYPEHASH, t.bondId, t.provider, t.max, t.dueAt, t.nonce, t.signerEpoch, t.deadline)
        );
        return keccak256(abi.encodePacked("\x19\x01", _domain(verifying, chainId), structHash));
    }

    function _receiptDigest(bytes32 id, uint128 cumulative, address verifying, uint256 chainId)
        internal
        pure
        returns (bytes32)
    {
        bytes32 structHash = keccak256(abi.encode(RECEIPT_TYPEHASH, id, cumulative));
        return keccak256(abi.encodePacked("\x19\x01", _domain(verifying, chainId), structHash));
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _ot(uint256 bondId, address prov, uint128 max, uint64 dueAt) internal returns (OpenTab memory t) {
        t = OpenTab({
            bondId: bondId,
            provider: prov,
            max: max,
            dueAt: dueAt,
            nonce: nextNonce++,
            signerEpoch: tw.getBond(bondId).signerEpoch,
            deadline: uint64(_now() + 1 hours)
        });
    }

    function _signOpen(uint256 pk, OpenTab memory t) internal view returns (bytes memory) {
        return _sign(pk, _openTabDigest(t, address(tw), block.chainid));
    }

    function _signReceipt(uint256 pk, bytes32 id, uint128 cumulative) internal view returns (bytes memory) {
        return _sign(pk, _receiptDigest(id, cumulative, address(tw), block.chainid));
    }

    /// @dev Open a tab for `prov` on `bondId`, signed by the default signer, due in `dueIn` seconds.
    function _openTab(uint256 bondId, address prov, uint128 max, uint256 dueIn) internal returns (bytes32 id) {
        OpenTab memory t = _ot(bondId, prov, max, uint64(_now() + dueIn));
        bytes memory sig = _signOpen(signerPk, t);
        vm.prank(prov);
        id = tw.openTab(t, sig);
    }

    function _pay(address who, bytes32 id, uint128 amount) internal {
        vm.prank(who);
        tw.pay(id, amount);
    }

    /// @dev The current block time read through a cheatcode: with via-IR the optimizer may reuse a `block.timestamp`
    /// read from before a `vm.warp` in the same test.
    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _r(uint256 x) internal pure returns (uint256) {
        return x + (x * 100 + 9_999) / 10_000;
    }

    function _fee(uint256 x) internal pure returns (uint256) {
        return x * 20 / 10_000;
    }

    function _status(bytes32 id) internal view returns (TabStatus) {
        return tw.getTab(id).status;
    }
}
