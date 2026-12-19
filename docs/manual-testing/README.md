# Noetec Manual Testing

> **Status:** target JSON page v4 / sync v3 scenarios. Since stage 7
> (STORAGE_REDESIGN_PLAN.md), the production pipeline for new vaults has used
> this model: editing → durable unsaved branch → journal → JSON projections →
> strictly completed save. The legacy Markdown/OpLog paths have been removed,
> with no migration. The single-device cases (EDT-*, REC-001/006) describe
> behavior that already works. Two-device synchronization cases require external
> file synchronization of the shared `.sync` folder (the Dropbox model) and,
> until platform measurements (stage 8), are performed as manual checks; the
> "new device" recovery screen (loss of `.noetec/state.sqlite`) is implemented
> as an explicit action in the error banner.

This catalog contains reproducible manual checks for the desktop UI, file
synchronization, and failure recovery. The suites are cumulative: **A ⊂ B ⊂ C**.
Detailed steps are in [cases/](cases/), suite composition is in
[suites.md](suites.md), and results are recorded using
[report-template.md](report-template.md).

## Suites

| Suite | Purpose | Case count | Environment |
|---|---|---:|---|
| **A — Smoke** | Critical user path | 9 | One profile, one vault; REC-001 requires a force kill |
| **B — Acceptance** | Onboarding, devices, editor, recovery, and two devices | 27 | Two independent profiles |
| **C — Full regression** | Additional revoke and repeated-failure checks | 29 | Two or three independent profiles; disposable copies for destructive cases |

The estimated duration depends on profile preparation and the number of
restarts. B and C can be run in parts, one case file at a time.

## 1. Base environment

The primary verified configuration is Windows desktop:

```bash
flutter run -d windows
```

The Release build `build/windows/x64/runner/Release/noetec.exe` can also be
used. Record the commit, launch method, OS, and run time in the report. Do not
run these checks on a working vault containing notes you need.

Prepare a separate root, such as `NoetecManualQA`, containing:

- `incoming/` — an empty parent folder for vaults to be created;
- `backups/` — backups made before destructive cases;
- `evidence/` — screenshots, logs, and file copies for defects;
- `profiles/` — independent data for participants A and B.

The hidden `.noetec` and `.sync` directories must be visible in the file
manager. An editor with diff support can be used to inspect JSON files. Opening
SQLite or modifying its tables is not part of the standard steps.

### Safety rules

- Use only new test vaults and their copies.
- Before corrupting a file, close the app for that copy and copy the entire
  vault to `backups/`. Such a backup is not a synchronization transport and can
  only be restored in the same profile.
- Do not attach recovery seeds, private keys, or secure storage contents to a
  report or defect. Treat invitations and join requests as temporary secrets.
- A file backup does not copy keys from the OS. In another profile, identity is
  restored from a seed or an invitation.
- Do not copy `.noetec` between independent devices: this can create two
  writing devices with the same identity and identical transaction numbers.

## 2. Two or three independent profiles

"Devices A/B/C" means independent app contexts with different secure storage.
Separate physical machines are preferred. On a single Windows computer, use
different Windows user sessions or another verified method of isolating secure
storage. Profile C is required only for IDN-009; A and B are sufficient for all
other cases.

**Two windows under the same OS user do not count as two independent devices.**
Two instances using the same vault folder are also not a supported
synchronization setup.

Target structure:

```text
<vault>/
├── pages/                      # local JSON projections, not transport
│   └── welcome.<pageId>.noetec.json
├── .noetec/
│   ├── state.sqlite            # irreplaceable device state; do not transfer
│   └── cache/index.sqlite      # disposable derived index
└── .sync/                      # the only exchange area
    ├── users.json
    ├── devices/
    ├── streams/
    └── blobs/
```

### 2.1. One user on two devices

1. On A, create a vault and save the recovery seed via `Settings → This device →
   Show recovery seed`. Do not attach the seed to the report.
2. Copy **only the contents of `.sync`** to B. Do not copy `.noetec` or `pages`.
3. On B, open the vault and select `Settings → Your identity → Restore from
   recovery seed`. Enter the seed and a new device name.
4. Perform a two-way `.sync` exchange so that A receives B's registration.
5. Verify that A and B have different device IDs and different
   `.sync/streams/<userId>--<deviceId>/` directories.
6. Wait for B's pages to be rebuilt from the signed history.

### 2.2. Owner and invited user

1. On A, create a vault; transfer only `.sync` to B.
2. On A, select `Settings → Users → Add user` and create an individual
   invitation.
3. On B, select `Settings → Your identity → Join via invitation`, present the
   vault-specific public key, and prove possession of the corresponding private
   key.
4. On A, confirm the participant and publish the signed authorization.
5. Register B's initial device and perform a two-way `.sync` exchange.
6. Verify the user and device in the registries on both sides.

Invitations and join requests can be transferred through the clipboard as an
implementation-defined manual transport. They do not replace owner confirmation
and do not authorize participation by themselves.

## 3. `.sync` exchange

The test transport is copying **only the contents of `.sync`** between copies.
Apps may remain open unless a case requires otherwise; finish the current save
and stop editing pages before copying.

### One-way exchange A → B

Copy the contents of `<vault-A>/.sync/` into `<vault-B>/.sync/`, merging
directories and replacing same-named files with newer versions. Do not delete
destination files that are absent from the source. Do not copy the `.sync`
directory itself inside `.sync`.

On Windows, `robocopy` can be used without mirroring:

```bat
robocopy "<vault-A>\.sync" "<vault-B>\.sync" /E /COPY:DAT
```

`robocopy` exit codes 0–7 indicate success. Do not add `/MIR` or `/MOVE`. These
rules simulate delivery without intentional deletion and do not test rollback.

### Two-way exchange

1. Perform A → B.
2. Perform B → A in the same way.
3. Wait for ingestion to finish and JSON projections to update. Instead of
   waiting, you can close and reopen the vault if doing so does not change the
   case conditions.

"Offline" means that no `.sync` exchange is performed. Disabling the OS network
is unnecessary. Synchronizing the entire vault folder with an external program
is unsupported.

## 4. Force kill and recovery

Unless a case states otherwise:

1. Make an edit and **do not press `Ctrl+S`**.
2. Wait for the unsaved branch to be committed to local state. Do not terminate
   the process immediately after the last input.
3. On Windows, open Task Manager → `Details`, select `noetec.exe`, and terminate
   it with `End task`.
4. Launch the app and select the vault in recent vaults.
5. Distinguish the restored unsaved branch from the saved JSON projection.
   Verify full success only after the journal, JSON, and recovery-data cleanup
   have completed.

Perform force kills only on test data.

## 5. Execution and results

1. Select a suite in [suites.md](suites.md) and run the cases in the specified
   order.
2. Check all preconditions. If they are absent, mark the case `Blocked` instead
   of arbitrarily changing the steps.
3. Copy [report-template.md](report-template.md) to
   `runs/YYYY-MM-DD-<suite>-<build>.md` and fill it in during the run.
4. Compare the expected result after every significant step. For sync, check
   not only the JSON but also that no recovery remains pending.
5. For `Failed`, record the actual result, the last successful step, and a link
   to the defect. Remove secrets from the evidence.

Statuses:

- **Passed** — all steps and the final criterion were satisfied.
- **Failed** — observed behavior differed from the expected behavior.
- **Blocked** — the environment or a precondition prevented the check.
- **Not run** — the case has not been run yet.
- **Not applicable** — the case does not apply to the explicitly stated
  platform/build; a reason is required. Do not use this instead of `Blocked` or
  `Failed`.

A run cannot be considered fully passed if any case in the selected suite is
`Failed`, `Blocked`, or `Not run`.

## 6. Scope limits

- Only the remaining user scenarios in this catalog are covered.
- Key rotation, server/P2P transport, POSIX, and mobile platforms are not
  covered by this suite.
- Internal SQLite tables and signature bytes are not inspected unless necessary;
  the user-visible result matters more than the specific storage implementation.
- File corruption is performed only on disposable copies.
