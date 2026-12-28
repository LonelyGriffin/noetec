# Vault and Onboarding — Manual Test Cases

These are residual checks not covered by the automated suite. Functional vault
creation, owner bootstrap, registries, seed validation, and negative restore
paths are covered in `integration/` and `test/`.

See [../README.md](../README.md) for the environment, independent-profile
preparation, `.sync` exchange, safety rules, and suites. Only `.sync` contents
are exchanged between independent profiles; local `.noetec` state is never
copied between them. Use disposable vaults and never include recovery seeds in
reports or evidence.

## ONB-001. Native picker and vault-local data safety

**Suites:** A, B
**Priority:** P0

**Covered automatically:** vault creation, owner bootstrap, registries, default
device, recent-vault entry, and absence of live page files.

**Preconditions:** Profile 1 shows the Welcome screen. The selected parent
folder contains no `OnboardVault` directory.

| Step | Action | Expected result |
|---|---|---|
| 1 | Click `Create Vault` and select the parent in the native directory picker | The real OS picker opens and returns the selected directory; the `Create Vault` dialog opens |
| 2 | Enter `OnboardVault` and click `Create` | The editor opens with the `welcome` tab and the text `Welcome to Noetec! This is your first note. Start typing to edit, or create new pages from the panel.` |
| 3 | Inspect `.noetec/vault.json` and scan the vault's `.noetec` and `.sync` files for private-key material | `vault.json` contains the name `OnboardVault` and this vault's actual `rootPath`; no file contains a private key |

**Pass criterion:** The native picker completes the creation flow, the manifest
has the correct name and path, the welcome text is present, and no private key
is persisted in the vault files.

**On failure:** Save redacted UI screenshots, the vault path, and file listings.
Do not attach key or seed contents.

## ONB-005. Restore owner trust on a second device

**Suites:** B
**Priority:** P0
**Status:** **Blocked** pending the dedicated `restoreFromSeed` owner-trust fix.

Record this row as `Blocked` with reason `restoreFromSeed owner trust binding
pending dedicated fix`. The current implementation restores identity and device
registration but does not establish the verified local owner trust binding.
Existing positive-restore unit tests therefore do not cover this case.

These are post-fix acceptance criteria. Never work around the blocker by
trusting the owner key from shared `.sync/users.json` or by copying
`trusted_keys.json` or any other `.noetec` state from Profile 1 to Profile 2.

**Preconditions after the fix:**

- Profile 1 has an owner vault and its 24-word recovery seed is saved privately;
  the seed is never attached to a report.
- Profile 2 has an independent identity-less folder prepared as described in
  README: Profile 1's `.sync` plus only `.noetec/vault.json` with Profile 2's
  `rootPath`. No device, identity, trust, session, invitation, cache, or writer
  state is copied.
- Profile 2 shows the Welcome screen.

| Step | Action | Expected result |
|---|---|---|
| 1 | On Profile 2, open the prepared vault and open Settings | A fresh local device is created. `Your identity` shows `Restore from recovery seed` and `Join via invitation` because no local identity exists |
| 2 | Open `Restore from recovery seed`; first attempt a 12-word seed and then 24 invalid words | Both attempts are rejected without creating an identity or changing registries. Their detailed validation behavior is already automated; here they only set up the recovery-after-rejection check |
| 3 | In the same flow, restore the valid owner seed and use device name `Second Laptop` | The previous rejections do not damage the vault. Restore succeeds and establishes a verified local owner trust binding through an explicitly verified path, never by trusting shared `users.json` |
| 4 | Open Settings again | Local identity exists; `Your identity` and both restore/join controls are hidden. `Owner` has the same `userId` as on Profile 1; `Second Laptop` has a fresh deviceId |
| 5 | Verify the owner registry and materialized pages | `users.json` verifies against the local trust binding; pages materialize from verified `.sync` history without live page files |
| 6 | Perform a two-way `.sync` exchange and wait for ingestion | Both profiles show `Default Device` and `Second Laptop`, with the `this device` badge on the local device. Saved pages and subsequent edits converge |

**Pass criterion after the fix:** Valid restore after rejected attempts restores
the same owner, establishes local owner trust, registers an independent device,
hides identity-setup controls, verifies registries, restores pages, and supports
ordinary two-way synchronization.

**On failure:** Save redacted Settings screenshots, public user/device IDs,
registry verification errors, and `.sync/streams/` listings. Never attach the
seed or local writer state.
