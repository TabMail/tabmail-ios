/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The chat shows what the list grouped (#1773): two different emails the provider put in one
/// conversation (one per alias, neither naming the other) show as one row of two in the list, so
/// the chat opened on either shows both, and opening it reads both, each through its own row.
/// The case is the one seen in Spam, where the thread lookup leaves other folders' junk out.
///
/// `.serialized`, `.processGlobalState`: the test installs the shared `AppDatabase`, and the read
/// flips go through the process-wide `AccountManager`.
@Suite("The chat shows the emails the list grouped", .serialized, .processGlobalState)
struct ChatShowsGroupTests {
    private static let accountId = "acc-chat-group"
    private static let spamPath = "Spam"

    @MainActor
    private func makeEnv() throws -> (pool: DatabasePool, dir: URL, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            acc.id = Self.accountId
            try acc.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId).insert(db)
            try Folder(name: "Spam", path: Self.spamPath, role: .spam, accountId: Self.accountId).insert(db)
        }
        return (pool, dir, previous)
    }

    private func clearOverlay() {
        let snapshot = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(snapshot.keys))
    }

    @MainActor
    private func teardown(previous: AppDatabase?, pool: DatabasePool, dir: URL) {
        clearOverlay()
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
    }

    /// One unread Spam email of the provider conversation `threadId`.
    @MainActor
    private func insertSpamEmail(_ pool: DatabasePool, providerId: String, rfc: String,
                                 threadId: String, minutesAgo: Double) throws -> MessageHeader {
        var header = MessageHeader(
            messageId: providerId, subject: "Offer",
            from: "sender@example.com", fromAddress: "sender@example.com",
            to: "me@example.com", date: Date().addingTimeInterval(-minutesAgo * 60),
            snippet: "body",
            folderId: MessageIdentity.folderId(accountId: Self.accountId, folderPath: Self.spamPath),
            accountId: Self.accountId, folderPath: Self.spamPath, isInInbox: false
        )
        header.rfc822MessageId = rfc
        header.threadId = threadId
        header.computedThreadId = threadId
        header.isRead = false
        header.headerComplete = true
        let seeded = header
        try pool.writeWithoutTransaction { try seeded.insert($0) }
        return seeded
    }

    private struct TimedOut: Error { let what: String }

    @MainActor
    private func waitUntil(_ what: String, seconds: Double = 3, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(try await condition()) {
            guard Date() < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    @Test("A chat opened on one of two grouped emails that name neither each other shows both and reads both")
    func chatShowsAndReadsTheGroup() async throws {
        let (pool, dir, previous) = try makeEnv()
        defer { teardown(previous: previous, pool: pool, dir: dir) }
        let tag = UUID().uuidString
        let opened = try insertSpamEmail(pool, providerId: "one-\(tag)", rfc: "<alias-one-\(tag)@example.com>",
                                         threadId: "conversation-\(tag)", minutesAgo: 5)
        let other = try insertSpamEmail(pool, providerId: "two-\(tag)", rfc: "<alias-two-\(tag)@example.com>",
                                        threadId: "conversation-\(tag)", minutesAgo: 4)

        // The chat's own load: the view model's thread read, as an open runs it.
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in },
                                        observeNotifications: false)
        vm._testSeedMessage(opened)
        vm.reloadThread()
        try await waitUntil("the thread to load") { vm.hasLoadedThread && vm.displayTurnIsIdleForTesting }

        let members = ChatThreadView.members(of: vm)
        #expect(Set(members.map(\.id)) == [opened.id, other.id], "the chat shows both emails of the group")
        #expect(vm.threadCopies.isEmpty, "the other email is an email of the chat, not a copy of the opened one")

        // Opening the chat reads each email as it shows (`ChatThreadView.noteMembers`).
        await vm.markReadOnOpenIfNeeded()
        for member in members where member.id != opened.id { vm.markReadIfNeeded(member) }

        let ids = [opened.id, other.id]
        try await waitUntil("both emails to be read in the database") {
            try await pool.read { db in
                try ids.allSatisfy { try MessageHeader.fetchOne(db, key: $0)?.isRead == true }
            }
        }
    }
}
