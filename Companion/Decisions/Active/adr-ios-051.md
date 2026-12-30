<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Where the body below reads:

> - **Phase 3 (documented only, not implemented):** the SwiftMail fork already supports CONDSTORE/HIGHESTMODSEQ/VANISHED; a future O(changes) path can ENABLE QRESYNC where advertised, SELECT with QRESYNC params, and consume `VANISHED (EARLIER)`. Phases 1+2 close the correctness hole without it.

it now reads:

- **Phase 3 implemented 2026-11-15 (#751, ADR-IOS-111 amendment "the IMAP reader"):** QRESYNC reading per folder; a tracked folder's removals arrive as VANISHED and the count walk skips it; the walk is reached through `EmailProvider.presentIds` (no provider cast) for untracked folders. Original text: **Phase 3 (documented only, not implemented):** the SwiftMail fork already supports CONDSTORE/HIGHESTMODSEQ/VANISHED; a future O(changes) path can ENABLE QRESYNC where advertised, SELECT with QRESYNC params, and consume `VANISHED (EARLIER)`. Phases 1+2 close the correctness hole without it.

Added after the line beginning "---":

- **Phase 2's count (2026-11-18, #755, ADR-IOS-111 amendment "one writer of folder counters"):** the server count phase 2 compares against is only the count reported by the folder's own window listing in the same pass, never a STATUS count. A folder not listed in the pass, or whose listing proved no count, gets no phase 2 that pass; an unfinished phase 2 keeps the folder's listing due.
- **Phase 2 beside a download (2026-12-30, #2374, ADR-IOS-111 amendment of that date):** while a download holds an untracked folder's own connection, the walk's search runs on the change connection. What it may delete is decided as before.
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-051: Evidence-Triggered IMAP External-Deletion Reconcile (VANISHED + Count-Mismatch UID Walk)

> **Current note (2026-11-10), correcting the Context below.** "Gmail/Exchange are immune — provider
> deltas carry deletions of any age" holds only while the delta cursor is valid. A Gmail history that
> expires (404) or is too long for one delta, or a full-sync capture that replaces a cursor the pass's
> delta did not reach, loses the changes in that gap, deletions and moves of older mail included.
> Gmail now catches those up through ADR-IOS-107 decision 8 (the delta-cursor lapse marks every
> folder's catch-up state, and each folder is listed again, newest first, as soon as its listing in
> progress completes; a large folder's listing spans many full syncs). *Corrected 2026-11-11, was:*
> "the delta-cursor lapse clears every folder's catch-up state, so the next full sync lists every
> folder in full". Exchange has the same
> exposure and still uses the seam's do-nothing default. The original text below is kept as written.
>
> **Amended 2026-11-12 (ADR-IOS-111, Outlook amendment).** Exchange's exposure is narrower: each synced
> Outlook folder now reads its own Graph message delta, which reports deletions and moves of any age while
> the folder's link is valid, and no full sync replaces that link. A refused link, or a folder whose reads
> keep failing past `SyncConfig.changeReadFailureLapseSeconds`, starts that folder's baseline again, and a
> change to older mail in that gap is still lost until Outlook's own catch-up exists (it still uses the
> seam's do-nothing default). The sentence above is kept as written.
>
> **Amended 2026-11-13 (ADR-IOS-107, Outlook amendment).** Exchange now has its own catch-up
> (`ExchangeProvider.catchUp`): once a folder tracks, its first listing, a listing after each lapse and
> one after its backfill walk completes remove rows proven gone and load missing mail. The apply skips
> a read or flag update for a message whose user action completed at or after the read began (an
> in-memory log, kept one hour), and a read older than that applies no read or flag update. "Still uses
> the seam's do-nothing default" above is superseded and kept as written. *Later the same day:* the
> direct load's insert follows the same rule, so a message the user moved out after the read began is
> not put back, and an over-age read inserts no load (ADR-IOS-107, "Loads too").

**Context:** The 2026-07-02 audit (PROJECT_MEMORY "IMAP external-deletion blind spot") confirmed that raw-IMAP/iCloud accounts never remove an externally-deleted message once it falls below the newest-`syncMessageLimit`(=50)-UID stale window: `selectStaleHeaders` is windowed, backfill is insert-only, `selfHealRecentMessages` is add-only, and the complete-knowledge branch is capped to tiny folders. Ghost rows persisted in GRDB + FTS + search indefinitely (Gmail/Exchange are immune — provider deltas carry deletions of any age). Two free signals were being wasted: `imapDeltaSync` observed `status.messageCount != folder.totalCount` but only ran the windowed sync and then OVERWROTE `totalCount` (evidence consumed, ghost survived), and IDLE `VANISHED(UIDSet)` — the server literally naming the deleted UIDs — was discarded into a generic poll.

**Decision:** Two evidence-triggered mechanisms (`SyncEngineDeletionReconcile.swift`), no periodic jobs, work proportional to drift, UID everywhere (never date — ADR-IOS-042):

1. **Phase 1 — consume IDLE `VANISHED`:** `SyncScheduler` maps `.vanished(uidSet)` → `SyncEngine.handleVanishedUIDs` (targeted deletes on the IDLE-monitored INBOX) and still runs the generic poll. `.expunge` carries SEQUENCE numbers, not UIDs — cannot be mapped safely; it remains a generic poll trigger.
2. **Phase 2 — count-mismatch reconcile walk:** For IMAP folders, local GRDB is a partial mirror (optimistic local deletes only LOWER local count), so **`localHeaderCount > server messageCount` proves ghosts exist** (`local < server` is backfill-normal). The predicate (`shouldReconcileDeletions`, tolerance `SyncConfig.deletionReconcileCountTolerance`=0) is evaluated (a) in `imapDeltaSync` after a changed folder's windowed pass, against the LIVE local count vs the just-fetched STATUS count (the `totalCount` overwrite is kept — the trigger no longer depends on it), and (b) per IMAP folder at the end of `fullSync` (catches ghosts when STATUS-change gating skips delta). The walk iterates the LOCAL UID set ascending in chunks of `deletionReconcileChunkSize`(=500), issues explicit-set `UID SEARCH UID <set>` per chunk (`IMAPProvider.searchExistingUIDs(folder:uids:)` — response can only name queried UIDs, far below the 1MB NIO buffer), deletes `chunkLocalUIDs − serverFound` per chunk, and yields between chunks (work-queue `.headerFetch` priority, per-chunk pool checkout — backfill etiquette). No persisted walk progress: the evidence is durable/recomputable, an interrupted walk re-triggers, per-chunk deletion shrinks the mismatch monotonically.
3. **Safety invariants:** a thrown SEARCH chunk deletes NOTHING from that chunk (connection/SELECT errors abort the walk; other errors skip the chunk). **UIDVALIDITY guard:** `folder.lastKnownUidValidity` (new nullable column, migration `v63`) is bootstrapped by the walk's first SELECT; any later mismatch — or an unreported (0) value — ABORTS without persisting (a changed UIDVALIDITY invalidates every local UID; the UID-remap/resync machinery owns that case). A failed DB write aborts (abandon-on-suspend, ADR-IOS-046).
4. **One deletion path:** every deletion (Phase 1 + Phase 2) flows through `deleteServerConfirmedDeletions` → `deleteConfirmedGhostHeaders`, which applies the SAME protections as the windowed stale flow (pending ops targeting the folder as source OR destination, recently-completed ops, in-flight outbox sends in Sent) and the SAME FTS-removal channel (`removeHeadersFromFTS`) + unread recount. Protected rows survive; remote-wins is settled by the existing drain conflict handling and the evidence re-fires after the queue drains.

**Rejected alternatives:** periodic full-folder scans (cost without evidence; violates the no-periodic-jobs goal); per-row `verifiedAt` columns (persistent state to maintain — the COUNT-vs-STATUS predicate is recomputable for free); any date-windowed sweep (ADR-IOS-042 — UID and date are decorrelated; this class already caused multi-month data loss); mapping `.expunge` sequence numbers to UIDs (requires a perfect local sequence mirror we don't keep — unsafe).

**Consequences:**
- Walk cost is paid only on provable drift: O(localCount / 500) SEARCHes per triggered folder, serial, background-priority.
- `.expunge`-only servers (no CONDSTORE/QRESYNC) get no targeted deletes from IDLE; the Phase 2 predicate still catches the drift on the next delta/full sync.
- A folder whose UIDVALIDITY changed keeps its (now-dangling) sub-window rows — status-quo blind-spot behavior, never mass-deletion; the walk stays disabled for that folder until the stored value is reconciled (future work alongside Phase 3).
- **Phase 3 (documented only, not implemented):** the SwiftMail fork already supports CONDSTORE/HIGHESTMODSEQ/VANISHED; a future O(changes) path can ENABLE QRESYNC where advertised, SELECT with QRESYNC params, and consume `VANISHED (EARLIER)`. Phases 1+2 close the correctness hole without it.
- **Deletion circuit breaker (hardening, added same day):** the walk's per-ghost proof is a single source — the SEARCH response — so a response that ever parsed as falsely EMPTY (server quirk, protocol regression) would read entire chunks as ghosts. The walk therefore caps cumulative deletions at the trigger's expected mismatch (`localCount − serverCount`) + `SyncConfig.deletionReconcileCapSlack`, aborting BEFORE the offending chunk. Worst case becomes "walk aborted, logged" instead of "folder wiped"; legitimate excess deletions re-derive a higher cap from fresh counts next sync. Phase 1 (VANISHED) is uncapped by design — the server explicitly names those UIDs.

**Tests:** `SyncEngineDeletionReconcileTests` — trigger predicate (tolerance boundaries, backfill-normal direction), ghost selection (subset/superset/empty/all-gone), chunk planner (exact multiple/remainder/empty/sorting), walk semantics via injected effects (failed-chunk-skips-deletes, connection-error abort, stored-validity mismatch abort without persist, mid-walk validity-change abort, bootstrap persist-once, validity-0 abort, persist/delete failure aborts, deletion-cap: within-cap proceeds / exceeding chunk aborts undeleted / first-chunk-over-cap deletes nothing / exact boundary allowed), shared deletion path on in-memory GRDB (exact-UID deletes, unknown-UID no-ops, pending-op source+destination protection, recently-completed protection, outbox Sent protection, unrelated-op non-protection), v63 column round-trip.

**Relates:** ADR-IOS-042 (UID not date), ADR-IOS-014 (connection pool / per-batch checkout etiquette), ADR-IOS-041/046 (suspension / abandon-on-suspend), PROJECT_MEMORY "IMAP external-deletion blind spot", the Thunderbird add-on's folder-set reconcile (its counterpart).

---
