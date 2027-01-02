/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
import UserNotifications
@testable import TabMail

/// The summary's text message, end to end through the extension: the open-time column upgrade
/// (`NSEStagingDB.ensureSummaryTextMessageColumn`), the gradual `stageSummary` and the terminal
/// `persistProcessedMessage`, `StagedMessage(row:)`, and the new-header merge. A push must not lose
/// the text message the extension already paid for, or the chat view asks the model again.
@Suite("NSE staging carries the summary text message")
struct NSESummaryTextMessageCarryTests {

    private static func metadata(_ messageId: String, rfc822MessageId: String? = nil) -> NSEMessageMetadata {
        NSEMessageMetadata(
            messageId: messageId, threadId: "t-\(messageId)", rfc822MessageId: rfc822MessageId ?? "\(messageId)@example.com",
            senderName: "Sender", senderEmail: "sender@example.com",
            to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
            inReplyTo: nil, references: [], subject: "staged \(messageId)", snippet: "s",
            dateString: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, providerLabels: ["INBOX"], folderPath: "INBOX"
        )
    }

    private static func decode(_ queue: DatabaseQueue, id: String) throws -> NSEDataBridge.StagedMessage {
        let row = try #require(try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM nse_processed_message WHERE id = ?", arguments: [id])
        })
        return NSEDataBridge.StagedMessage(row: row)
    }

    private static func columns(_ queue: DatabaseQueue) throws -> Set<String> {
        try queue.read { db in
            Set(try Row.fetchAll(db, sql: "PRAGMA table_info(nse_processed_message)").map { $0["name"] as String })
        }
    }

    private static func makeStaging() throws -> (dir: URL, queue: DatabaseQueue) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try DatabaseQueue(path: path)
        // The columns `NSEStagingDB.open` adds before any write; the text message column is
        // left to each test, which checks its upgrade.
        NSEStagingDB.ensureObservedUidValidityColumn(db: queue)
        NSEStagingDB.ensureProviderDateColumn(db: queue)
        return (dir, queue)
    }

    /// A directory removed while a connection still has its SQLite files open leaves that
    /// connection on unlinked files, which other tests' databases can then collide with. Every
    /// staging database here goes through `TestDatabaseTeardown`, which closes first.
    @Test("Every staging database these tests open is closed before its directory is removed")
    func stagingDirectoriesCloseBeforeTheyAreRemoved() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)
        let unlink = "FileManager.default." + "removeItem("
        #expect(!source.contains(unlink), "a raw directory removal skips the close")
        #expect(!source.contains("Self.decode(try " + "DatabaseQueue("), "a connection opened inline is never closed")
        // Each test that opens a database hands it to `TestDatabaseTeardown`.
        let opens = ["Self.makeStaging" + "()", "makeAppDB" + "()"]
        let tests = source.components(separatedBy: "@Test" + "(").dropFirst()
        #expect(tests.contains { test in opens.contains { test.contains($0) } }, "control: the tests that open a database are found")
        let unowned = tests.filter { test in opens.contains { test.contains($0) } && !test.contains("TestDatabaseTeardown" + ".") }
        #expect(unowned.isEmpty, "a test opens a database it never hands over: \(unowned.map { $0.prefix(90) })")
        // The upgrade test's second connection, the one the open returns, is handed over too.
        let upgrade = try #require(tests.first { $0.contains("func " + "openUpgradesOlderDatabase") })
        #expect(upgrade.contains("queues.append(opened)"), "the opened connection is retired with the directory")
    }

    @Test("A fresh staging schema has the column")
    func freshSchemaHasColumn() throws {
        let (dir, queue) = try Self.makeStaging()
        defer { TestDatabaseTeardown.retire(queue: queue, directory: dir) }
        #expect(try Self.columns(queue).contains("summaryTextMessage"))
    }

    @Test("Staging writers, decoder and merge carry the text message; a legacy row decodes nil")
    func roundTrip() throws {
        let (dir, queue) = try Self.makeStaging()
        defer { TestDatabaseTeardown.retire(queue: queue, directory: dir) }
        // The schema an older app shipped, with a row staged under it.
        try queue.write { db in
            try db.execute(sql: "ALTER TABLE nse_processed_message DROP COLUMN summaryTextMessage")
            try db.execute(sql: """
                INSERT INTO nse_processed_message
                    (id, accountId, accountEmail, provider, messageId, rfc822MessageId, folderPath,
                     subject, senderName, senderEmail, snippet, date, summaryBlurb, processedAt,
                     aiCompleted, notified, populated)
                VALUES ('acc1:legacy', 'acc1', 'user@example.com', 'gmail', 'legacy', 'legacy@example.com', 'INBOX',
                        'legacy', 'Sender', 'sender@example.com', '', ?, 'old summary', ?, 1, 0, 1)
                """, arguments: [Date().timeIntervalSince1970, Date().timeIntervalSince1970])
        }
        #expect(!(try Self.columns(queue)).contains("summaryTextMessage"), "precondition: old schema")
        // A legacy row read before the extension upgrades the table decodes nil, never traps.
        #expect(try Self.decode(queue, id: "acc1:legacy").summaryTextMessage == nil)

        NSEStagingDB.ensureSummaryTextMessageColumn(db: queue)
        #expect(try Self.columns(queue).contains("summaryTextMessage"))
        NSEStagingDB.ensureSummaryTextMessageColumn(db: queue) // idempotent
        #expect(try Self.columns(queue).contains("summaryTextMessage"))

        let meta = Self.metadata("push-1")
        NSEStagingDB.stageHeader(db: queue, accountId: "acc1", accountEmail: "user@example.com",
                                 provider: "gmail", message: meta, historyId: "1")
        NSEStagingDB.stageSummary(db: queue, accountId: "acc1", message: meta,
                                  summaryBlurb: "Budget review.", summaryTodos: nil,
                                  reminderDate: nil, reminderTime: nil, reminderContent: nil,
                                  summaryTextMessage: "Can you review the budget?")
        #expect(try Self.decode(queue, id: "acc1:push-1").summaryTextMessage == "Can you review the budget?")

        let persisted = NSEStagingDB.persistProcessedMessage(
            db: queue, accountId: "acc1", accountEmail: "user@example.com", provider: "gmail",
            message: meta, renderedBody: nil, summaryBlurb: "Budget review.", summaryTodos: nil,
            actionTag: "reply", reminderDate: nil, reminderTime: nil, reminderContent: nil,
            summaryTextMessage: "Can you review the budget by Friday?", historyId: "2",
            aiCompleted: true, notified: true)
        #expect(persisted)
        let staged = try Self.decode(queue, id: "acc1:push-1")
        #expect(staged.summaryTextMessage == "Can you review the budget by Friday?")

        let main = try TestDatabase.make()
        try TestDatabase.insertAccount(main, id: "acc1", email: "user@example.com")
        try TestDatabase.insertFolder(main, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        var fts: [NSEDataBridge.NSEFTSBodyItem] = []
        let legacy = try Self.decode(queue, id: "acc1:legacy")
        try main.write { db in
            _ = try NSEDataBridge.insertNewHeaderFromStaging(staged, db: db, ftsBatch: &fts)
            _ = try NSEDataBridge.insertNewHeaderFromStaging(legacy, db: db, ftsBatch: &fts)
        }
        let header = try #require(try main.read {
            try MessageHeader.fetchOne($0, key: MessageIdentity.headerId(accountId: "acc1", folderPath: "INBOX", messageId: "push-1"))
        })
        #expect(header.summaryBlurb == "Budget review.")
        #expect(header.summaryTextMessage == "Can you review the budget by Friday?")
        let legacyHeader = try #require(try main.read {
            try MessageHeader.fetchOne($0, key: MessageIdentity.headerId(accountId: "acc1", folderPath: "INBOX", messageId: "legacy"))
        })
        #expect(legacyHeader.summaryBlurb == "old summary")
        #expect(legacyHeader.summaryTextMessage == nil)
    }

    @Test("Opening an older build's staging database adds the column this build writes")
    func openUpgradesOlderDatabase() throws {
        let (dir, queue) = try Self.makeStaging()
        // The older build's connection closes before the open; the one the open returns is retired.
        var queues = [queue]
        defer { TestDatabaseTeardown.retire(pools: [], queues: queues, directory: dir) }
        try queue.write { try $0.execute(sql: "ALTER TABLE nse_processed_message DROP COLUMN summaryTextMessage") }
        #expect(!(try Self.columns(queue)).contains("summaryTextMessage"), "precondition: old schema")
        try queue.close()
        queues = []

        let opened = try #require(NSEStagingDB.open(path: dir.appendingPathComponent("nse_staging.sqlite").path))
        queues.append(opened)

        let columns = try Self.columns(opened)
        #expect(columns.contains("summaryTextMessage"))
        #expect(columns.contains("observedUidValidity"))
        #expect(columns.contains("providerDate"))
    }

    @Test("The extension and the app send the same protocol version, from their own bundles")
    func extensionBundleProtocolVersion() throws {
        let appex = try #require(Bundle.main.builtInPlugInsURL?.appendingPathComponent("TabMailNotificationService.appex"))
        let extensionVersion = try #require(Bundle(url: appex)?.infoDictionary?["TabMailProtocolVersion"] as? String)
        #expect(extensionVersion == "2.0.4")
        #expect(extensionVersion == BackendClient.clientVersion)
    }

    @Test("A terminal write without a text message stages nil (a peer hit or AI off)")
    func terminalWithoutTextMessage() throws {
        let (dir, queue) = try Self.makeStaging()
        defer { TestDatabaseTeardown.retire(queue: queue, directory: dir) }
        let meta = Self.metadata("peer-1")
        NSEStagingDB.stageHeader(db: queue, accountId: "acc1", accountEmail: "user@example.com",
                                 provider: "gmail", message: meta, historyId: "1")
        NSEStagingDB.stageSummary(db: queue, accountId: "acc1", message: meta,
                                  summaryBlurb: "S.", summaryTodos: nil, reminderDate: nil,
                                  reminderTime: nil, reminderContent: nil, summaryTextMessage: "T.")
        let persisted = NSEStagingDB.persistProcessedMessage(
            db: queue, accountId: "acc1", accountEmail: "user@example.com", provider: "gmail",
            message: meta, renderedBody: nil, summaryBlurb: "Peer summary", summaryTodos: nil,
            actionTag: "none", reminderDate: nil, reminderTime: nil, reminderContent: nil,
            historyId: "2", aiCompleted: true, notified: false)
        #expect(persisted)
        #expect(try Self.decode(queue, id: "acc1:peer-1").summaryTextMessage == nil)
    }

    /// The merge compares the staged result with the stored one; the text message is part of that
    /// comparison, so a change to it alone, including to none, is stored on the header and the cache.
    @Test("A later push with the same summary but a different text message updates the header and the cache", .processGlobalState)
    func sameSummaryNewTextMessage() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let meta = Self.metadata("budget")
        var header = MessageHeader(
            messageId: meta.messageId, subject: meta.subject, from: "Sender", fromAddress: "sender@example.com",
            to: "acc1@example.com", date: Date(), snippet: "s", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = meta.rfc822MessageId
        header.summaryBlurb = "Budget review."
        header.summaryTodos = "todo"
        header.summaryTextMessage = "Earlier text"
        header.actionTag = .reply
        header.tagSortOrder = ActionTag.reply.sortOrder
        let original = header
        let rfc = try #require(meta.rfc822MessageId)
        let cacheKey = "acc1:INBOX:\(rfc)"
        try await pool.write { db in
            try original.insert(db)
            try MessageAICache.writeThrough(
                accountId: "acc1", folderPath: "INBOX", rfc822MessageId: meta.rfc822MessageId,
                summaryBlurb: "Budget review.", summaryTodos: "todo", summaryTextMessage: "Earlier text",
                actionTag: .reply, db: db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)

        // The same summary, todos and action each time; only the text message differs, and
        // the second time there is none.
        for text in ["Can you review the budget?", nil] as [String?] {
            #expect(NSEStagingDB.persistProcessedMessage(
                db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
                message: meta, summaryBlurb: "Budget review.", summaryTodos: "todo", actionTag: "reply",
                reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: text,
                historyId: nil, aiCompleted: true, notified: false))
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

            let after = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: original.id) })
            let cache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: cacheKey) })
            #expect(after.summaryBlurb == "Budget review.")
            #expect(after.summaryTextMessage == text)
            #expect(cache.summaryBlurb == "Budget review.")
            #expect(cache.summaryTextMessage == text)
            let remaining = try await staging.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM nse_processed_message") }
            #expect(remaining == 0)
        }
    }

    /// The merge's second stage creates a header the first stage could not, and caches its AI
    /// result there as the first stage would have: the summary with its text message.
    @Test("When the first stage cannot insert the header, the second stage creates it and caches the result with its text message", .processGlobalState)
    func secondStageCachesTextMessage() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let meta = Self.metadata("fallback")
        let rfc = try #require(meta.rfc822MessageId)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: meta, summaryBlurb: "Budget review.", summaryTodos: nil, actionTag: "reply",
            reminderDate: nil, reminderTime: nil, reminderContent: nil,
            summaryTextMessage: "Can you review the budget?",
            historyId: nil, aiCompleted: true, notified: false))
        // The first insert of this header fails; the second succeeds.
        let inserts = Mutex(0)
        try await pool.write { db in
            db.add(function: DatabaseFunction("refuseFirstInsert", argumentCount: 0, pure: false) { _ in
                let n = inserts.withLock { value in value += 1; return value }
                if n == 1 { throw NSError(domain: "NSESummaryTextMessageCarryTests", code: 1) }
                return n
            })
            try db.execute(sql: """
                CREATE TRIGGER refuseFirstInsert BEFORE INSERT ON messageHeader
                WHEN NEW.messageId = '\(meta.messageId)' BEGIN SELECT refuseFirstInsert(); END;
                """)
        }

        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        #expect(inserts.withLock { $0 } == 2, "the first stage was refused and the second created the header")
        let header = try #require(try await pool.read {
            try MessageHeader.filter(Column("messageId") == meta.messageId).fetchOne($0)
        })
        #expect(header.summaryBlurb == "Budget review.")
        #expect(header.summaryTextMessage == "Can you review the budget?")
        let cache = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: "acc1:INBOX:\(rfc)") })
        #expect(cache.summaryBlurb == "Budget review.")
        #expect(cache.summaryTextMessage == "Can you review the budget?")
        #expect(cache.rfc822MessageId == rfc)
        #expect(try await staging.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM nse_processed_message") } == 0)
    }

    /// A cache entry the merge writes is stamped like every other entry, so the orphan purge gives
    /// it the full grace: it stays while its email is briefly gone (a header that leaves and
    /// comes back).
    @Test("A cache entry the merge writes is kept through the orphan grace", .processGlobalState)
    func mergedCacheEntryGetsTheGrace() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let meta = Self.metadata("grace")
        let rfc = try #require(meta.rfc822MessageId)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        #expect(NSEStagingDB.persistProcessedMessage(
            db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "gmail",
            message: meta, summaryBlurb: "Budget review.", summaryTodos: nil, actionTag: "reply",
            reminderDate: nil, reminderTime: nil, reminderContent: nil,
            summaryTextMessage: "Can you review the budget?",
            historyId: nil, aiCompleted: true, notified: false))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)
        let key = "acc1:INBOX:\(rfc)"
        #expect(try await pool.read { try MessageAICache.fetchOne($0, key: key) } != nil)

        // The email leaves the device for now; the entry is not past the grace.
        try await pool.write { db in
            _ = try MessageHeader.filter(Column("messageId") == meta.messageId).deleteAll(db)
        }
        await SyncEngine.runPurgeOrphanedAICache(dbPool: PrioritizedDatabase(pool: pool, priority: .background), checkpointWAL: {})

        let kept = try #require(try await pool.read { try MessageAICache.fetchOne($0, key: key) })
        #expect(kept.summaryTextMessage == "Can you review the budget?")
    }

    /// The whole extension path: a Gmail push through `NotificationService.didReceive`, a summary
    /// answered with a text message, and the staged row the merge reads. Catches the extension
    /// parsing the text message and then not passing it on. An email from one of the user's
    /// addresses (this account's or another registered account's) is the user's own: its summary is
    /// asked for in the user's voice, as the queue asks, since the chat reuses the staged rendering.
    @MainActor
    @Test("A push through the extension stages the summary's text message, in the user's voice for their own email",
          arguments: [("Sender <sender@example.com>", false), ("Me <user@example.com>", true), ("Me <Other@example.com>", true)])
    func pushStagesTextMessage(from: String, own: Bool) async throws {
        let push = try await Self.push(from: from, body: "Lunch on Friday?") { alias, ownFlag, _ in
            // The text message tells which voice was asked for.
            alias == "system_prompt_summary"
                ? #"{"todos": [], "summary": "Lunch on Friday.", "reminder": {"due_date": null, "due_time": null, "content": null}, "text_message": "\#(ownFlag ? "Lunch Friday? I asked." : "Lunch Friday?")"}"#
                : #"{"action": "reply"}"#
        }

        #expect(push.prompts.first == "system_prompt_summary")
        #expect(push.summaryOwnFlags == [own], "the summary request says whether the user wrote the email")
        #expect(push.staged.summaryBlurb == "Lunch on Friday.")
        #expect(push.staged.actionTag == "reply")
        #expect(push.staged.summaryTextMessage == (own ? "Lunch Friday? I asked." : "Lunch Friday?"))
    }

    /// The extension stages its summary as stored AI text: each hidden value its id, with the entry for it, never
    /// the value. The banner it shows is the restored summary, with the value.
    @MainActor
    @Test("A push for an email with a code stages the summary with the code's id and its entry, and the banner shows the code")
    func pushStagesTheStoredSummary() async throws {
        let push = try await Self.push(from: "Sender <sender@example.com>", body: "Your verification code is 482193.") { alias, _, request in
            guard alias == "system_prompt_summary" else { return #"{"action": "none"}"# }
            // The model writes the code as it was sent: its id.
            let id = Self.firstId(in: request) ?? "no id"
            return #"{"todos": [], "summary": "Your code is \#(id).", "reminder": {"due_date": null, "due_time": null, "content": null}, "text_message": "Code \#(id)"}"#
        }

        let staged = push.staged
        let id = try #require(Self.firstId(in: staged.summaryBlurb ?? ""), "control: the request hid the code")
        #expect(push.requests.allSatisfy { !$0.contains("482193") }, "control: the code never left in the request")
        #expect(staged.summaryBlurb == "Your code is \(id).")
        #expect(staged.summaryTextMessage == "Code \(id)")
        #expect(staged.summaryBlurb?.contains("482193") == false, "the staged summary holds the id, not the code")
        let values = PrivacyValues(json: staged.privacyValues)
        #expect(PrivacyStoredText.decode(staged.summaryBlurb ?? "", values: values) == "Your code is 482193.")
        #expect(PrivacyStoredText.decode(staged.summaryTextMessage ?? "", values: values) == "Code 482193")
        #expect(push.banner == "Your code is 482193.", "the banner shows the code")
    }

    /// The address as the AI answered it, a backslash before each bracket, and as the email has it. A whole Markdown
    /// link stays as answered.
    private static let answered = #"See https://en.example.org/wiki/Name_\(city\) or [the guide](https://en.example.org/a\(1\)) now."#
    private static let exact = #"See https://en.example.org/wiki/Name_(city) or [the guide](https://en.example.org/a\(1\)) now."#

    @MainActor
    @Test("A push's banner shows an address the AI took from the email as the email has it, in the summary or its reminder; the staged text and the action request keep it as answered",
          arguments: [false, true])
    func pushShowsTheExactAddress(withReminder: Bool) async throws {
        let json = Self.answered.replacingOccurrences(of: #"\"#, with: #"\\"#)
        let push = try await Self.push(from: "Sender <sender@example.com>", body: "The guide is online.") { alias, _, _ in
            alias == "system_prompt_summary"
                ? #"{"todos": [], "summary": "\#(json)", "reminder": {"due_date": null, "due_time": null, "content": \#(withReminder ? "\"Read. \(json)\"" : "null")}, "text_message": "The guide."}"#
                : #"{"action": "none"}"#
        }
        #expect(push.staged.summaryBlurb == Self.answered)
        #expect(push.staged.reminderContent == (withReminder ? "Read. " + Self.answered : nil))
        #expect(push.requests.last?.contains("Name_") == true, "control: the action request holds the summary")
        #expect(push.requests.last?.contains("Name_(city)") == false, "the action request holds it as answered")
        #expect(push.banner == (withReminder ? "Read. " + Self.exact : Self.exact))
    }

    @MainActor
    @Test("A push for an email the extension already staged shows the staged summary's address as the email has it")
    func stagedSummaryShowsTheExactAddress() async throws {
        let push = try await Self.push(from: "Sender <sender@example.com>", body: "The guide is online.", staged: Self.answered) { _, _, _ in
            #"{"action": "none"}"#
        }
        #expect(push.prompts.isEmpty, "control: the staged row answered, no AI request")
        #expect(push.staged.summaryBlurb == Self.answered)
        #expect(push.banner == Self.exact)
    }

    @Test("Every banner of the extension is built in one place, which makes the addresses exact")
    func oneBannerBuilder() throws {
        let source = try #require(try ThreadIdWriteFenceTests.productSources()["TabMailNotificationService/NotificationService.swift"])
        #expect(source.components(separatedBy: "EmailNotificationBuilder.Signal(").count - 1 == 1)
    }

    /// A merge that lands while the action vote is still out reads the summary step's staging: its entries are
    /// staged with it, so the header the merge writes shows the value.
    @Test("The summary step stages its entries with the summary, so a merge during the vote shows the value", .processGlobalState)
    func summaryStepStagesItsEntries() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        var queues: [DatabaseQueue] = []
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pools: [pool], queues: queues, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        queues.append(staging)
        let meta = Self.metadata("mid-vote")
        let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482193")
        NSEStagingDB.stageHeader(db: staging, accountId: "acc1", accountEmail: "acc1@example.com",
                                 provider: "gmail", message: meta, historyId: "1")
        NSEStagingDB.stageSummary(db: staging, accountId: "acc1", message: meta,
                                  summaryBlurb: "Your code is [CODE_k3m9q2x7wd].", summaryTodos: nil,
                                  reminderDate: nil, reminderTime: nil, reminderContent: nil,
                                  summaryTextMessage: "Code [CODE_k3m9q2x7wd]", privacyValues: PrivacyValues([code]).json)
        #expect(PrivacyValues(json: try Self.decode(staging, id: "acc1:mid-vote").privacyValues) == PrivacyValues([code]))

        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)

        let header = try #require(try await pool.read {
            try MessageHeader.filter(Column("messageId") == meta.messageId).fetchOne($0)
        })
        #expect(header.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].")
        #expect(header.storedPrivacyValues == PrivacyValues([code]))
        #expect(header.shown(header.summaryBlurb) == "Your code is 482193.")
    }

    /// The first `[KIND_id]` or `[KIND_id label]` in a text.
    private static func firstId(in text: String) -> String? {
        text.range(of: #"\[[A-Z]+_[a-z0-9]{10}( [^\]]*)?\]"#, options: .regularExpression).map { String(text[$0]) }
    }

    /// One Gmail push through `NotificationService.didReceive`, with the backend answering each request through
    /// `answer(alias, isSentByUser, requestBody)`; `staged` is a summary an earlier push left staged. Returns
    /// the staged row and what was sent and shown.
    @MainActor
    private static func push(
        from: String, body text: String, staged summary: String? = nil,
        answer: @escaping @Sendable (String, Bool, String) -> String
    ) async throws -> (staged: NSEDataBridge.StagedMessage, prompts: [String], summaryOwnFlags: [Bool],
                       requests: [String], banner: String?) {
        let (dir, queue) = try Self.makeStaging()
        // The extension opens its own connection to the staging file, owned by work this test
        // cannot close; the directory goes once every connection to it is gone.
        defer { TestDatabaseTeardown.registerForProcessExit(pools: [], queues: [queue], directory: dir) }
        let stagingPath = dir.appendingPathComponent("nse_staging.sqlite").path
        let accountId = "nse-text-" + UUID().uuidString
        let suiteName = "nse-text." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let store = ProviderCredentialStore.shared
        let h = CredentialTestHarness()
        let http = FakeHTTP.Scenario()
        defer {
            http.close()
            try? store.remove(accountId: accountId)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        try store.install(accountId: accountId, tokens: .init(accessToken: "synthetic-access",
            refreshToken: "synthetic-refresh", expiresAt: Date().addingTimeInterval(3600)))
        try h.sessions.installNewSession(CredentialTestHarness.sessionData(access: "synthetic-backend", expired: false))
        defaults.set("{\"user@example.com\":\"\(accountId)\",\"other@example.com\":\"other-account\"}",
                     forKey: SharedNSEData.accountMapKey)
        defaults.set(false, forKey: SharedNSEData.deviceSyncEnabledKey)
        // The AI choice made, AI on: the extension sends only then (`NSEState.isAIDisabled`).
        AIConsentPolicy.recordChoice(aiEnabled: true, in: defaults)

        let body = Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let message = """
        {"id": "synthetic-message", "threadId": "synthetic-thread",
         "internalDate": "\(Int(Date().timeIntervalSince1970 * 1000))", "labelIds": ["INBOX", "UNREAD"],
         "snippet": "\(text)",
         "payload": {"mimeType": "text/plain",
           "headers": [{"name": "Subject", "value": "Lunch"}, {"name": "From", "value": "\(from)"},
                       {"name": "To", "value": "user@example.com"}, {"name": "Message-ID", "value": "<lunch@example.com>"}],
           "body": {"size": \(text.utf8.count), "data": "\(body)"}}}
        """
        http.register(path: "/messages/synthetic-message", response: .json(raw: message))

        let prompts = Mutex<[String]>([])
        let summaryOwnFlags = Mutex<[Bool]>([])
        let requests = Mutex<[String]>([])
        let backend: NSETokenManager.DataForRequest = { request in
            let raw = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            requests.withLock { $0.append(raw) }
            let sent = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let alias = (sent?["messages"] as? [[String: Any]])?.first?["content"] as? String ?? ""
            prompts.withLock { $0.append(alias) }
            let ownFlag = (sent?["messages"] as? [[String: Any]])?.first?["is_sent_by_user"] as? Bool == true
            if alias == "system_prompt_summary" { summaryOwnFlags.withLock { $0.append(ownFlag) } }
            return (try JSONSerialization.data(withJSONObject: ["assistant": answer(alias, ownFlag, raw)]),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let refresh: NSEAuthSource.Transport = { _ in throw URLError(.notConnectedToInternet) }
        if let summary {
            // An earlier push of this email, summarized and staged.
            let earlier = Self.metadata("synthetic-message", rfc822MessageId: "lunch@example.com")
            #expect(NSEStagingDB.persistProcessedMessage(
                db: queue, accountId: accountId, accountEmail: "user@example.com", provider: "gmail",
                message: earlier, summaryBlurb: summary, summaryTodos: nil, actionTag: "none",
                reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: nil,
                historyId: nil, aiCompleted: true, notified: false))
        }

        let delivered = CredentialTestLatch()
        let banner = Mutex<String?>(nil)
        let service = NotificationService()
        let content = UNMutableNotificationContent()
        content.title = "New Email"
        content.userInfo = ["provider": "gmail", "accountEmail": "user@example.com", "messageId": "synthetic-message"]
        await SharedNSEData.$suiteOverride.withValue(.init(defaults: defaults)) {
            await NSETokenManager.$storeOverride.withValue(h.sessions) {
                await AuthedHTTP.$sessionOverride.withValue(http.session) {
                    await NSEAuthSource.$transport.withValue(refresh) {
                        await BackendNSEClient.$transport.withValue(backend) {
                            await NotificationService.$stagingPathOverride.withValue(stagingPath) {
                                await NotificationService.$visualCapability.withValue({ true }) {
                                    service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { @Sendable shown in
                                        banner.withLock { $0 = shown.body }
                                        Task { await delivered.signal() }
                                    }
                                    await delivered.wait()
                                }
                            }
                        }
                    }
                }
            }
        }
        service.serviceExtensionTimeWillExpire()

        return (try Self.decode(queue, id: "\(accountId):synthetic-message"), prompts.withLock { $0 },
                summaryOwnFlags.withLock { $0 }, requests.withLock { $0 }, banner.withLock { $0 })
    }
}
