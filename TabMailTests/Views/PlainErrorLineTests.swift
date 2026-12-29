/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// The words a user reads when a send or a chat request fails, and what VoiceOver says for Send.
///
/// THE SYSTEM PROPERTY: a failure shows a plain sentence that says what to do. A library's or the
/// system's own error text (type names, status codes, domains) never reaches the screen. The one text
/// quoted is a mail server's reason for refusing a message, without its codes. The log names a send's error
/// by kind and code, never by its own text, which can hold a recipient's address.
@Suite("Plain error lines", .serialized, .processGlobalState)
@MainActor
struct PlainErrorLineTests {
    /// Words only an error's own text has.
    nonisolated static let technical = "raw-detail-7f3"

    private static func isPlain(_ line: String) -> Bool {
        !line.contains(technical) && !line.contains("SMTP") && !line.contains("Error") && !line.contains("(")
            && !line.contains(where: \.isNumber) && line.hasSuffix(".")
    }

    // MARK: - The Outbox

    nonisolated static let sendFailures: [(error: any Error, says: String)] = [
        (refusal("550 5.1.1"), "didn't accept the message. Check the addresses"),
        (SMTPError.commandFailed("550 \(technical)"), "couldn't be sent. Retry"),
        (SMTPSendError(phase: .content, acceptance: .notAccepted, reason: .transport(technical)), "couldn't be sent. Retry"),
        (SMTPError.invalidResponse(technical), "couldn't be sent. Retry"),
        (SMTPError.invalidEmailAddress(technical), "An address isn't valid"),
        (SMTPError.messageTooLarge(messageSizeOctets: 30_000_000, maximumMessageSizeOctets: 20_000_000), "too large"),
        (SMTPError.authenticationFailed("535 \(technical)"), "refused the sign-in"),
        (ProviderError.authenticationFailed, "refused the sign-in"),
        (AuthError.refreshFailed(underlying: "server_error \(technical)"), "couldn't sign in to your mail account"),
        (SMTPError.tlsFailed(technical), "encrypted connection"),
        (SMTPError.unexpectedResponse(SMTPResponse(code: 554, message: "554 5.7.1")), "refused the connection. Check the account"),
        (ProviderError.networkError(underlying: NSError(domain: technical, code: 400)), "couldn't be sent. Retry"),
        (NSError(domain: technical, code: 7), "couldn't be sent. Retry"),
    ]

    @Test("A failed Outbox row says what to do, never the error's own text", arguments: sendFailures.indices)
    func failedSendLineIsPlain(_ index: Int) {
        let failure = Self.sendFailures[index]
        let line = AccountManager.failedSendLine(failure.error)
        #expect(line.contains(failure.says), "\(line)")
        #expect(Self.isPlain(line), "\(line)")
    }

    /// The app wraps every refresh error the same way, an outage of the sign-in service included.
    @Test("A sign-in that could not be renewed is not called a refusal", arguments: [
        "tokenExchangeFailed(\"server_error\")", "The request timed out.", "<html>Sign in to this network</html>",
    ])
    func failedRefreshClaimsNoRefusal(_ cause: String) {
        let line = AccountManager.failedSendLine(AuthError.refreshFailed(underlying: cause))
        #expect(!line.contains("refused"), "\(line)")
        #expect(line.contains("Settings"), "\(line)")
    }

    /// A refusal as SwiftMail reports one: the reply's lines, codes included.
    nonisolated private static func refusal(_ reply: String) -> SMTPSendError {
        SMTPSendError(phase: .content, acceptance: .rejectedPermanently, reason: .reply(SMTPResponse(code: 550, message: reply)))
    }

    @Test("A server that refuses the message is quoted: its words, never its codes", arguments: [
        ("550 5.4.5 Daily sending limit exceeded", "Daily sending limit exceeded"),
        ("550-5.4.5 Daily user sending limit exceeded. For more\n550-5.4.5 information go to\n550 5.4.5 https://support.example.com/a/166852.",
         "Daily user sending limit exceeded. For more information go to https://support.example.com/a/166852"),
        ("552 Mailbox full.", "Mailbox full"),
        ("550-\n550 Blocked: 3 links", "Blocked: 3 links"),
    ])
    func refusalQuotesTheServer(_ reply: String, _ words: String) {
        #expect(AccountManager.failedSendLine(Self.refusal(reply))
            == "Your mail server didn't accept the message. It said: \"\(words)\".")
        #expect(AccountManager.failedSendLine(SMTPError.unexpectedResponse(SMTPResponse(code: 550, message: reply)))
            == "Your mail server refused the connection. It said: \"\(words)\".")
    }

    @Test("A reply with no words is not quoted", arguments: ["550", "550 5.7.1", "550 ...", "550-5.7.1\n550 5.7.1"])
    func codesAloneAreNotQuoted(_ reply: String) {
        #expect(AccountManager.failedSendLine(Self.refusal(reply))
            == "Your mail server didn't accept the message. Check the addresses, then retry or move it to Drafts.")
    }

    /// An SMTP session that signs in and refuses every message with `error`.
    struct RefusingSession: SMTPSubmissionSession {
        let error: any Error
        func openConnection() async throws {}
        func authenticate(username: String, password: String) async throws {}
        func submit(_ email: Email) async throws { throw error }
        func close() async throws {}
    }

    /// The second error reads as a connection problem, which a retried send does not log.
    @Test("A send that ends Failed stores the plain line, and the error log names the error without its text", arguments: [
        (refusal("550 5.4.5 Daily sending limit exceeded, \(technical)"),
         "Your mail server didn't accept the message. It said: \"Daily sending limit exceeded, \(technical)\".",
         "SMTPSendError reply 550 during message content"),
        (SMTPError.commandFailed("command failed: \(technical)"), "The message couldn't be sent. Retry, or move it to Drafts.",
         "SMTPError commandFailed"),
        (SMTPSendError(phase: .rcptTo, acceptance: .notAccepted,
                       reason: .reply(SMTPResponse(code: 550, message: "550 5.1.1 <\(technical)@example.com>: no such user")),
                       rejectedRecipient: EmailAddress(address: "\(technical)@example.com")),
         "Your mail server didn't accept the message. It said: \"<\(technical)@example.com>: no such user\".",
         "SMTPSendError reply 550 during RCPT TO"),
    ] as [(any Error, String, String)])
    nonisolated func failedSendIsLoggedByKind(_ error: any Error, _ line: String, _ kind: String) async throws {
        let url = Self.useOwnLog()
        defer { Self.dropLog(url) }
        let (states, row) = try await MailTransportEncryptionTests.drainSend(smtpPort: 1, drains: 3) { provider in
            provider.setSMTPSessionFactoryForTesting { RefusingSession(error: error) }
        }
        #expect(states.last == "\(OutboxStatus.failed.rawValue) 3", "\(states)")
        #expect(row?.errorMessage == line, "\(String(describing: row?.errorMessage))")
        let log = AppLogStore.read(channel: .error)
        #expect(log.contains("Send failed for \(row?.id ?? "no row"): \(kind)"), "\(log)")
        #expect(!log.contains(Self.technical), "\(log)")
    }

    @Test("A server that can't encrypt keeps its own sentence, which names the port to try")
    func encryptionRefusalKeepsItsSentence() {
        let refusal = IMAPTransportSecurityError.noEncryptedConnection(host: "mail.example.com", port: 587, encryptedPort: 465)
        #expect(AccountManager.failedSendLine(refusal) == refusal.description)
    }

    // MARK: - The chat

    nonisolated static let requestFailures: [(error: any Error, says: String)] = [
        (BackendError.requestFailed(statusCode: 500), "Please try again"),
        (BackendError.unauthorized, "Please try again"),
        (AIService.ChatError.serverError(technical), "Please try again"),
        (NSError(domain: technical, code: 7), "Please try again"),
        (AIOffError(), "AI is turned off in Settings"),
        (DemoError.callBudgetExhausted, "Demo AI call limit reached"),
        (InlineEditFailure(message: "The edit could not be read. Please try again."), "The edit could not be read"),
    ]

    @Test("A failed chat request says what to do, never the error's own text", arguments: requestFailures.indices)
    func failedRequestLineIsPlain(_ index: Int) {
        let failure = Self.requestFailures[index]
        let line = DynamicIslandChat.failedRequestLine(failure.error)
        #expect(line.contains(failure.says), "\(line)")
        #expect(Self.isPlain(line), "\(line)")
    }

    @Test("In the real chat, VoiceOver calls the button Send, and a request the server fails shows the plain line")
    func chatShowsThePlainLine() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: .status(500))
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            let send = HostedAccessibility.labelsAndValues(of: "chatSend", in: view).map(\.label)
            #expect(send == ["Send"], "VoiceOver says \(send)")
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { session.lastFailedSend != nil }
            let shown = try #require(session.chatMessages.last?.content)
            #expect(shown == "Something went wrong. Please try again.")
        }
    }

    @Test("A resumed answer the server fails shows the plain line")
    func resumeShowsThePlainLine() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let calls = Mutex(0)
        http.register(path: "/completions/chat", method: "POST") { _ in
            calls.withLock { $0 += 1; return $0 } == 1 ? .transportError(.networkConnectionLost) : .status(500)
        }
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
            #expect(session.pendingResume != nil, "control: the cut-off turn can be resumed")
            #expect(HostedAccessibility.activate("chatRetry", in: view), "control: Retry takes a tap")
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.role == .agent }
            #expect(session.chatMessages.last?.content == "Something went wrong. Please try again.")
            #expect(http.recordedCalls().count == 2, "control: the resume went out")
        }
    }

    // MARK: - The user's own API key (ios#2082)

    /// Part of a key, as a provider repeats it in its error.
    nonisolated private static let keyPart = "sk-made-up-7f3"

    /// The backend's last event when the provider of the user's own key answers with an error.
    nonisolated private static func ownKeyRefusal(_ code: String, detail: String, error: String?) throws -> FakeHTTP.CannedResponse {
        let event = try JSONSerialization.data(withJSONObject: [
            "assistant": NSNull(), "error": error.map { $0 as Any } ?? NSNull(), "byok_routed": true, "byok_provider": "openai",
            "byok_tier": "interactive", "error_code": code, "error_detail": detail,
        ])
        return .bytes(Data("event: final\ndata: ".utf8) + event + Data("\n\n".utf8), contentType: "text/event-stream")
    }

    nonisolated private static let keyDetail = #"{"error": {"message": "Incorrect API key \"\#(keyPart)\" provided.", "type": "invalid_request_error"}}"#
    nonisolated private static let keyLine = "OpenAI didn't accept the request. It said: \"Incorrect API key \"\(keyPart)\" provided\". Check your key in TabMail Settings > Manage API Keys."

    @Test("What the provider of the user's own key says is shown, cut short or not; a refused key points to Settings, and waiting is advised only where it helps", arguments: [
        ("byok_key_rejected", keyDetail, keyLine),
        ("byok_rate_limited", #"{"type": "error", "error": {"type": "rate_limit_error", "message": "Your credit balance is too low."}, "more": "abc… [truncated]"#,
         "OpenAI didn't accept the request. It said: \"Your credit balance is too low\"."),
        ("byok_rate_limited", #"{"error": {"message": "You exceeded your current quota.", "type": "insufficient_quota"}}"#,
         "OpenAI didn't accept the request. It said: \"You exceeded your current quota\"."),
        ("byok_rate_limited", #"{"error": {"message": "Rate limit reached.", "type": "requests"}}"#,
         "OpenAI didn't accept the request. It said: \"Rate limit reached\"."),
        ("byok_rate_limited", #"{"error": {"code": 429, "message": "Your prepayment credits are depleted.", "status": "RESOURCE_EXHAUSTED"}}"#,
         "OpenAI didn't accept the request. It said: \"Your prepayment credits are depleted\"."),
        ("byok_other", #"{"error": {"message": "You exceeded these limits:\n* Requests per day\n* Requests per min… [truncated]"#,
         "OpenAI didn't accept the request. It said: \"You exceeded these limits:\n* Requests per day\n* Requests per min…\"."),
        ("byok_provider_down", "upstream status 503", "OpenAI didn't accept the request. Please try again later."),
        ("byok_other", #"{"error": {"message": "The model does not exist"}}"#, "OpenAI didn't accept the request. It said: \"The model does not exist\"."),
        ("byok_other", "upstream status 400", "OpenAI didn't accept the request."),
        ("byok_key_rejected", #"{"error": {"message": " "}}"#, "OpenAI didn't accept the request. Check your key in TabMail Settings > Manage API Keys."),
    ])
    func ownKeyRefusalLine(_ code: String, _ detail: String, _ line: String) throws {
        func answer(_ text: String?, _ code: String?) -> CompletionsResponse {
            CompletionsResponse(assistant: text, token_usage: nil, error: nil, byok_provider: "openai", error_code: code, error_detail: detail)
        }
        let refusal = try #require(OwnKeyRefusal(answer(nil, code)))
        #expect(DynamicIslandChat.failedRequestLine(refusal) == line)
        // What an error is logged by holds the code alone.
        for logged in ["\(refusal)", String(reflecting: refusal), String(describing: refusal), refusal.localizedDescription] {
            #expect(logged.contains(code))
            #expect(!logged.contains(Self.keyPart) && !logged.contains("It said"), "\(logged)")
        }
        // Only a rate limit that says how long to wait is worth trying again.
        let timed = try #require(OwnKeyRefusal(CompletionsResponse(
            assistant: nil, token_usage: nil, error: nil, byok_provider: "openai", error_code: code, error_detail: detail, retry_after_seconds: 20)))
        #expect(timed.line == (code == "byok_rate_limited" ? line + " Please try again later." : line))
        #expect(OwnKeyRefusal(answer("Done.", code)) == nil, "an answer with text is an answer")
        #expect(OwnKeyRefusal(answer(nil, nil)) == nil, "an empty answer without a code keeps its own line")
    }

    @Test("The chat shows why the user's own key was refused, on a new message and on a resumed one; nothing of it is saved as an answer or logged",
          arguments: [false, true], ["internal_error", nil])
    func chatShowsWhyTheKeyWasRefused(resumed: Bool, error: String?) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let url = Self.useOwnLog()
        defer { Self.dropLog(url) }
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let refusal = try Self.ownKeyRefusal("byok_key_rejected", detail: Self.keyDetail, error: error)
        let calls = Mutex(0)
        http.register(path: "/completions/chat", method: "POST") { _ in
            calls.withLock { $0 += 1; return $0 } == 1 && resumed ? .transportError(.networkConnectionLost) : refusal
        }
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday", in: view)
            if resumed {
                try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
                #expect(HostedAccessibility.activate("chatRetry", in: view), "control: Retry takes a tap")
            }
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last.map { $0.role != .user } ?? false }
            #expect(session.chatMessages.last?.content == Self.keyLine)
            #expect(session.chatMessages.last?.role == .providerError, "a line that stays on this screen")
            #expect(HostedAccessibility.labels(in: view).contains(Self.keyLine), "the line is on screen")
            #expect(session.sessionTurns.map(\.role) == ["user"], "no answer is saved")
        }
        let log = AppLogStore.read(channel: .chatError)
        #expect(log.contains("byok_key_rejected"), "control: the log has the code")
        #expect(!log.contains(Self.keyPart), "the provider's words are never logged")
    }

    @Test("A dictation after a refusal sends the chat along without the provider's words")
    func dictationLeavesTheProvidersWordsOut() throws {
        let refusal = try #require(OwnKeyRefusal(CompletionsResponse(
            assistant: nil, token_usage: nil, error: nil, error_code: "byok_key_rejected", error_detail: Self.keyDetail)))
        let messages = [
            ChatMessage(role: .user, content: "Move the lunch", timestamp: Date()),
            DynamicIslandChat.failedRequestMessage(refusal),
            DynamicIslandChat.failedRequestMessage(URLError(.timedOut)),
        ]
        #expect(messages[1].content.contains(Self.keyPart), "control: the line holds the provider's words")
        let context = DictationContext.chatPill(title: "Chat", header: [], messages: messages, input: "")
        #expect(context.screen == "Me: Move the lunch\nTabMail: Something went wrong. Please try again.")
        #expect(!context.termsText.contains(Self.keyPart) && !context.termsText.contains("It said"))
    }

    @Test("The provider's words get no report button, and the two debug lines about a refused key name the code only")
    func providersWordsGoNowhereElse() throws {
        let bubble = try ChatNewEmailRequestTests.source("TabMail/Views/Agent/AgentChatSheet.swift")
        let start = try #require(bubble.range(of: "message.role == .providerError"))
        let end = try #require(bubble.range(of: "else if", range: start.upperBound..<bubble.endIndex))
        let branch = bubble[start.upperBound..<end.lowerBound]
        #expect(branch.contains("Text(message.content)") && !branch.contains("reportConcern"))
        let client = try ChatNewEmailRequestTests.source("TabMail/Services/BackendClient.swift")
        #expect(client.contains("response_error_code=") && !client.contains("response_error_detail="))
        let settings = try ChatNewEmailRequestTests.source("TabMail/Views/Settings/ProviderSettingsView.swift")
        #expect(settings.contains("list-models failed for") && !settings.contains("error_detail"))
    }

    // MARK: - Send with nothing to send (ios#928)

    @Test("A field of line breaks only sends nothing, and after a failed request it still offers Retry")
    func lineBreaksAreNothingToSend() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: .status(500))
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await ChatReplyRecoveryTests.waitUntil { ThreadChatTests.type("\n\n", in: view) }
            try await Task.sleep(for: .milliseconds(300))
            let send = try #require(HostedAccessibility.elements(under: view).first { HostedAccessibility.identifier(of: $0) == "chatSend" })
            #expect(send.accessibilityTraits.contains(.notEnabled), "Send stays off")
            _ = HostedAccessibility.activate("chatSend", in: view)
            try await Task.sleep(for: .milliseconds(300))
            #expect(session.chatMessages.isEmpty && http.recordedCalls().isEmpty, "line breaks are not sent")

            try await ChatPrivacyRuntimeTests.send("Move the lunch to Friday\n", in: view)
            try await ChatReplyRecoveryTests.waitUntil { session.lastFailedSend != nil }
            #expect(session.lastFailedSend?.text == "Move the lunch to Friday", "control: words are sent, without the line break after them")
            #expect(ThreadChatTests.type("\n\n", in: view))
            try await Task.sleep(for: .milliseconds(300))
            let offered = HostedAccessibility.identifiers(in: view)
            #expect(offered.contains("chatRetry") && !offered.contains("chatSend"), "\(offered)")
        }
    }

    // MARK: - An edit in compose

    /// The compose screen's chat, open on a new email.
    private struct ComposePill: View {
        let cursor: ComposeGenerationCursor
        var readContext: (@MainActor () async -> ComposeEditContext?)?
        @State private var expanded = true
        var body: some View {
            DynamicIslandChat(
                draftSubject: "Lunch", draftBody: "See you Thursday.", composeContext: ComposeEditMarkerTests.context,
                composeEditContext: readContext, draftId: "plain-error-draft", composeGenerationCursor: cursor, isExpanded: $expanded)
            .environment(\.hasTabMailSession, true)
        }
    }

    /// The timeout cancels the request, which URLSession reports as `cancelled`; a lost connection
    /// keeps the app's own sentence for it.
    @Test("A compose edit that fails shows the plain line, and the log has the error", arguments: [
        (FakeHTTP.CannedResponse.status(500), "Something went wrong. Please try again.", true),
        (.transportError(.notConnectedToInternet), "Connection lost. Please try again.", true),
        (.transportError(.cancelled), "Edit timed out. Please try again.", false),
        (try! ownKeyRefusal("byok_key_rejected", detail: keyDetail, error: "internal_error"), keyLine, true),
    ])
    func composeEditShowsThePlainLine(_ response: FakeHTTP.CannedResponse, _ line: String, _ logged: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let url = Self.useOwnLog()
        defer { Self.dropLog(url) }
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: response)
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        try await ChatPrivacyRuntimeTests().withPillRequests(to: http) {
            try await ThreadChatTests.mount(ComposePill(cursor: cursor)) { view in
                let session = ChatPillState.shared.session(
                    for: ActiveAgentTracker.composeSessionKey(draftId: "plain-error-draft", epoch: cursor.newEpoch))
                try await Task.sleep(for: .milliseconds(600))
                try await ChatPrivacyRuntimeTests.send("Move it to Friday", in: view)
                try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last.map { $0.role != .user } ?? false }
                #expect(session.chatMessages.last?.content == line)
                #expect(session.chatMessages.last?.role == (line == Self.keyLine ? .providerError : .agent))
                #expect(!http.recordedCalls().isEmpty, "control: the edit went out")
                let log = AppLogStore.read(channel: .chatError)
                #expect(log.contains("Edit failed: ") == logged)
                #expect(!log.contains(Self.keyPart), "the provider's words are never logged")
            }
        }
    }

    /// The card loads the page of the email it answers before the edit goes out.
    @Test("An edit whose time runs out before it went out says so, not that the email changed", arguments: [true, false])
    func editTimedOutBeforeItWentOut(_ timeIsUp: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let pill = ComposePill(cursor: cursor, readContext: {
            if timeIsUp { withUnsafeCurrentTask { $0?.cancel() } }
            return nil
        })
        try await ChatPrivacyRuntimeTests().withPillRequests(to: http) {
            try await ThreadChatTests.mount(pill) { view in
                let session = ChatPillState.shared.session(
                    for: ActiveAgentTracker.composeSessionKey(draftId: "plain-error-draft", epoch: cursor.newEpoch))
                try await Task.sleep(for: .milliseconds(600))
                try await ChatPrivacyRuntimeTests.send("Move it to Friday", in: view)
                try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last.map { $0.role != .user } ?? false }
                #expect(session.chatMessages.last?.content == (timeIsUp ? "Edit timed out. Please try again."
                    : "The email this draft answers changed. Close and reopen the draft before editing."))
                #expect(http.recordedCalls().isEmpty)
            }
        }
    }

    /// A provider that refuses the user's own key is reported by a code alone.
    @Test("An edit the backend answers with an error shows the plain sentence; the error is in the log", arguments: ["error", "error_code"])
    func editWithoutAnAnswerKeepsTheErrorInTheLog(_ field: String) async throws {
        let url = Self.useOwnLog()
        defer { Self.dropLog(url) }
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: .bytes(
            Data("event: final\ndata: {\"\(field)\": \"\(Self.technical)\"}\n\n".utf8), contentType: "text/event-stream"))
        let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        // An error code is the user's own provider's answer; without its words the line only names the provider.
        let line = field == "error" ? "The edit couldn't be made. Please try again."
            : "Your AI provider didn't accept the request."
        do {
            _ = try await service.performInlineEdit(
                currentSubject: "Lunch", currentBody: "See you Thursday.", context: ComposeEditMarkerTests.context,
                instruction: "Move it to Friday", chatHistory: [], privacy: try .job())
            Issue.record("control: the edit fails")
        } catch {
            #expect(DynamicIslandChat.failedRequestLine(error) == line)
        }
        #expect(AppLogStore.read(channel: .chatError).contains(Self.technical), "the server's reason is in the log")
    }

    nonisolated private static func useOwnLog() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plainerrorline_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = url }
        return url
    }

    nonisolated private static func dropLog(_ url: URL) {
        AppLogStore._resetForTesting()
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - The Outbox row

    @Test("A failed Outbox row shows a long reason in full")
    func failedRowShowsTheWholeLine() throws {
        func height(_ reason: String) -> CGFloat {
            var message = OutboxMessage(
                accountId: "acc1", draft: DraftMessage(to: ["to@example.com"], subject: "Lunch", body: "See you."))
            message.status = OutboxStatus.failed.rawValue
            message.errorMessage = reason
            let row = OutboxRow(message: message, actionController: OutboxActionController(), account: nil)
            return UIHostingController(rootView: row)
                .sizeThatFits(in: CGSize(width: 340, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let one = height("Short."), two = height("One line.\nTwo lines."), six = height(Array(repeating: "A line.", count: 6).joined(separator: "\n"))
        #expect(two > one, "control: a second line makes the row taller")
        #expect(six > two + 3 * (two - one), "six lines are all shown: \(one), \(two), \(six)")
    }
}
