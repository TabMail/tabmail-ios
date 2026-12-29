/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// Unit tests for the provider-agnostic `EmlMarker` builder. IMAP, Gmail, and
/// Exchange all feed this helper — tests here guard the HTML shape that
/// `EmlAttachmentPreview` and `EmailFilter.parseEmlSectionMetadata` consume.
///
/// All content is synthetic.
@Suite("EmlMarker.build — unified marker emission")
struct EmlMarkerBuildTests {

    private func makeEnvelope(
        subject: String? = "Synthetic Subject",
        from: String? = "sender@example.com",
        date: Date? = Date(timeIntervalSince1970: 1_700_000_000),
        to: [String] = ["recipient@example.com"],
        cc: [String] = []
    ) -> EmlMarker.Envelope {
        EmlMarker.Envelope(subject: subject, from: from, date: date, to: to, cc: cc)
    }

    @Test("Marker contains class and filename/partSection attrs")
    func basicMarker() {
        let html = EmlMarker.build(
            filename: "sample.eml",
            partSection: "2",
            envelope: makeEnvelope(),
            bodyHtml: "<p>Body</p>"
        )
        #expect(html.contains("class=\"tm-eml-section\""))
        #expect(html.contains("data-filename=\"sample.eml\""))
        #expect(html.contains("data-part-section=\"2\""))
    }

    @Test("Envelope fields become data-* attributes")
    func envelopeAttributes() {
        let html = EmlMarker.build(
            filename: "x.eml",
            partSection: "abc",
            envelope: makeEnvelope(
                subject: "Hi there",
                from: "a@b.c",
                to: ["to1@example.com", "to2@example.com"],
                cc: ["cc@example.com"]
            ),
            bodyHtml: "<p>x</p>"
        )
        #expect(html.contains("data-subject=\"Hi there\""))
        #expect(html.contains("data-from=\"a@b.c\""))
        #expect(html.contains("data-to=\"to1@example.com, to2@example.com\""))
        #expect(html.contains("data-cc=\"cc@example.com\""))
    }

    @Test("Date attribute uses ISO-8601 format")
    func dateIsoFormat() {
        let html = EmlMarker.build(
            filename: "x.eml",
            partSection: "1",
            envelope: makeEnvelope(date: Date(timeIntervalSince1970: 1_700_000_000)),
            bodyHtml: ""
        )
        // 1700000000 → 2023-11-14T22:13:20Z
        #expect(html.range(of: "data-date=\"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\"", options: .regularExpression) != nil)
    }

    @Test("Missing envelope fields omit their data-* attributes")
    func missingFieldsOmitted() {
        let html = EmlMarker.build(
            filename: "x.eml",
            partSection: "1",
            envelope: EmlMarker.Envelope(subject: nil, from: nil, date: nil, to: [], cc: []),
            bodyHtml: "<p>x</p>"
        )
        #expect(!html.contains("data-subject="))
        #expect(!html.contains("data-from="))
        #expect(!html.contains("data-date="))
        #expect(!html.contains("data-to="))
        #expect(!html.contains("data-cc="))
        // Required attrs are still there
        #expect(html.contains("data-filename=\"x.eml\""))
        #expect(html.contains("data-part-section=\"1\""))
    }

    @Test("Filename with special HTML chars is escaped")
    func filenameEscaped() {
        let html = EmlMarker.build(
            filename: "a&b<c>\"d.eml",
            partSection: "1",
            envelope: makeEnvelope(),
            bodyHtml: ""
        )
        #expect(html.contains("data-filename=\"a&amp;b&lt;c&gt;&quot;d.eml\""))
    }

    @Test("Body passes through extractBodyContent — wrapped in .tm-email-body")
    func bodyWrapping() {
        let html = EmlMarker.build(
            filename: "x.eml",
            partSection: "1",
            envelope: makeEnvelope(),
            bodyHtml: "<html><head><style>.x{color:red}</style></head><body><p>Content</p></body></html>"
        )
        #expect(html.contains("<div class=\"tm-email-body\">"))
        #expect(html.contains("<p>Content</p>"))
        #expect(!html.contains("<style"))
        #expect(!html.contains("<head"))
    }

    @Test("Headers block emitted inside .tm-eml-headers wrapper")
    func headersWrapper() {
        let html = EmlMarker.build(
            filename: "x.eml",
            partSection: "1",
            envelope: makeEnvelope(subject: "S"),
            bodyHtml: ""
        )
        #expect(html.contains("<div class=\"tm-eml-headers\">"))
        #expect(html.contains("<b>Subject:</b> S"))
    }

    @Test("Marker output is consumable by parseEmlSectionMetadata")
    func roundTripThroughParser() {
        let html = EmlMarker.build(
            filename: "nested.eml",
            partSection: "42",
            envelope: makeEnvelope(
                subject: "Test",
                from: "\"Alice\" <alice@example.com>",
                to: ["bob@example.com"],
                cc: ["carol@example.com"]
            ),
            bodyHtml: "<p>body</p>"
        )
        let md = EmailFilter.parseEmlSectionMetadata(html: html, filename: "nested.eml")
        #expect(md != nil)
        #expect(md?.subject == "Test")
        #expect(md?.from == "\"Alice\" <alice@example.com>")
        #expect(md?.toList == "bob@example.com")
        #expect(md?.ccList == "carol@example.com")
        #expect(md?.partSection == "42")
    }

    @Test("Output is consumable by stripEmbeddedEmlSections")
    func stripRemovesOutput() {
        let html = "<p>Main</p>" + EmlMarker.build(
            filename: "x.eml",
            partSection: "1",
            envelope: makeEnvelope(),
            bodyHtml: "<p>Hidden from quotes</p>"
        )
        let stripped = EmailFilter.stripEmbeddedEmlSections(html)
        #expect(stripped.contains("Main"))
        #expect(!stripped.contains("Hidden from quotes"))
        #expect(!stripped.contains("tm-eml-section"))
    }

    @Test("extractBodyContent on fragment wraps in .tm-email-body")
    func extractFragmentWrap() {
        let out = EmlMarker.extractBodyContent(from: "<p>Just a fragment</p>")
        #expect(out == "<div class=\"tm-email-body\"><p>Just a fragment</p></div>")
    }

    /// #2301: an attached email's HTML can close more than it opens, and hold what looks like the mark of its own end.
    @Test("Whatever an attached email's HTML holds, the email's own text is all that its page and its quote show", arguments: 1...3)
    func ownTextIsAllThatIsShown(attached: Int) {
        let pieces = ["<div>", "<div class=\"tm-eml-section\" data-filename=\"x\">", "<div ", "</div>", "</div>", "</div", "<table><tr><td>",
                      "</td></tr></table>", "<p>", "INNER", ">", "<", "<!--", "-->", "<!--[if mso]></div><![endif]-->", "<a title=\"</div>\">",
                      "<a title='", "<textarea>", "</body>", "<style>", "</style>", "<!--tm-eml-end-->", "<!--tm-eml-", "end-->", "\u{301}"]
        for _ in 0..<3_000 {
            let html = (0..<attached).map { section in
                EmlMarker.build(filename: "inner.eml", partSection: "\(section)", envelope: .init(subject: "INNER"),
                                bodyHtml: (0..<Int.random(in: 1...12)).map { _ in pieces.randomElement()! }.joined())
            }
            // An invitation's block stands behind the attached emails.
            let stored = "<p>OWN</p>" + html.joined() + "\u{301}<p>INVITE</p>"
            let quote = EmailFilter.stripEmbeddedEmlSections(stored)
            #expect(Array(quote.unicodeScalars) == Array("<p>OWN</p>\u{301}<p>INVITE</p>".unicodeScalars), "\(html)")
            let page = EmailHTMLWrapper.wrapHTML(stored)
            // By code points: `contains` takes the accent behind OWN's tag as part of its `>` and never finds it.
            let holds = { (text: String) in page.range(of: text, options: .literal) != nil }
            let (own, invite, inner) = (holds("<p>OWN</p>"), holds("<p>INVITE</p>"), holds("INNER"))
            #expect(own && invite && !inner, "\(html)")
        }
    }

    @Test("An attached email's sheet still holds its text")
    func sheetHoldsTheText() throws {
        let stored = "<p>OWN</p>" + EmlMarker.build(filename: "a.eml", partSection: "2", envelope: .init(), bodyHtml: "<p>FIRST</p></div></div></div>")
            + EmlMarker.build(filename: "b.eml", partSection: "3", envelope: .init(), bodyHtml: "<p>SECOND</p>")
        let sheet = try #require(EmailFilter.emlSheetHtml(stored, partSection: "2"))
        let page = EmailHTMLWrapper.wrapHTML(sheet, previewFilename: "a.eml")
        #expect(page.contains("FIRST") && !page.contains("SECOND"))
    }

    /// Written before the end mark, or by a sender: the count of its `<div>`s ends it, and in the page CSS hides it.
    @Test("An attached email stored without an end mark is read as before")
    func withoutEndMark() {
        let old = "<div class=\"tm-eml-section\" data-filename=\"a\"><div>OLD</div></div>"
        let new = EmlMarker.build(filename: "b.eml", partSection: "3", envelope: .init(), bodyHtml: "NEW")
        #expect(EmailFilter.stripEmbeddedEmlSections("<p>OWN</p>\(old)<p>INVITE</p>") == "<p>OWN</p><p>INVITE</p>")
        #expect(EmailHTMLWrapper.wrapHTML("<p>OWN</p>\(old)<p>INVITE</p>").contains("<p>OWN</p>\(old)<p>INVITE</p>"))
        // An end mark that no attached email stands before hides nothing.
        #expect(EmailFilter.stripEmbeddedEmlSections("<p>OWN</p><!--tm-eml-end--><p>MORE</p>\(new)<p>INVITE</p>")
                == "<p>OWN</p><!--tm-eml-end--><p>MORE</p><p>INVITE</p>")
    }

    @Test("extractBodyContent strips <style> even in fragments")
    func extractStripsStyle() {
        let out = EmlMarker.extractBodyContent(from: "<p>A</p><style>.z{}</style><p>B</p>")
        #expect(!out.contains("<style"))
        #expect(out.contains("<p>A</p>"))
        #expect(out.contains("<p>B</p>"))
    }

    @Test("escapeHtml handles &, <, >, \"")
    func escapeHtml() {
        #expect(EmlMarker.escapeHtml("a & b") == "a &amp; b")
        #expect(EmlMarker.escapeHtml("a < b > c") == "a &lt; b &gt; c")
        #expect(EmlMarker.escapeHtml("say \"hi\"") == "say &quot;hi&quot;")
    }

    @Test("embeddedHeadersPlainText format")
    func plainTextHeaders() {
        let text = EmlMarker.embeddedHeadersPlainText(
            envelope: makeEnvelope(subject: "S", from: "F", to: ["T"], cc: ["C"]),
            filename: "z.eml"
        )
        #expect(text.contains("--- z.eml ---"))
        #expect(text.contains("Subject: S"))
        #expect(text.contains("From: F"))
        #expect(text.contains("To: T"))
        #expect(text.contains("CC: C"))
    }
}

/// What `EmlMarker.extractBodyContent` keeps of the HTML of an attached email: every word its sender wrote, wherever it
/// stands, and nothing of a page's own tags and hidden parts. The HTML is what a sender chose, read in the background and in
/// the notification extension without a tap, so no input may trap.
@Suite("EmlMarker.extractBodyContent keeps every word, whatever the page looks like")
struct EmlMarkerBodyContentTests {
    struct Shape: CustomStringConvertible, Sendable {
        let description: String
        let html: String
        /// What stands in the wrapper.
        let kept: String
        init(_ description: String, _ html: String, _ kept: String) {
            self.description = description
            self.html = html
            self.kept = kept
        }
    }

    static let page = "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><title>Hidden</title><style>.hidden{}</style></head>"
        + "<body class=\"c\"><p>Page</p></body></html>"

    static let shapes: [Shape] = [
        // Whole pages, one and more, with words around them.
        Shape("a page", page, "\n<p>Page</p>"),
        Shape("words around a page", "<p>Before</p>\(page)<p>After</p>", "<p>Before</p>\n<p>Page</p><p>After</p>"),
        Shape("a page in a page", "<html><body>Before<div>\(page)</div>After</body></html>", "Before<div>\n<p>Page</p></div>After"),
        Shape("two pages", page + page, "\n<p>Page</p>\n<p>Page</p>"),
        Shape("words after the body", "<html><body>a</body>b</html>c", "abc"),
        Shape("no page", "<p>Fragment</p>", "<p>Fragment</p>"),
        Shape("nothing", "", ""),
        // The body's tags in any number and order.
        Shape("close before open", "</body><body>x", "x"),
        Shape("close before open, other spelling", "</BODY ><BoDy id=\"i\">x", "x"),
        Shape("close before open, in a page", "<html></body><body>x</html>", "x"),
        Shape("open at the end", "</body>x<body>", "x"),
        Shape("close only", "</body>x", "x"),
        Shape("open only", "<body>x", "x"),
        Shape("two opens", "<body><body>x</body></html>", "x"),
        Shape("two closes", "<body>x</body>y</body>", "xy"),
        Shape("two bodies", "<body>x</body><body>y", "xy"),
        // A head left open ends where the words begin.
        Shape("an open head before a body", "<html><head><title>Hidden</title><body>x</body></html>", "x"),
        Shape("an open head before a page", "<head><p>x</p>\(page)", "<p>x</p>\n<p>Page</p>"),
        Shape("an open head, nothing after it", "<head><meta name=\"a\"><p>x</p>", "<p>x</p>"),
        Shape("a head with a tag's text in its style", "<head><style>/*</head><body>*/</style></head>x", "*/x"),
        Shape("a body in an open head, with a head's stray end", "<head><body>a</head>b", "ab"),
        Shape("stray ends of a head", "a</head>b</head>c", "abc"),
        Shape("a title left open in a head", "<html><head><title>Hidden</head><body>x</body></html>", "x"),
        Shape("a style left open in a head", "<p>a</p><head><meta name=\"a\"><style>.hidden{}</head><body>x</body>", "<p>a</p>x"),
        Shape("a comment left open in a head", "<head><!-- hidden</head ><body>x<br>y", "x<br>y"),
        Shape("left open in one head and in the next", "<head><style>.hidden{}</head>a<head><title>Hidden</head>b", "ab"),
        // What a head leaves open ends with it, also when something behind the head would close it.
        Shape("an empty title in a head, and a page with one behind the words",
              "<html><head><title/></head><body><p>My answer.</p>\(page)</body></html>", "<p>My answer.</p>\n<p>Page</p>"),
        Shape("a style left open in a head, and one behind the words",
              "<head><style>.hidden{}</head><body>a<style>.hidden{}</style>b</body>", "ab"),
        Shape("a comment left open in a head, and one behind the words",
              "<head><!-- hidden</head><body>a<!--[if mso]>x<![endif]-->b</body>", "a<!--[if mso]>x<![endif]-->b"),
        Shape("a value left open in a head, and one behind the words",
              "<head><meta content=\"hidden></head><body>a<br class=\"b\">c</body>", "a<br class=\"b\">c"),
        Shape("a page's tags in a head's script", "<head><script>hidden('<body>')</script><title>Hidden</title></head>x", "x"),
        Shape("other elements in a head", "<head><header>hidden</header><body-text>hidden</body-text></head>x", "x"),
        Shape("a head left open, and a tag cut off in its name", "x<head><body", "x"),
        Shape("a loose less-than sign before something left open", "1 <<title>Hidden</head>b", "1 < "),
        // Hidden parts outside a head.
        Shape("a link and a base", "a<link rel=\"stylesheet\" href=\"hidden\">b<base href=\"https://example.com/hidden\">c", "abc"),
        Shape("stray ends of a style, a script and a title", "a</style>b</script>c</title>d", "abcd"),
        Shape("style, script and title", "a<style>.hidden{}</style>b<script>hidden('<p>')</script>c<title>Hidden</title>d", "abcd"),
        Shape("a style left open", "x<style>.hidden{}", "x"),
        Shape("a script left open", "x<script>hidden()</scr", "x"),
        Shape("a comment left open", "x<!-- hidden", "x"),
        Shape("a tag left open", "x<p hidden", "x"),
        Shape("a value left open", "x<a href=\"hidden>y</a>", "x"),
        Shape("an empty title in a drawing", "<svg><title/><path d=\"M0 0\"/></svg><p>a</p>", "<svg><path d=\"M0 0\"/></svg><p>a</p>"),
        Shape("an empty title in a drawing, and a page with one behind the words",
              "<svg><title /></svg><p>a</p>\(page)", "<svg></svg><p>a</p>\n<p>Page</p>"),
        // What only looks like a page's tag.
        Shape("tags in a comment", "a<!--[if mso]><body>hidden</body><![endif]-->b", "a<!--[if mso]><body>hidden</body><![endif]-->b"),
        Shape("tags in a value", "<body title=\"</body>\">a<img alt=\"<body>\">b</body>", "a<img alt=\"<body>\">b"),
        Shape("the shortest comment", "a<!-->b", "a<!-->b"),
        Shape("a comment at the end", "a<!-- b -->", "a<!-- b -->"),
        Shape("other elements", "<header>a</header><body-text>b</body-text>", "<header>a</header><body-text>b</body-text>"),
        Shape("a loose less-than sign", "1 < 2 <<body>!-- x", "1 < 2 < !-- x"),
        Shape("only a less-than sign", "<", "<"),
        Shape("an end without a name before a page's tag", "a</<body>b", "a</<body>b"),
        Shape("an instruction before a page's tag", "a<?b <body>c", "a<?b <body>c"),
    ]

    @Test("Every word stays, and nothing of a page's own", arguments: shapes)
    func keeps(shape: Shape) {
        let out = EmlMarker.extractBodyContent(from: shape.html)
        #expect(out == "<div class=\"tm-email-body\">\(shape.kept)</div>")
        #expect(EmlMarker.extractBodyContent(from: out) == "<div class=\"tm-email-body\">\(out)</div>", "taken again it stays the same")
        #expect(!EmailFilter.htmlToPlainText(out).lowercased().contains("hidden"))
    }

    /// Any order of page pieces is read to its end, and a second time takes nothing more out.
    @Test("Pieces of pages in any order never trap, and a second time takes nothing")
    func anyOrder() {
        let pieces = ["<html>", "</html>", "<head>", "</head>", "<body>", "</body>", "<head", "<body", "<body a='", "<p>", "</p>", "<title>", "<title/>", "</title>",
                      "<style>", "</style>", "<!--", "-->", "<!doctype", "<", "</", "<?", ">", "/", "'", "\"", "&", "word ", "\u{E9}"]
        for _ in 0..<5_000 {
            let html = (0..<Int.random(in: 1...12)).compactMap { _ in pieces.randomElement() }.joined()
            let once = HTMLText.withoutPageTags(html)
            #expect(HTMLText.withoutPageTags(once) == once, "from \(html)")
        }
    }

    @Test("A very long page keeps its first and last words")
    func longPage() {
        let rows = String(repeating: "<tr><td style=\"color:red\">word</td></tr>", count: 50_000)
        let out = EmlMarker.extractBodyContent(from: "First<html><body><table>\(rows)</table></body></html>Last")
        #expect(out == "<div class=\"tm-email-body\">First<table>\(rows)</table>Last</div>")
    }
}
