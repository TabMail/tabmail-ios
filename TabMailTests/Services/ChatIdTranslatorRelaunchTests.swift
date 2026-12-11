/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// **A chat link's number survives a relaunch while a saved turn names it.**
/// A saved `chatTurn` keeps raw `[Email](N)`: the chip resolves N on tap and the
/// turn goes back to the model as context. So no path may free N, or hand it to
/// another email, after a relaunch, while a saved turn still names it. A fresh
/// `createIsolated()` translator is the relaunch: it loads from the database on
/// its first use, with nothing carried over in memory.
///
/// `.processGlobalState`: both tests write the shared `chatIdMapping` and
/// `chatTurn` tables and depend on which numbers are the highest stored.
@Suite("ChatIdTranslator numbers named by saved turns across a relaunch", .processGlobalState)
struct ChatIdTranslatorRelaunchTests {

    /// An assistant turn of an email's chat whose text names `numbers`.
    private func savedTurn(naming numbers: [Int]) -> ChatTurn {
        let text = numbers.map { "[Email](\($0))" }.joined(separator: " and ")
        return ChatTurn(
            id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000,
            role: "assistant", content: "See \(text).", userMessage: nil, type: "normal",
            chars: text.count, renderedContent: nil, sessionId: "email:relaunch-\(UUID().uuidString)",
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
    @Test("A relaunch with a full map keeps the numbers a saved turn names")
    func aFullMapAfterARelaunchKeepsNamedNumbers() async throws {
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
        let turn = savedTurn(naming: [lowest, highest])
        try await AppDatabase.dbPool.write { db in try turn.insert(db) }

        let relaunched = ChatIdTranslator.createIsolated()
        let newRealId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "new")
        let next = await relaunched.toNumericId(newRealId)

        #expect(next != lowest && next != highest, "a new link received a number a saved turn names: \(next)")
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
        #expect(resolved != newRealId, "the saved turn's link now opens the new email")

        try await AppDatabase.dbPool.write { db in
            try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId IN (?, ?)", arguments: [live, next])
            _ = try ChatTurn.deleteOne(db, key: turn.id)
        }
    }
}
