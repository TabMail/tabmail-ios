/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
@testable import TabMail

/// **A chat link's number survives a relaunch while a saved turn names it.**
/// A saved `chatTurn` keeps raw `[Email](N)`, or after its session expired the
/// display form `[📧 Subject](tabmail://email/N)` (`ChatStore.dereferenceSessionTurns`):
/// either way the chip resolves N on tap and the turn goes back to the model as context. So no path may free N, or hand it to
/// another email, after a relaunch, while a saved turn still names it. The numbers no
/// saved turn names go at that load, the one moment when nothing holds a number (#2445).
/// A fresh `ChatIdTranslator(dropsUnnamedNumbers: true)`, made as the app's own list is, is the relaunch:
/// it loads from the database on its first use, with nothing carried over in memory.
///
/// `.serialized`, `.processGlobalState`: each test installs its own database as
/// `AppDatabase.shared` (`FolderEpochTestFixture.makeAppDB`), so no other suite's
/// `chatIdMapping` or `chatTurn` rows change which numbers are the highest stored.
@Suite("ChatIdTranslator numbers named by saved turns across a relaunch", .serialized, .processGlobalState)
struct ChatIdTranslatorRelaunchTests {

    /// How a saved turn names a number: `raw` as the model wrote it, `display` as an
    /// expired session's turn holds it, and `shorthand` as a live session's turn is
    /// saved when the model wrote `unique_id: N`: the raw text, which no link
    /// pattern reads, with the chip only in `renderedContent`.
    static let forms = ["raw", "display", "shorthand"]

    /// An assistant turn of an email's chat whose text names `numbers`.
    private func savedTurn(naming numbers: [Int], form: String = "raw", thinking: String? = nil) -> ChatTurn {
        func joined(_ each: (Int) -> String) -> String { numbers.map(each).joined(separator: " and ") }
        let chips = joined { "[📧 Quarterly plan](tabmail://email/\($0))" }
        let text: String, rendered: String?
        switch form {
        case "display": (text, rendered) = (chips, nil)
        case "shorthand": (text, rendered) = (joined { "unique_id: \($0)" }, "See \(chips).")
        default: (text, rendered) = (joined { "[Email](\($0))" }, nil)
        }
        return ChatTurn(
            id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000,
            role: "assistant", content: "See \(text).", userMessage: nil, type: "normal",
            chars: text.count, renderedContent: rendered, sessionId: "email:relaunch-\(UUID().uuidString)",
            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: thinking, privacyValues: "[]")
    }

    private func storedRealId(_ numericId: Int) async throws -> String? {
        try await AppDatabase.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [numericId])
        }
    }

    /// One long run can leave thousands of numbers. The next start keeps those a saved turn
    /// names, drops the rest in one go with their events' calendars, and gives none again.
    @Test("A relaunch drops thousands of numbers no saved turn names, keeps the named ones, and gives none again", arguments: forms)
    func aRelaunchDropsUnnamedNumbers(_ form: String) async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let count = 5_000, lowest = 1, event = 2, unnamedEvent = 3
        @Sendable func realId(_ number: Int) -> String {
            [event, unnamedEvent].contains(number)
                ? CompoundEventId.make(accountId: "acct-relaunch", eventId: "event-\(number)")
                : MessageIdentity.headerId(accountId: "acct-relaunch", folderPath: "INBOX", messageId: "\(number)")
        }
        let turn = savedTurn(naming: [lowest, event, count], form: form)
        try await pool.write { db in
            for number in 1...count {
                try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [number, realId(number)])
            }
            for number in [event, unnamedEvent] {
                try db.execute(
                    sql: "INSERT INTO chatEventCalendar (compoundId, accountId, calendarId, calendarName) VALUES (?, 'acct-relaunch', 'cal', 'Work')",
                    arguments: [realId(number)])
            }
            // An event's row must not go before its calendar: the next start finds the calendar by the row.
            try db.execute(sql: """
                CREATE TRIGGER calendarFirst BEFORE DELETE ON chatIdMapping
                WHEN EXISTS(SELECT 1 FROM chatEventCalendar WHERE compoundId = OLD.realId)
                BEGIN SELECT RAISE(ABORT, 'the calendar is still there'); END
                """)
            try turn.insert(db)
        }

        let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
        for named in [lowest, event, count] {
            let opened = await relaunched.toRealId(named)
            #expect(opened == realId(named), "named number \(named) no longer opens its own: \(String(describing: opened))")
        }
        let dropped = await relaunched.toRealId(4)
        #expect(dropped == nil)
        let (rows, calendars) = try await pool.read { db in
            (try Int.fetchAll(db, sql: "SELECT numericId FROM chatIdMapping ORDER BY numericId"),
             try String.fetchAll(db, sql: "SELECT compoundId FROM chatEventCalendar"))
        }
        #expect(rows == [lowest, event, count], "\(rows.count) stored numbers are left")
        #expect(calendars == [realId(event)], "the stored event calendars: \(calendars)")

        // Neither a new email nor a dropped one gets a number that was given before.
        for address in [realId(count + 1), realId(4)] {
            let next = await relaunched.toNumericId(address)
            #expect(next > count, "a number given before was handed out again: \(next)")
        }
    }

    /// The reasoning saved with an answer goes back to the assistant with each later request, and can name a number the
    /// answer doesn't. A start that gives no number must not make the next one count from lower down (#2445).
    @Test("After a start that gave no number, the next start gives no old number to a new email")
    func aQuietStartKeepsTheCount() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        @Sendable func address(_ uid: Int) -> String { MessageIdentity.headerId(accountId: "acct-quiet", folderPath: "INBOX", messageId: "\(uid)") }
        let highest = 56
        let saved = savedTurn(naming: [12], thinking: "The email with unique_id 40 fits less well.")
        try await pool.write { db in
            for number in 1...highest {
                try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [number, address(number)])
            }
            try saved.insert(db)
        }
        typealias Loop = PrivacyToolLoopTests
        let history = await ChatStore.shared.turnsToMessages([saved])
        let request = try Loop.sessionLoop().first(Loop.chatRequest("Thanks", history: history))
        let reasoning = request.messages.compactMap { Loop.string($0.vars["thinking"]) }
        #expect(reasoning == ["The email with unique_id 40 fits less well."], "setup: the old reasoning is sent again")

        for start in 1...3 {
            let opened = await ChatIdTranslator(dropsUnnamedNumbers: true).toRealId(12)
            #expect(opened == address(12), "start \(start): the answer's link")
        }
        let last = ChatIdTranslator(dropsUnnamedNumbers: true)
        let next = await last.toNumericId(address(99))
        #expect(next == highest + 1, "a new email got \(next)")
        let old = await last.toRealId(40)
        #expect(old == nil, "the reasoning's number opens \(old ?? "")")
        let stored = try await pool.read { db in try Int.fetchAll(db, sql: "SELECT numericId FROM chatIdMapping ORDER BY numericId") }
        #expect(stored == [12, highest, highest + 1], "stored: \(stored)")
    }

    /// A folder that is reset or gone takes its numbers' rows with it, the highest one too when the last emails shown
    /// were that folder's. The numbers stay given all the same (#2445).
    @Test("After a folder's numbers went with it, the next start gives none of them to a new email")
    func aResetFolderKeepsTheCount() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let account = "acct-folder-gone"
        @Sendable func address(_ uid: Int) -> String {
            MessageIdentity.headerId(accountId: account, folderPath: uid <= 12 ? "INBOX" : "Projects", messageId: "\(uid)")
        }
        let highest = 56
        let saved = savedTurn(naming: [12], thinking: "The email with unique_id 40 fits less well.")
        let first = ChatIdTranslator(dropsUnnamedNumbers: true)
        for uid in 1...highest {
            let number = await first.toNumericId(address(uid))
            #expect(number == uid, "setup: email \(uid) got \(number)")
        }
        try await pool.write { db in
            try saved.insert(db)
            // Refuses the rows' delete until the highest number has its stand-in: a stop between the two writes must
            // not lose the count.
            try db.execute(sql: """
                CREATE TRIGGER standInFirst BEFORE DELETE ON chatIdMapping
                WHEN NOT EXISTS (SELECT 1 FROM chatIdMapping WHERE numericId = \(highest) AND realId LIKE 'retired-%')
                BEGIN SELECT RAISE(ABORT, 'the stand-in is not stored yet'); END
                """)
        }

        await first.purgeMappingsForFolder(accountId: account, folderPath: "Projects")
        let left = try await pool.read { db in try String.fetchAll(db, sql: "SELECT realId FROM chatIdMapping") }
        #expect(!left.contains(address(40)), "the folder's rows went before the stand-in was stored")

        let gone = await first.toRealId(highest)
        #expect(gone == nil, "the reset folder's email still opens: \(gone ?? "")")
        for start in 1...3 {
            let opened = await ChatIdTranslator(dropsUnnamedNumbers: true).toRealId(12)
            #expect(opened == address(12), "start \(start): another folder's link")
        }
        let last = ChatIdTranslator(dropsUnnamedNumbers: true)
        let grey = await last.isRetiredPill(highest)
        #expect(grey, "the highest number opens something after the reset")
        let next = await last.toNumericId(address(1))
        #expect(next == highest + 1, "a new email got \(next)")
        let stored = try await pool.read { db in try String.fetchAll(db, sql: "SELECT realId FROM chatIdMapping") }
        #expect(!stored.contains(address(highest)), "the reset folder's address is still stored")
    }

    /// The rows go after the load. A start where that fails still gives no old number again,
    /// and the next start drops them, all but the highest.
    @Test("When the unnamed rows cannot be deleted, no number is given again and the next start drops them")
    func aRefusedDeleteIsMadeUpAtTheNextStart() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        @Sendable func address(_ uid: Int) -> String { MessageIdentity.headerId(accountId: "acct-refused", folderPath: "INBOX", messageId: "\(uid)") }
        let turn = savedTurn(naming: [1])
        try await pool.write { db in
            for number in 1...3 {
                try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [number, address(number)])
            }
            try turn.insert(db)
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON chatIdMapping BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }

        let first = ChatIdTranslator(dropsUnnamedNumbers: true)
        let next = await first.toNumericId(address(9))
        #expect(next == 4, "a new link got \(next)")
        let kept = await first.toRealId(1)
        #expect(kept == address(1))
        let stays = try await storedRealId(2)
        #expect(stays == address(2), "setup: the delete was refused")

        try await pool.write { db in try db.execute(sql: "DROP TRIGGER refuse") }
        let second = ChatIdTranslator(dropsUnnamedNumbers: true)
        let after = await second.toNumericId(address(10))
        #expect(after == 5, "a new link got \(after)")
        let left = try await pool.read { db in try Int.fetchAll(db, sql: "SELECT numericId FROM chatIdMapping ORDER BY numericId") }
        #expect(left == [1, 4, 5], "stored numbers after the next start: \(left)")
    }

    /// A move without a proven destination rewrites its link's stored row to a stand-in, here
    /// after the load read the old address and before it drops the unnamed rows. The stand-in
    /// keeps its number.
    @Test("A stand-in a move writes while the numbers load keeps its number")
    func aStandInWrittenDuringTheLoadKeepsItsNumber() async throws {
        let moved = MessageIdentity.headerId(accountId: "acct-standin", folderPath: "INBOX", messageId: "2")
        let armed = Mutex(false)
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB(trace: { statement in
            // The load reads the saved turns right after the numbers, in the same transaction.
            guard statement.contains("SELECT * FROM \"chatTurn\""), armed.withLock({ let was = $0; $0 = false; return was }) else { return }
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                do {
                    try AppDatabase.dbPool.write { db in try ChatIdTranslator.retireStoredMappings(db, realId: moved) }
                } catch {
                    Issue.record("the move's write failed: \(error)")
                }
                done.signal()
            }
            done.wait()
        })
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        try await pool.write { db in
            for number in 1...3 {
                try db.execute(
                    sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)",
                    arguments: [number, MessageIdentity.headerId(accountId: "acct-standin", folderPath: "INBOX", messageId: "\(number)")])
            }
        }

        armed.withLock { $0 = true }
        let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
        let opened = await relaunched.toRealId(2)
        #expect(opened == nil)
        #expect(!armed.withLock { $0 }, "setup: the move ran during the load")
        let left = try await pool.read { db in try String.fetchAll(db, sql: "SELECT realId FROM chatIdMapping ORDER BY numericId") }
        let highest = MessageIdentity.headerId(accountId: "acct-standin", folderPath: "INBOX", messageId: "3")
        #expect(left == [ChatIdTranslator.retiredRealId(numericId: 2, realId: moved), highest], "stored: \(left)")
    }

    /// A list a test makes can load while another one holds numbers no saved turn names yet.
    @Test("A list that is not the app's own drops no numbers")
    func anotherListDropsNothing() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let address = MessageIdentity.headerId(accountId: "acct-another", folderPath: "INBOX", messageId: "1")
        let first = ChatIdTranslator()
        let number = await first.toNumericId(address)
        // A higher number: the highest one stays in every list.
        _ = await first.toNumericId(MessageIdentity.headerId(accountId: "acct-another", folderPath: "INBOX", messageId: "2"))

        let another = ChatIdTranslator()
        let same = await another.toNumericId(address)

        #expect(same == number)
        let row = try await storedRealId(number)
        #expect(row == address, "the stored number was dropped")
    }

    /// A folder reset purges a live pill whose number a saved turn names, and that
    /// number is the highest stored. After a relaunch the next new link must not
    /// receive it: the saved turn would then open the new email.
    @Test("After a folder reset and a relaunch, a saved turn's purged number is not handed out again")
    func aResetPillsNumberIsNotReissuedAfterARelaunch() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let accountId = "acct-relaunch-reset-\(UUID().uuidString)"
        let first = ChatIdTranslator(dropsUnnamedNumbers: true)
        let liveId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "41")
        let live = await first.toNumericId(liveId)
        let highestStored = try await AppDatabase.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT MAX(numericId) FROM chatIdMapping")
        }
        #expect(highestStored == live, "the live pill must hold the highest stored number for this test to bite")
        let turn = savedTurn(naming: [live])
        try await AppDatabase.dbPool.write { db in try turn.insert(db) }

        await first.purgeMappingsForFolder(accountId: accountId, folderPath: "INBOX")

        let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
        let newRealId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "7")
        let next = await relaunched.toNumericId(newRealId)

        #expect(next != live, "the saved turn's number \(live) was handed to another email after a relaunch")
        let opened = await relaunched.resolveEmailDetail(live)
        #expect(opened == nil, "the saved turn's link opens an email after its folder reset")
        let grey = await relaunched.isRetiredPill(live)
        #expect(grey, "the saved turn's link looks as if it opened an email")

        try await AppDatabase.dbPool.write { db in
            try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId IN (?, ?)", arguments: [live, next])
            _ = try ChatTurn.deleteOne(db, key: turn.id)
        }
    }

    /// A saved turn that named a number leaves the saved chat while the app runs: the open
    /// chat still holds the number, so it goes only at the next start.
    @Test("A number whose last saved turn goes stays until the next start", arguments: forms)
    func aNumberOutlivesItsTurnUntilTheNextStart(_ form: String) async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        @Sendable func address(_ uid: Int) -> String { MessageIdentity.headerId(accountId: "acct-outlives", folderPath: "INBOX", messageId: "\(uid)") }
        let turn = savedTurn(naming: [1], form: form)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (1, ?)", arguments: [address(1)])
            try turn.insert(db)
        }

        let running = ChatIdTranslator(dropsUnnamedNumbers: true)
        let loaded = await running.toRealId(1)
        #expect(loaded == address(1), "setup: the stored number opens its email")
        _ = try await pool.write { db in try ChatTurn.deleteOne(db, key: turn.id) }
        let next = await running.toNumericId(address(2))
        #expect(next == 2)
        let stillOpens = await running.toRealId(1)
        #expect(stillOpens == address(1))

        let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
        let afterwards = await relaunched.toNumericId(address(3))
        #expect(afterwards == 3)
        let gone = await relaunched.toRealId(1)
        #expect(gone == nil)
        let row = try await storedRealId(1)
        #expect(row == nil, "the number stayed stored after the start")
    }

    /// A saved turn's text can name any digits (a model reply may repeat a number an
    /// email carries). Numbers above `Config.maxNamedNumericId` must not move the
    /// counter, or it has no room to allocate; a real named number still does.
    @Test("After a relaunch, a huge number in a saved turn does not stop new links; a real named number still raises the counter")
    func aHugeNamedNumberLeavesTheCounterRoom() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let accountId = "acct-relaunch-huge-\(UUID().uuidString)"
        let small = try await AppDatabase.dbPool.read { db in
            (try Int.fetchOne(db, sql: "SELECT MAX(numericId) FROM chatIdMapping") ?? 0) + 1_000
        }
        let turn = savedTurn(naming: [Int.max, Int.max - 1, ChatIdTranslator.Config.maxNamedNumericId + 1, small])
        try await AppDatabase.dbPool.write { db in try turn.insert(db) }

        let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
        let first = await relaunched.toNumericId(MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "1"))
        let second = await relaunched.toNumericId(MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "2"))

        #expect(first > small, "the named number \(small) did not raise the counter: first new link \(first)")
        #expect(first <= ChatIdTranslator.Config.maxNamedNumericId && second <= ChatIdTranslator.Config.maxNamedNumericId,
                "a number above the ceiling moved the counter: \(first), \(second)")
        #expect(second != first)

        try await AppDatabase.dbPool.write { db in
            try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId IN (?, ?)", arguments: [first, second])
            _ = try ChatTurn.deleteOne(db, key: turn.id)
        }
    }
}
