// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {WalletGas} from "./WalletGas.sol";
import {TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";

/// @notice Runs the contract that is actually launched, not a subclass of its base.
/// @dev The preimage tree of the launch root is not published, so no real leaf of it can be proven in a
///      test. The fixture deploys `TimeLockMerkleDropH23` and swaps only the 32 root bytes in its runtime
///      code for the root of a tree built here; every other byte is the one that ships.
abstract contract DropFixture is WalletGas {
    /// @dev What one leaf of the tree stands for.
    struct Entry {
        uint256 index;
        address account;
    }

    uint256 internal constant UNLOCK_AT = 1798732800;
    uint256 internal constant EXPIRES_AT = 1798819200;
    bytes32 internal constant ROOT = 0x95a9da20f8f40f9111b36cfeb8a1b551ddd12b9e43faa813f9176dea8491bed5;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    function _deployWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH23 d) {
        d = new TimeLockMerkleDropH23();
        bytes memory code = address(d).code;
        uint256 swapped;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), root)
                }
                ++swapped;
            }
        }
        require(swapped > 0, "fixture: root not found in runtime code");
        vm.etch(address(d), code);
        require(d.MERKLE_ROOT() == root, "fixture: root not swapped");
    }

    // ------------------------------------------------------------------ an independent tree builder

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(bytes.concat(a, b)) : keccak256(bytes.concat(b, a));
    }

    /// @dev Written out here rather than read from `leafFor`, so the contract is not its own oracle.
    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _leavesOf(Entry[] memory entries) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](entries.length);
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = _leaf(entries[i].index, entries[i].account);
        }
    }

    /// @dev The account that holds index `i` in the tree `_makeLeaves` builds from `salt`.
    function _holder(uint256 i, uint256 salt) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("holder", salt, i)))));
    }

    function _makeLeaves(uint256 n, uint256 salt) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            leaves[i] = _leaf(i, _holder(i, salt));
        }
    }

    function _up(bytes32[] memory level) internal pure returns (bytes32[] memory up) {
        up = new bytes32[]((level.length + 1) / 2);
        for (uint256 i; i < up.length; ++i) {
            up[i] = 2 * i + 1 < level.length ? _pair(level[2 * i], level[2 * i + 1]) : level[2 * i];
        }
    }

    /// @dev A node that hashes two others (the root when `level` is high enough) and its valid path. A
    ///      leaf that only moved up unpaired is never picked.
    function _internalNode(bytes32[] memory leaves, uint256 level, uint256 at)
        internal
        pure
        returns (bytes32 node, bytes32[] memory proof)
    {
        bytes32[] memory below = leaves;
        for (uint256 i; i < level && below.length > 2; ++i) {
            below = _up(below);
        }
        at %= below.length / 2;
        bytes32[] memory nodes = _up(below);
        return (nodes[at], _proofOf(nodes, at));
    }

    /// @dev An odd node at the end of a level moves up unpaired, so proofs may differ in length.
    function _tree(bytes32[] memory level, uint256 at) internal pure returns (bytes32 root, bytes32[] memory proof) {
        bytes32[] memory path = new bytes32[](32);
        uint256 depth;
        while (level.length > 1) {
            uint256 sibling = at ^ 1;
            if (sibling < level.length) path[depth++] = level[sibling];
            level = _up(level);
            at /= 2;
        }
        root = level[0];
        proof = new bytes32[](depth);
        for (uint256 i; i < depth; ++i) {
            proof[i] = path[i];
        }
    }

    function _proofOf(bytes32[] memory leaves, uint256 at) internal pure returns (bytes32[] memory proof) {
        (, proof) = _tree(leaves, at);
    }

    function _rootOf(bytes32[] memory leaves) internal pure returns (bytes32 root) {
        (root,) = _tree(leaves, 0);
    }
}
