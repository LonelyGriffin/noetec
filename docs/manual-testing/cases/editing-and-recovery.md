# Recovery — Manual Test Cases

Editing, saving, tab/session restoration, dirty-tab recovery, clipboard and
selection behavior, and repeated in-process abrupt recreations are covered in
`integration/editor_interaction_test.dart`, `saved_restart_test.dart`, and
`unsaved_restart_test.dart`.

Only a real OS process termination remains manual. Integration restarts recreate
the app inside the test process; they do not kill `noetec.exe`.

See [../README.md](../README.md) for environment and safety rules. The relevant
behavior is defined by
[page editing and saving](https://github.com/LonelyGriffin/noetec-workspace/blob/main/openspec/specs/page-editing/spec.md)
and
[synchronization and recovery](https://github.com/LonelyGriffin/noetec-workspace/blob/main/openspec/specs/saved-synchronization/spec.md).

## REC-001. Real force kill and unsaved-branch recovery

**Suites:** A, B
**Priority:** P0

**Preconditions:** A disposable vault is open on Windows with its welcome page
and no recovery pending.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `crash recovery text` without Ctrl+S and wait until the unsaved branch is durable in local writer state | The text and dirty indicator are visible. Do not kill the process immediately after the last input |
| 2 | Use Task Manager → Details → `noetec.exe` → `End task` | The real OS process terminates without a normal close or save |
| 3 | Launch a fresh app process and open the vault from recent vaults | `crash recovery text` and the dirty indicator are restored from the unsaved branch before any Ctrl+S |
| 4 | Inspect a read-only copy of the device's `.sync` segment files | No saved transaction contains `crash recovery text`; no live page file exists |

**Pass criterion:** A real process kill does not lose the durable unsaved branch
and does not publish unsaved input as saved journal data. Post-recovery saving,
clean restart, and repeated recovery cycles are covered automatically and are
not repeated here.

**On failure:** Save editor/banner screenshots, the app log, and read-only
segment copies. Do not delete `.noetec/state.sqlite` on the failure copy.
