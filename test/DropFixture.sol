// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {WalletGas} from "./WalletGas.sol";
import {TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";

/// @notice Runs the contract that is actually launched, not a subclass of its base.
/// @dev The preimage tree of the launch root is not published, so no real leaf of it can be proven in a
///      test. The fixture deploys `TimeLockMerkleDropH23` and swaps only the 32 root bytes in its runtime
///      code for the root of a tree built here; every other byte is the one that ships.
abstract contract DropFixture is WalletGas {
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

    function _makeLeaves(uint256 n, uint256 salt) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(salt, i))));
        }
    }

    /// @dev An odd node at the end of a level moves up unpaired, so proofs may differ in length.
    function _tree(bytes32[] memory level, uint256 at) internal pure returns (bytes32 root, bytes32[] memory proof) {
        bytes32[] memory path = new bytes32[](32);
        uint256 depth;
        while (level.length > 1) {
            uint256 sibling = at ^ 1;
            if (sibling < level.length) path[depth++] = level[sibling];
            bytes32[] memory up = new bytes32[]((level.length + 1) / 2);
            for (uint256 i; i < up.length; ++i) {
                up[i] = 2 * i + 1 < level.length ? _pair(level[2 * i], level[2 * i + 1]) : level[2 * i];
            }
            level = up;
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
