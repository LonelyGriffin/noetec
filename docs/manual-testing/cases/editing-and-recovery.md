# Manual Cases: Editing and Recovery

> Journal-only / sync v3 scenarios for the current implementation. Behavior is
> defined by [page editing and saving](../../specs/02-page-editing-and-saving.spec)
> and [synchronization and recovery](../../specs/03-synchronization-and-recovery.spec).
> See the [README](../README.md) for current status, automated coverage, and
> profile preparation rules.

The environment and rules for working with test copies are described in the
[README](../README.md). In all cases:

- a page is a domain object materialized from merge state and identified by a
  stable `pageId`; the catalog comes from current writer state or the derived
  index, and no `pages/` directory or `*.noetec.json` page files are written;
- `.noetec/state.sqlite` contains irreplaceable writer state and unsaved
  branches, while `.noetec/cache/` (including `index.sqlite`) is a rebuildable
  derived index/cache;
- `.noetec/session.json` stores `open_page_ids` and `active_page_id` (stable page
  IDs), not page file paths;
- an unsaved edit remains bound to the version from which editing started and
  is not published to the `.sync` journal as saved data before `Ctrl+S`;
- a fully completed save follows
  `outbox + own head → blobs → journal → merge + index → complete`: the journal
  is durable, merge state and the derived index are updated, outbox/recovery
  records are cleared, and pages materialize from merge state;
- verify results through the editor, tabs, `Pages` panel, clean reopen/restart,
  and banners. When a journal-level check is helpful, copy relevant `.sync`
  segment `*.jsonl` files from your own device stream to `evidence/` and inspect
  the copies (each transaction is one JSON line; block IDs appear as `"block"`
  values inside `"changes"`). Never edit or re-save live `.sync` files, and do
  not open SQLite tables.

All step labels are in English to match the UI.

---

## EDT-001. New Page and duplicate page titles

**Suites:** A, B, C
**Priority:** P1

**Goal:** Verify that multiple pages can have the same display title but receive
different identifiers and remain independent pages in state and the catalog.

**Preconditions:** A new vault is open with its welcome page.

| Step | Action | Expected result |
|---|---|---|
| 1 | `Pages` → `New Page`, confirm the inline title `untitled` (Enter or click outside the field) | A page with display title `untitled` is in `Pages` and open in a tab; no `pages/` directory or page JSON file is created |
| 2 | Create two more pages titled `untitled` the same way and open all three `untitled` pages in tabs | The panel contains three independent `untitled` rows; opening each row shows its own tab/page |
| 3 | Compare the page identities (inspect `open_page_ids` in `.noetec/session.json` with all three open, or read-only copies of `.sync` segments) | The three pages have three distinct `pageId` values (four distinct IDs including `welcome` when welcome is also open); no page overwrote another |
| 4 | Enter different text on each page, save each with Ctrl+S, then close and reopen the vault | Each page keeps its own text after reopening from journal state; still no `pages/` directory or `*.noetec.json` files exist |

**Pass criterion:** Duplicate titles do not cause conflicts or change page
identity. Uniqueness is provided by stable page IDs, not filenames or sequence
numbers.

**Cleanup:** Delete the test vault according to the general rules.

**On failure, save:** A panel and tabs screenshot, `open_page_ids` from
`.noetec/session.json` (no secret data), and file lists of `.sync/streams/`.

---

## EDT-002. Editing, dirty dot, Ctrl+S, restart

**Suites:** A, B, C
**Priority:** P0

**Goal:** Verify the complete cycle of input, a completed save, and reopening a
page from journal-backed state.

**Preconditions:** The welcome page is open with no unsaved changes.

**Test data:** `hello manual`.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `hello manual` without pressing Ctrl+S | The text is visible and the unsaved indicator appears; no saved transaction containing `hello manual` has been published to the `.sync` journal |
| 2 | Press `Ctrl+S` | The unsaved indicator disappears only after the save chain (`outbox + own head → blobs → journal → merge + index → complete`) finishes, with no recovery banner left pending |
| 3 | Optionally copy your own `.sync/streams/<userId>--<deviceId>/` segment files to `evidence/` and search the copies for `hello manual` | A saved transaction line in the journal contains `hello manual`; no `pages/` page file is produced |
| 4 | Restart the app completely and open the vault from recent vaults | The text is restored from journal-backed state with the original block content; there is no false unsaved indicator |
| 5 | Verify that no recovery is pending | Neither `Completing an interrupted save…` nor a storage recovery error banner is shown; no further action is required |

**Pass criterion:** The dirty indicator reflects the unsaved branch and
disappears only after durable journal publication, merge-state and derived-index
updates, and outbox/recovery cleanup are complete.

**On failure, save:** Tab/editor screenshots, the app log without secrets, and
read-only copies of the own stream's `.sync` segment files.

---

## EDT-003. Rename: Enter, Escape, special characters, and duplicate title

**Suites:** A, B, C
**Priority:** P1

**Goal:** Verify changing the display title while preserving stable page
identity, tabs, and links, without any file rename or page path.

**Preconditions:** A vault is open with its welcome page. Note that `New Page`
immediately creates and opens an `untitled` page in journal state and starts its
inline rename; Escape cancels the inline rename rather than deleting a page.

| Step | Action | Expected result |
|---|---|---|
| 1 | Click `New Page`, enter `entered` in the inline rename field, and press Enter | The page title becomes `entered` in `Pages` and its tab; the rename is published to journal state without errors; no `entered.*` file or `pages/` directory appears |
| 2 | Select `entered` in `Pages`, click it again to start rename, type `canceled`, and press Escape | The rename field closes and the title stays `entered` (Escape cancels the rename); no page file is created |
| 3 | Start rename on `entered` and commit the title `a/b` | The display title in `Pages` and tab is literally `a/b`; the title is stored as data, and no nested folder or page file is created |
| 4 | Rename that page to `a\b:c*` (commit with Enter or focus loss) | The display title is literally `a\b:c*` (type backslash with the keyboard); the title is ordinary string data rather than a sanitized file name, and no file is created |
| 5 | Create another page and set its title to `welcome` | Two `welcome` pages exist in the catalog as independent pages with different pageIds; opening each shows the expected separate page content |
| 6 | Rename the first page to `renamed` and check its open tab and `open_page_ids` in `.noetec/session.json` | The display title updates to `renamed`, while the pageId and its entry in `open_page_ids` remain unchanged; references to the page by ID are preserved |

**Pass criterion:** Enter confirms and Escape cancels an inline rename; special
characters are ordinary title characters rather than file paths; a duplicate
title is not an error; rename changes only the title in journal/merge state and
does not change the page ID, break open tabs, or create page files.

**On failure, save:** Panel and tab screenshots after each step, error SnackBars,
and `.noetec/session.json` (`open_page_ids`).

---

## EDT-004. Tabs and session restoration

**Suites:** B, C
**Priority:** P1

**Goal:** Verify independent restoration of tabs and the active page by stable
page ID.

| Step | Action | Expected result |
|---|---|---|
| 1 | Create an `extra` page (rename the new page to `extra`) and open welcome alongside it, then make `extra` active | Both tabs are open, with `extra` active |
| 2 | Switch to welcome so welcome is active, then close the app normally | The session is saved locally in `.noetec/session.json` as page IDs |
| 3 | Launch the app and open the vault | Both tabs are restored by page ID, with welcome active |
| 4 | Rename `extra` (click its panel row to select, then click again and enter `extra-renamed`), close the vault, and open it again | The tab shows `extra-renamed` and is bound to the same pageId; the session does not depend on a page title or file path |

**Pass criterion:** Tabs and the active page are restored by stable page IDs
(`open_page_ids` and `active_page_id`), never by stale paths or titles.

**On failure, save:** Tab screenshots and `.noetec/session.json` (page IDs only,
no secret data).

---

## EDT-005. Closing a dirty tab and restoring the unsaved branch

**Suites:** B, C
**Priority:** P0

**Goal:** Verify that closing a tab neither turns unsaved input into saved state
nor loses it.

| Step | Action | Expected result |
|---|---|---|
| 1 | On welcome, type `unsaved tab` without pressing Ctrl+S | The unsaved indicator appears; `unsaved tab` is not published as a saved journal transaction |
| 2 | Close the tab, then open the welcome page again from `Pages` | The unsaved branch is restored from the original version; the text and dirty indicator are present |
| 3 | Optionally inspect read-only copies of your own `.sync` segment files | No saved transaction containing `unsaved tab` has been written to the journal yet |
| 4 | Press `Ctrl+S` | The journal, merge state, and index are updated; outbox/recovery information is cleared; the dirty indicator disappears |

**Pass criterion:** The unsaved branch survives closing the tab without being
automatically saved and without losing the original editing base.

**On failure, save:** Tab/editor screenshots, recovery banner or log texts, and
read-only copies of relevant `.sync` segments.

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
| 5 | Enter `line one`, press Enter, and enter `line two` | Two blocks are created; in journal terms the first retains the original block ID and the second receives a new block ID, with the cursor in the second block |
| 6 | Press Ctrl+S, optionally inspect a read-only copy of the saved segment line, then close and reopen the vault | Both blocks and their text are saved in journal-backed state (distinct block IDs in the transaction `changes`), and the unsaved indicator and recovery state are cleared |

**Pass criterion:** Clipboard, selection, and split work without text loss and
with predictable identifiers. This case does not replace automated recovery
checks for split state.

**On failure, save:** Editor screenshots after each step, the app log, and a
read-only copy of the relevant `.sync` segment if needed.

---

## REC-001. Force kill and unsaved branch recovery

**Suites:** A, B, C
**Priority:** P0

**Goal:** Verify with a real OS process termination that a crash does not lose
unsaved input or prematurely publish it as saved journal data. This manual check
complements automated restart tests, which do not kill `noetec.exe`.

**Preconditions:** The welcome page is open with no recovery pending.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `crash recovery text` without pressing Ctrl+S; wait a few seconds for the unsaved branch to be persisted in local writer state | The text and unsaved indicator are visible in the editor |
| 2 | Terminate the process through Task Manager → Details → `noetec.exe` → End task | The OS process terminates without a normal app close or Ctrl+S save |
| 3 | Launch the app and open the vault from recent vaults | The unsaved branch is restored from the original version; `crash recovery text` and the dirty indicator are present (observe this before pressing Ctrl+S) |
| 4 | Optionally copy and search your own `.sync` segment files read-only | No saved journal transaction contains `crash recovery text` yet; no `pages/` JSON file exists to "catch up" |
| 5 | Press `Ctrl+S` | The journal, merge state, and index are updated; recovery/outbox records are cleared; the dirty indicator disappears |
| 6 | Restart the app normally and reopen the vault | The saved text opens from journal-backed state without the dirty indicator, repeated recovery, or duplicate content |

**Pass criterion:** The unsaved branch is restored deterministically; saved
domain state matches the durable journal and unsaved input is never published
before Ctrl+S; subsequent recovery is idempotent.

**On failure, save:** Editor/banner screenshots, the app log, and read-only
copies of `.sync` segments before and after Ctrl+S. Do not delete
`.noetec/state.sqlite` on a failure copy.

---

## REC-006. Repeated crash and save cycles

**Suites:** C
**Priority:** P1

**Goal:** Verify repeatable recovery and the absence of duplicates after several
crash cycles.

**Preconditions:** A disposable test vault on Windows with no recovery pending.

| Step | Action | Expected result |
|---|---|---|
| 1 | Type `cycle 1` (without Ctrl+S, after letting the branch persist), force kill `noetec.exe` via Task Manager, and reopen the vault | `cycle 1` is restored as an unsaved branch with the dirty indicator |
| 2 | Press Ctrl+S | The journal, merge state, and index contain the complete saved result; the dirty indicator and recovery state are cleared |
| 3 | Repeat the cycle with distinct markers `cycle 2` and `cycle 3` (for example, in new paragraphs after Enter) | Each edit is applied exactly once; previously saved text and blocks do not change identity or duplicate |
| 4 | Restart the app normally after the last save | There is no recovery pending, no duplicate text, and no repeated application of old transactions |
| 5 | Check the reopened page and optionally read-only copies of `.sync` segments | `cycle 1`, `cycle 2`, and `cycle 3` each appear once in the materialized page; saved state equals the verified journal merge result |

**Pass criterion:** After each failure, recovery yields the complete previous
saved state plus the restored unsaved branch; subsequent saves finish merge/index
and recovery cleanup with no partial transactions or duplicates.

**On failure, save:** Editor screenshots and read-only copies of `.sync` segments
after each cycle, plus the app/recovery logs.
