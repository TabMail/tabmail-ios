/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// The extension stages its summary as answered, each hidden value its token, with the entries for them in
/// `nse_processed_message.privacyValues` (D13). The staged row, the inbox row built from it, and the header and cache
/// the merge writes all keep the entries, beside any the row already held.
@Suite("NSE staging keeps the stored summary's hidden-value entries", .serialized)
struct NSEStoredSummaryValuesTests {
    static let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    static let link = PrivacyValue(kind: "LINK", id: "w9e3tu6p1z", value: "https://example.com/s/Hq72Lm?t=4kT9")

    private static func metadata(_ messageId: String) -> NSEMessageMetadata {
        NSEMessageMetadata(
            messageId: messageId, threadId: "t-\(messageId)", rfc822MessageId: "\(messageId)@example.com",
            senderName: "Sender", senderEmail: "sender@example.com",
            to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
            inReplyTo: nil, references: [], subject: "staged \(messageId)", snippet: "s",
            dateString: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, providerLabels: ["INBOX"], folderPath: "INBOX"
        )
    }

    @Test("A staged summary's entries reach the staged row, its inbox row and the header shown for it")
    func stagedRowCarriesEntries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer { TestDatabaseTeardown.retire(pools: [], queues: [staging], directory: dir) }
        let meta = Self.metadata("code-1")
        let values = PrivacyValues([Self.code])
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: meta, summaryBlurb: "Your code is [CODE_k3m9q2x7wd].", summaryTodos: nil, actionTag: "none",
            reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil,
            historyId: nil, aiCompleted: true, notified: false, privacyValues: values.json))
        let row = try #require(try staging.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM nse_processed_message WHERE id = ?", arguments: ["acc1:code-1"])
        })
        let staged = NSEDataBridge.StagedMessage(row: row)
        #expect(PrivacyValues(json: staged.privacyValues) == values)
        let inbox = staged.toInboxRow()
        #expect(inbox.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].")
        #expect(PrivacyValues(json: inbox.privacyValues) == values)
        #expect(inbox.toMessageHeader().storedPrivacyValues == values)
    }

    @Test("A summary the extension stages for a header that holds a reply keeps both texts' entries, on the header and the cache", .processGlobalState)
    func mergeKeepsBothEntries() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let meta = Self.metadata("code-2")
        var header = MessageHeader(
            messageId: meta.messageId, subject: meta.subject, from: "Sender", fromAddress: "sender@example.com",
            to: "acc1@example.com", date: Date(), snippet: "s", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = meta.rfc822MessageId
        header.cachedReply = "Open [LINK_w9e3tu6p1z example.com]."
        header.privacyValues = PrivacyValues([Self.link]).json
        let original = header
        try await pool.write { db in
            try original.insert(db)
            try MessageAICache.writeThrough(
                accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId,
                reply: original.suggestion, values: PrivacyValues([Self.link]), db: db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: meta, summaryBlurb: "Your code is [CODE_k3m9q2x7wd].", summaryTodos: nil, actionTag: "none",
            reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil,
            historyId: nil, aiCompleted: true, notified: false, privacyValues: PrivacyValues([Self.code]).json))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let both = PrivacyValues([Self.code, Self.link])
        let after = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: original.id) })
        #expect(after.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].")
        #expect(after.cachedReply == "Open [LINK_w9e3tu6p1z example.com].")
        #expect(after.storedPrivacyValues == both)
        let key = try #require(MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId))
        let cache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: key) })
        #expect(cache.storedPrivacyValues == both)
    }
}
