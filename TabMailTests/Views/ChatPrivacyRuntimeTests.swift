/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A client tool registered under its own name that answers `output` and counts its runs.
private final class CountingTool: AgentTool, Sendable {
    let name = "test_chat_privacy_tool_\(UUID().uuidString.prefix(8))"
    private let output: String
    private let count = Mutex(0)

    init(output: String) { self.output = output }

    var runs: Int { count.withLock { $0 } }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        count.withLock { $0 += 1 }
        return output
    }

    func register() async -> CountingTool {
        await ToolRegistry.shared.ensureDefaultToolsRegistered()
        await ToolRegistry.shared.register(self)
        return self
    }
}

/// The privacy filter through a real chat pill: what the user sees when it stops a turn, and the context a session's
/// turns share.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A turn the filter stops shows its own message and leaves neither a Retry nor a resume; the turn's tools ran once.
///  2. A session's turns filter on one context, so a value keeps its placeholder from turn to turn.
///  3. A resumed turn resends what was filtered and restores its answer against the cut-off turn's chain.
///
/// Each case opens the inbox pill for real in a window, its requests going to a fake backend.
@Suite("The privacy filter through a real chat pill", .serialized, .processGlobalState)
@MainActor
struct ChatPrivacyRuntimeTests {
    typealias Loop = PrivacyToolLoopTests

    /// Opens the inbox pill, its requests going to `http`, and runs `body` with its view and session.
    func withInboxPill(_ http: FakeHTTP.Scenario,
                       _ body: @MainActor (UIView, ChatPillState.Session) async throws -> Void) async throws {
        try await withPillRequests(to: http) {
            try await ThreadChatTests.withPill(nil) { host, view in
                host.expanded = true
                try await Task.sleep(for: .milliseconds(600))
                try await body(view, ChatPillState.shared.session(for: "inbox"))
            }
        }
    }

    /// Runs `body` with a fresh database and every pill's requests going to `http`.
    func withPillRequests(to http: FakeHTTP.Scenario, _ body: @MainActor () async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = AIService(
            backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
        ChatFieldWords.shared = ChatFieldWords()
        // The inbox pill shows its field only with AI on; set as the chat view's tests do.
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        saved.setChatView(on: true)
        defer {
            ChatPillState.shared.aiService = .shared
            ChatPillState.shared.removeAllSessions()
            ChatFieldWords.shared = ChatFieldWords()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        try await HostedAccessibility.withAutomation {
            try await body()
        }
    }

    /// Types `words` into the pill and taps Send.
    static func send(_ words: String, in view: UIView) async throws {
        try await ChatReplyRecoveryTests.waitUntil { ThreadChatTests.type(words, in: view) }
        #expect(ThreadChatTests.type(words, in: view), "control: the pill takes words")
        try await Task.sleep(for: .milliseconds(300))
        #expect(HostedAccessibility.activate("chatSend", in: view),
                "control: Send takes a tap: \(HostedAccessibility.identifiers(in: view))")
    }

    /// Waits until `count` requests went out and the turn ended.
    static func settled(_ http: FakeHTTP.Scenario, count: Int) async throws {
        try await ChatReplyRecoveryTests.waitUntil { http.recordedCalls().count == count && !ActiveAgentTracker.shared.anyWorking }
        #expect(http.recordedCalls().count == count, "control: \(count) requests went out")
    }

    static func userMessage(_ body: Data?) throws -> String {
        try #require(try Loop.messages(body).last?["user_message"] as? String)
    }

    @Test("A turn the filter stops after a tool ran shows its own message, with neither Retry nor a resume, and runs the tool once")
    func filterStopAfterATool() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let tool = await CountingTool(output: Loop.laterCodeText).register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Loop.toolRound([("call-1", tool.name, "{}")]))
        try await withInboxPill(http) { view, session in
            // The user's words hold the value bare; the tool's output cues it, so the next round cannot be sent.
            try await Self.send("Is \(Loop.laterCode) right?", in: view)
            try await Self.settled(http, count: 1)
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.content == DynamicIslandChat.privacyStoppedMessage }
            #expect(session.chatMessages.last?.content == DynamicIslandChat.privacyStoppedMessage, "the filter's own message")
            #expect(tool.runs == 1, "the tool ran once and its effect stands")
            #expect(session.lastFailedSend == nil, "no Retry of the turn")
            #expect(session.pendingResume == nil, "no resume of the turn")
            try await Task.sleep(for: .milliseconds(300))
            #expect(!HostedAccessibility.identifiers(in: view).contains("chatRetry"),
                    "the field offers no Retry: \(HostedAccessibility.identifiers(in: view))")
        }
    }

    @Test("A session's turns share one context: a value keeps its placeholder from turn to turn")
    func turnsShareTheSessionsContext() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Loop.stream(["assistant": "Noted."]))
        try await withInboxPill(http) { view, _ in
            try await Self.send(Loop.codeText, in: view)
            try await Self.settled(http, count: 1)
            try await Self.send(Loop.codeText, in: view)
            try await Self.settled(http, count: 2)
            let calls = http.recordedCalls()
            guard calls.count == 2 else { return }
            let first = try Self.userMessage(calls[0].body), second = try Self.userMessage(calls[1].body)
            let placeholder = try #require(Loop.placeholders(in: first).first, "control: the first turn hid the code: \(first)")
            #expect(!first.contains(Loop.code) && !second.contains(Loop.code))
            #expect(Loop.placeholders(in: second) == [placeholder], "the second turn's code keeps its placeholder: \(second)")
        }
    }

    @Test("A resumed turn resends what was filtered and shows its answer with the real value")
    func resumeRestoresAgainstTheCutOffTurn() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let calls = Mutex(0)
        http.register(path: "/completions/chat", method: "POST") { request in
            guard calls.withLock({ $0 += 1; return $0 }) > 1 else { return .transportError(.networkConnectionLost) }
            return Loop.stream(["assistant": "Your code: \(Loop.firstPlaceholder(request.body))"])
        }
        try await withInboxPill(http) { view, session in
            try await Self.send(Loop.codeText, in: view)
            try await Self.settled(http, count: 1)
            try await ChatReplyRecoveryTests.waitUntil { session.pendingResume != nil }
            #expect(session.pendingResume != nil, "control: the cut-off turn can be resumed")
            try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
            #expect(HostedAccessibility.activate("chatRetry", in: view),
                    "control: Retry takes a tap: \(HostedAccessibility.identifiers(in: view))")
            try await Self.settled(http, count: 2)
            let recorded = http.recordedCalls()
            guard recorded.count == 2 else { return }
            #expect(try Loop.sameRound(recorded[0].body, recorded[1].body), "the resume resends the filtered request")
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.role == .agent }
            #expect(session.chatMessages.last?.content.contains("Your code: \(Loop.code)") == true,
                    "the answer shows the real value: \(session.chatMessages.last?.content ?? "")")
            // The answer is saved before it shows, its hidden value as a token.
            let saved = try await AppDatabase.dbPool.read { db in try ChatTurn.fetchAll(db) }.filter { $0.role == "assistant" }
            guard saved.count == 1 else { Issue.record("\(saved.count) saved answers"); return }
            #expect(saved[0].content.hasPrefix("Your code: [CODE_"), "saved: \(saved[0].content)")
            #expect(PrivacyValues(json: saved[0].privacyValues).entries.map(\.value) == [Loop.code])
        }
    }
}
