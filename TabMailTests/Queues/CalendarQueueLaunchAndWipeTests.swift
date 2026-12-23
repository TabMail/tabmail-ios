/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// What two whole-table writers do to the calendar queue: the launch, and the wipe of the app's data.
@Suite("The launch and the data wipe on queued calendar operations")
struct CalendarQueueLaunchAndWipeTests {

    private static let statuses: [PendingStatus] = [.queued, .inFlight, .failed, .cancelled]

    private static func insertRows(_ db: Database) throws {
        for (id, address) in [("acc-a", "a@example.com"), ("acc-b", "b@example.com")] {
            var account = Account(emailAddress: address, displayName: "Test", provider: .gmail)
            account.id = id
            try account.insert(db)
            for status in statuses {
                var op = PendingCalendarOperation(
                    operationType: .edit, accountId: id, eventId: "event", calendarId: "primary",
                    arguments: ["title": .string("Moved")])
                op.id = "\(id)-\(status.rawValue)"
                op.status = status.rawValue
                try op.insert(db)
            }
        }
    }

    private static func statusById(_ db: Database) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try PendingCalendarOperation.fetchAll(db).map { ($0.id, $0.status) })
    }

    /// INVARIANT: an operation the previous process was sending is sent again after a relaunch;
    /// every other operation keeps its state.
    @Test("A launch returns the operations that were being sent to the queue and changes no other")
    func launchRequeuesOnlyRunningOperations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("launch.sqlite").path)
        defer { TestDatabaseTeardown.retire(pool: pool, directory: directory) }
        _ = try AppDatabase(dbPool: pool)
        try pool.write { try Self.insertRows($0) }
        var expected = try pool.read { try Self.statusById($0) }
        #expect(expected.count == 8)
        for account in ["acc-a", "acc-b"] { expected["\(account)-\(PendingStatus.inFlight.rawValue)"] = PendingStatus.queued.rawValue }

        _ = try AppDatabase(dbPool: pool)

        #expect(try pool.read { try Self.statusById($0) } == expected)
    }

    @Test("The wipe of the app's data leaves no calendar operation, whatever its account and state")
    func wipeDeletesEveryOperation() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.runMigrations(on: queue)
        try queue.write { try Self.insertRows($0) }
        #expect(try queue.read { try PendingCalendarOperation.fetchCount($0) } == 8)

        // Foreign keys off, so the accounts' own delete cannot take the rows along.
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.inTransaction {
                try AppDataWiper.wipeRowsTxn(db)
                return .commit
            }
        }

        #expect(try queue.read { try PendingCalendarOperation.fetchCount($0) } == 0)
    }
}
