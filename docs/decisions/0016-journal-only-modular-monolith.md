# 0016: Journal-Only Storage and a Modular Monolith

## Context

The signed journal is already authoritative for saved data, but live JSON page
projections add a second file lifecycle: path-based sessions and rename, external
source validation, projection backups, and a recovery stage after merge/index.
These files do not provide ordinary external editing, yet damage to them can block
the main save pipeline.

The application runtime also combines storage orchestration with application
lifecycle and Flutter-facing notifiers. Independent verification, future CLI/MCP
clients, and server-side reuse need a module that can read and write a vault without
widget dependencies. A separate published package would add versioning and public
API costs before an independent consumer exists.

## Decision

Make the verified journal the only source of saved document state. Remove live
`pages/*.noetec.json` projections and the page v4 file codec. Pages remain domain
objects materialized from merge state; the catalog comes from current state or the
derived index. Page identity, sessions, references, and rename use stable page IDs,
not file paths. Old vaults and sessions are not migrated.

A completed local save follows this durable chain:

```text
outbox + own head → required blobs → journal → merge + index → complete
```

Keep read and write entry points inside the existing package as a modular monolith.
The storage module does not import Flutter, widgets, or application notifiers.
The application adapter converts its events into the existing reactive UI state.
Do not create a second orchestration path or a separate package during this
transition.

Read-only opening takes an explicit trust anchor and has no side effects: it does
not require a local device identity, create writer state or directories, publish
transactions, start a watcher, or modify the vault. Writer opening owns storage
lifecycle, saves, sync rounds, conflict resolution, and recovery.

Transaction, seal, registry, CAS, merge, tombstone, unsaved-branch, and stream
frontier semantics remain unchanged. The local writer-state schema may change
without migration to remove the projection stage. Cold replay and validated warm
cache behavior remain equivalent.

Import, export, CLI, MCP, server/P2P transports, live collaboration, and checkpoints
are separate future work. Windows is the verification platform for this rollout.
Android, macOS, and iOS remain architectural targets, not platforms claimed as
verified by this decision's implementation.

## Status

Implemented for new vaults and verified on Windows. M0 and M1 were confirmed
manually. M2 was accepted through the automated integration/unit coverage, with a
real force-kill recovery check confirmed manually. The implementation record and
verification details are in
[JOURNAL_ONLY_ENGINE_PLAN.md](../../JOURNAL_ONLY_ENGINE_PLAN.md).

## Consequences

- There is one saved-state authority and no external-projection recovery path.
- Save completion no longer depends on writing readable page files.
- Cold and warm restarts materialize pages directly for the editor and catalog.
- Independent tools can use the same module without running the Flutter UI.
- Ordinary external editing and live third-party file workflows are removed.
- Until independent export exists, practical non-application access is limited to
  the open journal format and the reference implementation.
- Future platform adapters must address concrete OS constraints without changing
  deterministic protocol results.

## Alternatives considered

- **Keep mandatory JSON projections** — preserves inspection but retains path-based
  identity, external-source handling, and an unnecessary durable save stage.
- **Optional one-way projection mirror** — possible future integration, but not part
  of the core engine or this rollout.
- **Extract a separate Dart package now** — premature versioning and dependency
  isolation before an independent consumer requires it.
- **Build import/export first** — deferred for the personal pre-alpha; independent
  verification/export remains important before broader public use.
- **Use shared SQLite as document authority** — rejected with the current sync
  design; the signed journal remains authoritative and SQLite remains local state
  or a rebuildable cache.
