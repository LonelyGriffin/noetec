# Identity and Devices — Manual Test Cases

These are residual checks not covered by the automated suite. The functional
invitation cycle, malformed-input rejection, non-owner authorization, device and
user revocation, and revoked-user restore rejection are covered in
`integration/` and `test/`.

See [../README.md](../README.md) for independent profiles, `.sync` exchange, and
safety rules. Invitations and join requests contain temporary secrets: use the
real clipboard only between the two test profiles, clear it after transfer, and
never attach payloads or `.noetec/invitations.json` to reports.

Run the cases in this order on the same disposable copies:

1. IDN-002 establishes Alice and her accepted page.
2. IDN-006 runs while Alice and her device are active.
3. IDN-007 revokes Alice's device.
4. IDN-008 revokes Alice's user.

## IDN-002. Real-profile invitation and identity consistency

**Suites:** B
**Priority:** P0

**Covered automatically:** invitation creation, join, owner confirmation,
registry delivery, authorized participant save, and owner receipt of the page.
This manual case retains the real OS clipboard, independent OS profiles, and the
remaining UI/identity assertions.

**Preconditions:** Profile 1 has owner vault A. Profile 2 has independent,
identity-less vault B prepared according to README with A's current `.sync` and
only a corrected local `vault.json`.

| Step | Action | Expected result |
|---|---|---|
| 1 | On A, invite `Alice`; transfer the invitation to B through the real OS clipboard; join on B and copy the resulting join request | Real copy/paste works between the independent profiles without exposing payloads in evidence |
| 2 | After joining on B, inspect Settings before owner confirmation | `Your identity` has disappeared; `Devices` lists Alice's `Default Device` with the `this device` badge |
| 3 | Transfer the join request to A through the real clipboard and confirm it. Deliver A's confirmed `.sync/users.json` to B **before B saves** | B shows active Alice only after receiving A's signed authorization. Clear both clipboards |
| 4 | On B, create `alice-page`, enter and save `alice-edit`, then perform a two-way `.sync` exchange | A materializes the accepted page and edit. With the page open, compare its ID in both copies' `.noetec/session.json`: both contain the same `pageId` |

**Pass criterion:** The cycle works with real clipboard transfer and independent
OS profiles; the residual Settings assertions hold, authorization reaches B
before its first save, and both copies use the same page identity.

**Cleanup:** Keep both copies and Alice's accepted page for IDN-006–008. Never
attach payload screenshots or local invitation files.

## IDN-006. Participant key and device presentation

**Suites:** B
**Priority:** P1

**Covered automatically:** non-owner authorization restrictions, own-device
operations, seed access, and the owner-row Show/Hide key toggle.

**Preconditions:** Completed IDN-002 on Profile 2; Alice is active.

| Step | Action | Expected result |
|---|---|---|
| 1 | In Alice's own `Users` row, use `Show key` and then `Hide key` | Alice's own public key switches between full and truncated forms in both directions |
| 2 | Inspect Alice's `Devices` row | The local device has the `this device` badge |
| 3 | Inspect `Users` for pending invitations | There are no `<name> (invited)` rows on the non-owner profile |

**Pass criterion:** The participant's own key toggle, local-device badge, and
absence of owner-local pending invitations are correct.

## IDN-007. Device-revocation registry and history integrity

**Suites:** B
**Priority:** P0

**Covered automatically:** device tombstoning behavior, continued owner writes,
rejection of post-revoke records by the owner, and preservation of accepted
content. This case retains file-level and seed-stability checks.

**Preconditions:** Completed IDN-006. Alice's user and device are active, and
`alice-page` with `alice-edit` exists on A and B. The rules for `.sync`
registries and streams are defined by
[sync security development contract](https://github.com/LonelyGriffin/noetec-dev/blob/main/openspec/reference/sync-security.md)
§5, §7, and §9.

| Step | Action | Expected result |
|---|---|---|
| 1 | On B, note Alice's displayed recovery seed privately, then revoke her local device. Deliver B's updated registry to A before any post-revoke edit | `.sync/devices/<aliceUserId>.json` on B and then A has non-null `removedAt` for `aliceDeviceId`. Alice's user record remains active, and the displayed seed is unchanged. Never record the seed in evidence |
| 2 | Before a post-revoke edit, copy Alice's current segment files to `evidence/`. Make and save a local `post-revoke-edit` on B, then deliver B → A | Compare A's delivered source segments with the saved copies: A does not rewrite, truncate, or delete them while rejecting the unauthorized stream |
| 3 | Inspect previously accepted content on A and B | `alice-edit` remains present on both copies; revocation has not deleted accepted history |

**Pass criterion:** Device `removedAt` reaches both registries, the user seed and
record remain unchanged, delivered source segments stay intact, and accepted
history survives.

**Cleanup:** Keep both copies for IDN-008. Do not restore backups or delete
writer state.

## IDN-008. User-revocation registry and history integrity

**Suites:** B
**Priority:** P0

**Covered automatically:** user tombstoning, owner-revocation refusal, rejection
of new contributions, and preservation of accepted content. This case retains
file-level verification on both profiles.

**Preconditions:** Completed IDN-007. Alice's device is revoked, but her user
record is still active on A and B.

| Step | Action | Expected result |
|---|---|---|
| 1 | On A, revoke Alice in `Users` and inspect `.sync/users.json` | Alice's record has non-null `removedAt`; Owner is unchanged |
| 2 | Deliver A → B and inspect B's registry and UI | B accepts the owner-signed tombstone under its pinned owner key, shows Alice as `Revoked`, and preserves `alice-edit` |
| 3 | Copy Alice's current segment files to `evidence/`; make and save a local `alice-after-revoke` edit on B, deliver B → A, and compare A's source files | A rejects the new contribution without rewriting, truncating, or deleting the delivered source segments. Previously accepted `alice-edit` remains on both copies |

**Pass criterion:** The user tombstone is present and verified on both profiles,
new records are not accepted by A, source segments remain intact, and accepted
history survives.

**On failure for IDN-007/008:** Save redacted Settings screenshots, public
registry copies, sync failure source/reason, and segment comparisons. Never
attach seeds, secure-storage contents, writer state, or invitation payloads.
