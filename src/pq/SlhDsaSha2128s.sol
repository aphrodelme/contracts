// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title SlhDsaSha2128s
/// @notice Verifier for SLH-DSA-SHA2-128s (NIST FIPS 205), the stateless hash-based signature: one
///         32-byte public key signs any number of messages, so an identity never runs out of keys.
///         Parameters (FIPS 205 Table 2): n = 16, h = 63, d = 7, h' = 9, a = 12, k = 14, lg w = 4,
///         m = 30; a signature is 7,856 bytes, a public key 32 (PK.seed || PK.root).
/// @dev Byte for byte FIPS 205 sections 5 to 10 with the SHA2 instantiation of section 11.2.1:
///
///          F, H, T_l(PK.seed, ADRS, M) = Trunc_16(sha256(PK.seed || 0^48 || ADRSc || M))
///          H_msg(R, PK.seed, PK.root, M) = MGF1-SHA-256(R || PK.seed || sha256(R || PK.seed || PK.root || M), 30)
///
///      ADRSc is the 22-byte compressed address: layer (1) || tree (8) || type (1) || key pair (4) ||
///      chain or tree height (4) || hash or tree index (4). It is kept as one integer and written
///      right-aligned into a word that ends where the message starts, so a store of the address
///      never touches the message bytes and a chain step writes its output straight back into place.
///
///      Every hash is one staticcall to the SHA-256 precompile at 0x02. The library never reverts on
///      input: a wrong signature length, a context over 255 bytes, a failed precompile call or a root
///      mismatch all return false. Checked against slh_dsa_sha2_128s of the noble post-quantum library
///      (test/pq/vendor/slh-dsa-sha2-128s.json).
library SlhDsaSha2128s {
    /// @notice Bytes of a signature: (1 + k(1 + a) + h + d * len) * n.
    uint256 internal constant SIGNATURE_BYTES = 7856;
    /// @notice Bytes of a public key: PK.seed || PK.root.
    uint256 internal constant PUBLIC_KEY_BYTES = 32;

    /// @dev Offsets inside a signature: R (16), FORS (k * (a + 1) * n = 2,912), then d XMSS
    ///      signatures of (len + h') * n = 704 bytes each.
    uint256 private constant FORS_OFFSET = 16;
    uint256 private constant HT_OFFSET = 2928;
    /// @dev The high 16 bytes of a word: an n = 16 value read from a 32-byte load.
    uint256 private constant HI = 0xffffffffffffffffffffffffffffffff00000000000000000000000000000000;

    /// @notice FIPS 205 Algorithm 24, slh_verify (pure): verifies `signature` over `message` under the
    ///         context string `context` with the public key `publicKey` (PK.seed in the high 16 bytes,
    ///         PK.root in the low 16 bytes).
    function verify(bytes32 publicKey, bytes memory message, bytes memory context, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        if (context.length > 255) return false;
        return verifyInternal(
            publicKey, abi.encodePacked(bytes1(0x00), uint8(context.length), context, message), signature
        );
    }

    /// @notice FIPS 205 Algorithm 20, slh_verify_internal, over the already formatted message M'.
    function verifyInternal(bytes32 publicKey, bytes memory messagePrime, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        if (signature.length != SIGNATURE_BYTES) return false;
        bytes16 seed = bytes16(publicKey);
        bytes16 root = bytes16(uint128(uint256(publicKey)));
        bytes16 r = bytes16(signature[:16]);
        (bool ok, bytes32 inner) = _sha256(abi.encodePacked(r, seed, root, messagePrime));
        if (!ok) return false;
        // MGF1 with one block: m = 30 bytes fit in one SHA-256 output.
        bytes32 digest;
        (ok, digest) = _sha256(abi.encodePacked(r, seed, inner, uint32(0)));
        if (!ok) return false;
        uint256 sigOffset;
        assembly ("memory-safe") {
            sigOffset := signature.offset
        }
        return _verifyTrees(bytes32(seed), bytes32(root), digest, sigOffset);
    }

    function _sha256(bytes memory data) private view returns (bool ok, bytes32 out) {
        assembly ("memory-safe") {
            ok := staticcall(gas(), 2, add(data, 32), mload(data), 0x00, 32)
            ok := and(ok, eq(returndatasize(), 32))
            out := mload(0x00)
        }
    }

    /// @dev FORS public key from the FORS signature (Algorithm 17), then the hypertree (Algorithms 8,
    ///      11, 13) up to the root. `seed` and `root` carry their 16 bytes in the high half of the word.
    ///      digest = md (21 bytes: 14 indices of 12 bits) || idx_tree (7 bytes) || idx_leaf (2 bytes).
    function _verifyTrees(bytes32 seed, bytes32 root, bytes32 digest, uint256 sigOffset)
        private
        view
        returns (bool)
    {
        uint256 tree = (uint256(digest) >> 32) & ((1 << 54) - 1);
        uint256 leaf = (uint256(digest) >> 16) & 0x1ff;
        uint256 buf = _buffers(seed);
        (bool ok, bytes32 top) = _fors(buf, digest, (tree << 104) | (3 << 96) | (leaf << 64), sigOffset + FORS_OFFSET);
        (bool ok2, bytes32 node) = _hypertree(buf, top, tree, leaf, sigOffset + HT_OFFSET);
        return ok && ok2 && node == root;
    }

    /// @dev Memory: fb = seed | 0^48 | ADRSc (bytes 64..85) | M (bytes 86..117), the buffer of F and
    ///      H, 160 bytes; tb = fb + 160 = seed | 0^48 | ADRSc | up to 35 values of 16 bytes, the buffer
    ///      of T_k and T_len, 672 bytes; out = fb + 832, one SHA-256 output. ADRSc is written as a word
    ///      at offset 54, so its high ten bytes land on the zero padding.
    function _buffers(bytes32 seed) private pure returns (uint256 fb) {
        assembly ("memory-safe") {
            fb := mload(0x40)
            mstore(0x40, add(fb, 864))
            mstore(fb, seed)
            mstore(add(fb, 32), 0)
            mstore(add(fb, 64), 0)
            mstore(add(fb, 160), seed)
            mstore(add(fb, 192), 0)
            mstore(add(fb, 224), 0)
        }
    }

    /// @dev Algorithm 17: 14 trees of height 12, layer 0, type FORS_TREE (3), key pair idx_leaf, then
    ///      T_k over the roots with type FORS_ROOTS (4). `base` is ADRSc with type FORS_TREE. The parity
    ///      of floor(idx / 2^j) equals that of the running tree index i * 2^a + idx >> j, since j < a.
    function _fors(uint256 fb, bytes32 digest, uint256 base, uint256 sk)
        private
        view
        returns (bool ok, bytes32 top)
    {
        assembly ("memory-safe") {
            ok := 1
            for { let i := 0 } lt(i, 14) { i := add(i, 1) } {
                let index := add(shl(12, i), and(shr(sub(244, mul(12, i)), digest), 0xfff))
                // leaf: F(sk) at tree height 0, tree index i * 2^a + idx
                mstore(add(fb, 54), or(base, index))
                mstore(add(fb, 86), calldataload(sk))
                ok := and(ok, staticcall(gas(), 2, fb, 102, add(fb, 832), 32))
                let node := and(mload(add(fb, 832)), HI)
                for { let j := 0 } lt(j, 12) { j := add(j, 1) } {
                    switch and(index, 1)
                    case 0 {
                        mstore(add(fb, 86), node)
                        mstore(add(fb, 102), and(calldataload(add(sk, add(16, shl(4, j)))), HI))
                    }
                    default {
                        mstore(add(fb, 86), and(calldataload(add(sk, add(16, shl(4, j)))), HI))
                        mstore(add(fb, 102), node)
                    }
                    index := shr(1, index)
                    mstore(add(fb, 54), or(or(base, shl(32, add(j, 1))), index))
                    ok := and(ok, staticcall(gas(), 2, fb, 118, add(fb, 832), 32))
                    node := and(mload(add(fb, 832)), HI)
                }
                mstore(add(fb, add(246, shl(4, i))), node)
                sk := add(sk, 208)
            }
            mstore(add(fb, 214), add(base, shl(96, 1)))
            ok := and(ok, staticcall(gas(), 2, add(fb, 160), 310, add(fb, 832), 32))
            top := and(mload(add(fb, 832)), HI)
        }
    }

    /// @dev Algorithms 8, 11 and 13: d = 7 XMSS layers of a WOTS key (type WOTS_HASH 0, then T_len with
    ///      WOTS_PK 1) and a path of height 9 (type TREE 2, key pair 0).
    function _hypertree(uint256 fb, bytes32 top, uint256 tree, uint256 leaf, uint256 xmss)
        private
        view
        returns (bool ok, bytes32 node)
    {
        ok = true;
        node = top;
        for (uint256 layer = 0; layer < 7; layer++) {
            uint256 lt_ = (layer << 168) | (tree << 104);
            bool okW;
            (okW, node) = _wotsPk(fb, node, lt_ | (leaf << 64), xmss);
            bool okX;
            (okX, node) = _xmssPath(fb, node, lt_ | (2 << 96), leaf, xmss + 560);
            ok = ok && okW && okX;
            xmss += 704;
            leaf = tree & 0x1ff;
            tree >>= 9;
        }
    }

    /// @dev Algorithm 8 (wots_pkFromSig): 32 message digits of the 16-byte node and 3 checksum digits;
    ///      chain i runs from its digit to 15, then T_len over the 35 ends. `base` = layer, tree and key
    ///      pair of ADRSc with type WOTS_HASH.
    function _wotsPk(uint256 fb, bytes32 m, uint256 base, uint256 sig) private view returns (bool ok, bytes32 pk) {
        assembly ("memory-safe") {
            ok := 1
            let csum := 0
            for { let i := 0 } lt(i, 35) { i := add(i, 1) } {
                let d
                switch lt(i, 32)
                case 1 {
                    d := and(shr(sub(252, shl(2, i)), m), 15)
                    csum := add(csum, sub(15, d))
                }
                default { d := and(shr(shl(2, sub(34, i)), csum), 15) }
                mstore(add(fb, 86), calldataload(add(sig, shl(4, i))))
                let chain := or(base, shl(32, i))
                for {} lt(d, 15) { d := add(d, 1) } {
                    mstore(add(fb, 54), or(chain, d))
                    ok := and(ok, staticcall(gas(), 2, fb, 102, add(fb, 86), 32))
                }
                mstore(add(fb, add(246, shl(4, i))), mload(add(fb, 86)))
            }
            mstore(add(fb, 214), or(base, shl(96, 1)))
            ok := and(ok, staticcall(gas(), 2, add(fb, 160), 646, add(fb, 832), 32))
            pk := and(mload(add(fb, 832)), HI)
        }
    }

    /// @dev Algorithm 11 (xmss_pkFromSig), the path part: height k + 1, index floor(idx / 2^(k+1)).
    function _xmssPath(uint256 fb, bytes32 start, uint256 base, uint256 index, uint256 auth)
        private
        view
        returns (bool ok, bytes32 node)
    {
        assembly ("memory-safe") {
            ok := 1
            node := start
            for { let k := 0 } lt(k, 9) { k := add(k, 1) } {
                let sibling := and(calldataload(add(auth, shl(4, k))), HI)
                let odd := and(index, 1)
                index := shr(1, index)
                mstore(add(fb, 54), or(or(base, shl(32, add(k, 1))), index))
                switch odd
                case 0 {
                    mstore(add(fb, 86), node)
                    mstore(add(fb, 102), sibling)
                }
                default {
                    mstore(add(fb, 86), sibling)
                    mstore(add(fb, 102), node)
                }
                ok := and(ok, staticcall(gas(), 2, fb, 118, add(fb, 832), 32))
                node := and(mload(add(fb, 832)), HI)
            }
        }
    }
}
