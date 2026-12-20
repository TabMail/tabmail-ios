/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// A tag tap's archive or delete marks an unread email read whether it is shown as a single
/// row or as a child of an expanded thread (`InboxViewModel.readThenLeaveThread`), and the
/// child still leaves its thread. The read is the durable one: it reaches the database.
@Suite("Inbox tag tap marks the email read", .serialized, .processGlobalState)
@MainActor
struct InboxTagTapReadTests {

    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTestDB() throws -> (pool: DatabasePool, folder: Folder, dir: URL, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current
            current = appDb
            return prev
        }
        let folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            acc.id = "acc1"
            try acc.insert(db)
            try folder.insert(db)
        }
        return (pool, folder, dir, previous)
    }

    /// Unread messages in one folder; a shared `threadId` makes them one thread.
    private func insertUnread(_ pool: DatabasePool, messageIds: [String], threadId: String?, folderId: String) throws -> [String] {
        var ids: [String] = []
        for (n, messageId) in messageIds.enumerated() {
            var header = MessageHeader(
                messageId: messageId, subject: "Subject", from: "sender@example.com",
                fromAddress: "sender@example.com", to: "test@example.com",
                date: baseDate.addingTimeInterval(Double(n) * 60), snippet: "Snippet",
                folderId: folderId, accountId: "acc1", folderPath: "INBOX", isInInbox: true
            )
            header.computedThreadId = threadId ?? "solo-\(messageId)"
            header.headerComplete = true
            header.isRead = false
            try pool.writeWithoutTransaction { db in try header.insert(db) }
            ids.append(header.id)
        }
        return ids
    }

    private func clearOverlay() {
        let snapshot = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(snapshot.keys))
    }

    private func storedIsRead(_ pool: DatabasePool, _ id: String) throws -> Bool? {
        try pool.read { db in try MessageHeader.fetchOne(db, key: id)?.isRead }
    }

    @Test("An expanded thread's child is marked read, and leaves its thread")
    func expandedChildIsReadAndLeavesItsThread() async throws {
        let (pool, folder, dir, previous) = try makeTestDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
            clearOverlay()
        }
        clearOverlay()
        let ids = try insertUnread(pool, messageIds: ["m1", "m2", "m3"], threadId: "thread-1", folderId: folder.id)
        let vm = InboxViewModel(folders: [folder])
        vm.start()
        vm.loadInitialPage()
        #expect(vm.displayGroups.count == 1)
        guard let group = vm.displayGroups.first else { return }
        vm.toggleThreadExpansion(group.id)
        let child = ids[0]

        vm.readThenLeaveThread(child, markRead: true, collapseThread: group.id, stamp: vm.displayStamp)

        #expect(!vm.loadedMessages.contains { $0.id == child })
        #expect(!vm.expandedThreads.contains(group.id))
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try storedIsRead(pool, child) == true, "the tap's read was dropped")
        #expect(try storedIsRead(pool, ids[1]) == false)
        #expect(try storedIsRead(pool, ids[2]) == false)
    }

    @Test("A single row is marked read and stays loaded until its move")
    func singleRowIsRead() async throws {
        let (pool, folder, dir, previous) = try makeTestDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
            clearOverlay()
        }
        clearOverlay()
        let ids = try insertUnread(pool, messageIds: ["s1"], threadId: nil, folderId: folder.id)
        let vm = InboxViewModel(folders: [folder])
        vm.start()
        vm.loadInitialPage()
        guard let id = ids.first else { return }

        vm.readThenLeaveThread(id, markRead: true, collapseThread: nil, stamp: vm.displayStamp)

        #expect(vm.loadedMessages.contains { $0.id == id })
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try storedIsRead(pool, id) == true)
    }

    @Test("Without a read asked for, an expanded child leaves its thread unread")
    func noReadAskedLeavesItUnread() async throws {
        let (pool, folder, dir, previous) = try makeTestDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
            clearOverlay()
        }
        clearOverlay()
        let ids = try insertUnread(pool, messageIds: ["n1", "n2"], threadId: "thread-2", folderId: folder.id)
        let vm = InboxViewModel(folders: [folder])
        vm.start()
        vm.loadInitialPage()
        guard let group = vm.displayGroups.first else { return }
        vm.toggleThreadExpansion(group.id)
        let child = ids[0]

        vm.readThenLeaveThread(child, markRead: false, collapseThread: group.id, stamp: vm.displayStamp)

        #expect(!vm.loadedMessages.contains { $0.id == child })
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try storedIsRead(pool, child) == false)
    }
}
