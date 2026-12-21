# Noetec Manual Testing

> **Status:** journal-only / sync v3 scenarios for the current implementation.
> The signed open journal in `.sync` is the sole source of saved data. Live
> `pages/*.noetec.json` projections and `PageV4Codec` are removed; pages are
> domain objects materialized from merge state, and catalog entries, sessions,
> rename, and references use stable page IDs rather than file paths.
>
> A completed local save follows
> `outbox + own head → blobs → journal → merge + index → complete`. `.noetec/state.sqlite`
> is irreplaceable writer state (including unsaved branches), whereas
> `.noetec/cache/` is a rebuildable derived index/cache.

## Automated coverage and verification status

Verified platform: **Windows desktop**. Current automated baseline reported for
this model:

- The unit/widget suite run by `flutter test`.
- Windows integration scenarios:
  - [editor_interaction_test.dart](../../integration_test/editor_interaction_test.dart) — dirty-tab indicator and tab close behavior;
  - [saved_restart_test.dart](../../integration_test/saved_restart_test.dart) — saved text and clean state survive app recreation; page identity and session survive rename and restart without live page files;
  - [unsaved_restart_test.dart](../../integration_test/unsaved_restart_test.dart) — unsaved branches survive graceful and abrupt app recreation, then save cleanly;
  - [user_device_management_test.dart](../../integration_test/user_device_management_test.dart) — owner bootstrap, device rename/show seed, and device revocation not revoking the owner;
  - [storage_recovery_test.dart](../../integration_test/storage_recovery_test.dart) — recovery after deleting `.noetec/cache/` and after losing `state.sqlite` via `Start a new device identity`, with journal pages preserved and no live `pages/` directory.

Integration restarts recreate the application inside the test harness (including
non-graceful teardown). They **do not terminate the real OS process** (`noetec.exe`).
A real OS force kill was checked manually and passed. The user explicitly accepted
milestone M2 based on automated tests. Cache deletion and lost writer-state
recovery are already covered automatically, so this catalog does not add new
mandatory manual cases for them.

The `Start a new device identity` button in the storage error banner is shown
**only** for confirmed writer-state loss (`WriterStateLostException`) and starts
a new device ID and stream from sequence 1; journal history remains intact.
Other initialization errors show selectable error text and `Copy error` only.

Import/export, user CLI, MCP, and checkpoints are **not implemented**. Server
sync, P2P transport, and live collaboration are deferred and not implemented.
Two-device synchronization cases below therefore use manual external exchange
of `.sync` (the file-sync / Dropbox model) and remain manual checks, not claims
of automated or already-executed two-profile runs. Android, macOS, and iOS are
architectural targets without build-confirmed support and are outside this
verified scope.

This catalog contains reproducible manual checks for the desktop UI, file
synchronization, and failure recovery. The suites are cumulative: **A ⊂ B ⊂ C**.
Detailed steps are in [cases/](cases/), suite composition is in
[suites.md](suites.md), and results are recorded using
[report-template.md](report-template.md). Suite IDs and sizes (9 / 27 / 29)
follow [suites.md](suites.md); this README and the case files describe the
current journal-only model.

## Suites

| Suite | Purpose | Case count | Environment |
|---|---|---:|---|
| **A — Smoke** | Critical user path | 9 | One profile, one vault; REC-001 performs a manual OS force kill |
| **B — Acceptance** | Onboarding, devices, editor, recovery, and two devices | 27 | Two independent profiles |
| **C — Full regression** | Additional revoke and repeated-failure checks | 29 | Two or three independent profiles; disposable copies for destructive cases |

The estimated duration depends on profile preparation and the number of
restarts. B and C can be run in parts, one case file at a time.

### Known current manual blockers

There is a known open blocker in the positive `Restore from recovery seed` path
([BACKLOG-001](../product/backlog/BACKLOG-001-restore-seed-owner-trust.md))
on a fresh second profile (`restoreFromSeed`): identity and device registration
proceed, but the flow does **not** establish a verified local owner trust
binding (`trusted_keys.json` / locally pinned owner key). As a result,
`users.json` verification, remote stream authorization, sync rounds, and page
materialization on that device after seed restore are **not verified** and must
not be asserted to work today. This needs a separate dedicated fix and
verification of owner trust binding. Per [sync security v3](../contracts/sync-security-v3.md)
§2 and §9 step 1, shared `.sync/users.json` must **never** automatically
establish or replace the trusted owner key — do **not** propose or use that as a
workaround. Also do not copy A's `trusted_keys.json` or `.noetec` onto B: that
bypasses the flow under test and transfers local trust/device state.

While this blocker is open, record results as follows (suite counts and IDs in
[suites.md](suites.md) stay unchanged):

| Scenario | How to record today |
|---|---|
| README §2.1 ("One user on two devices" via seed restore) | Blocked as a setup procedure. Do not use it to prepare two-writer profiles today. Use §2.2 (invited participant) when a second writer is needed and a different `userId` is acceptable. |
| `ONB-005` (B, C; P0) | Whole case row `Blocked` with reason `restoreFromSeed owner trust binding pending dedicated fix`. Steps are post-fix acceptance criteria only. |
| `ONB-008` (B, C) | Whole case row `Blocked` with the same reason: step 3 executes the positive ONB-005 restore. |
| `VLT-003` (B, C) | Whole case row `Blocked` with the same reason: its precondition requires completed ONB-005, and preconditions must not be arbitrarily changed. |
| `ONB-006` optional step 4 (inside B, C case) | Omit step 4 while the blocker is open and note `Optional step 4 omitted: restoreFromSeed trust binding pending dedicated fix` in the report's "Observations without a defect" section (do not add a second row for one case ID). Steps 1–3 are the runnable pass criterion today. |

Suite **A** (9 cases) contains no dependent case and can pass 9/9. Suites **B**
(27 case rows) and **C** (29 case rows) each contain the three expected
`Blocked` rows above; record them honestly as `Blocked` (never `Not applicable`
or `Passed`) and set the overall report status accordingly (`Blocked` when
nothing failed, never `Passed` while any row is `Blocked`).

Negative seed checks that reject **before** any identity or trust binding is
written are **not** blocked by this positive-restore gap, provided their stated
preconditions (such as `.sync/users.json` present) hold: `ONB-006` steps 1–3,
`ONB-007` (foreign seed), and `IDN-009` (revoked user seed; note `restoreFromSeed`
checks the tombstoned `users.json` record before establishing identity). Also
note that invitation join (`Join via invitation`, §2.2 / IDN-002) pins the owner
key from the signed invitation payload rather than from seed restore; its
owner-key pin is separate from this blocker.

## 1. Base environment

Run the primary checks on Windows desktop:

```bash
flutter run -d windows
```

The Release build `build/windows/x64/runner/Release/noetec.exe` can also be
used. Record the commit, launch method, OS, and run time in the report. Do not
run these checks on a working vault containing notes you need.

Prepare a separate root, such as `NoetecManualQA`, containing:

- `incoming/` — an empty parent folder for vaults to be created;
- `backups/` — whole-vault backups made before destructive cases on disposable data;
- `evidence/` — screenshots, logs, and read-only file copies for defects;
- `profiles/` — independent data for participants A and B.

The hidden `.noetec` and `.sync` directories must be visible in the file
manager. A text editor with read-only/diff support can be used on **copies** of
`.sync` files (`users.json`, `devices/*.json`, and segment `*.jsonl` files — one
JSON transaction per line plus a final seal line). Never edit or re-save live
`.sync` segment files: byte lengths and signatures will no longer match.
Opening SQLite or modifying its tables is not part of the standard steps.

### Safety rules

- Use only new test vaults and their copies.
- Before corrupting or deleting local files, close the app for that copy and
  copy the entire vault to `backups/`. Such a backup is for the same disposable
  test copy only — it is not a synchronization transport and must never be
  copied onto another device.
- Never try to cure lost writer state by restoring an old `state.sqlite` (or a
  whole old `.noetec` folder) from a backup over newer history: the old stream
  and sequence numbers must not be continued. Use the explicit in-app
  `Start a new device identity` recovery when the app offers it.
- Do not attach or paste recovery seeds, private keys, invitation payloads,
  join request payloads, clipboard dumps, or secure storage contents into a
  report, an issue tracker, or linked evidence. Local files such as
  `.noetec/invitations.json` also contain invitation secrets — never attach
  them. Invitations and join requests are temporary secrets used only for
  local clipboard transfer between A and B and deleted/cleared afterwards.
  Crop or redact screenshots so payload fields and seeds are not visible
  (this matches [report-template.md](report-template.md)).
- A file backup does not copy keys from OS secure storage. In another profile,
  identity is restored from a seed or established through an invitation.
- Do not copy `.noetec` between independent devices: `device.json` would give
  two devices the same `deviceId`, and `identity.json`, `trusted_keys.json`,
  `invitations.json`, `session.json`, and `state.sqlite` are local to one
  profile's device state. See §2 for preparing an independent copy.

## 2. Two or three independent profiles

"Devices A/B/C" means independent app contexts with independent local vault
state and separate OS secure storage. Separate physical machines or separate
Windows user sessions are preferred. Profile C is required only for IDN-009;
A and B are sufficient for all other cases.

**Two windows under the same OS user do not count as two independent devices.**
Two instances using the same vault folder are also not a supported
synchronization setup.

Target structure of one vault copy (no `pages/` folder):

```text
<vault>/
├── .noetec/                         # local state; never exchange between devices
│   ├── vault.json                   # local manifest; rootPath matches this copy's path
│   ├── device.json                  # local deviceId (created on open if absent)
│   ├── identity.json                # local public identity metadata, when onboarded
│   ├── trusted_keys.json            # locally pinned owner key, when established
│   ├── invitations.json             # local owner invitations, if any
│   ├── session.json                 # open_page_ids and active_page_id (stable IDs)
│   ├── state.sqlite                 # irreplaceable writer state + unsaved branches
│   └── cache/
│       └── index.sqlite             # rebuildable derived index and warm cache
└── .sync/                           # the only exchange area: signed open journal
    ├── users.json
    ├── devices/
    │   └── <userId>.json
    ├── streams/
    │   └── <userId>--<deviceId>/
    │       ├── <segmentId>.active.jsonl
    │       ├── <segmentId>.sealed.jsonl
    │       └── state.json           # mutable discovery hint, not proof of history
    └── blobs/
        └── sha256/
```

`.noetec/session.json` stores `open_page_ids` and `active_page_id` (stable page
IDs), so tab restoration does not depend on page titles or file names. Some
files above are created lazily (`identity.json`, `trusted_keys.json`,
`invitations.json`, `session.json`, or segment files after the first write).

### Preparing an independent copy of an existing vault for profile B

Opening a folder as a vault requires a valid `.noetec/vault.json`, and local
device/writer state from A must not be reused on B. With the app closed on both
copies:

1. Create an empty target folder for B.
2. Copy A's **`.sync` contents** into B's `.sync/`.
3. Copy **only** A's `.noetec/vault.json` into B's `.noetec/vault.json`. Do not
   copy `device.json`, `identity.json`, `trusted_keys.json`, `state.sqlite`,
   `cache/`, `session.json`, or `invitations.json`.
4. In B's `.noetec/vault.json` (an unsigned local manifest), update only
   `"rootPath"` to B's absolute vault folder path. Keep `"id"`, `"name"`, and
   `"createdAt"` unchanged — invitations and vault identity refer to that vault
   ID.
5. Open B with `Open Vault` in Profile 2. `ensureDevice` creates a fresh local
   `device.json` with a new `deviceId`; writer state is created for this new
   stream without reusing A's sequence numbers.

### 2.1. One user on two devices (Blocked pending dedicated fix)

**Current status: Blocked — known `restoreFromSeed` owner trust binding gap.**
Do not run this section as a working setup today and do not claim pages or sync
work on device B afterwards. Positive `restoreFromSeed` currently fails to
establish the locally pinned owner trust key binding, so `users.json` cannot be
verified under a trusted owner key on B and pages/sync after restore are not
verified. The dedicated owner trust binding fix and verification must land
first. Never work around this by trusting the owner key from shared
`.sync/users.json` (contract §2 explicitly forbids shared contents establishing
or replacing local trust, and §9 step 1 verifies `users.json` under the trusted
owner key) and never copy A's `trusted_keys.json` or `.noetec` onto B.

The steps below are the **post-fix procedure only** (after ONB-005 is unblocked):

1. On A, create a vault and save the recovery seed via `Settings → This device →
   Show recovery seed`. Never attach the seed to any report, screenshot, or
   issue.
2. Prepare B's independent folder as in §2 (`vault.json` manifest with B's
   `rootPath` plus A's `.sync` contents; no other `.noetec` files).
3. On B, open that folder with `Open Vault`, then open `Settings → Your identity`
   and choose `Restore from recovery seed`. Enter the seed, a new device name
   (`Second Laptop`), and confirm. The fixed flow must also establish a verified
   local owner trust binding.
4. Perform a two-way `.sync` exchange so that A receives B's device registration
   and B receives all current streams/registries.
5. Verify that A and B have different device IDs and different
   `.sync/streams/<userId>--<deviceId>/` directories, and that `users.json`
   verifies on B against its locally pinned owner key.
6. Wait for ingestion and merge/index updates to finish; only then verify that
   B's pages are materialized from the signed journal in the editor and catalog.

For manual cases that merely need **a second writer** on vault A today (for
example VLT-002), use §2.2 with a participant of a different `userId` instead of
§2.1. Cases that specifically require the **same user** on a second device
(ONB-005, VLT-003) stay `Blocked`.

### 2.2. Owner and invited user

Use the exact dialog, exchange, and clipboard steps in IDN-002 (including the
one-way **A → B** delivery of confirmed `users.json` before B saves its page);
the summary is:

1. On A, prepare a vault; prepare B's independent folder as in §2 (no local
   identity on B, current `.sync` from A containing `users.json`).
2. On A, select `Settings → Users → Add user` (`Invite user`), enter the
   participant's name, and copy the invitation payload.
3. Transfer the payload via local clipboard to B. On B, open the vault copy,
   then in `Settings → Your identity` select `Join via invitation`, paste the
   invitation, enter a name, and copy the resulting join request payload. The
   join pins the invited owner key locally and registers B's initial device ID
   before owner confirmation.
4. Transfer the join request via local clipboard back to A. On A, click
   `Confirm join request` on the pending row, paste the join request, and click
   `Confirm` to publish the signed authorization in A's `.sync/users.json`.
5. Perform a one-way `.sync` delivery **A → B** and verify that B's `Users`
   shows active `Alice` (the participant) before B writes any page.
6. On B, create and save a page edit; then perform a two-way `.sync` exchange
   between A and B and verify that B's page edit is materialized and accepted on
   A and registries converge on both sides.

Invitations and join requests are transferred through the clipboard as an
implementation-defined manual transport between A and B. They do not replace
owner confirmation and do not authorize participation by themselves. Never
paste them into a report, issue tracker, chat, or screenshot kept as evidence,
and clear the clipboard as soon as transfer/confirmation finishes.

## 3. `.sync` exchange

The test transport is copying **only the contents of `.sync`** between
independent profile folders prepared as in §2. Apps may remain open unless a
case requires otherwise; finish the current save and stop editing pages before
copying.

### One-way exchange A → B

Copy the contents of `<vault-A>/.sync/` into `<vault-B>/.sync/`, merging
directories and replacing same-named files only when the source version is not
older than the destination version. Do not delete destination files that are
absent from the source (a receiver's own stream or device registry may exist
only on the destination). Do not copy the `.sync` directory itself inside
`.sync`. Never copy `.noetec` as part of an exchange. Never overwrite a newer
local `users.json` or `devices/<userId>.json` registry with an older copy — in
particular, deliver A's confirmed `users.json` to B before B saves new content
(IDN-002 step 10).

On Windows, `robocopy` can be used without mirroring and with `/XO` so older
source files do not overwrite newer destination files:

```bat
robocopy "<vault-A>\.sync" "<vault-B>\.sync" /E /COPY:DAT /XO
```

`/XO` excludes source files older than destination files; keep it for registry
safety during these manual merges. `robocopy` exit codes 0–7 indicate success.
Do not add `/MIR`, `/MOVE`, or `/PURGE` (they would delete destination-only
streams/registries). These rules simulate delivery without intentional deletion
and do not test rollback.

### Two-way exchange

1. Perform A → B.
2. Perform B → A in the same way.
3. Wait for ingestion, merge, and index updates to finish; materialized pages in
   the editor and `Pages` panel should reflect the merged journal. Instead of
   waiting, you can close and reopen the vault if doing so does not change the
   case conditions.

"Offline" means that no `.sync` exchange is performed. Disabling the OS network
is unnecessary. Synchronizing the entire vault folder (including `.noetec`) with
an external program is unsupported.

## 4. Force kill and recovery

Unless a case states otherwise:

1. Make an edit and **do not press `Ctrl+S`**.
2. Wait for the unsaved branch to be persisted in local writer state
   (`.noetec/state.sqlite`). Do not terminate the process immediately after the
   last input.
3. On Windows, open Task Manager → `Details`, select `noetec.exe`, and terminate
   it with `End task`.
4. Launch the app and select the vault in recent vaults.
5. Observe that the restored unsaved branch has its dirty indicator and the
   unsaved text was not published to the `.sync` journal as saved data. Then
   press `Ctrl+S` (when the case expects a save) and verify that
   `outbox + own head → blobs → journal → merge + index → complete` finishes:
   the dirty indicator disappears and no recovery remains pending.

If a previous save stopped after publication, an interrupted-save banner such as
`Completing an interrupted save from the durable journal…` may appear while the
outbox/journal recovery resumes merge-state and index updates and clears local
recovery records. Let it finish and verify clean state after reopening; do not
delete `state.sqlite` or edit `.sync` files to force completion.

Distinguish three different surfaces:

- **Interrupted save / outbox recovery:** recovery resumes automatically from
  the durable outbox and journal; no new device identity is needed.
- **Cache loss (`.noetec/cache/`):** rebuildable from verified history with
  writer state retained; never requires a new device identity. Covered
  automatically by `storage_recovery_test.dart`.
- **Writer-state loss (`state.sqlite` missing/unusable after publication):**
  shows `Start a new device identity` and `Copy error`. Only this surface offers
  `Start a new device identity`.

Perform force kills only on test data. This real OS force kill is a manual check
(REC-001); the Windows integration tests do not kill `noetec.exe`.

## 5. Execution and results

1. Select a suite in [suites.md](suites.md) and run the cases in the specified
   order.
2. Check all preconditions. If they are absent, mark the case `Blocked` instead
   of arbitrarily changing the steps.
3. Copy [report-template.md](report-template.md) to
   `runs/YYYY-MM-DD-<suite>-<build>.md` and fill it in during the run.
4. Compare the expected result after every significant step. For sync, check
   materialized page content in the editor/catalog (reopening the vault cleanly
   when useful), convergence across copies, and that no recovery or sync error
   remains pending. Use read-only copies of `.sync` segments for optional
   journal-level inspection.
5. For `Failed`, record the actual result, the last successful step, and a link
   to the defect. Remove secrets (including invitation/join payloads and
   unredacted payload dialogs) from the report and attached evidence. For
   `Blocked` (including the documented known-blocker rows above), record the
   specific reason and required fix in the report's "Blocked / Not applicable"
   section.

Statuses:

- **Passed** — all steps and the final criterion were satisfied.
- **Failed** — observed behavior differed from the expected behavior.
- **Blocked** — the environment, a missing precondition, or a documented known
  current blocker ("Known current manual blockers") prevented the check.
- **Not run** — the case has not been run yet.
- **Not applicable** — the case does not apply to the explicitly stated
  platform/build; a reason is required. Do not use this instead of `Blocked` or
  `Failed`.

A run cannot be considered fully passed if any case in the selected suite is
`Failed`, `Blocked`, or `Not run`.

## 6. Scope limits

- Only the user scenarios in this catalog are covered. This catalog is not a
  substitute for the automated suite, and automated results are not represented
  here as real OS process kills.
- Key rotation, server/P2P transport, live collaboration, and non-Windows
  platforms (including Android, macOS, and iOS) are not covered by this suite.
- Import/export, CLI, MCP, and checkpoints are not implemented and have no
  manual test scenarios here.
- Internal SQLite tables and signature bytes are not inspected; the user-visible
  result and journal/catalog consistency matter more than internal tables.
- File corruption or deletion is performed only on disposable copies with the
  app closed for the affected copy.
