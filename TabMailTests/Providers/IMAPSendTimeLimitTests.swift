/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import Testing
@testable import TabMail

/// THE SYSTEM PROPERTY: once signed in, a send has a time limit for each step, never one as a whole (#2167). A big
/// message on a slow line, or a server that checks it before it answers, takes as long as it needs; ending such
/// a send and trying again delivers the message twice.
@Suite("IMAP send: a limit per step, none for the whole send")
struct IMAPSendTimeLimitTests {
    /// SMTP double whose server answers the message only after `answerDelay`.
    struct SlowAnswerSession: SMTPSubmissionSession {
        let answerDelay: Duration
        func openConnection() async throws {}
        func authenticate(username: String, password: String) async throws {}
        func submit(_ email: Email) async throws { try await Task.sleep(for: answerDelay) }
        func close() async throws {}
    }

    private static func provider() -> IMAPProvider {
        IMAPProvider(
            host: "127.0.0.1", port: 1, username: "user@example.com", password: "password",
            senderEmail: "user@example.com", smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
    }

    private static let draft = DraftMessage(to: ["recipient@example.com"], subject: "subject", body: "body")

    /// One real wait just past the 30 seconds that used to end every send.
    @Test("A send whose answer takes longer than 30 seconds succeeds")
    func slowAnswerSucceeds() async throws {
        let provider = Self.provider()
        provider.setSMTPSessionFactoryForTesting { SlowAnswerSession(answerDelay: .seconds(31)) }
        _ = try await provider.send(draft: Self.draft)
    }

    @Test("A cancelled send stops waiting for the server")
    func cancelledSendStops() async throws {
        let provider = Self.provider()
        provider.setSMTPSessionFactoryForTesting { SlowAnswerSession(answerDelay: .seconds(600)) }
        let send = Task { _ = try await provider.send(draft: Self.draft) }
        try await Task.sleep(for: .milliseconds(50))
        send.cancel()
        await #expect(throws: CancellationError.self) { try await send.value }
    }
}
