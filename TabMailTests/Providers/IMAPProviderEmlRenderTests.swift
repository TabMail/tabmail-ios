/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail
import SwiftMail

@Suite("IMAPFetchMapping.renderBodyWithEmbeddedHeaders — embedded .eml rendering")
struct EmlRenderTests {

    // MARK: - Helpers

    /// Build a SwiftMail.Message with specific body parts.
    private func makeMessage(parts: [MessagePart]) -> SwiftMail.Message {
        let header = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Test")
        return Message(header: header, parts: parts)
    }

    private func makeTextPlainPart(section: String, text: String, in multiparts: [EnclosingMultipart] = []) -> MessagePart {
        MessagePart(
            sectionString: section,
            contentType: "text/plain; charset=utf-8",
            data: text.data(using: .utf8),
            enclosingMultiparts: multiparts
        )
    }

    private func makeTextHtmlPart(section: String, html: String, in multiparts: [EnclosingMultipart] = []) -> MessagePart {
        MessagePart(
            sectionString: section,
            contentType: "text/html; charset=utf-8",
            data: html.data(using: .utf8),
            enclosingMultiparts: multiparts
        )
    }

    /// Parts 1.1 and 1.2 are two versions of one text.
    private static let versions = [EnclosingMultipart(path: [], subtype: "mixed"), EnclosingMultipart(path: [1], subtype: "alternative")]

    private func makeRfc822Part(section: String, filename: String?, subject: String? = nil) -> MessagePart {
        let embeddedInfo = MessageInfo(
            sequenceNumber: SequenceNumber(0),
            subject: subject ?? "Embedded Subject",
            from: "sender@example.com",
            to: ["recipient@example.com"],
            cc: [],
            date: Date(timeIntervalSince1970: 1710000000)
        )
        return MessagePart(
            sectionString: section,
            contentType: "message/rfc822",
            filename: filename,
            embeddedMessageInfo: embeddedInfo
        )
    }

    // MARK: - Basic rendering

    @Test("Plain text message without .eml renders normally")
    func plainTextNoEml() {
        let parts = [makeTextPlainPart(section: "1", text: "Hello world")]
        let message = makeMessage(parts: parts)
        let result = IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/plain")
        #expect(result == "Hello world")
    }

    @Test("HTML message without .eml renders normally")
    func htmlNoEml() {
        let parts = [makeTextHtmlPart(section: "1", html: "<p>Hello</p>")]
        let message = makeMessage(parts: parts)
        let result = IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html")
        #expect(result == "<p>Hello</p>")
    }

    @Test("Returns nil when no matching parts exist")
    func noMatchingParts() {
        let parts = [makeTextPlainPart(section: "1", text: "Hello")]
        let message = makeMessage(parts: parts)
        let result = IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html")
        #expect(result == nil)
    }

    // MARK: - Embedded .eml with top-level HTML

    @Test("Message with top-level HTML and embedded .eml HTML renders both")
    func topLevelHtmlAndEml() throws {
        // multipart/mixed: text/html at 1, message/rfc822 at 2, text/html at 2.1
        let parts = [
            makeTextHtmlPart(section: "1", html: "<p>Main body</p>"),
            makeRfc822Part(section: "2", filename: "test.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>Embedded body</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        // Main body should be included (before any .eml-section wrapper)
        #expect(result.contains("<p>Main body</p>"))
        // Embedded body should be included
        #expect(result.contains("<p>Embedded body</p>"))
        // Embedded headers should be present
        #expect(result.contains("<b>test.eml</b>"))
        // Main body comes first
        let mainRange = try #require(result.range(of: "Main body"))
        let embeddedRange = try #require(result.range(of: "Embedded body"))
        #expect(mainRange.lowerBound < embeddedRange.lowerBound)
        // Embedded content is wrapped in a .tm-eml-section marker
        #expect(result.contains("class=\"tm-eml-section\""))
        #expect(result.contains("data-filename=\"test.eml\""))
        #expect(result.contains("data-part-section=\"2\""))
        // Main body is OUTSIDE the .tm-eml-section wrapper
        let mainPos = try #require(result.range(of: "Main body")).lowerBound
        let sectionPos = try #require(result.range(of: "tm-eml-section")).lowerBound
        #expect(mainPos < sectionPos)
    }

    // MARK: - The main bug: text/plain main body + HTML .eml

    @Test("Text-only main body with HTML .eml includes main text as HTML")
    func textOnlyMainWithHtmlEml() throws {
        // multipart/mixed: text/plain at 1, message/rfc822 at 2, text/html at 2.1.2
        let parts = [
            makeTextPlainPart(section: "1", text: "Hi Alex, this is the main body."),
            makeRfc822Part(section: "2", filename: "nested.eml"),
            makeTextHtmlPart(section: "2.1.2", html: "<p>Embedded HTML content</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        // Main body text should be present (converted to HTML via plainTextToHTML)
        #expect(result.contains("Hi Alex, this is the main body."))
        // Embedded HTML body should be present
        #expect(result.contains("Embedded HTML content"))
        // Embedded headers should be present
        #expect(result.contains("<b>nested.eml</b>"))
        // The main body text should come BEFORE the embedded section wrapper
        let mainRange = try #require(result.range(of: "Hi Alex"))
        let sectionRange = try #require(result.range(of: "tm-eml-section"))
        #expect(mainRange.lowerBound < sectionRange.lowerBound)
        // Should be wrapped in plainTextToHTML container (main body promoted)
        #expect(result.contains("white-space:pre-wrap"))
        // Embedded content wrapped in .tm-eml-section
        #expect(result.contains("data-filename=\"nested.eml\""))
    }

    @Test("Text-only main body with text-only .eml does not double-prepend")
    func textOnlyMainWithTextOnlyEml() throws {
        // Both main and .eml are text/plain — no HTML parts at all
        let parts = [
            makeTextPlainPart(section: "1", text: "Main message."),
            makeRfc822Part(section: "2", filename: "note.eml"),
            makeTextPlainPart(section: "2.1", text: "Embedded text."),
        ]
        let message = makeMessage(parts: parts)
        // text/html should be nil since no HTML parts exist
        let htmlResult = IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html")
        #expect(htmlResult == nil)
        // text/plain should have both
        let textResult = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/plain"))
        #expect(textResult.contains("Main message."))
        #expect(textResult.contains("Embedded text."))
    }

    /// An `.eml` that was added as a file is a part of another type (ios#2324).
    private func makeEmlFilePart(section: String, words: String, contentType: String = "application/octet-stream", disposition: String? = "attachment") -> MessagePart {
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>\(words)</p>"
        return MessagePart(sectionString: section, contentType: contentType, disposition: disposition,
                           filename: "inner.eml", data: Data(raw.utf8))
    }

    @Test("Text-only main body beside an .eml file stands once, in front of the file's email")
    func textOnlyMainWithEmlFile() throws {
        let words = "Own words, 5 < 6 & more.\nSecond line."
        let message = makeMessage(parts: [makeTextPlainPart(section: "1", text: words), makeEmlFilePart(section: "2", words: "Inner words.")])
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(html.hasPrefix(EmailFilter.plainTextToHTML(words) + "<div class=\"tm-eml-section\""))
        #expect(EmailFilter.stripEmbeddedEmlSections(html) == EmailFilter.plainTextToHTML(words))
        #expect(occurrences(of: "Inner words.", in: html) == 1)
        // What search reads.
        let text = try #require(EmailFilter.extractPlainText(htmlBody: html, textBody: nil))
        #expect(text.contains("Own words, 5 < 6 & more.") && text.contains("Inner words."))
    }

    @Test("A main body with HTML beside an .eml file keeps to its HTML, and an .eml file alone has nothing in front", arguments: [true, false])
    func otherMainBodiesWithEmlFile(hasWords: Bool) throws {
        let own = hasWords ? [makeTextPlainPart(section: "1.1", text: "Plain version", in: Self.versions),
                              makeTextHtmlPart(section: "1.2", html: "<p>HTML version</p>", in: Self.versions)] : []
        let message = makeMessage(parts: own + [makeEmlFilePart(section: "2", words: "Inner words.")])
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(html.hasPrefix((hasWords ? "<p>HTML version</p>" : "") + "<div class=\"tm-eml-section\""))
        #expect(!html.contains("Plain version"))
    }

    @Test("Plain words beside an empty HTML version and an .eml file are shown")
    func emptyHTMLVersionWithEmlFile() throws {
        let message = makeMessage(parts: [
            makeTextPlainPart(section: "1.1", text: "Own words"), makeTextHtmlPart(section: "1.2", html: ""),
            makeEmlFilePart(section: "2", words: "Inner words.")])
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(EmailFilter.htmlToPlainText(EmailFilter.stripEmbeddedEmlSections(html)) == "Own words")
    }

    @Test("An .eml file sent as plain text is a listed file, never the email's own words", arguments: [nil, "inline"])
    func emlFileSentAsPlainText(disposition: String?) throws {
        let words = "Own words, see https://example.com/?q=cid:5.", footer = "Footer after the file."
        let message = makeMessage(parts: [
            makeTextPlainPart(section: "1", text: words),
            makeEmlFilePart(section: "2", words: "Inner words.", contentType: "text/plain; charset=utf-8", disposition: disposition),
            makeTextPlainPart(section: "3", text: footer)])
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let own = EmailFilter.stripEmbeddedEmlSections(html)
        #expect(EmailFilter.htmlToPlainText(own) == EmailFilter.htmlToPlainText(EmailFilter.plainTextToHTML(words) + EmailFilter.plainTextToHTML(footer)))
        #expect(!own.contains("<!--"), "nothing splits the web address")
        #expect(occurrences(of: "Inner words.", in: html) == 1)
        #expect(IMAPFetchMapping.listedFiles(of: message.parts).map(\.filename) == ["inner.eml"])
    }

    @Test("A main body with HTML that shows a picture stays as sent, without an .eml file and beside one", arguments: [false, true])
    func pictureInHTMLStaysAsSent(hasEmlFile: Bool) throws {
        let own = "<p>Logo: <img src=\"cid:logo@example.com\"> [cid:logo@example.com]</p>"
        let message = makeMessage(parts: [makeTextHtmlPart(section: "1", html: own)] + (hasEmlFile ? [makeEmlFilePart(section: "2", words: "Inner words.")] : []))
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(html.contains("Inner words.") == hasEmlFile, "control")
        #expect(EmailFilter.stripEmbeddedEmlSections(html) == own)
    }

    @Test("Plain text that mentions a picture, without an attached email, is stored as before", arguments: [false, true])
    func plainTextMentioningAPictureAlone(hasEmptyHTML: Bool) async throws {
        let words = "See [cid:photo@example.com]."
        let message = makeMessage(parts: hasEmptyHTML
            ? [makeTextPlainPart(section: "1", text: words), makeTextHtmlPart(section: "2", html: "")]
            : [makeTextPlainPart(section: "1", text: words)])
        let rendered = await IMAPFetchMapping.renderBody(info: message.header, message: message)
        #expect(rendered.htmlContent == EmailFilter.plainTextToHTML(words))
        #expect(rendered.textContent == words)
    }

    @Test("No main body — only .eml HTML renders without extra prefix")
    func noMainBodyOnlyEmlHtml() throws {
        // Only the embedded .eml has content (main message is empty forwarding wrapper)
        let parts = [
            makeRfc822Part(section: "1", filename: "forwarded.eml"),
            makeTextHtmlPart(section: "1.1", html: "<p>Forwarded content</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(result.contains("Forwarded content"))
        #expect(result.contains("<b>forwarded.eml</b>"))
        // Should NOT contain pre-wrap div (no top-level text was prepended)
        #expect(!result.contains("white-space:pre-wrap"))
    }

    // MARK: - Multiple embedded .eml parts

    @Test("Multiple .eml attachments with text-only main body")
    func multipleEmlsWithTextMain() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "See attached."),
            makeRfc822Part(section: "2", filename: "first.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>First email</p>"),
            makeRfc822Part(section: "3", filename: "second.eml"),
            makeTextHtmlPart(section: "3.1", html: "<p>Second email</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        // Main text included
        #expect(result.contains("See attached."))
        // Both .eml contents included
        #expect(result.contains("First email"))
        #expect(result.contains("Second email"))
        // Both headers included
        #expect(result.contains("<b>first.eml</b>"))
        #expect(result.contains("<b>second.eml</b>"))
        // Both wrapped in separate .tm-eml-section blocks with distinct filenames
        #expect(result.contains("data-filename=\"first.eml\""))
        #expect(result.contains("data-filename=\"second.eml\""))
        // Exactly two sections
        let sectionCount = result.components(separatedBy: "class=\"tm-eml-section\"").count - 1
        #expect(sectionCount == 2)
    }

    // MARK: - Edge case: main HTML exists alongside .eml

    // MARK: - Reachability of the bound-pair invariant

    /// The unit invariant lives in `EmlMarkerBoundPairTests`; this proves the
    /// crafted bytes actually REACH it. A nested `message/rfc822` `text/html`
    /// part's `textContent` goes into `nestedBodyHtml` through `extractBodyContent` and
    /// is handed to `EmlMarker.build` → `extractBodyContent`, so a sender-supplied
    /// `</body>` before the first `<body…>` used to reverse the slice's bounds
    /// and trap here — on the background-sync and NSE paths, with no user
    /// gesture. Entirely in-process: no network, no server fake.
    @Test("Nested .eml body whose </body> precedes its <body> renders without trapping")
    func nestedEmlCrossedBodyTagsRender() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "crafted.eml"),
            makeTextHtmlPart(section: "2.1", html: "</body><body>x"),
        ]
        let message = makeMessage(parts: parts)
        // Returning at all is the assertion: a reversed Range is a `fatalError`,
        // which Swift Testing cannot catch — a regression kills the host.
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(result.contains("data-filename=\"crafted.eml\""))
        // The sender's payload survives into the marker (no-pair branch), so the
        // fix cannot be mistaken for "drop the section on crossed tags".
        #expect(result.contains("x"))
        #expect(result.contains("tm-email-body"))
    }

    /// The guarded string is **derived**, not any one part's bytes:
    /// `renderBodyWithEmbeddedHeaders` concatenates the `textContent` of every
    /// nested body under one `message/rfc822` part before handing the result to
    /// `EmlMarker.build`. Neither part below crosses on its own — the crossing
    /// only exists in the concatenation — so a parser that sanitized each part
    /// individually would not have prevented this.
    @Test("Crossed body tags formed only by CONCATENATION of two nested parts")
    func nestedEmlCrossedByConcatenation() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "split.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>alpha</p></body>"),
            makeTextHtmlPart(section: "2.2", html: "<body><p>beta</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(result.contains("data-filename=\"split.eml\""))
        // Both halves of the concatenation survive — nothing was dropped.
        #expect(result.contains("alpha"))
        #expect(result.contains("beta"))
    }

    // MARK: - extractBodyContent

    @Test("extractBodyContent: extracts body from full HTML document")
    func extractBodyFromFullDocument() {
        let html = """
        <html><head><style>.foo { color: red; }</style></head>
        <body lang="EN-CA"><p>Hello</p></body></html>
        """
        let result = IMAPProvider.extractBodyContent(from: html)
        #expect(result.contains("tm-email-body"))
        #expect(result.contains("<p>Hello</p>"))
        // Style block stripped
        #expect(!result.contains("<style"))
        #expect(!result.contains(".foo"))
        // Head stripped
        #expect(!result.contains("<head"))
        #expect(!result.contains("<html"))
    }

    @Test("extractBodyContent: strips inline <style> blocks outside head")
    func extractStripsAllStyleBlocks() {
        let html = """
        <html><body>
        <style>.MsoNormal { font-size: 11pt; }</style>
        <p>Content</p>
        <style>@page { size: 612pt 792pt; }</style>
        </body></html>
        """
        let result = IMAPProvider.extractBodyContent(from: html)
        #expect(result.contains("<p>Content</p>"))
        #expect(!result.contains("<style"))
        #expect(!result.contains("MsoNormal"))
        #expect(!result.contains("@page"))
    }

    @Test("extractBodyContent: fragment without body tag still wrapped")
    func extractFragment() {
        let html = "<p>Just a fragment</p>"
        let result = IMAPProvider.extractBodyContent(from: html)
        #expect(result == "<div class=\"tm-email-body\"><p>Just a fragment</p></div>")
    }

    @Test("extractBodyContent: fragment with style block strips style")
    func extractFragmentWithStyle() {
        let html = """
        <p>Hello</p><style>.foo { font-size: 9pt; }</style><p>World</p>
        """
        let result = IMAPProvider.extractBodyContent(from: html)
        #expect(result.contains("<p>Hello</p>"))
        #expect(result.contains("<p>World</p>"))
        #expect(!result.contains("<style"))
        #expect(!result.contains(".foo"))
    }

    @Test("Embedded .eml with Outlook full HTML document is stripped to body and wrapped")
    func outlookHtmlFullyStripped() throws {
        let outlookHtml = """
        <html xmlns:v="urn:schemas-microsoft-com:vml"
              xmlns:o="urn:schemas-microsoft-com:office:office"><head>
        <meta http-equiv="Content-Type" content="text/html; charset=us-ascii">
        <style><!--
        p.MsoNormal { margin: 0cm; font-size: 11.0pt; font-family: Calibri, sans-serif; }
        .MsoChpDefault { font-size: 10.0pt; }
        @page WordSection1 { size: 612.0pt 792.0pt; margin: 72.0pt; }
        div.WordSection1 { page: WordSection1; }
        --></style>
        </head><body lang="EN-CA">
        <div class="WordSection1">
        <p class="MsoNormal"><span style="font-size:11.0pt;">Main content</span></p>
        </div></body></html>
        """
        let parts = [
            makeRfc822Part(section: "1", filename: "outlook.eml"),
            makeTextHtmlPart(section: "1.1", html: outlookHtml),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        // Must include actual content
        #expect(result.contains("Main content"))
        // Must wrap in tm-email-body so our CSS can target it
        #expect(result.contains("tm-email-body"))
        // All style/page/font CSS must be stripped — these leak globally and break layout
        #expect(!result.contains("<style"))
        #expect(!result.contains("@page"))
        #expect(!result.contains("MsoChpDefault"))
        #expect(!result.contains("font-size: 10.0pt"))
        // The document-level tags must be gone
        #expect(!result.contains("<html"))
        #expect(!result.contains("<head"))
        #expect(!result.contains("<!DOCTYPE"))
        // But the WordSection1 div (inline styles already gone — it was a pure class)
        // can remain; our CSS neutralizes it.
    }

    @Test("Marker carries envelope metadata as data-* attributes")
    func markerCarriesEnvelopeMetadata() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "nested.eml", subject: "RE: Quarterly Plan"),
            makeTextHtmlPart(section: "2.1", html: "<p>Embedded</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        #expect(result.contains("data-filename=\"nested.eml\""))
        #expect(result.contains("data-part-section=\"2\""))
        #expect(result.contains("data-subject=\"RE: Quarterly Plan\""))
        #expect(result.contains("data-from=\"sender@example.com\""))
        #expect(result.contains("data-to=\"recipient@example.com\""))
        // Date is ISO-8601 format
        #expect(result.range(of: "data-date=\"[0-9]{4}-[0-9]{2}-[0-9]{2}T", options: .regularExpression) != nil)
    }

    @Test("parseEmlSectionMetadata extracts envelope from marker")
    func parseEmlSectionMetadataHappyPath() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "nested.eml", subject: "RE: Quarterly Plan"),
            makeTextHtmlPart(section: "2.1", html: "<p>Embedded</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let md = EmailFilter.parseEmlSectionMetadata(html: result, filename: "nested.eml")
        #expect(md != nil)
        #expect(md?.subject == "RE: Quarterly Plan")
        #expect(md?.from == "sender@example.com")
        #expect(md?.toList == "recipient@example.com")
        #expect(md?.partSection == "2")
        #expect(md?.date != nil)
    }

    @Test("parseEmlSectionMetadata returns nil for non-matching filename")
    func parseEmlSectionMetadataMiss() throws {
        let parts = [
            makeRfc822Part(section: "2", filename: "a.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>A</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let md = EmailFilter.parseEmlSectionMetadata(html: result, filename: "b.eml")
        #expect(md == nil)
    }

    @Test("parseEmlSectionMetadata selects correct marker among multiple")
    func parseEmlSectionMetadataMultiple() throws {
        let parts = [
            makeRfc822Part(section: "2", filename: "first.eml", subject: "First"),
            makeTextHtmlPart(section: "2.1", html: "<p>A</p>"),
            makeRfc822Part(section: "3", filename: "second.eml", subject: "Second"),
            makeTextHtmlPart(section: "3.1", html: "<p>B</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let first = EmailFilter.parseEmlSectionMetadata(html: result, filename: "first.eml")
        let second = EmailFilter.parseEmlSectionMetadata(html: result, filename: "second.eml")
        #expect(first?.subject == "First")
        #expect(second?.subject == "Second")
        #expect(first?.partSection == "2")
        #expect(second?.partSection == "3")
    }

    @Test("parseEmlSectionMetadata decodes HTML entities in attribute values")
    func parseEmlSectionMetadataHTMLEntities() throws {
        // Subject with characters that get HTML-escaped ("&", "<", ">", '"')
        let parts = [
            makeRfc822Part(section: "2", filename: "q.eml", subject: "A&B <x>"),
            makeTextHtmlPart(section: "2.1", html: "<p>X</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let md = EmailFilter.parseEmlSectionMetadata(html: result, filename: "q.eml")
        #expect(md?.subject == "A&B <x>")
    }

    @Test("FTS invariant — htmlToPlainText still finds content inside .tm-eml-section")
    func ftsStillFindsEmbedded() throws {
        // The unified-blob architecture requires that FTS (htmlToPlainText)
        // continues to index content that's visually hidden via CSS class.
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body visible"),
            makeRfc822Part(section: "2", filename: "nested.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>surplus transferred to next quarter</p>"),
        ]
        let message = makeMessage(parts: parts)
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let plainForFTS = EmailFilter.htmlToPlainText(html)
        #expect(plainForFTS.contains("Main body visible"))
        #expect(plainForFTS.contains("surplus transferred"))
    }

    @Test("Strip invariant — stripEmbeddedEmlSections removes .eml content but keeps main body")
    func stripInvariant() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body visible"),
            makeRfc822Part(section: "2", filename: "nested.eml", subject: "RE: Quarterly Plan"),
            makeTextHtmlPart(section: "2.1", html: "<p>surplus transferred</p>"),
        ]
        let message = makeMessage(parts: parts)
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        let stripped = EmailFilter.stripEmbeddedEmlSections(html)
        // Main body survives the strip
        #expect(stripped.contains("Main body visible"))
        // .eml content is gone
        #expect(!stripped.contains("surplus transferred"))
        #expect(!stripped.contains("RE: Quarterly Plan"))
        #expect(!stripped.contains("tm-eml-section"))
    }

    // MARK: - Messages carried inside carried messages

    /// The flat BODYSTRUCTURE of a message that forwards `outer.eml`, which in
    /// turn forwards `inner.eml`. Every body is distinct text so each can be
    /// counted.
    private func makeForwardInsideForwardParts() -> [MessagePart] {
        [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "outer.eml", subject: "Outer subject"),
            makeTextHtmlPart(section: "2.1", html: "<p>outer html</p>"),
            makeRfc822Part(section: "2.2", filename: "inner.eml", subject: "Inner subject"),
            makeTextHtmlPart(section: "2.2.1", html: "<p>inner html</p>"),
        ]
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// Each carried message renders exactly once, the inner one inside the outer
    /// one's marker under its own header block. The preview sheet shows only a
    /// top-level marker, so a marker of the inner message's own would be
    /// unreachable, and its body used to appear twice in the stored blob.
    @Test("A message forwarded inside a forwarded one renders once, inside its parent's marker")
    func forwardInsideForwardRendersOnceInsideParent() throws {
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(
            message: makeMessage(parts: makeForwardInsideForwardParts()), type: "text/html"
        ))

        #expect(occurrences(of: "class=\"tm-eml-section\"", in: result) == 1)
        #expect(result.contains("data-filename=\"outer.eml\""))
        #expect(result.contains("data-part-section=\"2\""))
        #expect(!result.contains("data-filename=\"inner.eml\""))
        #expect(occurrences(of: "outer html", in: result) == 1)
        #expect(occurrences(of: "inner html", in: result) == 1)

        // The inner message sits inside the outer marker, after the outer body,
        // under its own header block.
        let stripped = EmailFilter.stripEmbeddedEmlSections(result)
        #expect(!stripped.contains("inner html"))
        #expect(!stripped.contains("Inner subject"))
        let outerBody = try #require(result.range(of: "outer html"))
        let innerHeader = try #require(result.range(of: "<b>inner.eml</b>"))
        let innerBody = try #require(result.range(of: "inner html"))
        #expect(outerBody.lowerBound < innerHeader.lowerBound)
        #expect(innerHeader.lowerBound < innerBody.lowerBound)
        #expect(result.contains("Inner subject"))

        // Promoted main text still leads.
        let main = try #require(result.range(of: "Main body"))
        #expect(main.lowerBound < outerBody.lowerBound)
    }

    @Test("A forward three deep renders each body once, nested in order, under one marker")
    func forwardThreeDeepRendersOnceInOrder() throws {
        let parts = [
            makeTextHtmlPart(section: "1", html: "<p>Main body</p>"),
            makeRfc822Part(section: "2", filename: "outer.eml", subject: "Outer subject"),
            makeTextHtmlPart(section: "2.1", html: "<p>outer html</p>"),
            makeRfc822Part(section: "2.2", filename: "middle.eml", subject: "Middle subject"),
            makeTextHtmlPart(section: "2.2.1", html: "<p>middle html</p>"),
            makeRfc822Part(section: "2.2.2", filename: "inner.eml", subject: "Inner subject"),
            makeTextHtmlPart(section: "2.2.2.1", html: "<p>inner html</p>"),
        ]
        let html = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(
            message: makeMessage(parts: parts), type: "text/html"
        ))
        #expect(occurrences(of: "class=\"tm-eml-section\"", in: html) == 1)
        for body in ["outer html", "middle html", "inner html"] {
            #expect(occurrences(of: body, in: html) == 1, "\(body)")
        }
        let outer = try #require(html.range(of: "outer html"))
        let middleHeader = try #require(html.range(of: "<b>middle.eml</b>"))
        let middle = try #require(html.range(of: "middle html"))
        let innerHeader = try #require(html.range(of: "<b>inner.eml</b>"))
        let inner = try #require(html.range(of: "inner html"))
        #expect(outer.lowerBound < middleHeader.lowerBound)
        #expect(middleHeader.lowerBound < middle.lowerBound)
        #expect(middle.lowerBound < innerHeader.lowerBound)
        #expect(innerHeader.lowerBound < inner.lowerBound)

        let plainParts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "outer.eml", subject: "Outer subject"),
            makeTextPlainPart(section: "2.1", text: "outer text"),
            makeRfc822Part(section: "2.2", filename: "middle.eml", subject: "Middle subject"),
            makeTextPlainPart(section: "2.2.1", text: "middle text"),
            makeRfc822Part(section: "2.2.2", filename: "inner.eml", subject: "Inner subject"),
            makeTextPlainPart(section: "2.2.2.1", text: "inner text"),
        ]
        let plain = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(
            message: makeMessage(parts: plainParts), type: "text/plain"
        ))
        for body in ["outer text", "middle text", "inner text", "Inner subject"] {
            #expect(occurrences(of: body, in: plain) == 1, "\(body)")
        }
        let middleText = try #require(plain.range(of: "middle text"))
        let innerSubject = try #require(plain.range(of: "Inner subject"))
        #expect(middleText.lowerBound < innerSubject.lowerBound)
    }

    @Test("Plain text: a forward inside a forward gets both header blocks, each body once")
    func forwardInsideForwardPlainText() throws {
        let parts = [
            makeTextPlainPart(section: "1", text: "Main body"),
            makeRfc822Part(section: "2", filename: "outer.eml", subject: "Outer subject"),
            makeTextPlainPart(section: "2.1", text: "outer text"),
            makeRfc822Part(section: "2.2", filename: "inner.eml", subject: "Inner subject"),
            makeTextPlainPart(section: "2.2.1", text: "inner text"),
        ]
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(
            message: makeMessage(parts: parts), type: "text/plain"
        ))

        #expect(occurrences(of: "outer text", in: result) == 1)
        #expect(occurrences(of: "inner text", in: result) == 1)
        #expect(occurrences(of: "--- outer.eml ---", in: result) == 1)
        #expect(occurrences(of: "--- inner.eml ---", in: result) == 1)
        let order = ["Main body", "--- outer.eml ---", "Subject: Outer subject", "outer text",
                     "--- inner.eml ---", "Subject: Inner subject", "inner text"]
        let positions = try order.map { try #require(result.range(of: $0)).lowerBound }
        #expect(positions == positions.sorted())
    }

    /// An outer forward with no HTML of its own still gets a marker when the
    /// message it forwards has HTML — the inner HTML is what the preview shows.
    @Test("A forward whose only HTML is a nested forward's still gets its marker")
    func forwardWithOnlyNestedHtmlGetsMarker() throws {
        let parts = [
            makeTextHtmlPart(section: "1", html: "<p>Main</p>"),
            makeRfc822Part(section: "2", filename: "outer.eml"),
            makeTextPlainPart(section: "2.1", text: "outer text only"),
            makeRfc822Part(section: "2.2", filename: "inner.eml"),
            makeTextHtmlPart(section: "2.2.1", html: "<p>inner html</p>"),
        ]
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(
            message: makeMessage(parts: parts), type: "text/html"
        ))
        #expect(occurrences(of: "class=\"tm-eml-section\"", in: result) == 1)
        #expect(result.contains("data-filename=\"outer.eml\""))
        #expect(occurrences(of: "inner html", in: result) == 1)
        #expect(result.contains("<b>inner.eml</b>"))
    }

    /// A forwarded HTML body references its own inline images by `cid:`, and it is
    /// rendered into the same body — so its images must be collected too.
    /// Some mail apps send an HTML part with nothing in it. It is no text: nothing is stored for it, so the email isn't
    /// taken for one whose text is there.
    @Test("A forward whose HTML part is empty contributes nothing of its own")
    func emptyHtmlInAForward() throws {
        let empty = [makeRfc822Part(section: "1", filename: "empty.eml"), makeTextHtmlPart(section: "1.1", html: "")]
        #expect(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: makeMessage(parts: empty), type: "text/html") == nil)

        let carrier = empty + [makeRfc822Part(section: "1.2", filename: "inside.eml"),
                               makeTextHtmlPart(section: "1.2.1", html: "<p>Inside words</p>")]
        let carried = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: makeMessage(parts: carrier), type: "text/html"))
        #expect(carried.contains("Inside words"))
        #expect(!carried.contains("<div class=\"tm-email-body\"></div>"))

        let emptyInside = [makeRfc822Part(section: "1", filename: "full.eml"),
                           makeTextHtmlPart(section: "1.1", html: "<p>Outside words</p>"),
                           makeRfc822Part(section: "1.2", filename: "inside.eml"),
                           makeTextHtmlPart(section: "1.2.1", html: "")]
        let outside = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: makeMessage(parts: emptyInside), type: "text/html"))
        #expect(outside.contains("Outside words"))
        #expect(!outside.contains("inside.eml"))
        #expect(!outside.contains("<div class=\"tm-email-body\"></div>"))
    }

    @Test("Inline images of a forwarded message are extracted with the rest")
    func inlineImagesIncludeForwardedMessages() {
        let image = Data([0x89, 0x50, 0x4E, 0x47])
        let parts = [
            makeTextHtmlPart(section: "1.1", html: "<img src=\"cid:own@example.com\">"),
            MessagePart(sectionString: "1.2", contentType: "image/png", contentId: "<own@example.com>", data: image),
            makeRfc822Part(section: "2", filename: "fwd.eml"),
            makeTextHtmlPart(section: "2.1.1", html: "<img src=\"cid:fwd@example.com\">"),
            MessagePart(sectionString: "2.1.2", contentType: "image/png", contentId: "<fwd@example.com>", data: image),
        ]
        let images = IMAPFetchMapping.inlineImageParts(message: makeMessage(parts: parts), maxInlineImages: 10).downloaded
        #expect(images.map(\.contentId) == ["own@example.com", "fwd@example.com"])
    }

    @Test("Top-level HTML exists — no text/plain prepend occurs")
    func topLevelHtmlExists() throws {
        // Main has HTML — no need to prepend text/plain
        let parts = [
            makeTextPlainPart(section: "1.1", text: "Plain version", in: Self.versions),
            makeTextHtmlPart(section: "1.2", html: "<p>HTML version</p>", in: Self.versions),
            makeRfc822Part(section: "2", filename: "attached.eml"),
            makeTextHtmlPart(section: "2.1", html: "<p>Attachment HTML</p>"),
        ]
        let message = makeMessage(parts: parts)
        let result = try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
        // HTML version used, NOT plain version converted
        #expect(result.contains("<p>HTML version</p>"))
        #expect(!result.contains("white-space:pre-wrap"))
        // Attachment included
        #expect(result.contains("Attachment HTML"))
    }
}
