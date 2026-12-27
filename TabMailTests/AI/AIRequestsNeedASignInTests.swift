/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// Every AI request needs a sign-in: without a token it is not sent, whoever asked for it. Signed out, it ends as the
/// server's own refusal does; signed in without a token to be had now, as a dropped connection, which can be tried again.
/// A session that the sign-in service has ended: `AIRequestsAfterTheSignInEndsTests`.
@Suite("AI requests need a sign-in", .serialized, .processGlobalState)
struct AIRequestsNeedASignInTests {
    enum Send: String, CaseIterable, Sendable {
        case completions, completionsDirect, maintenance, toolLoop, toolLoopDirect, transcription
    }

    private static let request = CompletionsRequest(messages: [], client_timezone: "UTC", disable_tools: nil)

    private static func send(_ kind: Send, _ client: BackendClient) async throws {
        switch kind {
        case .completions: _ = try await client.sendCompletions(Self.request, privacy: nil)
        case .completionsDirect: _ = try await client.sendCompletionsDirect(Self.request, privacy: nil)
        case .maintenance: _ = try await client.sendCompletionsDirect(Self.request, longTimeout: true, privacy: nil)
        case .toolLoop: _ = try await client.sendCompletionsWithTools(Self.request, privacy: try PrivacyToolLoop(.text, scope: .single()))
        case .toolLoopDirect: _ = try await client.sendCompletionsWithToolsDirect(Self.request, privacy: try PrivacyToolLoop(.text, scope: .single()))
        case .transcription: _ = try await client.transcribeDictation(flac: Data([1, 2, 3]), language: nil, prepared: .test())
        }
    }

    /// How `kind` ends over `client`; nil once it is answered.
    static func error(_ kind: Send, _ client: BackendClient) async -> (any Error)? {
        do { try await send(kind, client); return nil } catch { return error }
    }

    /// The `Authorization` header of each request the backend got.
    final class Tokens: Sendable {
        private let seen = Mutex<[String?]>([])
        var all: [String?] { seen.withLock { $0 } }
        func note(_ token: String?) { seen.withLock { $0.append(token) } }
    }

    static func backend(_ tokens: Tokens = Tokens()) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        let body = Data(("event: final\ndata: " + #"{"assistant":"Here is the answer."}"# + "\n\n").utf8)
        http.register(path: "/completions/chat", method: "POST") { request in
            tokens.note(request.header("Authorization"))
            return .bytes(body, contentType: "text/event-stream")
        }
        http.register(path: DictationConfig.transcribePath, method: "POST") { request in
            tokens.note(request.header("Authorization"))
            return .json(raw: #"{"text":"hello"}"#)
        }
        return http
    }

    private func client(_ http: FakeHTTP.Scenario) -> BackendClient {
        BackendClient(llmSession: http.session, isAIOff: { false }, limits: AIRequestLimits(), needsSignIn: true)
    }

    @Test("Signed out, no way of sending an AI request sends one, and it ends as the server's refusal does", arguments: Send.allCases)
    func signedOutSendsNothing(kind: Send) async throws {
        try await SignedInUserForTesting.withNobody {
            let http = Self.backend()
            defer { http.close() }
            let error = await Self.error(kind, client(http))
            if kind == .transcription {
                #expect(error as? DictationError == .unauthorized, "\(String(describing: error))")
            } else if case BackendError.unauthorized? = error {} else {
                Issue.record("not refused as unauthorized: \(String(describing: error))")
            }
            #expect(http.recordedCalls().isEmpty)
        }
    }

    @Test("With no session to be found now, but nobody signed out, nothing is sent either, and it can be tried again", arguments: Send.allCases)
    func noTokenNowIsAConnectionFailure(kind: Send) async throws {
        try await SignedInUserForTesting.withNobody {
            SignedInUserForTesting.set(.user("user-a"))
            let http = Self.backend()
            defer { http.close() }
            let error = try #require(await Self.error(kind, client(http)))
            #expect(error is ChatConnectionLostError || BackendClient.isConnectionLost(error), "\(error)")
            #expect(http.recordedCalls().isEmpty)
        }
    }

    @Test("Signed in, every AI request is sent with the session's token", arguments: Send.allCases)
    func signedInSends(kind: Send) async throws {
        try await SignedInUserForTesting.withNobody {
            try SignedInUserForTesting.signIn("user-a", token: "needs-sign-in-access")
            #expect(TabMailAuthService.signedInUser() == .user("user-a"))
            let tokens = Tokens()
            let http = Self.backend(tokens)
            defer { http.close() }
            try await Self.send(kind, client(http))
            #expect(tokens.all == ["Bearer needs-sign-in-access"])
        }
    }

    @Test("The demo's requests are sent with its own token, with nobody signed in", arguments: Send.allCases)
    func theDemoSends(kind: Send) async throws {
        try await SignedInUserForTesting.withNobody {
            let session = DemoTokenManager.DemoSession(
                accessToken: "test-demo-token", sub: "test",
                expiresAt: Int(Date().addingTimeInterval(3600).timeIntervalSince1970))
            try KeychainHelper.save(try JSONEncoder().encode(session), for: "demo_session")
            await MainActor.run {
                DemoModeStore.shared._resetForTests()
                DemoModeStore.shared.isActive = true
            }
            let tokens = Tokens()
            let http = Self.backend(tokens)
            let client = client(http)
            let error = await Self.error(kind, client)
            let refuses = client.isSignedOut
            await MainActor.run { DemoModeStore.shared._resetForTests() }
            DemoTokenManager.clearSession()
            #expect(error == nil, "\(String(describing: error))")
            #expect(tokens.all == ["Bearer test-demo-token"])
            #expect(!refuses)
            http.close()
        }
    }

    @Test("The app's own client always checks; Recompute reads the same answer")
    func theAppsClientChecks() async throws {
        try await SignedInUserForTesting.withNobody {
            #expect(BackendClient().isSignedOut)
            #expect(AIService.shared.isSignedOut)
            SignedInUserForTesting.set(.unknown)
            #expect(!AIService.shared.isSignedOut, "a session that can't be read is not a sign-out")
            SignedInUserForTesting.set(.user("user-a"))
            #expect(!AIService.shared.isSignedOut)
        }
    }
}
