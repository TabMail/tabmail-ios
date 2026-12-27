/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The app's own two email queues, search model, main database and search index. Only the index's file cannot be
/// written: SQLite itself refuses, as it does on a full disk or with a read-only file.
@Suite("An email is marked as having its search data only once that is stored", .serialized, .processGlobalState)
struct SearchDataStoredBeforeMarkedTests {
    enum Queue: String, CaseIterable, Sendable { case newMail, olderMail }
    enum Fault: String, CaseIterable, Sendable { case full, readOnly }
    enum Leave: String, CaseIterable, Sendable { case awayUntilTheQueueRests, backAtOnce }
    enum Missing: String, CaseIterable, Sendable { case oneEmail, theTable }

    private static let account = "search-data-stored"
    /// More than two batches, so a queue that went on after a refused write would show.
    private static let emails = SyncConfig.embeddingBatchSize * 2 + 20

    private static var indexFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tabmail_fts", isDirectory: true)
    }

    private static func setWritable(_ writable: Bool) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: indexFolder.path) {
            try FileManager.default.setAttributes(
                [.posixPermissions: writable ? 0o644 : 0o444], ofItemAtPath: indexFolder.appendingPathComponent(name).path)
        }
    }

    /// The connections of the app's own index, for SQLite's page limit and a count.
    private static func indexPool() throws -> DatabasePool {
        let value = try #require(Mirror(reflecting: SearchIndex.shared).children.first { $0.label == "dbPool" }?.value)
        return try #require(value as? DatabasePool)
    }

    private static func vectors() async throws -> Int {
        try await indexPool().read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM messages_vec") ?? -1 }
    }

    private static func marked(_ pool: DatabasePool) async throws -> Int {
        try await pool.read { try MessageHeader.filter(Column("embeddingComplete") == true).fetchCount($0) }
    }

    /// Emails that are downloaded and in the index with their text, without their search data; `withoutText` has none there.
    private static func seed(_ numbers: ClosedRange<Int>, withoutText: Int? = nil, _ pool: DatabasePool) async throws -> [String] {
        let headers = numbers.map { n -> MessageHeader in
            var header = MessageHeader(
                messageId: "\(n)", subject: "Plan \(n)", from: "Sam", fromAddress: "sam@example.com", to: "recipient@example.com",
                date: Date().addingTimeInterval(-Double(n) * 60), snippet: "", folderId: "\(account):INBOX", accountId: account,
                folderPath: "INBOX", isInInbox: true)
            header.bodyComplete = true
            return header
        }
        try await pool.write { db in for header in headers { try header.insert(db) } }
        let inserted = try await SearchIndex.shared.indexHeaders(headers.map {
            FTSHeaderRecord(contentKey: ContentKey(rawValue: $0.id), headerId: $0.id, messageId: $0.messageId, subject: $0.subject,
                            from: $0.from, to: $0.to, dateMs: Int64($0.date.timeIntervalSince1970 * 1000), folderId: $0.folderId)
        })
        let withText = headers.filter { $0.messageId != withoutText.map(String.init) }
        let written = try await SearchIndex.shared.updateBodies(withText.map {
            (contentKey: ContentKey(rawValue: $0.id), body: "The \($0.subject) is ready.")
        })
        try #require(inserted == headers.count && written.count == withText.count, "control")
        return headers.map(\.id)
    }

    /// Waits until both queues have had nothing to do for a second.
    private static func waitUntilIdle(atMost seconds: Double = 25) async throws -> Bool {
        let from = ContinuousClock.now
        var quietSince: ContinuousClock.Instant?
        while ContinuousClock.now - from < .seconds(seconds) {
            let older = await BackfillEmbeddingQueue.shared._testQueueDepth()
            let idle = await ActiveEmbeddingQueue.shared.isIdle && older == 0
            if !idle { quietSince = nil } else if quietSince == nil { quietSince = .now }
            if let quietSince, ContinuousClock.now - quietSince > .seconds(1) { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private static func emptyQueues() async {
        await ActiveEmbeddingQueue.shared.cancelAllInFlight()
        await BackfillEmbeddingQueue.shared.cancelAllInFlight()
    }

    /// The app's database and index as the test finds them, both new, with `emails` waiting for their search data (the
    /// second newest has no text). `body` gets the emails' ids; what it changes is put back.
    private static func withEmails(_ body: (_ pool: DatabasePool, _ ids: [String]) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB(suspends: true)
        await emptyQueues()
        // An index of its own; the one of the test app comes back at the end.
        let kept = indexFolder.deletingLastPathComponent().appendingPathComponent("kept-\(UUID().uuidString)")
        await SearchIndex.shared.closeForNuke()
        let hadIndex = FileManager.default.fileExists(atPath: indexFolder.path)
        if hadIndex { try FileManager.default.moveItem(at: indexFolder, to: kept) }
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = true }
        let result: Result<Void, any Error>
        do {
            try await SearchIndex.shared.initialize()
            _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
            let ids = try await seed(1...emails, withoutText: 2, pool)
            EmbeddingService.initialize()
            try #require(EmbeddingService.shared != nil, "control: the model loads here")
            result = .success(try await body(pool, ids))
        } catch { result = .failure(error) }
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = false }
        await emptyQueues()
        EmbeddingService._testUnload()
        await SearchIndex.shared.closeForNuke()
        try? FileManager.default.removeItem(at: indexFolder)
        if hadIndex { try FileManager.default.moveItem(at: kept, to: indexFolder) }
        try await SearchIndex.shared.initialize()
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        try result.get()
    }

    private static func start(_ queue: Queue, _ ids: [String]) async {
        switch queue {
        case .newMail: await ActiveEmbeddingQueue.shared.enqueueBatch(ids)
        case .olderMail: await BackfillEmbeddingQueue.shared.repopulateFromDatabase()
        }
    }

    @Test("search data that could not be stored leaves the email waiting, the queue ends, and the email gets it once the index can be written",
          .timeLimit(.minutes(3)), arguments: Queue.allCases, Fault.allCases)
    func onlyWhatIsStoredIsMarked(queue: Queue, fault: Fault) async throws {
        try await Self.withEmails { pool, ids in try await check(queue, fault, pool, ids) }
    }

    @Test("an email whose search data the app was storing when it left stays waiting, and the return to the app stores it",
          .timeLimit(.minutes(3)), arguments: Queue.allCases, Leave.allCases)
    func leavingTheAppDuringTheWrite(queue: Queue, leave: Leave) async throws {
        try await Self.withEmails { pool, ids in
            // iOS freezes the app in the middle of the batch's write: at the look-up that follows the first insert. (An insert
            // cut short would end the transaction by itself, with no ROLLBACK to see.)
            let inserted = Mutex(false)
            let left = Mutex(false)
            try await Self.indexPool().write { db in
                db.trace(options: .statement) { event in
                    let sql = event.description
                    if sql.hasPrefix("INSERT INTO messages_vec") {
                        inserted.withLock { $0 = true }
                    } else if sql.hasPrefix("SELECT rowid FROM message_ids"), inserted.withLock({ $0 }),
                              left.withLock({ let first = !$0; $0 = true; return first }) {
                        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
                    } else if sql.hasPrefix("ROLLBACK"), leave == .backAtOnce {
                        // Back in front before the refused batch goes on.
                        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
                    }
                }
            }
            await Self.start(queue, ids)
            if leave == .awayUntilTheQueueRests {
                _ = try await Self.waitUntilIdle(atMost: 5)
                try #require(DatabaseSuspension.isSuspended, "control")
                let marked = try await Self.marked(pool)
                let stored = try await Self.vectors()
                #expect(marked == 0)
                #expect(stored == 0, "control")
                NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
            } else {
                let rested = try await Self.waitUntilIdle()
                #expect(rested)
                try #require(!DatabaseSuspension.isSuspended, "control: the app is back")
                // The emails the refused batch held; one of them has no text.
                let marked = try await Self.marked(pool)
                let stored = try await Self.vectors()
                #expect(marked - stored <= 1, "\(marked) marked, \(stored) stored")
            }
            try #require(left.withLock { $0 }, "control: the app left during a write")
            // What a return to the app does for these queues (`SyncScheduler.syncStartup(inboxOnly: false)`).
            await SyncScheduler.cancelAllInFlightQueues(inboxOnly: false)
            await BackfillEmbeddingQueue.shared.repopulateFromDatabase()
            let rested = try await Self.waitUntilIdle()
            #expect(rested)
            let marked = try await Self.marked(pool)
            let stored = try await Self.vectors()
            #expect(marked == Self.emails)
            #expect(stored == Self.emails - 1, "every email with text")
        }
    }

    @Test("an email that has left the index before the write, or an index without the table, does not keep the queue going",
          .timeLimit(.minutes(3)), arguments: Queue.allCases, Missing.allCases)
    func whatTheIndexSkipsEndsTheQueue(queue: Queue, missing: Missing) async throws {
        try await Self.withEmails { pool, ids in
            try await Self.indexPool().write { db in
                switch missing {
                case .oneEmail:
                    // Only the writing connection sees this table: the text is read, then the email is not there.
                    try db.execute(sql: "CREATE TEMP TABLE message_ids AS SELECT rowid AS rowid, headerId FROM main.message_ids WHERE headerId <> ?",
                                   arguments: [ids[0]])
                case .theTable:
                    try db.execute(sql: "DROP TABLE messages_vec")
                }
            }
            await Self.start(queue, ids)
            let rested = try await Self.waitUntilIdle()
            #expect(rested, "the queue takes the same emails again and again")
            let marked = try await Self.marked(pool)
            #expect(marked == Self.emails)
            if missing == .oneEmail {
                let stored = try await Self.vectors()
                #expect(stored == Self.emails - 2, "all but the missing one and the one without text")
            }
        }
    }

    private func check(_ queue: Queue, _ fault: Fault, _ pool: DatabasePool, _ ids: [String]) async throws {
        let writes = Mutex(0)
        switch fault {
        case .full:
            // SQLite answers SQLITE_FULL once the file would need another page.
            try await Self.indexPool().write { db in
                let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                try db.execute(sql: "PRAGMA max_page_count = \(pages)")
                db.trace(options: .statement) { event in
                    if event.description.hasPrefix("INSERT INTO messages_vec") { writes.withLock { $0 += 1 } }
                }
            }
        case .readOnly:
            await SearchIndex.shared.closeForNuke()
            try Self.setWritable(false)
            await #expect(throws: (any Error).self, "control: the index cannot be opened") { try await SearchIndex.shared.initialize() }
        }
        var refusal: (any Error)?
        do {
            try await SearchIndex.shared.storeEmbeddings(
                [(contentKey: ContentKey(rawValue: ids[0]), embedding: [Float](repeating: 0.1, count: SearchConfig.embeddingDims))])
        } catch { refusal = error }
        #expect(refusal != nil, "storing in an index that takes no write says so")
        writes.withLock { $0 = 0 }

        await Self.start(queue, ids)
        let ended = try await Self.waitUntilIdle()
        #expect(ended, "the queue goes on although the index cannot be written")
        let markedWithout = try await Self.marked(pool)
        #expect(markedWithout == 0, "marked without their search data")
        // As the background job does; it would wait until iOS ends it.
        if queue == .olderMail { await BackfillEmbeddingQueue.shared.awaitDrain() }

        switch fault {
        case .full:
            let stored = try await Self.vectors()
            #expect(stored == 0, "control")
            #expect(writes.withLock { $0 } == 1, "the queue stops at the first refused write")
            try await Self.indexPool().write { try $0.execute(sql: "PRAGMA max_page_count = 1073741823") }
        case .readOnly:
            await SearchIndex.shared.closeForNuke()
            try Self.setWritable(true)
            try await SearchIndex.shared.initialize()
        }
        // As the app does next: a new email arrives, or the app comes back to the front.
        let next = Self.emails + 1
        await Self.start(queue, try await Self.seed(next...next, pool))
        let endedAfter = try await Self.waitUntilIdle()
        #expect(endedAfter)
        let markedAfter = try await Self.marked(pool)
        let storedAfter = try await Self.vectors()
        // The refused batch had finished the email without text; a refill takes it again after `recentlyCompletedTTLSeconds`,
        // so it may or may not be marked by now.
        let least = fault == .full ? next - 1 : next
        #expect(markedAfter >= least)
        #expect(storedAfter == next - 1, "every email with text")
    }
}
