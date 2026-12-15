// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IIdentityRegistry} from "../../../src/tabs/interfaces/ITabsIdentityRegistry.sol";

/// @notice ERC-8004 IdentityRegistry stand-in with the behaviour verified on Base (08 §11.1) plus hostile modes.
contract MockIdentityRegistry is IIdentityRegistry {
    enum Mode {
        Normal,
        Revert, // every read reverts
        BurnGas, // every read loops until it runs out of gas
        ReturnBomb, // every read returns 100 KB of data
        Malformed, // returns 4 bytes instead of a word
        DirtyAddress, // returns a word with every bit set
        DirtyOwner // returns the real answer in the low 160 bits with garbage above (strict ABI decoding rejects it)
    }

    error ERC721NonexistentToken(uint256 tokenId);

    Mode public mode;
    mapping(uint256 => address) internal _owner;
    mapping(uint256 => address) internal _wallet;
    mapping(uint256 => string) internal _uri;

    function setMode(Mode m) external {
        mode = m;
    }

    /// @dev Mirrors `register` on Base: owner and agentWallet both set.
    function setAgent(uint256 agentId, address owner, address wallet) external {
        _owner[agentId] = owner;
        _wallet[agentId] = wallet;
    }

    /// @dev Mirrors a transfer on Base: new owner, agentWallet cleared.
    function transfer(uint256 agentId, address to) external {
        _owner[agentId] = to;
        _wallet[agentId] = address(0);
    }

    function setWallet(uint256 agentId, address wallet) external {
        _wallet[agentId] = wallet;
    }

    /// @dev The registration file URI, as `tokenURI` returns it on Base (data: JSON or https, 08 §11.1, verified E9).
    function setTokenURI(uint256 agentId, string calldata uri) external {
        _uri[agentId] = uri;
    }

    function tokenURI(uint256 agentId) external view returns (string memory) {
        if (_owner[agentId] == address(0)) revert ERC721NonexistentToken(agentId);
        return _uri[agentId];
    }

    function ownerOf(uint256 agentId) external view returns (address) {
        _hostile();
        address o = _owner[agentId];
        if (o == address(0)) revert ERC721NonexistentToken(agentId);
        _dirty(o);
        return o;
    }

    function getAgentWallet(uint256 agentId) external view returns (address) {
        _hostile();
        _dirty(_wallet[agentId]);
        return _wallet[agentId];
    }

    function _dirty(address a) internal view {
        if (mode != Mode.DirtyOwner) return;
        assembly {
            mstore(0, or(shl(160, 0xdead), a))
            return(0, 32)
        }
    }

    function _hostile() internal view {
        Mode m = mode;
        if (m == Mode.Normal) return;
        if (m == Mode.Revert) revert("registry down");
        if (m == Mode.BurnGas) {
            uint256 x;
            while (true) {
                x = uint256(keccak256(abi.encode(x)));
            }
        }
        if (m == Mode.ReturnBomb) {
            assembly {
                return(0, 100000)
            }
        }
        if (m == Mode.Malformed) {
            assembly {
                mstore(0, 0x1234567800000000000000000000000000000000000000000000000000000000)
                return(0, 4)
            }
        }
        if (m == Mode.DirtyAddress) {
            assembly {
                mstore(0, not(0))
                return(0, 32)
            }
        }
    }
}
