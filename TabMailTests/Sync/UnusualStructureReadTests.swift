/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A header or body read whose answer the client's parser does not take is asked
/// again in a smaller form (#1008): without the envelope, whose fields the raw
/// header section gives, then, for headers, without the body structure too.
@Suite("A group is read again in a smaller form", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct UnusualStructureReadTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias World = IMAPMissingByUIDTests.World

    enum Form: String, CaseIterable, Sendable {
        /// Read as before, with no second request.
        case ordinary, longestOrdinary
        /// Read without the envelope.
        case secondForm, secondFormName
        /// Read without the envelope and the structure.
        case thirdForm
        /// Read in no form.
        case noForm

        static let smaller: [Form] = [.secondForm, .secondFormName, .thirdForm]
        /// How many times a group holding it is asked for.
        var requests: Int {
            switch self {
            case .ordinary, .longestOrdinary: 1
            case .secondForm, .secondFormName: 2
            case .thirdForm, .noForm: 3
            }
        }
    }

    static func literal(_ text: String) -> String { "{\(text.utf8.count)}\r\n\(text)" }

    /// `from`: the message's own From line. `padding`: bytes of extra header.
    static func message(_ uid: Int, _ form: Form, from: String = "From: Sender <sender@example.com>", padding: Int = 0) -> FakeIMAPServer.Message {
        let base = Shared.message(uid)
        let filler = String(repeating: "X-Filler: \(String(repeating: "f", count: 60))\r\n", count: padding / 72)
        let text = String(decoding: base.raw, as: UTF8.self)
            .replacingOccurrences(of: "From: Sender <sender@example.com>\r\n", with: "\(from)\r\n\(filler)")
        let made = FakeIMAPServer.makeMessage(uid: uid, rfc822Text: text)
        func envelope(subject: String, name: String) -> String {
            let sender = "((\(name) NIL \"sender\" \"example.com\"))"
            let to = "((\"Receiver\" NIL \"receiver\" \"example.com\"))"
            return "(\"\(made.date)\" \(subject) \(sender) \(sender) \(sender) \(to) NIL NIL NIL \"\(made.messageID)\")"
        }
        var structure = made.customBodystructure
        var custom: String?
        switch form {
        case .ordinary: break
        case .longestOrdinary: custom = envelope(subject: literal(String(repeating: "s", count: 4_096)), name: "\"Sender\"")
        case .secondForm: custom = envelope(subject: literal(String(repeating: "s", count: 4_097)), name: "\"Sender\"")
        case .secondFormName: custom = envelope(subject: "\"subject\"", name: literal("Sen\u{0}der"))
        case .thirdForm, .noForm: structure = "NIL"
        }
        return FakeIMAPServer.Message(
            uid: made.uid, raw: made.raw, subject: made.subject, from: made.from, to: made.to, date: made.date,
            internalDate: form == .noForm ? "no date" : made.internalDate, messageID: made.messageID,
            contentType: made.contentType, charset: made.charset, body: made.body, headerData: made.headerData,
            customBodystructure: structure, partBodies: made.partBodies, customEnvelope: custom)
    }

    static func deliver(_ messages: [FakeIMAPServer.Message], to path: String = Shared.path, _ w: World) {
        w.server.setMessages(w.server.messages(in: path) + messages, in: path)
    }

    static func rows(_ path: String, _ w: World) throws -> [MessageHeader] {
        let folderId = "\(w.accountId):\(path)"
        return try w.pool.read { db in try MessageHeader.filter(Column("folderId") == folderId).fetchAll(db) }
    }

    static func uids(_ path: String, _ w: World) throws -> [Int] { try rows(path, w).compactMap { Int($0.messageId) }.sorted() }

    /// The header reads sent since `start`, by the form they asked for.
    static func headerReads(since start: Int, _ w: World) -> [String] {
        w.server.recordedCommands().dropFirst(start).filter { $0.contains("BODY.PEEK[HEADER") }
    }

    /// Every message of the group is read once, whichever form it took.
    static func expectAll(_ messages: [MessageHeaderInfo], _ uids: [Int], _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(messages.compactMap { Int($0.messageId) }.sorted() == uids, "\(label)", sourceLocation: sourceLocation)
        for message in messages {
            #expect(message.rfc822MessageId?.contains("missing-by-uid-\(message.messageId)@example.com") == true, "\(label): UID \(message.messageId) keeps its identity", sourceLocation: sourceLocation)
            #expect(message.fromAddress == "sender@example.com", "\(label): UID \(message.messageId) keeps its sender", sourceLocation: sourceLocation)
        }
    }

    // MARK: - Syncs

    @Test("The change read stores the whole group", arguments: Form.allCases.filter { $0 != .noForm })
    @MainActor
    func changeRead(_ form: Form) async throws {
        let held = Array(1...60), arriving = Array(61...66)
        try await Shared.withWorld("smaller-change-\(form.rawValue)", server: held, local: held, tracked: true) { w in
            Self.deliver([Self.message(61, form)] + arriving.dropFirst().map { Shared.message($0) }, w)
            let start = w.server.recordedCommands().count
            try await w.foregroundSync()
            try w.expectHeldExactly(held + arriving, form.rawValue)
            try w.expectIdentityAndEpoch(Shared.epoch, form.rawValue)
            #expect(Self.headerReads(since: start, w).filter { $0.contains("61") }.count == form.requests)
            #expect(try w.folder().changeCursor.flatMap { IMAPChangeCursor.decode($0) }?.failingSince == nil)
            // The next arrival is read in the full form again, in one request.
            Self.deliver([Shared.message(67)], w)
            let next = w.server.recordedCommands().count
            try await w.foregroundSync()
            try w.expectHeldExactly(held + arriving + [67], "\(form.rawValue), next")
            let reads = Self.headerReads(since: next, w).filter { $0.contains("67") }
            #expect(reads.count == 1 && reads.allSatisfy { $0.contains("ENVELOPE") && $0.contains("BODYSTRUCTURE") })
        }
    }

    @Test("A folder read in a smaller form leaves the next folder its full form")
    @MainActor
    func formIsPerFolder() async throws {
        let held = Array(1...10)
        try await Shared.withWorld("smaller-per-folder", server: held, local: held, tracked: true) { w in
            Self.deliver([Self.message(11, .thirdForm)], w)
            Self.deliver([Shared.message(1), Shared.message(2)], to: "INBOX", w)
            try await w.foregroundSync()
            #expect(try Self.uids(Shared.path, w) == held + [11])
            #expect(try Self.uids("INBOX", w) == [1, 2])
            Self.deliver([Self.message(12, .thirdForm)], w)
            Self.deliver([Self.message(3, .thirdForm), Shared.message(4)], to: "INBOX", w)
            let start = w.server.recordedCommands().count
            try await w.foregroundSync()
            #expect(try Self.uids(Shared.path, w) == held + [11, 12])
            #expect(try Self.uids("INBOX", w) == [1, 2, 3, 4])
            #expect(Self.headerReads(since: start, w).count == 2 * Form.thirdForm.requests, "each folder starts from the full form")
        }
    }

    @Test("A group read in no form is asked for once per form, and its folder keeps its place")
    @MainActor
    func noFormIsTaken() async throws {
        let held = Array(1...10)
        try await Shared.withWorld("smaller-none", server: held, local: held, tracked: true) { w in
            let before = try #require(try w.folder().changeCursor.flatMap { IMAPChangeCursor.decode($0) })
            Self.deliver([Self.message(11, .noForm)], w)
            Self.deliver([Shared.message(1)], to: "INBOX", w)
            let start = w.server.recordedCommands().count
            await AccountManager.shared.clearRecentlyCompletedForTesting()
            _ = try? await w.engine.performChangePass(account: try w.account(), provider: w.provider)
            #expect(Self.headerReads(since: start, w).filter { $0.contains("11") }.count == Form.noForm.requests)
            let after = try #require(try w.folder().changeCursor.flatMap { IMAPChangeCursor.decode($0) })
            #expect(after.uidNext == before.uidNext && after.highestModSeq == before.highestModSeq, "the bookmark does not pass the group")
            #expect(after.failingSince != nil)
            try w.expectHeldExactly(held, "no form")
        }
    }

    @Test("The Inbox stores the whole group, from its first listing and from its change read", arguments: Form.smaller)
    @MainActor
    func inbox(_ form: Form) async throws {
        try await Shared.withWorld("smaller-inbox-\(form.rawValue)", server: [1], local: [1]) { w in
            Self.deliver([Shared.message(1), Self.message(2, form), Shared.message(3)], to: "INBOX", w)
            try await w.makeFullSyncDue()
            try await w.foregroundSync()
            #expect(try Self.uids("INBOX", w) == [1, 2, 3], "the listing")
            Self.deliver([Self.message(4, form), Shared.message(5)], to: "INBOX", w)
            try await w.foregroundSync()
            #expect(try Self.uids("INBOX", w) == [1, 2, 3, 4, 5], "the change read")
        }
    }

    @Test("The older-mail check stores the whole group", arguments: Form.smaller)
    @MainActor
    func olderMailCheck(_ form: Form) async throws {
        let server = Array(1...20)
        try await Shared.withWorld("smaller-check-\(form.rawValue)", server: server, local: server) { w in
            try await w.dropLocal([7, 8, 9])
            w.server.setMessages(server.map { $0 == 8 ? Self.message(8, form) : Shared.message($0) }, in: Shared.path)
            try await w.markOwed()
            try await w.workerRun()
            try w.expectHeldExactly(server, form.rawValue)
        }
    }

    @Test("The older-mail walk stores the whole group and completes the folder", arguments: Form.smaller)
    @MainActor
    func olderMailWalk(_ form: Form) async throws {
        let server = Array(1...20)
        try await Shared.withWorld("smaller-walk-\(form.rawValue)", server: server, local: Array(11...20), olderMailCursor: 10) { w in
            try await w.dropLocal(Array(1...10))
            w.server.setMessages(server.map { $0 == 5 ? Self.message(5, form) : Shared.message($0) }, in: Shared.path)
            _ = await w.engine.runBackfillWalk(account: try w.account(), deadline: Date().addingTimeInterval(SyncConfig.catchUpSliceSeconds))
            try w.expectHeldExactly(server, form.rawValue)
            #expect(try w.folder().backfillComplete)
        }
    }

    /// Together the headers of the fifty are larger than the client's buffer, which
    /// bounds one unfinished line, never a whole answer: their size alone asks nothing
    /// twice. Only the smaller forms ask for them whole.
    @Test("Fifty messages with 100 KB headers are read within the change read's time, and asked for once per form needed",
          arguments: [Form.ordinary] + Form.smaller)
    @MainActor
    func largeGroup(_ form: Form) async throws {
        let held = Array(1...10), large = Array(11...60), behind = Array(61...66)
        try await Shared.withWorld("smaller-large-\(form.rawValue)", server: held, local: held, tracked: true) { w in
            #expect(large.count * 100_000 > IMAPFetchMapping.responseBufferLimit, "setup: the whole headers are larger than the client's buffer")
            Self.deliver(large.map { Self.message($0, form, padding: 100_000) } + behind.map { Shared.message($0) }, w)
            let commands = w.server.recordedCommands().count
            let start = Date()
            try await w.foregroundSync()
            let seconds = Date().timeIntervalSince(start)
            try w.expectHeldExactly(held + large + behind, form.rawValue)
            #expect(seconds < SyncConfig.changeReadBudgetSeconds, "\(seconds) s")
            #expect(Self.headerReads(since: commands, w).count == form.requests)
        }
    }

    @Test("A folder after one read in no form is asked for once, in the full form")
    @MainActor
    func fullFormAfterAFailedFolder() async throws {
        let held = Array(1...10)
        try await Shared.withWorld("smaller-after-failed", server: held, local: held, tracked: true) { w in
            Self.deliver([Shared.message(1)], to: "INBOX", w)
            try await w.foregroundSync()
            #expect(try Self.uids("INBOX", w) == [1], "setup: the Inbox has its bookmark")
            Self.deliver([Self.message(2, .noForm)], to: "INBOX", w)
            Self.deliver([Shared.message(11)], w)
            let start = w.server.recordedCommands().count
            await AccountManager.shared.clearRecentlyCompletedForTesting()
            _ = try? await w.engine.performChangePass(account: try w.account(), provider: w.provider)
            try w.expectHeldExactly(held + [11], "the folder after")
            let reads = w.server.recordedCommandsWithMailbox().dropFirst(start).filter { $0.command.contains("BODY.PEEK[HEADER") }
            #expect(reads.filter { $0.mailbox == "INBOX" }.count == Form.noForm.requests, "setup: the Inbox is read first, in every form")
            let after = reads.filter { $0.mailbox == Shared.path }.map(\.command)
            #expect(after.count == 1 && after.allSatisfy { $0.contains("ENVELOPE") && $0.contains("BODYSTRUCTURE") }, "\(after)")
        }
    }

    /// A message with a file, so its structure sets the row's attachment mark.
    static func messageWithFile(_ uid: Int, _ form: Form) -> FakeIMAPServer.Message {
        let made = message(uid, form)
        let structure = "((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" 6 1)"
            + "(\"APPLICATION\" \"PDF\" (\"NAME\" \"report.pdf\") NIL NIL \"BASE64\" 8 NIL (\"ATTACHMENT\" (\"FILENAME\" \"report.pdf\")) NIL) \"MIXED\")"
        return FakeIMAPServer.Message(
            uid: made.uid, raw: made.raw, subject: made.subject, from: made.from, to: made.to, date: made.date,
            internalDate: made.internalDate, messageID: made.messageID, contentType: made.contentType, charset: made.charset,
            body: made.body, headerData: made.headerData,
            customBodystructure: form == .thirdForm ? made.customBodystructure : structure,
            partBodies: made.partBodies, customEnvelope: made.customEnvelope)
    }

    @Test("Each form keeps the server's marks, and the attachment mark while the structure is read",
          arguments: [Form.ordinary, .secondForm, .thirdForm])
    @MainActor
    func marks(_ form: Form) async throws {
        let held = Array(1...10)
        try await Shared.withWorld("smaller-marks-\(form.rawValue)", server: held, local: held, tracked: true) { w in
            for (uid, flags) in [(11, ["\\Seen", "\\Flagged"]), (12, []), (13, ["\\Deleted"])] as [(Int, Set<String>)] {
                w.server.setFlags(flags, in: Shared.path, uid: uid)
            }
            Self.deliver([Self.messageWithFile(11, form), Shared.message(12), Shared.message(13)], w)
            try await w.foregroundSync()
            try w.expectHeldExactly(held + [11, 12], "\(form.rawValue): the message marked deleted is not stored")
            let stored = try Self.rows(Shared.path, w)
            let marked = try #require(stored.first { $0.messageId == "11" })
            let plain = try #require(stored.first { $0.messageId == "12" })
            #expect(marked.isRead && marked.isFlagged)
            #expect(!plain.isRead && !plain.isFlagged && !plain.hasAttachments)
            #expect(marked.hasAttachments == (form != .thirdForm))
        }
    }

    // MARK: - Reads the user starts

    @Test("Scrolling and server search return the whole group", arguments: Form.smaller)
    @MainActor
    func scrollAndSearch(_ form: Form) async throws {
        try await Shared.withWorld("smaller-scroll-\(form.rawValue)", server: [1], local: [1]) { w in
            // Dates days apart: one date window holds all three.
            Self.deliver([Self.message(2, form), Shared.message(3)], w)
            let older = try await w.provider.fetchOlderMessagesWithObservedEpoch(folder: Shared.path, before: Date(), limit: 50)
            Self.expectAll(older.messages, [1, 2, 3], "scroll")
            #expect(older.observedEpoch == UInt32(Shared.epoch))
            let found = try await w.provider.search(
                query: "missing", folder: Shared.path, after: Date().addingTimeInterval(-1_000 * 86_400))
            Self.expectAll(found, [1, 2, 3], "search")
        }
    }

    // MARK: - Text

    @Test("A text download gets the group's texts, and opening the message shows its own", arguments: [Form.secondForm, .secondFormName])
    @MainActor
    func text(_ form: Form) async throws {
        try await Shared.withWorld("smaller-text-\(form.rawValue)", server: [1], local: [1]) { w in
            Self.deliver([Self.message(2, form), Shared.message(3)], w)
            let texts = try await w.provider.fetchMessagesBatch(ids: ["1", "2", "3"], folder: Shared.path)
            #expect(texts.keys.sorted() == ["1", "2", "3"])
            #expect(texts.values.allSatisfy { $0.textBody?.contains("body") == true })
            let opened = try await w.provider.fetchMessage(id: "2", folder: Shared.path)
            #expect(opened.textBody?.contains("body") == true)
            #expect(opened.header.fromAddress == "sender@example.com")
        }
    }

    @Test("A text download that no form answers says the structure is unreadable, after one request per form")
    @MainActor
    func textWithoutStructure() async throws {
        try await Shared.withWorld("smaller-text-none", server: [1], local: [1]) { w in
            Self.deliver([Self.message(2, .thirdForm)], w)
            let start = w.server.recordedCommands().count
            await #expect(throws: ProviderStructureUnreadable.self) {
                _ = try await w.provider.fetchMessagesBatch(ids: ["1", "2"], folder: Shared.path)
            }
            #expect(Self.headerReads(since: start, w).count == IMAPProvider.bodyReadForms.count)
            await #expect(throws: ProviderStructureUnreadable.self) {
                _ = try await w.provider.fetchMessage(id: "2", folder: Shared.path)
            }
            // A message whose structure is read is downloaded.
            let alone = try await w.provider.fetchMessagesBatch(ids: ["1"], folder: Shared.path)
            #expect(alone["1"]?.textBody?.contains("body") == true)
        }
    }

    /// Who downloads a message's text.
    enum TextReader: String, CaseIterable, Sendable { case newMail, olderMail, opening, preview }

    @Test("A text whose structure is read in no form is set aside by every reader; the texts asked for with it are stored", arguments: TextReader.allCases)
    @MainActor
    func textSetAside(_ reader: TextReader) async throws {
        try await Shared.withWorld("smaller-aside-\(reader.rawValue)", server: [1], local: [1]) { w in
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 0.8) }
            defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
            Self.deliver([Self.message(2, .thirdForm), Shared.message(3)], w)
            try await w.foregroundSync()
            let stored = try Self.rows(Shared.path, w)
            let aside = try #require(stored.first { $0.messageId == "2" })
            let beside = try #require(stored.first { $0.messageId == "3" })
            func row(_ id: String) throws -> MessageHeader? { try w.pool.read { db in try MessageHeader.fetchOne(db, key: id) } }
            /// Both rows have the state the queue leaves them in, or the wait is over.
            @MainActor func settled() async throws {
                let end = Date().addingTimeInterval(30)
                while Date() < end {
                    if try row(aside.id)?.bodyMetadataOversized == true, try row(beside.id)?.bodyComplete == true { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            try await DownloadGateHarness.withNetwork(expensive: false) {
                switch reader {
                case .newMail:
                    let queue = ActiveBodyQueue()
                    await queue.enqueueBatch([aside, beside])
                    try await settled()
                    await queue.cancelAllInFlight()
                case .olderMail:
                    let queue = BackfillBodyQueue()
                    await queue.enqueue([aside, beside].map {
                        BackfillBodyQueue.Item(headerId: $0.id, accountId: $0.accountId, folderPath: $0.folderPath, messageId: $0.messageId, isInInbox: false)
                    })
                    try await settled()
                    await queue.cancelAllInFlight()
                case .opening:
                    try? await AccountManager.shared.fetchBody(for: aside)
                case .preview:
                    let model = InboxViewModel(folders: [try w.folder()])
                    _ = await model.runSnippetBatchForTesting([aside.id])
                    await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
                    // Not asked for again by the next reload.
                    let start = w.server.recordedCommands().count
                    _ = await InboxViewModel(folders: [try w.folder()]).runSnippetBatchForTesting([aside.id])
                    #expect(Self.headerReads(since: start, w).isEmpty)
                }
            }
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            let after = try #require(try row(aside.id))
            #expect(after.bodyMetadataOversized, "set aside")
            #expect(!after.bodyComplete && !after.bodyEmptyConfirmed, "and never recorded as read or empty")
            if reader == .newMail || reader == .olderMail {
                let other = try #require(try row(beside.id))
                #expect(other.bodyComplete && !other.bodyMetadataOversized, "the other text is stored")
            }
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        }
    }

    @Test("The unreadable-structure error names its cause and no content; other errors are not taken for it")
    func errorIsNarrow() {
        struct PayloadTooLargeError: Error {}
        #expect(ProviderStructureUnreadable.refusedByParser(PayloadTooLargeError()))
        #expect(!ProviderStructureUnreadable.refusedByParser(CancellationError()))
        #expect(!ProviderStructureUnreadable.refusedByParser(TimeoutError(duration: 1)))
        let description = String(describing: ProviderStructureUnreadable(underlying: NSError(
            domain: "IMAPDecoderError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Private subject"])))
        #expect(!description.contains("Private subject"))
        // Wrapped, both still take their connection out of use, and only the decoder's counts as a lost one.
        struct IMAPDecoderError: Error {}
        let tooLarge = ProviderStructureUnreadable(underlying: PayloadTooLargeError())
        let undecodable = ProviderStructureUnreadable(underlying: IMAPDecoderError())
        #expect(IMAPProvider.pooledConnectionUnusable(after: tooLarge))
        #expect(IMAPProvider.pooledConnectionUnusable(after: undecodable))
        #expect(!SyncEngine.isConnectionError(tooLarge))
        #expect(SyncEngine.isConnectionError(undecodable))
    }

    // MARK: - The sender

    /// One From line, and the address list a server's envelope gives for it.
    static let senders: [(line: String, envelope: String)] = [
        ("From: A <a@example.com>", "((\"A\" NIL \"a\" \"example.com\"))"),
        ("From: a@example.com", "((NIL NIL \"a\" \"example.com\"))"),
        ("From: A <a@example.com>, B <b@example.com>", "((\"A\" NIL \"a\" \"example.com\")(\"B\" NIL \"b\" \"example.com\"))"),
        ("From: =?UTF-8?Q?J=C3=BCrg_M?= <a@example.com>", "((\"=?UTF-8?Q?J=C3=BCrg_M?=\" NIL \"a\" \"example.com\"))"),
        ("From: \"b@example.com\" <a@example.org>", "((\"b@example.com\" NIL \"a\" \"example.org\"))"),
        ("From: a@example.org (b@example.com)", "((\"b@example.com\" NIL \"a\" \"example.org\"))"),
        ("From: Team: A <a@example.com>;", "((NIL NIL \"Team\" NIL)(\"A\" NIL \"a\" \"example.com\")(NIL NIL NIL NIL))"),
        ("From: Undisclosed:;", "((NIL NIL \"Undisclosed\" NIL)(NIL NIL NIL NIL))"),
        ("From: ", "NIL"),
        ("From: A <a@example.com>\r\nFrom: B <b@example.com>", "((\"A\" NIL \"a\" \"example.com\")(\"B\" NIL \"b\" \"example.com\"))"),
    ]

    @Test("The smaller form shows the sender the envelope shows", arguments: senders.indices)
    @MainActor
    func sender(_ index: Int) async throws {
        let (line, addresses) = Self.senders[index]
        try await Shared.withWorld("smaller-sender-\(index)", server: [1], local: [1]) { w in
            let base = Self.message(2, .ordinary, from: line)
            func with(uid: Int, subject: String) -> FakeIMAPServer.Message {
                FakeIMAPServer.Message(
                    uid: uid, raw: base.raw, subject: base.subject, from: base.from, to: base.to, date: base.date,
                    internalDate: base.internalDate, messageID: base.messageID, contentType: base.contentType,
                    charset: base.charset, body: base.body, headerData: base.headerData,
                    customBodystructure: base.customBodystructure, partBodies: base.partBodies,
                    customEnvelope: "(\"\(base.date)\" \(subject) \(addresses) \(addresses) \(addresses) ((\"Receiver\" NIL \"receiver\" \"example.com\")) NIL NIL NIL \"\(base.messageID)\")")
            }
            Self.deliver([with(uid: 2, subject: "\"short\""), with(uid: 3, subject: Self.literal(String(repeating: "s", count: 4_097)))], w)
            func read(_ uid: UInt32) async throws -> MessageHeaderInfo {
                try #require(try await w.provider.fetchMessageHeadersWithObservedEpoch(folder: Shared.path, uids: [uid], batchSize: 1).messages.first)
            }
            let full = try await read(2), smaller = try await read(3)
            #expect(smaller.from == full.from && smaller.fromAddress == full.fromAddress, "\(line)")
            #expect(smaller.replyTo == full.replyTo && smaller.to == full.to && smaller.cc == full.cc, "\(line)")
        }
    }
}
