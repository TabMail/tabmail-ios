/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #1596: a calendar-only account (CalDAV, or Google, Outlook or iCloud added for its calendar
/// only) has no mail to send with, so it is never the account a new email starts from: a removal
/// of the primary never elects it, and the compose start skips it even where an older build made
/// it primary.
@Suite("The primary account is a mail account", .serialized, .processGlobalState)
struct PrimaryAccountMailOnlyTests {
    static func account(_ id: String, primary: Bool = false, calendarOnly: Bool = false, minutesAgo: Double) -> Account {
        var account = Account(emailAddress: "\(id)@example.com", displayName: id, provider: .imap)
        account.id = id
        account.isPrimary = primary
        account.calendarOnly = calendarOnly
        account.createdAt = Date().addingTimeInterval(-minutesAgo * 60)
        return account
    }

    static func primaries(_ pool: DatabasePool) throws -> [String] {
        try pool.read { db in try String.fetchAll(db, sql: "SELECT id FROM account WHERE isPrimary = 1 ORDER BY id") }
    }

    @Test("Removing the primary elects the oldest mail account, passing over an older calendar-only one and a newer mail one")
    func removalElectsAMailAccount() throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        try pool.write { db in
            try Self.account("calendar", calendarOnly: true, minutesAgo: 40).insert(db)
            try Self.account("first-mail", primary: true, minutesAgo: 30).insert(db)
            // Inserted before the older one, so only the creation time picks "second-mail".
            try Self.account("third-mail", minutesAgo: 10).insert(db)
            try Self.account("second-mail", minutesAgo: 20).insert(db)
        }
        try pool.write { db in try AccountManager.removeAccountRowsTxn(db, accountId: "first-mail", wasPrimary: true) }
        #expect(try Self.primaries(pool) == ["second-mail"], "the oldest mail account, not the older calendar-only one or the newer mail one")
        let start = try pool.read { db in try Account.primary(in: db) }
        #expect(start?.id == "second-mail", "a new email starts from it")
    }

    @Test("Removing the last mail account leaves no primary, and a new email has no account to start from")
    func removalWithNoMailAccountLeftElectsNone() throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        try pool.write { db in
            try Self.account("calendar", calendarOnly: true, minutesAgo: 40).insert(db)
            try Self.account("mail", primary: true, minutesAgo: 30).insert(db)
        }
        try pool.write { db in try AccountManager.removeAccountRowsTxn(db, accountId: "mail", wasPrimary: true) }
        #expect(try Self.primaries(pool).isEmpty, "a calendar-only account is never elected")
        let start = try pool.read { db in try Account.primary(in: db) }
        #expect(start == nil, "no mail account: no start, never the calendar-only one")
    }

    @Test("A new email never starts from a calendar-only account, even one an older build made primary")
    func composeStartSkipsCalendarOnly() throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        try pool.write { db in
            try Self.account("calendar", primary: true, calendarOnly: true, minutesAgo: 40).insert(db)
            try Self.account("older-mail", minutesAgo: 30).insert(db)
            try Self.account("newer-mail", minutesAgo: 20).insert(db)
        }
        let start = try pool.read { db in try Account.primary(in: db) }
        #expect(start?.id == "older-mail", "the oldest mail account, not the calendar-only primary")
        try pool.write { db in try db.execute(sql: "UPDATE account SET isPrimary = 1 WHERE id = 'newer-mail'") }
        let chosen = try pool.read { db in try Account.primary(in: db) }
        #expect(chosen?.id == "newer-mail", "a primary mail account wins over the oldest")
    }
}
