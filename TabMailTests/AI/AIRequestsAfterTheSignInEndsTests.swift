/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// The sign-in service as a test answers it, with a stored session whose token has run out. The store and the token
/// coordinator are the app's own.
final class EndedSignIn: Sendable {
    enum Service: String, CaseIterable, Sendable {
        /// It refuses the session for good.
        case ended
        case fails, offline
        case renews
    }

    private final class Answers: Sendable {
        private let state: Mutex<(service: Service, requests: Int)>
        init(_ service: Service) { state = Mutex((service, 0)) }
        var requests: Int { state.withLock { $0.requests } }
        func set(_ service: Service) { state.withLock { $0.service = service } }

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            let service = state.withLock { state -> Service in
                state.requests += 1
                return state.service
            }
            let status: Int, body: Data
            switch service {
            case .ended: (status, body) = (400, Data(#"{"code":400,"error_code":"refresh_token_not_found","msg":"synthetic"}"#.utf8))
            case .fails: (status, body) = (503, Data())
            case .offline: throw URLError(.notConnectedToInternet)
            case .renews:
                (status, body) = (200, try CredentialTestHarness.sessionData(
                    access: "renewed", refresh: "refresh-2", expired: false))
            }
            let url = try #require(request.url)
            return (body, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
    }

    let tokens: TabMailTokenCoordinator
    private let harness = CredentialTestHarness()
    private let answers: Answers

    @MainActor
    init(_ service: Service) throws {
        let answers = Answers(service)
        self.answers = answers
        let store = harness.sessions
        try store.installNewSession(CredentialTestHarness.sessionData())
        tokens = TabMailTokenCoordinator(sessionStore: store) { try answers.answer($0) }
    }

    func set(_ service: Service) { answers.set(service) }
    /// How often a new token was asked for.
    var requests: Int { answers.requests }

    /// What a new sign-in of the same person stores.
    @MainActor
    func signInAgain() throws {
        try harness.sessions.installNewSession(CredentialTestHarness.sessionData(access: "new-access", refresh: "new-refresh", expired: false))
    }

    /// The stored token runs out, as it does an hour after it was given.
    @MainActor
    func tokenRunsOut() throws {
        try harness.sessions.installNewSession(CredentialTestHarness.sessionData())
    }

    func client(_ http: FakeHTTP.Scenario, isAIOff: Bool = false) -> BackendClient {
        BackendClient(llmSession: http.session, isAIOff: { isAIOff }, limits: AIRequestLimits(), needsSignIn: true, tokens: tokens)
    }
}

/// When the sign-in service has ended the session, no AI request goes out, and the chat says so with the way to sign in
/// again. No connection, or a service that fails for a while, is no ended sign-in: it keeps its own line and Retry.
@Suite("AI requests after the sign-in ends", .serialized, .processGlobalState)
@MainActor
struct AIRequestsAfterTheSignInEndsTests {
    typealias Send = AIRequestsNeedASignInTests.Send
    typealias Loop = PrivacyToolLoopTests

    nonisolated static let line = "You've been signed out. Go to TabMail Account to sign in again."

    // MARK: - The request

    @Test("Once the sign-in has ended, no way of sending an AI request sends one, and its error says so", arguments: Send.allCases)
    func nothingIsSent(kind: Send) async throws {
        let signIn = try EndedSignIn(.ended)
        let http = AIRequestsNeedASignInTests.backend()
        defer { http.close() }
        let error = await AIRequestsNeedASignInTests.error(kind, signIn.client(http))
        if kind == .transcription {
            #expect(error as? DictationError == .unauthorized, "\(String(describing: error))")
        } else {
            #expect(error is SignInEndedError, "\(String(describing: error))")
        }
        #expect(http.recordedCalls().isEmpty)
        #expect(signIn.requests == 1, "control: the service was asked")
    }

    @Test("No connection, or a sign-in service that fails, stays a connection failure", arguments: Send.allCases,
          [EndedSignIn.Service.fails, .offline])
    func aFailureThatPassesIsNoEndedSignIn(kind: Send, service: EndedSignIn.Service) async throws {
        try await SignedInUserForTesting.withNobody {
            SignedInUserForTesting.set(.user("user-a"))
            let signIn = try EndedSignIn(service)
            let http = AIRequestsNeedASignInTests.backend()
            defer { http.close() }
            let error = try #require(await AIRequestsNeedASignInTests.error(kind, signIn.client(http)))
            #expect(error is ChatConnectionLostError || BackendClient.isConnectionLost(error), "\(error)")
            #expect(http.recordedCalls().isEmpty)
            #expect(signIn.requests > 0, "control: the service was asked")
        }
    }

    @Test("With AI turned off, a request ends as AI off, not with a sign-in line")
    func aiOffComesFirst() async throws {
        let signIn = try EndedSignIn(.ended)
        let http = AIRequestsNeedASignInTests.backend()
        defer { http.close() }
        let error = await AIRequestsNeedASignInTests.error(.toolLoop, signIn.client(http, isAIOff: true))
        #expect(error is AIOffError, "\(String(describing: error))")
        #expect(http.recordedCalls().isEmpty)
    }

    @Test("Only an ended sign-in and a missing subscription send the user to TabMail Account")
    func whichErrorsSendToTheAccount() throws {
        let subscribe = "Active subscription required. Go to TabMail Account to subscribe."
        #expect(DynamicIslandChat.accountLine(SignInEndedError()) == Self.line)
        #expect(DynamicIslandChat.accountLine(BackendError.requestFailed(statusCode: 402)) == subscribe)
        #expect(DynamicIslandChat.accountLine(BackendError.forbidden) == subscribe)
        // Our server's 401 says nothing about the session at the sign-in service.
        #expect(DynamicIslandChat.accountLine(BackendError.unauthorized) == nil)
        #expect(DynamicIslandChat.accountLine(BackendError.requestFailed(statusCode: 500)) == nil)
        #expect(DynamicIslandChat.accountLine(URLError(.notConnectedToInternet)) == nil)
        for code in ["byok_key_rejected", "byok_rate_limited"] {
            let refusal = try #require(OwnKeyRefusal(CompletionsResponse(
                assistant: nil, token_usage: nil, error: nil, byok_provider: "openai", error_code: code)))
            #expect(DynamicIslandChat.accountLine(refusal) == nil, "\(code)")
        }
    }

    // MARK: - The chat

    /// A fake backend whose first answer is `first`, if any, and every later one "Friday works.".
    private static func chatBackend(first: FakeHTTP.CannedResponse? = nil,
                                    _ tokens: AIRequestsNeedASignInTests.Tokens = .init()) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        let calls = Mutex(0)
        http.register(path: "/completions/chat", method: "POST") { request in
            tokens.note(request.header("Authorization"))
            let number = calls.withLock { $0 += 1; return $0 }
            if number == 1, let first { return first }
            return Loop.stream(["assistant": "Friday works."])
        }
        return http
    }

    /// Opens the inbox pill with `signIn`'s client behind it.
    private func withPill(_ signIn: EndedSignIn, _ http: FakeHTTP.Scenario,
                          _ body: @MainActor (UIView, ChatPillState.Session) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            ChatPillState.shared.aiService = AIService(backendClient: signIn.client(http), peerProbe: { _ in nil })
            SignedInUserForTesting.set(.user("user-a"))
            defer { SignedInUserForTesting.set(nil) }
            try await body(view, session)
        }
    }

    /// The turn ended with the line, on screen as the banner that opens TabMail Account, with nothing to try again.
    private func expectTheLine(_ session: ChatPillState.Session, in view: UIView) async throws {
        try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.role == .warning && !ActiveAgentTracker.shared.anyWorking }
        #expect(session.chatMessages.last?.content == Self.line)
        #expect(session.chatMessages.last?.role == .warning)
        try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.labels(in: view).contains { $0.contains(Self.line) } }
        #expect(HostedAccessibility.labels(in: view).contains { $0.contains(Self.line) }, "the line is on screen")
        #expect(session.lastFailedSend == nil && session.pendingResume == nil, "nothing to try again")
        #expect(!HostedAccessibility.identifiers(in: view).contains("chatRetry"))
    }

    @Test("A chat message says that the sign-in has ended; signed in again, the same message goes out")
    func aMessageSaysSo() async throws {
        let signIn = try EndedSignIn(.ended)
        let tokens = AIRequestsNeedASignInTests.Tokens()
        let http = Self.chatBackend(tokens)
        defer { http.close() }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await expectTheLine(session, in: view)
            #expect(http.recordedCalls().isEmpty)

            try signIn.signInAgain()
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.role == .agent }
            #expect(session.chatMessages.last?.content.contains("Friday works.") == true, "\(session.chatMessages.last?.content ?? "")")
            #expect(tokens.all == ["Bearer new-access"])
        }
    }

    @Test("A turn that lost its connection says so when it is tried again after the sign-in has ended")
    func aResumedTurnSaysSo() async throws {
        let signIn = try EndedSignIn(.renews)
        let http = Self.chatBackend(first: .transportError(.networkConnectionLost))
        defer { http.close() }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
            #expect(session.pendingResume != nil, "control: the turn can be resumed")
            #expect(http.recordedCalls().count == 1)

            // Meanwhile the session ended.
            let over = try EndedSignIn(.ended)
            ChatPillState.shared.aiService = AIService(backendClient: over.client(http), peerProbe: { _ in nil })
            #expect(HostedAccessibility.activate("chatRetry", in: view), "control: Retry takes a tap")
            try await expectTheLine(session, in: view)
            #expect(http.recordedCalls().count == 1, "nothing more is sent")
        }
    }

    @Test("A sign-in that ends while the assistant uses a tool ends the turn with the line, and nothing more is sent")
    func itEndsInTheMiddleOfATurn() async throws {
        let signIn = try EndedSignIn(.ended)
        try signIn.signInAgain()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { try? signIn.tokenRunsOut() } }
            return Loop.toolRound([("tc-1", "memory_search", #"{"query":"lunch"}"#)])
        }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await expectTheLine(session, in: view)
            #expect(http.recordedCalls().count == 1)
            #expect(signIn.requests == 1, "control: the second round asked for a token")
        }
    }

    @Test("Without a connection to the sign-in service the chat keeps its connection line and Retry",
          arguments: [EndedSignIn.Service.fails, .offline])
    func aConnectionFailureKeepsRetry(service: EndedSignIn.Service) async throws {
        let signIn = try EndedSignIn(service)
        let http = Self.chatBackend()
        defer { http.close() }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
            #expect(HostedAccessibility.identifiers(in: view).contains("chatRetry"))
            #expect(!session.chatMessages.contains { $0.role == .warning })

            signIn.set(.renews)
            #expect(HostedAccessibility.activate("chatRetry", in: view), "control: Retry takes a tap")
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.content.contains("Friday works.") == true }
            #expect(session.chatMessages.last?.content.contains("Friday works.") == true)
        }
    }

    @Test("With an own key and a working sign-in the line never appears, also when the provider refuses the key",
          arguments: ["byok_key_rejected", "byok_rate_limited", nil])
    func anOwnKeyNeverShowsIt(code: String?) async throws {
        let signIn = try EndedSignIn(.renews)
        let http = Self.chatBackend(first: code.map { Loop.stream(["error_code": $0, "byok_provider": "openai"]) })
        defer { http.close() }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last.map { $0.role != .user } ?? false }
            #expect(session.chatMessages.last?.role == (code == nil ? .agent : .providerError))
            #expect(!session.chatMessages.contains { $0.content == Self.line || $0.role == .warning })
        }
    }

    /// The compose screen's chat, open on a new email.
    private struct ComposePill: View {
        let cursor: ComposeGenerationCursor
        @State private var expanded = true
        var body: some View {
            DynamicIslandChat(
                draftSubject: "Lunch", draftBody: "See you Thursday.", composeContext: ComposeEditMarkerTests.context,
                draftId: "ended-sign-in-draft", composeGenerationCursor: cursor, isExpanded: $expanded)
            .environment(\.hasTabMailSession, true)
        }
    }

    @Test("A compose edit says so too")
    func aComposeEditSaysSo() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let signIn = try EndedSignIn(.ended)
        let http = Self.chatBackend()
        defer { http.close() }
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        try await ChatPrivacyRuntimeTests().withPillRequests(to: http) {
            ChatPillState.shared.aiService = AIService(backendClient: signIn.client(http), peerProbe: { _ in nil })
            try await ThreadChatTests.mount(ComposePill(cursor: cursor)) { view in
                let session = ChatPillState.shared.session(
                    for: ActiveAgentTracker.composeSessionKey(draftId: "ended-sign-in-draft", epoch: cursor.newEpoch))
                try await Task.sleep(for: .milliseconds(600))
                try await ChatPrivacyRuntimeTests.send("Move it to Friday", in: view)
                try await expectTheLine(session, in: view)
                #expect(http.recordedCalls().isEmpty)
            }
        }
    }

    @Test("A tap on the line asks for TabMail Account")
    func aTapOpensTheAccount() async throws {
        let signIn = try EndedSignIn(.ended)
        let http = Self.chatBackend()
        defer { http.close() }
        let opened = Mutex(0)
        let observer = NotificationCenter.default.addObserver(forName: .navigateToAccount, object: nil, queue: nil) { _ in
            opened.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await withPill(signIn, http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await expectTheLine(session, in: view)
            let banner = try #require(HostedAccessibility.elements(under: view).first {
                $0.accessibilityLabel?.contains(Self.line) == true && $0.accessibilityTraits.contains(.button)
            })
            #expect(banner.accessibilityActivate())
            #expect(opened.withLock { $0 } == 1)
        }
    }
}
