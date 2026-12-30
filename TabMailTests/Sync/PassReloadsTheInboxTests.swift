/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Every foreground pass of an account (the 5-minute check, the follow-up, a new account, Settings) tells the open
/// inbox to reload when it ends (`SyncEngine.foregroundPass`, #2401).
///
/// THE SYSTEM PROPERTIES pinned here: what a pass stored reaches the open list however the pass ended; one account's
/// mail never waits for another account; and a slow list holds back no sync.
@Suite("A foreground pass tells the open inbox to reload", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
@MainActor
struct PassReloadsTheInboxTests {
    enum Ending: String, CaseIterable, Sendable {
        case newMail
        /// A pass that lost its first answer and finds nothing at its second try ends like this too.
        case nothingNew
        /// The new email is stored, then the due full sync fails for a passing reason.
        case passingFailure
        /// The new email is stored, then the due full sync fails for good.
        case realFailure
    }

    @Test("The inbox reloads once a pass has ended, however it ended, and finds what the pass stored", arguments: Ending.allCases)
    func reloadsHoweverThePassEnds(_ ending: Ending) async throws {
        try await withWorld { world in
            let one = world.accounts[0]
            let fails = ending == .passingFailure || ending == .realFailure
            try await world.connect(one, fullSyncDue: fails) { _, request in
                Self.answer(request, new: ending == .nothingNew ? nil : "new-one")
            }
            if fails {
                let gone = NSError(domain: "com.example.test", code: 503)
                await one.provider.setFetchFoldersThrows(
                    ending == .passingFailure ? ProviderError.networkError(underlying: gone) : gone)
            }
            // What the list would find at each signal.
            let found = Mutex<[Int]>([])
            let pool = world.pool
            let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: nil) { _ in
                let count = (try? pool.read { db in try MessageHeader.fetchCount(db) }) ?? -1
                found.withLock { $0.append(count) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            var failure: (any Error)?
            do { _ = try await world.engine.sync(account: one.account) } catch { failure = error }
            #expect((failure != nil) == fails, "control: the pass ended as meant")
            let reads = await one.provider.changeRequests.count
            #expect(reads == 1, "control: the pass read the account once")

            _ = await eventually(5) { !found.withLock { $0 }.isEmpty }
            // Room for a second signal.
            try await Task.sleep(for: .milliseconds(300))
            let seen = found.withLock { $0 }
            #expect(seen == [ending == .nothingNew ? 0 : 1], "one reload after the pass, with the stored email")
        }
    }

    @Test("In a check of two accounts the inbox shows the quick one's mail while the slow one still reads")
    func aSlowAccountHoldsNobodyBack() async throws {
        try await withWorld { world in
            let (quick, slow) = (world.accounts[0], world.accounts[1])
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            let slowReads = Mutex(false)
            let answers = release.stream
            try await world.connect(quick) { _, request in Self.answer(request, new: "quick-one") }
            try await world.connect(slow) { _, request in
                slowReads.withLock { $0 = true }
                for await _ in answers { break }
                return Self.answer(request, new: nil)
            }
            let signals = Mutex(0)
            let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: nil) { _ in
                signals.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            let check = Task { await AccountManager.shared.foregroundPollRun() }
            let slowIsReading = await eventually(10) { slowReads.withLock { $0 } }
            #expect(slowIsReading, "control: the slow account is being read")
            let told = await eventually(10) { signals.withLock { $0 } > 0 }
            let stored = try await world.pool.read { db in try MessageHeader.fetchCount(db) }
            #expect(told, "the quick account's mail waited for the slow account")
            #expect(stored == 1, "control: the quick account's email is stored")
            release.continuation.yield()
            _ = await check.value
            let both = await eventually(5) { signals.withLock { $0 } == 2 }
            #expect(both, "each account's pass reloads the inbox once")
        }
    }

    /// The open list reloads on the main thread. While it is busy there, the next pass of the account must run.
    @Test("A slow inbox holds back no sync: the next pass starts while the list is still busy with the last one's signal")
    func aSlowListHoldsNoTurn() async throws {
        try await withWorld { world in
            let one = world.accounts[0]
            let engine = world.engine
            let accountId = one.account.id
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            let answers = release.stream
            try await world.connect(one) { _, request in
                for await _ in answers { break }
                return Self.answer(request, new: "new-one")
            }
            let nextStarted = DispatchSemaphore(value: 0)
            let nextRanWhileBusy = Mutex<Bool?>(nil)
            let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: nil) { _ in
                guard nextRanWhileBusy.withLock({ $0 == nil }) else { return }
                let ran = nextStarted.wait(timeout: .now() + 5) == .success
                nextRanWhileBusy.withLock { $0 = ran }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            let account = one.account
            let pass = Task.detached { _ = try? await engine.sync(account: account) }
            let reading = await eventually(10) { await one.provider.changeRequests.count == 1 }
            #expect(reading, "control: the first pass reads")
            let next = Task.detached {
                await engine.oneSyncAtATime(accountId: accountId) { _ = nextStarted.signal() }
            }
            let inLine = await eventually(10) { await engine.syncPassWaiters[accountId]?.count == 1 }
            #expect(inLine, "control: the next pass waits for the turn")
            release.continuation.yield()
            await pass.value
            await next.value
            let decided = await eventually(10) { nextRanWhileBusy.withLock { $0 } != nil }
            #expect(decided, "control: the pass told the inbox")
            #expect(nextRanWhileBusy.withLock { $0 } == true, "the next pass waited for the list")
        }
    }

    /// Sync timing promise: on a return to the app nothing comes before the read.
    @Test("A return's check reads the server before its pass tells the inbox to reload")
    func aReturnReadsFirst() async throws {
        try await ForegroundStartEffectTests().withWorld { world in
            world.scheduler.foregroundWorkHook = { _ in true }
            world.scheduler.stageTwoHook = nil
            world.scheduler.startForegroundPolling()
            let account = try await world.addThroughSetup()
            await AccountManager.shared.syncEngine.oneSyncAtATime(accountId: account.id) { @Sendable in }
            // The new account's own signal is over.
            try await Task.sleep(for: .seconds(1))

            let signals = Mutex(0)
            let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: nil) { _ in
                signals.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            // Only the check runs: the start's own repaint and stage 1 tell the inbox too. Its first read waits at the
            // server.
            world.server.holdNextCommand(containing: "STATUS")
            defer { world.server.releaseHeldCommand(containing: "STATUS") }
            world.scheduler.foregroundWorkHook = { $0 != "poll" }
            world.scheduler.startForegroundPolling()
            let read = await eventually(10) { world.server.isHoldingCommand(containing: "STATUS") }
            let atTheRead = signals.withLock { $0 }
            #expect(read, "the return reads the server")
            #expect(atTheRead == 0, "the pass told the inbox before the return's first read")
            world.server.releaseHeldCommand(containing: "STATUS")
            let later = await eventually(20) { signals.withLock { $0 } > 0 }
            #expect(later, "the pass tells the inbox once it has read")
            _ = await eventually(30) { !world.scheduler.herdInFlightForTesting }
            world.scheduler.foregroundWorkHook = { _ in true }
        }
    }

    // MARK: - Fixture

    struct One {
        let account: Account
        let provider: MockEmailProvider
    }

    @MainActor struct World {
        let pool: DatabasePool
        let engine: SyncEngine
        let accounts: [One]

        /// The account reads through `reader` from now on.
        func connect(
            _ one: One, fullSyncDue: Bool = false,
            _ reader: @escaping @Sendable (ChangeCursor, ChangeRequest) async throws -> ChangeSet?
        ) async throws {
            let accountId = one.account.id
            let lastFull = fullSyncDue ? Date(timeIntervalSinceNow: -3600) : Date()
            try await pool.write { db in
                _ = try Account.filter(Column("id") == accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: "100"), Column("lastFullSyncAt").set(to: lastFull))
            }
            await one.provider.setChangeReader(reader)
            await engine.register(
                accountId: accountId, provider: one.provider,
                workQueue: ProviderWorkQueue(provider: one.provider, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        }
    }

    private func withWorld(_ body: (World) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let manager = AccountManager.shared
        let engine = await manager.syncEngine
        let state = AccountManagerState.shared
        let saved = (state.syncErrorBanner, state.lastSyncCompletedAt, state.lastSyncFailed)
        var accounts: [One] = []
        for name in ["one", "two"] {
            let account = try FolderEpochTestFixture.makeAccount(
                id: "reload-\(name)-\(UUID().uuidString.prefix(8))", provider: .gmail, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "INBOX", role: .inbox, pool: pool)
            let provider = MockEmailProvider()
            await manager.registerProviderForTesting(accountId: account.id, provider: provider)
            accounts.append(One(account: account, provider: provider))
        }
        var failure: (any Error)?
        do { try await body(World(pool: pool, engine: engine, accounts: accounts)) } catch { failure = error }
        for one in accounts {
            await engine.remove(accountId: one.account.id)
            await manager.unregisterProviderForTesting(accountId: one.account.id)
            state.setSyncPhase(nil, forAccount: one.account.id)
        }
        (state.syncErrorBanner, state.lastSyncCompletedAt, state.lastSyncFailed) = saved
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        if let failure { throw failure }
    }

    /// The server's answer to a change read: nothing new, or one new email in the inbox.
    private nonisolated static func answer(_ request: ChangeRequest, new messageId: String?) -> ChangeSet {
        ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
            FolderChanges(
                folderId: $0.id, status: .tracked, addressEpoch: nil,
                records: messageId.map { [ChangeRecord(header: ChangeApplyTests.info($0))] } ?? [], removals: [])
        })
    }

    private func eventually(_ seconds: Double, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }
}
