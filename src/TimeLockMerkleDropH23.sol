// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropBase
/// @notice Time-locked Merkle claim vault logic. Holds no token and charges no fee: a claim only
///         records, once per index and once per leaf, that a leaf of the Merkle tree was proven
///         inside the validity window. The deployed contract is {TimeLockMerkleDropH23}; the root is
///         a constructor parameter of this abstract base only so tests can build trees they know.
abstract contract TimeLockMerkleDropBase is Ownable, ReentrancyGuard {
    struct ClaimRecord {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    uint8 public constant DROP_HOUR = 23;
    /// @notice 2026-12-31T16:00:00Z, first second at which claims are accepted.
    uint256 public constant UNLOCK_AT = 1798732800;
    /// @notice 2027-01-01T16:00:00Z, first second at which claims are refused (UNLOCK_AT + 86400).
    uint256 public constant EXPIRES_AT = 1798819200;

    bytes32 public immutable MERKLE_ROOT;

    /// @dev Packed claim bitmap: bit (index % 256) of word (index / 256).
    mapping(uint256 => uint256) private _claimedBitmap;
    mapping(uint256 => ClaimRecord) private _records;
    /// @dev Injective binding: a leaf can be claimed under at most one index.
    mapping(bytes32 => bool) public leafUsed;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Received(address indexed from, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error LeafAlreadyClaimed();
    error NotExpired();
    error ZeroRecipient();
    error SweepFailed();

    constructor(bytes32 root, address owner_) Ownable(owner_) {
        MERKLE_ROOT = root;
    }

    /// @notice Optional native ETH funding; only ever leaves through {sweepAfterExpiry}.
    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    function symbol() external pure returns (string memory) {
        return "TLMD23";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        uint256 bit = uint256(1) << (index % 256);
        return _claimedBitmap[index / 256] & bit != 0;
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage r = _records[index];
        return (r.claimant, r.leaf, r.claimedAt);
    }

    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public view returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (!MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();
        if (leafUsed[leaf]) revert LeafAlreadyClaimed();

        _claimedBitmap[index / 256] |= uint256(1) << (index % 256);
        leafUsed[leaf] = true;
        uint64 claimedAt = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, leaf: leaf, claimedAt: claimedAt});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the whole native ETH balance to `to`, only once the window has closed.
    function sweepAfterExpiry(address payable to) external nonReentrant onlyOwner {
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0)) revert ZeroRecipient();
        uint256 amount = address(this).balance;
        emit Swept(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}

/// @title TimeLockMerkleDropH23
/// @notice Hour 23 of 24, Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
///         "Injective Leaf Binding: Same Proof Cannot Forge Two Leaves". Zero constructor arguments,
///         non-pausable, non-upgradeable, no token, no fees.
contract TimeLockMerkleDropH23 is TimeLockMerkleDropBase {
    bytes32 public constant H23_MERKLE_ROOT = 0x95a9da20f8f40f9111b36cfeb8a1b551ddd12b9e43faa813f9176dea8491bed5;
    /// @notice The launch owner, only able to call {sweepAfterExpiry} (and standard Ownable transfers).
    address public constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    constructor() TimeLockMerkleDropBase(H23_MERKLE_ROOT, LAUNCH_OWNER) {}
}
