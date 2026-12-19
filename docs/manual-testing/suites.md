# Manual Suites A, B, and C

> Target JSON page v4 / sync v3 scenarios. Current implementation coverage is
> not asserted.

The suites are cumulative: **A ⊂ B ⊂ C**. The suite column indicates the first
suite that includes a case. For example, `B` means inclusion in B and C, while
`A` means inclusion in all three.

Read [README.md](README.md) before a run. Record results in a copy of
[report-template.md](report-template.md). The order allows prepared vaults and
profiles to be reused.

## Quick selection

- **A — 9 cases:** only rows marked `A`.
- **B — 27 cases:** rows marked `A` and `B`.
- **C — 29 cases:** all rows.

## Summary

| Area | A | B | C | Instruction file |
|---|---:|---:|---:|---|
| Vault and onboarding | 3 | 8 | 8 | [vault-and-onboarding.md](cases/vault-and-onboarding.md) |
| Identity and devices | 1 | 8 | 9 | [identity-and-devices.md](cases/identity-and-devices.md) |
| Editing | 3 | 6 | 6 | [editing-and-recovery.md](cases/editing-and-recovery.md) |
| Recovery | 1 | 1 | 2 | [editing-and-recovery.md](cases/editing-and-recovery.md) |
| Vault switching | 1 | 4 | 4 | [vault-switching.md](cases/vault-switching.md) |
| **Total** | **9** | **27** | **29** | |

## A — Smoke

REC-001 runs last because it terminates the app process.

| Order | ID | Name | Priority |
|---:|---|---|---|
| 1 | ONB-001 | Vault creation and owner bootstrap | P0 |
| 2 | ONB-004 | Show and copy recovery seed | P0 |
| 3 | IDN-001 | Rename device and empty name | P1 |
| 4 | EDT-001 | New Page and duplicate titles | P1 |
| 5 | EDT-002 | Editing, dirty dot, Ctrl+S, restart | P0 |
| 6 | EDT-003 | Rename and page identity | P1 |
| 7 | VLT-001 | Vault switching and isolation | P0 |
| 8 | ONB-003 | Recent/invalid vault and restart | P0 |
| 9 | REC-001 | Force kill and unsaved branch recovery | P0 |

Smoke passes only with 9/9 `Passed`.

## B — Acceptance

Includes all of A. Run the additional cases after a successful smoke run,
starting with single-profile cases and then moving to two-profile cases.

| ID | Name | Priority |
|---|---|---|
| ONB-002 | Empty and taken vault name | P2 |
| ONB-005 | Restore owner on a second device | P0 |
| ONB-006 | Incorrect seed length and invalid seed | P1 |
| ONB-007 | Seed from another vault | P1 |
| ONB-008 | Restore/join hidden when identity exists | P1 |
| IDN-002 | Invite → Join → Confirm | P0 |
| IDN-003 | Cancel invitation | P1 |
| IDN-004 | Malformed/tampered/other-vault invitation | P1 |
| IDN-005 | Malformed/mismatched join request | P1 |
| IDN-006 | Non-owner permissions and Show key/Hide key | P1 |
| IDN-007 | Revoke device | P0 |
| IDN-008 | Revoke user | P0 |
| EDT-004 | Tabs and session restoration | P1 |
| EDT-005 | Closing a dirty tab and branch recovery | P0 |
| EDT-008 | Clipboard, Enter, and selection | P2 |
| VLT-002 | Switching while sync is pending | P0 |
| VLT-003 | Switching immediately after restore | P1 |
| VLT-004 | Recent ordering and per-vault session | P1 |

## C — Full regression

Includes all of A and B. Run the additional cases on separate disposable copies.

| ID | Name | Priority |
|---|---|---|
| IDN-009 | Restore a revoked user | P1 |
| REC-006 | Repeated crash and save cycles | P1 |

## Recommended separate runs

If uninterrupted time is unavailable, B/C may be split by area. List each case
file separately in the report and do not declare the entire suite passed until
all its rows are complete.

1. **Core:** ONB + IDN + VLT.
2. **Editor:** EDT + REC.

Key rotation is absent from the tables: this suite does not cover that operation.
Automated tests are not replaced by the manual catalog.
