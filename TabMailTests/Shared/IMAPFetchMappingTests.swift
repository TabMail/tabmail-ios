/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import SwiftMail
@testable import TabMail

/// Regression tests for `IMAPFetchMapping` — the pure helpers the NSE's one-
/// shot IMAP fetch uses to turn SwiftMail's `MessageInfo` / `Message` values
/// into the canonical `NSEMessageMetadata` + `RenderedBody` shape.
///
/// These invariants killed a real user-visible bug on 2026-04-19 (iCloud NSE
/// push produced duplicate inbox entries with a garbled "w3" snippet and a
/// blank recipient). Each scenario below encodes one invariant of that fix.
@Suite("IMAPFetchMapping")
struct IMAPFetchMappingTests {

    // MARK: - Helpers

    private func makeInfo(
        uid: Int? = nil,
        sequence: Int = 1,
        messageID: String? = nil,
        subject: String = "Test"
    ) -> MessageInfo {
        MessageInfo(
            sequenceNumber: SequenceNumber(UInt32(sequence)),
            uid: uid.map { UID(UInt32($0)) },
            subject: subject,
            from: "sender@example.com",
            to: ["recipient@example.com"],
            date: Date(timeIntervalSince1970: 1_710_000_000),
            messageId: messageID.flatMap { MessageID($0) }
        )
    }

    private func makeMessage(
        uid: Int? = nil,
        messageID: String? = nil,
        parts: [MessagePart]
    ) -> Message {
        Message(header: makeInfo(uid: uid, messageID: messageID), parts: parts)
    }

    private func htmlPart(_ html: String) -> MessagePart {
        MessagePart(
            sectionString: "1",
            contentType: "text/html; charset=utf-8",
            data: html.data(using: .utf8)
        )
    }

    private func textPart(_ text: String) -> MessagePart {
        MessagePart(
            sectionString: "1",
            contentType: "text/plain; charset=utf-8",
            data: text.data(using: .utf8)
        )
    }

    // MARK: - A listed file's size

    /// The length of `count` bytes as base64 mail lines of `line` characters with CRLF breaks.
    private func base64Length(_ count: Int, line: Int) -> Int {
        let characters = (count + 2) / 3 * 4
        return characters + (characters + line - 1) / line * 2
    }

    private func listedSize(_ size: Int?, _ encoding: String?) -> Int {
        IMAPFetchMapping.fileRef(MessagePart(
            sectionString: "2", contentType: "application/pdf", disposition: "attachment", encoding: encoding,
            filename: "a.pdf", size: size), attachedEmails: []).size
    }

    @Test("A base64 file is listed at its size or up to 1% below, never above, whatever its line length",
          arguments: [60, 64, 72, 76])
    func base64Size(line: Int) {
        let limit = AttachmentReadPdfTool.Config.maxFileBytes
        for count in Array(0...400) + Array((limit - 200)...limit) {
            let listed = listedSize(base64Length(count, line: line), "BASE64")
            #expect(listed <= count, "\(count) bytes listed as \(listed)")
            #expect(listed >= count - count / 100 - 6, "\(count) bytes listed as \(listed)")
        }
    }

    @Test("A file sent as it is keeps the server's size; an unknown size or encoding is 0")
    func otherSizes() {
        for encoding in [nil, "7BIT", "8bit", "binary"] { #expect(listedSize(5_000, encoding) == 5_000) }
        #expect(listedSize(5_000, "quoted-printable") == 0)
        #expect(listedSize(nil, "base64") == 0)
        #expect(listedSize(.max, "base64") > AttachmentReadPdfTool.Config.maxFileBytes, "an absurd size does not trap")
    }

    // MARK: - hasTopLevelHTMLBodyPart (batch dropped-html-part guard)

    @Test("hasTopLevelHTMLBodyPart: true for a top-level text/html part")
    func hasTopLevelHTMLPart() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "text/html; charset=utf-8"),
        ]
        #expect(IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: false for a plain-text-only message")
    func noHTMLPartForPlainOnly() {
        var info = makeInfo()
        info.parts = [MessagePart(sectionString: "1", contentType: "text/plain")]
        #expect(!IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: false when html exists ONLY inside an attached .eml")
    func htmlOnlyNestedInRfc822IsNotTopLevel() {
        // A plain-text message with an attached .eml whose body is HTML. The HTML
        // is nested (section 2.1 under the rfc822 at 2), so it must NOT count as a
        // top-level html body — otherwise we'd wrongly fail the batch for a
        // legitimately-plaintext message that merely carries an HTML attachment.
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "message/rfc822"),
            MessagePart(sectionString: "2.1", contentType: "text/html"),
        ]
        #expect(!IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: true when both top-level AND nested html exist")
    func topLevelHTMLAlongsideNestedEml() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html"),
            MessagePart(sectionString: "2", contentType: "message/rfc822"),
            MessagePart(sectionString: "2.1", contentType: "text/html"),
        ]
        #expect(IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: false for DEEPLY nested html inside an attached .eml")
    func htmlDeeplyNestedInRfc822() {
        // html at 2.1.1 nested under rfc822 at 2.1 (an .eml inside an .eml). Must not
        // count as a top-level body.
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2.1", contentType: "message/rfc822"),
            MessagePart(sectionString: "2.1.1", contentType: "text/html"),
        ]
        #expect(!IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: false with MULTIPLE rfc822 parts, html only nested")
    func htmlNestedAcrossMultipleRfc822() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "message/rfc822"),
            MessagePart(sectionString: "2.1", contentType: "text/html"),
            MessagePart(sectionString: "3", contentType: "message/rfc822"),
            MessagePart(sectionString: "3.1", contentType: "text/html"),
        ]
        #expect(!IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("hasTopLevelHTMLBodyPart: true — section prefix is component-wise, not string")
    func htmlSectionPrefixIsComponentWise() {
        // rfc822 at [1]; html at [12] must NOT be considered nested under [1] (string
        // prefix "1" of "12" would wrongly match — component-wise [1] vs [12] does not).
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "message/rfc822"),
            MessagePart(sectionString: "12", contentType: "text/html"),
        ]
        #expect(IMAPFetchMapping.hasTopLevelHTMLBodyPart(info: info))
    }

    @Test("topLevelHTMLSections returns section ids of top-level html only")
    func topLevelHTMLSectionsList() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "text/html"),
            MessagePart(sectionString: "3", contentType: "message/rfc822"),
            MessagePart(sectionString: "3.1", contentType: "text/html"),  // nested — excluded
        ]
        #expect(IMAPFetchMapping.topLevelHTMLSections(info: info) == ["2"])
    }

    // MARK: - hasDroppedTopLevelHTMLSection (true DROP vs genuinely-empty distinction)

    @Test("hasDroppedTopLevelHTMLSection: TRUE when a top-level html section is ABSENT (dropped)")
    func droppedHtmlSectionAbsent() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "text/html"),
        ]
        // Pipelined fetch returned only section 1 — section 2 (html) was dropped.
        #expect(IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: info, fetchedSections: ["1"]))
    }

    @Test("hasDroppedTopLevelHTMLSection: FALSE when the html section is PRESENT (even if empty)")
    func genuinelyEmptyHtmlNotDropped() {
        // The D1 case: a genuinely-empty top-level text/html part. Its section DID come
        // back (just empty), so it must NOT count as dropped — otherwise the batch would
        // throw + churn this message forever. It should render as plaintext + cache.
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "text/html"),
        ]
        #expect(!IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: info, fetchedSections: ["1", "2"]))
    }

    @Test("hasDroppedTopLevelHTMLSection: TRUE if ANY of multiple top-level html sections is absent")
    func droppedHtmlMultipleTopLevel() {
        // Two top-level text/html parts; one section returned, one dropped → still a drop.
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html"),
            MessagePart(sectionString: "2", contentType: "text/html"),
        ]
        #expect(IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: info, fetchedSections: ["1"]))
        // Both present → not a drop.
        #expect(!IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: info, fetchedSections: ["1", "2"]))
    }

    @Test("hasDroppedTopLevelHTMLSection: FALSE for plain-only and for nested-only html")
    func droppedHtmlNegatives() {
        // Plain-only: no top-level html → never a drop.
        var plain = makeInfo()
        plain.parts = [MessagePart(sectionString: "1", contentType: "text/plain")]
        #expect(!IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: plain, fetchedSections: ["1"]))

        // html only nested inside an attached .eml → not top-level → not a drop even if absent.
        var eml = makeInfo()
        eml.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "message/rfc822"),
            MessagePart(sectionString: "2.1", contentType: "text/html"),
        ]
        #expect(!IMAPFetchMapping.hasDroppedTopLevelHTMLSection(info: eml, fetchedSections: ["1", "2"]))
    }

    // MARK: - isMissingOwnPlainText

    private func isMissingText(_ parts: [MessagePart]) -> Bool {
        IMAPFetchMapping.isMissingOwnPlainText(message: Message(header: makeInfo(), parts: parts))
    }

    @Test("A plain text that did not arrive is missing, also beside a file, another text or an attached page or email")
    func ownPlainTextMissing() {
        let text = MessagePart(sectionString: "1", contentType: "text/plain; charset=utf-8")
        #expect(isMissingText([text]))
        #expect(isMissingText([text, MessagePart(sectionString: "2", contentType: "application/pdf", disposition: "attachment", data: Data("a".utf8))]))
        #expect(isMissingText([MessagePart(sectionString: "1", contentType: "text/plain", data: Data("a".utf8)), MessagePart(sectionString: "2", contentType: "text/plain")]))
        #expect(isMissingText([text, MessagePart(sectionString: "2", contentType: "text/html", disposition: "attachment", data: Data("a".utf8))]))
        #expect(isMissingText([text, MessagePart(sectionString: "2", contentType: "message/rfc822"), MessagePart(sectionString: "2.1", contentType: "text/html")]))
    }

    @Test("Beside a page that arrived, a plain text is missing only when no page has anything to see")
    func ownPlainTextMissingBesideAPage() {
        let text = MessagePart(sectionString: "1", contentType: "text/plain")
        func page(_ html: String, _ section: String = "2") -> MessagePart {
            MessagePart(sectionString: section, contentType: "text/html; charset=utf-8", data: Data(html.utf8))
        }
        #expect(isMissingText([text, page("")]))
        #expect(isMissingText([text, page("<html><body><br></body></html>")]))
        #expect(isMissingText([text, page("<p></p>"), page("<br>", "3")]))
        #expect(!isMissingText([text, page("<p>Page words</p>")]))
        #expect(!isMissingText([text, page("<img src=\"cid:photo\">")]))
        #expect(!isMissingText([text, page("<br>"), page("<p>Page words</p>", "3")]))
        #expect(!isMissingText([MessagePart(sectionString: "1", contentType: "text/plain", data: Data()), page("<br>")]))
    }

    @Test("A plain text that arrived empty, one beside a page, and an attached file or email are not missing")
    func ownPlainTextNotMissing() {
        let text = MessagePart(sectionString: "1", contentType: "text/plain", data: Data("a".utf8))
        #expect(!isMissingText([MessagePart(sectionString: "1", contentType: "text/plain", data: Data())]))
        #expect(!isMissingText([MessagePart(sectionString: "1", contentType: "text/plain"), MessagePart(sectionString: "2", contentType: "text/html", data: Data("a".utf8))]))
        #expect(!isMissingText([text, MessagePart(sectionString: "2", contentType: "text/plain", disposition: "attachment")]))
        #expect(!isMissingText([text, MessagePart(sectionString: "2", contentType: "message/rfc822"), MessagePart(sectionString: "2.1", contentType: "text/plain")]))
        #expect(!isMissingText([MessagePart(sectionString: "1", contentType: "application/pdf")]))
    }

    // MARK: - messageIdString

    /// Sync's IMAPProvider uses UID as the canonical messageId. The NSE MUST
    /// match so the merge-side `WHERE messageId=?` lookup finds the row
    /// sync later inserts — otherwise the user sees two copies of every
    /// pushed message in the inbox.
    @Test("messageIdString prefers UID over rfc822 Message-ID")
    func messageIdPrefersUID() {
        let info = makeInfo(uid: 12345, messageID: "<abc@icloud.com>")
        #expect(IMAPFetchMapping.messageIdString(from: info) == "12345")
    }

    @Test("messageIdString falls back to bare local@domain when UID is missing")
    func messageIdFallsBackToRfc822Bare() {
        let info = makeInfo(uid: nil, messageID: "<abc@icloud.com>")
        // Bare form (no angle brackets) matches IMAPProvider.buildMessageHeaderInfo.
        #expect(IMAPFetchMapping.messageIdString(from: info) == "abc@icloud.com")
    }

    @Test("messageIdString falls back to sequence number when neither UID nor Message-ID present")
    func messageIdFallsBackToSequence() {
        let info = makeInfo(uid: nil, sequence: 42, messageID: nil)
        #expect(IMAPFetchMapping.messageIdString(from: info) == "42")
    }

    @Test("messageIdString output for UID+rfc822 matches IMAPProvider sync format")
    func messageIdMatchesIMAPProviderFormat() {
        // Mirror of IMAPProvider.buildMessageHeaderInfo:
        //   info.uid.map { "\($0.value)" } ?? info.messageId.map { "\(localPart)@\(domain)" } ?? "\(sequenceNumber.value)"
        // Any divergence here causes NSE-created headers to fail the merge
        // lookup and duplicate themselves on first sync.
        let uidOnly = makeInfo(uid: 7, messageID: nil)
        #expect(IMAPFetchMapping.messageIdString(from: uidOnly) == "7")

        let ridOnly = makeInfo(uid: nil, messageID: "<x@y.z>")
        #expect(IMAPFetchMapping.messageIdString(from: ridOnly) == "x@y.z")

        let both = makeInfo(uid: 9, messageID: "<x@y.z>")
        #expect(IMAPFetchMapping.messageIdString(from: both) == "9")
    }

    // MARK: - rfc822MessageId

    @Test("rfc822MessageId returns bare local@domain form")
    func rfc822Bare() {
        let info = makeInfo(messageID: "<abc@icloud.com>")
        #expect(IMAPFetchMapping.rfc822MessageId(from: info) == "abc@icloud.com")
    }

    @Test("rfc822MessageId is nil when Message-ID header absent")
    func rfc822NilWhenMissing() {
        let info = makeInfo(messageID: nil)
        #expect(IMAPFetchMapping.rfc822MessageId(from: info) == nil)
    }

    // MARK: - renderBody: HTML canon

    /// THIS is the "w3" regression. An HTML-only message must produce a
    /// textContent that is plain text stripped from the HTML — NEVER the
    /// raw HTML source. If this fails, snippet/FTS/MessageBody all get
    /// tag-soup (literally "<html xmlns=\"http://www.w3.org/1999/xhtml\">
    /// ...") as "plain text".
    @Test("renderBody strips HTML for textContent when only an HTML part exists")
    func htmlOnlyStripsForText() async {
        let html = """
        <!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml">\
        <head><title>t</title></head>\
        <body><p>Hello, <b>world</b>!</p></body></html>
        """
        let msg = makeMessage(parts: [htmlPart(html)])
        let rendered = await IMAPFetchMapping.renderBody(info: makeInfo(), message: msg)

        #expect(rendered.htmlContent == html)
        let text = rendered.textContent ?? ""
        #expect(!text.contains("<html"))
        #expect(!text.contains("xmlns"))
        #expect(!text.contains("w3.org"))
        #expect(!text.contains("<p>"))
        #expect(text.contains("Hello"))
        #expect(text.contains("world"))
    }

    /// Canon: HTML is the source of truth even when text/plain is present as its other version.
    /// Matches `EmailFilter.extractPlainText` — the main-app body pipeline
    /// always derives plain text from HTML when HTML exists, to avoid two
    /// parts diverging in ways that confuse search and summaries.
    @Test("renderBody derives text from HTML when both parts are present (HTML preferred)")
    func htmlPreferredOverTextPlain() async {
        // Intentionally-different text/plain content to prove the text arm
        // of MessageBody was produced from HTML, not by taking text/plain.
        let html = "<p>Hello <b>world</b></p>"
        let plain = "SOMETHING COMPLETELY DIFFERENT FROM HTML"
        let versions = [EnclosingMultipart(path: [], subtype: "alternative")]
        let msg = makeMessage(parts: [
            MessagePart(sectionString: "1", contentType: "text/plain; charset=utf-8", data: Data(plain.utf8), enclosingMultiparts: versions),
            MessagePart(sectionString: "2", contentType: "text/html; charset=utf-8", data: Data(html.utf8), enclosingMultiparts: versions),
        ])

        let rendered = await IMAPFetchMapping.renderBody(info: makeInfo(), message: msg)

        #expect(rendered.htmlContent == html)
        let text = rendered.textContent ?? ""
        #expect(text.contains("Hello"))
        #expect(text.contains("world"))
        #expect(!text.contains("SOMETHING"))
    }

    @Test("renderBody converts text/plain to display HTML once; textContent stays verbatim")
    func textOnlyConvertedToDisplayHTML() async {
        // BodyRenderer is the single conversion authority: a text/plain-only message
        // now yields display-ready htmlContent (escaped + wrapped) while textContent
        // remains the verbatim plain text for snippet/FTS.
        let plain = "Just a plain email.\nMultiple lines."
        let msg = makeMessage(parts: [textPart(plain)])
        let rendered = await IMAPFetchMapping.renderBody(info: makeInfo(), message: msg)

        #expect(rendered.htmlContent?.contains("white-space:pre-wrap") == true)
        #expect(rendered.htmlContent?.contains("Just a plain email.") == true)
        #expect(rendered.htmlContent?.contains("Multiple lines.") == true)
        #expect(rendered.textContent == plain)
    }

    @Test("renderBody returns nil content fields when message has no body parts")
    func emptyBody() async {
        let msg = makeMessage(parts: [])
        let rendered = await IMAPFetchMapping.renderBody(info: makeInfo(), message: msg)

        #expect(rendered.htmlContent == nil)
        #expect(rendered.textContent == nil)
        #expect(rendered.hasUnresolvedCIDs == false)
        #expect(rendered.attachments.isEmpty)
    }

    /// Regression guard: the shared renderer must NEVER truncate. A prior
    /// NSE path applied a 4KB cap to both html and text payloads, writing
    /// short bodies as the canonical `MessageBody` for every pushed IMAP
    /// message. Full-length preservation is the invariant; NSE memory
    /// budget is handled by iOS process limits and graceful fallback to
    /// the default push payload, not by silent truncation.
    @Test("renderBody preserves full html and text payloads — no cap")
    func noTruncation() async {
        let big = String(repeating: "a", count: 50_000)
        let html = "<p>\(big)</p>"
        let msg = makeMessage(parts: [htmlPart(html)])

        let rendered = await IMAPFetchMapping.renderBody(info: makeInfo(), message: msg)

        #expect(rendered.htmlContent?.count == html.count)
        #expect((rendered.textContent?.count ?? 0) >= 50_000)
    }

    // MARK: - Full-header helpers (inReplyTo, references, hasAttachments, keywords)

    @Test("inReplyTo returns bare local@domain")
    func inReplyToBare() {
        var info = makeInfo()
        info.inReplyTo = MessageID("<parent@example.com>")
        #expect(IMAPFetchMapping.inReplyTo(from: info) == "parent@example.com")
    }

    @Test("inReplyTo is nil when header absent")
    func inReplyToNil() {
        let info = makeInfo()
        #expect(IMAPFetchMapping.inReplyTo(from: info) == nil)
    }

    @Test("references returns bare local@domain entries")
    func referencesBare() {
        var info = makeInfo()
        info.references = [
            MessageID("<a@x.com>"),
            MessageID("<b@y.com>"),
        ].compactMap { $0 }
        #expect(IMAPFetchMapping.references(from: info) == ["a@x.com", "b@y.com"])
    }

    @Test("references returns empty array when header absent")
    func referencesEmpty() {
        let info = makeInfo()
        #expect(IMAPFetchMapping.references(from: info).isEmpty)
    }

    @Test("hasAttachments true for explicit attachment disposition")
    func hasAttachmentsExplicit() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(
                sectionString: "2",
                contentType: "application/pdf",
                disposition: "attachment",
                filename: "report.pdf"
            ),
        ]
        #expect(IMAPFetchMapping.hasAttachments(from: info))
    }

    @Test("hasAttachments true for text/calendar")
    func hasAttachmentsCalendar() {
        var info = makeInfo()
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain"),
            MessagePart(sectionString: "2", contentType: "text/calendar; method=REQUEST"),
        ]
        #expect(IMAPFetchMapping.hasAttachments(from: info))
    }

    @Test("hasAttachments false for plain-text-only message")
    func hasAttachmentsFalse() {
        var info = makeInfo()
        info.parts = [MessagePart(sectionString: "1", contentType: "text/plain")]
        #expect(!IMAPFetchMapping.hasAttachments(from: info))
    }

    /// A part with a Content-ID and no filename, which SwiftMail names after its
    /// Content-ID, in the multipart tree it was read from (BODYSTRUCTURE gives each
    /// part its enclosing multiparts, outermost first). `expectedFiles` is what the
    /// attachment list must hold (#283).
    enum ContentIdShape: String, CaseIterable, Sendable {
        // Inline: the part is an image directly inside a related body.
        case related, relatedInAlternative, attachedMessageOwnRelated
        // Files.
        case mixed, ownName, noContentId, extensionDisposition, standalone, pdf, octetStream
        case attachedMessageMixedUnderRelated

        var parts: [MessagePart] {
            let top = { (subtype: String) in [EnclosingMultipart(path: [], subtype: subtype)] }
            switch self {
            case .related: return Self.body(top("related"), file: Self.part("2", top("related")))
            case .mixed: return Self.body(top("mixed"), file: Self.part("2", top("mixed")))
            case .ownName: return Self.body(top("related"), file: Self.part("2", top("related"), filename: "logo.png"))
            case .noContentId:
                return Self.body(top("related"), file: Self.part("2", top("related"), filename: "logo.png", contentId: nil))
            case .extensionDisposition:
                return Self.body(top("related"), file: Self.part("2", top("related"), disposition: "x-resource"))
            case .standalone: return [Self.part("1", [])]
            case .pdf: return Self.body(top("related"), file: Self.part("2", top("related"), type: "application/pdf"))
            case .octetStream:
                return Self.body(top("related"), file: Self.part("2", top("related"), type: "application/octet-stream"))
            case .relatedInAlternative:
                let related = top("alternative") + [EnclosingMultipart(path: [2], subtype: "related")]
                return [MessagePart(sectionString: "1", contentType: "text/plain", enclosingMultiparts: top("alternative")),
                        MessagePart(sectionString: "2.1", contentType: "text/html", enclosingMultiparts: related),
                        Self.part("2.2", related)]
            case .attachedMessageOwnRelated: return Self.attachedMessage(outer: "mixed", inner: "related")
            case .attachedMessageMixedUnderRelated: return Self.attachedMessage(outer: "related", inner: "mixed")
            }
        }

        var expectedFiles: [String] {
            switch self {
            case .related, .relatedInAlternative: return []
            case .attachedMessageOwnRelated: return ["forwarded.eml"]
            case .attachedMessageMixedUnderRelated: return ["forwarded.eml", "logo@example.com"]
            case .ownName, .noContentId: return ["logo.png"]
            case .mixed, .extensionDisposition, .standalone, .pdf, .octetStream: return ["logo@example.com"]
            }
        }

        private static func part(_ section: String, _ enclosing: [EnclosingMultipart], type: String = "image/png",
                                 filename: String = "logo@example.com", contentId: String? = "<logo@example.com>",
                                 disposition: String? = nil) -> MessagePart {
            MessagePart(sectionString: section, contentType: type, disposition: disposition, filename: filename,
                        contentId: contentId, data: Data([1, 2]), enclosingMultiparts: enclosing)
        }

        private static func body(_ enclosing: [EnclosingMultipart], file: MessagePart) -> [MessagePart] {
            [MessagePart(sectionString: "1", contentType: "text/html", enclosingMultiparts: enclosing), file]
        }

        /// An HTML body and an attached message whose own body is `inner`, holding
        /// HTML and the Content-ID part.
        private static func attachedMessage(outer: String, inner: String) -> [MessagePart] {
            let outerBody = [EnclosingMultipart(path: [], subtype: outer)]
            let innerBody = outerBody + [EnclosingMultipart(path: [2], subtype: inner)]
            return [MessagePart(sectionString: "1", contentType: "text/html", enclosingMultiparts: outerBody),
                    MessagePart(sectionString: "2", contentType: "message/rfc822", disposition: "attachment",
                                filename: "forwarded.eml", enclosingMultiparts: outerBody),
                    MessagePart(sectionString: "2.1", contentType: "text/html", enclosingMultiparts: innerBody),
                    part("2.2", innerBody)]
        }
    }

    @Test("Only an image directly in a related body, named only by its Content-ID, is not an attachment (#283)",
          arguments: ContentIdShape.allCases)
    func contentIdPartClassification(_ shape: ContentIdShape) {
        var info = makeInfo()
        info.parts = shape.parts
        let attachments = IMAPFetchMapping.extractAttachments(
            info: info, message: Message(header: info, parts: info.parts), attachedEmails: IMAPFetchMapping.attachedEmails(in: info.parts))
        #expect(attachments.map(\.filename) == shape.expectedFiles)
        #expect(IMAPFetchMapping.hasAttachments(from: info) == !shape.expectedFiles.isEmpty)
    }

    /// Signed-body shapes (RFC 1847, ios#1731): only the second child of a
    /// `multipart/signed` body is its signature; `expectedFiles` is the list.
    enum SignatureShape: String, CaseIterable, Sendable {
        case signedTextOnly, signedSingleFile, signatureFileInMixedBody, signedAttachedMessage, secondContentChildOfSignedMixed

        var parts: [MessagePart] {
            let top = { (subtype: String) in [EnclosingMultipart(path: [], subtype: subtype)] }
            switch self {
            case .signedTextOnly:
                return [MessagePart(sectionString: "1", contentType: "text/plain", enclosingMultiparts: top("signed")),
                        Self.signature("2", top("signed"))]
            case .signedSingleFile:
                // The signed content is itself one file, the signed body's first child.
                return [MessagePart(sectionString: "1", contentType: "application/pdf", disposition: "attachment",
                                    filename: "report.pdf", enclosingMultiparts: top("signed")),
                        Self.signature("2", top("signed"))]
            case .signatureFileInMixedBody:
                // A signature file someone attached, not a signature over this body.
                return [MessagePart(sectionString: "1", contentType: "text/plain", enclosingMultiparts: top("mixed")),
                        Self.signature("2", top("mixed"))]
            case .signedAttachedMessage:
                let inner = top("mixed") + [EnclosingMultipart(path: [2], subtype: "signed")]
                return [MessagePart(sectionString: "1", contentType: "text/plain", enclosingMultiparts: top("mixed")),
                        MessagePart(sectionString: "2", contentType: "message/rfc822", disposition: "attachment",
                                    filename: "forwarded.eml", enclosingMultiparts: top("mixed")),
                        MessagePart(sectionString: "2.1", contentType: "text/plain", enclosingMultiparts: inner),
                        Self.signature("2.2", inner)]
            case .secondContentChildOfSignedMixed:
                // The file at 1.2 is the mixed body's second child, not the signed body's.
                let mixed = top("signed") + [EnclosingMultipart(path: [1], subtype: "mixed")]
                return [MessagePart(sectionString: "1.1", contentType: "text/plain", enclosingMultiparts: mixed),
                        MessagePart(sectionString: "1.2", contentType: "application/pdf", disposition: "attachment",
                                    filename: "report.pdf", enclosingMultiparts: mixed),
                        Self.signature("2", top("signed"))]
            }
        }

        var expectedFiles: [String] {
            switch self {
            case .signedTextOnly: return []
            case .signatureFileInMixedBody: return ["smime.p7s"]
            case .signedAttachedMessage: return ["forwarded.eml"]
            case .signedSingleFile, .secondContentChildOfSignedMixed: return ["report.pdf"]
            }
        }

        private static func signature(_ section: String, _ enclosing: [EnclosingMultipart]) -> MessagePart {
            MessagePart(sectionString: section, contentType: "application/pkcs7-signature", disposition: "attachment",
                        filename: "smime.p7s", data: Data([1, 2]), enclosingMultiparts: enclosing)
        }
    }

    @Test("Only the signature of a signed body is left out of the attachments (ios#1731)",
          arguments: SignatureShape.allCases)
    func signaturePartClassification(_ shape: SignatureShape) {
        var info = makeInfo()
        info.parts = shape.parts
        let attachments = IMAPFetchMapping.extractAttachments(
            info: info, message: Message(header: info, parts: info.parts), attachedEmails: IMAPFetchMapping.attachedEmails(in: info.parts))
        #expect(attachments.map(\.filename) == shape.expectedFiles)
        #expect(IMAPFetchMapping.hasAttachments(from: info) == !shape.expectedFiles.isEmpty)
    }

    @Test("customKeywords extracts non-standard IMAP keywords verbatim")
    func customKeywordsVerbatim() {
        var info = makeInfo()
        info.flags = [.seen, .custom("tm_reply"), .custom("$Important"), .flagged]
        // System flags (\\Seen, \\Flagged) are NOT .custom, so filtered out by the match.
        let keywords = IMAPFetchMapping.customKeywords(from: info)
        #expect(keywords == ["tm_reply", "$Important"])
    }
}
