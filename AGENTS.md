# Noetec

Project instructions for coding agents, independent of the tool or platform.

- Follow the GitHub contribution workflow and project conventions in
  [docs/CONTRIBUTING.md](docs/CONTRIBUTING.md).
- Preserve existing work. Do not discard unrelated changes or switch branches in
  a workspace used by another task. Use separate worktrees or clones for parallel
  changes when needed; an already isolated workspace is sufficient.
- Commit, push, open PRs, or publish releases only when requested. Do not merge
  PRs or push directly to `main`; the repository owner merges.
- Use `package:logging`, not `print()`, in production code. Use the project's
  reactive systems and notifiers rather than introducing a ViewModel layer.
- Run the checks applicable to the change, as described in CONTRIBUTING. Report
  what changed, what was checked, and anything that could not be verified.

## Pre-RC development contract

- Before the first release candidate, change internal protocols and formats in
  place with their requirements, documentation, tests, fixtures, vectors, and
  existing translations. Do not introduce numeric component versions, a
  component-version matrix, migration, downgrade, dual readers, legacy
  negotiation, or fallback for superseded development data.
- Required JSON wire/cache envelope markers are exactly `"v": "dev"`, not a
  wildcard. New writer/index SQLite databases use fixed `PRAGMA user_version = 0`
  plus complete structural validation of tables, ordered columns, constraints,
  indexes, and invariant rows.
- Invalid or unsupported input is rejected generically without source rewrites.
  Never delete or migrate irreplaceable writer state automatically; only the
  disposable derived index and caches may be discarded and rebuilt.
- Every merge-semantic change explicitly invalidates affected development caches,
  exercises the tested index deletion/rebuild path, and verifies cold/warm
  equivalence. `v: dev` plus identical declarations is not cross-build semantic
  proof.
- Release format markers, compatibility, migration, and downgrade policy require
  a separate owner decision before the first release candidate. Application
  semver and dependency/external-standard versions are separate from this rule.

## Where to look

- [Documentation index](docs/README.md): repository guides and links to the
  development repository. Accepted requirements govern their scope; drafts and
  code disagreements require review, not silently rewriting requirements to match
  code.
- [Noetec development repository](https://github.com/LonelyGriffin/noetec-dev):
  requirements, product direction, and shared planning.
- [Architecture](https://github.com/LonelyGriffin/noetec-dev/tree/main/docs/architecture/noetec):
  map of the current code and engineering conventions.
- [Contributing](docs/CONTRIBUTING.md): setup, commands, tests, and GitHub workflow.
- [Manual testing](docs/manual-testing/README.md): residual manual checks, suites,
  current blockers, and the run-report template.
- [Release process](docs/release-process.md): versions, changelog, tags, and releases.
