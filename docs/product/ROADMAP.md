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

Getting the app to a usable prototype for windows and android. Plan to test and use only yourself

- ✅ Foundation
  - ✅ Vault management — create/open new block-centric JSON v4 vaults
  - ✅ Block-based page model with stable block IDs
  - ✅ Vault-wide signed journal with durable unsaved-branch WAL and crash recovery
  - ✅ Local-first, offline-first operation
- 🔨 Basic editor functionality
  - ✅ Basic page/block editor — create, edit, and rename pages
  - ✅ Text editing — selection, clipboard, IME/keyboard/pointer input
  - 🔨 Editor block coverage and JSON v4 round-trip
    - ✅ Text paragraph
    - 🔨 Link
    - 🔜 Header
- 🔨 Basic sync & user system
  - ✅ Device and user identity with signed registries
  - 🔨 File-based sync engine — saved-state merge, verification, and recovery; hardening continues
  - 🔨 Manual conflict resolution — merge/resolution engine exists; visual resolution UX remains
  - 🔨 End-to-end sync hardening and verification
- ⏳ QoL & UI/UX 
  - ⏳ Rework the prototype UI into a polished, friendly interface
  - ⏳ Quality-of-life improvements — smoother editing, shortcuts, visual feedback
  - ⏳ User scope settings
  - ⏳ Onboarding and empty states for new users
- ⏳ Android adaptation 
  - ⏳ Adapt the app for Android (phones and tablets)
  - ⏳ Android e2e tests
- ⏳ Polishing and release
  - ⏳ Expand the integration test suite for the prototype scope
  - ⏳ Refactoring and polish app architecture
  - ⏳ Polish and stabilize the prototype behavior

## ✅ Storage redesign (page v4 / sync v3)

The core redesign is implemented end to end for new vaults. Hardening and daily-use
validation continue in the prototype phase above. Legacy vaults are not migrated.
See the [implementation history](../../STORAGE_REDESIGN_PLAN.md).

- ✅ Block-centric vault model and canonical JSON page projections
  - ✅ Strict JSON v4 codec with title + full-ID filenames; no legacy-vault migration
  - ✅ Global block placements, occurrences, and atomic cross-page transactions
- ✅ Vault-wide state-based synchronization
  - ✅ Field versions, explicit conflict resolutions, equivalent versions, and structural conflicts
  - ✅ Per-device segmented streams with one end seal per file
  - ✅ Irreplaceable local writer state, durable outbox, and partial-write recovery
- ✅ Content-addressed whole-file attachments
- ✅ Separate local writer-state and rebuildable SQLite-index databases
- ✅ End-to-end activation for new vaults only, without competing v2/v3 authorities

## ⏳ Expansion (beta version)

An app with rich functionality and full features. I'm planning to test it out with a small, close circle of people.

- ⏳ Full block editor and text-format interoperability
  - ⏳ Extend the editor to full block coverage, with Markdown import/export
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
- ✅ Core derived SQLite index and warm-restart cache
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

To create an app that fits a wide audience and different use cases.

- ⏳ Server-based sync — self-hosted or hosted durable replica and central services, with the same verified client-side merge
- ⏳ Teams, roles, and access control (requires server sync)
- ⏳ Peer-to-peer sync — devices synchronize directly
- ⏳ Real-time co-editing via CRDT
- ⏳ Plugins ecosystem

## ⏳ Public Documentation

The public-facing material that makes the app discoverable and usable.

- ⏳ Marketing website with feature showcases, setup variants and release notes
- ⏳ Comprehensive user manual and comprehensive video/visual guides
- ⏳ Interactive templates gallery and community-driven showcase
- ⏳ Self-hosting deployment guides and API/developer documentation

## ⏳ Cross platform adaptation

- ⏳ IOS
- ⏳ Linux
- ⏳ MacOS
