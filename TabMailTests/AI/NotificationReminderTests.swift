/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #923: a notification's finished summary is stored whole in the AI cache, its reminder included.
/// THE INVARIANT: the reminder an email shows is that of the summary it shows, also when a
/// notification made the summary and after the email's row was built again from the cache.
@Suite("The reminder of a summary a notification made", .serialized, .processGlobalState)
struct NotificationReminderTests {
    private static let rfc = "plans@example.com"

    private static let date: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: Date())
    }()

    private static func message(uid: Int, id: String) -> FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: Sender <sender@example.com>\r\nTo: acc1@example.com\r\nSubject: Plans\r\nDate: \(date)\r\nMessage-ID: <\(id)>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nCan you send the budget?\r\n")
    }

    private static var metadata: NSEMessageMetadata {
        var meta = NSEMessageMetadata(
            messageId: "1", threadId: nil, rfc822MessageId: rfc,
            senderName: "Sender", senderEmail: "sender@example.com",
            to: "acc1@example.com", cc: "", bcc: "", replyTo: nil,
            inReplyTo: nil, references: [], subject: "Plans", snippet: "s",
            dateString: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, providerLabels: [], folderPath: "INBOX")
        meta.observedUidValidity = 10
        return meta
    }

    /// `true`: the app's earlier summary had a reminder and the notification's has none. `false`: the
    /// app has no summary and the notification's has a reminder.
    @Test("The reminder shown is the same after the email came back", arguments: [true, false])
    func theReminderShownStays(anEarlierSummaryHadOne: Bool) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool, lastKnownUidValidity: 10)
        let server = FakeIMAPServer(mailboxes: ["INBOX": [Self.message(uid: 1, id: Self.rfc), Self.message(uid: 2, id: "other@example.com")]])
        server.setUidValidity(10, for: "INBOX")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        try await provider.connect()
        func sync() async throws {
            let folder = try #require(try await pool.read { db in try Folder.fetchOne(db, key: "acc1:INBOX") })
            _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: provider)
        }
        func row(_ uid: Int) throws -> MessageHeader? {
            try pool.read { db in try MessageHeader.fetchOne(db, key: "acc1:INBOX:\(uid)") }
        }

        try await sync()
        #expect(try row(1) != nil, "control: the email is on the phone")
        if anEarlierSummaryHadOne {
            // As the app stores its own summary: on the row and in the cache.
            try await pool.write { db in
                var header = try #require(try MessageHeader.fetchOne(db, key: "acc1:INBOX:1"))
                header.summaryBlurb = "First: the budget is due."
                header.reminderDate = "2099-01-02"
                header.reminderTime = "09:00"
                header.reminderContent = "Budget due"
                try header.save(db)
                try MessageAICache.writeThrough(
                    accountId: "acc1", folderPath: "INBOX", rfc822MessageId: Self.rfc,
                    summaryBlurb: header.summaryBlurb, reminderDate: header.reminderDate,
                    reminderTime: header.reminderTime, reminderContent: header.reminderContent, db: db)
            }
        }

        // The notification extension stages its finished result; the app merges it.
        // Its action is "none": any other is queued as a tag for the server, and until it is written the sync keeps the row.
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        let meta = Self.metadata
        let staged = anEarlierSummaryHadOne ? nil : "Budget due"
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "imap",
            message: meta, summaryBlurb: "From the notification.", summaryTodos: nil, actionTag: "none",
            reminderDate: staged == nil ? nil : "2099-01-02", reminderTime: staged == nil ? nil : "09:00",
            reminderContent: staged, historyId: nil, aiCompleted: true, notified: false))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let shown = try #require(try row(1))
        #expect(shown.summaryBlurb == "From the notification.", "control: the notification's summary is shown")
        #expect(shown.reminderContent == staged)

        // Later (a sync keeps a just notified email for a while), another app moves the email out of the
        // Inbox and back: it has a new number.
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        server.setMessages([Self.message(uid: 2, id: "other@example.com")], in: "INBOX")
        try await sync()
        #expect(try row(1) == nil, "control: the email left")
        server.setMessages([Self.message(uid: 2, id: "other@example.com"), Self.message(uid: 3, id: Self.rfc)], in: "INBOX")
        try await sync()
        let back = try #require(try row(3), "control: the email is back")
        #expect(back.summaryBlurb == "From the notification.")
        #expect(back.reminderContent == shown.reminderContent)
        #expect(back.reminderDate == shown.reminderDate)
        #expect(back.reminderTime == shown.reminderTime)
        try? await provider.disconnect()
    }

    /// The same summary each time, one part of its reminder different: that part alone is reason to
    /// write, and the same result merged again (its staged row could not be deleted) writes nothing.
    @Test("A change in the reminder alone is stored, and the same result again changes no row")
    func aReminderAloneIsStored() throws {
        let main = try TestDatabase.make()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer { TestDatabaseTeardown.retire(queue: staging, directory: dir) }
        let key = "acc1:INBOX:\(Self.rfc)"

        let reminders: [(date: String?, time: String?, content: String?)] = [
            ("2099-01-02", "09:00", "Budget due"), ("2099-01-03", "09:00", "Budget due"),
            ("2099-01-03", "10:00", "Budget due"), ("2099-01-03", "10:00", "Budget overdue"), (nil, nil, nil),
        ]
        for reminder in reminders {
            #expect(NSEStagingDB.persistProcessedMessage(
                db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "imap",
                message: Self.metadata, summaryBlurb: "From the notification.", summaryTodos: nil, actionTag: "none",
                reminderDate: reminder.date, reminderTime: reminder.time, reminderContent: reminder.content,
                historyId: nil, aiCompleted: true, notified: false))
            let row = try #require(try staging.read { try Row.fetchOne($0, sql: "SELECT * FROM nse_processed_message") })
            let staged = NSEDataBridge.StagedMessage(row: row)
            func merge() throws -> Int {
                try main.write { db in
                    let before = db.totalChangesCount
                    try NSEDataBridge.upsertAICacheFromStaging(staged, cacheKey: key, rfc822MessageId: Self.rfc, db: db)
                    return db.totalChangesCount - before
                }
            }
            #expect(try merge() == 1)
            let entry = try #require(try main.read { try MessageAICache.fetchOne($0, key: key) })
            #expect(entry.summaryBlurb == "From the notification.")
            #expect(entry.reminderDate == reminder.date)
            #expect(entry.reminderTime == reminder.time)
            #expect(entry.reminderContent == reminder.content)
            #expect(try merge() == 0, "the same result again")
        }
    }

    @Test("A notification's result with an action and no summary leaves the summary and its reminder")
    func anActionAloneClearsNothing() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "1", subject: "Plans", from: "Sender", fromAddress: "sender@example.com",
            to: "acc1@example.com", date: Date(), snippet: "s", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = Self.rfc
        header.summaryBlurb = "First: the budget is due."
        header.reminderContent = "Budget due"
        let stored = header
        try await pool.write { db in
            try stored.insert(db)
            try MessageAICache.writeThrough(
                accountId: "acc1", folderPath: "INBOX", rfc822MessageId: Self.rfc,
                summaryBlurb: stored.summaryBlurb, reminderContent: stored.reminderContent, db: db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: Self.metadata, summaryBlurb: nil, summaryTodos: nil, actionTag: "none",
            reminderDate: nil, reminderTime: nil, reminderContent: nil,
            historyId: nil, aiCompleted: false, notified: false))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let after = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: stored.id) })
        let entry = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: "acc1:INBOX:\(Self.rfc)") })
        #expect(after.actionTag == ActionTag.none, "control: the action was merged")
        #expect(after.summaryBlurb == stored.summaryBlurb && after.reminderContent == "Budget due")
        #expect(entry.summaryBlurb == stored.summaryBlurb && entry.reminderContent == "Budget due")
    }
}
