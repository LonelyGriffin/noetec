# Noetec

[**English**](README.md) · [Русский](README_RU.md)

**A space for notes, knowledge, and plans.**

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Status: pre-alpha](https://img.shields.io/badge/status-pre--alpha-red.svg)](#project-status)

Noetec is an open-source note-taking app with a block editor. It helps you capture ideas, gather materials, and organize information. It works locally and does not require a constant internet connection.

## What you can do today

The current prototype provides the essentials for working with notes:

- create and open vaults;
- create, edit, and rename pages;
- work with text and individual blocks;
- use the app without a constant network connection.

## Where Noetec is headed

The goal is a convenient tool for everyday notes, a personal knowledge base, and collaborative work. Planned features include:

- a full-featured block editor;
- tasks, tags, and templates;
- search and links between notes;
- tables, calendars, boards, and other views;
- synchronization across devices;
- collaborative editing and access controls.

Your data should not be locked inside the app. Noetec stores saved notes in an open, documented, unencrypted signed journal and materializes pages from it without maintaining live page files. Built-in import/export and standalone verification/export tools are not implemented yet; they remain core product goals.

## Project status

Noetec is in pre-alpha. You can try the prototype, but it is not ready to be the sole home for important notes. Features, the interface, and data formats are still evolving.

Before the first release candidate, internal formats are mutable development
contracts changed in place. Use new disposable vaults: superseded development
vaults, invitations, and caches are invalid or unsupported rather than migrated
or treated as a legacy release. Required JSON markers are exactly `v: dev`;
writer/index SQLite schemas use fixed `user_version = 0` with full structural
validation. See the [release process](docs/release-process.md) for the separate
owner decision required for future release compatibility rules.

Feedback, bug reports, and suggestions are especially valuable at this stage. If the project interests you, try the prototype or follow its development.

## Running the prototype

A recent Flutter SDK is required to run Noetec locally:

```bash
flutter pub get
flutter run
```

Full environment setup is described in the [contributing guide](docs/CONTRIBUTING.md).

## Documentation

The [Noetec development repository](https://github.com/LonelyGriffin/noetec-dev)
is the official place for requirements, product planning, and architecture.

- [Roadmap](https://github.com/LonelyGriffin/noetec-dev/blob/main/docs/product/ROADMAP.md) — project direction and release goals.
- [Noetec Project](https://github.com/users/LonelyGriffin/projects/1) — live priorities and task status.
- [Contributing](docs/CONTRIBUTING.md) — setup, checks, and ways to contribute.
- [Support](docs/SUPPORT.md) — questions and feedback.
- [Architecture](https://github.com/LonelyGriffin/noetec-dev/tree/main/docs/architecture/noetec) — a guide to the project for developers.
- [Documentation index](docs/README.md) — repository guides and development repository links.

## License

Noetec is free and open-source software licensed under the [GNU Affero General Public License v3.0](LICENSE).
