# 0011: Block-Centric Vault and JSON Page Projections

## Context

Blocks need stable identities across edits and moves between pages. Page history,
page paths, and block identity must not constrain one another. The previous
Markdown format also made the external text grammar responsible for in-band block
metadata and synchronization input.

The product still requires local, readable plain-text files and independent access
to user data, but ordinary external editing is secondary to a typed, deterministic
block model.

## Decision

Use one logical block tree per vault. A page is a root block with `type=page`; a
virtual vault root contains the page roots. Every block has a full stable ID and
one structural parent. Reference and query blocks create rendered occurrences,
not additional parents. Content and properties may be edited through an
occurrence, while structural operations are performed in the block's home page.

Query results are not materialized into the tree. Spatial placement belongs to a
`(viewId, blockId)` context rather than to universal coordinates on a block.

Store each page projection as one strict canonical `*.noetec.json` document in a
flat `pages/` directory. Its filename combines a filesystem-safe display title
with the full page ID, so equal titles cannot collide. References use IDs and
display current titles rather than relying on paths. The writer emits UTF-8/LF,
deterministic formatting, stable field order, and one block per line. Document
preorder and `parent` define structure; array order is the only sibling order.
Page and sync payloads share the same block schema. Unknown fields and typed
payloads are preserved.

The shared saved history is authoritative for automatic merge. JSON projections
are canonical readable state and may be explicitly imported or used for recovery;
they are not a second routine merge input. Markdown and Djot are import/export
formats, not parallel authoritative snapshots.

The [page file v4 contract](../contracts/page-file-format-v4.md) defines the
representation. The [sync transaction contract](../contracts/sync-transactions-v3.md)
defines saved history.

## Status

Accepted and implemented for new vaults (JSON v4 end to end; the Markdown v3
prototype storage is archived with no migration path).

## Consequences

- Cross-page moves preserve block identity and can be recorded atomically.
- Page rename no longer changes stream identity or signing input.
- JSON provides standard parsing, typed properties, local block-level diffs, and a
  deterministic projection without Markdown metadata placement rules.
- External editing becomes explicit import/recovery rather than a first-class
  round-trip guarantee.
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
- **SQLite as the primary page file** — does not satisfy the readable plain-text
  projection requirement.
