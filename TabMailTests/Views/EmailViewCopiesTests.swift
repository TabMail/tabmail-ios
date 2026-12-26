/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The email screen reads and unreads an email's copies with it (ios#1772, ADR-IOS-114).
///
/// One email sent to two of the user's addresses arrives in the inbox twice: two rows under one
/// Message-ID, which the email screen shows once (the thread leaves the second out as a copy,
/// `MessageDetailViewModel.threadCopies`). THE SYSTEM PROPERTY pinned here: every email the screen
/// shows is in one read state on all its copies the thread loaded, after the open, after the
/// screen's Read/Unread, and after a thread card's toggle, in both directions. Another email of the
/// thread is not touched by an email's toggle. Each copy is changed by its own row.
///
/// `.serialized`, `.processGlobalState`: the cases install the shared `AppDatabase` and read the
/// rows the shared write queue writes.
@Suite("The email screen reads an email's copies with it", .serialized, .processGlobalState)
@MainActor
struct EmailViewCopiesTests {
    private static let accountId = "acc-email-view-copies"

    /// The thread: an earlier email and the newest, a reply to it, each delivered twice to the inbox.
    private struct Thread {
        let earlier: MessageHeader
        let earlierCopy: MessageHeader
        let newest: MessageHeader
        let newestCopy: MessageHeader
        var all: [MessageHeader] { [earlier, earlierCopy, newest, newestCopy] }
    }

    private static func header(_ uid: String, rfc: String, inReplyTo: String?, secondsAgo: Double) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Launch plan", from: "Sam", fromAddress: "sam@example.com",
            to: "team@example.com", date: Date().addingTimeInterval(-secondsAgo), snippet: "Note \(uid)",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: "INBOX"),
            accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc
        header.inReplyTo = inReplyTo
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = false
        return header
    }

    private static func insertThread(pool: DatabasePool) throws -> Thread {
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .gmail, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Archive", .archive), ("Trash", .trash)] {
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: role, pool: pool)
        }
        let earlierRfc = "<copies-earlier@example.com>"
        let newestRfc = "<copies-newest@example.com>"
        // Each copy one second older than its email only so that the screen shows the first.
        let thread = Thread(
            earlier: header("101", rfc: earlierRfc, inReplyTo: nil, secondsAgo: 1800),
            earlierCopy: header("102", rfc: earlierRfc, inReplyTo: nil, secondsAgo: 1801),
            newest: header("103", rfc: newestRfc, inReplyTo: earlierRfc, secondsAgo: 600),
            newestCopy: header("104", rfc: newestRfc, inReplyTo: earlierRfc, secondsAgo: 601))
        try pool.write { db in
            for row in thread.all {
                try row.insert(db)
                try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Note</p>").insert(db)
            }
        }
        return thread
    }

    private static func readStates(_ rows: [MessageHeader]) async throws -> [String: Bool] {
        let ids = rows.map(\.id)
        return try await AppDatabase.dbPool.read { db in
            Dictionary(uniqueKeysWithValues: try MessageHeader.filter(keys: ids).fetchAll(db).map { ($0.id, $0.isRead) })
        }
    }

    private struct TimedOut: Error { let what: String }

    private static func waitUntil(_ what: String, seconds: Double = 5, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(try await condition()) {
            guard Date() < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func withThread(_ body: @MainActor (Thread, DatabasePool) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let thread = try Self.insertThread(pool: pool)
        try await body(thread, pool)
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    /// The email screen's view model on `opened`, with its thread loaded.
    private static func openedViewModel(_ opened: MessageHeader, pool: DatabasePool) async throws -> MessageDetailViewModel {
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        vm._testSeedMessage(opened)
        vm.reloadThread()
        try await waitUntil("the thread to load") { vm.hasLoadedThread && vm.displayTurnIsIdleForTesting }
        return vm
    }

    @Test("Opening the email screen reads the opened email's copy, and only the opened email's")
    func openReadsTheOpenedEmailsCopy() async throws {
        try await withThread { thread, _ in
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = UIHostingController(rootView: NavigationStack {
                MessageDetailView(messageId: thread.newest.id)
            }.environment(NavigationStore()))
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let newestPair = [thread.newest, thread.newestCopy]
            // The open's own read is the control; then the copy's, which waits for the thread.
            try await Self.waitUntil("the open to read the opened email", seconds: 9) {
                await AccountManager.shared.awaitWriteQueueDrain()
                return try await Self.readStates([thread.newest])[thread.newest.id] == true
            }
            try? await Self.waitUntil("the open to read the opened email's copy", seconds: 4) {
                await AccountManager.shared.awaitWriteQueueDrain()
                return try await Self.readStates(newestPair).values.allSatisfy { $0 }
            }
            let states = try await Self.readStates(thread.all)
            #expect(states[thread.newestCopy.id] == true, "the opened email's copy is read with it")
            #expect(states[thread.earlier.id] == states[thread.earlierCopy.id],
                    "the earlier email and its copy stay in one state")
        }
    }

    @Test("The email screen's Read and Unread set the opened email's copy with it")
    func screenToggleSetsTheCopy() async throws {
        try await withThread { thread, pool in
            let vm = try await Self.openedViewModel(thread.newest, pool: pool)
            let copies = vm.threadCopies.map(\.id)
            #expect(Set(copies) == [thread.newestCopy.id, thread.earlierCopy.id],
                    "precondition: the thread leaves both second rows out as copies")
            vm.toggleRead()
            await AccountManager.shared.awaitWriteQueueDrain()
            let read = try await Self.readStates(thread.all)
            #expect(read[thread.newest.id] == true)
            #expect(read[thread.newestCopy.id] == true, "Read takes the opened email's copy")
            #expect(read[thread.earlier.id] == false && read[thread.earlierCopy.id] == false,
                    "another email of the thread is not touched")
            vm.toggleRead()
            await AccountManager.shared.awaitWriteQueueDrain()
            let unread = try await Self.readStates([thread.newest, thread.newestCopy])
            #expect(unread[thread.newest.id] == false)
            #expect(unread[thread.newestCopy.id] == false, "Unread takes the copy too")
            vm.toggleRead()
            await AccountManager.shared.awaitWriteQueueDrain()
            let again = try await Self.readStates([thread.newest, thread.newestCopy])
            #expect(again[thread.newest.id] == true)
            #expect(again[thread.newestCopy.id] == true, "a later Read takes the copy again")
        }
    }

    @Test("A thread card's toggle sets its email's copy with it")
    func cardToggleSetsTheCopy() async throws {
        try await withThread { thread, pool in
            let vm = try await Self.openedViewModel(thread.newest, pool: pool)
            let card = vm.threadMessages.first { $0.id == thread.earlier.id }
            let shown = try #require(card, "precondition: the earlier email is a card")
            vm.toggleReadForThread(shown)
            await AccountManager.shared.awaitWriteQueueDrain()
            let read = try await Self.readStates(thread.all)
            #expect(read[thread.earlier.id] == true)
            #expect(read[thread.earlierCopy.id] == true, "the card's Read takes its email's copy")
            #expect(read[thread.newest.id] == false && read[thread.newestCopy.id] == false,
                    "the opened email is not touched by another card's toggle")
            let readCard = try #require(vm.threadMessages.first { $0.id == thread.earlier.id })
            vm.toggleReadForThread(readCard)
            await AccountManager.shared.awaitWriteQueueDrain()
            let unread = try await Self.readStates([thread.earlier, thread.earlierCopy])
            #expect(unread[thread.earlier.id] == false)
            #expect(unread[thread.earlierCopy.id] == false, "the card's Unread takes the copy too")
            vm.toggleReadForThread(try #require(vm.threadMessages.first { $0.id == thread.earlier.id }))
            await AccountManager.shared.awaitWriteQueueDrain()
            let again = try await Self.readStates([thread.earlier, thread.earlierCopy])
            #expect(again[thread.earlier.id] == true)
            #expect(again[thread.earlierCopy.id] == true, "the card's later Read takes the copy again")
        }
    }

    @Test("An email without a Message-ID that the user set to Unread is left alone by the screen's own mark; another is read",
          arguments: [nil, ""] as [String?])
    func emailWithoutMessageIDStaysUnread(storedMessageId: String?) async throws {
        try await withThread { thread, pool in
            let rows = [("105", 500.0), ("106", 400.0)].map { uid, secondsAgo in
                var row = Self.header(uid, rfc: "", inReplyTo: thread.newest.rfc822MessageId, secondsAgo: secondsAgo)
                row.rfc822MessageId = storedMessageId
                return row
            }
            try await pool.write { db in for row in rows { try row.insert(db) } }
            let vm = try await Self.openedViewModel(thread.newest, pool: pool)
            let tapped = rows[0].id
            for _ in 0..<2 {
                vm.toggleReadForThread(try #require(vm.threadMessages.first { $0.id == tapped }, "the email is a card"))
            }
            let shown = vm.threadMessages.filter { $0.rfc822MessageId == storedMessageId && !$0.isRead }
            try #require(Set(shown.map(\.id)) == Set(rows.map(\.id)), "control: both are shown, unread")
            for row in shown { vm.markReadAsShown(row) }
            await AccountManager.shared.awaitWriteQueueDrain()
            let states = try await Self.readStates(rows)
            #expect(states[tapped] == false, "the user's Unread stays")
            #expect(states[rows[1].id] == true, "an email the user left alone is read")
        }
    }
}
