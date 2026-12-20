# Vault Switching — Manual Test Cases

> Journal-only / sync v3 scenarios; vault switching runs on the journal-backed
> `VaultWriter` engine and stable page IDs.

These cases cover switching between two vaults in one profile: data and session
isolation, switching while synchronization is pending, switching immediately
after onboarding/restore, recent-vault ordering, and session restoration.

For the environment (Profile 1 / Profile 2, independent vault copies, `.sync`
transport, suites A/B/C, and rules for disposable copies), see
[../README.md](../README.md). After an exchange, wait for ingestion and
merge/index updates to finish (pages materialize from merge state) rather than
for a specific internal polling interval.

Only the contents of `.sync`, containing registries and vault-wide signed
journal streams, are exchanged between profiles. `.noetec` is local to each
profile and device and is never copied between independent devices (see
README §2 for preparing independent copies). Live `pages/` projection files do
not exist. The steps call this a `.sync` exchange and specify its direction.

The app has no UI for deleting pages: any file changes to test vaults
(deleting/restoring files and folders) are performed with an external file
manager or by restoring a vault copy.

Key implementation points on which the expectations rely:

- Switching always goes through Settings → `Open Another Vault`: the app
  returns to the Welcome screen (recent vaults), and a vault is opened by
  clicking its list entry or through `Open Vault` / `Create Vault`.
- `closeVault` waits for background closing tasks (saving the session) and
  stops the old vault's sync watchers; in-memory page state is cleared.
- Recent vaults: the most recently opened vault is first in the list; the list
  survives an app restart.
- The session (open tabs, active page) is stored in `.noetec/session.json`
  inside each vault and restored independently for each vault when it opens.

---

## VLT-001. Switching between two vaults and data isolation

**Suites:** A,B,C
**Priority:** P0

**Goal:** Verify that two vaults in one profile are fully isolated: one vault's
pages, contents, identity, and session are neither visible nor modified while
working in the other; switching works in both directions.

**Preconditions:** Profile 1 is on the Welcome screen. A parent folder for
vaults is available (according to the README).

**Test data:** Vaults `VaultA` and `VaultB`. Texts: `alpha-secret` (in A),
`beta-secret` (in B).

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Create `VaultA` (ONB-001, steps 1–4) | The editor opens with the `welcome` tab |
| 2 | `Pages` → `New Page` → confirm the name `untitled` (Enter or click outside the field), click the page in `Pages` (open it in the editor), enter `alpha-secret`, and save (Ctrl+S) | `Pages` contains the `untitled` page, and the `untitled` tab is open with no unsaved indicator |
| 3 | Settings → `Open Another Vault` | The Welcome screen appears; `VaultA` is first in recent vaults |
| 4 | Create `VaultB` (ONB-001) | The `VaultB` editor opens with the `welcome` tab and welcome-page text |
| 5 | `Pages` → `New Page` → confirm the name `untitled` (Enter or click outside the field), click the page in `Pages`, enter `beta-secret`, and save (Ctrl+S) | The `untitled` page is created in B and opened in the editor |
| 6 | Look for traces of `VaultA` in `VaultB`'s `Pages` and editor tabs (the page/text `alpha-secret`) | Only `welcome` and `untitled` (B) are present; `alpha-secret` and A's pages are absent |
| 7 | `VaultB` Settings: `Users` / `This device` | `Owner` and `Default Device` belong to vault B itself (a different `userId` from A — compare the ID substring if necessary) |
| 8 | Settings → `Open Another Vault` → open `VaultA` from recent vaults | Session A is restored: the `welcome` and `untitled` (A) tabs are open, and `alpha-secret` is intact; B's tabs are absent |
| 9 | In A, look for traces of B (`beta-secret`) | None are present; working in B did not change A |
| 10 | Check both vault folders for `pages/` and `*.noetec.json` files, and inspect `.noetec/session.json` (`open_page_ids`) in each | Neither vault has a `pages/` directory or page JSON files; A's session `open_page_ids` contains A's page IDs (not B's) and B's contains B's page IDs, with different device stream directories in `.sync/streams/` |

**Pass criterion:** Switching works normally in both directions; each vault
shows only its own pages, identity, and session; there is no cross-contamination
of contents, session page IDs, or local state.

**Cleanup:** `VaultA`/`VaultB` are disposable — delete their folders with an
external file manager after the case (or use them in VLT-004).

**On failure, save:** `Pages`/tab screenshots for both vaults; `.noetec/session.json`
from each vault; `.sync` stream directory listings; both vaults' `userId` values
(without private keys or seeds).

---

## VLT-002. Switching A → B while synchronization is pending

**Suites:** B,C
**Priority:** P0

**Goal:** Verify that switching to another vault while the old vault's
synchronization has not yet applied incoming edits is safe: "late" records from
vault A do not leak into vault B and are applied normally after returning to A.

**Preconditions:** Profiles 1 and 2 with independent copies of vault A, with
`.sync` exchange between them verified through cross edits (according to the
README). Profile 2 is onboarded in this vault through an **invitation**
(README §2.2 / IDN-002, which pins the owner key from the invitation) — do not
use the currently blocked seed-restore setup §2.1 for this precondition. Profile
1 has a second local vault B (VLT-001).

**Test data:** Incoming edit text: `late-edit`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 2: in copy A, click the page in `Pages` (open it in the editor), make the `late-edit` edit, and save (Ctrl+S) | The edit is saved in Profile 2's copy (records are written to its `.sync`) |
| 2 | Profile 1: check the same page | The edit is not visible — no `.sync` exchange has been performed yet, so synchronization is "pending" |
| 3 | Without performing a `.sync` exchange: Settings → `Open Another Vault` → open vault B (from recent vaults or through `Open Vault`) | Welcome appears briefly, then editor B opens; switching completes without errors, hangs, or SnackBars; session B is restored |
| 4 | Wait long enough for any old tasks to finish; check B's pages and tabs | B contains only its own pages; `late-edit` and A's pages/tabs do not appear |
| 5 | In B, create a new page (`New Page` → confirm the name → click the page → enter text → Ctrl+S) | The new page belongs only to B |
| 6 | Settings → `Open Another Vault` → open vault A from recent vaults | Session A is restored |
| 7 | Perform a `.sync` exchange from Profile 2's copy to Profile 1's copy; wait for ingestion to finish and open the edited page | `late-edit` is applied in A — the incoming edit was not lost by switching |

**Pass criterion:** Switching while sync is pending works correctly: B is
isolated from A's late records; returning to A and the subsequent sync cycle
apply the accumulated records; no record is lost or "leaked".

**Cleanup:** Leave the edit on the disposable copy, or with that copy's app
closed replace the whole disposable vault folder from its pre-case backup
(same profile only); handle disposable copies according to the README.

**On failure, save:** Screenshots of B after step 4; step timings; sync logs
from both profiles; screenshots of the affected page in A on both profiles and
read-only copies of the relevant `.sync` stream listings/segments.

---

## VLT-003. Switching immediately after onboarding / restore

**Suites:** B,C
**Priority:** P1

**Current run status:** **Blocked pending dedicated fix** — record this case
row as `Blocked` with reason `restoreFromSeed owner trust binding pending
dedicated fix`. Its precondition requires completed ONB-005, whose positive
`restoreFromSeed` path is currently blocked by the missing verified local owner
trust binding (see README section "Known current manual blockers" and ONB-005).
Per README §5, do not change the preconditions arbitrarily and do not mark the
case `Passed` or `Not applicable` today. Steps below apply once ONB-005 is
unblocked.

**Goal:** Verify vault-switching stability at a "hot" moment — immediately after
creating a vault (owner bootstrap) and immediately after restoring identity on
a second device: the first vault's identity/device state is preserved.

**Preconditions:** Profile 1: Welcome screen, ability to create a vault, and a
second vault available (from VLT-001 or new). Profile 2: ONB-005 is complete
(restore `Second Laptop` via the fixed, verified `restoreFromSeed` flow), and a
second vault is available.

**Test data:** New vault `HotVault`; seed `<SEED_OWNER_24>`.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Profile 1: create `HotVault` and, without performing any other actions, immediately open Settings → `Open Another Vault` → open the second vault | Switching completes without errors/hangs; the second vault opens with its own session |
| 2 | Return to `HotVault` from recent vaults | `HotVault` opens; the `welcome` tab is present; Settings shows `Owner` with an `owner` badge and `Default Device` with a `this device` badge; there is no `Your identity` section; `Show recovery seed` opens the dialog — switching did not damage bootstrap |
| 3 | Profile 2 (immediately after ONB-005): Settings → `Open Another Vault` → open another vault | Switching works normally |
| 4 | Profile 2: return to the vault with the restored identity | The session and owner identity are preserved; `Devices` contains `Second Laptop` with a `this device` badge and a separate deviceId; no foreign writer state is present |
| 5 | Profiles 1 and 2: perform a two-way `.sync` exchange and wait for ingestion to finish | Records are applied between copies — vault synchronization continues to work after switching |

**Pass criterion:** Switching immediately after create/restore causes no errors,
does not damage bootstrap/identity, and does not break subsequent
synchronization.

**Cleanup:** `HotVault` is disposable — delete its folder with an external file
manager.

**On failure, save:** Settings screenshots for both vaults, error texts, and
confirmation of different deviceIds without copying local writer state.

---

## VLT-004. Recent-vault ordering and per-vault session restoration

**Suites:** B,C
**Priority:** P1

**Goal:** Verify that the most recently opened vault is first in recent vaults,
the order survives an app restart, and the session (open tabs and active page)
is restored independently for each vault when switching and after a restart.

**Preconditions:** Profile 1. Two vaults: `VaultA` and `VaultB` (from VLT-001 or
newly created according to ONB-001).

**Test data:** None.

| Step | Action | Expected result |
|-----|----------|---------------------|
| 1 | Open `VaultA`, then `Open Another Vault` → open `VaultB` | Both vaults open normally |
| 2 | On Welcome, check the recent-vault order | `VaultB` is first and `VaultA` second (most recently opened first) |
| 3 | Open `VaultA` again and check the order | `VaultA` is now first and `VaultB` second |
| 4 | In `VaultA`: open two pages (`welcome` and `untitled`) and make `untitled` active (click its tab) | Both tabs are visible and `untitled` is active |
| 5 | `Open Another Vault` → open `VaultB` and open its page there | Session B contains its pages, with B's page active |
| 6 | `Open Another Vault` → open `VaultA` | Both A tabs (`welcome`, `untitled`) are restored, with `untitled` active — working in B did not overwrite session A |
| 7 | `Open Another Vault` → open `VaultB` | B's page remains active — sessions are independent |
| 8 | Restart the app completely and check Welcome | Recent vaults are in the same order (the most recently opened, `VaultB`, is first); no vault opens automatically |
| 9 | Open `VaultA` from recent vaults after the restart | Both A tabs are restored with `untitled` active — each vault's session.json survived the restart |
| 10 | Open `VaultB` from recent vaults | Session B is restored (its active page) |

**Pass criterion:** Recent order equals most-recent-open order and is preserved
after restart; the two vault sessions are independent and restored when
switching and after restarting the app.

**Cleanup:** Delete the disposable vaults after the case with an external file
manager (according to the README).

**On failure, save:** Welcome screenshots (recent order), tabs for both vaults,
and both vaults' `.noetec/session.json` files.
