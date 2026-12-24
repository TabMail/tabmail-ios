/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// #1174: nothing waits for an email whose account has no mail connection (a removed account, or one whose
/// password cannot be read), and such emails never hold back another account's.
@Suite("Body queues never wait for an account without a connection", .serialized, .processGlobalState)
struct BodyQueueStuckAccountTests {
    enum Kind: String, CaseIterable, Sendable { case inbox, older }

    /// One of the two body queues: a fresh one, or the app's own.
    private struct Subject: Sendable {
        let kind: Kind
        let inbox: ActiveBodyQueue
        let older: BackfillBodyQueue

        init(kind: Kind, shared: Bool = false) {
            self.kind = kind
            inbox = shared ? .shared : ActiveBodyQueue()
            older = shared ? .shared : BackfillBodyQueue()
        }

        var folder: String { kind == .inbox ? "INBOX" : "Archive" }

        func enqueue(_ accountId: String, _ ids: [String]) async {
            switch kind {
            case .inbox:
                await inbox.enqueueBatch(ids.map {
                    MessageHeader(
                        messageId: $0, subject: "s", from: "A", fromAddress: "a@example.com", to: "b@example.com",
                        date: Date(), snippet: "", folderId: "\(accountId):INBOX", accountId: accountId,
                        folderPath: "INBOX", isInInbox: true)
                })
            case .older:
                await older.enqueue(ids.map {
                    BackfillBodyQueue.Item(headerId: "\(accountId):Archive:\($0)", accountId: accountId, folderPath: "Archive", messageId: $0, isInInbox: false)
                })
            }
        }
        func refill() async { if kind == .inbox { await inbox.repopulateFromDatabase() } else { await older.repopulateFromDatabase() } }
        func downloadsLeft() async -> Bool { if kind == .inbox { await inbox.hasDownloadsLeft } else { await older.hasDownloadsLeft } }
        func waiting() async -> Int { if kind == .inbox { await inbox.queuedItemsForTesting.count } else { await older.queuedItemsForTesting.count } }
        func empty() async { if kind == .inbox { await inbox.emptyForTesting() } else { await older.emptyForTesting() } }
        func suppressDispatch() async { await inbox.setDispatchSuppressedForTesting(true); await older.setDispatchSuppressedForTesting(true) }
        func onRefillRead(_ hook: @escaping @Sendable () async -> Void) async {
            await inbox.setDrainRefillWillReadForTesting(hook); await older.setDrainRefillWillReadForTesting(hook)
        }
        /// Completes every email; true when the list then still reports a running download.
        func busyOnceEmpty() async -> Bool {
            if kind == .inbox {
                for item in await inbox.queuedItemsForTesting { await inbox.completeItemForTesting(item, shouldRetry: false) }
                return !(await inbox.isIdle)
            }
            for item in await older.queuedItemsForTesting { await older.completeItemForTesting(item, shouldRetry: false) }
            return !(await older.isIdle)
        }
        /// Counts a batch of `accountId` as running, as its dispatch does.
        func startBatch(_ accountId: String) async {
            if kind == .inbox { await inbox.noteBatchDispatchedForTesting(accountId: accountId, folderPath: folder) }
            else { await older.noteBatchDispatchedForTesting(accountId: accountId, folderPath: folder) }
        }
        /// The end of that batch.
        func endBatch(_ accountId: String) async {
            if kind == .inbox { await inbox.finishBatchForTesting(accountId: accountId, folderPath: folder) }
            else { await older.finishBatchForTesting(accountId: accountId, folderPath: folder, pacingDelay: { 0 }) }
        }
        func awaitDrain() async { if kind == .inbox { await inbox.awaitDrain() } else { await older.awaitDrain() } }
        func stop() async { await inbox.cancelAllInFlight(); await older.cancelAllInFlight() }
    }

    private static let deadline: Duration = .seconds(8)

    private func withOpenGate(_ body: () async throws -> Void) async throws {
        SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 1) }
        defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
        NetworkMonitor.setConnectedForTesting(true)
        try await DownloadGateHarness.withPath(DownloadGateHarness.unmeteredWiFi, wifiOnly: true) { try await body() }
    }

    /// Runs the wait, bounded; true when it ended by itself.
    private func waitEnds(_ subject: Subject) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await subject.awaitDrain(); return !Task.isCancelled }
            group.addTask { try? await Task.sleep(for: Self.deadline); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// What a real connect does once the provider is live.
    private func handOff(_ accountId: String) async {
        var connected = Account(emailAddress: "a@example.com", displayName: "A", provider: .gmail)
        connected.id = accountId
        await AccountManager.shared.liveProviderConnected(connected)
    }

    private func fetched(_ provider: MockEmailProvider) async -> Bool {
        let end = ContinuousClock.now.advanced(by: Self.deadline)
        while ContinuousClock.now < end {
            if await provider.callLog.contains(where: { $0.hasPrefix("fetchMessage") }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test("The wait ends when only emails of an account without a connection are left", arguments: Kind.allCases)
    func waitEndsWithOnlyStuckEmails(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        try await withOpenGate {
            await subject.enqueue("stuck1174-\(kind)", ["1", "2"])
            #expect(await waitEnds(subject), "the wait never ends")
        }
        await subject.stop()
    }

    @Test("Another account's email behind more than a batch of stuck ones downloads with no further event", arguments: Kind.allCases)
    func stuckEmailsHoldNobodyBack(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let healthy = "healthy1174-\(kind)"
        try await withOpenGate {
            await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: provider) {
                await subject.enqueue("stuck1174-\(kind)", (1...(SyncConfig.backfillBodyDispatchBatch * 2)).map(String.init))
                await subject.enqueue(healthy, ["7"])
                #expect(await fetched(provider), "the healthy account's email waits behind the stuck ones")
            }
        }
        await subject.stop()
    }

    /// The start-up order that left a healthy account's email waiting: the app's own queue is filled from the
    /// database and looks before the account's connection exists. The connection is the only later event.
    @Test("An email loaded and looked at before its account's connection exists downloads once the account is connected", arguments: Kind.allCases)
    func refillBeforeTheConnection(kind: Kind) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let subject = Subject(kind: kind, shared: true)
        await subject.empty()
        let account = "starting1174-\(kind)"
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: account, path: subject.folder, role: kind == .inbox ? .inbox : .archive, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: account, path: subject.folder, uids: [7], pool: pool)
        try await pool.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = ?", arguments: [kind == .inbox]) }
        let provider = MockEmailProvider()
        try await withOpenGate {
            await subject.refill()
            try #require(await subject.waiting() == 1, "precondition: the refill loaded the email")
            // Longer than the queue's debounce: its look finds no connection.
            try await Task.sleep(for: .milliseconds(600))
            #expect(await subject.waiting() == 1, "the email keeps its place")
            await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                await handOff(account)
                #expect(await fetched(provider), "nothing looks at the email again once the account is connected")
            }
        }
        await subject.empty()
    }

    @Test("Only an email whose account has a connection counts as a download left", arguments: Kind.allCases)
    func downloadsLeft(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        await subject.suppressDispatch()
        let healthy = "counted1174-\(kind)"
        #expect(!(await subject.downloadsLeft()))
        await subject.enqueue("stuck1174-\(kind)", ["1"])
        #expect(!(await subject.downloadsLeft()), "a stuck email is not waited for")
        await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: MockEmailProvider()) {
            await subject.enqueue(healthy, ["7"])
            #expect(await subject.downloadsLeft(), "a healthy account's email is")
        }
    }

    @Test("A running download counts as one left when nothing else waits", arguments: Kind.allCases)
    func runningDownloadIsLeft(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let release = OneShotGate()
        await provider.setFetchMessageHook { await release.wait() }
        let account = "running1174-\(kind)"
        try await withOpenGate {
            await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                await subject.enqueue(account, ["7"])
                #expect(await fetched(provider), "precondition: the download runs")
            }
            // The account is gone; its download still runs.
            #expect(await subject.downloadsLeft())
            release.open()
        }
        await subject.stop()
    }

    @Test("Stuck emails do not stop the next emails from being loaded when the last download ends", arguments: Kind.allCases)
    func refillWithStuckEmailsLeft(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        await subject.suppressDispatch()
        let reads = Mutex(0)
        await subject.onRefillRead { reads.withLock { $0 += 1 } }
        let healthy = "refill1174-\(kind)"
        await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: MockEmailProvider()) {
            await subject.enqueue("stuck1174-\(kind)", ["1"])
            await subject.startBatch(healthy)
            await subject.endBatch(healthy)
            #expect(reads.withLock { $0 } == 1, "only a stuck email is left: the next emails are loaded")
            await subject.enqueue(healthy, ["7"])
            await subject.startBatch(healthy)
            await subject.endBatch(healthy)
            #expect(reads.withLock { $0 } == 1, "control: a healthy account's email still waits, nothing is loaded yet")
        }
    }

    /// The load may bring only more emails of the same stuck account. They wait like the others: nothing
    /// looks again or loads again until something new happens.
    @Test("A load that brings only stuck emails is not repeated until the next event", arguments: Kind.allCases)
    func refillOfOnlyStuckEmailsRunsOnce(kind: Kind) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let subject = Subject(kind: kind)
        let stuck = "spin1174-\(kind)", healthy = "spinhealthy1174-\(kind)"
        _ = try FolderEpochTestFixture.makeAccount(id: stuck, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: stuck, path: subject.folder, role: kind == .inbox ? .inbox : .archive, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: stuck, path: subject.folder, uids: [1, 2, 3], pool: pool)
        try await pool.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = ?", arguments: [kind == .inbox]) }
        let reads = Mutex(0)
        await subject.onRefillRead { reads.withLock { $0 += 1 } }
        try await withOpenGate {
            try await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: MockEmailProvider()) {
                for event in 1...2 {
                    await subject.startBatch(healthy)
                    await subject.endBatch(healthy)
                    #expect(await subject.waiting() == 3, "the load brought the stuck emails")
                    // Several times the queue's debounce.
                    try await Task.sleep(for: .seconds(1))
                    #expect(reads.withLock { $0 } == event, "one load per ended download, none by itself")
                }
            }
        }
        await subject.stop()
    }

    /// A stop of every download (`cancelAllInFlight`) that lands at any moment while the last download ends:
    /// the count of running downloads ends at zero, never below it.
    @Test("A stop while the last download ends leaves the list idle", arguments: Kind.allCases)
    func stopWhileTheLastDownloadEnds(kind: Kind) async throws {
        let healthy = "stopped1174-\(kind)"
        try await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: MockEmailProvider()) {
            for _ in 0..<500 {
                let subject = Subject(kind: kind)
                await subject.suppressDispatch()
                await subject.enqueue(healthy, ["7"])
                await subject.startBatch(healthy)
                let end = Task { await subject.endBatch(healthy) }
                for _ in 0..<Int.random(in: 0...12) { await Task.yield() }
                end.cancel()
                await subject.stop()
                await end.value
                let busy = await subject.busyOnceEmpty()
                try #require(!busy, "the count of running downloads is not zero")
            }
        }
    }

    // MARK: - The background job

    /// The job also waits for these lists, which the whole test process shares. The unit-test app never loads the
    /// embedding model, so an entry an earlier test left in one of the embedding lists is never worked on, and the
    /// wait would not end (#2154).
    private static func emptyTheOtherLists() async {
        await ActiveAIQueue.shared.clearForTesting()
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillMemoryEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillAIQueue.shared.cancelAllInFlight()
    }

    /// The job's wait on the app's own queues.
    @Test("With only stuck emails in both lists the job goes on, asks for no next job, and Fast Sync lets the screen sleep")
    func jobGoesOnPastStuckEmails() async throws {
        let inbox = Subject(kind: .inbox, shared: true), older = Subject(kind: .older, shared: true)
        // What an earlier test can leave behind.
        await BackfillMemoryEmbeddingQueue.shared.enqueue(chatHistoryId: "left-by-another-test")
        await Self.emptyTheOtherLists()
        for subject in [inbox, older] { await subject.empty() }
        try await withOpenGate {
            for subject in [inbox, older] { await subject.enqueue("stuck1174-job", ["1"]) }
            let ended = Mutex(false)
            let job = Task { await SyncScheduler.drainAllQueues(afterSync: Task {}); ended.withLock { $0 = !Task.isCancelled } }
            let end = ContinuousClock.now.advanced(by: Self.deadline)
            while !ended.withLock({ $0 }), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(100)) }
            #expect(ended.withLock { $0 }, "the job's later steps are never reached")
            job.cancel()
            #expect(!(await SyncScheduler.inboxWorkLeft()), "a stuck email asks for the job again and again")
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            await ActiveAIQueue.shared.enqueue(headerId: "stuck1174-job:INBOX:11", accountId: "stuck1174-job", windowExempt: true)
            #expect(await SyncScheduler.inboxWorkLeft(), "control: AI work left beside the stuck email does")
            await ActiveAIQueue.shared.clearForTesting()
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
            let poll = await FastSyncView.pollKeepAwakeInputs(accounts: [], engine: SyncEngine())
            #expect(poll.activeBodyIdle && poll.backfillBodyIdle)
            for subject in [inbox, older] { #expect(await subject.waiting() == 1, "the stuck email stays in the list") }

            let healthy = "healthy1174-job"
            await inbox.inbox.setDispatchSuppressedForTesting(true)
            await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: MockEmailProvider()) {
                await inbox.enqueue(healthy, ["7"])
                #expect(await SyncScheduler.inboxWorkLeft(), "control: a healthy account's email does")
            }
            await inbox.inbox.setDispatchSuppressedForTesting(false)
        }
        for subject in [inbox, older] { await subject.empty() }
    }

    /// The tests here call the wait and the question themselves, so only the source shows that the job runs them.
    @Test("Production waits through the shared wait in the job's full sync, and asks the shared question before each request for a next job")
    func productionUsesTheSharedWaitAndQuestion() {
        let scheduler = SyncEngineMaintenanceTests.productionCodeLines().filter { $0.file == "SyncScheduler.swift" }.map(\.code)
        /// The function each ask for the work left is in.
        let askers = scheduler.indices.filter { scheduler[$0] == "let workLeft = await Self.inboxWorkLeft()" }.map { ask in
            let opening = scheduler[..<ask].last { $0.contains("func ") } ?? "(none)"
            return String(opening[(opening.range(of: "func ")?.upperBound ?? opening.startIndex)...].prefix { $0 != "(" })
        }
        #expect(askers == ["backgroundPoll", "backgroundProcessingHasWork"])
        let full = scheduler.firstIndex(of: "case .full:"), wait = scheduler.firstIndex(of: "await Self.drainAllQueues(afterSync: syncTask)")
        let backfill = scheduler.firstIndex(of: "await Self.runBackgroundBackfill(")
        let inTheFullSync: Bool = {
            guard let full, let wait, let backfill else { return false }
            return full < wait && wait < backfill
        }()
        #expect(inTheFullSync, "in the job's branch, before its later steps")
        let answers = scheduler.filter { $0.contains("workLeft") }
        #expect(answers == [
            "let workLeft = await Self.inboxWorkLeft()", "if anyChanges || workLeft {",
            "let workLeft = await Self.inboxWorkLeft()", "return workLeft || staleShards",
        ], "each answer decides its request: \(answers)")
    }

    /// An account that connects only while the job's sync runs: its email downloads while that sync still
    /// runs, however long, and the job then waits for the download.
    @Test("The lists do not wait for the job's sync, and the job waits for an account that connects during it", arguments: Kind.allCases)
    func jobWaitsForAnAccountThatConnectsDuringItsSync(kind: Kind) async throws {
        let subject = Subject(kind: kind, shared: true)
        await Self.emptyTheOtherLists()
        await subject.empty()
        let provider = MockEmailProvider()
        let releaseSync = OneShotGate(), releaseFetch = OneShotGate()
        await provider.setFetchMessageHook { await releaseFetch.wait() }
        let account = "late1174-\(kind)"
        let ended = Mutex(false)
        try await withOpenGate {
            await subject.enqueue(account, ["7"])
            let sync = Task { await releaseSync.wait() }
            let job = Task { await SyncScheduler.drainAllQueues(afterSync: sync); ended.withLock { $0 = true } }
            try await Task.sleep(for: .milliseconds(600))
            try await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                await handOff(account)
                #expect(await fetched(provider), "the download starts while the sync still runs")
                releaseSync.open()
                try await Task.sleep(for: .seconds(1))
                #expect(!ended.withLock { $0 }, "the job went on while a healthy account's email was downloading")
            }
            releaseFetch.open()
            job.cancel()
            await job.value
        }
        await subject.empty()
    }

    @Test("Control: a connected account's email downloads", arguments: Kind.allCases)
    func connectedAccountDownloads(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let account = "control1174-\(kind)"
        try await withOpenGate {
            await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                await subject.enqueue(account, ["7"])
                #expect(await fetched(provider))
            }
        }
        await subject.stop()
    }
}
