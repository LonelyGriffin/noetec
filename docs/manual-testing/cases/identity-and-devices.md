# Identity and Devices — Manual Test Cases

> Target sync v3 scenarios; registries, keys, and onboarding are implemented and
> used by the sync v3 pipeline (stage 7). The rules are defined by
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

Only the contents of `.sync`, containing registries and vault-wide device
streams, are transferred between profiles. The `.noetec` and `pages` directories
are not copied. The steps call this a `.sync` exchange and specify its
direction.

The app has no UI for deleting pages: any file changes to test vaults
(deleting/restoring files and folders) are performed with an external file
manager or by restoring a vault copy.

Common case rules:

- Order matters: IDN-002 is the base cycle on which IDN-006…IDN-009 depend
  (user `Alice`).
- Invitation and join request payloads contain no private keys, but the README
  treats them as temporary secrets: do not publish them, and clear the clipboard
  after the run. Recovery seeds are sensitive data and must not be included in
  reports.
- Registries are stored in `.sync/users.json` and
  `.sync/devices/<userId>.json`; streams are stored in
  `.sync/streams/<userId>--<deviceId>/`. Local invitations and writer state are
  not transferred between devices. Private keys remain in OS secure storage.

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

**Preconditions:** Profile 1: a vault with an owner (ONB-001), its own vault
copy, and `.sync` exchange with Profile 2's copy available (according to the
README). Profile 2: the app is on the Welcome screen, with its own independent
copy of the same vault.

**Test data:** Participant name: `Alice`. Clipboard for transferring payloads
between profiles.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: Settings → `Users` → the `Add user` icon | The `Invite user` dialog opens with a `Name` field (hint `e.g. Alice`) |
| 2 | Enter `Alice` → `Invite user` | The `Invitation created` dialog opens with `Send this invitation to Alice. It alone does not grant access — you confirm their key before they can participate.` and a monospace payload |
| 3 | Click `Copy` in the dialog | An `Invitation copied to clipboard` SnackBar appears; the dialog remains open |
| 4 | `Close` | The dialog closes; an `Alice (invited)` row with `Awaiting join request` appears in `Users` |
| 5 | Profile 2: `Open Vault` → its own vault copy → Settings → `Join via invitation` | The `Join via invitation` dialog opens with `Invitation` (hint `Paste the invitation the owner sent you`) and `Your name` (hint `e.g. Alice`) fields |
| 6 | Paste the payload from step 3, enter the name `Alice` → `Join` | No error SnackBar appears; the `Join request` dialog opens with `Send this join request to the owner of the vault. They confirm it before Alice can participate.` and the join-request payload |
| 7 | `Copy` → `Join request copied to clipboard` SnackBar → `Close` | The join request is in the clipboard; on Profile 2's Settings, the `Your identity` section has disappeared; `Users` contains only `Owner` (`owner` badge) — Alice will appear here only after owner confirmation and a `.sync` exchange; `This device` shows `Default Device` with a `this device` badge |
| 8 | Profile 1: in the `Alice (invited)` row, click the `Confirm join request` icon | The `Confirm Alice` dialog opens with a `Join request` field (hint `Paste the participant's join request`) |
| 9 | Paste the join request from step 7 → `Confirm` | No error SnackBar appears; the `Alice (invited)` row disappears; user `Alice` appears in `Users` (without an `owner` badge); `Owner` retains the `owner` badge |
| 10 | Profile 2: `Pages` → `New Page` | A new `untitled` page appears in the `Pages` panel in rename mode (an inline field with the name selected); the editor does not open the page automatically |
| 11 | Confirm the name `untitled` (Enter or click outside the field), then click the page in `Pages` | Rename mode closes; the page opens in a new editor tab |
| 12 | Enter `alice-edit` on the page and save (Ctrl+S) | The text is entered; the tab has no unsaved indicator; Alice's record is written to Profile 2's `.sync` copy |
| 13 | Perform a `.sync` exchange: copy Profile 2's `.sync` directory to Profile 1's copy; on Profile 1, wait for ingestion to finish | Alice's new page appears in `Pages` in Profile 1's copy; after opening, it contains `alice-edit` — Alice's records are accepted |

**Pass criterion:** The complete §3.2 cycle finishes without errors: the
invitation is copied, join is performed, and confirmation publishes the
authorization; the `Alice (invited)` row is removed; before confirmation, the
participant's `Users` contains only `Owner`; after confirmation and a `.sync`
exchange, Alice is visible in `Users` in both copies; after confirmation, the
owner device accepts Alice's records.

**Cleanup:** Alice remains a participant for IDN-006…IDN-009. Do not delete the
created page (there is no deletion UI) — leave it or restore the copy's initial
state from a vault backup.

**On failure, save:** Both payloads (`<INVITE_ALICE>`, `<JOIN_ALICE>`) are
temporary secrets according to the README: attach them only when needed for a
defect and do not publish them; screenshots of the `Invitation created`, `Join
request`, and `Confirm Alice` dialogs and `Users` on both profiles after each
step; SnackBar texts.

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

**On failure, save:** The SnackBar; a `Users` screenshot after step 8; Bob's
invitation payload (a temporary secret according to the README — do not
publish).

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

**On failure, save:** The SnackBar from each step and a screenshot of the `Your
identity` section.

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

**Preconditions:** Profiles 1 and 2 with independent copies of one vault and
`.sync` exchange according to the README. Profile 1 (owner): an invitation for
`Dave` has been created (IDN-002 steps 1–4), and the `Dave (invited)` row is
visible. Profile 2: join has been performed according to IDN-002 steps 5–7, and
the original join request `JR` is saved in a file.

**Test data:** `JR` — Dave's valid join request (base64url JSON with fields
`v`, `vault`, `inv`, `sec`, `uid`, `key`, `name`, `sig`); `JR-sec` — a copy of
`JR`, decoded from base64url, with one letter changed inside the `sec` field
value and encoded back; `JR-name` — the same with one letter changed inside the
`name` value.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: `Confirm join request` for `Dave (invited)` → paste the INVITATION payload (not a join request) into the `Join request` field → `Confirm` | A `The join request is malformed.` SnackBar appears; `Dave` is not added; the `Dave (invited)` row remains |
| 2 | In the same dialog/row: paste `JR-sec` → `Confirm` | A `The join request does not match the invitation.` SnackBar appears; `Dave` is not added; the invitation remains pending |
| 3 | Paste `JR-name` → `Confirm` | A `The join request failed the key check.` SnackBar appears; `Dave` is not added; the invitation remains pending |
| 4 | Paste the original `JR` → `Confirm` | No error SnackBar appears; the `Dave (invited)` row disappears; `Dave` is added to `Users` |

**Pass criterion:** Each forgery produces its exact SnackBar without side
effects (the user is not added and the invitation is not consumed), after which
the original valid request is confirmed successfully.

**Cleanup:** `Dave` remains a participant or is revoked in IDN-008 (Alice is
the main revocation scenario; Dave can be revoked in the same way).

**On failure, save:** The SnackBar from each step; a `Users` screenshot; the
`JR` payload (a temporary secret according to the README — a public key and
signature; do not publish).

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

**Goal:** Verify device revocation (§3.6, §7): a tombstone in
`devices/<ownerId>.json`; revoking a device does NOT revoke the user or their
key (§7); previously accepted device history is preserved (§7.1); and new
records from the revoked device are not accepted by other devices.

**Preconditions:** The owner restored a second device through ONB-005: Profile
1 (`Default Device`), Profile 2 (`Second Laptop` — the name in the device
registry); `.sync` exchange has been performed, and `Devices` in each copy
shows both devices. Profile 2 has at least one previously transferred edit (for
example, the page from IDN-002 steps 10–13).

**Test data:** Text of a new edit on the revoked device: `post-revoke-edit`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: Settings → `Devices` → the `Revoke device` icon for `Second Laptop` | The `Revoke device` dialog opens with `Revoke "Second Laptop" (<deviceId>)? This device will lose access to the vault.` and `Cancel` and red `Revoke` buttons |
| 2 | `Cancel` | The dialog closes and the entry is unchanged |
| 3 | Again `Revoke device` → `Revoke` | The `Second Laptop` entry is marked with red `Revoked` text and its `Revoke device` icon disappears; `Default Device` remains active; no error SnackBar appears |
| 4 | Check `Users` and owner access | `Owner` with the `owner` badge is unchanged; `Show recovery seed` opens the `Recovery seed` dialog — the user key and seed remain usable (§7) |
| 5 | Profile 1: create an `owner-still-writes` edit and save | The edit saves normally; the vault remains fully functional for the owner (the record is created in Profile 1's `.sync` copy without rejection) |
| 6 | Perform a `.sync` exchange from Profile 1's copy to Profile 2's copy and wait for the registry to be applied | `Second Laptop` is marked `Revoked`; local data and identity are preserved |
| 7 | On Profile 2, enter `post-revoke-edit` and attempt to save | The revoked deviceId's new edit is not published as an accepted transaction; local unsaved data is not deleted; the authorization rejection is visible for recovery |
| 8 | Perform a `.sync` exchange from Profile 2's copy to Profile 1's copy and wait for processing | `post-revoke-edit` is not applied on Profile 1; new records from the revoked device are rejected and the source is not rewritten |
| 9 | Check previously accepted history | The previously synchronized `Second Laptop` edit remains in the pages — revocation does not delete accepted history |

**Pass criterion:** Revocation produces a visible tombstone; the owner, key,
and seed are unaffected; new transactions from the revoked deviceId are not
accepted; local data and previously accepted history are preserved.

**Cleanup:** The vault is disposable — delete the copies after the case
according to the README.

**On failure, save:** `Devices` screenshots from both profiles;
`.sync/devices/<ownerId>.json` (the entry's `removedAt` field); sync logs with
the rejection report; the page file on Profile 2 and Profile 1.

---

## IDN-008. Revoke user

**Suites:** B,C
**Priority:** P0

**Goal:** Verify user revocation (§3.6): a tombstone entry in `users.json`,
loss of access on all the user's devices, preservation of previously accepted
history, and continued vault operation for everyone else.

**Preconditions:** Profiles 1 and 2 with independent copies of one vault, Alice
confirmed (IDN-002), and Alice has an edit transferred through `.sync`. Profile
1 is the owner.

**Test data:** Text of Alice's edit after revocation: `alice-after-revoke`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: `Users` → the `Revoke user` icon in the `Alice` row | The `Revoke user` dialog opens with `Revoke Alice (<userId>)? Their devices will lose access to the vault.` and `Cancel` and red `Revoke` buttons |
| 2 | `Cancel` | The dialog closes and Alice's entry is unchanged |
| 3 | Again `Revoke user` → `Revoke` | Alice's row shows red `Revoked` text instead of the public key; her `Revoke user` icon disappears; `Owner` with the `owner` badge is unchanged |
| 4 | Attempt to revoke the owner: in the `Owner` row, click the `Revoke user` icon (it is also displayed for the owner), then click `Revoke` in the `Revoke user` dialog | A `The owner cannot be revoked.` SnackBar appears; the `Owner` entry is unchanged (`owner` badge and key intact) — the owner cannot be revoked |
| 5 | Profile 1: create an `owner-works` edit and save | The vault works for the owner |
| 6 | Perform a `.sync` exchange from Profile 1's copy to Profile 2's copy; on Profile 2, wait for ingestion to finish and open Settings | Alice's row is marked `Revoked`; Alice's previously transferred data remains (locally and in the pages) |
| 7 | On Profile 2, enter `alice-after-revoke` and attempt to save | The revoked user's new transaction is not accepted for publication; local unsaved data is preserved; the authorization rejection is available for recovery |
| 8 | Perform a `.sync` exchange from Profile 2's copy to Profile 1's copy and wait for processing | `alice-after-revoke` is not applied; records from the revoked user are rejected with the source and reason identified |
| 9 | Check Alice's history | Her previously accepted edits remain in the pages (§7.1) |

**Pass criterion:** The tombstone is visible on both devices after `.sync`
exchange; Alice's new records are rejected; history is preserved; the owner and
vault work; the owner cannot be revoked.

**Cleanup:** The state (Alice revoked) is needed for IDN-009 — keep the vault
until that case is complete.

**On failure, save:** `Users` screenshots from both profiles;
`.sync/users.json` (`removedAt` on Alice's entry); rejection-report logs.

---

## IDN-009. Restoring a revoked user is prohibited

**Suites:** C
**Priority:** P1

**Goal:** Verify fail-closed rejection when restoring a revoked user's identity
from their valid seed (§3.3 + §5: a tombstone entry is not authorization, even
if the public key matches).

**Preconditions:** Profile C (isolated, according to the README) with its own
independent copy of a vault in which Alice is revoked (IDN-008): the tombstone
was transferred to Profile C's copy through a `.sync` exchange from Profile 1's
copy. Alice's seed was recorded as `<SEED_ALICE_24>`: before revocation, on
Alice's profile: Settings → `Show recovery seed` → record the 24 words. The
copy's `users.json` contains Alice's tombstone entry.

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
