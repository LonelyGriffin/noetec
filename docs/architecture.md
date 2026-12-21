# Noetec Architecture

A high-level map of the codebase. It tells you *where* a concern lives so you can
jump straight to the right files; it is not a deep dive. The why behind each
decision lives in the ADRs under `docs/decisions/`. User-facing behavior lives
in `docs/specs/`; formats and protocols live in `docs/contracts/`. Accepted
requirements govern their stated scope; this map only points at them. See
[the documentation index](README.md) for document status and boundaries.

Noetec is a **local-first, block-based note editor** built in Flutter/Dart.

## Storage architecture

The current architecture is a **journal-only, block-centric vault** with vault-wide
state-based transactions, per-device segmented streams with end seals,
content-addressed attachments, separate irreplaceable local writer state, and a
rebuildable SQLite index. A pure-Dart read/write engine module materializes pages
from verified merge-state; no live page files are maintained. Witnesses,
checkpoints, and shared SQLite are not part of the current version. Any future
checkpoint mechanism must remain a replay optimization and requires a separate
design. The implementation history is in
[STORAGE_REDESIGN_PLAN.md](../STORAGE_REDESIGN_PLAN.md) and
[JOURNAL_ONLY_ENGINE_PLAN.md](../JOURNAL_ONLY_ENGINE_PLAN.md).

Target requirements are separated by responsibility:

- [ADR-0011](decisions/0011-block-centric-json-storage.md) defines the block tree,
  stable identities, and occurrences.
- [ADR-0016](decisions/0016-journal-only-modular-monolith.md) defines journal-only
  storage and the in-package read/write engine boundary.
- [ADR-0012](decisions/0012-state-based-vault-wide-sync.md) and
  [sync transactions v3](contracts/sync-transactions-v3.md) define saved history.
- [Sync security v3](contracts/sync-security-v3.md) defines user keys, registries,
  signatures, and the explicit freshness limitation.
- [Content-addressed blobs v1](contracts/content-addressed-blobs-v1.md) and
  [ADR-0015](decisions/0015-local-sqlite-index.md) define attachments and derived
  local indexing.

These systems are the current code for new vaults. Markdown v3, per-page OpLog,
witnesses, live JSON page files, and the v2 sync pipeline were removed; there is no
migration path and no competing document authority.

## Current codebase map

The editor works on a typed in-memory block tree. Saves become vault-wide
state-based transactions in the signed journal. `VaultWriter` applies them to
merge-state and the SQLite index; `PageSystem` materializes readable pages by stable
page ID. Warm restarts reuse the validated compact merge-state cache and replay only
verified heads and tails; a missing or invalid cache falls back to full verified
replay. The authoritative formats are
[sync transactions v3](contracts/sync-transactions-v3.md) and
[sync security v3](contracts/sync-security-v3.md).

## Domain vocabulary

- **Page catalog** — the flat, ordered list of live page roots with stable page
  IDs and titles. Pages are not filesystem entries.
- **Materialized page** — an immutable page snapshot assembled from merge-state
  for the engine boundary.
- **Open page / page entity** — the mutable in-memory block tree behind an open
  editor tab.
- **Unsaved editor branch** — the current editor state above its original save
  base; `BranchWalRecord` is its durable form in writer state.
- **Writer** — the pure-Dart owner of an open vault's storage lifecycle.
- **Runtime adapter** — the Flutter-facing adapter that exposes writer state and
  events through the application's notifiers.
- **Sync round** — one exchange with a peer. An event describing applied local or
  remote changes is a **vault changes event**, not another kind of sync round.

## Directory layout

```
lib/
├── main.dart                 Entry point: configureDI() → VaultSystem.init() → runApp
├── app/                      App composition: DI, root widget, shell, router
│   ├── configure_di.dart     All get_it registrations (the single wiring point)
│   ├── main_app_widget.dart  Root widget (MaterialApp.router + lifecycle saves)
│   ├── app_shell.dart        Desktop/mobile layout shell
│   └── router.dart           go_router: /welcome ↔ /editor (redirects on vault state)
├── entity/                   Pure domain data (no Flutter UI, no services)
│   ├── vault.dart            VaultEntity
│   ├── hlc.dart              Hlc — hybrid logical clock for causal ordering
│   ├── page/                 Page, blocks, text segments, selection, edit actions
│   │   ├── schema/           Shared block schema: MaterializedPage/PageBlock/InlineValue/BlobReference
│   ├── sync_tx/              Sync v3 identities, transaction envelope, changes, order keys, codecs
│   ├── device/               DeviceIdentity
│   └── user/                 UserIdentity
├── service/                  Infrastructure + domain-adjacent services (interfaces)
├── systems/                  Feature systems (the meat — see Systems below)
│   ├── storage_engine/       Pure-Dart VaultReader/VaultWriter and storage ports
└── view/                     Widgets. Thin; watch notifiers, never mutate state
```

## The Flux loop (ADR-0001)

State moves in one direction only; no circular dependencies between systems.

```
┌──────────┐  1. user action   ┌─────────┐  2. command.run(param)   ┌──────────┐
│   View   │ ────────────────► │ Command │ ───────────────────────► │  Handler │
│ (widget) │                   │(command_it)│                      │(system)  │
└────▲─────┘                   └─────────┘                        └────┬─────┘
     │                                                                 │ 3. mutates
     │ 5. rebuild                                             entities / state
     │                                                               ▼
┌────┴──────────┐  4. observes   ┌──────────────────────────────────────────┐
│ WatchingWidget│ ◄──────────────│  Notifiers (CustomValueNotifier,         │
│   (watch_it)  │                │  ListNotifier, ValueNotifier) on system  │
└───────────────┘                └──────────────────────────────────────────┘
```

Views are thin `WatchingWidget`s (e.g. `lib/view/widgets/editor_area.dart`,
`lib/view/screens/welcome_screen/welcome_screen.dart`): they render and react,
never holding business logic. A user action calls `command.run(param)` on a
`Command` owned by a system (from `command_it`) — for instance
`VaultSystem.createVaultCommand`, `openVaultCommand`, `closeVaultCommand` in
`lib/systems/vault/vault_system.dart`, which expose `.isRunning`, `.errors`, and
`.value`. The private handler behind each command (`_createVault`, `_openVault`)
does the domain work and mutates notifiers the system owns:
`CustomValueNotifier`, `ListNotifier`, plain `ValueNotifier` (from `listen_it`,
re-exported by `command_it`). There is no ViewModel layer; widgets watch those
notifiers directly through `watchValue<System, T>((s) => s.field)` and rebuild
when they change (ADR-0005).

**The editor is a variant of the same loop.** Raw keystrokes arrive through
`UserInputService` handlers → `PageEditingSubsystem` mutates the `PageEntity`
block tree → the subsystem emits a `PageEditAction` on `PageActionDispatcher` →
`PersistenceSystem` listens and marks the page dirty. The action-dispatch step is
the editor's equivalent of "command" — it keeps the editor's many micro-edits
(insert, delete, split, merge) decoupled from the persistence concern.

## DI container (ADR-0005)

`lib/app/configure_di.dart` is the **single** place dependencies are wired.
`configureDI()` registers singletons on `GetIt.instance` in dependency order
(services first, then systems that depend on them). Test code injects fakes via
the optional `fileSystem`, `settings`, and `secureKeyStore` parameters, so the
rest of the graph stays real.

Conventions:
- Services are defined as `abstract interface class IXxxService` with an
  `XxxServiceImpl` in the same file (`lib/service/`).
- Systems are concrete classes (not behind interfaces) and take their
  dependencies as constructor parameters — never through a global lookup.

## Systems

### Vault — `lib/systems/vault/`

The root of the domain. `VaultSystem` owns the current vault
(`currentVault: CustomValueNotifier<VaultEntity?>`), the recent-vaults list
(`recentVaults: ListNotifier<VaultEntity>`), and the three vault commands
(create/open/close). It reads/writes the vault manifest (`.noetec/vault.json`),
creates the vault directory skeleton, and emits `ClosingEvent` / `vaultCreated`
streams that other systems subscribe to. `RecentVaultsStore` (`IRecentVaultsStore`)
persists the recent-vaults list via `ISettingsService` in
`lib/systems/vault/recent_vaults_store.dart`. Vault creation awaits a
mandatory owner-bootstrap callback supplied by the composition root. Failures
before owner bootstrap completion roll back the partial directory and in-memory
vault/device state; failures after bootstrap cannot delete the valid vault.
The sync v3 layout (`.sync/streams`, `.sync/blobs/sha256`) is created at vault open;
the fresh-vault welcome page is published by the writer as a signed journal
transaction after owner bootstrap, never by direct page-file writes.

### Page — `lib/systems/page_system/`

The in-memory document model over engine-materialized pages. `PageSystem` holds open
pages (`openPages: Map<String, PageEntity>`), the active page (`activePageId`), and
an `openPagesVersion` counter. It loads pages only through `MaterializedPageSource`
by stable page ID, building `PageEntity` directly from the engine's
`MaterializedPage` snapshot without an intermediate DTO. The page root's
properties (including `title`) stay outside the descendant block list. There is no
Markdown or live JSON page-file input path. Sessions persist `open_page_ids` and
`active_page_id` in `.noetec/session.json`. Page loading awaits storage recovery
before reading the engine.

`PageCatalogService` (`page_catalog_service.dart`) exposes the flat, sorted
pages-panel catalog (`entries: ListNotifier<PageCatalogEntry>`) from
`MaterializedPageSource.listPages()`; page creation and rename are journal
transactions through `VaultRuntimeAdapter`. `PageRenameController`
(`page_rename_controller.dart`) coordinates inline rename by page ID.

Three subsystems hang off it, created in its constructor:
- `editing` (`PageEditingSubsystem`) — applies text edits to the block tree and
  emits `PageEditAction`s. IDs for created blocks (split, paste) are generated
  ONCE at dispatch time and carried in the action data, so replay is
  deterministic.
- `selection` (`PageSelectionSubsystem`) — cursor/range selection state.
- `clipboard` (`PageClipboardSubsystem`) — plain-text copy/cut/paste in block
  form.

`PageActionDispatcher` fans each `PageEditAction` out to listeners (notably
`PersistenceSystem`). See also the entities `PageEntity`, `BlockEntity`,
`TextBlockEntity`, `SelectionEntity`, `PageEditAction` under `lib/entity/page/`,
and the shared block schema (`MaterializedPage`/`PageBlock`/`InlineValue`/
`BlobReference`) under `lib/entity/page/schema/`.

### Persistence — `lib/systems/persistence_system/`

The save-pipeline facade (sync transactions v3 §12). `PersistenceSystem`
listens to `PageActionDispatcher` and turns edits into a durable **unsaved
branch** per page: the full editor state above the original `BlockSaveBase` is
snapshotted into an `UnsavedEditorBranch` and persisted (debounced) as a
`BranchWalRecord` in the writer-state database. Incoming remote changes never
rebase the branch — the base versions stay attached to what the editor started
from. `savePage`/`saveAll` build ONE vault-wide `SyncTransaction` through
`SaveTransactionBuilder` (changed fields only, created IDs, top-level deleted
roots with their full descendant sets, placements/order keys) and hand it to
`VaultRuntimeAdapter.publishSave`. Block wire types and ref/blob/unknown inlines
round-trip through the model untouched, so an unrelated text edit never
retypes a block or drops typed fields.

The save carries a **snapshot boundary**: edits dispatched while the save is
in flight are not part of the transaction. After `markComplete` each saved
page re-bases on the merged state; a page with no remaining edits gets its
durable branch REMOVED (a restart replays nothing and looks clean), while
during-save edits stay dirty with their only durable copy in the branch WAL.
The next save bases them on the new state, so no false conflict with our own
just-saved values arises.

Per-page `clean`/`dirty`/`saving`/`error` notifiers feed the editor tab bar. A
save is reported clean only after the journal, merge/index, and outbox-completion
chain in the sync transaction contract has completed; anything
earlier is recovery pending, never an ordinary success. Branch recovery runs
inside `PageSystem.loadPage` before `pageOpened`: the restored record replays
onto the saved model (state-based, byte-deterministic — no action replay, no
random IDs), including deletions derived from the base-current diff so deleted
blocks stay deleted. A corrupted branch record blocks saves with an explicit
banner action that stops protecting the blocked state while leaving its
durable rows intact.

### Registry — `lib/systems/registry_system/`

The vault's security/identity registry: the owner-signed user registry
(`.sync/users.json`) and the per-user device registries
(`.sync/devices/<userId>.json`), with their signing, reconciliation, and
snapshot models (`registry_signing.dart`, `registry_reconciler.dart`,
`registry_record.dart`, `registry_models.dart`). `RegistryServiceImpl`
(`IRegistryService`) is a **standalone security/identity component**, consumed
by Onboarding (owner bootstrap, invitations), the sync v3 pipeline (the
authorization gate), and the writer-state recovery — not a detail nested inside
Sync. The local operator identity itself stays with `IUserService`
(`.noetec/identity.json`, ADR-0010): the registry authorizes streams,
it does not own local identity state. See
[ADR-0010](decisions/0010-vault-scoped-user-keys-and-device-registry.md).

### Storage engine — `lib/systems/storage_engine/`

The pure-Dart read/write boundary of the modular monolith. `VaultReader` takes an
explicit trust anchor, verifies delivered registries and segments, and materializes
a read-only snapshot without SQLite, watchers, directory creation, or other writes.
`VaultWriter` owns an open vault's storage lifecycle, page catalog and reads,
publication, sync rounds, conflict resolution, and recovery. Its internal
`VaultPublicationCoordinator` owns the durable publication/recovery steps,
`VaultSegmentRotator` handles active-segment finalization and interrupted
rotation, and `MaterializedPageCatalog` materializes page snapshots and computes
affected pages. `ObservableValue` provides pure-Dart observable state.
`storage_ports.dart`
receives vault lifecycle, index, and clock capabilities from the application;
filesystem and key access remain external services. The engine has no Flutter,
widget, global-DI, or Windows-specific dependency.

### Sync v3 — `lib/systems/sync_v3_system/`

The journal, merge, transport, and recovery building blocks. `VaultRuntimeAdapter`
(`vault_runtime_adapter.dart`) is a thin Flutter adapter over `VaultWriter`,
mirroring engine values into the existing notifiers (`status:
ValueNotifier<VaultRuntimeStatus>`, `changes: Stream<VaultChangesEvent>`); it does
not own a parallel orchestration path. The pure-Dart `VaultWriter` binds to the
open vault:
- Writer state: `.noetec/state.sqlite` via `WriterStateStore`
  (`persistence_system/v3/`) — irreplaceable local state (own seq/head, durable
  outbox, active-segment bytes, unsaved-branch WAL). Missing/unusable state
  NEVER silently recreates: the bind stops with an explicit recovery surface;
  the only legal continuation is `recoverLostWriterState` (a NEW device identity
  via `IDeviceService.resetDeviceIdentity` + `IRegistryService.addDevice` and a
  new stream from seq 1, §10).
- Journal publication (`OutboxSegmentPublisher`): appends transactions to the own
  active segment, atomically publishes (temp+rename), repairs a torn active
  file by deterministic reseal from the durable outbox (§9.1).
- Startup state (`VaultWriter._bindLocked`): the cached verification
  positions seed the tracker (rollback/fork protection). With a consistent
  compact merge-state cache in the index (§11 warm restart), only the cached
  heads and the bytes at/above the cached frontiers are verified and merged
  incrementally — sealed history below a cached head is never read; any
  inconsistency (corrupt/foreign cache, schema mismatch, missing or
  contradicting head bytes) fails closed to the cold path. Cold start
  (`SyncStateRebuilder.materialize`) rebuilds the FULL accepted history of
  every locally delivered stream into the empty merge-state — fresh devices
  and cache resets alike; history the cached positions already cover is
  replayed, never filtered out, while forks still suspend the stream and
  gaps/invalid bytes are reported and skipped. Live rounds remain incremental
  (`SyncPipeline.runRound`): only newly verified suffixes merge and advance
  the positions.
- Save pipeline (`VaultWriter.publishSave`,
  [sync transactions v3 §12](contracts/sync-transactions-v3.md)): outbox record + own-head advance
  (one SQL transaction) → required CAS blobs (`BlobPublicationCoordinator`) →
  journal append + seal → merge/index → `markComplete`. A crash after the journal
  leaves recovery pending; the next bind continues the exact stage chain from
  `pendingPublications()` / `activeSegmentEntries()`. Causal parents include the
  own predecessor plus every transaction that contributed a base version. Page
  reads are materialized from the resulting merge-state; retired roots disappear
  from the readable catalog without any page-file deletion.
- Sync rounds (`runSyncRound`): `SyncPipeline` over `FileSyncTransport`
  reading the shared `.sync` area (Dropbox-model: the vault's `.sync` is the
  shared folder), `FileSyncRegistriesProvider` for per-round authorization,
  `BlobStore` for content-addressed attachments. Watcher events arrive through the
  `StorageIndex.syncAreaEvents` port (the production watcher is owned by
  `IndexSystem`). Rounds apply verified bytes to merge-state, update the index and
  materialized pages, and refresh open CLEAN pages — dirty pages are never rebased. A round reads segments through the SAME
  cached-frontier filter as the warm bind (`filterSegmentsAtOrAboveFrontier`
  in `sync_discovery.dart`): sealed files below a cached head are never
  fetched, the cached head (any role) and newer segments are verified, and
  streams without a cached position are read in full — one shared rule, and
  the single `VerifiedStreamReader` still makes every fork/finalization
  decision. Conflicts (field/structural/identity) surface on notifiers;
  `resolveFieldConflict` / `resolveStructuralConflict` publish the explicit
  user resolution (§5.1, §7) which other devices accept through the ordinary
  merge. Page creation, rename (title is a versioned root-block property), and
  the fresh-vault welcome page are ordinary signed transactions — never
  authoritative direct file writes.

The sync v3 building blocks live beside it: `save_transaction_builder.dart`
(`BlockSaveBase`/`SaveTransactionBuilder`/`UnsavedEditorBranch`/`CopyIdAssignment`),
`merge_engine.dart` / `merge_state.dart`, `sync_pipeline.dart` /
`sync_transport.dart` / `sync_discovery.dart`, `blob_store.dart` /
`blob_sync.dart` / `blob_publication.dart`, and `sync_rebuild.dart`
(`SyncStateRebuilder`). `storage_engine/page_materializer.dart`
(`PageMaterializer`) materializes immutable `MaterializedPage` snapshots
(`rootProps` + preorder `blocks`) from merge-state.

Merge-state is **compact working state, not a second history**: the verified journal remains the only full history. `MergeState`
keeps current values and heads (the only records whose values are ever read),
creation records, placement (including the tiny covered placement versions
the structural display fallbacks read), schemas/equivalence, tombstones, and
stream frontiers; covered field versions keep causal metadata only
(`ValueVersionId`, base, policy — an explicit `evicted` marker in the
canonical snapshot, never a stand-in value); applied transactions are
`AppliedTransactionSummary` records (stream/seq/HLC/parents/change count and a
content hash for fork detection — never the changes). Classification
(fast-forward/stale/concurrent/LWW/equivalence/resolutions, stream
predecessor, idempotent re-delivery) is base/DAG-based and never reads an
evicted value or the journal. The metadata DAG still grows with history — the
compaction bounds value payloads and full transactions, not causality.

### Stream v3 — `lib/systems/stream_v3_system/`

The segment layer of the journal. `SegmentOwnerWriter` builds the exact file
bytes: appending a transaction logically replaces the old active seal, and
finalization produces THE SAME bytes and signature (active→sealed is a
publication/rename step, never a re-sign). `OutboxSegmentPublisher` (sync_v3)
publishes those bytes atomically and republishes the exact covered prefix from
the durable outbox after a torn write. The stored seal is minimal —
`kind`/`format`/`version`/`signature` — and the Ed25519 signature covers
`UTF8("noetec.segment.v3\0") || exact transaction prefix bytes`, so any byte or
Unicode-normalization change invalidates it. `SegmentCodec` is ONLY a strict
parser plus signature verifier (never a classifier). The SINGLE
`VerifiedStreamReader` classifies verified segments — growth, sealed spanning
finalization, twins, stale, gap, fork — for the incremental pipeline, the state
rebuilder, AND the bind-time materialization; `StreamPositionTracker` is only
the position/suspension store (no hash chain, no raw file-hash identity).
`hlc_drift.dart` reports drift warnings without touching merge.

### Index — `lib/systems/index_system/`

The derived-index system (ADR-0015): `.noetec/cache/index.sqlite` on a worker
isolate (inline runner in tests), fully rebuildable from the journal. Owns the
`SyncAreaWatcher` (`sync_v3_system/sync_area_watcher.dart`), which handles
create/change/delete/rename events with content revisions, and caches remote verification
positions (`positions()` / `savePositions`) so stale deliveries can never roll
accepted state back across restarts. The normalized `merge_state_*` tables are
the compact warm-restart cache (one independently hash-verified row per current
block, plus schema/frontier meta rows — current heads and positions, never
journal history). Hot mutations go through the INCREMENTAL apply
(`IndexSystem.applyTransactions` ← `VaultWriter.publishSave` and sync rounds):
only the affected blocks' derived rows and touched cache rows are rewritten, and
the advanced stream positions commit in the same SQL transaction; full rebuilds
remain for cold bind/recovery/gap-heal, while a validated cache hit applies only
its caught-up tail incrementally. Historical versions and summaries are read
addressably from the signed journal on demand. A missing/corrupt/inconsistent
cache simply sends the next bind down the cold full-replay path. Exposes queries
(backlinks, search, block query, calendar, occurrences).

### User Input — `lib/systems/user_input_system/`

Translates platform input events into document edits and selection changes.
`UserInputService` routes to four handlers (in `handlers/`):
- `ImeInputHandler` — text deltas from the IME (the `UserRawTextInputWidget`
  with its `DeltaTextInputClient` is the raw text surface).
- `KeyboardInputHandler` — key events, modifier state, shortcuts.
- `PointerInputHandler` — clicks, drags, selection anchoring.
- `ClipboardInputHandler` — copy/cut/paste/select-all.

All four ultimately drive `PageEditingSubsystem` (and the selection/clipboard
subsystems) on `PageSystem`.

### User Device — `lib/systems/user_device_system/`

`UserDeviceController` (NOET-33) owns the reactive user & device state for the
active vault (`state: CustomValueNotifier<UserDeviceSnapshot?>`) and exposes
the user-facing management operations (invitations, revoke, device rename,
identity restore, seed display) as `Command`s backed by `IUserService`,
`IDeviceService`, `IRegistryService`, `IOnboardingService`, and
`ISecureKeyStore`. It is an application/system controller: widgets call its
commands and watch its notifiers directly — there is no ViewModel layer.

## Entities — `lib/entity/`

Pure data, no Flutter UI and no service dependencies:

| Entity | File | Purpose |
|---|---|---|
| `VaultEntity` | `vault.dart` | vault id, name, root path, created-at |
| `Hlc` | `hlc.dart` | hybrid logical clock (`physicalMs`, `counter`, `deviceId`) |
| `PageEntity` | `page/page.dart` | page id, root properties, block tree, selection |
| `BlockEntity` / `TextBlockEntity` | `page/block/` | typed block tree (`id`, `parentId`, `children`, `segments`) |
| `TextSegment` (+ `FormattedSegment`, `LinkSegment`) | `page/block/text/` | styled text runs within a block |
| `SelectionEntity` (+ `NoSelectionEntity`, `SingleCursorSelectionEntity`, `RangeSelectionEntity`, `PageCursorPosition`) | `page/selection.dart` | cursor / range state |
| `PageEditAction` (sealed) | `page/page_edit_action.dart` | the edit operations the editor emits (split carries the created block id) |
| `MaterializedPage` / `PageBlock` / `InlineValue` / `BlobReference` | `page/schema/` | the shared block schema of materialized pages and sync payloads |
| `StreamId` / `TransactionId` / `ValueVersionId` | `sync_tx/sync_identities.dart` | canonical sync v3 identities |
| `SyncTransaction` + `TxChange` family | `sync_tx/transaction.dart` | the vault-wide save envelope and change model |
| `DeviceIdentity` | `device/` | local device record: deviceId + metadata only, no key material (sync-security-v3 §2) |
| `UserIdentity` | `user/` | local vault-scoped user identity: `userId`/`name`/`publicKey` only; authorization lives in `users.json` (sync-security-v3 §5) |

## Services — `lib/service/`

Interface + implementation pairs that systems depend on through DI:

| Interface | Impl | Purpose |
|---|---|---|
| `IFileSystemService` | `FileSystemServiceImpl` | all file I/O (platform-abstraction) |
| `ISettingsService` | `SettingsServiceImpl` | key/value app settings |
| `ISecureKeyStore` | `SecureKeyStoreImpl` | secure storage of keys |
| `ICryptoService` | `CryptoServiceImpl` | signing/hashing primitives |
| `IIdService` | `IdServiceImpl` | ID generation |
| `IDeviceService` | `DeviceServiceImpl` | device identity & attribution |
| `IUserService` | `UserServiceImpl` | single owner of `identity.json`, vault-scoped identity and private-key access |
| `IOnboardingService` | `OnboardingServiceImpl` | owner bootstrap, seed restore, invitations and join |
| `ITrustStore` | `TrustStoreImpl` | trust decisions (TOFU, pinned) |

Also: `HlcServiceImpl` (`StorageClock` — HLC generation), `canonical_json` /
`strict_json` (canonical wire JSON), `per_vault_lock`. The sync v3
seal signs exact covered bytes (sync-security-v3 §4.2), so no NFC normalization
module exists in the signing path.

## View — `lib/view/`

Thin widgets. They read systems via `di<X>()` and subscribe with `watchValue`;
they call commands/handlers but never mutate entities directly.

- `lib/app/` — `main_app_widget.dart` (root), `app_shell.dart` (desktop sidebar
  shell vs mobile bottom-nav), `router.dart` (go_router, redirects between
  `/welcome` and `/editor` based on `currentVault`).
- `screens/` — `welcome`; `/editor` builds `AppShell` directly.
- `widgets/` — `icon_rail`, `content_panel` (+ `pages`/`settings`/`bookmarks`/
  `journal`), `editor_area`, and `editor/` (`PageEditorWidget`,
  `BlockEditorWidget`, `TextBlockRenderWidget`).

## Pointers to decisions & specs

Current decisions live in `docs/decisions/` (revise in place; archive replaced
decisions); behavior scenarios live in `docs/specs/`; technical contracts live in `docs/contracts/`
(RFC 2119, subject to explicit document status); product direction is in
`docs/product/vision.md`, and the roadmap is `docs/product/ROADMAP.md`. The full topic →
document index is [docs/README.md](README.md); agent instructions are in
[AGENTS.md](../AGENTS.md).
