/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// **A chat link's number survives a relaunch while a saved turn names it.**
/// A saved `chatTurn` keeps raw `[Email](N)`, or after its session expired the
/// display form `[📧 Subject](tabmail://email/N)` (`ChatStore.dereferenceSessionTurns`):
/// either way the chip resolves N on tap and the turn goes back to the model as context. So no path may free N, or hand it to
/// another email, after a relaunch, while a saved turn still names it. A fresh
/// `createIsolated()` translator is the relaunch: it loads from the database on
/// its first use, with nothing carried over in memory.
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
    private func savedTurn(naming numbers: [Int], form: String = "raw") -> ChatTurn {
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
            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil)
    }

    private func storedRealId(_ numericId: Int) async throws -> String? {
        try await AppDatabase.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [numericId])
        }
    }

    /// A relaunch with a full map: the first new link runs the orphan sweep, which
    /// must not free the numbers a saved turn names (the lowest, which the sweep
    /// takes first, and the highest, which the free pool hands out first).
    @Test("A relaunch with a full map keeps the numbers a saved turn names", arguments: forms)
    func aFullMapAfterARelaunchKeepsNamedNumbers(_ form: String) async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let accountId = "acct-relaunch-sweep-\(UUID().uuidString)"
        let stored = try await AppDatabase.dbPool.write { db -> [Int: String] in
            let top = try Int.fetchOne(db, sql: "SELECT MAX(numericId) FROM chatIdMapping") ?? 0
            var rows: [Int: String] = [:]
            for offset in 1...ChatIdTranslator.Config.maxMappings {
                let numericId = top + offset
                let realId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "\(offset)")
                try db.execute(
                    sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)",
                    arguments: [numericId, realId])
                rows[numericId] = realId
            }
            return rows
        }
        let numbers = stored.keys.sorted()
        guard let lowest = numbers.first, let highest = numbers.last else {
            Issue.record("no mappings were stored")
            return
        }
        let turn = savedTurn(naming: [lowest, highest], form: form)
        try await AppDatabase.dbPool.write { db in try turn.insert(db) }

        let relaunched = ChatIdTranslator.createIsolated()
        let newRealId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "new")
        let next = await relaunched.toNumericId(newRealId)

        #expect(next != lowest && next != highest, "a new link received a number a saved turn names: \(next)")
        // The sweep ran: an unnamed stored number was freed.
        let unnamed = numbers[1]
        let unnamedRow = try await storedRealId(unnamed)
        #expect(unnamedRow == nil || next == unnamed, "the first new link ran no orphan sweep (number \(unnamed) kept)")
        for named in [lowest, highest] {
            let row = try await storedRealId(named)
            #expect(row == stored[named], "the stored row of named number \(named) was freed or rewritten: \(String(describing: row))")
            let resolved = await relaunched.toRealId(named)
            #expect(resolved == stored[named], "named number \(named) no longer opens its email: \(String(describing: resolved))")
        }

        let cleanupNumbers = numbers + [next]
        try await AppDatabase.dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM chatIdMapping WHERE numericId IN (\(cleanupNumbers.map { _ in "?" }.joined(separator: ",")))",
                arguments: StatementArguments(cleanupNumbers))
            _ = try ChatTurn.deleteOne(db, key: turn.id)
        }
    }

    /// A folder reset purges a live pill whose number a saved turn names, and that
    /// number is the highest stored. After a relaunch the next new link must not
    /// receive it: the saved turn would then open the new email.
    @Test("After a folder reset and a relaunch, a saved turn's purged number is not handed out again")
    func aResetPillsNumberIsNotReissuedAfterARelaunch() async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let accountId = "acct-relaunch-reset-\(UUID().uuidString)"
        let first = ChatIdTranslator.createIsolated()
        let liveId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "41")
        let live = await first.toNumericId(liveId)
        let highestStored = try await AppDatabase.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT MAX(numericId) FROM chatIdMapping")
        }
        #expect(highestStored == live, "the live pill must hold the highest stored number for this test to bite")
        let turn = savedTurn(naming: [live])
        try await AppDatabase.dbPool.write { db in try turn.insert(db) }

        await first.purgeMappingsForFolder(accountId: accountId, folderPath: "INBOX")

        let relaunched = ChatIdTranslator.createIsolated()
        let newRealId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "7")
        let next = await relaunched.toNumericId(newRealId)

        #expect(next != live, "the saved turn's number \(live) was handed to another email after a relaunch")
        let resolved = await relaunched.toRealId(live)
        #expect(resolved == nil, "the saved turn's link opens an email after its folder reset: \(String(describing: resolved))")

        try await AppDatabase.dbPool.write { db in
            try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId IN (?, ?)", arguments: [live, next])
            _ = try ChatTurn.deleteOne(db, key: turn.id)
        }
    }

    /// Two saved turns name the same number. After a relaunch, evicting the older
    /// turn must keep the number (the newer still names it); evicting both frees it.
    @Test("After a relaunch, a number two saved turns name survives the eviction of one of them", arguments: forms)
    func aNumberTwoTurnsNameSurvivesOneEviction(_ form: String) async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        let accountId = "acct-relaunch-twice-\(UUID().uuidString)"
        let realId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "12")
        let named = try await AppDatabase.dbPool.write { db -> Int in
            let top = try Int.fetchOne(db, sql: "SELECT MAX(numericId) FROM chatIdMapping") ?? 0
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [top + 1, realId])
            return top + 1
        }
        let olderTurn = savedTurn(naming: [named], form: form), newerTurn = savedTurn(naming: [named], form: form)
        try await AppDatabase.dbPool.write { db in
            try olderTurn.insert(db)
            try newerTurn.insert(db)
        }

        let relaunched = ChatIdTranslator.createIsolated()
        let loaded = await relaunched.toRealId(named)
        #expect(loaded == realId, "setup: the stored number opens its email after the relaunch")
        await relaunched.cleanupEvictedIds(evictedTurns: [olderTurn])

        let keptRow = try await storedRealId(named)
        let keptResolved = await relaunched.toRealId(named)
        #expect(keptRow == realId, "evicting one of two turns freed the number the other still names")
        #expect(keptResolved == realId)
        let otherRealId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "13")
        let next = await relaunched.toNumericId(otherRealId)
        #expect(next != named, "a new link received the number a saved turn still names")

        // The other side: once no saved turn names it, eviction frees it.
        await relaunched.cleanupEvictedIds(evictedTurns: [newerTurn])
        let freedRow = try await storedRealId(named)
        let freedResolved = await relaunched.toRealId(named)
        #expect(freedRow == nil, "the number stayed stored after the last turn naming it was evicted")
        #expect(freedResolved == nil)

        try await AppDatabase.dbPool.write { db in
            try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId IN (?, ?)", arguments: [named, next])
            _ = try ChatTurn.deleteOne(db, key: olderTurn.id)
            _ = try ChatTurn.deleteOne(db, key: newerTurn.id)
        }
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

        let relaunched = ChatIdTranslator.createIsolated()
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
