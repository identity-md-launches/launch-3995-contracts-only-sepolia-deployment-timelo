# TimeLockMerkleDropH23 (TLMD23)

Hour 23 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
**"Hour 23 — Injective Leaf Binding: Same Proof Cannot Forge Two Leaves"**.

A contracts-only Sepolia (chain id 11155111) launch of one contract, `TimeLockMerkleDropH23`
(`src/TimeLockMerkleDropH23.sol`). It is a non-token, time-locked Merkle **claim record**. It mints
no token, holds no protocol token and charges no fees. It cannot be paused or upgraded and uses no
proxy, DELEGATECALL or SELFDESTRUCT.

## Deployment parameters

| Item | Value |
| --- | --- |
| Contract (Solidity name) | `TimeLockMerkleDropH23` |
| Constructor arguments | none. The constructor never reads `block.timestamp` |
| `DROP_HOUR` | 23 |
| `UNLOCK_AT` | 1798732800 (2026-12-31T16:00:00Z) |
| `EXPIRES_AT` | 1798819200 (2027-01-01T16:00:00Z), exactly 86400 s after unlock |
| `MERKLE_ROOT` | `0x95a9da20f8f40f9111b36cfeb8a1b551ddd12b9e43faa813f9176dea8491bed5` |
| Owner (constant `LAUNCH_OWNER`) | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` (the launch owner) |
| `symbol()` / `totalSupply()` | `"TLMD23"` / `0` |
| Compiler | solc 0.8.26 is pinned in `foundry.toml`. Sources use `pragma ^0.8.24`, so they match the brief's 0.8.24 and the protected checks' 0.8.26. `bytecode_hash = "none"`, optimizer 200 runs |

The contract takes no constructor arguments, so the owner is a compile-time constant passed to
OpenZeppelin `Ownable(owner_)`. It is never `msg.sender` (the factory) or `tx.origin`.
`script/DeployTimeLockMerkleDropH23.s.sol` is a reference deploy only. IMD's factory deploys the
built bytecode.

## Behaviour

- `isWindowOpen()` is `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`.
- `claim(index, leaf, proof)` checks, in this order:
  1. `NotYetUnlocked` if `block.timestamp < UNLOCK_AT`
  2. `DropExpired` if `block.timestamp >= EXPIRES_AT`
  3. `AlreadyClaimed` if the index's bit is set in the packed bitmap (`index / 256` word, `index % 256` bit)
  4. `InvalidProof` if `leaf != leafFor(index, msg.sender)`, i.e. the supplied value is not the
     caller's own leaf for that index (this refuses the root, any internal node and anyone else's leaf)
  5. `InvalidProof` if `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` fails

  If all checks pass, it sets the bit, stores
  `(msg.sender, leaf, uint64(block.timestamp))` and emits
  `DropClaimed(23, index, claimant, leaf, claimedAt)`.
- `verifyLeaf(leaf, proof)`, `isClaimed(index)`, `claimRecord(index)` and
  `leafFor(index, account) = keccak256(bytes.concat(keccak256(abi.encode(index, account))))` are views.
  `verifyLeaf` is the bare Merkle check the brief specifies, so it returns true for the root with an
  empty proof or for an internal node; only `claim` applies the leaf binding.
- `sweepAfterExpiry(address payable to)` can only be called by the owner, is `nonReentrant` and
  only works when `block.timestamp >= EXPIRES_AT`. It sends the whole native ETH balance to `to`.
  It reverts on a zero recipient, on the vault itself as recipient (`SelfRecipient`) or on a failed transfer.
- `renounceOwnership()` is disabled (`RenounceDisabled`): the owner exists only for the sweep, and
  renouncing would strand any ETH. `transferOwnership` (one step) still moves the sweep right.
- `receive()` accepts optional native ETH (it emits `Received`). That ETH can only leave through the sweep.

## Assumptions

- **Injective leaf binding (the hour's theme).** `claim` recomputes the leaf on chain from
  `(index, msg.sender)` and requires the supplied `leaf` to equal it. Each leaf therefore belongs to
  exactly one (index, claimant) pair. A copied `(leaf, proof)` is useless to anyone but its holder,
  and it cannot be parked under another index. The root (empty proof) and internal tree nodes are
  refused, so a tree of N leaves yields at most N records, and only the entitled accounts can create them.
- **Required tree encoding: please confirm before launch.** The fixed root
  `0x95a9…bed5` must have been built with the OpenZeppelin StandardMerkleTree encoding for
  `["uint256","address"]` values `(index, account)`. That means leaf =
  `keccak256(bytes.concat(keccak256(abi.encode(index, account))))`, with sorted-pair `keccak256` for
  internal nodes (`@openzeppelin/merkle-tree` with `StandardMerkleTree.of(values, ["uint256","address"])`).
  The brief does not say how the root was built. If the published tree used a different leaf
  encoding, no claim can succeed against this root, and the leaf derivation in `leafFor` must change
  before deployment. The requester or tree publisher must confirm this.
- The claimant must send the claim from the account in its leaf. A relayer cannot claim for someone else.
- Validator timestamp drift of a few seconds can move a claim across a boundary. This is inherent to a time window.

## Operational responsibilities

- The requester or tree publisher must publish the leaves and proofs that match `MERKLE_ROOT`. No
  tree is included here, so the tests use their own tree through `DropHarness`. It is the same
  abstract base with a test root.
- The owner (`0x293a…CEf3`) may sweep ETH after expiry. They can hand that right over with
  `transferOwnership` (one step, so double-check the address). `renounceOwnership` is disabled. The
  owner has no other power: they cannot pause, change the root or change the window.

## After launch

There are no settings to configure. Every value is a constant.

## Testing

```
forge build
FOUNDRY_FUZZ_SEED=0x80a7bb26625f6e19cbd5cc4ca37715888ede3d23a386ec0fe1c8c5e1c52ec0c4 forge test
forge fmt --check
```

The tests in `test/TimeLockMerkleDropH23.t.sol` use `vm.warp` and fuzzing to cover:

- a revert at `UNLOCK_AT - 1`
- valid claims at `UNLOCK_AT` and `EXPIRES_AT - 1`
- a revert at `EXPIRES_AT`
- duplicate index and duplicate leaf reverts
- the root, internal nodes, copied leaves and wrong claimant or index all being refused
- forged and invalid proofs
- bitmap isolation
- the deployed constants
- a constructor that works at any timestamp
- sweep gating (time, owner, zero/self recipient, failing recipient, reentrancy, ownership transfer, renounce disabled)

Tests are not an audit. An independent adversarial review is still needed before release.
