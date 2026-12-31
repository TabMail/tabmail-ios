/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// **A link in a chat opens its own email or nothing.** Each test breaks one of the ways a
/// link's number, or the email it names, could come to stand for another email.
///
/// `.serialized`, `.processGlobalState`: each test installs its own database as
/// `AppDatabase.shared`, and one reloads the shared translator from it.
@Suite("A chat link opens its own email or nothing", .serialized, .processGlobalState)
struct ChatLinkOpensItsOwnEmailTests {

    private static let accountId = "acct-own-email"

    private static func headerId(_ uid: Int) -> String {
        MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "\(uid)")
    }

    private func turn(naming number: Int?, at timestamp: TimeInterval) -> ChatTurn {
        let text = number.map { "See [Email](\($0))." } ?? "Done."
        return ChatTurn(
            id: ChatTurn.generateId(), timestamp: timestamp, role: "assistant", content: text,
            userMessage: nil, type: "normal", chars: text.count, renderedContent: nil,
            sessionId: "inbox-own-email", remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil)
    }

    private func storedRealId(_ numericId: Int) async throws -> String? {
        try await AppDatabase.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [numericId])
        }
    }

    /// The first read of the stored links fails (#1894). No number may be given out, since the
    /// numbers in use are not known, and the next use reads again.
    @Test("A failed first load gives no new link a stored link's number, and the next use loads")
    func aFailedLoadHandsOutNoNumber() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let stored = Self.headerId(1), other = Self.headerId(2)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (1, ?)", arguments: [stored])
            try db.execute(sql: "ALTER TABLE chatIdMapping RENAME TO chatIdMappingUnreadable")
        }

        let translator = ChatIdTranslator()
        let whileUnread = await translator.toNumericId(other)
        #expect(whileUnread == ChatIdTranslator.Config.unresolvableNumericId, "a number was given out while the stored ones were unknown: \(whileUnread)")
        let opened = await translator.toRealId(whileUnread)
        #expect(opened == nil, "the number of an unread table opens an email: \(String(describing: opened))")

        try await pool.write { db in
            try db.execute(sql: "ALTER TABLE chatIdMappingUnreadable RENAME TO chatIdMapping")
        }
        let afterwards = await translator.toNumericId(other)
        #expect(afterwards > 1, "the new link took the stored link's number: \(afterwards)")
        let storedOpens = await translator.toRealId(1)
        #expect(storedOpens == stored, "the stored link opens another email: \(String(describing: storedOpens))")
        let row = try await storedRealId(1)
        #expect(row == stored, "the stored link's row was overwritten: \(String(describing: row))")
    }

    /// Send right after the app starts, in a full chat: saving the message drops the oldest
    /// turn, which the open chat still shows and sends. The links load before that save, so
    /// the one only the dropped turn names stays open (#1900).
    @Test("The first message after a start keeps the link of the turn it pushes out")
    @MainActor
    func aSendRightAfterTheStartKeepsTheOldestLink() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        await MemoryIndex.shared._testReset()
        let email = Self.headerId(1)
        let now = Date().timeIntervalSince1970 * 1000
        let count = ChatStore.maxExchanges * 2
        let turns = (0..<count).map { i in turn(naming: i == 0 ? 1 : nil, at: now - Double(count - i) * 1000) }
        try await pool.write { db in
            // 2 is the highest number, which stays at every start; 1 stays only while a saved turn names it.
            try db.execute(
                sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (1, ?), (2, ?)", arguments: [email, Self.headerId(3)])
            for turn in turns { try turn.insert(db) }
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()

        let session = ChatPillState.Session()
        let evicted = await session.appendTurn(turn(naming: nil, at: now), admission: nil) ?? []
        #expect(evicted.map(\.id) == [turns[0].id], "setup: the save drops the oldest turn, which names the link")

        let opened = await ChatIdTranslator.shared.toRealId(1)
        #expect(opened == email, "the open chat's link was given up with the dropped turn")
        let next = await ChatIdTranslator.shared.toNumericId(Self.headerId(2))
        #expect(next != 1, "the open chat's number now names another email")

        // The next start: no saved turn names the number any more, and the app's own list drops it.
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let afterTheNextStart = await ChatIdTranslator.shared.toRealId(1)
        #expect(afterTheNextStart == nil, "the app's own list kept a number no saved turn names")
        let row = try await storedRealId(1)
        #expect(row == nil, "the row of a number no saved turn names stayed")

        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// A past email chat is resumed after its email's row went away without a proven move, and
    /// another email of the account carries the same Message-ID (#969).
    @Test("Resuming a past chat never moves its old links onto an email found by Message-ID")
    @MainActor
    func aResumedChatKeepsItsOldLinks() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.accountId, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: Self.accountId, path: "INBOX", uids: [7], pool: pool)
        let gone = Self.headerId(3), sameMessageId = Self.headerId(7)
        let translator = ChatIdTranslator()
        let oldLink = await translator.toNumericId(gone)

        let number = await DynamicIslandChat.contextNumber(
            resuming: "msg:\(Self.accountId):epoch-fixture-7@example.com", emailId: gone, translator: translator)

        let found = try #require(number, "setup: the chat's email is found by its Message-ID")
        let context = await translator.toRealId(found)
        #expect(context == sameMessageId)
        #expect(found != oldLink, "the old link's number now stands for the email found by Message-ID")
        let oldTarget = await translator.toRealId(oldLink)
        #expect(oldTarget == gone, "the old link was moved onto another email: \(String(describing: oldTarget))")
        let detail = await translator.resolveEmailDetail(oldLink)
        #expect(detail == nil, "the old link opens an email it never named")
    }

    /// One line of JSON whose first subject holds a field name (#1881), and a listing whose
    /// subject does: the words are the email's own, not a field.
    @Test("A field name inside an email's subject leaves the tool's output whole", arguments: [
        #"{"results":"unique_id: 4\n\nsubject: Update contact_id: please confirm\n\nunique_id: 5\n\nsubject: Second"}"#,
        "unique_id: 4\n\nsubject: Update event_id: 77 today\n\nunique_id: 5",
    ])
    func aSubjectHoldingAFieldNameIsNotAField(_ output: String) async {
        let translated = await ChatIdTranslator().processToolOutputForLLM(output)
        #expect(translated == output)
    }

    /// The control: a field at the start of its line, or after the tab of the grouped calendar
    /// list, is still translated, with what stands before it kept.
    @Test("A real ID field is still translated, at the start of its line or after the list's tab")
    func aRealFieldIsStillTranslated() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let translator = ChatIdTranslator()
        let output = "event_id: first-event\ntitle: One\nAll day: Two\tevent_id: second-event\ncontact_id: a-contact"
        let translated = await translator.processToolOutputForLLM(output)
        let first = await translator.toNumericId("first-event")
        let second = await translator.toNumericId("second-event")
        let contact = await translator.toNumericId("a-contact")
        #expect(translated == "event_id: \(first)\ntitle: One\nAll day: Two\tevent_id: \(second)\ncontact_id: \(contact)")
    }
}
