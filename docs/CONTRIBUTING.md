# Contributing

[**English**](CONTRIBUTING.md) · [Русский](CONTRIBUTING_RU.md)

Thanks for looking at Noetec! We welcome contributions of any size — a well-described
bug report is just as valuable as a polished feature. If you find something that
doesn't work as expected, the fastest way to help is to open an issue, even if you
never write a line of code.

By participating in this project, you agree to uphold our
[Code of Conduct](CODE_OF_CONDUCT.md). Please report unacceptable behavior to the
contact listed there.

## Report a bug

Open a GitHub issue with the
[bug report template](https://github.com/LonelyGriffin/noetec/issues/new?template=bug_report.yml).
The template asks for:

- **Steps to reproduce** — the shortest sequence that triggers the bug.
- **Expected vs. actual behavior.**
- **Environment** — OS and app version or commit, if known. Include Flutter/Dart
  SDK versions when running from source.

The more specific the report, the easier it is to fix. If the bug is a security
issue (the app handles cryptography and sync), do **not** open a public issue —
follow [SECURITY.md](SECURITY.md) instead.

## Contribute a change

Use the usual GitHub flow:

1. Check existing issues; discuss substantial changes before implementing them.
   Small fixes can go straight to a PR.
2. Create a branch from `main`, in a fork if needed. Use a descriptive name;
   no issue ID or naming scheme is required.
3. Make a focused change and run the applicable checks below.
4. Open a PR against `main` describing what changed, why, and how it was checked.
   Link related issues; use `Closes #42` when resolving a GitHub issue.
5. Address review feedback in the same branch. The repository owner reviews and
   merges PRs.

See the [architecture guide](https://github.com/LonelyGriffin/noetec-dev/tree/main/docs/architecture/noetec)
for the code map and [docs/README.md](README.md) for the documentation index.
Requirements and product planning live in the
[Noetec development repository](https://github.com/LonelyGriffin/noetec-dev). Planned
work and milestones are tracked in
[development repository Issues](https://github.com/LonelyGriffin/noetec-dev/issues) and
the [Noetec Project](https://github.com/users/LonelyGriffin/projects/1). Bug
reports and proposals can stay in this repository; they are triaged in the same
Project. The same contribution workflow applies to human and AI-assisted changes.

## Project conventions

- Follow the requirements and architectural rationale in the
  [Noetec development repository](https://github.com/LonelyGriffin/noetec-dev). Report
  a conflict between code and an accepted requirement instead of silently
  changing either one.
- Add appropriate tests for new or changed behavior. Unit/widget and non-UI
  scenario tests mirror `lib/` under `test/lib/` and run with `flutter test`.
  UI integration scenarios are grouped by workflow in `integration/` to
  reduce native app launches.
- No `print()` in production code — use `package:logging`.
- Update affected documentation when behavior, formats, or architectural decisions change.

### Pre-RC development contract

- Before the first release candidate, change internal protocols and formats in
  place. Update requirements, documentation, tests, fixtures, golden vectors, and
  existing translations in the same coherent change. Do not introduce numeric
  component versions or development migration, downgrade, dual-reader, legacy
  negotiation, or fallback paths.
- Where a JSON wire or cache envelope needs a marker, require exactly
  `"v": "dev"`. New writer/index SQLite databases use fixed
  `PRAGMA user_version = 0` together with complete structural validation rather
  than version-only confidence.
- Reject invalid or unsupported development input generically without modifying
  its source. Never automatically delete or migrate irreplaceable writer state;
  rebuild only disposable indexes and caches.
- Explicitly invalidate affected development caches whenever merge semantics
  change, even when declarations and `v: dev` remain identical. Exercise the
  tested index deletion/rebuild path and verify cold/warm equivalence. Identical
  declarations and marker are not proof of cross-build implementation semantics.
- Release format markers, compatibility, migration, and downgrade policy require
  a separate owner decision before RC. Application package semver, dependency
  versions, external standards, value-version identities, registry revisions,
  generations, and fixture IDs are not component-format versions.

## Checks

For code changes:

- Run `dart run scripts/lint.dart` and `flutter test`.
- Run relevant integration tests when the change affects user-facing workflows.
- For an affected user-facing flow, consult the
  [residual manual-testing catalog](manual-testing/README.md) and select the
  applicable cases from [suite A (2 cases) or suite B (8 cases)](manual-testing/suites.md).
  Run the applicable manual checks when the required environment is available and
  record the run with the [report template](manual-testing/report-template.md).
- **Current blockers:** ONB-005 and VLT-003 are `Blocked` pending the dedicated
  `restoreFromSeed` owner-trust fix. Suite A can pass 2/2; suite B cannot be
  reported `Passed` while either case remains blocked. Do not relabel them `Not
  applicable`.
- Describe any manual checks and anything you could not verify in the PR.

For documentation-only changes, code checks and tests are not required. Instead:

- Check accuracy, links, paths, and command examples. Do not run destructive or
  state-changing commands just to validate an example.
- Check the rendered Markdown, especially tables and code blocks.
- Update existing translations.
- Run `git diff --check` and describe your checks in the PR.

## Releasing

For user-visible changes, update `CHANGELOG.md` in the same PR.
Release mechanics are described in [release-process.md](release-process.md).

## Translations

Translations live next to the source document, with a language suffix added to
the filename, for example `README_RU.md`.

- When changing a document, update its existing translations in the same PR.
- At the start of each document, link to the available language versions,
  with the current language in bold.
- In translations, link to documents in the same language when available;
  otherwise, link to the source document.

## Set up the dev environment

Install a Flutter SDK whose bundled Dart version satisfies `environment.sdk` in
[pubspec.yaml](../pubspec.yaml).

```bash
git clone https://github.com/LonelyGriffin/noetec.git   # or your fork
cd noetec
flutter pub get
dart run scripts/setup_project.dart   # installs the git pre-commit hook
```

The pre-commit hook automatically runs project checks before a commit.

### Day-to-day commands

All commands run from the repo root.

| Command | Purpose |
|---|---|
| `dart run scripts/format.dart` | Apply the project's code formatting |
| `dart run scripts/lint.dart` | Run code quality checks |
| `flutter test` | Run the unit/widget test suite (`test/`) |
| `dart run scripts/run_integration_tests.dart` | Run integration tests (`integration/`) |

### Where to look

| You want to… | Read |
|---|---|
| Know what Noetec is and where it stands | [README.md](../README.md), [ROADMAP.md](https://github.com/LonelyGriffin/noetec-dev/blob/main/docs/product/ROADMAP.md) |
| Find where a piece of the system lives | [Architecture](https://github.com/LonelyGriffin/noetec-dev/tree/main/docs/architecture/noetec) |
| Find documentation, requirements, and architecture decisions | [docs/README.md](README.md) |
| Run residual manual checks or report a manual run | [Manual testing](manual-testing/README.md), [suites](manual-testing/suites.md), [report template](manual-testing/report-template.md) |
| Releasing, versioning, and `CHANGELOG.md` | [release-process.md](release-process.md) |
