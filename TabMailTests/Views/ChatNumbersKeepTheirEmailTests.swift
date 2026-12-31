/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// **While the app runs, a number the assistant was given means one email (#2445).** The real
/// inbox chat, its Send button, and the app's own tools, against a fake assistant that answers with the
/// numbers it was sent.
@Suite("A chat's numbers each keep their one email", .serialized, .processGlobalState)
@MainActor
struct ChatNumbersKeepTheirEmailTests {
    private typealias Loop = PrivacyToolLoopTests

    /// Each `unique_id` line of a tool's list with the subject under it.
    nonisolated private static func listed(_ text: String) -> [(number: Int, subject: String)] {
        var rows: [(Int, String)] = [], number: Int?
        for line in text.replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: "\n") {
            if line.contains("unique_id: "), let n = Int(line.components(separatedBy: "unique_id: ").last ?? "") { number = n }
            if line.hasPrefix("subject: "), let n = number { rows.append((n, String(line.dropFirst(9)))); number = nil }
        }
        return rows
    }

    /// The tool results the request carries; a message's first request has none.
    nonisolated private static func results(_ body: Data?) -> [String] {
        guard (try? Loop.object(body))?["conversation_state"] is [String: Any] else { return [] }
        return (try? Loop.toolResults(body)) ?? []
    }

    /// Asks for one more tool call and keeps what the conversation holds so far, as the backend does.
    nonisolated private static func ask(_ body: Data?, _ name: String, _ arguments: String) -> FakeHTTP.CannedResponse {
        let state = (try? Loop.object(body))?["conversation_state"] as? [String: Any]
        let earlier = state?["harmony_messages"] as? [[String: Any]] ?? []
        let calls: [[String: Any]] = [["id": "call-\(earlier.count)", "function": ["name": name, "arguments": arguments]]]
        return Loop.stream(["tool_calls": calls, "conversation_state": [
            "harmony_messages": earlier + [["role": "assistant", "content": "", "tool_calls": calls]], "current_round": earlier.count + 1]])
    }

    /// The numbers the request's earlier answers name, in order.
    nonisolated private static func named(_ body: Data?) -> [Int] {
        ((try? Loop.messages(body)) ?? []).filter { $0["role"] as? String == "assistant" }.compactMap { $0["content"] as? String }
            .compactMap { text in text.firstMatch(of: #/\[Email\]\((\d+)\)/#).flatMap { Int($0.1) } }
    }

    private static func arrive(_ subject: String, uid: Int, minutes: Double) async throws {
        var header = MessageHeader(
            messageId: "\(uid)", subject: subject, from: "sender@example.com", fromAddress: "sender@example.com", to: "user@example.com",
            date: Date(timeIntervalSinceNow: -86_400 + minutes * 60), snippet: "Words of \(subject).",
            folderId: MessageIdentity.folderId(accountId: "acc1", folderPath: "INBOX"), accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "\(uid)@example.com"
        let row = header
        try await AppDatabase.dbPool.write { db in try row.insert(db) }
    }

    private static func setUp() async throws {
        try await AppDatabase.dbPool.write { db in
            var account = Account(emailAddress: "user@example.com", displayName: "Test", provider: .imap)
            account.id = "acc1"
            try account.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1").insert(db)
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        await ToolRegistry.shared.ensureDefaultToolsRegistered()
        // The app's own tools, on this test's database.
        await ToolRegistry.shared.register(InboxReadTool())
        await ToolRegistry.shared.register(EmailReadTool())
    }

    /// Sends `words` and waits for the answer.
    private static func ask(_ words: String, in view: UIView, _ session: ChatPillState.Session) async throws {
        let before = session.chatMessages.count
        try await ChatPrivacyRuntimeTests.send(words, in: view)
        try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.count >= before + 2 && !ActiveAgentTracker.shared.anyWorking }
        #expect(session.chatMessages.last?.role == .agent, "setup: the assistant answered")
    }

    /// Long answers push the first ones out of the saved chat while the open chat still sends
    /// them. The numbers they name must not go to the emails that arrive meanwhile.
    @Test("In a long chat, an email named in the first answer keeps its number")
    func aLongChatKeepsTheFirstAnswersNumber() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        // Three answers of this length fill the saved chat.
        let filler = String(repeating: "x", count: ChatStore.maxExchanges * ChatStore.charsPerExchange / 3)
        let readsFirst = Mutex(false)
        http.register(path: "/completions/chat", method: "POST") { request in
            let results = Self.results(request.body)
            if readsFirst.withLock({ $0 }) {
                switch results.count {
                case 0: return Self.ask(request.body, "inbox_read", "{}")
                case 1: return Self.ask(request.body, "email_read", "{\"unique_id\": \(Self.named(request.body).first ?? -1)}")
                default: return Loop.stream(["assistant": "Read."])
                }
            }
            guard let list = results.last else { return Self.ask(request.body, "inbox_read", "{}") }
            return Loop.stream(["assistant": "Your newest is [Email](\(Self.listed(list).first?.number ?? -1)). " + filler])
        }
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await Self.setUp()
            for i in 0..<6 {
                try await Self.arrive("Made-up email \(i)", uid: 100 + i, minutes: Double(i))
                try await Self.ask("What is my newest email?", in: view, session)
                let last = http.recordedCalls().last?.body
                let list = Dictionary(Self.listed(Self.results(last).last ?? "").map { ($0.number, $0.subject) }, uniquingKeysWith: { a, _ in a })
                #expect(list.count == i + 1, "each listed email has a number of its own: \(list)")
                let named = Self.named(last)
                #expect(named.count == i, "setup: the request holds the earlier answers")
                for (answer, number) in named.enumerated() {
                    #expect(list[number] == "Made-up email \(answer)", "message \(i): answer \(answer)'s number \(number) now lists another email")
                }
            }
            let kept = try await AppDatabase.dbPool.read { db in try ChatTurn.fetchCount(db) }
            #expect(kept > 0 && kept < 12, "setup: the first answers left the saved chat")

            readsFirst.withLock { $0 = true }
            try await Self.ask("Read the email of your first answer", in: view, session)
            let read = Self.listed(Self.results(http.recordedCalls().last?.body).last ?? "")
            #expect(read.first?.subject == "Made-up email 0", "the first answer's number reads another email")
        }
    }

    /// Hundreds of numbers are given that no kept message names; a list read then must not
    /// use one of its own numbers twice.
    @Test("After hundreds of numbers, each email of a list has a number of its own")
    func aListAfterManyNumbersGivesEachEmailItsOwn() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let results = Self.results(request.body)
            switch results.count {
            case 0: return Self.ask(request.body, "inbox_read", "{}")
            case 1:
                let number = Self.listed(results[0]).first { $0.subject == "Made-up email 30" }?.number ?? -1
                return Self.ask(request.body, "email_read", "{\"unique_id\": \(number)}")
            default: return Loop.stream(["assistant": "Read."])
            }
        }
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await Self.setUp()
            for i in 0..<60 { try await Self.arrive("Made-up email \(i)", uid: 100 + i, minutes: Double(i)) }
            for i in 0..<470 {
                _ = await ChatIdTranslator.shared.toNumericId(MessageIdentity.headerId(accountId: "acc1", folderPath: "INBOX", messageId: "\(10_000 + i)"))
            }
            try await Self.ask("Read Made-up email 30", in: view, session)
            let results = Self.results(http.recordedCalls().last?.body)
            let numbers = Self.listed(results.first ?? "").map(\.number)
            #expect(numbers.count == InboxReadTool.Config.pageSize, "setup: a full page was listed")
            #expect(Set(numbers).count == numbers.count, "a number was given to two emails of one list: \(numbers)")
            let read = Self.listed(results.last ?? "")
            #expect(read.first?.subject == "Made-up email 30", "the listed email's number reads another email")
        }
    }
}
