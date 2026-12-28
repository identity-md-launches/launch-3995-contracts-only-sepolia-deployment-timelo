// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropBase, TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";
import {DropFixture} from "./DropFixture.sol";

/// @dev Does real work on receipt: a transfer cut short of gas has to fail, never look finished.
contract HungryRecipient {
    uint256[12] public slots;
    uint256 public received;

    receive() external payable {
        for (uint256 i; i < 12; ++i) {
            slots[i] = i + 1;
        }
        received += msg.value;
    }
}

/// @dev Owner and recipient at once; re-enters the sweep and keeps the revert data it was given.
contract OwnerReenterer {
    TimeLockMerkleDropH23 internal immutable DROP;
    uint256 public attempts;
    bool public reentered;
    bytes public reason;

    constructor(TimeLockMerkleDropH23 drop) {
        DROP = drop;
    }

    function sweep() external {
        DROP.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        if (attempts++ == 0) {
            (reentered, reason) = address(DROP).call(abi.encodeCall(DROP.sweepAfterExpiry, (payable(this))));
        }
    }
}

/// @dev Sends part of what it is paid straight back while the sweep is still running.
contract BouncingRecipient {
    receive() external payable {
        if (msg.value > 1) {
            (bool ok,) = msg.sender.call{value: 1}("");
            require(ok, "bounce refused");
        }
    }
}

contract TimeLockMerkleDropH23AdversarialTest is DropFixture {
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Received(address indexed from, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    TimeLockMerkleDropH23 internal drop;
    Entry[] internal entries;
    bytes32[] internal leaves;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        entries.push(Entry(0, alice));
        entries.push(Entry(1, bob));
        entries.push(Entry(2, makeAddr("carol")));
        entries.push(Entry(3, makeAddr("dave")));
        entries.push(Entry(4, makeAddr("erin")));
        _plant();
        vm.warp(UNLOCK_AT);
    }

    /// @dev Builds the tree of `entries` and a fresh drop on its root.
    function _plant() internal {
        leaves = _leavesOf(entries);
        drop = _deployWithRoot(_rootOf(leaves));
    }

    /// @dev Gives alice five indices of the test's choosing.
    function _plantForAlice(uint256[5] memory indices) internal {
        for (uint256 i; i < 5; ++i) {
            entries[i] = Entry(indices[i], alice);
        }
        _plant();
    }

    /// @dev The holder of entry `at` claims it.
    function _claim(uint256 at) internal {
        bytes32[] memory proof = _proofOf(leaves, at);
        vm.prank(entries[at].account);
        drop.claim(entries[at].index, leaves[at], proof);
    }

    /// @dev `who` matters: a stranger is refused for not holding the leaf, so a test about the proof has
    ///      to send from the holder.
    function _expectClaimRevert(bytes4 selector, address who, uint256 index, bytes32 leaf, bytes32[] memory proof)
        internal
    {
        (address c0, bytes32 l0, uint64 t0) = drop.claimRecord(index);
        bool claimed0 = drop.isClaimed(index);
        vm.expectRevert(selector);
        vm.prank(who);
        drop.claim(index, leaf, proof);
        (address c1, bytes32 l1, uint64 t1) = drop.claimRecord(index);
        assertEq(drop.isClaimed(index), claimed0, "a refused claim changed the bitmap");
        assertEq(abi.encode(c1, l1, t1), abi.encode(c0, l0, t0), "a refused claim changed the record");
    }

    // ------------------------------------------------------------------ deployment

    /// @dev The factory deploys, so the deployer must gain nothing, at any block time.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_DeployerAndTimeDoNotMatter(address deployer, uint256 ts) public {
        vm.assume(deployer != address(vm));
        vm.warp(ts);
        vm.prank(deployer, deployer);
        TimeLockMerkleDropH23 d = new TimeLockMerkleDropH23();
        assertEq(d.owner(), OWNER);
        assertEq(d.MERKLE_ROOT(), ROOT);
        assertEq(d.isWindowOpen(), ts >= 1798732800 && ts < 1798819200);
    }

    function test_ConstructorRefusesEther() public {
        bytes memory code = type(TimeLockMerkleDropH23).creationCode;
        vm.deal(address(this), 1);
        address made;
        assembly ("memory-safe") {
            made := create(1, add(code, 32), mload(code))
        }
        assertEq(made, address(0));
    }

    function test_LaunchRootThroughTheWholeLife() public {
        TimeLockMerkleDropH23 d = new TimeLockMerkleDropH23();
        bytes32[] memory proof = _proofOf(leaves, 0);
        bytes32[] memory none = new bytes32[](0);
        assertFalse(d.verifyLeaf(leaves[0], proof));

        vm.startPrank(alice); // the holder of leaves[0], so only the root can refuse it
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        d.claim(0, leaves[0], proof);
        for (uint256 i; i < 2; ++i) {
            vm.warp(i == 0 ? UNLOCK_AT : EXPIRES_AT - 1);
            vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
            d.claim(0, leaves[0], proof);
            // The published root is a value anybody has; with no proof at all it is no claim either.
            vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
            d.claim(0, ROOT, none);
        }
        vm.stopPrank();
        vm.deal(address(d), 3 ether);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        d.sweepAfterExpiry(payable(bob));
        vm.warp(EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        d.claim(0, leaves[0], proof);
        vm.prank(OWNER);
        d.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 3 ether);
        assertFalse(d.isClaimed(0));
    }

    function test_NoTokenPauseOrUpgradeEntryPoints() public {
        bytes[11] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("mint(address,uint256)", OWNER, 1),
            abi.encodeWithSignature("transfer(address,uint256)", OWNER, 0),
            abi.encodeWithSignature("upgradeTo(address)", OWNER),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", OWNER, ""),
            abi.encodeWithSignature("initialize()"),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0)),
            abi.encodeWithSignature("withdraw()"),
            abi.encodeWithSignature("sweep(address)", OWNER),
            hex"01"
        ];
        vm.deal(address(drop), 1 ether);
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(drop).call(calls[i]);
            assertFalse(ok, "an entry point the brief excludes answers");
        }
        // EIP-1967 implementation slot: nothing is delegated to.
        assertEq(vm.load(address(drop), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc), 0);
    }

    // ------------------------------------------------------------------ claim: boundaries and event

    function test_ClaimEmitsExactlyTheSpecifiedLog() public {
        entries[1] = Entry(300, alice);
        _plant();
        bytes32[] memory proof = _proofOf(leaves, 1);
        vm.recordLogs();
        vm.prank(alice);
        drop.claim(300, leaves[1], proof);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 23);
        assertEq(uint256(logs[0].topics[2]), 300);
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(alice))));
        assertEq(logs[0].data, abi.encode(leaves[1], uint256(UNLOCK_AT)));
    }

    /// @dev One proof, four instants: the two inside the window work, the two outside do not.
    function test_SameClaimAcrossBothBoundaries() public {
        bytes32[] memory proof = _proofOf(leaves, 0);
        uint256 start = vm.snapshotState();
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        _expectClaimRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector, alice, 0, leaves[0], proof);
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen());
        _claim(0);
        assertTrue(drop.isClaimed(0));
        vm.revertToState(start);
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen());
        _claim(0);
        (,, uint64 at) = drop.claimRecord(0);
        assertEq(at, EXPIRES_AT - 1);
        vm.revertToState(start);
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
        _expectClaimRevert(TimeLockMerkleDropBase.DropExpired.selector, alice, 0, leaves[0], proof);
        vm.warp(type(uint256).max);
        _expectClaimRevert(TimeLockMerkleDropBase.DropExpired.selector, alice, 0, leaves[0], proof);
        vm.warp(0);
        _expectClaimRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector, alice, 0, leaves[0], proof);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_ClaimInsideWindowRecordsCallerAndTime(address who, uint256 index, uint256 at, uint256 ts) public {
        vm.assume(who != address(vm));
        ts = bound(ts, UNLOCK_AT, EXPIRES_AT - 1);
        at = bound(at, 0, entries.length - 1);
        entries[at] = Entry(index, who);
        _plant();
        vm.warp(ts);
        _claim(at);
        vm.warp(EXPIRES_AT + 365 days); // records outlive the window
        assertTrue(drop.isClaimed(index));
        (address c, bytes32 l, uint64 when) = drop.claimRecord(index);
        assertEq(c, who);
        assertEq(l, leaves[at]);
        assertEq(when, ts);
    }

    // ------------------------------------------------------------------ claim: which refusal wins

    function test_TimeIsCheckedBeforeEverythingElse() public {
        _claim(0);
        bytes32[] memory none = new bytes32[](0);
        vm.warp(UNLOCK_AT - 1);
        _expectClaimRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector, bob, 0, bytes32(0), none);
        vm.warp(EXPIRES_AT);
        _expectClaimRevert(TimeLockMerkleDropBase.DropExpired.selector, bob, 0, bytes32(0), none);
        _expectClaimRevert(TimeLockMerkleDropBase.DropExpired.selector, alice, 0, leaves[0], _proofOf(leaves, 0));
    }

    /// @dev The tree lists index 0 twice: the first of its two holders to claim has it.
    function test_ClaimedIndexIsCheckedBeforeTheProof() public {
        entries[2] = Entry(0, bob);
        _plant();
        _claim(0);
        bytes32[] memory none = new bytes32[](0);
        _expectClaimRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector, bob, 0, bytes32(0), none);
        // A valid leaf of the caller's own does not reopen the index ...
        assertTrue(drop.verifyLeaf(leaves[2], _proofOf(leaves, 2)));
        _expectClaimRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector, bob, 0, leaves[2], _proofOf(leaves, 2));
        // ... and the refusal costs the caller nothing elsewhere.
        _claim(1);
    }

    function test_DuplicateRefusedForSameAndOtherCallerUntilTheLastSecond() public {
        _claim(0);
        bytes32[] memory proof = _proofOf(leaves, 0);
        _expectClaimRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector, alice, 0, leaves[0], proof);
        vm.warp(EXPIRES_AT - 1);
        _expectClaimRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector, alice, 0, leaves[0], proof);
        _expectClaimRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector, bob, 0, leaves[0], proof);
    }

    // ------------------------------------------------------------------ claim: whose leaf, and is it one

    /// @dev Whoever copies a leaf and its proof out of the mempool and goes first gets nothing, under
    ///      any index, and takes nothing from the holder. The order matters: thief first, holder second.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_CopiedLeafIsRefusedAndTheHolderStillClaims(address thief, uint256 index, uint256 at) public {
        vm.assume(thief != address(vm));
        at = bound(at, 0, entries.length - 1);
        Entry memory e = entries[at];
        vm.assume(thief != e.account);
        if (index == e.index) index = e.index + 1;
        bytes32[] memory proof = _proofOf(leaves, at);
        assertTrue(drop.verifyLeaf(leaves[at], proof));

        bytes4 refusal = TimeLockMerkleDropBase.InvalidProof.selector;
        _expectClaimRevert(refusal, thief, index, leaves[at], proof);
        _expectClaimRevert(refusal, thief, e.index, leaves[at], proof);
        // The holder cannot move the leaf to another index either, before or after using it.
        _expectClaimRevert(refusal, e.account, index, leaves[at], proof);
        _claim(at);
        _expectClaimRevert(refusal, e.account, index, leaves[at], proof);
        (address c, bytes32 l,) = drop.claimRecord(e.index);
        assertEq(c, e.account);
        assertEq(l, leaves[at]);
        assertFalse(drop.isClaimed(index));
    }

    /// @dev Every node above the leaves, the root included, passes the Merkle check with its own path.
    ///      None of them is a leaf, so none of them is a claim: not for a stranger, not for a holder.
    /// forge-config: default.fuzz.runs = 500
    function testFuzz_TreeNodesAreNeverClaims(
        uint256 salt,
        uint256 n,
        uint256 level,
        uint256 at,
        address stranger,
        uint256 index
    ) public {
        vm.assume(stranger != address(vm));
        n = bound(n, 2, 33);
        leaves = _makeLeaves(n, salt);
        drop = _deployWithRoot(_rootOf(leaves));
        (bytes32 node, bytes32[] memory path) = _internalNode(leaves, bound(level, 0, 6), at);
        assertTrue(drop.verifyLeaf(node, path), "not a node of this tree");
        at %= n;
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, stranger, index, node, path);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, _holder(at, salt), at, node, path);
        bytes32[] memory proof = _proofOf(leaves, at);
        vm.prank(_holder(at, salt));
        drop.claim(at, leaves[at], proof);
        assertTrue(drop.isClaimed(at));
    }

    /// @dev Everything a claim makes public, offered as a leaf: the siblings on the path.
    function test_ProofElementsAreNotClaimableByWhoeverSeesThem() public {
        _claim(0);
        bytes32[] memory seen = _proofOf(leaves, 0);
        for (uint256 i; i < seen.length; ++i) {
            // The sibling's own path is the rest of the proof after the node below it.
            bytes32[] memory path = new bytes32[](seen.length - i);
            bytes32 below = leaves[0];
            for (uint256 j; j < i; ++j) {
                below = _pair(below, seen[j]);
            }
            path[0] = below;
            for (uint256 j = 1; j < path.length; ++j) {
                path[j] = seen[i + j];
            }
            assertTrue(drop.verifyLeaf(seen[i], path));
            for (uint256 index = 1; index < 5; ++index) {
                _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, index, seen[i], path);
            }
        }
        for (uint256 at = 1; at < 5; ++at) {
            _claim(at);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_LeafForIsTheDocumentedEncodingAndInjective(uint256 i, address a, uint256 j, address b)
        public
        view
    {
        assertEq(drop.leafFor(i, a), _leaf(i, a));
        assertEq(drop.leafFor(i, a) == drop.leafFor(j, b), i == j && a == b);
        // One field changed at a time, which two random pairs never show.
        if (i != j) assertTrue(drop.leafFor(i, a) != drop.leafFor(j, a));
        if (a != b) assertTrue(drop.leafFor(i, a) != drop.leafFor(i, b));
    }

    /// @dev A tree this suite did not build: the output of @openzeppelin/merkle-tree 1.0.8,
    ///      StandardMerkleTree.of(values, ["uint256", "address"]), copied as literals. It shows that a
    ///      tree published in that format is claimable on the shipped code, entry by entry. It says
    ///      nothing about how the launch root was made, whose tree is not published.
    function test_TreeMadeByTheOpenZeppelinLibraryIsClaimable() public {
        TimeLockMerkleDropH23 d = _deployWithRoot(0x96f6bc98b000bd13c0f7b5ee143c8a354c4892f86f6df333bd83a192bc0ad476);
        bytes32 l0 = 0x4728b7ae473b38e41b9612a233e3f9a889f42b464d0955ab3fdc3fc7f4871db1;
        bytes32 l1 = 0xcdd4f9ca3cd0e8f7677ce230b4259ab1b2c6dd7bb7c23500b8938e36ba7131f4;
        bytes32 l2 = 0x7ba420db2b56c582910a8f66a201695001aa481947856be97fbe5153d013c216;
        bytes32 l3 = 0xeeb8ab73d9f95d8ea93ae3e53c406d14d4368811b633843d7b08f50dc82ccf13;
        bytes32 l4 = 0x9754928b11b2ebfa610dd7338bf9728e710c19dbe0f8accde65a6c813f0d306b;
        bytes32 n14 = 0x2b91400110f23abe41f536b66dae5223c9081bffb08cbd216d0fda8d11627126;
        bytes32 n023 = 0xa1d11e1da85d9e0172bd1f7b98b7594ca73c58e83a795bcb1945292e9b827929;
        bytes32 n02 = 0x64a991616c86f476efcc94c2cb3562a2d07b15eb47f4a1c27bc65d7fc8dfd0c1;

        bytes32[] memory three = new bytes32[](3);
        (three[0], three[1], three[2]) = (l2, l3, n14);
        _claimAs(d, address(0x1000), 0, l0, three);
        three[0] = l0;
        _claimAs(d, address(0x1002), 2, l2, three);
        bytes32[] memory two = new bytes32[](2);
        (two[0], two[1]) = (l4, n023);
        _claimAs(d, address(0x1001), 1, l1, two);
        (two[0], two[1]) = (n02, n14);
        _claimAs(d, address(0x1003), 256, l3, two);
        (two[0], two[1]) = (l1, n023);
        _claimAs(d, address(0x1004), type(uint256).max, l4, two);
    }

    function _claimAs(TimeLockMerkleDropH23 d, address who, uint256 index, bytes32 leaf, bytes32[] memory proof)
        internal
    {
        vm.prank(who);
        d.claim(index, leaf, proof);
        (address c, bytes32 l, uint64 at) = d.claimRecord(index);
        assertTrue(d.isClaimed(index));
        assertEq(abi.encode(c, l, at), abi.encode(who, leaf, block.timestamp));
    }

    function test_ClaimRefusesEther() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1}(abi.encodeCall(drop.claim, (0, leaves[0], _proofOf(leaves, 0))));
        assertFalse(ok);
        assertFalse(drop.isClaimed(0));
    }

    // ------------------------------------------------------------------ claim: proofs

    function test_EmptyAndZeroInputsAreInvalidProofs() public {
        bytes32[] memory none = new bytes32[](0);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, 0, bytes32(0), none);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, 0, leaves[0], none);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, 0, bytes32(0), new bytes32[](3));
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, 0, leaves[0], new bytes32[](600));
    }

    /// @dev "Same proof cannot forge two leaves": in any tree, a leaf's proof proves that leaf only.
    /// forge-config: default.fuzz.runs = 300
    function testFuzz_AProofProvesOnlyItsOwnLeaf(uint256 salt, uint256 n, uint256 at, bytes32 other) public {
        n = bound(n, 2, 33);
        at = bound(at, 0, n - 1);
        bytes32[] memory set = _makeLeaves(n, salt);
        TimeLockMerkleDropH23 d = _deployWithRoot(_rootOf(set));
        bytes32[] memory proof = _proofOf(set, at);
        for (uint256 j; j < n; ++j) {
            assertEq(d.verifyLeaf(set[j], proof), j == at);
        }
        if (other != set[at]) assertFalse(d.verifyLeaf(other, proof));
        // Another holder, with a leaf and an index that are truly theirs, cannot use this proof.
        uint256 wrong = (at + 1) % n;
        vm.prank(_holder(wrong, salt));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        d.claim(wrong, set[wrong], proof);
        vm.prank(_holder(at, salt));
        d.claim(at, set[at], proof);
        assertTrue(d.isClaimed(at));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_DamagedProofIsRefused(uint256 leafAt, uint256 element, uint8 bit, bytes32 extra) public {
        leafAt = bound(leafAt, 0, leaves.length - 1);
        address who = entries[leafAt].account;
        bytes32[] memory good = _proofOf(leaves, leafAt);
        element = bound(element, 0, good.length - 1);

        bytes32[] memory flipped = _proofOf(leaves, leafAt);
        flipped[element] ^= bytes32(uint256(1) << bit);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, who, leafAt, leaves[leafAt], flipped);

        bytes32[] memory shorter = new bytes32[](good.length - 1);
        bytes32[] memory longer = new bytes32[](good.length + 1);
        for (uint256 i; i < good.length; ++i) {
            if (i < shorter.length) shorter[i] = good[i];
            longer[i] = good[i];
        }
        longer[good.length] = extra;
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, who, leafAt, leaves[leafAt], shorter);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, who, leafAt, leaves[leafAt], longer);
        _claim(leafAt); // and the undamaged proof still works after all that
    }

    function test_ReorderedProofIsRefused() public {
        bytes32[] memory proof = _proofOf(leaves, 0);
        (proof[0], proof[1]) = (proof[1], proof[0]);
        _expectClaimRevert(TimeLockMerkleDropBase.InvalidProof.selector, alice, 0, leaves[0], proof);
    }

    // ------------------------------------------------------------------ bitmap

    /// @dev Reads what the claims wrote rather than assuming a storage layout.
    function test_BitmapPacks256IndicesInOneWord() public {
        // Three indices of one word, then its neighbours on either side.
        _plantForAlice([uint256(256), 257, 511, 255, 512]);
        vm.record();
        _claim(0);
        (, bytes32[] memory first) = vm.accesses(address(drop));
        vm.record();
        _claim(1);
        (, bytes32[] memory second) = vm.accesses(address(drop));
        _claim(2);

        bytes32 shared;
        uint256 found;
        for (uint256 i; i < first.length; ++i) {
            for (uint256 j; j < second.length; ++j) {
                if (first[i] == second[j]) {
                    shared = first[i];
                    ++found;
                }
            }
        }
        assertEq(found, 1, "two claims in one word share exactly the bitmap slot");
        assertEq(uint256(vm.load(address(drop), shared)), (1 << 0) | (1 << 1) | (1 << 255));

        // The neighbours on either side of the word are other words.
        _claim(3);
        _claim(4);
        assertEq(uint256(vm.load(address(drop), shared)), (1 << 0) | (1 << 1) | (1 << 255));
    }

    function test_BitmapEdgeIndices() public {
        uint256[5] memory edges = [uint256(0), 255, 256, type(uint256).max - 255, type(uint256).max];
        _plantForAlice(edges);
        for (uint256 i; i < edges.length; ++i) {
            assertFalse(drop.isClaimed(edges[i]));
            _claim(i);
            for (uint256 j; j < edges.length; ++j) {
                assertEq(drop.isClaimed(edges[j]), j <= i);
            }
        }
        assertFalse(drop.isClaimed(1));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
    }

    // ------------------------------------------------------------------ ether and the sweep

    function test_ReceiveAnnouncesEtherInEveryPhase() public {
        vm.deal(alice, 3);
        uint256[3] memory times = [uint256(UNLOCK_AT - 1), UNLOCK_AT, EXPIRES_AT];
        for (uint256 i; i < 3; ++i) {
            vm.warp(times[i]);
            vm.expectEmit(address(drop));
            emit Received(alice, 1);
            vm.prank(alice);
            (bool ok,) = address(drop).call{value: 1}("");
            assertTrue(ok);
        }
        assertEq(address(drop).balance, 3);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_SweepNeedsOwnerAndExpiry(address caller, uint256 ts, uint96 amount) public {
        vm.assume(caller != address(vm));
        vm.warp(ts);
        vm.deal(address(drop), amount);
        address payable to = payable(makeAddr("sweep recipient"));
        // A stranger is refused at every instant, with or without anything to take.
        if (caller != OWNER) {
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller));
            vm.prank(caller);
            drop.sweepAfterExpiry(to);
        }
        assertEq(address(drop).balance, amount);
        if (ts < EXPIRES_AT) vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(to);
        assertEq(to.balance, ts < EXPIRES_AT ? 0 : amount);
        assertEq(address(drop).balance + to.balance, amount);
    }

    function test_SweepOneSecondEitherSideOfExpiry() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        drop.sweepAfterExpiry(payable(bob));
        vm.warp(EXPIRES_AT);
        vm.expectEmit(address(drop));
        emit Swept(bob, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 ether);
    }

    function test_SweepRepeatsAndTakesOnlyWhatIsThere() public {
        vm.warp(EXPIRES_AT);
        vm.startPrank(OWNER);
        drop.sweepAfterExpiry(payable(bob)); // nothing yet: harmless
        assertEq(bob.balance, 0);
        vm.deal(address(drop), 1 wei);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 wei);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 wei);
        vm.deal(address(drop), type(uint128).max); // late ether is not stuck
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, type(uint128).max);
        vm.stopPrank();
    }

    function test_SweepLeavesClaimsAlone() public {
        _claim(0);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        (address c, bytes32 l, uint64 at) = drop.claimRecord(0);
        assertTrue(drop.isClaimed(0));
        assertEq(abi.encode(c, l, at), abi.encode(alice, leaves[0], uint64(UNLOCK_AT)));
    }

    function test_ClaimantGainsNoRightToEther() public {
        _claim(0);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 0);
    }

    /// @dev The re-entering contract is the owner, so only the guard can be what stops it.
    function test_ReentrantOwnerIsStoppedByTheGuard() public {
        OwnerReenterer attacker = new OwnerReenterer(drop);
        vm.prank(OWNER);
        drop.transferOwnership(address(attacker));
        vm.deal(address(drop), 2 ether);
        vm.warp(EXPIRES_AT);
        attacker.sweep();
        assertEq(attacker.attempts(), 1);
        assertFalse(attacker.reentered());
        assertEq(attacker.reason(), abi.encodeWithSignature("ReentrancyGuardReentrantCall()"));
        assertEq(address(attacker).balance, 2 ether);
        vm.deal(address(drop), 1 ether);
        attacker.sweep(); // the guard is released afterwards
        assertEq(address(attacker).balance, 3 ether);
    }

    function test_EtherReturnedDuringASweepIsSweptNextTime() public {
        BouncingRecipient bouncer = new BouncingRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.startPrank(OWNER);
        drop.sweepAfterExpiry(payable(address(bouncer)));
        assertEq(address(bouncer).balance, 1 ether - 1);
        assertEq(address(drop).balance, 1);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1);
        vm.stopPrank();
    }

    function test_SweepRightFollowsOwnership() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        drop.transferOwnership(alice);

        vm.prank(OWNER);
        drop.transferOwnership(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OWNER));
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        vm.prank(alice);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 ether);
    }

    // ------------------------------------------------------------------ a wallet's gas

    function test_WalletGas_Claim() public {
        bytes memory data = abi.encodeCall(drop.claim, (0, leaves[0], _proofOf(leaves, 0)));
        assertSameAtWalletGas(alice, address(drop), data);
        assertFalse(drop.isClaimed(0)); // the helper left nothing behind
    }

    function test_WalletGas_Fund() public {
        vm.deal(alice, 1 ether);
        assertSameAtWalletGas(alice, address(drop), 1 ether, "");
    }

    function test_WalletGas_SweepToWallet() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(bob))));
    }

    /// @dev The sweep checks a failed call, so the recipient needing much gas is the case that matters.
    function test_WalletGas_SweepToRecipientThatNeedsGas() public {
        HungryRecipient hungry = new HungryRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        bytes memory data = abi.encodeCall(drop.sweepAfterExpiry, (payable(address(hungry))));
        assertSameAtWalletGas(OWNER, address(drop), data);

        // At every limit the sweep is all or nothing, and the limits tried cover both.
        uint256 paid;
        uint256 refused;
        for (uint256 limit = 25_000; limit <= 425_000; limit += 25_000) {
            uint256 start = vm.snapshotState();
            vm.prank(OWNER);
            (bool ok,) = address(drop).call{gas: limit}(data);
            if (ok) ++paid;
            else ++refused;
            assertEq(hungry.received(), ok ? 1 ether : 0);
            assertEq(address(drop).balance, ok ? 0 : 1 ether);
            vm.revertToStateAndDelete(start);
        }
        assertGt(paid, 0);
        assertGt(refused, 0);
    }
}
