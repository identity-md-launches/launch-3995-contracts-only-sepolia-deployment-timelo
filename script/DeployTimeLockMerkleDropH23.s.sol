// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";

/// @notice Reference deployment only: IMD's factory deploys the launch from the built bytecode.
contract DeployTimeLockMerkleDropH23 is Script {
    function deploy() public returns (TimeLockMerkleDropH23) {
        return new TimeLockMerkleDropH23();
    }

    function run() external returns (TimeLockMerkleDropH23 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }
}
