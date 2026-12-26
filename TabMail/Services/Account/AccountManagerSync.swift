/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

extension AccountManager {

    // MARK: - Per-Account Sync Units
    //
    // Self-contained per-account operations: ensure connection → sync.
    // Designed to be launched in parallel via withTaskGroup. No sequential
    // per-account loops should exist anywhere in the sync path.

    /// Ensure the provider is connected (create + connect if needed).
    /// Connection staleness is handled by the provider's dirty flag (set on session start
    /// via markAllProvidersDirty). IMAP pools drain and reseed on first checkout after dirty.
    /// HTTP providers use ephemeral sessions (no stale connections possible).
    func ensureConnected(_ account: Account) async throws {
        if let queue = workQueues[account.id] {
            let t0 = CFAbsoluteTimeGetCurrent()
            try await queue.execute(priority: .userAction) {
                try await withTimeout(seconds: SyncConfig.connectTimeoutSeconds) {
                    try await queue.provider.connect()
                }
            }
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.log("ensureConnected: \(account.emailAddress) done in \(ms)ms")
        } else {
            let t0 = CFAbsoluteTimeGetCurrent()
            try await connectAccount(account)
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.log("ensureConnected: \(account.emailAddress) created+connected in \(ms)ms")
        }
    }

    /// Background delta sync for one account: ensure connection → delta sync only.
    /// Returns whether changes were found and whether the account failed.
    /// Self-contained — safe to launch in parallel for multiple accounts.
    /// - Parameter inboxOnly: When true, IMAP accounts only check inbox (BGAppRefresh path).
    func backgroundSyncOne(_ account: Account, inboxOnly: Bool = false) async -> SyncResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        // Log to main sync log only — bgAppRefresh log reserved for BGAppRefresh lifecycle events.
        BackgroundSyncLogger.log("bgSync: START \(account.emailAddress)\(inboxOnly ? " (inbox-only)" : "")")
        // Emit .checking phase IMMEDIATELY — before ensureConnected. Otherwise the
        // subtitle can't flip to "Checking..." until IMAP TLS/login (~500-1000ms)
        // completes, which feels sluggish on cold foreground return. Idempotent
        // with the inner emission in backgroundDeltaSync.
        let accountId = account.id
        await MainActor.run { AccountManagerState.shared.setSyncPhase(.checking, forAccount: accountId) }
        // A skipped pass does not clear the phase: a sync pass that holds the
        // turn clears it when it ends, and the follow-up the flag asks for clears
        // it after its own read. Until then this pass's "Checking" shows over the
        // running work's phase (#1330).
        var skipped = false
        defer {
            if !skipped {
                Task { @MainActor in AccountManagerState.shared.setSyncPhase(nil, forAccount: accountId) }
            }
        }
        do {
            // The pass is told the timeout's own deadline, so it reads only what it
            // can apply before the timeout gives up on it (ADR-IOS-104).
            let deadline = Date().addingTimeInterval(SyncConfig.backgroundPerAccountTimeoutSeconds)
            let read = try await withTimeout(seconds: SyncConfig.backgroundPerAccountTimeoutSeconds) {
                try await self.ensureConnected(account)
                return try await self.syncEngine.backgroundDeltaSync(account: account, inboxOnly: inboxOnly, deadline: deadline)
            }
            // Another pass of the account runs: the account's follow-up flag is
            // set, and one stage 2 follows when that pass ends (the sync design
            // block in SyncEngineOneSyncAtATime.swift; #1289).
            guard let read else {
                skipped = true
                BackgroundSyncLogger.logDebug("bgSync: BUSY \(account.emailAddress): another pass runs, follow-up wanted")
                return SyncResult(hadChanges: false, failed: false, skipped: true)
            }
            let (changed, reason, failure, readMail) = read
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.log("bgSync: END \(account.emailAddress): \(elapsed)ms, changes=\(changed), reason=\(reason)")
            // The pass caught a failed read and returned: the account read
            // nothing, so it is a failed account, as a thrown error is. Its run
            // then neither clears the inbox banner nor advances "Updated" (#918).
            if let failure {
                return .failure(failure, accountMarkedSignInNeeded: authFailedAccounts.contains(account.id))
            }
            return SyncResult(hadChanges: changed, failed: false, read: readMail)
        } catch let error as TimeoutError {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.logDebug("[SyncScheduler:bg] Delta sync timed out for \(account.emailAddress)")
            BackgroundSyncLogger.logError("timeout", source: "bgSync:\(account.emailAddress)")
            BackgroundSyncLogger.log("bgSync: TIMEOUT \(account.emailAddress) after \(elapsed)ms")
            return .failure(error, accountMarkedSignInNeeded: authFailedAccounts.contains(account.id))
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            BackgroundSyncLogger.logDebug("[SyncScheduler:bg] Sync failed for \(account.emailAddress): \(error)")
            if !SyncEngine.isConnectionError(error) && !(error is CancellationError) {
                BackgroundSyncLogger.logError("\(error)", source: "bgSync:\(account.emailAddress)")
            }
            BackgroundSyncLogger.log("bgSync: FAILED \(account.emailAddress) after \(elapsed)ms: \(error.localizedDescription)")
            return .failure(error, accountMarkedSignInNeeded: authFailedAccounts.contains(account.id))
        }
    }

    /// Result of a sync attempt for one account.
    struct SyncResult {
        let hadChanges: Bool
        /// For one account: it failed. For a run: every account failed.
        let failed: Bool
        /// Whether an account in the run that is not marked sign-in-needed failed
        /// for a non-temporary reason (`InboxErrorBanner.countsAsFailure`). A run
        /// that could not load its accounts counts too: it proved nothing.
        let countedFailure: Bool
        /// For one account: another pass of it was running, so this one read
        /// nothing and set its follow-up flag. For a run: some account was skipped,
        /// so the run is not a success for every account (it never clears the
        /// inbox banner).
        let skipped: Bool
        /// Whether mail was really read, which is what moves "Updated". For one
        /// account, what its pass reports (`SyncEngine.ForegroundPassEnd.readMail`,
        /// `SyncEngine.backgroundDeltaSync`); a passing failure that read
        /// nothing is not `failed`, but not a read either. For a run: at least one
        /// account was read, so an account whose server is down for days does not
        /// hold the time back for the others.
        let read: Bool

        init(hadChanges: Bool, failed: Bool, countedFailure: Bool = false, skipped: Bool = false, read: Bool = false) {
            self.hadChanges = hadChanges
            self.failed = failed
            self.countedFailure = countedFailure
            self.skipped = skipped
            self.read = read
        }

        /// A failed account's result, counted for the banner by the one rule.
        static func failure(_ error: any Error, accountMarkedSignInNeeded: Bool) -> SyncResult {
            SyncResult(hadChanges: false, failed: true,
                       countedFailure: InboxErrorBanner.countsAsFailure(
                           error, accountMarkedSignInNeeded: accountMarkedSignInNeeded))
        }
    }

    /// Foreground sync for one account: ensure connection → full sync (delta + periodic full).
    /// Self-contained — safe to launch in parallel for multiple accounts.
    /// Sync phases are published automatically by ensureConnected() and SyncEngine.
    /// `followUp`: set for the account's follow-up stage 2 (`followUpRun`),
    /// which waits for its turn instead of setting the flag; it is the
    /// scheduler's stage 2 gate, checked again at the turn
    /// (`SyncEngine.followUpPass`).
    func foregroundSyncOne(
        _ account: Account, followUp mayStart: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> SyncResult {
        // Emit .checking BEFORE ensureConnected so the subtitle flips immediately
        // rather than waiting on IMAP TLS/login. Idempotent with the inner
        // emission in SyncEngine.sync().
        let accountId = account.id
        await MainActor.run { AccountManagerState.shared.setSyncPhase(.checking, forAccount: accountId) }
        // A pass skipped for a busy account does not clear the phase: a sync pass
        // that holds the turn clears it when it ends, and the follow-up the flag
        // asks for clears it after its own read. Until then this pass's
        // "Checking" shows over the running work's phase (#1330).
        var leavesPhase = false
        defer {
            if !leavesPhase {
                Task { @MainActor in AccountManagerState.shared.setSyncPhase(nil, forAccount: accountId) }
            }
        }
        do {
            try await ensureConnected(account)
            // Foreground inbox catch-up. Its writes run at `.normal` via
            // `SyncEngine.dbPool` = `AppDatabase.syncPool` — beats deep backfill in the
            // write scheduler but yields to the merge / a live user action.
            let ran: SyncEngine.ForegroundPassEnd?
            if let mayStart {
                // Waits for its turn and takes its change read's deadline there;
                // nil when an earlier stage 2 served the flag, or when a stage 2
                // may not start any more (`SyncEngine.followUpPass`).
                ran = try await syncEngine.followUpPass(accountId: accountId, mayStart: mayStart)
            } else {
                // The pass is told the timeout's own deadline (ADR-IOS-104). It never
                // waits for another pass's turn (`syncOrFollowUp`).
                let deadline = Date().addingTimeInterval(SyncConfig.perAccountSyncTimeoutSeconds)
                ran = try await withTimeout(seconds: SyncConfig.perAccountSyncTimeoutSeconds) {
                    try await self.syncEngine.syncOrFollowUp(account: account, deadline: deadline)
                }
            }
            guard let end = ran else {
                if mayStart != nil {
                    BackgroundSyncLogger.logDebug("[SyncFollowUp] \(account.emailAddress): no stage 2 (served, or not now)")
                } else {
                    // Another pass of the account runs: its follow-up flag is set, and
                    // one stage 2 follows when that pass ends (the sync design block in
                    // SyncEngineOneSyncAtATime.swift; #1289).
                    leavesPhase = true
                    BackgroundSyncLogger.logDebug("[SyncScheduler] Busy \(account.emailAddress): another pass runs, follow-up wanted")
                }
                return SyncResult(hadChanges: false, failed: false, skipped: true)
            }
            if let failure = end.passingFailure {
                BackgroundSyncLogger.logDebug("[SyncScheduler] Transient error for \(account.emailAddress) after its mail was read (not surfaced): \(failure)")
            }
            return SyncResult(hadChanges: end.hadChanges, failed: false, read: end.readMail)
        } catch let error as TimeoutError {
            BackgroundSyncLogger.logDebug("[SyncScheduler] Sync timed out for \(account.emailAddress) after \(SyncConfig.perAccountSyncTimeoutSeconds)s")
            return .failure(error, accountMarkedSignInNeeded: authFailedAccounts.contains(account.id))
        } catch let error where SyncEngine.isTransientError(error) {
            // Transient provider blip (HTTP 5xx/429 from a reachable server) — not a
            // real sync failure. Report `failed: false` so the foreground poll doesn't
            // flip the sync-status subtitle to "failed"; the next cycle retries.
            BackgroundSyncLogger.logDebug("[SyncScheduler] Transient error for \(account.emailAddress) (not surfaced): \(error)")
            return SyncResult(hadChanges: false, failed: false)
        } catch let error where error.isDatabaseSuspensionAbort {
            // GRDB write aborted by database suspension (ADR-IOS-041) — benign,
            // retried on the next wake. Not a sync failure; don't flip the subtitle.
            BackgroundSyncLogger.logDebug("[SyncScheduler] DB suspended for \(account.emailAddress) (not surfaced): \(error)")
            return SyncResult(hadChanges: false, failed: false)
        } catch {
            BackgroundSyncLogger.logDebug("[SyncScheduler] Sync failed for \(account.emailAddress): \(error)")
            if !SyncEngine.isConnectionError(error) && !(error is CancellationError) {
                BackgroundSyncLogger.logError("\(error)", source: "fgSync:\(account.emailAddress)")
            }
            return .failure(error, accountMarkedSignInNeeded: authFailedAccounts.contains(account.id))
        }
    }

    // MARK: - Parallel Launchers

    /// Background delta sync ALL active accounts in parallel.
    /// Returns whether any account had changes, whether any counted failure
    /// happened, and whether every account failed (the run's `failed`).
    /// All account types (Gmail, Exchange, IMAP, iCloud) sync on every opportunity.
    func backgroundSyncAll(inboxOnly: Bool = false) async -> SyncResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let accounts: [Account]
        do {
            accounts = try await AppDatabase.dbPool.read { db in
                try Account.filter(Column("isActive") == true).fetchAll(db)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[SyncScheduler:bg] Failed to load accounts: \(error)")
            return SyncResult(hadChanges: false, failed: true, countedFailure: true)
        }
        guard !accounts.isEmpty else { return SyncResult(hadChanges: false, failed: false) }
        let label = "bgSyncAll"
        BackgroundSyncLogger.log("\(label) START (\(accounts.count) accounts)")

        return await withTaskGroup(of: (String, SyncResult).self) { group in
            for account in accounts {
                group.addTask {
                    let result = await self.backgroundSyncOne(account, inboxOnly: inboxOnly)
                    return (account.emailAddress, result)
                }
            }
            var hadChanges = false
            var accountResults: [SyncResult] = []
            var results: [(String, Bool)] = []
            for await (email, result) in group {
                results.append((email, result.hadChanges))
                accountResults.append(result)
                if result.hadChanges { hadChanges = true }
            }
            let countedFailure = accountResults.contains { $0.countedFailure }
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            let summary = results.map { "\($0.0)=\($0.1)" }.joined(separator: ", ")
            BackgroundSyncLogger.log("\(label) END in \(elapsed)ms: [\(summary)]")
            // A run fails when every account failed, as `foregroundSyncAll` counts
            // it: such a run read no mail and does not advance "Updated" (#918).
            return SyncResult(hadChanges: hadChanges, failed: accountResults.allSatisfy(\.failed),
                              countedFailure: countedFailure,
                              skipped: accountResults.contains { $0.skipped },
                              read: accountResults.contains { $0.read })
        }
    }

    /// Background delta sync for a single account identified by email address.
    /// Used by silent push handler to sync only the pushed account.
    /// Returns whether changes were found and whether the account failed.
    func backgroundSyncForAccount(email: String) async -> SyncResult {
        guard let account = try? await AppDatabase.dbPool.read({ db in
            try Account
                .filter(Column("emailAddress") == email)
                .filter(Column("isActive") == true)
                .fetchOne(db)
        }) else {
            BackgroundSyncLogger.logDebug("[SyncScheduler:bg] No active account for email \(email)")
            return SyncResult(hadChanges: false, failed: false)
        }
        return await backgroundSyncOne(account)
    }

    /// The same for the account an IDLE event came from.
    func backgroundSyncForAccount(id: String) async -> SyncResult {
        guard let account = try? await AppDatabase.dbPool.read({ db in
            try Account
                .filter(key: id)
                .filter(Column("isActive") == true)
                .fetchOne(db)
        }) else {
            BackgroundSyncLogger.logDebug("[SyncScheduler:bg] No active account \(id)")
            return SyncResult(hadChanges: false, failed: false)
        }
        return await backgroundSyncOne(account)
    }

    /// Foreground sync ALL active accounts in parallel.
    /// Badge + UI notification fired per-account inside each provider's delta/full sync.
    func foregroundSyncAll() async -> SyncResult {
        let accounts: [Account]
        do {
            accounts = try await AppDatabase.dbPool.read { db in
                try Account.filter(Column("isActive") == true).fetchAll(db)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[SyncScheduler:fg] Failed to load accounts: \(error)")
            return SyncResult(hadChanges: false, failed: true, countedFailure: true)
        }
        guard !accounts.isEmpty else { return SyncResult(hadChanges: false, failed: false) }

        return await withTaskGroup(of: SyncResult.self) { group in
            for account in accounts {
                group.addTask {
                    return await self.foregroundSyncOne(account)
                }
            }
            var hadChanges = false
            var allFailed = true
            var accountResults: [SyncResult] = []
            for await result in group {
                accountResults.append(result)
                if result.hadChanges { hadChanges = true }
                if !result.failed { allFailed = false }
            }
            return SyncResult(hadChanges: hadChanges, failed: allFailed,
                              countedFailure: accountResults.contains { $0.countedFailure },
                              skipped: accountResults.contains { $0.skipped },
                              read: accountResults.contains { $0.read })
        }
    }

    // MARK: - Scheduler Runs (report to the inbox)
    //
    // Every scheduler run that advances `lastSyncCompletedAt` reports through one
    // of these, so the run's coverage and outcome reach
    // `AccountManagerState.finishSyncRun` in one place. Scheduler and background
    // runs never raise the inbox banner; only a full run with no counted failure
    // clears it (the rule is stated once, on `finishSyncRun`).

    /// The foreground poll's header sync: every active account (a full run, or a
    /// partial one when an account was busy and skipped: its follow-up reports
    /// for it). A run with a skipped account does not advance "Updated": that
    /// account read nothing yet, and its follow-up advances it when its read
    /// completes. Nor does a run that read no account at all (`SyncResult.read`).
    func foregroundPollRun() async -> SyncResult {
        let result = await foregroundSyncAll()
        await MainActor.run {
            let state = AccountManagerState.shared
            state.lastSyncFailed = result.failed
            state.finishSyncRun(coverage: result.skipped ? .partial : .full,
                                countedFailure: result.countedFailure,
                                completed: result.read && !result.skipped)
        }
        return result
    }

    /// The background poll's delta sync: every active account (a full run), or the
    /// one account an IDLE event came from (a partial run). A run with a busy account that
    /// was skipped is partial too, and does not advance "Updated" (as
    /// `foregroundPollRun`); nor does a run that read no account (`SyncResult.read`):
    /// every one failed, a failed change read included (#918), or had no time left
    /// to read (#675). It never shows a failure: it clears the
    /// subtitle's failed state, which only the foreground and a refresh set.
    func backgroundPollRun(accountId: String?, inboxOnly: Bool) async -> SyncResult {
        let result: SyncResult
        if let accountId {
            result = await backgroundSyncForAccount(id: accountId)
        } else {
            result = await backgroundSyncAll(inboxOnly: inboxOnly)
        }
        await MainActor.run {
            let state = AccountManagerState.shared
            state.lastSyncFailed = false
            state.finishSyncRun(coverage: accountId == nil && !result.skipped ? .full : .partial,
                                countedFailure: result.countedFailure, completed: result.read && !result.skipped)
        }
        return result
    }

    /// The follow-up stage 2 of one account (`SyncScheduler.runSyncFollowUp`;
    /// `SyncEngine.followUpPass`): it waits for the account's turn and reports
    /// its own result, as a partial run. Nil when an earlier stage 2 already
    /// served the flag, or when `mayStart` (the scheduler's stage 2 gate,
    /// checked again at the turn) no longer allows it: nothing ran, so nothing
    /// is reported, and a second ask for one flag does no work before its wait
    /// either.
    func followUpRun(_ account: Account, mayStart: @escaping @MainActor @Sendable () -> Bool) async -> SyncResult? {
        guard await syncEngine.followUpWanted(accountId: account.id) else { return nil }
        let result = await foregroundSyncOne(account, followUp: mayStart)
        guard !result.skipped else { return nil }
        await MainActor.run {
            AccountManagerState.shared.finishSyncRun(
                coverage: .partial, countedFailure: result.countedFailure, completed: result.read)
        }
        return result
    }

    // MARK: - Legacy

    /// Lightweight delta-only sync for background execution.
    /// Prefer `backgroundSyncOne` or `backgroundSyncAll` for new code.
    @discardableResult
    func backgroundDeltaSyncAccount(_ account: Account) async throws -> Bool {
        return try await syncEngine.backgroundDeltaSync(account: account)?.changed ?? false
    }

    @discardableResult
    func syncAccount(_ account: Account) async throws -> Bool {
        return try await syncEngine.sync(account: account)
    }

    /// Run one cycle of backfill for the given account, optionally constrained by a deadline.
    /// Used by SyncScheduler for time-budgeted background backfill. `walkAllowed`
    /// false (Wi-Fi-only on, off Wi-Fi) holds back the walk only.
    func runBackfill(account: Account, deadline: Date? = nil, walkAllowed: Bool = true) async -> Bool {
        return await syncEngine.performBackfill(account: account, deadline: deadline, walkAllowed: walkAllowed)
    }

    /// Re-queue all inbox messages for AI processing.
    /// Called when AI is re-enabled (privacy toggle off) so messages received while AI was off get processed.
    /// Idempotent: messages that already have summary+action are filtered out by ActiveAIQueue.
    /// A chat summary the model answered without a text message is asked once more (`aiReenabled`).
    func reprocessInboxMessages(accounts: [Account]) {
        Task {
            await ActiveAIQueue.shared.aiReenabled()
        }
    }
}
