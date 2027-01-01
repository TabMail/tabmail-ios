/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import UIKit

actor SyncEngine {
    private(set) var providers: [String: any EmailProvider] = [:]
    private(set) var workQueues: [String: ProviderWorkQueue] = [:]

    /// Roles to sync messages for (inbox gets most, others get fewer)
    nonisolated static let syncedPrimaryRoles: Set<FolderRole> = [.inbox]
    nonisolated static let syncedSecondaryRoles: Set<FolderRole> = [.sent, .drafts, .trash, .archive, .spam]
    let primaryRoles = SyncEngine.syncedPrimaryRoles
    let secondaryRoles = SyncEngine.syncedSecondaryRoles

    /// Per account: a listing in the current foreground pass that proved
    /// nothing. Only grows during the pass (every unproven `listFolder` and
    /// full-sync listing adds the account; nothing removes it but the start of
    /// the next pass), so an error after it, in any later folder or route,
    /// never loses it; `lastFullSyncAt` is stamped only when the account is not
    /// in it (#755).
    var unprovenListingPasses: Set<UUID> = []

    var headerBackfillTasks: [String: Task<Void, Never>] = [:]

    /// When the account's current catch-up slice window ends (ADR-IOS-107, #766):
    /// no catch-up slice of the account, from any run, starts before it, so slices
    /// run back to back send at most `SyncConfig.catchUpSliceMaxRequests` per
    /// `SyncConfig.catchUpSliceIntervalSeconds`. In memory only; a relaunch starts afresh.
    var catchUpSliceWindowEnds: [String: Date] = [:]

    /// Per account: the catch-up run user actions started (#1109,
    /// `SyncEngine.startAccessCatchUp`), one at a time, and the folders the
    /// actions landed in that it has not taken yet. In memory only: the folders
    /// are followed, so the backfill worker's catch-up checks them anyway.
    var accessCatchUpTasks: [String: Task<Void, Never>] = [:]
    var accessCatchUpPending: [String: Set<String>] = [:]

    /// Per account: the other-folder run a clock-due foreground pass started
    /// (#1110, `SyncEngine.startOtherFolderRun`), at most one at a time, and when
    /// each other folder's read last finished or failed, so the next run reads
    /// the folders read longest ago first. In memory only: a relaunch reads
    /// every other folder in stored order at its first run.
    var otherFolderRunTasks: [String: Task<Void, Never>] = [:]
    var otherFolderAttemptedAt: [String: [String: Date]] = [:]

    #if DEBUG
    /// Test-only seam (`setCatchUpSliceStartHookForTesting`): called with the
    /// folders each catch-up slice asks, as it starts, and awaited, so a test
    /// can tell which slice sent each request. Nil outside tests.
    var catchUpSliceStartHookForTesting: (@Sendable ([String]) async -> Void)?
    /// Test-only seam (`setCatchUpAfterReadHookForTesting`): called with the
    /// folders a catch-up slice read, once the provider has returned and before
    /// anything is applied, and awaited, so a test can hold a slice that has
    /// read the server inside its turn. Nil outside tests.
    var catchUpAfterReadHookForTesting: (@Sendable ([String]) async -> Void)?
    /// Test-only seam (`setAccessCatchUpClockForTesting`): the clock access
    /// catch-up runs are measured on. Nil outside tests: the real clock.
    var accessCatchUpClockForTesting: (@Sendable () -> Date)?
    /// Test-only seam (`setOtherFolderRunClockForTesting`): the clock other-folder
    /// runs are measured on. Nil outside tests: the real clock.
    var otherFolderRunClockForTesting: (@Sendable () -> Date)?
    #endif

    /// Generation counter per account — prevents stale task defer from clearing
    /// a replacement task's dictionary entry after resetCrawlState.
    var backfillGeneration: [String: Int] = [:]

    /// FTS bulk-indexing tasks, keyed by account ID (one per account).
    var bulkIndexTasks: [String: Task<Void, Never>] = [:]

    /// In-flight guard for the one-time FTS reconciliation. `syncStartup` can
    /// spawn multiple +5s heal tasks (foreground return, push, BGRefresh) and
    /// the UserDefaults gate is only written on completion, so two overlapping
    /// reconciliations were possible — idempotent but wasteful. Actor-isolated;
    /// the check-and-set in `oneTimeFTSReconciliation` is synchronous (no
    /// suspension point), so it is race-free under actor reentrancy.
    var ftsReconcileInFlight = false

    /// Folder ids with a deletion-reconcile walk in flight (ADR-IOS-051).
    /// Prevents overlapping walks for the same folder when full sync and a
    /// delta poll both trip the count-mismatch trigger on a slow server.
    /// Actor-isolated; the check-and-insert in
    /// `reconcileExternallyDeletedMessages` is synchronous, so it is
    /// race-free under actor reentrancy. Duplicate walks would be idempotent
    /// (delete-twice is a no-op) but waste a full-folder SEARCH pass.
    var deletionReconcileInFlight: Set<String> = []

    /// The accounts with a sync pass running, and for each the passes waiting
    /// their turn, in turn order (`oneSyncAtATime`): oldest first, except a
    /// follow-up or the folder view's listing (`.aheadOfBackgroundChunks`),
    /// which stands ahead of the catch-up slices waiting (#1360).
    var syncPassRunning: Set<String> = []
    var syncPassWaiters: [String: [SyncTurnWaiter]] = [:]
    #if DEBUG
    /// Test harness only: how many waiters went in ahead of a waiting catch-up
    /// slice (`waitForSyncTurn`), so a fuzz can check that its seeds reordered
    /// the line at all (#1360).
    var syncTurnOvertakesForTesting = 0
    #endif
    /// For each account whose turn is held, where the pass holding it was
    /// started (`caller:line`), so a pass that waited names in the debug log
    /// what it waited behind (`[SyncTurnWait]`). Read by nothing else. A label
    /// is stored only with debug logging on; with it off, `recordSyncTurnHolder`
    /// drops any label left from a time it was on.
    var syncTurnHolders: [String: String] = [:]
    var syncTurnWaiterSerial: UInt64 = 0
    /// Waiters the test harness released after an overrun (`syncTurnWaitWatch`).
    var overrunSyncTurnWaiters: Set<UInt64> = []
    /// The accounts a sync trigger found busy: each gets one follow-up stage 2
    /// when its running work ends (`oneSyncAtATimeOrFollowUp`; the sync design
    /// block at the top of SyncEngineOneSyncAtATime.swift). In memory only: a
    /// launch runs every account's stage 1 and stage 2 anyway.
    var syncFollowUpWanted: Set<String> = []

    /// Header walks (`runBackfillWalk`) executing now, foreground or job. A walk
    /// admitted before a download gate closed keeps running on its own snapshot,
    /// so Fast Sync's keep-awake lock reads this, not the gate, to know the walk
    /// is still progressing (#1098).
    var runningBackfillWalks = 0
    var backfillWalkRunning: Bool { runningBackfillWalks > 0 }

    /// Embedding rebuild task (one at a time).

    /// One-shot flag so the `recoverIncompleteHeaders` EXPLAIN QUERY PLAN probe
    /// only logs once per process lifetime. Diagnosing the persistent 3-5s cost
    /// we see even when the query returns 0 rows.
    var recoverIncompleteExplainLogged = false

    /// The clock a change pass's read budget is measured on (`ChangeContext.clock`,
    /// `changeReadEnd`). The wall clock in the app; a test injects its own so a
    /// read that runs past its budget needs no real waiting.
    nonisolated let changeReadClock: @Sendable () -> Date

    /// Asks for an account's follow-up stage 2 when its turn is released with its
    /// follow-up flag set (`handOverSyncPass`). The app's engine asks
    /// `SyncScheduler.runSyncFollowUp`, which runs it only in the foreground; an
    /// engine built without one, as most tests build it, asks nothing.
    nonisolated let syncFollowUp: @Sendable (_ accountId: String) -> Void

    init(
        changeReadClock: @escaping @Sendable () -> Date = { Date() },
        syncFollowUp: @escaping @Sendable (_ accountId: String) -> Void = { _ in }
    ) {
        self.changeReadClock = changeReadClock
        self.syncFollowUp = syncFollowUp
    }

    /// GRDB DatabasePool for foreground SYNC — full / delta / pull-down / on-demand /
    /// pagination — at `.normal` (`AppDatabase.syncPool`), so it beats the deep
    /// background FILLING queues in `DatabaseWriteQueue` but still yields to the merge
    /// and to a live user action (`.priority`). `.normal` comes from the POOL (not a
    /// `PriorityGate.normal { }` override), so it survives the `Task.detached` the
    /// per-folder fullSync writes run in. Backfill / FTS self-heal / maintenance write
    /// via `AppDatabase.backgroundPool` directly (`.background`).
    ///
    /// ⚑ HOW THE MAINTENANCE HALF OF THAT SENTENCE IS TRUE, since it is not a property
    /// this file can enforce: `runWALMaintenance` takes its pool as a PARAMETER, so the
    /// tier is whatever each CALLER hands it. It holds because both production callers
    /// name `AppDatabase.backgroundPool` — `scheduleMaintenanceInBackground` (the
    /// foreground poll) and `SyncScheduler`'s `.full` BGProcessing drain. It was FALSE
    /// until 2026-08-05, when the BGProcessing caller still passed `AppDatabase.dbPool`
    /// (the default `.priority` tier) and the pass's trailing whole-database `ANALYZE`
    /// could therefore take SQLite's single writer ahead of a queued user action.
    /// A third caller re-breaks it silently, so the property is pinned at the call
    /// sites by `everyWALMaintenanceCallSitePassesABackgroundPool`, not here.
    var dbPool: PrioritizedDatabase { AppDatabase.syncPool }

    /// Read current fast sync mode state from AccountManager (MainActor hop).
    func getIsFastSync() async -> Bool {
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive }
    }

    /// Compute current backfill profile from device power state.
    /// Four tiers:
    ///   .turbo      — user-triggered fast sync. Max throughput, UI may lag.
    ///   .aggressive — plugged in. Full throughput, UI stays responsive (priority lock).
    ///   .normal     — on battery. Moderate progress, reasonable drain.
    ///   .low        — thermal throttling. Minimal resource usage.
    /// Note: Low Power Mode and battery < 20% hold only the walk; the folder scans
    /// still run (backfillWalkAllowed, #1063).
    /// Reads UIDevice state via MainActor hop — always returns latest power state.
    func getBackfillProfile() async -> BackfillProfile {
        await MainActor.run {
            let isFastSync = AccountManagerState.shared.fastSyncModeActive
            if isFastSync { return .turbo }
            let isOnPower = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
            let isThermallyThrottled = ProcessInfo.processInfo.thermalState == .critical || ProcessInfo.processInfo.thermalState == .serious
            if isOnPower && !isThermallyThrottled {
                return .aggressive
            }
            if isThermallyThrottled {
                return .low
            }
            return .normal
        }
    }

    /// The power state together with the background-job flag and the job's Wi-Fi
    /// measurement, all read in ONE MainActor step. The job sets and clears its
    /// synthetic Fast Sync, the job flag and its (still unknown) Wi-Fi measurement
    /// together in one MainActor step (`SyncScheduler.handleBackgroundAIProcessing`),
    /// and publishes the reading on the MainActor only while the job runs, so a
    /// reader never pairs the job's Fast Sync with "no job", nor the job with
    /// another job's network (#1064). `jobOnWiFi` nil: the reading has not landed.
    nonisolated static func currentBackfillPowerAndJobState() async
        -> (power: (fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float), jobActive: Bool, jobOnWiFi: Bool?)
    {
        #if DEBUG
        if let hook = Self.backfillPowerReadHookForTesting.withLock({ $0 }) { await hook() }
        if let state = Self.backfillPowerStateForTesting.withLock({ $0 }) {
            // The seam replaces the device readings; the app's Fast Sync flag and the
            // job flag are still read live, so a test drives the real job entry/exit.
            return await MainActor.run {
                ((state.fastSync || AccountManagerState.shared.fastSyncModeActive, state.lowPowerMode,
                  state.onPower, state.batteryLevel),
                 backgroundProcessingJobActive.withLock { $0 },
                 backgroundProcessingJobOnWiFi.withLock { $0 })
            }
        }
        #endif
        return await MainActor.run {
            let battery = UIDevice.current.batteryState
            return ((AccountManagerState.shared.fastSyncModeActive, ProcessInfo.processInfo.isLowPowerModeEnabled,
                     battery == .charging || battery == .full, UIDevice.current.batteryLevel),
                    backgroundProcessingJobActive.withLock { $0 },
                    backgroundProcessingJobOnWiFi.withLock { $0 })
        }
    }

    #if DEBUG
    /// Test seams for the backfill worker, nil (the default) in normal use: the
    /// power state `backfillPowerState` returns instead of the device's, and the
    /// wait between cycles, called with its length in seconds instead of
    /// sleeping. They exist because a simulator cannot enter Low Power Mode and
    /// no test can wait out the worker's pauses.
    nonisolated static let backfillPowerStateForTesting =
        Mutex<(fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float)?>(nil)
    /// Awaited at the start of every power read, so a test can park an admission
    /// decision across the read the way the production MainActor hop suspends.
    nonisolated static let backfillPowerReadHookForTesting = Mutex<(@Sendable () async -> Void)?>(nil)
    /// Awaited in `backfillDownloadsAllowedNow` after the power/job read and before
    /// the decision uses it, so a test can let the job end across that gap.
    nonisolated static let backfillAdmissionDecisionHookForTesting = Mutex<(@Sendable () async -> Void)?>(nil)
    nonisolated static let backfillSleepForTesting = Mutex<(@Sendable (TimeInterval) async -> Void)?>(nil)
    /// Awaited at the start of every header walk, after it counts itself running,
    /// so a test can hold a walk in progress.
    nonisolated static let backfillWalkStartedHookForTesting = Mutex<(@Sendable () async -> Void)?>(nil)
    #endif

    /// The worker's wait between cycles.
    nonisolated static func backfillSleep(seconds: TimeInterval) async {
        #if DEBUG
        if let sleeper = backfillSleepForTesting.withLock({ $0 }) { await sleeper(seconds); return }
        #endif
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// The foreground worker's walk decision for one cycle, from one snapshot.
    /// The cycle always runs, so the folder scans (the catch-up) always run; the
    /// gates hold only the walk, which downloads mail (#1063). Low Power Mode off
    /// power, or battery below 20% off power, holds it (fast sync lifts both), and
    /// so does the Wi-Fi-only setting on an expensive network.
    nonisolated static func backfillWalkAllowed(
        fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float, wifiOnly: Bool, expensive: Bool
    ) -> Bool {
        // batteryLevel is -1 when monitoring is off (it is set in TabMailApp.init).
        let powerHeld = !fastSync && !onPower && (lowPowerMode || (batteryLevel >= 0 && batteryLevel < 0.20))
        return !powerHeld && !(wifiOnly && expensive)
    }

    /// The one meaning of "on Wi-Fi" for the Wi-Fi-only setting (#1064): an
    /// unmetered network, a satisfied path that iOS does not mark expensive,
    /// whatever the interface. The setting saves metered data, so wired Ethernet
    /// counts and a Personal Hotspot (Wi-Fi marked expensive) does not. Read by all three
    /// older-mail download decisions: the foreground gate
    /// (`backfillDownloadsAllowed`, from NetworkMonitor's path), and the job's body
    /// gate and walk (both from the job's one measurement, `SyncScheduler.measureJobOnWiFi`).
    nonisolated static func onUnmeteredNetwork(_ facts: NetworkPathFacts) -> Bool {
        facts.satisfied && !facts.isExpensive
    }

    /// The Wi-Fi-only preference (Settings toggle, unset = on). Read once at the
    /// start of each gate decision and passed through (snapshot rule).
    nonisolated static func backfillWifiOnlySetting() -> Bool {
        UserDefaults.standard.object(forKey: SyncScheduler.wifiOnlyKey) as? Bool ?? true
    }

    /// True while the BGProcessing job runs (`SyncScheduler.handleBackgroundAIProcessing`).
    /// The job sets fast sync for throughput, so the body gate must not read that
    /// flag as a user's Fast Sync: during the job, older-mail bodies follow the
    /// job's own walk decision (`SyncScheduler.backgroundBackfillPlan`, #1064).
    nonisolated static let backgroundProcessingJobActive = Mutex<Bool>(false)

    /// The running job's network state (an unmetered network, `onUnmeteredNetwork`), measured
    /// once with `SyncScheduler.measureJobOnWiFi`, started at job start concurrently with
    /// the job's work so no scan waits for it. nil (unknown) from job start until
    /// the reading lands, then true/false; written on the MainActor, reset to nil
    /// in the same MainActor step that clears `backgroundProcessingJobActive`.
    /// Both the job's walk and the body gate's job branch decide with this one
    /// value and hold while it is unknown, so one decision has one network input
    /// (#1064). The job may launch the app from terminated, where NetworkMonitor
    /// never starts; this does not read it. nil outside a job (never read then).
    nonisolated static let backgroundProcessingJobOnWiFi = Mutex<Bool?>(nil)

    /// Waits for the running job's Wi-Fi reading, re-checking every
    /// `SyncConfig.backfillBodyGateRecheckSeconds` (through `backfillSleep`, so a
    /// test controls the wait). Returns nil if the job ends or the task is
    /// cancelled first. The reading itself is bounded by
    /// `SyncConfig.wifiCheckTimeoutSeconds`. Used only by the job's walk, after its
    /// scans have run (`SyncScheduler.runBackgroundBackfill`).
    nonisolated static func awaitBackgroundProcessingJobOnWiFi() async -> Bool? {
        while !Task.isCancelled {
            let (active, onWiFi) = await MainActor.run {
                (backgroundProcessingJobActive.withLock { $0 }, backgroundProcessingJobOnWiFi.withLock { $0 })
            }
            guard active else { return nil }
            if let onWiFi { return onWiFi }
            await backfillSleep(seconds: SyncConfig.backfillBodyGateRecheckSeconds)
        }
        return nil
    }

    /// One older-mail body download decision (BackfillBodyQueue, #1064). Each call
    /// is its own operation: the Wi-Fi-only preference is snapshotted first, before
    /// any suspension. The job context is a live fact, read after the suspension in the
    /// same MainActor step as the power state (`currentBackfillPowerAndJobState`): the
    /// job's synthetic Fast Sync and its flag change together, so a job entering or
    /// ending around the read can never make the job's Fast Sync count as a user's.
    /// In the job the job's
    /// walk decision applies, with the job's own Wi-Fi measurement; otherwise the
    /// foreground walk's rule, where a network NetworkMonitor has not reported yet
    /// holds. ActiveBodyQueue is not gated.
    nonisolated static func backfillDownloadsAllowedNow() async -> Bool {
        await backfillDownloadDecisionNow().allowed
    }

    /// `backfillDownloadsAllowedNow` together with the power snapshot it decided
    /// from. The backfill worker's walk reads this too, so a worker that outlives
    /// the foreground into the background processing job decides its walk with the
    /// job's rule and the job's one network measurement, exactly as the bodies do;
    /// its scans still run every cycle (#1064). `power` is for the worker's log and
    /// pause length only.
    nonisolated static func backfillDownloadDecisionNow() async
        -> (allowed: Bool, power: (fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float))
    {
        let wifiOnly = backfillWifiOnlySetting()
        let (power, jobActive, jobOnWiFi) = await currentBackfillPowerAndJobState()
        #if DEBUG
        if let hook = backfillAdmissionDecisionHookForTesting.withLock({ $0 }) { await hook() }
        #endif
        return (backfillDownloadsAllowed(power: power, jobActive: jobActive, jobOnWiFi: jobOnWiFi, wifiOnly: wifiOnly), power)
    }

    /// The decision of `backfillDownloadDecisionNow` for one read.
    private nonisolated static func backfillDownloadsAllowed(
        power: (fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float),
        jobActive: Bool, jobOnWiFi: Bool?, wifiOnly: Bool
    ) -> Bool {
        if jobActive {
            // The job's walk decision with the job's walk input: its Wi-Fi state
            // measured once from job start (`measureJobOnWiFi`), never NetworkMonitor, which
            // a job that launched the app from terminated never starts (#1064).
            // Until the reading lands the bodies hold; the gate watcher's re-check
            // (`backfillBodyGateRecheckSeconds`) picks up the lift.
            guard let jobOnWiFi else { return false }
            return SyncScheduler.backgroundBackfillPlan(
                isLowPowerMode: power.lowPowerMode, wifiOnly: wifiOnly, onWiFi: jobOnWiFi)
        }
        return backfillDownloadsAllowed(power: power, wifiOnly: wifiOnly)
    }

    /// The foreground walk gate for a power snapshot and the Wi-Fi-only value the
    /// caller captured, with the network read now. Shared by the walk and
    /// BackfillBodyQueue. "On Wi-Fi" is `onUnmeteredNetwork` of NetworkMonitor's
    /// latest path (Mutex-backed), the same rule the job applies to its own
    /// measurement; an expensive or unsatisfied path (cellular, a Personal
    /// Hotspot) counts as metered. A network no path update has reported yet counts as metered, so
    /// Wi-Fi-only holds until the monitor knows (as the job's measurement holds on
    /// its timeout, #1064).
    nonisolated static func backfillDownloadsAllowed(
        power: (fastSync: Bool, lowPowerMode: Bool, onPower: Bool, batteryLevel: Float), wifiOnly: Bool
    ) -> Bool {
        let onWiFi = NetworkMonitor.checkPathFactsIfKnown().map(onUnmeteredNetwork) ?? false
        return backfillWalkAllowed(
            fastSync: power.fastSync, lowPowerMode: power.lowPowerMode, onPower: power.onPower,
            batteryLevel: power.batteryLevel, wifiOnly: wifiOnly, expensive: !onWiFi)
    }

    func register(accountId: String, provider: any EmailProvider, workQueue: ProviderWorkQueue) {
        providers[accountId] = provider
        workQueues[accountId] = workQueue
    }

    /// Cancel all FTS-related tasks across all accounts. Called before index rebuild
    /// to prevent stale tasks from blocking new bulk index via the per-account guard.
    func cancelAllFTSTasks() {
        for (_, task) in bulkIndexTasks { task.cancel() }
        bulkIndexTasks.removeAll()
        // Also cancel backfill workers since they write to FTS
        for (_, task) in headerBackfillTasks { task.cancel() }
        headerBackfillTasks.removeAll()
    }

    /// Reset backfill state for a single account (e.g., Settings reset).
    /// Cancels the worker and clears completion flag so backfill re-launches.
    func resetBackfill(accountId: String) {
        headerBackfillTasks[accountId]?.cancel()
        headerBackfillTasks.removeValue(forKey: accountId)
    }

    func remove(accountId: String) async {
        providers.removeValue(forKey: accountId)
        workQueues.removeValue(forKey: accountId)
        // No follow-up is owed to a removed account. With its work queue gone no
        // trigger can set the flag again (each returns before the turn).
        syncFollowUpWanted.remove(accountId)

        // Cancel and await background tasks to ensure no stale references remain active
        if let backfillTask = headerBackfillTasks.removeValue(forKey: accountId) {
            backfillTask.cancel()
            await backfillTask.value // wait for cancellation to propagate
        }
        if let indexTask = bulkIndexTasks.removeValue(forKey: accountId) {
            indexTask.cancel()
            await indexTask.value // wait for cancellation to propagate
        }
        accessCatchUpPending.removeValue(forKey: accountId)
        if let accessTask = accessCatchUpTasks.removeValue(forKey: accountId) {
            accessTask.cancel()
            await accessTask.value
        }
        if let otherFolderTask = otherFolderRunTasks.removeValue(forKey: accountId) {
            otherFolderTask.cancel()
            await otherFolderTask.value
        }
        otherFolderAttemptedAt.removeValue(forKey: accountId)
    }

    // MARK: - Background Maintenance

    var maintenanceTask: Task<Void, Never>?

    /// Run evict/purge/prune off the main thread. These use synchronous GRDB
    /// operations that would block the main actor if called inline.
    /// Captures all MainActor-isolated state before detaching.
    /// Foreground maintenance pass — runs BOTH the WAL housekeeping (storage prune,
    /// body-TTL evict, AI-cache purge, chat-session evict) and the NON-WAL
    /// BodyAssetStore housekeeping (attachment evict + orphan sweep). Triggered once
    /// per foreground poll. Off the main thread (these are synchronous GRDB calls).
    ///
    /// The two halves have OPPOSITE background safety, so they are split and gated
    /// differently (see `runWALMaintenance` / `runBodyAssetMaintenance`):
    /// - WAL steps abort benignly under suspension → may run anywhere; the `.full`
    ///   BGProcessing drain calls `runWALMaintenance` directly.
    /// - BodyAssetStore steps read a NON-WAL App-Group `DatabaseQueue` whose read lock
    ///   cannot be aborted at process suspension (`0xdead10cc`) → foreground-only.
    /// See ADR-IOS-046.
    func scheduleMaintenanceInBackground(prune: StorageEstimator.PruneGate?) {
        maintenanceTask?.cancel()
        let pool = AppDatabase.backgroundPool
        let pruneOrder = pruneOrderByAccount()
        maintenanceTask = Task.detached(priority: .utility) {
            // Capture undo-protected IDs via MainActor hop (UndoService is @MainActor)
            let undoProtectedBodyIds = await MainActor.run {
                Set(UndoService.shared.undoStack.flatMap { $0.messages.map(\.id) })
            }
            await SyncEngine.runWALMaintenance(
                dbPool: pool, prune: prune,
                undoProtectedBodyIds: undoProtectedBodyIds, pruneOrder: pruneOrder
            )
            await SyncEngine.checkpointWALThrottled(truncate: prune != nil)
            await SyncEngine.runBodyAssetMaintenance()
        }
    }

    /// Cancel any in-flight foreground maintenance task. Called on background entry
    /// (`SyncScheduler.stopPolling`) so a foreground-started `.utility` task can't be
    /// resumed by the cooperative pool inside a later BGTask window and run its
    /// NON-WAL BodyAssetStore read while the process is being suspended (the exact
    /// `0xdead10cc` this prevents). The per-step `isAppActive` gate in
    /// `runBodyAssetMaintenance` is the hard guarantee; this is the matching lifecycle
    /// cleanup. See ADR-IOS-046. A raised storage limit calls it too (`changeStorageLimit`).
    func cancelMaintenance() {
        maintenanceTask?.cancel()
        maintenanceTask = nil
    }

    /// WAL-only maintenance (AppDatabase + SearchIndex). A WAL access at the suspension
    /// instant throws a benign `SQLITE_ABORT`, never `0xdead10cc`, so this runs from
    /// BOTH the foreground poll and the `.full` BGProcessing drain — foreground is
    /// reliable, BGProcessing is opportunistic (iOS does not guarantee it runs), and we
    /// want maintenance to happen whenever EITHER fires. Abandons on suspend at each
    /// step (ADR-IOS-046).
    ///
    /// `async` because its last step is: the deferred index build and the deferred
    /// `ANALYZE`, one write since 2026-11-24, have to reach the priority write queue,
    /// and a non-async caller binds `PriorityGate`'s pass-through synchronous `write`
    /// overload instead — which has no tier at all and holds SQLite's single writer
    /// ahead of every queued `.priority` write. (This sentence read *"ONLY because
    /// its last step is"* while `ANALYZE` was the only deferred step; the index build
    /// joined it as a separate step on 2026-08-06, and moved into the `ANALYZE`'s
    /// write on 2026-11-24.) The AI cache
    /// expiry is async as well, only so it can await a WAL checkpoint between its
    /// batches; its reads and writes stay synchronous. The stale-body evict awaits
    /// the throttled WAL checkpoint between its pages (#1354); its page writes stay
    /// the pass-through write. The storage prune awaits its in-use measure and each
    /// header batch's release (#1437); its reads and writes stay the pass-through
    /// ones. Every other step here is unchanged and still synchronous. Both callers
    /// already run inside detached tasks, so this adds no new concurrency.
    ///
    /// `prune` is which storage prune runs first, if any: `.foreground` from the
    /// foreground poll, `.overnight` from the background processing job
    /// (`StorageEstimator.PruneGate`, #1437).
    nonisolated static func runWALMaintenance(
        dbPool: PrioritizedDatabase,
        prune: StorageEstimator.PruneGate?,
        undoProtectedBodyIds: Set<String>,
        pruneOrder: [String: StaleWindowMode]
    ) async {
        func shouldRun() -> Bool { !Task.isCancelled && !DatabaseSuspension.isSuspended }
        let t0 = CFAbsoluteTimeGetCurrent()
        if let prune, shouldRun() {
            await runPruneIfOverBudget(dbPool: dbPool, pruneOrder: pruneOrder, gate: prune)
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            await runEvictStaleBodiesIfIndexed(dbPool: dbPool, undoProtectedBodyIds: undoProtectedBodyIds)
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            await runPurgeOrphanedAICache(dbPool: dbPool)
            runPurgeOrphanedChatFieldWords(dbPool: dbPool)
        }
        let t3 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            runEvictChatSessions(dbPool: dbPool)
        }
        // R18-D3 — its OWN marker. `t4` used to be taken after the calendar reclaim
        // below, so `chatEvict=` reported chat eviction PLUS the reclaim as one
        // number, while the range's two other new steps (`indexBuild=`, `analyze=`)
        // each got their own bucket. A timing line that silently aggregates two
        // steps under one step's name is worse than no timing line: it attributes
        // the cost to the wrong function, which is exactly the reading a reader
        // uses to decide where to look. Numbered `t3b` rather than renumbering
        // `t4`–`t6`, so the diff touches only what it measures.
        let t3b = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            // R17-3 — reclaim terminally-retired calendar ops. Same reclaim class
            // as the three steps above: bounded, chunked, dropping only rows the
            // drain can never claim (an old one's inbox banner goes with it). It rides here rather than in a
            // migration because the table it bounds is what `drainCalendarQueue`
            // full-scans, and the owner's directive keeps non-blocking work off
            // the launch chain. See `runReclaimRetiredCalendarOps`.
            runReclaimRetiredCalendarOps(dbPool: dbPool)
        }
        let t4 = CFAbsoluteTimeGetCurrent()
        // LAST on purpose. It is the only step here that can cost seconds unconditionally,
        // it runs at most once per schema change, and nothing above depends on it — so
        // putting it last means a suspension mid-`ANALYZE` costs the cheap reclaim steps
        // nothing. It is on THIS side of the maintenance split because `ANALYZE` is a
        // main-DB WAL write (see `runRefreshPlannerStatisticsIfStale`, and ADR-IOS-046
        // for why the `runBodyAssetMaintenance` side would be a `0xdead10cc` bug).
        // It also builds every missing deferred index, in the same write and before the
        // `ANALYZE`, so an index and its statistics commit together and one pass
        // converges (the two used to be separate steps; see "Building a deferred index"
        // in SyncEngineMaintenance.swift).
        if shouldRun() {
            await runRefreshPlannerStatisticsIfStale(dbPool: dbPool)
        }
        let t5 = CFAbsoluteTimeGetCurrent()
        if prune != nil {
            BackgroundSyncLogger.logDebug("[Sync] WAL maintenance: prune=\(Int((t1-t0)*1000))ms evict=\(Int((t2-t1)*1000))ms purge=\(Int((t3-t2)*1000))ms chatEvict=\(Int((t3b-t3)*1000))ms calReclaim=\(Int((t4-t3b)*1000))ms indexBuildAndAnalyze=\(Int((t5-t4)*1000))ms")
        } else {
            BackgroundSyncLogger.logDebug("[Sync] WAL maintenance: evict=\(Int((t2-t1)*1000))ms purge=\(Int((t3-t2)*1000))ms chatEvict=\(Int((t3b-t3)*1000))ms calReclaim=\(Int((t4-t3b)*1000))ms indexBuildAndAnalyze=\(Int((t5-t4)*1000))ms")
        }
    }

    private static let walCheckpointState = Mutex<Double>(0)

    /// Throttled PASSIVE (or TRUNCATE) WAL checkpoint. Safe to call from ANY `.normal` /
    /// `.background` job — full/delta sync, header/body/embedding backfill, maintenance —
    /// which is where every caller is. Self-throttles to at most once per
    /// `SyncConfig.walCheckpointMinIntervalSeconds`, so a high-frequency caller (the
    /// embedding queue drains every ~260ms) can't over-checkpoint. SQLite autocheckpoint is
    /// OFF (`AppDatabase.makePool`), so THIS is what bounds the WAL — and it always runs on
    /// `.background` (via `backgroundPool`), NEVER on a foreground/`.priority` write, so the
    /// merge / a user action can't inherit a checkpoint stall (the ~1-2s "tic"). Hanging it
    /// off the constantly-running backfill — not just the sparse per-poll maintenance, which
    /// ran 0x in a 44-min capture — is what bounds the WAL reliably.
    ///
    /// `pool` is `backgroundPool` for every caller in the app. The deferred index step
    /// passes the pool it wrote to (`runRefreshPlannerStatisticsIfStale`), so a pass run
    /// on another database (a test, the size proof) checkpoints that database.
    nonisolated static func checkpointWALThrottled(
        truncate: Bool = false, pool: PrioritizedDatabase = AppDatabase.backgroundPool
    ) async {
        let now = CFAbsoluteTimeGetCurrent()
        let go = walCheckpointState.withLock { last -> Bool in
            guard now - last >= SyncConfig.walCheckpointMinIntervalSeconds else { return false }
            last = now
            return true
        }
        guard go, !DatabaseSuspension.isSuspended else { return }
        let sql = truncate ? "PRAGMA wal_checkpoint(TRUNCATE)" : "PRAGMA wal_checkpoint(PASSIVE)"
        let t0 = CFAbsoluteTimeGetCurrent()
        let frames = try? await pool.writeWithoutTransaction { db -> (log: Int, ckpt: Int) in
            guard let row = try Row.fetchOne(db, sql: sql) else { return (-1, -1) }
            let log: Int = row[1] ?? -1
            let ckpt: Int = row[2] ?? -1
            return (log, ckpt)
        }
        // DIAGNOSTIC (debug-gated, task a): WAL frame count + checkpoint cost, so a merge
        // "tic" that ever lines up with a big background checkpoint stays visible.
        if let f = frames, f.log > 0 {
            BootProfiler.mark("WAL checkpoint(\(truncate ? "TRUNCATE" : "PASSIVE")): \(f.ckpt)/\(f.log) frames in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))ms")
        }
    }

    /// NON-WAL BodyAssetStore maintenance: evict attachments over the user's cap,
    /// recover abandoned writes (their leases and staging files), run the one-time
    /// orphan sweep if it has not completed, then delete the assets of the keys
    /// queued on `bodyAssetPendingDelete` (#1376; nothing walks the whole store any
    /// more). All are no-ops on cold/empty state and idempotent; the sweep runs
    /// before the worker so the keys it queues are handled in the same pass.
    ///
    /// FOREGROUND-ONLY. The manifest is a non-WAL `DatabaseQueue` in the App-Group
    /// container (shared with the NSE); its read holds a SQLite lock that RunningBoard
    /// kills as `0xdead10cc` if the process suspends mid-read, and GRDB's
    /// `Database.suspendNotification` cannot abort it (it's blocked in `pread`). WAL is
    /// the only suspension-exempt access and we keep this DB non-WAL for App-Group
    /// sharing safety, so these reads must only START while `isAppActive` (iOS never
    /// freezes a foreground process). The foreground poll fires every interval the app
    /// is open, so eviction is NOT starved by the unguaranteed BGProcessing task.
    /// See ADR-IOS-046.
    nonisolated static func runBodyAssetMaintenance() async {
        func shouldRun() -> Bool {
            !Task.isCancelled
                && !DatabaseSuspension.isSuspended
                && DatabaseSuspension.isAppActive
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            await BodyAssetMaintenance.evictIfOverCap()
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            BodyAssetStore.recoverAbandonedPreparations()
        }
        if shouldRun() {
            await BodyAssetMaintenance.runOrphanSweepOnce()
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        if shouldRun() {
            await BodyAssetMaintenance.processPendingDeletes()
        }
        let t3 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logDebug("[Sync] BodyAsset maintenance: assetEvict=\(Int((t1-t0)*1000))ms recoverAndSweepOnce=\(Int((t2-t1)*1000))ms pendingDeletes=\(Int((t3-t2)*1000))ms")
    }

    /// Two-tier sync: tries delta sync first (fast), falls back to full sync (robust).
    /// Delta sync runs on frequent polls (every 60s) — checks only what changed.
    // MARK: - Background-Safe Delta Sync

    /// Lightweight delta-only sync for background execution (BGAppRefreshTask, silent push).
    /// Also the change read of pull-to-refresh (`AccountManager.syncFolders`, #902).
    /// Only fetches new headers and enqueues to body/AI/embedding queues.
    /// Does NOT start backfill, bulk index, embedding rebuild, or full sync fallback.
    /// Designed to complete well within iOS's ~30s background budget.
    /// Returns (changed, reason, failure, readMail) where reason describes what happened for
    /// diagnostics, or nil when another pass of the account was running: the
    /// account's follow-up flag is set and nothing was read (`oneSyncAtATimeOrFollowUp`).
    /// `readMail`: its change read succeeded. False when no time was left, or there was no
    /// bookmark, provider or account to read with (#675).
    /// `failure` is the error a failed read ended with: the pass catches it and
    /// returns, so its callers report the account as failed instead of treating
    /// the call's return as a read (#918).
    /// - Parameter deadline: the caller's own deadline for this call (its timeout),
    ///   or nil when it sets none. The pass reads only what it can apply before it
    ///   (ADR-IOS-104 decision 2, amended). It never waits for its turn, so the
    ///   caller's time limit counts from when the pass takes the turn.
    @discardableResult
    func backgroundDeltaSync(account: Account, inboxOnly: Bool = false, deadline: Date? = nil) async throws -> (changed: Bool, reason: String, failure: (any Error)?, readMail: Bool)? {
        guard let queue = workQueues[account.id] else {
            BackgroundSyncLogger.logDebug("[Sync:bg] No provider for \(account.emailAddress) — skipping")
            BackgroundSyncLogger.log("bgDelta: \(account.emailAddress) noProvider")
            return (false, "noProvider", nil, false)
        }
        let provider = queue.provider

        // Stage 1 is a sync trigger: when another pass of the account runs, it
        // sets the account's follow-up flag and returns nil instead of waiting
        // (the sync design block in SyncEngineOneSyncAtATime.swift; #1289).
        // Otherwise it runs on the account's row as it is when its turn starts.
        return try await oneSyncAtATimeOrFollowUp(accountId: account.id) {
            try await self.backgroundDeltaPass(
                accountId: account.id, queue: queue, provider: provider, inboxOnly: inboxOnly, deadline: deadline)
        }
    }

    private func backgroundDeltaPass(
        accountId: String, queue: ProviderWorkQueue, provider: any EmailProvider, inboxOnly: Bool, deadline: Date?
    ) async throws -> (changed: Bool, reason: String, failure: (any Error)?, readMail: Bool) {
        guard let account = try await accountAtTurnStart(accountId) else {
            BackgroundSyncLogger.logDebug("[Sync:bg] Account \(accountId.prefix(8)) was removed before its turn — skipping")
            return (false, "noAccount", nil, false)
        }

        // Pool creates connections on demand via checkout — no explicit connect needed.
        // Callers (AccountManager.backgroundSyncOne) already call ensureConnected() upstream.

        // Only attempt delta — never fall through to full sync in background.
        // Full sync is too heavy for the 30s budget and will run on next foreground poll.
        // Each provider's change read already checks its own bookmarks:
        // - Gmail: no account bookmark reads a candidate only, which is stored
        //   after a foreground pass's listings, so the pass reports no cursor
        // - Outlook: the inbox's own bookmark; with none, its baseline starts
        // - IMAP/iCloud: stateless STATUS commands, always works
        // The read budget ends early enough for the apply to land before
        // `deadline` (`changeReadEnd`); a turn that starts too late reads nothing.

        // Publish sync phase so push-triggered/background syncs show "Checking..."
        // in the subtitle, not just the foreground path. Defer clears on return.
        defer {
            Task { @MainActor in AccountManagerState.shared.setSyncPhase(nil, forAccount: accountId) }
        }
        Task { @MainActor in AccountManagerState.shared.setSyncPhase(.checking, forAccount: accountId) }

        do {
            let result = try await queue.execute(priority: .headerFetch) {
                try await self.performChangePass(account: account, provider: provider, inboxOnly: inboxOnly, deadline: deadline)
            }
            if result.outOfTime || result.readNoFolder {
                BackgroundSyncLogger.log("bgDelta: \(account.emailAddress) noTime")
                return (false, "noTime", nil, false)
            }
            if result.succeeded {
                try await dbPool.write { db in
                    _ = try Account.filter(Column("id") == account.id)
                        .updateAll(db, Column("lastSyncedAt").set(to: Date()))
                }
                BackgroundSyncLogger.logDebug("[Sync:bg] Delta sync completed for \(account.emailAddress) (changes: \(result.hadChanges))")
                await Self.checkpointWALThrottled()
                return (result.hadChanges, result.hadChanges ? "deltaChanges" : "deltaNoChanges", nil, true)
            } else {
                BackgroundSyncLogger.logDebug("[Sync:bg] Delta not ready for \(account.emailAddress) (no cursor or expired) — will full-sync on foreground")
                BackgroundSyncLogger.log("bgDelta: \(account.emailAddress) noCursor")
                return (false, "noCursor", nil, false)
            }
        } catch {
            // The failed attempt may have written the bookmark already (a refusal
            // clears it before the same pass reads again), so the retry reads
            // from the account row as it is now.
            if Self.isConnectionError(error), let current = try await accountAtTurnStart(account.id) {
                // Pool self-heals: dead connections discarded on checkin(healthy: false),
                // next checkout creates a fresh one. Retry without disconnect/reconnect.
                BackgroundSyncLogger.logDebug("[Sync:bg] Connection error for \(account.emailAddress): \(error) — retrying")
                let retry = try await queue.execute(priority: .headerFetch) {
                    try await self.performDeltaSync(account: current, provider: provider, inboxOnly: inboxOnly, deadline: deadline)
                }
                if retry.succeeded {
                    try await dbPool.write { db in
                        _ = try Account.filter(Column("id") == account.id)
                            .updateAll(db, Column("lastSyncedAt").set(to: Date()))
                    }
                    BackgroundSyncLogger.logDebug("[Sync:bg] Delta sync completed for \(account.emailAddress) after retry (changes: \(retry.hadChanges))")
                    return (retry.hadChanges, retry.hadChanges ? "deltaChanges(retry)" : "deltaNoChanges(retry)", nil, true)
                }
            }
            BackgroundSyncLogger.logDebug("[Sync:bg] Delta sync failed for \(account.emailAddress): \(error) — will full-sync on foreground")
            BackgroundSyncLogger.log("bgDelta: \(account.emailAddress) ERROR: \(error)")
            if !(error is CancellationError) && !Self.isConnectionError(error) {
                BackgroundSyncLogger.logError("\(error)", source: "deltaSync:\(account.emailAddress)")
            }
            let errorDesc = String(describing: error).prefix(100)
            return (false, "error(\(errorDesc))", error, false)
        }
    }

    // MARK: - Foreground Sync

    private let fullSyncInterval: TimeInterval = 900 // 15 minutes

    /// Foreground sync: always tries delta first, then runs full sync separately
    /// if it's been >15 min since the last one (self-healing safety net).
    /// Delta is always the fast path.
    /// - Parameter deadline: the caller's own deadline for this call (its timeout),
    ///   or nil when it sets none; the change read ends early enough for its apply
    ///   to land before it (ADR-IOS-104 decision 2, amended).
    @discardableResult
    func sync(account: Account, deadline: Date? = nil) async throws -> Bool {
        guard let queue = workQueues[account.id] else {
            BackgroundSyncLogger.logDebug("[Sync] No provider registered for \(account.emailAddress) — skipping")
            return false
        }
        let provider = queue.provider

        // The work queue has several slots and does not serialize passes: a pass
        // of the same account running now finishes first (`oneSyncAtATime`).
        // Settings, a new account and the epoch rebuild wait here; the poll uses
        // `syncOrFollowUp`, which never waits, and the follow-up `followUpPass`.
        let end = try await oneSyncAtATime(accountId: account.id) {
            try await self.foregroundPass(accountId: account.id, queue: queue, provider: provider, deadline: deadline)
        }
        if let failure = end.passingFailure { throw failure }
        return end.hadChanges
    }

    /// How a foreground pass ended.
    struct ForegroundPassEnd {
        let hadChanges: Bool
        /// Whether it read mail: its change read succeeded, or its full sync listed a folder.
        /// Those two also stamp `lastSyncedAt`.
        let readMail: Bool
        /// The passing failure (`isTransientError`, or a suspended database) that ended the pass
        /// after it had read mail. One that ended it before is thrown, like every other failure.
        var passingFailure: (any Error)?
    }

    /// Stage 2 as a sync trigger, for the poll: it runs
    /// only when the account's turn is free, and returns nil, with the account's
    /// follow-up flag set, when another pass holds it (`oneSyncAtATimeOrFollowUp`;
    /// the sync design block in SyncEngineOneSyncAtATime.swift). It never waits
    /// for its turn, so its caller's time limit counts from when it runs (#1289).
    func syncOrFollowUp(account: Account, deadline: Date?) async throws -> ForegroundPassEnd? {
        guard let queue = workQueues[account.id] else {
            BackgroundSyncLogger.logDebug("[Sync] No provider registered for \(account.emailAddress) — skipping")
            return ForegroundPassEnd(hadChanges: false, readMail: false)
        }
        let provider = queue.provider
        return try await oneSyncAtATimeOrFollowUp(accountId: account.id) {
            try await self.foregroundPass(accountId: account.id, queue: queue, provider: provider, deadline: deadline)
        }
    }

    /// The follow-up stage 2 a set flag asks for (`SyncScheduler.runSyncFollowUp`
    /// -> `AccountManager.followUpRun`; the sync design block in
    /// SyncEngineOneSyncAtATime.swift). Unlike a trigger it waits in line for the
    /// account's turn, so it starts as soon as the work holding the turn ends,
    /// even when that work takes the turn again at once (a catch-up's next
    /// slice). It joins the line ahead of every catch-up slice waiting
    /// (`SyncTurnPlace.aheadOfBackgroundChunks`, #1360), so other readers'
    /// slices queued before it never read first. It runs stage 2 only if the flag is still set when it gets the
    /// turn, and returns nil, doing nothing, when a stage 2 that ran in between
    /// served it: two asks for one flag run one stage 2. `mayStart` is the
    /// scheduler's follow-up gate (`SyncScheduler.followUpMayStart`: foreground
    /// only), checked again at the turn, before the flag is cleared: a
    /// follow-up admitted in the foreground can get the turn after the app has
    /// left. Not allowed then, it returns nil with the flag still set; the
    /// release asks again, and the scheduler starts nothing until a stage 2 may
    /// start (the next opening). Its deadline is taken at its turn, 60 s on
    /// (`SyncConfig.perAccountSyncTimeoutSeconds`), and bounds its change read
    /// and a due full sync's deadline-bounded steps, as for the poll's stage 2;
    /// what those could not finish is owed to the next listing. No outer
    /// timeout, as Settings' stage 2: a waiter it cancelled would still take the
    /// turn and clear the flag without reading.
    func followUpPass(
        accountId: String, mayStart: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> ForegroundPassEnd? {
        guard let queue = workQueues[accountId] else { return nil }
        let provider = queue.provider
        return try await oneSyncAtATime(accountId: accountId, place: .aheadOfBackgroundChunks) {
            guard self.syncFollowUpWanted.contains(accountId) else {
                BackgroundSyncLogger.logDebug("[SyncFollowUp] \(accountId.prefix(8)): served by an earlier stage 2")
                return nil
            }
            guard await mayStart() else {
                BackgroundSyncLogger.logDebug("[SyncFollowUp] \(accountId.prefix(8)): no stage 2 now, the flag waits")
                return nil
            }
            let deadline = self.changeReadClock().addingTimeInterval(SyncConfig.perAccountSyncTimeoutSeconds)
            return try await self.foregroundPass(accountId: accountId, queue: queue, provider: provider, deadline: deadline)
        }
    }

    private func foregroundPass(
        accountId: String, queue: ProviderWorkQueue, provider: any EmailProvider, deadline: Date?
    ) async throws -> ForegroundPassEnd {
        // However the pass ends, the open inbox reloads (#2401): one that fails or finds no
        // changes at its retry may have stored mail before. Not waited for, so the account's
        // turn is never held for the main thread.
        defer {
            Task { @MainActor in NotificationCenter.default.post(name: .inboxDataDidChange, object: nil) }
        }
        var readMail = false
        do {
            let hadChanges = try await readForeground(
                accountId: accountId, queue: queue, provider: provider, deadline: deadline, readMail: &readMail)
            return ForegroundPassEnd(hadChanges: hadChanges, readMail: readMail)
        } catch where readMail && (Self.isTransientError(error) || error.isDatabaseSuspensionAbort) {
            return ForegroundPassEnd(hadChanges: false, readMail: true, passingFailure: error)
        }
    }

    /// `foregroundPass`'s steps. `readMail` turns true as soon as mail was read, so it holds
    /// also when a later step throws.
    private func readForeground(
        accountId: String, queue: ProviderWorkQueue, provider: any EmailProvider, deadline: Date?,
        readMail: inout Bool
    ) async throws -> Bool {
        // Stage 2 has taken the turn: it is the one stage 2 a trigger that found
        // the account busy asked for (the follow-up flag in the sync design block).
        syncFollowUpWanted.remove(accountId)
        guard let account = try await accountAtTurnStart(accountId) else {
            BackgroundSyncLogger.logDebug("[Sync] Account \(accountId.prefix(8)) was removed before its turn — skipping")
            return false
        }

        // No recent-sync skip, of any length (design settled 2026-11-23, #1278): the
        // two persisted clocks gate the pass. It always reads changes, and runs
        // the full sync when `lastFullSyncAt` says it is due or the read needs a
        // listing (step 2). Passes of an account take turns (`oneSyncAtATime`),
        // so one that follows another only repeats a change read that finds
        // nothing, and never a full sync the other recorded. On a return to the
        // app this pass follows stage 1's quick sync of every folder: that second
        // read is an accepted cost of one cheap request per account. A skip on
        // `lastSyncedAt`, which every change read stamps, swallowed due full syncs
        // (#1275); a guard would risk that again to save almost nothing. Do not
        // add one. The whole design, and why: the sync design block at the top of
        // SyncEngineOneSyncAtATime.swift.

        defer {
            Task { @MainActor in AccountManagerState.shared.setSyncPhase(nil, forAccount: accountId) }
        }

        Task { @MainActor in AccountManagerState.shared.setSyncPhase(.checking, forAccount: accountId) }

        // Pool creates connections on demand via checkout — no explicit connect needed.

        // 1. Always try delta sync first — this is the fast path for every poll/pull-to-refresh.
        var hadChanges = false
        var deltaSyncSucceeded = false
        var deltaSyncError: (any Error)?
        // What the change read did (ADR-IOS-111): a refused or a new bookmark
        // makes the full sync due in this pass, and its listings decide which
        // folders become tracked and whether a candidate bookmark is stored.
        var changePass: ChangePassOutcome?
        // This pass's own unproven listings (#755): its change pass's
        // untracked refreshes record here; an on-demand listing running at the
        // same time belongs to no pass and never does.
        let pass = UUID()
        defer { unprovenListingPasses.remove(pass) }
        do {
            let deltaResult = try await queue.execute(priority: .headerFetch) {
                try await self.performChangePass(account: account, provider: provider, deadline: deadline, pass: pass, listsNext: true)
            }
            changePass = deltaResult
            if deltaResult.succeeded {
                deltaSyncSucceeded = true
                readMail = true
                try await dbPool.write { db in
                    _ = try Account.filter(Column("id") == account.id)
                        .updateAll(db, Column("lastSyncedAt").set(to: Date()))
                }
                hadChanges = deltaResult.hadChanges
                BackgroundSyncLogger.logDebug("[Sync] Delta sync completed for \(account.emailAddress) (changes: \(hadChanges))")
            }
        } catch {
            deltaSyncError = error
            if Self.isConnectionError(error) {
                // Pool self-heals: dead connections discarded on checkin(healthy: false),
                // next checkout creates a fresh one. Retry without disconnect/reconnect.
                BackgroundSyncLogger.logDebug("[Sync] Delta sync connection error for \(account.emailAddress): \(error) — retrying")
                do {
                    // The failed attempt may have written the bookmark already (a
                    // refusal clears it before the same pass reads again), so the
                    // retry reads from the account row as it is now.
                    guard let current = try await accountAtTurnStart(account.id) else { throw error }
                    let retryResult = try await queue.execute(priority: .headerFetch) {
                        try await self.performChangePass(account: current, provider: provider, deadline: deadline, pass: pass, listsNext: true)
                    }
                    changePass = retryResult
                    if retryResult.succeeded {
                        deltaSyncSucceeded = true
                        readMail = true
                        deltaSyncError = nil
                        try await dbPool.write { db in
                            _ = try Account.filter(Column("id") == account.id)
                                .updateAll(db, Column("lastSyncedAt").set(to: Date()))
                        }
                        hadChanges = retryResult.hadChanges
                        BackgroundSyncLogger.logDebug("[Sync] Delta sync completed for \(account.emailAddress) (after retry, changes: \(hadChanges))")
                    }
                } catch {
                    deltaSyncError = error
                    BackgroundSyncLogger.logDebug("[Sync] Delta sync retry also failed for \(account.emailAddress): \(error)")
                    if !(error is CancellationError) && !Self.isConnectionError(error) {
                        BackgroundSyncLogger.logError("\(error)", source: "deltaSync:\(account.emailAddress)")
                    }
                }
            } else {
                BackgroundSyncLogger.logDebug("[Sync] Delta sync failed for \(account.emailAddress): \(error)")
                if !(error is CancellationError) {
                    BackgroundSyncLogger.logError("\(error)", source: "deltaSync:\(account.emailAddress)")
                }
            }
        }

        // 2. Full sync runs on its own schedule (~15 min), regardless of the delta's
        //    success or failure, and in this pass when the change read needs a listing
        //    (a new or refused bookmark), which `listingNeeded` carries.
        //    A folder a reader tracks gets no window listing in it (ADR-IOS-111); one
        //    message the reader cannot read is re-read on later passes and never fails
        //    the read, so it does not hold back the rest of the account.
        //    `account` was read at the turn start, before the change read. The read
        //    can make the full sync due too: its re-drive of an armed turnover drops
        //    a tracked folder's bookmark, which clears `lastFullSyncAt`
        //    (`dropChangeBookmark`). So the clock is read again from the account row
        //    as it is after the read, and such a full sync runs in this pass, not the
        //    next one (#1305).
        guard let afterRead = try await accountAtTurnStart(accountId) else {
            BackgroundSyncLogger.logDebug("[Sync] Account \(accountId.prefix(8)) was removed during its change read — skipping the full sync")
            return hadChanges
        }
        let timeSinceFullSync = account.lastFullSyncAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let listingNeeded = changePass?.needsListing ?? false
        // Due by the full-sync time read at the turn start, not only by a listing the
        // read needs: such a pass also starts the other-folder run when it ends
        // (#1110). A full sync the read itself made due (a cleared clock after the
        // read) runs, but like a listing-only one starts no other-folder run.
        let clockDue = timeSinceFullSync >= fullSyncInterval
        let dueAfterRead = (afterRead.lastFullSyncAt.map { Date().timeIntervalSince($0) } ?? .infinity) >= fullSyncInterval
        let fullSyncDue = clockDue || listingNeeded || dueAfterRead
        // Whether this pass's full sync proved at least one folder's listing. One
        // that listed nothing (offline: every listing lost its connection, or every
        // folder tracked) read no mail, so it stamps no `lastSyncedAt` and does not
        // turn a failed change read into a success below (#1897).
        var fullSyncListedAFolder = false
        if fullSyncDue {
            BackgroundSyncLogger.logDebug("[Sync] Full sync due for \(account.emailAddress) (last: \(timeSinceFullSync.isFinite ? "\(Int(timeSinceFullSync))s" : "never"), new bookmark: \(listingNeeded))...")
            let plan = FullSyncPlan(deadline: deadline)
            let listing: FullSyncListing
            do {
                listing = try await queue.execute(priority: .headerFetch) {
                    try await self.fullSync(account: account, provider: provider, plan: plan)
                }
            } catch {
                if Self.isConnectionError(error) {
                    // Pool self-heals: dead connections discarded on checkin(healthy: false),
                    // next checkout creates a fresh one. Retry without disconnect/reconnect.
                    BackgroundSyncLogger.logDebug("[Sync] Connection lost during full sync, retrying...")
                    listing = try await queue.execute(priority: .headerFetch) {
                        try await self.fullSync(account: account, provider: provider, plan: plan)
                    }
                } else {
                    if !(error is CancellationError) {
                        BackgroundSyncLogger.logError("\(error)", source: "fullSync:\(account.emailAddress)")
                    }
                    throw error
                }
            }

            // A reader pass whose listing dropped a folder keeps the full sync
            // due: the next foreground pass lists the folders still untracked
            // (tracked ones get no window listing) instead of waiting for the
            // next scheduled full sync.
            // A folder an unproven move dropped the bookmark of stays untracked
            // (`commitChangeBaseline`) until the catch-up's clean listing clears
            // what it is owed (#1062).
            // *Superseded (#1062):* its one self-heal pass ran here.

            if let changePass, changePass.fromReader {
                // The reader's bookmark was read BEFORE these listings; store a
                // candidate and turn tracking on only now that they are done.
                try await commitChangeBaseline(
                    account: account, outcome: changePass, listedFolderIds: listing.listedFolderIds)
            }

            // Never stamped after a pass in which a started listing failed to
            // prove its window (#755). A folder the server made not listable
            // (SELECT refused, no usable EXISTS) does not withhold it.
            let now = Date()
            let fullSyncDone = !listing.droppedFolder && !unprovenListingPasses.contains(pass)
            let listedAFolder = !listing.listedFolderIds.isEmpty
            fullSyncListedAFolder = listedAFolder
            if listedAFolder { readMail = true }
            try await dbPool.write { db in
                if listedAFolder {
                    _ = try Account.filter(Column("id") == account.id)
                        .updateAll(db, Column("lastSyncedAt").set(to: now))
                }
                if fullSyncDone {
                    _ = try Account.filter(Column("id") == account.id)
                        .updateAll(db, Column("lastFullSyncAt").set(to: now))
                }
            }
            BackgroundSyncLogger.logDebug("[Sync] Full sync completed for \(account.emailAddress)")
            hadChanges = true

            // Post-full-sync maintenance
            await queue.execute(priority: .bodyFetch) {
                await self.sweepStaleActionTags(account: account, provider: provider)
            }
        }

        // The noted messages of a pass whose listings came first (#917), within the
        // read budget it started with.
        if var listed = changePass, let request = listed.rereadsLeft {
            listed.hadChanges = hadChanges
            let read = listed
            let wroteRows = try await queue.execute(priority: .headerFetch) {
                try await self.rereadNotedMessages(account: account, provider: provider, request: request, after: read)
            }
            hadChanges = hadChanges || wroteRows
        }

        // If delta sync failed and no full sync listed a folder (none was due, or the one
        // that ran listed nothing), no mail was read — propagate the error so the caller
        // knows sync failed. Without this, the caller reports success and updates
        // lastSyncCompletedAt, showing "Updated less than a minute ago" even when offline
        // (#1897: a refusal makes the full sync due in the same pass, #1305, and offline
        // that full sync lists nothing). A full sync that listed a folder did read mail.
        if !deltaSyncSucceeded, !fullSyncListedAFolder, let error = deltaSyncError {
            throw error
        }

        // 3. Background work — runs after every sync (delta or full). A pass whose
        //    full sync was due by the clock also starts the change reads of the
        //    folders outside the syncable set (#1110), in the catch-up's slices.
        if clockDue { startOtherFolderRun(account: account) }
        BackgroundSyncLogger.logDebug("[Sync] \(account.emailAddress) calling startBackfill")
        startBackfill(account: account)
        bulkIndexIfNeeded(account: account)
        backfillFolderIdsIfNeeded()

        return hadChanges
    }

    // MARK: - Infinite Scroll (Fetch Older Messages)

    /// Fetch older messages for the given folders (infinite scroll).
    ///
    /// - Returns: `inserted` — new rows materialised across all folders — and
    ///   `mayHaveMore`, the scroller's continuation signal.
    ///
    /// 🚨 **`mayHaveMore` IS A STATEMENT ABOUT SERVER COVERAGE, NEVER ABOUT HOW
    /// MANY ROWS WE CHOSE TO MATERIALISE.** A record the server reports `\Deleted`
    /// consumes a slot in the page (`IMAPProvider.fetchOlderMessagesWithObservedEpoch`
    /// takes its `prefix(limit)` before any flag is known) and is then deliberately
    /// NOT inserted below (IOS-IMAP-001 / D3), so `inserted < found` is routine and
    /// says nothing about whether the folder is exhausted. Deriving exhaustion from
    /// `inserted` strands every message older than the first soft-deleted one.
    /// The backfill crawl makes the same distinction — `UIDWalkCursor`'s
    /// `confirmedCursor` advances through `confirmRange`, which fires once a UID
    /// range is ACCOUNTED FOR (SEARCH reported it empty, or its FETCH+insert leg
    /// completed), so a range that inserts zero rows still advances it — and this
    /// is the same rule for the paging pull.
    ///
    /// ⚠️ An earlier revision of this comment cited `deepBackfillFolder`'s
    /// `found == 0` termination here instead. That function had ZERO callers,
    /// as did its callee `backfillWindow` outside it, so it proved nothing about
    /// the shipping crawl; both are now deleted. Do not restore that citation.
    ///
    /// **AND `found` IS THE PROVIDER'S OWN COVERAGE REPORT, NOT THE ARRAY'S COUNT.**
    /// Every `fetchOlderMessages` implementation ends in a `compactMap` that drops
    /// records it cannot parse, so the returned array's count is a SURVIVOR count.
    /// `FetchCoverage.serverRecordCount` is computed at the fetch site from what the
    /// server named (for IMAP, the UID batch `searchDateRange` returned) — see
    /// `FetchCoverage`.
    ///
    /// **TERMINATION.** Continuing requires BOTH halves, per folder:
    /// 1. *coverage* — the server named a page as large as the one we asked for
    ///    (`found >= SyncConfig.infiniteScrollFetchLimit`), so older mail may exist
    ///    beyond it; a short page means the server showed us everything it had; and
    /// 2. *progress* — that folder materialised at least one new row. This pull's
    ///    cursor IS the folder's oldest local row (`oldestDate` below), so a round
    ///    that inserts nothing would re-ask the identical window forever. Requiring
    ///    an insert makes every continuing round strictly grow the local folder,
    ///    which is bounded by the server's finite message count.
    ///
    /// A full page in which nothing could be materialised therefore stops paging
    /// (fail closed). **Registered as `IOS-SCROLL-001`** — the reachable instance is
    /// a page whose every record the server reports `\Deleted`, which happens on a
    /// server without UIDPLUS where each completed move leaves a soft-deleted source
    /// copy behind. It is an ACCEPTED limitation, not an oversight: the progress
    /// half is a termination guard, not a coverage claim, and removing it would make
    /// the scroller re-ask the identical window forever. That is recoverable without
    /// any user gesture, by
    /// `SyncEngine.runBackfill`'s UID-range walk — whose cursor advances on
    /// COVERAGE (a confirmed range) and never on inserts — so the mail beyond it
    /// still arrives locally and the next reset re-arms the scroller. What
    /// INVOKES that walk, because "covered by X" is a claim about the path that
    /// reaches X: `SyncEngine.startBackfill`'s per-account crawl loop (started
    /// from `sync` after every sync) and `SyncScheduler`'s BGProcessing pass via
    /// `AccountManager.runBackfill` → `SyncEngine.performBackfill`.
    ///
    /// Negative case: `runBackfill` only walks folders with
    /// `backfillComplete == false`. A completed folder is never re-walked — but
    /// its UID space was already covered down to UID 1, so no older mail is left
    /// unreached. The exception is a folder wrongly marked complete by the
    /// `.fresh` branch when the server reports no UIDNEXT; that is registered and
    /// is not recoverable by ordinary sync.
    func fetchOlderMessages(folders: [Folder]) async throws -> (inserted: Int, mayHaveMore: Bool) {
        var totalNew = 0
        var mayHaveMore = false
        for folder in folders {
            guard let queue = workQueues[folder.accountId] else { continue }
            let provider = queue.provider

            // Find the oldest PROVIDER-ORDER date: this becomes a Gmail
            // `before:` / Graph `receivedDateTime lt` cutoff, both of which the
            // provider evaluates in its own key, not our arrival `date`.
            let oldestDate: Date = try await dbPool.read { db in
                try MessageHeader
                    .filter(Column("folderId") == folder.id)
                    .order(Column("providerDate").asc)
                    .limit(1)
                    .fetchOne(db)?.providerDate ?? Date()
            }

            // The change premise, before the page read (#755).
            let changePremise = try await dbPool.read { db in try Self.changeInsertPremise(db, folderId: folder.id) }
            let readStartedAt = CatchUpWallClock.now()
            let page = OpenOlderMailPage.begin(folderId: folder.id)
            defer { page.close() }
            let pageLimit = SyncConfig.infiniteScrollFetchLimit
            let fetched: (headers: [MessageHeaderInfo], observedEpoch: UInt32?, coverage: FetchCoverage)
            do {
                fetched = try await queue.execute(priority: .userAction) {
                    if let imapProvider = provider as? IMAPProvider {
                        let result = try await imapProvider.fetchOlderMessagesWithObservedEpoch(
                            folder: folder.path, before: oldestDate, limit: pageLimit)
                        return (result.messages, result.observedEpoch, result.coverage)
                    } else if let gmailProvider = provider as? GmailProvider {
                        let result = try await gmailProvider.fetchOlderMessagesWithCoverage(
                            folder: folder.path, before: oldestDate, limit: pageLimit)
                        return (result.messages, nil, result.coverage)
                    } else if let exchangeProvider = provider as? ExchangeProvider {
                        let result = try await exchangeProvider.fetchOlderMessagesWithCoverage(
                            folder: folder.path, before: oldestDate, limit: pageLimit)
                        return (result.messages, nil, result.coverage)
                    }
                    // No known provider: we asked nothing, so we proved nothing.
                    return ([], nil, .unproven)
                }
            } catch {
                if SyncEngine.isSelectFailedError(error) {
                    // Gated: on a device `stdout` is discarded, so this print is not
                    // the production-observability channel — the `logError` below is
                    // (file-backed, exported by `DebugLogView`), and it is unchanged.
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[InfiniteScroll] SELECT failed for \(folder.name) — skipping")
                    }
                    BackgroundSyncLogger.logError("SELECT failed for \(folder.name): \(error)", source: "infiniteScroll")
                    continue
                }
                throw error
            }
            let headers = fetched.headers
            // COVERAGE — what the SERVER named for the window we asked about,
            // counted at the fetch site BEFORE any client-side narrowing
            // (`FetchCoverage.serverRecordCount`; for IMAP it is the size of the
            // UID batch `searchDateRange` returned, taken before the FETCH).
            //
            // 🚨 This used to read `headers.count` under this same "what the SERVER
            // returned" comment, and that was FALSE: `headers` is the provider's
            // post-`compactMap` survivor array, so a record whose date failed to
            // parse shrank the number the continuation decision is made from. The
            // `\Deleted` records the insert loop below deliberately skips ARE
            // counted here — exactly as the backfill walk confirms a UID range
            // whose inserts were all skipped. Never narrow this to the insert
            // count, and never back to the materialised count. (An earlier
            // revision cited `backfillWindow`'s `found` here; that function was
            // unreachable in production and is deleted — see the note on
            // `fetchOlderMessages` above.)
            let found = fetched.coverage.serverRecordCount
            let sourceBoundEpoch = fetched.observedEpoch.flatMap { epoch in
                epoch > 0 ? Int(exactly: epoch) : nil
            }

            // Deduplicate and insert
            let writeResult: (inserted: [MessageHeader], discoveredParents: [String], refused: Bool) = try await dbPool.write { db in
                // A change read became authoritative for this folder since the
                // page was read: nothing of it lands, and the page is asked again.
                guard try Self.fromServerInsertAllowed(db, folderId: folder.id, premise: changePremise) else {
                    return ([], [], true)
                }
                // The user's own move, archive or delete wins (#2114), queued or gone through since
                // the page was read: its row left this folder under the key the page would insert.
                // Read in this write, so that a move queued while the page was on its way counts.
                let leaving = PendingOperationSnapshot(ops: try PendingOperation
                    .filter(Column("accountId") == folder.accountId)
                    .fetchAll(db)
                    .filter { $0.folderPath == folder.path }).destructive
                let recentlyCompleted = AccountManager.shared.liveRecentlyCompleted()
                let gone = page.emailsGone
                var inserted: [MessageHeader] = []
                for info in headers {
                    // IOS-IMAP-001 / D3 — a message the server reports with `\Deleted`
                    // is NOT PRESENT for display (RFC 3501 §2.3.2). The merge enforces
                    // that at `selectStaleHeaders` and `runSyncMessages`; this "load
                    // older" pull materialises a `MessageHeader` from the same
                    // `MessageHeaderInfo`s and never read the flag, so scrolling past
                    // the end of a folder re-materialised the soft-deleted source copy
                    // of a move the merge had already removed. Skipping the insert
                    // reaches the merge's own end state — no local row. Nothing is
                    // queued on this path, so no user intention is involved; and it is
                    // insert-prevention only, so an existing row is left for the merge's
                    // stale channel rather than deleted as a side effect of paging.
                    if info.isDeletedOnServer { continue }
                    if gone.contains(info.messageId) { continue }
                    if leaving.containsAnyKey(messageId: info.messageId, rfc822MessageId: info.rfc822MessageId)
                        || Self.catchUpReadPredatesAction(
                            accountId: folder.accountId, messageId: info.messageId, rfc822MessageId: info.rfc822MessageId,
                            readStartedAt: readStartedAt, recentlyCompleted: recentlyCompleted) { continue }
                    let exists = try MessageHeader
                        .filter(Column("messageId") == info.messageId && Column("folderId") == folder.id)
                        .fetchCount(db) > 0
                    if exists { continue }

                    var header = MessageHeader(
                        messageId: info.messageId,
                        subject: info.subject,
                        from: info.from,
                        fromAddress: info.fromAddress,
                        to: info.to,
                        date: info.date,
                        snippet: EmailFilter.cleanSnippet(info.snippet),
                        folderId: folder.id,
                        accountId: folder.accountId,
                        folderPath: folder.path,
                        isInInbox: folder.role == .inbox,
                        providerDate: info.providerOrderDate
                    )
                    header.rfc822MessageId = info.rfc822MessageId
                    header.observedUidValidity = sourceBoundEpoch
                    header.inReplyTo = info.inReplyTo
                    header.referencesJSON = MessageHeader.encodeReferences(info.references)
                    header.threadId = info.threadId ?? ThreadUtils.computeSubjectThreadId(accountId: folder.accountId, subject: header.subject)
                    try ThreadUtils.assignComputedThreadId(to: &header, nativeThreadId: info.threadId, db: db)
                    header.replyTo = info.replyTo
                    header.cc = info.cc
                    header.bcc = info.bcc
                    header.isRead = info.isRead
                    header.isFlagged = info.isFlagged
                    header.hasAttachments = info.hasAttachments
                    header.isReplied = info.isReplied
                    header.isForwarded = info.isForwarded
                    header.actionTag = info.actionTag
                    header.tagSortOrder = info.actionTag?.sortOrder ?? 99
                    try MessageAICache.restoreIfCached(
                        into: &header,
                        accountId: folder.accountId,
                        folderPath: folder.path,
                        db: db
                    )
                    // ReplyDetect: if message is already replied and tagged as "reply", override to "none"
                    // AI cache keeps original LLM value — only MessageHeader + IMAP tag change
                    if header.isReplied && header.actionTag == .reply {
                        header.actionTag = ActionTag.none
                        header.tagSortOrder = ActionTag.none.sortOrder
                        var tagOp = PendingOperation(
                            type: .setTag,
                            messageIds: [header.stableId],
                            accountId: folder.accountId,
                            folderPath: folder.path,
                            tagValue: ActionTag.none.rawValue
                        )
                        try tagOp.insert(db)
                        if DebugModeManager.isLoggingEnabled() {
                            print("[ReplyDetect] Scroll insert: reply→none for \(header.messageId) (already replied)")
                        }
                    }
                    try header.save(db)
                    try ThreadUtils.insertMessageReferences(for: header, db: db)
                    inserted.append(header)
                }

                // Sent-folder reply discovery — no-op when folder.role != .sent.
                var discovered = try ReplyParentResolver.markParentsReplied(
                    sentCopies: headers.map { .init(inReplyTo: $0.inReplyTo, subject: $0.subject) },
                    folderRole: folder.role,
                    accountId: folder.accountId,
                    db: db
                )
                // The other direction: an inserted parent whose reply is already stored in Sent.
                discovered += try ReplyParentResolver.markInsertedParentsOfStoredReplies(
                    insertedRfc822Ids: inserted.compactMap(\.rfc822MessageId),
                    accountId: folder.accountId, db: db)

                return (inserted, discovered, false)
            }
            if writeResult.refused {
                mayHaveMore = true
                continue
            }
            let newHeaders = writeResult.inserted
            ReplyParentResolver.postParentNotifications(writeResult.discoveredParents)

            // 🚨 THE GATE IS IN THE BODY, NEVER IN THE BRANCH CONDITION. The second
            // arm used to read `else if found > 0, DebugModeManager.isLoggingEnabled()`,
            // which makes a debug unlock decide WHICH BRANCH IS TAKEN rather than
            // merely whether a line is printed — so debug and release builds no longer
            // share one control-flow graph, and any future non-logging statement added
            // to that arm would silently not run in production. Nothing here has a
            // non-logging effect today, which is why the hoist is behaviour-preserving;
            // it is written this way so it stays that way (global CLAUDE.md rule 12).
            if !newHeaders.isEmpty {
                await indexHeadersForFTS(newHeaders)
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[InfiniteScroll] \(folder.name): +\(newHeaders.count) of \(found) older messages")
                }
            } else if found > 0 {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[InfiniteScroll] \(folder.name): server returned \(found) records, none materialised — this pull's cursor cannot advance, so paging stops")
                }
            }
            totalNew += newHeaders.count

            // COVERAGE (`found` — what the server returned, including the
            // `\Deleted` records the loop above deliberately skipped) AND PROGRESS
            // (this folder materialised something, so the cursor moves). See the
            // termination note on this function; neither half alone is sound.
            if found >= pageLimit && !newHeaders.isEmpty {
                mayHaveMore = true
            }
        }
        return (totalNew, mayHaveMore)
    }

    /// Apply snippet updates directly to GRDB — no background queue needed.
    /// Also marks bodyComplete = true since FTS body was written in the same batch.
    func applySnippetUpdates(_ updates: [(headerId: String, snippet: String)]) {
        guard !updates.isEmpty else { return }
        do {
            try dbPool.write { db in
                for (headerId, snippet) in updates {
                    try MessageHeader.filter(Column("id") == headerId)
                        .updateAll(db,
                                   Column("snippet").set(to: snippet),
                                   Column("bodyComplete").set(to: true),
                                   // A written body refutes a recorded parser-overflow
                                   // observation — see `MessageHeader.bodyMetadataOversized`.
                                   Column("bodyMetadataOversized").set(to: false))
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[SnippetFill] Update failed: \(error)")
            BackgroundSyncLogger.logError("Snippet update failed: \(error)", source: "snippetFill")
        }
    }

    /// Detect SELECT failures (server returned BAD/NO to SELECT command).
    /// This means the folder is inaccessible — renamed, deleted, or the server rejects it.
    /// Not a connection error — the connection is fine, just this folder can't be opened.
    /// Callers should skip the folder and continue with the next one.
    nonisolated static func isSelectFailedError(_ error: Error) -> Bool {
        if error is ProviderFolderNotListable { return true }
        let msg = "\(error)"
        return msg.contains("Select mailbox failed")
    }

    /// Detect connection-related errors (stale socket, server disconnect, parser corruption, etc.)
    /// Used by sync and backfill paths to decide whether to reconnect.
    /// IMAPDecoderError = NIO parser buffer is corrupted (leftover bytes from previous response).
    /// Once this happens the connection is permanently broken — must disconnect and reconnect.
    /// NOTE: ProviderError.networkError (HTTP 4xx/5xx) is NOT a connection error — the request
    /// completed and the server responded. Only transport-level failures warrant reconnection.
    nonisolated static func isConnectionError(_ error: Error) -> Bool {
        // A server that refuses an encrypted connection is not a network
        // problem, and its sentence names the user's own host, which the
        // substring checks below would otherwise read.
        if error is IMAPTransportSecurityError { return false }
        if case ProviderError.notConnected = error { return true }
        // URLError from URLSession (Gmail/Exchange HTTP): airplane mode, DNS failure, connection lost, etc.
        if error is URLError { return true }
        // NIOCore.ChannelError — raw NIO transport failure that escaped SwiftMail's IMAPError wrapping
        // (e.g. writeAndFlush on an already-closed channel during auth/IDLE/command paths). The case
        // name (`alreadyClosed`, `ioOnClosedChannel`, `connectPending`, …) does not match any of the
        // substrings below, and `error.localizedDescription` becomes the bridged NSError form
        // ("The operation couldn't be completed. (NIOCore.ChannelError error N.)") which leaks to the
        // UI when this predicate misses it. Domain check covers every case without importing NIO.
        if (error as NSError).domain == "NIOCore.ChannelError" { return true }
        // NIOCore.IOError — raw syscall failure (read/write/connect errno) that escaped SwiftMail's
        // IMAPError wrapping, same leak class as ChannelError above. Its description embeds strerror
        // text for an arbitrary errno (e.g. "Operation not permitted (errno: 1)"), which the substrings
        // below cannot enumerate, and the bridged NSError form is
        // "The operation couldn't be completed. (NIOCore.IOError error 1.)" (structs always bridge
        // code 1). Seen surfacing verbatim in the inbox error banner during a foreground poll (2026-07-04).
        if (error as NSError).domain == "NIOCore.IOError" { return true }
        // NIOPosix.NIOConnectionError — a TCP connect that failed on every address (refused, no route
        // to host, unreachable), passed through unwrapped by SwiftMail's connect. Its description is
        // "Connection errors: SingleConnectionFailure(...)", which names neither the type nor any
        // substring below, so without this check a failed connect reached the inbox error banner
        // (1.11.8, "No route to host (errno: 65)"). Same domain check as the two above.
        if (error as NSError).domain == "NIOPosix.NIOConnectionError" { return true }
        let msg = "\(error)"
        return msg.contains("notConnected") || msg.contains("not connected")
            || msg.contains("Connection reset") || msg.contains("command failed")
            || msg.contains("broken pipe") || msg.contains("connection closed") || msg.contains("Connection closed")
            || msg.contains("Connection failed") // IMAPError.connectionFailed — covers all inner reasons
            || msg.contains("closed channel") || msg.contains("I/O on closed")
            || msg.contains("bad(Error in IMAP")
            || msg.contains("EPIPE") || msg.contains("timed out")
            || msg.contains("IMAPDecoderError") || msg.contains("IMAPDecodeError")
            || msg.contains("NIOConnectionError") // NIOPosix.NIOConnectionError (already-bridged string form)
            || msg.contains("ChannelError") // NIOCore.ChannelError (already-bridged string form)
            || msg.contains("NIOCore.IOError") // NIOCore.IOError (already-bridged string form)
            || msg.contains("DNS error") // NIO DNS resolution failure (no internet, DNS unreachable)
            || msg.contains("connection appears to be offline") // URLSession offline description
            || msg.contains("max_userip_connections") // Server rejected — too many IMAP connections (handled by adaptive concurrency)
    }

    /// True when `error` is a *transient* HTTP response from a reachable provider —
    /// HTTP 5xx (500/502/503/504/…) or 429 (rate limited). Unlike `isConnectionError`
    /// (transport-level failure), here the request completed and the server answered,
    /// just with a status that will likely clear on its own (e.g. Microsoft Graph
    /// returning 503 "Error making HTTP request" during connect). These are NOT a real
    /// sync failure — the next sync cycle retries — so callers use this to keep momentary
    /// provider blips from surfacing as a failed-sync indicator or error banner in the UI.
    ///
    /// Matches both wrapping shapes used in the codebase: `ProviderError.networkError`
    /// around our `HTTPError.networkError(statusCode:)` enum, and around the
    /// `NSError(domain: "Gmail"/"Exchange", code: statusCode)` form that the HTTP
    /// providers throw (mirrors the unwrap in `isHttpGoneStatus`).
    ///
    /// Also true for `ProviderTemporaryRefusal`: a server that answered and said
    /// "not now" (an IMAP login refused with `UNAVAILABLE`, `INUSE`, `SERVERBUG` or
    /// `LIMIT`). `isConnectionError` deliberately does not learn it.
    nonisolated static func isTransientError(_ error: Error) -> Bool {
        if error is ProviderTemporaryRefusal { return true }
        guard case ProviderError.networkError(let underlying) = error else { return false }
        let status: Int
        if case HTTPError.networkError(let statusCode) = underlying {
            status = statusCode
        } else {
            status = (underlying as NSError).code
        }
        return status == 429 || (status >= 500 && status <= 599)
    }
}
