# Noetec JSON page file format v4

> **Archived:** live JSON page projections were removed for new vaults. Current
> storage is defined by [ADR-0016](../../decisions/0016-journal-only-modular-monolith.md)
> and the signed journal contracts. This document is historical and is not a current
> implementation requirement.

**Format version: 4. Status: accepted target contract; implemented for new vaults
(legacy Markdown v3 vaults are not migrated).**

This contract defines the readable JSON projection of a Noetec page, including
identity, typed blocks, rich text, properties, canonical output, validation, and
external-source preservation. Saved history and merge semantics are defined by
[sync transactions v3](../../contracts/sync-transactions-v3.md). Editing behavior is defined by
[the page specification](../../specs/02-page-editing-and-saving.spec).

**MUST**, **MUST NOT**, **SHOULD**, and **MAY** have their RFC 2119 and RFC 8174
meanings. Examples use shortened identifiers for readability and are not
conformance vectors.

## 1. Scope and authority

A page file is a canonical projection of current saved state. It is readable,
diffable, exportable, and usable for explicit import or recovery. It is not a
second authoritative input to ordinary automatic merge and does not replace the
signed transaction history.

The page's path and filename are presentation metadata. They are not its identity,
stream identity, or signing input. A rename does not change `pageId`.

Pages use a flat `pages/` directory. The filename is
`<safeTitle>.<fullPageId>.noetec.json`, where `safeTitle` is a deterministic
filesystem-safe form of the current display title and `fullPageId` is the complete
canonical page ID. The full ID makes filenames unique even when titles are equal
or differ only by case or Unicode representation. References store page or block
IDs and display current titles; they MUST NOT use the filename as identity.

Markdown and Djot may be imported or exported. Writers MUST NOT maintain Markdown
and JSON as competing authoritative snapshots.

## 2. File envelope

A page is one `*.noetec.json` JSON object with this logical shape:

```json
{
  "format": "noetec.page",
  "version": 4,
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "props": {"title": "Ideas"},
  "blocks": [
    {"id":"b1","type":"paragraph","parent":null,"segments":[{"type":"text","text":"Plain text"}]},
    {"id":"b2","type":"task","parent":null,"props":{"status":"doing"},"segments":[{"type":"text","text":"Task"}]}
  ]
}
```

`format` and `version` are required. `id` is the page root block ID. `props`
contains page properties. `blocks` contains descendants in document preorder. The
page root is logically a block of `type=page` and is not repeated in `blocks`.

Unknown envelope members MUST be retained when the document is read and rewritten,
unless an explicit newer-version migration defines otherwise.

## 3. Encoding and canonical output

### 3.1. Accepted input

Input MUST be valid UTF-8 and contain exactly one JSON value. A leading BOM is not
emitted. Readers MAY accept and record one for explicit recovery, but MUST NOT
silently replace invalid UTF-8 or overwrite invalid source with a normalized file.

Readers MUST detect duplicate object keys, including keys in unknown payloads.
They MUST NOT rely on a parser that silently keeps only the first or last duplicate.

A syntactically valid noncanonical document MAY be read as an external revision.
Its original bytes and revision MUST be preserved before replacement under the
editing specification.

### 3.2. Canonical writer

The canonical writer MUST emit:

- UTF-8 without BOM and LF line endings;
- a final LF;
- deterministic indentation and array formatting;
- envelope members in the order `format`, `version`, `id`, `props`, `blocks`, then
  retained extension members in deterministic lexicographic order;
- each block object on one physical line;
- known block members in the order `id`, `type`, `parent`, `props`, `segments`,
  followed by type-specific and extension members in deterministic order;
- JSON strings without Unicode normalization of user content and with one stable
  escaping profile shared with the implementation's canonical JSON codec.

Repeated serialization of an unchanged domain state MUST produce identical bytes.
A read/write cycle MUST NOT introduce or remove unknown members or change absent
members into present null values.

### 3.3. Numbers

Generic JSON numbers are restricted to integers in the exactly interoperable range
`[-9007199254740991, 9007199254740991]`. NaN, infinities, unsafe integers, and
untyped floating-point values MUST be rejected.

A block type that requires fractional values MUST define a decimal-string or
scaled-integer representation in its schema. Generic writer behavior MUST NOT
normalize floating-point values.

## 4. Identity and tree structure

New page and block IDs MUST be canonical lowercase UUIDs or another identifier
with at least 128 bits of collision resistance defined by a later schema. Short
display aliases are not persistent identifiers.

An explicit importer of an external document MAY retain an existing nonempty
opaque ID when it is unique in the vault and preserving it is necessary for
reference continuity. Different creation state for the same global ID is an
identity conflict, not an implicit rename. An importer MUST NOT invent identity
from content similarity.

Within one page:

- every block ID MUST be unique;
- `parent: null` denotes a direct child of the page root;
- every non-null parent MUST identify a block in the same page projection;
- a block MUST NOT be its own ancestor;
- every block MUST occur exactly once in `blocks`.

`blocks` uses document preorder. For siblings, array order is authoritative.
`children`, `after`, numeric array positions, or duplicate placement fields MUST
NOT be introduced as competing sources of order.

Globally, all page roots and blocks form one logical tree under a virtual vault
root. Reference and query occurrences are not parent edges and are not required
to appear as additional placements in this file.

## 5. Blocks, content, and properties

Every block has required `id` and `type` members. Type-specific schemas define
permitted additional members. Common forms include:

- `segments`: an ordered array of typed inline values;
- `props`: a JSON object of semantic and technical properties;
- placement or view data in an explicitly scoped type such as a board placement.

The inline codec is shared with sync payloads. Inline values preserve their type;
plain text, formatted text, links, code, references, and blob-backed media MUST NOT
be silently converted into plain text. A blob reference follows
[content-addressed blobs v1](../../contracts/content-addressed-blobs-v1.md).

Property names are exact, case-sensitive strings. Absent, null, empty-string,
empty-array, and empty-object values are distinct. A reader MUST NOT invent a
merge rule for an unknown property.

Unknown block types are retained as typed JSON values. They MAY be displayed as
opaque blocks, but MUST NOT be discarded or replaced with a paragraph merely
because the reader lacks their semantics.

## 6. Validation and failure handling

A reader MUST reject as structurally invalid:

- duplicate JSON keys or block IDs;
- missing or malformed required identity/version members;
- invalid UTF-8 or trailing non-whitespace content;
- unsafe numbers or type-confused known members;
- missing parents or cycles;
- a block appearing more than once;
- an unknown required format version.

A reader MUST retain unknown extension members when the known envelope is
otherwise supported. An unknown optional member does not make the file malformed.

Invalid external source MUST NOT be silently truncated, repaired, or overwritten.
Recovery MAY create a new backup and a separate repaired projection, but MUST NOT
destroy the original bytes or report the repair as an ordinary successful save.

## 7. Import, export, and history

An importer establishes or preserves identities only under the editing
specification. It MUST preserve original source bytes before overwriting an
externally supplied revision. It MUST NOT recover deleted IDs by similarity or
guess the meaning of malformed metadata.

Markdown export MAY be lossless when it uses a defined Noetec metadata profile;
plain Markdown export is best-effort and MUST be identified as such. Export does
not create an authoritative second snapshot.

File-level history is a projection of vault-wide block transactions. The page file
need not contain its own history, signatures, or a self-referential file hash. A
transaction may record the exact projection hash externally.

## 8. Compatibility

Version 4 is a clean native format with no migration path from Markdown v3 vaults.
Existing v3 page history and identities are not carried into a v4 vault. Generic
Markdown import creates a new explicitly imported document; it is not a v3 vault
migration. Readers are not required to treat `.md` as a supported v4 file.

Readers MUST reject an unsupported required major version rather than silently
interpreting it as v4. Optional additive extension fields follow §6. Sync v2/v3
compatibility is outside this contract.

## 9. Conformance evidence

A conforming implementation MUST cover:

- repeated canonical serialization and local block-level diffs;
- all supported block and inline types;
- unknown envelope, block, inline, and property members;
- Unicode, embedded newlines, code, and blob references;
- duplicate keys/IDs, missing parents, cycles, unsafe numbers, and invalid UTF-8;
- external noncanonical source and backup-before-overwrite;
- equal titles, case-only differences, Unicode title variants, and full-ID filename
  uniqueness on Windows and POSIX;
- generic import fixtures whose comparison is domain-state equality rather than
  source-byte equality.
