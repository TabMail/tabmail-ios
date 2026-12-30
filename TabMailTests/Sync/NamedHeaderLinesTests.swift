/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Reading emails for the list asks for the header lines the list uses, not for every line an email collected on its
/// way, so new mail arrives soon on a slow connection. What is stored and shown is what the whole header gave.
@Suite("A header read asks only for the lines the list uses", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct NamedHeaderLinesTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias World = IMAPMissingByUIDTests.World
    typealias Reads = UnusualStructureReadTests

    /// The lines asked for, in order: every line a stored field comes from.
    static let names = ["From", "To", "Cc", "Bcc", "Reply-To", "Subject", "Date", "Message-ID", "In-Reply-To", "References"]
    /// Any header read, of the named lines or of the whole header.
    static let anyHeaderRead = "BODY.PEEK[HEADER"
    static let wholeHeader = "BODY.PEEK[HEADER]"

    // MARK: - The emails

    /// How the server and the email write the same header.
    enum Writing: String, CaseIterable, Sendable {
        case plain
        /// The server's envelope has no field.
        case bareEnvelope
        case lowerCase, folded
        /// Both, and no envelope: the lines alone fill the row.
        case oddLinesAlone
    }

    static func identity(_ uid: Int) -> String { "missing-by-uid-\(uid)@example.com" }

    static func email(_ uid: Int, _ writing: Writing = .plain, date: String = TestFixtureDate.rfc2822(daysFromAnchor: -3)) -> FakeIMAPServer.Message {
        let odd = writing == .oddLinesAlone, bare = odd || writing == .bareEnvelope
        let fold = odd || writing == .folded ? "\r\n\t" : " "
        let lines: [(String, String)] = [
            ("Received", "from relay.example.com by mail.example.com; \(date)"),
            ("From", "Ann Sender <ann@example.com>"),
            ("To", "Bo Reader <bo@example.com>,\(fold)Cy Reader <cy@example.com>"),
            ("Cc", "Di Copy <di@example.com>"),
            ("Reply-To", "Team <team@example.com>"),
            ("Subject", "missing plans\(fold)for \(uid)"),
            ("Date", date),
            ("Message-ID", "<\(identity(uid))>"),
            ("In-Reply-To", "<second@example.com>"),
            ("References", "<first@example.com>\(fold)<second@example.com>"),
            ("Content-Type", "text/plain; charset=utf-8"),
        ]
        let header = lines.map { "\(odd || writing == .lowerCase ? $0.0.lowercased() : $0.0): \($0.1)\r\n" }.joined()
        let made = FakeIMAPServer.makeMessage(uid: uid, rfc822Text: header + "\r\nPlain words.\r\n")
        func one(_ name: String, _ local: String) -> String { "(\"\(name)\" NIL \"\(local)\" \"example.com\")" }
        let sender = "(\(one("Ann Sender", "ann")))"
        let envelope = bare ? "(NIL NIL NIL NIL NIL NIL NIL NIL NIL NIL)"
            : "(\"\(date.replacingOccurrences(of: "\r\n\t", with: " "))\" \"missing plans for \(uid)\" \(sender) \(sender) (\(one("Team", "team"))) "
                + "(\(one("Bo Reader", "bo"))\(one("Cy Reader", "cy"))) (\(one("Di Copy", "di"))) NIL "
                + "\"<second@example.com>\" \"<\(identity(uid))>\")"
        return FakeIMAPServer.Message(
            uid: uid, raw: made.raw, subject: made.subject, from: made.from, to: made.to, date: date,
            internalDate: made.internalDate, messageID: made.messageID, contentType: made.contentType, charset: made.charset,
            body: made.body, headerData: made.headerData, customBodystructure: made.customBodystructure,
            partBodies: made.partBodies, customEnvelope: envelope)
    }

    /// An email whose header is `kilobytes` long, as after a way over several mail servers.
    static func longEmail(_ uid: Int, kilobytes: Int) -> FakeIMAPServer.Message {
        Reads.message(uid, .ordinary, padding: kilobytes * 1_024)
    }

    /// The fields the list, Details and a reply read.
    struct Fields: Equatable {
        var subject: String, from: String, fromAddress: String, to: String, cc: String, replyTo: String?
        var identity: String?, inReplyTo: String?, references: [String]

        private static func bare(_ id: String) -> String { id.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) }

        init(expected uid: Int, references: [String] = ["first@example.com", "second@example.com"]) {
            subject = "missing plans for \(uid)"
            from = "Ann Sender"
            fromAddress = "ann@example.com"
            to = "\"Bo Reader\" <bo@example.com>, \"Cy Reader\" <cy@example.com>"
            cc = "\"Di Copy\" <di@example.com>"
            replyTo = "\"Team\" <team@example.com>"
            identity = NamedHeaderLinesTests.identity(uid)
            inReplyTo = "second@example.com"
            self.references = references
        }

        init(_ row: MessageHeader) {
            (subject, from, fromAddress, to, cc, replyTo) = (row.subject, row.from, row.fromAddress, row.to, row.cc, row.replyTo)
            (identity, inReplyTo, references) = (row.rfc822MessageId.map(Self.bare), row.inReplyTo.map(Self.bare), row.references.map(Self.bare))
        }

        init(_ info: MessageHeaderInfo) {
            (subject, from, fromAddress, to, cc, replyTo) = (info.subject, info.from, info.fromAddress, info.to, info.cc, info.replyTo)
            (identity, inReplyTo, references) = (info.rfc822MessageId.map(Self.bare), info.inReplyTo.map(Self.bare), info.references.map(Self.bare))
        }
    }

    // MARK: - Who reads

    /// Every reader of a group of headers, and the two reads of a text, which share its request.
    enum Reader: String, CaseIterable, Sendable {
        case newMail, inboxListing, olderMailCheck, olderMail, scrolling, search, folderCheck, opening, texts
    }

    /// What `reader` stores or returns for `email`, which waits on the server as UID 11 beside ten others.
    @MainActor
    static func read(_ email: FakeIMAPServer.Message, by reader: Reader, _ w: World) async throws -> Fields? {
        let id = "\(email.uid)"
        func row(_ path: String = Shared.path) throws -> Fields? { try Reads.rows(path, w).first { $0.messageId == id }.map(Fields.init) }
        switch reader {
        case .newMail:
            try await w.foregroundSync()
            return try row()
        case .inboxListing:
            Reads.deliver([email], to: "INBOX", w)
            try await w.makeFullSyncDue()
            try await w.foregroundSync()
            return try row("INBOX")
        case .olderMailCheck:
            try await w.markOwed()
            try await w.workerRun()
            return try row()
        case .olderMail:
            let folderId = w.folderId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = 0, backfillUidCursor = ? WHERE id = ?", arguments: [email.uid + 1, folderId])
            }
            _ = await w.engine.runBackfillWalk(account: try w.account(), deadline: Date().addingTimeInterval(SyncConfig.catchUpSliceSeconds))
            return try row()
        case .scrolling:
            let older = try await w.provider.fetchOlderMessagesWithObservedEpoch(folder: Shared.path, before: Date(), limit: 50)
            return older.messages.first { $0.messageId == id }.map(Fields.init)
        case .search:
            let found = try await w.provider.search(query: "missing", folder: Shared.path, after: Date().addingTimeInterval(-1_000 * 86_400))
            return found.first { $0.messageId == id }.map(Fields.init)
        case .folderCheck:
            let sample = try await w.provider.sampleHeadersForEpochVerification(folder: Shared.path, uids: [UInt32(email.uid)])
            return sample.messages.first { $0.messageId == id }.map(Fields.init)
        case .opening:
            let opened = try await w.provider.fetchMessage(id: id, folder: Shared.path)
            #expect(opened.textBody?.contains("Plain words.") == true)
            return Fields(opened.header)
        case .texts:
            let texts = try await w.provider.fetchMessagesBatch(ids: ["1", id], folder: Shared.path)
            #expect(texts[id]?.textBody?.contains("Plain words.") == true)
            return texts[id].map { Fields($0.header) }
        }
    }

    @MainActor
    static func withEmail(_ name: String, _ email: FakeIMAPServer.Message, _ body: (World) async throws -> Void) async throws {
        let held = Array(1...10)
        try await Shared.withWorld("named-\(name)", server: held, local: held, tracked: true) { w in
            Reads.deliver([email], w)
            try await body(w)
        }
    }

    static func headerReads(since start: Int, _ w: World) -> [String] {
        w.server.recordedCommands().dropFirst(start).filter { $0.contains(anyHeaderRead) }
    }

    /// The header lines `command` names, nil when it asks for the whole header.
    static func namesAsked(_ command: String) -> [String]? {
        guard let open = command.range(of: "BODY.PEEK[HEADER.FIELDS ("), let close = command[open.upperBound...].firstIndex(of: ")") else { return nil }
        return command[open.upperBound..<close].replacingOccurrences(of: "\"", with: "").split(separator: " ").map(String.init)
    }

    // MARK: - The request

    @Test("Every reader asks for exactly the ten lines", arguments: Reader.allCases)
    @MainActor
    func request(_ reader: Reader) async throws {
        try await Self.withEmail("request-\(reader.rawValue)", Self.email(11)) { w in
            let start = w.server.recordedCommands().count
            _ = try await Self.read(Self.email(11), by: reader, w)
            let reads = Self.headerReads(since: start, w)
            #expect(!reads.isEmpty)
            for read in reads {
                #expect(Self.namesAsked(read)?.map { $0.lowercased() } == Self.names.map { $0.lowercased() }, "\(read)")
                for asked in ["ENVELOPE", "BODYSTRUCTURE", "FLAGS", "INTERNALDATE"] { #expect(read.contains(asked), "\(read)") }
                #expect(!read.contains(Self.wholeHeader), "\(read)")
            }
        }
    }

    @Test("A read without the envelope asks for the whole header")
    @MainActor
    func smallerForms() async throws {
        try await Self.withEmail("forms", Reads.message(11, .thirdForm)) { w in
            let start = w.server.recordedCommands().count
            try await w.foregroundSync()
            try w.expectHeldExactly(Array(1...11), "the third form")
            let reads = Self.headerReads(since: start, w)
            #expect(reads.map { $0.contains("ENVELOPE") } == [true, false, false])
            #expect(reads.map { $0.contains(Self.wholeHeader) } == [false, true, true])
        }
    }

    @Test("Looking an email up by its Message-ID still reads the whole header")
    @MainActor
    func lookUpByMessageId() async throws {
        try await Self.withEmail("look-up", Self.email(11)) { w in
            let start = w.server.recordedCommands().count
            let uids = try await w.provider.currentUIDs(rfc822MessageId: Self.identity(11), folderPath: Shared.path)
            #expect(uids == ["11"])
            let reads = Self.headerReads(since: start, w)
            #expect(!reads.isEmpty && reads.allSatisfy { $0.contains(Self.wholeHeader) }, "\(reads)")
        }
    }

    // MARK: - What is stored

    @Test("Every reader gives the same fields, also from a server that leaves the envelope out", arguments: Reader.allCases, [Writing.plain, .bareEnvelope])
    @MainActor
    func fields(_ reader: Reader, _ writing: Writing) async throws {
        let email = Self.email(11, writing)
        try await Self.withEmail("fields-\(reader.rawValue)-\(writing.rawValue)", email) { w in
            let read = try await Self.read(email, by: reader, w)
            #expect(read == Fields(expected: 11))
        }
    }

    @Test("Lines in lower case or folded over two lines are stored the same", arguments: [Writing.lowerCase, .folded, .oddLinesAlone])
    @MainActor
    func oddAnswers(_ writing: Writing) async throws {
        let email = Self.email(11, writing)
        try await Self.withEmail("odd-\(writing.rawValue)", email) { w in
            let read = try await Self.read(email, by: .newMail, w)
            #expect(read == Fields(expected: 11))
        }
    }

    /// How an email writes its Date.
    enum DateForm: String, CaseIterable, Sendable {
        case number, comment, foldedComment, zoneName

        /// `number` ends in a zone of digits, `+0000`.
        func written(_ number: String) -> String {
            switch self {
            case .number: number
            case .comment: number + " (UTC)"
            case .foldedComment: number + "\r\n\t(UTC)"
            case .zoneName: number.replacingOccurrences(of: "+0000", with: "GMT")
            }
        }
    }

    @Test("Without an arrival date the row takes the email's own Date, from the envelope or from the line alone",
          arguments: DateForm.allCases, [Writing.plain, .bareEnvelope, .oddLinesAlone])
    @MainActor
    func ownDate(_ form: DateForm, _ writing: Writing) async throws {
        let number = TestFixtureDate.rfc2822(daysFromAnchor: -3)
        try #require(number.hasSuffix("+0000"), "setup: \(number)")
        let sent = Date(timeIntervalSince1970: TestFixtureDate.daysFromAnchor(-3).timeIntervalSince1970.rounded(.down))
        let email = Self.email(11, writing, date: form.written(number))
        try await Self.withEmail("date-\(form.rawValue)-\(writing.rawValue)", email) { w in
            w.server.suppressFetchInternalDate(in: Shared.path, uids: [11])
            let start = w.server.recordedCommands().count
            try await w.foregroundSync()
            #expect(Self.headerReads(since: start, w).allSatisfy { Self.namesAsked($0) != nil }, "setup: the lines alone were asked for")
            let row = try #require(try Reads.rows(Shared.path, w).first { $0.messageId == "11" })
            #expect(row.date == sent)
        }
    }

    @Test("A server that answers none of the lines: the envelope fills the row, and only References is missing",
          arguments: [FakeIMAPServer.NamedHeaderAnswer.noLine, .null])
    @MainActor
    func noLineAnswered(_ answer: FakeIMAPServer.NamedHeaderAnswer) async throws {
        try await Self.withEmail("none-\(answer.rawValue)", Self.email(11)) { w in
            w.server.setNamedHeaderAnswer(answer)
            let read = try await Self.read(Self.email(11), by: .newMail, w)
            #expect(read == Fields(expected: 11, references: []))
        }
    }

    @Test("A refused header read stores nothing and keeps the folder's place; the next read brings the email")
    @MainActor
    func refusedCommand() async throws {
        try await Self.withEmail("refused", Self.email(11)) { w in
            let before = try #require(IMAPChangeCursor.decode(try w.folder().changeCursor))
            w.server.failEveryCommand(containing: Self.anyHeaderRead, message: "Not possible")
            let start = w.server.recordedCommands().count
            try await w.backgroundChangePass()
            #expect(!Self.headerReads(since: start, w).isEmpty, "setup: the read was sent, and refused")
            let after = try #require(IMAPChangeCursor.decode(try w.folder().changeCursor))
            try w.expectHeldExactly(Array(1...10), "refused")
            #expect(after.uidNext == before.uidNext && after.highestModSeq == before.highestModSeq)
            w.server.stopFailingCommands(containing: Self.anyHeaderRead)
            try await w.foregroundSync()
            #expect(try Reads.rows(Shared.path, w).first { $0.messageId == "11" }.map(Fields.init) == Fields(expected: 11))
        }
    }

    @Test("A reply goes to Reply-To, and Reply All to everyone the email names", arguments: [Writing.plain, .bareEnvelope])
    @MainActor
    func replyRecipients(_ writing: Writing) async throws {
        try await Self.withEmail("reply-\(writing.rawValue)", Self.email(11, writing)) { w in
            try await w.foregroundSync()
            let row = try #require(try Reads.rows(Shared.path, w).first { $0.messageId == "11" })
            #expect(RecipientEntry.reply(to: row).addresses == ["team@example.com"])
            let all = buildReplyAllRecipients(for: row, allAccounts: [try w.account()])
            #expect(all.to + all.cc == ["team@example.com", "bo@example.com", "cy@example.com", "di@example.com"])
        }
    }

    // MARK: - A slow connection

    @Test("On a slow connection the emails that waited come with the first pass, and so does the next one")
    @MainActor
    func slowConnection() async throws {
        let held = Array(1...10), waiting = Array(11...40)
        try await Shared.withWorld("named-slow", server: held, local: held, tracked: true) { w in
            Reads.deliver(waiting.map { Self.longEmail($0, kilobytes: 6) }, w)
            w.server.setLine(bytesPerSecond: 0.5 * 125_000, roundTrip: 0.06)
            defer { w.server.setLine(bytesPerSecond: nil) }
            try await w.foregroundSync()
            try w.expectHeldExactly(held + waiting, "the first pass")
            Reads.deliver([Self.longEmail(41, kilobytes: 6)], w)
            try await w.foregroundSync()
            try w.expectHeldExactly(held + waiting + [41], "the next email")
        }
    }
}
