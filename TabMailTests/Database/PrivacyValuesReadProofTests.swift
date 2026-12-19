/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The read-side proof for the stored hidden-value entries (`privacyValues`, v121), through the `DBProof` harness on
/// the large proof database built up to the migration before it (the database the released app has):
/// - the migration itself on that database: its time, and the page count before and after (no row rewritten);
/// - an inbox page (the list's durable statement, `InboxListReader.durableQuerySQL`, its rows built into snapshots as
///   `InboxListReader.gather` does), 20% of rows holding a summary with 2 entries, read and decoded, against the same
///   rows holding the summary as plain text with no column;
/// - a 200-turn chat (`ChatStore.loadContextSession`'s read, then the display messages), every turn holding 2 entries,
///   read and decoded, against the same chat as plain text with no column;
/// - the bytes the entries add to the file.
/// Writes `report.txt` per run, `migration.txt` and `size.txt` under `<TABMAIL_DB_PROOF_DIR>/ios-privacy-keyed-ids/`.
/// Runs only when the test runner sets `TABMAIL_DB_PROOF_DIR`.
@Suite("Stored hidden-value entries: old against new on the proof database", .enabled(if: DBProof.outputDirectory != nil))
struct PrivacyValuesReadProofTests {

    static let unit = "ios-privacy-keyed-ids"
    /// The migration before the one that adds the columns: the released app's schema.
    static let releasedSchema = "v120_touchAICacheOnHeaderMove"
    static let chatSession = "proof-chat"
    static let chatTurns = 200

    /// A summary and a chat answer as stored: with two tokens and their entries, or plain (the released app).
    static let entriesJSON = #"[{"kind":"CODE","id":"h318hm4q7z","value":"482193"},{"kind":"PHONE","id":"k27qx9md4p","value":"+1 604 555 0142"}]"#
    static let encodedBlurb = "Your sign-in code is [CODE_h318hm4q7z]; call [PHONE_k27qx9md4p] if it fails."
    static let plainBlurb = "Your sign-in code is 482193; call +1 604 555 0142 if it fails."
    static let chatFiller = String(repeating: "The meeting moved to Thursday and the notes are attached below. ", count: 6)

    // MARK: Statements

    /// The v121 columns, as the migration adds them.
    static let addColumns = ["messageAICache", "messageHeader", "chatTurn", "chatHistory"].map {
        "ALTER TABLE \($0) ADD COLUMN privacyValues TEXT"
    }

    /// Every fifth header holds a summary: with its entries (new) or plain (old).
    static func summaries(encoded: Bool) -> [String] {
        encoded
            ? ["UPDATE messageHeader SET summaryBlurb = '\(encodedBlurb)', privacyValues = '\(entriesJSON)' WHERE rowid % 5 = 0"]
            : ["UPDATE messageHeader SET summaryBlurb = '\(plainBlurb)' WHERE rowid % 5 = 0"]
    }

    /// One chat of `chatTurns` turns, user and assistant alternating: with entries (new) or plain (old).
    static func chat(encoded: Bool) -> [String] {
        let content = (encoded ? encodedBlurb : plainBlurb) + " " + chatFiller
        let values = encoded ? "'\(entriesJSON)'" : "NULL"
        let valuesColumn = encoded ? ", privacyValues" : ""
        let valuesSelect = encoded ? ", \(values)" : ""
        return ["""
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < \(chatTurns - 1))
            INSERT INTO chatTurn (id, timestamp, role, content, renderedContent, type, chars, sessionId\(valuesColumn))
            SELECT 'proof-turn-' || i, 1700000000000 + i * 1000, CASE i % 2 WHEN 0 THEN 'user' ELSE 'assistant' END,
                   '\(content)', '\(content)', 'normal', \(content.count), '\(chatSession)'\(valuesSelect)
            FROM n
            """]
    }

    // MARK: Bodies

    /// An inbox page as the list reads it: the durable statement's rows, their labels, their snapshots; with `decode`,
    /// each row's summary decoded with its entries, as a screen shows it.
    static func inboxPage(_ db: Database, folderId: String, mode: InboxMode, decode: Bool) throws -> Int {
        let query = InboxListQuery(displayedFolderIds: [folderId], filterUnread: false, filterLabelIds: [],
                                   mode: mode, targetCount: SyncConfig.inboxPageSize, before: nil)
        let (sql, arguments) = InboxListReader.durableQuerySQL(folderId: folderId, query: query)
        let headers = try MessageHeader.fetchAll(db, sql: sql, arguments: arguments)
        let labels = try UserLabelStore.loadLabels(for: headers.map(\.id), in: db)
        let snapshots = headers.map { header in
            var snapshot = MessageSnapshot(from: header, userLabels: labels[header.id] ?? [])
            if decode, let blurb = header.summaryBlurb {
                snapshot.summaryBlurb = PrivacyStoredText.decode(blurb, values: PrivacyValues(json: header.privacyValues))
            }
            return snapshot
        }
        return snapshots.count
    }

    /// A chat opened: its turns by time (`ChatStore.loadContextSession`'s read) and their display messages; with
    /// `decode`, each turn's texts decoded with its entries first.
    static func chatOpen(_ db: Database, decode: Bool) throws -> Int {
        var turns = try ChatTurn
            .filter(Column("sessionId") == chatSession)
            .order(Column("timestamp").asc)
            .fetchAll(db)
        if decode {
            turns = turns.map { turn in
                var shown = turn
                let values = PrivacyValues(json: turn.privacyValues)
                shown.content = PrivacyStoredText.decode(turn.content, values: values)
                shown.renderedContent = turn.renderedContent.map { PrivacyStoredText.decode($0, values: values) }
                return shown
            }
        }
        return ThreadChatReader.chatMessages(for: turns).count
    }

    // MARK: Helpers

    static func inboxFolderId(_ base: URL) throws -> String {
        let queue = try DatabaseQueue(path: base.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try String.fetchOne(db, sql: "SELECT folderId FROM messageHeader WHERE accountId = ? AND folderPath = 'INBOX' LIMIT 1",
                                arguments: [DBProof.accountId(0)]) ?? ""
        }
    }

    static func pages(_ queue: DatabaseQueue) throws -> (count: Int, size: Int) {
        try queue.read { db in
            (try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0, try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 0)
        }
    }

    static func clone(_ base: URL, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: base, to: url)
    }

    static func ms(_ values: [Double]) -> String {
        let sorted = values.sorted()
        func at(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))] }
        return String(format: "median %.2f ms, p90 %.2f ms, min %.2f ms, max %.2f ms", at(0.5), at(0.9), sorted.first ?? 0, sorted.last ?? 0)
    }

    // MARK: The proof

    @Test("The migration, an inbox page, a chat open and the file size: old against new")
    func proof() throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent(Self.unit, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = root.appendingPathComponent("proof-base.sqlite")
        try DBProof.build(at: base, shape: .large, anchor: Date(), migratedUpTo: Self.releasedSchema)

        // The migration: v121 alone, on a fresh copy of the released-schema database each run.
        var migrationMs: [Double] = []
        var migrationLines: [String] = []
        for run in 0..<DBProof.repeats {
            let copy = root.appendingPathComponent("migration-run.sqlite")
            try Self.clone(base, to: copy)
            var config = Configuration()
            config.foreignKeysEnabled = true
            let queue = try DatabaseQueue(path: copy.path, configuration: config)
            let before = try Self.pages(queue)
            var migrator = DatabaseMigrator()
            AppDatabase.registerAllMigrations(on: &migrator)
            let start = CFAbsoluteTimeGetCurrent()
            try migrator.migrate(queue)
            migrationMs.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let after = try Self.pages(queue)
            let columns = try queue.read { db in
                try ["messageAICache", "messageHeader", "chatTurn", "chatHistory"].filter { table in
                    try db.columns(in: table).contains { $0.name == "privacyValues" }
                }.count
            }
            migrationLines.append("run \(run): pages \(before.count) -> \(after.count), columns added \(columns) of 4")
            #expect(columns == 4)
            #expect(after.count == before.count)
            try queue.close()
            try? FileManager.default.removeItem(at: copy)
        }
        let migrationReport = ["The v121 migration on the large released-schema database (\(DBProof.repeats) runs)",
                               Self.ms(migrationMs), ""] + migrationLines
        try migrationReport.joined(separator: "\n").write(to: root.appendingPathComponent("migration.txt"), atomically: true, encoding: .utf8)

        // The reads.
        let folderId = try Self.inboxFolderId(base)
        #expect(!folderId.isEmpty)
        let inboxModes = [InboxMode.normal, .triage].map { mode in
            DBProof.Mode(
                name: "inbox page, \(mode.rawValue) mode",
                kind: .read,
                old: DBProof.Variant(setupSQL: Self.summaries(encoded: false),
                                     run: { db in try Self.inboxPage(db, folderId: folderId, mode: mode, decode: false) }),
                new: DBProof.Variant(setupSQL: Self.addColumns + Self.summaries(encoded: true),
                                     run: { db in try Self.inboxPage(db, folderId: folderId, mode: mode, decode: true) }))
        }
        let chatMode = DBProof.Mode(
            name: "chat open, \(Self.chatTurns) turns",
            kind: .read,
            old: DBProof.Variant(setupSQL: Self.chat(encoded: false), run: { db in try Self.chatOpen(db, decode: false) }),
            new: DBProof.Variant(setupSQL: Self.addColumns + Self.chat(encoded: true), run: { db in try Self.chatOpen(db, decode: true) }))
        let results = try DBProof.compare(unit: "\(Self.unit)/reads", modes: inboxModes + [chatMode], base: base, in: output)
        #expect(!results.isEmpty)

        // The file size: the released-schema database with the summaries and the chat as plain text, against the same
        // with the columns and entries, each vacuumed so free pages do not count.
        var sizes: [String: Int] = [:]
        var entryBytes = 0
        for encoded in [false, true] {
            let copy = root.appendingPathComponent(encoded ? "size-new.sqlite" : "size-old.sqlite")
            try Self.clone(base, to: copy)
            let queue = try DatabaseQueue(path: copy.path)
            try queue.write { db in
                for sql in (encoded ? Self.addColumns : []) + Self.summaries(encoded: encoded) + Self.chat(encoded: encoded) {
                    try db.execute(sql: sql)
                }
            }
            try queue.vacuum()
            let pages = try Self.pages(queue)
            sizes[encoded ? "new" : "old"] = pages.count * pages.size
            if encoded {
                entryBytes = try queue.read { db in
                    let header = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(length(privacyValues)), 0) FROM messageHeader") ?? 0
                    let chat = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(length(privacyValues)), 0) FROM chatTurn") ?? 0
                    return header + chat
                }
            }
            try queue.close()
        }
        let tokenGrowth = Self.encodedBlurb.utf8.count - Self.plainBlurb.utf8.count
        let sizeReport = [
            "File size after VACUUM: old \(sizes["old"] ?? 0) bytes, new \(sizes["new"] ?? 0) bytes, added \((sizes["new"] ?? 0) - (sizes["old"] ?? 0)) bytes.",
            "The entries stored: \(entryBytes) bytes; each encoded text is \(tokenGrowth) bytes longer than its plain form.",
            "No index added (v121 adds columns only).",
        ]
        try sizeReport.joined(separator: "\n").write(to: root.appendingPathComponent("size.txt"), atomically: true, encoding: .utf8)
    }
}
