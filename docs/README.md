# Documentation

| Layer | Purpose | Entry point |
|---|---|---|
| Behavior specifications | User-visible scenarios and acceptance criteria: what happens | [specs/](specs/README.md) |
| Technical contracts | Persistent formats, protocols, and compatibility rules | [contracts/](contracts/README.md) |
| Architecture decisions | Current choices, rationale, and tradeoffs | [decisions/](decisions/README.md) |
| Product direction | Product goals, future capabilities, and known unresolved work | [product/vision.md](product/vision.md), [roadmap](product/ROADMAP.md), [backlog](product/backlog/README.md) |
| Manual verification | Reproducible smoke, acceptance, and regression scenarios | [manual-testing/](manual-testing/README.md) |

[architecture.md](architecture.md) maps the current code and links to the
implemented storage model; it is not a substitute for a behavior specification or
technical contract. [release-process.md](release-process.md) describes the release
workflow.

Accepted requirements take precedence over code within their stated scope.
Draft proposals, examples, temporary notes, and product plans do not become
accepted requirements merely by being placed in `docs/`. Report conflicts and
resolve them explicitly; do not silently rewrite a contract to match code.
Implementation coverage is separate from document approval.

Large planning or technical-guide layers remain exceptions. Known unresolved work
that must stay visible is tracked in [the product backlog](product/backlog/README.md);
backlog entries do not become accepted requirements merely by being recorded.
Storage rollouts are explicit planning exceptions: the completed block-centric JSON and
sync redesign is recorded in [STORAGE_REDESIGN_PLAN.md](../STORAGE_REDESIGN_PLAN.md),
and the journal-only modular-monolith transition is in
[JOURNAL_ONLY_ENGINE_PLAN.md](../JOURNAL_ONLY_ENGINE_PLAN.md). Both are
non-normative implementation guidance, not replacements for ADR, contracts, or
specifications.

Superseded, rejected, and historical documents are moved to
[archive/](archive/README.md); they are not current target requirements.

## Community

- [Contributing](CONTRIBUTING.md) — setup, contribution workflow, and checks.
- [Code of conduct](CODE_OF_CONDUCT.md) — community standards and reporting violations.
- [Security](SECURITY.md) — confidential vulnerability reports.
- [Support](SUPPORT.md) — questions and help.

Translations live next to these documents; use the language links at the top.
The project overview, license, authors, changelog, and
[agent instructions](../AGENTS.md) remain in the repository root.
