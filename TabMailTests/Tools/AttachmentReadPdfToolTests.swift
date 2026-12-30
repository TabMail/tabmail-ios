/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
@testable import TabMail

/// Answers each card after `whileShown` ran, and keeps it.
private final class AnsweringSink: AgentUISink {
    typealias Card = AgentToolRouter.ActionConfirmation
    private let accept: Bool
    private let whileShown: (@Sendable () async throws -> Void)?
    @MainActor private(set) var cards: [Card] = []

    init(accept: Bool, whileShown: (@Sendable () async throws -> Void)? = nil) {
        self.accept = accept
        self.whileShown = whileShown
    }

    @MainActor func deliverConfirmation(_ confirmation: Card) {
        cards.append(confirmation)
        Task { @MainActor in
            do { try await whileShown?() } catch { Issue.record(error) }
            confirmation.responseState.responded = true
            confirmation.responseState.accepted = accept
            confirmation.onRespond(accept)
        }
    }
}

private extension AttachmentReadPdfTool {
    /// The call with every card answered by a tap on Open.
    func opened(_ arguments: [String: JSONValue]) async throws -> String {
        try await answered(arguments, by: AnsweringSink(accept: true))
    }

    /// The call with its card answered by `sink`. The card says "Opened" only for a file that was read.
    func answered(_ arguments: [String: JSONValue], by sink: AnsweringSink) async throws -> String {
        let shownBefore = await sink.cards.count
        let result = try await execute(arguments: arguments, invocation: ToolInvocation(uiSink: sink))
        let cards = await sink.cards
        if cards.count > shownBefore, let card = cards.last {
            let object = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            let failure = object?["error"] as? String
            let reason = await card.responseState.failureReason
            #expect((reason == nil) == (failure == nil), "the card says \(reason ?? "Opened"), the tool \(failure ?? "read it")")
        }
        return result
    }
}

@Suite("AttachmentReadPdfTool")
struct AttachmentReadPdfToolTests {

    /// Records which attachment sections were downloaded and serves bytes per section.
    final class FakeServer: Sendable {
        let fetched = Mutex<[String]>([])
        /// The file list each download was given.
        let fetchedAmong = Mutex<[[String]]>([])
        /// The folder of the message row each download was given.
        let fetchedFolders = Mutex<[String]>([])
        let bodyLoads = Mutex(0)
        private let bytes: [String: Data]
        private let failing: Bool

        init(_ bytes: [String: Data] = [:], failing: Bool = false) {
            self.bytes = bytes
            self.failing = failing
        }

        var fetcher: AttachmentReadPdfTool.AttachmentFetcher {
            { [self] header, attachment, files in
                fetched.withLock { $0.append(attachment.section) }
                fetchedAmong.withLock { $0.append(files.map(\.section)) }
                fetchedFolders.withLock { $0.append(header.folderId) }
                if failing { throw ProviderError.notConnected }
                return bytes[attachment.section] ?? Data()
            }
        }
    }

    private struct Fixture {
        let ctx: ToolContext
        let db: DatabaseQueue
        let header: MessageHeader
        let translator: MockChatIdTranslator
    }

    private func pdf(_ section: String, _ name: String, size: Int = 1000, parent: String? = nil) -> AttachmentInfo {
        AttachmentInfo(filename: name, contentType: "application/pdf", section: section, size: size,
                       encoding: "base64", parentEmlSection: parent)
    }

    private func file(_ section: String, _ name: String, type: String) -> AttachmentInfo {
        AttachmentInfo(filename: name, contentType: type, section: section, size: 1000, encoding: "base64")
    }

    private static func insertBody(_ db: DatabaseQueue, headerId: String, attachments: [AttachmentInfo]) throws {
        var body = MessageBody(contentKey: ContentKey(rawValue: headerId), htmlContent: "<p>See attached</p>")
        body.attachmentsJSON = String(data: try JSONEncoder().encode(attachments), encoding: .utf8)
        try db.write { try body.insert($0) }
    }

    /// A message with numeric id 42 whose body lists `attachments` (no body row when nil), in
    /// account `accountId`. The demo account and its inbox exist either way.
    private func makeFixture(
        attachments: [AttachmentInfo]?, accountId: String = "acc1", rfc822MessageId: String? = nil
    ) async throws -> Fixture {
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        try TestDatabase.insertAccount(db, id: DemoSeed.demoAccountId, email: "demo@example.com")
        try TestDatabase.insertFolder(db, accountId: DemoSeed.demoAccountId)
        let header = try TestDatabase.insertMessageHeader(
            db, messageId: "77", subject: "Invoice", folderId: "\(accountId):INBOX", accountId: accountId,
            rfc822MessageId: rfc822MessageId)
        if let attachments {
            try Self.insertBody(db, headerId: header.id, attachments: attachments)
        }
        await translator.seed(header.id, as: 42)
        return Fixture(ctx: ToolContext(db: db, translator: translator), db: db, header: header, translator: translator)
    }

    private func tool(_ fixture: Fixture, _ server: FakeServer,
                      loadBody: AttachmentReadPdfTool.BodyLoader? = nil,
                      limits: PDFTextExtractor.Limits? = nil) -> AttachmentReadPdfTool {
        AttachmentReadPdfTool(
            context: fixture.ctx,
            fetchAttachment: server.fetcher,
            loadBody: loadBody ?? { _ in Issue.record("body should not be loaded") },
            limits: limits)
    }

    private func errorMessage(_ result: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        return try #require(object?["error"] as? String)
    }

    // MARK: - Arguments

    @Test("Missing unique_id is rejected")
    func missingUniqueId() async throws {
        let fixture = try await makeFixture(attachments: [])
        let result = try await tool(fixture, FakeServer()).opened([:])
        #expect(try errorMessage(result) == "invalid or missing unique_id")
    }

    @Test("A numeric unique_id too large for an Int is rejected, not trapped on")
    func hugeNumericId() async throws {
        let fixture = try await makeFixture(attachments: [])
        let reader = tool(fixture, FakeServer())
        for value: JSONValue in [.double(1e20), .double(-1e300), .double(42.5)] {
            let result = try await reader.opened(["unique_id": value])
            #expect(try errorMessage(result) == "invalid or missing unique_id")
        }
    }

    @Test("A unique_id, an integer or a whole-number double, whose message row is gone is not found")
    func headerMissing() async throws {
        let fixture = try await makeFixture(attachments: [])
        let translator = MockChatIdTranslator()
        await translator.seed(7, realId: "acc1:INBOX:missing")
        let ctx = ToolContext(db: fixture.db, translator: translator)
        let reader = AttachmentReadPdfTool(context: ctx, fetchAttachment: FakeServer().fetcher, loadBody: { _ in })
        for value: JSONValue in [.int(7), .double(7)] {
            #expect(try errorMessage(try await reader.opened(["unique_id": value])) == "message not found")
        }
    }

    @Test("Unknown unique_id is not found")
    func unknownId() async throws {
        let fixture = try await makeFixture(attachments: [])
        let result = try await tool(fixture, FakeServer()).opened(["unique_id": .int(999)])
        #expect(try errorMessage(result) == "message not found for the given unique_id")
    }

    @Test("Invalid page arguments are rejected with TB's messages", arguments: [
        (["start_page": JSONValue.int(0)], "start_page must be a whole number of 1 or more"),
        (["start_page": .double(1.5)], "start_page must be a whole number of 1 or more"),
        (["start_page": .string("abc")], "start_page must be a whole number of 1 or more"),
        (["start_page": .bool(true)], "start_page must be a whole number of 1 or more"),
        (["end_page": .int(-2)], "end_page must be a whole number of 1 or more"),
        (["start_page": .int(3), "end_page": .int(2)], "end_page must not be before start_page"),
    ])
    func invalidPages(extra: [String: JSONValue], expected: String) async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf")])
        let server = FakeServer()
        var arguments: [String: JSONValue] = ["unique_id": .int(42)]
        arguments.merge(extra) { _, new in new }
        let result = try await tool(fixture, server).opened(arguments)
        #expect(try errorMessage(result) == expected)
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("Page arguments accept numeric strings and whole doubles")
    func parsePage() {
        #expect(AttachmentReadPdfTool.parsePage(nil) == .absent)
        #expect(AttachmentReadPdfTool.parsePage(.null) == .absent)
        #expect(AttachmentReadPdfTool.parsePage(.string("")) == .absent)
        #expect(AttachmentReadPdfTool.parsePage(.string(" 3 ")) == .page(3))
        #expect(AttachmentReadPdfTool.parsePage(.double(4)) == .page(4))
        #expect(AttachmentReadPdfTool.parsePage(.int(1)) == .page(1))
        #expect(AttachmentReadPdfTool.parsePage(.double(1e300)) == .invalid)
        #expect(AttachmentReadPdfTool.parsePage(.string("2.5")) == .invalid)
    }

    // MARK: - Reading

    @Test("The only PDF is read with TB's output format")
    func readsOnlyPdf() async throws {
        let data = PDFFixtures.make([.text("Total due 120 EUR"), .text("Thank you")])
        let fixture = try await makeFixture(attachments: [file("2", "photo.jpg", type: "image/jpeg"), pdf("3", "invoice.pdf")])
        let server = FakeServer(["3": data])
        let result = try await tool(fixture, server).opened(["unique_id": .int(42)])

        let lines = result.components(separatedBy: "\n")
        try #require(lines.count >= 6)
        #expect(Array(lines[0...4]) == [
            "unique_id: 42", "attachment: invoice.pdf", "total_pages: 2", "pages_read: 1-2", "text:",
        ])
        #expect(lines[5] == "[page 1]")
        #expect(result.contains("Total due 120 EUR"))
        #expect(result.contains("[page 2]"))
        #expect(!result.contains("next_start_page"))
        #expect(!result.contains("note:"))
        #expect(server.fetched.withLock { $0 } == ["3"])
        #expect(server.fetchedAmong.withLock { $0.first?.contains("3") == true && ($0.first?.count ?? 0) > 1 }, "with the email's whole list")
    }

    @Test("A string unique_id and a single-page range read one page")
    func singlePageRange() async throws {
        let data = PDFFixtures.make((1...4).map { .text("Page body \($0)") })
        let fixture = try await makeFixture(attachments: [pdf("2", "report.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened([
            "unique_id": .string("42"), "start_page": .string("2"), "end_page": .int(2),
        ])
        #expect(result.contains("pages_read: 2\n"))
        #expect(result.contains("next_start_page: 3"))
        #expect(result.contains("Page body 2"))
        #expect(!result.contains("Page body 3"))
    }

    @Test("A long PDF is read 20 pages per call and continues from next_start_page")
    func pagesPerCall() async throws {
        let data = PDFFixtures.make((1...23).map { .text("Section \($0)") })
        let fixture = try await makeFixture(attachments: [pdf("2", "long.pdf")])
        let reader = tool(fixture, FakeServer(["2": data]))

        let first = try await reader.opened(["unique_id": .int(42)])
        #expect(first.contains("total_pages: 23"))
        #expect(first.contains("pages_read: 1-20"))
        #expect(first.contains("next_start_page: 21"))

        let rest = try await reader.opened(["unique_id": .int(42), "start_page": .int(21)])
        #expect(rest.contains("pages_read: 21-23"))
        #expect(!rest.contains("next_start_page"))
    }

    @Test("Output limit notes: a stopped call and a cut first page")
    func outputLimitNotes() async throws {
        let data = PDFFixtures.make([.text("Alpha"), .text(String(repeating: "Bravo Charlie ", count: 10))])
        let fixture = try await makeFixture(attachments: [pdf("2", "notes.pdf")])
        let small = PDFTextExtractor.Limits(maxPages: 20, maxOutputChars: 30, timeout: .seconds(20))
        let reader = tool(fixture, FakeServer(["2": data]), limits: small)

        let stopped = try await reader.opened(["unique_id": .int(42)])
        #expect(stopped.contains("pages_read: 1\n"))
        #expect(stopped.contains("next_start_page: 2"))
        #expect(stopped.contains("note: stopped at the per-call text limit; continue with start_page 2"))

        let cut = try await reader.opened(["unique_id": .int(42), "start_page": .int(2)])
        // The cut page is withheld whole and still counts as read, so the model moves on.
        #expect(cut.contains("note: page 2 is longer than one call can return, so its text is not included; it counts as read"))
        #expect(cut.contains("pages_read: 2\n"))
        #expect(cut.hasSuffix("[page 2]\n(this page is too long to read here)"))
        #expect(!cut.contains("Bravo"))
        #expect(!cut.contains("next_start_page"))
    }

    @Test("Image-only pages get the scanned-PDF note and per-page placeholders")
    func imageOnly() async throws {
        let data = PDFFixtures.make([.image, .empty])
        let fixture = try await makeFixture(attachments: [pdf("2", "scan.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened(["unique_id": .int(42)])
        #expect(result.contains("note: none of these pages has any text; the PDF is probably scanned images, and text recognition is not available"))
        #expect(result.contains("[page 1]\n(no text on this page)\n[page 2]\n(no text on this page)"))
    }

    @Test("An unreadable page is shown as such and suppresses the scanned note")
    func unreadablePageFormatting() {
        let result = AttachmentReadPdfTool.format(
            numericId: 7, attachment: pdf("2", "x.pdf"),
            pages: PDFTextExtractor.Pages(
                totalPages: 2, firstPage: 1, lastPage: 2,
                pages: [PDFTextExtractor.Page(page: 1, text: "", unreadable: true, cutFrom: nil),
                        PDFTextExtractor.Page(page: 2, text: "", unreadable: false, cutFrom: nil)],
                cutPage: nil, stoppedAtOutputLimit: false, nextStartPage: nil))
        #expect(result.contains("[page 1]\n(this page could not be read)\n[page 2]\n(no text on this page)"))
        #expect(!result.contains("note:"))
    }

    // MARK: - Choosing the attachment

    @Test("Several PDFs need attachment_name, and the named one is read")
    func severalPdfs() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf"), pdf("3", "b.pdf")])
        let server = FakeServer(["3": PDFFixtures.make([.text("Bravo document")])])
        let reader = tool(fixture, server)

        let ambiguous = try await reader.opened(["unique_id": .int(42)])
        #expect(try errorMessage(ambiguous) == #"this email has several PDF attachments; set attachment_name to one of: "a.pdf", "b.pdf""#)

        let named = try await reader.opened(["unique_id": .int(42), "attachment_name": .string("b.pdf")])
        #expect(named.contains("attachment: b.pdf"))
        #expect(named.contains("Bravo document"))
        #expect(server.fetched.withLock { $0 } == ["3"])
        #expect(server.fetchedAmong.withLock { $0.first?.contains("3") == true && ($0.first?.count ?? 0) > 1 }, "with the email's whole list")
    }

    @Test("The app's own fetch is asked for a file among the email's whole list")
    func fetchesAmongTheWholeList() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("TabMail/Services/AI/Tools/AttachmentReadPdfTool.swift"), encoding: .utf8)
        #expect(source.contains("for: header, section: attachment.section, among: files, encoding: attachment.encoding)"))
    }

    @Test("Attachment choice errors match TB")
    func choiceErrors() {
        let a = pdf("2", "a.pdf"), b = pdf("3", "b.pdf")
        let doc = file("4", "notes.docx", type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
        func message(_ attachments: [AttachmentInfo], _ name: String) -> String? {
            if case .failure(let error) = AttachmentReadPdfTool.chooseAttachment(attachments, requestedName: name) {
                return error.message
            }
            return nil
        }
        #expect(message([a, b], "c.pdf") == #"no attachment named "c.pdf"; PDF attachments on this email: "a.pdf", "b.pdf""#)
        #expect(message([doc], "c.pdf") == #"no attachment named "c.pdf", and this email has no PDF attachments"#)
        #expect(message([a, pdf("5", "a.pdf")], "a.pdf") == #"this email has several attachments named "a.pdf", so this tool cannot tell which one to read"#)
        #expect(message([a, doc], "notes.docx") == #"attachment "notes.docx" is not a PDF"#)
        #expect(message([doc], "") == "this email has no PDF attachments")
        #expect(message([], "") == "this email has no PDF attachments")
    }

    @Test("A PDF is recognised by its content type or its .pdf name")
    func pdfRecognition() {
        #expect(AttachmentReadPdfTool.isPdfAttachment(file("2", "scan", type: "Application/PDF; name=scan")))
        #expect(AttachmentReadPdfTool.isPdfAttachment(file("2", "REPORT.PDF", type: "application/octet-stream")))
        #expect(!AttachmentReadPdfTool.isPdfAttachment(file("2", "pdf.txt", type: "text/plain")))
    }

    @Test("PDFs inside an attached .eml are not offered")
    func nestedPdfIgnored() async throws {
        let fixture = try await makeFixture(attachments: [
            file("2", "forwarded.eml", type: "message/rfc822"), pdf("2.2", "inner.pdf", parent: "2"),
        ])
        let server = FakeServer()
        let result = try await tool(fixture, server).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "this email has no PDF attachments")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("Names with quotes are returned as valid JSON")
    func quotedNameIsValidJson() async throws {
        let fixture = try await makeFixture(attachments: [file("2", #"say "hi".txt"#, type: "text/plain")])
        let result = try await tool(fixture, FakeServer()).opened([
            "unique_id": .int(42), "attachment_name": .string(#"say "hi".txt"#),
        ])
        #expect(try errorMessage(result) == #"attachment "say "hi".txt" is not a PDF"#)
    }

    // MARK: - Size and download

    @Test("A PDF listed above the size limit is refused without downloading")
    func listedTooLarge() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "big.pdf", size: 30 * 1024 * 1024)])
        let server = FakeServer()
        let result = try await tool(fixture, server).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the PDF is too large to read (30.0 MB; the limit is 25.0 MB)")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("Downloaded bytes above the size limit are refused even when the listing was small")
    func downloadedTooLarge() async throws {
        let oversized = Data("%PDF-1.7\n".utf8) + Data(count: AttachmentReadPdfTool.Config.maxFileBytes)
        let fixture = try await makeFixture(attachments: [pdf("2", "big.pdf", size: 10)])
        let result = try await tool(fixture, FakeServer(["2": oversized])).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the PDF is too large to read (25.0 MB; the limit is 25.0 MB)")
    }

    @Test("A file of exactly the size limit is downloaded and parsed, not refused as too large")
    func exactlyAtSizeLimit() async throws {
        let limit = AttachmentReadPdfTool.Config.maxFileBytes
        var exact = Data("%PDF-1.7\n".utf8)
        exact.append(Data(count: limit - exact.count))
        let fixture = try await makeFixture(attachments: [pdf("2", "edge.pdf", size: limit)])
        let server = FakeServer(["2": exact])
        let result = try await tool(fixture, server).opened(["unique_id": .int(42)])
        #expect(server.fetched.withLock { $0 } == ["2"])
        #expect(try errorMessage(result) == "the file is not a readable PDF (it is damaged or not really a PDF)")
    }

    @Test("A failed download is reported")
    func downloadFails() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf")])
        let result = try await tool(fixture, FakeServer(failing: true)).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "could not download the attachment")
    }

    // MARK: - Unreadable files

    @Test("Bytes that are not a PDF are refused before parsing")
    func notAPdf() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "fake.pdf")])
        let result = try await tool(fixture, FakeServer(["2": Data("PK\u{03}\u{04}zip".utf8)])).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the file is not a readable PDF (it is damaged or not really a PDF)")
    }

    @Test("A page pdf.js cannot read is reported as unreadable")
    func unreadablePage() async throws {
        let data = PDFFixtures.document([
            PDFFixtures.object(1, "<< /Type /Catalog /Pages 2 0 R >>"),
            PDFFixtures.object(2, "<< /Type /Pages /Kids [2 0 R] /Count 1 >>"),
        ])
        let fixture = try await makeFixture(attachments: [pdf("2", "loop.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened(["unique_id": .int(42)])
        #expect(result.hasSuffix("text:\n[page 1]\n(this page could not be read)"))
    }

    @Test("Each failed outcome has TB's message, and a failed read is 'could not be read'")
    func outcomeMessages() {
        let cases: [(PDFTextExtractor.Outcome, String)] = [
            (.encrypted, "the PDF is password-protected, so its text cannot be read"),
            (.malformed, "the file is not a readable PDF (it is damaged or not really a PDF)"),
            (.timeout, "reading the PDF took too long and was stopped"),
            (.pastEnd(totalPages: 2), "start_page 5 is past the last page (the PDF has 2 pages)"),
            (.failed, "the PDF could not be read"),
        ]
        for (outcome, expected) in cases {
            #expect(AttachmentReadPdfTool.message(for: outcome, startPage: 5) == expected)
        }
    }

    @Test("A PDF header past the signature window is refused before parsing")
    func headerPastWindow() async throws {
        var data = Data(repeating: UInt8(ascii: "x"), count: AttachmentReadPdfTool.Config.signatureScanBytes)
        data.append(PDFFixtures.make([.text("Hidden behind junk")]))
        let fixture = try await makeFixture(attachments: [pdf("2", "junk.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the file is not a readable PDF (it is damaged or not really a PDF)")
    }

    @Test("A damaged PDF is reported as not readable")
    func damaged() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "broken.pdf")])
        let result = try await tool(fixture, FakeServer(["2": Data("%PDF-1.7\ngarbage\n%%EOF".utf8)])).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the file is not a readable PDF (it is damaged or not really a PDF)")
    }

    @Test("A password-protected PDF is reported")
    func encrypted() async throws {
        let data = PDFFixtures.make([.text("Secret")], userPassword: "user-pass", ownerPassword: "owner-pass")
        let fixture = try await makeFixture(attachments: [pdf("2", "locked.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "the PDF is password-protected, so its text cannot be read")
    }

    @Test("A start page past the end names the page count")
    func pastEnd() async throws {
        let data = PDFFixtures.make([.text("one"), .text("two")])
        let fixture = try await makeFixture(attachments: [pdf("2", "short.pdf")])
        let result = try await tool(fixture, FakeServer(["2": data])).opened(["unique_id": .int(42), "start_page": .int(5)])
        #expect(try errorMessage(result) == "start_page 5 is past the last page (the PDF has 2 pages)")
    }

    @Test("Parsing past the deadline is reported as a timeout")
    func timeout() async throws {
        let data = PDFFixtures.make([.text("one")])
        let fixture = try await makeFixture(attachments: [pdf("2", "slow.pdf")])
        let expired = PDFTextExtractor.Limits(maxPages: 20, maxOutputChars: 100_000, timeout: .zero)
        let result = try await tool(fixture, FakeServer(["2": data]), limits: expired).opened(["unique_id": .int(42)])
        #expect(try errorMessage(result) == "reading the PDF took too long and was stopped")
    }

    // MARK: - The card

    private typealias FileDetail = AgentToolRouter.ActionConfirmation.FileDetail

    private func call(
        _ reader: AttachmentReadPdfTool, _ sink: AnsweringSink, _ extra: [String: JSONValue] = [:]
    ) async throws -> String {
        try await reader.answered(["unique_id": .int(42)].merging(extra) { _, new in new }, by: sink)
    }

    /// The text the assistant gets when the PDF was not opened.
    private func notOpened(_ body: () async throws -> String) async throws -> String {
        do {
            let result = try await body()
            Issue.record("the PDF was read: \(result)")
            return ""
        } catch let declined as ToolDeclinedError {
            let object = try JSONSerialization.jsonObject(with: Data(declined.output.utf8)) as? [String: Any]
            #expect(object?["cancelled"] as? Bool == true)
            return try #require(object?["message"] as? String)
        }
    }

    private static let unread =
        "The user did not open this PDF. It was not downloaded and you have not read it: say so, and state nothing about its contents."

    @Test("Nothing is downloaded before the tap; the card names the file and its size")
    func tapDownloads() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "invoice.pdf", size: 1_200_000)])
        let server = FakeServer(["2": PDFFixtures.make([.text("Total due")])])
        let sink = AnsweringSink(accept: true, whileShown: { #expect(server.fetched.withLock { $0 }.isEmpty) })
        #expect(try await call(tool(fixture, server), sink).contains("Total due"))
        #expect(server.fetched.withLock { $0 } == ["2"])
        let cards = await sink.cards
        try #require(cards.count == 1)
        #expect(cards[0].action == .attachmentOpen)
        #expect(cards[0].files == [FileDetail(
            name: "invoice.pdf", details: [ByteCountFormatter.string(fromByteCount: 1_200_000, countStyle: .file)])])
        #expect(await cards[0].responseState.failureReason == nil)
    }

    @Test("A declined card, or no chat to ask in, downloads nothing and says the PDF was not read", arguments: [true, false])
    func notOpenedIsNotRead(hasChat: Bool) async throws {
        for attachments in [[pdf("2", "a.pdf")], nil] {
            let fixture = try await makeFixture(attachments: attachments)
            let server = FakeServer(["2": PDFFixtures.make([.text("Secret")])])
            let reader = tool(fixture, server)
            let message = try await notOpened {
                if hasChat { return try await call(reader, AnsweringSink(accept: false)) }
                return try await reader.execute(arguments: ["unique_id": .int(42)])
            }
            #expect(message == Self.unread)
            #expect(server.fetched.withLock { $0 }.isEmpty)
        }
    }

    @Test("A stopped request with the card unanswered downloads nothing")
    func stoppedIsNotRead() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf")])
        let server = FakeServer(["2": PDFFixtures.make([.text("Secret")])])
        let reader = tool(fixture, server)
        let shown = AsyncStream<Void>.makeStream()
        // Never answers before the test ends.
        let sink = AnsweringSink(accept: true, whileShown: {
            shown.continuation.yield()
            try? await Task.sleep(for: .seconds(60))
        })
        let request = Task { try await call(reader, sink) }
        for await _ in shown.stream { break }
        request.cancel()
        #expect(try await notOpened { try await request.value } == Self.unread)
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("Every call asks again, and a later one says from which page it reads")
    func everyCallAsks() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "long.pdf", size: 0)])
        let server = FakeServer(["2": PDFFixtures.make((1...23).map { .text("Section \($0)") })])
        let sink = AnsweringSink(accept: true)
        _ = try await call(tool(fixture, server), sink)
        _ = try await call(tool(fixture, server), sink, ["start_page": .int(21)])
        #expect(await sink.cards.map(\.files) == [
            [FileDetail(name: "long.pdf", details: ["Size not known"])],
            [FileDetail(name: "long.pdf", details: ["Size not known", "From page 21"])],
        ])
        #expect(server.fetched.withLock { $0 } == ["2", "2"])
    }

    @Test("What can be refused from the phone's own copy asks nothing")
    func refusedWithoutACard() async throws {
        for (attachments, extra) in [
            ([pdf("2", "big.pdf", size: 30 * 1024 * 1024)], [:]),
            ([pdf("2", "a.pdf"), pdf("3", "b.pdf")], [:]),
            ([pdf("2", "a.pdf")], ["attachment_name": .string("c.pdf")]),
            ([pdf("2", "a.pdf")], ["start_page": .int(0)]),
        ] as [([AttachmentInfo], [String: JSONValue])] {
            let sink = AnsweringSink(accept: true)
            let server = FakeServer()
            _ = try errorMessage(try await call(tool(try await makeFixture(attachments: attachments), server), sink, extra))
            #expect(await sink.cards.isEmpty)
            #expect(server.fetched.withLock { $0 }.isEmpty)
        }
    }

    @Test("When the email's text is gone, one tap covers loading it and the PDF", arguments: ["", "late.pdf"])
    func tapCoversTheText(requestedName: String) async throws {
        let fixture = try await makeFixture(attachments: nil)
        let server = FakeServer(["2": PDFFixtures.make([.text("Loaded later")])])
        let db = fixture.db
        let reader = tool(fixture, server, loadBody: { header in
            server.bodyLoads.withLock { $0 += 1 }
            try Self.insertBody(db, headerId: header.id, attachments: [AttachmentInfo(
                filename: "late.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)])
        })
        let sink = AnsweringSink(accept: true, whileShown: { #expect(server.bodyLoads.withLock { $0 } == 0) })
        #expect(try await call(reader, sink, ["attachment_name": .string(requestedName)]).contains("Loaded later"))
        #expect(server.bodyLoads.withLock { $0 } == 1)
        #expect(await sink.cards.map(\.files) == [
            [FileDetail(name: requestedName.isEmpty ? "PDF attachment" : requestedName, details: ["In \"Invoice\""])],
        ])
    }

    @Test("A tap opens only the file on the card, in the email as it is by then")
    func tapIsForTheFileOnTheCard() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf")])
        let db = fixture.db
        let headerId = fixture.header.id
        let server = FakeServer(["2": PDFFixtures.make([.text("Other")])])
        let replaced = AnsweringSink(accept: true, whileShown: {
            try await db.write { db -> Void in try MessageBody.deleteAll(db) }
            try Self.insertBody(db, headerId: headerId, attachments: [AttachmentInfo(
                filename: "b.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)])
        })
        #expect(try errorMessage(try await call(tool(fixture, server), replaced)) == "the email's attachments changed; try again")
        #expect(server.fetched.withLock { $0 }.isEmpty)
        let gone = AnsweringSink(accept: true, whileShown: {
            try await db.write { db -> Void in try MessageHeader.filter(key: headerId).deleteAll(db) }
        })
        #expect(try errorMessage(try await call(tool(fixture, server), gone)) == "message not found")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    /// A move gives the email's row a new id, and its number follows (`MessageHeaderRekey`).
    @Test("An email moved while the card waits, or while its text loads, is read where it is then", arguments: [true, false])
    func movedAfterTheCardIsShown(whileTheCardWaits: Bool) async throws {
        let attachments = [pdf("2", "a.pdf")]
        let fixture = try await makeFixture(
            attachments: whileTheCardWaits ? attachments : nil, rfc822MessageId: "<invoice@example.com>")
        let db = fixture.db
        let oldId = fixture.header.id
        let translator = fixture.translator
        try TestDatabase.insertFolder(db, name: "Archive", path: "Archive", role: .archive)
        let move: @Sendable () async throws -> Void = {
            _ = try await db.write { db in try MessageHeader.deleteOne(db, key: oldId) }
            let moved = try TestDatabase.insertMessageHeader(
                db, messageId: "9", subject: "Invoice", folderId: "acc1:Archive", folderPath: "Archive", isInInbox: false,
                rfc822MessageId: "<invoice@example.com>")
            #expect(moved.id != oldId, "control: the row has a new id")
            try Self.insertBody(db, headerId: moved.id, attachments: attachments)
            await translator.seed(moved.id, as: 42)
        }
        let server = FakeServer(["2": PDFFixtures.make([.text("Moved")])])
        let reader = whileTheCardWaits ? tool(fixture, server) : tool(fixture, server, loadBody: { _ in try await move() })
        let sink = AnsweringSink(accept: true, whileShown: whileTheCardWaits ? move : nil)
        #expect(try await call(reader, sink).contains("Moved"))
        #expect(server.fetchedFolders.withLock { $0 } == ["acc1:Archive"])
    }

    /// Clearing the chat history starts the numbers again at 1, also while a card waits.
    @Test("A tap opens nothing when the number names another email by then",
          arguments: [TakenOver.waitingWithTheList, .waitingWithoutTheList, .loading], [OtherEmail.otherMessageId, .noMessageId, .otherAccount])
    func numberGivenToAnotherEmail(when: TakenOver, other: OtherEmail) async throws {
        let attachments = [pdf("2", "invoice.pdf")]
        let fixture = try await makeFixture(
            attachments: when == .waitingWithTheList ? attachments : nil,
            rfc822MessageId: other == .noMessageId ? nil : "<invoice@example.com>")
        let db = fixture.db
        let translator = fixture.translator
        try TestDatabase.insertAccount(db, id: "acc2", email: "second@example.com")
        try TestDatabase.insertFolder(db, accountId: "acc2")
        let accountId = other == .otherAccount ? "acc2" : "acc1"
        let messageId: String? = switch other {
        case .otherMessageId: "<statement@example.com>"
        case .noMessageId: nil
        case .otherAccount: "<invoice@example.com>"
        }
        let takeOver: @Sendable () async throws -> Void = {
            let header = try TestDatabase.insertMessageHeader(
                db, messageId: "78", subject: "Statement", folderId: "\(accountId):INBOX", accountId: accountId,
                rfc822MessageId: messageId)
            try Self.insertBody(db, headerId: header.id, attachments: attachments)
            await translator.seed(header.id, as: 42)
        }
        let server = FakeServer(["2": PDFFixtures.make([.text("Another email's file")])])
        let reader = tool(fixture, server, loadBody: { _ in
            server.bodyLoads.withLock { $0 += 1 }
            try await takeOver()
        })
        let sink = AnsweringSink(accept: true, whileShown: when == .loading ? nil : takeOver)
        #expect(try errorMessage(try await call(reader, sink)) == "message not found")
        #expect(server.fetched.withLock { $0 }.isEmpty)
        #expect(server.bodyLoads.withLock { $0 } == (when == .loading ? 1 : 0))
    }

    enum TakenOver { case waitingWithTheList, waitingWithoutTheList, loading }
    enum OtherEmail { case otherMessageId, noMessageId, otherAccount }

    /// The server gave the address to another email (a new UIDVALIDITY); neither has a Message-ID.
    @Test("A tap opens nothing when the row holds another email by then")
    func addressGivenToAnotherEmail() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "invoice.pdf")])
        let db = fixture.db
        let headerId = fixture.header.id
        let setEpoch: @Sendable (Int) async throws -> Void = { epoch in
            try await db.write { db in
                try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = ? WHERE id = ?", arguments: [epoch, headerId])
            }
        }
        try await setEpoch(5)
        let server = FakeServer(["2": PDFFixtures.make([.text("Another email's file")])])
        let sink = AnsweringSink(accept: true, whileShown: { try await setEpoch(6) })
        #expect(try errorMessage(try await call(tool(fixture, server), sink)) == "message not found")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("The card says why an opened file could not be read")
    func cardShowsTheFailure() async throws {
        let fixture = try await makeFixture(attachments: [pdf("2", "a.pdf")])
        let sink = AnsweringSink(accept: true)
        _ = try await call(tool(fixture, FakeServer(failing: true)), sink)
        _ = try await call(tool(fixture, FakeServer(["2": Data("zip".utf8)])), sink)
        var reasons: [String?] = []
        for card in await sink.cards { reasons.append(await card.responseState.failureReason) }
        #expect(reasons == ["Could not download the attachment.",
                            "The file is not a readable PDF (it is damaged or not really a PDF)."])
    }

    @Test("A name or subject cannot add lines to the card or turn its text around")
    func cardTextIsOneLine() {
        let sly = "a\n\u{202E}fdp.exe\r\nSize: 1 KB.pdf"
        let named = AttachmentReadPdfTool.cardFile(pdf("2", sly), requestedName: "", subject: "", startPage: 1)
        let unlisted = AttachmentReadPdfTool.cardFile(nil, requestedName: "", subject: sly, startPage: 1)
        for text in [named.name] + unlisted.details {
            #expect(!text.unicodeScalars.contains { $0.properties.isBidiControl || $0.properties.generalCategory == .control })
        }
    }

    @Test("The sender's file names in a failure add no lines to the card, and the assistant gets them as they are")
    func failureOnTheCardIsOneLine() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let db = fixture.db
        let sly = "a\n\u{202E}fdp.pdf"
        let files = [pdf("2", sly), pdf("3", "b.pdf")]
        let sink = AnsweringSink(accept: true)
        let result = try await call(tool(fixture, FakeServer(), loadBody: { header in
            try Self.insertBody(db, headerId: header.id, attachments: files)
        }), sink)
        #expect(try errorMessage(result).contains(sly))
        let card = try #require(await sink.cards.first)
        let reason = try #require(await card.responseState.failureReason)
        #expect(reason.contains("b.pdf"), "control: the card names the files")
        #expect(!reason.unicodeScalars.contains { $0.properties.isBidiControl || $0.properties.generalCategory == .control })
    }

    // MARK: - Evicted body

    @Test("An evicted body is loaded through the body funnel, then the PDF is read")
    func evictedBodyIsLoaded() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let server = FakeServer(["2": PDFFixtures.make([.text("Loaded later")])])
        let db = fixture.db
        let reader = tool(fixture, server, loadBody: { header in
            server.bodyLoads.withLock { $0 += 1 }
            try Self.insertBody(db, headerId: header.id, attachments: [AttachmentInfo(
                filename: "late.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)])
        })
        let result = try await reader.opened(["unique_id": .int(42)])
        #expect(server.bodyLoads.withLock { $0 } == 1)
        #expect(result.contains("attachment: late.pdf"))
        #expect(result.contains("Loaded later"))
    }

    @Test("The download uses the message row as it is after the body loads")
    func downloadUsesRereadRow() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let db = fixture.db
        try TestDatabase.insertFolder(db, name: "Archive", path: "Archive", role: .archive)
        let server = FakeServer(["2": PDFFixtures.make([.text("Moved")])])
        let reader = tool(fixture, server, loadBody: { header in
            try Self.insertBody(db, headerId: header.id, attachments: [AttachmentInfo(
                filename: "moved.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)])
            try await db.write { db in
                try db.execute(sql: "UPDATE messageHeader SET folderId = 'acc1:Archive', folderPath = 'Archive' WHERE id = ?",
                               arguments: [header.id])
            }
        })
        #expect(try await reader.opened(["unique_id": .int(42)]).contains("Moved"))
        #expect(server.fetchedFolders.withLock { $0 } == ["acc1:Archive"])
    }

    @Test("A message that disappears while its body loads is not found")
    func headerGoneAfterBodyLoad() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let db = fixture.db
        let server = FakeServer()
        let reader = tool(fixture, server, loadBody: { header in
            try await db.write { db -> Void in try MessageHeader.filter(key: header.id).deleteAll(db) }
        })
        #expect(try errorMessage(try await reader.opened(["unique_id": .int(42)])) == "message not found")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    // MARK: - Demo boundary

    @Test("A demo message is not read outside demo mode")
    func demoMessageRefused() async throws {
        #expect(!DemoModeStore.isDemoActive)
        let server = FakeServer(["2": PDFFixtures.make([.text("Demo text")])])
        let demo = try await makeFixture(attachments: [pdf("2", "demo.pdf")], accountId: DemoSeed.demoAccountId)
        let sink = AnsweringSink(accept: true)
        #expect(try errorMessage(try await call(tool(demo, server), sink)) == "message not found")
        #expect(await sink.cards.isEmpty, "no card names a demo email")
        #expect(server.fetched.withLock { $0 }.isEmpty)

        let real = try await makeFixture(attachments: [pdf("2", "real.pdf")])
        #expect(try await tool(real, server).opened(["unique_id": .int(42)]).contains("Demo text"))
    }

    @Test("A message that becomes a demo row while its body loads is not read")
    func demoAfterBodyLoad() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let db = fixture.db
        let server = FakeServer(["2": PDFFixtures.make([.text("Demo text")])])
        let reader = tool(fixture, server, loadBody: { header in
            try Self.insertBody(db, headerId: header.id, attachments: [AttachmentInfo(
                filename: "demo.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)])
            try await db.write { db in
                try db.execute(sql: "UPDATE messageHeader SET accountId = ?, folderId = ? WHERE id = ?",
                               arguments: [DemoSeed.demoAccountId, "\(DemoSeed.demoAccountId):INBOX", header.id])
            }
        })
        #expect(try errorMessage(try await reader.opened(["unique_id": .int(42)])) == "message not found")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    @Test("A body that cannot be loaded means the attachments cannot be listed")
    func bodyLoadFails() async throws {
        let fixture = try await makeFixture(attachments: nil)
        let server = FakeServer()
        let failing = tool(fixture, server, loadBody: { _ in throw ProviderError.notConnected })
        #expect(try errorMessage(try await failing.opened(["unique_id": .int(42)])) == "could not list the email's attachments")

        let silent = tool(fixture, server, loadBody: { _ in })
        #expect(try errorMessage(try await silent.opened(["unique_id": .int(42)])) == "could not list the email's attachments")
        #expect(server.fetched.withLock { $0 }.isEmpty)
    }

    // MARK: - Registration

    @Test("The tool is registered with an activity label")
    func registered() {
        #expect(ToolRegistry.makeDefaultTools().contains { $0.name == "attachment_read_pdf" })
        #expect(ToolRegistry.activityLabel(for: "attachment_read_pdf") == "Reading PDF")
    }

    /// The backend offers `attachment_read_pdf` only to clients whose `X-Client-Version` is
    /// 1.9.0 or later (`common/attachment_read_pdf-v1.9.0.json`). That header is the protocol
    /// version, not the marketing version.
    @Test("The app advertises a protocol version that is offered the tool")
    func advertisesToolVersion() throws {
        let parts = BackendClient.clientVersion.split(separator: ".").map { Int($0) ?? 0 }
        try #require(parts.count == 3)
        #expect(parts.lexicographicallyPrecedes([1, 9, 0]) == false)
    }
}
