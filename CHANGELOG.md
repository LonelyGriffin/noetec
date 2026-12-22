# Changelog

All notable changes to the Noetec project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

No release has been cut yet; see
[docs/release-process.md](docs/release-process.md).

## [Unreleased]

### Added

- Local-first vault management with a signed, segmented journal in `.sync`.
- Block-based page model with stable page and block IDs.
- Sync v3 transactions, unsaved-branch WAL, publication recovery, content-addressed attachments, and a rebuildable SQLite index.
- Basic page/block editor: create, edit, and rename pages.
- Text editing: selection, clipboard, and IME/keyboard/pointer input.
- Open-source onboarding docs: README, roadmap, and community files
  (Code of Conduct, security policy, support), plus GitHub issue and PR
  templates.
- `CHANGELOG.md` and a documented release/tag process
  ([docs/release-process.md](docs/release-process.md)).

### Changed

- Simplified the storage engine into focused publication, rotation, and page-catalog components.
- Clarified page, runtime, merge, and repository naming across the application.
- Removed unused packages and expanded formatting, analysis, and copyright checks across test and tooling sources.

### Fixed

- Preserve causal parent changes, required attachments, and unsaved editor branches across synchronization and crash recovery.
- Restore deleted blocks, block properties, content absence, hierarchy, and ordering correctly from the branch WAL.
- Flush pending work before closing a vault and keep stale saves from deleting newer unsaved edits.
- Apply keyboard, IME, and clipboard input to the intended page, including page switches during asynchronous operations.
- Open relocated vaults at their actual path and make session, device, and trust-state writes atomic.
