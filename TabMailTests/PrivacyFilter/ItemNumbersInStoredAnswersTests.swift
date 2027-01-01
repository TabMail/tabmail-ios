/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A chat answer that links an email by its number, stored with the link's target as an id. The link works for as long
/// as the answer is stored.
@Suite("Email links in stored chat answers", .serialized, .processGlobalState)
struct ItemNumbersInStoredAnswersTests {
    typealias Loop = PrivacyToolLoopTests

    static func assistant(_ text: String, values: [PrivacyValue] = [], role: String = "assistant", type: String = "normal",
                          session: String = "s1") -> ChatTurn {
        ChatTurn(id: ChatTurn.generateId(), timestamp: 1, role: role, content: text, userMessage: role == "user" ? text : nil, type: type,
                 chars: text.count, renderedContent: nil, sessionId: session, remindersSnapshot: nil, emailContextJSON: nil,
                 thinkingContent: nil, privacyValues: PrivacyValues(values).json ?? "[]")
    }

    static func address(_ number: Int) -> String {
        MessageIdentity.headerId(accountId: "acct-item-numbers", folderPath: "INBOX", messageId: "\(number)")
    }

    /// Runs `check` on a database of its own that holds the chat's `numbers`, each given to an email, and the answers
    /// `saved` so far: at its first use the app's own list keeps the numbers they name, and the highest one.
    static func withNumbers(_ numbers: [Int], saved: [ChatTurn] = [], _ check: (DatabasePool) async throws -> Void) async throws {
        let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
        try await pool.write { db in
            for number in numbers {
                try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [number, address(number)])
            }
            for turn in saved { try turn.insert(db) }
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let result: Result<Void, any Error>
        do { result = .success(try await check(pool)) } catch { result = .failure(error) }
        AppDatabase.shared.withLock { $0 = previous }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        try result.get()
    }

    /// The app's own answer to "Show it again": the made-up assistant repeats the earlier answer's link as it was sent.
    static func answer(after earlier: ChatTurn) async throws -> (turn: ChatTurn, shown: String) {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let body = String(decoding: request.body ?? Data(), as: UTF8.self)
            let link = body.firstMatch(of: /Here it is: ([^"]+)\./).map { String($0.1).replacing("\\/", with: "/") } ?? "none"
            return Loop.stream(["assistant": "Here it is again: \(link)."])
        }
        let history = await ChatStore.shared.turnsToMessages([earlier])
        let response = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Loop.chatRequest("Show it again", history: history), privacy: try Loop.sessionLoop())
        let text = response.assistant ?? ""
        return await DynamicIslandChat.answerTurn(AIService.chatResponse(response, text: text), replyText: text, sessionId: "s1")
    }

    /// `ended`: the earlier answer is of an ended session, which holds its links as they were shown.
    static func earlier(_ number: Int, ended: Bool = false) -> ChatTurn {
        let link = ended ? "[\u{1F4E7} Your order](tabmail://email/\(number))" : "[Email](\(number))"
        return assistant("The email \(number) has the verification code. Here it is: \(link).", session: "s0")
    }

    /// The text of what goes out when `turns` are the chat so far.
    static func sent(_ turns: [ChatTurn]) async throws -> String {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { _ in Loop.stream(["assistant": "Fine."]) }
        let history = await ChatStore.shared.turnsToMessages(turns)
        _ = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Loop.chatRequest("Thanks", history: history), privacy: try Loop.sessionLoop())
        let call = try #require(http.recordedCalls().last)
        return String(decoding: call.body ?? Data(), as: UTF8.self)
    }

    @Test("The open chat and the chat opened again show the link", arguments: [48, 4823], [false, true])
    func showsTheLink(number: Int, earlierEnded: Bool) async throws {
        let earlier = Self.earlier(number, ended: earlierEnded)
        try await Self.withNumbers([number, number + 1], saved: [earlier]) { _ in
            let (turn, shown) = try await Self.answer(after: earlier)
            let open = await ChatIdTranslator.shared.processResponseForDisplay(shown)
            #expect(open.contains("tabmail://email/\(number)"), "\(open)")
            // What a reopened chat draws: the message it makes of the stored turn, with its links as the bubble makes them.
            let message = try #require(ThreadChatReader.chatMessages(for: [turn]).first)
            let reopened = await ChatIdTranslator.shared.processResponseForDisplay(message.content)
            #expect(reopened.contains("tabmail://email/\(number)"), "\(reopened)")
        }
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let number: Int, earlierEnded: Bool
        var testDescription: String { "\(number), copied from an \(earlierEnded ? "ended" : "open") session" }
    }

    @Test("After the next start the link still opens its email, when the earlier answer is gone", arguments: [48, 4823].flatMap { number in
        [false, true].map { Case(number: number, earlierEnded: $0) }
    })
    func nextStart(_ c: Case) async throws {
        let number = c.number, earlier = Self.earlier(number, ended: c.earlierEnded)
        try await Self.withNumbers([7, number, number + 1], saved: [earlier]) { pool in
            let (turn, _) = try await Self.answer(after: earlier)
            if number > 999 { try #require(!turn.content.contains("\(number)") && turn.content.contains("]([") , "setup: \(turn.content)") }
            try await pool.write { db in
                try turn.insert(db)
                _ = try earlier.delete(db)
            }
            let before = try await pool.read { try ChatTurn.fetchAll($0).map { [$0.content, $0.renderedContent, $0.privacyValues] } }

            let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
            let opened = await relaunched.toRealId(number)
            #expect(opened == Self.address(number))
            let stored = try await pool.read { try Int.fetchAll($0, sql: "SELECT numericId FROM chatIdMapping ORDER BY numericId") }
            #expect(stored == [number, number + 1], "stored: \(stored)")
            let after = try await pool.read { try ChatTurn.fetchAll($0).map { [$0.content, $0.renderedContent, $0.privacyValues] } }
            #expect(after == before, "the start changed the stored answer")
        }
    }

    static let id = "k3m9q2x7wd"

    @Test("Beside a plain link both keep their numbers, before the session ends and after", arguments: [false, true])
    func besideAPlainLink(ended: Bool) async throws {
        let turn = Self.assistant("See [Email](48) and [Email]([CODE_\(Self.id)]).", values: [PrivacyValue(kind: "CODE", id: Self.id, value: "4823")])
        try await Self.withNumbers([48, 4823, 4824], saved: [turn]) { pool in
            let rendered = await ChatIdTranslator.shared.processResponseForDisplay(turn.content)
            try await pool.write { try $0.execute(sql: "UPDATE chatTurn SET renderedContent = ? WHERE id = ?", arguments: [rendered, turn.id]) }
            if ended { try await ChatStore.shared.dereferenceSessionTurns(sessionId: "s1") }
            let stored = try #require(try await pool.read { try ChatTurn.fetchOne($0) })
            try #require(stored.content.contains("tabmail://email/48)") == ended && stored.content.contains("[Email]([CODE_\(Self.id)])"),
                         "setup: \(stored.content)")

            let relaunched = ChatIdTranslator(dropsUnnamedNumbers: true)
            let plain = await relaunched.toRealId(48), other = await relaunched.toRealId(4823)
            #expect(plain == Self.address(48))
            #expect(other == Self.address(4823))
        }
    }

    @Test("A code with the digits of an email's number reaches neither the log nor the saved history")
    func codeStaysHidden() async throws {
        let turn = Self.assistant("The code is [CODE_\(Self.id)]. See [Email]([CODE_\(Self.id)]).",
                                  values: [PrivacyValue(kind: "CODE", id: Self.id, value: "482913")])
        try await Self.withNumbers([482_913, 482_914]) { pool in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("itemlog_\(UUID().uuidString).log")
            AppLogStore.fileURLOverride.withLock { $0 = url }
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
            defer {
                DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
                AppLogStore._resetForTesting()
                try? FileManager.default.removeItem(at: url)
            }
            try await ChatStore.shared.appendTurn(turn, admission: nil)
            // Writing the answer can use the app's own list, which drops a number no answer names yet.
            try await pool.write {
                try $0.execute(sql: "INSERT OR IGNORE INTO chatIdMapping (numericId, realId) VALUES (482913, ?)", arguments: [Self.address(482_913)])
            }
            let opened = await ChatIdTranslator(dropsUnnamedNumbers: true).toRealId(482_913)
            #expect(opened == Self.address(482_913), "control: the start read the code as the link's number")
            let log = AppLogStore.read()
            #expect(log.contains("[ChatIdTranslator] Loaded 2 persisted ID mappings"), "control: the start's own line was written")
            #expect(!log.contains("482913"))
            let history = try #require(try await pool.read { try ChatHistoryTurn.fetchOne($0, key: turn.id) })
            let indexed = MemoryIndex.memoryText(for: history) ?? ""
            #expect(indexed.contains("The code is"), "control: the answer is indexed")
            #expect(!history.content.contains("482913") && !indexed.contains("482913"))
        }
    }

    /// Whether the number 482 stays at a start when `turn` is the only stored one.
    static func keeps482(_ turn: ChatTurn) async throws -> Bool {
        var kept = false
        try await withNumbers([482, 900]) { pool in
            try await pool.write { try turn.insert($0) }
            kept = await ChatIdTranslator(dropsUnnamedNumbers: true).toRealId(482) != nil
        }
        return kept
    }

    @Test("Each kind of item link keeps its number, as the assistant writes it and as it was shown",
          arguments: ["Email", "Contact", "Event", "Template"], [false, true])
    func eachKind(kind: String, shown: Bool) async throws {
        let turn = shown
            ? Self.assistant("See [\u{1F4E7} [Shop] Your order]([LINK_\(Self.id)]).",
                             values: [PrivacyValue(kind: "LINK", id: Self.id, value: "tabmail://\(kind.lowercased())/482")])
            : Self.assistant("See [\(kind)]([CODE_\(Self.id)]).", values: [PrivacyValue(kind: "CODE", id: Self.id, value: "482")])
        let kept = try await Self.keeps482(turn)
        #expect(kept)
    }

    struct Other: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let text: String
        var kind = "CODE"
        var id = ItemNumbersInStoredAnswersTests.id
        var value = "482"
        var role = "assistant"
        var type = "normal"
    }

    @Test("Nothing else keeps a number", arguments: [
        Other(testDescription: "no entry of its own", text: "See [Email]([CODE_\(id)]).", id: "0123456789"),
        Other(testDescription: "an entry of another kind", text: "See [Email]([CODE_\(id)]).", kind: "PHONE"),
        Other(testDescription: "a leading zero", text: "See [Email]([CODE_\(id)]).", value: "0482"),
        Other(testDescription: "not a number", text: "See [Email]([CODE_\(id)]).", value: "482a"),
        Other(testDescription: "only a part of the target", text: "See [Email](4[CODE_\(id)]).", value: "82"),
        Other(testDescription: "the first of two numbers", text: "See [Event]([CODE_\(id)]:900)."),
        Other(testDescription: "the second of two numbers", text: "See [Event](900:[CODE_\(id)])."),
        Other(testDescription: "another link", text: "See [the plan]([CODE_\(id)])."),
        Other(testDescription: "a web address", text: "See [Email]([LINK_\(id)]).", kind: "LINK", value: "https://example.com/email/482"),
        Other(testDescription: "a web address that ends like a shown link", text: "See [Email]([LINK_\(id)]).", kind: "LINK",
              value: "https://example.com/](tabmail://email/482"),
        Other(testDescription: "a shown link with a leading zero", text: "See [Email]([LINK_\(id)]).", kind: "LINK", value: "tabmail://email/0482"),
        Other(testDescription: "another page of the app", text: "See [Email]([LINK_\(id)]).", kind: "LINK", value: "tabmail://settings/482"),
        Other(testDescription: "in the text", text: "The code is [CODE_\(id)]."),
        Other(testDescription: "the person's own words", text: "See [Email]([CODE_\(id)]).", role: "user"),
        Other(testDescription: "a session's end", text: "See [Email]([CODE_\(id)]).", type: "session_break"),
    ])
    func nothingElse(other: Other) async throws {
        let turn = Self.assistant(other.text, values: [PrivacyValue(kind: other.kind, id: other.id, value: other.value)],
                                  role: other.role, type: other.type)
        let kept = try await Self.keeps482(turn)
        #expect(!kept)
        try await Self.withNumbers([482, 900]) { pool in
            try await pool.write { try turn.insert($0) }
            let next = await ChatIdTranslator(dropsUnnamedNumbers: true).toNumericId(Self.address(901))
            #expect(next == 901)
        }
    }

    @Test("A code in an item link doesn't move the count of the numbers")
    func theCountStays() async throws {
        try await Self.withNumbers([5]) { pool in
            let turn = Self.assistant("See [Email]([CODE_\(Self.id)]).", values: [PrivacyValue(kind: "CODE", id: Self.id, value: "482913")])
            try await pool.write { try turn.insert($0) }
            let next = await ChatIdTranslator(dropsUnnamedNumbers: true).toNumericId(Self.address(6))
            #expect(next == 6)
        }
    }

    @Test("A number only a stored id names is never given to another email, with its row or without", arguments: [true, false])
    func neverGivenAgain(held: Bool) async throws {
        try await Self.withNumbers(held ? [4823] : [4824]) { pool in
            let turn = Self.assistant("See [Email]([CODE_\(Self.id)]).", values: [PrivacyValue(kind: "CODE", id: Self.id, value: "4823")])
            try await pool.write { try turn.insert($0) }
            let highest = held ? 4823 : 4824
            for start in 1...2 {
                let translator = ChatIdTranslator(dropsUnnamedNumbers: true)
                let opened = await translator.toRealId(4823)
                #expect(opened == (held ? Self.address(4823) : nil), "start \(start)")
                let next = await translator.toNumericId(Self.address(9000 + start))
                #expect(next == highest + start, "start \(start)")
                let after = await translator.toRealId(4823)
                #expect(after == opened, "start \(start)")
            }
        }
    }

    @Test("What is sent holds the answer as it is stored, whether the chat has the number or dropped it",
          arguments: [true, false])
    func sentAsStored(held: Bool) async throws {
        let earlier = Self.earlier(4823)
        try await Self.withNumbers([4823, 4824], saved: [earlier]) { pool in
            let (turn, _) = try await Self.answer(after: earlier)
            try await pool.write { db in
                try turn.insert(db)
                _ = try earlier.delete(db)
                if !held { try db.execute(sql: "DELETE FROM chatIdMapping WHERE numericId = 4823") }
            }
            await ChatIdTranslator.shared.reloadFromDBForTesting()
            _ = await ChatIdTranslator.shared.toRealId(4823)
            let stored = try #require(try await pool.read { try ChatTurn.fetchOne($0) })
            let body = try await Self.sent([stored])
            #expect(body.contains(stored.content), "\(body)")
            #expect(!body.contains("4823"), "\(body)")
        }
    }
}
