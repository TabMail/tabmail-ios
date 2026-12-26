<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "exit, because it answers no question about any individual operation.":

**2026-11-12 amendment (owner ruling, GitHub #531): unsent draft saves are re-queued at the
boundary.** The owner reversed the 2026-09-06 "no draft sweeper or automatic re-admission" acceptance
above (kept as history). In the same transaction as the delete, the boundary admits a fresh
`.saveDraft` (`PendingOperation.draftSave`, shared with `queueDraftSave`) for every `Draft` whose
`serverPushStatus` is `NULL`/`dirty`/`pushing`, with a non-empty `instanceEpoch`, an existing account
and no owning `outboxMessage`. Selection reads `Draft` state only, never the retired rows, so decision
2 ("retire without decoding") is unchanged; every other action is still retired.
*Amended 2026-12-25 (#889):* an IMAP upload that landed without APPENDUID stored `NULL` and was therefore
uploaded again at every update; it stores `"unconfirmed"` now, which the boundary does not select.

**2026-11-14 amendment (owner ruling, GitHub #876): retired actions are read again.** The
2026-09-06 text relies on the boundary's full sync to restore the server's state; a folder the change
reader tracks gets no window listing (ADR-IOS-111), so that no longer holds there. In the same
transaction, before the delete, `SyncEngine.recheckRetiredActions` reads each retired row's raw
columns ONLY (account, folder path(s), kind, ids; no model decode) and, for every account holding a
change bookmark, puts the ids of a move or read/flag change on the re-read lists of the source folder
and (moves) the destination folder, whatever that folder's tracking or synced state (every listed
folder's list is read, and an explicit re-read answer applies whatever the window: ADR-IOS-111,
amendment 2026-11-14), within `SyncConfig.changeRecheckLimit` in a folder the catch-up checks (any
other folder keeps every id: ADR-IOS-111, same amendment, rule 3; *superseded same day:* "within
`SyncConfig.changeRecheckLimit`" for every folder); *superseded same day:* "when the change
reader reads that folder (the syncable set, `SyncEngine.isSyncable`, tracked or not; a window
listing's date-bounded stale sweep does not correct an older message)"
(overflow arms that folder's catch-up). A retired draft delete arms its folder's catch-up. A row this
release cannot decode arms its folder's catch-up, or its account's when the folder is unknown; it is
never skipped silently. User-label and replied/forwarded changes are not corrected (no repair path
writes them into a stored row; accepted in `IOS-ACTION-003`). Decision 2's "retire without decoding" is narrowed, not dropped: no row is re-sent, replayed
or interpreted, nothing about any operation is decided, and an undecodable row is never an error.
Accounts with no bookmark (IMAP today) are unchanged. Detail and the address reasoning:
`IOS-ACTION-003` ("Retired actions read again").

**2026-11-14 amendment (#903): user-label changes are read again.** Once #882 made the merge
replace a stored row's user labels, a retired `addUserLabel`/`removeUserLabel` lists its ids on its
source folder's re-read list like a read/flag change; the "not corrected" sentence above now holds
only for replied/forwarded marks. 2026-11-15 (#903): every retired id is kept, whatever
`SyncConfig.changeRecheckLimit`, and no catch-up is armed for them ("within
`SyncConfig.changeRecheckLimit` ... overflow arms that folder's catch-up" above is superseded); the
change passes drain the list (ADR-IOS-111 amendment 2026-11-15).

**2026-12-20 amendment (owner ruling, ios#1931): a retired move's rows go back to its source.** Before the
delete, the boundary reads its move rows (not cancelled) and retires each through
`AccountOperationExecutor.retireMoveWithoutResult`, the exit every move without a provider result takes. When the
source folder's `lastKnownUidValidity` still equals the move's `observedUidValidity` and no reset is pending, the
move's rows still in its destination go back to the source in the same write; otherwise the rows are left as
`deleteRetiringOperation` leaves them. This is the one UIDVALIDITY comparison the boundary makes, and it decides
only where a row is shown, never whether an action retires: every row is still retired. Each row is decoded on its
own; one this release cannot decode is skipped (the delete retires it and the recheck has armed its repair), so
decision 2 still holds: a previous release's row never throws out of `AppDatabase.init`. Why: a bare delete left
each moved row in the destination under its source key, where no IMAP listing repairs it.

<!-- COMPANION-CURRENT-NOTE-END -->
<!-- preserved-block-begin -->
## ADR-IOS-071: No Backward Compatibility for the Action Queue

**Date:** 2026-08-02

**Status:** Active. Owner constraints C1 and C6, frozen 2026-07-30; the blanket purge is
owner-authorized.

**Context.** Changing the durable action key (ADR-IOS-068) makes every pre-existing
`pendingOperation` row's payload uninterpretable under the new identity rule. The reference line's
answer was to retain and migrate those rows, because that line's policy was survival across identity
churn. v3's policy is not.

Owner: ***"no compat required. even fixes to action queue can simply drop old ops in 1.6.38 since
ops are short lived and not catastrophic when dropped."***

**Decision.**

1. **Nothing migrates old queue rows into a new shape.** There is no payload decoding, no shape
   migration, no legacy slot handling, no provider/runtime-mismatch fence and no pre-F1
   compatibility path.
2. **The one-time migration is a blanket, predicate-free purge** — `DELETE FROM pendingOperation`,
   landed as immutable migration **`v74_purgeLegacyPendingOperations`**. It removes every legacy row
   regardless of type, status, decodability or shape: queued, `inFlight`, cancelled, unknown,
   malformed, `.saveDraft` and `.deleteDraft`.
3. **`PendingOperation` owns no authored bytes.** It has no cascade into `Draft`, `Outbox`,
   `MessageBody` or attachment storage. Draft identity, body, recipients and attachments, and Outbox
   sends, live separately and remain byte-identical across the purge.
4. **The C6 boundary — do not over-apply this.**

   | Drop freely | Never drop — never-drop applies IN FULL |
   |---|---|
   | Every `PendingOperation` row, including `.saveDraft` / `.deleteDraft` | **Outbox / pending sends** — a dropped send means the user's mail silently never goes out |
   | | **Drafts / user-authored content** — identity, body, recipients and attachments |
   | | **Bodies, attachments, FTS content** — these are not queue state |

5. **No transitional RFC-only bypass.** A compatibility bypass for legacy RFC-shaped ops was
   proposed and **rejected**: C1/C6 require no legacy compatibility and C3 permits failing closed.
   During development an intermediate gate may drop every legacy RFC-shaped op; for release the
   admission gates and the native direct producers **co-land as one exact candidate** and neither
   half may ship alone.

**Rationale.** Action ops are short-lived and individually cheap to redo. Retaining them across an
identity change buys nothing and costs a decoder for shapes the new code cannot honour — a decoder
that is, by construction, the least-tested code in the queue. A one-statement purge has no failure
mode that a shape migration does not also have.

**Consequences.**

- **Accepted one-time upgrade loss**, recorded as `IOS-ACTION-001`: any op queued by a pre-v3 build
  and not yet drained at upgrade is gone. Sync reconciles the visible state.
- Dropping a `.saveDraft` loses only the **automatic server-push intention**. Sync does not recreate
  or upload it; the user explicitly saves again, which admits a fresh, safe operation. The local
  `Draft` row keeps the content.
- Dropping a `.deleteDraft` may leave a stale server draft that sync shows again. That is safer than
  retaining an obsolete destructive address; the user redoes the delete.
- Startup still independently runs Outbox reconciliation after the now-empty message queue, so
  queued / sending / sent-append recovery is unchanged.

**2026-09-06 amendment (owner-approved): the purge is no longer ONE-TIME — it is a standing
app-release boundary.** Everything above stands; what changes is decision 2's word *one-time*.
`AppDatabase.retirePreviousReleaseActionQueue` runs inside `AppDatabase.init`, on the raw
`DatabasePool`, before `AppDatabase.shared` is published, and on any change of installed release —
`CFBundleShortVersionString (CFBundleVersion)`, compared against the release recorded in
`appReleaseStamp` (migration **`v89_createAppReleaseStamp`**) — it performs the same predicate-free
`DELETE FROM pendingOperation`, sets `Account.lastFullSyncAt = NULL` on every account, and records
the new release, **all in one transaction**. Either all three commit or none does; a failure
propagates out of `init`, leaves initialization incomplete, and the next launch retries.

The rationale is decision 2's, generalised: the reason not to decode a previous build's rows is not
that v3 changed the key ONCE, it is that any release may change what an operation MEANS, and
deciding per row would require exactly the decoder this ADR refuses to write. A **missing** stamp is
a boundary (first adoption cannot know which release queued the rows it finds); an **unchanged**
release does **not** purge, so this is not a per-launch, per-foreground, per-login or per-retry
clear, and `recoverPreviousSessionResidue` is untouched.

`v74` remains what it always was — a frozen one-shot migration and the precedent for the PRINCIPLE
only. The C6 table above is unchanged and still binding: the boundary destroys queue state and
nothing else, and no draft sweeper or automatic re-admission is added to compensate. The recurring
cost is registered as `IOS-ACTION-003`, which amends `IOS-ACTION-001`'s "one-time" scope; the
lifecycle carve-out this operates under is stated in
`Companion/Rules/Active/never-drop-user-intention.md` (2026-09-06 amendment) — it is **not** a fifth
exit, because it answers no question about any individual operation.

**Relates:** ADR-IOS-068, ADR-IOS-069, ADR-IOS-070 (migration immutability precedent),
`KNOWN_ISSUES.md` (`IOS-ACTION-001`, `IOS-ACTION-003`), migrations
`v74_purgeLegacyPendingOperations` and `v89_createAppReleaseStamp`,
`Companion/Rules/Active/never-drop-user-intention.md`.

---

<!-- preserved-block-end -->
