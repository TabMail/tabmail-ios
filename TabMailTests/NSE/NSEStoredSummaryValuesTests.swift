/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// The extension stages its summary as answered, each hidden value its token, with the entries for them in
/// `nse_processed_message.privacyValues`. The staged row, the inbox row built from it, and the header and cache
/// the merge writes all keep the entries, beside any the row already held.
@Suite("NSE staging keeps the stored summary's hidden-value entries", .serialized)
struct NSEStoredSummaryValuesTests {
    static let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    static let link = PrivacyValue(kind: "LINK", id: "w9e3t46p1z", value: "https://example.com/s/Hq72Lm?t=4kT9")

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
            reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil, privacyValues: values.json,
            historyId: nil, aiCompleted: true, notified: false))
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
        header.cachedReply = "Open [LINK_w9e3t46p1z example.com]."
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
            reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil, privacyValues: PrivacyValues([Self.code]).json,
            historyId: nil, aiCompleted: true, notified: false))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let both = PrivacyValues([Self.code, Self.link])
        let after = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: original.id) })
        #expect(after.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].")
        #expect(after.cachedReply == "Open [LINK_w9e3t46p1z example.com].")
        #expect(after.storedPrivacyValues == both)
        let key = try #require(MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId))
        let cache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: key) })
        #expect(cache.storedPrivacyValues == both)
    }

    /// Where a stored token sits for `mergeKeepsReplyPartsEntries`: in the reply's text message or its change command,
    /// texts the merge does not write, so the merge must read them to keep their entries.
    enum ReplyPart: String, CaseIterable, Sendable { case textMessage, changeCommand }

    @Test("A staged summary keeps the entries of a reply's text message or change command, and drops the replaced summary's", .processGlobalState, arguments: ReplyPart.allCases)
    func mergeKeepsReplyPartsEntries(part: ReplyPart) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let meta = Self.metadata("parts-\(part.rawValue)")
        let tokenText = "Open [LINK_w9e3t46p1z example.com]."
        let reply = ReplyResult(
            body: "Thanks, I will look.",
            textMessage: part == .textMessage ? tokenText : "Will look.",
            changeCommand: part == .changeCommand ? tokenText : nil)
        var header = MessageHeader(
            messageId: meta.messageId, subject: meta.subject, from: "Sender", fromAddress: "sender@example.com",
            to: "acc1@example.com", date: Date(), snippet: "s", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = meta.rfc822MessageId
        // The earlier summary's token, which the staged summary replaces.
        header.summaryBlurb = "Your code is [CODE_k3m9q2x7wd]."
        header.cachedReply = reply.body
        header.replyTextMessage = reply.textMessage
        header.replyChangeCommand = reply.changeCommand
        header.privacyValues = PrivacyValues([Self.code, Self.link]).json
        let original = header
        try await pool.write { db in
            try original.insert(db)
            try MessageAICache.writeThrough(
                accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId,
                summaryBlurb: original.summaryBlurb, reply: reply, values: PrivacyValues([Self.code, Self.link]), db: db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: meta, summaryBlurb: "A new summary with no token.", summaryTodos: nil, actionTag: "none",
            reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil, privacyValues: nil,
            historyId: nil, aiCompleted: true, notified: false))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let kept = PrivacyValues([Self.link])
        let after = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: original.id) })
        #expect(after.summaryBlurb == "A new summary with no token.")
        #expect(after.suggestion == reply)
        #expect(after.storedPrivacyValues == kept)
        let key = try #require(MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId))
        let cache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: key) })
        #expect(cache.storedPrivacyValues == kept)
    }

    /// The merge's lookup reads the texts by column, a second list beside the record's own `privacyValueTexts`. A token
    /// in each of the seven stored texts, on the header and the cache entry: the merge keeps every one of their entries,
    /// as the record's own rule does (the oracle), and drops an entry no text holds.
    @Test("The merge's lookup keeps the entry of a token in any of the seven stored texts, as the record's own rule does, and drops a stale one", .processGlobalState)
    func mergeLookupKeepsEveryTextsEntries() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: [], directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let ids = ["a1b2c3d4e5", "f6g7h8j9k2", "m2n3p4q5r6", "s7t8v9w3x2", "x3y4z5a6b7", "c8d9e4f2g3", "h4j5k6m7n8"]
        let entries = ids.enumerated().map { PrivacyValue(kind: "CODE", id: $0.element, value: "48291\($0.offset)") }
        let stale = PrivacyValue(kind: "CODE", id: "p9q8r7s6t5", value: "999999")
        func text(_ index: Int) -> String { "Use [CODE_\(ids[index])] today." }
        let meta = Self.metadata("every-text")
        var header = MessageHeader(
            messageId: meta.messageId, subject: meta.subject, from: "Sender", fromAddress: "sender@example.com",
            to: "acc1@example.com", date: Date(), snippet: "s", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = meta.rfc822MessageId
        header.summaryBlurb = text(0)
        header.summaryTodos = text(1)
        header.reminderContent = text(2)
        header.summaryTextMessage = text(3)
        header.cachedReply = text(4)
        header.replyTextMessage = text(5)
        header.replyChangeCommand = text(6)
        header.privacyValues = PrivacyValues(entries + [stale]).json
        let key = try #require(MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId))
        var cache = MessageAICache(key: key, rfc822MessageId: meta.rfc822MessageId)
        cache.summaryBlurb = text(0)
        cache.summaryTodos = text(1)
        cache.reminderContent = text(2)
        cache.summaryTextMessage = text(3)
        cache.cachedReply = text(4)
        cache.replyTextMessage = text(5)
        cache.replyChangeCommand = text(6)
        cache.privacyValues = header.privacyValues
        let (seededHeader, seededCache) = (header, cache)
        try await pool.write { db in
            try seededHeader.insert(db)
            try seededCache.insert(db)
            try NSEDataBridge.keepStagedValues(MessageHeader.self, key: seededHeader.id, staged: nil, db: db)
            try NSEDataBridge.keepStagedValues(MessageAICache.self, key: key, staged: nil, db: db)
        }

        // The oracle: the record's own rule on the same row.
        let patterns = try MessageHeader.storedPatterns()
        var oracleHeader = seededHeader
        oracleHeader.keepValues(adding: .empty, patterns: patterns)
        var oracleCache = seededCache
        oracleCache.keepValues(adding: .empty, patterns: patterns)
        #expect(Set(oracleHeader.storedPrivacyValues.entries) == Set(entries), "control: the record's rule keeps all seven and drops the stale one")
        #expect(Set(oracleCache.storedPrivacyValues.entries) == Set(entries), "control: the same on the cache entry")

        let afterHeader = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: seededHeader.id) })
        let afterCache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: key) })
        #expect(Set(afterHeader.storedPrivacyValues.entries) == Set(oracleHeader.storedPrivacyValues.entries))
        #expect(Set(afterCache.storedPrivacyValues.entries) == Set(oracleCache.storedPrivacyValues.entries))
    }

    /// A repeated push for a message the extension already processed builds its banner from the staged result: its
    /// texts come back decoded from the row's own entries. A row without entries comes back as written.
    @Test("The staged result a repeated push reads shows the values, from the row's own entries")
    func cachedResultShowsTheValues() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer { TestDatabaseTeardown.retire(pools: [], queues: [staging], directory: dir) }
        let withEntries = Self.metadata("cached-1")
        let without = Self.metadata("cached-2")
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: withEntries, summaryBlurb: "Your code is [CODE_k3m9q2x7wd].", summaryTodos: "Use [CODE_k3m9q2x7wd]",
            actionTag: "none", reminderDate: nil, reminderTime: nil, reminderContent: "Sign in with [CODE_k3m9q2x7wd]",
            summaryTextMessage: nil, privacyValues: PrivacyValues([Self.code]).json,
            historyId: nil, aiCompleted: true, notified: true))
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: without, summaryBlurb: "Your code is [CODE_k3m9q2x7wd].", summaryTodos: nil,
            actionTag: "none", reminderDate: nil, reminderTime: nil, reminderContent: nil,
            summaryTextMessage: nil, historyId: nil, aiCompleted: true, notified: true))

        let shown = try #require(NSEStagingDB.getCachedResult(db: staging, accountId: "acc1", message: withEntries))
        #expect(shown.summaryBlurb == "Your code is 482913.")
        #expect(shown.summaryTodos == "Use 482913")
        #expect(shown.reminderContent == "Sign in with 482913")
        let plain = try #require(NSEStagingDB.getCachedResult(db: staging, accountId: "acc1", message: without))
        #expect(plain.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].", "control: no entries, the text as written")
    }
}
