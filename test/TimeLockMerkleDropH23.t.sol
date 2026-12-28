// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropBase, TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";
import {DeployTimeLockMerkleDropH23} from "../script/DeployTimeLockMerkleDropH23.s.sol";

/// @dev Same logic as the deployed contract with a root built in the test.
contract DropHarness is TimeLockMerkleDropBase {
    constructor(bytes32 root, address owner_) TimeLockMerkleDropBase(root, owner_) {}
}

contract Reenterer {
    TimeLockMerkleDropBase public drop;
    bool public attempted;
    bool public reentryBlocked;

    function setDrop(TimeLockMerkleDropBase d) external {
        drop = d;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        if (!attempted) {
            attempted = true;
            try drop.sweepAfterExpiry(payable(address(this))) {}
            catch {
                reentryBlocked = true;
            }
        }
    }
}

contract Rejecter {
    receive() external payable {
        revert("no");
    }
}

contract TimeLockMerkleDropH23Test is Test {
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    uint256 constant UNLOCK_AT = 1798732800;
    uint256 constant EXPIRES_AT = 1798819200;
    address constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    DropHarness drop;
    bytes32[4] leaves;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = leaves[i ^ 1];
        p[1] = i < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
    }

    function _root() internal view returns (bytes32) {
        return _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
    }

    function setUp() public {
        for (uint256 i; i < 4; ++i) {
            leaves[i] = _leaf(i, address(uint160(0x1000 + i)));
        }
        drop = new DropHarness(_root(), OWNER);
    }

    // ---------------------------------------------------------------- deployed contract constants

    function test_DeployedConstants() public {
        vm.warp(0); // constructor must not depend on block.timestamp
        TimeLockMerkleDropH23 d = new DeployTimeLockMerkleDropH23().deploy();
        assertEq(d.DROP_HOUR(), 23);
        assertEq(d.UNLOCK_AT(), 1798732800);
        assertEq(d.EXPIRES_AT(), 1798819200);
        assertEq(d.EXPIRES_AT() - d.UNLOCK_AT(), 86400);
        assertEq(d.MERKLE_ROOT(), 0x95a9da20f8f40f9111b36cfeb8a1b551ddd12b9e43faa813f9176dea8491bed5);
        assertEq(d.symbol(), "TLMD23");
        assertEq(d.totalSupply(), 0);
        assertEq(d.owner(), OWNER);
        assertFalse(d.isWindowOpen());
    }

    function testFuzz_ConstructorNeverRevertsOnTimestamp(uint256 ts) public {
        vm.warp(ts);
        TimeLockMerkleDropH23 d = new TimeLockMerkleDropH23();
        assertEq(d.owner(), OWNER);
    }

    function test_DeployedRejectsForgedProof() public {
        TimeLockMerkleDropH23 d = new TimeLockMerkleDropH23();
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = new bytes32[](0);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        d.claim(0, bytes32(uint256(1)), p);
        // The root itself with an empty proof verifies (standard OZ behaviour), documented in README.
        assertTrue(d.verifyLeaf(d.MERKLE_ROOT(), p));
    }

    // ---------------------------------------------------------------- window boundaries

    function test_RevertAtUnlockMinusOne() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], p);
    }

    function test_ClaimAtUnlock() public {
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen());
        bytes32[] memory p = _proof(0);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(23, 0, alice, leaves[0], uint64(UNLOCK_AT));
        vm.prank(alice);
        drop.claim(0, leaves[0], p);
        assertTrue(drop.isClaimed(0));
        (address c, bytes32 l, uint64 at) = drop.claimRecord(0);
        assertEq(c, alice);
        assertEq(l, leaves[0]);
        assertEq(at, uint64(UNLOCK_AT));
        assertFalse(drop.isClaimed(1));
    }

    function test_ClaimAtExpiresMinusOne() public {
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen());
        bytes32[] memory p = _proof(3);
        vm.prank(bob);
        drop.claim(3, leaves[3], p);
        (address c,, uint64 at) = drop.claimRecord(3);
        assertEq(c, bob);
        assertEq(at, uint64(EXPIRES_AT - 1));
    }

    function test_RevertAtExpires() public {
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        drop.claim(0, leaves[0], p);
    }

    function testFuzz_WindowGating(uint256 ts) public {
        ts = bound(ts, 0, type(uint64).max);
        vm.warp(ts);
        bytes32[] memory p = _proof(2);
        if (ts < UNLOCK_AT) {
            vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        } else if (ts >= EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        }
        drop.claim(2, leaves[2], p);
        assertEq(drop.isClaimed(2), ts >= UNLOCK_AT && ts < EXPIRES_AT);
        assertEq(drop.isWindowOpen(), ts >= UNLOCK_AT && ts < EXPIRES_AT);
    }

    // ---------------------------------------------------------------- duplicates and proofs

    function test_DuplicateClaimReverts() public {
        vm.warp(UNLOCK_AT + 100);
        bytes32[] memory p = _proof(1);
        vm.prank(alice);
        drop.claim(1, leaves[1], p);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(1, leaves[1], p);
        (address c,,) = drop.claimRecord(1);
        assertEq(c, alice);
    }

    function test_SameLeafCannotBeClaimedUnderAnotherIndex() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        drop.claim(0, leaves[0], p);
        vm.expectRevert(TimeLockMerkleDropBase.LeafAlreadyClaimed.selector);
        drop.claim(7, leaves[0], p);
        assertFalse(drop.isClaimed(7));
        assertTrue(drop.leafUsed(leaves[0]));
    }

    function test_SameProofCannotForgeAnotherLeaf() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        assertTrue(drop.verifyLeaf(leaves[0], p));
        assertFalse(drop.verifyLeaf(leaves[2], p));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(2, leaves[2], p);
    }

    function test_AllLeavesClaimable() public {
        vm.warp(UNLOCK_AT + 1);
        for (uint256 i; i < 4; ++i) {
            drop.claim(i, leaves[i], _proof(i));
            assertTrue(drop.isClaimed(i));
        }
    }

    function testFuzz_InvalidLeafReverts(bytes32 leaf, uint256 index) public {
        for (uint256 i; i < 4; ++i) {
            vm.assume(leaf != leaves[i]);
        }
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        assertFalse(drop.verifyLeaf(leaf, p));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(index, leaf, p);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_BitmapIsolation(uint256 index, uint256 other) public {
        vm.assume(index != other);
        vm.warp(UNLOCK_AT);
        drop.claim(index, leaves[0], _proof(0));
        assertTrue(drop.isClaimed(index));
        assertFalse(drop.isClaimed(other));
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(index, leaves[1], _proof(1));
    }

    // ---------------------------------------------------------------- sweep

    function test_SweepBeforeExpiryReverts() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        drop.sweepAfterExpiry(payable(OWNER));
    }

    function test_SweepByNonOwnerReverts() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.sweepAfterExpiry(payable(alice));
    }

    function test_SweepAtExpiry() public {
        vm.prank(alice);
        vm.deal(alice, 1 ether);
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        vm.warp(EXPIRES_AT);
        address payable to = payable(address(0xCAFE));
        vm.prank(OWNER);
        drop.sweepAfterExpiry(to);
        assertEq(to.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_SweepZeroRecipientReverts() public {
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.ZeroRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
    }

    function test_SweepFailingRecipientReverts() public {
        vm.deal(address(drop), 1 ether);
        Rejecter r = new Rejecter();
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(r)));
        assertEq(address(drop).balance, 1 ether);
    }

    function test_SweepReentrancyBlocked() public {
        Reenterer r = new Reenterer();
        DropHarness d = new DropHarness(_root(), address(r));
        r.setDrop(d);
        vm.deal(address(d), 2 ether);
        vm.warp(EXPIRES_AT);
        r.sweep();
        assertTrue(r.attempted());
        assertTrue(r.reentryBlocked());
        assertEq(address(r).balance, 2 ether);
        assertEq(address(d).balance, 0);
    }

    function testFuzz_SweepGating(uint256 ts, uint96 amount) public {
        ts = bound(ts, 0, type(uint64).max);
        vm.deal(address(drop), amount);
        vm.warp(ts);
        address payable to = payable(address(0xBEEF));
        vm.prank(OWNER);
        if (ts < EXPIRES_AT) vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        drop.sweepAfterExpiry(to);
        if (ts >= EXPIRES_AT) {
            assertEq(to.balance, amount);
            assertEq(address(drop).balance, 0);
        } else {
            assertEq(address(drop).balance, amount);
        }
    }
}
