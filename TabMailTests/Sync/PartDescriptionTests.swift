/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A mail server passes the description of a part on as the sender wrote it, in whatever encoding that was, and so the
/// other words that belong to a part. The client reads only UTF-8 there, and otherwise lists no part of the email at all.
/// Such an answer is the same each time: after a read of the email alone it is set aside for good, and only Retry or a
/// pull asks again.
@Suite("The description of a part", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct PartDescriptionTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias Queue = MissingPartReadTests.Queue

    enum Words: String, CaseIterable, Sendable {
        case ascii, mimeEncoded, utf8, latin1, shiftJIS, gbk
        /// Not words at all: a list where they belong.
        case list

        /// As a server sends them: a quoted string, or a literal when a byte is above 127.
        var onWire: String {
            let bytes: [UInt8]
            switch self {
            case .ascii: bytes = Array("May invoice".utf8)
            case .mimeEncoded: bytes = Array("=?iso-8859-1?Q?Rechnung_f=FCr_Mai?=".utf8)
            case .utf8: bytes = Array("Rechnung für Mai".utf8)
            case .latin1: bytes = Array("Rechnung f".utf8) + [0xFC] + Array("r Mai".utf8)
            case .shiftJIS: bytes = [0x90, 0xBF, 0x8B, 0x81, 0x8F, 0x91]
            case .gbk: bytes = [0xB7, 0xA2, 0xC6, 0xB1]
            case .list: return "()"
            }
            return bytes.allSatisfy { $0 < 128 }
                ? "\"\(String(decoding: bytes, as: UTF8.self))\"" : "{\(bytes.count)}\r\n" + FakeIMAPServer.rawBytes(bytes)
        }
    }

    /// Where the words stand: at a PDF file, or as the Message-ID of an attached email.
    enum Place: String, CaseIterable, Sendable { case description, contentID, contentLocation, attachedMessageID }

    struct Case: Sendable, CustomTestStringConvertible {
        var place = Place.description
        var words: Words
        var testDescription: String { "\(place.rawValue), \(words.rawValue)" }

        static let otherPlaces = Place.allCases.filter { $0 != .description }
        static let readable = [Words.ascii, .mimeEncoded, .utf8].map { Case(words: $0) } + otherPlaces.map { Case(place: $0, words: .ascii) }
        static let unreadable = [Words.latin1, .shiftJIS, .gbk, .list].map { Case(words: $0) } + otherPlaces.map { Case(place: $0, words: .latin1) }
    }

    /// A text, and a file with those words.
    static func email(_ uid: Int, _ file: Case, text: String = "Own words.") -> FakeIMAPServer.Message {
        let base = Shared.message(uid), text = Data(text.utf8), bytes = Data("JVBERi0=".utf8)
        func words(_ place: Place) -> String { file.place == place ? file.words.onWire : "NIL" }
        let sam = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let part = file.place == .attachedMessageID
            ? "(\"message\" \"rfc822\" NIL NIL NIL \"7bit\" \(bytes.count) (\"Mon, 05 Oct 2020 12:00:00 +0000\" \"Plans\" \(sam) \(sam) \(sam) \(sam) "
                + "NIL NIL NIL \(words(.attachedMessageID))) (\"text\" \"plain\" NIL NIL NIL \"7bit\" 5 1 NIL NIL NIL NIL) 1 NIL "
                + "(\"attachment\" (\"filename\" \"plans.eml\")) NIL NIL)"
            : "(\"application\" \"pdf\" (\"name\" \"may.pdf\") \(words(.contentID)) \(words(.description)) \"base64\" \(bytes.count) NIL "
                + "(\"attachment\" (\"filename\" \"may.pdf\")) NIL \(words(.contentLocation)))"
        let structure = "((\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL \"7bit\" \(text.count) 1 NIL NIL NIL NIL)"
            + "\(part) \"mixed\" (\"boundary\" \"b\") NIL NIL NIL)"
        return FakeIMAPServer.Message(
            uid: base.uid, raw: base.raw, subject: base.subject, from: base.from, to: base.to, date: base.date,
            internalDate: base.internalDate, messageID: base.messageID, contentType: base.contentType, charset: base.charset,
            body: base.body, headerData: base.headerData, customBodystructure: structure,
            partBodies: ["1": text, "2": bytes], customEnvelope: nil)
    }

    /// An email with an empty text and nothing else.
    static func withoutWords(_ uid: Int) -> FakeIMAPServer.Message {
        let base = Shared.message(uid)
        return FakeIMAPServer.Message(
            uid: base.uid, raw: base.raw, subject: base.subject, from: base.from, to: base.to, date: base.date,
            internalDate: base.internalDate, messageID: base.messageID, contentType: base.contentType, charset: base.charset,
            body: base.body, headerData: base.headerData,
            customBodystructure: "(\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL \"7bit\" 0 0 NIL NIL NIL NIL)",
            partBodies: ["1": Data()], customEnvelope: nil)
    }

    @MainActor
    private func withWorld(_ name: String, _ body: @MainActor (Shared.World) async throws -> Void) async throws {
        try await Shared.withWorld("description-\(name)", server: [1], local: [1]) { w in
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 0.8) }
            defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
            var failure: (any Error)?
            do { try await DownloadGateHarness.withNetwork(expensive: false) { try await body(w) } } catch { failure = error }
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
            if let failure { throw failure }
        }
    }

    /// `email` (UID 2) and the ordinary email 3 arrive in the Inbox, and the text queue runs until it has nothing left,
    /// four times over: an email read as empty three times is recorded as empty.
    @MainActor
    private func delivered(_ name: String, _ email: FakeIMAPServer.Message, _ check: (Shared.World, MessageHeader, MessageHeader) async throws -> Void) async throws {
        try await withWorld(name) { w in
            UnusualStructureReadTests.deliver([email, Shared.message(3)], to: "INBOX", w)
            try await w.foregroundSync()
            let queue = ActiveBodyQueue()
            for _ in 1...4 {
                await queue.repopulateFromDatabase()
                for _ in 1...300 where await queue.hasDownloadsLeft { try await Task.sleep(for: .milliseconds(50)) }
            }
            await queue.cancelAllInFlight()
            await queue.awaitDurableWritesForTesting()
            let rows = try UnusualStructureReadTests.rows("INBOX", w)
            try await check(w, try #require(rows.first { $0.messageId == "2" }), try #require(rows.first { $0.messageId == "3" }))
        }
    }

    private func expectNotLoaded(_ row: MessageHeader, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!row.bodyEmptyConfirmed && !row.bodyComplete, "not recorded as an email without a text", sourceLocation: sourceLocation)
        #expect(row.actionTag != .delete, "nor suggested for deletion", sourceLocation: sourceLocation)
        #expect(row.summaryBlurb != MessageHeader.noContentSummary, "nor described as empty", sourceLocation: sourceLocation)
        #expect(row.emptyFetchCount == 0, "nor counted as a read without a text", sourceLocation: sourceLocation)
        #expect(row.isBodyQuarantined, "the mark of an email this version can't read", sourceLocation: sourceLocation)
    }

    @Test("An email shows its text whatever is written at its file in UTF-8", arguments: Case.readable)
    @MainActor
    func text(_ file: Case) async throws {
        try await delivered("text", Self.email(2, file)) { w, row, _ in
            let page = try await w.pool.read { db in try MessageBody.fetchOne(db, key: row.id)?.htmlContent }
            #expect(page?.contains("Own words.") == true)
            #expect(row.bodyComplete && !row.bodyEmptyConfirmed && !row.bodyMetadataOversized)
        }
    }

    @Test("An email whose parts can't be read counts as not loaded, never as empty", arguments: Case.unreadable)
    @MainActor
    func notLoaded(_ file: Case) async throws {
        try await delivered("not-loaded", Self.email(2, file)) { w, row, beside in
            expectNotLoaded(row)
            #expect(beside.bodyComplete && !beside.bodyMetadataOversized, "the email beside it has its text and no mark")
            await #expect(throws: ProviderStructureUnreadable.self, "opening it says so") {
                _ = try await w.provider.fetchMessage(id: "2", folder: "INBOX")
            }
        }
    }

    @Test("An email that really has no words is still recorded as empty")
    @MainActor
    func empty() async throws {
        try await delivered("empty", Self.withoutWords(2)) { _, row, _ in
            #expect(row.bodyEmptyConfirmed && row.summaryBlurb == MessageHeader.noContentSummary && row.actionTag == .delete)
        }
    }

    /// Whether a read of emails names `uid`.
    private static func names(_ uid: Int, _ command: String) -> Bool {
        guard let set = command.uppercased().components(separatedBy: "UID FETCH ").last?.split(separator: " ").first else { return false }
        return set.split(separator: ",").contains { range in
            let ends = range.split(separator: ":").compactMap { Int($0) }
            guard let first = ends.first, let last = ends.last else { return false }
            return (min(first, last)...max(first, last)).contains(uid)
        }
    }

    @Test("Each queue asks for two such emails with the others and once alone each, then never again; the others don't wait and the sync ends",
          arguments: MissingPartReadTests.Reader.allCases)
    @MainActor
    func requests(_ reader: MissingPartReadTests.Reader) async throws {
        try await withWorld("requests-\(reader.rawValue)") { w in
            // Two of them: with one, the last email left in its folder would be read alone anyway.
            let unread = [2, 23], others = Array(3...22)
            UnusualStructureReadTests.deliver((unread + others).sorted().map { unread.contains($0) ? Self.email($0, Case(words: .latin1)) : Shared.message($0) }, w)
            try await w.foregroundSync()
            func header(_ uid: Int) throws -> MessageHeader {
                try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "\(uid)" }, "UID \(uid)")
            }
            /// The emails the sync's progress still waits for: with one left, it never reads as finished.
            func waitedFor() throws -> Set<String> {
                Set(try w.pool.read { try MessageHeader.pendingBodyRequest(accountId: w.accountId).fetchAll($0) }.map(\.messageId))
            }
            let start = w.server.recordedCommands().count
            func asked(_ uid: Int) -> Int { UnusualStructureReadTests.headerReads(since: start, w).filter { Self.names(uid, $0) }.count }
            let queue = Queue(reader)
            func rest() async throws {
                for _ in 1...300 where await queue.hasDownloadsLeft() { try await Task.sleep(for: .milliseconds(50)) }
                #expect(await !queue.hasDownloadsLeft(), "the queue comes to rest")
                await queue.written()
            }

            #expect(try waitedFor().isSuperset(of: (unread + others).map(String.init)), "control: they have no text yet")
            await queue.enqueue(try (unread + others).map { try header($0) })
            try await rest()
            #expect(try others.allSatisfy { try header($0).bodyComplete && !header($0).bodyMetadataOversized })
            #expect(others.allSatisfy { asked($0) == 1 }, "the others are read once, as without it")
            let all = 1 + IMAPProvider.bodyReadForms.count
            #expect(unread.allSatisfy { asked($0) == all }, "once with the others, then alone: \(unread.map(asked))")
            #expect(try waitedFor().isDisjoint(with: unread.map(String.init)), "the sync doesn't wait for them")
            for uid in 24...26 {
                UnusualStructureReadTests.deliver([Shared.message(uid)], w)
                try await w.foregroundSync()
                // As a sync does: the new email by itself, then what the database still offers.
                await queue.enqueue([try header(uid)])
                await queue.refill()
                try await rest()
                #expect(try header(uid).bodyComplete, "UID \(uid)")
                if uid == 25 { await queue.stop() }
            }
            #expect(unread.allSatisfy { asked($0) == all }, "never again, not after the app's return either")
            for uid in unread { expectNotLoaded(try header(uid)) }
            await queue.stop()
        }
    }

    @Test("A tap says at once that it can't be loaded; Retry asks the server, and a good answer brings the text and ends the mark")
    @MainActor
    func retry() async throws {
        try await withWorld("retry") { w in
            UnusualStructureReadTests.deliver([Self.email(2, Case(words: .latin1))], w)
            try await w.foregroundSync()
            func row() throws -> MessageHeader {
                try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "2" })
            }
            func columns() throws -> [String: DatabaseValue] {
                let id = try row().id
                let found = try w.pool.read { try Row.fetchOne($0, sql: "SELECT * FROM messageHeader WHERE id = ?", arguments: [id]) }
                return Dictionary(uniqueKeysWithValues: try #require(found).map { ($0.0, $0.1) })
            }
            func read(retry: Bool, asks: Int, _ which: String) async throws {
                let start = w.server.recordedCommands().count
                do {
                    try await AccountManager.shared.fetchBody(for: try row(), replaceExistingBody: retry)
                    Issue.record("\(which): it has no text")
                } catch { #expect(BodyFetchRefusal.endsPolling(error), "\(which): the open email doesn't go on asking: \(error)") }
                #expect(UnusualStructureReadTests.headerReads(since: start, w).count == asks, "\(which)")
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
                expectNotLoaded(try row())
            }
            let forms = IMAPProvider.bodyReadForms.count
            try await read(retry: false, asks: forms, "first tap")
            try await read(retry: false, asks: 0, "second tap")
            try await read(retry: true, asks: forms, "Retry")

            let id = try row().id
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET isFlagged = 1, summaryBlurb = 'A summary.', actionTag = 'reply' WHERE id = ?", arguments: [id])
            }
            let before = try columns()
            w.server.setMessages(w.server.messages(in: Shared.path).map { $0.uid == 2 ? Self.email(2, Case(words: .ascii)) : $0 }, in: Shared.path)
            try await AccountManager.shared.fetchBody(for: try row(), replaceExistingBody: true)
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            let page = try await w.pool.read { db in try MessageBody.fetchOne(db, key: id)?.htmlContent }
            #expect(page?.contains("Own words.") == true)
            #expect(try row().bodyComplete && !row().bodyMetadataOversized)
            let after = try columns()
            let changed = Set(before.keys.filter { before[$0] != after[$0] })
            #expect(changed.isSubset(of: ["bodyComplete", "bodyMetadataOversized", "snippet", "htmlCachedAt", "chatExtrasJSON"]), "\(changed.sorted())")
        }
    }

    enum NoAnswer: String, CaseIterable, Sendable { case missing, onlyFlags, lostConnection }

    @Test("Without a complete answer it gets no mark, read alone by a queue or by a tap", arguments: [MissingPartReadTests.Reader.newMail, .olderMail, nil], NoAnswer.allCases)
    @MainActor
    func noMark(_ reader: MissingPartReadTests.Reader?, _ cause: NoAnswer) async throws {
        try await withWorld("no-mark-\(reader?.rawValue ?? "tap")-\(cause.rawValue)") { w in
            UnusualStructureReadTests.deliver([Self.email(2, Case(words: .latin1))], w)
            try await w.foregroundSync()
            let email = try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "2" })
            switch cause {
            case .missing: w.server.suppressFetchRecord(in: Shared.path, uids: [2])
            case .onlyFlags: w.server.suppressFetchRecord(in: Shared.path, uids: [2], flagsInstead: true)
            case .lostConnection: w.server.killConnectionOnEveryCommand(containing: "BODYSTRUCTURE")
            }
            let start = w.server.recordedCommands().count
            if let reader {
                let queue = Queue(reader)
                await queue.enqueue([email])
                for _ in 1...300 where await queue.hasDownloadsLeft() { try await Task.sleep(for: .milliseconds(50)) }
                await queue.stop()
            } else {
                try? await AccountManager.shared.fetchBody(for: email, replaceExistingBody: true)
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            }
            #expect(!UnusualStructureReadTests.headerReads(since: start, w).isEmpty, "control: it was asked for")
            // The older mail's queue removes an email that the server no longer shows in any answer.
            let row = try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "2" }
            #expect(row?.bodyMetadataOversized != true && row?.bodyEmptyConfirmed != true)
        }
    }

    @Test("The list's preview asks for it once, however often the list is read again")
    @MainActor
    func preview() async throws {
        try await withWorld("preview") { w in
            UnusualStructureReadTests.deliver([Self.email(2, Case(words: .latin1))], w)
            try await w.foregroundSync()
            func row() throws -> MessageHeader {
                try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "2" })
            }
            let id = try row().id, start = w.server.recordedCommands().count
            let list = InboxViewModel(folders: [try w.folder()])
            for _ in 1...3 {
                await list.reloadMessages()
                let failed = await list.runSnippetBatchForTesting([id])
                #expect(failed.contains(id), "no preview")
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            }
            #expect(UnusualStructureReadTests.headerReads(since: start, w).count == IMAPProvider.bodyReadForms.count)
            expectNotLoaded(try row())
        }
    }

    @Test("The assistant is told that the text couldn't be loaded")
    @MainActor
    func assistant() async throws {
        try await delivered("assistant", Self.email(2, Case(words: .latin1))) { w, row, _ in
            let translator = MockChatIdTranslator()
            await translator.seed(row.id, as: 7)
            let answer = try await EmailReadTool(context: ToolContext(db: w.pool, translator: translator, loadBody: ToolContext.loadBody))
                .execute(arguments: ["unique_id": .int(7)], invocation: CardAnswerSink(accept: nil).invocation)
            #expect(answer.contains("(this email's text could not be loaded)"), "\(answer)")
        }
    }

    @Test("Flags changed while a text is read, of that email or another, leave the text as it is", arguments: [2, 3], [false, true])
    @MainActor
    func flagsBesideTheAnswer(_ changed: Int, afterAnswers: Bool) async throws {
        try await Shared.withWorld("description-flags-\(changed)-\(afterAnswers)", server: [1, 3], local: [1]) { w in
            UnusualStructureReadTests.deliver([Self.email(2, Case(words: .ascii))], w)
            let start = w.server.recordedCommands().count
            w.server.injectUnsolicitedFetch(in: Shared.path, uid: changed, flags: ["\\Seen"], afterAnswers: afterAnswers)
            let read = try await w.provider.fetchMessagesBatch(ids: ["2", "3"], folder: Shared.path)
            #expect(read.keys.sorted() == ["2", "3"] && read["3"]?.partsUnread == false && read["2"]?.textBody?.contains("Own words.") == true && read["2"]?.partsUnread == false)
            w.server.injectUnsolicitedFetch(in: Shared.path, uid: changed, flags: ["\\Seen"], afterAnswers: afterAnswers)
            let opened = try await w.provider.fetchMessage(id: "2", folder: Shared.path)
            #expect(opened.textBody?.contains("Own words.") == true)
            #expect(UnusualStructureReadTests.headerReads(since: start, w).count == 2, "each is asked for once")
        }
    }
}
