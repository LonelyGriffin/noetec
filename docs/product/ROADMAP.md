# Roadmap

[**English**](ROADMAP.md) · [Русский](ROADMAP_RU.md)

A date-free overview of the development phases and the state of each piece.
This is a "living" document: the structure, statuses, and level of detail change
as development goes on.

## Status

- ✅ Done
- 🔨 Now — in progress
- 🔜 Soon — up next
- ⏳ Later — planned for the future

## 🔨 Prototype (alpha version)

Getting the app to a usable prototype on Windows, the platform verified so far.
Plan to test and use it only myself for now.

- ✅ Foundation
  - ✅ Vault management — create/open block-centric journal-only vaults (no legacy-vault migration)
  - ✅ Block-based page model with stable page and block IDs
  - ✅ Vault-wide signed journal in `.sync` as the sole source of saved data, with durable unsaved-branch WAL and crash recovery
  - ✅ Local-first, offline-first operation
- 🔨 Basic editor functionality
  - ✅ Basic page/block editor — create, edit, and rename pages by stable page ID
  - ✅ Text editing — selection, clipboard, IME/keyboard/pointer input
  - 🔨 Editor block coverage and round-trip
    - ✅ Text paragraph
    - 🔨 Link
    - 🔜 Header
- 🔨 Basic sync & user system
  - ✅ Device and user identity with signed registries
  - 🔨 Signed journal sync engine — saved-state merge, verification, and recovery; hardening continues
  - 🔨 Manual conflict resolution — merge/resolution engine exists; visual resolution UX remains
  - 🔨 End-to-end sync hardening and verification
  - 🔜 Seed recovery must establish owner trust binding — [BACKLOG-001](backlog/BACKLOG-001-restore-seed-owner-trust.md)
- ⏳ QoL & UI/UX
  - ⏳ Rework the prototype UI into a polished, friendly interface
  - ⏳ Quality-of-life improvements — smoother editing, shortcuts, visual feedback
  - ⏳ User scope settings
  - ⏳ Onboarding and empty states for new users
- ⏳ Polishing and release
  - ⏳ Expand the integration test suite for the prototype scope (currently 5 Windows integration files)
  - ⏳ Refactoring and polish app architecture
  - ⏳ Polish and stabilize the prototype behavior

## ✅ Storage redesign (sync v3)

The state-based sync v3 core is implemented for new vaults; journal-only storage
has since replaced live page files. Legacy vaults are not migrated. See the
[storage redesign history](../../STORAGE_REDESIGN_PLAN.md).

- ✅ Block-centric vault model
  - ✅ Global block placements, occurrences, and atomic cross-page transactions
- ✅ Vault-wide state-based synchronization
  - ✅ Field versions, explicit conflict resolutions, equivalent versions, and structural conflicts
  - ✅ Per-device segmented streams with one end seal per file
  - ✅ Irreplaceable local writer state, durable outbox, and partial-write recovery
- ✅ Content-addressed whole-file attachments
- ✅ Separate irreplaceable writer-state database (`.noetec/state.sqlite`) and rebuildable SQLite index/cache (`.noetec/cache/`)
- ✅ End-to-end activation for new vaults only, without competing legacy authorities

## ✅ Journal-only modular monolith

Implemented and verified on Windows. The signed open journal in `.sync` is the
only source of saved data. Live `pages/*.noetec.json` projections and
`PageV4Codec` are removed; pages are domain objects materialized from merge
state. Catalog, sessions, rename, and references use stable page IDs. Old vaults
and sessions are not migrated. See [ADR 0016](../decisions/0016-journal-only-modular-monolith.md)
and the [journal-only plan](../../JOURNAL_ONLY_ENGINE_PLAN.md).

- ✅ Modular monolith engine inside the existing package
  - ✅ Pure-Dart `VaultWriter` owns storage lifecycle, saves, sync rounds, merge/index, conflict resolution, recovery, and materialized pages without importing Flutter UI
  - ✅ Read-only `VaultReader` opens with an explicit trust anchor and has no side effects (no local identity, writer state, directory creation, or vault modification)
  - ✅ Application adapter (`VaultRuntimeAdapter`) translates engine events into existing reactive UI state; no parallel orchestration path
- ✅ Durable save chain: `outbox + own head → blobs → journal → merge + index → complete`
- ✅ Local storage boundaries
  - ✅ `.noetec/state.sqlite` holds irreplaceable writer state and unsaved branches
  - ✅ `.noetec/cache/` is rebuildable from verified history; deleting the cache rebuilds it without changing device identity
- ✅ Lost writer-state recovery surface
  - ✅ `Start a new device identity` is offered only for confirmed writer-state loss; it registers a new device ID and a new stream from seq 1 while preserving journal history
  - ✅ Other storage errors expose selectable error text and `Copy error` without offering a new device identity
- ✅ Path-free page identity and sessions
  - ✅ Pages materialize for editor and catalog directly from merge state; no `pages/` files are written
  - ✅ `.noetec/session.json` stores `open_page_ids` and `active_page_id`
- ✅ Windows verification and M2 acceptance
  - ✅ Automated baseline: the unit/widget suite and Windows integration scenarios (`editor_interaction_test.dart`, `saved_restart_test.dart`, `unsaved_restart_test.dart`, `user_device_management_test.dart`, `storage_recovery_test.dart`)
  - ✅ `storage_recovery_test.dart` covers `.noetec/cache/` deletion and `state.sqlite` loss with `Start a new device identity`
  - ✅ M2 accepted by the user based on automated tests; a real OS force-kill check was also verified manually (integration tests recreate the app inside the harness rather than killing the OS process)

## ⏳ Independent tooling and data portability (future)

None of the capabilities below are implemented today. The in-process read-only
`VaultReader` module exists, but standalone verification/export tools, a user
CLI, import/export, and MCP are still future work.

- ⏳ Independent verify/export — standalone tools built on the engine module to verify vault journals and export readable content outside the Flutter app
- ⏳ User CLI for verification, export, and related operations
- ⏳ Import/export — Markdown and other user-facing import/export formats
- ⏳ MCP server and skills on top of the engine API
- ⏳ Checkpoints — separately designed replay optimization; current bootstrap/catch-up replays verified journal history with a rebuildable warm cache

## ⏳ Expansion (beta version)

An app with rich functionality and full features. I'm planning to test it out with a small, close circle of people.

- ⏳ Full block editor and text-format interoperability
  - ⏳ Extend the editor to full block coverage, with Markdown import/export (future, currently unimplemented)
    - ⏳ lists
    - ⏳ tasks (simple checkboxes)
    - ⏳ code
    - ⏳ quotes
    - ⏳ tables
    - ⏳ callouts
  - ⏳ Tags system
  - ⏳ Slash-commands
  - ⏳ Embeds
  - ⏳ Mathematics formulas
- ✅ Core rebuildable derived SQLite index and warm-restart cache
- ⏳ Meta-properties — status, start/end dates, custom properties
- ⏳ Search
- ⏳ Block references and backlinks
- ⏳ Templates — note and block
- ⏳ Native task blocks
- ⏳ Event handling
- ⏳ Built-in calendar
- ⏳ Agenda views
- ⏳ Board canvas
- ⏳ Query blocks
  - ⏳ Outliner
  - ⏳ Table
  - ⏳ Kanban
  - ⏳ Timeline
- ⏳ Pages history navigation

## ⏳ Sync & collaboration (release candidate)

To create an app that fits a wide audience and different use cases. Server
sync, P2P transport, and live collaboration are deferred and are not
implemented today; devices currently exchange `.sync` contents as files.

- ⏳ Server-based sync — self-hosted or hosted durable replica and central services, with the same verified client-side merge
- ⏳ Teams, roles, and access control (requires server sync)
- ⏳ Peer-to-peer sync — devices synchronize directly
- ⏳ Live collaboration — real-time co-editing (deferred; approach to be designed)
- ⏳ Plugins ecosystem

## ⏳ Public Documentation

The public-facing material that makes the app discoverable and usable.

- ⏳ Marketing website with feature showcases, setup variants and release notes
- ⏳ Comprehensive user manual and comprehensive video/visual guides
- ⏳ Interactive templates gallery and community-driven showcase
- ⏳ Self-hosting deployment guides and API/developer documentation

## ⏳ Cross platform adaptation

Windows is the verified platform. Android, macOS, and iOS are architectural
targets without build-confirmed support; each platform's build and verification
work is a separate future task.

- ⏳ Android
  - ⏳ Android build, SQLite packaging, lifecycle/IME/runtime checks, and platform adapters
  - ⏳ Android e2e tests on emulators or devices
- ⏳ macOS
  - ⏳ macOS build, SQLite packaging, and sandbox/key/file coordination checks
- ⏳ iOS
  - ⏳ iOS build, SQLite packaging, and key/file coordination and device checks
- ⏳ Linux
