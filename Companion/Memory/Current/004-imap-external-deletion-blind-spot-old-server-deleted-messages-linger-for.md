<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "## IMAP external-deletion blind spot — old server-deleted messages linger foreve":

> **Current note (2026-11-20, #1062):** the date-based self-heal (`SyncEngineSelfHeal`, `selfHealRecentMessages`) is deleted. Missing IMAP mail is now found and loaded by UID by the catch-up (ADR-IOS-107, amendment of 2026-11-20), which feeds the same insert funnel; every self-heal mention below is history.

Added after the line beginning "- **Fix directions (mirrors TB's evidence-triggered design, not yet implemented)":

**2026-11-19 (#755): closed for CONDSTORE servers too.** A server with CONDSTORE and UIDPLUS (no QRESYNC)
now gets the change reader: an expunge below the listing window, even one that leaves HIGHESTMODSEQ
unchanged and in a partly loaded folder where no count difference shows, is found by the bookmark's
message count (owed removals) and a per-UID-proven removal check over a UID window
(`SyncConfig.imapChangeRemovalCheckWindow`); older rows get the armed catch-up. A server without
CONDSTORE or UIDPLUS keeps the ADR-IOS-051 count walk. ADR-IOS-111 amendment "CONDSTORE without QRESYNC".

The index row in `PROJECT_MEMORY.md` was edited too; it is restored to the manifest title, and its amended text, verbatim:

```text
| IMAP external-deletion blind spot — old server-deleted messages linger forever (audit 2026-07-02) ; CONDSTORE closed 2026-11-19 (#755) | [read in full](Companion/Memory/Current/004-imap-external-deletion-blind-spot-old-server-deleted-messages-linger-for.md) |
```
<!-- COMPANION-CURRENT-NOTE-END -->

## IMAP external-deletion blind spot — old server-deleted messages linger forever (audit 2026-07-02)

**STATUS: FIXED 2026-07-03 — ADR-IOS-051 (Phases 1+2 of the IMAP deletion reconcile (ADR-IOS-051)).** `SyncEngineDeletionReconcile.swift`: IDLE `.vanished` UIDs now drive targeted deletes (`SyncScheduler` → `handleVanishedUIDs`); a `localHeaderCount > STATUS messageCount` predicate (evaluated in `imapDeltaSync` per changed folder + at the end of `fullSync` per IMAP folder) triggers a chunked explicit-set `UID SEARCH` walk (`IMAPProvider.searchExistingUIDs(folder:uids:)`, chunks of `SyncConfig.deletionReconcileChunkSize`=500) that deletes local-not-on-server UIDs via the SAME stale-deletion protections + FTS-removal channel. UIDVALIDITY guard via new `folder.lastKnownUidValidity` (migration v63) — mismatch/unreported aborts the walk. Failed SEARCH chunk = delete nothing from it. Phase 3 (QRESYNC, O(changes)) remains documented-only. Audit findings below kept for reference. **Known caveat (post-implementation review 2026-07-03):** the UIDVALIDITY guard only protects walks AFTER the bootstrap — the folder's FIRST-ever walk pins whatever validity the server currently reports, so if UIDVALIDITY had reset at some earlier point, old-epoch rows below the sync window read as ghosts and get deleted. Those rows are already permanent zombies today (their UIDs are dead — unopenable, unfetchable), so removal is arguably cleanup, but sub-window history is NOT re-fetched by a completed backfill. Rare (Gmail effectively never resets; the walk only fires on count evidence); proper fix = capture UIDVALIDITY during normal sync SELECTs too, not just the walk. **Open UX follow-up (2026-07-03):** opening a message that was just deleted externally (before delta/reconcile removes the header) surfaces a generic "network error" from the body-fetch failure. Proper handling: map provider "gone" (Gmail API 404 / IMAP UID-vanished on a SUCCESSFUL lookup) to verified-permanently-gone -> show "message was deleted on the server" + remove header/FTS (the Data Integrity rule 1 404/410 exception applies). Generic network failures must NOT trigger this. **Hardening added 2026-07-03: deletion circuit breaker** — walk deletions are capped at the trigger's expected mismatch + `SyncConfig.deletionReconcileCapSlack`; a falsely-empty SEARCH response (the one single-source seam no unit test can cover) now aborts the walk before the offending chunk instead of wiping the folder. VANISHED (Phase 1) stays uncapped — server-named UIDs.

Code-verified audit (triggered by the TB FTS drift investigation, see `../tabmail-thunderbird/PROJECT_MEMORY.md` 2026-07-01/02). **Gmail/Exchange are SAFE; raw IMAP/iCloud is NOT.**

- **Gmail/Exchange:** provider deltas catch deletions of ANY age — Gmail `history.list` `messagesDeleted` (`SyncEngineDeltaSync.swift:89,106-134`), Graph `$delta` (`:444,458-483`); expired cursor → full sync fallback. No blind spot.
- **IMAP/iCloud blind spot (CONFIRMED):** stale detection (`selectStaleHeaders`, `SyncEngineFullSync.swift:459-480`) only covers the newest-`syncMessageLimit=50`-UID window per folder (full sync AND STATUS-gated delta both funnel into `runSyncMessages` limit=50). Backfill is insert-only (never deletes); `selfHealRecentMessages` is add-only + 90-day-bounded (`SyncEngineSelfHeal.swift:61,125-169`); the complete-knowledge branch only fires for folders <50 server msgs & ≤2000 local rows. So an old, already-bodied message deleted externally below the UID floor persists in GRDB+FTS indefinitely.
- **The drift evidence is captured and then DESTROYED:** `imapDeltaSync` sees `status.messageCount != folder.totalCount` (`SyncEngineDeltaSync.swift:738-744`), triggers only the windowed 50-msg sync, then OVERWRITES `folder.totalCount` with the server count (`:765-770`) — consuming the count-mismatch signal while the stale row survives. Change-detector, not reconciler.
- **IDLE `VANISHED`/`EXPUNGE` payloads are DISCARDED** — `SyncScheduler.swift:599-601` maps `.vanished(UIDSet)` to a generic `backgroundPoll`; the exact deleted UIDs the server hands us for free are thrown away.
- **SwiftMail fork already supports CONDSTORE/QRESYNC/HIGHESTMODSEQ/VANISHED** (STATUS `highestModificationSequence` when `.condStore`; `IdleHandler.swift:120-125`; `SearchCriteria.modSeq`) — the app uses NONE of it for content sync (`IMAPProvider.folderStatus` discards modseq, `IMAPProvider.swift:1528-1532`; `fetchHistory` returns nil `:1536-1540`). `HistoryDelta.swift:8-10`'s "IMAP MODSEQ" comment is aspirational.
- **FTS wiring is correct on every deletion path** (staleIds → `SearchIndex.removeMessages`, delta deletes, confirmed-gone, budget prune) — fixing GRDB reconciliation automatically fixes search.
- **Fix directions (mirrors TB's evidence-triggered design, not yet implemented):** (1) use the IDLE `.vanished` UIDSet for targeted deletes (free, library already delivers it); (2) treat the STATUS count mismatch that the windowed sync CAN'T explain as reconcile evidence → chunked full-folder UID SEARCH walk (backfill already has the chunked-UID-SEARCH primitive) diffed against local UIDs — integer set diff, bounded memory; (3) CONDSTORE `CHANGEDSINCE`/QRESYNC where advertised → O(changes). NEVER a date window (ADR-IOS-042).
