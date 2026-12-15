// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {CanaryWatch, KeylessAddress, AphrodelQuantumCanary as QuantumCanary} from "../../src/pq/AphrodelQuantumCanary.sol";

/// @dev A canary whose key the test holds, to exercise every trip path. Production canaries are keyless.
contract KnownKeyCanary is CanaryWatch {
    constructor(address canary_) CanaryWatch(canary_) {}
}

contract Derivation {
    function derive(string memory label) external pure returns (address, bytes32, bytes32, bytes32, uint256) {
        return KeylessAddress.derive(label);
    }
}

contract QuantumCanaryTest is Test {
    string internal constant LABEL = "aphrodel.me quantum canary 1";
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    QuantumCanary internal q;
    KnownKeyCanary internal k;
    uint256 internal canaryKey = 0xC0FFEE;
    address internal known;

    function setUp() public {
        q = new QuantumCanary(LABEL);
        known = vm.addr(canaryKey);
        k = new KnownKeyCanary(known);
    }

    // ---------------- derivation ----------------

    function test_derivationRecomputes() public view {
        bytes32 h = sha256(abi.encodePacked("aphrodel/quantum-canary/v1/h\n", LABEL));
        assertEq(q.derivationDigest(), h);
        assertEq(uint256(q.derivationS()), uint256(sha256(abi.encodePacked("aphrodel/quantum-canary/v1/s\n", LABEL))) % N);
        uint256 i = q.derivationTries() - 1;
        assertEq(q.derivationR(), sha256(abi.encodePacked("aphrodel/quantum-canary/v1/r\n", LABEL, "\n", i)));
        assertLt(uint256(q.derivationR()), N);
        assertEq(ecrecover(h, 27, q.derivationR(), q.derivationS()), q.canary());
        assertTrue(q.canary() != address(0));
        assertEq(q.label(), LABEL);
        // every earlier r was off the curve or out of range
        for (uint256 j = 0; j < i; j++) {
            bytes32 r = sha256(abi.encodePacked("aphrodel/quantum-canary/v1/r\n", LABEL, "\n", j));
            assertTrue(uint256(r) >= N || ecrecover(h, 27, r, q.derivationS()) == address(0));
        }
    }

    function test_canaryStartsQuietAndEmpty() public view {
        (bool t, uint8 reason, uint64 at, uint256 balance, uint256 mark, uint256 code) = q.status();
        assertFalse(t);
        assertEq(reason, 0);
        assertEq(at, 0);
        assertEq(balance, q.canary().balance);
        assertEq(mark, 0);
        assertEq(code, 0);
    }

    function testFuzz_derivationIsDeterministicAndDistinct(string memory a, string memory b) public {
        vm.assume(keccak256(bytes(a)) != keccak256(bytes(b)));
        Derivation d = new Derivation();
        (address x,,,,) = d.derive(a);
        (address x2,,,,) = d.derive(a);
        (address y,,,,) = d.derive(b);
        assertEq(x, x2);
        assertTrue(x != y);
        assertTrue(x != address(0));
    }

    // ---------------- funding and the mark ----------------

    function test_fundForwardsAndRaisesMark() public {
        address donor = makeAddr("donor");
        vm.deal(donor, 1 ether);
        uint256 before = q.canary().balance;
        vm.prank(donor);
        q.fund{value: 0.001 ether}();
        assertEq(q.canary().balance, before + 0.001 ether);
        assertEq(q.highWater(), before + 0.001 ether);
        assertEq(address(q).balance, 0);
    }

    function test_fundZeroReverts() public {
        vm.expectRevert(CanaryWatch.ZeroValue.selector);
        q.fund{value: 0}();
    }

    function test_directDepositThenRecord() public {
        vm.deal(q.canary(), q.canary().balance + 5 ether);
        q.record();
        assertEq(q.highWater(), q.canary().balance);
        vm.expectRevert(CanaryWatch.Quiet.selector);
        q.trip();
    }

    function testFuzz_depositsNeverTrip(uint96[8] memory amounts, bool[8] memory viaFund) public {
        for (uint256 i = 0; i < 8; i++) {
            uint256 amount = bound(amounts[i], 1, 100 ether);
            if (viaFund[i]) {
                vm.deal(address(this), amount);
                q.fund{value: amount}();
            } else {
                vm.deal(q.canary(), q.canary().balance + amount);
                q.record();
            }
            vm.expectRevert(CanaryWatch.Quiet.selector);
            q.trip();
        }
        assertFalse(q.tripped());
        assertEq(q.highWater(), q.canary().balance);
    }

    // ---------------- trips, on a canary whose key the test holds ----------------

    function test_tripByBalanceWhenTheKeySpends() public {
        vm.deal(address(this), 1 ether);
        k.fund{value: 1 ether}();
        vm.prank(known);
        (bool ok,) = payable(address(0xBEEF)).call{value: 0.4 ether}("");
        assertTrue(ok);
        address caller = makeAddr("anyone");
        vm.expectEmit(true, true, true, true, address(k));
        emit CanaryWatch.Tripped(2, bytes32(0), 0.6 ether, 1 ether, caller);
        vm.prank(caller);
        k.trip();
        assertTrue(k.tripped());
        assertEq(k.tripReason(), 2);
        assertEq(k.trippedAt(), block.timestamp);
    }

    function test_tripByDelegation() public {
        vm.signAndAttachDelegation(address(new Sink()), canaryKey);
        Sink(payable(known)).ping(); // the delegation lands with this call
        assertEq(known.code.length, 23);
        k.trip();
        assertEq(k.tripReason(), 3);
    }

    function test_tripByCode() public {
        vm.etch(known, hex"00");
        k.trip();
        assertEq(k.tripReason(), 3);
    }

    function test_fundRefusedWhenCodeAppears() public {
        vm.etch(known, hex"00");
        vm.expectRevert(CanaryWatch.KeyUsed.selector);
        k.fund{value: 1}();
    }

    function test_tripBySignatureOverAnyMessage() public {
        bytes memory message = hex"02f86f8212370184013d620084013d6200825208940000000000000000000000000000000000000001880de0b6b3a764000080c0";
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(canaryKey, keccak256(message));
        k.tripBySignature(message, v, r, s);
        assertEq(k.tripReason(), 1);
        assertEq(k.evidence(), keccak256(message));
    }

    function test_signatureByAnotherKeyRefused() public {
        bytes memory message = "hello";
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, keccak256(message));
        vm.expectRevert(CanaryWatch.NotCanarySignature.selector);
        k.tripBySignature(message, v, r, s);
    }

    function test_derivationSignatureIsNoEvidence() public {
        // The public derivation (h, r, s) recovers the canary only over h itself, which is a SHA-256
        // output; keccak256 of the message the caller names gives another digest.
        bytes memory message = abi.encodePacked(q.derivationDigest());
        bytes32 r = q.derivationR();
        bytes32 s = q.derivationS();
        vm.expectRevert(CanaryWatch.NotCanarySignature.selector);
        q.tripBySignature(message, 27, r, s);
        vm.expectRevert(CanaryWatch.NotCanarySignature.selector);
        q.tripBySignature("", 27, r, s);
        // and its malleable twin
        vm.expectRevert(CanaryWatch.NotCanarySignature.selector);
        q.tripBySignature(message, 28, r, bytes32(N - uint256(s)));
    }

    function testFuzz_randomSignaturesNeverTripKeyless(bytes calldata message, uint256 key) public {
        key = bound(key, 1, N - 1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(message));
        vm.expectRevert(CanaryWatch.NotCanarySignature.selector);
        q.tripBySignature(message, v, r, s);
    }

    function test_tripIsFinal() public {
        vm.etch(known, hex"00");
        k.trip();
        vm.expectRevert(CanaryWatch.AlreadyTripped.selector);
        k.trip();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(canaryKey, keccak256("x"));
        vm.expectRevert(CanaryWatch.AlreadyTripped.selector);
        k.tripBySignature("x", v, r, s);
        vm.etch(known, "");
        uint256 mark = k.highWater();
        vm.deal(known, 100 ether);
        k.record();
        assertEq(k.highWater(), mark);
        vm.expectRevert(CanaryWatch.AlreadyTripped.selector);
        k.fund{value: 1}();
        assertTrue(k.tripped());
    }

    function test_quietWithoutEvidence() public {
        vm.expectRevert(CanaryWatch.Quiet.selector);
        k.trip();
    }

    /// @dev External so every expected revert runs: after vm.expectRevert, forge 1.8 checks an inline `new`
    ///      and then ends the test there with a pass, so no line after it ever ran.
    function deployWith(address canary) external returns (KnownKeyCanary) {
        return new KnownKeyCanary(canary);
    }

    function test_zeroCanaryRefused() public {
        vm.expectRevert(CanaryWatch.ZeroCanary.selector);
        this.deployWith(address(0));
    }

    receive() external payable {}
}

contract Sink {
    function ping() external {}
    receive() external payable {}
}
