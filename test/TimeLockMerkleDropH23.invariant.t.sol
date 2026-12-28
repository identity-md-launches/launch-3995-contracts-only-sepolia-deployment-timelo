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
    mapping(bytes32 => bool) public used;

    uint256 public surprises;
    string public firstSurprise;
    mapping(bytes4 => uint256) public refusals;
    uint256 public sweepsDone;

    constructor(TimeLockMerkleDropH23 drop_, bytes32[] memory leaves_) {
        drop = drop_;
        leaves = leaves_;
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

    function claim(uint256 who, uint256 indexAt, uint256 leafAt) external {
        address from = actors[who % actors.length];
        uint256 index = indices[indexAt % indices.length];
        leafAt %= leaves.length;
        bytes32 leaf = leaves[leafAt];
        bytes4 refusal = _claimRefusal(index);
        if (refusal == 0 && used[leaf]) refusal = TimeLockMerkleDropBase.LeafAlreadyClaimed.selector;
        _send(from, 0, abi.encodeCall(drop.claim, (index, leaf, _proofOf(leaves, leafAt))), refusal, "claim");
        if (refusal == 0) {
            claimed[index] = true;
            used[leaf] = true;
            claimedIndices.push(index);
            // forge-lint: disable-next-line(unsafe-typecast)
            expected[index] = Expected(from, leaf, uint64(time));
        }
    }

    /// @dev A real proof offered for a different leaf, or a made-up leaf.
    function forgedClaim(uint256 who, uint256 indexAt, uint256 leafAt, bytes32 madeUp) external {
        leafAt %= leaves.length;
        bytes32 leaf = uint256(madeUp) % 2 == 0 ? leaves[(leafAt + 1) % leaves.length] : keccak256(abi.encode(madeUp));
        uint256 index = indices[indexAt % indices.length];
        bytes4 refusal = _claimRefusal(index);
        if (refusal == 0) refusal = TimeLockMerkleDropBase.InvalidProof.selector;
        bytes memory data = abi.encodeCall(drop.claim, (index, leaf, _proofOf(leaves, leafAt)));
        _send(actors[who % actors.length], 0, data, refusal, "forged claim");
    }

    function sweep(uint256 who, uint256 to) external {
        // Half of the calls come from the owner, or a run would seldom see a sweep.
        address from = who % 2 == 0 ? owner : actors[(who / 2) % actors.length];
        uint256 pick = to % (recipients.length + 2);
        address target =
            pick < recipients.length ? recipients[pick] : (pick == recipients.length ? address(refusing) : address(0));
        bytes4 refusal;
        if (from != owner) refusal = Ownable.OwnableUnauthorizedAccount.selector;
        else if (time < EXPIRES_AT) refusal = TimeLockMerkleDropBase.NotExpired.selector;
        else if (target == address(0)) refusal = TimeLockMerkleDropBase.ZeroRecipient.selector;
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

    // ------------------------------------------------------------------ for the invariants

    function claimedCount() external view returns (uint256) {
        return claimedIndices.length;
    }

    function indexCount() external view returns (uint256) {
        return indices.length;
    }

    function leafCount() external view returns (uint256) {
        return leaves.length;
    }

    function received() external view returns (uint256 sum) {
        for (uint256 i; i < recipients.length; ++i) {
            sum += recipients[i].balance;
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
        bytes32[] memory leaves = _makeLeaves(7, 23);
        drop = _deployWithRoot(_rootOf(leaves));
        handler = new DropHandler(drop, leaves);

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = handler.passTime.selector;
        selectors[1] = handler.jumpToEdge.selector;
        selectors[2] = handler.fund.selector;
        selectors[3] = handler.forceEther.selector;
        selectors[4] = handler.claim.selector;
        selectors[5] = handler.claim.selector;
        selectors[6] = handler.claim.selector;
        selectors[7] = handler.forgedClaim.selector;
        selectors[8] = handler.sweep.selector;
        selectors[9] = handler.handOver.selector;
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

    /// @notice One leaf, one index: published leaves never yield more claims than there are leaves.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_ClaimedLeavesAreDistinct() public view {
        uint256 n = handler.claimedCount();
        assertLe(n, handler.leafCount());
        for (uint256 i; i < n; ++i) {
            (, bytes32 a,) = drop.claimRecord(handler.claimedIndices(i));
            assertTrue(drop.leafUsed(a));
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
        handler.claim(1, 0, 0);
        handler.sweep(0, 0);
        handler.jumpToEdge();
        handler.claim(1, 0, 0);
        assertEq(handler.refusals(TimeLockMerkleDropBase.NotYetUnlocked.selector), 2);
        handler.jumpToEdge();
        handler.claim(1, 0, 0);
        handler.claim(2, 0, 1); // index taken
        handler.claim(2, 1, 0); // leaf taken
        handler.forgedClaim(2, 1, 2, bytes32(0));
        handler.jumpToEdge();
        handler.claim(2, 10, 1);
        handler.sweep(0, 0);
        handler.forceEther(1 ether);
        assertEq(address(drop).balance, 6 ether);
        handler.handOver(1, 1); // not the owner
        handler.handOver(0, 3); // to the contract that re-enters
        handler.jumpToEdge();
        handler.claim(2, 2, 2);
        handler.sweep(3, 0); // not the owner
        handler.sweep(0, 3); // recipient refuses
        handler.sweep(0, 4); // zero recipient
        handler.sweep(0, 2); // re-entering owner is paid once
        handler.fund(2, 1 ether);
        handler.sweep(0, 0);

        assertEq(handler.claimedCount(), 2);
        assertEq(handler.sweepsDone(), 2);
        assertEq(address(handler.greedy()).balance, 6 ether);
        assertEq(handler.refusals(TimeLockMerkleDropBase.AlreadyClaimed.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.LeafAlreadyClaimed.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.InvalidProof.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.DropExpired.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.NotExpired.selector), 2);
        assertEq(handler.refusals(TimeLockMerkleDropBase.ZeroRecipient.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropBase.SweepFailed.selector), 1);
        assertEq(handler.refusals(Ownable.OwnableUnauthorizedAccount.selector), 2);
        invariant_EtherIsConservedAndLockedUntilExpiry();
        invariant_RecordsAreExactAndFinal();
        invariant_ClaimedLeavesAreDistinct();
        invariant_NoSurprisesAndNothingFixedMoves();
    }
}
