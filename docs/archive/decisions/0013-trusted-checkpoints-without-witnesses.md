# 0013: Trusted Checkpoints and History Without Witnesses

> **Archived (2026-12-15): superseded.** Checkpoints were removed from the
> application entirely (этап 1 нового рефакторинга): every device — fresh or
> restarted — rebuilds state exclusively from verified local segments through
> full materialize/replay with the existing gap/fork protection; there is no
> checkpoint publication, adoption, or `covers` cursor. The retained parts of
> this decision — full-history retention, cached monotonic positions, explicit
> recovery on writer-state loss — live on in
> [ADR-0012](../../decisions/0012-state-based-vault-wide-sync.md) and the
> sync v3 contracts. This record is preserved as history.

## Context

A signed checkpoint authenticates its publisher and payload, but does not prove
that the payload is the correct merge of all claimed history. Conversely,
witnesses add only limited truncation detection: they do not guarantee freshness,
completeness, availability, or detection of a consistent whole-folder rollback.
They also let an authorized participant fabricate references that exclude remote
history.

Combining two divergent materialized states is a separate problem. Without the
original transactions and a formal state-join algorithm, a checkpoint cannot
safely replace or absorb a divergent local state.

The project accepts a simpler trust model for v1: owner devices are trusted
checkpoint publishers, shared storage is not trusted to provide current or
complete history, and retained local data prevents regression through idempotent
merge and derived stream positions.

## Decision

Publish signed checkpoints containing the complete merge-state, field provenance,
equivalence relationships, placement metadata, structural conflicts, tombstones,
causal `covers`, `stateHash`, payload hash, and publisher signature. Only active
registered devices of the owner user may publish checkpoints. A reader that
trusts the owner publisher may use a checkpoint immediately after signature,
authorization, schema, and payload-hash checks.

Use a checkpoint for state replacement only when:

- a device has no local saved state and is bootstrapping; or
- the checkpoint covers the local saved frontier and the device can fast-forward
  through the remaining tail.

If states diverge, retain local state and use ordinary transaction history. Do
not merge two materialized checkpoint states, discard local transactions, or use
a checkpoint as a generic merge base. Unsaved editing branches remain attached
to their original versions throughout this process.

Checkpoints may also accelerate rebuilding an empty derived index and provide
state-consistency comparison through `covers + stateHash`. `covers` is a causal
cursor, not a witness. It never excludes a stream or proves freshness.

Retain the complete shared history and all tombstones in v1. Checkpoints do not
authorize destructive GC.

Remove witness fields, dangling-reference evaluation, witness-based remote-stream
exclusion, and related page flags. Keep signature verification, authorization,
HLC drift warnings, parent/sequence checks, and cached monotonic positions while
local derived state exists.

The accepted residual risk is that a new or reset device can receive an outdated,
correctly signed state when all available shared copies have been consistently
rolled back. Deleting the derived index has the same limitation. Loss of the
separate local writer state is handled differently: the device obtains a new
identity and never continues its old stream with reused sequence numbers.

## Status

Superseded (archived 2026-12-15): checkpoints were removed from the application;
full replay from verified local segments is the only bootstrap/catch-up path.
This record preserves the original accepted decision as history.

## Consequences

- Bootstrap and causal fast-forward share one mechanism.
- Divergent catch-up does not require an undefined join of materialized states.
- Readers no longer calculate different applicable histories from witness
  allegations or wall-clock drift exclusions.
- Checkpoint trust is explicit and restricted to owner devices.
- Remote rollback detection lasts only while local derived state is retained.
- Full history preserves independent audit and recovery even though ordinary
  bootstrap need not perform it.
- Destructive retention requires a future, separate protocol.

## Alternatives considered

- **Per-entry or per-seal witnesses** — detect some witnessed truncation but add
  cross-stream policy and still cannot guarantee freshness or completeness.
- **Recompute every checkpoint before use** — independently verifies merge but
  eliminates the fast bootstrap benefit for ordinary operation.
- **Require matching checkpoints from multiple devices** — improves corroboration
  but is neither a general correctness proof nor always available.
- **Merge divergent checkpoint states** — requires a formal state join and enough
  historical provenance; ordinary transaction history is simpler in v1.
- **Checkpoint as a general merge base** — unnecessary once authoritative content
  conflicts use explicit resolution and divergent states use transaction history.
- **Time-based retention and rebootstrap epochs** — reduce shared size but add
  correctness risks for late offline devices and tombstone preservation.
