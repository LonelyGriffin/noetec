# Vault and Onboarding — Manual Test Cases

> Journal-only sync v3 scenarios; onboarding and bootstrap run on the current
> sync v3 / `VaultWriter` runtime. Behavior is defined by
> [sync security v3](../../contracts/sync-security-v3.md).

These cases cover vault creation, owner bootstrap, working with the recovery
seed (24 BIP39 words), and restoring identity on a second device. The seed is
shown only on explicit request and is not included in reports or unsecured
files.

For the environment (app profiles, independent vault copies, `.sync` transport,
and the purpose of suites A/B/C), see [../README.md](../README.md). Here,
"Profile 1" and "Profile 2" mean two independent app profiles. Only the contents
of `.sync` are exchanged between them; local `.noetec` state is never copied
between independent devices (prepare Profile 2's folder with `.sync` and only a
`.noetec/vault.json` manifest whose `rootPath` matches Profile 2's path, as in
README §2). Pages have no live `pages/` JSON files: after a new device is
registered, pages are materialized from merge state built from the signed
journal. "Recent vaults" is the list on the Welcome screen. UI labels are given
in English.

The app has no UI for deleting pages: any file changes to test vaults
(deleting/restoring files) are performed with an external file manager or by
restoring a vault copy.

Destructive operations (deleting/corrupting `.noetec`, `.sync`, or `users.json`)
are performed only on disposable vault copies, which are deleted after the case.

---

## ONB-001. Vault creation through the directory picker and owner bootstrap

**Suites:** A,B,C
**Priority:** P0

**Goal:** Verify that creating a vault through the native directory picker
creates a vault with the folder structure, a welcome page, and automatic owner
bootstrap (§3.1): owner identity, signed `users.json` and
`devices/<ownerId>.json`, and the first device. There is no "Become the owner"
control — the owner is established when the vault is created.

**Preconditions:** Profile 1 is running and the Welcome screen is open (title
`Noetec`, subtitle `Your local-first note vault`). The vault's parent folder
contains no folder with the name of the vault to be created.

**Test data:** Vault name: `OnboardVault`. An empty parent folder for the vault
(as described in the README).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | On the Welcome screen, click `Create Vault` | The native directory picker opens |
| 2 | In the directory picker, select the parent folder and confirm | The `Create Vault` dialog opens with a `Vault name` field (hint `My Vault`) and `Cancel` and `Create` buttons |
| 3 | Enter `OnboardVault` in the field and click `Create` | The dialog closes and the editor opens. No error SnackBar appears |
| 4 | Inspect the editor | The `welcome` tab is open and contains `Welcome to Noetec! This is your first note. Start typing to edit, or create new pages from the panel.` |
| 5 | Open Settings (the `Settings` icon in the rail / the `Settings` tab) | The `Settings` title and `Open Another Vault` button are shown. The `Your identity` section is absent |
| 6 | Check the `Users` section | User `Owner` has an `owner` badge; the `No user registry yet` placeholder is absent; the `Add user` button is present |
| 7 | Check the `This device` section | Device `Default Device` has a `this device` badge; the `Show recovery seed` button is present |
| 8 | Check the `Devices` section | There is one `Default Device` entry with a `this device` badge; the `No device registry yet` placeholder is absent |
| 9 | Check that bootstrap controls are absent | The screen has no `Become the owner`, `Restore from recovery seed`, or `Join via invitation` buttons |
| 10 (suite A) | Check the vault structure: `.noetec/vault.json`, `.noetec/device.json`, `.noetec/state.sqlite`, `.noetec/cache/index.sqlite`, `.noetec/session.json`, `.sync/users.json`, `.sync/devices/<ownerId>.json`, and the device stream in `.sync/streams/<userId>--<deviceId>/` | The required files exist; `vault.json` contains `OnboardVault` and a `rootPath` matching this vault; there is no `pages/` directory and no `*.noetec.json` page files; none of these files or `.sync` files contain private keys |
| 11 | Open the Welcome screen again (via `Open Another Vault`) | An `OnboardVault` entry appears first in recent vaults |

**Pass criterion:** The vault is created in the selected parent folder
(`<parent>/OnboardVault`) and opened in the editor with the welcome page; the
owner (`Owner` + `owner` badge) and first device (`Default Device` + `this
device` badge) are visible in Settings without any user action; there is no
self-assigned owner path (`Become the owner`).

**Cleanup:** Vault `OnboardVault` is disposable — close it via `Open Another
Vault` and delete the vault folder with an external file manager, or keep it
for subsequent cases in the suite (according to the README rules).

**On failure, save:** Screenshots of Welcome/Settings; the vault path; the file
lists in `.noetec` and `.sync` (without key contents); the SnackBar text, if
present.

---

## ONB-002. Empty and taken names when creating a vault

**Suites:** B,C
**Priority:** P2

**Goal:** Verify handling of an empty vault name (silent rejection without
creation), a name matching an existing folder (`DirectoryAlreadyExistsException`
error), and cancellation through `Cancel`.

**Preconditions:** Profile 1 is on the Welcome screen. Create a `TakenName`
subfolder in the parent folder in advance.

**Test data:** The name `TakenName` (the folder exists), an empty string, and a
whitespace-only string.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | `Create Vault` → select the parent folder → clear the `Vault name` field in the `Create Vault` dialog → `Create` | The dialog closes; no vault is created; no errors appear; nothing changes on Welcome, and no new entry appears in recent vaults |
| 2 | Repeat step 1, entering only spaces | The same silent rejection: no vault is created and no whitespace-named folder appears |
| 3 | `Create Vault` → the same parent folder → enter `TakenName` → `Create` | A SnackBar appears with `DirectoryAlreadyExistsException: directory already exists at <path to TakenName>`; the app remains on the Welcome screen; the vault is not opened and no recent entry is added |
| 4 | `Create Vault` → parent folder → enter any name → `Cancel` | The dialog closes without errors; no vault is created |

**Pass criterion:** An empty/whitespace-only name and `Cancel` cause silent
rejection without side effects; an existing name produces a SnackBar with
`DirectoryAlreadyExistsException` and leaves the current state intact (Welcome
and recent vaults are unchanged, and no partial folder remains).

**Cleanup:** Delete any test folders that were created (verify that `TakenName`
was not modified).

**On failure, save:** The SnackBar text; a Welcome screenshot; the list of
folders in the parent directory after step 3 (no partial vault should remain).

---

## ONB-003. Opening a recent/invalid vault and restarting the app

**Suites:** A,B,C
**Priority:** P0

**Goal:** Verify opening a vault from recent vaults, behavior when opening a
folder without a valid vault (`InvalidVaultException`), and that after a
restart the app starts on the Welcome screen (the last vault is not opened
automatically) while the recent-vaults state is preserved.

**Preconditions:** Profile 1. A valid `OnboardVault` vault exists (created in
ONB-001 or according to the README) and is first in recent vaults. There is an
empty folder without `.noetec/vault.json` (for example, an ordinary documents
folder).

**Test data:** Valid vault `OnboardVault`; "empty" folder `NotAVault`; a
disposable vault copy with `.noetec/vault.json` deleted.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | On Welcome, click the `OnboardVault` entry in recent vaults | The vault editor opens with the `welcome` tab and its content intact |
| 2 | Close the app completely and launch it again | The Welcome screen opens (`Noetec`, recent-vaults list); the vault does not open automatically |
| 3 | Verify that `OnboardVault` is in recent vaults | The entry is present with the correct name and path |
| 4 | Open `OnboardVault` from recent vaults again | The vault opens; the session is restored: the `welcome` tab is open, its content is readable, and there is no unsaved indicator |
| 5 | `Open Vault` → select the `NotAVault` folder in the directory picker | A SnackBar appears with `InvalidVaultException: no valid vault found at <path to NotAVault>`; the app remains on the Welcome screen; `NotAVault` is not added to recent vaults |
| 6 | On a disposable vault copy, delete `.noetec/vault.json` (or the entire `.noetec` folder), then click that copy's entry in recent vaults on Welcome | A SnackBar appears with `InvalidVaultException: no valid vault found at <path>`; the app remains on Welcome; the recent-vaults entry is neither deleted nor corrupted |
| 7 | Restart the app and repeat step 5 | Behavior is stable: the same SnackBar and Welcome screen |

**Pass criterion:** Recent vaults open with one click and restore the session;
invalid folders are rejected with `InvalidVaultException` in a SnackBar, are
not added to recent vaults, and do not damage existing entries; after a restart,
the app always shows Welcome and the unconfirmed recent-vaults list.

**Cleanup:** Delete the disposable vault copy from step 6.

**On failure, save:** Welcome screenshots after steps 5–7; the exact SnackBar
text; the contents of `.noetec` in the problematic folder.

---

## ONB-004. Showing and copying the 24-word recovery seed

**Suites:** A,B,C
**Priority:** P0

**Goal:** Verify that the 24-word recovery seed is available only through an
explicit action (`Show recovery seed`), exactly 24 words are shown, the seed is
copied to the clipboard through `Copy`, and the seed is NOT shown automatically
after vault creation.

**Preconditions:** Profile 1, with a vault containing owner identity open
(ONB-001).

**Test data:** None (the app generates the seed). A notepad/text file for
recording the seed as `<SEED_OWNER_24>` (store it outside the repository and
bug reports).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Recall/record: immediately after `Create Vault` in ONB-001, no dialog containing the seed appeared | The seed is not shown automatically after creation or when Settings is first opened |
| 2 | Settings → `This device` section → click `Show recovery seed` | The `Recovery seed` dialog opens with `Write these 24 words down and store them safely. They are the only backup of your identity — anyone with this seed can restore your identity.` and a monospace seed block |
| 3 | Count the words in the seed (separated by spaces, including line breaks) | Exactly 24 lowercase words from the BIP39 word list |
| 4 | Click `Copy` in the dialog | A `Seed copied to clipboard` SnackBar appears; the dialog remains open |
| 5 | Paste the clipboard into the notepad | The pasted text matches the displayed seed byte for byte and contains 24 words |
| 6 | Close the dialog with `Close` | The dialog closes and Settings remains open |
| 7 | Open `Show recovery seed` again | The same seed as in step 2 is shown |
| 8 | Record the seed as `<SEED_OWNER_24>` for ONB-005/ONB-007 | The seed is recorded outside the bug-tracking system |

**Pass criterion:** The seed is shown only through `Show recovery seed`,
contains exactly 24 words, `Copy` places it in the clipboard with the `Seed
copied to clipboard` SnackBar, and the seed is stable between displays.

**Cleanup:** Clear the clipboard; delete the seed from the notepad after the
dependent cases (ONB-005, ONB-007) are complete.

**On failure, save:** Dialog screenshots; the word count; do NOT attach the
seed itself to the report — record only the mismatch (sensitive data).

---

## ONB-005. Restoring the same user on a second device from a seed

**Suites:** B,C
**Priority:** P0

**Current run status:** **Blocked pending dedicated fix** — record this case
row as `Blocked` (reason: `restoreFromSeed owner trust binding pending dedicated
fix`), not `Passed`, `Failed`, or `Not applicable`. Positive restore from a seed
currently restores the identity/device without establishing the verified local
owner trust anchor binding (`trusted_keys.json` / locally pinned owner key).
Pages, `Users`/`Devices` verification, and `.sync` rounds after restore are
**not verified and must not be claimed to work today**. The steps below are the
post-fix acceptance criteria to execute once the dedicated owner trust binding
fix and review land. Do **not** work around the blocker by trusting the owner
public key from shared `.sync/users.json` (contract §2 forbids establishing
trust from shared contents) or by copying A's `trusted_keys.json` / `.noetec`
onto B.

**Goal:** Verify the §3.3 scenario (additional user device): on a second device
(Profile 2), `Restore from recovery seed` restores the same owner identity
(deterministic key → the same `userId`), establishes a verified local owner key
trust binding through the dedicated fixed recovery flow, and links the local
device in `devices/<ownerId>.json`.

**Preconditions (apply after the dedicated fix is available):** Profile 1:
vault `OnboardVault` has been created (ONB-001), and the seed is recorded as
`<SEED_OWNER_24>` (ONB-004). Profile 2 has its own independent folder prepared
according to README §2 (Profile 1's `.sync` contents plus only
`.noetec/vault.json` with `"rootPath"` set to Profile 2's folder path; no
`device.json`, `identity.json`, `trusted_keys.json`, or `state.sqlite` copied
from Profile 1). Profile 2: the app is on the Welcome screen.

**Test data:** `<SEED_OWNER_24>`; second device name: `Second Laptop`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 2: `Open Vault` → select the prepared independent folder containing transferred `.sync` and `.noetec/vault.json` | The vault opens without an existing local user identity or foreign writer state; a fresh `device.json` is created locally |
| 2 | Open Settings | The `Your identity` section contains `No identity is set up for this device in this vault yet. Restore your identity or join with an invitation to manage users and devices.` and the `Restore from recovery seed` and `Join via invitation` buttons. The `Users`/`Devices` sections show placeholders or empty registries (there is no local identity yet) |
| 3 | Click `Restore from recovery seed` | The `Restore from recovery seed` dialog contains a `Recovery seed (24 words)` field (hint `24 space-separated words`), a `Device name (optional)` field (hint `e.g. My Laptop`), and the explanation `The recovery seed is the backup you saved when the identity was created...` |
| 4 | Paste `<SEED_OWNER_24>`, enter `Second Laptop` in the name field, and click `Restore` | The dialog closes and no error SnackBar appears |
| 5 | Check Settings and pages after restore (and after `.sync` exchange if pages have not yet ingested) | A verified local owner trust binding now exists (established by the fixed flow through an explicitly verified path, never read as trusted from `users.json`); `Users` verifies and `Owner` is restored with the same userId; `Second Laptop` receives a new deviceId; welcome and the other pages are materialized from merge state built from `.sync` history — no `pages/` JSON files are created |
| 6 | Compare the user's `userId` on Profile 2 with the owner's `userId` on Profile 1 (the ID shown under `Owner` in `Users`) | The IDs match — the same identity was restored |
| 7 | Perform a two-way `.sync` exchange (copy only the contents of Profile 2's `.sync` into Profile 1's `.sync` and vice versa, according to the README) and wait for ingestion to finish | On Profile 1, `Devices` has two entries: `Default Device` (`this device` badge) and `Second Laptop`; Profile 2 has the same two entries, with the `this device` badge on `Second Laptop` |

**Pass criterion (post-fix only; currently Blocked):** Restore restores the
same owner (`userId`/key) **and a valid locally trusted owner key binding**,
registers a new deviceId with its own fresh local writer state, and does not
transfer the first device's writer state. `users.json` verifies against that
local trust binding. After the exchange, both devices are visible in the
registry, and pages are materialized from the signed journal into the editor and
catalog without live page files.

**Cleanup:** This case does not feed IDN-007 (IDN-007 uses Alice's device from
IDN-002). The vault is disposable — delete the copies according to the README
after any post-fix verification is complete.

**On failure, save:** Settings screenshots from both profiles (redacting any
seed text if a dialog is open); the SnackBar; the `userId` and deviceId from both
sides; the `.sync/streams/` file list without secret data. Never attach the seed.

---

## ONB-006. Incorrect seed length and 24 invalid words

**Suites:** B,C
**Priority:** P1

**Goal:** Verify local length validation in the app (exactly 24 words, an inline
error without closing the dialog) and local BIP39 word-list/checksum validation
in the app (`entropyFromMnemonic` / `bip39.validateMnemonic`, entirely local —
no server is involved; 24 words that do not form a valid mnemonic are rejected
with a SnackBar). No identity is created in either case.

**Preconditions:** Profile 2 (or any profile without identity in the open
vault), the `Your identity` section is displayed, and `users.json` exists (the
vault was created by an owner).

**Test data:** 12 words `alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu`; the same word 24 times: `zzzz` × 24 (not in the BIP39 word list). For optional step 4 only (after the dedicated fix): `<SEED_OWNER_24>`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | `Restore from recovery seed` → enter the 12 words from the test data → `Restore` | The dialog does NOT close; red text `Enter the 24-word recovery seed` appears under the `Recovery seed (24 words)` field; no SnackBar appears; no identity is created (the `Your identity` section remains) |
| 2 | Change the input to `zzzz` × 24 (exactly 24 words) → `Restore` | The dialog closes; a SnackBar appears with `Invalid recovery seed or this seed does not belong to the vault.`; the `Your identity` section remains; nothing appears in `Users`/`This device` |
| 3 | Open the restore dialog again | The fields are empty and there is no inline error — the state is clean |
| 4 (optional — **Blocked on current build**; run only after the `restoreFromSeed` owner trust binding fix is verified) | Restore the valid `<SEED_OWNER_24>` after the failed attempts | Restore succeeds with a verified local owner trust binding (ONB-005 post-fix criterion) — the previous rejections did not damage the vault state. While the known blocker is open, omit step 4 and record the omission in the report's Observations section |

**Pass criterion (runnable today: steps 1–3):** Incorrect length is blocked inline
(`Enter the 24-word recovery seed`, dialog open); 24 invalid words are rejected
by local BIP39 validation with the SnackBar `Invalid recovery seed or this seed
does not belong to the vault.`; in both cases no identity/device is created. The
positive follow-up restore (optional step 4) is `Blocked` pending the dedicated
`restoreFromSeed` trust-binding fix and is omitted from today's runnable pass
criterion, as defined in README "Known current manual blockers".

**Cleanup:** Delete disposable copies. Do not perform a real seed restore into a
profile you still need for other cases.

**On failure, save:** A screenshot of the dialog with the inline error; the
SnackBar text; UI confirmation that no new identity or device was created.

---

## ONB-007. Seed belonging to another vault

**Suites:** B,C
**Priority:** P1

**Goal:** Verify fail-closed rejection when restoring a valid 24-word seed that
does not match any active `users.json` entry in the current vault: `This seed
does not belong to the vault.` (§3.3 — restore is allowed only for an already
authorized user).

**Preconditions:** Profile 2. Two different vaults with independent pairs of
copies according to the README: a pair of copies of vault A (`OnboardVault`,
seed = `<SEED_OWNER_24>`) and a pair of copies of vault B (a different owner).
Profile 2 has its own copy of vault B open. Vault B is disposable.

**Test data:** `<SEED_OWNER_24>` (the seed of vault A's owner).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Settings in vault B → `Restore from recovery seed` → paste `<SEED_OWNER_24>` → `Restore` | A SnackBar appears with `This seed does not belong to the vault.`; the dialog closes |
| 2 | Check Settings | The `Your identity` section remains; no identity is created; `Users`/`This device` are unchanged |
| 3 | Check vault B's `.sync/users.json` on disk | The file is unchanged (no entries added, revision unchanged) |

**Pass criterion:** A foreign seed is rejected with `This seed does not belong
to the vault.`, no local identity is created, and the vault registry is
unchanged.

**Cleanup:** Delete disposable vault B; store the seed according to ONB-004.

**On failure, save:** Settings and SnackBar screenshots; a before/after diff of
`.sync/users.json`; confirmation that the seed is not from this vault (the fact,
without the seed itself).

---

## ONB-008. Restore/join controls are hidden when identity exists

**Suites:** B,C
**Priority:** P1

**Current run status:** **Blocked pending dedicated fix** — record this case
row as `Blocked` with reason `restoreFromSeed owner trust binding pending
dedicated fix` until the dedicated fix lands, because step 3 executes the
positive `restoreFromSeed` flow from ONB-005 (which currently does not establish
the verified local owner trust binding). Do not replace step 3 arbitrarily to
bypass the blocker; steps below are the post-fix acceptance criteria. Step 4's
negative rejection before identity creation is not itself subject to the trust
binding gap.

**Goal:** Verify that the `Restore from recovery seed` and `Join via invitation`
controls (the `Your identity` section) are displayed when there is no local
identity (`operator == null`) and are hidden when identity exists. Also verify
that submitting a seed restore requires `users.json` to exist (the restore flow
rejects before identity creation when `users.json` is absent; the controller's
`canRestoreIdentity` getter also reflects `operator == null` plus presence of
the `users.json` file).

**Preconditions (apply after the dedicated fix for steps 1–3):** Profile 1 with
a vault that has owner identity (ONB-001), and Profile 2 with an independent
identity-less copy of that vault (`operator == null`, `.sync/users.json` present,
prepared per README §2 without copying A's `.noetec` state). For step 4, a second
disposable identity-less copy with `.sync/users.json` deleted before opening it
while the app is closed on that copy.

**Test data:** None for steps 1–3. For step 4 use a **BIP39-valid** 24-word test
mnemonic, e.g. `<SEED_OWNER_24>` from ONB-004 (`restoreFromSeed` validates BIP39
**before** checking `users.json`, so an invalid placeholder string would produce
the invalid-seed SnackBar instead of the missing-registry one). Never use a real
wallet seed.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1 (identity exists): open Settings | There is no `Your identity` section and no `Restore from recovery seed` or `Join via invitation` buttons; `This device`, `Users`, and `Devices` are shown |
| 2 | Profile 2 (no identity, `users.json` exists): open Settings | The `Your identity` section is displayed with both buttons |
| 3 | Profile 2: perform positive seed restore (ONB-005, post-fix verified flow) and open Settings again | A verified local owner trust binding is established by the fixed restore flow; local identity exists (`operator != null`), so `Your identity` and both buttons have disappeared |
| 4 (on a separate disposable identity-less copy; runnable today) | With the copy's app closed, delete `.sync/users.json`, open the copy via `Open Vault` in a profile with no local identity for it, open `Restore from recovery seed`, paste `<SEED_OWNER_24>` (a BIP39-valid mnemonic), and click `Restore` | A `This vault has no registered users.` SnackBar appears; no identity is created — `entropyFromMnemonic` passes, then `restoreFromSeed` rejects before writing identity because `users.json` is missing (contract §3.3 / §5 authorization check) |

**Pass criterion (post-fix for steps 1–3; currently Blocked):** `Your identity`
with the restore/join controls is visible when `operator == null` and hidden
once local identity exists; restore without `users.json` is rejected with
`This vault has no registered users.` without creating an identity.

**Cleanup:** Delete the disposable copy from step 4.

**On failure, save:** Settings screenshots for both states; the SnackBar text.
