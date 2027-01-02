# Noetec Manual Testing

This catalog contains only residual checks not covered by automated tests.
Requirements and architecture live in the
[Noetec development repository](https://github.com/LonelyGriffin/noetec-dev); this
repository keeps the executable manual procedures.

## Automated boundary

Verified platform: **Windows desktop**. The automated baseline is:

- `flutter test` for unit and widget coverage;
- `integration/editor_interaction_test.dart` for editing, dirty tabs, rename,
  clipboard/selection, and block splitting;
- `integration/saved_restart_test.dart` for saved state, page/session identity,
  recent vaults, vault isolation, and pending-sync switching;
- `integration/unsaved_restart_test.dart` for unsaved branches, abrupt in-process
  recreation, repeated recovery, and duplicate prevention;
- `integration/user_device_management_test.dart` for vault creation, owner
  bootstrap, seed and device flows, invitations, permissions, and revocation;
- `integration/storage_recovery_test.dart` for cache loss and lost writer state.

The integration harness uses the real app UI and a real temporary filesystem,
but its environment is not identical to a manual run:

- app restarts recreate the app in the test process and never kill `noetec.exe`;
- independent profiles use separate harness state in one test process, not
  separate OS users or machines;
- the directory picker is stubbed;
- the OS clipboard is replaced by a platform-channel mock;
- `.sync` delivery copies real files but is orchestrated by the test harness.

The remaining cases cover only those environmental differences, currently
uncovered assertions, real file-level evidence, and blocked post-fix behavior.
Do not repeat ordinary functional steps whose expected result is already covered
automatically unless they are required to establish a residual check.

## Development-format changes

Before the first release candidate, internal formats change in place without
numeric component versions or development migration/fallback. Required JSON
markers are exactly `v: dev`; writer/index SQLite databases use fixed
`user_version = 0` plus complete structural validation. Use fresh disposable
vaults for changed contracts, and treat every older or foreign marker as invalid
or unsupported without a legacy classification.

A merge-semantic change must explicitly invalidate affected development caches,
exercise the automated index deletion/rebuild path, and verify equivalent cold
and warm results even when declarations and `v: dev` are unchanged. That marker
and identical declarations do not prove semantic compatibility between builds.
Record those automated results with the change; do not open or repair SQLite
state manually to manufacture a pass. Irreplaceable writer state, journal history,
and unsaved branches must remain untouched by cache invalidation.

## Suites

The suites are cumulative: **A ⊂ B**. Detailed steps are in [cases/](cases/),
composition is in [suites.md](suites.md), and results use
[report-template.md](report-template.md).

| Suite | Purpose | Cases | Environment |
|---|---|---:|---|
| **A — Smoke** | Native picker and real process kill | 2 | One profile; disposable vault |
| **B — Residual acceptance** | All remaining manual checks | 8 | One or two independent OS profiles |

## Known current blockers

Positive `Restore from recovery seed` currently restores identity and device
registration without establishing the verified local owner trust binding
([owner-trust recovery Issue](https://github.com/LonelyGriffin/noetec-dev/issues/2)).
Existing positive-restore unit tests do not cover that missing trust binding.

Until the dedicated fix lands:

- **ONB-005** is `Blocked` with reason `restoreFromSeed owner trust binding
  pending dedicated fix`;
- **VLT-003** is `Blocked` with the same reason because it requires ONB-005.

Suite A has no blocked dependency and can pass 2/2. Suite B cannot be `Passed`
while either blocked row remains. Never relabel these rows `Not applicable` or
claim post-restore pages and synchronization are verified today.

Do not work around the blocker by trusting the owner key from shared
`.sync/users.json` or copying `trusted_keys.json` or any other `.noetec` state to
the second profile. The sync security development contract §2 and §9 require registry verification
under an already trusted owner key.

## Base environment

Run on Windows desktop with `flutter run -d windows` or the Release
`build/windows/x64/runner/Release/noetec.exe`. Record the commit, launch method,
OS, and time in the report. Use only new disposable vaults.

Prepare a root such as `NoetecManualQA` containing:

- `incoming/` — parent directory for new vaults;
- `backups/` — same-profile backups before destructive operations;
- `evidence/` — redacted screenshots, logs, and read-only public file copies;
- `profiles/` — independent data for profiles A and B.

Make hidden `.noetec` and `.sync` directories visible. Inspect `.sync` files only
through read-only copies: changing live segment bytes invalidates lengths and
signatures. Opening or editing SQLite tables is not part of these procedures.

### Safety rules

- Back up a disposable vault before corrupting or deleting its files, with the
  app closed for that copy. A backup is not a synchronization transport.
- Never restore an old `state.sqlite` or `.noetec` over newer history to repair
  writer-state loss. Use the explicit in-app recovery flow when offered.
- Never attach recovery seeds, private keys, invitation or join payloads,
  clipboard dumps, secure-storage contents, `.noetec/invitations.json`, or
  `state.sqlite` to reports or issues.
- Crop or redact screenshots so seed and payload fields are not visible. Clear
  the clipboard after transferring an invitation or join request.
- Do not copy `.noetec` between independent profiles. Device, identity, trust,
  invitation, session, cache, and writer state are local to one profile.
- Private keys belong in OS secure storage, not in vault documents or evidence.

## Independent profiles

Profile A and Profile B must have independent local state and OS secure storage.
Separate physical machines or Windows user sessions are preferred. Two windows
under one OS user do not count as independent devices, and two app instances
must not share one live vault folder.

To prepare an independent copy of an existing vault with both apps closed:

1. Create an empty target folder for B.
2. Copy A's **`.sync` contents** into B's `.sync/`.
3. Copy only A's `.noetec/vault.json` into B's `.noetec/vault.json`.
4. In B's unsigned local `vault.json`, update only `rootPath` to B's absolute
   vault path. Keep `id`, `name`, and `createdAt` unchanged.
5. Do not copy `device.json`, `identity.json`, `trusted_keys.json`,
   `invitations.json`, `session.json`, `state.sqlite`, or `cache/`.
6. Open B through `Open Vault`; the app creates a fresh local device and writer
   state without continuing A's stream.

For the real invitation-based owner/participant setup, use IDN-002. Its confirmed
registry must reach B through one-way A → B delivery before B saves content.
For same-owner seed restore, use ONB-005 only after its blocked precondition is
fixed.

A vault contains local `.noetec` state and the shared `.sync` journal. Pages are
materialized from verified history; no live `pages/` files are maintained.

## `.sync` exchange

Copy only the **contents** of `.sync` between independently prepared profiles.
Finish current saves and stop editing before copying. Never include `.noetec`.

For one-way A → B delivery, merge directories without deleting B-only streams or
registries. Do not overwrite a newer destination registry with an older source.
On Windows, `robocopy` can be used without mirroring:

```bat
robocopy "<vault-A>\.sync" "<vault-B>\.sync" /E /COPY:DAT /XO
```

`/XO` prevents older source files from overwriting newer destination files;
exit codes 0–7 indicate success. Do not use `/MIR`, `/MOVE`, or `/PURGE`.

For two-way exchange, perform A → B and then B → A. Wait for ingestion, merge,
and index updates to finish; cleanly reopen the vault if the watcher has not
applied delivered records. This transport tests ordinary delivery without
intentional deletion or rollback.

## Real force kill

REC-001 is the only real OS process-termination case. Wait for the unsaved branch
to become durable, terminate `noetec.exe` through Task Manager, and launch a
fresh process. Integration tests' abrupt recreations are not a substitute.

## Execution and results

1. Select suite A or B in [suites.md](suites.md) and follow its order.
2. Check all preconditions. If one is absent, record `Blocked` rather than
   changing the scenario arbitrarily.
3. Copy [report-template.md](report-template.md) to
   `runs/YYYY-MM-DD-<suite>-<build>.md` and fill it in during the run.
4. Record only residual expected results; automated assertions do not need a
   second manual row.
5. For failures, record the actual result, last successful step, defect link, and
   redacted evidence without secrets.

Statuses:

- **Passed** — every residual step and the final criterion succeeded.
- **Failed** — observed behavior differed from the expected behavior.
- **Blocked** — an environment, precondition, or documented product gap prevented
  execution.
- **Not run** — the case has not been run.
- **Not applicable** — the case does not apply to the stated platform/build, with
  a reason; never use it to hide `Blocked` or `Failed`.

A suite is not fully passed if any selected case is `Failed`, `Blocked`, or
`Not run`.

## Scope limits

- Only Windows desktop is verified.
- Key rotation, server/P2P transport, live collaboration, and non-Windows
  platforms are outside this catalog.
- Internal SQLite tables and signature bytes are not inspected manually.
- Automated cache-loss, writer-state-loss, and repeated abrupt-restart scenarios
  have no duplicate manual cases here.
