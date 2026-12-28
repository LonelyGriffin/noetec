# Manual Suites

The manual catalog contains only residual checks not covered by automated tests.
The suites are cumulative: **A ⊂ B**. The suite column indicates the first suite
that includes a case.

Read [README.md](README.md) before a run and record results in a copy of
[report-template.md](report-template.md).

## Quick selection

- **A — 2 cases:** the native creation boundary and a real OS force kill.
- **B — 8 cases:** all residual manual checks, including two blocked post-fix
  recovery scenarios.

## Known current blockers

Until the dedicated `restoreFromSeed` owner-trust fix lands, record these rows
as `Blocked` with reason `restoreFromSeed owner trust binding pending dedicated
fix`:

- **ONB-005** — owner restore, including successful restore after rejected
  attempts and hiding identity-setup controls;
- **VLT-003** — switching immediately after that restore.

Suite A can pass 2/2. Suite B cannot be reported `Passed` while either blocked
row remains. Never relabel a known blocker `Not applicable`.

## Summary

| Area | A | B | Instruction file |
|---|---:|---:|---|
| Vault and onboarding | 1 | 2 | [vault-and-onboarding.md](cases/vault-and-onboarding.md) |
| Identity and devices | 0 | 4 | [identity-and-devices.md](cases/identity-and-devices.md) |
| Recovery | 1 | 1 | [editing-and-recovery.md](cases/editing-and-recovery.md) |
| Vault switching | 0 | 1 | [vault-switching.md](cases/vault-switching.md) |
| **Total** | **2** | **8** | |

## A — Smoke

Run REC-001 last because it terminates the app process.

| Order | ID | Name | Priority |
|---:|---|---|---|
| 1 | ONB-001 | Native picker and vault-local data safety | P0 |
| 2 | REC-001 | Real force kill and unsaved-branch recovery | P0 |

Smoke passes only with 2/2 `Passed`.

## B — Residual acceptance

Includes both A cases. Run IDN cases in the listed order on the same prepared
copies.

| ID | Name | Priority |
|---|---|---|
| ONB-005 | Restore owner trust on a second device | P0, Blocked |
| IDN-002 | Real-profile invitation and identity consistency | P0 |
| IDN-006 | Participant key and device presentation | P1 |
| IDN-007 | Device-revocation registry and history integrity | P0 |
| IDN-008 | User-revocation registry and history integrity | P0 |
| VLT-003 | Switch immediately after creation or restore | P1, Blocked |

The storage profiling guide is a separate automated measurement procedure in
[storage-performance-and-delivery.md](cases/storage-performance-and-delivery.md),
not a manual suite.
