/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import UIKit

// MARK: - Backfill Profile (Power-Aware)
// Determines how aggressively backfill runs based on device state.
// Four tiers:
//   .low        — thermal throttling (serious/critical). Minimal resource usage.
//   .normal     — on battery, default. Moderate progress, reasonable drain.
//   .aggressive — plugged in (automatic). Full throughput, UI stays responsive.
//   .turbo      — user-triggered fast sync. Maximum throughput, UI may lag.
// Low Power Mode and battery < 20% pause backfill entirely (not a profile tier).
enum BackfillProfile {
    case low
    case normal
    case aggressive
    case turbo

    /// Backfill fetch+insert chunk size.
    var backfillChunkSize: Int {
        switch self {
        case .low: return 200
        case .normal: return 500
        case .aggressive: return 1000
        case .turbo: return 1000
        }
    }

    /// IMAP provider: how many UIDs to FETCH per batch within a single lock acquisition.
    /// .turbo uses large batches — lock holds ~2-4s, user actions may queue briefly.
    var imapFetchBatchSize: Int {
        switch self {
        case .low: return 50
        case .normal: return 100
        case .aggressive: return 200
        case .turbo: return 500
        }
    }

    /// Delay between IMAP FETCH batches within one header fetch (seconds).
    var imapInterBatchDelay: TimeInterval {
        switch self {
        case .low: return 1.0
        case .normal: return 0.5
        case .aggressive: return 0.1
        case .turbo: return 0
        }
    }

    /// Gmail header fetch concurrency — how many API calls run in parallel.
    /// Gmail API rate limit is 250 qps per user, so even turbo stays well within limits.
    var gmailHeaderConcurrency: Int {
        switch self {
        case .low: return 2
        case .normal: return 5
        case .aggressive: return 10
        case .turbo: return 20
        }
    }

    /// Delay between folders in performBackfill (seconds).
    var interFolderDelay: TimeInterval {
        switch self {
        case .low: return 1.0
        case .normal: return 0.5
        case .aggressive: return 0.2
        case .turbo: return 0
        }
    }

    /// Sleep between backfill cycles when work was done (seconds).
    var interCycleActiveDelay: TimeInterval {
        switch self {
        case .low: return 10
        case .normal: return 3
        case .aggressive: return 0.5
        case .turbo: return 0
        }
    }

    /// Sleep between backfill cycles when no work was done (seconds).
    var interCycleIdleDelay: TimeInterval {
        switch self {
        case .low: return 60
        case .normal: return 30
        case .aggressive: return 10
        case .turbo: return 3
        }
    }

    /// Body fetch chunk — how many bodies to index per backfill cycle.
    /// Larger chunks amortize connection setup and enable more pipeline stages.
    var bodyFetchChunkSize: Int {
        switch self {
        case .low: return 10
        case .normal: return 50
        case .aggressive: return 500
        case .turbo: return 500
        }
    }

    /// IMAP FTS body fetch: how many messages per lock acquisition.
    /// Each message needs ~1-2 text-part FETCH commands (~100ms RTT each).
    /// .turbo uses large batches (~5-10s lock hold) — user actions queue behind.
    var imapBodyFetchBatchSize: Int {
        switch self {
        case .low: return 5
        case .normal: return 10
        case .aggressive: return 20
        case .turbo: return 50
        }
    }

    /// Parallel IMAP connections for FTS body fetching.
    /// Each connection is independent (no serial lock needed).
    /// These are upper bounds — the server's actual limit (parsed from
    /// mail_max_userip_connections=N on rejection) is the real constraint.
    var imapBodyConcurrency: Int {
        switch self {
        case .low: return 1
        case .normal: return 4
        case .aggressive: return 10
        case .turbo: return 30
        }
    }

    /// Concurrent body fetches requested of an HTTP provider in backfill and FTS indexing.
    /// Gmail: 250 quota units/sec, messages.get = 5 units → ~50 req/sec max.
    /// At ~200ms RTT, 25 concurrent ≈ 125 req/sec peak — within limit with margin.
    /// The width is a ceiling: a provider whose service limits concurrency serves
    /// the request narrower, inside the provider (ADR-IOS-103).
    var gmailBodyConcurrency: Int {
        switch self {
        case .low: return 3
        case .normal: return 10
        case .aggressive: return 20
        case .turbo: return 25
        }
    }
    /// Query the current backfill profile from device state.
    /// Standalone — no SyncEngine dependency. Safe to call from any actor.
    @MainActor
    static func current() -> BackfillProfile {
        let isFastSync = AccountManagerState.shared.fastSyncModeActive
        if isFastSync { return .turbo }
        let isOnPower = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        let isThermallyThrottled = ProcessInfo.processInfo.thermalState == .critical || ProcessInfo.processInfo.thermalState == .serious
        if isOnPower && !isThermallyThrottled { return .aggressive }
        if isThermallyThrottled { return .low }
        return .normal
    }
}

// MARK: - Sync Configuration
// All memory-bounding chunk sizes in one place.
// Every batch/pagination loop MUST use these — never hardcode numeric limits.
enum SyncConfig {
    /// How many messages to fetch per folder during sync (fullSync, deltaSync, on-demand).
    static let syncMessageLimit = 50
    /// Fix B task 4: force a DEEP (never-skip) full sync of a non-inbox CONDSTORE folder
    /// every Nth full sync, even when HIGHESTMODSEQ says nothing changed — the ADR-IOS-009
    /// self-healing net against a buggy server modseq. With full sync ~every 10 min, 6 ≈
    /// hourly. Inbox is never skipped regardless.
    static let fullSyncDeepEveryN = 6
    /// Upper bound on local rows for the "complete-knowledge" stale-detection path
    /// (`runSyncMessages`, the `coverage.spansEntireFolder` branch). When the SERVER
    /// proves the fetch spanned the whole folder we may stale-delete any local row not
    /// in the remote set. That is only BOUNDED when the LOCAL side is also small —
    /// concluding "complete" on a huge folder would load the whole thing into the
    /// writer — so above this count we fall through to the windowed slice instead
    /// (which can't conclude anything outside its floor). Generous on purpose; only
    /// pathologically large folders (Gmail All Mail / big Archives) trip it.
    /// The windowed IMAP slice loads at most this many rows too, newest UID first, so a
    /// window reaching UIDNEXT - 1 after a mass deletion elsewhere stays bounded (#1184).
    ///
    /// 🚨 **This is a MEMORY bound, and it was never the safety bound.** The branch it
    /// gates used to trip on `messages.count < syncMessageLimit` — a count taken AFTER
    /// the provider's `compactMap` — so one unparseable record in a full window made a
    /// 900-message folder look complete and stale-deleted ~851 rows, well under this
    /// 2000-row ceiling. The safety property now comes from `FetchCoverage`, which the
    /// provider derives from the server's own EXISTS / page size. Do not re-introduce
    /// a survivor-count test here or at the branch, and do not read this constant as
    /// protection against one.
    static let staleDetectionMaxFullScan = 2000
    /// Max bound parameters per SQL `IN (...)` chunk — stays under SQLite's variable
    /// limit. Used to chunk large id lists for membership / dedup queries.
    static let sqlChunkSize = 500
    /// Page size for inbox list pagination (per folder).
    static let inboxPageSize = 50
    /// Per-folder page size the infinite scroller asks the SERVER for
    /// (`SyncEngine.fetchOlderMessages`). Deliberately distinct from
    /// `inboxPageSize`, which sizes the LOCAL list page: this is the number of
    /// records we requested, so it — and never `inboxPageSize` — is the yardstick
    /// for "the server handed back a FULL page, so it may hold older mail beyond
    /// it". Was a bare `25` at three provider call sites.
    static let infiniteScrollFetchLimit = 25
    /// Body fetch chunk — how many bodies to fetch at a time during background sync.
    static let bodyFetchChunkSize = 20
    /// HTTP body fetch concurrency (Gmail/Exchange) — ActiveBodyQueue concurrent fetches.
    static let bodyFetchConcurrency = 10
    /// Max retries per item in ActiveBodyQueue/ActiveAIQueue before dropping.
    /// Failed items move to back of FIFO, yielding to others. After max retries,
    /// item is removed from in-memory queue; repopulateFromDatabase catches it on next foreground.
    ///
    /// ⚠️ SCOPE of that last clause — it is TRUE of one of the two named queues and
    /// only PARTLY true of the other (ADR-IOS-078 pathway regating; comment corrected
    /// 2026-08-20, iOS #66). Do not flatten the distinction:
    ///   • `ActiveBodyQueue.repopulateFromDatabase` is Inbox-wide and UNBOUNDED
    ///     (`headerComplete = 1 AND bodyComplete = 0 AND … isInInbox = 1`, no LIMIT),
    ///     so for the BODY queue the sentence above holds for every Inbox row.
    ///   • `ActiveAIQueue.repopulateFromDatabase` runs `repopulationCandidates`, which
    ///     is WINDOW-BOUNDED in SQL to the newest `SyncConfig.maxRecentEmails` Inbox
    ///     rows. The pathway regating also gave that queue WINDOW-EXEMPT jobs (manual
    ///     open, push/NSE merge, moved-into-inbox — `AIJob.windowExempt`), and for an
    ///     exempt job on an OUT-OF-WINDOW row the promised recovery never fires:
    ///     retry exhaustion drops it and no sweep brings it back.
    /// Accepted per ADR-IOS-078's residual invariant — fail-closed, non-durable, and
    /// repairable by one ordinary gesture (reopen/Retry re-enters the exempt direct
    /// path). Do NOT widen the sweep to "fix" this: the AI bound is the install-flood
    /// door, kept shut precisely because the BODY sweep above is unbounded.
    static let maxQueueRetries = 3
    /// FTS orphan prune (one-time sweep): entries paged per FTS read.
    static let ftsOrphanPruneChunk = 500
    /// FTS orphan prune: delay before re-verifying candidates against GRDB —
    /// kills in-flight insert races without holding any lock.
    static let ftsOrphanPruneRecheckMs = 100

    // MARK: - BackfillAIQueue

    /// Rows claimed per drain pass in BackfillAIQueue.
    /// Refinements are human-paced (one per tag-teach / one per chat-session-end),
    /// so a small batch size is enough. Matches sibling `batchSize` pattern.
    static let backfillAIBatchSize = 8

    /// Initial backoff on transient LLM failure (retriable SSE heartbeat throw, 5xx, timeout).
    /// Doubles per retry up to `backfillAIBackoffCap`.
    static let backfillAIBackoffInitial: TimeInterval = 5.0

    /// Cap for exponential backoff on transient LLM failure.
    static let backfillAIBackoffCap: TimeInterval = 300.0

    /// Stale-drop TTL for pending AI refinement rows. Rows older than this are
    /// dropped at launch / foreground `repopulateFromDatabase`. A week-old teach
    /// or session is no longer a reliable refinement signal.
    /// Expressed as unix-millis delta (the `createdAt` column is INTEGER millis).
    static let backfillAIJobTTLMillis: Int64 = 7 * 24 * 60 * 60 * 1000
    /// Max concurrent LLM API calls (summary/action/reply). Matches TB's `maxAgentWorkers` semaphore.
    /// Gates `sendCompletions` / `sendCompletionsWithTools` at the BackendClient level via LLMSemaphore.
    /// Background AI processing tasks have no concurrency limit — the semaphore ensures
    /// exactly this many HTTP calls are in flight at any time.
    static let maxConcurrentLLMCalls = 32
    /// How long every AI request waits after a 429 that names no `Retry-After` (`AIRequestLimits`, ios#1969).
    static let llmRateLimitFallbackSeconds: TimeInterval = 5
    /// Backfill fetch+insert chunk — IMAP/Gmail backfill processes this many at a time.
    /// Used as default; overridden by BackfillProfile at runtime.
    static let backfillChunkSize = 500
    /// Gmail/Exchange backfill page walk: how long a page stays HELD (its saved page
    /// token neither advanced nor cleared) while some of its messages keep failing
    /// with a failure that is not about that message alone: no answer at all, a 5xx,
    /// a 429, a 403 (for Gmail, one still failing after the HTTP layer's own rate-limit
    /// retries; Graph does not retry a 403), a 401 or a failed token refresh, and any
    /// failure the walk does not classify. Counted from the page's first hold, which
    /// is saved on the folder (`Folder.backfillPageHeldSince`), so a relaunch does not
    /// restart it. Past it, those messages are passed over like a per-message failure
    /// and the walk moves on.
    ///
    /// The bound is wall-clock time from the page's first hold, not time spent trying:
    /// it includes time when no attempt was possible (the app suspended, the device
    /// offline, sign-in refused). It applies to the page, not to each message: once a
    /// page has been held past it, a message on that page is passed over on its first
    /// failure, even one that never failed before.
    ///
    /// Why an hour: a provider incident, a rate-limit window or a spell offline usually
    /// clears within minutes, and a hold should outlast that so an ordinary blip seen
    /// while the walk keeps trying does not move it past mail it could have loaded.
    /// It must still end, because one message that keeps failing for good would
    /// otherwise stop its folder from ever completing.
    static let backfillPageHoldMinutes: Double = 60
    /// `backfillPageHoldMinutes` in seconds, for comparing against elapsed time.
    static var backfillPageHoldSeconds: TimeInterval { backfillPageHoldMinutes * 60 }
    /// How long one background processing job (`SyncScheduler`'s BGProcessing drain)
    /// gives the backfill worker of every account (seconds): the folders' walk, then
    /// the catch-up of older mail in slices (ADR-IOS-107), until this deadline.
    static let backgroundBackfillDeadlineSeconds: TimeInterval = 5 * 60
    /// Pruning batch size — how many messages to process per iteration when over budget.
    static let pruneChunkSize = 50
    /// The storage prune under an Email Index Limit (`SyncEngine.runPruneIfOverBudget`)
    /// compares the space it counts (`StorageEstimator.SpaceMeter`: the space
    /// Settings reports, less the WAL files and empty pages of the email and search databases)
    /// with these percentages of the limit. In the background processing job it
    /// starts once that space reaches `storagePruneOvernightStartPercent`; in the
    /// foreground maintenance task, once it reaches
    /// `storagePruneForegroundStartPercent`. Either way it deletes until the space is
    /// at or below `storagePruneTargetPercent`, which leaves room for new mail; the
    /// older-mail walk stops there too (`StorageEstimator.WalkCheck`).
    static let storagePruneOvernightStartPercent = 90
    static let storagePruneForegroundStartPercent = 95
    static let storagePruneTargetPercent = 80
    /// FTS bulk-index batch size — headers indexed per folder page.
    static let ftsIndexBatchSize = 200
    /// Yield interval during FTS body backfill — sleep briefly every N updates.
    static let ftsBodyYieldInterval = 50
    /// FTS batch write size — how many body updates per DB transaction.
    /// Balances write efficiency vs actor lock hold time.
    static let ftsWriteBatchSize = 50
    /// Embedding generation batch size.
    static let embeddingBatchSize = 50
    /// Max rows materialized per `BackfillEmbeddingQueue.repopulateFromDatabase` call.
    /// The partial index `messageHeader_embeddingIncomplete` filters to only matching
    /// rows, so at steady state this is near-empty. Large first-sync backlogs would
    /// otherwise blow memory by loading every unembedded message in one read — chunk
    /// so the next cycle picks up the remainder as rows drop out of the partial index
    /// after being embedded.
    static let embeddingRepopulateChunk = 5_000
    /// Memory-embedding batch size — sibling to `embeddingBatchSize`. Same initial value;
    /// tune independently if telemetry warrants it (ADR-IOS-034).
    static let memoryEmbeddingBatchSize = 50
    /// Max rows materialized per `BackfillMemoryEmbeddingQueue.repopulateFromDatabase` call.
    /// Sibling to `embeddingRepopulateChunk`. The partial index
    /// `idx_memory_meta_embeddingComplete` (WHERE embeddingComplete = 0) keeps this probe
    /// O(pending) regardless of total corpus size.
    static let memoryEmbeddingRepopulateChunk = 5_000
    /// Drain-time self-repopulate limit for memory embedding queue.
    /// Sibling to email's hardcoded `LIMIT 500` at `BackfillEmbeddingQueue.swift:300`.
    /// Safety-net bound, not bulk-backfill load — queue re-runs until the query returns 0.
    static let memoryEmbeddingDrainRepopulateLimit = 500
    /// On-demand snippet loading chunk — how many snippets to fetch per batch when rows appear.
    static let snippetOnDemandChunkSize = 15
    /// Prefetch lookahead — queue snippets for this many messages ahead of the visible row.
    static let snippetPrefetchLookahead = 30
    /// Max snapshots held in loadedMessages before evicting oldest off-screen rows.
    static let maxLoadedMessages = 500
    /// Body cache TTL — evict cached MessageBody objects older than this (non-inbox).
    /// Pre-cached by ActiveBodyQueue for all fetched messages, so a generous TTL
    /// keeps most recently-synced messages instantly readable without re-fetch.
    static let bodyCacheTTLHours = 72
    /// Keep bodies for N most recent messages per non-inbox folder regardless of TTL.
    static let bodyCacheRecentPerFolder = 50
    /// Age before an out-of-inbox action tag is reclaimed by sweepStaleActionTags.
    /// Matches TB's SETTINGS.actionTTLSeconds (1 week). Inbox tags are never swept.
    static let actionTagTTLSeconds: TimeInterval = 604_800
    /// An AI result lives as long as its email is on the device, with no size or age limit.
    /// A MessageAICache entry whose email is no longer on the device (no header with its
    /// Message-ID, in any folder) is purged once it has gone this long untouched, so a
    /// header that leaves and comes back (stale detection, a UIDVALIDITY reset) is restored.
    /// 30 days (7 until 2026-12-08), counted from the entry's last write or the email's last
    /// movement: deleting a header, or writing its account, folder, Message-ID or Inbox state,
    /// touches the entry under its old key (v120's triggers, #1833). So after a server move's
    /// Inbox removal an entry has 30 days for the copy to arrive in a folder the app syncs later
    /// (a lost entry costs one new summary). Entries are small (a demo entry's AI text is about
    /// 270 bytes). The unsent chat words share this
    /// grace (`ChatFieldWords.purgeOrphans`, ADR-IOS-117).
    static let aiCacheOrphanGraceDays = 30
    /// Age after which a TERMINALLY-RETIRED calendar operation
    /// (`PendingStatus.failed`) is reclaimed by
    /// `SyncEngine.runReclaimRetiredCalendarOps`.
    ///
    /// R16-1 changed the six terminal arms from deleting the row to retaining it
    /// as `failed`, and NOTHING swept it — so `pendingCalendarOperation` grew
    /// monotonically and `drainCalendarQueue`'s
    /// `filter(status == queued).order(createdAt)` full-scan-plus-temp-sort (the
    /// table has no index on `status`) got slower forever. The window is a
    /// retention period, not a correctness bound: a `failed` row is invisible to
    /// the drain and to reconciliation, so reclaiming it can neither drop nor
    /// revive an intention. Its one reader is the inbox banner
    /// (`LateCalendarFailureStore`), which shows a failure nobody saw until the
    /// user dismisses it; a banner left undismissed for the whole window goes
    /// with its row.
    static let retiredCalendarOpRetentionDays = 30
    /// How long a split keeps retrying after Google first answers "not found" (404 or 410) for
    /// a new part it has just reported as already created (a duplicate-id 409), in minutes.
    /// Until then the answer is read as the part not being visible yet (read-after-write lag)
    /// and the operation stays queued; after it, the part counts as deleted and the change is
    /// refused (`SplitRecord.newPartDeleted`). A part Google reads as `cancelled` is deleted at
    /// once. Far above a read-after-write lag (seconds), and short enough that the account's
    /// later calendar changes, which wait behind a queued operation, are not held for long.
    static let splitPartNotFoundGraceMinutes = 10
    /// Max message-detail chat sessions to keep (non-inbox messages only; inbox exempt).
    static let maxMessageChatSessions = 10
    /// TTL for compose chat session turns. Compose sessions are never resumable;
    /// turns are kept for MemorySearchTool until this TTL, then deleted.
    static let composeChatSessionTTLDays = 30
    /// Max inline images (CID) to resolve per message — alias onto the shared
    /// canonical constant so main-app callers (providers, IMAP, Graph) and
    /// NSE use the same value without a second source of truth.
    static let maxInlineImages = BodyRenderer.maxInlineImages
    /// Max size per inline image in bytes — alias onto the shared canonical.
    static let maxInlineImageBytes = BodyRenderer.maxInlineImageBytes
    /// Max undo stack depth — oldest actions evicted when exceeded. In-memory only, no persistence.
    static let undoStackMaxSize = 20
    /// Body fetch repopulate limit — max headers of each account loaded per repopulate cycle.
    /// Queue self-replenishes: drains this batch, next repopulate loads more.
    static let bodyFetchRepopulateLimit = 500
    /// BackfillBodyQueue dispatch batch — items collected per dispatch cycle.
    /// Grouped by folder after collection, so actual per-folder batches may be smaller.
    static let backfillBodyDispatchBatch = 50
    /// How often a BackfillBodyQueue held by the backfill walk's download gate
    /// (Wi-Fi-only on an expensive network, low battery, Low Power Mode; #1064)
    /// checks whether the gate has lifted (seconds).
    static let backfillBodyGateRecheckSeconds: TimeInterval = 5
    /// Max consecutive IMAP batch-fetch misses (UID not returned at all, as opposed
    /// to an empty body) before treating the message as confirmed gone from the
    /// server and deleting the local header. Per-fetch retries cross cycles because
    /// missFetchCount persists in GRDB until a successful fetch resets it to 0.
    static let backfillBodyMissThreshold = 5
    /// Debounce interval for unread count recounts (seconds). Rapid actions coalesce into one DB query.
    static let unreadRecountDebounceSeconds: TimeInterval = 0.2
    /// Max recent unread inbox messages the main app records into the NSE's
    /// `nse_badge_counted` dedup table per authoritative recount (see
    /// `UnreadCountManager.updateBadge`). Bounds the write for users with large
    /// unread inboxes — only RECENTLY-arrived unread can race a concurrent NSE
    /// delivery, so the most-recent-by-date slice is both sufficient and capped.
    static let nseBadgeDedupRecentLimit = 200
    /// TTL for recently completed action protection (seconds). After a pending operation
    /// completes and is deleted, the sync engine skips overwriting optimistic state
    /// (flag changes, move re-insertions) for this duration to absorb server-side lag.
    static let recentActionProtectionTTLSeconds: TimeInterval = 90

    /// TTL for the recentlyCompleted protection set (replaces recentActions).
    /// After a PendingOp is deleted post-execution, protects against stale in-flight sync writes.
    /// Actual gap is 1-2s; 30s gives 15x margin for edge cases (brief app backgrounding, etc.).
    static let recentlyCompletedTTLSeconds: TimeInterval = 30

    /// How long the catch-up's log of completed actions keeps an entry
    /// (`AccountManager.recordActionCompleted`, ADR-IOS-107). A catch-up read
    /// that began before a user action completed never overwrites that action's
    /// read or flag state, and never puts back a message the user moved out of
    /// the folder after the read listed it, however long the read takes to reach
    /// the apply; a read older than this may predate an entry already dropped, so
    /// it applies no read or flag update and inserts no load at all (its removals
    /// and state still apply). An hour: only a slice suspended for that long in
    /// the middle loses its flag repairs and loads, which the next listing makes.
    static let catchUpCompletionLogRetentionSeconds: TimeInterval = 3_600

    /// TTL for NSE push-merge arrival stale-protection (NSEDataBridge). A message that
    /// becomes durable via push-merge is upserted ONLY by the merge — sync deliberately
    /// skips its upsert while protected — so a transient server-fetch miss (STATUS/fetch
    /// propagation lag) after the protection expires stale-deletes a real message. 120s
    /// covers two foreground delta-sync poll cycles (60s cadence, see
    /// `SyncEngine.backgroundDeltaSync`/two-tier sync) so a miss self-corrects before
    /// protection lapses. The 30s `recentlyCompletedTTLSeconds` default was too short for
    /// this purpose: it expired 5s before an observed INBOX stale-delete of a freshly
    /// pushed message ("boot_logs 2", 2026-07-09).
    static let pushMergeStaleProtectionTTLSeconds: TimeInterval = 120

    /// How long a finished send's Sent placeholder (`sent-<outbox id>`, the row
    /// written when the send named no copy) stays on the recently-completed
    /// shield after the Outbox row that protected it is deleted
    /// (`AccountManager.finalizeOutboxMessage`). Outlook files its Sent Items copy
    /// only after it accepts the send, so the post-send listing can run before the
    /// copy is listed; without this the listing's stale check removed the row
    /// until a later sync listed the copy (#548). A listing that lists the copy
    /// still swaps the row for it by Message-ID. Two minutes (owner 2026-12-21).
    static let sentPlaceholderProtectionSeconds: TimeInterval = 120

    // MARK: - Large Inbox Management
    // Matches TB's SETTINGS.inboxManagement. Inboxes larger than maxRecentEmails
    // are treated as "large" — only recent messages are AI-processed AUTOMATICALLY
    // (see the scope note on `maxRecentEmails` below).

    /// Maximum recent inbox emails to AI-process AUTOMATICALLY (summary, action, reply).
    ///
    /// ⚠️ SCOPE (ADR-IOS-078 pathway regating, owner directive 2026-08-19) — this is
    /// NOT a global cap on AI processing, and reading it as one is the mistake this
    /// note exists to prevent. It bounds SYNC-ORIGIN admission and the repopulation
    /// sweep, because `ActiveBodyQueue.repopulateFromDatabase` is Inbox-wide and
    /// unbounded and would otherwise flood the LLM on first install. Arrival and
    /// user-intent events are deliberately EXEMPT and DO process an older message:
    /// opening it, receiving it by push/NSE merge, or moving it into the Inbox.
    /// See `ActiveAIQueue.recentInboxWindowContains` for the two scoping mechanisms.
    ///
    /// Matches TB's inboxManagement.maxRecentEmails.
    static let maxRecentEmails = 100
    /// Age threshold (days) for the archive prompt. Messages older than this
    /// in a large inbox trigger a suggestion to archive.
    /// Matches TB's inboxManagement.archiveAgeDays.
    static let archiveAgeDays = 14
    /// Rows per read of the Settings "Archive old messages" sweep
    /// (`SettingsView.oldInboxPage`): each read is one bounded statement over
    /// one inbox folder's old messages, instead of one statement over all of them.
    static let archiveOldReadPageSize = 500

    // MARK: - Polling & Background Intervals (seconds)

    /// Foreground polling interval. Push-capable accounts get real-time updates;
    /// this mainly serves IMAP-only accounts and as a safety net.
    static let foregroundPollIntervalSeconds: TimeInterval = 300 // 5 min

    /// Safety-net timeout for the first-paint launch gate
    /// (`AppStartup.awaitLaunchReady(background: false)`). The deferrable FOREGROUND
    /// boot herd (NSE merge / sync / queue repopulation / CoreML load) waits for the
    /// REAL first paint (`isReady`), not a fixed settle. A foreground launch always
    /// paints, so this bound is only reached on a background launch (no paint) or a
    /// pathological stall — it just stops the herd hanging forever.
    static let firstPaintGateTimeoutSeconds: Double = 8

    /// Settle delay after a FOREGROUND NSE merge before the downstream reply-
    /// precompute + embedding herd is enqueued (`NSEDataBridge.flushNSEBatchToFTS`).
    /// On a quick-open, the merge surfaces the message and the inbox reloads via the
    /// immediate signal; this brief window lets that render land before the heavy
    /// herd's non-DB cost (SSE/tool LLM, CoreML) starts. Reply precompute is 4–8s
    /// anyway, so this only shifts WHEN it starts. Background merges skip it
    /// entirely (precomputing before the user opens is the point). Gated on first
    /// paint first, so cold-launch waits for the inbox; this is the post-paint settle.
    static let nseMergeHerdSettleSeconds: Double = 0.5

    /// Deadline for the background write-queue drain barrier
    /// (`AccountManager.awaitWriteQueueDrainOrTimeout`) inside AppDelegate's
    /// `didEnterBackground` "wal-durability-checkpoint" bracket. The drain
    /// races this timeout; whichever finishes first wins, then
    /// `AppDatabase.checkpointForDurability()` runs. Bounded so a
    /// pathological queue can't hold the background budget hostage — the
    /// queued closures are local GRDB writes only (no network), typically
    /// milliseconds each, and iOS grants ~30s total for the bracket. On
    /// timeout the checkpoint proceeds anyway; the un-drained tail closures
    /// still run later (never dropped), they just miss this fsync window.
    static let backgroundWriteQueueFlushTimeoutSeconds: Double = 10

    /// Max headers per `insertBackfillBatch` write TRANSACTION. The backfill walk
    /// may hand it up to `backfillChunkSize` (500–1000) headers; inserting them in
    /// one transaction holds the single GRDB writer for the whole batch (~100s of
    /// ms), so a priority/UI write (badge recount, NSE merge) that arrives mid-batch
    /// waits the full batch — SQLite can't preempt an in-flight transaction. Splitting
    /// the insert into transactions of this size (each via `backgroundPool`, which
    /// yields to foreground/UI between chunks) bounds that wait to ~one small chunk.
    /// Kept well under SQLite's ~999 bound-variable limit so the per-chunk existence
    /// check stays a single `IN (...)` query.
    static let backfillInsertChunkSize = 100

    /// First-paint-gate timeout for the CoreML embedding load specifically (the one
    /// boot task that runs on BOTH launch kinds). On a FOREGROUND launch it resumes
    /// at first paint and this value is irrelevant; on a cold BACKGROUND launch
    /// (which never paints) it waits this long so the privileged NSE merge wins the
    /// CPU first, THEN loads the 45MB model. Sized comfortably above the unburdened
    /// merge's worst case (a few hundred ms incl. a cold first FTS open) — far below
    /// the earlier arbitrary 3s.
    static let embeddingLoadGateTimeoutSeconds: Double = 1

    /// Coalesce window (ms) for the read-through NSE-staging probe
    /// (`NSEDataBridge.stagingHasPending`). `PrioritizedDatabase.read` calls it
    /// before every async read; the probe is a cross-process read of the NSE's
    /// non-WAL staging file, so it runs at most once per this window. Between
    /// probes a freshly-staged row waits ≤ this long for a read-triggered merge —
    /// but the explicit boot/foreground/push merges (which bypass the probe) are
    /// the primary path, so this is only the safety-net's latency. Small enough to
    /// be imperceptible, large enough that frequent reads don't hammer the file.
    static let stagingProbeCoalesceMs: Double = 100

    /// Max age of a matched staging signature before the read-through path merges
    /// anyway (see `NSEDataBridge.mergeIfStagingPending`). A KEPT gradual row
    /// (`aiCompleted=0`, NSE still computing) makes the pending-probe answer "yes"
    /// for up to 60s; without the signature skip, EVERY async read re-ran a full
    /// ~45ms merge of an already-merged row (measured: 47 re-merges per push).
    /// The TTL bounds the worst case for anything the signature can't see
    /// (identical-signature content change, or a failed merge needing retry):
    /// it re-merges within this window regardless. Explicit merge triggers
    /// (foreground, push, syncStartup, action-gate) bypass the skip entirely.
    static let stagingMergeSignatureTTLSeconds: TimeInterval = 5

    /// Notification-tap resolve: how long to poll the in-memory staged snapshot
    /// + the indexed durable lookup before falling back to awaiting a full
    /// `mergeNSEStagingData` behind the coordinator. A tap at foreground-return
    /// races the syncStartup merge by MILLISECONDS: the merge publishes
    /// `latestStagedRows` within ~15ms of reading staging, but its phase-1 write
    /// can then run 4s+ under cold/saturated I/O — losing the race used to mean
    /// serializing behind that write (observed: `resolved via mergeFallback in
    /// 5658ms` where the snapshot appeared 14ms after the first check).
    static let notifTapStagedResolveWaitSeconds: TimeInterval = 1.5
    /// Poll step for the above wait.
    static let notifTapStagedResolvePollMs = 50

    /// The email screen's wait for a text that isn't on the phone: it looks on the phone, then downloads
    /// the text itself, every this many milliseconds (`MessageDetailViewModel.startBodyPoll`).
    static let openedBodyPollMs = 2_000
    /// Until the first of those looks, an email on the download list is asked for in memory this often: the
    /// screen shows its text once the list is done with it (ios#2105).
    static let openedBodyListCheckMs = 200

    /// BGAppRefresh earliest begin date. iOS controls actual timing;
    /// this is the minimum delay we request.
    static let bgAppRefreshIntervalSeconds: TimeInterval = 300 // 5 min

    /// Minimum time since last activity before an IMAP provider is considered stale
    /// and needs reconnection. Matches pool liveness check threshold.
    static let reconnectStalenessSeconds: TimeInterval = 120 // 2 min

    /// Minimum time between device registrations with push worker (cache TTL).
    static let deviceRegistrationCacheTTLSeconds: TimeInterval = 86_400 // 24h

    // MARK: - Network Timeouts (seconds)

    /// Timeout for IMAP/provider connect() during reconnect. TCP handshake + login.
    static let connectTimeoutSeconds: TimeInterval = 15
    /// Time limit for one account's stage 2 in poll() (`SyncEngine.syncOrFollowUp`),
    /// also used for pull to refresh's quick sync. Added when the poll synced the
    /// accounts one after another (2026-02); they have synced in parallel since
    /// 2026-03. Its job now: one stalled server must not hold the poll open, which
    /// would skip the next polls and keep back the queued work the poll runs after
    /// stage 2. It never counts a wait for another pass's turn: those callers
    /// never wait for one (only their own connection check comes first), and the
    /// follow-up stage 2 (`SyncEngine.followUpPass`), which waits, takes its change
    /// read's deadline from this when it gets the turn and has no outer timeout.
    /// v1.11.4 counted the wait for the turn, so a stage 2 queued behind stage 1
    /// read nothing (#1289; design settled 2026-11-23). See the sync design block
    /// in SyncEngineOneSyncAtATime.swift.
    static let perAccountSyncTimeoutSeconds: TimeInterval = 60
    /// Min seconds between WAL checkpoints. The checkpoint is invoked from many
    /// background/normal jobs (full/delta sync, backfill batches, maintenance) via
    /// `SyncEngine.checkpointWALThrottled`; this throttle stops a high-frequency caller
    /// (the embedding queue) from over-checkpointing while still bounding the WAL. SQLite
    /// autocheckpoint is disabled (see `AppDatabase.makePool`).
    static let walCheckpointMinIntervalSeconds: TimeInterval = 1.5
    /// Pages one step of the overnight space return gives back
    /// (`SyncEngine.runOvernightSpaceReturn`, `DatabaseVacuum.giveBackEmptyPages`,
    /// ADR-IOS-121): 8 MB at the 4 KB page size. Each step is one write that holds
    /// the database's writer. Measured on a Mac, 190 MB empty in a 960 MB database:
    /// 1,024 pages 51 ms a step (median), 2,048 pages 35 ms (one step of 520 ms),
    /// 4,096 pages 71 ms, 8,192 pages 168 ms. At least 1: SQLite's
    /// `incremental_vacuum` with 0 or less gives every empty page back in one write.
    static let incrementalVacuumStepPages = 2048
    /// Free space the device needs for a database's one-time upgrade to INCREMENTAL,
    /// as a multiple of the database's pages less its empty pages
    /// (`DatabaseVacuum.SpaceState.liveBytes`, `SyncEngine.bytesNeededForUpgrade`): the
    /// `VACUUM` copies only the pages that hold data into a temporary file, then
    /// writes every page of that copy through the WAL, each with a 24-byte frame
    /// header (4,120 bytes for a 4 KB page), so about 2.006 times. The rest covers the
    /// pointer-map pages the INCREMENTAL copy adds (about one page in 820), the WAL
    /// index's growth (8 bytes a frame) and the WAL's header, about 2.010 in all, and a
    /// copy laid out a little differently (#1545).
    /// Measured on a Mac: a 1.1 GB database with about 10% of its rows deleted left a
    /// 965 MB WAL (memory 162: about 2x the compacted size in all).
    static let incrementalVacuumSwitchFreeSpaceMultiple: Double = 2.05
    /// How long the upgrade waits, at a time, for a planner statistics refresh that
    /// was already running when it started, a maintenance pass's `ANALYZE`
    /// (`SyncEngine.runDatabaseUpgrade`): it holds the latch the email database's
    /// switch takes.
    static let databaseUpgradeStatisticsWaitMilliseconds = 250
    /// Battery level under which the upgrade notice asks the user to plug the phone
    /// in first, when it is not charging (`DatabaseUpgrade`): below it a long rewrite
    /// risks running the battery out.
    static let databaseUpgradeMinimumBatteryLevel: Float = 0.2
    /// How long after the inbox has painted the upgrade's state read (its banner) and
    /// its notice, shown by itself once, wait (`DatabaseUpgrade.checkAfterLaunch`):
    /// not during startup.
    static let databaseUpgradeNoticeQuietDelaySeconds: Double = 3
    /// The upgrade's time for a gigabyte of a database's data (its pages less its empty
    /// pages, `DatabaseVacuum.SpaceState.liveBytes`): the `VACUUM` and the TRUNCATE
    /// after it (`DatabaseUpgradeProgress`, #1583). Measured on an iPhone: 1.00 GB of
    /// email data in 37.6 s and 3.80 GB of search data in 134.8 s, 36 s a gigabyte over
    /// both (memory 162).
    static let databaseUpgradeSecondsPerGB: Double = 40
    /// Bytes in the gigabyte of `databaseUpgradeSecondsPerGB` (decimal, as measured).
    static let databaseUpgradeBytesPerGB: Double = 1_000_000_000
    /// The notice's "It can take up to N minutes" is the estimate at
    /// `databaseUpgradeSecondsPerGB` times this (`DatabaseUpgradeProgress.noticeMinutes`):
    /// room for a slower phone. The running screen's minutes use the estimate alone.
    static let databaseUpgradeNoticeTimeMargin: Double = 3
    /// The fewest minutes the notice says.
    static let databaseUpgradeNoticeMinimumMinutes = 1
    /// The minutes the notice says when a database's size cannot be read.
    static let databaseUpgradeNoticeFallbackMinutes = 10
    /// Past its estimate, a database's part of the running screen's bar stops at this
    /// fraction of its share until the database finishes (`DatabaseUpgradeProgress`).
    static let databaseUpgradeProgressHoldFraction: Double = 0.95
    /// How often the running screen recomputes its bar and the minutes left.
    static let databaseUpgradeProgressRefreshSeconds: Double = 1
    /// Settings shows its Optimize Storage row (`StorageOptimizer`, #1448) only while
    /// the email and search databases' empty pages come to at least this much: below it
    /// a tap would give back too little to see in "Email Index Used", and the
    /// background job gives it back anyway.
    static let optimizeStorageMinimumGainBytes: Int64 = 50 * 1024 * 1024
    /// Entries of `bodyAssetPendingDelete` per batch of the pending-delete worker
    /// (`BodyAssetMaintenance.processPendingDeletes`): one manifest read, one
    /// main-database read and one main-database write per batch (#1376).
    static let bodyAssetPendingDeleteBatchSize = 200
    /// Wall-clock budget of one pending-delete pass; the rest of the list waits for
    /// the next foreground maintenance pass.
    static let bodyAssetPendingDeletePassBudgetSeconds: TimeInterval = 5
    /// Manifest keys per page of the one-time orphan sweep
    /// (`BodyAssetMaintenance.runOrphanSweepOnce`): one manifest read and one
    /// main-database write per page.
    static let bodyAssetOrphanSweepPageSize = 500
    /// Timeout for WiFi check (NWPathMonitor). Returns false if exceeded.
    static let wifiCheckTimeoutSeconds: TimeInterval = 5
    /// Timeout for per-account background delta sync (ensureConnected + delta).
    /// Accounts run in parallel, so wall-clock = max(per-account).
    /// 10s allows slow IMAP accounts (iCloud) to finish while body/AI runs in parallel.
    static let backgroundPerAccountTimeoutSeconds: TimeInterval = 10
    /// Timeout for IMAP connection pool checkout. Prevents indefinite queue when all connections are in use.
    static let imapLockTimeoutSeconds: TimeInterval = 30
    /// Timeout for a single IMAP batch operation (SELECT + BODYSTRUCTURE + part fetches).
    /// Safety cap — individual IMAP commands already have NIO-level timeouts (10s for fetchPart,
    /// 30s for SELECT). This catches pathological cases where many parts each timeout sequentially.
    static let imapBatchOperationTimeoutSeconds: TimeInterval = 30
    /// How long connecting to an SMTP server and signing in may take. The send after that has no limit as a whole
    /// (#2167): each of its steps has SwiftMail's own (`SMTPSubmissionTimeouts`), which follow RFC 5321 4.5.3.2.
    static let smtpConnectTimeoutSeconds: TimeInterval = 30
    /// Hard cap on total LLM HTTP request time (seconds). Uses timeoutIntervalForResource
    /// which caps the entire request regardless of bytes received — prevents stalled
    /// connections from holding semaphore slots for 5-16 minutes (observed in device logs).
    /// Normal responses complete in 2-6s; tool-loop replies can take 1-2 min.
    /// 120s is generous while still killing the multi-minute stalls. Phase 2 (SSE heartbeat)
    /// will detect stalls in ~2s, making this a rarely-hit safety net.
    static let llmResourceTimeoutSeconds: TimeInterval = 120
    /// Hard cap for MAINTENANCE-class LLM calls (manual action-rules compaction):
    /// a single compaction of a large user_action.md (20K+ chars observed) can
    /// legitimately run for minutes, which the 120s cap killed (NSURLError -1001).
    /// Stall detection is still the SSE heartbeat watchdog (seconds); this cap is
    /// only the absolute safety net. Not used by background AI jobs, so
    /// llmJobDeadlineSeconds is unaffected.
    static let llmLongOpResourceTimeoutSeconds: TimeInterval = 420
    /// Hard cap on a single AI job's total wall time (seconds). Covers semaphore wait +
    /// HTTP request + GRDB writes. Must be above llmResourceTimeoutSeconds to avoid
    /// racing the HTTP timeout. Acts as safety net for any cause of unbounded job time.
    static let llmJobDeadlineSeconds: TimeInterval = 150
    /// Maximum wall time for awaitDrain() in BGProcessingTask (seconds). Prevents
    /// the drain poll loop from blocking setTaskCompleted() indefinitely if activeJobs
    /// counter is stale or jobs are stuck. Normal drains complete in seconds.
    static let awaitDrainMaxSeconds: TimeInterval = 300
    /// SSE heartbeat watchdog timeout (seconds). If no SSE event (keepalive or data)
    /// arrives within this window, the connection is considered stalled and cancelled.
    /// Backend sends heartbeat every 3s — 10s allows 3 missed heartbeats.
    static let sseHeartbeatTimeoutSeconds: TimeInterval = 10
    /// Timeout for a single pending operation (archive, move, flag, etc.) in drainPendingQueue.
    /// Prevents one stalled operation from blocking the entire queue.
    static let pendingOperationTimeoutSeconds: TimeInterval = 15

    /// Ordinary message actions retire after this many counted provider failures.
    static let pendingOperationServerRefusalRetryLimit = 10

    // MARK: - IMAP Connection Pool

    /// NOOP liveness check threshold (seconds). Connections idle longer than this
    /// get a NOOP before reuse to verify the server hasn't closed them.
    static let imapPoolLivenessCheckSeconds: TimeInterval = 120
    /// Idle connection prune threshold (seconds). Connections not used for this
    /// long are closed to free server-side resources.
    static let imapPoolIdlePruneSeconds: TimeInterval = 300
    /// Minimum idle connections to keep after pruning (prevents excessive reconnects).
    static let imapPoolMinIdleConnections: Int = 1
    /// **Single source of truth** for IMAP connection ceiling.
    /// Used by: pool default max, work queue concurrency, probe target, backfill workers.
    /// Set high so the pool aggressively creates connections until the server rejects
    /// with `max_userip_connections=N`. The rejection locks maxConnections to N - reserved.
    /// Most IMAP servers allow 10-20 per user; enterprise can go higher.
    static let imapMaxConnectionCeiling: Int = 20
    /// Longest a login made after an eviction (to make room under the server's
    /// connection limit) waits for the evicted connections' logouts
    /// (`IMAPProvider.awaitEvictionLogouts`). The server counts a session until
    /// its LOGOUT is answered, so logging in sooner is refused. Bounded so a
    /// logout that never answers cannot hold the login: after it the login goes
    /// ahead and the server's answer decides.
    static let imapEvictionLogoutWaitSeconds: TimeInterval = 5
    /// Longest an evicted IDLE connection waits for its DONE to be answered
    /// before its LOGOUT (`IMAPProvider.evictIdleConnection`). Below
    /// `imapEvictionLogoutWaitSeconds`, so the LOGOUT still fits in the login's
    /// wait for it.
    static let imapIdleEvictionDoneWaitSeconds: TimeInterval = 2

    // MARK: - Provider Work Queue Concurrency
    /// Max concurrent operations for Gmail API providers.
    static let gmailWorkQueueConcurrency: Int = 10
    /// Max concurrent operations for Exchange/Graph API providers.
    static let exchangeWorkQueueConcurrency: Int = 10
    /// Messages per page the Outlook change reader asks for
    /// (`Prefer: odata.maxpagesize`, sent on every page of a folder's message
    /// delta). A folder's first round (its baseline) returns every message in the
    /// folder, so the page size sets its request count. Graph documents no default
    /// or largest page size for message delta; without this header it has been
    /// observed to return 10 (observed, not documented).
    static let graphChangeReadPageSize: Int = 100
    /// Requests Graph allows one app per mailbox in `graphMailboxRequestWindowSeconds`
    /// ("10,000 API requests in a 10-minute period", Graph throttling limits,
    /// Outlook service limits).
    static let graphMailboxRequestLimit: Double = 10_000
    static let graphMailboxRequestWindowSeconds: Double = 600
    /// The share of that limit one change read may use, leaving the rest to the
    /// user's own actions, the full sync, the backfill and the calendar, which
    /// count against the same mailbox limit.
    static let graphChangeReadRequestShare: Double = 0.5
    /// The Outlook change reader's request rate: 10,000 / 600 s x 0.5 = about 8.3
    /// requests per second. A read may send at most this rate times its read
    /// budget (`SyncEngine.changeReadEnd`): about 41 requests for a background
    /// pass's 5 s and 166 for a foreground pass's 20 s. Every request is charged
    /// before it is sent; a `$batch` is charged its width, because Graph evaluates
    /// each request in a batch against the throttling limits on its own.
    static let graphChangeReadRequestsPerSecond: Double =
        graphMailboxRequestLimit / graphMailboxRequestWindowSeconds * graphChangeReadRequestShare
    /// The share of that limit the Outlook catch-up of older mail (ADR-IOS-107)
    /// may use. Smaller than the change reader's: the catch-up repairs what
    /// changes the delta lost, so it gives way to the user's own actions, the
    /// change reads, the full sync and the calendar, which count against the same
    /// mailbox limit and whose throttling delays the user.
    static let graphCatchUpRequestShare: Double = 0.25
    /// The Outlook catch-up's request rate: 10,000 / 600 s x 0.25 = about 4.2
    /// requests per second. One catch-up call (one backfill slice) may send this
    /// rate times `catchUpSliceIntervalSeconds` (8); the slice interval turns that
    /// into the rate. Every request is charged before it is sent, a `$batch` at
    /// its width (`GraphCatchUpAllowance`).
    static let graphCatchUpRequestsPerSecond: Double =
        graphMailboxRequestLimit / graphMailboxRequestWindowSeconds * graphCatchUpRequestShare
    /// Requests one Graph `$batch` carries at most (JSON batching: "limited to 20
    /// individual requests"). A batch of 20 is charged 20, which fits the smallest
    /// read's allowance above (41), so missing headers are fetched in batches.
    static let graphBatchMaxRequests: Int = 20

    // MARK: - Outbox Send Throttle

    /// Nominal Undo budget (seconds) stamped from durable queue admission START.
    /// Persist latency consumes this budget, so the toast's visible Undo window
    /// can be shorter (including absent); it never starts a fresh five seconds.
    static let outboxUndoHoldSeconds: TimeInterval = 5

    /// Safety buffer (seconds) between the UI Undo deadline and the drain's
    /// hold deadline. OutboxMessage.holdUntil = queuedAt + outboxUndoHoldSeconds
    /// + outboxClaimBufferSeconds, and the Undo button is withdrawn at
    /// `holdUntil - outboxClaimBufferSeconds`. This gap eliminates TOCTOU races
    /// between user-taps-Undo and drain's atomic claim.
    ///
    /// ⚠️ The button's deadline is derived by SUBTRACTING this buffer from the
    /// durable `holdUntil` — it is NOT `outboxUndoHoldSeconds` counted from
    /// whenever the toast appeared. Those two coincide only when the persist
    /// costs nothing; `queuedAt` is captured at persist START while the toast is
    /// presented after the awaited write returns, so counting from the toast puts
    /// the button `Δ` seconds past the deadline, where `Δ` is the persist latency
    /// (issue #76). A slow persist must shorten the VISIBLE undo window, never
    /// the durable hold and never past it.
    static let outboxClaimBufferSeconds: TimeInterval = 1

    /// Extra duration (seconds) for the "Message queued ✓" acknowledgement
    /// beyond the durable hold. The phase begins at the buffered Undo deadline
    /// and includes the claim buffer; it acknowledges durable Outbox admission,
    /// NOT SMTP completion. Total visible time is the hold time REMAINING when
    /// presentation begins plus this duration; persist latency may shorten it.
    static let outboxQueuedAcknowledgementSeconds: TimeInterval = 1.5

    /// Minimum gap (seconds) between successive sends in the serial drain loop.
    /// Task.sleep between iterations — no per-account tracking needed.
    /// 3s ≈ 20/min peak, below every provider's anti-abuse threshold.
    static let outboxMinSendGapSeconds: TimeInterval = 3
    /// How long an Outbox round waits for one send before it goes on to the next message; the send continues by
    /// itself. A send has no limit as a whole (#2167): a big message, or a server slow to answer, must not hold
    /// up the other messages, or the sync passes that wait for the round.
    static let outboxSendWaitSeconds: TimeInterval = 30
    /// A send whose answer was lost (`OutboxStatus.lookThenSend`) goes out again when it isn't in Sent: this long
    /// after the first lost answer, long enough for the server to file its copy. An email its server asked to send
    /// again later (`OutboxStatus.waits`) keeps the same gaps.
    static let outboxFirstLookGapSeconds: TimeInterval = 10
    /// The gap after the second lost answer; every later one doubles it (`OutboxTries.waitForAnotherSend`).
    static let outboxLostAnswerGapSeconds: TimeInterval = 30 * 60
    /// A look for a sent message reads Sent from this long before the message was queued, for a device clock that
    /// runs ahead of the server's.
    static let sentLookClockSlackSeconds: TimeInterval = 10 * 60
    /// Messages per page of that look (`GmailProvider.lookInSent`).
    static let sentLookPageSize = 100

    /// Hard cap on recipient count (To + Cc + Bcc total) in a single compose.
    /// Below every major provider's per-message recipient cap.
    static let outboxMaxRecipients: Int = 50

    /// Threshold at which the compose UI starts showing the "N/50" counter
    /// next to the recipient field. Below this, counter is hidden.
    static let outboxMaxRecipientsWarnThreshold: Int = 45

    /// Grace window (seconds) an UNREFERENCED outbox attachment directory must
    /// age past before `cleanOrphanedAttachmentDirs` may reclaim its bytes.
    ///
    /// `queueSend` deliberately writes the attachment directory to disk BEFORE
    /// the gated write that commits the row referencing it (Outbox Reliability
    /// Rule 6 — file I/O must never run inside a DB transaction), so for the
    /// whole staging→commit window the live directory is referenced by NO
    /// committed row and a concurrent sweep would classify it as an orphan.
    /// The window is one gated write long (milliseconds to a few seconds on a
    /// contended writer); 10 minutes is orders of magnitude above that while
    /// still reclaiming crash orphans on the next `reconcileOutbox` pass.
    ///
    /// This is a BOUNDED MITIGATION, not a proof: nothing in the source bounds
    /// staging-to-commit latency below this interval, so the loss window is
    /// narrowed by orders of magnitude, not closed.
    static let attachmentOrphanReclaimGraceSeconds: TimeInterval = 600

    // MARK: - IMAP External-Deletion Reconcile (ADR-IOS-051)

    /// Tolerance for the deletion-reconcile trigger predicate
    /// (`localHeaderCount > serverCount + tolerance`). Local GRDB is a partial
    /// mirror of the server folder (optimistic local deletes remove rows
    /// immediately, so pending user deletions only LOWER local count), which
    /// makes ANY excess provable ghost evidence — hence default 0. Exists only
    /// to absorb transient in-flight appends; tune only with evidence.
    static let deletionReconcileCountTolerance = 0
    /// UID SEARCH chunk size for the deletion-reconcile walk. Aligned with the
    /// backfill walk's UID-SEARCH sizing: ~500 UIDs keeps both the explicit
    /// `UID SEARCH UID <set>` command and its response far below the 1MB NIO
    /// buffer limit even in dense folders.
    static let deletionReconcileChunkSize = 500
    /// Yield between reconcile-walk chunks (seconds) — mirrors the backfill
    /// worker's etiquette: the pool connection is checked out per chunk, and
    /// this gap lets user actions grab connections between chunks.
    static let deletionReconcileInterChunkDelaySeconds: TimeInterval = 0.1
    /// Circuit-breaker slack on top of the trigger's expected mismatch
    /// (`localCount − serverCount`): the walk may delete at most
    /// expected + slack rows, then aborts. Slack absorbs additional
    /// LEGITIMATE external deletions landing between the trigger's count
    /// snapshot and the walk's chunks (each slack deletion is still
    /// individually server-confirmed-absent). The breaker exists for the
    /// falsely-empty-SEARCH-response worst case — without it a parsing or
    /// protocol regression could read entire chunks as ghosts and wipe a
    /// folder; with it the walk aborts before the offending chunk.
    static let deletionReconcileCapSlack = 50

    // MARK: - Catch-up of older mail (ADR-IOS-107)

    /// Length of one catch-up slice, across every folder (seconds). The backfill
    /// worker runs the catch-up in slices, each under the account's
    /// one-sync-at-a-time lock (ADR-IOS-104), released between slices: one slice per
    /// foreground backfill cycle, and slices until the job's deadline in the
    /// background processing job. Checked before EVERY provider request, so a slice
    /// stops issuing requests once it is spent, and a delta that arrives meanwhile
    /// waits at most one slice. *Was* `catchUpPassBudgetSeconds`, the budget of the
    /// full sync's catch-up step (before #766).
    static let catchUpSliceSeconds: TimeInterval = 2
    /// The gap between the starts of two catch-up slices of the same account
    /// (seconds): the pacing window. A slice opens it when it starts, and no slice
    /// of the account, from the same run or another (a foreground cycle, the
    /// background processing job), starts before it ends. The reason: a slice is
    /// capped at `catchUpSliceMaxRequests`, and only this gap turns that per-slice
    /// cap into a sustained rate. Without it, slices that run back to back (the
    /// background job) or a fast worker cycle would send a new cap's worth of
    /// requests as soon as the last one finished. Equal to the slice length, so a
    /// slice that runs its full time is followed at once by the next.
    static let catchUpSliceIntervalSeconds: TimeInterval = 2
    /// Gmail's documented per-user request quota (quota units per second) and the
    /// cost of one `messages.list` or `messages.get` (quota units). The catch-up's
    /// request cap is derived from them.
    static let gmailPerUserQuotaUnitsPerSecond: Double = 250
    static let gmailUnitsPerListOrGet: Double = 5
    /// The share of that quota the catch-up may use while its slices run back to
    /// back (the background processing job), so the rest of the app always has the
    /// other half.
    static let catchUpQuotaShare: Double = 0.5
    /// The catch-up's sustained request rate (requests per second):
    /// 250 units/s × 0.5 ÷ 5 units per request = 25 requests/s.
    static let catchUpMaxRequestsPerSecond: Double =
        gmailPerUserQuotaUnitsPerSecond * catchUpQuotaShare / gmailUnitsPerListOrGet
    /// Most provider requests one catch-up slice may send, across every folder:
    /// 25 requests/s × the 2 s gap between slice starts
    /// (`catchUpSliceIntervalSeconds`) = 50. Charged before each request is sent
    /// (a batch of concurrent loads is charged its whole width first, so it never
    /// takes the count past the cap). A slice ends when either its time or this
    /// count is spent, and the next slice of the same account never starts before
    /// the previous one's `catchUpSliceIntervalSeconds` window has ended, so slices that
    /// run back to back send at most this many requests per window: at most
    /// `catchUpMaxRequestsPerSecond`. *Superseded (#766, before this cap):* the
    /// slice was bounded by time only, so on a fast link its request count was set
    /// by the round-trip time alone.
    static let catchUpSliceMaxRequests = Int((catchUpMaxRequestsPerSecond * catchUpSliceIntervalSeconds).rounded(.down))
    /// Timeout for ONE catch-up request (seconds). A request that starts just inside
    /// the slice can run this long, so the worst-case hold of a slice is
    /// `catchUpSliceSeconds + catchUpRequestTimeoutSeconds` (about 5 s). A
    /// timeout ends the folder's work for the slice; the state written so far resumes it.
    static let catchUpRequestTimeoutSeconds: TimeInterval = 3
    /// How often an IMAP folder gets a full listing even when nothing signals a
    /// change (seconds). Runs on any network, oldest folder first.
    /// Gmail has no such interval: the history delta follows every folder while
    /// its cursor is valid, so a Gmail folder is listed only the first time and
    /// after a lapse of the cursor (`GmailProvider.catchUpPlan`).
    static let catchUpFullCheckIntervalSeconds: TimeInterval = 86_400
    /// The same full listing for a folder outside the syncable set (#1110: no
    /// main role, not a favourite, no user action landed in it), whose changes
    /// an other-folder run reads (seconds: a week). It matters only where no
    /// change bookmark covers the folder (an IMAP server without change
    /// tracking): there it is what removes a message deleted deep in the folder,
    /// and applies a read mark changed on old mail, without opening the folder.
    static let catchUpOtherFolderFullCheckIntervalSeconds: TimeInterval = 604_800
    /// On a server with no mod-sequences, a folder a user action lands in is
    /// listed again at that access when its counters (EXISTS, UIDNEXT) differ
    /// from those its last completed listing started from, or when that listing
    /// completed longer ago than this (seconds, #1109). Flag changes move no
    /// counter, so this age is how stale a read or flag mark below the newest
    /// listing can be when the user comes back to the folder.
    static let catchUpAccessCheckAgeSeconds: TimeInterval = 3_600
    /// How long the catch-up run a user action starts for the folders it landed
    /// in may work (seconds, #1109): slices run, paced like every other catch-up
    /// slice of the account, until the folders make no progress or the slices'
    /// time inside the account's turn adds up to this (`CatchUpRun.workSeconds`:
    /// the wait for the turn and the pacing wait between slices do not count).
    /// What a large folder still needs then is the backfill worker's, which
    /// checks every followed folder.
    static let accessCatchUpRunSeconds: TimeInterval = 120
    /// How long one other-folder run may work (seconds, #1110): the run a
    /// clock-due foreground pass starts to read the changes of the folders
    /// outside the syncable set. Its slices run, paced like every other catch-up
    /// slice of the account, until every such folder has been read once, a slice
    /// reads nothing new, or the slices' time inside the account's turn adds up
    /// to this (`CatchUpRun.workSeconds`: waits do not count). A folder not
    /// reached is read first by the next run.
    static let otherFolderRunSeconds: TimeInterval = 120
    /// The share of an other-folder slice's time its change read may use
    /// (#1110); the rest is left for the listings of the changed folders no
    /// bookmark covers (servers without change tracking), which start only
    /// before the slice's end. Without it a read of many folders on a slow link
    /// spends the whole slice on one STATUS per folder, no listing ever starts,
    /// and the same folders are read again at every run. A reader whose read is
    /// all its work (a bookmark, an Outlook delta) gets the same time per run in
    /// more, shorter slices: a run's working time counts slice time only. The
    /// share bounds when a folder after the first may start: the read's first
    /// folder is read in the slice's whole time, so a slow session check before
    /// it never leaves a slice with no folder read
    /// (`SyncEngine.otherFolderReadContext`).
    static let otherFolderReadShare: Double = 0.5
    /// About how many messages one IMAP listing range holds (`UID FETCH lo:hi
    /// (UID FLAGS)`, then one membership `UID SEARCH` of the same range). The
    /// first range's width in UIDs is sized from the folder's EXISTS and UIDNEXT
    /// (`IMAPProvider.listingRangeSpan`), each later one from the previous
    /// range's own count (`IMAPProvider.nextListingRangeSpan`), so a listing
    /// costs about EXISTS / this many ranges however sparse or bunched the UID
    /// space is (#1062). A listing range that times out caps the next ranges at
    /// its width divided by `catchUpWidthCapShrinkFactor`. About 50 bytes per
    /// message on the wire, so a range stays far inside the request timeout even
    /// on a slow link.
    /// *Superseded (#1062):* `catchUpListingRangeSpan = 1000`, a fixed width in
    /// UIDs, which made a listing's cost grow with UIDNEXT, not with the folder.
    /// *Superseded (#1062):* "is halved by the walk's rule (`UIDWalkCursor.halves`)
    /// and the next call asks the half": the cap alone sets the next width.
    static let catchUpListingRangeMessages = 1000
    /// Narrowest IMAP listing range, in UIDs, whatever the folder's density.
    static let catchUpListingMinRangeSpan = 1000
    /// Widest IMAP listing range, in UIDs: a range that held few messages makes
    /// the next one wider, never wider than this, so a dense stretch after a
    /// sparse one is reached by a bounded range (a range that still times out
    /// lowers the width cap).
    static let catchUpListingMaxRangeSpan = 10_000_000
    /// A catch-up listing range that times out caps the next ranges at its
    /// width divided by this (#1062).
    static let catchUpWidthCapShrinkFactor = 2
    /// Each catch-up listing range that answers multiplies the cap by this;
    /// at `catchUpListingMaxRangeSpan` the cap is dropped (#1062).
    static let catchUpWidthCapGrowthFactor = 2
    /// Most missing UIDs one catch-up load request fetches by header (#1062): one
    /// `UID FETCH` of ENVELOPE, INTERNALDATE, FLAGS, BODYSTRUCTURE and the header,
    /// charged one request of the slice's budget, so it stays well inside
    /// `catchUpRequestTimeoutSeconds` on a slow link.
    /// *Superseded (#1062):* 100, which a slow link could not answer in time.
    static let catchUpLoadBatchSize = 20
    /// Most UIDs a catch-up listing carries from one call to the next in a range
    /// it listed but could not finish (`IMAPCatchUpState.CarriedRange`, #1062).
    /// A range holding more is cut at the UID that reaches this count, and the
    /// rest is listed again later, so the carry stays small and still moves.
    static let catchUpCarriedUidCap = 1000
    /// Most local rows one Gmail listing range covers. A range is taken from the
    /// folder's local rows in provider-date order, so this bounds the membership
    /// listing of a dense folder to about one page.
    static let catchUpGmailRangeRowLimit = 500
    /// Longest stretch of provider dates one Gmail listing range covers (seconds),
    /// counted from the range's first local row. The read and starred lists of a
    /// range are account-wide over this stretch, so this bounds them for a sparse
    /// folder in a busy account.
    static let catchUpGmailRangeMaxSpanSeconds = 7 * 86_400
    /// Seconds by which every Gmail listing window is widened at each end. Gmail's
    /// `after:`/`before:` take whole seconds and their inclusiveness is not
    /// documented, so one second on each side makes sure a range's own rows are
    /// always listed.
    static let catchUpGmailRangeSlackSeconds = 1
    /// `maxResults` of one Gmail catch-up list request (Gmail's documented maximum).
    static let catchUpGmailListPageSize = 500
    /// Most local rows one Outlook listing range covers (ADR-IOS-107). A range is
    /// taken from the folder's local rows in provider-date order
    /// (`receivedDateTime`). A proposed default, to be measured against a live
    /// mailbox.
    static let catchUpGraphRangeRowLimit = 500
    /// Longest stretch of provider dates one Outlook listing range covers: none.
    /// Gmail caps its ranges because its read and starred lists are account-wide;
    /// a Graph listing page carries each message's read and flag state itself and
    /// lists the folder only, so a sparse folder costs nothing extra.
    static let catchUpGraphRangeMaxSpanSeconds: Int? = nil
    /// `$top` of one Outlook catch-up listing request. A record (`id`,
    /// `receivedDateTime`, `isRead`, `flag`) is a few hundred bytes, so a page
    /// stays well inside `catchUpRequestTimeoutSeconds` on a slow link. A
    /// proposed default, to be measured against a live mailbox.
    static let catchUpGraphListPageSize = 250

    // MARK: - Sent-Reply Parent Discovery

    /// When sync discovers a Sent-folder reply, we mark the parent message's
    /// `isReplied` locally (see ReplyParentResolver). For each updated parent
    /// we'd normally post a per-ID `.messageDataDidChange` so detail views
    /// refresh. On a first-ever Sent-folder full-sync this can be thousands of
    /// notifications in one batch — wasteful. Above this count we skip the
    /// per-ID fan-out and rely on the single `.inboxDataDidChange` to drive a
    /// list refresh.
    static let sentDiscoverNotifyPerIdLimit: Int = 50

    // MARK: - UIDVALIDITY purge-and-resync reaction (T4.S6)

    /// Iteration cap on the reaction's step-2.5 write barrier. UNLIKE
    /// `AccountManager.awaitWriteQueueDrainOrTimeout` (which races a wall clock and
    /// is ALLOWED to resume with work still queued), this barrier is bounded by an
    /// ITERATION count and the reaction ABORTS on exhaustion — it never "proceeds
    /// anyway". Purging a folder while a queued local write is still in flight
    /// against it would let that write land on rows the purge has already removed.
    static let uidValidityResetBarrierMaxAttempts = 5
    /// Delay between barrier attempts (seconds).
    static let uidValidityResetBarrierPollSeconds: TimeInterval = 0.05

    // MARK: - Verified epoch bootstrap for pre-populated folders (T4.S6b)

    /// Highest-UID half of the sample
    /// `SyncEngine.verifyAndBootstrapPrePopulatedFolderEpoch` FETCHes to decide
    /// whether a nil-epoch folder's EXISTING rows belong to the numbering the
    /// server is serving now.
    static let uidValidityVerifySampleHighCount = 4
    /// Lowest-UID half of the same sample. A renumber's strongest evidence lives
    /// HERE: after a UIDVALIDITY change the server re-assigns `1…M`, so a LOW local
    /// UID usually still EXISTS and addresses a DIFFERENT message — a positive
    /// MISMATCH. A HIGH local UID (near the old UIDNEXT, above `M`) usually does not
    /// exist at all, which is no evidence either way. A high-only sample would
    /// therefore reach the zero-agreements leg by ABSENCE rather than by PROOF.
    static let uidValidityVerifySampleLowCount = 4
    /// Minimum RFC-822 agreements required to stamp. Zero agreements is NOT
    /// verification: after a renumber "every sampled UID is simply missing" is the
    /// NORMAL shape, so it must never be read as consent. One agreement suffices —
    /// a stored Message-ID still answering at its stored UID is strong evidence the
    /// numbering is intact, and requiring more only fails closed on small folders.
    static let uidValidityVerifyMinAgreements = 1
    /// Batch size for the verification FETCH. Sized so the whole sample is served by
    /// ONE SELECT: `IMAPProvider.fetchMessageHeadersWithObservedEpoch` collapses its
    /// observed epoch to nil when two batches disagree, so a single batch makes
    /// `observedEpoch == nil` mean exactly "THIS SELECT reported no UIDVALIDITY" —
    /// the condition the anti-brick rule keys on.
    static let uidValidityVerifyFetchBatchSize =
        uidValidityVerifySampleHighCount + uidValidityVerifySampleLowCount
    /// How many inserted header IDS the debug-gated `fullSync upsert` diagnostic
    /// RENDERS before eliding the rest as `(+N more)`.
    ///
    /// ⚠️ This is a DISPLAY cap on a log line and nothing else. It bounds neither a
    /// fetch, a batch, nor anything written to the database: every inserted row is
    /// still inserted, and the elided count is stated rather than dropped. Global
    /// `CLAUDE.md` rule 11 names a display-side prefix as explicitly not data
    /// truncation — the rule it would violate is the one about hardcoding a bare
    /// numeric literal at the site, which is why it lives here.
    static let upsertInsertedIdLogCap = 20

    // MARK: - Change reading (ADR-IOS-111)

    /// How many noted messages a pass reads again at a time (#917,
    /// `SyncEngine.rereadNotedMessages`). Not a limit: it takes group after group
    /// until none is left, its read budget ends, or other work waits for the
    /// account's turn, which then waits for one group at most. One Graph `$batch`.
    static let changeRereadGroupSize = graphBatchMaxRequests
    /// Longest a change read may read for in one pass, from the start of its turn.
    /// Leaves the foreground pass's `perAccountSyncTimeoutSeconds` (60 s) room for
    /// the full sync after the read.
    static let changeReadBudgetSeconds: TimeInterval = 20
    /// Longest one read request may take before the reader gives it up (a
    /// transient failure; the bookmark stays where it was).
    static let changeReadRequestTimeoutSeconds: TimeInterval = 3
    /// Time kept back after the last read request for the apply of what was read.
    static let changeReadApplyMarginSeconds: TimeInterval = 2
    // The read budget (`SyncEngine.changeReadEnd`), counted from the start of the
    // pass's turn: the smaller of `changeReadBudgetSeconds` and
    //   caller's deadline - now - changeReadRequestTimeoutSeconds - changeReadApplyMarginSeconds.
    // A request may START only before the budget ends and is given up after
    // `changeReadRequestTimeoutSeconds`, so the last one ends by
    // deadline - changeReadApplyMarginSeconds, and the apply has the margin.
    // Background pass (`backgroundPerAccountTimeoutSeconds` = 10 s): a turn that
    // starts at once reads for at most 10 - 3 - 2 = 5 s; one that waited W s for
    // its turn reads for 5 - W s; at W >= 5 it reads nothing and keeps its
    // bookmark. Foreground pass (60 s): min(20, 60 - W - 5).
    /// How long a folder's change reads may keep failing on answers from the
    /// server (5xx, a page that cannot be read, a next link that repeats) before
    /// the reader starts the folder again from a new baseline. On Outlook a
    /// connection loss, a cancellation, an authorization failure or a throttle
    /// never counts. On IMAP (ADR-IOS-111 #751 item 9) a change session that
    /// never opens and a request that times out mid-answer do count: either
    /// leaves the session's state unknown, and lapsing costs one listing.
    static let changeReadFailureLapseSeconds: TimeInterval = 3_600
    /// IMAP change reader (#751): most messages one folder's read fetches headers
    /// for in one pass (new arrivals plus changed messages the folder does not
    /// hold). Over it the folder's bookmark is refused (`.tooFarBehind`): a window
    /// listing plus one catch-up check is the cheaper path. Same order of work as
    /// Gmail's `GmailAPI.historyMaxChanges`.
    static let imapChangeArrivalsLimit = 100
    /// IMAP change reader on a CONDSTORE server without QRESYNC (#755): how many
    /// of a folder's newest held UIDs below the bookmark's UIDNEXT one removal
    /// check searches when the count says a message went. Older removals are the
    /// catch-up's (armed with the check).
    static let imapChangeRemovalCheckWindow = 2_000
    /// IMAP change reader: passes in a row whose inbox read timed out before the
    /// next pass reads the other folders first and the inbox last. One timeout
    /// keeps the inbox first, so a passing blip never delays new mail; a
    /// successful inbox read starts the count again.
    static let imapChangeInboxTimeoutsBeforeReadLast = 2
    /// IMAP change reader: longest the `SELECT … (QRESYNC …)` may take. Its answer
    /// lists every change since the bookmark, so it gets more than one ordinary
    /// request (`changeReadRequestTimeoutSeconds`); it is capped by the pass's
    /// read budget left plus one ordinary request, so the pass still ends by the
    /// caller's deadline. A folder whose SELECT keeps timing out is started again
    /// after `changeReadFailureLapseSeconds`.
    static let imapChangeSelectTimeoutSeconds: TimeInterval = 15
    /// Test harness only (#755): a sync-turn wait longer than this is reported
    /// to `SyncEngine.syncTurnWaitWatch` as a stuck wait (a turn holder awaiting
    /// a task that needs the same turn). Far above any wait on the fake servers,
    /// where a pass holds the turn for well under a second. Unused in production.
    static let syncTurnWaitTestBoundSeconds: TimeInterval = 60
}
