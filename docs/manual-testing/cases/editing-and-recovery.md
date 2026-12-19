# Manual Cases: Editing and Recovery

> Target JSON page v4 and sync v3 scenarios. Behavior is defined by
> [page editing and saving](../../specs/02-page-editing-and-saving.spec) and
> [synchronization and recovery](../../specs/03-synchronization-and-recovery.spec).
> Since stage 7, these scenarios have been implemented by the production sync v3
> pipeline for new vaults; the cases describe actual behavior (see the status in
> [README](../README.md)).

The environment and rules for working with test copies are described in
[`../README.md`](../README.md). In all cases:

- a page is stored as `pages/<safeTitle>.<fullPageId>.noetec.json`;
- `.noetec/state.sqlite` contains irreplaceable writer state and unsaved
  branches, while `.noetec/cache/index.sqlite` can be rebuilt;
- an unsaved edit remains bound to the version from which editing started;
- a fully completed save means a durable journal, an updated JSON projection,
  and cleared recovery information;
- there is no need to open SQLite or inspect internal tables when the result
  can be observed through the editor and JSON file.

All step labels are in English to match the UI.

---

## EDT-001. New Page and duplicate page titles

**Suites:** A, B, C
**Priority:** P1

**Goal:** Verify that multiple pages can have the same display title but receive
different identifiers and different files.

**Preconditions:** A new vault is open with its welcome page.

| Step | Action | Expected result |
|---|---|---|
| 1 | `Pages` → `New Page`, confirm the title `untitled` | The page is created and opened; the file matches `pages/untitled.<fullPageId>.noetec.json` |
| 2 | Create another page titled `untitled` twice more | The panel contains three pages with the same display title; these are three independent pages |
| 3 | Compare the page files and identifiers | Three different files exist; each contains a complete unique `pageId`; no file has been overwritten |
| 4 | Enter different text on each page and save | The text is saved to each page's correct JSON file |

**Pass criterion:** Duplicate titles do not cause file conflicts or change page
identity. Uniqueness is provided by identifiers, not sequence numbers.

**Cleanup:** Delete the test vault according to the general rules.

**On failure, save:** A panel screenshot, the file list, and their `pageId`
values without secret data.

---

## EDT-002. Editing, dirty dot, Ctrl+S, restart

**Suites:** A, B, C
**Priority:** P0

**Goal:** Verify the complete cycle of input, a completed save, and reopening a
JSON page.

**Preconditions:** The welcome page is open with no unsaved changes.

**Test data:** `hello manual`.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `hello manual` without pressing Ctrl+S | The text is visible; the unsaved indicator appears; the JSON page still contains the previous saved state |
| 2 | Press `Ctrl+S` | The indicator disappears after the save fully completes |
| 3 | Open the welcome page's JSON file | The file uses format v4 and contains `hello manual` in the original block with the same ID |
| 4 | Restart the app and open the vault | The text and block identifier are restored; there is no false unsaved indicator |
| 5 | Verify that no recovery is pending | The save is complete and no further recovery is required |

**Pass criterion:** The dirty indicator reflects the unsaved branch and
disappears only after the journal, JSON projection, and recovery-information
cleanup are complete.

**On failure, save:** The JSON file, a tab screenshot, and the app log without
secrets.

---

## EDT-003. Rename: Enter, Escape, sanitization, and duplicate title

**Suites:** A, B, C
**Priority:** P1

**Goal:** Verify changing the display title and file projection without changing
page identity.

**Preconditions:** A vault is open with its welcome page.

| Step | Action | Expected result |
|---|---|---|
| 1 | Create a page, enter `entered` in the rename field, and press Enter | The file `entered.<fullPageId>.noetec.json` is created; no errors occur |
| 2 | Start creating a page titled `canceled` and press Escape | No new page is created; existing files are unchanged |
| 3 | Create a page titled `a/b` | The display title is preserved; `safeTitle` contains no path separators; no nested `pages/a/` directory is created |
| 4 | Create a page titled `a\b:c*` | Characters that are invalid for the filesystem are replaced with a deterministic safe representation; the full pageId is present in the name |
| 5 | Create a second page titled `welcome` | Both `welcome` pages exist with different pageIds and different files; the original page is unchanged |
| 6 | Rename the first page and check its ID and links | The display name and filename change; the pageId and links to the page are preserved |

**Pass criterion:** Enter and Escape work as confirm and cancel; the path is
safe; a duplicate title is not an error; rename does not change the ID or break
links.

**On failure, save:** The file list after each step and a panel screenshot.

---

## EDT-004. Tabs and session restoration

**Suites:** B, C
**Priority:** P1

**Goal:** Verify independent restoration of tabs and the active page.

| Step | Action | Expected result |
|---|---|---|
| 1 | Create an `extra` page and open it together with welcome | Two tabs are open, with `extra` active |
| 2 | Switch to welcome, then close the app | The session is saved locally |
| 3 | Launch the app and open the vault | Both tabs are restored, with welcome active |
| 4 | Rename `extra`, close the vault, and open it again | The tab is bound to the same pageId; the session does not depend on the old filename |

**Pass criterion:** Tabs and the active page are restored by identifiers rather
than by a stale path.

**On failure, save:** Tab screenshots and `.noetec/session.json`, if used by the
implementation.

---

## EDT-005. Closing a dirty tab and restoring the unsaved branch

**Suites:** B, C
**Priority:** P0

**Goal:** Verify that closing a tab neither turns unsaved input into saved state
nor loses it.

| Step | Action | Expected result |
|---|---|---|
| 1 | On welcome, type `unsaved tab` without pressing Ctrl+S | The unsaved indicator appears; the JSON remains unchanged |
| 2 | Close the tab, then open the page again | The unsaved branch is restored from the original version; the dirty indicator is present |
| 3 | Check the JSON file | The text `unsaved tab` has not yet been written as saved state |
| 4 | Press `Ctrl+S` | The journal and JSON are updated; recovery information is cleared; the dirty indicator disappears |

**Pass criterion:** The unsaved branch survives closing the tab without being
automatically saved and without losing the original editing base.

**On failure, save:** The JSON file, a tab screenshot, and the recovery log.

---

## EDT-008. Clipboard, Enter, and selection

**Suites:** B, C
**Priority:** P2

**Goal:** Verify basic editing operations while preserving block identity.

**Test data:** `hello world`, `line one`, `line two`.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `hello world` | The text is visible |
| 2 | Select `world`, press Ctrl+C, then Ctrl+X | The word is copied and deleted; `hello ` remains |
| 3 | Press Ctrl+V | `hello world` is restored |
| 4 | Ctrl+A, Delete | The block contents are cleared and the block ID is preserved |
| 5 | Enter `line one`, press Enter, and enter `line two` | Two blocks are created; the first retains the original ID, the second receives a new ID, and the cursor is in the second block |
| 6 | Press Ctrl+S and open the JSON file | Both blocks and their different IDs are recorded; the unsaved state is cleared |

**Pass criterion:** Clipboard, selection, and split work without text loss and
with predictable identifiers. This case does not replace the separate automated
check for recovery after a split.

**On failure, save:** The JSON file and an editor screenshot after each step.

---

## REC-001. Force kill and unsaved branch recovery

**Suites:** A, B, C
**Priority:** P0

**Goal:** Verify that a crash does not lose unsaved input or prematurely write
it to JSON.

**Preconditions:** The welcome page is open with no recovery pending.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `crash recovery text` without pressing Ctrl+S; wait for the unsaved branch to be saved to local state | The text and unsaved indicator are visible in the editor |
| 2 | Terminate the process through Task Manager → Details → End task | The process terminates without a normal save |
| 3 | Launch the app and open the vault | The unsaved branch is restored from the original version; the text and dirty indicator are present |
| 4 | Check the JSON file | The text is not yet marked as saved; the previous durable state is preserved |
| 5 | Press `Ctrl+S` | The journal and JSON are updated and recovery information is cleared |
| 6 | Restart the app | The text opens from saved state without repeated application or duplicates |

**Pass criterion:** The unsaved branch is restored deterministically; JSON does
not get ahead of the journal; repeated recovery is idempotent.

**On failure, save:** The JSON file before and after recovery and the app log.

---

## REC-006. Repeated crash and save cycles

**Suites:** C
**Priority:** P1

**Goal:** Verify repeatable recovery and the absence of duplicates after several
crash cycles.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `cycle 1`, force kill without Ctrl+S, then open the vault | The edit is restored as an unsaved branch |
| 2 | Press Ctrl+S | The journal and JSON contain the complete result; recovery is complete |
| 3 | Repeat the cycle with `cycle 2` and `cycle 3` | Each edit is applied exactly once; previously saved blocks do not change IDs |
| 4 | Restart the app after the last save | There is no recovery pending, no duplicates, and no repeated application of old actions |
| 5 | Check the JSON file | `cycle 1`, `cycle 2`, and `cycle 3` each appear once; the document is structurally valid |

**Pass criterion:** After each failure, recovery yields either the previous
state or the complete saved state plus the restored unsaved branch; there are
no partial transactions or duplicates.

**On failure, save:** The JSON file after each cycle and the recovery logs.
