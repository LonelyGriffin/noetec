# Identity and Devices — Manual Test Cases

> Journal-only sync v3 scenarios; registries, keys, and onboarding run on the
> current sync v3 / `VaultWriter` runtime. The rules are defined by
> [sync security v3](../../contracts/sync-security-v3.md).

These cases cover user and device management: renaming a device, the complete
invitation cycle (Invite → Join → Confirm), cancelling and reusing invitations,
resilience to malformed/tampered payloads, non-owner permissions, revoking
devices and users, and prohibiting restore for a revoked user.

For the environment (Profile 1 — owner device, Profile 2 — participant device,
independent vault copies, `.sync` transport, suites A/B/C), see
[../README.md](../README.md). Invitations and join requests are delivered
between profiles by copying/pasting payloads (implementation-defined transport,
§3.2); QR is not used.

Only the contents of `.sync`, containing registries and the signed journal of
vault-wide device streams, are transferred between profiles by a `.sync`
exchange. `.noetec` is local device/writer state and is never exchanged or copied
between independent devices; see the [README](../README.md) §2 for preparing an
independent profile folder with a fresh local device identity. Live `pages/`
projection files do not exist. The steps call an exchange a `.sync` exchange and
specify its direction.

The app has no UI for deleting pages: any file changes to test vaults
(deleting/restoring files and folders) are performed with an external file
manager or by restoring a vault copy.

Common case rules:

- Order matters: IDN-002 is the base enrollment cycle. For the revocation
  chain, run **IDN-006 before IDN-007** (Alice and her device must still be
  active for IDN-006), then **IDN-007 → IDN-008 → IDN-009** on the preserved
  disposable copies (IDN-007 revokes Alice's device only, IDN-008 revokes
  Alice's user, IDN-009 checks seed-restore rejection of the revoked user on
  Profile C). Run non-chain cases that create extra participants (`IDN-003`,
  `IDN-005`) on their own disposable copies so they do not pollute this state.
- Invitation and join request payloads contain `sec` (a shared secret) and
  signatures. They are temporary secrets for local clipboard transfer between
  A and B **only**: never include them in reports, defects, issue trackers, or
  attached evidence (crop/redact screenshots, never attach
  `.noetec/invitations.json`), and clear the clipboard after each transfer and
  after the run. Recovery seeds are likewise never shown in screenshots or
  reports (see README Safety rules and
  [report-template.md](../report-template.md)).
- Registries are stored in `.sync/users.json` and
  `.sync/devices/<userId>.json`; streams are stored in
  `.sync/streams/<userId>--<deviceId>/`. Local invitations and writer state are
  not transferred between devices. Private keys remain in OS secure storage.
  Settings `Devices` shows only the local operator's device registry
  (`devices/<operatorId>.json`), and `Revoke device` edits that operator's own
  registry; `Revoke user` in `Users` is owner-only.

---

## IDN-001. Rename device and empty-name validation

**Suites:** A,B,C
**Priority:** P1

**Goal:** Verify renaming the local device, persisting the name in local state,
displaying it in `This device` and `Devices`, and blocking an empty name.

**Preconditions:** Profile 1, with a vault containing owner identity open
(ONB-001). `This device` displays `Default Device`.

**Test data:** New name: `My Laptop`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Settings → `This device` → the icon with tooltip `Rename device` | The `Rename device` dialog opens; the `Device name` field (hint `My Laptop`) is prefilled with `Default Device`; `Cancel` and `Rename` buttons are shown |
| 2 | Clear the `Device name` field | The field is empty (the `Rename` button may remain enabled — this is expected; the button state is recalculated only when the dialog rebuilds) |
| 3 | With the field empty, click `Rename` (or press Enter) | Nothing happens: an empty submit is a no-op, the dialog remains open, the name is unchanged, and no errors appear |
| 4 | Enter `My Laptop` and click `Rename` | The dialog closes; the device name updates to `My Laptop` in `This device` and `Devices`; the `this device` badge remains; no error SnackBar appears |
| 5 | Restart the app, open the vault from recent vaults, and open Settings | The device name `My Laptop` is persisted |
| 6 | Open `Rename device` again | The field is prefilled with `My Laptop` |

**Pass criterion:** An empty name does not rename the device (clicking `Rename`
or pressing Enter is a no-op and the dialog remains open — a disabled button is
not required); a valid name immediately appears in both sections and survives
an app restart.

**Cleanup:** Not required (the name is local and can be renamed back).

**On failure, save:** Screenshots of the dialog and Settings before and after
the restart.

---

## IDN-002. Complete Invite → Join → Confirm cycle

**Suites:** B,C
**Priority:** P0

**Goal:** Verify new-participant enrollment according to §3.2: the owner creates
an individual invitation (copy/paste payload), the participant joins (local
owner-key binding, identity, device, copy/paste join request), and the owner
confirms the join request and publishes the signed authorization. After
confirmation, the participant can write and the owner device accepts their
records.

**Preconditions:** Profile 1: vault `OnboardVault` with owner identity
(ONB-001) on its own folder (A). Profile 2: its own independent identity-less
copy prepared per README §2 (`vault.json` with B's `rootPath` plus A's current
`.sync` containing `users.json` with `Owner`; no local `identity.json` or
`state.sqlite` from A). Profile 2's app is on the Welcome screen; A and B have
not exchanged `.sync` since A last wrote its registries.

**Test data:** Participant name: `Alice`. Clipboard for local transfer of
payloads between A and B (cleared at cleanup).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: Settings → `Users` → the `Add user` icon | The `Invite user` dialog opens with a `Name` field (hint `e.g. Alice`) |
| 2 | Enter `Alice` → `Invite user` | The `Invitation created` dialog opens with `Send this invitation to Alice. It alone does not grant access — you confirm their key before they can participate.` and a monospace payload |
| 3 | Click `Copy` in the dialog | An `Invitation copied to clipboard` SnackBar appears; the dialog remains open |
| 4 | `Close` | The dialog closes; an `Alice (invited)` row with `Awaiting join request` appears in `Users` on A |
| 5 | Profile 2: `Open Vault` → open B's prepared folder → Settings → `Join via invitation` | The `Join via invitation` dialog opens with `Invitation` (hint `Paste the invitation the owner sent you`) and `Your name` (hint `e.g. Alice`) fields |
| 6 | Paste the invitation payload from step 3, enter the name `Alice` → `Join` | No error SnackBar appears; the `Join request` dialog opens with `Send this join request to the owner of the vault. They confirm it before Alice can participate.` and the join-request payload. Join pins the owner key locally from the invitation and creates Alice's identity and device registry locally |
| 7 | `Copy` → `Join request copied to clipboard` SnackBar → `Close` | The join request is in B's clipboard; on B's Settings, `Your identity` has disappeared; `Users` still contains only `Owner` (`owner` badge) because A's confirmation has not reached B yet; `Devices` lists Alice's device `Default Device` with a `this device` badge |
| 8 | Transfer only the clipboard join request to A. On A (Profile 1): in the `Alice (invited)` row, click the `Confirm join request` icon | The `Confirm Alice` dialog opens on A with a `Join request` field (hint `Paste the participant's join request`). No `.sync` exchange has been needed for the clipboard payloads |
| 9 | On A: paste the join request from step 7 → `Confirm` | No error SnackBar appears on A; the `Alice (invited)` row disappears; user `Alice` appears active in `Users` on A (without an `owner` badge); `Owner` retains the `owner` badge; A's `.sync/users.json` now contains Alice's signed user record |
| 10 | Perform a one-way `.sync` exchange **A → B** (per README §3, without deleting B's extra files) and wait for registry refresh on B (open/close Settings, or cleanly reopen B's vault if needed). Clear both clipboards afterwards | B receives A's updated `users.json` before B creates or saves its page. On B, `Users` now shows both `Owner` (`owner` badge) and active `Alice`; the `Alice` `userId` shown on B matches the `Alice` `userId` on A. On B, `Devices` still lists Alice's device |
| 11 | Profile 2 (now authorized): `Pages` → `New Page`, enter the title `alice-page` in the inline rename field and press Enter | The page `alice-page` appears in `Pages` and stays open in its editor tab; rename mode closes with no error SnackBar (no `pages/` file is created) |
| 12 | Enter `alice-edit` on `alice-page` and save (Ctrl+S) | The text is saved cleanly on B: the dirty indicator disappears and no recovery/storage error banner remains; Alice's record is written to B's `.sync` journal stream for her active device |
| 13 | Perform a two-way `.sync` exchange per README §3 (A → B, then B → A; neither `users.json` nor `devices/<aliceUserId>.json` is modified by both sides after step 10). Wait for ingestion on both copies (cleanly reopen the vault if the watcher has not applied yet) | On A, `alice-page` appears in `Pages` and contains `alice-edit` when opened — A accepted Alice's user, her active device, and her stream. On B, `alice-page` with `alice-edit` and active `Alice` in `Users` are also present; both copies have the same `Alice` `userId` and the same `alice-page` `pageId` (checkable in `open_page_ids` with the page open) |

**Pass criterion:** The §3.2 cycle finishes without errors: invitation and join
request payloads travel only via clipboard, owner confirmation happens on A,
and **A's authorization reaches B via a one-way A → B `.sync` delivery (step 10)
before B saves its page (steps 11–12)**. At save time B's local verified
`users.json` authorizes `Alice` and B's local device registry authorizes her
device. After the two-way exchange (step 13), `Alice` is active with the same
`userId` in `Users` on both copies and A materializes and keeps `alice-edit` in
`alice-page`.

**Cleanup:** Alice, her active device, and the accepted `alice-page` remain on
both copies for IDN-006, IDN-007, and IDN-008. Do not delete the page or restore
an older backup after this point.

**On failure, save:** SnackBar texts, `Users`/`Devices` screenshots from both
profiles, and non-secret `userId`/`deviceId` values. Do **not** attach
invitation or join request payloads, unredacted screenshots of the
`Invitation created`, `Join request`, or `Confirm Alice` dialogs (crop or
redact any visible payload), or `.noetec/invitations.json` — README safety rules
and [report-template.md](../report-template.md) forbid them in reports and
attached evidence.

---

## IDN-003. Cancelling an invitation and attempting to reuse it

**Suites:** B,C
**Priority:** P1

**Goal:** Verify that a cancelled invitation cannot be used for enrollment
(§3.2: a used/cancelled invitation MUST NOT authorize another enrollment): the
owner cancels a pending invitation; the participant can still join (the status
is stored locally by the owner), but the owner cannot confirm the join request
— it is rejected with `This invitation was already used or cancelled.` and the
user is not added.

**Preconditions:** Profiles 1 and 2 with independent copies of one vault (owner
from ONB-001), with `.sync` exchange according to the README.

**Test data:** Name: `Bob`; name for the second invitation: `Carol`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: `Add user` → `Bob` → `Invite user` → `Copy` → `Close` | A `Bob (invited)` / `Awaiting join request` row appears in `Users`; the payload is in the clipboard |
| 2 | In the `Bob (invited)` row, click the `Cancel invitation` icon | The `Cancel invitation` dialog opens with `Cancel the invitation for Bob? A cancelled invitation cannot be used to join.` and `Keep` and red `Cancel invitation` buttons |
| 3 | Click `Keep` | The dialog closes and the `Bob (invited)` row remains — cancellation was not performed |
| 4 | Again `Cancel invitation` → red `Cancel invitation` | The dialog closes; the `Bob (invited)` row disappears from `Users` |
| 5 | Profile 2: `Join via invitation` → paste the CANCELLED payload, enter the name `Bob` → `Join` | Join succeeds without errors on the participant side (the payload is valid and signed; invitation status is stored only by the owner): the `Join request` dialog opens |
| 6 | `Copy` → `Close` | The join request from the cancelled invitation is in the clipboard |
| 7 | Profile 1: `Add user` → `Carol` → `Invite user` → `Close` (Carol's payload is not needed) | A `Carol (invited)` row appears in `Users` — it provides access to the confirmation dialog |
| 8 | In the `Carol (invited)` row, click `Confirm join request`, paste Bob's join request from step 6 → `Confirm` | A SnackBar appears with `This invitation was already used or cancelled.`; neither `Bob` nor `Carol` is added to `Users` (only `Owner` and, if present, Alice); the `Carol (invited)` row remains — her invitation has not been consumed |

**Pass criterion:** Cancelling an invitation removes the pending row; joining
with the cancelled payload does not fail on the participant side (this is
expected), but confirmation is rejected with `This invitation was already used
or cancelled.`; no user is authorized again or through someone else's
invitation.

**Cleanup:** Cancel `Carol`'s invitation (as in step 4) or leave it pending — the
state is local to the disposable vault.

**On failure, save:** The SnackBar text and a `Users` screenshot after step 8
(crop or redact the `Join request` field in `Confirm Carol` so Bob's join
request payload is not visible). Do not attach invitation or join request
payloads.

---

## IDN-004. Malformed, tampered, and other-vault invitations

**Suites:** B,C
**Priority:** P1

**Goal:** Verify participant-side rejections for a corrupted invitation (§3.2
step 2 fail-closed, without writing state): non-JSON/base64url (`Invalid
input.`), a signature mismatch (`This invitation is invalid or was tampered
with.`), and an invitation from another vault (`This invitation belongs to a
different vault.`).

**Preconditions:** Profile 2: its own copy of vault B is open (without
identity), and the `Your identity` section is visible. Profile 1: its own copy
of vault A, with a valid invitation created (payload copied according to
IDN-002). Vault B is disposable.

**Test data:** (1) the text `hello world, not an invitation`; (2) a valid
payload from vault A, tampered with as follows: decode base64url into JSON,
replace several characters inside the `sig` field value with other base64url
alphabet characters (`A–Z a–z 0–9 - _`), and encode it back into base64url —
the JSON remains valid and the field structure is preserved, but the signature
does not match; (3) the unchanged payload from vault A.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | `Join via invitation` → enter `hello world, not an invitation` in the `Invitation` field, enter the name `Alice` → `Join` | An `Invalid input.` SnackBar appears; the `Your identity` section remains; no join request is shown |
| 2 | Repeat with payload (2) — tampered | A `This invitation is invalid or was tampered with.` SnackBar appears; the `Your identity` section remains; no join request is shown |
| 3 | Check the state after rejection | No local identity or trusted owner-key binding is created; `Your identity` remains available |
| 4 | Repeat with payload (3) — the invitation from vault A | A `This invitation belongs to a different vault.` SnackBar appears; the `Your identity` section remains |
| 5 | After all rejections: `Join via invitation` with a valid invitation specifically for vault B | Join succeeds — the previous rejections did not damage the state |

**Pass criterion:** All three kinds of corruption produce the corresponding
SnackBar, no identity is created, no trusted binding is written, and a valid
join works after the rejections.

**Cleanup:** Delete vault B; discard the tampered payload.

**On failure, save:** The SnackBar text from each step and a screenshot of the
`Your identity` section (crop or redact so no typed or pasted invitation text
is visible). Never attach invitation payloads.

---

## IDN-005. Malformed and mismatched join requests

**Suites:** B,C
**Priority:** P1

**Goal:** Verify owner-side rejections during confirmation (§3.2 step 4): a
malformed request (`The join request is malformed.`), a secret mismatch (`The
join request does not match the invitation.`), and an invalid possession proof
(`The join request failed the key check.`). The user is not added, the
invitation remains pending, and a valid request is confirmed after the
rejections.

**Preconditions:** Profile 1 (owner): vault A with an invitation for `Dave`
created per IDN-002 steps 1–4 (on a fresh vault or alongside Alice — do not use
a cancelled invitation for `Dave`); the `Dave (invited)` row is pending on A.
Profile 2: use a **fresh identity-less** independent copy `B-Dave` prepared per
README §2 from A's current `.sync` (no `identity.json` on B-Dave — do not reuse
Alice's Profile 2 copy after IDN-002, because `joinFromInvitation` refuses a
second local identity in the same folder). Perform join on B-Dave per IDN-002
steps 5–7, and keep the original join request `JR` temporarily in a local
scratch file **outside the repository and outside any report/evidence folder**
(delete it in Cleanup).

**Test data:** `JR` — Dave's valid join request (base64url JSON with fields
`v`, `vault`, `inv`, `sec`, `uid`, `key`, `name`, `sig` — the `sec` field is a
shared invitation secret); `JR-sec` — a copy of `JR`, decoded from base64url,
with one letter changed inside the `sec` field value and encoded back;
`JR-name` — the same with one letter changed inside the `name` value.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: `Confirm join request` for `Dave (invited)` → paste the INVITATION payload (not a join request) into the `Join request` field → `Confirm` | A `The join request is malformed.` SnackBar appears; `Dave` is not added; the `Dave (invited)` row remains |
| 2 | In the same dialog/row: paste `JR-sec` → `Confirm` | A `The join request does not match the invitation.` SnackBar appears; `Dave` is not added; the invitation remains pending |
| 3 | Paste `JR-name` → `Confirm` | A `The join request failed the key check.` SnackBar appears; `Dave` is not added; the invitation remains pending |
| 4 | Paste the original `JR` → `Confirm` | No error SnackBar appears; the `Dave (invited)` row disappears; `Dave` is added to `Users` on A |

**Pass criterion:** Each forgery produces its exact SnackBar without side
effects (the user is not added and the invitation is not consumed), after which
the original valid request is confirmed successfully.

**Cleanup:** Delete the local scratch file holding `JR`, `JR-sec`, and
`JR-name`, and clear the clipboard. `Dave` remains a participant on these
disposable copies only (IDN-008 revokes Alice, not Dave).

**On failure, save:** The SnackBar text from each step and a `Users` screenshot
(crop or redact the `Join request` field and any payload text in the
`Confirm Dave` dialog). Never attach `JR`, `JR-sec`, `JR-name`, or any invitation
payload to the report, evidence, or issue tracker.

---

## IDN-006. Non-owner permissions and the Show key / Hide key toggle

**Suites:** B,C
**Priority:** P1

**Goal:** Verify that a non-owner (Alice) does not see owner-only controls
(`Add user`, `Revoke user`) but can perform her own operations (rename device,
`Show recovery seed`, revoke her devices), and that each active user's public
key is revealed with the `Show key` / `Hide key` toggle.

**Preconditions:** Profile 2: Alice is confirmed (IDN-002), identity exists,
`.sync` exchange has been performed, and `Users` shows `Owner` (`owner` badge)
and `Alice`.

**Test data:** None.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 2: Settings → `Users` section | `Owner` (`owner` badge) and `Alice` are visible; there is NO `Add user` button; user rows have no `Revoke user` icon |
| 2 | `This device` section | `Rename device` and `Show recovery seed` are available — the non-owner manages her own device |
| 3 | `Devices` section | Alice's device list; active entries have a `Revoke device` icon (the operator owns her device registry); the local device has a `this device` badge |
| 4 | In the `Owner` row: under the name is a truncated key such as `…xxxxxxxx…` (first and last characters with an ellipsis); click the icon with tooltip `Show key` | The full public key is displayed (monospace), and the tooltip changes to `Hide key` |
| 5 | Click `Hide key` | The key is truncated again and the tooltip is `Show key` |
| 6 | Repeat in the `Alice` row | The toggle works in the same way |
| 7 | Check that there are no pending invitations | Alice has no `<name> (invited)` rows — invitations are stored locally by the owner and are unavailable to a non-owner for confirmation/cancellation |

**Pass criterion:** A non-owner sees the user registry without owner-only
actions; her devices/seed/rename are available; key revelation is an explicit
action with `Show key`/`Hide key` toggling in both directions.

**Cleanup:** Not required.

**On failure, save:** A `Users`/`Devices` screenshot on Alice's profile.

---

## IDN-007. Revoke device: old data is preserved and owner access is unaffected

**Suites:** B,C
**Priority:** P0

**Goal:** Verify device revocation (§7: device tombstone and strict allowlist in
`.sync/devices/<userId>.json`): revoking one device does NOT revoke the user or
their user key (`§5` — no `removedAt` on the user record in `users.json`);
previously accepted history remains verifiable and preserved (`§§5–6`); and new
records from the revoked device stream are not applied by other devices
(§7 allowlist and §9 verification/failure reporting).

**Preconditions:** Profiles 1 and 2 keep the two copies from completed IDN-002
(with two-way `.sync` exchange done at step 13): Profile 1 (A) is the owner
(`Default Device`); Profile 2 (B) has Alice's local identity and Alice's device
`Default Device` (`aliceDeviceId`), and the accepted `alice-page` containing
`alice-edit` exists on both copies. No positive seed restore (ONB-005 or
README §2.1) is used here — this case is independent of the `restoreFromSeed`
trust-binding blocker.

UI note: `Settings → Devices` lists only the **local operator's** device
registry (`devices/<operatorId>.json`), and its `Revoke device` action
tombstones a device in the operator's own device registry signed by that user.
Therefore Alice revokes her own device on **Profile 2 (B)**; the owner on A
cannot do it from his `Devices` section.

**Test data:** `aliceUserId` (Alice's `userId`, shown under `Alice` in `Users`);
`aliceDeviceId` (Alice's device UUID in B's `Devices` row); text of a new edit
on the revoked device: `post-revoke-edit`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | On Profile 2 (B, Alice): Settings → `Devices` → the `Revoke device` icon on the local `Default Device` row | The `Revoke device` dialog opens with `Revoke "Default Device" (<deviceId>)? This device will lose access to the vault.` and `Cancel` and red `Revoke` buttons |
| 2 | Click `Cancel` | The dialog closes; the device row stays active with its `Revoke device` icon and no red `Revoked` label |
| 3 | Again `Revoke device` → click red `Revoke` | The device row gains a red `Revoked` label and its `Revoke device` icon disappears; the `this device` badge on the local row remains visible (current UI); no error SnackBar appears; `.sync/devices/<aliceUserId>.json` on B contains a device record for `aliceDeviceId` with non-null `removedAt` (§7) |
| 4 | On B, open `Users` and `This device → Show recovery seed` (close the seed dialog right after checking) | `Users` still shows `Alice` **active** (no red `Revoked` on Alice's user card, public key row present) and `Owner` with `owner` badge: device tombstone ≠ user tombstone (§5 vs §7). The seed dialog opens the same 24-word seed — user key and seed are unchanged. If `<SEED_ALICE_24>` for IDN-009 was not recorded earlier, note it privately offline now (never photograph or attach it), then close the dialog and clear the clipboard |
| 5 | Before writing any post-revoke edit, deliver the updated device registry from B to A with a one-way `.sync` exchange **B → A** (README §3, `/XO` keeps registries safe). Wait for registry processing on A (or close and cleanly reopen A's vault) | A's `.sync/devices/<aliceUserId>.json` now has the device tombstone (`removedAt` non-null for `aliceDeviceId`). Because the tombstone reaches A before any post-revoke segment exists, A cannot ingest the later edit under an old registry. On A, `Users` still shows `Alice` active and `Devices` shows Owner's `Default Device` active (`this device` badge) |
| 6 | On Profile 1 (A, Owner): on `welcome`, type `owner-still-writes` and press Ctrl+S | The edit saves cleanly on A: the dirty indicator disappears and no storage/recovery error banner appears. The owner's device, stream, and vault write access remain fully functional |
| 7 | Perform a one-way `.sync` exchange **A → B** and wait for ingestion on B (or cleanly reopen B's vault) | B materializes `owner-still-writes` on `welcome` (the owner's active stream is still accepted; §5 also notes transport read access is not a write permission). B still has `alice-page` with `alice-edit`; B's local data and local identity are preserved |
| 8 | Before editing on B, copy B's current segment file(s) for stream `<aliceUserId>--<aliceDeviceId>` from `.sync/streams/<aliceUserId>--<aliceDeviceId>/` into `evidence/` for later comparison. Then on B open `alice-page`, type `post-revoke-edit` (for example after pressing Enter in a new paragraph), and press Ctrl+S; record the local UI/banner state | Local data on B is preserved: accepted `alice-edit` is not wiped from B and `.noetec/state.sqlite` is not deleted. The local write path on the revoked device itself is **not** peer acceptance — B's own local writer path may publish the transaction to B's local `.sync` stream/merge state (or report a local save/sync error with local data kept). Do **not** require a local writer-state recovery banner and do **not** try to "repair" B's writer state; acceptance is verified on A in step 9 (§7, §9) |
| 9 | Perform a one-way `.sync` exchange **B → A** (merges B's stream segment and registries into A; never deletes A's files) and let A process the round (wait for watcher sync; if unsure, close and cleanly reopen A's vault so replay/round completes). Compare A's `.sync/streams/<aliceUserId>--<aliceDeviceId>/` segment files with the pre-exchange copies from step 8 | `post-revoke-edit` is **not** applied to `alice-page` on A (A's saved/merged `alice-page` contains only previously accepted content). A rejects/suspends Alice's stream before merge via the strict allowlist (`keyForActiveStream` returns null for the tombstoned device): failure reporting/log shows source stream `<aliceUserId>--<aliceDeviceId>` and an unauthorized/inactive user-or-device reason (`§7`, `§9` step 4). Source segment files in A's `.sync` are **not rewritten, truncated, or deleted** by A (`§9`) |
| 10 | Compare previously accepted history and owner edits on both A and B | The previously accepted `alice-edit` remains in `alice-page` on **both** A and B (revocation does not delete previously accepted history — `§§5–6`, and §6 explicitly states revocation does not destroy previously accepted history). `owner-still-writes` on `welcome` remains on both A and B. Any `post-revoke-edit` still visible in B's local editor on `alice-page` is B's unaccepted local state, not accepted history |

**Pass criterion:** A device tombstone (`removedAt` non-null) exists in
`.sync/devices/<aliceUserId>.json` and is visible as `Revoked` on B (`§7`).
Alice's user record in `users.json` remains active, her key and seed are
unchanged (`§5`), and the owner's active device/stream keeps writing and is
accepted (`owner-still-writes`). After the post-revoke segment is delivered
to A, A does **not** apply `post-revoke-edit` (strict allowlist `§7`, `§9` step 4),
reports the rejection with source and reason, and leaves the source segment
files intact (`§9`); B's local data is preserved (`§7`). Previously accepted
`alice-edit` is preserved on both copies (`§§5–6`). The pass criterion is **not**
based on a local Ctrl+S failure banner or on local writer-state recovery.

**Cleanup:** **Keep** both profiles' vault copies and this state for IDN-008:
Alice's device is revoked, while Alice's user record in `users.json` is still
active on both copies. Do not restore backups or delete `state.sqlite`. Do not
attach or retain seed screenshots.

**On failure, save:** `Devices` on B and `Users`/`Devices` on A screenshots (with
the seed dialog closed); read-only copies of `.sync/users.json` and
`.sync/devices/<aliceUserId>.json` (public registry data); sync failure logs with
stream source/reason; editor screenshots of `alice-page` and `welcome`; and the
pre/post segment copies from step 8/9. Never attach `state.sqlite`, seeds,
secure storage contents, or invitation/join payloads.

---

## IDN-008. Revoke user

**Suites:** B,C
**Priority:** P0

**Goal:** Verify user revocation (`§5` User authorization: non-null `removedAt`
is a user revocation tombstone in owner-signed `.sync/users.json` and suspends
current authorization): new contributions are not accepted from the revoked
user, previously accepted history remains preserved (`§§5–6` — §6 states
revocation does not destroy previously accepted history), and continued vault
operation for everyone else.

**Preconditions (normal sequence — follows IDN-007):** Use the same Profiles 1
(A, Owner) and 2 (B, Alice) and vault copies kept by IDN-007 Cleanup. After
IDN-007 and its step 9 exchange, both copies have Alice's device tombstoned in
`.sync/devices/<aliceUserId>.json`, while Alice's **user** record in
`users.json` is **still active** (not a user tombstone). Alice's accepted edit
`alice-page` with `alice-edit` exists on both. `<SEED_ALICE_24>` is already
recorded privately (IDN-007 step 4) for IDN-009 — or record it now on B via
`Show recovery seed` **before step 3** (never photograph or attach it).

Standalone alternative (if IDN-008 is run without IDN-007): prepare a fresh pair
of copies after IDN-002 with its step 13 two-way `.sync` exchange completed, so
Alice's user and device are active and `alice-edit` is accepted on both, and
record `<SEED_ALICE_24>` on B before step 3. In standalone mode only the user
tombstone (§5) is being revoked in this case, which alone makes
`keyForActiveStream` return null. Do not use `restoreFromSeed` (ONB-005 / README
§2.1, currently Blocked) in either variant.

**Test data:** Text of Alice's edit after revocation: `alice-after-revoke` (use
`welcome` for steps 7–8 so it does not mix with any unaccepted local edit left
on `alice-page` by IDN-007).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1 (A): `Users` → the `Revoke user` icon in the `Alice` card | The `Revoke user` dialog opens with `Revoke Alice (<userId>)? Their devices will lose access to the vault.` and `Cancel` and red `Revoke` buttons |
| 2 | `Cancel` | The dialog closes and Alice's card is unchanged (no `Revoked` label) |
| 3 | Again `Revoke user` → `Revoke` | Alice's card shows red `Revoked` text and the `Public key` row is replaced (the card subtitle still shows `userId`); A's `.sync/users.json` has non-null `removedAt` on Alice's record (§5 tombstone); `Owner` with the `owner` badge is unchanged. Note: current UI renders `Revoke user` icon based on operator-is-owner, so the icon on Alice's card **can remain visible** — do not assert its disappearance and do not click it again on Alice |
| 4 | Attempt to revoke the owner: in the `Owner` card, click the `Revoke user` icon (displayed for the owner too), then click `Revoke` in the `Revoke user` dialog | A `The owner cannot be revoked.` SnackBar appears (`cannotRevokeOwner`); the `Owner` card is unchanged (`owner` badge and `Public key` row present, no `Revoked` label) — the owner record is the vault trust root and cannot be revoked via `users.json` (§5) |
| 5 | On A, add `owner-works` in a new paragraph on `welcome` and press Ctrl+S | The edit saves cleanly on A (dirty indicator clears, no storage/recovery error banner); the vault works for the owner |
| 6 | Perform a one-way `.sync` exchange **A → B** (delivering updated `users.json` and A's stream); on B, wait for ingestion/registry refresh (or close and cleanly reopen B's vault) | B's `Users` shows Alice marked with red `Revoked` and the `users.json` tombstone is verified under B's pinned owner key; Alice's previously accepted data (`alice-edit`) remains in `alice-page` on both A and B; `owner-works` is materialized on B's `welcome` |
| 7 | On B, open `welcome`, add `alice-after-revoke` in a new paragraph, press Ctrl+S, and record the local UI/banner state | Local data on B is preserved (accepted content is not wiped from B; `state.sqlite` is not deleted). As in IDN-007, B's own local write path is **not** peer acceptance: B may record the edit locally or show a local save/sync error with local data kept. For peers B's stream is now unauthorized via `activeKeyFor == null` (user tombstone, `§5`; plus `isDeviceActive == false` when following IDN-007). Acceptance is verified on A in step 8 — no local recovery banner or state repair is required |
| 8 | Copy B's current segment file(s) for Alice's stream from `.sync/streams/<aliceUserId>--<aliceDeviceId>/` to `evidence/` for comparison. Perform a one-way `.sync` exchange **B → A** and let A process the round (wait for watcher sync, or close and cleanly reopen A's vault). Compare A's segment files with the pre-exchange copies | `alice-after-revoke` is **not** applied to `welcome` on A; `owner-works` (and `owner-still-writes` from IDN-007) remain. A rejects/suspends Alice's stream before merge: sync failure/log reports source stream `<aliceUserId>--<aliceDeviceId>` and reason `stream is not authorized: user or device is missing or inactive in the accepted registries (§7)` (literal runtime reason string; the user tombstone itself is defined in contract `§5` and stream allowlist verification in `§9` step 4). A does **not** rewrite, truncate, or delete the delivered source segment files (`§9`) |
| 9 | Check Alice's history on both A and B | Previously accepted `alice-edit` remains in `alice-page` on **both** copies — user revocation does not destroy previously accepted history (`§§5–6`). `alice-after-revoke` is not part of A's materialized `welcome` |

**Pass criterion:** User tombstone (`removedAt` non-null in `users.json`, `§5`)
is published by the owner, cannot be applied to the owner (`cannotRevokeOwner`),
and is verified as `Revoked` on B after A → B delivery. New post-revocation
records from Alice's stream are not applied on A (user authorization `§5`,
verification `§9` step 4), failures identify source and reason, and source
segment files remain unchanged (`§9`). Local data on B and previously accepted
`alice-edit` history are preserved (`§§5–6`). The criterion does not depend on
a local Ctrl+S failure banner on B.

**Cleanup:** The state (Alice's **user** revoked in `users.json` on A and B) is
needed for IDN-009 — keep A's copy (with its `.sync/users.json` tombstone) and B
until IDN-009 is complete. Do not restore backups or delete `state.sqlite`.

**On failure, save:** `Users`/`Devices` screenshots from A and B (with the seed
dialog closed); read-only copies of `.sync/users.json` (and
`.sync/devices/<aliceUserId>.json` when following IDN-007); sync failure logs
showing source and reason; and pre/post segment comparison copies. Never attach
`state.sqlite`, seeds, secure storage contents, or invitation/join payloads.

---

## IDN-009. Restoring a revoked user is prohibited

**Suites:** C
**Priority:** P1

**Goal:** Verify fail-closed rejection when restoring a revoked user's identity
from their valid seed (§3.3 + §5: a tombstone entry is not authorization, even
if the public key matches).

**Preconditions:** IDN-008 is complete, so Owner A's `.sync/users.json` contains
Alice's user tombstone (`removedAt` non-null). Prepare Profile C's isolated,
disposable folder per README §2 **from A's current `.sync` contents** plus
`.noetec/vault.json` with `"rootPath"` set to C's folder path (no `device.json`,
`identity.json`, `trusted_keys.json`, or `state.sqlite` from A or B; C's fresh
`device.json` is created when C opens the folder). This `.sync` copy already
carries `users.json` with Alice's tombstone. Alice's seed was recorded privately
as `<SEED_ALICE_24>` before user revocation (during IDN-007 step 4 or on B before
IDN-008 step 3 via `Settings → Show recovery seed`).

This negative case is **runnable today and NOT blocked** by the positive
`restoreFromSeed` trust-binding blocker: `restoreFromSeed` checks the raw
`users.json` for an active record matching the derived public key **before**
writing identity or establishing owner trust, and skips tombstoned records
(§3.3, §5). Record `Passed` or `Failed` normally based on the steps below.

**Test data:** `<SEED_ALICE_24>` — Alice's valid 24-word seed.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile C: `Open Vault` → its own vault copy → Settings | The `Your identity` section is displayed (`No identity is set up for this device in this vault yet...`) |
| 2 | `Restore from recovery seed` → enter `<SEED_ALICE_24>` → `Restore` | A `This seed does not belong to the vault.` SnackBar appears; the dialog closes |
| 3 | Check Settings | The `Your identity` section remains; no identity is created; `Users`/`This device` are unchanged |
| 4 | Check `.sync/users.json` | Alice's entry remains a tombstone (`removedAt` is not null), and no new entry is added to the file |

**Pass criterion:** A revoked user's valid seed is rejected with `This seed does
not belong to the vault.`, no identity or device is created, and the registry is
unchanged.

**Cleanup:** Delete Alice's seed from notes; handle the disposable vault
according to the README.

**On failure, save:** The SnackBar; a Settings screenshot; confirmation of the
entry's tombstone state (the fact, without the seed).
