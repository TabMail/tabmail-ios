/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The app's own full background job (`syncStartup(.full)`), queues, database, mail connection and search model,
/// against a local mail server. Nothing is put into a queue by hand.
@MainActor
@Suite("The background job and the search model", .serialized, .processGlobalState)
struct BackgroundJobEmbeddingWaitTests {
    enum Model: String, CaseIterable, Sendable { case loadedBefore, duringTheJob, afterTheJob, neverLoads }

    private nonisolated static func message(uid: Int, hoursAgo: Double) -> FakeIMAPServer.Message {
        let date = FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss Z", timeZone: .gmt)
            .string(from: Date().addingTimeInterval(-hoursAgo * 3_600))
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: Sam <sam@example.com>\r\nTo: Recipient <recipient@example.com>\r\n"
            + "Subject: Plan \(uid)\r\nDate: \(date)\r\nMessage-ID: <plan-\(uid)@example.com>\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n\r\nThe plan number \(uid) is ready.\r\n")
    }

    private nonisolated static func fullSync(_ account: Account, _ provider: IMAPProvider) async throws {
        let engine = await AccountManager.shared.syncEngine
        _ = try await engine.oneSyncAtATime(accountId: account.id) { try await engine.fullSync(account: account, provider: provider) }
    }

    private nonisolated static func folder(_ path: String, _ pool: DatabasePool) async throws -> Folder {
        try #require(try await pool.read { try Folder.filter(Column("path") == path).fetchOne($0) })
    }

    /// Of the older emails: downloaded, and with their search embedding.
    private nonisolated static func counts(_ folderId: String, _ pool: DatabasePool) async throws -> (bodies: Int, embedded: Int) {
        try await pool.read { db in
            (try MessageHeader.filter(Column("folderId") == folderId && Column("bodyComplete") == true).fetchCount(db),
             try MessageHeader.filter(Column("folderId") == folderId && Column("embeddingComplete") == true).fetchCount(db))
        }
    }

    @Test("the background job ends whether the search model loads before it, during it, after it or never; every email queued gets its search data once the model is there",
          .timeLimit(.minutes(2)), arguments: Model.allCases)
    func theJobEndsWithoutTheModel(model: Model) async throws {
        let older = 3
        let server = FakeIMAPServer(mailboxes: [
            "INBOX": [Self.message(uid: 1, hoursAgo: 1)], "Projects": (11..<(11 + older)).map { Self.message(uid: $0, hoursAgo: Double($0)) },
            "Archive": [], "Trash": [],
        ])
        for mailbox in ["INBOX", "Projects", "Archive", "Trash"] { server.setUidValidity(41, for: mailbox) }
        try server.start()
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        await ActiveAIQueue.shared.clearForTesting()
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillMemoryEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillAIQueue.shared.cancelAllInFlight()
        await BackfillBodyQueue.shared.emptyForTesting()
        await BackfillBodyQueue.shared.setDispatchSuppressedForTesting(true)
        EmbeddingService._testUnload()
        defer {
            EmbeddingService._testUnload()
            NetworkMonitor.setConnectedForTesting(wasConnected)
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        let accountId = "embedding-wait-\(UUID().uuidString.prefix(8))"
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        // An earlier sync stored the emails; the older ones are still to be downloaded, as after an app that was ended.
        try await Self.fullSync(account, provider)
        let projects = try await Self.folder("Projects", pool)
        _ = await AccountManager.shared.syncFolders([projects], connecting: [])
        try await Task.sleep(for: .seconds(1))
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM messageBody WHERE id IN (SELECT id FROM messageHeader WHERE folderId = ?)", arguments: [projects.id])
            try db.execute(sql: "UPDATE messageHeader SET bodyComplete = 0, embeddingComplete = 0 WHERE folderId = ?", arguments: [projects.id])
        }
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
        let before = try await Self.counts(projects.id, pool)
        let stored = try await pool.read { try MessageHeader.filter(Column("folderId") == projects.id).fetchCount($0) }
        try #require(stored == older && before.bodies == 0, "control: \(stored) stored, \(before.bodies) downloaded")
        await BackfillBodyQueue.shared.emptyForTesting()
        await BackfillBodyQueue.shared.setDispatchSuppressedForTesting(false)

        // Not signed in: the AI queue empties itself, so the job does not wait for it.
        await ActiveAIQueue.shared.clearForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        if model == .loadedBefore { EmbeddingService.initialize() }
        server.setSeededLatencyInjection(seed: 7, maxMilliseconds: 300)
        // As `handleBackgroundProcessing` does before the job's work.
        AccountManagerState.shared.fastSyncModeActive = true
        SyncEngine.backgroundProcessingJobActive.withLock { $0 = true }
        SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 = true }
        let start = ContinuousClock.now
        let ended = Mutex<Duration?>(nil)
        // As the app does once it is ready, with its own start of what waits.
        func loadModel(after delay: Double) async {
            await TabMailApp.initializeEmbeddingForTesting(
                readiness: { try? await Task.sleep(for: .seconds(delay)); return true }, initialize: { EmbeddingService.initialize() })
        }
        let load = Task {
            if model == .duringTheJob { await loadModel(after: SyncConfig.embeddingLoadGateTimeoutSeconds) }
        }
        let job = Task {
            await SyncScheduler.shared.syncStartup(inboxOnly: false, drain: .full)
            let at = ContinuousClock.now - start
            ended.withLock { $0 = at }
        }
        while ended.withLock({ $0 }) == nil, ContinuousClock.now - start < .seconds(20) { try await Task.sleep(for: .milliseconds(50)) }
        let end = ended.withLock { $0 }
        #expect(end != nil, "the job has not ended after 20 seconds")
        await load.value
        let atTheEnd = try await Self.counts(projects.id, pool)
        #expect(atTheEnd.bodies == older)
        switch model {
        case .loadedBefore, .duringTheJob:
            // The job waited for them.
            #expect(atTheEnd.embedded == older)
        case .afterTheJob, .neverLoads:
            #expect(atTheEnd.embedded == 0)
        }
        if model == .afterTheJob {
            await loadModel(after: 0)
            let from = ContinuousClock.now
            var embedded = 0
            while embedded < older, ContinuousClock.now - from < .seconds(10) {
                try await Task.sleep(for: .milliseconds(50))
                embedded = try await Self.counts(projects.id, pool).embedded
            }
            #expect(embedded == older)
        }
        job.cancel()
        await job.value
        // The job's delayed self-heal starts 5 seconds after the start.
        if ContinuousClock.now - start < .seconds(8) { try await Task.sleep(for: .seconds(8) - (ContinuousClock.now - start)) }
        AccountManagerState.shared.fastSyncModeActive = false
        SyncEngine.backgroundProcessingJobActive.withLock { $0 = false }
        SyncEngine.backgroundProcessingJobOnWiFi.withLock { $0 = nil }
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillBodyQueue.shared.emptyForTesting()
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        try? await provider.disconnect()
        server.stop()
        await ActiveAIQueue.shared.clearForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
    }

    // MARK: - The queues

    private nonisolated static func emptyQueues() async {
        await ActiveEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillMemoryEmbeddingQueue.shared.cancelAllInFlight()
    }

    /// Which of the queues have nothing left.
    private nonisolated static func idle() async -> [Bool] {
        let new = await ActiveEmbeddingQueue.shared.isIdle
        let older = await BackfillEmbeddingQueue.shared._testQueueDepth()
        let chats = await BackfillMemoryEmbeddingQueue.shared._testQueueDepth()
        return [new, older == 0, chats == 0]
    }

    @Test("what each search queue got before the model was there starts once it has loaded, new mail's too, and not before the app is ready", .timeLimit(.minutes(1)))
    func whatWaitsStartsOnceTheModelHasLoaded() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        await Self.emptyQueues()
        EmbeddingService._testUnload()
        defer {
            EmbeddingService._testUnload()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        // No such email or chat: each entry is done as soon as its queue runs.
        await ActiveEmbeddingQueue.shared.enqueue(headerId: "waiting-new")
        await BackfillEmbeddingQueue.shared.enqueue(headerId: "waiting-older")
        await BackfillMemoryEmbeddingQueue.shared.enqueue(chatHistoryId: "waiting-chat")
        try await Task.sleep(for: .seconds(1))
        let waiting = await Self.idle()
        #expect(waiting == [false, false, false])
        // Not ready: neither the model nor a queue starts.
        await TabMailApp.initializeEmbeddingForTesting(readiness: { false }, initialize: { EmbeddingService.initialize() })
        #expect(EmbeddingService.shared == nil)
        await TabMailApp.initializeEmbeddingForTesting(readiness: { true }, initialize: { EmbeddingService.initialize() })
        try #require(EmbeddingService.shared != nil, "control: the model loads here")
        let from = ContinuousClock.now
        while await Self.idle() != [true, true, true], ContinuousClock.now - from < .seconds(10) { try await Task.sleep(for: .milliseconds(50)) }
        let done = await Self.idle()
        #expect(done == [true, true, true])
        await Self.emptyQueues()
    }

    @Test("without the model the job waits for neither older mail nor chats, and what they hold stays for later", .timeLimit(.minutes(1)))
    func neitherQueueIsWaitedForWithoutTheModel() async throws {
        await Self.emptyQueues()
        EmbeddingService._testUnload()
        await BackfillEmbeddingQueue.shared.enqueue(headerId: "waiting-older")
        await BackfillMemoryEmbeddingQueue.shared.enqueue(chatHistoryId: "waiting-chat")
        let ended = Mutex<Set<String>>([])
        let waits = [
            Task { await BackfillEmbeddingQueue.shared.awaitDrain(); ended.withLock { _ = $0.insert("older mail") } },
            Task { await BackfillMemoryEmbeddingQueue.shared.awaitDrain(); ended.withLock { _ = $0.insert("chats") } },
        ]
        let from = ContinuousClock.now
        while ended.withLock({ $0.count }) < 2, ContinuousClock.now - from < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        let done = ended.withLock { $0 }
        #expect(done == ["older mail", "chats"])
        let older = await BackfillEmbeddingQueue.shared._testQueueDepth()
        let chats = await BackfillMemoryEmbeddingQueue.shared._testQueueDepth()
        #expect(older == 1 && chats == 1)
        for wait in waits { wait.cancel() }
        await Self.emptyQueues()
    }

    @Test("with the model there, the wait goes on while an entry is left, and ends when the job is cancelled", .timeLimit(.minutes(1)))
    func theWaitEndsWhenCancelled() async throws {
        await Self.emptyQueues()
        EmbeddingService.initialize()
        try #require(EmbeddingService.shared != nil, "control: the model loads here")
        // A suspended database starts nothing, so the entries stay.
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        defer {
            NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
            EmbeddingService._testUnload()
        }
        try #require(DatabaseSuspension.isSuspended, "control")
        await BackfillEmbeddingQueue.shared.enqueue(headerId: "waiting-older")
        await BackfillMemoryEmbeddingQueue.shared.enqueue(chatHistoryId: "waiting-chat")
        let ended = Mutex(0)
        let waits = [
            Task { await BackfillEmbeddingQueue.shared.awaitDrain(); ended.withLock { $0 += 1 } },
            Task { await BackfillMemoryEmbeddingQueue.shared.awaitDrain(); ended.withLock { $0 += 1 } },
        ]
        try await Task.sleep(for: .seconds(1))
        #expect(ended.withLock { $0 } == 0)
        for wait in waits { wait.cancel() }
        let from = ContinuousClock.now
        while ended.withLock({ $0 }) < 2, ContinuousClock.now - from < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(ended.withLock { $0 } == 2)
        await Self.emptyQueues()
    }
}
