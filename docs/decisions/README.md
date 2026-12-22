# Architecture decision records

These are the current architectural decisions: context, chosen approach,
consequences, and important alternatives. Keep one current record per topic;
revise it when the decision changes. Move replaced decisions to the archive.
Contracts define formats and protocols; specifications define observable
behavior. ADRs explain the choices without duplicating those requirements.

## Find a decision

### Application architecture

| ADR | Topic |
|---|---|
| [0001](0001-flux-unidirectional-data-flow.md) | Flux-inspired unidirectional data flow |
| [0005](0005-get-it-di-ecosystem.md) | Dependency injection and the get_it/watch_it/listen_it/command_it ecosystem |

### Storage and document identity

| ADR | Topic |
|---|---|
| [0011](0011-block-centric-json-storage.md) | Block-centric vault, stable identities, occurrences, and journal-materialized pages |
| [0014](0014-content-addressed-blobs.md) | Content-addressed immutable whole-file attachments |
| [0015](0015-local-sqlite-index.md) | Separate local writer state and rebuildable SQLite index |
| [0016](0016-journal-only-modular-monolith.md) | Journal-only storage and in-package read/write engine module (implemented) |

### Synchronization, identity, and security

| ADR | Topic |
|---|---|
| [0006](0006-sync-crypto-signatures.md) | Ed25519 segment seals |
| [0008](0008-hlc-drift-validation.md) | Future-dated transaction warnings without history exclusion |
| [0010](0010-vault-scoped-user-keys-and-device-registry.md) | Vault-scoped user keys, strict device registries, and rotation |
| [0012](0012-state-based-vault-wide-sync.md) | Vault-wide state-based transactions, segmented streams, and end seals |

## Reading and adding ADRs

- A decision's presence here does not mean it is fully implemented. Check its
  status and the linked contract or specification.
- Keep the current document self-contained. Do not add supersession chains or
  explanations of replaced decisions; Git retains revision history.
- Archive a replaced ADR under [the archive](../archive/README.md), preserving
  its filename and adding a brief notice. Do not keep competing decisions here.
- Follow the existing `NNNN-descriptive-title.md` naming and sections: Context,
  Decision, Status, Consequences, and Alternatives considered.
- Keep acceptance scenarios in [specs/](../specs/README.md) and format/protocol
  rules in [contracts/](../contracts/README.md). Link to them instead of copying
  their requirements into a second source of truth.
- Update this index when adding a record. It is navigation, not an ADR itself.
