// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {SlhDsaSha2128s} from "../../src/pq/SlhDsaSha2128s.sol";

contract SlhHarness {
    function verify(bytes32 publicKey, bytes calldata message, bytes calldata context, bytes calldata signature)
        external
        view
        returns (bool)
    {
        return SlhDsaSha2128s.verify(publicKey, message, context, signature);
    }
}

/// @notice FIPS 205 SLH-DSA-SHA2-128s against @noble/post-quantum vectors
///         (generated with the noble post-quantum library), and every part of a signature tampered with.
contract SlhDsaSha2128sTest is Test {
    struct Vector {
        bytes context;
        string label;
        bytes message;
        bytes32 publicKey;
        bytes signature;
    }

    SlhHarness internal h;
    Vector[] internal vectors;

    function setUp() public {
        h = new SlhHarness();
        string memory json = vm.readFile("test/pq/vendor/slh-dsa-sha2-128s.json");
        uint256 count = vm.parseJsonUint(json, ".count");
        // Field by field: an empty "0x" next to non-empty values defeats parseJson's type inference.
        for (uint256 i = 0; i < count; i++) {
            string memory p = string.concat(".vectors[", vm.toString(i), "]");
            vectors.push(
                Vector({
                    context: vm.parseJsonBytes(json, string.concat(p, ".context")),
                    label: vm.parseJsonString(json, string.concat(p, ".label")),
                    message: vm.parseJsonBytes(json, string.concat(p, ".message")),
                    publicKey: vm.parseJsonBytes32(json, string.concat(p, ".publicKey")),
                    signature: vm.parseJsonBytes(json, string.concat(p, ".signature"))
                })
            );
        }
        assertEq(vectors.length, 8);
    }

    function test_allVectorsVerify() public view {
        for (uint256 i = 0; i < vectors.length; i++) {
            Vector memory v = vectors[i];
            uint256 g = gasleft();
            bool ok = h.verify(v.publicKey, v.message, v.context, v.signature);
            console2.log(v.label, g - gasleft());
            assertTrue(ok, v.label);
        }
    }

    function test_gas_oneVerification() public view {
        Vector memory v = vectors[2];
        assertTrue(h.verify(v.publicKey, v.message, v.context, v.signature));
    }

    /// @dev One flipped byte in each part: R, a FORS secret, a FORS path node, the last FORS path node,
    ///      a WOTS chain value in the first and the last layer, an XMSS path node in both, the very last
    ///      byte.
    function test_tamperedPartsFail() public view {
        Vector memory v = vectors[1];
        uint256[11] memory at = [uint256(0), 15, 16, 31, 40, 2927, 2928, 3500, 2928 + 6 * 704 + 100, 2928 + 6 * 704 + 600, 7855];
        for (uint256 i = 0; i < at.length; i++) {
            bytes memory s = bytes.concat(v.signature);
            s[at[i]] = bytes1(uint8(s[at[i]]) ^ 0x01);
            assertFalse(h.verify(v.publicKey, v.message, v.context, s), vm.toString(at[i]));
        }
    }

    function test_wrongMessageContextOrKeyFails() public view {
        Vector memory v = vectors[2];
        assertFalse(h.verify(v.publicKey, bytes.concat(v.message, "x"), v.context, v.signature));
        assertFalse(h.verify(v.publicKey, v.message, "", v.signature));
        assertFalse(h.verify(v.publicKey, v.message, bytes.concat(v.context, "x"), v.signature));
        assertFalse(h.verify(v.publicKey ^ bytes32(uint256(1)), v.message, v.context, v.signature)); // root
        assertFalse(h.verify(v.publicKey ^ bytes32(uint256(1) << 255), v.message, v.context, v.signature)); // seed
        // another vector's signature
        assertFalse(h.verify(v.publicKey, v.message, v.context, vectors[3].signature));
    }

    function test_wrongLengthsReturnFalse() public view {
        Vector memory v = vectors[0];
        bytes memory shorter = new bytes(7855);
        bytes memory longer = bytes.concat(v.signature, hex"00");
        assertFalse(h.verify(v.publicKey, v.message, v.context, shorter));
        assertFalse(h.verify(v.publicKey, v.message, v.context, longer));
        assertFalse(h.verify(v.publicKey, v.message, v.context, ""));
        assertFalse(h.verify(v.publicKey, v.message, new bytes(256), v.signature));
    }

    /// @dev Any single byte changed anywhere in the signature fails.
    function testFuzz_anyByteChangeFails(uint256 pos, uint8 mask, uint256 which) public view {
        Vector memory v = vectors[which % vectors.length];
        pos = bound(pos, 0, SlhDsaSha2128s.SIGNATURE_BYTES - 1);
        mask = uint8(bound(mask, 1, 255));
        bytes memory s = bytes.concat(v.signature);
        s[pos] = bytes1(uint8(s[pos]) ^ mask);
        assertFalse(h.verify(v.publicKey, v.message, v.context, s));
    }

    /// @dev A random message under a vector's signature fails.
    function testFuzz_otherMessageFails(bytes calldata message, uint256 which) public view {
        Vector memory v = vectors[which % vectors.length];
        vm.assume(keccak256(message) != keccak256(v.message));
        assertFalse(h.verify(v.publicKey, message, v.context, v.signature));
    }
}
