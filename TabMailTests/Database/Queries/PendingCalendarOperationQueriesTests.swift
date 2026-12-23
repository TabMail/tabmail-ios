/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Each function of `PendingCalendarOperationQueries` against the statement it replaced (#1451):
/// the same result, the same SQL and arguments in the same order, and the same table afterwards.
/// The replaced code is kept here as it was, with its values filled in.
@Suite("The calendar queue's query functions run the statements they replaced")
struct PendingCalendarOperationQueriesTests {
    typealias Queries = PendingCalendarOperationQueries
    typealias Operation = PendingCalendarOperation

    // MARK: - Fixture

    static let accountA = "acc-a", accountB = "acc-b"
    /// Whole seconds, so a stored date reads back equal.
    static let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 86_400 * 30).rounded())

    static func operation(_ id: String, _ status: PendingStatus, account: String, minute: Int) -> Operation {
        var row = Operation(operationType: .edit, accountId: account, eventId: "event-\(id)",
                            calendarId: "calendar-\(id)", arguments: ["summary": .string("title \(id)")],
                            eventTitle: "title \(id)")
        row.id = id
        row.status = status.rawValue
        row.createdAt = start.addingTimeInterval(Double(minute) * 60)
        row.retryCount = minute
        if status == .failed { row.failureReason = "reason \(id)" }
        return row
    }

    /// Both accounts hold every status; the insertion order is not the creation order.
    static let rows: [Operation] = [
        operation("a-queued-late", .queued, account: accountA, minute: 9),
        operation("a-queued-early", .queued, account: accountA, minute: 2),
        operation("a-running", .inFlight, account: accountA, minute: 5),
        operation("a-failed-late", .failed, account: accountA, minute: 8),
        operation("a-failed-early", .failed, account: accountA, minute: 1),
        operation("a-cancelled", .cancelled, account: accountA, minute: 3),
        operation("b-queued", .queued, account: accountB, minute: 4),
        operation("b-running", .inFlight, account: accountB, minute: 7),
        operation("b-failed", .failed, account: accountB, minute: 6),
        operation("b-cancelled", .cancelled, account: accountB, minute: 10),
    ]

    private static func fixture() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try AppDatabase.runMigrations(on: queue)
        try queue.write { db in
            for (id, address) in [(accountA, "a@example.com"), (accountB, "b@example.com")] {
                var account = Account(emailAddress: address, displayName: "Test", provider: .gmail)
                account.id = id
                try account.insert(db)
            }
            for row in rows { try row.insert(db) }
        }
        return queue
    }

    private struct Outcome: Equatable {
        var result = ""
        var error: String?
        var statements: [String] = []
        var changes = 0
        var table: [String] = []
    }

    private final class Tape { var statements: [String] = [] }

    /// `body` on its own copy of the fixture: what it returned or threw, ran, changed and left behind.
    private static func outcome(_ body: (Database) throws -> String) throws -> Outcome {
        try fixture().writeWithoutTransaction { db in
            var outcome = Outcome()
            let tape = Tape(), before = db.totalChangesCount
            db.trace(options: .statement) { tape.statements.append($0.expandedDescription) }
            do { outcome.result = try body(db) } catch { outcome.error = "\(error)" }
            db.trace(options: [])
            outcome.statements = tape.statements
            outcome.changes = db.totalChangesCount - before
            outcome.table = try dump(Row.fetchAll(db, sql: "SELECT * FROM pendingCalendarOperation ORDER BY id"))
            return outcome
        }
    }

    private static func dump(_ rows: [Row]) -> [String] { rows.map(\.description) }

    /// A result's rows, every column of each, in order.
    private static func text(_ rows: [Operation]) throws -> String {
        try rows.map { "\(try $0.databaseDictionary.sorted { $0.key < $1.key })" }.joined(separator: "\n")
    }

    /// Runs both sides and compares them. `rows` is how many rows a read returns or a write
    /// changes, so neither side can pass by doing nothing.
    private static func expectSame(
        _ rows: Int, old: (Database) throws -> String, new: (Database) throws -> String,
        _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let was = try outcome(old), now = try outcome(new)
        #expect(now == was, comment, sourceLocation: sourceLocation)
        #expect(!was.statements.isEmpty, "the replaced code ran nothing", sourceLocation: sourceLocation)
        let counted = was.changes > 0 ? was.changes : was.result.isEmpty ? 0 : was.result.split(separator: "\n").count
        #expect(counted == rows, comment, sourceLocation: sourceLocation)
    }

    private static func expectSameRows(
        _ rows: Int, old: (Database) throws -> [Operation], new: (Database) throws -> [Operation],
        _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        try expectSame(rows, old: { try text(old($0)) }, new: { try text(new($0)) }, comment, sourceLocation: sourceLocation)
    }

    // MARK: - Reads

    @Test("One operation by id", arguments: [("a-running", 1), ("missing", 0)])
    func row(_ id: String, _ found: Int) throws {
        try Self.expectSameRows(found,
            old: { db in [try PendingCalendarOperation.fetchOne(db, key: id)].compactMap { $0 } },
            new: { db in [try Queries.row(db, id: id)].compactMap { $0 } })
    }

    @Test("The queued operations, oldest first")
    func queuedRows() throws {
        try Self.expectSameRows(3,
            old: { db in
                try PendingCalendarOperation
                    .filter(Column("status") == PendingStatus.queued.rawValue)
                    .order(Column("createdAt").asc)
                    .fetchAll(db)
            }, new: { try Queries.queuedRows($0) })
    }

    @Test("The failed operations, oldest first")
    func failedRows() throws {
        try Self.expectSameRows(3,
            old: { db in
                try PendingCalendarOperation
                    .filter(Column("status") == PendingStatus.failed.rawValue)
                    .order(Column("createdAt").asc)
                    .fetchAll(db)
            }, new: { try Queries.failedRows($0) })
    }

    @Test("The operations still in the queue, oldest first")
    func waitingRows() throws {
        try Self.expectSameRows(5,
            old: { db in
                try PendingCalendarOperation
                    .filter([PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue].contains(Column("status")))
                    .order(Column("createdAt").asc)
                    .fetchAll(db)
            }, new: { try Queries.waitingRows($0) })
    }

    @Test("One account's operations still in the queue", arguments: [(accountA, 3), (accountB, 2), ("missing", 0)])
    func waitingRowsOfAccount(_ account: String, _ found: Int) throws {
        try Self.expectSameRows(found,
            old: { db in
                try PendingCalendarOperation
                    .filter(Column("accountId") == account)
                    .filter([PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue].contains(Column("status")))
                    .order(Column("createdAt").asc)
                    .fetchAll(db)
            }, new: { try Queries.waitingRowsOfAccount($0, accountId: account) })
    }

    @Test("Every operation of one account", arguments: [(accountA, 6), (accountB, 4), ("missing", 0)])
    func rowsOfAccount(_ account: String, _ found: Int) throws {
        try Self.expectSameRows(found,
            old: { try PendingCalendarOperation.filter(Column("accountId") == account).fetchAll($0) },
            new: { try Queries.rowsOfAccount($0, accountId: account) })
    }

    @Test("The operations with given ids", arguments: [(["b-failed", "missing", "a-running"], 2), (["missing"], 0), ([], 0)])
    func rowsWithIds(_ ids: [String], _ found: Int) throws {
        let was = try Self.outcome { try Self.text(PendingCalendarOperation.filter(keys: ids).fetchAll($0)) }
        let now = try Self.outcome { try Self.text(Queries.rows($0, ids: ids)) }
        #expect(now == was)
        #expect(was.result.split(separator: "\n").count == found)
    }

    @Test("The id of every operation")
    func allIds() throws {
        try Self.expectSame(10,
            old: { try String.fetchSet($0, sql: "SELECT id FROM pendingCalendarOperation").sorted().joined(separator: "\n") },
            new: { try Queries.allIds($0).sorted().joined(separator: "\n") })
    }

    @Test("The id of every operation of one account", arguments: [(accountA, 6), (accountB, 4), ("missing", 0)])
    func idsOfAccount(_ account: String, _ found: Int) throws {
        try Self.expectSame(found,
            old: { db in
                try String.fetchAll(
                    db, sql: "SELECT id FROM pendingCalendarOperation WHERE accountId = ?", arguments: [account])
                    .joined(separator: "\n")
            }, new: { try Queries.idsOfAccount($0, accountId: account).joined(separator: "\n") })
    }

    @Test("The failed operations a reclaim takes, with and without spared ids and at the limit", arguments: [
        ([], 100, 100, 3), (["a-failed-early"], 100, 100, 2), (["a-failed-early", "b-failed"], 100, 100, 1),
        ([], 100, 2, 2), ([], 6, 100, 1), ([], 0, 100, 0),
    ])
    func expiredFailedIds(_ spared: [String], _ minute: Int, _ limit: Int, _ found: Int) throws {
        let cutoff = Self.start.addingTimeInterval(Double(minute) * 60)
        try Self.expectSame(found,
            old: { db in
                let sparedSQL = spared.isEmpty ? "" : "AND id NOT IN (\(spared.map { _ in "?" }.joined(separator: ",")))"
                return try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM pendingCalendarOperation
                        WHERE status = ? AND createdAt < ? \(sparedSQL)
                        LIMIT ?
                        """,
                    arguments: [PendingStatus.failed.rawValue, cutoff] + StatementArguments(spared) + [limit])
                    .joined(separator: "\n")
            }, new: { try Queries.expiredFailedIds($0, before: cutoff, sparing: spared, limit: limit).joined(separator: "\n") })
    }

    // MARK: - Writes

    /// A stored row with every column the functions may write changed, or one that is not stored.
    private static func changed(_ id: String) -> Operation {
        var row = operation(id, .inFlight, account: accountB, minute: 40)
        row.failureReason = "changed"
        row.argumentsJSON = #"{"summary":"changed"}"#
        return row
    }

    @Test("Adding an operation; a stored id is refused", arguments: [("new", 1), ("a-running", 0)])
    func addRow(_ id: String, _ written: Int) throws {
        let row = Self.changed(id)
        try Self.expectSame(written, old: { try row.insert($0); return "" }, new: { try Queries.addRow($0, row); return "" })
        #expect(try Self.outcome { try Queries.addRow($0, row); return "" }.error != nil || written == 1)
    }

    @Test("Saving an operation updates it, or adds it when it is gone", arguments: ["a-running", "missing"])
    func saveRow(_ id: String) throws {
        let row = Self.changed(id)
        try Self.expectSame(1, old: { _ = try row.save($0); return "" }, new: { try Queries.saveRow($0, row); return "" })
    }

    @Test("Updating every column; a missing row throws", arguments: [("a-running", 1), ("missing", 0)])
    func updateRow(_ id: String, _ written: Int) throws {
        let row = Self.changed(id)
        try Self.expectSame(written, old: { try row.update($0); return "" }, new: { try Queries.updateRow($0, row); return "" })
        #expect((try Self.outcome { try Queries.updateRow($0, row); return "" }.error == nil) == (written == 1))
    }

    @Test("Updating only the arguments; a missing row throws", arguments: [("a-running", 1), ("missing", 0)])
    func updateArguments(_ id: String, _ written: Int) throws {
        let row = Self.changed(id)
        try Self.expectSame(written,
            old: { try row.update($0, columns: ["argumentsJSON"]); return "" },
            new: { try Queries.updateArguments($0, row); return "" })
        #expect((try Self.outcome { try Queries.updateArguments($0, row); return "" }.error == nil) == (written == 1))
    }

    @Test("Returning an attempt to the queue writes the arguments only when they changed", arguments: [true, false])
    func updateForRetry(_ argumentsChanged: Bool) throws {
        let row = Self.changed("a-running")
        try Self.expectSame(1,
            old: { db in
                var columns = ["status", "retryCount"]
                if argumentsChanged {
                    columns.append("argumentsJSON")
                }
                try row.update(db, columns: columns)
                return ""
            }, new: { try Queries.updateForRetry($0, row, argumentsChanged: argumentsChanged); return "" })
    }

    @Test("Running operations return to the queue at launch")
    func requeueRunningRows() throws {
        try Self.expectSame(2,
            old: { db in
                try db.execute(
                    sql: "UPDATE pendingCalendarOperation SET status = ? WHERE status = ?",
                    arguments: [PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue])
                return ""
            }, new: { try Queries.requeueRunningRows($0); return "" })
    }

    @Test("Deleting one operation", arguments: [("a-running", 1), ("missing", 0)])
    func deleteRow(_ id: String, _ deleted: Int) throws {
        try Self.expectSame(deleted,
            old: { _ = try PendingCalendarOperation.deleteOne($0, key: id); return "" },
            new: { try Queries.deleteRow($0, id: id); return "" })
    }

    @Test("Dismissing deletes the operation only when it failed", arguments: [("a-failed-early", 1), ("a-running", 0), ("missing", 0)])
    func deleteFailedRow(_ id: String, _ deleted: Int) throws {
        try Self.expectSame(deleted,
            old: { db in
                _ = try PendingCalendarOperation
                    .filter(Column("id") == id)
                    .filter(Column("status") == PendingStatus.failed.rawValue)
                    .deleteAll(db)
                return ""
            }, new: { try Queries.deleteFailedRow($0, id: id); return "" })
    }

    @Test("Deleting the operations with given ids", arguments: [(["a-failed-early", "missing", "b-failed"], 2), (["missing"], 0), ([], 0)])
    func deleteRowsWithIds(_ ids: [String], _ deleted: Int) throws {
        try Self.expectSame(deleted,
            old: { db in
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                try db.execute(
                    sql: "DELETE FROM pendingCalendarOperation WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(ids))
                return ""
            }, new: { try Queries.deleteRows($0, ids: ids); return "" })
    }

    @Test("Deleting one account's operations", arguments: [(accountA, 6), (accountB, 4), ("missing", 0)])
    func deleteRowsOfAccount(_ account: String, _ deleted: Int) throws {
        try Self.expectSame(deleted,
            old: { db in
                try db.execute(sql: "DELETE FROM pendingCalendarOperation WHERE accountId = ?", arguments: [account])
                return ""
            }, new: { try Queries.deleteRowsOfAccount($0, accountId: account); return "" })
    }

    @Test("Deleting every operation")
    func deleteAllRows() throws {
        try Self.expectSame(10,
            old: { try $0.execute(sql: "DELETE FROM pendingCalendarOperation"); return "" },
            new: { try Queries.deleteAllRows($0); return "" })
    }
}
