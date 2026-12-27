/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import Testing
@testable import TabMail

/// What the Outbox does with a message its mail server answered with a reply code (#2101).
///
/// THE SYSTEM PROPERTY: once the server has answered, its reply code alone decides. A message it did not take
/// for good (5yz) ends Failed after three tries, where the user sees the reason and can retry; one it asks to send
/// again later (4yz) waits with the reason on its row (`OutboxWaitingTests`): no message waits without a word. Only 421
/// (the server closes the connection) is a connection problem, as an error without a reply can be. The words of the
/// reply decide nothing.
@Suite("Outbox: the server's reply code decides", .serialized, .processGlobalState)
struct OutboxServerReplyTests {

    private static let queued = OutboxStatus.queued.rawValue
    private static let failed = OutboxStatus.failed.rawValue
    private static let waits = OutboxStatus.waits.rawValue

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
    ])
    func refusalEndsFailed(_ error: SMTPSendError) async throws {
        let (states, row) = try await Self.threeDrains(error)
        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        let line = row?.errorMessage
        #expect(line?.hasPrefix("Your mail server didn't accept the message. It said: ") == true, "\(String(describing: line))")
    }

    @Test("A message the server asks to send again later waits with no strike, whatever the words", arguments: [
        reply(451, "4.7.1 Greylisted, try again later"),
        reply(452, "4.2.2 Mailbox full, connection closed"),
        reply(454, "4.7.0 Try again after a timeout", .content, .rejectedTransiently),
    ])
    func postponedMessageWaits(_ error: SMTPSendError) async throws {
        let (states, row) = try await Self.threeDrains(error)
        #expect(states == Array(repeating: "\(Self.waits) 10", count: 3), "\(states)")
        #expect(row?.errorMessage?.hasPrefix("Your mail server asked to try again later. It said: ") == true)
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

    @Test("A server that refuses the connection ends the send Failed after three tries, with its reason", arguments: Step.allCases)
    func refusedConnectionEndsFailed(_ step: Step) async throws {
        let reply = "554 5.7.1 No service for this address"
        let (states, row, lines) = try await Self.threeDrains(refusedAt: step, with: reply)
        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        let words = String(reply.dropFirst("554 5.7.1 ".count))
        #expect(row?.errorMessage == "Your mail server refused the connection. It said: \"\(words)\".",
                "\(String(describing: row?.errorMessage))")
        #expect(row?.sentAt == nil, "an unsent message was stamped sent")
        #expect(!lines.contains { $0.uppercased().hasPrefix("AUTH") || $0.uppercased().hasPrefix("MAIL FROM") }, "\(lines)")
    }

    @Test("A server that takes no connection for now makes the message wait, with one connection and its reason", arguments: Step.allCases)
    func postponedConnectionWaits(_ step: Step) async throws {
        let (states, row, lines) = try await Self.threeDrains(refusedAt: step, with: "454 4.7.0 Not available, try the connection later")
        #expect(states == Array(repeating: "\(Self.waits) 10", count: 3), "\(states)")
        #expect(row?.errorMessage == "Your mail server asked to try again later. It said: \"Not available, try the connection later\".",
                "\(String(describing: row?.errorMessage))")
        #expect(lines.count { $0.uppercased().hasPrefix("EHLO") } <= 1, "\(lines)")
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

    /// One real wait of `SyncConfig.smtpConnectTimeoutSeconds`, at the step where SwiftMail has no limit of its
    /// own: the server accepts STARTTLS and answers no TLS bytes. It may never do so, and only a failed row says it.
    @Test("A server that goes silent while the app connects costs a strike")
    func silentServerIsAStrike() async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .acceptThenSilence)
        try smtp.start()
        defer { smtp.stop() }
        let started = Date()
        let (states, _) = try await MailTransportEncryptionTests.drainSend(smtpPort: smtp.port, drains: 1)
        #expect(states == ["\(Self.queued) 1"], "\(states)")
        #expect(Date().timeIntervalSince(started) >= SyncConfig.smtpConnectTimeoutSeconds, "something else ended it")
    }

    @Test("A server that never answers a command of the message is a strike")
    func silenceDuringTheMessageIsAStrike() {
        for phase in [SMTPSendError.Phase.mailFrom, .rcptTo, .data, .content] {
            let silent = SMTPSendError(phase: phase, acceptance: .notAccepted, reason: .timedOut, timeoutStage: .commandResponse)
            #expect(!AccountManager.isTransientSendError(silent), "\(phase)")
        }
    }

    /// No reply. A connection lost after the whole message went out never gets here
    /// (`OutboxLostAnswerTests`).
    @Test("Without a reply, a lost connection waits and another failure is a strike")
    func noReplyIsJudgedAsBefore() {
        let lost = SMTPSendError(phase: .content, acceptance: .notAccepted, reason: .connectionLost)
        #expect(AccountManager.isTransientSendError(lost))
        let other = SMTPSendError(phase: .data, acceptance: .notAccepted, reason: .transport("unreadable reply"))
        #expect(!AccountManager.isTransientSendError(other))
    }

    /// A failed sign-in comes before the message, as its own error: the user has to act, so it is a strike. Only while the
    /// app asks them to sign in again the message waits (`OutboxWaitingTests`).
    @Test("A refused sign-in is a strike, as before")
    func signInRefusalIsAStrike() {
        #expect(!AccountManager.isTransientSendError(SMTPError.authenticationFailed("535 5.7.8 Authentication credentials invalid")))
    }
}
