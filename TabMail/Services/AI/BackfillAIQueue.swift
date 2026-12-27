/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Durable queue for fire-and-forget LLM refinement jobs:
/// - `.actionRefine` — `autoUpdateUserPromptOnTag` (tag teach → `user_action.md` patch).
/// - `.kbRefine`     — `refineKB` on chat session idle-expiry (session turns → `user_kb.md`).
///
/// Each job is snapshotted into the `pendingAIRefinement` GRDB table at enqueue time
/// (the source message or chat session may vanish before drain — we must survive).
/// In-memory `QueueStorage<String>` tracks in-flight dedupKeys; backoff + retry count
/// are in-memory too and reset on launch. Row existence = work to do; row deletion = done.
///
/// Pattern mirrors `BackfillBodyQueue` / `BackfillEmbeddingQueue` / `ActiveAIQueue`:
/// `scheduleDispatch` (debounced) + `cancelAllInFlight` + `awaitDrain` + `repopulateOnDrain`
/// safety net. `maxActiveBatches = 1` because `PromptStore` mutations serialize at the
/// MainActor boundary and refinement throughput need is low.
actor BackfillAIQueue {
    static let shared = BackfillAIQueue()

    /// The service an action refine runs on; tests give the queue one with a mock backend.
    private let ai: AIService

    /// Runs a chat's notes refine; tests give the queue one with a mock backend.
    private let kbRefiner: KBRefinementService

    /// Who is signed in to TabMail. An entry is made only while somebody is, carries that account, and goes out only for it.
    private let signedInUser: @Sendable () -> TabMailAuthService.SignedInUser

    init(ai: AIService = .shared, kbRefiner: KBRefinementService = .shared,
         signedInUser: @escaping @Sendable () -> TabMailAuthService.SignedInUser = { TabMailAuthService.signedInUser() }) {
        self.ai = ai
        self.kbRefiner = kbRefiner
        self.signedInUser = signedInUser
    }

    // MARK: - State

    /// dedupKeys awaiting drain. FIFO, in-memory only; GRDB is the durability layer.
    private var storage = QueueStorage<String>()

    /// Per-dedupKey next-attempt time. Filtered during candidate collection.
    private(set) var backoff: [String: Date] = [:]
    private var backoffRetryCount: [String: Int] = [:]
    /// Per-dedupKey count of the waits that used no try (`waitWithoutRetry`); it only makes them longer.
    private var waits: [String: Int] = [:]

    private var debounceTask: Task<Void, Never>?
    private var connectivityWatchTask: Task<Void, Never>?

    /// Always 0 or 1 — sequential drain. See class-level rationale.
    private var activeBatchCount = 0
    private let maxActiveBatches = 1

    // Background-tagged: deep-backfill AI writes yield to foreground/UI work.
    private var dbPool: PrioritizedDatabase { AppDatabase.backgroundPool }

    // MARK: - Public API — enqueue

    /// Enqueue a tag-teach refinement. UPSERTs on `dedupKey` so re-teaching the
    /// same (message, tag) supersedes the earlier snapshot in place.
    /// Errors are caught and logged (matches `AccountManager.queueTagWrite` pattern).
    func enqueueActionRefine(_ snapshot: ActionRefineSnapshot) async {
        guard !snapshot.isDemoSample else {
            BackgroundSyncLogger.logBackfillAI("skip actionRefine dedupKey=\(snapshot.dedupKey) reason=demo-sample")
            return
        }
        guard case .user(let userId) = signedInUser() else {
            BackgroundSyncLogger.logBackfillAI("skip actionRefine dedupKey=\(snapshot.dedupKey) reason=not-signed-in")
            return
        }
        var snapshot = snapshot
        snapshot.tabMailUserId = userId
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let row = try PendingAIRefinement.make(snapshot, now: now)
            try await dbPool.write { db in try row.insert(db) }
            BackgroundSyncLogger.logBackfillAI("enqueue actionRefine dedupKey=\(snapshot.dedupKey)")
        } catch {
            // Suspension abort (ADR-IOS-041) is benign — re-enqueued on next wake.
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logBackfillAI("enqueue actionRefine FAILED dedupKey=\(snapshot.dedupKey) error=\(error)")
            }
            return
        }
        storage.forgetCompleted(snapshot.dedupKey)
        _ = storage.enqueue(snapshot.dedupKey)
        scheduleDispatch()
    }

    /// Enqueue a KB-refine on session-end. UPSERTs on sessionId so repeated
    /// idle-expiries for the same session collapse into one row.
    func enqueueKBRefine(_ snapshot: KBRefineSnapshot) async {
        guard case .user(let userId) = signedInUser() else {
            BackgroundSyncLogger.logBackfillAI("skip kbRefine dedupKey=\(snapshot.dedupKey) reason=not-signed-in")
            return
        }
        var snapshot = snapshot
        snapshot.tabMailUserId = userId
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let row = try PendingAIRefinement.make(snapshot, now: now)
            try await dbPool.write { db in try row.insert(db) }
            BackgroundSyncLogger.logBackfillAI("enqueue kbRefine dedupKey=\(snapshot.dedupKey) turns=\(snapshot.turns.count)")
        } catch {
            // Suspension abort (ADR-IOS-041) is benign — re-enqueued on next wake.
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logBackfillAI("enqueue kbRefine FAILED dedupKey=\(snapshot.dedupKey) error=\(error)")
            }
            return
        }
        storage.forgetCompleted(snapshot.dedupKey)
        _ = storage.enqueue(snapshot.dedupKey)
        scheduleDispatch()
    }

    // MARK: - Public API — lifecycle

    /// Launch + foreground. TTL sweep, then load queued dedupKeys into QueueStorage.
    func repopulateFromDatabase() async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let cutoff = now - SyncConfig.backfillAIJobTTLMillis

        // 1. TTL sweep.
        var dropped = 0
        do {
            dropped = try await dbPool.write { db -> Int in
                try db.execute(
                    sql: "DELETE FROM pendingAIRefinement WHERE createdAt < ?",
                    arguments: [cutoff]
                )
                return db.changesCount
            }
        } catch {
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logBackfillAI("repopulate TTL sweep FAILED error=\(error)")
            }
        }

        // 2. Load remaining rows FIFO into QueueStorage.
        var loaded = 0
        do {
            let keys: [String] = try await dbPool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT dedupKey FROM pendingAIRefinement
                    ORDER BY createdAt ASC
                """)
            }
            loaded = storage.enqueueBatch(keys)
        } catch {
            BackgroundSyncLogger.logBackfillAI("repopulate load FAILED error=\(error)")
            return
        }

        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        BackgroundSyncLogger.logBackfillAI("repopulateFromDatabase loaded=\(loaded) droppedTTL=\(dropped) (\(ms)ms)")

        // Re-kick on every wake — covers items left pending by a suspend-abandoned
        // cycle (ADR-IOS-046), which `loaded` (new rows only) would miss.
        if storage.pendingCount > 0 { scheduleDispatch() }
    }

    /// Every waiting entry is taken up again at once, whatever its back-off: after a sign-out, where `processOne` drops
    /// it, and on leaving Settings > API Keys, where the user's own key may have changed.
    func retryNow() async {
        cancelAllInFlight()
        await repopulateFromDatabase()
    }

    /// Foreground-return: wipe in-memory state. GRDB rows are preserved —
    /// the next `repopulateFromDatabase` re-loads them.
    func cancelAllInFlight() {
        let depth = storage.count
        storage.cancelAllInFlight()
        backoff.removeAll()
        backoffRetryCount.removeAll()
        waits.removeAll()
        debounceTask?.cancel()
        debounceTask = nil
        connectivityWatchTask?.cancel()
        connectivityWatchTask = nil
        if depth > 0 {
            BackgroundSyncLogger.logBackfillAI("cancelAllInFlight depth=\(depth) (GRDB rows preserved)")
        }
    }

    /// BGProcessing / tests: wait until nothing is left to do now: no batch runs, and every entry still queued waits for
    /// its next attempt. The background job's older mail comes after this, so an entry that can't go out must not hold it.
    func awaitDrain() async {
        let t0 = CFAbsoluteTimeGetCurrent()
        var lastHeartbeat = t0
        while true {
            let waiting = backoff.values.count { $0 > Date() }
            if storage.count <= waiting && activeBatchCount == 0 { break }
            if Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(200))
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastHeartbeat >= 5.0 {
                let elapsed = Int(now - t0)
                BackgroundSyncLogger.logBGProcessing(
                    "BackfillAI draining... (depth=\(storage.count), active=\(activeBatchCount), elapsed=\(elapsed)s)"
                )
                lastHeartbeat = now
            }
        }
    }

    var isIdle: Bool {
        storage.isEmpty && activeBatchCount == 0
    }

    // MARK: - Dispatch (private)

    private func scheduleDispatch() {
        guard activeBatchCount < maxActiveBatches else { return }
        guard storage.pendingCount > 0 else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            await self?.dispatchBatch()
        }
    }

    private func scheduleDispatchOnReconnect() {
        guard connectivityWatchTask == nil else { return }
        connectivityWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                if NetworkMonitor.checkConnected() {
                    await self?.scheduleDispatch()
                    await self?.clearConnectivityWatch()
                    return
                }
            }
        }
    }

    private func clearConnectivityWatch() {
        connectivityWatchTask = nil
    }

    private func dispatchBatch() async {
        debounceTask = nil

        // Demo gate (ADR-IOS-038): defer ALL refinement drains while demo is
        // active. A real session's queued KB/action refine would otherwise run
        // against the DEMO prompt overlay (wrong merge base, result written to
        // the soon-deleted demo keys) and authenticate via the demo token.
        // Rows stay queued; the next dispatch trigger after exit drains them.
        guard DemoModeStore.isDemoActive == false else {
            BackgroundSyncLogger.logBackfillAI("dispatch deferred: demo mode active")
            return
        }

        // Network gate. Signed out, the entries are only dropped, which needs none.
        guard NetworkMonitor.checkConnected() || signedInUser() == .nobody else {
            if !storage.isEmpty { scheduleDispatchOnReconnect() }
            return
        }
        guard activeBatchCount < maxActiveBatches else { return }

        // ADR-IOS-046: abandon if the GRDB pool is suspended — refinement writes
        // would only abort; the queue re-dispatches on the next wake.
        guard !DatabaseSuspension.isSuspended else {
            #if DEBUG
            BackgroundSyncLogger.logDebug("[BackfillAI] DB suspended — abandoning dispatch (ADR-IOS-046)")
            #endif
            return
        }

        // Pause the whole batch while a privileged merge holds the gate.
        await PriorityGate.shared.yield("backfill-ai")

        // Collect candidates; drop those still in backoff.
        let rawCandidates = storage.collectCandidates(
            maxJobs: storage.activeJobs + SyncConfig.backfillAIBatchSize
        )
        let nowDate = Date()
        var candidates: [String] = []
        for key in rawCandidates {
            if let nextAttempt = backoff[key], nextAttempt > nowDate {
                // Not yet ready — release back to queue without retry bump.
                storage.releaseInFlightOnly(key)
            } else {
                candidates.append(key)
            }
        }
        guard !candidates.isEmpty else {
            // All candidates were in backoff — re-schedule a bit later.
            if storage.pendingCount > 0 {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(SyncConfig.backfillAIBackoffInitial))
                    await self?.scheduleDispatch()
                }
            }
            return
        }

        activeBatchCount += 1
        // NOTE: no defer decrement — we must decrement BEFORE the idle check
        // below so that `scheduleDispatch` (called from `repopulateOnDrain` if
        // it finds orphan rows) passes its `activeBatchCount < maxActiveBatches`
        // gate. Matches `BackfillBodyQueue`'s pattern (line 354 + idle check).
        // No early return exists between here and the decrement, so explicit
        // decrement is safe.

        for key in candidates {
            await processOne(dedupKey: key)
        }

        // Power-aware inter-batch delay.
        let delay = await BackfillProfile.current().interCycleActiveDelay
        if delay > 0 {
            try? await Task.sleep(for: .seconds(delay))
        }

        activeBatchCount -= 1

        if storage.pendingCount > 0 {
            scheduleDispatch()
        } else if storage.isEmpty && activeBatchCount == 0 {
            // Drain-time safety net — catches rows written to GRDB but missed
            // by the push-path enqueue (crash between insert and enqueue, etc.).
            await repopulateOnDrain()
        }
    }

    // MARK: - Per-item processing

    func processOne(dedupKey: String) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let retryCount = storage.retryCount(for: dedupKey)
        BackgroundSyncLogger.logBackfillAI("claim dedupKey=\(dedupKey) retry=\(retryCount)")

        // Fetch row from GRDB.
        let row: PendingAIRefinement?
        do {
            row = try await dbPool.read { db in
                try PendingAIRefinement.fetchOne(db, key: dedupKey)
            }
        } catch {
            BackgroundSyncLogger.logBackfillAI("fetch FAILED dedupKey=\(dedupKey) error=\(error) — transient")
            await handleTransient(dedupKey: dedupKey, error: error)
            return
        }

        guard let row else {
            // Row vanished (e.g., TTL sweep raced). Treat as completed.
            _ = storage.batchItemCompleted(
                dedupKey,
                shouldRetry: false,
                maxRetries: SyncConfig.maxQueueRetries
            )
            forgetWaiting(dedupKey)
            BackgroundSyncLogger.logBackfillAI("skip dedupKey=\(dedupKey) reason=row-missing")
            return
        }

        guard let jobType = BackfillAIJobType(rawValue: row.jobType) else {
            await drop(dedupKey, reason: "unknown-jobType=\(row.jobType)")
            return
        }

        // An entry goes out only for the TabMail account that made it. Signed out, under another account, or with no
        // account in it (made before it was kept), it is dropped.
        let user = signedInUser()
        guard user != .unknown else {
            waitWithoutRetry(dedupKey, reason: "sign-in unreadable")
            return
        }
        guard let owner = row.tabMailUserId, user == .user(owner) else {
            await drop(dedupKey, reason: user == .nobody ? "signed-out" : "not-this-account")
            return
        }

        // Dispatch.
        do {
            try await AIRequestLimits.$queueJob.withValue(true) { try await dispatch(row, jobType: jobType) }
        } catch {
            // The request failed, or its answer was cut off: the entry stays and is tried again, within the limits. An
            // entry that can't be read ends the same way.
            await handleTransient(dedupKey: dedupKey, error: error)
            return
        }

        // Success path. The refinement functions handle their own
        // skip/conflict/merge cases internally and log. We treat any normal
        // return as "done"; delete the row.
        await deleteRow(dedupKey: dedupKey)
        _ = storage.batchItemCompleted(
            dedupKey,
            shouldRetry: false,
            maxRetries: SyncConfig.maxQueueRetries
        )
        forgetWaiting(dedupKey)
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        BackgroundSyncLogger.logBackfillAI("success dedupKey=\(dedupKey) latencyMs=\(ms)")
    }

    /// Deletes an entry that will never go out.
    private func drop(_ dedupKey: String, reason: String) async {
        BackgroundSyncLogger.logBackfillAI("drop dedupKey=\(dedupKey) reason=\(reason)")
        await deleteRow(dedupKey: dedupKey)
        _ = storage.batchItemCompleted(dedupKey, shouldRetry: false, maxRetries: SyncConfig.maxQueueRetries)
        forgetWaiting(dedupKey)
    }

    private func forgetWaiting(_ dedupKey: String) {
        backoff.removeValue(forKey: dedupKey)
        backoffRetryCount.removeValue(forKey: dedupKey)
        waits.removeValue(forKey: dedupKey)
    }

    /// The wait before attempt `n`: it doubles, up to the cap. Also `AIRequestLimits`' wait when a provider names none.
    static func delay(_ n: Int) -> TimeInterval {
        min(SyncConfig.backfillAIBackoffInitial * pow(2.0, Double(n)), SyncConfig.backfillAIBackoffCap)
    }

    /// Leaves an entry waiting for a condition that is not its own failure, so no try is used: until `until` when that is
    /// known, else for the doubling wait.
    private func waitWithoutRetry(_ dedupKey: String, reason: String, until: Date? = nil) {
        BackgroundSyncLogger.logBackfillAI("wait dedupKey=\(dedupKey) reason=\(reason)")
        let n = waits[dedupKey] ?? 0
        waits[dedupKey] = n + 1
        backoff[dedupKey] = until ?? Date().addingTimeInterval(Self.delay(n))
        storage.releaseInFlightOnly(dedupKey)
    }

    private func handleTransient(dedupKey: String, error: Error) async {
        // `notConnectedToInternet` is also what a request ends with when its sign-in can't be renewed now
        // (`BackendClient.refuseWithoutSignIn`).
        guard NetworkMonitor.checkConnected(), (error as? URLError)?.code != .notConnectedToInternet else {
            waitWithoutRetry(dedupKey, reason: "no connection or no token now")
            return
        }
        // No try can succeed any more. The sign-out that follows drops the entry, as every sign-out does (`processOne`).
        if error is SignInEndedError {
            waitWithoutRetry(dedupKey, reason: "sign-in ended")
            return
        }
        // The provider of the user's own key refuses every request, not this entry (ios#2115). With a rejected key the
        // next attempts send nothing (`AIRequestLimits`) until the key changes.
        if error is BYOKKeyRejectedError {
            waitWithoutRetry(dedupKey, reason: "own key rejected")
            return
        }
        if let limited = error as? BYOKRateLimitedError {
            waitWithoutRetry(dedupKey, reason: "own key's provider limits requests", until: limited.until)
            return
        }
        let prior = backoffRetryCount[dedupKey] ?? 0
        let next = prior + 1
        if next > SyncConfig.maxQueueRetries {
            BackgroundSyncLogger.logBackfillAI("drop dedupKey=\(dedupKey) reason=retries-exhausted (\(next))")
            await deleteRow(dedupKey: dedupKey)
            storage.removeFromQueue(dedupKey)
            forgetWaiting(dedupKey)
            return
        }
        let delay = Self.delay(next)
        backoffRetryCount[dedupKey] = next
        backoff[dedupKey] = Date().addingTimeInterval(delay)
        _ = storage.batchItemCompleted(
            dedupKey,
            shouldRetry: true,
            maxRetries: SyncConfig.maxQueueRetries
        )
        BackgroundSyncLogger.logBackfillAI(
            "transientFail dedupKey=\(dedupKey) retry=\(next) backoffSec=\(Int(delay)) error=\(error)"
        )
    }

    private func deleteRow(dedupKey: String) async {
        do {
            try await dbPool.write { db in
                try db.execute(
                    sql: "DELETE FROM pendingAIRefinement WHERE dedupKey = ?",
                    arguments: [dedupKey]
                )
            }
        } catch {
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logBackfillAI("delete FAILED dedupKey=\(dedupKey) error=\(error)")
            }
        }
    }

    // MARK: - Dispatchers

    /// Runs `row`'s job.
    /// Throws when its request failed or the row's payload does not decode; the caller tries again, within the limits.
    func dispatch(_ row: PendingAIRefinement, jobType: BackfillAIJobType) async throws {
        switch jobType {
        case .actionRefine:
            let snap = try row.decodeActionRefine()
            try await dispatchActionRefine(snap)
        case .kbRefine:
            let snap = try row.decodeKBRefine()
            try await kbRefiner.refineKB(sessionTurns: snap.toChatTurns())
        }
    }

    func dispatchActionRefine(_ s: ActionRefineSnapshot) async throws {
        // DS-AI step 1: the rules read in one brief hold of the prompt store. Skipped while their upgrade is
        // unsaved (DS-UNSAVED-UPGRADE) or while busy: the refine is expendable. The queue only orders the AI
        // calls and holds nothing of the store (DS-REFINE-QUEUE).
        let read = await PromptStore.shared.readBeforeAI(.action, "action-rule refine")
        guard case .read(let actionCapture) = read else {
            BackgroundSyncLogger.logBackfillAI("skip actionRefine dedupKey=\(s.dedupKey) reason=\(read)")
            return
        }
        // The email's body, read here as a scan source for the privacy filter.
        var emailBody: String?
        if let key = s.contentKey {
            emailBody = try? await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: key))
        }
        try await ai.autoUpdateUserPromptOnTag(
            subject: s.subject,
            from: s.from,
            summaryBlurb: s.summaryBlurb,
            summaryTodos: s.summaryTodos,
            summaryValues: PrivacyValues(json: s.privacyValues),
            originalAction: s.originalAction,
            userManualTag: s.userManualTag ?? "",
            actionCapture: actionCapture,
            emailBody: emailBody
        )
    }

    // MARK: - Drain-time safety net

    /// Re-query GRDB after the queue empties to catch any rows the push path
    /// missed (crash between INSERT and `storage.enqueue`, etc.). Only called
    /// when `storage.isEmpty && activeBatchCount == 1` (we still hold the slot
    /// via the defer), so no in-flight overlap.
    private func repopulateOnDrain() async {
        do {
            let keys: [String] = try await dbPool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT dedupKey FROM pendingAIRefinement
                    ORDER BY createdAt ASC
                """)
            }
            guard !keys.isEmpty else { return }
            let added = storage.enqueueBatch(keys)
            if added > 0 {
                BackgroundSyncLogger.logBackfillAI("repopulateOnDrain enqueued \(added) items")
                scheduleDispatch()
            }
        } catch {
            BackgroundSyncLogger.logBackfillAI("repopulateOnDrain FAILED error=\(error)")
        }
    }
}
