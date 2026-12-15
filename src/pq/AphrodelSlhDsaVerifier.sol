// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {SlhDsaSha2128s} from "./SlhDsaSha2128s.sol";

/// @title AphrodelSlhDsaVerifier
/// @notice A public SLH-DSA-SHA2-128s (FIPS 205) verifier any contract or wallet can call: no owner, no state, no
///         upgrade path. Aphrodel's quantum-safe approvals check every co-signature with it.
contract AphrodelSlhDsaVerifier {
    /// @notice FIPS 205 slh_verify (pure): true when `signature` signs `message` under `context` with `publicKey`
    ///         (PK.seed in the high 16 bytes, PK.root in the low 16 bytes).
    function verify(bytes32 publicKey, bytes calldata message, bytes calldata context, bytes calldata signature)
        external
        view
        returns (bool)
    {
        return SlhDsaSha2128s.verify(publicKey, message, context, signature);
    }
}
