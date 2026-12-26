/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import UIKit

/// Event-driven AI processing queue for inbox messages.
/// Decoupled from sync/backfill — receives messages after body is written to FTS.
/// Reads body text from FTS (SearchIndex.bodyText), never fetches from provider.
/// Matches TB's messageProcessorQueue architecture: in-memory queue with bounded
/// database rediscovery, drain loop, first-compute-wins, caching.
///
/// Concurrency model (matching TB):
/// - No limit on how many job tasks can run concurrently.
/// - All pending jobs are dispatched immediately as fire-and-forget Tasks.
/// - Queue dedup via QueueStorage (per-message, per-job-type).
/// - HTTP concurrency gated by BackendClient's internal LLM semaphore (32 slots).
///
/// Processing model: Three independent job types per message:
/// - Summary: generates blurb/todos/reminder. Also runs Device Sync probe and writes
///   any peer results (summary/action/reply) to GRDB immediately.
/// - Action: classifies action tag. Depends on summary — bails early if no summary yet.
/// - Reply: precomputes reply. Fully independent of summary/action.
///
/// Architecture: jobs stay in queue until confirmed done. On dispatch, job moves
/// to back of queue and is marked in-flight. Fire-and-forget task runs the AI call.
/// On success: job removed from queue. On failure: job stays in queue with backoff
/// until the retry cap. Derived work may then be dropped; a later bounded database
/// repopulation can rediscover it if the message still belongs to the recent window.
///
/// Resilience contract:
/// - Jobs are ALWAYS in the queue until confirmed complete or max retries exceeded.
/// - Failed jobs cycle to back of FIFO with exponential backoff, retried up to maxQueueRetries.
/// - After max retries, job removed; repopulateFromDatabase catches on next foreground.
/// - App crash loses in-memory queue; repopulateFromDatabase rebuilds from GRDB on next launch.
/// - canProcessAI=false clears ephemeral queue; repopulateFromDatabase re-discovers when conditions change.
/// - ⚠️ SCOPE of all three recoveries above (ADR-IOS-078 pathway regating; comment
///   corrected 2026-08-20, iOS #66): they are WINDOW-BOUNDED. `repopulationCandidates`
///   selects only the newest `SyncConfig.maxRecentEmails` Inbox rows, so a WINDOW-EXEMPT
///   job (manual open, push/NSE merge, moved-into-inbox) on an out-of-window row is NOT
///   re-found by any of them. Accepted per ADR-IOS-078's residual invariant: fail-closed,
///   non-durable, and repairable by one ordinary gesture (reopen/Retry re-enters the
///   exempt direct path). Do NOT widen the sweep to "fix" this — that reopens the
///   install-flood door the bound exists for.
/// Debug-gated diagnostic log for this file (global `CLAUDE.md` development
/// rule 12). `DebugModeManager.isLoggingEnabled()` is false for every ordinary
/// user — it requires the ten-tap unlock AND an allowed account — so in a
/// shipping build this is a no-op.
///
/// `@autoclosure` so the interpolation itself is skipped when the gate is off:
/// these fire per enqueue, per dispatch and per completed job, and building the
/// string was previously paid on every one of them. Same shape as
/// `NotificationActionRouter.log` and `MessageContentStore.log`.
///
/// Nothing here is kept ungated: every line in this file is queue tracing or a
/// recomputable AI-derived-content failure, and an AI result that fails is
/// re-derived by the next `repopulateFromDatabase` pass (window-bounded — see the
/// resilience contract above; an out-of-window WINDOW-EXEMPT job is instead
/// re-derived by the user's next open/Retry). No user intention and
/// no wire side effect is witnessed only by these.
private func activeAILog(_ message: @autoclosure () -> String) {
    guard DebugModeManager.isLoggingEnabled() else { return }
    BackgroundSyncLogger.logDebug(message())
}

actor ActiveAIQueue {
    static let shared = ActiveAIQueue()

    /// What the rejected-key hold reads (`dropJobsOfRejectedKeys`): the process's request limits, the current BYOK
    /// bundle and whether Device Sync is connected. A test gives its own.
    private let limits: AIRequestLimits
    private let byokBundle: @Sendable () -> BYOKConfig?
    private let deviceSyncConnected: @Sendable () -> Bool
    /// Runs each time no work is left: the notifications of new mail's reminders. A test gives its own.
    private let whenDrained: @Sendable () async -> Void

    init(limits: AIRequestLimits = .shared, byokBundle: @escaping @Sendable () -> BYOKConfig? = { AIService.shared.byokBundle },
         deviceSyncConnected: @escaping @Sendable () -> Bool = { DeviceSyncService.checkConnected() },
         whenDrained: @escaping @Sendable () async -> Void = { await ProactiveNotifyService.shared.onInboxUpdated() }) {
        self.limits = limits
        self.byokBundle = byokBundle
        self.deviceSyncConnected = deviceSyncConnected
        self.whenDrained = whenDrained
    }

    /// Independent job: one AI task for one message.
    struct AIJob: Hashable {
        let headerId: String
        let accountId: String
        let jobType: JobType
        /// ADR-IOS-078 pathway regating (owner directive 2026-08-19): the
        /// newest-`SyncConfig.maxRecentEmails` window bounds SYNC-ORIGIN
        /// admission only. Arrival/user-intent origins — push/NSE merge,
        /// moved-into-inbox, the user-open body fetch (`fetchBody` →
        /// `fetchAndProcess(aiWindowExempt: true)` → `flushBatch`), and a chat
        /// open's action job (`openedActionJob`) — enqueue with
        /// `windowExempt: true`, and the execution-time re-checks
        /// (`windowRetires`) honor it end-to-end.
        /// Context, not identity: excluded from `==`/`hash(into:)` below, so an
        /// exempt job dedupes against its gated twin and the backoff
        /// dictionaries treat them as one job — and on that dedupe the exemption
        /// WINS: `enqueue` upgrades a pending gated twin in place
        /// (`QueueStorage.replacePending`), never the reverse. In-memory only
        /// (the queue repopulates from GRDB on launch), so no persistence
        /// migration.
        let windowExempt: Bool
        /// A chat-view job (opening a thread, or the background walk through the threads of
        /// recent inbox mail): a summary of a thread member, or the AI Suggestion of a thread's newest
        /// email. Never an action. Any folder, not just the Inbox (a thread holds Sent and archived
        /// mail too), and done only when the result has its text message (`summaryDone`,
        /// `replyDone`). Context, not identity, exactly like `windowExempt`: on dedupe the flags
        /// only widen (`admitOrUpgrade`). Always created window-exempt.
        let forChat: Bool

        init(headerId: String, accountId: String, jobType: JobType, windowExempt: Bool = false, forChat: Bool = false) {
            self.headerId = headerId
            self.accountId = accountId
            self.jobType = jobType
            self.windowExempt = windowExempt
            self.forChat = forChat
        }

        enum JobType: String, Hashable, CaseIterable {
            case summary
            case action
            case reply

            /// The tier of the user's own keys the backend runs this job's request on. Mirrors `byok_tier` in the
            /// backend's `systemPromptTiers.json`: "interactive" for `system_prompt_compose` (a prepared reply),
            /// "background" for every other automatic prompt, `BackfillAIQueue`'s included. An answer from another
            /// tier is logged (`AIRequestLimits.noteAnswer`).
            var byokTier: String { self == .reply ? "interactive" : "background" }
        }

        // Hashable by (headerId, jobType) — accountId is context, not identity
        func hash(into hasher: inout Hasher) {
            hasher.combine(headerId)
            hasher.combine(jobType)
        }
        static func == (lhs: AIJob, rhs: AIJob) -> Bool {
            lhs.headerId == rhs.headerId && lhs.jobType == rhs.jobType
        }
    }

    /// The execution-time window policy (ADR-IOS-078 pathway regating): a job
    /// admitted under the sync-origin bound retires when it ages out of the
    /// newest-`SyncConfig.maxRecentEmails` Inbox window; a window-exempt job
    /// (push/NSE merge, moved-into-inbox, user-open body fetch) is never
    /// window-retired. Used by BOTH
    /// execution-time re-check sites (`executeJob`, `readJobOutcome`) so they
    /// cannot drift apart. Inbox MEMBERSHIP is a separate, unconditional scope
    /// check at both sites — window-exemption is not inbox-exemption.
    nonisolated static func windowRetires(job: AIJob, inRecentWindow: Bool) -> Bool {
        !inRecentWindow && !job.windowExempt
    }

    /// Whether `message` already has the summary a job asks for: a non-empty summary, and for a chat
    /// job (`forChat`) also its text message, unless the summary is the local no-content one, which
    /// never has one (asking again would find no body text and retry forever). The ONE summary-done
    /// check: the job sites ask it through `jobDone`, and the chat requests (`enqueueChatSummaries`,
    /// `chatWalkCandidates`) ask it directly, so they cannot disagree and re-drive a job forever.
    nonisolated static func summaryDone(_ message: MessageHeader, forChat: Bool) -> Bool {
        guard let blurb = message.summaryBlurb, !blurb.isEmpty else { return false }
        return !forChat || message.summaryTextMessage != nil || blurb == MessageHeader.noContentSummary
    }

    /// Whether `message` already has the AI Suggestion a reply job asks for: any stored one, the
    /// filtered sentinel (an empty body) included, and for a chat job (`forChat`) one with its text
    /// message, which the chat's ghost shows (`ChatReplyField.shown`). A suggestion stored before the
    /// text message existed, or adopted from a Device Sync peer, has none (ADR-IOS-114 decision 4),
    /// so the chat asks for it again. Never for a no-reply sender, whose sentinel or peer reply
    /// stands: `processReply` filters such a sender, and the chat shows none for it, so asking
    /// would retry forever. Never, for any reply job, for an email confirmed to have no content (the
    /// local no-content summary, `MessageHeader.noContentSummary`): it has no body text to reply to,
    /// so asking would find none and retry forever, as `summaryDone` says. The ONE reply-done check, asked through
    /// `jobDone` and directly by the chat requests (`enqueueChatSummaries`, `chatWalkCandidates`),
    /// which also leave out the user's own email (`chatReplyWanted`). What shows that the AI still writes a reply asks
    /// it too, `forChat` false (the inbox and Triage rows, the email screen, the chat's working bubble).
    nonisolated static func replyDone(_ message: MessageHeader, forChat: Bool) -> Bool {
        // A confirmed-empty email is done for every reply job, not only the chat's: an ordinary
        // job found no body, stored nothing and retried forever (#1735).
        if message.summaryBlurb == MessageHeader.noContentSummary { return true }
        if forChat && EmailFilter.isNoReply(message.fromAddress) { return true }
        guard let suggestion = message.suggestion else { return false }
        return !forChat || suggestion.textMessage != nil || suggestion.body.isEmpty
    }

    /// Whether `message` already has what `job` asks for. The ONE job-done check: the executor's
    /// first check, its Device Sync and NSE re-checks, the summary and reply executors' cache hits
    /// and `readJobOutcome` all ask this, so a chat job (`forChat`) is never finished by one site
    /// and re-driven by another.
    nonisolated static func jobDone(_ message: MessageHeader, for job: AIJob) -> Bool {
        switch job.jobType {
        case .summary: return summaryDone(message, forChat: job.forChat)
        case .action: return message.actionTag != nil
        case .reply: return replyDone(message, forChat: job.forChat)
        }
    }

    /// The folder scope of every job, checked by `readJobOutcome` and `executeJob`: the Inbox, for
    /// every origin; for a chat job (summary or reply) also any other folder a chat may ask for
    /// (`chatSummaryAllowed`: a thread holds Sent and archived mail too, but never a draft).
    nonisolated static func inScope(_ message: MessageHeader, chatAllowed: Bool, for job: AIJob) -> Bool {
        message.isInInbox || (job.forChat && chatAllowed)
    }

    /// The action job chained after a summary job (both the LLM-completion and
    /// the cache-hit chain sites). Inherits the parent's `windowExempt` — an
    /// exempt summary's action must not be killed by the window the summary was
    /// exempted from. It keeps its Inbox scope (`forChat` is never inherited): a chat summary of a
    /// Sent or archived email chains an action job that retires at the executor's Inbox check
    /// without a model call.
    nonisolated static func chainedActionJob(after job: AIJob) -> AIJob {
        AIJob(headerId: job.headerId, accountId: job.accountId,
              jobType: .action, windowExempt: job.windowExempt)
    }

    /// Shared queue bookkeeping (FIFO, dedup, retry, concurrency).
    var storage = QueueStorage<AIJob>()

    /// Per-job backoff tracking. Jobs with nextAttemptAt > now are skipped by the drainer.
    /// On failure: nextAttemptAt = now + exponential backoff (1s, 2s, 4s, 8s, cap 30s).
    /// On success: removed from dict.
    private var backoff: [AIJob: Date] = [:]

    /// Retry count for backoff calculation (separate from QueueStorage retry count).
    private var backoffRetryCount: [AIJob: Int] = [:]

    /// `IOS-AI-002` / `IOS-AI-003` — jobs whose write-back target is STRUCTURALLY
    /// unattributable (`WriteAdmission.structurallyRefused`). Held for the PROCESS
    /// LIFETIME only.
    ///
    /// Why it has to exist: `.writeRefused` retires the job through
    /// `abandonWithoutCompletion`, which deliberately sets no `recentlyCompleted`
    /// marker, and the work-remaining query behind `repopulateOnDrain` still matches
    /// the row (its `summaryBlurb`/`actionTag`/`cachedReply` are still nil, and they
    /// never will not be). Without this memo, retiring the job turns the 30-second
    /// backoff loop into an unthrottled repopulate→dispatch→refuse spin.
    ///
    /// Why it is process-lifetime and NOT durable: an AI summary is recomputable
    /// derived content, so a row that later gains an epoch or an RFC 822 Message-ID
    /// must become eligible again rather than be poisoned. `rearmUnattributableJobs()`
    /// clears it at every `repopulateFromDatabase` (each sync start: launch, foreground
    /// return, push wake, background refresh; AI re-enable; the AI redrives) and on
    /// suspension recovery (`cancelAllInFlight`) — the moments a sync may have stamped
    /// the folder or the row. Nothing about the refusal is ever written to the database.
    /// A refusal costs no model call, so that cadence is free. A chat summary answered
    /// without a text message costs one, and is held apart in `textlessChatJobs`.
    var unattributableJobs: Set<AIJob> = []

    /// Chat jobs (`forChat`) whose model call completed and wrote a summary or a reply but no
    /// text message (`.answeredWithoutTextMessage`: an image-only email, an invite, a backend
    /// without the 2.0 contract).
    /// GRDB still shows the chat job undone, so without this set every chat open, re-show,
    /// queue-rebuild re-check, walk and drain would ask again, and each ask is a model call. A sync cannot change
    /// the model's answer, so `rearmUnattributableJobs()` leaves this set alone: no
    /// launch-time, foreground, push-wake or suspension-recovery pass clears it. It
    /// starts empty in a new process, and AI re-enable (`aiReenabled`) empties it;
    /// nothing else does. The bound: one model call per email per process; AI re-enable
    /// asks again (ADR-IOS-114 decision 8). In memory only.
    private(set) var textlessChatJobs: Set<AIJob> = []

    /// Jobs whose request the privacy filter refused, or whose answer held a placeholder the request did not carry
    /// (a `PrivacyFilterError`). Asking again would send the same email and most likely get the same answer, so each is
    /// one model call per process, as `textlessChatJobs`: a sync does not clear it; AI re-enable (`aiReenabled`) and a
    /// new process do. In memory only.
    private(set) var privacyRefusedJobs: Set<AIJob> = []

    /// Jobs whose answer came but can't be read (`UnreadableAnswerError`). The backend has asked again before giving
    /// such an answer, so each is asked for once per process, as `privacyRefusedJobs`. In memory only.
    private(set) var unreadableJobs: Set<AIJob> = []

    /// Jobs dropped because their key was rejected (`dropJobsOfRejectedKeys`), until they are launched again. In memory only.
    private var pausedJobs: Set<AIJob> = []

    /// `over`: what `textlessChatJobs`, `privacyRefusedJobs` and `unreadableJobs` mean for the views. `shown`: with
    /// `pausedJobs` as well.
    private nonisolated let givenUpNow = Mutex((over: AIGivenUp(), shown: AIGivenUp()))
    /// The emails and parts no AI answer is on its way for. The views read it again at each `.messageDataDidChange` of an email.
    nonisolated var givenUp: AIGivenUp { givenUpNow.withLock { $0.shown } }

    /// Whether `job` is retired for this process: its write-back is structurally
    /// refused (`unattributableJobs`), it is a chat job the model answered
    /// without a text message (`textlessChatJobs`), the privacy filter refused
    /// it (`privacyRefusedJobs`), or its answer can't be read (`unreadableJobs`).
    /// Every admission skips such a job.
    func retiredForProcess(_ job: AIJob) -> Bool {
        unattributableJobs.contains(job) || textlessChatJobs.contains(job) || privacyRefusedJobs.contains(job)
            || unreadableJobs.contains(job)
    }


    /// Cached config snapshot from last dispatchPending() call.
    /// Reused by launchCandidates() to avoid MainActor hop on every slot refill.
    /// Invalidated (set to nil) when queue is drained or canProcessAI becomes false.
    private var cachedConfig: DispatchConfig?

    /// Tracks whether any actual LLM work was done since last drain.
    /// Prevents spammy "Queue fully drained" logs when items are enqueued
    /// but immediately found to need no work (already processed).
    private var didLLMWorkSinceDrain = false

    /// Tracks fired processing tasks so they can be cancelled on foreground return.
    /// Keyed by AIJob for easy cleanup when jobs complete.
    private var inFlightTasks: [AIJob: Task<Void, Never>] = [:]

    /// Watches for connectivity return when dispatch was deferred offline.
    /// Single task — avoids duplicate watchers from rapid enqueues while offline.
    private var connectivityWatchTask: Task<Void, Never>?

    /// Dispatches again once the provider's wait is over (`dispatchAfterProviderWait`).
    private var providerWaitTask: Task<Void, Never>?

    /// Timestamp of last cancelAllInFlight(). Repopulate is throttled for 2s after cancel
    /// to prevent the cancel→repopulate→dispatch cycle from creating duplicate job storms.
    private var lastCancelAt: CFAbsoluteTime = 0

    /// Snapshot of MainActor state needed to launch AI jobs.
    private struct DispatchConfig {
        let aiService: AIService
        let kbText: PrivacyEncodedText
        let actionPrompt: PrivacyEncodedText
        let compositionPrompt: PrivacyEncodedText
    }

    /// A test seam's knowledge base and rules: empty, with no entries.
    private static let noText = PrivacyEncodedText(text: "", values: .empty)

    // .normal-tier (ADR-IOS-056): this queue processes newly-synced inbox mail
    // during the boot/push drain — sync-level work, not deep historical
    // backfill (`BackfillAIQueue` stays `.background`) and not a privileged
    // merge/user-action (`.priority`). Its writes (summary/action/reply, lease
    // and Device-Sync write-throughs) still yield to the merge/badge/optimistic
    // user actions, they just no longer sit at the SAME tier as deep backfill.
    // Previously `.background` (2026-06-29 FIX 8, see PROJECT_MEMORY) —
    // re-tiered because "boot/push drain" is not a privileged phase. Reads are
    // unaffected (WAL — they never contend the writer).
    var dbPool: PrioritizedDatabase { AppDatabase.syncPool }

    /// Test-only seam (ADR-IOS-056): expose the write tier for pinning.
    /// Internal (not `#if DEBUG`) — same visibility as other hoisted test
    /// seams in this file set (see `NSEDataBridge.resetStageMemoForTesting`).
    var dbPoolPriorityForTesting: WritePriority { dbPool.priority }

    /// Test seam: run one job's executor with an injected AI service (production builds
    /// the config from `AIService.shared` in `dispatch`), so a test observes what the real
    /// job writes. Same visibility as `dbPoolPriorityForTesting`.
    func executeJobForTesting(
        _ job: AIJob, message: MessageHeader, plainText: String,
        account: Account, target: AIWriteTarget, aiService: AIService
    ) async -> Bool {
        let config = DispatchConfig(aiService: aiService, kbText: Self.noText, actionPrompt: Self.noText, compositionPrompt: Self.noText)
        switch job.jobType {
        case .summary:
            return await executeSummaryJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
        case .action:
            return await executeActionJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
        case .reply:
            return await executeReplyJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
        }
    }

    /// Test seam: run one whole job as the drain does, from its own database read through the
    /// Device Sync peer check to its executor, with an injected AI service.
    func executeWholeJobForTesting(_ job: AIJob, aiService: AIService) async {
        let config = DispatchConfig(aiService: aiService, kbText: Self.noText, actionPrompt: Self.noText, compositionPrompt: Self.noText)
        _ = await executeJob(job, config: config)
    }

    /// Test seam: take every pending job into flight as `launchCandidates` does, without running
    /// it, so a test can make an offer while its twin is in flight.
    func takePendingIntoFlightForTesting() -> [AIJob] {
        let jobs = storage.collectCandidates(maxJobs: Int.max)
        for job in jobs {
            storage.incrementActiveJobs()
            inFlightTasks[job] = Task {}
        }
        return jobs
    }

    /// Test seam: finish an in-flight job as the drain does once its executor returns; the
    /// database decides the outcome (`jobCompleted`).
    func finishInFlightForTesting(_ job: AIJob) async {
        await jobCompleted(job: job, report: .ordinary(retry: false))
    }

    /// Test seam: whether `readJobOutcome` finds `job` finished (`verifiedComplete`) after a run.
    func jobVerifiedCompleteForTesting(_ job: AIJob) async -> Bool {
        if case .verifiedComplete = await readJobOutcome(job) { return true }
        return false
    }

    /// Compact, MESSAGE-discriminating id for logs. A `headerId` is
    /// "accountId:folder:messageId"; the accountId is a 36-char UUID, so the old
    /// `headerId.prefix(30)` never reached the messageId — it printed the SAME string for
    /// every message in an account, making distinct messages look like one message
    /// processed repeatedly (the trap that read as a "double LLM call" bug). Show a short
    /// account head plus the messageId tail so per-message lifecycles are auditable.
    static func logId(_ headerId: String) -> String {
        let parts = headerId.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let msg = parts.count >= 3 ? String(parts[2]) : headerId
        return "\(headerId.prefix(8))…\(msg.suffix(24))"
    }

    // MARK: - Public API

    /// Enqueue an inbox message for AI processing after its body is written to FTS.
    /// Callers: `BodyFetchProcessor.flushBatch` (`enableAI && item.isInInbox` —
    /// DUAL-origin: window-gated for its background/sync feeders, exempt when the
    /// user-open fetch passes `aiWindowExempt: true`), `NSEDataBridge`'s
    /// post-merge downstream loop (push/NSE merge — `windowExempt: true`), and
    /// `AccountManager.enqueueAIForMembersThatEnteredInbox` (moved-into-inbox —
    /// `windowExempt: true`).
    /// Enqueues S + R only. Action is enqueued by the summary job on completion
    /// (action depends on summary — no point queuing it before summary exists).
    /// Dispatches immediately — no debounce. Matching TB's kickDelayMs: 0.
    func enqueue(headerId: String, accountId: String, windowExempt: Bool = false) async {
        // ADR-IOS-078 pathway regating (owner directive 2026-08-19): the
        // newest-window bound applies to SYNC-ORIGIN producers only — it exists
        // to stop the first-install flood (`ActiveBodyQueue.repopulateFromDatabase`
        // is Inbox-wide and unbounded). Arrival/user-intent producers pass
        // `windowExempt: true`. Inbox scope is then held by the executor's
        // UNCONDITIONAL `message.isInInbox` re-check — that re-check is the
        // load-bearing guard, NOT a producer-side one. Two of the three exempt
        // producers do also check for themselves (`flushBatch`'s
        // `enableAI && item.isInInbox`, `NSEDataBridge`'s `item.isInInbox`), but
        // `enqueueAIForMembersThatEnteredInbox` deliberately does NOT:
        // `inboxEntryAITargetSQL` scopes by accountId + folderPath + RFC identity
        // and omits the `isInInbox` column on purpose, because a redundant
        // conjunct in a correctness guard can mask the failure of the one that
        // matters. Before this regating the window check happened to supply an
        // admission-time inbox filter for that producer; the exempt path removed
        // it, and the executor's re-check is what now covers it (fail-closed at
        // `.scopeExited`, no model call).
        if !windowExempt {
            let eligible = (try? await dbPool.read { db in
                try Self.recentInboxWindowContains(headerId: headerId, db: db)
            }) ?? false
            guard eligible else {
                activeAILog("[ActiveAI] Suppressed \(Self.logId(headerId)) outside recent Inbox window")
                return
            }
        }
        let jobs = [
            AIJob(headerId: headerId, accountId: accountId, jobType: .summary, windowExempt: windowExempt),
            AIJob(headerId: headerId, accountId: accountId, jobType: .reply, windowExempt: windowExempt),
        ]
        var added = 0
        var upgraded = 0
        for job in jobs where !retiredForProcess(job) {
            switch admitOrUpgrade(job) {
            case .added: added += 1
            case .upgraded: upgraded += 1
            case .rejected: break
            }
        }
        guard added > 0 || upgraded > 0 else { return }
        if added > 0 {
            BackgroundSyncLogger.logAIProcessing("Enqueued \(Self.logId(headerId)) (\(added) jobs, total: \(storage.count))")
        }
        if upgraded > 0 {
            BackgroundSyncLogger.logAIProcessing("Upgraded \(Self.logId(headerId)) (\(upgraded) pending job(s) now window-exempt)")
        }
        scheduleDispatch()
    }

    /// The single admission-with-dedupe-upgrade primitive. Every enqueue that can
    /// carry `windowExempt` — the batch `enqueue` loop above AND the action-chain
    /// sites (`chainActionJob`) — must route through here, or the exemption is
    /// swallowed at whichever site forgot it. `windowExempt` is excluded from job
    /// identity, so a plain `storage.enqueue` of an exempt job silently dedupes
    /// against a still-pending gated twin (a sync-origin job admitted in-window
    /// that aged out, or a gated action from `enqueueBatch`) and leaves the stored
    /// job gated — then `windowRetires` kills it at execution, dropping the arrival
    /// event. Exemption WINS on dedupe and only ever upgrades: the reverse (a gated
    /// offer over a pending exempt job) returns `.rejected` and never downgrades.
    /// (Round-1 review fixed this for the S/R path; round-2 found the same class at
    /// the chain sites — ADR-IOS-078.)
    /// The same holds for `forChat`, and a chat offer is never lost to its twin, whatever state the
    /// twin is in: a pending twin is upgraded in place; a twin that completed within the
    /// `recentlyCompleted` TTL does not block it (the twin may have finished without the text
    /// message a chat summary needs, and the executor's first check reads the row again); an
    /// in-flight twin, which the executor holds by value, keeps the offer in
    /// `chatOffersOnInFlightTwin` until `jobCompleted` admits it.
    enum AdmitResult { case added, upgraded, rejected }
    func admitOrUpgrade(_ job: AIJob) -> AdmitResult {
        if storage.enqueue(job) { return .added }
        guard let pending = storage.queue.first(where: { $0 == job }) else {
            // Not queued: `enqueue` refused it for a recently completed twin.
            guard job.forChat else { return .rejected }
            storage.forgetCompleted(job)
            return storage.enqueue(job) ? .added : .rejected
        }
        let merged = AIJob(
            headerId: pending.headerId, accountId: pending.accountId, jobType: pending.jobType,
            windowExempt: pending.windowExempt || job.windowExempt,
            forChat: pending.forChat || job.forChat
        )
        guard merged.windowExempt != pending.windowExempt || merged.forChat != pending.forChat else {
            return .rejected
        }
        if storage.replacePending(with: merged) { return .upgraded }
        if merged.forChat != pending.forChat {
            chatOffersOnInFlightTwin.insert(job)
        }
        return .rejected
    }

    /// Enqueue the action job chained after a summary (both the fresh-completion
    /// and the cache-hit sites call this), applying the exemption-wins dedupe
    /// upgrade. An exempt summary's chained action MUST be able to upgrade a gated
    /// action twin already pending from `enqueueBatch`; a plain `storage.enqueue`
    /// here rejected it and let the window retire the action half of every
    /// arrival-origin job (round-2 review finding).
    func chainActionJob(after job: AIJob) {
        if admitOrUpgrade(Self.chainedActionJob(after: job)) != .rejected {
            scheduleDispatch()
        }
    }

    /// Enqueue multiple messages at once (e.g., from repopulate).
    /// Enqueues S + R for each message. Also enqueues A if summary already exists
    /// but action is missing (crash recovery: S completed but A wasn't enqueued).
    func enqueueBatch(_ items: [(headerId: String, accountId: String)]) {
        var allJobs: [AIJob] = []
        for item in items {
            allJobs.append(AIJob(headerId: item.headerId, accountId: item.accountId, jobType: .summary))
            allJobs.append(AIJob(headerId: item.headerId, accountId: item.accountId, jobType: .reply))
            allJobs.append(AIJob(headerId: item.headerId, accountId: item.accountId, jobType: .action))
        }
        let added = storage.enqueueBatch(allJobs.filter { !retiredForProcess($0) })
        guard added > 0 else { return }
        activeAILog("[ActiveAI] Enqueued \(added) jobs for \(items.count) messages (total: \(storage.count))")
        BackgroundSyncLogger.logAIProcessing("Enqueued batch of \(added) jobs for \(items.count) messages (total: \(storage.count))")
        scheduleDispatch()
    }

    // MARK: - Chat view summaries

    /// Chat offers that found their ordinary twin in flight (`admitOrUpgrade`). The executor holds
    /// the twin by value, so it cannot be upgraded; `jobCompleted` admits the offer once the twin
    /// leaves flight, whatever its outcome. It waits only on a job of this queue, so it lasts at
    /// most one flight. In memory only, and emptied on `cancelAllInFlight`, so an offer whose twin
    /// never completes is not kept past the next recovery.
    private var chatOffersOnInFlightTwin: Set<AIJob> = []

    /// Repopulate queue from GRDB on app launch / AI re-enable.
    /// Finds inbox messages that have body in FTS but are missing summary/action.
    /// Only the most recent `SyncConfig.maxRecentEmails` inbox messages are considered,
    /// matching TB's inboxManagement.maxRecentEmails cap. Older messages in large
    /// inboxes are not picked up BY THIS SWEEP, to save LLM tokens and battery — but
    /// they are still processed on arrival/user intent (open, push/NSE merge, move
    /// into the Inbox), which are window-EXEMPT since ADR-IOS-078. This bound is
    /// sync-origin only; it is not a global cap.
    ///
    /// `chatViewActive` is the settings snapshot, taken as the pass begins (the default argument is
    /// read at the call): the chat walk at the end runs only if the chat view was on then.
    func repopulateFromDatabase(chatViewActive: Bool = ChatViewConfig.isActive) async {
        // Throttle: skip if cancelAllInFlight() fired < 2s ago.
        // Prevents the cancel→repopulate→dispatch cycle from creating duplicate job storms
        // when the user rapidly switches apps (foreground→background→foreground).
        let sinceCancelMs = Int((CFAbsoluteTimeGetCurrent() - lastCancelAt) * 1000)
        if sinceCancelMs < 2000 {
            BackgroundSyncLogger.logAIProcessing("[REPOPULATE] throttled — \(sinceCancelMs)ms since cancel, waiting")
            try? await Task.sleep(for: .milliseconds(2000 - sinceCancelMs))
            guard !Task.isCancelled else { return }
        }
        // Every sync start and AI re-enable: a sync may have stamped the folder or
        // the row since the last refusal, so every structurally-refused job gets one
        // more chance to be admitted. See `unattributableJobs`. A textless chat
        // answer stays retired (`textlessChatJobs`).
        rearmUnattributableJobs()
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            // Single indexed SQL query — no per-message FTS probes.
            // bodyComplete flag is set when body is written to FTS, so we know
            // which messages have body text ready for AI processing.
            let items = try await dbPool.read { db in
                try Self.repopulationCandidates(db: db)
            }

            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            if !items.isEmpty {
                activeAILog("[ActiveAI] Repopulated \(items.count) messages from database in \(ms)ms")
                BackgroundSyncLogger.logAIProcessing("Repopulated \(items.count) messages from database")
                enqueueBatch(items)
            } else {
                activeAILog("[ActiveAI] Repopulate: 0 messages need AI (\(ms)ms)")
            }
            // Jobs still waiting for the provider's limit are not new to the queue, so nothing above starts them: the
            // key may have changed (leaving Settings > API Keys).
            if storage.pendingCount > 0 { scheduleDispatch() }
        } catch {
            activeAILog("[ActiveAI] Repopulate failed: \(error)")
        }
        guard chatViewActive else { return }
        do {
            let pool = AppDatabase.syncPool.pool
            let walk = try await Task.detached { try Self.chatWalkCandidates(pool: pool) }.value
            enqueueChatJobs(walk.jobs, origin: "walk")
        } catch {
            activeAILog("[ActiveAI] Chat walk failed: \(error)")
        }
        // The walk reaches only the threads of the newest Inbox rows. A shown chat, in any folder,
        // checks its own rows again: what the queue held for it before the rebuild (a cancel
        // empties it) is asked again from the database.
        NotificationCenter.default.post(name: .aiQueueRebuilt, object: nil)
    }

    /// The durable arbiter behind every direct-path redrive. Internal so the
    /// UID-rekey regression can prove that a guarded drop is rediscovered by
    /// the same production query, without launching an LLM in the test.
    /// An email confirmed to have no content (the local no-content summary) never wants a reply,
    /// as `replyDone` says: without that filter every drain would enqueue it again (#1735).
    nonisolated static func repopulationCandidates(
        db: Database
    ) throws -> [(headerId: String, accountId: String)] {
        let rows = try Row.fetchAll(db, sql: """
            WITH recentInbox AS (
                SELECT id, accountId, bodyComplete, summaryBlurb, actionTag,
                       cachedReply IS NULL AS replyMissing, date
                FROM messageHeader
                WHERE isInInbox = 1
                ORDER BY date DESC, id DESC
                LIMIT ?
            )
            SELECT id, accountId FROM recentInbox
            WHERE bodyComplete = 1
              AND (summaryBlurb IS NULL OR summaryBlurb = ''
                   OR actionTag IS NULL OR (replyMissing AND summaryBlurb IS NOT ?))
            ORDER BY date DESC, id DESC
        """, arguments: [SyncConfig.maxRecentEmails, MessageHeader.noContentSummary])
        return rows.map { ($0["id"] as String, $0["accountId"] as String) }
    }

    /// Stable test boundary for launch/drain recovery. Keeping the assertion at
    /// header identity avoids coupling regression tests to queue job payloads.
    nonisolated static func recoveryCandidateHeaderIdsForTesting(
        db: Database
    ) throws -> [String] {
        try repopulationCandidates(db: db).map(\.headerId)
    }

    /// Whether a live row belongs to the exact automatic AI population.
    ///
    /// This deliberately shares the same ordering and limit as
    /// `repopulationCandidates`: the newest `SyncConfig.maxRecentEmails` Inbox
    /// rows are selected *before* cached-work filtering. It is the sole policy
    /// seam used by SYNC-ORIGIN admission (`enqueue` without `windowExempt`) and
    /// by the execution-time re-checks of non-exempt jobs (`windowRetires`).
    /// Push/NSE merge, moved-into-inbox and manual open (both the cached-body
    /// `processOpenedMessage` arm and the body-fetch `fetchBody` arm) are
    /// window-EXEMPT (ADR-IOS-078 pathway regating, owner directive 2026-08-19).
    /// They stay inbox-scoped by TWO DIFFERENT mechanisms — do not conflate them:
    ///   • QUEUE-mediated origins (user-open body fetch, push/NSE merge,
    ///     moved-into-inbox) carry `AIJob.windowExempt` and are scoped by
    ///     `executeJob`'s UNCONDITIONAL `message.isInInbox` re-check. That
    ///     re-check is load-bearing there, because not every one of those
    ///     producers self-checks (`enqueueAIForMembersThatEnteredInbox`
    ///     deliberately does not — see the note at `enqueue`).
    ///   • The DIRECT arm, `processOpenedMessage`'s cached-body path, builds NO
    ///     `AIJob` and never enters the queue — it calls `processMessage`
    ///     inline. `windowExempt`/`windowRetires`/`executeJob` never run for it,
    ///     so its OWN `guard opened.current.isInInbox` is the ONLY inbox scope
    ///     it has. Do not remove that guard on the theory that the executor
    ///     re-checks; nothing downstream does.
    /// No durable
    /// exception survives outside this window: exempt processing is direct and
    /// ephemeral, never marker columns or a redrive (IOS-AI-004). The window
    /// bounds PROCESSING only — display never consults it (owner decision
    /// 2026-08-19, ADR-IOS-078): `SummaryBubbleView` renders whatever AI content
    /// already exists, in every folder.
    nonisolated static func recentInboxWindowContains(
        headerId: String,
        db: Database
    ) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT id FROM messageHeader
                    WHERE isInInbox = 1
                    ORDER BY date DESC, id DESC
                    LIMIT ?
                ) AS recentInbox
                WHERE recentInbox.id = ?
            )
        """, arguments: [SyncConfig.maxRecentEmails, headerId]) ?? false
    }

    /// Cancel all in-flight processing tasks and reset queue state.
    /// Called on foreground return to release frozen tasks that held
    /// stale connections during iOS process suspension. Without this,
    /// suspended tasks block re-processing until they eventually resume
    /// with stale connections (can take 20+ minutes of wall-clock time).
    /// After calling this, repopulateFromDatabase() re-discovers items — but only
    /// WINDOW-BOUNDED ones (ADR-IOS-078 round-8 residual; comment corrected
    /// 2026-08-20, iOS #66). `repopulationCandidates` is window-bounded in SQL, and
    /// this call clears queue/enqueued/inFlight/retryCount/recentlyCompleted outright,
    /// so a pending or in-flight WINDOW-EXEMPT job on an out-of-window row is lost
    /// here and not rebuilt. Its triggers are ordinary (resume recovery, BGTask
    /// expiration, push), so the exemption is best-effort within a foreground session.
    /// Accepted — fail-closed, non-durable, reopen/Retry re-enters the exempt path.
    func cancelAllInFlight() {
        lastCancelAt = CFAbsoluteTimeGetCurrent()
        let taskCount = inFlightTasks.count
        let activeJobsBefore = storage.activeJobs
        for (_, task) in inFlightTasks {
            task.cancel()
        }
        inFlightTasks.removeAll()
        storage.cancelAllInFlight()
        // Chat offers waiting on an in-flight twin are forgotten too: the next walk, and the shown
        // chat once the queue is rebuilt (`.aiQueueRebuilt`), ask again, reading what is still
        // missing from the database.
        chatOffersOnInFlightTwin.removeAll()
        backoff.removeAll()
        backoffRetryCount.removeAll()
        rearmUnattributableJobs()
        cachedConfig = nil
        connectivityWatchTask?.cancel()
        connectivityWatchTask = nil
        providerWaitTask?.cancel()
        providerWaitTask = nil
        if taskCount > 0 || activeJobsBefore > 0 {
            activeAILog("[ActiveAI] Cancelled \(taskCount) in-flight AI tasks (suspension recovery)")
            BackgroundSyncLogger.logAIProcessing("Cancelled \(taskCount) in-flight AI tasks (suspension recovery) (activeJobs: \(activeJobsBefore)→0, depth=\(storage.count))")
        }
    }

    /// Forget every structurally-refused job, so the next enqueue admits it again.
    /// Called from the entry points that follow a possible sync — every sync start
    /// and AI re-enable (`repopulateFromDatabase`) and suspension recovery
    /// (`cancelAllInFlight`) — never from the drain-time self-repopulate, which is
    /// the loop this memo exists to break. See `unattributableJobs`. It leaves
    /// `textlessChatJobs` alone.
    func rearmUnattributableJobs() {
        guard !unattributableJobs.isEmpty else { return }
        BackgroundSyncLogger.logAIProcessing(
            "Re-arming \(unattributableJobs.count) structurally-refused AI jobs")
        unattributableJobs.removeAll()
    }

    /// AI was turned back on (`AccountManager.reprocessInboxMessages`, the Settings
    /// switch): every textless chat answer gets one more ask, and the queue is rebuilt
    /// from the database as at a sync start. `chatViewActive` is the settings snapshot
    /// for the pass, read at the call.
    func aiReenabled(chatViewActive: Bool = ChatViewConfig.isActive) async {
        if !textlessChatJobs.isEmpty {
            BackgroundSyncLogger.logAIProcessing(
                "AI re-enabled: asking again for \(textlessChatJobs.count) chat jobs answered without a text message")
        }
        textlessChatJobs.removeAll()
        privacyRefusedJobs.removeAll()
        unreadableJobs.removeAll()
        pausedJobs.removeAll()
        let shown = givenUpNow.withLock { now in
            defer { now = (AIGivenUp(), AIGivenUp()) }
            return now.shown.ids
        }
        for id in shown { NotificationCenter.default.post(name: .messageDataDidChange, object: id) }
        await repopulateFromDatabase(chatViewActive: chatViewActive)
    }

    /// Test-only seam (ADR-IOS-056 precedent: `dbPoolPriorityForTesting`). Internal
    /// rather than `#if DEBUG` for the same reason the other hoisted seams in this
    /// file set are: the refusal memo is unreachable from a unit test otherwise,
    /// because reaching it for real needs a dispatched job, a network round trip and
    /// the app's own `AppDatabase.syncPool`.
    func noteUnattributableForTesting(_ job: AIJob) {
        unattributableJobs.insert(job)
    }

    /// Test-only seam — see `noteUnattributableForTesting`.
    var unattributableJobCountForTesting: Int { unattributableJobs.count }

    /// Test-only seam (precedent: `ActiveBodyQueue.queuedItemsForTesting`).
    /// Admission tests need to observe `storage` — but `dispatchPending`'s
    /// `canProcessAI` arm CLEARS the queue in the test environment (no session),
    /// so an admitted job is only observable with dispatch suppressed.
    private var dispatchSuppressedForTesting = false
    /// Test-only seam: the request limits the rejected-key hold reads.
    var limitsForTesting: AIRequestLimits { limits }
    /// Test-only seam: one launch pass, as a finished job runs it (`launchCandidates`).
    func launchCandidatesForTesting() { launchCandidates() }
    /// Test-only seam: with dispatch suppressed, the queue launches and dispatches again on its own with this AI service,
    /// as `dispatchPending` does with the app's (`AIService.shared`) once a session, the consent and the network are there.
    private var aiServiceForTesting: AIService?
    func launchForTesting(aiService: AIService) {
        aiServiceForTesting = aiService
        cachedConfig = DispatchConfig(aiService: aiService, kbText: Self.noText, actionPrompt: Self.noText, compositionPrompt: Self.noText)
        launchCandidates()
    }
    func setDispatchSuppressedForTesting(_ suppressed: Bool) {
        dispatchSuppressedForTesting = suppressed
    }

    /// Test-only seam — the queued jobs, admission-order. See
    /// `setDispatchSuppressedForTesting` for why observation needs suppression.
    var queuedJobsForTesting: [AIJob] { storage.queue }
    /// Test-only seam: when a failed job may run again.
    func nextTryForTesting(_ job: AIJob) -> Date? { backoff[job] }

    /// Test-only seam — the same clear `dispatchPending`'s `canProcessAI` arm
    /// performs (including `cachedConfig`, so a residual config cannot let
    /// `launchCandidates` dispatch after a "clear"), for shared-singleton tests
    /// that must leave no residue.
    func clearForTesting() {
        storage.clearAll()
        backoff.removeAll()
        backoffRetryCount.removeAll()
        cachedConfig = nil
    }

    /// Whether the queue has no pending items and no active jobs.
    var isIdle: Bool {
        storage.isEmpty && storage.activeJobs == 0
    }

    /// Wait for all current processing to complete (used by BGProcessingTask).
    /// Polls until queue is empty and no active jobs remain.
    /// Respects Task cancellation so BGProcessingTask can exit promptly
    /// after iOS fires the expiration handler — prevents blocking
    /// setTaskCompleted() for up to 120s (HTTP timeout).
    func awaitDrain() async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let maxSeconds = SyncConfig.awaitDrainMaxSeconds
        var lastHeartbeat = t0
        while true {
            if storage.isEmpty && storage.activeJobs == 0 { break }
            if Task.isCancelled {
                BackgroundSyncLogger.logAIProcessing("[DRAIN] cancelled (depth=\(storage.count), activeJobs=\(storage.activeJobs), inFlight=\(inFlightTasks.count))")
                break
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if elapsed >= maxSeconds {
                BackgroundSyncLogger.logAIProcessing("[DRAIN] safety timeout after \(Int(elapsed))s (depth=\(storage.count), activeJobs=\(storage.activeJobs), inFlight=\(inFlightTasks.count))")
                break
            }
            try? await Task.sleep(for: .milliseconds(200))
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastHeartbeat >= 5.0 {
                BackgroundSyncLogger.logAIProcessing("[DRAIN] waiting... (depth=\(storage.count), activeJobs=\(storage.activeJobs), inFlight=\(inFlightTasks.count), elapsed=\(Int(now - t0))s)")
                lastHeartbeat = now
            }
        }
    }

    // MARK: - Dispatch

    /// Dispatch immediately — no debounce. Matching TB's kickDelayMs: 0.
    /// Each enqueue triggers a dispatch attempt. With no concurrency limit on tasks,
    /// all pending jobs are dispatched as fire-and-forget Tasks. The LLM semaphore
    /// handles actual API call concurrency (32 max).
    func scheduleDispatch() {
        guard !dispatchSuppressedForTesting else {
            if let aiServiceForTesting { launchForTesting(aiService: aiServiceForTesting) }
            return
        }
        Task {
            await dispatchPending()
        }
    }

    /// Poll for connectivity return and re-dispatch when online.
    /// Single watcher task — avoids duplicate polling from rapid enqueues while offline.
    private func scheduleDispatchOnReconnect() {
        guard connectivityWatchTask == nil else { return }
        connectivityWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                let connected = NetworkMonitor.checkConnected()
                if connected {
                    await self?.dispatchPending()
                    return
                }
            }
        }
    }

    /// Whether queued jobs may run. With AI off (`AIService.isAIOff`) they still run while
    /// Device Sync is connected: a job then only asks the user's other devices for a cached
    /// result and sends no AI request (the AI calls refuse on their own).
    nonisolated static func canProcessAI(
        hasSession: Bool, hasCompletedConsent: Bool, aiOff: Bool,
        deviceSyncConnected: Bool, subscriptionActive: Bool
    ) -> Bool {
        hasSession && hasCompletedConsent && (!aiOff || deviceSyncConnected) && subscriptionActive
    }

    /// Dispatch jobs from queue as independent fire-and-forget tasks.
    /// Phase 1: snapshot MainActor config (single hop, cached for subsequent dispatches).
    /// Phase 2: collect ALL pending candidates (no concurrency limit — semaphore gates LLM calls).
    /// Phase 3: launch tasks.
    private func dispatchPending() async {
        let isConnected = NetworkMonitor.checkConnected()
        guard isConnected else {
            if !storage.isEmpty {
                BackgroundSyncLogger.logAIProcessing("Dispatch deferred — no connectivity (\(storage.count) jobs pending)")
                scheduleDispatchOnReconnect()
            }
            return
        }
        connectivityWatchTask?.cancel()
        connectivityWatchTask = nil

        // Snapshot state — nonisolated reads where possible, minimal MainActor hop.
        // `isAIOff` is also true while the AI choice is not made yet: jobs are held
        // (cleared below) until the choice, and requeued when AI is enabled there.
        let aiDisabled = AIService.isAIOff
        let hasCompletedConsent = UserDefaults.standard.bool(forKey: AgeAndTermsConsent.completedKey)
        let deviceSyncConnected = DeviceSyncService.checkConnected()
        let kbText = PromptStore.kbTextSnapshot()
        let actionPrompt = PromptStore.actionMarkdownSnapshot()
        // compositionMarkdown includes template injection — needs MainActor
        let (hasSession, compositionPrompt) = await MainActor.run {
            (TabMailAuthService.hasSession(),
             PromptStore.shared.compositionMarkdown())
        }
        let subscriptionActive = AISubscriptionGate.shared.isActive
        let canProcessAI = Self.canProcessAI(
            hasSession: hasSession, hasCompletedConsent: hasCompletedConsent, aiOff: aiDisabled,
            deviceSyncConnected: deviceSyncConnected, subscriptionActive: subscriptionActive)
        guard canProcessAI else {
            if !storage.isEmpty {
                activeAILog("[ActiveAI] Skipping dispatch — canProcessAI=false (session=\(hasSession), consent=\(hasCompletedConsent), aiDisabled=\(aiDisabled), deviceSync=\(deviceSyncConnected), subscription=\(subscriptionActive))")
                BackgroundSyncLogger.logAIProcessing("Dispatch SKIPPED — canProcessAI=false (session=\(hasSession), consent=\(hasCompletedConsent), aiDisabled=\(aiDisabled), deviceSync=\(deviceSyncConnected), subscription=\(subscriptionActive)), clearing \(storage.count) jobs")
                // Clear ephemeral queue — repopulateFromDatabase() re-discovers from GRDB
                // when conditions change. Without this, items stuck in enqueued dedup set
                // block future repopulate from re-adding them.
                //
                // ⚠️ SCOPE (ADR-IOS-078 pathway regating; comment corrected 2026-08-20,
                // iOS #66): that rediscovery is WINDOW-BOUNDED — `repopulationCandidates`
                // selects only the newest `SyncConfig.maxRecentEmails` Inbox rows — so a
                // WINDOW-EXEMPT job (open, push/NSE merge, moved-into-inbox) on an
                // out-of-window row is NOT re-found. Accepted per ADR-IOS-078's residual
                // invariant: fail-closed, non-durable, one-gesture recoverable. Do NOT
                // widen the sweep to "fix" it.
                clearHeldJobs()
            }
            return
        }
        // Cache config for subsequent dispatches (avoids MainActor hop)
        cachedConfig = DispatchConfig(
            aiService: AIService.shared,
            kbText: kbText,
            actionPrompt: actionPrompt,
            compositionPrompt: compositionPrompt
        )

        launchCandidates()
    }

    /// Collect and launch ALL pending candidates that are not backed off.
    /// Synchronous candidate collection + task launch. Uses cachedConfig set by dispatchPending().
    /// Called from dispatchPending() (after config fetch) and jobCompleted() (for newly arrived items).
    private func launchCandidates() {
        // Every launch, from a dispatch or a finished job, passes here (ios#1969).
        // One that drops the last waiting jobs ends the queue's work, as a finished job does (`jobCompleted`): new mail
        // while both keys are rejected, or jobs that Device Sync had kept and that is gone since.
        if dropJobsOfRejectedKeys(), storage.isEmpty { Task { await whenDrained() } }
        guard let config = cachedConfig else { return }
        let now = Date()
        // Under the provider's own limit the jobs that run on that config stay queued, and after its wait one of them goes
        // first (ios#1984). With Device Sync connected they run, as with a rejected key: their AI requests are refused
        // before they are sent.
        let limited = limits.hasProviderLimit && !deviceSyncConnected() ? byokBundle() : nil
        let turns = Dictionary(uniqueKeysWithValues: AIJob.JobType.allCases.map { ($0, limits.providerTurn(limited, tier: $0.byokTier, now: now)) })
        var wakes: [Date] = []
        // Int.max: no task concurrency limit — BackendClient's LLM semaphore gates actual API calls
        let allCandidates = storage.collectCandidates(maxJobs: Int.max) { job in
            guard case .held(let until) = turns[job.jobType] else { return true }
            // Another request goes first while `until` is nil: look again after a short pause.
            wakes.append(until ?? now.addingTimeInterval(SyncConfig.backfillAIBackoffInitial))
            return false
        }
        if let wake = wakes.min() { dispatchAfterProviderWait(wake) }

        // Separate eligible from backed-off, and from those behind the one that goes first. Release the rest to pending.
        var candidates: [AIJob] = []
        // Both tiers can have the same config: one request goes first for both.
        var goesFirst: Set<String?> = []
        var released: [AIJob] = []
        for job in allCandidates {
            if backoff[job] ?? .distantPast <= now
                && (turns[job.jobType] == .open || goesFirst.insert(AIRequestLimits.digest(of: limited, tier: job.jobType.byokTier)).inserted) {
                candidates.append(job)
            } else {
                // Not yet — release from in-flight back to pending
                storage.releaseInFlight(job, shouldRetry: true, maxRetries: .max)
                released.append(job)
            }
        }
        // The one that goes first stands last now: if its request fails every time, the next turn is another job's.
        if !goesFirst.isEmpty { storage.moveToFront(released) }

        guard !candidates.isEmpty else { return }
        setPaused(pausedJobs.subtracting(candidates))

        let networkPath = NetworkMonitor.checkExpensive() ? "cellular" : "wifi"
        activeAILog("[ActiveAI] Dispatching \(candidates.count) jobs (active: \(storage.activeJobs + candidates.count), queued: \(storage.pendingCount))")
        BackgroundSyncLogger.logAIProcessing("Dispatching \(candidates.count) jobs (active: \(storage.activeJobs + candidates.count), queued: \(storage.pendingCount), inFlight=\(inFlightTasks.count), net=\(networkPath))")
        for job in candidates {
            storage.incrementActiveJobs()

            let task = Task { [self] in
                let report = await executeJob(job, config: config)
                await jobCompleted(job: job, report: report)
            }
            inFlightTasks[job] = task
        }
    }

    /// Dispatches again when the provider's wait ends. A launch in between reads the clock itself, so nothing depends on
    /// this task after a suspension.
    private func dispatchAfterProviderWait(_ until: Date) {
        providerWaitTask?.cancel()
        providerWaitTask = Task {
            try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            scheduleDispatch()
        }
    }

    /// Empties the ephemeral queue while dispatch is held; `repopulateFromDatabase()` re-discovers the jobs once it
    /// may go on (the scope note in `dispatchPending`).
    private func clearHeldJobs() {
        storage.clearAll()
        backoff.removeAll()
        backoffRetryCount.removeAll()
        cachedConfig = nil
    }

    /// Drops the waiting jobs that run on a key its provider rejected (`AIRequestLimits`, ios#1969); those on the user's
    /// other key go on (ios#2249). None is sent or counted as failed, and the next repopulation after the hold ends finds
    /// them again (leaving Settings > API Keys, or the next sync start); until they are launched the views show no work on
    /// them (`pausedJobs`). They do not stay queued: the queue would never be done. The cheap check comes first, the bundle
    /// (a keychain read) only when some config is held. With Device Sync connected the jobs still run, as with AI off
    /// (`canProcessAI`): a job's peer lookup costs no AI request, and its AI request is refused before it is sent.
    @discardableResult
    private func dropJobsOfRejectedKeys() -> Bool {
        guard limits.hasRejectedBYOK, !storage.isEmpty, !deviceSyncConnected() else { return false }
        let byok = byokBundle()
        let rejected = Set(AIJob.JobType.allCases.filter { limits.isRejected(byok, tier: $0.byokTier) })
        let dropped = storage.queue.filter { rejected.contains($0.jobType) && !storage.inFlight.contains($0) }
        guard !dropped.isEmpty else { return false }
        BackgroundSyncLogger.logAIProcessing("Dropped \(dropped.count) of \(storage.count) jobs — their BYOK key was rejected; asked again once the key or model changes")
        for job in dropped {
            storage.removeFromQueue(job)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
        }
        setPaused(pausedJobs.union(dropped))
        return true
    }

    /// Called when a fire-and-forget job finishes. GRDB is the arbiter: we re-read the
    /// job's target field to decide success vs. retry, ignoring the executor's Bool.
    /// That way every failure path (FTS miss, LLM timeout, LLM empty, network drop,
    /// cancellation, provider gone, …) funnels into the same re-queue path — no
    /// executor-specific dead-letter is possible.
    ///
    /// Ordering: do the GRDB re-read BEFORE touching `storage`. `storage.jobCompleted`
    /// removes the item from `inFlight` + `enqueued`; reading GRDB first and updating
    /// storage atomically afterward keeps state transitions linear. The whole thing
    /// runs inside the actor so there is no true race, but the order keeps it clean.
    private func jobCompleted(job: AIJob, report: ExecutorReport) async {
        // If this job is no longer tracked in inFlightTasks, it was already
        // cleaned up by cancelAllInFlight() (foreground return or BGAppRefresh).
        // Skip storage update — cancel already reset activeJobs to 0.
        guard inFlightTasks.removeValue(forKey: job) != nil else {
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) completed but not in inFlightTasks (cancelled?) activeJobs=\(storage.activeJobs)")
            return
        }

        // Re-read GRDB to determine outcome. Three states:
        //  - target field present → verified success
        //  - header missing or not in inbox → scope exited
        //  - otherwise → retry (regardless of `report`'s advisory Bool)
        //
        // The ONE fact GRDB cannot express is the fourth: the executor never issued a
        // model call because the result could not have been written back under ANY
        // outcome (`IOS-AI-002` / `IOS-AI-003`). GRDB shows the field still nil, which
        // is indistinguishable from an LLM failure — so the executor reports it.
        // The other fact: a chat job's model call wrote a summary or a reply but no text message, so
        // GRDB still shows the chat job undone. Its executor put it in `textlessChatJobs`.
        let outcome: JobOutcome
        if case .unattributable = report {
            outcome = .writeRefused
        } else {
            let read = await readJobOutcome(job)
            if case .needsRetry = read, textlessChatJobs.contains(job) {
                outcome = .answeredWithoutTextMessage
            } else if case .needsRetry = read, privacyRefusedJobs.contains(job) || unreadableJobs.contains(job) {
                outcome = .givenUp
            } else {
                outcome = read
            }
        }
        let retryCount = storage.retryCount(for: job)
        let shouldRetry: Bool

        switch outcome {
        case .verifiedComplete:
            _ = storage.jobCompleted(job, shouldRetry: false, maxRetries: .max)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
            shouldRetry = false
        case .scopeExited:
            _ = storage.abandonWithoutCompletion(job)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
            shouldRetry = false
        case .writeRefused:
            // TERMINAL for this process, and deliberately NOT a completion: like
            // `.scopeExited` it takes `abandonWithoutCompletion`, so no
            // `recentlyCompleted` marker claims work was done. The memo — not the
            // storage — is what keeps `repopulateOnDrain` from re-arming it, and the
            // memo is cleared by `rearmUnattributableJobs()` on the next launch /
            // foreground / AI re-enable.
            _ = storage.abandonWithoutCompletion(job)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
            unattributableJobs.insert(job)
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) write target structurally unattributable — terminal for this session, no model call issued")
            shouldRetry = false
        case .answeredWithoutTextMessage:
            // TERMINAL for this process, as `.writeRefused`: `textlessChatJobs` already holds the
            // job and keeps the chat requests and `repopulateOnDrain` from asking again; only AI
            // re-enable (`aiReenabled`) or a new process clears it.
            _ = storage.abandonWithoutCompletion(job)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) chat result has no text message — terminal for this session")
            shouldRetry = false
        case .givenUp:
            // TERMINAL for this process, as `.answeredWithoutTextMessage`: `privacyRefusedJobs` or `unreadableJobs`
            // holds the job.
            _ = storage.abandonWithoutCompletion(job)
            backoff.removeValue(forKey: job)
            backoffRetryCount.removeValue(forKey: job)
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) \(privacyRefusedJobs.contains(job) ? "refused by the privacy filter" : "answer can't be read") — terminal for this session")
            shouldRetry = false
        case .needsRetry:
            _ = storage.jobCompleted(job, shouldRetry: true, maxRetries: .max)
            // Exponential backoff: 1s, 2s, 4s, 8s, cap at 30s
            let backoffCount = backoffRetryCount[job] ?? 0
            let delaySecs = min(pow(2.0, Double(backoffCount)), 30.0)  // `1 << 64` is 0: no pause at all
            backoff[job] = Date().addingTimeInterval(delaySecs)
            backoffRetryCount[job] = backoffCount + 1
            let newCount = retryCount + 1
            activeAILog("[ActiveAI] Retry \(newCount) for \(Self.logId(job.headerId)).\(job.jobType.rawValue) (backoff \(delaySecs)s, advisory=\(report))")
            BackgroundSyncLogger.logAIProcessing("Retry \(newCount) for \(Self.logId(job.headerId)).\(job.jobType.rawValue) (backoff \(delaySecs)s)")

            // Schedule a delayed re-dispatch for when backoff expires
            Task {
                try? await Task.sleep(for: .seconds(delaySecs))
                guard !Task.isCancelled else { return }
                launchCandidates()
            }
            shouldRetry = true
        }

        // A chat offer that found this job in flight is admitted now (`admitOrUpgrade`): a chat
        // summary or reply needs its text message, which this job may have finished without (a
        // Device Sync peer's result carries none). If it wrote one, the chat job ends at its first check.
        if let chatOffer = chatOffersOnInFlightTwin.remove(job) {
            enqueueChatJobs([chatOffer], origin: "twin")
        }

        // A job whose key was rejected meanwhile waits for nothing: kept, it would hold back the drain below, and with it
        // the reminders of new mail.
        dropJobsOfRejectedKeys()
        let hasMore = storage.pendingCount > 0

        // Dispatch any items that arrived while this job was running.
        // Skip on retry — the backoff Task above handles re-dispatch.
        if hasMore && !shouldRetry {
            launchCandidates()
        }

        // When all in-memory work is done, re-query GRDB for anything that slipped
        // past the push path (crash between write and enqueue, lost notify, etc.).
        // If the query returns rows, they're enqueued and drain continues. Only when
        // GRDB reports zero work is the queue truly idle.
        //
        // ⚠️ SCOPE (ADR-IOS-078 pathway regating; comment corrected 2026-08-20,
        // iOS #66): `repopulateOnDrain` runs `repopulationCandidates`, which is
        // WINDOW-BOUNDED in SQL to the newest `SyncConfig.maxRecentEmails` Inbox rows.
        // The push path named above is precisely a WINDOW-EXEMPT origin
        // (`AIJob.windowExempt`), and IMAP COPY preserves INTERNALDATE, so a message
        // that is new to US can sort outside that window — for exactly those rows this
        // backstop does NOT catch what slipped past. Likewise "the queue is truly idle"
        // means "no IN-WINDOW work remains", not "no AI work remains". Accepted per
        // ADR-IOS-078's residual invariant: fail-closed, non-durable, one-gesture
        // recoverable (reopen/Retry re-enters the exempt direct path). Do NOT widen
        // the sweep to "fix" it — that reopens the install-flood door the bound
        // exists for.
        if storage.isEmpty && storage.activeJobs == 0 {
            let repopulated = await repopulateOnDrain()
            if !repopulated {
                cachedConfig = nil
                if didLLMWorkSinceDrain {
                    BackgroundSyncLogger.logAIProcessing("Queue fully drained — all jobs processed")
                    didLLMWorkSinceDrain = false
                }
                await whenDrained()
            }
        }
    }

    /// Outcome of an AI job, determined by GRDB state rather than executor return value.
    /// `writeRefused` is the one arm GRDB cannot decide — see `ExecutorReport`.
    private enum JobOutcome {
        case verifiedComplete
        case scopeExited
        case needsRetry
        case writeRefused
        /// A chat job whose model call wrote a summary or a reply but no text message (`textlessChatJobs`).
        case answeredWithoutTextMessage
        /// The privacy filter refused the request or its answer (`privacyRefusedJobs`), or the answer can't be read
        /// (`unreadableJobs`).
        case givenUp
    }

    /// What the executor observed, over and above what GRDB can show afterwards.
    ///
    /// GRDB stays the arbiter of success vs. failure: `retry` is the same advisory
    /// Bool the executor has always returned and `jobCompleted` still ignores it.
    /// The `unattributable` case carries the ONE fact a GRDB re-read cannot express
    /// — that no model call was issued at all, because the job's write-back target
    /// could not be established and a retry would establish it no better.
    private enum ExecutorReport: Sendable {
        /// Ordinary completion; `retry` is the pre-existing advisory Bool.
        case ordinary(retry: Bool)
        /// `WriteAdmission.structurallyRefused` at job start. No LLM call, no FTS
        /// read, no NSE lease claim — the job stopped before spending anything.
        case unattributable
    }

    /// Whether the AI result a job is about to compute could be WRITTEN BACK at all,
    /// decided against the CURRENT database state.
    ///
    /// ⚠️ **Sound only for a target captured from the row it is being resolved
    /// against, in the same read** — which is what `executeJob` does at the top of
    /// EVERY attempt. That precondition is what makes the classification meaningful:
    /// because the target is re-captured each attempt, this is exactly the answer the
    /// NEXT retry would get, so `structurallyRefused` means running the model again
    /// cannot change the outcome. Passing a target captured earlier would misread an
    /// ordinary "the identity moved while the LLM was in flight" drop — which the
    /// next fresh capture heals — as structural.
    ///
    /// Enumerated against `AIWriteTarget.resolveCurrentHeader`'s arms, for a FRESH
    /// capture. Arms 1–3 (row gone / address drift / account or provider changed)
    /// compare the row against fields copied out of that same row in the same
    /// transaction, so they cannot fire. Arm 4 admits every stable-id provider. Arm 6
    /// admits on the row's own non-empty RFC 822 Message-ID. That leaves exactly two
    /// refusing shapes, and they are not the same kind of thing:
    ///
    ///  - **arm 5, `uidValidityResetPendingAt != nil` — TRANSIENT.** The folder is
    ///    mid purge-and-resync; its own doc says so. The reaction ends, and the job
    ///    must still be there when it does.
    ///  - **arms 7 and 8 — STRUCTURAL.** The row carries no RFC 822 Message-ID and
    ///    its folder's numbering is absent or unknown (7), or the row's own
    ///    `observedUidValidity` is unset or disagrees with the folder's live epoch
    ///    (8). Nothing the AI queue does moves either fact: only a sync pass can
    ///    stamp a folder or a row, and for the `IOS-AI-003` population neither
    ///    bootstrap door can run (`bootstrapFolderUidValidity` refuses a folder that
    ///    already holds rows; `verifyAndBootstrapPrePopulatedFolderEpoch` samples only
    ///    RFC-bearing rows and returns `.unobservable` when there are none).
    ///
    /// This is a classification of the REFUSAL's cost, never a relaxation of it. The
    /// refusal itself is `resolveCurrentHeader`'s and is unchanged — admitting a write
    /// here on weaker evidence would be the C3 misattribution `6b689890d` closed.
    enum WriteAdmission: Sendable, Equatable {
        case admissible
        case transientlyRefused
        case structurallyRefused
    }

    /// See `WriteAdmission`. `target` MUST have been captured from the current row in
    /// this same read.
    nonisolated static func writeAdmission(_ db: Database, target: AIWriteTarget) throws -> WriteAdmission {
        if try target.resolveCurrentHeader(db: db) != nil { return .admissible }
        if let folder = try Folder.fetchOne(db, key: target.folderId),
           folder.uidValidityResetPendingAt != nil {
            return .transientlyRefused
        }
        return .structurallyRefused
    }

    /// Re-read GRDB to decide whether the job succeeded. Ignores the executor Bool.
    private func readJobOutcome(_ job: AIJob) async -> JobOutcome {
        guard let state = try? await dbPool.read({ db -> (MessageHeader, Bool, Bool)? in
            guard let message = try MessageHeader.fetchOne(db, key: job.headerId) else {
                return nil
            }
            return (
                message,
                try Self.chatSummaryAllowed(message, db: db),
                try Self.recentInboxWindowContains(headerId: job.headerId, db: db)
            )
        }) else {
            return .scopeExited // row gone
        }
        let (message, chatAllowed, inRecentWindow) = state
        guard Self.inScope(message, chatAllowed: chatAllowed, for: job) else {
            return .scopeExited // archived / moved out — every origin but a chat job (any folder but Drafts)
        }
        guard !Self.windowRetires(job: job, inRecentWindow: inRecentWindow) else {
            return .scopeExited // sync-origin job deliberately outside the bounded AI population
        }
        return Self.jobDone(message, for: job) ? .verifiedComplete : .needsRetry
    }

    /// Drain-time self-repopulate: re-run the work-remaining query and enqueue any
    /// hits. Returns true if any items were enqueued (caller skips idle-finalization).
    /// Called only when `storage.isEmpty && activeJobs == 0`, so no in-flight overlap.
    @discardableResult
    private func repopulateOnDrain() async -> Bool {
        do {
            let items: [(headerId: String, accountId: String)] = try await dbPool.read { db in
                try Self.repopulationCandidates(db: db)
            }
            guard !items.isEmpty else { return false }
            BackgroundSyncLogger.logAIProcessing("[DRAIN] Self-repopulate enqueued \(items.count) messages")
            enqueueBatch(items)
            dropJobsOfRejectedKeys()
            return storage.pendingCount > 0
        } catch {
            activeAILog("[ActiveAI] Drain-time repopulate failed: \(error)")
            return false
        }
    }

    // MARK: - Job Execution

    /// Execute a single job. Routes to the appropriate handler by job type.
    /// Returns the executor's report — see `ExecutorReport`. Its requests are the queue's own, marked here whatever
    /// started the launch (`AIRequestLimits.queueJob`, ios#1969).
    private func executeJob(_ job: AIJob, config: DispatchConfig) async -> ExecutorReport {
        await AIRequestLimits.$queueJob.withValue(true) {
            await AIRequestLimits.$queueTier.withValue(job.jobType.byokTier) { await runJob(job, config: config) }
        }
    }

    private func runJob(_ job: AIJob, config: DispatchConfig) async -> ExecutorReport {
        let jobT0 = CFAbsoluteTimeGetCurrent()
        // Bail early if cancelled (e.g., foreground return cancelled frozen tasks)
        guard !Task.isCancelled else {
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) cancelled before start")
            return .ordinary(retry: false)
        }

        // Background grace period for in-flight writes — primarily the 1Hz AI lease
        // heartbeat into the App Group staging DB. Suspending the process while a
        // sandbox-guarded SQLite write is pending trips RUNNINGBOARD 0xdead10cc.
        // Atomic claim via Mutex so the expiration handler and the `defer` cleanup
        // race-safely: whichever runs first ends the task and zeroes the id; the
        // other sees `.invalid` and no-ops.
        //
        // Expiration handler also signals the unified wind-down: cancel in-flight
        // AI Tasks so the remaining grace window is spent unwinding rather than
        // racing suspension. Mirrors the BGAppRefresh / BGProcessing handlers.
        let bgTaskId = Mutex<UIBackgroundTaskIdentifier>(.invalid)
        let beginId = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "ai-job-\(job.headerId.prefix(8))") {
                Task { await ActiveAIQueue.shared.cancelAllInFlight() }
                let toEnd = bgTaskId.withLock { let was = $0; $0 = .invalid; return was }
                if toEnd != .invalid {
                    UIApplication.shared.endBackgroundTask(toEnd)
                }
            }
        }
        bgTaskId.withLock { $0 = beginId }
        defer {
            let toEnd = bgTaskId.withLock { let was = $0; $0 = .invalid; return was }
            if toEnd != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(toEnd) }
            }
        }

        // Read message from GRDB — may have been processed by direct path already.
        // T4.V7: capture the AI-write identity in the SAME read that supplies the
        // job's snapshot, BEFORE any await on the LLM. Every header write this job
        // performs re-resolves through it, so a UIDVALIDITY turnover during the
        // in-flight window can never bind this message's result onto whichever
        // physical message the new numbering put at the same address.
        //
        // The SAME read also classifies whether that captured identity can be written
        // back to at all (`IOS-AI-002` / `IOS-AI-003`). It has to be this read: the
        // classification is only sound for a target resolved against the row it was
        // captured from, in one transaction. Zero extra round trips.
        let captured: (message: MessageHeader, target: AIWriteTarget, admission: WriteAdmission, chatAllowed: Bool, inRecentWindow: Bool)? =
            (try? await dbPool.read { db -> (message: MessageHeader, target: AIWriteTarget, admission: WriteAdmission, chatAllowed: Bool, inRecentWindow: Bool)? in
                guard let message = try MessageHeader.fetchOne(db, key: job.headerId),
                      let target = try AIWriteTarget.capture(message: message, db: db) else { return nil }
                return (
                    message,
                    target,
                    try Self.writeAdmission(db, target: target),
                    try Self.chatSummaryAllowed(message, db: db),
                    try Self.recentInboxWindowContains(headerId: job.headerId, db: db)
                )
            }) ?? nil
        guard let captured else { return .ordinary(retry: false) }
        var message = captured.message
        let target = captured.target

        // Inbox membership is the unconditional scope for EVERY origin: before
        // the pathway regating this was implied by the window check (the window
        // is a subset of the Inbox); a window-exempt job must not lose it. A chat
        // job (summary or reply) may also run outside the Inbox, but never on a draft: this is the
        // last check before the model call, for every caller that queued it.
        guard Self.inScope(message, chatAllowed: captured.chatAllowed, for: job) else { return .ordinary(retry: false) }

        // A SYNC-ORIGIN job may have aged out after it was admitted. Retire it
        // without a model call; `readJobOutcome` uses the same `windowRetires`
        // policy and classifies this as a scope exit rather than retrying an
        // intentionally suppressed job. Window-exempt jobs (push/NSE merge,
        // moved-into-inbox, user-open body fetch) are exempt end-to-end
        // (ADR-IOS-078).
        guard !Self.windowRetires(job: job, inRecentWindow: captured.inRecentWindow) else {
            return .ordinary(retry: false)
        }

        // Check if this specific job type is already done
        guard !Self.jobDone(message, for: job) else { return .ordinary(retry: false) }

        // `IOS-AI-002` / `IOS-AI-003`. The job genuinely still needs its field, and
        // the guarded write-back that would deliver it CANNOT be admitted from this
        // database state — and, because the target is re-captured every attempt, will
        // not be admitted by any retry either. Everything below this line costs money
        // (the model call), battery (FTS + HTTP) or a lease slot the NSE also wants,
        // and every one of those costs would be spent on a result that is discarded at
        // `aiGuardedHeaderWrite`. Stop here instead, and let `jobCompleted` retire the
        // job for this session.
        //
        // NOT a relaxation of the refusal: nothing below would have been WRITTEN
        // anyway. The only thing that changes is that it is no longer paid for.
        if captured.admission == .structurallyRefused {
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) skipped — write target structurally unattributable (no RFC 822 Message-ID and no proven numbering)")
            return .unattributable
        }

        didLLMWorkSinceDrain = true

        // Read body text from FTS (already persisted by ActiveBodyQueue/backfill).
        // If body is missing, drop — body fetch pipeline will enqueue AI when body arrives.
        // ⚠ STAGE E1: the AI queue is keyed by `messageHeader.id`; the FTS body it
        // reads is keyed by CONTENT.
        guard let plainText = try? await SearchIndex.shared.bodyText(
            contentKey: ContentKey(rawValue: job.headerId)),
              !plainText.isEmpty else {
            // Diagnostic: distinguish failure modes to find root cause of FTS body loss
            let ftsDbReady = await SearchIndex.shared.isReady
            let hasMessageBody = (try? await dbPool.read { db in
                try HTMLCachePair.isCached(db, headerId: job.headerId)
            }) ?? false
            let ftsReason = await SearchIndex.shared.bodyTextDiagnostic(
                contentKey: ContentKey(rawValue: job.headerId))
            let diag = "bodyComplete=\(message.bodyComplete), hasMessageBody=\(hasMessageBody), ftsReady=\(ftsDbReady), fts=\(ftsReason)"
            activeAILog("[ActiveAI] No FTS body for \(Self.logId(job.headerId)) — dropping (\(diag))")
            BackgroundSyncLogger.logAIProcessing("No FTS body for \(Self.logId(job.headerId)) — dropping (\(diag))")
            BackgroundSyncLogger.logError("No FTS body: \(diag)", source: "activeAI:\(Self.logId(job.headerId))")
            return .ordinary(retry: false)
        }

        guard let account = try? await dbPool.read({ db in
            try Account.fetchOne(db, key: job.accountId)
        }) else { return .ordinary(retry: false) }

        // Device Sync probe: check if peer (TB addon) already computed this message's AI.
        // Runs ONCE per message (not per job) — writes peer summary/action/reply to GRDB so
        // individual jobs find the fields already filled and skip LLM. Matches TB architecture.
        if let rfc822 = message.rfc822MessageId, !rfc822.isEmpty {
            let probeKey = rfc822
                .replacingOccurrences(of: "<", with: "")
                .replacingOccurrences(of: ">", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !probeKey.isEmpty,
               let probeResults = await config.aiService.peerProbe([probeKey]),
               let cached = probeResults[probeKey] {
                // Write peer data to GRDB — individual jobs will find fields filled and skip LLM.
                // T4.V7 site 1: the field-wise "only if still empty" merge runs
                // against the RE-RESOLVED row, and the AI-cache write-through keys
                // off that row's own folderPath/RFC rather than the job-start
                // snapshot's.
                try? await dbPool.write { db in
                    _ = try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                        var changed = false
                        // The peer's entries for what this write takes; the row keeps those its texts hold.
                        var peerValues = PrivacyValues.empty
                        if let ps = cached.summary, msg.summaryBlurb == nil {
                            let blurb = ps.blurb.isEmpty ? nil : ps.blurb
                            if let blurb {
                                msg.summaryBlurb = blurb
                                msg.summaryTodos = ps.todos?.isEmpty == true ? nil : ps.todos
                                msg.reminderDate = ps.reminderDate?.isEmpty == true ? nil : ps.reminderDate
                                msg.reminderTime = ps.reminderTime?.isEmpty == true ? nil : ps.reminderTime
                                msg.reminderContent = ps.reminderContent?.isEmpty == true ? nil : ps.reminderContent
                                // A peer (Thunderbird) summary has no text message.
                                msg.summaryTextMessage = nil
                                peerValues = peerValues.merging(ps.values)
                                changed = true
                                BackgroundSyncLogger.logAIProcessing("DeviceSync summary HIT for \(Self.logId(job.headerId))")
                            }
                        }
                        if let pa = cached.action, msg.actionTag == nil, let tag = ActionTag(rawValue: pa) {
                            let effective = (tag == .reply && msg.isReplied) ? ActionTag.none : tag
                            msg.actionTag = effective
                            msg.tagSortOrder = effective.sortOrder
                            changed = true
                            BackgroundSyncLogger.logAIProcessing("DeviceSync action HIT for \(Self.logId(job.headerId)): \(tag.rawValue)")
                        }
                        if let pr = cached.reply, !pr.isEmpty,
                           msg.replaceSuggestion(with: ReplyResult(body: pr, textMessage: nil), ifStill: nil) {
                            peerValues = peerValues.merging(cached.replyValues)
                            changed = true
                            BackgroundSyncLogger.logAIProcessing("DeviceSync reply HIT for \(Self.logId(job.headerId))")
                        }
                        guard changed else { return }
                        msg.keepValues(adding: peerValues, patterns: try MessageHeader.storedPatterns())
                        try msg.save(db)
                        try MessageAICache.writeThrough(
                            accountId: account.id,
                            folderPath: msg.folderPath,
                            rfc822MessageId: msg.rfc822MessageId,
                            summaryBlurb: msg.summaryBlurb,
                            summaryTodos: msg.summaryTodos,
                            reminderDate: msg.reminderDate,
                            reminderTime: msg.reminderTime,
                            reminderContent: msg.reminderContent,
                            summaryTextMessage: msg.summaryTextMessage,
                            actionTag: msg.actionTag,
                            reply: msg.suggestion,
                            values: msg.storedPrivacyValues,
                            db: db
                        )
                    }
                }

                // Re-read message to pick up peer data — job may now skip LLM
                if let updated = try? await dbPool.read({ db in
                    try MessageHeader.fetchOne(db, key: job.headerId)
                }) {
                    // Re-check if this job is now done after peer data write
                    if Self.jobDone(updated, for: job) {
                        if job.jobType == .summary {
                            NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
                        }
                        return .ordinary(retry: false)
                    }
                    // Still to do (a chat job: a peer result has no text message): the executor
                    // starts from the row as the peer write left it, so the reply it stores replaces
                    // the peer's (`storeSuggestion` stores only over the value it was given).
                    message = updated
                }
            }
        }

        // NSE ownership lease: the NSE may be computing summary/action for this
        // same message RIGHT NOW (all pushes wake the NSE). Coordinate via the
        // lease columns on `nse_processed_message` to AVOID DOUBLE LLM work — but
        // NEVER by blocking. We (a) merge whatever the NSE has already staged and
        // skip our LLM if our job is satisfied (dedup), and (b) if the NSE is
        // actively claiming with nothing staged yet, DEFER and let the queue retry
        // with backoff — instead of the old up-to-28s sleep-poll that held a queue
        // slot (and, if the NSE timed out / died mid-AI, sat on the stale lease for
        // ~4s). When the NSE finishes, the merge brings its result in and a retry
        // finds the job done; if the NSE died, its lease goes stale (4s) and a retry
        // claims + computes. Reply is EXEMPT — the NSE never computes it — so it
        // never stalls behind an NSE summary/action run.
        let nseDB: DatabaseQueue? = NSEDataBridge.openStagingDB()
        var didClaimForMainApp = false
        var heartbeatTask: Task<Void, Never>?
        if let nseDB {
            let accountId = message.accountId
            let messageId = message.messageId
            // (a) Dedup — pull in any result the NSE has ALREADY staged (cheap,
            // idempotent) and skip our LLM if our job is now satisfied.
            if AIOwnershipLease.hasResult(db: nseDB, accountId: accountId, messageId: messageId) {
                await NSEDataBridge.mergeNSEStagingData()
                if let updated = try? await dbPool.read({ db in
                    try MessageHeader.fetchOne(db, key: job.headerId)
                }) {
                    // The NSE never makes a reply, so a reply job is done here only if it
                    // already was, and otherwise falls through to claim+run.
                    if Self.jobDone(updated, for: job) {
                        BackgroundSyncLogger.logAIProcessing("NSE lease HIT (\(job.jobType.rawValue)) for \(Self.logId(job.headerId))")
                        if job.jobType == .summary {
                            NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
                        }
                        return .ordinary(retry: false)
                    }
                }
            }
            // (b) If the NSE is ACTIVELY computing summary/action for this message
            // (fresh claim, nothing staged yet), DEFER — don't double-compute, don't
            // block. The queue retries with backoff; the dedup branch above catches
            // the NSE's result on a later pass, or the lease goes stale (NSE died)
            // and a retry claims below. Reply is exempt.
            if job.jobType != .reply,
               let existing = AIOwnershipLease.state(db: nseDB, accountId: accountId, messageId: messageId),
               existing.owner == .nse,
               AIOwnershipLease.isFresh(heartbeatMs: existing.heartbeatMs),
               !AIOwnershipLease.hasResult(db: nseDB, accountId: accountId, messageId: messageId) {
                BackgroundSyncLogger.logAIProcessing("NSE actively computing \(Self.logId(job.headerId)).\(job.jobType.rawValue) — defer, no block (retry)")
                return .ordinary(retry: true) // retry later — never block the queue slot on the NSE
            }
            // Phase 3 — claim for ourselves and start the heartbeat. Best-effort:
            // if the claim fails (rare — race with another fresh NSE wake), we
            // still run the LLM; the cost is one duplicate call, not correctness.
            didClaimForMainApp = AIOwnershipLease.tryClaim(
                db: nseDB, accountId: accountId, messageId: messageId, owner: .mainApp
            )
            if didClaimForMainApp {
                heartbeatTask = Task { [nseDB, accountId, messageId] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: AIOwnershipLease.heartbeatIntervalMs * 1_000_000)
                        if Task.isCancelled { break }
                        // Stop the drumbeat once the app is backgrounded — letting the
                        // lease go stale (4s) hands ownership back to NSE cleanly. A
                        // refresh racing iOS suspension is exactly what fires 0xdead10cc.
                        let backgrounded = await MainActor.run {
                            UIApplication.shared.applicationState == .background
                        }
                        if backgrounded { break }
                        AIOwnershipLease.refresh(db: nseDB, accountId: accountId, messageId: messageId, owner: .mainApp)
                    }
                }
            }
        }

        // Per-job wall clock deadline — safety net above the HTTP resource timeout.
        // Prevents any single job from consuming unbounded time (semaphore + HTTP + GRDB).
        let deadline = SyncConfig.llmJobDeadlineSeconds
        let result: Bool = await withTaskGroup(of: Bool?.self) { group in
            group.addTask { [message] in
                switch job.jobType {
                case .summary:
                    return await self.executeSummaryJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
                case .action:
                    return await self.executeActionJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
                case .reply:
                    return await self.executeReplyJob(job, message: message, plainText: plainText, account: account, target: target, config: config)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(deadline))
                return nil // sentinel: deadline fired
            }

            let first = await group.next() ?? nil
            group.cancelAll()

            if let value = first {
                return value // job completed before deadline
            }
            // The deadline task returned its nil sentinel. CAUTION: `try? await
            // Task.sleep` ALSO returns nil when its task is CANCELLED — and the AI
            // queue cancels in-flight jobs on user-activity prioritization / job
            // supersession, which fires immediately. So this branch is reached by
            // BOTH a genuine `deadline`-second timeout AND a fast cancellation.
            // Discriminate by whether we actually reached the deadline: `Task.sleep`
            // never under-sleeps, so jobMs >= deadline is a real timeout, while a
            // small jobMs is a cancellation. (Conflating them produced impossible
            // logs like "DEADLINE exceeded (254ms > 150s)".) Both still retry.
            let jobMs = Int((CFAbsoluteTimeGetCurrent() - jobT0) * 1000)
            if jobMs >= Int(deadline * 1000) {
                BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) DEADLINE exceeded (\(jobMs)ms > \(Int(deadline))s) — will retry")
            } else {
                BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) cancelled after \(jobMs)ms (deadline \(Int(deadline))s not reached) — will retry")
            }
            return true // retry
        }

        // Release lease + stop heartbeat. Conditional release (WHERE aiOwner =
        // "mainApp") means if an NSE run took over after a stale gap, we
        // won't clobber its claim.
        heartbeatTask?.cancel()
        if didClaimForMainApp, let nseDB {
            AIOwnershipLease.release(
                db: nseDB,
                accountId: message.accountId, messageId: message.messageId,
                owner: .mainApp
            )
        }

        let jobMs = Int((CFAbsoluteTimeGetCurrent() - jobT0) * 1000)
        if jobMs > 10000 {
            BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).\(job.jobType.rawValue) total wall=\(jobMs)ms retry=\(result)")
        }
        return .ordinary(retry: result)
    }

    // MARK: - Summary Job

    /// Summary generation job. Calls generateSummary() directly — Device Sync probe
    /// already ran in executeJob() and wrote peer data to GRDB.
    /// Returns true if should retry.
    private func executeSummaryJob(
        _ job: AIJob, message: MessageHeader, plainText: String,
        account: Account, target: AIWriteTarget, config: DispatchConfig
    ) async -> Bool {
        // Cache check: if summary already exists, skip LLM but still chain A.
        if Self.jobDone(message, for: job) {
            BackgroundSyncLogger.logAIProcessing("Summary cache HIT for \(Self.logId(job.headerId))")
            // Always chain A — even from cache hit
            chainActionJob(after: job)
            return false
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Summary START \(Self.logId(job.headerId))")

        let recipientStatus = await recipientStatusForJob(message, account: account)
        let isSentByUser = await sentByUser(message)

        do {
            let summary = try await config.aiService.generateSummary(
                subject: message.subject,
                from: message.from,
                fromAddress: message.fromAddress,
                date: message.date,
                bodyText: plainText,
                htmlContent: nil,
                userName: account.displayName,
                kbText: config.kbText,
                recipientStatus: recipientStatus,
                isSentByUser: isSentByUser
            )

            guard let blurb = summary.blurb, !blurb.isEmpty else {
                activeAILog("[ActiveAI] No blurb returned for \(message.messageId)")
                NotificationCenter.default.post(name: .aiDidFailForMessage, object: job.headerId)
                return false
            }

            // T4.V7 site 2. A `.dropped` (or a thrown write, which maps to it here
            // exactly as the pre-existing `try?` already swallowed one) fires NO
            // success side effect and is NOT a self-declared success: `jobCompleted`
            // re-reads GRDB, finds `summaryBlurb` still empty, and re-drives the job
            // — the queue's own "GRDB is the arbiter" contract, unchanged.
            let outcome = (try? await dbPool.write { db in
                try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                    msg.summaryBlurb = blurb
                    msg.summaryTodos = summary.todos
                    msg.reminderDate = summary.reminderDate
                    msg.reminderTime = summary.reminderTime
                    msg.reminderContent = summary.reminderContent
                    msg.summaryTextMessage = summary.textMessage
                    // Stored as answered, each hidden value its token, with the entries for them.
                    msg.keepValues(adding: summary.values, patterns: try MessageHeader.storedPatterns())
                    try msg.save(db)

                    try MessageAICache.writeThrough(
                        accountId: account.id,
                        folderPath: msg.folderPath,
                        rfc822MessageId: msg.rfc822MessageId,
                        summaryBlurb: blurb,
                        summaryTodos: summary.todos,
                        reminderDate: summary.reminderDate,
                        reminderTime: summary.reminderTime,
                        reminderContent: summary.reminderContent,
                        summaryTextMessage: summary.textMessage,
                        values: summary.values,
                        db: db
                    )
                }
            }) ?? .dropped
            guard outcome == .written else {
                BackgroundSyncLogger.logAIProcessing("Summary write DROPPED (captured identity moved) for \(Self.logId(job.headerId))")
                return false
            }
            // A chat summary the model answered without a text message: asking again would get the
            // same answer and cost a model call every backoff, or at every sync start. Terminal for
            // this process (`textlessChatJobs`); `jobCompleted` retires it.
            if job.forChat && summary.textMessage == nil {
                textlessChatJobs.insert(job)
                tellGivenUp(job, summarized: true)
                BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).summary chat summary answered without a text message — not asked again in this process")
            }

            NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
            await AISubscriptionGate.shared.openGate()
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.logAIProcessing("Summary complete for \(Self.logId(job.headerId)) in \(elapsed)ms")

            // Always chain A after summary completes
            chainActionJob(after: job)
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            activeAILog("[ActiveAI] Summary failed for \(message.messageId): \(error)")
            BackgroundSyncLogger.logAIProcessing("Summary FAILED for \(Self.logId(job.headerId)) after \(elapsed)ms: \(error.localizedDescription)")
            if giveUp(job, after: error, summarized: message.summaryBlurb?.isEmpty == false) {
                NotificationCenter.default.post(name: .aiDidFailForMessage, object: job.headerId)
                return false
            }
            if Self.isSubscriptionError(error) {
                await AISubscriptionGate.shared.closeGate()
                return false
            }
            NotificationCenter.default.post(name: .aiDidFailForMessage, object: job.headerId)
            return true
        }

        return false
    }

    /// "cc" needs positive evidence: the RECEIVING account's address in the
    /// Cc header (claim set). All registered accounts feed the suppress set
    /// only — a cross-account To/From hit prevents a claim, never makes one.
    private func recipientStatusForJob(_ message: MessageHeader, account: Account) async -> String {
        let allAccountEmails = (try? await dbPool.read { db in
            try Account.fetchAll(db).map(\.emailAddress)
        }) ?? []
        return PromptVariables.classifyRecipientStatus(
            toField: message.to, ccField: message.cc, fromField: message.fromAddress,
            claimEmails: [account.emailAddress], suppressEmails: allAccountEmails
        )
    }

    /// The user wrote this email, as the chat decides it (`ChatThread`): it is from one of the
    /// user's addresses, or it sits in a Sent folder. A chat summarizes the user's own emails too,
    /// and their text message is then in the user's voice.
    private func sentByUser(_ message: MessageHeader) async -> Bool {
        let found = try? await dbPool.read { db in
            let addresses = try Account.fetchAll(db).map(\.emailAddress)
            let role = try Folder.fetchOne(db, key: message.folderId)?.role
            return (addresses, role)
        }
        guard let (addresses, role) = found else { return false }
        return PromptVariables.isSentByUser(fromAddress: message.fromAddress, userAddresses: addresses, inSentFolder: role == .sent)
    }

    // MARK: - Action Job

    /// Action classification job. Chained by summary job on completion — summary
    /// is guaranteed to exist. Also enqueued by repopulate for crash recovery.
    /// Returns true if should retry.
    private func executeActionJob(
        _ job: AIJob, message: MessageHeader, plainText: String,
        account: Account, target: AIWriteTarget, config: DispatchConfig
    ) async -> Bool {
        // Re-read to get latest state (summary may have been written by summary job)
        guard let msg = try? await dbPool.read({ db in
            try MessageHeader.fetchOne(db, key: job.headerId)
        }) else { return false }

        // Cache check: if action already exists, skip LLM
        guard msg.actionTag == nil else {
            BackgroundSyncLogger.logAIProcessing("Action cache HIT for \(Self.logId(job.headerId))")
            return false
        }

        // No summary yet? Drop — S job will chain A when it completes.
        guard let blurb = msg.summaryBlurb, !blurb.isEmpty else {
            BackgroundSyncLogger.logAIProcessing("Action skipped (no summary yet) \(Self.logId(job.headerId))")
            return false
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Action START \(Self.logId(job.headerId))")

        let recipientStatus = await recipientStatusForJob(msg, account: account)

        do {
            let existingSummary = SummaryResult(
                blurb: msg.summaryBlurb,
                todos: msg.summaryTodos,
                reminderDate: msg.reminderDate,
                reminderTime: msg.reminderTime,
                reminderContent: msg.reminderContent,
                textMessage: msg.summaryTextMessage,
                // Stored AI text: sent with the row's entries, so its own tokens are carried.
                values: msg.storedPrivacyValues
            )
            let action = try await config.aiService.classifyAction(
                subject: msg.subject,
                from: msg.from,
                fromAddress: msg.fromAddress,
                bodyText: plainText,
                htmlContent: nil,
                summary: existingSummary,
                userName: account.displayName,
                actionPrompt: config.actionPrompt,
                recipientStatus: recipientStatus
            )
            if let action {
                // T4.V7 site 3. The `?? action` false-success is REMOVED — reporting
                // the requested tag as landed when nothing was written is precisely
                // the misattribution this guards.
                let written: (outcome: AIWriteOutcome, effective: ActionTag)? =
                    try? await dbPool.write { db in
                        var effective = action
                        let outcome = try AccountManager.aiGuardedHeaderWrite(db, target: target) { updMsg, db in
                            // An AI answer only fills an empty tag: one set during the model call
                            // (the user's, a notification's) stays, in the row and in the cache.
                            if let kept = updMsg.actionTag {
                                effective = kept
                                return
                            }
                            let resolved = (action == .reply && updMsg.isReplied) ? ActionTag.none : action
                            effective = resolved
                            updMsg.actionTag = resolved
                            updMsg.tagSortOrder = resolved.sortOrder
                            try updMsg.save(db)
                            try MessageAICache.writeThrough(
                                accountId: account.id,
                                folderPath: updMsg.folderPath,
                                rfc822MessageId: updMsg.rfc822MessageId,
                                actionTag: action,
                                db: db
                            )
                        }
                        return (outcome, effective)
                    }
                guard let written, written.outcome == .written else {
                    BackgroundSyncLogger.logAIProcessing("Action write DROPPED (captured identity moved) for \(Self.logId(job.headerId))")
                    return false
                }
                let effectiveAction = written.effective
                if effectiveAction != action {
                    activeAILog("[ReplyDetect] ActiveAI action: reply→none for \(message.messageId)")
                }
                NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
                let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                activeAILog("[ActiveAI] Action for \(message.messageId): \(effectiveAction.displayName) in \(elapsed)ms")
                BackgroundSyncLogger.logAIProcessing("Action complete for \(Self.logId(job.headerId)) in \(elapsed)ms")
                await AISubscriptionGate.shared.openGate()
            }
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            activeAILog("[ActiveAI] Action failed for \(message.messageId): \(error)")
            BackgroundSyncLogger.logAIProcessing("Action FAILED for \(Self.logId(job.headerId)) after \(elapsed)ms: \(error.localizedDescription)")
            if giveUp(job, after: error) { return false }
            if Self.isSubscriptionError(error) {
                await AISubscriptionGate.shared.closeGate()
                return false
            }
            return true // transient error — retry
        }

        return false
    }

    // MARK: - Reply Job

    /// Reply precompute job. Independent of summary/action — uses body text directly.
    /// Returns true if should retry.
    private func executeReplyJob(
        _ job: AIJob, message: MessageHeader, plainText: String,
        account: Account, target: AIWriteTarget, config: DispatchConfig
    ) async -> Bool {
        // Cache check: if the reply this job asks for already exists, skip LLM. A chat job asks again
        // over a stored reply that has no text message (`replyDone`).
        if Self.jobDone(message, for: job) {
            BackgroundSyncLogger.logAIProcessing("Reply cache HIT for \(Self.logId(job.headerId))")
            return false
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Reply START \(Self.logId(job.headerId))")

        do {
            let answered = try await config.aiService.processReply(
                messageId: message.messageId,
                rfc822MessageId: message.rfc822MessageId,
                accountEmail: account.emailAddress,
                subject: message.subject,
                from: message.from,
                fromAddress: message.fromAddress,
                to: message.to,
                cc: message.cc,
                date: message.date,
                bodyText: plainText,
                htmlContent: nil,
                userName: account.displayName,
                kbText: config.kbText,
                compositionPrompt: config.compositionPrompt,
                // A peer (Thunderbird) reply has no text message: a chat job asks the model.
                askPeer: !job.forChat
            )
            if let answered {
                // Stored as answered, each hidden value its token, with its entries.
                let reply = answered.stored
                // T4.V7 site 4.
                // Stored only over what this job read as it started (none, or the filtered
                // sentinel): a reply or an edit stored while it waited wins.
                let expected = message.suggestionAsShown
                let outcome = (try? await dbPool.write { db in
                    try AccountManager.storeSuggestion(
                        reply, values: answered.values, replacing: expected, target: target, generatedAt: Date(), db: db)
                }) ?? .dropped
                guard outcome == .written else {
                    BackgroundSyncLogger.logAIProcessing("Reply write DROPPED (identity moved or a newer suggestion stored) for \(Self.logId(job.headerId))")
                    return false
                }
                // A chat reply the model answered without a text message: asking again would get the
                // same answer and cost a model call every backoff, or at every sync start. Terminal for
                // this process (`textlessChatJobs`); `jobCompleted` retires it.
                if job.forChat && !reply.body.isEmpty && reply.textMessage == nil {
                    textlessChatJobs.insert(job)
                    BackgroundSyncLogger.logAIProcessing("[JOB] \(Self.logId(job.headerId)).reply chat reply answered without a text message — not asked again in this process")
                }
                if DebugModeManager.isLoggingEnabled() {
                    print("[ActiveAI] Reply \(reply.body.isEmpty ? "filtered (sentinel)" : "precomputed") for \(message.messageId)")
                }
                let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                BackgroundSyncLogger.logAIProcessing("Reply \(reply.body.isEmpty ? "filtered (sentinel)" : "precomputed") for \(Self.logId(job.headerId)) in \(elapsed)ms")
                NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
                await AISubscriptionGate.shared.openGate()
            }
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            activeAILog("[ActiveAI] Reply failed for \(message.messageId): \(error)")
            BackgroundSyncLogger.logAIProcessing("Reply FAILED for \(Self.logId(job.headerId)) after \(elapsed)ms: \(error.localizedDescription)")
            giveUp(job, after: error)
            if Self.isSubscriptionError(error) {
                await AISubscriptionGate.shared.closeGate()
            }
        }

        return false
    }

    /// Whether `error` ends `job` for this process: asking again would send the same email and most likely get the
    /// same answer. Every other failure is asked again. A tag is chosen from the summary: when none is stored
    /// (`summarized`) and none comes, the tag's job ends too, or it would wait for the summary without an end.
    @discardableResult
    private func giveUp(_ job: AIJob, after error: any Error, summarized: Bool = false) -> Bool {
        let over = job.jobType == .summary && !summarized ? [job, Self.chainedActionJob(after: job)] : [job]
        switch error {
        case is PrivacyFilterError: privacyRefusedJobs.formUnion(over)
        case is UnreadableAnswerError: unreadableJobs.formUnion(over)
        default: return false
        }
        tellGivenUp(job, summarized: summarized)
        NotificationCenter.default.post(name: .messageDataDidChange, object: job.headerId)
        return true
    }

    /// Tells the views' value that `job` is over (`givenUp`); its caller posts the change.
    nonisolated func tellGivenUp(_ job: AIJob, summarized: Bool = false) {
        givenUpNow.withLock {
            $0.over.add(job, summarized: summarized)
            $0.shown.add(job, summarized: summarized)
        }
    }

    /// The paused jobs are now `jobs`: tells the views of each email that gained or lost one. A sync start queues and
    /// drops the same jobs again, which changes nothing here.
    private func setPaused(_ jobs: Set<AIJob>) {
        let changed = pausedJobs.symmetricDifference(jobs)
        guard !changed.isEmpty else { return }
        pausedJobs = jobs
        givenUpNow.withLock { now in
            now.shown = now.over
            for job in jobs { now.shown.add(job) }
        }
        for id in Set(changed.map(\.headerId)) { NotificationCenter.default.post(name: .messageDataDidChange, object: id) }
    }

    // MARK: - Subscription Error Detection

    /// Returns true if the error indicates the user needs an active subscription (402 or 403).
    private static func isSubscriptionError(_ error: any Error) -> Bool {
        if case BackendError.requestFailed(statusCode: 402) = error { return true }
        if case BackendError.forbidden = error { return true }
        return false
    }
}
