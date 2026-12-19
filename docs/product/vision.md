# Product Vision

A personal notes, task management, and team collaboration application — open-source at its core.

## Why

Build the dream note-taking tool: one that combines the openness and durability of plain files with the polish and friendliness of modern block editors. Make it free and open-source, with an optional paid hosted service for those who want a turnkey experience.

## Pillars

### File-based storage

All notes, tasks, and calendars live in readable plain-text JSON page projections that users own. Noetec hides technical structure behind a friendly block editor, while the files remain available for inspection, diff, import, export, and recovery. Markdown and other text formats are supported through import/export rather than competing authoritative snapshots. Your data is never locked in.

### Local-first

Fully functional offline. The network is an enhancement, never a requirement.

### Flexible synchronization

Three sync strategies, giving users freedom over how and where their data lives:

- **File-based sync** — synchronize only the vault's `.sync` directory with any external tool (Git, Dropbox, etc.). Local metadata and readable page projections are not transported; pages are rebuilt from signed history. Simple, cheap, no server required; supports a reduced feature set (no roles or access control).
- **Server-based sync** — a server holds a durable replica and provides services that require central coordination, while clients apply the same verified merge rules. Available self-hosted or as a hosted service.
- **P2P sync** — devices synchronize directly; a server may orchestrate connections but stores no data. Available self-hosted or as a hosted service.

### Change history with smart conflict resolution

Saved history is recorded for blocks and atomic operations across pages, with diffs and authorship. A per-file history view is a projection of that history. Users work with a familiar saved/unsaved model; synchronization exchanges saved states. On conflict, the user resolves it in place in a visual editor. There are no branches to manage.

### Block-based structure

Every note is a tree of typed blocks, and a page itself is a root block in the vault-wide tree:

- **Block references** — links can point at a specific block, not just a note.
- **Globally unique blocks** — moving a block between notes updates its references automatically without changing its identity.
- **Occurrences** — reference and query blocks can render a block elsewhere without giving it another structural parent.
- **Meta-properties** — every block carries technical properties (ID, modification date) and optional semantic ones (status, start/end dates, deadline), plus user-defined custom properties.
- **Templates** — reusable note and block templates.
- **Task block** — a native block for task management.
- **Query block** — filtered, live views of blocks (e.g. all blocks with status `doing` as a list).

Views: outliner list, table, kanban board, timeline, calendar. Filters: by meta-properties, tags, or text patterns.

### Backlinks

Notes show the blocks that reference them.

### Smart search

Fast, flexible search across everything.

### Document and board modes

A note can be viewed as a linear document or as a freeform spatial board — the same content, two ways of working. Placement belongs to the board context, so different views need not share coordinates.

### Built-in calendar

A native calendar that renders blocks by their date meta-properties and lets users create notes directly from it.

### Roles, teams, and access control

Authors can organize into teams, assign roles, and control access to notes (requires server-based sync).

### Mobile

Phones and tablets are first-class citizens with an adapted interface.

### Collaborative editing

Real-time co-editing sessions on top of the change-history model: participants start from saved versions, see each other's cursors, and merge edits live via CRDT without appending live edits to saved history. The session's output lands as an unsaved change based on those original versions and is later saved as one or more ordinary transactions.
