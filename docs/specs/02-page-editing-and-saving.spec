# Page Editing and Saving

**Status: draft specification. The new-vault implementation exists, but coverage against this draft is not fully assessed.**

This specification defines application behavior for editing and saving Noetec
pages. The signed `.sync` journal is the sole source of saved data. Pages are
domain objects materialized from merge state and addressed by stable page IDs;
the catalog comes from the writer's current state or derived index. Saved
synchronization and crash behavior is defined in
[synchronization and recovery](03-synchronization-and-recovery.spec).

**MUST** and **MUST NOT** have their RFC 2119 and RFC 8174 meanings.
Implementation coverage is not assessed by this draft.

## Editing guarantees

Every operation MUST preserve content, identities, and properties except for
changes explicitly defined by that operation. This includes editing unknown or
opaque typed payloads.

Operations requiring unknown semantics are not applicable without a defined
mapping. Unknown typed content MUST remain available for inspection and recovery;
it MUST NOT be silently downgraded to plain text.

Import and export are deferred future work and are not currently implemented.
Any future metadata-free export MUST preserve document structure rather than
merely delete technical properties and MUST NOT become a second authoritative
snapshot.

## Identity establishment

Pages, sessions, and semantic references use stable page IDs rather than file
paths. Pages are read and written through the engine by page ID. Reading a page
through the engine does not modify saved state or establish missing identities.

The adoption requirements below apply only to a future explicit import/adoption
input. No such input is currently implemented.
An explicit identity-establishing operation assigns identities to identity-less
blocks and creates opaque typed wrappers for unsupported regions it adopts.

When identity is established for a page with missing or malformed root metadata,
the application creates a new page record with a stable page ID. Prior signed
journal history is preserved for recovery; the meaning of damaged metadata is
not reconstructed.

Page-identity ambiguity MUST NOT be resolved by file path or renumbering. Retired
identities MUST NOT be reused. Content similarity MUST NOT recover a retired or
missing ID.

An unrelated edit MUST NOT establish an opaque identity by rewriting an
unsupported region.

## Block operations

| Operation | Identity | Properties |
|---|---|---|
| Move or one-to-one conversion | Preserve | Preserve |
| Wrap | New container ID; preserve children | Children retain theirs; no automatic inheritance |
| Split | First result retains ID; others new | First retains; others empty unless specified |
| Merge | First in document order survives; others retire | Survivor retains; retired owners require resolution |
| Unwrap | Container retires; children survive | Children retain; container requires resolution |
| Copy | All copied block IDs new | Copy |
| Clear text | Preserve | Preserve |
| Delete | Retire through a tombstone | Explicit deletion |

Container merging does not implicitly merge child paragraphs. Moved children
retain IDs. Converting a paragraph to a list wraps the existing paragraph in new
list/item containers rather than assigning its ID to either container.

Copying unknown typed content creates new outer IDs while preserving the payload
and not inventing descendant identities or replacing URI-looking strings.
Operations requiring interpretation of unknown references or structure are not
applicable without an explicit supported mapping.

An operation MUST define treatment of properties on retired owners. Conflicting
unknown properties MUST NOT be silently discarded or merged by invented rules.
An operation without a defined lossless or explicit property-resolution outcome
is not applicable.

## Occurrences and references

Reference and query blocks render occurrences of a home block without adding a
structural parent. Editing text or properties through an occurrence edits the
home block. Structural operations are available only in its home page.

Known merges retarget absorbed targets to the survivor. Unwrap or delete alone
does not retarget a container to its first child. Explicit target replacement
and cross-page moves update affected semantic references throughout the vault,
including unopened pages. Destination ID collisions block a move without silent
renumbering. Copy-internal references target the copies; references to outside
content and incoming references outside the copy remain unchanged.

Reference updates MUST NOT change non-reference text by string replacement.

## Unsaved editing base and saved conflicts

An unsaved edit remains attached to the saved value version from which editing
started. Incoming synchronization MUST NOT silently rebase, discard, or replay
that edit onto a different version. The editor represents the original saved
version plus the local unsaved branch above it.

When the branch is saved, independent changes to different fields MUST be
preserved. Unchanged fields MUST NOT overwrite a remote value merely because the
whole block was saved locally. Concurrent changes to the same content or
conflict-policy property produce a visible conflict containing the competing
versions and their base. Automatic three-way merging is not an authoritative
saved merge operation.

Editor actions and their recovery records MUST contain every ID they create.
Replaying the same actions MUST produce the same identities and domain state as
the original editing session.

A property follows its declared conflict or LWW policy; an unknown required
policy MUST NOT be guessed. A user-defined property without a specialized schema
uses conflict preservation.

A saved conflict does not create a user-visible branch. Resolution produces a
new ordinary saved transaction identifying every resolved version. Other devices
accept that resolution automatically. If their concurrent value is exactly equal
to the resolution, no additional visible conflict is created and the versions
remain equivalent for later edits. A different concurrent value creates a new
conflict requiring another explicit resolution.

## Save and recovery

An operation and its induced cross-page reference updates form one logical
transaction. Completed saving and crash recovery MUST leave either its prior
state or its complete result, not an arbitrary subset. Unavailable pages, unsafe
writes, or failed merge/index updates MUST NOT be reported as successful
completion.

The signed `.sync` journal is the durable authority for saved data. Live JSON
page files are neither written nor read. Local publication follows this chain:

```text
outbox + own head → required blobs → journal → merge + index → complete
```

Saving is reported as fully completed only after the transaction and seal are
durable in the journal, merge-state and the derived index are updated, and the
local outbox/recovery records for the publication are cleared. A crash or failure between journal publication
and merge/index completion leaves recovery pending: recovery resumes from the
durable outbox and journal idempotently. An intermediate state is recovery
pending, not data loss or ordinary successful completion.

Writer state, durable own head, outbox, and unsaved branches in
`.noetec/state.sqlite` are irreplaceable local state; the derived index in
`.noetec/cache/index.sqlite` is rebuildable from the journal. Every save records
base references to the versions from which editing started, including
metadata-only changes. Remote saved revisions are compared through base
coverage and field conflict policy, never through file revisions or paths.

Resource limits and invalid encodings MUST NOT result in truncated or lossy
documents being saved as complete. Journal publication without completing merge
and the derived index MUST NOT be treated as proof of an atomic completed save.

## Acceptance scenarios

The following two adoption scenarios are deferred with the future import/adoption
input; they do not claim a currently available operation.

### Read without adoption

| Step | Detail |
|---|---|
| **Given** | a materialized page with missing identities and unknown typed content |
| **When** | the page is opened for reading through the engine by page ID |
| **Then** | saved state is not modified and no persistent identities are established |

### Adopt damaged page metadata

| Step | Detail |
|---|---|
| **Given** | a page with malformed root metadata |
| **When** | the user establishes its identity through an explicit identity-establishing operation |
| **Then** | a new page record with a stable page ID is created and prior signed journal history remains unchanged for recovery |

### Edit unknown typed content

| Step | Detail |
|---|---|
| **Given** | an unknown typed block with properties |
| **When** | the user performs a supported edit, saves, and reopens the page |
| **Then** | the payload, block ID, properties, and unknown members are preserved |

### Move a referenced block between pages

| Step | Detail |
|---|---|
| **Given** | a block referenced by an unopened page and no destination ID collision |
| **When** | the user moves the block to another page and saving succeeds |
| **Then** | its block ID and properties survive and all affected semantic references target its new address |
| **And** | URI-looking non-reference text remains unchanged |

### Concurrent independent fields

| Step | Detail |
|---|---|
| **Given** | two devices based on the same block version |
| **When** | one changes content and the other changes one property |
| **Then** | the merged block contains both changes without a whole-block winner |

### Concurrent content conflict and resolution

| Step | Detail |
|---|---|
| **Given** | two devices change the same content concurrently |
| **When** | their saved transactions synchronize |
| **Then** | both versions and their base remain available for visual resolution |
| **When** | a user saves a resolution covering both versions |
| **Then** | other devices apply the resolution without another automatic content merge |

### Equivalent concurrent resolution

| Step | Detail |
|---|---|
| **Given** | a saved resolution and a concurrent version with exactly equal values |
| **When** | they synchronize |
| **Then** | no additional visible conflict is created |
| **And** | later edits based on either equivalent version behave identically |

### Remote saved revision on the original base

| Step | Detail |
|---|---|
| **Given** | a local unsaved edit is based on saved version A and a remote saved revision B for the same field arrives from the same base |
| **When** | the local edit is saved and merged with B |
| **Then** | the local transaction bases its changes on A rather than B and the concurrent values remain available for explicit conflict resolution |

### Recovery of a cross-page operation

| Step | Detail |
|---|---|
| **Given** | an operation changes a page and references in other pages |
| **When** | saving is interrupted and crash recovery completes |
| **Then** | either the prior state or the complete operation result remains in merge-state and materialized pages, never a partial result |

## Verification

Acceptance requires reproducible read → edit → save → reopen scenarios through
the engine by page ID, canonical JSON and transaction wire vectors, and
operation/save/recovery cases covering the normative rules of this specification
and [synchronization and recovery](03-synchronization-and-recovery.spec),
including invalid and boundary inputs. Verification does not require or generate
live page files.
