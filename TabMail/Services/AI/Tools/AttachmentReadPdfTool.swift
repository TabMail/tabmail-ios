/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Client-side `attachment_read_pdf` tool matching TB addon's `attachment_read_pdf.js`:
/// returns the text of a PDF attachment, a page range per call.
///
/// Every call asks first: a card names the file, and only the user's tap on Open downloads it
/// (ADR-IOS-127). The PDF is then downloaded through `AccountManager.fetchAttachment` (the same guarded path the
/// attachment preview uses) and parsed on the device by `PDFTextExtractor` (bundled pdf.js). The bytes and the text live
/// only for this call: nothing is cached or written to `BodyAssetStore` (ADR-004).
struct AttachmentReadPdfTool: AgentTool, Sendable {
    let name = "attachment_read_pdf"

    enum Config {
        static let maxFileBytes = 25 * 1024 * 1024
        static let maxPagesPerCall = 20
        /// Bounds the text handed to the model's context window per call; the reader continues
        /// with next_start_page. UTF-16 units, like TB.
        static let maxOutputChars = 100_000
        static let parseTimeout: Duration = .seconds(20)
        /// How far into the file the "%PDF-" header may sit (readers tolerate leading junk).
        static let signatureScanBytes = 1024
        /// How long past `parseTimeout` `PDFTextHost` waits for its page to answer before it
        /// releases the web view anyway. pdf.js normally stops itself at the deadline.
        static let hostTeardownGrace: Duration = .seconds(5)
    }

    /// The email, the file to fetch and the email's file list it was chosen from.
    typealias AttachmentFetcher = @Sendable (MessageHeader, AttachmentInfo, [AttachmentInfo]) async throws -> Data
    typealias BodyLoader = @Sendable (MessageHeader) async throws -> Void

    private let ctx: ToolContext
    private let fetchAttachment: AttachmentFetcher
    private let loadBody: BodyLoader
    private let limits: PDFTextExtractor.Limits

    init(
        context: ToolContext? = nil,
        fetchAttachment: AttachmentFetcher? = nil,
        loadBody: BodyLoader? = nil,
        limits: PDFTextExtractor.Limits? = nil
    ) {
        self.ctx = context ?? ToolContext()
        self.fetchAttachment = fetchAttachment ?? { header, attachment, files in
            try await AccountManager.shared.fetchAttachment(
                for: header, section: attachment.section, among: files, encoding: attachment.encoding)
        }
        self.loadBody = loadBody ?? { header in
            try await AccountManager.shared.fetchBody(for: header)
        }
        self.limits = limits ?? PDFTextExtractor.Limits(
            maxPages: Config.maxPagesPerCall,
            maxOutputChars: Config.maxOutputChars,
            timeout: Config.parseTimeout)
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        let numericId: Int
        if let n = arguments["unique_id"]?.wholeNumber {
            numericId = n
        } else if case .string(let s) = arguments["unique_id"], let n = Int(s) {
            numericId = n
        } else {
            return Self.error("invalid or missing unique_id")
        }

        let startPage: Int
        switch Self.parsePage(arguments["start_page"]) {
        case .absent: startPage = 1
        case .page(let n): startPage = n
        case .invalid: return Self.error("start_page must be a whole number of 1 or more")
        }
        let endPage: Int?
        switch Self.parsePage(arguments["end_page"]) {
        case .absent: endPage = nil
        case .page(let n): endPage = n
        case .invalid: return Self.error("end_page must be a whole number of 1 or more")
        }
        if let endPage, endPage < startPage {
            return Self.error("end_page must not be before start_page")
        }
        let requestedName: String
        if case .string(let s) = arguments["attachment_name"] { requestedName = s } else { requestedName = "" }

        guard let realId = await ctx.translator.toRealId(numericId) else {
            BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] Failed to resolve numeric id \(numericId)")
            return Self.error("message not found for the given unique_id")
        }
        guard let asked = try await readHeader(realId) else {
            BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] MessageHeader not found for realId=\(realId.prefix(30))")
            return Self.error("message not found")
        }
        // Demo boundary (ADR-IOS-038): never read across the demo/real line.
        guard DemoToolGuard.headerAccessible(asked) else {
            BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] Blocked cross-boundary access to \(realId.prefix(30))")
            return Self.error("message not found")
        }

        // What can be refused without the network is refused before the card. The attachment list
        // lives on the MessageBody row, an evictable cache: when it is gone, the card names the
        // email instead, and the tap covers loading its text too.
        var listed: AttachmentInfo?
        if let body = try await readBody(realId) {
            switch Self.choose(from: body, requestedName: requestedName) {
            case .failure(let failure): return Self.error(failure.message)
            case .success(let chosen): listed = chosen
            }
        }
        let (confirmed, cardState) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            action: .attachmentOpen,
            files: [Self.cardFile(listed, requestedName: requestedName, subject: asked.subject, startPage: startPage)],
            via: invocation.uiSink)
        guard confirmed else {
            BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] Not opened for \(realId.prefix(30))")
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": "The user did not open this PDF. It was not downloaded and you have not read it: say so, and state nothing about its contents.",
            ] as [String: Any]))
        }
        /// The card says why the file it shows as opened could not be read.
        func failed(_ message: String) async -> String {
            await MainActor.run { cardState.failureReason = Self.cardReason(message) }
            return Self.error(message)
        }

        // The card can wait for hours, so the rows are read again.
        guard var header = try await currentHeader(numericId, asked: asked) else {
            return await failed("message not found")
        }
        var body = try await readBody(header.id)
        if body == nil {
            do {
                try await loadBody(header)
            } catch {
                BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] Body load failed for \(realId.prefix(30)): \(DebugModeManager.escapedForLogLine(String(describing: error)))")
                return await failed("could not list the email's attachments")
            }
            guard let reread = try await currentHeader(numericId, asked: asked) else {
                return await failed("message not found")
            }
            header = reread
            body = try await readBody(header.id)
        }
        guard let body else {
            return await failed("could not list the email's attachments")
        }
        let attachment: AttachmentInfo
        switch Self.choose(from: body, requestedName: requestedName) {
        case .failure(let failure): return await failed(failure.message)
        case .success(let chosen): attachment = chosen
        }
        // The tap was for the file on the card.
        if let listed, listed.filename != attachment.filename {
            return await failed("the email's attachments changed; try again")
        }

        let data: Data
        do {
            data = try await fetchAttachment(header, attachment, body.attachments)
        } catch {
            BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] Download failed for \(realId.prefix(30)) section=\(DebugModeManager.escapedForLogLine(attachment.section)): \(DebugModeManager.escapedForLogLine(String(describing: error)))")
            return await failed("could not download the attachment")
        }
        // The listed size is only advisory (0 when not known); the downloaded bytes are the authority.
        if data.count > Config.maxFileBytes {
            return await failed(Self.tooLarge(data.count))
        }
        guard PDFTextExtractor.hasPdfSignature(data, scanBytes: Config.signatureScanBytes) else {
            return await failed("the file is not a readable PDF (it is damaged or not really a PDF)")
        }

        let outcome = await PDFTextExtractor.extract(
            data: data, startPage: startPage, endPage: endPage, limits: limits)
        BackgroundSyncLogger.logDebug("[AttachmentReadPdfTool] realId=\(realId.prefix(30)) section=\(DebugModeManager.escapedForLogLine(attachment.section)) bytes=\(data.count) outcome=\(Self.outcomeName(outcome))")

        if case .ok(let pages) = outcome {
            return Self.format(numericId: numericId, attachment: attachment, pages: pages)
        }
        return await failed(Self.message(for: outcome, startPage: startPage))
    }

    /// The row of the email the card named, as it is now. A move gives the row a new id, which the
    /// number follows. While the card waits the number can also stop standing for an email (the chat
    /// history is cleared, its folder is reset); and the tap was for the email the card named, no other.
    private func currentHeader(_ numericId: Int, asked: MessageHeader) async throws -> MessageHeader? {
        guard let realId = await ctx.translator.toRealId(numericId), let header = try await readHeader(realId),
              Self.isSameEmail(asked, header), DemoToolGuard.headerAccessible(header) else { return nil }
        return header
    }

    /// By Message-ID. An email without one is the same only while its row keeps its id.
    private static func isSameEmail(_ asked: MessageHeader, _ now: MessageHeader) -> Bool {
        guard asked.accountId == now.accountId else { return false }
        let expected = ExpectedMessageIdentity(header: asked)
        if case .rfc822 = expected?.witness { return expected?.matches(now) == true }
        return asked.id == now.id && expected?.matches(now) != false
    }

    private func readHeader(_ realId: String) async throws -> MessageHeader? {
        try await ctx.db.read { db in try MessageHeader.fetchOne(db, key: realId) }
    }

    private func readBody(_ realId: String) async throws -> MessageBody? {
        try await ctx.db.read { db in try MessageBody.fetchOne(db, key: realId) }
    }

    // MARK: - Helpers (internal for tests)

    /// The PDF to read among the attachments the attachment list shows: parts inside an attached
    /// .eml belong to that message.
    private static func choose(from body: MessageBody, requestedName: String) -> Result<AttachmentInfo, ChoiceError> {
        let attachments = body.attachments.filter { $0.parentEmlSection == nil }
        return chooseAttachment(attachments, requestedName: requestedName).flatMap { chosen in
            chosen.size > Config.maxFileBytes ? .failure(ChoiceError(message: tooLarge(chosen.size))) : .success(chosen)
        }
    }

    /// What the card shows: the file's name and size. A later call for the same file says from
    /// which page it reads on. `listed` is nil when the email's text, and with it the list, is gone.
    static func cardFile(
        _ listed: AttachmentInfo?, requestedName: String, subject: String, startPage: Int
    ) -> AgentToolRouter.ActionConfirmation.FileDetail {
        let name = CalendarToolHelpers.cardLine(listed?.filename ?? requestedName)
        var details: [String] = []
        if let listed {
            // 0: the server did not say, or the body was cached before IMAP sizes were kept.
            details.append(listed.size > 0
                ? ByteCountFormatter.string(fromByteCount: Int64(listed.size), countStyle: .file) : "Size not known")
        } else {
            details.append("In \"\(CalendarToolHelpers.cardLine(subject))\"")
        }
        if startPage > 1 { details.append("From page \(startPage)") }
        return .init(name: name.isEmpty ? "PDF attachment" : name, details: details)
    }

    /// An error as the card shows it: a sentence on one line, since it may name the sender's files.
    private static func cardReason(_ message: String) -> String {
        CalendarToolHelpers.cardLine(message.prefix(1).uppercased() + message.dropFirst() + ".")
    }

    static func isPdfAttachment(_ attachment: AttachmentInfo) -> Bool {
        let type = attachment.contentType.lowercased()
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return type == "application/pdf" || attachment.filename.lowercased().hasSuffix(".pdf")
    }

    enum PageArgument: Equatable {
        case absent
        case page(Int)
        case invalid
    }

    /// Absent (missing, null or "") or a whole number of 1 or more; a numeric string counts, as
    /// in TB.
    static func parsePage(_ value: JSONValue?) -> PageArgument {
        let number: Double
        switch value {
        case .none, .null: return .absent
        case .string(let s) where s.isEmpty: return .absent
        case .int(let n): return n >= 1 ? .page(n) : .invalid
        case .double(let d): number = d
        case .string(let s):
            guard let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .invalid }
            number = d
        default: return .invalid
        }
        guard number >= 1, number <= Double(Int32.max), number.rounded() == number else { return .invalid }
        return .page(Int(number))
    }

    private static func quoteNames(_ attachments: [AttachmentInfo]) -> String {
        attachments.map { "\"\($0.filename)\"" }.joined(separator: ", ")
    }

    struct ChoiceError: Error, Equatable { let message: String }

    static func chooseAttachment(_ attachments: [AttachmentInfo], requestedName: String) -> Result<AttachmentInfo, ChoiceError> {
        let pdfs = attachments.filter(isPdfAttachment)
        if !requestedName.isEmpty {
            let named = attachments.filter { $0.filename == requestedName }
            if named.isEmpty {
                return .failure(ChoiceError(message: pdfs.isEmpty
                    ? "no attachment named \"\(requestedName)\", and this email has no PDF attachments"
                    : "no attachment named \"\(requestedName)\"; PDF attachments on this email: \(quoteNames(pdfs))"))
            }
            if named.count > 1 {
                return .failure(ChoiceError(message: "this email has several attachments named \"\(requestedName)\", so this tool cannot tell which one to read"))
            }
            if !isPdfAttachment(named[0]) {
                return .failure(ChoiceError(message: "attachment \"\(requestedName)\" is not a PDF"))
            }
            return .success(named[0])
        }
        if pdfs.isEmpty { return .failure(ChoiceError(message: "this email has no PDF attachments")) }
        if pdfs.count > 1 {
            return .failure(ChoiceError(message: "this email has several PDF attachments; set attachment_name to one of: \(quoteNames(pdfs))"))
        }
        return .success(pdfs[0])
    }

    private static func tooLarge(_ bytes: Int) -> String {
        "the PDF is too large to read (\(megabytes(bytes)); the limit is \(megabytes(Config.maxFileBytes)))"
    }

    private static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1f MB", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / (1024 * 1024))
    }

    static func format(numericId: Int, attachment: AttachmentInfo, pages result: PDFTextExtractor.Pages) -> String {
        var lines: [String] = []
        lines.append("unique_id: \(numericId)")
        lines.append("attachment: \(attachment.filename)")
        lines.append("total_pages: \(result.totalPages)")
        lines.append("pages_read: \(result.firstPage == result.lastPage ? "\(result.firstPage)" : "\(result.firstPage)-\(result.lastPage)")")
        if let next = result.nextStartPage { lines.append("next_start_page: \(next)") }

        var notes: [String] = []
        if let cutPage = result.cutPage {
            notes.append("page \(cutPage) is longer than one call can return, so its text is not included; it counts as read")
        }
        if result.stoppedAtOutputLimit, let next = result.nextStartPage {
            notes.append("stopped at the per-call text limit; continue with start_page \(next)")
        }
        if result.pages.allSatisfy({ $0.text.isEmpty && !$0.unreadable }) {
            notes.append("none of these pages has any text; the PDF is probably scanned images, and text recognition is not available")
        }
        for note in notes { lines.append("note: \(note)") }

        lines.append("text:")
        for page in result.pages {
            lines.append("[page \(page.page)]")
            if page.unreadable { lines.append("(this page could not be read)") }
            // A page the extractor cut is withheld whole: a cut can split a value or leave its cue behind.
            else if page.cutFrom != nil { lines.append("(this page is too long to read here)") }
            else { lines.append(page.text.isEmpty ? "(no text on this page)" : page.text) }
        }
        return lines.joined(separator: "\n")
    }

    /// The error text for an outcome other than `.ok`, as TB words it.
    static func message(for outcome: PDFTextExtractor.Outcome, startPage: Int) -> String {
        switch outcome {
        case .encrypted: return "the PDF is password-protected, so its text cannot be read"
        case .malformed: return "the file is not a readable PDF (it is damaged or not really a PDF)"
        case .timeout: return "reading the PDF took too long and was stopped"
        case .pastEnd(let totalPages): return "start_page \(startPage) is past the last page (the PDF has \(totalPages) pages)"
        case .ok, .failed: return "the PDF could not be read"
        }
    }

    private static func outcomeName(_ outcome: PDFTextExtractor.Outcome) -> String {
        switch outcome {
        case .ok: return "ok"
        case .encrypted: return "encrypted"
        case .malformed: return "malformed"
        case .failed: return "failed"
        case .timeout: return "timeout"
        case .pastEnd: return "past_end"
        }
    }

    private static func error(_ message: String) -> String {
        ToolJSON.string(from: ["error": message])
    }
}
