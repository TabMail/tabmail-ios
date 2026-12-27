/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import SwiftMail
@testable import TabMail

/// **The system property: a send to an SMTP server whose STARTTLS upgrade can
/// never succeed ends Failed with Retry/Move to Drafts instead of staying queued for
/// good; a server below the TLS 1.2 floor is named; a failure that can clear by
/// itself keeps the send queued with no strike.**
///
/// The servers offer STARTTLS on a loopback port (which `MailTransportPolicy`
/// requires off 465) and then answer it, or the client's first TLS bytes,
/// without completing a handshake, so the pinned SwiftMail's real wording
/// reaches the Outbox drain. Part of `MailTransportEncryptionTests`, so it shares
/// that suite's serialization.
extension MailTransportEncryptionTests {

    private static var queued: String { OutboxStatus.queued.rawValue }
    private static var failed: String { OutboxStatus.failed.rawValue }

    private static func askedForSTARTTLS(_ lines: [String]) -> Int {
        lines.filter { $0.uppercased() == "STARTTLS" }.count
    }

    private static func signedInOrSent(_ lines: [String]) -> Bool {
        lines.contains { $0.uppercased().hasPrefix("AUTH") || $0.uppercased().hasPrefix("MAIL FROM") }
    }

    /// The text the Outbox stores for a failed upgrade: `SMTPError.tlsFailed`'s
    /// description around the pinned SwiftMail's reason.
    private static func stored(_ reason: String) -> String {
        "SMTP TLS failed: STARTTLS upgrade failed: " + reason
    }

    /// The first byte of a TLS handshake record (content type 22).
    private static let tlsHandshakeRecordType: UInt8 = 0x16

    /// How long a test waits for the fake to keep every upgraded connection's bytes.
    private static let upgradeCaptureWaitSeconds = 5.0

    /// After each accepted STARTTLS the client sent only TLS: its bytes begin
    /// with a handshake record and carry no plain-text AUTH or MAIL FROM.
    private static func expectOnlyTLSAfterUpgrade(_ smtp: FakeSMTPServer, connections: Int) async {
        let sessions = await smtp.bytesAfterSTARTTLS(count: connections, within: upgradeCaptureWaitSeconds)
        #expect(sessions.count == connections, "\(sessions.count) upgraded connections")
        for bytes in sessions {
            #expect(bytes.first == tlsHandshakeRecordType, "\(Array(bytes.prefix(8)))")
            let text = String(decoding: bytes, as: UTF8.self).uppercased()
            #expect(!text.contains("AUTH") && !text.contains("MAIL FROM"), "plain-text command after STARTTLS")
        }
    }

    // MARK: - Failures that can never clear take the strikes

    @Test("A queued send to a STARTTLS server below TLS 1.2: one strike per drain, Failed with the TLS-floor sentence on the third, never sent")
    func belowFloorSTARTTLSSendEndsFailedWithTheFloorSentence() async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .acceptThenAnswerHandshake(FakeSMTPServer.protocolVersionAlert))
        try smtp.start()
        defer { smtp.stop() }

        let (states, last) = try await Self.drainSend(smtpPort: smtp.port, drains: 3)

        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        let row = try #require(last)
        #expect(row.errorMessage == IMAPTransportSecurityError.tlsFloorNotMet(host: "127.0.0.1").description,
                "\(String(describing: row.errorMessage))")
        #expect(row.sentAt == nil, "a refused send was stamped sent")
        let lines = smtp.receivedLines()
        #expect(Self.askedForSTARTTLS(lines) == 3, "\(lines)")
        #expect(!Self.signedInOrSent(lines), "\(lines)")
        await Self.expectOnlyTLSAfterUpgrade(smtp, connections: 3)
    }

    /// Stands in for a certificate that does not verify, which needs a real
    /// certificate to reproduce: the same `handshakeFailed(...)` failure from the
    /// TLS layer, with a different reason.
    @Test("A STARTTLS handshake that fails for another reason takes the strikes and ends Failed with the plain encryption line, as on port 465")
    func failedSTARTTLSHandshakeEndsFailedWithTheEncryptionLine() async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .acceptThenAnswerHandshake(Array("250 not a TLS record\r\n".utf8)))
        try smtp.start()
        defer { smtp.stop() }

        let (states, last) = try await Self.drainSend(smtpPort: smtp.port, drains: 3)

        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        #expect(last?.errorMessage == InboxErrorBanner.encryptionMessage, "\(String(describing: last?.errorMessage))")
        #expect(last?.sentAt == nil)
        #expect(!Self.signedInOrSent(smtp.receivedLines()))
        await Self.expectOnlyTLSAfterUpgrade(smtp, connections: 3)
    }

    @Test("A server that hangs up during the STARTTLS handshake costs the send a strike, as on port 465")
    func hangUpDuringSTARTTLSHandshakeTakesAStrike() async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .acceptThenAnswerHandshake([]))
        try smtp.start()
        defer { smtp.stop() }

        let (states, last) = try await Self.drainSend(smtpPort: smtp.port, drains: 1)

        #expect(states == ["\(Self.queued) 1"], "\(states)")
        let message = try #require(last?.errorMessage)
        #expect(message.hasPrefix(Self.stored("handshakeFailed(")), "\(message)")
        #expect(message.contains("EOF during handshake"), "\(message)")
        #expect(Self.askedForSTARTTLS(smtp.receivedLines()) == 1)
        await Self.expectOnlyTLSAfterUpgrade(smtp, connections: 1)
    }

    /// The 220 is the last thing a server sends in plain text (RFC 3207, 4).
    @Test("A server that says more in plain text behind its STARTTLS acceptance: nothing goes to it, and the send ends Failed after three strikes",
          arguments: ["250 2.0.0 OK\r\n", "250"])
    func moreTextBehindTheSTARTTLSAcceptanceEndsFailed(text: String) async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .acceptThenAnswerHandshake([], saying: text))
        try smtp.start()
        defer { smtp.stop() }

        let (states, last) = try await Self.drainSend(smtpPort: smtp.port, drains: 3)

        #expect(states == ["\(Self.queued) 1", "\(Self.queued) 2", "\(Self.failed) 3"], "\(states)")
        #expect(last?.errorMessage == InboxErrorBanner.encryptionMessage, "\(String(describing: last?.errorMessage))")
        #expect(last?.sentAt == nil)
        let lines = smtp.receivedLines()
        #expect(Self.askedForSTARTTLS(lines) == 3, "\(lines)")
        #expect(!Self.signedInOrSent(lines), "\(lines)")
        let sessions = await smtp.bytesAfterSTARTTLS(count: 3, within: Self.upgradeCaptureWaitSeconds)
        #expect(sessions.map(\.count) == [0, 0, 0], "bytes sent after the acceptance")
    }

    /// The reply repeats the TLS-floor token in the server's own words: a reply is not the
    /// TLS layer refusing the version, so it is quoted as any refusal is
    /// (`OutboxServerReplyTests` has the others).
    @Test("A server that refuses STARTTLS and names the TLS-floor token is quoted, not called too old")
    func refusedSTARTTLSNamingTheFloorTokenIsQuoted() async throws {
        let words = "TLS not available: " + IMAPProvider.tlsProtocolVersionAlert
        let smtp = FakeSMTPServer(startTLSAnswer: .refuse("454 4.7.0 " + words))
        try smtp.start()
        defer { smtp.stop() }

        let (states, last) = try await Self.drainSend(smtpPort: smtp.port, drains: 3)

        #expect(states == Array(repeating: "\(OutboxStatus.waits.rawValue) 10", count: 3), "\(states)")
        #expect(last?.errorMessage == "Your mail server asked to try again later. It said: \"\(words)\".",
                "\(String(describing: last?.errorMessage))")
        #expect(Self.askedForSTARTTLS(smtp.receivedLines()) == 1)
    }

    // MARK: - Failures that can clear stay queued with no strike

    /// Only with a wait this short: the app ends a send after `SyncConfig.smtpConnectTimeoutSeconds`, before the
    /// library's real STARTTLS timeout, and that is a strike (`OutboxServerReplyTests.silentServerIsAStrike`).
    @Test("Control: SwiftMail's own STARTTLS timeout keeps the send queued with no strike")
    func libraryStartTLSTimeoutStaysQueued() async throws {
        let smtp = FakeSMTPServer(startTLSAnswer: .silence)
        try smtp.start()
        defer { smtp.stop() }
        let port = smtp.port

        let (states, last) = try await Self.drainSend(smtpPort: port, drains: 1) { provider in
            // The real SwiftMail session with a short STARTTLS wait, so the
            // library's own timeout ends the upgrade.
            provider.setSMTPSessionFactoryForTesting {
                SMTPServer(
                    host: "127.0.0.1", port: port, transportSecurity: .startTLS,
                    connectionTimeouts: SMTPConnectionTimeouts(startTLSResponse: 0.3))
            }
        }

        #expect(states == ["\(Self.queued) 0"], "\(states)")
        #expect(last?.errorMessage == Self.stored("SMTP connection failed: STARTTLS timeout"),
                "\(String(describing: last?.errorMessage))")
    }

    // MARK: - EHLO keywords in any case

    @Test("A server that offers STARTTLS in lower case is upgraded, not refused for offering no encryption")
    func lowercaseSTARTTLSOfferIsUpgraded() async throws {
        let smtp = FakeSMTPServer(
            startTLSAnswer: .acceptThenAnswerHandshake(FakeSMTPServer.protocolVersionAlert), startTLSKeyword: "starttls")
        try smtp.start()
        defer { smtp.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: "me@example.com", password: "synthetic-password",
            senderEmail: "me@example.com", smtpHost: "127.0.0.1", smtpPort: smtp.port)

        var thrown: Error?
        do {
            _ = try await provider.send(draft: DraftMessage(to: ["recipient@example.com"], subject: "Hello", body: "Hello."))
        } catch { thrown = error }

        #expect(thrown as? IMAPTransportSecurityError == .tlsFloorNotMet(host: "127.0.0.1"),
                "got \(String(describing: thrown))")
        let lines = smtp.receivedLines()
        #expect(Self.askedForSTARTTLS(lines) == 1, "\(lines)")
        #expect(!Self.signedInOrSent(lines), "\(lines)")
        await Self.expectOnlyTLSAfterUpgrade(smtp, connections: 1)
    }

    // MARK: - The classifier on SwiftMail's exact wording

    /// The EHLO timeout after a completed upgrade needs a real handshake, which
    /// no loopback fake gives without a certificate, so its text is written out
    /// here. SwiftMail's `SMTPStartTLSFailureTests` pins this exact text, and the
    /// STARTTLS-timeout case above checks the same wrapping, word for
    /// word, through the pinned library.
    @Test("A failed STARTTLS upgrade is transient only when SwiftMail's own SMTP error or a connection problem ended it")
    func startTLSUpgradeFailureClassification() {
        let transient = [
            "STARTTLS upgrade failed: SMTP connection failed: EHLO timeout",
            "STARTTLS upgrade failed: SMTP connection failed: STARTTLS timeout",
            "STARTTLS upgrade failed: SMTP connection failed: Connection closed",
            // The server closed after accepting STARTTLS, before any TLS byte.
            "STARTTLS upgrade failed: SMTP connection failed: Connection closed before the TLS handshake started",
            // A socket error during the upgrade, as SwiftMail reports it, whatever its
            // words: NIO's `IOError` text for a reset, a read that timed out, and a
            // network that went down (`SMTPStartTLSFailureTests` pins this wrapping).
            "STARTTLS upgrade failed: SMTP connection failed: "
                + "read(descriptor:pointer:size:): Connection reset by peer) (errno: 54)",
            "STARTTLS upgrade failed: SMTP connection failed: "
                + "read(descriptor:pointer:size:): Operation timed out) (errno: 60)",
            "STARTTLS upgrade failed: SMTP connection failed: "
                + "read(descriptor:pointer:size:): Network is down) (errno: 50)",
            // Not an upgrade failure: the bare refusal keeps today's reading.
            "Server rejected STARTTLS",
        ]
        for reason in transient {
            #expect(AccountManager.isTransientSendError(SMTPError.tlsFailed(reason)), "\(reason)")
        }
        let permanent = [
            // The certificate failure measured for IOS-TLS-002, as SwiftMail now reports it.
            "STARTTLS upgrade failed: handshakeFailed(NIOSSL.BoringSSLError.sslError([Error: 268435581 "
                + "error:1000007d:SSL routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED at "
                + "/tmp/tabmail-dd/SourcePackages/checkouts/swift-nio-ssl/Sources/CNIOBoringSSL/ssl/handshake.cc:288]))",
            "STARTTLS upgrade failed: handshakeFailed(NIOSSL.BoringSSLError.sslError([Error:  EOF during handshake]))",
            // A certificate for another name: the expected host holds the marker words.
            "STARTTLS upgrade failed: " + Self.hostnameMismatch("connection.example.com"),
            "STARTTLS upgrade failed: " + Self.hostnameMismatch("smtp-timeout.example.com"),
            // A server name the check cannot match at all (an underscore), holding a marker word.
            "STARTTLS upgrade failed: " + Self.unmatchableHostname("timeout_mail.example.com"),
        ]
        for reason in permanent {
            #expect(!AccountManager.isTransientSendError(SMTPError.tlsFailed(reason)), "\(reason)")
            #expect(!AccountManager.isFatalSendError(SMTPError.tlsFailed(reason)), "\(reason)")
        }
    }

    /// NIOSSL's text for a certificate that does not name `host`
    /// (`NIOSSLExtraError.failedToValidateHostname(expectedName:)`).
    private static func hostnameMismatch(_ host: String) -> String {
        "NIOSSLExtraError.failedToValidateHostname: Couldn't find \(host) in certificate from peer"
    }

    /// NIOSSL's text for a server name its check cannot match, such as one with an
    /// underscore (`NIOSSLExtraError.serverHostnameImpossibleToMatch(hostname:)`).
    private static func unmatchableHostname(_ host: String) -> String {
        "NIOSSLExtraError.serverHostnameImpossibleToMatch: The server hostname \(host) cannot be matched "
            + "due to containing non-DNS characters"
    }

    /// The same errors on port 465, where they reach the Outbox bare.
    private struct BareTransportError: Error, CustomStringConvertible {
        let description: String
    }

    @Test("A failed host-name check takes the strikes on port 465 too, whatever the host is called")
    func hostnameMismatchOnImplicitTLSIsNotTransient() {
        for host in ["connection.example.com", "smtp-timeout.example.com", "Connection.example.com"] {
            let error = BareTransportError(description: Self.hostnameMismatch(host))
            #expect(!AccountManager.isTransientSendError(error), "\(error)")
        }
        for host in ["timeout_mail.example.com", "connection_mail.example.com"] {
            let error = BareTransportError(description: Self.unmatchableHostname(host))
            #expect(!AccountManager.isTransientSendError(error), "\(error)")
        }
        // A connection problem still reads as one.
        #expect(AccountManager.isTransientSendError(BareTransportError(description: "IOError: Connection reset by peer (errno: 54)")))
    }
}
