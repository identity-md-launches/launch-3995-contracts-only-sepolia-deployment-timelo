// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropBase, TimeLockMerkleDropH23} from "../src/TimeLockMerkleDropH23.sol";
import {DropFixture} from "./DropFixture.sol";

/// @dev Can be made the owner, and tries to take a second sweep and a claim while it is being paid.
contract GreedyRecipient {
    TimeLockMerkleDropH23 internal immutable DROP;
    uint256 public reentriesThatWorked;

    constructor(TimeLockMerkleDropH23 drop) {
        DROP = drop;
    }

    receive() external payable {
        (bool swept,) = address(DROP).call(abi.encodeCall(DROP.sweepAfterExpiry, (payable(this))));
        (bool claimed,) = address(DROP).call(abi.encodeCall(DROP.claim, (0, DROP.MERKLE_ROOT(), new bytes32[](0))));
        if (swept || claimed) ++reentriesThatWorked;
    }
}

contract RefusingRecipient {
    receive() external payable {
        revert("refused");
    }
}

/// @notice Drives the drop at random and predicts every outcome from the brief. A call that does not do
///         what was predicted is counted, not asserted, so it cannot vanish as a discarded revert.
contract DropHandler is DropFixture {
    struct Expected {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH23 public immutable drop;
    GreedyRecipient public immutable greedy;
    RefusingRecipient public immutable refusing;

    Entry[] internal entries;
    bytes32[] internal leaves;
    uint256[] public indices;
    address[] public recipients;
    address[] internal actors;

    // What should be true, kept without reading the contract.
    uint256 public time;
    uint256 public funded;
    uint256 public swept;
    address public owner = OWNER;
    uint256[] public claimedIndices;
    mapping(uint256 => bool) public claimed;
    mapping(uint256 => Expected) public expected;
    /// @dev Who the tree says may claim an index; an index may be listed for more than one account.
    mapping(uint256 => mapping(address => bool)) public entitled;

    uint256 public surprises;
    string public firstSurprise;
    mapping(bytes4 => uint256) public refusals;
    uint256 public sweepsDone;

    constructor(TimeLockMerkleDropH23 drop_, Entry[] memory entries_) {
        drop = drop_;
        leaves = _leavesOf(entries_);
        for (uint256 i; i < entries_.length; ++i) {
            entries.push(entries_[i]);
            entitled[entries_[i].index][entries_[i].account] = true;
        }
        greedy = new GreedyRecipient(drop_);
        refusing = new RefusingRecipient();
        time = UNLOCK_AT - 2 hours;
        indices = [uint256(0), 1, 2, 3, 255, 256, 257, 511, 512, type(uint256).max - 1, type(uint256).max];
        actors = [OWNER, address(0xA11CE), address(0xB0B), address(greedy)];
        recipients = [address(0x5EE9), address(0x5EEA), address(greedy)];
    }

    // ------------------------------------------------------------------ actions

    function passTime(uint256 step) external {
        time += bound(step, 0, 3 hours);
    }

    /// @dev Lands on the four seconds where the rules change.
    function jumpToEdge() external {
        uint256[4] memory edges = [UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT];
        for (uint256 i; i < 4; ++i) {
            if (time < edges[i]) {
                time = edges[i];
                return;
            }
        }
    }

    function fund(uint256 who, uint256 amount) external {
        amount = bound(amount, 0, 1000 ether);
        address from = actors[bound(who, 0, 2)];
        vm.deal(from, amount);
        _send(from, amount, "", 0, "fund");
        funded += amount;
    }

    /// @dev Ether that arrives without a call, as a block reward or a self-destruct brings it.
    function forceEther(uint256 amount) external {
        amount = bound(amount, 0, 1 ether);
        vm.deal(address(drop), address(drop).balance + amount);
        funded += amount;
    }

    /// @dev A holder claims what the tree gives them.
    function claimOwn(uint256 leafAt) external {
        leafAt %= leaves.length;
        Entry memory e = entries[leafAt];
        _claim(e.account, e.index, leaves[leafAt], _proofOf(leaves, leafAt), true, "own claim");
    }

    /// @dev Any caller offers any published leaf, with its valid proof, under any index.
    function claimAny(uint256 who, uint256 indexAt, uint256 leafAt) external {
        address from = actors[who % actors.length];
        uint256 index = indices[indexAt % indices.length];
        leafAt %= leaves.length;
        bool theirs = entries[leafAt].account == from && entries[leafAt].index == index;
        _claim(from, index, leaves[leafAt], _proofOf(leaves, leafAt), theirs, "claim of any leaf");
    }

    /// @dev Any caller offers a node of the tree, up to the root, with the path that proves it.
    function claimNode(uint256 who, uint256 indexAt, uint256 level, uint256 at) external {
        (bytes32 node, bytes32[] memory path) = _internalNode(leaves, level % 4, at);
        if (!drop.verifyLeaf(node, path) && surprises++ == 0) firstSurprise = "node does not verify";
        _claim(actors[who % actors.length], indices[indexAt % indices.length], node, path, false, "claim of a node");
    }

    /// @dev A holder, at their own index, offers their leaf with someone else's proof, or a made-up leaf
    ///      with their proof: only the Merkle check or the binding, one at a time, can refuse it.
    function forgedClaim(uint256 leafAt, bytes32 madeUp) external {
        leafAt %= leaves.length;
        Entry memory e = entries[leafAt];
        if (uint256(madeUp) % 2 == 0) {
            bytes32[] memory other = _proofOf(leaves, (leafAt + 1) % leaves.length);
            _claim(e.account, e.index, leaves[leafAt], other, false, "claim with another proof");
        } else {
            bytes32 leaf = keccak256(abi.encode(madeUp));
            _claim(e.account, e.index, leaf, _proofOf(leaves, leafAt), false, "claim of a made-up leaf");
        }
    }

    function sweep(uint256 who, uint256 to) external {
        // Half of the calls come from the owner, or a run would seldom see a sweep.
        address from = who % 2 == 0 ? owner : actors[(who / 2) % actors.length];
        uint256 pick = to % (recipients.length + 3);
        address target = address(0);
        if (pick < recipients.length) target = recipients[pick];
        else if (pick == recipients.length) target = address(refusing);
        else if (pick == recipients.length + 1) target = address(drop);
        bytes4 refusal;
        if (from != owner) refusal = Ownable.OwnableUnauthorizedAccount.selector;
        else if (time < EXPIRES_AT) refusal = TimeLockMerkleDropBase.NotExpired.selector;
        else if (target == address(0)) refusal = TimeLockMerkleDropBase.ZeroRecipient.selector;
        else if (target == address(drop)) refusal = TimeLockMerkleDropBase.SelfRecipient.selector;
        else if (target == address(refusing)) refusal = TimeLockMerkleDropBase.SweepFailed.selector;
        _send(from, 0, abi.encodeCall(drop.sweepAfterExpiry, (payable(target))), refusal, "sweep");
        if (refusal == 0) {
            swept = funded;
            ++sweepsDone;
        }
    }

    function handOver(uint256 who, uint256 to) external {
        address from = actors[who % actors.length];
        address next = actors[to % actors.length];
        bytes4 refusal = from == owner ? bytes4(0) : Ownable.OwnableUnauthorizedAccount.selector;
        _send(from, 0, abi.encodeCall(drop.transferOwnership, (next)), refusal, "hand over");
        if (refusal == 0) owner = next;
    }

    function renounce(uint256 who) external {
        address from = actors[who % actors.length];
        bytes4 refusal = from == owner
            ? TimeLockMerkleDropBase.RenounceDisabled.selector
            : Ownable.OwnableUnauthorizedAccount.selector;
        _send(from, 0, abi.encodeCall(drop.renounceOwnership, ()), refusal, "renounce");
    }

    // ------------------------------------------------------------------ for the invariants

    function claimedCount() external view returns (uint256) {
        return claimedIndices.length;
    }

    function indexCount() external view returns (uint256) {
        return indices.length;
    }

    function received() external view returns (uint256 sum) {
        for (uint256 i; i < recipients.length; ++i) {
            sum += recipients[i].balance;
        }
    }

    /// @param good Whether the tree gives `from` this index and `leaf` and `proof` are the ones for it.
    function _claim(address from, uint256 index, bytes32 leaf, bytes32[] memory proof, bool good, string memory what)
        private
    {
        bytes4 refusal = _claimRefusal(index);
        if (refusal == 0 && !good) refusal = TimeLockMerkleDropBase.InvalidProof.selector;
        _send(from, 0, abi.encodeCall(drop.claim, (index, leaf, proof)), refusal, what);
        if (refusal == 0) {
            claimed[index] = true;
            claimedIndices.push(index);
            // forge-lint: disable-next-line(unsafe-typecast)
            expected[index] = Expected(from, leaf, uint64(time));
        }
    }

    function _claimRefusal(uint256 index) private view returns (bytes4) {
        if (time < UNLOCK_AT) return TimeLockMerkleDropBase.NotYetUnlocked.selector;
        if (time >= EXPIRES_AT) return TimeLockMerkleDropBase.DropExpired.selector;
        if (claimed[index]) return TimeLockMerkleDropBase.AlreadyClaimed.selector;
        return 0;
    }

    function _send(address from, uint256 value, bytes memory data, bytes4 refusal, string memory what) private {
        vm.warp(time);
        vm.prank(from);
        (bool ok, bytes memory ret) = address(drop).call{value: value}(data);
        bool asPredicted = refusal == 0 ? ok : (!ok && ret.length >= 4 && bytes4(ret) == refusal);
        if (refusal != 0) ++refusals[refusal];
        if (!asPredicted) {
            if (surprises++ == 0) firstSurprise = what;
        }
    }
}

contract TimeLockMerkleDropH23InvariantTest is DropFixture {
    TimeLockMerkleDropH23 internal drop;
    DropHandler internal handler;

    function setUp() public {
        Entry[] memory entries = new Entry[](7);
        entries[0] = Entry(0, address(0xA11CE));
        entries[1] = Entry(1, address(0xB0B));
        entries[2] = Entry(2, OWNER);
        entries[3] = Entry(255, address(0xA11CE));
        entries[4] = Entry(256, address(0xB0B));
        entries[5] = Entry(type(uint256).max, address(0xA11CE));
        entries[6] = Entry(0, address(0xB0B)); // index 0 is listed twice: whoever is first has it
        drop = _deployWithRoot(_rootOf(_leavesOf(entries)));
        handler = new DropHandler(drop, entries);

        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = handler.passTime.selector;
        selectors[1] = handler.jumpToEdge.selector;
        selectors[2] = handler.fund.selector;
        selectors[3] = handler.forceEther.selector;
        selectors[4] = handler.claimOwn.selector;
        selectors[5] = handler.claimOwn.selector;
        selectors[6] = handler.claimAny.selector;
        selectors[7] = handler.claimNode.selector;
        selectors[8] = handler.forgedClaim.selector;
        selectors[9] = handler.sweep.selector;
        selectors[10] = handler.handOver.selector;
        selectors[11] = handler.renounce.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice Every ether that came in is either still here or was paid to a chosen recipient, and
    ///         none leaves before expiry.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_EtherIsConservedAndLockedUntilExpiry() public view {
        assertEq(address(drop).balance, handler.funded() - handler.swept(), "balance is not what is owed");
        assertEq(handler.received(), handler.swept(), "swept ether went somewhere else");
        if (handler.time() < EXPIRES_AT) assertEq(address(drop).balance, handler.funded(), "ether left early");
    }

    /// @notice Every accepted claim keeps its first record for ever and no other index has one.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_RecordsAreExactAndFinal() public view {
        for (uint256 i; i < handler.indexCount(); ++i) {
            uint256 index = handler.indices(i);
            (address c, bytes32 l, uint64 at) = drop.claimRecord(index);
            (address ec, bytes32 el, uint64 eat) = handler.expected(index);
            assertEq(drop.isClaimed(index), handler.claimed(index), "bitmap");
            assertEq(abi.encode(c, l, at), abi.encode(ec, el, eat), "record");
            if (drop.isClaimed(index)) assertTrue(at >= UNLOCK_AT && at < EXPIRES_AT, "claimed outside the window");
        }
    }

    /// @notice An index only ever goes to an account the tree lists for it, recorded with that account's
    ///         own leaf, so there are never more claims than indices in the tree and no leaf has two.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_EveryClaimBelongsToItsHolder() public view {
        uint256 n = handler.claimedCount();
        assertLe(n, 6, "more claims than indices in the tree");
        for (uint256 i; i < n; ++i) {
            uint256 index = handler.claimedIndices(i);
            (address c, bytes32 a,) = drop.claimRecord(index);
            assertTrue(handler.entitled(index, c), "claimed by an account the tree does not list");
            assertEq(a, _leaf(index, c), "recorded leaf is not the claimant's");
            for (uint256 j = i + 1; j < n; ++j) {
                (, bytes32 b,) = drop.claimRecord(handler.claimedIndices(j));
                assertTrue(a != b, "one leaf under two indices");
            }
        }
    }

    /// @notice Every call was accepted or refused exactly as the brief says, re-entry never works, and
    ///         what is meant to be fixed stays fixed.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_NoSurprisesAndNothingFixedMoves() public view {
        assertEq(handler.surprises(), 0, handler.firstSurprise());
        assertEq(handler.greedy().reentriesThatWorked(), 0, "re-entry worked");
        assertEq(drop.owner(), handler.owner());
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD23");
        assertEq(drop.DROP_HOUR(), 23);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
    }

    /// @dev The invariants are only worth something if the handler reaches every outcome: one scripted
    ///      life of the drop that takes each branch, checked by the same invariants.
    function test_HandlerReachesEveryOutcome() public {
        handler.fund(1, 5 ether);
        handler.claimOwn(0);
        handler.sweep(0, 0);
        handler.jumpToEdge();
        handler.claimOwn(0);
        assertEq(handler.refusals(TimeLockMerkleDropBase.NotYetUnlocked.selector), 2);

        handler.jumpToEdge(); // UNLOCK_AT: everything that is not the holder's own claim goes first
        handler.claimAny(2, 0, 0); // someone else's leaf, at its index
        handler.claimAny(2, 7, 0); // and parked under a foreign one
        handler.claimAny(1, 1, 0); // the holder's leaf, at another index
        for (uint256 level; level < 4; ++level) {
            handler.claimNode(3, 3, level, 0); // up to the root
        }
        handler.forgedClaim(0, bytes32(0));
        handler.forgedClaim(0, bytes32(uint256(1)));
        assertEq(handler.refusals(TimeLockMerkleDropBase.InvalidProof.selector), 9);
        assertEq(handler.claimedCount(), 0);
        handler.claimOwn(0); // none of it got in the holder's way
        handler.claimOwn(0);
        handler.claimOwn(6); // a leaf of their own, for an index already gone
        assertEq(handler.refusals(TimeLockMerkleDropBase.AlreadyClaimed.selector), 2);

        handler.jumpToEdge(); // EXPIRES_AT - 1
        handler.claimAny(1, 10, 5);
        handler.sweep(0, 0);
        handler.forceEther(1 ether);
        assertEq(address(drop).balance, 6 ether);
        handler.handOver(1, 1); // not the owner
        handler.handOver(0, 3); // to the contract that re-enters
        handler.jumpToEdge(); // EXPIRES_AT
        handler.claimOwn(1);
        handler.sweep(3, 0); // not the owner
        handler.sweep(0, 3); // recipient refuses
        handler.sweep(0, 4); // the drop itself
        handler.sweep(0, 5); // zero recipient
        handler.sweep(0, 2); // re-entering owner is paid once
        handler.renounce(3);
        handler.renounce(1); // not the owner
        handler.fund(2, 1 ether);
        handler.sweep(0, 0);

        assertEq(handler.claimedCount(), 2);
        assertEq(handler.sweepsDone(), 2);
        assertEq(address(handler.greedy()).balance, 6 ether);
        assertEq(handler.refusals(TimeLockMerkleDropBase.DropExpired.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.NotExpired.selector), 2);
        assertEq(handler.refusals(TimeLockMerkleDropBase.ZeroRecipient.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.SelfRecipient.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.SweepFailed.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.RenounceDisabled.selector), 1);
        assertEq(handler.refusals(Ownable.OwnableUnauthorizedAccount.selector), 3);
        invariant_EtherIsConservedAndLockedUntilExpiry();
        invariant_RecordsAreExactAndFinal();
        invariant_EveryClaimBelongsToItsHolder();
        invariant_NoSurprisesAndNothingFixedMoves();
    }
}
