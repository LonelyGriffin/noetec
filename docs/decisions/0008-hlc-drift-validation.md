# 0008: HLC Drift Warnings Without History Exclusion

## Context

A correctly signed transaction can carry an excessively future-dated clock.
Excluding that transaction and its suffix can protect ordering, but it also makes
the applicable history depend on each reader's wall clock. Devices with different
clocks can then produce different merge-states from the same verified transaction
set, and a trusted checkpoint can bypass the exclusion altogether.

The project prefers deterministic saved history and a simpler checkpoint model.
Clock anomalies remain useful diagnostic information.

## Decision

Show and apply future-dated remote transactions under the ordinary merge rules.
Report an HLC drift warning when:

```text
transaction.hlc.physicalMs > localTime + warningThreshold
```

The default warning threshold is 60 seconds. It is vault-scoped local state and is
not synchronized. The local device's own stream and registry timestamps are exempt
from the warning.

A drift warning does not exclude a transaction or stream suffix, leave causal
descendants pending, change merge-state, or affect checkpoint eligibility. HLC
continues to provide deterministic tie-breaking where a field policy requires it;
base references, not HLC, establish causality.

The [sync security contract](../contracts/sync-security-v3.md) defines the warning
rule. History is used without witness-based exclusions; the former checkpoint
mechanism was removed entirely
([archived ADR-0013](../archive/decisions/0013-trusted-checkpoints-without-witnesses.md)).

## Status

Accepted and implemented for new vaults (the detailed sync contracts are
accepted; sync v2 is archived).

## Consequences

- All readers converge on the same merge-state regardless of local wall-clock
  differences.
- Excessive timestamps remain visible for diagnosis instead of hiding content.
- A future HLC can influence deterministic LWW tie-breaks on fields that explicitly
  use that policy. User content and ordinary conflicting properties do not use
  silent HLC/LWW resolution.
- Clock warnings do not provide certified time or establish that a timestamp is
  honest.
- There is no delayed-eligibility state or later automatic application of a
  previously excluded suffix.

## Alternatives considered

- **Exclude the future-dated suffix** — limits timestamp influence but makes merge
  results clock-dependent and complicates descendants and checkpoints.
- **Exclude only one transaction** — leaves causal descendants without their
  required parent.
- **Clamp or rewrite timestamps** — changes signed data and introduces
  reader-local ordering values.
- **Use remote observed time as the bound** — lets remote writers choose the clock
  against which their transactions are checked.
