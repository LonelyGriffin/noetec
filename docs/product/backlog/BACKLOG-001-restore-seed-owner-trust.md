# BACKLOG-001: Establish owner trust during seed recovery

[Backlog index](README.md)

- **Status:** open; requires a dedicated design and implementation fix.
- **Priority:** high for multi-device recovery.
- **Area:** onboarding, synchronization security, multi-device setup.
- **Currently blocks:** `ONB-005`, `ONB-008`, `VLT-003`, and optional step 4 of
  `ONB-006` in the manual suites.

## Problem

`restoreFromSeed` restores the user's identity and registers a device, but does not
establish a verified local binding to the vault owner's public key. The restored
user key and the owner trust root are separate requirements.

Current code:

1. Derives the user key from the recovery seed.
2. Reads `.sync/users.json` without verifying its signature to resolve the user ID.
3. Restores the local identity and registers the device.
4. Returns success without establishing the local owner trust binding.

Relevant locations:

- [restoreFromSeed](../../../lib/service/onboarding_service.dart), especially its
  registry lookup and identity/device writes;
- [VaultWriter owner-key lookup](../../../lib/systems/storage_engine/vault_writer.dart),
  which fails closed when no pinned owner key exists;
- [owner bootstrap and invitation trust establishment](../../../lib/service/onboarding_service.dart),
  which show the missing operation in the other flows.

## Consequences

After restoration on a fresh profile:

- the local user identity and device registry may already exist;
- `users.json` cannot be fully verified under a trusted owner key;
- remote streams are not authorized and sync rounds fail closed;
- pages present only in remote history may not materialize;
- the UI can report restoration success before the vault is actually ready for
  synchronized use.

This is not evidence of journal data loss or a signature bypass. The storage engine
fails closed. The defect is the incomplete onboarding transaction and its reported
success.

## Security constraints

- Shared `.sync` contents MUST NOT automatically establish or replace the trusted
  owner key. Reading the owner key from `users.json` and then verifying the same
  file with that key is self-assertion, not authentication.
- An existing different pinned owner key MUST NOT be silently replaced.
- A revoked user MUST NOT restore an identity or register a device.
- Registry verification must precede trust-dependent writes and synchronized use.
- Any trust binding created by a failed recovery attempt must be rolled back when
  appropriate; an existing binding must not be removed by rollback.

See [sync security v3](../../contracts/sync-security-v3.md), especially §2, §3.3, and
§9.

## Design work required

- Define an authorized recovery/transfer procedure for the trusted vault binding,
  as required for an additional user device by sync security v3 §3.3.
- Distinguish owner recovery from recovery of a non-owner user. A non-owner seed
  does not derive the owner's key and therefore needs a separate trusted transfer
  or an already established binding.
- Explicitly decide and document whether and how a seed-derived owner key can
  establish the binding during owner recovery; do not infer this solely from an
  unverified shared registry.
- Make restoration atomic from the user's perspective: either identity, device,
  and trusted binding are all usable, or recovery reports failure without leaving
  a misleading partial success.
- Update the stale `sync-security-v2` reference in the `users.json`-missing error
  while touching this flow.

## Acceptance criteria

- Owner recovery establishes the intended local owner binding and restores saved
  pages through verified history.
- Non-owner recovery works only through the defined authorized trust-transfer
  procedure or an existing compatible binding.
- Recovery without a trusted binding fails before reporting success and does not
  leave partially usable identity/device state.
- A conflicting existing owner binding is preserved and reported.
- Forged or incorrectly signed registries are rejected.
- Revoked users remain rejected without changing identity or trust state.
- Failures during device registration and rebinding roll back only state created
  by the failed attempt and allow a safe retry.
- Integration coverage restores a second real vault root, verifies remote pages,
  performs a save, and converges through ordinary `.sync` delivery.
- The affected manual scenarios are re-enabled and their blockers removed only
  after the corresponding behavior is verified.

Current manual status and affected scenarios are recorded in
[manual testing](../../manual-testing/README.md#known-current-manual-blockers).
