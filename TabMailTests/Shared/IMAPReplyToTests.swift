/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// A reply to an email read over IMAP goes to the addresses its Reply-To names (#2062). Both IMAP
/// writers (the app's and the notification extension's) store the Reply-To, and every reply reads it:
/// Reply, Reply All, the chat field and the agent's reply tool.
///
/// A server repeats From as the envelope's Reply-To when the email has none (RFC 3501 7.4.2), so a
/// Reply-To naming the same mailboxes as From is stored as none: the reply keeps the sender's name.
///
/// `.serialized`: each test binds a listening socket for the fake server.
@Suite("IMAP emails keep their Reply-To", .serialized)
@MainActor
struct IMAPReplyToTests {

    private static let messageID = "<reply-to@example.com>"
    nonisolated private static let from = #"(("Web Form" NIL "form" "example.com"))"#

    private static let rfc5322DateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    /// The envelope's Reply-To field, what is stored for it, and who a reply goes to.
    struct Shape: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let envelope: String
        let stored: String?
        let replyTo: [String]
    }

    nonisolated static let shapes: [Shape] = [
        Shape(testDescription: "another address", envelope: #"(("Visitor" NIL "visitor" "example.net"))"#,
              stored: #""Visitor" <visitor@example.net>"#, replyTo: ["visitor@example.net"]),
        Shape(testDescription: "two addresses", envelope: #"(("Doe, Ann" NIL "ann" "example.net") (NIL NIL "desk" "example.org"))"#,
              stored: #""Doe, Ann" <ann@example.net>, desk@example.org"#, replyTo: ["ann@example.net", "desk@example.org"]),
        Shape(testDescription: "the sender and one more", envelope: #"((NIL NIL "form" "example.com") (NIL NIL "desk" "example.org"))"#,
              stored: "form@example.com, desk@example.org", replyTo: ["form@example.com", "desk@example.org"]),
        Shape(testDescription: "From, as a server repeats it", envelope: from, stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "From in another case, with no name", envelope: #"((NIL NIL "Form" "EXAMPLE.com"))"#,
              stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "From's address under another name", envelope: #"(("Support Desk" NIL "form" "example.com"))"#,
              stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "From's name with another address", envelope: #"(("Web Form" NIL "form" "example.org"))"#,
              stored: #""Web Form" <form@example.org>"#, replyTo: ["form@example.org"]),
        Shape(testDescription: "From's address with a tag", envelope: #"((NIL NIL "form+case42" "example.com"))"#,
              stored: "form+case42@example.com", replyTo: ["form+case42@example.com"]),
        Shape(testDescription: "none", envelope: "NIL", stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "no usable address", envelope: #"((NIL NIL "x\"" "company.com."))"#,
              stored: nil, replyTo: ["form@example.com"]),
    ]

    private func startServer(
        replyTo: String, to: String = #"((NIL NIL "me" "example.com") (NIL NIL "colleague" "example.com"))"#
    ) throws -> FakeIMAPServer {
        let date = Self.rfc5322DateFormatter.string(from: Date())
        let parsed = FakeIMAPServer.makeMessage(uid: 101, rfc822Text: """
        From: Web Form <form@example.com>\r
        To: me@example.com, colleague@example.com\r
        Subject: New enquiry\r
        Date: \(date)\r
        Message-ID: \(Self.messageID)\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        SYNTHETIC BODY\r

        """)
        let message = FakeIMAPServer.Message(
            uid: parsed.uid, raw: parsed.raw, subject: parsed.subject, from: parsed.from,
            to: parsed.to, date: parsed.date, internalDate: parsed.internalDate,
            messageID: parsed.messageID, contentType: parsed.contentType, charset: parsed.charset,
            body: parsed.body, headerData: parsed.headerData, customBodystructure: nil,
            partBodies: ["1": parsed.body],
            customEnvelope: "(\"\(date)\" \"New enquiry\" \(Self.from) \(Self.from) \(replyTo) \(to) NIL NIL NIL \"\(Self.messageID)\")")
        let server = FakeIMAPServer(messages: [message])
        try server.start()
        return server
    }

    /// The email as the app's IMAP writer reads it.
    private func appHeader(_ server: FakeIMAPServer) async throws -> MessageHeaderInfo {
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        do {
            try await provider.connect()
            let info = try await provider.fetchMessage(id: "101", folder: "INBOX")
            try await provider.disconnect()
            return info.header
        } catch {
            try? await provider.disconnect()
            throw error
        }
    }

    private func row(_ info: MessageHeaderInfo) -> MessageHeader {
        var header = MessageHeader(
            messageId: info.messageId, subject: info.subject, from: info.from, fromAddress: info.fromAddress,
            to: info.to, date: info.date, snippet: "", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        header.cc = info.cc
        header.replyTo = info.replyTo
        return header
    }

    @Test("Both writers store the same Reply-To, and none when it only repeats From", arguments: shapes)
    func bothWriters(_ shape: Shape) async throws {
        let server = try startServer(replyTo: shape.envelope)
        defer { server.stop() }
        let app = try await appHeader(server)
        let pushed = try #require(await NSEIMAPConnection.fetchFromPlainTextTestServer(
            accountId: "acc1", host: "127.0.0.1", port: server.port, username: server.username,
            password: server.password, rfc822MessageId: Self.messageID))
        #expect(app.fromAddress == "form@example.com", "control: the envelope was read")
        #expect(app.replyTo == shape.stored)
        #expect(pushed.metadata.replyTo == shape.stored)
    }

    @Test("Reply, Reply All and the chat field answer the Reply-To, or the sender when there is none", arguments: shapes)
    func replies(_ shape: Shape) async throws {
        let server = try startServer(replyTo: shape.envelope)
        defer { server.stop() }
        let header = row(try await appHeader(server))
        let me = Account(emailAddress: "me@example.com", displayName: "Me", provider: .imap)

        let reply = RecipientEntry.reply(to: header)
        #expect(reply.addresses == shape.replyTo)
        #expect(reply.leftovers.isEmpty)
        if shape.stored == nil {
            #expect(reply.recipients.map(\.name) == ["Web Form"], "the reply keeps the sender's name")
        }
        let everyone = shape.replyTo + ["colleague@example.com"]
        #expect(buildReplyAllRecipients(for: header, allAccounts: [me]).to == everyone)
        #expect(ChatReplyCompose.suggestionEnvelope(for: header, accounts: [me]).to == everyone)
    }

    /// A list that sets Reply-To to itself is also in To: the reply goes to the list once, and Reply All
    /// adds the others, not the member who wrote it, who is on the list.
    @Test("A mailing-list email whose Reply-To is the list is answered to the list, by Reply and Reply All")
    func mailingList() async throws {
        let list = #"(("Example List" NIL "list" "example.org"))"#
        let server = try startServer(
            replyTo: list,
            to: #"(("Example List" NIL "list" "example.org") (NIL NIL "colleague" "example.com"))"#)
        defer { server.stop() }
        let header = row(try await appHeader(server))
        let me = Account(emailAddress: "me@example.com", displayName: "Me", provider: .imap)

        #expect(RecipientEntry.reply(to: header).addresses == ["list@example.org"])
        let everyone = ["list@example.org", "colleague@example.com"]
        #expect(buildReplyAllRecipients(for: header, allAccounts: [me]).to == everyone)
        #expect(ChatReplyCompose.suggestionEnvelope(for: header, accounts: [me]).to == everyone)
    }

    @Test("The agent's reply tool opens its card to the Reply-To addresses")
    func agentReplyTool() async throws {
        let shape = try #require(Self.shapes.first { $0.replyTo.count == 2 })
        let server = try startServer(replyTo: shape.envelope)
        defer { server.stop() }
        let info = try await appHeader(server)

        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        var header = try TestDatabase.insertMessageHeader(db, messageId: "101", subject: info.subject)
        header.from = info.from
        header.fromAddress = info.fromAddress
        header.replyTo = info.replyTo
        let stored = header
        try await db.write { try stored.update($0) }
        let translator = MockChatIdTranslator()
        await translator.seed(header.id, as: 1)
        let router = AgentToolRouter()
        let tool = EmailReplyTool(context: ToolContext(db: db, translator: translator, router: router))
        let task = Task { @MainActor () -> String in
            try await tool.execute(arguments: ["unique_id": .int(1)], invocation: ComposeTestOrigin.invocation)
        }
        let deadline = Date().addingTimeInterval(10)
        var request = router.takeCompose(for: ComposeTestOrigin.inboxHost)
        while request == nil, Date() < deadline {
            await Task.yield()
            request = router.takeCompose(for: ComposeTestOrigin.inboxHost)
        }
        guard let request else {
            Issue.record("the tool opened no card")
            task.cancel()
            _ = try? await task.value
            return
        }
        let to = request.to
        #expect(Array(to.prefix(2)) == shape.replyTo)
        #expect(!to.contains("form@example.com"))
        request.onOutcome(.cancelled)
        _ = try await task.value
    }
}
