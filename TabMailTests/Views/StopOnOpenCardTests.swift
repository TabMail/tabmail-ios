/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// What is read again after a chat: answered questions, and nothing of a chat whose card for an entry ended without a yes.
@MainActor
@Suite("What is read again after a chat", .serialized, .processGlobalState)
struct StopOnOpenCardTests {
    enum End: String, CaseIterable, Sendable {
        case stop
        /// The card's No, after which the assistant still says that it saved the entry.
        case decline
        /// The assistant asks first, and the card comes with the answer to that.
        case askedFirstThenDecline, askedFirstThenStop
        /// One entry confirmed, a second one declined.
        case yesThenDecline
        /// The panel is closed and opened again while the card waits; the No comes after.
        case stillOpenThenDecline

        var asksFirst: Bool { self == .askedFirstThenDecline || self == .askedFirstThenStop }
        var stops: Bool { self == .stop || self == .askedFirstThenStop }
    }

    /// On every line these tests save, so that they remove only their own.
    nonisolated static let tag = "fx-" + String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
    nonisolated static let wish = "Remember that I always want an aisle seat on flights."
    nonisolated static let secondWish = "Remember that I write with British spelling."
    nonisolated static let agreed = "Yes, please."
    nonisolated static let unanswered = "Do I need an umbrella on Friday?"
    nonisolated static let statement = "\(tag) always wants an aisle seat on flights"
    nonisolated static let secondStatement = "\(tag) writes with British spelling"
    nonisolated static let saved = "Saved. I'll remember that."
    nonisolated static let answers: [(question: String, answer: String)] = [
        ("Do I have any new emails?", "You have two new emails: one from Dana about the parking lot and the Garden Notes newsletter."),
        ("What does Dana write?", "Dana writes that the north lot is closed from Monday on, and asks you to use the south entrance."),
        ("When is the budget review?", "The budget review is tomorrow at 2:00 PM."),
        ("Thanks. Is anything else on my calendar tomorrow?", "No, the budget review is the only entry tomorrow."),
    ]

    private nonisolated static func stream(_ object: [String: Any]) -> FakeHTTP.CannedResponse {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return .bytes(Data("event: final\ndata: \(text)\n\n".utf8), contentType: "text/event-stream")
    }

    private final class Bodies: Sendable {
        private let all = Mutex<[String]>([])
        func add(_ body: String) { all.withLock { $0.append(body) } }
        var now: [String] { all.withLock { $0 } }
    }

    /// The model: plain answers, `kb_add` for a wish (or once the user agreed), and a last word after the card. The
    /// answer to `unanswered` waits for `held`.
    private static func model(_ bodies: Bodies, asksFirst: Bool = false, held: DispatchSemaphore = .init(value: 0)) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { request in
            let body = String(decoding: request.body ?? Data(), as: UTF8.self)
            bodies.add(body)
            if body.contains("system_prompt_kb_refine") { return stream(["refined_kb": PromptStore.storedSnapshot(.kb).text]) }
            if body.contains("harmony_messages") { return stream(["assistant": saved]) }
            // The newest question is the one asked last in the request.
            let asked = (answers.map(\.question) + [wish, secondWish, agreed, unanswered]).compactMap { question in
                body.range(of: question, options: .backwards).map { (question, $0.lowerBound) }
            }.max { $0.1 < $1.1 }?.0
            switch asked {
            case unanswered:
                return .parked { held.wait(); return stream(["assistant": "Too late."]) }
            case wish where asksFirst:
                return stream(["assistant": "Shall I save that?"])
            case wish, secondWish, agreed:
                let entry = ["statement": asked == secondWish ? secondStatement : statement]
                let arguments = String(decoding: try! JSONSerialization.data(withJSONObject: entry), as: UTF8.self)
                return stream([
                    "assistant": "",
                    "tool_calls": [["id": "tc1", "function": ["name": "kb_add", "arguments": arguments]]],
                    "conversation_state": ["harmony_messages": [], "current_round": 1],
                ])
            default:
                return stream(["assistant": answers.first { $0.question == asked }?.answer ?? "?"])
            }
        }
        return http
    }

    /// The inbox chat's real pill on a store of its own, with the model faked.
    @MainActor
    private struct Chat {
        let host: ThreadChatTests.Host
        let view: UIView
        let pool: DatabasePool
        let bodies: Bodies
        let client: BackendClient
        var session: ChatPillState.Session { ChatPillState.shared.session(for: "inbox") }
        var cards: [AgentToolRouter.ActionConfirmation] { session.chatMessages.compactMap(\.actionConfirmation) }

        func send(_ words: String) async throws {
            let before = bodies.now.count
            let typed = ThreadChatTests.type(words, in: view)
            try #require(typed, "control: the chat has a field")
            try await ThreadChatTests.settle()
            let sent = HostedAccessibility.activate("chatSend", in: view)
            try #require(sent, "control: Send takes a tap")
            try await ThreadChatTests.wait { bodies.now.count > before }
        }

        func finish() async throws {
            try await ThreadChatTests.wait { !ActiveAgentTracker.shared.anyWorking }
            try await ThreadChatTests.settle()
        }

        func ask(_ words: String) async throws {
            try await send(words)
            try await finish()
        }

        func stop() async throws {
            #expect(HostedAccessibility.activate("chatStop", in: view), "control: Stop takes a tap")
            try await finish()
        }

        /// Asks, and waits for the card that comes with it.
        func askForACard(_ words: String) async throws -> AgentToolRouter.ActionConfirmation {
            let before = cards.count
            try await send(words)
            try await ThreadChatTests.wait { cards.count > before }
            try await ThreadChatTests.settle()
            let card = try #require(cards.last, "control: the card is open")
            try #require(!card.responseState.responded, "control: nobody has answered the card")
            return card
        }

        /// A tap on one of the card's two buttons, as `ActionConfirmationCard` does it.
        func answer(_ card: AgentToolRouter.ActionConfirmation, _ accepted: Bool) async throws {
            card.responseState.responded = true
            card.responseState.accepted = accepted
            card.onRespond(accepted)
            try await finish()
        }

        /// Closes the panel and opens it again more than 30 s later. Returns what was handed to the update, and takes it
        /// out of the store. Offline, so nothing leaves the real queue.
        func reopen() async throws -> [KBRefineSnapshot] {
            host.expanded = false
            try await ThreadChatTests.settle()
            NetworkMonitor.setConnectedForTesting(false)
            session.lastChatActivity = Date().addingTimeInterval(-31)
            host.expanded = true
            try await Task.sleep(for: .milliseconds(1500))
            await BackfillAIQueue.shared.cancelAllInFlight()
            let rows = try await pool.read { try PendingAIRefinement.fetchAll($0) }
            _ = try await pool.write { try PendingAIRefinement.deleteAll($0) }
            NetworkMonitor.setConnectedForTesting(true)
            return try rows.map { try $0.decodeKBRefine() }
        }

        /// The chat as the update sends it.
        func history(_ snapshot: KBRefineSnapshot) async throws -> String {
            let before = bodies.now.count
            try await KBRefinementService(backendClient: client).refineKB(sessionTurns: snapshot.toChatTurns())
            let request = try #require(bodies.now.dropFirst(before).first, "control: the update sent its request")
            let object = try #require(try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any])
            let system = try #require((object["messages"] as? [[String: Any]])?.first)
            return try #require(system["chat_history"] as? String)
        }
    }

    private func withChat(_ http: FakeHTTP.Scenario, _ bodies: Bodies, _ body: @escaping @MainActor (Chat) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        let (pool, directory, previous) = try ThreadChatTests.install()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        TabMailAuthService.signedInUserOverrideForTesting.withLock { $0 = .user("user-a") }
        defer { TabMailAuthService.signedInUserOverrideForTesting.withLock { $0 = nil } }
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: false)
        // The inbox pill shows its field only with AI active (else it offers Subscribe).
        let view = ChatSummaryQueueTests.SavedChatViewState()
        defer { view.restore() }
        view.setChatView(on: true)
        let connected = NetworkMonitor.checkConnected()
        defer { NetworkMonitor.setConnectedForTesting(connected) }
        let client = BackendClient(llmSession: http.session)
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = AIService(backendClient: client, peerProbe: { _ in nil })
        defer {
            ChatPillState.shared.aiService = .shared
            ChatPillState.shared.removeAllSessions()
            http.close()
        }
        try await HostedAccessibility.withAutomation {
            try await ThreadChatTests.withPill(nil) { host, view in
                host.expanded = true
                try await Task.sleep(for: .milliseconds(600))
                try await body(Chat(host: host, view: view, pool: pool, bodies: bodies, client: client))
            }
        }
    }

    private func notes() -> String { PromptStore.storedSnapshot(.kb).text }

    @Test("A chat whose card for an entry ended without a yes isn't read again; the next chat is", arguments: End.allCases)
    func aChatWithARefusalIsNotReadAgain(end: End) async throws {
        do { try await refusal(end) } catch {
            await PromptStoreTestCleanup.remove(tag: Self.tag, from: .shared)
            throw error
        }
        await PromptStoreTestCleanup.remove(tag: Self.tag, from: .shared)
    }

    private func refusal(_ end: End) async throws {
        let bodies = Bodies()
        try await withChat(Self.model(bodies, asksFirst: end.asksFirst), bodies) { chat in
            for (question, _) in Self.answers.prefix(3) { try await chat.ask(question) }
            if end.asksFirst { try await chat.ask(Self.wish) }
            if end == .yesThenDecline {
                let confirmed = try await chat.askForACard(Self.wish)
                try await chat.answer(confirmed, true)
            }
            let asked = end.asksFirst ? Self.agreed : end == .yesThenDecline ? Self.secondWish : Self.wish
            let card = try await chat.askForACard(asked)
            if end == .stillOpenThenDecline {
                let early = try await chat.reopen()
                #expect(early.isEmpty, "a chat with an open card hasn't ended")
                #expect(!chat.session.chatMessages.isEmpty && !card.responseState.responded, "it stays, and the card still waits")
            }
            if end.stops { try await chat.stop() } else { try await chat.answer(card, false) }
            #expect(card.responseState.responded && !card.responseState.accepted)
            // One more question, so the card isn't the last thing of the chat.
            try await chat.ask(Self.answers[3].question)

            let handedOver = try await chat.reopen()
            #expect(handedOver.isEmpty, "nothing of the chat is read again")
            #expect(chat.session.chatMessages.isEmpty, "control: the chat has ended")
            #expect(notes().contains(Self.statement) == (end == .yesThenDecline), "what was confirmed stays, nothing else is saved")
            #expect(!notes().contains(Self.secondStatement))

            for (question, _) in Self.answers.prefix(3) { try await chat.ask(question) }
            let next = try await chat.reopen()
            try #require(next.count == 1, "the next chat is read as usual")
            let history = try await chat.history(next[0])
            for (question, answer) in Self.answers.prefix(3) { #expect(history.contains(question) && history.contains(answer)) }
            #expect(!history.contains("Remember that"))
        }
    }

    @Test("A question stopped before its answer isn't read again; the others are")
    func aStoppedQuestionIsNotReadAgain() async throws {
        let bodies = Bodies()
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        try await withChat(Self.model(bodies, held: held), bodies) { chat in
            for (question, _) in Self.answers.prefix(3) { try await chat.ask(question) }
            try await chat.send(Self.unanswered)
            try await ThreadChatTests.settle()
            try await chat.stop()
            try await chat.ask(Self.answers[3].question)
            let handedOver = try await chat.reopen()
            try #require(handedOver.count == 1)
            let history = try await chat.history(handedOver[0])
            for (question, answer) in Self.answers { #expect(history.contains(question) && history.contains(answer)) }
            #expect(!history.contains(Self.unanswered))
        }
    }

    // MARK: - The rule itself

    private func turn(_ id: String, _ seconds: Double, type: String = "normal") -> ChatTurn {
        let isUser = id.hasPrefix("q")
        return ChatTurn(
            id: id, timestamp: seconds * 1000, role: isUser ? "user" : "assistant", content: isUser ? "chat_converse" : "text \(id)",
            userMessage: isUser ? "text \(id)" : nil, type: type, chars: 7, renderedContent: nil, sessionId: nil,
            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: isUser ? nil : "[]")
    }

    private func card(_ action: AgentToolRouter.ActionConfirmation.ActionType = .knowledgeAdd, responded: Bool = true, accepted: Bool) -> ChatMessage {
        let state = AgentToolRouter.ActionConfirmation.ResponseState()
        state.responded = responded
        state.accepted = accepted
        return ChatMessage(
            role: .agent, content: "", timestamp: Date(timeIntervalSince1970: 22),
            actionConfirmation: .init(
                action: action, emails: [], contacts: [], calendarEvents: [], templates: [], onRespond: { _ in }, responseState: state))
    }

    private var four: [ChatTurn] {
        [turn("q1", 10), turn("a1", 15), turn("q2", 20), turn("a2", 25), turn("q3", 30), turn("a3", 35), turn("q4", 40), turn("a4", 45)]
    }

    private func left(_ turns: [ChatTurn], _ cards: [ChatMessage] = []) -> [String] {
        ChatPillState().turnsToLearnFrom(turns, shown: cards).map(\.id)
    }

    @Test("One card for an entry without a yes leaves nothing of the chat; a yes changes nothing")
    func oneRefusalLeavesNothing() {
        #expect(left(four, [card(accepted: true)]) == four.map(\.id))
        #expect(left(four, [card(accepted: false)]).isEmpty)
        #expect(left(four, [card(responded: false, accepted: false)]).isEmpty, "nor one that is still open")
        #expect(left(four, [card(accepted: true), card(accepted: false)]).isEmpty)
        #expect(left(four, [card(accepted: false), card(accepted: true)]).isEmpty)
    }

    @Test("A No on a card for anything else changes nothing")
    func anotherCardsNoChangesNothing() {
        for action: AgentToolRouter.ActionConfirmation.ActionType in [.archive, .settingTurnOn, .knowledgeRemove, .calendarEventCreate] {
            #expect(left(four, [card(action, accepted: false)]) == four.map(\.id))
        }
    }

    @Test("A question without an answer, or an answer without its question, is left out wherever it stands; the others stay, in their order")
    func aQuestionWithoutAnAnswerIsLeftOut() {
        #expect(left(four) == four.map(\.id))
        #expect(left(four.filter { $0.id != "a1" }) == ["q2", "a2", "q3", "a3", "q4", "a4"])
        #expect(left(four.filter { $0.id != "a2" && $0.id != "a3" }) == ["q1", "a1", "q4", "a4"])
        #expect(left(four.filter { $0.id != "a4" }) == ["q1", "a1", "q2", "a2", "q3", "a3"])
        #expect(left([turn("q1", 10)]).isEmpty)
        // And an answer whose question the chat doesn't hold: the first of an older chat, or one that came late.
        #expect(left([turn("a0", 5)] + four.prefix(2) + [turn("a1b", 17)] + four[2..<4]) == ["q1", "a1", "q2", "a2"])
        #expect(left([]).isEmpty)
    }

    @Test("Only an answer of the assistant counts as one, not another line between two chats")
    func onlyAnAnswerCounts() {
        let broken = [turn("q1", 10), turn("a1", 15), turn("q2", 20), turn("b2", 25, type: "session_break"), turn("q3", 30), turn("a3", 35)]
        #expect(left(broken) == ["q1", "a1", "q3", "a3"])
    }

    @Test("With fewer than three questions left no update starts, and the notes stay as they are")
    func tooFewQuestionsStartNoUpdate() async throws {
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: false)
        let bodies = Bodies()
        let http = Self.model(bodies)
        defer { http.close() }
        let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session))
        let before = notes()
        func update(_ turns: [ChatTurn]) async throws {
            let kept = ChatPillState().turnsToLearnFrom(turns, shown: [])
            let snapshot = KBRefineSnapshot(sessionId: "s", enqueuedAt: 0, turns: kept.map(KBRefineSnapshot.Turn.from))
            try await service.refineKB(sessionTurns: snapshot.toChatTurns())
        }
        try await update(four.filter { $0.id != "a2" && $0.id != "a3" })
        #expect(bodies.now.isEmpty)
        #expect(notes() == before)
        try await update(four.filter { $0.id != "a2" })
        #expect(bodies.now.count == 1, "control: three questions left start one")
    }
}
