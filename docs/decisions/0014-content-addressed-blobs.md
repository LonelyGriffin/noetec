# 0014: Content-Addressed Whole-File Blobs

## Context

Attachments should deduplicate across devices, survive renames, verify their
integrity, and use the same identity across file, server, and P2P transports.
Paths and original filenames are mutable metadata and cannot provide these
properties.

## Decision

Use one vault-wide content-addressed namespace. In v1 each object is the complete
original byte sequence of one file, identified by SHA-256. References include the
algorithm, full lowercase hash, byte size, and descriptive metadata such as MIME
and original filename. Storage paths shard the full hash by a prefix to avoid
large flat directories.

Objects are immutable. Publishing computes the hash incrementally, verifies the
bytes, and publishes through a temporary file and atomic rename. Repeated
publication is idempotent. Writers publish the blob before the transaction that
references it. A reference arriving before its object is a pending delivery, not
an invalid signature or corrupt block.

Changing a file creates a new object. Objects are retained in v1 because any
historical transaction may still reference them. There is no current-state-only
reachability GC.

A content hash proves integrity, not authorship or availability. A signed
transaction binds the reference to its author; a missing object may be requested
from another transport or peer.

The [blob contract](../contracts/content-addressed-blobs-v1.md) defines paths,
references, publication, verification, and retention.

## Status

Accepted and implemented for new vaults.

## Consequences

- Identical files deduplicate and independent writers cannot create conflicting
  versions under the same valid hash.
- Hash verification detects torn or substituted content before publication.
- Whole-file replacement is simple but inefficient for very large files with
  small edits.
- Transport reordering requires a visible pending state and retry behavior.
- Historical retention grows with every distinct attachment version.
- Future encryption requires a separate decision about plaintext versus
  ciphertext hashing and deduplication.

## Alternatives considered

- **Per-device blob namespaces** — clarify ownership but lose vault-wide
  deduplication and make reference discovery dependent on the uploader.
- **Chunked content addressing** — improves large-file deltas and resumable
  transfer but adds manifests, assembly, more objects, and complex reachability.
- **Pack files for small blobs** — reduce file count but require indexes and a new
  publication and retention protocol.
- **Inline bytes in transactions** — simplifies small payloads but bloats signed
  history and loses independent attachment delivery.
- **Path-based attachment identity** — preserves familiar paths but conflates
  rename, content, and identity.
