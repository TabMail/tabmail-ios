/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The hidden-value entries' columns (v121): every table that holds stored AI text has `privacyValues`,
/// an older database gains it with its rows untouched, and the extension's staging file gains it when the extension
/// opens it.
@Suite("privacyValues columns")
struct PrivacyValuesColumnTests {
    static let tables = ["messageAICache", "messageHeader", "chatTurn", "chatHistory"]

    private static func columns(_ db: some DatabaseReader, _ table: String) throws -> Set<String> {
        try db.read { try Set($0.columns(in: table).map(\.name)) }
    }

    @Test("A fresh database has the column on every table that holds stored AI text, and drafts have none")
    func freshDatabaseHasTheColumns() throws {
        let db = try TestDatabase.make()
        for table in Self.tables {
            #expect(try Self.columns(db, table).contains("privacyValues"), "\(table)")
        }
        #expect(try !Self.columns(db, "draft").contains("privacyValues"), "a draft keeps its entries inside each edit turn")
        let indexed = try db.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'index' AND sql LIKE '%privacyValues%'")
        }
        #expect(indexed.isEmpty, "no index on the entries")
    }

    @Test("A database from before v121 gains the columns at launch; an existing row keeps its text and reads no entries")
    func anOlderDatabaseGainsTheColumns() throws {
        let db = try TestDatabase.make()
        let key = "acc1:INBOX:older@example.com"
        try db.write { conn in
            for table in Self.tables {
                try conn.execute(sql: "ALTER TABLE \"\(table)\" DROP COLUMN privacyValues")
            }
            try conn.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v121_addPrivacyValues'")
            try conn.execute(sql: "INSERT INTO messageAICache (key, summaryBlurb, updatedAt) VALUES (?, 'An older summary.', ?)",
                             arguments: [key, Date()])
        }
        for table in Self.tables {
            #expect(try !Self.columns(db, table).contains("privacyValues"), "precondition: \(table) is at v120")
        }
        try AppDatabase.runMigrations(on: db)
        for table in Self.tables {
            #expect(try Self.columns(db, table).contains("privacyValues"), "\(table)")
        }
        let row = try #require(try db.read { conn in
            try Row.fetchOne(conn, sql: "SELECT summaryBlurb, privacyValues FROM messageAICache WHERE key = ?", arguments: [key])
        })
        #expect(row["summaryBlurb"] as String? == "An older summary.")
        #expect(row["privacyValues"] as String? == nil)
    }

    @Test("The records map the column: a cache entry and chat turns keep their entries through a save and a fetch")
    func recordsKeepTheirEntries() throws {
        let db = try TestDatabase.make()
        let entries = #"[{"id":"ABCDEFGHJK","kind":"EMAIL","value":"someone@example.com"}]"#
        var cache = MessageAICache(key: "acc1:INBOX:records@example.com")
        cache.summaryBlurb = "Write to [EMAIL_ABCDEFGHJK]."
        cache.privacyValues = entries
        let turn = ChatTurn(id: "t1", timestamp: 1, role: "assistant", content: "Write to [EMAIL_ABCDEFGHJK].",
                            userMessage: nil, type: "normal", chars: 28, renderedContent: nil, sessionId: "s1",
                            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: entries)
        let history = ChatHistoryTurn(id: "t1", timestamp: 1, role: "assistant", content: "Write to [EMAIL_ABCDEFGHJK].",
                                      userMessage: nil, sessionId: "s1", chars: 28, type: "normal", privacyValues: entries)
        try db.write { conn in
            try cache.save(conn)
            try turn.insert(conn)
            try history.insert(conn)
        }
        let readCache = try db.read { try MessageAICache.fetchOne($0, key: cache.key) }
        let readTurn = try db.read { try ChatTurn.fetchOne($0) }
        let readHistory = try db.read { try ChatHistoryTurn.fetchOne($0) }
        #expect(readCache?.privacyValues == entries)
        #expect(readTurn?.privacyValues == entries)
        #expect(readHistory?.privacyValues == entries)
        // A turn that follows its email to a new session keeps its entries.
        let moved = turn.inSession("s2")
        #expect(moved.privacyValues == entries)
        #expect(moved.sessionId == "s2")
    }

    @Test("A staged row's entries reach the header it converts to (toMessageHeader); a row staged without them reads nil")
    func stagedEntriesReachTheHeader() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try DatabaseQueue(path: path)
        defer { TestDatabaseTeardown.retire(queue: queue, directory: dir) }
        let entries = #"[{"id":"ABCDEFGHJK","kind":"EMAIL","value":"someone@example.com"}]"#
        let now = Date().timeIntervalSince1970
        try queue.write { db in
            for (id, values) in [("acc1:with", entries as String?), ("acc1:without", nil)] {
                try db.execute(sql: """
                    INSERT INTO nse_processed_message
                        (id, accountId, accountEmail, provider, messageId, rfc822MessageId, folderPath,
                         subject, senderName, senderEmail, snippet, date, summaryBlurb, processedAt,
                         aiCompleted, notified, populated, privacyValues)
                    VALUES (?, 'acc1', 'user@example.com', 'gmail', ?, ?, 'INBOX',
                            'staged', 'Sender', 'sender@example.com', '', ?, 'Write to [EMAIL_ABCDEFGHJK].', ?, 1, 0, 1, ?)
                    """, arguments: [id, id, "\(id)@example.com", now, now, values])
            }
        }
        func header(_ id: String) throws -> MessageHeader {
            let row = try #require(try queue.read { db in
                try Row.fetchOne(db, sql: "SELECT * FROM nse_processed_message WHERE id = ?", arguments: [id])
            })
            return NSEDataBridge.StagedMessage(row: row).toInboxRow().toMessageHeader()
        }
        let with = try header("acc1:with")
        let without = try header("acc1:without")
        #expect(with.privacyValues == entries)
        #expect(without.privacyValues == nil)
    }

    @Test("The staging file has the column fresh, and an older file gains it when the extension opens it, once")
    func stagingGainsTheColumn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try DatabaseQueue(path: path)
        var queues = [queue]
        defer { TestDatabaseTeardown.retire(pools: [], queues: queues, directory: dir) }
        #expect(try Self.columns(queue, "nse_processed_message").contains("privacyValues"))

        try queue.write { try $0.execute(sql: "ALTER TABLE nse_processed_message DROP COLUMN privacyValues") }
        #expect(try !Self.columns(queue, "nse_processed_message").contains("privacyValues"), "precondition: an older file")
        let opened = try #require(NSEStagingDB.open(path: path))
        queues.append(opened)
        #expect(try Self.columns(opened, "nse_processed_message").contains("privacyValues"))
        NSEStagingDB.ensurePrivacyValuesColumn(db: opened)
        #expect(try Self.columns(opened, "nse_processed_message").contains("privacyValues"), "a second ensure is a no-op")
    }
}
