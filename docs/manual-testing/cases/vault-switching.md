# Vault Switching — Manual Test Cases

Ordinary switching, vault isolation, pending synchronization, recent order, and
per-vault session restoration are covered in `integration/saved_restart_test.dart`.
Only the immediate post-create/post-restore timing case remains manual.

See [../README.md](../README.md) for independent profiles, `.sync` exchange, and
safety rules. Local `.noetec` state is never copied between independent devices.

## VLT-003. Switch immediately after creation or restore

**Suites:** B
**Priority:** P1
**Status:** **Blocked** pending the dedicated `restoreFromSeed` owner-trust fix.

Record this row as `Blocked` with reason `restoreFromSeed owner trust binding
pending dedicated fix`. Its restore precondition requires completed ONB-005.
Do not substitute invitation onboarding or mark the case `Not applicable` to
bypass that precondition.

**Goal:** Check that switching at the immediate post-create/post-restore boundary
preserves identity, local device state, and subsequent synchronization.

**Preconditions after ONB-005 is fixed:**

- Profile 1 can create `HotVault` and has another disposable vault available.
- Profile 2 has just completed ONB-005 with `Second Laptop` and has another
  vault available.

| Step | Action | Expected result |
|---|---|---|
| 1 | On Profile 1, create `HotVault` and immediately use Settings → `Open Another Vault` to open the other vault | Switching completes without errors or hangs; the other vault's own session opens |
| 2 | Return to `HotVault` from recent vaults | The `welcome` tab and owner bootstrap are intact. Settings shows Owner and Default Device, no `Your identity`, and a working `Show recovery seed` action |
| 3 | On Profile 2, immediately after ONB-005, switch to another vault and then return to the restored vault | The restored owner identity and session are preserved. `Second Laptop` has a fresh deviceId and the `this device` badge; no foreign writer state appears |
| 4 | Perform a two-way `.sync` exchange between the restored vault copies and wait for ingestion | Records still converge after the immediate switches |

**Pass criterion after the fix:** Immediate switching does not damage creation,
restored identity, independent device state, sessions, or synchronization.

**On failure:** Save redacted Settings screenshots, error text, timing, and
public device IDs. Do not copy local writer state between profiles.
