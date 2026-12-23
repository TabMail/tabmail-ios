/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import Testing
import UIKit
@testable import TabMail

/// The words a user reads when a send or a chat request fails, and what VoiceOver says for Send.
///
/// THE SYSTEM PROPERTY: a failure shows a plain sentence that says what to do. A library's or the
/// system's own error text (type names, status codes, domains) never reaches the screen. The one text
/// quoted is a mail server's reason for refusing a message, without its codes; the full error is logged.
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
        (SMTPError.tlsFailed(technical), "encrypted connection"),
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
    }

    @Test("A reply with no words is not quoted", arguments: ["550", "550 5.7.1", "550 ...", "550-5.7.1\n550 5.7.1"])
    func codesAloneAreNotQuoted(_ reply: String) {
        #expect(AccountManager.failedSendLine(Self.refusal(reply))
            == "Your mail server didn't accept the message. Check the addresses, then retry or move it to Drafts.")
    }

    /// An SMTP session that signs in and refuses every message with `error`.
    private struct RefusingSession: SMTPSubmissionSession {
        let error: any Error
        func openConnection() async throws {}
        func authenticate(username: String, password: String) async throws {}
        func submit(_ email: Email) async throws { throw error }
        func close() async throws {}
    }

    /// The second error reads as a connection problem, which a retried send does not log.
    @Test("A send that ends Failed stores the plain line, and the full error is in the error log", arguments: [
        (refusal("550 5.4.5 Daily sending limit exceeded, \(technical)"),
         "Your mail server didn't accept the message. It said: \"Daily sending limit exceeded, \(technical)\"."),
        (SMTPError.commandFailed("command failed: \(technical)"), "The message couldn't be sent. Retry, or move it to Drafts."),
    ] as [(any Error, String)])
    nonisolated func failedSendKeepsTheFullErrorInTheLog(_ error: any Error, _ line: String) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plainerrorline_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = url }
        defer {
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: url)
        }
        let (states, row) = try await MailTransportEncryptionTests.drainSend(smtpPort: 1, drains: 3) { provider in
            provider.setSMTPSessionFactoryForTesting { RefusingSession(error: error) }
        }
        #expect(states.last == "\(OutboxStatus.failed.rawValue) 3", "\(states)")
        #expect(row?.errorMessage == line, "\(String(describing: row?.errorMessage))")
        let log = AppLogStore.read(channel: .error)
        #expect(log.contains("Send failed for \(row?.id ?? "no row"): \(error)"), "\(log)")
    }

    @Test("A server that can't encrypt keeps its own sentence, which names the port to try")
    func encryptionRefusalKeepsItsSentence() {
        let refusal = IMAPTransportSecurityError.noEncryptedConnection(host: "mail.example.com", port: 587, encryptedPort: 465)
        #expect(AccountManager.failedSendLine(refusal) == refusal.description)
    }

    // MARK: - The chat

    nonisolated static let requestFailures: [(error: any Error, says: String)] = [
        (URLError(.notConnectedToInternet), "internet connection"),
        (BackendError.requestFailed(statusCode: 0), "internet connection"),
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
}
