/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftMail
import Testing
@testable import TabMail

/// What the Outbox does with a message its mail server answered with a reply code (#2101).
///
/// THE SYSTEM PROPERTY: once the server has answered, its reply code alone decides. A message it did not take
/// (5yz, or a 4yz "not now") ends Failed after three tries, where the user sees the reason and can retry: no
/// message stays queued without end and without a word. Only 421 (the server closes the connection) is a
/// connection problem, as an error without a reply can be. The words of the reply decide nothing.
@Suite("Outbox: the server's reply code decides", .serialized, .processGlobalState)
struct OutboxServerReplyTests {

    private static let queued = OutboxStatus.queued.rawValue
    private static let failed = OutboxStatus.failed.rawValue

    private static func reply(
        _ code: Int, _ words: String, _ phase: SMTPSendError.Phase = .rcptTo,
        _ acceptance: SMTPSendError.Acceptance = .notAccepted
    ) -> SMTPSendError {
        SMTPSendError(phase: phase, acceptance: acceptance, reason: .reply(SMTPResponse(code: code, message: "\(code) \(words)")))
    }

    /// The row's status and strikes after each of three drains, every send of which ends with `error`.
    private static func threeDrains(_ error: any Error) async throws -> (states: [String], row: OutboxMessage?) {
        try await MailTransportEncryptionTests.drainSend(smtpPort: 1, drains: 3) { provider in
            provider.setSMTPSessionFactoryForTesting { PlainErrorLineTests.RefusingSession(error: error) }
        }
    }

    @Test("A message the server did not take ends Failed after three tries, whatever the words", arguments: [
        reply(550, "5.7.1 Connection from this address is blocked", .mailFrom),
        reply(554, "5.7.1 Refused, see the connection policy"),
        reply(552, "5.3.4 Rejected after a timeout of the content check", .content, .rejectedPermanently),
        reply(550, "5.1.1 No such user"),
        reply(451, "4.7.1 Greylisted, try again later"),
        reply(452, "4.2.2 Mailbox full, connection closed"),
        reply(454, "4.7.0 Try again after a timeout", .content, .rejectedTransiently),
    ])
    func refusalEndsFailed(_ error: SMTPSendError) async throws {
        let (states, row) = try await Self.threeDrains(error)
        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        let line = row?.errorMessage
        #expect(line?.hasPrefix("Your mail server didn't accept the message. It said: ") == true, "\(String(describing: line))")
    }

    @Test("A server that closes the connection keeps the message queued with no strike", arguments: [
        reply(421, "4.3.2 Service shutting down", .mailFrom),
        reply(421, "4.7.0 Too busy", .content, .rejectedTransiently),
    ])
    func closingServerKeepsItQueued(_ error: SMTPSendError) async throws {
        let (states, row) = try await Self.threeDrains(error)
        #expect(states == ["\(Self.queued) 0", "\(Self.queued) 0", "\(Self.queued) 0"], "\(states)")
        #expect(row?.sentAt == nil, "an unsent message was stamped sent")
    }

    @Test("Only 421 is a connection problem", arguments: [354, 400, 420, 421, 422, 451, 499, 500, 550])
    func onlyTheClosingReply(_ code: Int) {
        #expect(AccountManager.isTransientSendError(Self.reply(code, "connection timeout")) == (code == 421))
        let refusedConnection = SMTPError.unexpectedResponse(SMTPResponse(code: code, message: "\(code) connection timeout"))
        #expect(AccountManager.isTransientSendError(refusedConnection) == (code == 421))
    }

    // MARK: - Before the message: the greeting, EHLO and STARTTLS (#2110)

    /// The step of the connection at which the server answers with a refusal.
    enum Step: CaseIterable { case greeting, ehlo, startTLS }

    /// A server that refuses at `step` with `reply`, and three drains of a send to it, through the real
    /// SwiftMail session.
    private static func threeDrains(
        refusedAt step: Step, with reply: String
    ) async throws -> (states: [String], row: OutboxMessage?, lines: [String]) {
        let smtp = switch step {
        case .greeting: FakeSMTPServer(greeting: reply)
        case .ehlo: FakeSMTPServer(ehloRefusal: reply)
        case .startTLS: FakeSMTPServer(startTLSAnswer: .refuse(reply))
        }
        try smtp.start()
        defer { smtp.stop() }
        let (states, row) = try await MailTransportEncryptionTests.drainSend(smtpPort: smtp.port, drains: 3)
        return (states, row, smtp.receivedLines())
    }

    @Test("A server that refuses the connection ends the send Failed after three tries, with its reason", arguments: Step.allCases, [
        "554 5.7.1 No service for this address", "454 4.7.0 Not available, try the connection later",
    ])
    func refusedConnectionEndsFailed(_ step: Step, _ reply: String) async throws {
        let (states, row, lines) = try await Self.threeDrains(refusedAt: step, with: reply)
        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        let words = String(reply.dropFirst("554 5.7.1 ".count))
        #expect(row?.errorMessage == "Your mail server refused the connection. It said: \"\(words)\".",
                "\(String(describing: row?.errorMessage))")
        #expect(row?.sentAt == nil, "an unsent message was stamped sent")
        #expect(!lines.contains { $0.uppercased().hasPrefix("AUTH") || $0.uppercased().hasPrefix("MAIL FROM") }, "\(lines)")
    }

    @Test("A server that is closing (421) before the message keeps it queued with no strike", arguments: Step.allCases)
    func closingServerBeforeTheMessageKeepsItQueued(_ step: Step) async throws {
        let (states, row, _) = try await Self.threeDrains(refusedAt: step, with: "421 4.3.2 Too busy, blocked for now")
        #expect(states == ["\(Self.queued) 0", "\(Self.queued) 0", "\(Self.queued) 0"], "\(states)")
        #expect(row?.sentAt == nil, "an unsent message was stamped sent")
    }

    @Test("Retry after a refused connection starts over with three tries")
    func retryAfterARefusedConnectionStartsOver() async throws {
        let smtp = FakeSMTPServer(ehloRefusal: "554 5.7.1 No service for this address")
        try smtp.start()
        defer { smtp.stop() }
        func tries() -> Int { smtp.receivedLines().count { $0.uppercased().hasPrefix("EHLO") } }

        let (states, _) = try await MailTransportEncryptionTests.drainSend(smtpPort: smtp.port, drains: 3) { _ in
        } afterwards: { id in
            #expect(tries() == 3)
            #expect(AccountManager.shared.retryOutboxMessage(id))
            // Retry starts a drain of its own, so the tries are counted at the server: more drains than
            // three find the row Failed again.
            for _ in 0..<5 {
                await AccountManager.shared.drainOutbox()
                try #require(await OutboxDrainLatch.waitForClear(), "a drain never let the outbox go")
            }
            #expect(tries() == 6)
        }
        #expect(states.last == "\(Self.failed) 3", "\(states)")
    }

    /// The words are about signing in, but nobody has signed in yet: the code and the words of a refused
    /// connection never call the password wrong.
    @Test("A refused connection is never a refused sign-in", arguments: [530, 534, 535, 538, 554])
    func refusedConnectionIsNoSignInError(_ code: Int) {
        let error = SMTPError.unexpectedResponse(
            SMTPResponse(code: code, message: "\(code) 5.7.8 Authentication failed, wrong password"))
        #expect(!InboxErrorBanner.isSignInError(error))
        #expect(!AccountManager.shared.isAuthError(error))
        #expect(AccountManager.failedSendLine(error)
            == "Your mail server refused the connection. It said: \"Authentication failed, wrong password\".")
    }

    // MARK: - A server that stays silent

    /// The step at which a server stops answering. `handshake`: it accepts STARTTLS and answers no TLS bytes.
    enum SilentStep: CaseIterable { case greeting, ehlo, startTLS, handshake }

    /// A server that never answers may never do so, and only a failed row says it. The real SwiftMail
    /// session with a short limit per step, so the library's own texts for a time-out are the ones judged.
    @Test("A server that stops answering before the message ends the send Failed after three tries", arguments: SilentStep.allCases)
    func silentServerEndsFailed(_ step: SilentStep) async throws {
        let smtp = switch step {
        case .greeting: FakeSMTPServer(greeting: nil)
        case .ehlo: FakeSMTPServer(answersEHLO: false)
        case .startTLS: FakeSMTPServer(startTLSAnswer: .silence)
        case .handshake: FakeSMTPServer(startTLSAnswer: .acceptThenSilence)
        }
        try smtp.start()
        defer { smtp.stop() }
        let (states, row) = try await MailTransportEncryptionTests.drainSend(smtpPort: smtp.port, drains: 3) { provider in
            provider.setSMTPConnectionTimeoutsForTesting(
                SMTPConnectionTimeouts(greeting: 0.3, ehloResponse: 0.3, startTLSResponse: 0.3))
        }
        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        #expect(row?.errorMessage == "The message couldn't be sent. Retry, or move it to Drafts.",
                "\(String(describing: row?.errorMessage))")
        #expect(row?.sentAt == nil, "an unsent message was stamped sent")
    }

    /// The sign-in has the library's own limit and its general text for a time-out.
    @Test("A server that never answers the sign-in or a command is a strike; a lost connection is not")
    func silenceAfterTheConnectionIsAStrike() async throws {
        func firstDrain(_ session: any SMTPSubmissionSession) async throws -> [String] {
            try await MailTransportEncryptionTests.drainSend(smtpPort: 1, drains: 1) { provider in
                provider.setSMTPSessionFactoryForTesting { session }
            }.states
        }
        #expect(try await firstDrain(RefusingSignIn(error: SMTPError.connectionFailed("Response timeout"))) == ["\(Self.queued) 1"])
        #expect(try await firstDrain(RefusingSignIn(error: SMTPError.connectionFailed("Connection closed"))) == ["\(Self.queued) 0"])
        for phase in [SMTPSendError.Phase.mailFrom, .rcptTo, .data, .content] {
            let silent = SMTPSendError(phase: phase, acceptance: .notAccepted, reason: .timedOut, timeoutStage: .commandResponse)
            #expect(!AccountManager.isTransientSendError(silent), "\(phase)")
        }
    }

    struct RefusingSignIn: SMTPSubmissionSession {
        let error: any Error
        func openConnection() async throws {}
        func authenticate(username: String, password: String) async throws { throw error }
        func submit(_ email: Email) async throws {}
        func close() async throws {}
    }

    /// No reply: nothing changes. After the whole message went out, a lost connection sends it again, which
    /// can deliver it twice: the Outbox rules take that over losing it.
    @Test("Without a reply, a lost connection waits and another failure is a strike")
    func noReplyIsJudgedAsBefore() {
        let lost = SMTPSendError(phase: .content, acceptance: .ambiguous, reason: .connectionLost)
        #expect(AccountManager.isTransientSendError(lost))
        let other = SMTPSendError(phase: .data, acceptance: .notAccepted, reason: .transport("unreadable reply"))
        #expect(!AccountManager.isTransientSendError(other))
    }

    /// A failed sign-in comes before the message, as its own error: the user has to act, so it is a strike.
    @Test("A refused or postponed sign-in is a strike, as before", arguments: [
        "535 5.7.8 Authentication credentials invalid", "454 4.7.0 Temporary authentication failure",
    ])
    func signInRefusalIsAStrike(_ words: String) {
        #expect(!AccountManager.isTransientSendError(SMTPError.authenticationFailed(words)))
    }
}
