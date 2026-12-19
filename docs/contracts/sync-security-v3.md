# Noetec Sync Security v3

**Format version: 3. Status: accepted target contract; implemented for new vaults
(sync v2 is archived and not interoperable).**

This contract defines vault users and permissions, signed device registries,
invitations, key rotation, segment-seal authentication, HLC drift, and
verification failures. Transaction and merge algorithms are defined in
[sync transactions v3](sync-transactions-v3.md).

**MUST**, **MUST NOT**, **SHOULD**, and **MAY** have their RFC 2119 and RFC 8174
meanings.

This format is new. Readers and writers are not required to accept earlier Noetec
sync or security formats. No legacy sync compatibility is defined.

## 1. Trust model

The shared sync folder is untrusted: its contents may be read, modified, deleted,
replaced, delayed, or rolled back. Private keys and local trusted state are
outside this threat model. Private keys MUST remain in secure local storage and
MUST NOT be published to the shared folder or unprotected files.

Every vault has an owner and a vault-specific owner user key. Only signed changes
from authorized users and registered devices may be applied. Missing or invalid
security data MUST NOT weaken these requirements.

Signatures authenticate signed bytes and their user-key holder. They do not prove
physical device origin, delivery, freshness, completeness, or availability. The
protocol does not provide content confidentiality.

Witnesses are not used. A new or reset device MAY accept an outdated correctly
signed history when every available shared copy has been consistently rolled back.
Deleting the derived index also resets cached knowledge of remote heads and
carries the same accepted risk. While that local state is retained, already
applied transactions and cached monotonic positions prevent regression.

## 2. Users, keys, and devices

Each user has one current Ed25519 key pair per vault. Keys MUST NOT be reused
between vaults and are shared by that user's devices. The owner user key is the
vault root of trust. The owner authorizes users by signing their public keys and
permissions.

Devices do not have independent authorization keys. A device has a `deviceId` and
a signed registry record. A physical device used by multiple users has a separate
device ID for each user.

A stream is the ordered pair `(userId, deviceId)`. `deviceId` is unique only
within its user. Public keys are 32-byte Ed25519 keys and signatures are 64-byte
Ed25519 signatures, encoded as Base64url without padding.

User and device IDs are canonical lowercase UUIDs. The canonical stream string is
`<userId>--<deviceId>` with exactly one separator. Parsers MUST reject ambiguous
or noncanonical identities.

The owner key is established locally at vault creation or through a trusted
invitation. Shared contents MUST NOT automatically establish or replace it.
Trusted owner-key state is vault-scoped and MUST NOT be synced.

## 3. Bootstrap and invitations

### 3.1. Vault creation

Vault creation establishes the owner user, vault-specific owner key, initial
active device, signed user registry, and signed device registry. A device MUST be
active in the accepted device registry before its contributions are accepted.

### 3.2. User invitation

1. The owner creates an individual invitation for one participant.
2. The participant receives it through a QR code and establishes a trusted
   binding to the vault and owner public key.
3. The participant presents a vault-specific user public key and proves
   possession of its private key.
4. The owner confirms the participant and publishes signed authorization with
   the participant's permissions.
5. The participant registers an initial device before contributing.

An invitation alone does not authorize participation. Used or cancelled
invitations MUST NOT authorize another enrollment. QR encoding, request
transport, and concurrent confirmation are implementation-defined subject to
these outcomes.

### 3.3. Additional user device

An additional device obtains the user's private key and trusted vault binding
through an authorized transfer or recovery procedure. It does not require new
owner authorization. The user registers its device before contribution. A copied
key grants the same user permissions; independent cryptographic device revocation
is not provided.

## 4. Signed streams

### 4.1. Stream storage

Each registered device writes only its own vault-wide stream:

```text
.sync/streams/<userId>--<deviceId>/
```

The stream pair in the path MUST match the signed seal. Individual transactions
and blocks do not carry separate signatures. One user key signs the segment seal
covering their exact bytes.

### 4.2. Seal signing input

The signing input is the exact covered prefix bytes, domain-separated:

```text
UTF8("noetec.segment.v3\0") || exact transaction prefix bytes
```

The seal binds every covered byte by signature; stream identity comes from the
verified transactions and the directory, the segment identity and the
active/sealed role from the file name, and the sequence range and covered
length from the verified content. Nothing is restated — and therefore nothing
can be normalized or re-encoded — inside the seal. The content hash of sync
transactions v3 is computed over the same byte string.

Active and final seals use the same signing model: finalization does not
re-sign. A final file and its covered segment are immutable; the only legal
"change" is publishing the same bytes under the sealed name and removing the
superseded active copy.

### 4.3. Stored seal bytes

The stored seal is the minimal envelope
`{"kind":"seal","format":"noetec.segment-seal","version":3,"signature":"…"}`
serialized with the shared canonical JSON codec: fixed known-member order,
no whitespace, the shared escaping profile, and safe integers only.

Because the signature is computed over the exact covered bytes rather than
over a canonicalization of seal fields, there is no NFC or other Unicode
normalization anywhere in the signing path: two stored segments that differ
only in the normalization form of user content are different histories, and a
seal computed over one never verifies over the other. The earlier
NFC-canonical signing profile and its collision/malleability considerations
are resolved by design and do not apply.

## 5. User authorization

`.sync/users.json` is one owner-signed JSON object containing a format version,
registry revision, parent revision, owner user ID, user records, and whole-file
signature.

Each user record contains `userId`, display `name`, `publicKey`, `historicalKeys`,
`permissions`, `updatedAt`, nullable `removedAt`, and record signature. The owner
record MUST exist and match the locally trusted owner key.

The owner signs the whole registry and every user record. Permissions contain
only write or administrative capabilities; transport read access is not a
cryptographic user permission. Unknown permissions MUST NOT grant authority.
Non-null `removedAt` is a revocation tombstone.

New contributions require an authorized current user key and permission for the
operation. Historical verification follows §6 rather than current active status
alone.

## 6. User key history and rotation

`historicalKeys` records previously authorized keys and the accepted history
boundaries of their closed vault-wide streams. A boundary MUST identify an
unambiguous sequence and segment/seal head, not merely a timestamp or page path.

On rotation:

1. The owner authorizes the new current key and records the old key in
   `historicalKeys`.
2. Every affected stream is closed at an explicit accepted sequence and final
   segment boundary.
3. New contributions use the new key and newly registered device IDs.
4. Previously accepted history remains verifiable; the old key MUST NOT extend a
   closed stream or create alternative history outside its accepted boundary.

The exact replacement and recovery procedure is implementation-defined but MUST
produce these signed authorization results. Current authorization uses the new
registry and key. Revocation does not destroy previously accepted history.

The concrete historical-boundary encoding remains an open part of this
contract and MUST be fixed before independent implementations claim complete
conformance.

## 7. Device registry

`.sync/devices/<userId>.json` is one user-signed JSON object per authorized user.
It contains version, revision, parent, `userId`, device records, and whole-file
signature.

Each device record contains `deviceId`, display `name`, `addedAt`, `updatedAt`,
nullable `removedAt`, and record signature. Device IDs are unique within that
user.

The registry is a strict allowlist. New contributions MUST NOT be applied unless
their stream pair is active in the accepted verified registry. Missing, invalid,
unknown, or revoked authorization suspends new contributions while local data
and unsaved changes remain preserved.

Updates advance `revision` and `parent`. Older state MUST NOT silently replace
accepted newer authorization. Conflicting updates MUST NOT automatically grant
authority or undo revocation.

The registry identifies declared devices, not physical origin. Any holder of the
current user key can declare and sign as one of that user's devices.

## 8. History and monotonic state

Transaction parents and stream sequence links identify preceding history.
Readers MUST verify those relationships before applying dependent changes.

The derived index MAY cache `(lastVerifiedSeq, content identity)` for every
remote stream, where the content identity is the segment id, first sequence,
covered length, and the SHA-256 of the domain-separated exact covered prefix of
the verified head — never a raw file digest. While local state is retained,
incoming older heads MUST NOT replace newer local state. The same sequence with
a different content hash is a fork and suspends acceptance of that stream; the
active→sealed transition of one logical prefix carries identical bytes and
signature and is a role change, not a fork. These cached positions are not an
independent security boundary after the index is deleted.

The local writer's own sequence and head are irreplaceable writer state outside
the derived index. It continues only from that head. Loss of this state requires
a new device ID and a new stream rather than reuse of old sequence numbers.

There are no witness fields, cross-stream freshness references, dangling-witness
exclusions, or witness-derived page flags.

No mechanism in this version guarantees detection of unwitnessed truncation,
whole-stream deletion, or consistent whole-folder rollback for a reader without
prior local state or after deletion of its derived index.

## 9. Verification and failures

Before applying state:

1. Verify the user registry under the trusted owner key.
2. Verify required device registries under their authorized current user keys.
3. Verify segment structure, the exact covered length, the seal signature over
   the exact covered prefix bytes, stream identity, and the sequence range.
4. Check user, device, key history, and operation permissions.
5. Report excessive HLC drift without excluding the transaction from merge.
6. Check causal parents and transaction schemas before merge.

A malformed or unverifiable sealed segment rejects that segment and any dependent
stream suffix. An invalid active segment is not applied. Rejected changes MUST
NOT influence merge-state or local HLC.

Failures MUST be reported with source and reason. Rejection MUST NOT rewrite,
truncate, or delete source files. Unknown signed fields MUST be retained when
forwarding signed records.

### 9.1. HLC drift warning

Readers evaluate:

```text
transaction.hlc.physicalMs > localTime + warningThreshold
```

`localTime` is the reader's wall clock in Unix milliseconds. `warningThreshold`
defaults to 60 000 ms and is vault-scoped local state that MUST NOT be synced.

A transaction above the bound and its affected content remain visible and are
applied under the ordinary merge rules. The reader reports the stream, transaction,
and excessive timestamp as a clock-integrity warning. Drift MUST NOT exclude a
stream suffix, leave causal descendants pending, or change merge-state. The local
device's own stream and registry timestamps are exempt from the warning.

## References

- [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119) and
  [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174)
- [RFC 4648](https://www.rfc-editor.org/rfc/rfc4648)
- [Ed25519](https://ed25519.cr.yp.to/)
- [Hybrid Logical Clocks](https://www.cse.buffalo.edu/tech-reports/2014-04.pdf)
- [User-key and device-registry decision](../decisions/0010-vault-scoped-user-keys-and-device-registry.md)
- [Segment-seal decision](../decisions/0006-sync-crypto-signatures.md)
- [Checkpoint trust decision (archived: checkpoints removed)](../archive/decisions/0013-trusted-checkpoints-without-witnesses.md)
