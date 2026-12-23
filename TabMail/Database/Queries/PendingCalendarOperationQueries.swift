/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Every query of `pendingCalendarOperation`, the queue of calendar changes waiting for the
/// provider. The table has no index but its primary key: it holds the changes still queued and
/// the failed ones the user has not dismissed, never a set that grows with mail.
enum PendingCalendarOperationQueries {

    /// One operation by its id, or nil when it has left the queue.
    ///
    /// Reads: pendingCalendarOperation, by primary key.
    /// Cost: SEEK
    /// Runs: inside a write before each update of a row, and in a read before each queued operation runs.
    /// Warning: none
    static func row(_ db: Database, id: String) throws -> PendingCalendarOperation? {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation.fetchOne(db, key: id)
        }
    }

    /// The queued operations, oldest first: what a drain runs.
    ///
    /// Reads: pendingCalendarOperation, the whole table with a sort (no index on status).
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in a read, up to three times a drain.
    /// Warning: the table keeps failed rows until they are dismissed or reclaimed, so it is small only while those run.
    static func queuedRows(_ db: Database) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation
                .filter(Column("status") == PendingStatus.queued.rawValue)
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    /// The failed operations, oldest first: what the inbox's failure banners show.
    ///
    /// Reads: pendingCalendarOperation, the whole table with a sort (no index on status).
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in a read, on every inbox appearance and after a drain that changed one.
    /// Warning: none
    static func failedRows(_ db: Database) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation
                .filter(Column("status") == PendingStatus.failed.rawValue)
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    /// The operations still in the queue, running ones included, oldest first.
    ///
    /// Reads: pendingCalendarOperation, the whole table with a sort (no index on status).
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in the same read as `failedRows`.
    /// Warning: none
    static func waitingRows(_ db: Database) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation
                .filter([PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue].contains(Column("status")))
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    /// `waitingRows(_:)` of one account.
    ///
    /// Reads: pendingCalendarOperation, the whole table with a sort (no index on accountId or status).
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in a read, when a calendar tool's change is still queued.
    /// Warning: none
    static func waitingRowsOfAccount(_ db: Database, accountId: String) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation
                .filter(Column("accountId") == accountId)
                .filter([PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue].contains(Column("status")))
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    /// Every operation of one account, whatever its status.
    ///
    /// Reads: pendingCalendarOperation, the whole table (no index on accountId).
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in a read for Settings, and inside the account-removal write.
    /// Warning: none
    static func rowsOfAccount(_ db: Database, accountId: String) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation.filter(Column("accountId") == accountId).fetchAll(db)
        }
    }

    /// The operations with these ids.
    ///
    /// Reads: pendingCalendarOperation, by primary key for each id.
    /// Cost: BOUNDED: calendar ops: queued + retired within retention
    /// Runs: in a read, at the start of the reclaim of failed operations.
    /// Warning: one SQL argument an id, so the caller passes a short list.
    static func rows(_ db: Database, ids: [String]) throws -> [PendingCalendarOperation] {
        try QueryTiming.measure(Self.self, #function) {
            try PendingCalendarOperation.filter(keys: ids).fetchAll(db)
        }
    }

    /// The id of every operation, whatever its status.
    ///
    /// Reads: pendingCalendarOperation, the whole table.
    /// Cost: BOUNDED: queued + undismissed failed calendar ops
    /// Runs: in a read, at the start of every drain.
    /// Warning: none
    static func allIds(_ db: Database) throws -> Set<String> {
        try QueryTiming.measure(Self.self, #function) {
            try String.fetchSet(db, sql: "SELECT id FROM pendingCalendarOperation")
        }
    }

    /// The id of every operation of one account.
    ///
    /// Reads: pendingCalendarOperation, the whole table (no index on accountId).
    /// Cost: BOUNDED: queued calendar ops
    /// Runs: inside the account-removal write.
    /// Warning: none
    static func idsOfAccount(_ db: Database, accountId: String) throws -> [String] {
        try QueryTiming.measure(Self.self, #function) {
            try String.fetchAll(
                db, sql: "SELECT id FROM pendingCalendarOperation WHERE accountId = ?", arguments: [accountId])
        }
    }

    /// Up to `limit` failed operations created before `cutoff`, without those in `sparedIds`.
    ///
    /// Reads: pendingCalendarOperation, the whole table (no index on status or createdAt).
    /// Cost: BOUNDED: calendar ops: queued + retired within retention
    /// Runs: inside a write, once a chunk of the reclaim.
    /// Warning: one SQL argument a spared id, so the caller passes a short list.
    static func expiredFailedIds(
        _ db: Database, before cutoff: Date, sparing sparedIds: [String], limit: Int
    ) throws -> [String] {
        try QueryTiming.measure(Self.self, #function) {
            let spared = sparedIds.isEmpty ? "" : "AND id NOT IN (\(sparedIds.map { _ in "?" }.joined(separator: ",")))"
            return try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM pendingCalendarOperation
                    WHERE status = ? AND createdAt < ? \(spared)
                    LIMIT ?
                    """,
                arguments: [PendingStatus.failed.rawValue, cutoff] + StatementArguments(sparedIds) + [limit])
        }
    }

    /// Adds one operation to the queue.
    ///
    /// Writes: pendingCalendarOperation, one row.
    /// Cost: SEEK
    /// Runs: inside a write, once for each operation one confirmation queues.
    /// Warning: none
    static func addRow(_ db: Database, _ row: PendingCalendarOperation) throws {
        try QueryTiming.measure(Self.self, #function) {
            try row.insert(db)
        }
    }

    /// Stores every column of one operation, adding the row when it is gone.
    ///
    /// Writes: pendingCalendarOperation, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside a write, before each queued operation runs.
    /// Warning: it brings back a row deleted since `row` was read.
    static func saveRow(_ db: Database, _ row: PendingCalendarOperation) throws {
        try QueryTiming.measure(Self.self, #function) {
            _ = try row.save(db)
        }
    }

    /// Stores every column of one operation; throws when the row is gone.
    ///
    /// Writes: pendingCalendarOperation, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside the write that read the row.
    /// Warning: it overwrites every column, so `row` must come from the same write.
    static func updateRow(_ db: Database, _ row: PendingCalendarOperation) throws {
        try QueryTiming.measure(Self.self, #function) {
            try row.update(db)
        }
    }

    /// Stores only the arguments of one operation; throws when the row is gone.
    ///
    /// Writes: pendingCalendarOperation.argumentsJSON, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside the write that read the row.
    /// Warning: none
    static func updateArguments(_ db: Database, _ row: PendingCalendarOperation) throws {
        try QueryTiming.measure(Self.self, #function) {
            try row.update(db, columns: ["argumentsJSON"])
        }
    }

    /// Stores the status and retry count of one operation, and its arguments only when they changed.
    ///
    /// Writes: pendingCalendarOperation.status, retryCount and argumentsJSON, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside the write that read the row, when an attempt goes back to the queue.
    /// Warning: none
    static func updateForRetry(_ db: Database, _ row: PendingCalendarOperation, argumentsChanged: Bool) throws {
        try QueryTiming.measure(Self.self, #function) {
            var columns = ["status", "retryCount"]
            if argumentsChanged { columns.append("argumentsJSON") }
            try row.update(db, columns: columns)
        }
    }

    /// Returns every running operation to the queue: at launch, only an earlier process can own one.
    ///
    /// Writes: pendingCalendarOperation.status, the whole table (no index on status).
    /// Cost: BOUNDED: calendar op queue: queued + retained failed rows
    /// Runs: inside a write, once a launch.
    /// Warning: none
    static func requeueRunningRows(_ db: Database) throws {
        try QueryTiming.measure(Self.self, #function) {
            try db.execute(
                sql: "UPDATE pendingCalendarOperation SET status = ? WHERE status = ?",
                arguments: [PendingStatus.queued.rawValue, PendingStatus.inFlight.rawValue])
        }
    }

    /// Deletes one operation, whatever its status.
    ///
    /// Writes: pendingCalendarOperation, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside a write, after the provider confirmed the operation.
    /// Warning: none
    static func deleteRow(_ db: Database, id: String) throws {
        try QueryTiming.measure(Self.self, #function) {
            _ = try PendingCalendarOperation.deleteOne(db, key: id)
        }
    }

    /// Deletes one operation if it failed.
    ///
    /// Writes: pendingCalendarOperation, one row by primary key.
    /// Cost: SEEK
    /// Runs: inside a write, when the user dismisses a failure.
    /// Warning: none
    static func deleteFailedRow(_ db: Database, id: String) throws {
        try QueryTiming.measure(Self.self, #function) {
            _ = try PendingCalendarOperation
                .filter(Column("id") == id)
                .filter(Column("status") == PendingStatus.failed.rawValue)
                .deleteAll(db)
        }
    }

    /// Deletes the operations with these ids.
    ///
    /// Writes: pendingCalendarOperation, by primary key for each id.
    /// Cost: BOUNDED: calendar ops: queued + retired within retention
    /// Runs: inside the write that selected them, once a chunk of the reclaim.
    /// Warning: one SQL argument an id, so the caller passes one chunk.
    static func deleteRows(_ db: Database, ids: [String]) throws {
        try QueryTiming.measure(Self.self, #function) {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM pendingCalendarOperation WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids))
        }
    }

    /// Deletes every operation of one account.
    ///
    /// Writes: pendingCalendarOperation, the whole table (no index on accountId).
    /// Cost: BOUNDED: queued calendar ops
    /// Runs: inside the write that clears the demo account.
    /// Warning: none
    static func deleteRowsOfAccount(_ db: Database, accountId: String) throws {
        try QueryTiming.measure(Self.self, #function) {
            try db.execute(sql: "DELETE FROM pendingCalendarOperation WHERE accountId = ?", arguments: [accountId])
        }
    }

    /// Deletes every operation.
    ///
    /// Writes: pendingCalendarOperation, the whole table.
    /// Cost: BOUNDED: queued calendar ops
    /// Runs: inside the write that clears the app's data.
    /// Warning: none
    static func deleteAllRows(_ db: Database) throws {
        try QueryTiming.measure(Self.self, #function) {
            try db.execute(sql: "DELETE FROM pendingCalendarOperation")
        }
    }
}
