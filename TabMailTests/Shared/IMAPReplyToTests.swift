/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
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

    fileprivate static let messageID = "<reply-to@example.com>"
    nonisolated private static let from = #"(("Web Form" NIL "form" "example.com"))"#

    private static let rfc5322DateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    nonisolated private static let twoSenders = #"(("Web Form" NIL "form" "example.com") ("Ann" NIL "ann" "example.net"))"#

    /// The envelope's Reply-To field, what is stored for it, and who a reply goes to. `rejected` is the
    /// text beside those addresses that compose shows as an entry it cannot send to.
    struct Shape: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var from = IMAPReplyToTests.from
        let envelope: String
        let stored: String?
        let replyTo: [String]
        var rejected: [String] = []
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
        Shape(testDescription: "no domain, completed by the server", envelope: #"((NIL NIL "noreply" "MISSING_DOMAIN"))"#,
              stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "a one-word host", envelope: #"((NIL NIL "root" "mailhost"))"#,
              stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "a one-word host and a usable address",
              envelope: #"((NIL NIL "root" "mailhost") (NIL NIL "desk" "example.org"))"#,
              stored: "root@mailhost, desk@example.org", replyTo: ["desk@example.org"], rejected: ["root@mailhost"]),
        Shape(testDescription: "one of two senders", from: twoSenders, envelope: #"((NIL NIL "ann" "example.net"))"#,
              stored: "ann@example.net", replyTo: ["ann@example.net"]),
        Shape(testDescription: "both senders, as a server repeats them", from: twoSenders, envelope: twoSenders,
              stored: nil, replyTo: ["form@example.com"]),
        Shape(testDescription: "a group",
              envelope: #"((NIL NIL "Team" NIL) (NIL NIL "ann" "example.net") (NIL NIL "desk" "example.org") (NIL NIL NIL NIL))"#,
              stored: "ann@example.net, desk@example.org", replyTo: ["ann@example.net", "desk@example.org"]),
    ]

    fileprivate static func startServer(
        from: String = from, replyTo: String, sent: Date = Date(), uidValidity: Int? = nil,
        to: String = #"((NIL NIL "me" "example.com") (NIL NIL "colleague" "example.com"))"#
    ) throws -> FakeIMAPServer {
        let date = rfc5322DateFormatter.string(from: sent)
        let parsed = FakeIMAPServer.makeMessage(uid: 101, rfc822Text: """
        From: Web Form <form@example.com>\r
        To: me@example.com, colleague@example.com\r
        Subject: New enquiry\r
        Date: \(date)\r
        Message-ID: \(messageID)\r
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
            customEnvelope: "(\"\(date)\" \"New enquiry\" \(from) \(from) \(replyTo) \(to) NIL NIL NIL \"\(messageID)\")")
        let server = FakeIMAPServer(messages: [message])
        if let uidValidity { server.setUidValidity(uidValidity, for: "INBOX") }
        try server.start()
        return server
    }

    fileprivate static func provider(for server: FakeIMAPServer) -> IMAPProvider {
        IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
    }

    /// The email as the app's IMAP writer reads it.
    private func appHeader(_ server: FakeIMAPServer) async throws -> MessageHeaderInfo {
        let provider = Self.provider(for: server)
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
        let server = try Self.startServer(from: shape.from, replyTo: shape.envelope)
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
        let server = try Self.startServer(from: shape.from, replyTo: shape.envelope)
        defer { server.stop() }
        let header = row(try await appHeader(server))
        let me = Account(emailAddress: "me@example.com", displayName: "Me", provider: .imap)

        let reply = RecipientEntry.reply(to: header)
        #expect(reply.addresses == shape.replyTo)
        #expect(reply.leftovers == shape.rejected)
        if shape.stored == nil {
            #expect(reply.recipients.map(\.name) == ["Web Form"], "the reply keeps the sender's name")
        }
        let everyone = shape.replyTo + shape.rejected + ["colleague@example.com"]
        #expect(buildReplyAllRecipients(for: header, allAccounts: [me]).to == everyone)
        #expect(ChatReplyCompose.suggestionEnvelope(for: header, accounts: [me]).to == everyone)
    }

    /// A list that sets Reply-To to itself is also in To: the reply goes to the list once, and Reply All
    /// adds the others, not the member who wrote it, who is on the list.
    @Test("A mailing-list email whose Reply-To is the list is answered to the list, by Reply and Reply All")
    func mailingList() async throws {
        let list = #"(("Example List" NIL "list" "example.org"))"#
        let server = try Self.startServer(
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
        let server = try Self.startServer(from: shape.from, replyTo: shape.envelope)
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

/// The ways an IMAP email reaches its stored row keep the Reply-To: a folder listing (a new row, and one
/// stored earlier without it), the backfill walk, loading older mail, and a push. The change read's insert
/// is shared by every provider (`GmailDeltaApplyInvariantTests.insertCarriesEveryField`).
///
/// `.serialized, .processGlobalState`: replaces `AppDatabase.shared` and binds a listening socket.
@Suite("Synced IMAP emails store their Reply-To", .serialized, .processGlobalState)
@MainActor
struct IMAPReplyToSyncTests {
    nonisolated private static let accountId = "imap-reply-to-sync"
    nonisolated private static let epoch = 4_242
    nonisolated private static let stored = "visitor@example.net"

    private struct World {
        let pool: DatabasePool
        let account: Account
        let folder: Folder
        let provider: IMAPProvider
        let engine: SyncEngine

        func row() async throws -> MessageHeader? {
            try await pool.read { try MessageHeader.filter(Column("accountId") == IMAPReplyToSyncTests.accountId).fetchOne($0) }
        }
    }

    /// An account whose Inbox holds one email, not stored yet, on the server.
    private func withWorld(_ body: (World) async throws -> Void) async throws {
        let server = try IMAPReplyToTests.startServer(
            replyTo: #"((NIL NIL "visitor" "example.net"))"#,
            sent: Date().addingTimeInterval(-3 * 86_400), uidValidity: Self.epoch)
        defer { server.stop() }
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let account = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .imap, pool: pool)
        var inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId)
        inbox.backfillComplete = false
        inbox.backfillUidCursor = 101
        inbox.lastKnownUidValidity = Self.epoch
        let folder = inbox
        try await pool.write { try folder.insert($0) }
        let provider = IMAPReplyToTests.provider(for: server)
        try await provider.connect()
        let engine = SyncEngine()
        await engine.register(
            accountId: Self.accountId, provider: provider,
            workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        do {
            try await body(World(pool: pool, account: account, folder: folder, provider: provider, engine: engine))
        } catch {
            try? await provider.disconnect()
            throw error
        }
        try? await provider.disconnect()
    }

    @Test("A listing stores it for a new email, and fills it in for one stored without it")
    func listing() async throws {
        try await withWorld { world in
            _ = await world.engine.listFolder(world.folder, provider: world.provider, limit: 50)
            let added = try #require(await world.row(), "the listing stored the email")
            #expect(added.replyTo == Self.stored)

            try await world.pool.write { try $0.execute(sql: "UPDATE messageHeader SET replyTo = NULL") }
            let folder = try #require(await world.pool.read { try Folder.fetchOne($0, key: world.folder.id) })
            _ = await world.engine.listFolder(folder, provider: world.provider, limit: 50)
            let listedAgain = try #require(await world.row())
            #expect(listedAgain.id == added.id)
            #expect(listedAgain.replyTo == Self.stored)
        }
    }

    @Test("The backfill walk stores it")
    func backfill() async throws {
        try await withWorld { world in
            _ = await world.engine.runBackfillWalk(account: world.account, deadline: BackfillPageWalkFixture.deadline())
            let row = try #require(await world.row(), "the walk stored the email")
            #expect(row.replyTo == Self.stored)
        }
    }

    @Test("Loading older mail stores it")
    func olderMail() async throws {
        try await withWorld { world in
            _ = try await world.engine.fetchOlderMessages(folders: [world.folder])
            let row = try #require(await world.row(), "the older-mail load stored the email")
            #expect(row.replyTo == Self.stored)
        }
    }

    /// Which of the extension's two writers stages the pushed email: its header first, or the finished row.
    enum StagedBy: Sendable, CaseIterable { case header, finishedRow }

    @Test("A pushed email keeps it from the extension's read to the stored row", arguments: StagedBy.allCases)
    func pushed(_ stagedBy: StagedBy) async throws {
        let server = try IMAPReplyToTests.startServer(replyTo: #"((NIL NIL "visitor" "example.net"))"#)
        defer { server.stop() }
        let message = try #require(await NSEIMAPConnection.fetchFromPlainTextTestServer(
            accountId: "acc1", host: "127.0.0.1", port: server.port, username: server.username,
            password: server.password, rfc822MessageId: IMAPReplyToTests.messageID)).metadata

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer { TestDatabaseTeardown.closeThenUnlinkNow(queue: staging, directory: dir) }
        switch stagedBy {
            case .header:
                NSEStagingDB.stageHeader(
                    db: staging, accountId: "acc1", accountEmail: "me@example.com", provider: "imap",
                    message: message, historyId: nil)
            case .finishedRow:
                #expect(NSEStagingDB.persistProcessedMessage(
                    db: staging, accountId: "acc1", accountEmail: "me@example.com", provider: "imap",
                    message: message, summaryBlurb: nil, summaryTodos: nil, actionTag: nil,
                    reminderDate: nil, reminderTime: nil, reminderContent: nil,
                    historyId: nil, aiCompleted: false, notified: true))
        }
        let stagedRow = try OutlookChangeReadingTests.stagedMessage(staging, id: "acc1:\(message.messageId)")
        let staged = try #require(stagedRow, "the extension staged the email")

        let main = try TestDatabase.make()
        try TestDatabase.insertAccount(main)
        try TestDatabase.insertFolder(main)
        let inserted = try OutlookChangeReadingTests.mergeStaged(staged, into: main)
        #expect(inserted, "precondition: the merge stored the email")
        let merged = try await main.read { try MessageHeader.fetchOne($0) }
        let row = try #require(merged)
        #expect(row.replyTo == Self.stored)
        #expect(RecipientEntry.reply(to: row).addresses == [Self.stored])
    }

    @Test("An email taken back into its folder takes it from the server's copy")
    func takenBack() throws {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        var row = try TestDatabase.insertMessageHeader(db)
        var server = row
        server.replyTo = Self.stored
        let listed = server
        let stored = try db.write { db in
            try SyncEngine.reclaimRow(
                &row, as: listed, folderId: row.folderId, folderPath: row.folderPath, isInInbox: true,
                observedUidValidity: nil, rfc822MessageId: nil, db: db)
            return try MessageHeader.fetchOne(db, key: row.id)
        }
        #expect(stored?.replyTo == Self.stored)
    }
}
