/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An email that goes from the device takes its stored content with it, its HTML and its search entry, also when
/// something fails or is cancelled right after the removal is stored (ios#1445). Nothing else cleans it up later.
@Suite("The content of a removed email goes with it", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct RemovedMailContentReleaseTests {
    typealias World = ChangeApplyTests.World

    private static func store(_ messageId: String, in w: World) async throws -> ContentKey {
        try w.insertRow(messageId, in: w.inboxId, path: "INBOX")
        let key = ContentKey(rawValue: try #require(try w.row(messageId, in: w.inboxId)).id)
        try await w.pool.write { db in
            try db.execute(
                sql: "INSERT INTO messageBody (id, htmlContent, fetchedAt) VALUES (?, ?, ?)",
                arguments: [key.rawValue, "<p>content</p>", Date().addingTimeInterval(-30 * 86_400)])
        }
        _ = try await SearchIndex.shared.indexHeaders([
            FTSHeaderRecord(
                contentKey: key, headerId: key.rawValue, messageId: messageId, subject: "apply \(messageId)",
                from: "Sender <sender@example.com>", to: "recipient@example.com", cc: "", bcc: "",
                dateMs: Int64(Date().timeIntervalSince1970 * 1000), folderId: w.inboxId)
        ])
        try await SearchIndex.shared.updateBody(contentKey: key, body: "content")
        #expect(try await left(key, in: w) == ["HTML", "search entry"], "stored to begin with")
        return key
    }

    private static func left(_ key: ContentKey, in w: World) async throws -> [String] {
        var left: [String] = []
        if try await w.pool.read({ db in try MessageBody.fetchOne(db, key: key) }) != nil { left.append("HTML") }
        if try await SearchIndex.shared.testRowidForHeader(key) != nil { left.append("search entry") }
        return left
    }

    /// The release runs on its own task: looks until nothing is left, for five seconds at most.
    private static func leftInTheEnd(_ key: ContentKey, in w: World) async throws -> [String] {
        for _ in 0..<100 {
            if try await left(key, in: w).isEmpty { return [] }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await left(key, in: w)
    }

    @Test("A change read whose write for a later folder fails", arguments: [false, true])
    func laterFolderFails(fails: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            let key = try await Self.store("gone-1", in: w)
            if fails {
                try await w.pool.write { db in
                    try db.execute(sql: """
                        CREATE TRIGGER test_failInsert BEFORE INSERT ON messageHeader
                        BEGIN SELECT RAISE(ABORT, 'test: this write fails'); END
                        """)
                }
            }
            let (inbox, archive) = (w.inboxId, w.archiveId)
            let changes: @Sendable (ChangeCursor, ChangeRequest) -> ChangeSet = { _, _ in
                ChangeSet(account: .set("200"), folderList: nil, folders: [
                    FolderChanges(folderId: inbox, status: .tracked, records: [], removals: ["gone-1"]),
                    FolderChanges(
                        folderId: archive, status: .tracked,
                        records: [ChangeRecord(header: ChangeApplyTests.info("new-1"))], removals: []),
                ])
            }
            await w.script([changes, changes])
            if fails {
                await #expect(throws: (any Error).self) { try await w.pass() }
                #expect(try w.row("gone-1", in: inbox) == nil, "the first folder's removal is stored")
                #expect(try w.row("new-1", in: archive) == nil, "the second folder's write failed")
                try await w.pool.write { db in try db.execute(sql: "DROP TRIGGER test_failInsert") }
            }
            // The next read gets the same changes again, and works.
            try await w.pass()
            #expect(try w.row("new-1", in: archive) != nil)
            #expect(try w.row("gone-1", in: inbox) == nil)

            // What the app cleans up later: old HTML. (The search index is compared with the emails
            // once per install, `SyncEngine.oneTimeFTSReconciliation`, so not again after that.)
            await SyncEngine.runEvictStaleBodies(
                dbPool: AppDatabase.backgroundPool, undoProtectedBodyIds: [], afterEachPage: {})

            #expect(try await Self.leftInTheEnd(key, in: w) == [])
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
        }
    }

    /// Cancels a task as soon as a removal of an email is stored.
    private final class CancelAfterRemoval: TransactionObserver, Sendable {
        let task = Mutex<Task<Void, Never>?>(nil)
        let removed = Mutex(false)

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            if case .delete("messageHeader") = eventKind { return true }
            return false
        }

        func databaseDidChange(with event: DatabaseEvent) { removed.withLock { $0 = true } }
        func databaseDidRollback(_ db: Database) { removed.withLock { $0 = false } }
        func databaseDidCommit(_ db: Database) {
            guard removed.withLock({ $0 }) else { return }
            task.withLock { $0?.cancel() }
        }
    }

    @Test("A removal whose caller is cancelled right after it is stored", arguments: [false, true])
    func callerCancelled(isCancelled: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            let key = try await Self.store("gone-2", in: w)
            let header = try #require(try w.row("gone-2", in: w.inboxId))
            let observer = CancelAfterRemoval()
            if isCancelled { w.pool.add(transactionObserver: observer, extent: .observerLifetime) }
            let (start, go) = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                for await _ in start { break }
                await AccountManager.shared.deleteConfirmedGoneHeader(headerId: header.id, reason: "test")
            }
            observer.task.withLock { $0 = task }
            go.yield()
            await task.value
            #expect(task.isCancelled == isCancelled)
            #expect(try w.row("gone-2", in: w.inboxId) == nil, "the removal is stored")

            #expect(try await Self.leftInTheEnd(key, in: w) == [])
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
        }
    }

    @Test("A release of several emails' content whose caller is cancelled before it starts", arguments: [false, true])
    func batchReleaseOfACancelledCaller(isCancelled: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            let keys = [try await Self.store("gone-3", in: w), try await Self.store("gone-4", in: w)]
            try await w.pool.write { db in try db.execute(sql: "DELETE FROM messageHeader") }
            let (start, go) = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                for await _ in start { break }
                #expect(Task.isCancelled == isCancelled)
                await MessageContentStore.releaseUnowned(keys, stores: [.searchIndex, .body])
            }
            if isCancelled { task.cancel() }
            go.yield()
            await task.value
            for key in keys { #expect(try await Self.left(key, in: w) == []) }
            try await SearchIndex.shared.removeMessages(contentKeys: keys)
        }
    }

    @Test("A folder that left the server's list, whose later emails cannot be removed", arguments: [false, true])
    func laterRemovalsOfAVanishedFolderFail(fails: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            // One more than one write takes, so the folder goes in two.
            let key = try await Self.store("a-first", in: w)
            let others = (1..<SyncConfig.sqlChunkSize).map { "m\($0)" } + ["z-last"]
            for id in others { try w.insertRow(id, in: w.inboxId, path: "INBOX") }
            if fails {
                try await w.pool.write { db in
                    try db.execute(sql: """
                        CREATE TRIGGER test_failDelete BEFORE DELETE ON messageHeader WHEN OLD.messageId = 'z-last'
                        BEGIN SELECT RAISE(ABORT, 'test: this write fails'); END
                        """)
                }
            }
            await SyncEngine().purgeVanishedFolders(
                [VanishedFolder(id: w.inboxId, path: "INBOX", role: .inbox)], accountId: w.accountId)
            #expect(try w.row("a-first", in: w.inboxId) == nil, "the first removals are stored")
            #expect((try w.row("z-last", in: w.inboxId) != nil) == fails, "the last removal is not, if its write failed")

            #expect(try await Self.leftInTheEnd(key, in: w) == [])
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
        }
    }

    @Test("A release whose caller is cancelled as iOS suspends the app ends, holds no lock, and leaves the content")
    func releaseEndsWhenSuspended() async throws {
        try await ChangeApplyTests.withWorld { w in
            let key = try await Self.store("left", in: w)
            try await w.pool.write { db in try db.execute(sql: "DELETE FROM messageHeader") }
            // The app's own configuration: the test world's database does not observe suspension.
            let pool = try DatabasePool(path: w.pool.path, configuration: AppDatabase.makeConfiguration())
            let release: @Sendable () async -> Void = {
                await MessageContentStore.releaseUnowned(
                    [key], stores: [.searchIndex, .body], pool: PrioritizedDatabase(pool: pool))
            }
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
            defer { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
            let task = Task { await release() }
            task.cancel()
            await task.value
            #expect(try await Self.left(key, in: w) == ["HTML", "search entry"])
            // Another connection that never waits for a lock can write.
            let other = try DatabaseQueue(path: w.pool.path)
            try await other.write { db in try db.execute(sql: "DELETE FROM messageBody WHERE id = 'none'") }
            try other.close()

            NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
            await release()
            #expect(try await Self.left(key, in: w) == [], "control: the same release works once iOS lets the app run")
            try pool.close()
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
        }
    }

    @Test("An email whose removal cannot be stored stays, with its content")
    func failedRemovalKeepsTheContent() async throws {
        try await ChangeApplyTests.withWorld { w in
            let key = try await Self.store("kept", in: w)
            let header = try #require(try w.row("kept", in: w.inboxId))
            try await w.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER test_failDelete BEFORE DELETE ON messageHeader
                    BEGIN SELECT RAISE(ABORT, 'test: this write fails'); END
                    """)
            }
            await AccountManager.shared.deleteConfirmedGoneHeader(headerId: header.id, reason: "test")
            #expect(try w.row("kept", in: w.inboxId) != nil, "the removal is not stored")
            #expect(try await Self.left(key, in: w) == ["HTML", "search entry"])
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
        }
    }
}
