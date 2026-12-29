/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The connection is lost in the middle of a read: some parts arrived, the rest did not. An email whose own plain text is
/// among the rest is read again, twice at most, before it is stored without it.
@Suite("An email whose text was cut off by a lost connection", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct CutReadTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias World = IMAPMissingByUIDTests.World

    /// The two queues that download texts.
    enum Reader: String, CaseIterable, Sendable { case newMail, olderMail }

    private struct Queue {
        let enqueue: ([MessageHeader]) async -> Void
        let stop: () async -> Void

        init(_ reader: Reader) {
            switch reader {
            case .newMail:
                let queue = ActiveBodyQueue()
                enqueue = { await queue.enqueueBatch($0) }
                stop = { await queue.cancelAllInFlight(); await queue.awaitDurableWritesForTesting() }
            case .olderMail:
                let queue = BackfillBodyQueue()
                enqueue = { headers in
                    await queue.enqueue(headers.map {
                        BackfillBodyQueue.Item(
                            headerId: $0.id, accountId: $0.accountId, folderPath: $0.folderPath, messageId: $0.messageId, isInInbox: false)
                    })
                }
                stop = { await queue.cancelAllInFlight(); await queue.awaitDurableWritesForTesting() }
            }
        }
    }

    /// One part of email 2.
    struct Part: Sendable {
        let type: String, content: String, fileName: String?
        static func text(_ words: String) -> Part { Part(type: "text/plain", content: words, fileName: nil) }
        static let page = Part(type: "text/html", content: "<p>Page words</p>", fileName: nil)
        static let emptyPage = Part(type: "text/html", content: "<html><body><br></body></html>", fileName: nil)
        static let file = Part(type: "application/pdf", content: "file", fileName: "report.pdf")
        static let textFile = Part(type: "text/plain", content: "notes", fileName: "notes.txt")

        var structure: String {
            let kind = type.uppercased().split(separator: "/").map { "\"\($0)\"" }.joined(separator: " ")
            let name = fileName.map { "(\"NAME\" \"\($0)\")" } ?? "(\"CHARSET\" \"UTF-8\")"
            let lines = type.hasPrefix("text/") ? " 1" : ""
            let disposition = fileName.map { " NIL (\"ATTACHMENT\" (\"FILENAME\" \"\($0)\")) NIL" } ?? ""
            return "(\(kind) \(name) NIL NIL \"7BIT\" \(content.utf8.count)\(lines)\(disposition))"
        }
        var raw: String {
            let disposition = fileName.map { "Content-Disposition: attachment; filename=\($0)\r\n" } ?? ""
            return "--b\r\nContent-Type: \(type)\r\n\(disposition)\r\n\(content)\r\n"
        }
    }

    /// Email 2, whose connection is lost at its last part.
    enum Shape: String, CaseIterable, Sendable {
        case fileThenText, twoTexts, emptyPageFileThenText
        var parts: [Part] {
            switch self {
            case .fileThenText: [.file, .text("Last words")]
            case .twoTexts: [.text("First words"), .text("Last words")]
            case .emptyPageFileThenText: [.emptyPage, .file, .text("Last words")]
            }
        }
        var words: [String] { self == .twoTexts ? ["First words", "Last words"] : ["Last words"] }
    }

    private static func email(_ parts: [Part]) -> FakeIMAPServer.Message {
        let top = "From: sender@example.com\r\nTo: receiver@example.com\r\nSubject: cut\r\nMessage-ID: <cut-2@example.com>\r\n"
            + "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n"
        return FakeIMAPServer.makeMultipartMessage(
            uid: 2, subject: "cut", from: "sender@example.com", to: "receiver@example.com",
            date: "Mon, 05 Oct 2020 12:00:00 +0000", internalDate: "05-Oct-2020 12:00:00 +0000", messageID: "<cut-2@example.com>",
            rawHeader: top, fullMessage: Data((top + parts.map(\.raw).joined() + "--b--\r\n").utf8),
            bodystructure: "(" + parts.map(\.structure).joined() + " \"MIXED\")",
            partBodies: Dictionary(uniqueKeysWithValues: parts.enumerated().map { ("\($0.offset + 1)", Data($0.element.content.utf8)) }))
    }

    /// Email 2 is made of `parts`; 3 to 12 are ordinary emails.
    @MainActor
    private func world(_ name: String, _ parts: [Part], _ body: @MainActor (World) async throws -> Void) async throws {
        try await Shared.withWorld("cut-\(name)", server: [1], local: [1]) { w in
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 0.8) }
            defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
            UnusualStructureReadTests.deliver([Self.email(parts)] + (3...12).map { Shared.message($0) }, w)
            var failure: (any Error)?
            do {
                try await w.foregroundSync()
                try await DownloadGateHarness.withNetwork(expensive: false) { try await body(w) }
            } catch { failure = error }
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
            if let failure { throw failure }
        }
    }

    @MainActor
    private func header(_ uid: Int, _ w: World) throws -> MessageHeader {
        try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "\(uid)" }, "UID \(uid)")
    }

    @MainActor
    private func search(_ w: World) async throws -> String {
        try await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: header(2, w).id)) ?? ""
    }

    @MainActor
    private func page(_ w: World) async throws -> String {
        let id = try header(2, w).id
        return try await w.pool.read { db in try MessageBody.fetchOne(db, key: id)?.htmlContent } ?? ""
    }

    private func asked(_ uid: Int, _ part: Int, _ w: World) -> Int {
        w.server.recordedCommands().filter { $0.uppercased().contains("FETCH \(uid) (BODY.PEEK[\(part)]") }.count
    }

    /// Gives `uids` to the queue, again every five seconds as syncs do, until all are recorded as read or 40 seconds are over.
    @MainActor
    private func read(_ uids: [Int], _ queue: Queue, _ w: World) async throws {
        for attempt in 0..<200 {
            if attempt.isMultiple(of: 25) { await queue.enqueue(try uids.map { try header($0, w) }) }
            if try uids.allSatisfy({ try header($0, w).bodyComplete }) { return }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// The connection is lost at `part` of email 2, `times` times in a row.
    private func cut(at part: Int, times: Int, _ w: World) {
        for _ in 1...times { w.server.killConnectionOnNextCommand(containing: "FETCH 2 (BODY.PEEK[\(part)]") }
    }

    @Test("Lost once or twice: the next read stores the text, shown and found", arguments: Reader.allCases, Shape.allCases)
    @MainActor
    func nextReadStoresTheText(reader: Reader, shape: Shape) async throws {
        for times in 1...2 {
            try await world("next-\(reader.rawValue)-\(shape.rawValue)-\(times)", shape.parts) { w in
                let last = shape.parts.count
                cut(at: last, times: times, w)
                let queue = Queue(reader)
                try await read([2], queue, w)
                await queue.stop()
                let row = try header(2, w), page = try await page(w), search = try await search(w)
                #expect(row.bodyComplete)
                #expect(row.emptyFetchCount == times)
                #expect(asked(2, last, w) == times + 1)
                for words in shape.words {
                    #expect(page.contains(words))
                    #expect(search.contains(words))
                }
                #expect(!search.contains("[attachment]"))
            }
        }
    }

    @Test("What did arrive with the same read is stored at once", arguments: Reader.allCases)
    @MainActor
    func arrivedOnesStored(reader: Reader) async throws {
        try await world("others-\(reader.rawValue)", [.text("First words"), .file]) { w in
            // One part does not arrive; everything else in the read does.
            w.server.failNextCommand(containing: "FETCH 2 (BODY.PEEK[1]")
            let queue = Queue(reader)
            try await read(Array(2...12), queue, w)
            await queue.stop()
            #expect(try await page(w).contains("First words"))
            #expect(asked(2, 1, w) == 2)
            for uid in 3...12 {
                #expect(try header(uid, w).bodyComplete, "UID \(uid)")
                #expect(asked(uid, 1, w) == 1, "UID \(uid)")
            }
        }
    }

    /// The answer to part 1 is held until the whole read is sent, so the server ends the connection with requests unread.
    /// Four times, because a connection that ends without the app being told does not hang every time.
    @Test("Lost with other emails still asked for: the next read brings them all", arguments: Reader.allCases)
    @MainActor
    func lostWithRequestsUnread(reader: Reader) async throws {
        for run in 1...4 {
            try await world("unread-\(reader.rawValue)-\(run)", Shape.fileThenText.parts) { w in
                w.server.stallNextCommand(containing: "FETCH 2 (BODY.PEEK[1]", seconds: 0.3)
                cut(at: 2, times: 1, w)
                let queue = Queue(reader)
                try await read(Array(2...12), queue, w)
                await queue.stop()
                #expect(w.server.consumedInjectedFailureCount() == 1)
                let missing = try (2...12).filter { try !header($0, w).bodyComplete }
                try #require(missing.isEmpty, "run \(run)")
                #expect(try await page(w).contains("Last words"))
            }
        }
    }

    @Test("Lost three times: the third read ends the asking, and what arrived is stored", arguments: Reader.allCases, Shape.allCases)
    @MainActor
    func thirdReadEndsTheAsking(reader: Reader, shape: Shape) async throws {
        try await world("thrice-\(reader.rawValue)-\(shape.rawValue)", shape.parts) { w in
            let last = shape.parts.count
            cut(at: last, times: 6, w)
            let queue = Queue(reader)
            try await read([2], queue, w)
            // Time for a fourth request, which must not come.
            try await Task.sleep(for: .seconds(2))
            await queue.stop()
            let row = try header(2, w), search = try await search(w)
            #expect(row.bodyComplete)
            #expect(!row.bodyEmptyConfirmed)
            #expect(row.emptyFetchCount == 2)
            #expect(asked(2, last, w) == 3)
            #expect(search.contains(shape == .twoTexts ? "First words" : "[attachment]"))
        }
    }

    @Test("A text that arrived empty is not read again", arguments: Reader.allCases)
    @MainActor
    func emptyTextIsStored(reader: Reader) async throws {
        try await world("empty-\(reader.rawValue)", [.text(""), .file]) { w in
            let queue = Queue(reader)
            try await read([2], queue, w)
            await queue.stop()
            #expect(try header(2, w).bodyComplete)
            #expect(try header(2, w).emptyFetchCount == 0)
            #expect(asked(2, 1, w) == 1)
        }
    }

    /// Email 2 has its own text or page; its last part doesn't arrive.
    enum Kept: String, CaseIterable, Sendable {
        case page, text, textBesideAnEmptyPage
        var parts: [Part] {
            switch self {
            case .page: [.page, .text("First words")]
            case .text: [.text("First words"), .textFile]
            case .textBesideAnEmptyPage: [.text("First words"), .emptyPage, .textFile]
            }
        }
    }

    @Test("An email whose own text or page arrived is stored, whatever else is missing", arguments: Reader.allCases, Kept.allCases)
    @MainActor
    func otherPartMissing(reader: Reader, kept: Kept) async throws {
        try await world("other-\(reader.rawValue)-\(kept.rawValue)", kept.parts) { w in
            cut(at: kept.parts.count, times: 1, w)
            let queue = Queue(reader)
            try await read([2], queue, w)
            await queue.stop()
            let page = try await page(w)
            #expect(try header(2, w).bodyComplete)
            #expect(try header(2, w).emptyFetchCount == 0)
            #expect(page.contains(kept == .page ? "Page words" : "First words"))
            #expect(asked(2, 1, w) == 1)
        }
    }
}
