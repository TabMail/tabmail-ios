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
        let group = try #require(vm.displayGroups.first, "control: the thread loaded")
        vm.toggleThreadExpansion(group.id)
        // The tag tap evicts only the header row of an expanded thread (its representative).
        let head = group.representative.id
        let others = ids.filter { $0 != head }
        #expect(others.count == 2, "control: the header row is one of the thread's members")

        vm.readThenLeaveThread(head, markRead: true, collapseThread: group.id, stamp: vm.displayStamp)

        #expect(!vm.loadedMessages.contains { $0.id == head })
        #expect(!vm.expandedThreads.contains(group.id))
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try storedIsRead(pool, head) == true, "the tap's read was dropped")
        for other in others { #expect(try storedIsRead(pool, other) == false) }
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
        let id = try #require(ids.first, "control: the row was inserted")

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
        let group = try #require(vm.displayGroups.first, "control: the thread loaded")
        vm.toggleThreadExpansion(group.id)
        let head = group.representative.id
        #expect(ids.contains(head), "control: the header row is one of the thread's members")

        vm.readThenLeaveThread(head, markRead: false, collapseThread: group.id, stamp: vm.displayStamp)

        #expect(!vm.loadedMessages.contains { $0.id == head })
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try storedIsRead(pool, head) == false)
    }

    /// The inbox source with whitespace collapsed, so the fences below survive reformatting.
    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The body of `private func <name>(`, up to the next `private func`.
    private static func body(of name: String, in source: String) throws -> String {
        let start = try #require(source.range(of: "private func \(name)("), "control: \(name) exists")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "private func ")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    @Test("The inbox's archive and delete tag taps read the row, then leave the thread, before the move")
    func tagTapsReadBeforeLeavingTheThread() throws {
        let inbox = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        let call = "viewModel.readThenLeaveThread( snapshot.id, markRead: markRead, collapseThread: expandedGroup?.id, stamp: stamp )"
        for (name, move) in [("dismissAndArchive", "viewModel.archive(snapshot.id"), ("dismissAndDelete", "viewModel.delete(snapshot.id")] {
            let body = try Self.body(of: name, in: inbox)
            let read = try #require(body.range(of: call), "\(name) reads, then leaves the thread, through the one helper")
            let moved = try #require(body.range(of: move), "control: \(name) records its move")
            #expect(read.lowerBound < moved.lowerBound, "\(name) reads before it records the move")
            #expect(!body.contains("evictAndRebuild("), "\(name) never evicts the row ahead of its read")
        }
        // The tag tap hands the expanded thread and the tap's read to both.
        for name in ["dismissAndArchive", "dismissAndDelete"] {
            #expect(inbox.contains("\(name)(snapshot, stamp: stamp, markRead: !snapshot.isRead, expandedGroup: expandedGroup)"),
                    "the tag tap passes its read and the expanded thread to \(name)")
        }
        // The swipes keep their own evict (the swipe's read runs inside its move); no other caller.
        #expect(inbox.components(separatedBy: "viewModel.evictAndRebuild(snapshot.id").count - 1 == 2,
                "only swipeAndArchive and swipeAndDelete evict directly")
    }
}
