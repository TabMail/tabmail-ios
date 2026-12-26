/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import UIKit
@preconcurrency import BackgroundTasks
import Network
import Synchronization

/// Thread-safe context shared between a BGTask's processing body and its
/// expiration handler. `@unchecked Sendable` lets it be freely captured across
/// isolation domains without triggering Swift 6 region-based sending errors.
/// NSLock provides the actual thread safety.
final class BGTaskContext: @unchecked Sendable {
    private var _expired = false
    private var _completed = false
    private var _task: Task<Void, Never>?
    private let lock = NSLock()
    let label: String
    private let completion: @Sendable (Bool) -> Void
    #if DEBUG
    private let cancelQueuesHook: (@Sendable (Bool) async -> Void)?
    private let suspendHook: (@Sendable (String) -> Void)?

    init(
        label: String,
        completion: @escaping @Sendable (Bool) -> Void,
        cancelQueues: @escaping @Sendable (Bool) async -> Void,
        suspend: @escaping @Sendable (String) -> Void
    ) {
        self.label = label
        self.completion = completion
        cancelQueuesHook = cancelQueues
        suspendHook = suspend
    }
    #endif

    init(label: String, completion: @escaping @Sendable (Bool) -> Void) {
        self.label = label
        self.completion = completion
        #if DEBUG
        cancelQueuesHook = nil
        suspendHook = nil
        #endif
        BackgroundSyncLogger.logDebug("[BGTaskCtx:\(label)] created on thread \(Thread.current)")
    }

    var expired: Bool {
        lock.withLock { _expired }
    }

    /// Atomically choose the sole completion/rescheduling owner. Invoke BGTask
    /// APIs outside the lock; expiration may run on an arbitrary system thread.
    func claimCompletion(success: Bool) -> Bool? {
        lock.withLock {
            guard !_completed else { return nil }
            _completed = true
            return success && !_expired
        }
    }

    /// Delivers the external callback only for the atomic terminal claimant.
    func complete(success: Bool) -> Bool? {
        guard let result = claimCompletion(success: success) else { return nil }
        completion(result)
        return result
    }

    #if DEBUG
    func waitForTaskForTesting() async {
        let task = lock.withLock { _task }
        await task?.value
    }
    #endif

    func cancelQueues(inboxOnly: Bool) async {
        #if DEBUG
        if let cancelQueuesHook {
            await cancelQueuesHook(inboxOnly)
            return
        }
        #endif
        await SyncScheduler.cancelAllInFlightQueues(inboxOnly: inboxOnly)
    }

    func suspendDatabases(reason: String) {
        #if DEBUG
        if let suspendHook {
            suspendHook(reason)
            return
        }
        #endif
        DatabaseSuspension.postSuspendImmediately(reason: reason)
    }

    /// Mark as expired and cancel the processing task (if registered).
    func expire() {
        BackgroundSyncLogger.logDebug("[BGTaskCtx:\(label)] expire() called on thread \(Thread.current), isMainThread=\(Thread.isMainThread)")
        lock.lock()
        _expired = true
        let task = _task
        lock.unlock()
        if let task {
            BackgroundSyncLogger.logDebug("[BGTaskCtx:\(label)] cancelling processing task")
            task.cancel()
        } else {
            BackgroundSyncLogger.logDebug("[BGTaskCtx:\(label)] expire() but processing task not yet registered")
        }
    }

    /// Register the processing task. If already expired, cancels immediately.
    func setTask(_ task: Task<Void, Never>) {
        lock.lock()
        _task = task
        let isExpired = _expired
        lock.unlock()
        BackgroundSyncLogger.logDebug("[BGTaskCtx:\(label)] setTask() called, alreadyExpired=\(isExpired)")
        if isExpired { task.cancel() }
    }
}

/// Manages periodic foreground polling and background app refresh for email sync.
/// Tier 1: Foreground timer (60s) — near-real-time while app is open.
/// Tier 2: BGAppRefreshTask — periodic updates when app is backgrounded.
@MainActor
final class SyncScheduler {
    static let shared = SyncScheduler()

    /// Key for WiFi-only background backfill setting (default: true).
    /// Gates the backward crawl (history backfill) and older-mail body downloads
    /// (`BackfillBodyQueue`, #1064): both need an unmetered network when it is on. Sync,
    /// new-mail and opened-message bodies (`ActiveBodyQueue`, on-demand fetches),
    /// AI processing, and embeddings run regardless of network type.
    nonisolated static let wifiOnlyKey = "backgroundSyncWiFiOnly"

    private var timer: Timer?
    private let foregroundInterval: TimeInterval = SyncConfig.foregroundPollIntervalSeconds
    private let manager = AccountManager.shared

    var lastPollTime: Date?
    /// Whether a foreground poll is currently running. Used only to skip duplicate polls
    /// and to let BGAppRefresh defer when foreground is already syncing.
    private var isPollActive = false
    /// Whether the startup Task from startForegroundPolling is in-flight.
    /// Prevents duplicate subscribe/sync work when iOS delivers multiple .active transitions.
    private var isStartupInFlight = false

    /// Did the app enter the background (→ possible iOS suspension → stale TCP/HTTP
    /// connections + frozen in-flight queue tasks) since the last suspension-recovery
    /// cancel ran? Starts `true`: a cold launch must recover once before any fast-path
    /// skip is allowed. Set by the `didEnterBackgroundNotification` observer (a @Sendable
    /// block, hence a static `Mutex`); cleared by `syncStartup` after it runs recovery.
    ///
    /// This is the authoritative "we might have suspended" signal that gates the
    /// foreground fast-path: a foreground new-mail push may skip the recovery cancel
    /// ONLY when this is `false` AND the app is currently active. Bias is asymmetric on
    /// purpose — over-cancelling wastes a little recompute; under-cancelling leaves frozen
    /// tasks on dead sockets (hang) or races GRDB suspension (0xdead10cc crash). Every
    /// uncertain case must cancel.
    private nonisolated static let didBackgroundSinceRecovery = Mutex<Bool>(true)

    // Startup data resets (StartupMigrations) now run synchronously inside
    // AppDatabase.init — before the pool is exposed — so there is no longer an
    // async gate to wait on here. Ordering (resets → NSE merge → sync) is
    // guaranteed by construction: nothing can touch the DB before init returns.

    // MARK: - Pending Sync Queue
    // Persists account emails that received a push but failed to sync (e.g., network dropped mid-sync).
    // Drained on next BGAppRefresh or foreground return. UserDefaults survives app restarts.
    private static let pendingSyncKey = "pending_sync_accounts"

    /// Record that an account needs sync (push arrived but sync may not complete).
    func enqueuePendingSync(email: String) {
        var pending = UserDefaults.standard.stringArray(forKey: Self.pendingSyncKey) ?? []
        guard !pending.contains(email) else { return }
        pending.append(email)
        UserDefaults.standard.set(pending, forKey: Self.pendingSyncKey)
    }

    /// Mark an account's sync as completed — remove from pending queue.
    func completePendingSync(email: String) {
        var pending = UserDefaults.standard.stringArray(forKey: Self.pendingSyncKey) ?? []
        pending.removeAll { $0 == email }
        UserDefaults.standard.set(pending, forKey: Self.pendingSyncKey)
    }

    /// Drain all pending syncs. Called by BGAppRefresh and foreground return.
    /// Returns true if any account had changes.
    private func drainPendingSyncs() async -> Bool {
        let pending = UserDefaults.standard.stringArray(forKey: Self.pendingSyncKey) ?? []
        guard !pending.isEmpty else {
            BackgroundSyncLogger.log("drainPendingSyncs: no pending entries")
            return false
        }
        guard NetworkMonitor.checkConnected() else {
            BackgroundSyncLogger.log("drainPendingSyncs: SKIPPED — no network (\(pending.count) pending: \(pending))")
            return false
        }
        BackgroundSyncLogger.log("drainPendingSyncs: START draining \(pending.count) pending: \(pending)")
        BackgroundSyncLogger.logDebug("[SyncScheduler] Draining \(pending.count) pending sync(s): \(pending)")
        var anyChanges = false
        for email in pending {
            // Re-check connectivity before each sync — network may drop mid-drain
            guard NetworkMonitor.checkConnected() else {
                BackgroundSyncLogger.log("drainPendingSyncs: ABORTED mid-drain — network lost at \(email)")
                break
            }
            let changed = await manager.backgroundSyncForAccount(email: email).hadChanges
            if changed { anyChanges = true }
            // Only dequeue if network still connected after sync (sync likely completed).
            // If network dropped mid-sync, item stays in queue for next drain.
            if NetworkMonitor.checkConnected() {
                completePendingSync(email: email)
            }
        }
        BackgroundSyncLogger.log("drainPendingSyncs: END (anyChanges=\(anyChanges))")
        return anyChanges
    }

    private var dbPool: PrioritizedDatabase { AppDatabase.dbPool }

    #if DEBUG
    private var backgroundReadinessHook: (@MainActor @Sendable () async -> Bool)?
    private var backgroundWorkHook: (@MainActor @Sendable (Bool) async -> Void)?
    private var processingHasWorkHook: (@MainActor @Sendable () async -> Bool)?
    private var backgroundScheduleHook: (@MainActor @Sendable (Bool) -> Void)?
    private var refreshNetworkAvailableForTesting: Bool?

    init(
        backgroundReadiness: @escaping @MainActor @Sendable () async -> Bool,
        backgroundWork: @escaping @MainActor @Sendable (Bool) async -> Void,
        processingHasWork: @escaping @MainActor @Sendable () async -> Bool,
        backgroundSchedule: @escaping @MainActor @Sendable (Bool) -> Void,
        refreshNetworkAvailable: Bool,
        pollActive: Bool = false
    ) {
        backgroundReadinessHook = backgroundReadiness
        backgroundWorkHook = backgroundWork
        processingHasWorkHook = processingHasWork
        backgroundScheduleHook = backgroundSchedule
        refreshNetworkAvailableForTesting = refreshNetworkAvailable
        isPollActive = pollActive
    }

    /// nil outside the harness below: the app's own state decides. A test may
    /// set these on its own instance, or on `shared` to see what the app's
    /// engine asks for, and restores them.
    var applicationStateForTesting: UIApplication.State?
    var foregroundReadinessHook: (@MainActor @Sendable () async -> Bool)?
    var stageTwoHook: (@MainActor @Sendable (_ trigger: String) async -> Void)?
    /// When set, `startImapIdle`'s task awaits it before reading the accounts,
    /// so a test can let `stopPolling` land between the start and the IDLE starts.
    var idleAccountsReadHook: (@MainActor @Sendable () async -> Void)?
    /// When set, `startIdle(for:)` awaits it after finding the provider and before
    /// its polling check, so a test can let `stopPolling` land during the lookup.
    var idleProviderFoundHook: (@MainActor @Sendable () async -> Void)?
    /// When set, a foreground start (`startForegroundPolling`) and the IDLE
    /// start and stop offer each piece of work to the test first ("staged merge",
    /// "mirrors", "stage 1", "push", "poll", "background tasks",
    /// "IDLE <account id>", "stop IDLE"). Returning true takes it: it is recorded
    /// and not run. So a test sees what a start begins without syncing,
    /// subscribing or touching the extension's mirrors. The poll timer is still
    /// installed: read it with `foregroundPollingIsOn`. "stage 1" and "poll" are
    /// offered at the entry of `syncStartup` and `poll`, and each IDLE start
    /// after its provider is found, so a record means that work was reached.
    var foregroundWorkHook: (@MainActor @Sendable (_ work: String) -> Bool)?
    var foregroundPollingIsOn: Bool { timer != nil }

    /// Test harness for the follow-up stage 2 (the sync design block in
    /// SyncEngineOneSyncAtATime.swift): `foreground` stands for the app's
    /// state, `foregroundReady` for the first-paint gate, and `stageTwo`,
    /// when given, records each stage 2 the scheduler starts instead of
    /// running it.
    init(
        foreground: Bool, pollActive: Bool = false,
        foregroundReady: @escaping @MainActor @Sendable () async -> Bool = { true },
        stageTwo: (@MainActor @Sendable (_ trigger: String) async -> Void)? = nil
    ) {
        applicationStateForTesting = foreground ? .active : .background
        isPollActive = pollActive
        foregroundReadinessHook = foregroundReady
        stageTwoHook = stageTwo
    }
    #endif

    /// The app is in the foreground now, read from the app's own state
    /// (`UIApplication.applicationState`), not from the poll timer (the timer
    /// can be missing while the app is in front, and a tick already sent can
    /// still run after `stopPolling`). Inactive (a sheet or Control Center over
    /// the app) counts as foreground: the app is on screen. (The silent-push
    /// path's own check is narrower: `.active` only.)
    private var isForeground: Bool {
        applicationState != .background
    }

    private var applicationState: UIApplication.State {
        #if DEBUG
        if let applicationStateForTesting { return applicationStateForTesting }
        #endif
        return UIApplication.shared.applicationState
    }

    /// The first-paint gate of a foreground return (`AppStartup.awaitLaunchReady`).
    private func foregroundLaunchReady() async -> Bool {
        #if DEBUG
        if let foregroundReadinessHook { return await foregroundReadinessHook() }
        #endif
        return await AppStartup.shared.awaitLaunchReady(background: false)
    }

    /// True when a test's `foregroundWorkHook` takes `work` (it is then not run).
    private func testTakes(_ work: String) -> Bool {
        #if DEBUG
        if let foregroundWorkHook { return foregroundWorkHook(work) }
        #endif
        return false
    }

    #if DEBUG
    /// A test's push service for the foreground re-registration; nil uses `shared`.
    var pushServiceForTesting: PushNotificationService?
    /// A return's herd (stage 1, stage 2, the push re-registration) is still running.
    var herdInFlightForTesting: Bool { isStartupInFlight }
    #endif

    /// Re-subscribe push on a foreground return, then check consent.
    /// subscribeAllAccounts() does NOT call registerDeviceWithWorker(): the
    /// worker's `/subscribe` claims the installation itself. It also keeps the
    /// nse-vs-silent registration in sync with iOS notification settings:
    /// subscribeAccount reads visualAlertsEnabled() live, and settings can only
    /// change while the app is backgrounded, so this re-registers with the
    /// current capability (the worker upserts idempotently).
    /// The consent check (does the worker hold a classification error for a
    /// Gmail/Outlook account? posts `.pushConsentErrorsDetected` for the banner)
    /// starts only after the subscribe: before it, the worker may not have this
    /// device's installation yet and answers with an error the first scan hides.
    /// `taken`: a test's `foregroundWorkHook` took "push", so nothing runs.
    private func reRegisterPushForForeground(taken: Bool) async {
        if taken { return }
        #if DEBUG
        let service = pushServiceForTesting ?? PushNotificationService.shared
        #else
        let service = PushNotificationService.shared
        #endif
        await service.subscribeAllAccounts()
        Task {
            await service.checkPushConsentStatusForForeground()
        }
    }

    private func backgroundDatabaseReady() async -> Bool {
        #if DEBUG
        if let backgroundReadinessHook { return await backgroundReadinessHook() }
        #endif
        return await AppStartup.shared.awaitLaunchReady(background: true)
    }

    private init() {
        // Authoritative pre-suspension signal. iOS posts didEnterBackgroundNotification
        // before it ever suspends the process, so once it fires the next syncStartup MUST
        // run suspension recovery — even on a foreground fast-path. queue: .main keeps the
        // block on the main thread; it only touches the Sendable static Mutex (no self,
        // no MainActor hop), so it is safe under Swift 6 strict concurrency.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { _ in
            SyncScheduler.didBackgroundSinceRecovery.withLock { $0 = true }
        }
    }

    /// Pure suspension-recovery decision — no UIKit / global state, so it is unit-testable.
    /// `true` = run recovery (cancel in-flight queues + mark providers dirty).
    ///
    /// Non-foreground callers (`foregroundFastPath == false`) ALWAYS recover — this is the
    /// safe default for every genuine resume (foreground return, BGAppRefresh, BGProcessing).
    /// A foreground new-mail push (`foregroundFastPath == true`) may SKIP recovery ONLY when
    /// the app is currently active AND has not backgrounded since the last recovery — i.e. it
    /// is provably continuous-foreground, so connections are live and tasks are healthy.
    /// Over-cancelling is safe; under-cancelling crashes — so every uncertain case returns true.
    nonisolated static func shouldRunResumeRecovery(
        foregroundFastPath: Bool, appIsActive: Bool, backgroundedSinceRecovery: Bool
    ) -> Bool {
        guard foregroundFastPath else { return true }
        return !appIsActive || backgroundedSinceRecovery
    }

    /// Conservative oracle for "could connections be stale / tasks be frozen?" — the
    /// foreground fast-path's recovery decision, read against live app + flag state.
    /// A foreground new-mail push may skip recovery ONLY when this returns `false`.
    func mayHaveStaleConnections() -> Bool {
        Self.shouldRunResumeRecovery(
            foregroundFastPath: true,
            appIsActive: UIApplication.shared.applicationState == .active,
            backgroundedSinceRecovery: Self.didBackgroundSinceRecovery.withLock { $0 }
        )
    }

    /// Drop every connection a stay in the background may have killed, before stage 1 reads.
    ///
    /// Same gate as `syncStartup`'s step 1. In continuous-foreground, connections are live:
    /// marking providers dirty drains IMAP pools, kills IDLE, and force-reconnects the
    /// DeviceSync WebSocket — all wasted. Genuine WiFi↔cellular reconnects are
    /// NetworkMonitor's job.
    ///
    /// The first start after the user opened the app keeps its connections too: they are the
    /// ones the launch is making right now, and dropping one failed that account's first sync
    /// (#2084). Asked here, where they would be dropped, so an app that went to the background
    /// since the start began still drops them.
    func dropConnectionsIfStale(runResumeRecovery: Bool) async {
        guard runResumeRecovery else {
            BackgroundSyncLogger.log("syncTask: markAllProvidersDirty SKIPPED (foreground — connections live)")
            return
        }
        guard !DatabaseSuspension.takeFreshLaunch() else {
            BackgroundSyncLogger.log("syncTask: markAllProvidersDirty SKIPPED (fresh launch — connections are being made)")
            return
        }
        await manager.markAllProvidersDirty(reason: "connections may be stale")
    }

    // MARK: - Unified Sync Startup

    enum DrainMode {
        case none              // Foreground: repopulate + let queues run, don't wait
        case budget(TimeInterval) // BGAppRefresh/push: drain until budget exhausted
        case full              // BGProcessing: drain until idle + backfill
    }

    /// Pure drain-mode decision for a silent push (ADR-IOS-056). No UIKit /
    /// global state, so it is unit-testable.
    ///
    /// `PushConfig.silentPushDeadlineSeconds` is a BACKGROUND-ENVELOPE watchdog
    /// — it exists because a background wake (silent push delivered while
    /// suspended, BGAppRefresh) gets only ~30s of iOS runtime before the
    /// process is killed, so `syncStartup` must poll-wait for the active
    /// queues up to that budget or lose the work entirely. A silent push
    /// delivered while the app is FOREGROUND-ACTIVE has no such envelope: the
    /// active body/AI queues now self-drain at `.normal` (ADR-IOS-056 part A —
    /// higher than backfill, still yields to the merge/user actions), so
    /// nothing needs to hold the push handler open polling a budget that
    /// exists to protect a background wake that never happened. Mirrors the
    /// foreground boot path, which already passes `.none`
    /// (`startForegroundPolling` → `syncStartup(drain: .none)`, see below).
    nonisolated static func drainModeForSilentPush(isForegroundActive: Bool) -> DrainMode {
        isForegroundActive ? .none : .budget(PushConfig.silentPushDeadlineSeconds)
    }

    /// Unified startup sequence for all sync entry points.
    /// Sync trigger: its stage 1 gives an account another pass holds a follow-up
    /// flag, never a wait. Sibling triggers: IDLE, the open-app push, pull to
    /// refresh, the poll (the sync design block in SyncEngineOneSyncAtATime.swift;
    /// ADR-IOS-104).
    /// - inboxOnly: true for BGAppRefresh/push (limited budget), false for foreground/BGProcessing
    /// - drain: how long to wait for queue drain after repopulate
    /// - foregroundFastPath: pass `true` ONLY from in-foreground new-mail triggers
    ///   (`willPresent`, foreground silent push). It REQUESTS skipping the suspension
    ///   recovery (the in-flight cancel + provider re-dirty), but the request is honored
    ///   only when `mayHaveStaleConnections()` independently confirms the app never left
    ///   the foreground since the last recovery. Default `false` = always recover, so every
    ///   genuine resume path (foreground return, BGAppRefresh, BGProcessing) is unchanged.
    func syncStartup(inboxOnly: Bool, drain: DrainMode = .none, foregroundFastPath: Bool = false) async {
        if testTakes("stage 1") { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        func stepLog(_ label: String) {
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.log("syncStartup[+\(ms)ms]: \(label)")
        }
        stepLog("ENTER (inboxOnly=\(inboxOnly))")

        // Decide whether to run suspension recovery. DEFAULT: yes. Skip ONLY when a
        // foreground caller requested the fast-path AND the app is provably continuous-
        // foreground (no suspension → connections live, tasks healthy). Over-cancelling is
        // safe; under-cancelling crashes — so the decision errs toward true.
        let runResumeRecovery = Self.shouldRunResumeRecovery(
            foregroundFastPath: foregroundFastPath,
            appIsActive: UIApplication.shared.applicationState == .active,
            backgroundedSinceRecovery: Self.didBackgroundSinceRecovery.withLock { $0 }
        )

        // Pause sync while demo mode is active — real accounts must not sync or
        // merge NSE data underneath the demo (incl. debug-menu demo while logged in).
        if DemoModeStore.shared.isActive {
            stepLog("SKIPPED — demo mode active")
            return
        }

        // 0. Merge NSE staging data FIRST — before any sync or AI processing.
        // This imports AI results computed by the NSE so the main app doesn't re-process them.
        // Also mirror lastHistoryIds so subsequent NSE invocations have fresh cursors.
        await NSEDataBridge.mergeNSEStagingData()
        NSEDataBridge.mirrorLastHistoryIds()
        stepLog("step0 NSE merge + mirror")

        // 1. Cancel stale in-flight tasks from previous cycles (parallel — independent
        // actors). cancelAllInFlight releases tasks frozen by iOS suspension (stale
        // TCP/HTTP) — required on every genuine resume. A foreground new-mail push is NOT
        // a suspension boundary: connections are live and in-flight AI LLM calls are
        // healthy, so cancelling them just discards calls already dispatched to the backend
        // and forces recompute (observed: foreground pushes during triage nuked the AI
        // queue every ~30–90s). New mail still arrives via sync→enqueueBatch (dedup-safe)
        // — but ⚠️ that recovery only ever held for IN-WINDOW work (ADR-IOS-078 round-8
        // residual; comment corrected 2026-08-20, iOS #66). Since the pathway regating,
        // cancelling also discards WINDOW-EXEMPT AI jobs (open, push/NSE merge,
        // moved-into-inbox) whose rows sit outside the newest `SyncConfig.maxRecentEmails`
        // window, and the only rebuild — `ActiveAIQueue.repopulateFromDatabase` →
        // `repopulationCandidates` — is window-bounded in SQL, so sync→enqueueBatch does
        // not bring those back. Accepted: the exemption is best-effort within a foreground
        // session — fail-closed, non-durable, reopen/Retry recovers it.
        if runResumeRecovery {
            await Self.cancelAllInFlightQueues(inboxOnly: inboxOnly)
            // Connections are now fresh — allow the next continuous-foreground push to skip.
            Self.didBackgroundSinceRecovery.withLock { $0 = false }
            stepLog("step1 cancelAllInFlight")
        } else {
            stepLog("step1 cancelAllInFlight SKIPPED (verified continuous-foreground)")
        }

        // 2. Recover incomplete headers (headerComplete=0 → FTS index → set flag).
        // Kept on the critical path: crash-recovery for rows GRDB has but FTS doesn't.
        await manager.syncEngine.recoverIncompleteHeaders()
        stepLog("step2 recoverIncompleteHeaders")
        BootProfiler.mark("syncStartup: recoverIncompleteHeaders done (critical-path scan)")

        // 3. Repopulate queues — detached so sync starts immediately.
        // Sync never reads from the queues (only enqueues, dedup-safe), so repopulate
        // has no dependency on sync and vice-versa. `.budget`/`.full` drain paths await
        // this task before awaitDrain / isIdle checks so they don't see a false-empty
        // queue just because repopulate hasn't run yet.
        let repopulateT0 = CFAbsoluteTimeGetCurrent()
        let repopulateTask = Task {
            if inboxOnly {
                async let bodyRepop: Void = ActiveBodyQueue.shared.repopulateFromDatabase()
                async let aiRepop: Void = ActiveAIQueue.shared.repopulateFromDatabase()
                // Memory embedding queue: repopulate even on inbox-only cycles so
                // newly-indexed turns get their embeddings. Cheap — partial index
                // on embeddingComplete=0 keeps this O(pending).
                async let memRepop: Void = BackfillMemoryEmbeddingQueue.shared.repopulateFromDatabase()
                _ = await (bodyRepop, aiRepop, memRepop)
            } else {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await ActiveBodyQueue.shared.repopulateFromDatabase() }
                    group.addTask { await BackfillBodyQueue.shared.repopulateFromDatabase() }
                    group.addTask { await ActiveAIQueue.shared.repopulateFromDatabase() }
                    group.addTask { await BackfillEmbeddingQueue.shared.repopulateFromDatabase() }
                    group.addTask { await BackfillAIQueue.shared.repopulateFromDatabase() }
                    // Memory self-heal: Stage A (per-turn FTS+meta set-diff, both
                    // A−B missing and B−A orphans) + Stage B (embedding queue
                    // repopulate). Non-throwing — logs internally.
                    // See ADR-IOS-034.
                    group.addTask { await MemorySelfHealDriver.runStageAPlusB() }
                }
            }
            let ms = Int((CFAbsoluteTimeGetCurrent() - repopulateT0) * 1000)
            BackgroundSyncLogger.log("syncStartup: repopulate done in \(ms)ms (inboxOnly=\(inboxOnly))")
        }
        stepLog("step3 spawned repopulateTask")

        // 3b. Delayed FTS self-heal — moved off the critical path (each call fetches
        // thousands of MessageHeader rows + probes the FTS sidecar DB). These only
        // repair historical orphans from old migration bugs; in steady state they find
        // 0 rows but the scan still costs. Sleeping 5s lets the UI settle and first
        // sync burst land before we do the expensive maintenance scan.
        // Caveat: if an FTS orphan exists and the body queue dispatches it BEFORE the
        // heal completes, that dispatch will no-op and re-queue on the next cycle.
        // Acceptable since orphans are rare.
        let healTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            let hT0 = CFAbsoluteTimeGetCurrent()
            await manager.syncEngine.selfHealFTSBodyMembership()
            let hT1 = CFAbsoluteTimeGetCurrent()
            await manager.syncEngine.selfHealBackfillFTSMembership()
            let hT2 = CFAbsoluteTimeGetCurrent()
            // One-time FTS↔GRDB reconciliation: orphan prune + full-history
            // membership heal (UserDefaults-gated; no-op after its first
            // clean completion).
            await manager.syncEngine.oneTimeFTSReconciliation()
            let hT3 = CFAbsoluteTimeGetCurrent()
            // One-time reverse heal: pending rows whose FTS body already exists
            // (pre-fix asset-eviction victims) flip back to bodyComplete=1
            // without refetching (UserDefaults-gated).
            await manager.syncEngine.oneTimeBodyCompleteRestore()
            let hT4 = CFAbsoluteTimeGetCurrent()
            BackgroundSyncLogger.log("syncStartup: delayed self-heal done — 2b=\(Int((hT1-hT0)*1000))ms 2c=\(Int((hT2-hT1)*1000))ms prune=\(Int((hT3-hT2)*1000))ms restore=\(Int((hT4-hT3)*1000))ms")
        }
        _ = healTask // fire-and-forget; no waiters
        stepLog("step3b spawned delayed selfHeal (+5s)")

        // 4. Fire sync as independent parallel work — NEVER blocks queue drain.
        // Sync discovers new messages and enqueues them via enqueueBatch.
        // If offline, sync returns quickly. If slow server, drain still proceeds.
        let syncTask = Task { [self] in
            let syncT0 = CFAbsoluteTimeGetCurrent()
            await dropConnectionsIfStale(runResumeRecovery: runResumeRecovery)
            BackgroundSyncLogger.log("syncTask[+\(Int((CFAbsoluteTimeGetCurrent() - syncT0)*1000))ms]: connections checked")
            async let pendingDrain: Void = { _ = await self.drainPendingSyncs() }()
            async let syncAll: Void = { await self.backgroundPoll(inboxOnly: inboxOnly) }()
            _ = await (pendingDrain, syncAll)
            let syncMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.log("syncStartup: sync done in \(syncMs)ms (inboxOnly=\(inboxOnly))")
            BootProfiler.mark("syncStartup: backgroundPoll (sync all accounts) done in \(syncMs)ms")

            // Re-mirror historyIds after sync advances cursors — NSE needs fresh values
            NSEDataBridge.mirrorLastHistoryIds()

            // Drain pending ops + outbox + calendar (needs connections from markDirty)
            await manager.drainPendingQueue()
            await manager.drainOutbox()
            await manager.drainCalendarQueue()
        }
        stepLog("step4 spawned syncTask — RETURNING")

        // 5. Drain based on mode — runs in PARALLEL with sync (step 4).
        // Sync never blocks drain. If offline, sync returns fast. If slow, drain still proceeds.
        // As sync discovers new messages, it enqueues them and queues pick them up.
        switch drain {
        case .none:
            // Foreground: sync + queues run independently, return immediately.
            break

        case .budget(let seconds):
            // BG/push: drain until budget exhausted. Sync runs alongside.
            // Await repopulate first so isIdle doesn't lie about empty queues.
            _ = await repopulateTask.value
            let deadline = t0 + seconds
            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            if remaining > 2.0 {
                BackgroundSyncLogger.log("syncStartup: draining body/AI with \(Int(remaining))s budget")
                while CFAbsoluteTimeGetCurrent() < deadline && !Task.isCancelled {
                    let bodyDone = await ActiveBodyQueue.shared.isIdle
                    let aiDone = await ActiveAIQueue.shared.isIdle
                    if bodyDone && aiDone { break }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            // Wait for sync to finish within budget (don't orphan it)
            _ = await syncTask.value

        case .full:
            // BGProcessing: wait for everything. Sync runs alongside queue drain.
            // Await repopulate first so awaitDrain doesn't return against an unloaded queue.
            _ = await repopulateTask.value
            await Self.drainAllQueues(afterSync: syncTask)

            // Backfill always runs, so the folder scans always run; Low Power Mode
            // and Wi-Fi-only off Wi-Fi hold back the walk only (#1063).
            let isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            let wifiOnly = UserDefaults.standard.object(forKey: Self.wifiOnlyKey) as? Bool ?? true
            // The job's Wi-Fi state, measured concurrently from job start; the
            // older-mail body gate decides with the same value, so the walk and the
            // bodies share one network input (#1064). `.full` runs only inside the
            // job. While the reading is unknown the scans run anyway and the walk
            // waits for it (`runBackgroundBackfill`).
            if !Task.isCancelled {
                let accounts = (try? await dbPool.read { db in
                    try Account.filter(Column("isActive") == true).fetchAll(db)
                }) ?? []
                await Self.runBackgroundBackfill(
                    accounts: accounts, isLowPowerMode: isLowPowerMode, wifiOnly: wifiOnly,
                    onWiFi: SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 },
                    budget: SyncConfig.backgroundBackfillDeadlineSeconds,
                    awaitOnWiFi: { await SyncEngine.awaitBackgroundProcessingJobOnWiFi() }
                ) { account, walkAllowed, backfillDeadline in
                    _ = await self.manager.runBackfill(account: account, deadline: backfillDeadline, walkAllowed: walkAllowed)
                }
            }

            // Refresh notification dedup TTL
            await ProactiveNotifyService.shared.refreshActiveReminders()

            // Storage maintenance (WAL-only here — BodyAssetStore is foreground-only,
            // ADR-IOS-046). BGProcessing is opportunistic and not guaranteed to run, so
            // the foreground poll runs this same WAL pass too; both converge here. Runs
            // off-main and abandons on suspend at each step.
            if !Task.isCancelled {
                let undoIds = Set(UndoService.shared.undoStack.flatMap { $0.messages.map(\.id) })
                let pruneOrder = await manager.syncEngine.pruneOrderByAccount()
                await Task.detached(priority: .utility) {
                    // `.background`, matching the foreground caller
                    // (`SyncEngine.scheduleMaintenanceInBackground`). The pass ends in
                    // a whole-database `ANALYZE` that takes SQLite's single writer, so
                    // the DEFAULT pool (`AppDatabase.dbPool`, `.priority`) would let a
                    // BGProcessing housekeeping write be taken ahead of a user-action
                    // write already queued in `DatabaseWriteQueue`.
                    await SyncEngine.runWALMaintenance(
                        dbPool: AppDatabase.backgroundPool, prune: .overnight,
                        undoProtectedBodyIds: undoIds, pruneOrder: pruneOrder
                    )
                }.value
            }
        }
    }

    /// The background job's wait for its sync, then for every queue.
    static func drainAllQueues(afterSync syncTask: Task<Void, Never>) async {
        // The sync ends first (#1174): by then every account that can connect has its
        // connection, so the body waits below pass over no account that is still
        // connecting. The queues don't wait for it: each downloads on its own.
        _ = await syncTask.value
        // Body must complete first (feeds AI/embedding)
        await ActiveBodyQueue.shared.awaitDrain()
        await BackfillBodyQueue.shared.awaitDrain()
        // AI + embedding in parallel
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await ActiveAIQueue.shared.awaitDrain() }
            group.addTask { await BackfillEmbeddingQueue.shared.awaitDrain() }
            // Memory embedding queue — same parallel slot as email.
            // See ADR-IOS-034.
            group.addTask { await BackfillMemoryEmbeddingQueue.shared.awaitDrain() }
        }
        // Background AI refinements (teach events, KB refine) — runs after
        // user-visible inbox AI so it doesn't steal the BG budget from it.
        // BackendClient's 32-slot LLM semaphore has capacity for parallelism,
        // but sequential-after guarantees completion priority.
        await BackfillAIQueue.shared.awaitDrain()
    }

    /// Whether the background job has inbox work left: a body that can be downloaded, or AI work.
    static func inboxWorkLeft() async -> Bool {
        let bodyLeft = await ActiveBodyQueue.shared.hasDownloadsLeft
        let aiIdle = await ActiveAIQueue.shared.isIdle
        return bodyLeft || !aiIdle
    }

    // MARK: - Tier 1: Foreground Polling

    /// One-shot guard for the first-foreground settle (see `startForegroundPolling`).
    /// Reset only by a process restart, so exactly the first foreground after a
    /// cold launch pays the settle; warm returns within the same process skip it.
    private var didFirstForegroundSettle = false

    func startForegroundPolling() {
        // On return from background (or fresh launch after iOS killed the process),
        // reconnect providers (TCP sockets go stale during device sleep) and do an
        // immediate sync so new messages are visible right away.
        // poll() has an isPollActive guard so this is safe even if RootView.task's
        // initial sync is still running — one will no-op.
        BackgroundSyncLogger.log("startForegroundPolling: ENTER (pollActive=\(isPollActive), startupInFlight=\(isStartupInFlight))")
        // Mark EVERY foreground call (not just the ones that pass the herd gate) so a
        // wifi-off capture shows how often a foreground lands while a slow sync still
        // holds the gate — the exact window the ungated merge below now covers.
        BootProfiler.mark("⟳ startForegroundPolling CALLED (herdInFlight=\(isStartupInFlight), pollActive=\(isPollActive))")

        // ── ALWAYS, UNGATED: surface already-available mail on EVERY foreground ──
        // The NSE merge + inbox reload signal must NOT live behind the heavy herd's
        // `isStartupInFlight` gate. On a slow (mobile) network `poll()` holds that
        // gate for 60s+ (boot logs: poll() = 63s, fullSync = 70s), and a foreground
        // arriving in that window used to fall straight through to the timer guard —
        // NO merge, NO reload — so newly-pushed (NSE-staged) mail stayed hidden and
        // "Updated … ago" stayed stale until the in-flight sync finished. The merge
        // is the PRIVILEGED single-flight (NSEMergeCoordinator serializes it), so
        // running it concurrently with an in-flight poll is safe. This realizes the
        // rule: the update signal goes right after the merge, independent of the herd.
        if !testTakes("staged merge") { Task {
            // Instant once the inbox has painted (warm foreground); on a cold-launch
            // first foreground this waits for first paint, same as the herd gate.
            guard await foregroundLaunchReady() else { return }
            // Emits its OWN immediate `.inboxDataDidChange` (debounce-bypass flag)
            // when it stages new mail.
            await NSEDataBridge.mergeNSEStagingData()
            // Generic debounced repaint from whatever is already in GRDB (e.g. a
            // background-cycle merge that wrote while we were off-screen). Coalesces
            // with the merge's immediate post via the inbox single-flight reload.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        } }

        // ── ALWAYS, UNGATED: converge the shared identity mirrors ──
        // The extension cannot read this database; the shared mirrors are the
        // only way it can resolve a push to an account. They are pure derived
        // state, so re-deriving them on every foreground return heals any
        // writer that changed a mirrored column without refreshing them —
        // independently of, and in addition to, the refresh each account-add
        // path already performs. Ungated for the same reason as the merge
        // above: a foreground that arrives while the herd holds the gate must
        // not leave the extension addressing a stale account set.
        // Detached because both reads are synchronous and this type is
        // main-actor isolated; a blocking read here would stall the foreground
        // paint. `.medium` and never lower: the pass takes a reader on the main
        // GRDB pool, and ADR-IOS-031 makes `.medium` the floor for anything that
        // does, so it cannot open a QoS gap under a MainActor that wants the same
        // reader mid-foreground-return. That floor governs THIS site and any
        // new one; it is not a licence to retier the launch-time caller of the
        // same helper. `TabMailApp` runs `mirrorAllState()` inside a
        // `Task.detached(priority: .utility)`, and that site is one of
        // `IOS-PERF-001`'s registered residuals — the one with runtime
        // corroboration, where `mirrorAccountMap` appears by name as a Thread
        // Performance Checker holder frame — governed by that row's standing
        // "count and name, never churn production tiers" policy.
        //
        // Losing the pass to a process kill costs nothing durable: the two
        // `UserDefaults` writes are separate, so a kill between them leaves a
        // half-updated pair, but both half-states fail closed (the extension
        // either cannot resolve the address or cannot open a connection, and in
        // both cases takes no action on the account) and the next launch's
        // `mirrorAllState()` re-derives the same values.
        if !testTakes("mirrors") { Task.detached(priority: .medium) {
            NSEDataBridge.mirrorAccountIdentity()
        } }

        // ── GATED: the heavy herd (sync / push resub / poll) — one cycle at a time ──
        if !isStartupInFlight {
            isStartupInFlight = true
            Task {
                defer { isStartupInFlight = false }
                let fgT0 = CFAbsoluteTimeGetCurrent()
                func fgStep(_ label: String) {
                    let ms = Int((CFAbsoluteTimeGetCurrent() - fgT0) * 1000)
                    BackgroundSyncLogger.log("fgReturn[+\(ms)ms]: \(label)")
                }
                fgStep("Task body start")
                BootProfiler.mark("startForegroundPolling enter (firstForeground=\(!didFirstForegroundSettle))")
                // On the FIRST foreground after a cold launch, BLOCK the herd (sync,
                // queue repopulation, push resub, poll) on the REAL first-paint signal
                // — not a fixed timer. The quick merge above already ran ungated; this
                // gate only holds back the heavy network work. Warm returns skip it.
                if !didFirstForegroundSettle {
                    guard await foregroundLaunchReady() else { return }
                    didFirstForegroundSettle = true
                    fgStep("first-paint gate cleared")
                    BootProfiler.mark("startForegroundPolling: first paint reached — herd starting")
                }
                // Stage 1 then stage 2, on purpose (design settled 2026-11-23, #1278).
                // `syncStartup` starts stage 1, the lean quick sync of every folder of
                // every account, and returns without waiting for it. `poll()` below
                // runs stage 2, which repeats the quick sync and runs the full sync
                // when it is due. The two take each account's turn one after the
                // other, so the second quick sync usually finds nothing; that one
                // cheap request per account is accepted. Never add a recent-sync
                // guard or skip to save it: the 15-second skip swallowed due full
                // syncs (#1275). Nothing here may wait for stage 1, and stage 2's
                // time limit starts only when it runs (#1289). Full design and
                // history: the sync design block in SyncEngineOneSyncAtATime.swift.
                await syncStartup(inboxOnly: false, drain: .none)
                fgStep("syncStartup returned")
                BootProfiler.mark("startForegroundPolling: syncStartup returned (herd spawned)")
                // The push re-registration runs beside stage 2, not before it
                // (#1700): an expired Outlook subscription makes `/subscribe` slow
                // (up to its request timeout), and stage 2 (the due full sync, the
                // catch-up restart, queued actions) must not wait for it. The herd
                // still waits for both, so a return during a slow re-registration
                // starts no second one (`stageTwoForReturnDuringReturn` below).
                let pushTaken = testTakes("push")
                async let pushReRegistered: Void = reRegisterPushForForeground(taken: pushTaken)
                await poll()
                BootProfiler.mark("startForegroundPolling: poll() done (foreground sync pass complete)")
                await pushReRegistered
            }
        } else {
            // A previous foreground's herd is still grinding through its sync/poll.
            // We DON'T start a second one — but the ungated merge above already ran,
            // so a foreground during a slow sync still surfaces freshly-staged mail.
            BootProfiler.mark("startForegroundPolling: herd SKIPPED (sync already in flight) — ungated merge still ran")
            stageTwoForReturnDuringReturn()
        }

        guard timer == nil else { return }
        BackgroundSyncLogger.logDebug("[SyncScheduler] Starting foreground polling (every \(Int(foregroundInterval))s)")
        timer = Timer.scheduledTimer(withTimeInterval: foregroundInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.poll()
            }
        }

        // Re-schedule BGTasks on every foreground launch in case iOS purged them
        if !testTakes("background tasks") { ensureBackgroundTasksScheduled() }
        // IMAP IDLE is managed by IMAPProvider on the primary connection.
        // Tell all IMAP providers to start IDLE on foreground.
        startImapIdle()
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
        stopImapIdle()
        // Cancel the foreground maintenance task so its detached `.utility` body can't
        // be resumed by the cooperative pool inside a later BGTask window and run its
        // NON-WAL BodyAssetStore read while the process suspends (0xdead10cc). The
        // `isAppActive` gate in `runBodyAssetMaintenance` is the hard guarantee; this
        // frees the task promptly. ADR-IOS-046.
        Task { await manager.syncEngine.cancelMaintenance() }
        BackgroundSyncLogger.log("stopPolling: app going to background (pollActive=\(isPollActive))")
        BackgroundSyncLogger.logDebug("[SyncScheduler] Stopped polling")
    }

    // MARK: - IMAP IDLE (Foreground Only)

    /// Start IMAP IDLE on all IMAP/iCloud providers' primary connections.
    /// IDLE runs on the primary (action) connection — no extra connections needed.
    func startImapIdle() {
        // `[self]` spelled out: the Task always held `self` strongly, and Xcode
        // 27's Swift warns when the `[weak self]` IDLE handler below differs
        // from an outer capture that is only implicit.
        Task { [self] in
            #if DEBUG
            if let idleAccountsReadHook { await idleAccountsReadHook() }
            #endif
            let accounts: [Account]
            do {
                accounts = try await AppDatabase.dbPool.read { db in
                    try Account
                        .filter(Column("isActive") == true)
                        .filter(["imap", "icloud"].contains(Column("provider")))
                        .fetchAll(db)
                }
            } catch {
                BackgroundSyncLogger.logDebug("[SyncScheduler:IDLE] Failed to load IMAP accounts: \(error)")
                return
            }
            for account in accounts {
                // A refused password never turns IDLE on (#1349): IDLE would sign
                // in with it again. The password update starts the account's IDLE
                // (`AccountManager.liveProviderConnected`), and so does the next
                // accepted sign-in (`AccountManager.recordSignInOutcome`).
                if await manager.authFailedAccounts.contains(account.id) { continue }
                await startIdle(for: account.id)
            }
            if !accounts.isEmpty {
                BackgroundSyncLogger.logDebug("[SyncScheduler:IDLE] Started IDLE for \(accounts.count) IMAP account(s)")
            }
        }
    }

    /// IDLE follows the provider (#1331). `AccountManager.liveProviderConnected`
    /// calls this wherever a connected mail provider becomes the account's live
    /// one (`connectAccount`, the IMAP and iCloud adds, a password update), and
    /// after a `connectAccount` that failed for now (IDLE's launch retry then
    /// brings it up). `AccountManager.recordSignInOutcome` calls it too, when an
    /// accepted sign-in ends an account's "sign in again" warning: the refusal
    /// stopped that account's IDLE.
    /// While foreground polling is on (the
    /// poll timer is set, from `startForegroundPolling` until `stopPolling`), an
    /// IMAP account's provider starts IDLE now. So a provider that connects after
    /// `startImapIdle` looked (a cold launch, the first or a second account, an
    /// account added after the last was removed, a reconnect after a re-sign-in
    /// or a settings change) does not wait for the next return to the app for
    /// its IDLE (sync timing promise 6). A connect in the background (no timer)
    /// starts nothing. A provider whose IDLE already runs keeps its one IDLE
    /// connection (`IMAPProvider.launchIdleConnection`). The check here is made at
    /// the hand-off, before any await: a connect made while polling was off is
    /// left to the next start's `startImapIdle`, even if that start lands while
    /// this hand-off is still finding the provider (else both would start it).
    func accountConnected(_ accountId: String) async {
        guard timer != nil else { return }
        await startIdle(for: accountId)
    }

    /// Starts IDLE on the account's provider when it is an IMAP one, only while
    /// foreground polling is still on. The check sits here, after the provider
    /// lookup's await and just before the start, because both callers can be
    /// overtaken by `stopPolling`: `startImapIdle`'s task reads the accounts and
    /// loops over them after `startForegroundPolling` returns, so the app can leave
    /// in between. Without it that task started IDLE in the background, on the
    /// accounts it read, one added after the app left included. A stop that lands
    /// after the check still reaches the provider after this start: the start's
    /// call to the provider actor is made in this same main-actor turn, and the
    /// stop's `stopIdle` only after its own account read and provider lookup
    /// (the provider actor runs jobs of equal priority in order; both tasks are
    /// made on the main actor at the same priority).
    /// `stopIdle` clears `idleEnabled`, so a launch still connecting is refused
    /// at its claim (`IMAPProvider.claimIdleServerSlot`).
    private func startIdle(for accountId: String) async {
        guard let provider = await manager.provider(accountId: accountId) as? IMAPProvider else { return }
        #if DEBUG
        if let idleProviderFoundHook { await idleProviderFoundHook() }
        #endif
        guard timer != nil else { return }
        guard !testTakes("IDLE \(accountId)") else { return }
        // Sync trigger: an IDLE event's read gives an account another pass
        // holds a follow-up flag, never a wait. Siblings: silent push, the
        // open-app push, pull to refresh, the poll, a return (the sync
        // design block in SyncEngineOneSyncAtATime.swift; ADR-IOS-104).
        // The event names the account by its id: its address can be edited while IDLE runs (#2281).
        await provider.startIdle { [weak self] event in
            guard let self else { return }
            switch event {
            case .vanished(let uidSet):
                // RFC 7162: the server NAMES the deleted UIDs — consume
                // them for targeted deletes (ADR-IOS-051 Phase 1), then
                // still poll so counts/flags refresh through the normal
                // sync path.
                let uids = uidSet.toArray().map { UInt32($0.value) }
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[SyncScheduler:IDLE] \(accountId) event: vanished (\(uids.count) UIDs) — targeted delete + syncing")
                }
                await self.manager.syncEngine.handleVanishedUIDs(accountId: accountId, uids: uids)
                await self.backgroundPoll(accountId: accountId)
            case .exists, .expunge:
                // .expunge carries a SEQUENCE number, not a UID — it
                // cannot be mapped to a local row safely; keep it as a
                // generic poll trigger (ADR-IOS-051).
                BackgroundSyncLogger.logDebug("[SyncScheduler:IDLE] \(accountId) event: \(event) — syncing")
                await self.backgroundPoll(accountId: accountId)
            default:
                break
            }
        }
    }

    /// Stop IMAP IDLE on all IMAP/iCloud providers.
    func stopImapIdle() {
        guard !testTakes("stop IDLE") else { return }
        Task {
            let accounts: [Account]
            do {
                accounts = try await AppDatabase.dbPool.read { db in
                    try Account
                        .filter(Column("isActive") == true)
                        .filter(["imap", "icloud"].contains(Column("provider")))
                        .fetchAll(db)
                }
            } catch { return }
            for account in accounts {
                guard let provider = await manager.provider(for: account) as? IMAPProvider else { continue }
                await provider.stopIdle()
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler:IDLE] Stopped all IDLE sessions")
        }
    }

    // MARK: - Unified In-Flight Cancellation

    /// Cancel in-flight Tasks across all body/AI/embedding queues. Single
    /// canonical wind-down. Complete caller set (census re-run 2026-08-20 —
    /// `PushNotificationService` was missing from the previous list):
    /// - `syncStartup` — clear stale frozen tasks at the start of a new cycle
    ///   (resume-recovery step 1, gated on `runResumeRecovery`).
    /// - `handleBackgroundSync`'s BGAppRefresh expiration handler and
    ///   `handleBackgroundAIProcessing`'s BGProcessing expiration handler —
    ///   iOS warned us; stop in-flight LLM and SQLite work before suspension to
    ///   avoid RUNNINGBOARD 0xdead10cc and to be a "nicely behaving"
    ///   background app.
    /// - `PushNotificationService.handleSilentPush` — the silent-push deadline
    ///   wind-down, run right after cancelling the in-flight sync Task so
    ///   actor-owned queue Tasks (the AI heartbeat in particular) stop drumming
    ///   on the App Group SQLite before iOS suspends.
    /// - `DatabaseUpgrade.run` — the one-time database upgrade's light pause,
    ///   with `stopPolling`, before its `VACUUM`s (ADR-IOS-121); its exit's
    ///   `startForegroundPolling`, run while the app is active, refills the
    ///   queues (in the background, the return to the app does).
    ///
    /// Not a caller, despite the near-identical name: `ActiveAIQueue.executeJob`'s
    /// per-job bgTask expiration handler calls `ActiveAIQueue.shared.cancelAllInFlight()`
    /// directly — same idea, but scoped to one AI job's grace window and one queue.
    ///
    /// `inboxOnly` mirrors `syncStartup`'s axis: BGAppRefresh / push paths only
    /// touch inbox-scope queues, so we skip backfill and embedding queues.
    /// Static so it's reachable from BGTask expiration handlers without
    /// captures.
    static func cancelAllInFlightQueues(inboxOnly: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await ActiveBodyQueue.shared.cancelAllInFlight() }
            group.addTask { await ActiveAIQueue.shared.cancelAllInFlight() }
            if !inboxOnly {
                group.addTask { await BackfillBodyQueue.shared.cancelAllInFlight() }
                group.addTask { await ActiveEmbeddingQueue.shared.cancelAllInFlight() }
                group.addTask { await BackfillEmbeddingQueue.shared.cancelAllInFlight() }
                group.addTask { await BackfillAIQueue.shared.cancelAllInFlight() }
                group.addTask { await BackfillMemoryEmbeddingQueue.shared.cancelAllInFlight() }
            }
        }
    }

    // MARK: - Background Grace Period

    /// Request a background grace period via `beginBackgroundTask` so in-flight work
    /// can finish when the app transitions to background.
    ///
    /// After in-flight work completes, holds the app alive for an additional 3s
    /// "self-notification catch" window. During this window, any push notifications
    /// triggered by the app's own actions (archive, delete, etc.) arrive and are
    /// handled by `willPresent` (which suppresses them), preventing the NSE from
    /// showing spurious "Inbox updated" passive notifications.
    ///
    /// Budget management: monitors `backgroundTimeRemaining` to ensure we never
    /// exceed iOS's budget. Stops work when remaining < 5s, holds until remaining < 2s.
    func requestBackgroundGracePeriod() {
        // Don't waste background task budget if no work is in-flight
        let hasWork = isPollActive
        guard hasWork else {
            BackgroundSyncLogger.logDebug("[SyncScheduler] Grace period skipped — no in-flight work")
            return
        }
        BackgroundSyncLogger.log("Grace period REQUESTED")
        let ended = Mutex(false)
        let bgTaskId = Mutex<UIBackgroundTaskIdentifier>(.invalid)
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "backfill-grace") {
            // Expiration handler — end immediately to avoid iOS killing the app
            if !ended.withLock({ let was = $0; $0 = true; return was }) {
                let id = bgTaskId.withLock { $0 }
                UIApplication.shared.endBackgroundTask(id)
                BackgroundSyncLogger.logDebug("[SyncScheduler] Grace expiration handler fired")
            }
        }
        bgTaskId.withLock { $0 = taskId }
        guard bgTaskId.withLock({ $0 }) != .invalid else {
            BackgroundSyncLogger.logDebug("[SyncScheduler] Failed to begin background task for grace period")
            return
        }
        let taskIdValue = bgTaskId.withLock { $0 }.rawValue
        BackgroundSyncLogger.logDebug("[SyncScheduler] Background grace period started, bgTaskId=\(taskIdValue)")

        Task { @MainActor in
            // Phase 1: Let in-flight work finish. Poll every 1s until work is done
            // or we're running low on time (< 7s remaining = 5s catch + 2s safety).
            while isPollActive {
                let remaining = UIApplication.shared.backgroundTimeRemaining
                if remaining < 7 {
                    BackgroundSyncLogger.logDebug("[SyncScheduler] Grace: stopping early, remaining=\(Int(remaining))s")
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }

            // Phase 2: Self-notification catch window.
            // Hold app alive for 5s so that push notifications from our own
            // actions (Pub/Sub → 3s debounce → push) arrive at willPresent and are
            // suppressed, instead of hitting the NSE after we suspend.
            // 5s = 3s debounce + ~2s network round-trip.
            let catchDuration = 5.0
            let holdUntil = CFAbsoluteTimeGetCurrent() + catchDuration
            while CFAbsoluteTimeGetCurrent() < holdUntil {
                let remaining = UIApplication.shared.backgroundTimeRemaining
                if remaining < 2 {
                    BackgroundSyncLogger.logDebug("[SyncScheduler] Grace: catch window cut short, remaining=\(Int(remaining))s")
                    break
                }
                try? await Task.sleep(for: .seconds(0.5))
            }

            if !ended.withLock({ let was = $0; $0 = true; return was }) {
                let id = bgTaskId.withLock { $0 }
                UIApplication.shared.endBackgroundTask(id)
                BackgroundSyncLogger.logDebug("[SyncScheduler] Background grace period ended, bgTaskId=\(id.rawValue)")
            }
        }
    }

    /// Re-schedule both BGTasks in case iOS purged them.
    /// Called on each foreground return to ensure continuous background execution.
    /// Re-submitting replaces any existing pending request (safe to call repeatedly).
    func ensureBackgroundTasksScheduled() {
        BackgroundSyncLogger.log("ensureBackgroundTasksScheduled: re-submitting BGAppRefresh + BGProcessing")
        scheduleBackgroundSync()
        scheduleBackgroundProcessing()
    }

    /// Manual trigger (e.g., from background task or on-demand)
    func pollNow() async {
        await poll()
    }

    /// Lightweight background sync: delta-syncs active accounts in parallel.
    /// Each account handles its own connection (ensureConnected: seed pool if needed, no-op HTTP).
    /// - Parameter inboxOnly: When true, IMAP accounts only check inbox folder (BGAppRefresh path).
    /// - Parameter scheduleProcessing: When false, skip scheduling BGProcessingTask (Phase 4 safety-net).
    /// - Parameter accountId: When set, only sync this account (an IDLE event).
    /// Returns true if the sync actually executed (not skipped due to no network or overlap).
    /// Callers use this to decide whether to dequeue pending sync entries.
    @discardableResult
    func backgroundPoll(inboxOnly: Bool = false, scheduleProcessing: Bool = true, accountId: String? = nil) async -> Bool {
        // No overlap guard here: `SyncEngine.oneSyncAtATime` runs one sync pass
        // per account at a time. Stage 1 is a sync trigger (return, push, IDLE,
        // background refresh): for an account another pass holds, it sets the
        // account's follow-up flag and returns instead of waiting (the sync
        // design block in SyncEngineOneSyncAtATime.swift; ADR-IOS-104).
        guard NetworkMonitor.checkConnected() else {
            BackgroundSyncLogger.log("backgroundPoll: SKIPPED reason=noNetwork (account=\(accountId ?? "all"))")
            return false
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        // Syncs and reports the run (`AccountManager.backgroundPollRun`): it stamps
        // the sync-status timestamp so the "Updated N min ago" subtitle reflects
        // background / push / startup (NSE-coalesce) delta syncs too (not a run
        // that skipped a busy account or in which every account failed), never raises
        // the inbox banner, and clears it only when a run of every account had
        // no counted failure.
        let anyChanges = await manager.backgroundPollRun(accountId: accountId, inboxOnly: inboxOnly).hadChanges

        lastPollTime = Date()

        // Always notify inbox UI after background sync completes.
        // Even when anyChanges=false (e.g. delta sync timed out after inserting messages),
        // the push itself implies new data. InboxViewModel's 500ms throttle prevents spam.
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)

        // Only schedule BGProcessingTask when there's actual work to do.
        // Prevents the infinite reschedule loop (BGProcessingTask Phase 4 → backgroundPoll → schedule → repeat).
        if scheduleProcessing {
            let workLeft = await Self.inboxWorkLeft()
            if anyChanges || workLeft {
                scheduleBackgroundProcessing()
            }
        }

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        BackgroundSyncLogger.log("backgroundPoll: done in \(elapsed)ms (changes=\(anyChanges), account=\(accountId ?? "all"))")

        // Re-mirror historyIds after sync advances cursors — NSE needs fresh values
        if anyChanges { NSEDataBridge.mirrorLastHistoryIds() }

        // Revalidate AI subscription gate if closed
        await Self.revalidateAISubscriptionGate()

        // The timestamp was stamped by `backgroundPollRun` above, on completion
        // with connectivity even when nothing changed (the no-network case
        // returns false earlier and is correctly skipped).

        return true
    }

    /// TEMP: Kill switch to verify sync polling is the source of swipe lag. Remove after testing.
    static let syncDisabled = false

    // MARK: - Follow-up stage 2 (the sync design block in SyncEngineOneSyncAtATime.swift)

    /// Whether the follow-up stage 2 may start now: only in the foreground, and
    /// never in demo mode. Fast Sync does not hold it back: it stands in for a
    /// trigger's own read, which Fast Sync never held back (v1.11.2), so during
    /// Fast Sync it waits for the running catch-up slice and reads before the
    /// next one. In the background, where the processing job's fast sync runs,
    /// it does not start anyway.
    private var followUpMayStart: Bool {
        isForeground && !Self.syncDisabled && !DemoModeStore.shared.isActive
    }

    /// Whether the poll's stage 2 for every account may start now
    /// (`stageTwoForEveryAccount`): the follow-up's gate, and not during Fast
    /// Sync, when the poll skips its own reads.
    private var pollStageTwoMayStart: Bool {
        followUpMayStart && !AccountManagerState.shared.fastSyncModeActive
    }

    /// Runs the one stage 2 an account's follow-up flag asks for
    /// (`AccountManager.followUpRun` -> `SyncEngine.followUpPass`), asked when a
    /// trigger sets the flag and again when the account becomes free with the
    /// flag set. It waits for the work holding the turn to end. When a stage 2
    /// may not start, as in the background, it starts nothing: the flag stays
    /// set, and the next opening's stage 1 asks again when it ends. The same
    /// gate (`followUpMayStart`) is checked again when it gets the turn
    /// (`SyncEngine.followUpPass`): the app may have left while it waited. It
    /// stands in for the trigger's own read (in the foreground only, and for
    /// every folder, the stage 2), so it keeps that read's Fast Sync eligibility
    /// and side steps: it waits for the first paint, as the opening's reads do (the
    /// startup budget); when it read, the inbox reloads, as after a push's own
    /// read (`backgroundPoll`: the trigger's reload came before this read), and
    /// when it found changes the notification extension's cursors are mirrored
    /// again.
    func runSyncFollowUp(accountId: String) async {
        guard followUpMayStart else {
            BackgroundSyncLogger.logDebug("[SyncFollowUp] \(accountId.prefix(8)): no stage 2 now, the flag waits")
            return
        }
        guard await foregroundLaunchReady() else { return }
        #if DEBUG
        if let stageTwoHook { await stageTwoHook("follow-up \(accountId)"); return }
        #endif
        guard let account = try? await dbPool.read({ db in try Account.fetchOne(db, key: accountId) }),
              account.isActive else { return }
        BackgroundSyncLogger.logDebug("[SyncFollowUp] \(accountId.prefix(8)): stage 2")
        guard let result = await manager.followUpRun(account, mayStart: { self.followUpMayStart }) else { return }
        if result.hadChanges { NSEDataBridge.mirrorLastHistoryIds() }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
    }

    /// Stage 2 for every account, for a trigger that found the work it would
    /// start already running: a poll tick during a poll (#1313), a return to the
    /// app during the previous return's work (#1314). An account that is free
    /// runs it now; one that is busy gets its follow-up flag. The running work
    /// does the rest (the queued work, the push re-subscribe).
    private func stageTwoForEveryAccount(trigger: String) async {
        guard pollStageTwoMayStart else { return }
        BackgroundSyncLogger.logDebug("[SyncFollowUp] \(trigger): stage 2 for every account")
        #if DEBUG
        if let stageTwoHook { await stageTwoHook(trigger); return }
        #endif
        _ = await manager.foregroundPollRun()
    }

    /// A return to the app while the previous return's work still runs (the
    /// herd is skipped) still gets a read that starts after it (#1314): stage 2
    /// for every account once the inbox has painted. An account the running work
    /// holds gets its follow-up flag instead; nothing else of the herd runs again.
    func stageTwoForReturnDuringReturn() {
        Task {
            guard await foregroundLaunchReady() else { return }
            await stageTwoForEveryAccount(trigger: "return during a running return")
        }
    }

    /// The foreground poll (the timer's tick and a return's herd). Internal, not
    /// private, so a test drives a tick that lands during a poll (#1313).
    func poll() async {
        if testTakes("poll") { return }
        if Self.syncDisabled { return }
        // Pause all sync while demo mode is active — the user's real accounts must
        // not sync or churn the DB/UI underneath the demo (incl. demo entered from
        // the debug menu while logged in). Resumes on the next poll after exit.
        if DemoModeStore.shared.isActive {
            BackgroundSyncLogger.log("poll: SKIPPED — demo mode active")
            return
        }
        guard !isPollActive else {
            BackgroundSyncLogger.log("poll: SKIPPED — already polling")
            // The tick still gets its stage 2 (#1313); the running poll does the
            // queued work. The sync design block in SyncEngineOneSyncAtATime.swift.
            await stageTwoForEveryAccount(trigger: "poll tick during a poll")
            return
        }
        isPollActive = true
        defer { isPollActive = false }
        BackgroundSyncLogger.log("poll: START (foreground)")

        // During fast sync mode, skip delta syncs — they hold the IMAP lock for
        // STATUS checks across all folders, causing pauses in backfill. Still drain
        // pending ops and outbox so user actions are processed.
        var anyChanges = false
        if !AccountManagerState.shared.fastSyncModeActive {
            // Header sync — phase updates published per-account by foregroundSyncOne.
            // Syncs every account and reports the run
            // (`AccountManager.foregroundPollRun`): never raises the inbox banner,
            // clears it only when the run had no counted failure.
            let result = await manager.foregroundPollRun()
            anyChanges = result.hadChanges
            // Clear phases after a short delay so the terminal per-account phase
            // emission has a chance to render through the subtitle's throttle
            // before being wiped. Without this the phase lifetime is sub-ms.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                AccountManagerState.shared.clearSyncPhases()
            }
        }

        // Run maintenance once per poll cycle (not per account).
        await manager.syncEngine.scheduleMaintenanceInBackground(prune: .foreground)

        let pd0 = CFAbsoluteTimeGetCurrent()
        await manager.drainPendingQueue()
        let pd1 = CFAbsoluteTimeGetCurrent()
        await manager.drainOutbox()
        let pd2 = CFAbsoluteTimeGetCurrent()
        await manager.drainCalendarQueue()
        let pd3 = CFAbsoluteTimeGetCurrent()
        lastPollTime = Date()
        // Badge + unread counts already updated by UnreadCountManager during sync.
        BackgroundSyncLogger.logDebug("[SyncScheduler] Post-sync: drain=\(Int((pd1-pd0)*1000))ms outbox=\(Int((pd2-pd1)*1000))ms calendar=\(Int((pd3-pd2)*1000))ms")
        BackgroundSyncLogger.logDebug("[SyncScheduler] Poll completed at \(Date()) (changes: \(anyChanges))")
        BackgroundSyncLogger.log("poll: END (foreground, changes=\(anyChanges))")

        // Revalidate AI subscription gate if closed
        await Self.revalidateAISubscriptionGate()
    }

    // MARK: - Tier 2: Background App Refresh

    nonisolated static let backgroundTaskIdentifier = "ai.tabmail.sync"
    nonisolated static let backgroundAITaskIdentifier = "ai.tabmail.ai-processing"

    /// Schedule BGAppRefresh unconditionally (replaces any existing pending request).
    /// Used by: BGAppRefresh completion, foreground return, no-network skip, NetworkMonitor restore.
    func scheduleBackgroundSync() {
        #if DEBUG
        if let backgroundScheduleHook {
            backgroundScheduleHook(false)
            return
        }
        #endif
        submitBGAppRefreshRequest(caller: "schedule")
    }

    /// Schedule BGAppRefresh only if no request is already pending.
    /// Used by: push handler — avoids resetting the timer on every push,
    /// which would perpetually push BGAppRefresh forward if pushes arrive frequently.
    func scheduleBackgroundSyncIfNeeded() {
        BGTaskScheduler.shared.getPendingTaskRequests { [weak self] requests in
            let hasPending = requests.contains { $0.identifier == Self.backgroundTaskIdentifier }
            if !hasPending {
                Task { @MainActor in
                    self?.submitBGAppRefreshRequest(caller: "scheduleIfNeeded")
                }
            } else {
                BackgroundSyncLogger.log("BGAppRefresh scheduleIfNeeded: already pending, skipping")
            }
        }
    }

    private func submitBGAppRefreshRequest(caller: String) {
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        let intervalMin = Int(SyncConfig.bgAppRefreshIntervalSeconds / 60)
        request.earliestBeginDate = Date(timeIntervalSinceNow: SyncConfig.bgAppRefreshIntervalSeconds)
        do {
            try BGTaskScheduler.shared.submit(request)
            BackgroundSyncLogger.log("BGAppRefresh SCHEDULED (earliest: +\(intervalMin)min, caller=\(caller))")
            BackgroundSyncLogger.logBGAppRefresh("SCHEDULED (earliest: +\(intervalMin)min, caller=\(caller))")
            BackgroundSyncLogger.logDebug("[SyncScheduler] Background sync scheduled (\(caller))")

            // Verify iOS actually has the task pending
            BGTaskScheduler.shared.getPendingTaskRequests { requests in
                let ids = requests.map(\.identifier)
                let hasBGRefresh = ids.contains(Self.backgroundTaskIdentifier)
                let hasBGProcessing = ids.contains(Self.backgroundAITaskIdentifier)
                BackgroundSyncLogger.log("BGTask pending verify: refresh=\(hasBGRefresh) processing=\(hasBGProcessing) total=\(ids.count)")
            }
        } catch {
            BackgroundSyncLogger.log("BGAppRefresh SCHEDULE FAILED: \(error) (caller=\(caller))")
            BackgroundSyncLogger.logBGAppRefresh("SCHEDULE FAILED: \(error)")
            BackgroundSyncLogger.logDebug("[SyncScheduler] Failed to schedule background sync: \(error)")
        }
    }

    // BGTask handler methods are `nonisolated` because the expiration handler runs
    // on an arbitrary Apple-internal queue. In Swift 6, ALL locals in a @MainActor
    // method are main-actor-isolated — accessing them from the @Sendable expiration
    // handler triggers a dynamic isolation trap (EXC_BREAKPOINT). Making the method
    // nonisolated removes actor isolation from locals. BGTaskContext (@unchecked
    // Sendable class) holds shared state so it can be captured across isolation
    // domains without triggering region-based sending errors. The actual work runs
    // in Task { @MainActor in }.

    /// Self-imposed BGAppRefresh budget. We terminate our own work before iOS
    /// fires the expiration handler, so iOS sees us as well-behaved.
    /// iOS budget is ~30s; we leave 5s margin for cleanup + setTaskCompleted.
    private static let bgAppRefreshBudgetSeconds: TimeInterval = 25

    nonisolated func handleBackgroundSync(_ task: BGAppRefreshTask) {
        let ctx = BGTaskContext(label: "sync") { success in
            task.setTaskCompleted(success: success)
        }
        handleBackgroundSync(context: ctx) { expiration in task.expirationHandler = expiration }
    }

    nonisolated func handleBackgroundSync(
        context ctx: BGTaskContext,
        installExpirationHandler: (@escaping @Sendable () -> Void) -> Void
    ) {
        let networkConnected = NetworkMonitor.checkConnected()
        BackgroundSyncLogger.logDebug("[SyncScheduler] handleBackgroundSync() enter, thread=\(Thread.current), isMainThread=\(Thread.isMainThread)")
        BackgroundSyncLogger.log("BGAppRefresh STARTED (network=\(networkConnected))")
        BackgroundSyncLogger.logBGAppRefresh("STARTED (network=\(networkConnected))")

        // Opportunistic delivered-notification cleanup.
        Task { await NotificationCleanupService.sweepExpired() }


        // Set expiration handler BEFORE creating the Task so `task` is
        // used (property set) then sent (captured in Task) — satisfies
        // Swift 6 region-based "no use after send" rule.
        installExpirationHandler {
            BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC expiration handler fired, thread=\(Thread.current), isMainThread=\(Thread.isMainThread)")
            BackgroundSyncLogger.log("BGAppRefresh EXPIRED (iOS killed)")
            BackgroundSyncLogger.logBGAppRefresh("EXPIRED (iOS killed)")
            ctx.expire()
            // Wind down in-flight LLM/SQLite work in the inbox-scope queues so
            // suspension doesn't catch a SQLite write mid-flight (RUNNINGBOARD
            // 0xdead10cc). ctx.expire() already cancels the syncStartup Task,
            // but actor-owned inFlightTasks aren't its children — cancel them
            // explicitly via the unified helper.
            Task { await ctx.cancelQueues(inboxOnly: true) }
            // Mechanical 0xdead10cc backstop (ADR-IOS-041): suspend GRDB
            // databases NOW — cooperative cancellation above is asynchronous
            // and can't guarantee no lock is held when the process freezes.
            // Stragglers get SQLITE_ABORT and retry on next wake.
            ctx.suspendDatabases(reason: "BGAppRefresh expired")
            // Safety net: complete the task and reschedule even if the sync Task
            // never executed. Without this, iOS counts incomplete tasks as failures
            // and permanently throttles BGAppRefresh.
            if ctx.complete(success: false) != nil {
                Task { @MainActor in
                    self.scheduleBackgroundSync()
                    // Preserve the follow-up window for unfinished queued work.
                    self.scheduleBackgroundProcessing()
                }
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC expiration handler done")
        }
        BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC expirationHandler set")

        // BGAppRefreshTask: unified sync startup with budget-limited drain.
        let syncTask = Task { @MainActor in
            @MainActor func finishFailure() {
                guard ctx.complete(success: false) != nil else { return }
                self.scheduleBackgroundSync()
                self.scheduleBackgroundProcessing()
            }
            guard !ctx.expired, !Task.isCancelled else {
                finishFailure()
                return
            }
            // Resume databases (may be suspended from a previous quiesce) for
            // the duration of this BGTask; re-arm quiesce on exit (ADR-IOS-041).
            DatabaseSuspension.shared.beginBackgroundWork("bg-app-refresh")
            defer { DatabaseSuspension.shared.endBackgroundWork("bg-app-refresh") }
            // A BGTask can cold-launch a terminated app into the BACKGROUND,
            // where the SwiftUI scene `.task` never runs — so the DB may not be
            // built yet. Build/await it before any `AppDatabase.dbPool` access
            // (which force-unwraps `AppDatabase.shared`) → otherwise crash.
            guard await self.backgroundDatabaseReady() else {
                finishFailure()
                return
            }
            guard !ctx.expired, !Task.isCancelled else {
                finishFailure()
                return
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC Task body start")
            let pollActive = self.isPollActive
            BackgroundSyncLogger.logBGAppRefresh("Task body start (pollActive=\(pollActive), network=\(NetworkMonitor.checkConnected()))")

            // Skip background sync if a foreground poll is already running.
            if pollActive {
                BackgroundSyncLogger.log("BGAppRefresh SKIPPED (foreground poll active)")
                BackgroundSyncLogger.logBGAppRefresh("SKIPPED (foreground poll active)")
                BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC skipped — foreground poll active")
                if let success = ctx.complete(success: !Task.isCancelled) {
                    self.scheduleBackgroundSync()
                    if !success { self.scheduleBackgroundProcessing() }
                }
                return
            }

            // No network → skip sync but always reschedule. Can't rely solely on
            // NetworkMonitor restore — its handler runs in Task { @MainActor in }
            // which may not execute if the app is suspended before MainActor drains.
            #if DEBUG
            let connected = self.refreshNetworkAvailableForTesting ?? NetworkMonitor.checkConnected()
            #else
            let connected = NetworkMonitor.checkConnected()
            #endif
            guard connected else {
                BackgroundSyncLogger.log("BGAppRefresh SKIPPED (no network)")
                BackgroundSyncLogger.logBGAppRefresh("SKIPPED (no network)")
                BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC skipped — no network")
                if let success = ctx.complete(success: !Task.isCancelled) {
                    self.scheduleBackgroundSync()
                    if !success { self.scheduleBackgroundProcessing() }
                }
                return
            }

            #if DEBUG
            if let backgroundWorkHook = self.backgroundWorkHook {
                await backgroundWorkHook(true)
            } else {
                await self.performBackgroundRefreshWork()
            }
            #else
            await self.performBackgroundRefreshWork()
            #endif

            let success = !ctx.expired
            BackgroundSyncLogger.log("BGAppRefresh COMPLETED (success=\(success))")
            BackgroundSyncLogger.logBGAppRefresh("COMPLETED (success=\(success))")
            BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC completing: expired=\(ctx.expired), success=\(success)")
            if ctx.complete(success: !Task.isCancelled) != nil {
                self.scheduleBackgroundSync() // Re-schedule for next cycle
                self.scheduleBackgroundProcessing() // Always schedule BGProcessing
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler] SYNC Task body done")
        }
        ctx.setTask(syncTask)
        BackgroundSyncLogger.logDebug("[SyncScheduler] handleBackgroundSync() exit")
    }

    private func performBackgroundRefreshWork() async {
        await self.syncStartup(inboxOnly: true, drain: .budget(Self.bgAppRefreshBudgetSeconds))

        // One-time FTS tokenizer migration (ADR-024) — small post-sync slice
        // only, so the refresh window's primary purpose (sync) is never
        // starved. No-op when nothing is stale; cancellation/expiration
        // winds down at a shard boundary.
        await SearchIndex.shared.rebuildStaleTokenizerShards(
            deadline: Date().addingTimeInterval(SearchConfig.retokenizeShortWindowBudgetSec))
    }

    // MARK: - Tier 3: Background Processing (long-running)

    /// Schedule BGProcessingTask to drain body/AI/embedding queues + backfill.
    /// Called immediately after BGAppRefreshTask or silent push completes,
    /// so queued work from the delta sync gets processed promptly.
    /// Also called on app background as a periodic fallback.
    func scheduleBackgroundProcessing() {
        #if DEBUG
        if let backgroundScheduleHook {
            backgroundScheduleHook(true)
            return
        }
        #endif
        let request = BGProcessingTaskRequest(identifier: Self.backgroundAITaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        // No artificial delay — run as soon as iOS allows.
        // When triggered after a BGAppRefreshTask/push, iOS typically runs it
        // promptly since the app is already awake.
        request.earliestBeginDate = nil
        do {
            try BGTaskScheduler.shared.submit(request)
            BackgroundSyncLogger.log("BGProcessing SCHEDULED")
            BackgroundSyncLogger.logBGProcessing("SCHEDULED")
            BackgroundSyncLogger.logDebug("[SyncScheduler] Background processing scheduled")
        } catch {
            BackgroundSyncLogger.log("BGProcessing SCHEDULE FAILED: \(error.localizedDescription)")
            BackgroundSyncLogger.logBGProcessing("SCHEDULE FAILED: \(error.localizedDescription)")
            BackgroundSyncLogger.logDebug("[SyncScheduler] Failed to schedule background processing: \(error)")
        }
    }

    /// Legacy name alias for call sites that haven't been updated yet.
    func scheduleBackgroundAIProcessing() {
        scheduleBackgroundProcessing()
    }

    nonisolated func handleBackgroundAIProcessing(_ task: BGProcessingTask) {
        let ctx = BGTaskContext(label: "processing") { success in
            task.setTaskCompleted(success: success)
        }
        handleBackgroundAIProcessing(context: ctx) { expiration in task.expirationHandler = expiration }
    }

    nonisolated func handleBackgroundAIProcessing(
        context ctx: BGTaskContext,
        installExpirationHandler: (@escaping @Sendable () -> Void) -> Void
    ) {
        BackgroundSyncLogger.logDebug("[SyncScheduler] handleBackgroundProcessing() enter, thread=\(Thread.current), isMainThread=\(Thread.isMainThread)")
        BackgroundSyncLogger.log("BGProcessing STARTED")
        BackgroundSyncLogger.logBGProcessing("STARTED")

        installExpirationHandler {
            BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING expiration handler fired, thread=\(Thread.current), isMainThread=\(Thread.isMainThread)")
            BackgroundSyncLogger.log("BGProcessing EXPIRED (iOS killed)")
            BackgroundSyncLogger.logBGProcessing("EXPIRED (iOS killed)")
            ctx.expire()
            // Same wind-down rationale as the BGAppRefresh handler — but the
            // BGProcessing path runs the full backfill+embedding fan-out, so
            // cancel inboxOnly: false to also reach BackfillAIQueue / embedding
            // queues whose actor-owned Tasks ctx.expire() doesn't reach.
            Task { await ctx.cancelQueues(inboxOnly: false) }
            // Mechanical 0xdead10cc backstop (ADR-IOS-041) — see the
            // BGAppRefresh expiration handler for rationale.
            ctx.suspendDatabases(reason: "BGProcessing expired")
            if ctx.complete(success: false) != nil {
                // Expiration retains an unconditional follow-up window.
                Task { @MainActor in
                    self.scheduleBackgroundProcessing()
                }
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING expiration handler done")
        }
        BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING expirationHandler set")

        // BGProcessingTask = heavy work. Drains body/AI/embedding queues populated
        // by the preceding BGAppRefreshTask or silent push delta sync.
        // Has minutes of execution time (vs 30s for BGAppRefreshTask).
        let processingTask = Task { @MainActor in
            @MainActor func finishFailure() {
                guard ctx.complete(success: false) != nil else { return }
                self.scheduleBackgroundProcessing()
            }
            guard !ctx.expired, !Task.isCancelled else {
                finishFailure()
                return
            }
            // Resume databases (may be suspended from a previous quiesce) for
            // the duration of this BGTask; re-arm quiesce on exit (ADR-IOS-041).
            DatabaseSuspension.shared.beginBackgroundWork("bg-processing")
            defer { DatabaseSuspension.shared.endBackgroundWork("bg-processing") }
            // A BGTask can cold-launch a terminated app into the BACKGROUND,
            // where the SwiftUI scene `.task` never runs — so the DB may not be
            // built yet. Build/await it before any `AppDatabase.dbPool` access
            // (which force-unwraps `AppDatabase.shared`) → otherwise crash.
            guard await self.backgroundDatabaseReady() else {
                finishFailure()
                return
            }
            guard !ctx.expired, !Task.isCancelled else {
                finishFailure()
                return
            }
            let taskT0 = CFAbsoluteTimeGetCurrent()
            BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING Task body start")
            BackgroundSyncLogger.logBGProcessing("Task body start")

            // Enable turbo/fast-sync mode — BGProcessing has minutes of budget,
            // maximize throughput by skipping delta sync pauses and using aggressive backfill.
            // The fast-sync flag is the job's throughput switch, not a user's Fast
            // Sync: older-mail body downloads during the job follow the job's walk
            // decision instead (#1064). Both flags are set and cleared together in
            // one MainActor step (this task is MainActor), and the body gate reads
            // both in one MainActor step, so no reader pairs the job's Fast Sync with
            // "no job". Clearing the job flag first and Fast Sync in a later task
            // opened a window that admitted downloads under Low Power Mode.
            // The job's Wi-Fi state is measured once, concurrently: the flags and
            // the work start at once, so the job's scans (listings, change checks,
            // the catch-up) never wait for the reading. Until it lands the value is
            // unknown (nil) and the job's downloads hold: the body gate's job branch
            // and the job's walk. Once it lands, both decide with that one value, so
            // one decision has one network input. NetworkMonitor is not used: a job
            // that launched the app from terminated never starts it (#1064).
            AccountManagerState.shared.fastSyncModeActive = true
            SyncEngine.backgroundProcessingJobActive.withLock { $0 = true }
            SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 = nil }
            let wifiMeasurement = Task { @MainActor in
                let onWiFi = await Self.measureJobOnWiFi()
                // Published only while this job still runs: the defer below
                // cancels this task in the same MainActor step that clears the job.
                guard !Task.isCancelled else { return }
                SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 = onWiFi }
            }
            defer {
                wifiMeasurement.cancel()
                AccountManagerState.shared.fastSyncModeActive = false
                SyncEngine.backgroundProcessingJobActive.withLock { $0 = false }
                SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 = nil }
            }

            #if DEBUG
            if let backgroundWorkHook = self.backgroundWorkHook {
                await backgroundWorkHook(false)
            } else {
                await self.performBackgroundProcessingWork()
            }
            #else
            await self.performBackgroundProcessingWork()
            #endif

            let totalElapsed = Int((CFAbsoluteTimeGetCurrent() - taskT0) * 1000)
            let success = !ctx.expired
            BackgroundSyncLogger.log("BGProcessing COMPLETED in \(totalElapsed)ms (success=\(success))")
            BackgroundSyncLogger.logBGProcessing("COMPLETED in \(totalElapsed)ms (success=\(success))")
            BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING completing in \(totalElapsed)ms: expired=\(ctx.expired), success=\(success)")
            guard let completionSuccess = ctx.complete(success: !Task.isCancelled) else { return }
            if !completionSuccess {
                self.scheduleBackgroundProcessing()
                return
            }
            // Only reschedule if queues still have work — prevents unconditional
            // rescheduling. Pending tokenizer-shard conversions count as work so
            // an interrupted migration gets another BG window.
            if await self.backgroundProcessingHasWork() {
                self.scheduleBackgroundProcessing()
            }
            BackgroundSyncLogger.logDebug("[SyncScheduler] PROCESSING Task body done")
        }
        ctx.setTask(processingTask)
        BackgroundSyncLogger.logDebug("[SyncScheduler] handleBackgroundProcessing() exit")
    }

    private func performBackgroundProcessingWork() async {
        // Full startup: sync + drain all queues + backfill + notification refresh
        await self.syncStartup(inboxOnly: false, drain: .full)

        // One-time FTS tokenizer migration (ADR-024) — AFTER sync so it never
        // steals resources from push/sync work. No-op when no stale shards
        // remain; resumes at the next unconverted shard; ctx.expire()
        // cancellation winds it down at a shard boundary (each shard is one
        // transaction). No deadline — BGProcessing has minutes of budget.
        await SearchIndex.shared.rebuildStaleTokenizerShards()

        // Last: give the databases' empty pages back to the device (ADR-IOS-121),
        // after the cleanup above (`syncStartup`'s WAL maintenance prunes and
        // evicts) has freed them, in short steps. Only a database the user has
        // upgraded to INCREMENTAL (`DatabaseUpgrade`) gets steps; this never runs
        // the upgrade's `VACUUM`. It stops between steps when the app comes forward or the job ends
        // (`DatabaseSuspension`), so it runs detached like the maintenance pass, at
        // `.medium`, the floor for GRDB work (ADR-IOS-031); its writes still queue at
        // the background tier (`AppDatabase.backgroundPool`).
        if !Task.isCancelled {
            await Task.detached(priority: .medium) {
                let targets = await SyncEngine.appSpaceReturnTargets(emailPool: AppDatabase.backgroundPool)
                await SyncEngine.runOvernightSpaceReturn(targets: targets)
            }.value
        }
    }

    private func backgroundProcessingHasWork() async -> Bool {
        #if DEBUG
        if let processingHasWorkHook { return await processingHasWorkHook() }
        #endif
        let workLeft = await Self.inboxWorkLeft()
        let staleShards = await SearchIndex.shared.hasStaleTokenizerShards()
        return workLeft || staleShards
    }

    /// The background job's walk decision. The backfill always runs, so the folder
    /// scans always run (#1063); Low Power Mode, and Wi-Fi-only off Wi-Fi, hold back
    /// the walk only.
    nonisolated static func backgroundBackfillPlan(isLowPowerMode: Bool, wifiOnly: Bool, onWiFi: Bool) -> Bool {
        !isLowPowerMode && (!wifiOnly || onWiFi)
    }

    /// The job's backfill stage: every account's backfill runs, so its folder
    /// scans run, under any gate; the decision passed to `run` holds the walk only.
    /// Each account's run gets `budget` seconds from the moment it starts with the
    /// reading known (the `Date` passed to `run`).
    /// `onWiFi` nil (the job's Wi-Fi reading has not landed) never delays a scan:
    /// a scan-only pre-pass runs at once and is cancelled the moment `awaitOnWiFi`
    /// returns the reading (at most `SyncConfig.wifiCheckTimeoutSeconds` after job
    /// start, picked up within `backfillBodyGateRecheckSeconds`). Then the account
    /// runs exactly what it would have run had the reading been known at the
    /// start: the same pipeline (walk if the plan allows it, then the catch-up)
    /// with the same `budget`, so the pre-pass never shifts budget between the
    /// scans and the walk (#1064). A pre-pass that finishes first just waits for
    /// the reading. `awaitOnWiFi` returning nil (the job ended or was cancelled)
    /// runs nothing more.
    nonisolated static func runBackgroundBackfill(
        accounts: [Account], isLowPowerMode: Bool, wifiOnly: Bool, onWiFi: Bool?, budget: TimeInterval,
        awaitOnWiFi: @escaping @Sendable () async -> Bool?,
        run: @escaping @Sendable (Account, Bool, Date) async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for account in accounts {
                group.addTask {
                    let reading: Bool?
                    if let onWiFi {
                        reading = onWiFi
                    } else {
                        // nil: the pre-pass ended; .some: the reading (nil = job over).
                        reading = await withTaskGroup(of: Bool??.self, returning: Bool?.self) { prePass in
                            prePass.addTask {
                                await run(account, false, Date(timeIntervalSinceNow: budget))
                                return nil
                            }
                            prePass.addTask { .some(await awaitOnWiFi()) }
                            var landed: Bool?
                            for await result in prePass {
                                guard case .some(let value) = result else { continue }
                                landed = value
                                prePass.cancelAll()
                            }
                            return landed
                        }
                    }
                    guard !Task.isCancelled, let reading else { return }
                    await run(
                        account, backgroundBackfillPlan(isLowPowerMode: isLowPowerMode, wifiOnly: wifiOnly, onWiFi: reading),
                        Date(timeIntervalSinceNow: budget))
                }
            }
        }
    }

    #if DEBUG
    /// Test seam for the job's Wi-Fi measurement, nil (the default) in normal use.
    /// `measureJobPathFacts` uses a live NWPathMonitor, so a test cannot choose its answer.
    nonisolated static let jobOnWiFiMeasurementForTesting = Mutex<Bool?>(nil)
    /// Path-facts variant: the measurement classifies these facts with the
    /// production rule (`SyncEngine.onUnmeteredNetwork`) instead of a live path.
    nonisolated static let jobPathFactsForTesting = Mutex<NetworkPathFacts?>(nil)
    /// Held variant: when set, the measurement awaits it and returns its answer,
    /// so a test can keep the reading unknown while the job's work runs.
    nonisolated static let jobOnWiFiMeasurementHoldForTesting = Mutex<(@Sendable () async -> Bool)?>(nil)
    #endif

    /// The background processing job's one Wi-Fi measurement, started at job start
    /// concurrently with the job's work (`handleBackgroundAIProcessing`, #1064):
    /// true only on an unmetered network (`SyncEngine.onUnmeteredNetwork`, the rule
    /// the foreground gate applies too), so a Personal Hotspot is metered and wired
    /// Ethernet is not. A path not reported within `SyncConfig.wifiCheckTimeoutSeconds`
    /// counts as metered.
    nonisolated static func measureJobOnWiFi() async -> Bool {
        #if DEBUG
        if let hold = jobOnWiFiMeasurementHoldForTesting.withLock({ $0 }) { return await hold() }
        if let onWiFi = jobOnWiFiMeasurementForTesting.withLock({ $0 }) { return onWiFi }
        if let facts = jobPathFactsForTesting.withLock({ $0 }) { return SyncEngine.onUnmeteredNetwork(facts) }
        #endif
        guard let facts = await measureJobPathFacts() else { return false }
        return SyncEngine.onUnmeteredNetwork(facts)
    }

    /// The current network path's facts from one NWPathMonitor update, or nil when
    /// none arrives within `SyncConfig.wifiCheckTimeoutSeconds`.
    /// NWPathMonitor.pathUpdateHandler can fire multiple times (races with cancel()),
    /// so guard the continuation with a Mutex to prevent double-resume (EXC_BREAKPOINT).
    nonisolated static func measureJobPathFacts() async -> NetworkPathFacts? {
        BackgroundSyncLogger.logDebug("[SyncScheduler] measureJobPathFacts() enter")
        let result: NetworkPathFacts
        do {
            result = try await withTimeout(seconds: SyncConfig.wifiCheckTimeoutSeconds) {
                await withCheckedContinuation { continuation in
                    let resumed = Mutex(false)
                    let monitor = NWPathMonitor()
                    monitor.pathUpdateHandler = { path in
                        let facts = NetworkPathFacts(path: path)
                        BackgroundSyncLogger.logDebug("[SyncScheduler] path update: \(facts), thread=\(Thread.current)")
                        monitor.cancel()
                        if !resumed.withLock({ let was = $0; $0 = true; return was }) {
                            continuation.resume(returning: facts)
                        } else {
                            BackgroundSyncLogger.logDebug("[SyncScheduler] path DUPLICATE callback suppressed")
                        }
                    }
                    monitor.start(queue: DispatchQueue(label: "wifi-check"))
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[SyncScheduler] path check timed out after \(SyncConfig.wifiCheckTimeoutSeconds)s — assuming not on Wi-Fi")
            return nil
        }
        BackgroundSyncLogger.logDebug("[SyncScheduler] measureJobPathFacts() = \(result)")
        return result
    }

    // MARK: - AI Subscription Gate

    /// Revalidate AI subscription gate via whoami if closed.
    private static func revalidateAISubscriptionGate() async {
        let gate = AISubscriptionGate.shared
        guard !gate.isActive else { return }
        // Capture the sign-in epoch BEFORE the network await: a response that
        // lands after a sign-out belongs to the previous account and must not
        // open the gate — or stamp routing authority — for the next one.
        let generation = gate.signInGeneration
        do {
            let info = try await BackendClient().fetchAccountInfo()
            if info.hasSubscription == true {
                // Open-only by design: this path exists to reopen a closed gate,
                // never to close one. Routing the OPEN direction through `apply`
                // additionally stamps the trial flag from the same authoritative
                // body, and cannot change the open-only semantics — the negative
                // branch still makes no call at all. With an active subscription
                // the derivation can only report "trial not ended", which is
                // exactly what this response says.
                gate.applyIfCurrentEpoch(info, fetchedInGeneration: generation)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[AISubscriptionGate] Revalidation failed: \(error)")
        }
    }
}
