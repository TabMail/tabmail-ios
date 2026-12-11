/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The UIDVALIDITY reset's oversized-flag clear (`BodyFetchProcessor.clearBodyMetadataOversized`)
/// selects by `accountId` and `folderPath` and plans on the deferred index
/// `messageHeader_backfillProgress` (#1401), which holds the flag: it walks the account's
/// index entries and reads a table row only for a flagged message. Selecting by `folderId`
/// instead was measured slower on large folders (it reads every row of the folder from the
/// table), so the statement stays as it is (#1394). Before the deferred indexes are built it
/// still seeks an account index; it never scans the table.
@Suite("The reset's oversized clear seeks the account's index entries", .serialized)
struct OversizedClearPlanTests {

    static let deferredIndex = "messageHeader_backfillProgress"

    /// The small proof database (four accounts, INBOX/Archive/Sent/Trash each, the deferred
    /// indexes built), with a share of pending bodies flagged oversized.
    static func makeDatabase() throws -> (DatabaseQueue, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oversized-clear-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("db.sqlite")
        try DBProof.build(at: url, shape: .small, anchor: Date())
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: """
                UPDATE messageHeader SET bodyMetadataOversized = rowid % 30 = 0
                WHERE headerComplete = 1 AND bodyComplete = 0
                """)
        }
        return (queue, dir)
    }

    /// The statement the production function runs, captured from the connection's trace.
    static func productionStatement(_ db: Database) throws -> String {
        final class Box: @unchecked Sendable { var sql: [String] = [] }
        let box = Box()
        db.trace(options: .statement) { event in
            if case let .statement(statement) = event { box.sql.append(statement.sql) }
        }
        try BodyFetchProcessor.clearBodyMetadataOversized(db, accountId: DBProof.accountId(0), folderPath: "Archive")
        db.trace(options: [])
        let updates = box.sql.filter { $0.contains("bodyMetadataOversized = 0") }
        #expect(updates.count == 1, "one UPDATE ran: \(box.sql)")
        return updates.first ?? ""
    }

    static func plan(of statistics: DBProof.Statistics, dropping index: String?) throws -> [String] {
        let (queue, dir) = try makeDatabase()
        defer { try? queue.close(); try? FileManager.default.removeItem(at: dir) }
        try queue.write { db in
            if let index { try db.execute(sql: "DROP INDEX \(index)") }
            try DBProof.apply(statistics, to: db)
        }
        var details: [String] = []
        try queue.inTransaction { db in
            let sql = try productionStatement(db)
            details = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: [DBProof.accountId(0), "Archive"])
                .map { $0["detail"] as String }
            return .rollback
        }
        return details
    }

    @Test("With the deferred indexes built, the clear seeks messageHeader_backfillProgress by account and scans nothing",
          arguments: DBProof.Statistics.allCases)
    func seeksTheBackfillProgressIndex(statistics: DBProof.Statistics) throws {
        let plan = try Self.plan(of: statistics, dropping: nil)
        #expect(plan.contains { $0.hasPrefix("SEARCH messageHeader USING INDEX \(Self.deferredIndex) (accountId=?") },
                "\(statistics.label): \(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN") }, "\(statistics.label): the clear scans: \(plan)")
    }

    @Test("Before the deferred indexes are built, the clear still seeks an account index and scans nothing",
          arguments: DBProof.Statistics.allCases)
    func seeksAnAccountIndexWithoutTheDeferredOne(statistics: DBProof.Statistics) throws {
        let plan = try Self.plan(of: statistics, dropping: Self.deferredIndex)
        #expect(plan.contains { $0.hasPrefix("SEARCH messageHeader USING") && $0.contains("(accountId=?") },
                "\(statistics.label): \(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN") }, "\(statistics.label): the clear scans: \(plan)")
    }
}
