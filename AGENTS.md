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
