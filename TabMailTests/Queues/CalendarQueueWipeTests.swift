/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import Testing
@testable import TabMail

/// What the wipe of the app's data does to the calendar queue.
@Suite("The data wipe on queued calendar operations")
struct CalendarQueueWipeTests {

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
