/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// An email opened from its notification is shown from the notification's own data until the app has written its row.
/// A reply started from it goes to the same people as one started from the row: everyone in Cc, and the address the
/// sender asked for in Reply-To.
@Suite("Replying to an email opened from its notification", .serialized, .processGlobalState)
@MainActor
struct ReplyFromNotificationTests {
    /// What the notification extension fetched, and who a reply goes to.
    struct Case: Sendable, CustomTestStringConvertible {
        let provider: AccountProvider
        let to: String
        let cc: String
        let replyTo: String?
        let reply: [String]
        let replyAllTo: [String]
        let replyAllCc: [String]
        var testDescription: String { "\(provider.rawValue), Cc \(cc.isEmpty ? "empty" : "set"), Reply-To \(replyTo ?? "none")" }
    }

    private static let me = "me@example.com"

    nonisolated static let cases = [
        Case(provider: .gmail, to: "Me <me@example.com>, Alex <alex@example.com>",
             cc: #""Lee, Sam" <sam@example.com>, kim@example.com"#, replyTo: "Team List <list@example.com>",
             reply: ["list@example.com"], replyAllTo: ["list@example.com", "alex@example.com"],
             replyAllCc: ["sam@example.com", "kim@example.com"]),
        Case(provider: .outlook, to: "me@example.com", cc: "sam@example.com, kim@example.com", replyTo: nil,
             reply: ["maria@example.com"], replyAllTo: ["maria@example.com"],
             replyAllCc: ["sam@example.com", "kim@example.com"]),
        Case(provider: .imap, to: "me@example.com", cc: "", replyTo: "one@example.com, two@example.com",
             reply: ["one@example.com", "two@example.com"], replyAllTo: ["one@example.com", "two@example.com"],
             replyAllCc: []),
        Case(provider: .imap, to: "me@example.com", cc: "", replyTo: nil,
             reply: ["maria@example.com"], replyAllTo: ["maria@example.com"], replyAllCc: []),
    ]

    private func pushed(_ c: Case, id: String) -> NSEMessageMetadata {
        NSEMessageMetadata(
            messageId: id, threadId: nil, rfc822MessageId: "\(id)@example.com",
            senderName: "Maria", senderEmail: "maria@example.com",
            to: c.to, cc: c.cc, bcc: "", replyTo: c.replyTo, inReplyTo: nil, references: [],
            subject: "Lunch", snippet: "See you there", dateString: "", date: Date(),
            isRead: false, isFlagged: false, hasAttachments: false, isReplied: false, isForwarded: false,
            providerLabels: [], folderPath: "INBOX")
    }

    /// Who each way to answer `shown` addresses: Reply, Reply All in the email view, and the chat's own Reply All.
    private func expectRecipients(_ c: Case, of shown: MessageHeader, accounts: [Account], _ when: String) throws {
        #expect(RecipientEntry.reply(to: shown).addresses == c.reply, "Reply \(when)")
        let screen = MessageDetailView(messageId: shown.id)
        let compose = try #require(screen.replyAllComposeView(for: shown) as? ComposeView)
        #expect((compose.prefillTo ?? []) == c.replyAllTo, "Reply All's To \(when)")
        #expect((compose.prefillCc ?? []) == c.replyAllCc, "Reply All's Cc \(when)")
        let chat = ChatThread.replyAllAudience(of: shown, accounts: accounts)
        #expect(chat.to == c.replyAllTo, "the chat's To \(when)")
        #expect(chat.cc == c.replyAllCc, "the chat's Cc \(when)")
    }

    @Test("A reply goes to everyone it should, before the email's row is written and after, while it stays open", arguments: cases)
    func recipientsAreComplete(_ c: Case) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            NSEDataBridge.latestStagedRows.withLock { $0 = [] }
            NSEDataBridge.latestStagedBodies.withLock { $0 = [:] }
            TestDatabaseTeardown.retire(pools: [pool], queues: [staging], directory: dir)
        }
        var account = Account(emailAddress: Self.me, displayName: "Me", provider: c.provider)
        account.id = "reply-push-\(UUID().uuidString)"
        let stored = account
        try await pool.write { db in try stored.insert(db) }
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "INBOX", role: .inbox, pool: pool)

        // The extension stages the email; the app publishes what it holds before it writes anything.
        NSEStagingDB.stageHeader(
            db: staging, accountId: account.id, accountEmail: Self.me, provider: c.provider.rawValue,
            message: pushed(c, id: "4711"), historyId: nil)
        let short = try await staging.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM nse_processed_message").map { NSEDataBridge.StagedMessage(row: $0).toInboxRow() }
        }
        let published = try #require(short)
        NSEDataBridge.latestStagedRows.withLock { $0 = [published] }

        // The tap opens it.
        let open = MessageDetailViewModel.notificationOpenId(
            messageId: "4711", accountId: account.id, stagedRows: NSEDataBridge.latestStagedRows.withLock { $0 })
        let screen = MessageDetailViewModel(
            messageId: open, dbPool: pool, fetchBodyOverride: { _ in }, observeNotifications: true)
        let id = published.headerId
        #expect(try await pool.read { db in try MessageHeader.fetchCount(db) } == 0, "control: its row isn't written yet")
        try expectRecipients(c, of: try #require(screen.message), accounts: [account], "before its row is written")
        // The inbox's swipe and menu look the email up by its id.
        let listed = try #require(InboxViewModel(folders: []).lookupMessage(id))
        try expectRecipients(c, of: listed, accounts: [account], "from the inbox")

        // Its row arrives while the email is open.
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)
        let written = try #require(try await pool.read { db in try MessageHeader.fetchOne(db, key: id) })
        try expectRecipients(c, of: written, accounts: [account], "from its row")
        try expectRecipients(c, of: try #require(screen.message), accounts: [account], "after its row was written")
    }
}
