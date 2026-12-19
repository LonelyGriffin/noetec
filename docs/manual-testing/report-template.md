# Noetec Manual Run Report

> Copy this file to `runs/YYYY-MM-DD-<suite>-<build>.md`. Fill it in during the
> run. Do not include seeds, private keys, invitation/join payloads, or secure
> storage contents in the report.

## Build and environment

| Field | Value |
|---|---|
| Date and time zone | |
| Tester | |
| Suite / area | A / B / C / individual case file |
| Commit or working-copy description | |
| Launch method | `flutter run` / Release / other |
| OS and version | |
| Device A | OS, OS profile, device name in Noetec |
| Device B | OS, OS profile, device name in Noetec / not used |
| Device C | OS, OS profile, device name in Noetec / not used |
| Topology | One user / owner + invited user / mixed |
| `.sync` transport | File manager / `robocopy` / other |
| Environment notes | |

## Summary

| Status | Count |
|---|---:|
| Passed | |
| Failed | |
| Blocked | |
| Not run | |
| Not applicable | |
| **Total** | |

**Overall suite status:** Passed / Failed / Blocked / Incomplete
**Total time:**
**Defect links:**

## Case results

Add a row for every ID in the selected composition in [suites.md](suites.md).
Fill in one row as an example, then copy it for the others.

| ID | Status | Last successful step / actual result | Defect | Evidence |
|---|---|---|---|---|
| Example: ONB-001 | Passed | All steps completed | — | `evidence/ONB-001/` |
| | Not run | | | |

## Defects and deviations

### DEF-001. Short title

- **Case and step:**
- **Severity:** blocker / critical / major / minor
- **Environment:**
- **Actual result:**
- **Expected result:**
- **Steps to reproduce:**
- **Reproducibility:** always / sometimes / once
- **Evidence:** screenshots, logs, copies of corrupted test files
- **Workaround:**
- **Issue link:**

## Blocked / Not applicable

| ID | Status | Reason | What is needed to run |
|---|---|---|---|
| | | | |

## Observations without a defect

Record ambiguous UX, slow operations, and environment differences that do not
violate the expected result but matter for the next run.

## Completion

- [ ] Every row in the selected suite has a status.
- [ ] No `Failed`, `Blocked`, or `Not run` results are hidden in interim notes.
- [ ] Every `Failed` result includes evidence and the actual result.
- [ ] Secrets and recovery seeds have been removed from the report and
  attachments.
- [ ] Apps are closed; test vaults and temporary payloads have been handled
  according to the cleanup rules.
