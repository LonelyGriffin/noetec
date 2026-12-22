# 0011: Block-Centric Vault and Stable Identities

## Context

Blocks need stable identities across edits and moves between pages. Page history,
page paths, and block identity must not constrain one another. The previous
Markdown format also made the external text grammar responsible for in-band block
metadata and synchronization input.

The product requires local ownership of an open, documented journal and independent
access to user data. Ordinary external editing is secondary to a typed,
deterministic block model.

## Decision

Use one logical block tree per vault. A page is a root block with `type=page`; a
virtual vault root contains the page roots. Every block has a full stable ID and
one structural parent. Reference and query blocks create rendered occurrences,
not additional parents. Content and properties may be edited through an
occurrence, while structural operations are performed in the block's home page.

Query results are not materialized into the tree. Spatial placement belongs to a
`(viewId, blockId)` context rather than to universal coordinates on a block.

Materialize pages from the verified journal through the storage engine. Page titles
are display metadata, not identity or filesystem names. References use IDs and
display current titles. The journal and materialized domain objects share the same
block schema; unknown fields and typed payloads are preserved.

The signed saved history is the sole authority for saved state and automatic merge.
No live page files or parallel snapshots are maintained. Markdown and Djot remain
possible future import/export formats, not authoritative storage.

The [sync transaction contract](../contracts/sync-transactions-v3.md) defines saved
history. [ADR-0016](0016-journal-only-modular-monolith.md) defines the journal-only
engine boundary and the removal of live page projections.

## Status

Accepted and implemented for new vaults. The signed journal is the only saved-state
authority; the former JSON page-file layer is archived. Old vaults are not migrated.

## Consequences

- Cross-page moves preserve block identity and can be recorded atomically.
- Page rename no longer changes stream identity or signing input.
- The typed block schema supports standard parsing, typed properties, deterministic
  transactions, and local block-level changes without Markdown metadata rules.
- External editing requires a separate explicit import path; no such import or
  export is currently implemented.
- Unknown versions of the application can preserve data they do not understand.
- Schema validation must reject duplicate identities, invalid parents, cycles,
  duplicate JSON keys, unsafe numbers, and invalid encodings.
- A single logical tree does not require the whole vault to be one atomic write or
  one physical file.

## Alternatives considered

- **Markdown with in-band metadata** — keeps a familiar external surface but makes
  identity and parsing depend on ambiguous source placement.
- **A Djot profile** — improves the inline grammar but still requires a custom
  typed block and property layer.
- **A custom outline DSL** — can be pleasant for hand editing but introduces a new
  parser, escaping, canonicalization, and preservation rules without improving the
  shared block schema.
- **Page container separate from blocks** — adds another identity and structural
  model without a required product benefit.
- **Multiple structural parents** — complicates move, deletion, ordering, and
  conflict semantics; references provide the required occurrences instead.
- **SQLite as the primary document store** — couples the saved-state authority and
  synchronization to a local database rather than the open signed journal.
