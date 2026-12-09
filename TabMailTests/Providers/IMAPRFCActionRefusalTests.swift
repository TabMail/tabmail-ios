/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// T2.8 wire proof. Provider-ID action authority means an epochless IMAP
/// action entry point may never turn an RFC Message-ID into mutation authority.
@Suite("T2.8 — IMAP RFC action refusal", .serialized)
struct IMAPRFCActionRefusalTests {
    private enum Surface: CaseIterable {
        case read, unread, flag, move, replied, forwarded, userLabel
    }

    private func rfc822(messageId: String) -> String {
        """
        From: Sender <sender@example.com>\r
        To: Receiver <receiver@example.com>\r
        Subject: refusal\r
        Date: Thu, 01 Jan 2020 00:00:00 +0000\r
        Message-ID: <\(messageId)>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        refusal body\r

        """
    }

    @Test("IMAP action entry points reject RFC identities before SEARCH or mutation")
    func rfcIdentitiesAreRejectedBeforeWireMutation() async throws {
        for surface in Surface.allCases {
            let identity = "refusal-\(surface)@example.com"
            let message = FakeIMAPServer.makeMessage(
                uid: 41,
                rfc822Text: rfc822(messageId: identity))
            let server = FakeIMAPServer(mailboxes: ["INBOX": [message], "Archive": []])
            try server.start()
            defer { server.stop() }

            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port,
                username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await provider.connect()

            do {
                switch surface {
                case .read:
                    try await provider.markRead(ids: [identity], folder: "INBOX")
                case .unread:
                    try await provider.markUnread(ids: [identity], folder: "INBOX")
                case .flag:
                    try await provider.markFlagged(ids: [identity], flagged: true, folder: "INBOX")
                case .move:
                    try await provider.move(ids: [identity], from: "INBOX", to: "Archive")
                case .replied:
                    try await provider.markReplied(ids: [identity], folder: "INBOX")
                case .forwarded:
                    try await provider.markForwarded(ids: [identity], folder: "INBOX")
                case .userLabel:
                    try await provider.setUserLabel(
                        messageId: identity, keyword: "test-label", add: true, folder: "INBOX")
                }
                Issue.record("\(surface) accepted an epochless RFC identity")
            } catch ProviderError.actionIdentityResolutionFailed {
                // Expected typed, pre-wire refusal.
            } catch {
                Issue.record("\(surface) refused with the wrong error: \(error)")
            }

            let forbidden = server.recordedCommands().filter { command in
                let upper = command.uppercased()
                return upper.contains("SEARCH") || upper.contains("STORE")
                    || upper.contains(" MOVE ") || upper.contains("EXPUNGE")
            }
            #expect(forbidden.isEmpty, "\(surface) reached forbidden IMAP wire commands: \(forbidden)")

            try? await provider.disconnect()
        }
    }

    @Test("Sent duplicate detection keeps its exact Message-ID SEARCH and skips APPEND")
    func sentDuplicateSearchRemainsNonActionAuthority() async throws {
        let identity = "sent-dedup@example.com"
        let existing = FakeIMAPServer.makeMessage(
            uid: 91,
            rfc822Text: rfc822(messageId: identity))
        let server = FakeIMAPServer(mailboxes: ["Sent": [existing]])
        try server.start()
        defer { server.stop() }

        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port,
            username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        var draft = DraftMessage(to: ["recipient@example.com"], subject: "Already sent", body: "body")
        draft.messageId = "<\(identity)>"
        let succeeded = try await provider.appendToSentFolder(
            draft: draft,
            sentFolderPath: "Sent",
            messageId: "<\(identity)>")

        let commands = server.recordedCommands().map { $0.uppercased() }
        #expect(succeeded)
        #expect(commands.contains { $0.contains("SEARCH") })
        // The fake logs a command without its tag, so an APPEND line starts with it.
        #expect(!commands.contains { $0.hasPrefix("APPEND ") },
                "dedup found an existing exact Message-ID but still APPENDed: \(commands)")
        let sentIds = server.messageIDs(in: "Sent").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) }
        #expect(sentIds == [identity], "the Sent folder keeps its one copy: \(sentIds)")
    }
}

/// A Message-ID SEARCH matches a HEADER key as a substring (RFC 9051 6.4.4), so it can list another
/// message whose Message-ID merely contains the one looked up. Every Message-ID lookup, in the app and in
/// the notification extension, takes only a message whose own Message-ID is exactly the one asked for
/// (#993). The fake server answers these searches by substring, as such a server does.
@Suite("A Message-ID lookup takes only an exact match", .serialized)
struct MessageIdExactMatchTests {
    /// The id every test looks up, and a decoy whose id contains it.
    static let target = "lookup-1@example.com"
    static let decoy = "decoy-lookup-1@example.com"

    static func message(uid: Int, messageId: String) -> FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
        From: Sender <sender@example.com>\r
        To: Receiver <receiver@example.com>\r
        Subject: lookup \(uid)\r
        Date: Thu, 01 Jan 2020 00:00:00 +0000\r
        Message-ID: <\(messageId)>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        lookup body\r

        """)
    }

    /// The decoy at UID 5, below the target at UID 6 when `withTarget`.
    static func mailbox(withTarget: Bool) -> [FakeIMAPServer.Message] {
        [message(uid: 5, messageId: decoy)] + (withTarget ? [message(uid: 6, messageId: target)] : [])
    }

    static func withProvider(mailboxes: [String: [FakeIMAPServer.Message]],
                             _ body: (FakeIMAPServer, IMAPProvider) async throws -> Void) async throws {
        let server = FakeIMAPServer(mailboxes: mailboxes)
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }
        try await body(server, provider)
    }

    @Test("In the app, a lookup gives only the message with exactly that Message-ID, and nothing when only a longer id contains it",
          arguments: [true, false])
    func appLookupIsExact(withTarget: Bool) async throws {
        try await Self.withProvider(mailboxes: ["INBOX": Self.mailbox(withTarget: withTarget)]) { server, provider in
            let found = try await provider.currentUIDs(rfc822MessageId: Self.target, folderPath: "INBOX")
            let searches = server.recordedCommands().filter { $0.uppercased().contains("UID SEARCH") }
            #expect(!searches.isEmpty, "control: the lookup searched")
            let expected: [String] = withTarget ? ["6"] : []
            #expect(found == expected, "the decoy at UID 5 is never the lookup's answer: \(found)")
        }
    }

    @Test("A sent copy is appended when the Sent folder holds only a message whose longer id contains its Message-ID")
    func sentCopyIsNotSkippedForADecoy() async throws {
        try await Self.withProvider(mailboxes: ["Sent": Self.mailbox(withTarget: false)]) { server, provider in
            var draft = DraftMessage(to: ["recipient@example.com"], subject: "Lookup", body: "body")
            draft.messageId = "<\(Self.target)>"
            let succeeded = try await provider.appendToSentFolder(draft: draft, sentFolderPath: "Sent", messageId: "<\(Self.target)>")
            let commands = server.recordedCommands().map { $0.uppercased() }
            #expect(succeeded)
            #expect(commands.contains { $0.contains("UID SEARCH") }, "control: the duplicate check searched")
            // The fake logs a command without its tag, so an APPEND line starts with it.
            #expect(commands.contains { $0.hasPrefix("APPEND ") }, "the decoy is not taken for the sent copy: \(commands)")
            let sentIds = server.messageIDs(in: "Sent").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) }
            #expect(sentIds.contains(Self.target), "the sent copy is in the Sent folder beside the decoy: \(sentIds)")
        }
    }

    @Test("In the notification extension, the message fetched is the one with exactly the push's Message-ID, and none when only a longer id contains it",
          arguments: [true, false])
    func nseLookupIsExact(withTarget: Bool) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": Self.mailbox(withTarget: withTarget)])
        try server.start()
        defer { server.stop() }
        let result = await NSEIMAPConnection.fetchFromPlainTextTestServer(
            accountId: "nse-exact-\(withTarget)", host: "127.0.0.1", port: server.port,
            username: server.username, password: server.password, rfc822MessageId: Self.target)
        let searches = server.recordedCommands().filter { $0.uppercased().contains("UID SEARCH") }
        #expect(!searches.isEmpty, "control: the extension searched")
        let fetched = result?.metadata.messageId
        let expected: String? = withTarget ? "6" : nil
        #expect(fetched == expected, "the decoy at UID 5 is never the message fetched: \(String(describing: fetched))")
        if withTarget {
            let rfc = result?.metadata.rfc822MessageId
            #expect(rfc == Self.target, "the message fetched carries the push's Message-ID: \(String(describing: rfc))")
        }
    }
}
