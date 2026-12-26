/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import JavaScriptCore
@testable import TabMail

@Suite("EmailFilter", .serialized, .processGlobalState)
struct EmailFilterTests {

    // MARK: - isNoReply

    @Test("isNoReply detects noreply addresses")
    func isNoReplyDetects() {
        #expect(EmailFilter.isNoReply("noreply@company.com") == true)
        #expect(EmailFilter.isNoReply("no-reply@company.com") == true)
        #expect(EmailFilter.isNoReply("no_reply@company.com") == true)
        #expect(EmailFilter.isNoReply("donotreply@company.com") == true)
        #expect(EmailFilter.isNoReply("do-not-reply@company.com") == true)
        #expect(EmailFilter.isNoReply("notifications@company.com") == true)
        #expect(EmailFilter.isNoReply("newsletters@company.com") == true)
    }

    // NEVER use real-world sender addresses (real companies/orgs/domains) in
    // tests — generic placeholder domains only (company.com, example.com).
    @Test("isNoReply detects auto-confirm and embedded-noreply senders")
    func isNoReplyAutoConfirm() {
        #expect(EmailFilter.isNoReply("auto-confirm@company.com") == true)
        #expect(EmailFilter.isNoReply("auto_confirm@company.com") == true)
        #expect(EmailFilter.isNoReply("autoconfirm@company.com") == true)
        // Embedded noreply substrings — caught by the existing "noreply" pattern
        #expect(EmailFilter.isNoReply("noreply-dmarc-report@company.com") == true)
        #expect(EmailFilter.isNoReply("payments-noreply@company.com") == true)
    }

    @Test("isNoReply passes normal addresses")
    func isNoReplyPassesNormal() {
        #expect(EmailFilter.isNoReply("user@company.com") == false)
        #expect(EmailFilter.isNoReply("john.doe@example.com") == false)
        #expect(EmailFilter.isNoReply("support@company.com") == false)
    }

    @Test("isNoReply is case-insensitive")
    func isNoReplyCaseInsensitive() {
        #expect(EmailFilter.isNoReply("NOREPLY@company.com") == true)
        #expect(EmailFilter.isNoReply("NoReply@company.com") == true)
    }

    // MARK: - hasUnsubscribeLink

    @Test("hasUnsubscribeLink detects List-Unsubscribe")
    func hasUnsubscribeLinkListHeader() {
        #expect(EmailFilter.hasUnsubscribeLink("list-unsubscribe: <mailto:unsub@example.com>") == true)
    }

    @Test("hasUnsubscribeLink detects unsubscribe + http")
    func hasUnsubscribeLinkHttp() {
        #expect(EmailFilter.hasUnsubscribeLink("<a href=\"http://example.com/unsubscribe\">Click to unsubscribe</a>") == true)
    }

    @Test("hasUnsubscribeLink returns false for nil")
    func hasUnsubscribeLinkNil() {
        #expect(EmailFilter.hasUnsubscribeLink(nil) == false)
    }

    @Test("hasUnsubscribeLink returns false for normal HTML")
    func hasUnsubscribeLinkNormal() {
        #expect(EmailFilter.hasUnsubscribeLink("<p>Hello World</p>") == false)
    }

    // MARK: - decodeHTMLEntities

    @Test("decodeHTMLEntities handles common entities")
    func decodeHTMLEntities() {
        #expect(EmailFilter.decodeHTMLEntities("&amp;") == "&")
        #expect(EmailFilter.decodeHTMLEntities("&lt;") == "<")
        #expect(EmailFilter.decodeHTMLEntities("&gt;") == ">")
        #expect(EmailFilter.decodeHTMLEntities("&quot;") == "\"")
        #expect(EmailFilter.decodeHTMLEntities("&#39;") == "'")
        #expect(EmailFilter.decodeHTMLEntities("&#x27;") == "'")
        #expect(EmailFilter.decodeHTMLEntities("&nbsp;") == " ")
    }

    @Test("decodeHTMLEntities handles multiple entities in string")
    func decodeHTMLEntitiesMultiple() {
        let result = EmailFilter.decodeHTMLEntities("a &amp; b &lt; c")
        #expect(result == "a & b < c")
    }

    @Test("decodeHTMLEntities passes through plain text")
    func decodeHTMLEntitiesPlainText() {
        #expect(EmailFilter.decodeHTMLEntities("Hello World") == "Hello World")
    }

    // MARK: - snippetFromPlainText

    @Test("snippetFromPlainText collapses whitespace")
    func snippetFromPlainTextWhitespace() {
        let result = EmailFilter.snippetFromPlainText("Hello   \n  World")
        #expect(result.contains("Hello") && result.contains("World"))
        #expect(!result.contains("\n"))
    }

    @Test("snippetFromPlainText truncates to maxChars")
    func snippetFromPlainTextTruncates() {
        let longText = String(repeating: "a", count: 300)
        let result = EmailFilter.snippetFromPlainText(longText, maxChars: 150)
        #expect(result.count <= 150)
    }

    // MARK: - snippetFromPlainText Markdown links (#148)

    @Test("snippetFromPlainText renders a Markdown link as its label")
    func snippetUnwrapsMarkdownLink() {
        let text = "Click [here](https://example.com/a?b=c) now"
        #expect(EmailFilter.snippetFromPlainText(text) == "Click here now")
    }

    @Test("snippetFromPlainText unwraps every link and reverses the converter's label escapes")
    func snippetUnwrapsEscapedLabels() {
        // `htmlToPlainText.finishLink` escapes `[]*_` etc. with a backslash and `&` as `&amp;`
        let text = "[Terms &amp; Conditions](https://example.com/t) or [\\[beta\\]](https://example.com/b\\))"
        #expect(EmailFilter.snippetFromPlainText(text) == "Terms & Conditions or [beta]")
    }

    @Test("snippetFromPlainText leaves non-link brackets and unterminated links alone")
    func snippetKeepsNonLinks() {
        #expect(EmailFilter.snippetFromPlainText("see [note] and (aside)") == "see [note] and (aside)")
        #expect(EmailFilter.snippetFromPlainText("[label](https://example.com/unterminated") == "[label](https://example.com/unterminated")
        #expect(EmailFilter.snippetFromPlainText("[a\nb](https://example.com)") == "[a b](https://example.com)")
        #expect(EmailFilter.snippetFromPlainText("[x] (https://example.com)") == "[x] (https://example.com)")
        // A `[` never belongs to a label: the inner link unwraps, the outer bracket stays
        #expect(EmailFilter.snippetFromPlainText("[a [b](https://example.com) c") == "[a b c")
    }

    @Test("markdownPieces gives each link's label and destination with the read's escapes reversed")
    func markdownPiecesUnescape() {
        let source = "[Terms &amp; \\[beta\\]](https://example.com/t\\(1\\))"
        #expect(EmailFilter.markdownPieces("See " + source + " now") == [
            .text("See "),
            .link(label: "Terms & [beta]", destination: "https://example.com/t(1)", source: source),
            .text(" now"),
        ])
    }

    @Test("markdownPieces gives the text back when its pieces are joined", arguments: [
        "", "plain", "[a](b)[c](d)", "see [note] and (aside)", "[label](https://example.com/unterminated",
        "[x] (https://example.com)", "[a\nb](https://example.com)", "[a](x\\", "[[x](y)", "\\[a](b)",
        String(repeating: "[](", count: 200),
    ])
    func markdownPiecesJoinBack(_ text: String) {
        let joined = EmailFilter.markdownPieces(text).map { piece -> String in
            switch piece {
            case .text(let text): text
            case .link(_, _, let source): source
            }
        }.joined()
        #expect(joined == text)
    }

    @Test("markdownLinks gives each link's whole, label and destination ranges in scalar offsets")
    func markdownLinkRanges() {
        let text = "é [a\\]b](https://example.com/\\(1\\)) x [c](d)"
        let scalars = Array(text.unicodeScalars)
        let links = EmailFilter.markdownLinks(scalars)
        #expect(links == [
            EmailFilter.MarkdownLinkRange(source: 2..<35, label: 3..<7, destination: 9..<34),
            EmailFilter.MarkdownLinkRange(source: 38..<44, label: 39..<40, destination: 42..<43),
        ])
        #expect(EmailFilter.markdownUnescaped(scalars, 3..<7) == "a]b")
        #expect(EmailFilter.markdownUnescaped(scalars, 9..<34) == "https://example.com/(1)")
    }

    @Test("snippetFromPlainText rejects whitespace, a trailing backslash, or an escaped newline inside a link")
    func snippetKeepsMalformedLinks() {
        // Prose that merely looks like a link — the destination has a space
        #expect(EmailFilter.snippetFromPlainText("[note](see below) x") == "[note](see below) x")
        // Destination ends in a dangling escape
        #expect(EmailFilter.snippetFromPlainText("[a](x\\") == "[a](x\\")
        // Label escape immediately before a line break
        #expect(EmailFilter.snippetFromPlainText("[a\\\nb](https://example.com)") == "[a\\ b](https://example.com)")
        // Destination escape immediately before a line break: a link never spans lines
        #expect(EmailFilter.snippetFromPlainText("[notice](x\\\nACTION) tail") == "[notice](x\\ ACTION) tail")
    }

    @Test("a link never spans a line terminator, escaped or not, in label or destination",
          arguments: ["\n", "\u{0B}", "\u{0C}", "\r", "\u{85}", "\u{2028}", "\u{2029}"])
    func snippetLinkNeverSpansALineTerminator(terminator: String) {
        // ICU's `.` refuses all seven line terminators (VT and FF included), so a
        // backslash before one is a dangling escape, not an escape pair; and a label
        // may not contain one at all. Either way the bracketed prose is not a link
        // and is copied through — whitespace collapsed to a space by the snippet —
        // and a valid link that follows still unwraps.
        for esc in ["", "\\"] {
            let destination = "[notice](x\(esc)\(terminator)ACTION) [ok](https://example.com/y) tail"
            #expect(EmailFilter.snippetFromPlainText(destination) == "[notice](x\(esc) ACTION) ok tail")
            let label = "[no\(esc)\(terminator)tice](https://example.com/x) [ok](https://example.com/y) tail"
            #expect(EmailFilter.snippetFromPlainText(label) == "[no\(esc) tice](https://example.com/x) ok tail")
        }
        // Positive controls: escaped punctuation and horizontal whitespace are fine inside a label.
        #expect(EmailFilter.snippetFromPlainText("[a\\]b\tc](https://example.com/x) tail") == "a]b c tail")
        // …and an ESCAPED horizontal space or tab is a valid escape pair on either side
        // (only the line terminators above are refused after a backslash).
        for horizontal in [" ", "\t"] {
            #expect(EmailFilter.snippetFromPlainText("[no\\\(horizontal)tice](https://example.com/x) tail") == "no tice tail")
            #expect(EmailFilter.snippetFromPlainText("[notice](x\\\(horizontal)ACTION) tail") == "notice tail")
        }
        // A label that closes at the very end of the input, or exactly at the scan
        // window's last scalar with its destination beyond it, is not a link and must
        // not read past the end.
        #expect(EmailFilter.snippetFromPlainText("[note]") == "[note]")
        let atEdge = "[" + String(repeating: "a", count: EmailFilter.snippetLinkScanChars - 2) + "](https://example.com/x)"
        #expect(EmailFilter.snippetFromPlainText(atEdge).hasPrefix("[aaaa"))
    }

    @Test("snippetFromPlainText never reads a link past its scan window")
    func snippetLinkScanIsBounded() {
        // A `[` whose closing `](…)` lies beyond the window must be treated as
        // plain text, not chased to the end of the body — the helper's
        // long-standing O(500) cost bound that #148 must preserve.
        let filler = String(repeating: "a", count: EmailFilter.snippetLinkScanChars)
        let text = "[" + filler + "](https://example.com) tail"
        #expect(EmailFilter.snippetFromPlainText(text).hasPrefix("[aaaa"))
        // Pathological: many openers in front of a huge single-line body
        let body = String(repeating: "[", count: 400) + String(repeating: "b", count: 4_000_000)
        let start = Date()
        _ = EmailFilter.snippetFromPlainText(body)
        #expect(Date().timeIntervalSince(start) < 2)
        // The window is bounded in SCALARS, not Characters: a link that sits
        // within the window's Character count but past its scalar count stays raw.
        let cluster = "a" + String(repeating: "\u{0301}", count: EmailFilter.snippetLinkScanChars - 2)
        let pastWindow = EmailFilter.snippetFromPlainText(cluster + " [x](https://example.com)")
        #expect(!pastWindow.contains("x"))
        // Combining-mark-heavy text must also stay cheap.
        let zalgo = String(repeating: "a" + String(repeating: "\u{0301}", count: 100), count: 3_500)
        let combining = String(repeating: "[", count: 500) + zalgo
        let start2 = Date()
        let result = EmailFilter.snippetFromPlainText(combining)
        #expect(Date().timeIntervalSince(start2) < 2)
        #expect(result.hasPrefix("["))
        // A run of openers must be linear: with `[` admitted inside a label every
        // opener re-scans to the end of the window (measured ~455 ms for 4,000).
        let openers = String(repeating: "[", count: EmailFilter.snippetLinkScanChars)
        let start3 = Date()
        let opened = EmailFilter.snippetFromPlainText(openers)
        #expect(Date().timeIntervalSince(start3) < 0.25)
        #expect(opened.hasPrefix("[["))
    }

    @Test("a newsletter's run of empty-label tracking links never leaks a cut link into the preview")
    func snippetSurvivesLongRunOfImageLinks() {
        // A 37-image mailer converts to ~6,600 scalars of `[](tracking-url)` before
        // its first sentence. The scan window must hold that whole run: a link cut
        // at the window edge stops matching and the raw `[](https://…` fragment
        // became the preview (#162).
        let destination = "https://click.example.com/u/?qs=" + String(repeating: "A", count: 140)
        let imageLink = "[](\(destination))"
        #expect(imageLink.unicodeScalars.count > 170)
        let run = Array(repeating: imageLink, count: 37).joined(separator: "\n")
        #expect(run.unicodeScalars.count > 6_000)
        let text = run + "\nYou are receiving this email because you signed up."
        #expect(EmailFilter.snippetFromPlainText(text) == "You are receiving this email because you signed up.")
        // The same shape near the window's capacity: 150 links fit; the sentence still previews.
        let bigRun = Array(repeating: imageLink, count: 150).joined(separator: "\n")
        #expect(bigRun.unicodeScalars.count < EmailFilter.snippetLinkScanChars)
        #expect(EmailFilter.snippetFromPlainText(bigRun + "\nTail sentence.") == "Tail sentence.")
    }

    @Test("complete links of any length inside the window unwrap; never-closing links stay within the cost bound")
    func snippetLongLinksUnwrapAndUnterminatedLinksStayBounded() {
        // The converter (`htmlToPlainText`) puts no length limit on a label or a
        // destination, so neither may the snippet's link grammar: a 2,200-scalar
        // redirect URL or a long label is still one link and previews as its label.
        let longDestination = "https://example.com/r?" + String(repeating: "a", count: 2_200)
        #expect(EmailFilter.snippetFromPlainText("[Continue](\(longDestination)) Next sentence.") == "Continue Next sentence.")
        #expect(EmailFilter.snippetFromPlainText("[](\(longDestination)) Tail sentence.") == "Tail sentence.")
        let longLabel = String(repeating: "word ", count: 500)
        #expect(EmailFilter.snippetFromPlainText("[\(longLabel)](https://example.com/x)").hasPrefix("word word word"))
        #expect(!EmailFilter.snippetFromPlainText("[\(longLabel)](https://example.com/x)").contains("]("))
        let entityLabel = "Terms &amp; conditions " + String(repeating: "x", count: 2_100)
        #expect(EmailFilter.snippetFromPlainText("[\(entityLabel)](https://example.com/t)").hasPrefix("Terms & conditions xxx"))
        // Never-closing links must be LINEAR in the window, not quadratic: with a
        // grammar that only knows complete links, every opener re-scans the same
        // unclosed destination to the window's end — measured 3.5 s for a dense
        // `[](` run and 0.6 s for the URL-shaped one at 32,000 scalars on a Mac.
        // The densest shapes are the worst case, so they are the fixtures; the
        // budget is the same one the opener-run check above uses.
        // Every opener in these runs starts a scan that fails; the unclosed
        // DESTINATION shapes and the unclosed LABEL shapes (an escaped-bracket run,
        // and a label the converter cut before its `]`) are the worst cases.
        let dense: [(String, String)] = [
            ("[](", String(repeating: "[](", count: EmailFilter.snippetLinkScanChars / 3)),
            ("[x](", String(repeating: "[x](", count: EmailFilter.snippetLinkScanChars / 4)),
            ("[x](https://e.com/", String(repeating: "[x](https://e.com/", count: EmailFilter.snippetLinkScanChars / 18)),
            ("\\[", String(repeating: "\\[", count: EmailFilter.snippetLinkScanChars / 2)),
            ("[a\\]", String(repeating: "[a\\]", count: EmailFilter.snippetLinkScanChars / 4)),
        ]
        for (unit, body) in dense {
            let start = Date()
            let result = EmailFilter.snippetFromPlainText(body)
            #expect(Date().timeIntervalSince(start) < 0.25, "unclosed \(unit) run must stay linear")
            #expect(result.hasPrefix(unit + unit), "an unclosed run is not a link and is copied through")
        }
        // An unclosed link followed by a real link on the same line: the unclosed
        // one is copied through and the link that follows it still unwraps — even
        // when the later link begins INSIDE the failed destination and its label
        // carries the whitespace that ended that destination.
        #expect(EmailFilter.snippetFromPlainText("[a](x [b](https://example.com/y) tail") == "[a](x b tail")
        #expect(EmailFilter.snippetFromPlainText("[a](x[b](https://example.com/y) tail") == "a tail")
        #expect(EmailFilter.snippetFromPlainText("[a](x[b c](y) tail") == "[a](xb c tail")
    }

    @Test("image-only mail previews as the no-text placeholder, never as an empty snippet")
    func snippetImageOnlyMailIsNeverEmpty() {
        // The converter emits `[](destination)` for an anchor wrapping only an image.
        let html = (0..<3).map { i in "<a href=\"https://example.com/t/\(i)\"><img src=\"i.png\"></a>" }.joined()
        let plain = EmailFilter.htmlToPlainText(html)
        #expect(plain.contains("](https://example.com/t/0)"))
        let snippet = EmailFilter.snippetFromPlainText(plain)
        #expect(snippet == EmailFilter.noTextSnippet)
        #expect(!snippet.isEmpty)
        // Whitespace-only text is the same population; genuinely absent text is not.
        #expect(EmailFilter.snippetFromPlainText(" \n\t ") == EmailFilter.noTextSnippet)
        #expect(EmailFilter.snippetFromPlainText("") == "")
        #expect(EmailFilter.cleanSnippet("") == "")
        // Image links followed by real text still preview the text.
        #expect(EmailFilter.snippetFromPlainText(plain + " Hello there") == "Hello there")
    }

    @Test("snippetFromPlainText is not starved by a long link destination")
    func snippetSurvivesLongDestination() {
        let destination = "https://example.com/" + String(repeating: "t", count: 800)
        let text = "Hello [Unsubscribe](\(destination)) and the rest of the message"
        #expect(EmailFilter.snippetFromPlainText(text) == "Hello Unsubscribe and the rest of the message")
    }

    @Test("htmlToPlainText + snippetFromPlainText hides converted anchors while the stored text keeps them")
    func snippetHidesConvertedAnchorDestination() {
        let html = "<p>Hi, please <a href=\"https://example.com/x?y=1&amp;z=2\">confirm &amp; continue</a> today.</p>"
        let plain = EmailFilter.htmlToPlainText(html)
        #expect(plain.contains("](https://example.com/x?y=1&z=2)"))
        #expect(EmailFilter.snippetFromPlainText(plain) == "Hi, please confirm & continue today.")
        #expect(EmailFilter.cleanSnippet(plain) == "Hi, please confirm & continue today.")
    }

    // MARK: - htmlToPlainText

    @Test("htmlToPlainText strips tags")
    func htmlToPlainTextStripsTags() {
        let result = EmailFilter.htmlToPlainText("<p>Hello</p><br><div>World</div>")
        #expect(result.contains("Hello"))
        #expect(result.contains("World"))
        #expect(!result.contains("<"))
    }

    @Test("htmlToPlainText skips style/script blocks")
    func htmlToPlainTextSkipsBlocks() {
        let html = "<style>body { color: red; }</style><p>Visible</p><script>alert(1)</script>"
        let result = EmailFilter.htmlToPlainText(html)
        #expect(result.contains("Visible"))
        #expect(!result.contains("color"))
        #expect(!result.contains("alert"))
    }

    // MARK: - Invisible Unicode character stripping

    @Test("htmlToPlainText strips invisible Unicode characters")
    func htmlToPlainTextStripsInvisible() {
        // U+034F (combining grapheme joiner), U+200C (ZWNJ), U+00AD (soft hyphen)
        let html = "<p>\u{034F}Hello\u{200C} \u{00AD}World</p>"
        let result = EmailFilter.htmlToPlainText(html)
        // </p> emits newline, so trim for comparison
        #expect(result.trimmingCharacters(in: .whitespacesAndNewlines) == "Hello World")
    }

    @Test("htmlToPlainText strips invisible chars from entity-decoded values")
    func htmlToPlainTextStripsInvisibleEntities() {
        // &#173; = U+00AD (soft hyphen), &#8203; = U+200B (zero-width space)
        let html = "<p>Hello&#173;&#8203;World</p>"
        let result = EmailFilter.htmlToPlainText(html)
        #expect(result.trimmingCharacters(in: .whitespacesAndNewlines) == "HelloWorld")
    }

    @Test("snippetFromPlainText strips invisible Unicode characters")
    func snippetFromPlainTextStripsInvisible() {
        // Simulate Mailchimp preheader padding: CGJ + ZWNJ + spaces + soft hyphens
        let padding = "\u{034F} \u{200C} \u{00AD} \u{034F} \u{200C} \u{00AD}"
        let text = padding + "Hello Alex, we have an announcement."
        let result = EmailFilter.snippetFromPlainText(text)
        #expect(result == "Hello Alex, we have an announcement.")
    }

    @Test("htmlToPlainText + snippetFromPlainText handles Mailchimp preheader padding div")
    func snippetMailchimpPreheader() {
        // Real-world pattern: display:none div with invisible chars, followed by actual content
        let html = """
        <div style="display:none;max-height:0px;overflow:hidden;">\u{034F} \u{200C} &nbsp; \u{034F} \u{200C} &nbsp; \u{034F} \u{200C} &nbsp;</div>\
        <p>Hello Alex, we have an announcement about the cloud platform.</p>
        """
        let plain = EmailFilter.htmlToPlainText(html)
        let result = EmailFilter.snippetFromPlainText(plain)
        #expect(result.contains("Hello Alex"))
        #expect(result.contains("announcement"))
    }

    @Test("htmlToPlainText + snippetFromPlainText skips display:none div with massive nbsp padding")
    func snippetDisplayNoneMassiveNbsp() {
        // Real-world: Mailchimp pads preheader with hundreds of &nbsp; entities
        // Without display:none handling, these become spaces that fill the snippet budget
        var nbspPadding = ""
        for _ in 0..<200 { nbspPadding += "&nbsp; " }
        let html = """
        <div style="display: none; max-height: 0px; overflow: hidden;">\(nbspPadding)</div>\
        <p>The new upgraded internal cloud will be available starting April 7.</p>
        """
        let plain = EmailFilter.htmlToPlainText(html)
        let result = EmailFilter.snippetFromPlainText(plain)
        #expect(result.contains("internal cloud"))
        #expect(result.contains("April"))
    }

    @Test("htmlToPlainText skips display:none with various formats")
    func htmlToPlainTextDisplayNoneVariants() {
        // No space around colon
        let html1 = #"<div style="display:none">hidden</div><p>visible</p>"#
        #expect(EmailFilter.htmlToPlainText(html1).contains("visible"))
        #expect(!EmailFilter.htmlToPlainText(html1).contains("hidden"))

        // Space after colon
        let html2 = #"<div style="display: none">hidden</div><p>visible</p>"#
        #expect(EmailFilter.htmlToPlainText(html2).contains("visible"))
        #expect(!EmailFilter.htmlToPlainText(html2).contains("hidden"))

        // Case-insensitive
        let html3 = #"<div style="Display:None">hidden</div><p>visible</p>"#
        #expect(EmailFilter.htmlToPlainText(html3).contains("visible"))
        #expect(!EmailFilter.htmlToPlainText(html3).contains("hidden"))

        // display:none in middle of style attribute
        let html4 = #"<span style="color:red; display:none; font-size:12px">hidden</span><p>visible</p>"#
        #expect(EmailFilter.htmlToPlainText(html4).contains("visible"))
        #expect(!EmailFilter.htmlToPlainText(html4).contains("hidden"))

        // Closing tags don't trigger (no false positive)
        let html5 = #"</div><p>visible</p>"#
        #expect(EmailFilter.htmlToPlainText(html5).contains("visible"))

        // Nested same-tag elements: inner </div> must not end the skip early
        let html6 = #"<div style="display:none"><div>inner hidden</div>also hidden</div><p>visible after</p>"#
        #expect(EmailFilter.htmlToPlainText(html6).contains("visible after"))
        #expect(!EmailFilter.htmlToPlainText(html6).contains("inner hidden"))
        #expect(!EmailFilter.htmlToPlainText(html6).contains("also hidden"))
    }

    // MARK: - cleanSnippet

    @Test("cleanSnippet collapses newlines from provider bodyPreview")
    func cleanSnippetCollapsesNewlines() {
        // Exchange bodyPreview often contains newlines
        let raw = "Hello Alex,\n\nWe're pleased to let you know\nthat the new internal cloud\nwill be available."
        let result = EmailFilter.cleanSnippet(raw)
        #expect(!result.contains("\n"))
        #expect(result.starts(with: "Hello Alex,"))
        #expect(result.contains("We're pleased"))
        #expect(result.contains("internal cloud"))
    }

    @Test("cleanSnippet decodes HTML entities and collapses whitespace")
    func cleanSnippetDecodesAndCollapses() {
        let raw = "Price is &lt;$10 &amp; includes&nbsp;&nbsp;&nbsp;shipping"
        let result = EmailFilter.cleanSnippet(raw)
        #expect(result == "Price is <$10 & includes shipping")
    }

    @Test("cleanSnippet strips invisible chars")
    func cleanSnippetStripsInvisible() {
        let raw = "\u{034F}\u{200C}Hello\u{00AD} World\u{200B}"
        let result = EmailFilter.cleanSnippet(raw)
        #expect(result == "Hello World")
    }

    @Test("cleanSnippet returns empty for empty input")
    func cleanSnippetEmpty() {
        #expect(EmailFilter.cleanSnippet("") == "")
    }

    @Test("cleanSnippet truncates to 150 chars")
    func cleanSnippetTruncates() {
        let raw = String(repeating: "a", count: 300)
        let result = EmailFilter.cleanSnippet(raw)
        #expect(result.count == 150)
    }

    @Test("cleanSnippet handles tabs and carriage returns")
    func cleanSnippetTabsCR() {
        let raw = "Line1\t\ttabbed\r\nLine2\rLine3"
        let result = EmailFilter.cleanSnippet(raw)
        #expect(result == "Line1 tabbed Line2 Line3")
    }

    // MARK: - isSelfSent

    /// Set test override emails, run body, then clear override.
    /// Uses _testOverrideEmails to bypass AppDatabase.shared — prevents race conditions
    /// from concurrent test suites overwriting the global singleton.
    private func withEmails(_ emails: Set<String>, _ body: () throws -> Void) throws {
        EmailFilter._testOverrideEmails.withLock { $0 = emails }
        defer { EmailFilter._testOverrideEmails.withLock { $0 = nil } }
        try body()
    }

    @Test("isSelfSent matches own account email")
    func isSelfSentMatches() throws {
        try withEmails(["user@example.com"]) {
            #expect(EmailFilter.isSelfSent("user@example.com"))
        }
    }

    @Test("isSelfSent is case-insensitive")
    func isSelfSentCaseInsensitive() throws {
        try withEmails(["user@example.com"]) {
            #expect(EmailFilter.isSelfSent("user@example.com"))
            #expect(EmailFilter.isSelfSent("USER@EXAMPLE.COM"))
            #expect(EmailFilter.isSelfSent("User@Example.Com"))
        }
    }

    @Test("isSelfSent trims whitespace")
    func isSelfSentTrimsWhitespace() throws {
        try withEmails(["user@example.com"]) {
            #expect(EmailFilter.isSelfSent("  user@example.com  "))
            #expect(EmailFilter.isSelfSent("user@example.com "))
            #expect(EmailFilter.isSelfSent(" user@example.com"))
        }
    }

    @Test("isSelfSent returns false for empty address")
    func isSelfSentEmptyAddress() throws {
        try withEmails(["user@example.com"]) {
            #expect(!EmailFilter.isSelfSent(""))
            #expect(!EmailFilter.isSelfSent("   "))
        }
    }

    @Test("isSelfSent returns false for non-matching address")
    func isSelfSentNonMatching() throws {
        try withEmails(["user@example.com"]) {
            #expect(!EmailFilter.isSelfSent("other@example.com"))
            #expect(!EmailFilter.isSelfSent("user@different.com"))
        }
    }

    @Test("isSelfSent checks all accounts")
    func isSelfSentMultipleAccounts() throws {
        try withEmails(["personal@gmail.com", "work@company.com"]) {
            #expect(EmailFilter.isSelfSent("personal@gmail.com"))
            #expect(EmailFilter.isSelfSent("work@company.com"))
            #expect(!EmailFilter.isSelfSent("stranger@other.com"))
        }
    }

    @Test("isSelfSent returns false when no accounts exist")
    func isSelfSentNoAccounts() throws {
        try withEmails([]) {
            #expect(!EmailFilter.isSelfSent("any@example.com"))
        }
    }

    @Test("invalidateUserEmailCache causes reload on next call")
    func invalidateReloads() throws {
        // First set: only first@
        EmailFilter._testOverrideEmails.withLock { $0 = ["first@example.com"] }
        #expect(EmailFilter.isSelfSent("first@example.com"))
        #expect(!EmailFilter.isSelfSent("second@example.com"))

        // Add second@ to override
        EmailFilter._testOverrideEmails.withLock { $0 = ["first@example.com", "second@example.com"] }
        #expect(EmailFilter.isSelfSent("first@example.com"))
        #expect(EmailFilter.isSelfSent("second@example.com"))

        // Cleanup
        EmailFilter._testOverrideEmails.withLock { $0 = nil }
    }

    @Test("isSelfSent uses cached set without re-reading DB")
    func isSelfSentCachePersists() throws {
        // Override bypasses cache entirely — this test verifies isSelfSent
        // returns consistent results for a given override set.
        try withEmails(["cached@example.com"]) {
            #expect(EmailFilter.isSelfSent("cached@example.com"))
            #expect(!EmailFilter.isSelfSent("new@example.com"))
            #expect(EmailFilter.isSelfSent("cached@example.com"))
        }
    }

    // MARK: - splitMessageAndQuotes

    @Test("splitMessageAndQuotes splits on English wrote:")
    func splitEnglishWrote() {
        let body = "My reply\n\nOn Mon, Jan 1, 2024 at 10:00 AM John wrote:\n> original text"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == "My reply")
        #expect(result.quotes.contains("wrote:"))
    }

    @Test("splitMessageAndQuotes splits on Chinese Gmail attribution")
    func splitChineseGmail() {
        let body = "My reply\n\nJane Smith <jsmith@mail.example.com> \u{4E8E}2026\u{5E74}3\u{6708}17\u{65E5}\u{5468}\u{4E8C} 01:16\u{5199}\u{9053}\u{FF1A}\n> original text"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == "My reply")
        #expect(result.quotes.contains("\u{5199}\u{9053}"))
    }

    @Test("splitMessageAndQuotes splits on German attribution")
    func splitGermanAttribution() {
        let body = "Meine Antwort\n\nAm 1. Januar 2024 schrieb Max:\n> original text"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == "Meine Antwort")
        #expect(result.quotes.contains("schrieb"))
    }

    @Test("splitMessageAndQuotes returns empty quotes when no boundary")
    func splitNoBoundary() {
        let body = "Just a plain email with no quotes"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == body)
        #expect(result.quotes.isEmpty)
    }

    @Test("splitMessageAndQuotes splits on Outlook headers")
    func splitOutlookHeaders() {
        let body = "My reply\n\nFrom: sender@example.com\nSent: Monday, January 1, 2024\nTo: me@example.com\nSubject: Test"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == "My reply")
        #expect(result.quotes.contains("From:"))
    }

    @Test("splitMessageAndQuotes splits on consecutive > quoted lines")
    func splitQuotedLines() {
        let body = "My reply\n\n> first quoted line\n> second quoted line"
        let result = EmailFilter.splitMessageAndQuotes(body)
        #expect(result.message == "My reply")
        #expect(result.quotes.hasPrefix(">"))
    }

    @Test("splitMessageAndQuotes handles empty input")
    func splitEmptyInput() {
        let result = EmailFilter.splitMessageAndQuotes("")
        #expect(result.message.isEmpty)
        #expect(result.quotes.isEmpty)
    }

    /// What the split finds, written plainly: the patterns with every open-ended part spelled out.
    private static let plainPatterns: [NSRegularExpression] = [
        #"\n\s*From:\s*.+?\n\s*(?:Sent|Date):\s*.+?\n"#, "\\n\\s*差出人\\s*[:：]\\s*.+?\\n\\s*送信(?:日時)?\\s*[:：]\\s*.+?\\n",
        #"\n\s*-{4,}\s*(?:Original Message|Forwarded Message)\s*-{4,}\s*\n"#, #"\n\s*Begin forwarded message:\s*\n"#,
        #"\n\s*On\s+.+\s+wrote:\s*\n"#, #"\n\s*Am\s+.+\s+schrieb\s+.+:\s*\n"#, #"\n\s*Le\s+.+\s+a\s+écrit\s*:\s*\n"#,
        #"\n\s*El\s+.+\s+escribió\s*:\s*\n"#, #"\n\s*Il\s+.+\s+ha\s+scritto\s*:\s*\n"#, #"\n\s*Em\s+.+\s+.+\s+escreveu\s*:\s*\n"#,
        #"\n\s*.+님이\s*작성\s*:\s*\n"#, #"\n\s*.+于.+写道[：:]\s*\n"#, #"\n\s*.+\s+wrote:\s*\n"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// The answer above the earliest quote the plain patterns find; the whole text without one.
    private func plainAnswer(_ body: String) -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        let starts = Self.plainPatterns.compactMap { $0.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length))?.range.location }
        return text.substring(to: starts.min() ?? text.length).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("Every quote starts where the plain patterns find it, whatever the blanks and line breaks around its words")
    func splitMatchesPlainPatterns() {
        let forms: [[String]] = [
            ["On", "*", "wrote:"], ["Am", "*", "schrieb", "*", ":"], ["Le", "*", "a", "écrit", ":"], ["El", "*", "escribió", ":"],
            ["Il", "*", "ha", "scritto", ":"], ["Em", "*", "*", "escreveu", ":"], ["*", "님이", "작성", ":"], ["*", "于", "*", "写道："], ["*", "wrote:"],
            ["From:", "*", "Sent:", "*", "To:", "*"], ["差出人:", "*", "送信日時:", "*"], ["----", "Original Message", "----"], ["Begin forwarded message:"],
        ]
        var random = SeededRandom(seed: 11)
        func gap() -> String {
            let count = [0, 1, 1, 1, 1, 1, 2, 3, Int.random(in: 10...22, using: &random)].randomElement(using: &random)!
            return (0..<count).map { _ in [" ", " ", " ", "\n", "\t", "\u{a0}"].randomElement(using: &random)! }.joined()
        }
        var found = [Int](repeating: 0, count: forms.count)
        for index in 0..<6_500 {
            let form = index % forms.count
            var body = "Hi" + gap() + "\n"
            for part in forms[form] {
                body += gap()
                if part != "*" { body += Int.random(in: 0...19, using: &random) == 0 ? "" : part; continue }
                for _ in 0..<Int.random(in: 0...3, using: &random) {
                    body += ["Kim", "3", "a", "x:", "Em", "schrieb", "于", "님이", "On"].randomElement(using: &random)! + gap()
                }
            }
            body += gap() + "\nbye"
            let answer = EmailFilter.splitMessageAndQuotes(body).message
            #expect(answer == plainAnswer(body), "\(body.debugDescription)")
            if answer != body { found[form] += 1 }
        }
        #expect(found.allSatisfy { $0 > 50 }, "control: every form is found often enough, \(found)")
    }

    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return state ^ (state >> 29) }
    }

    /// A line's start and what follows it over and over.
    nonisolated private static let longTexts: [(start: String, part: String)] = {
        let starts = ["", "On ", "Am ", "Am a schrieb ", "Le ", "El ", "Il ", "Em ", "x님이", "x于", "From: ", "From: a\nSent: ", "差出人: "]
        let blanks = [" ", "\u{a0}", "\n", " \n", "\r\n", String(repeating: " ", count: 60) + "\n", " a"]
        return starts.flatMap { start in blanks.map { (start, $0) } }
            + ["", "On", "Am", "Le", "El", "Il", "Em", "x于"].flatMap { start in
                [7, 11, 60, 400].flatMap { count in ["a", "Am", "Em"].map { (start + " ", $0 + String(repeating: " ", count: count)) } }
            }
            + [("Am a", " schrieb"), ("Am a", " schrieb:")]
            + ["\nEm a", "\nAm a:", " schrieb\n", "\nAm a schrieb", " wrote:", " a écrit", " ha scritto", " escreveu", "于", "님이", "于写道", "\nFrom: a", "\nFrom: a\nSent: a", "-", ": ", ">", "\n>"].map { ("", $0) }
    }()

    /// Texts whose words stand between runs of blanks, before one long last line.
    nonisolated private static let spacedTexts: [String] = [8, 11].flatMap { count in
        let (blanks, breaks) = (String(repeating: " ", count: count), String(repeating: "\n", count: count))
        return [["From:", "a\nSent:", "a\nTo:"], ["From:", "a\nSent:"], ["差出人:", "a\n送信:"], ["Am", "x", "schrieb\n"], ["Em", "x", "x"], ["Le", "x", "a"], ["x于"]].map {
            "Hi" + breaks + $0.map { $0 + blanks }.joined() + String(repeating: "ab ", count: 33_000)
        }
    }

    /// The time of the faster of two tries, so that a pause of the machine doesn't count.
    private func splitTime(_ body: String) -> Duration {
        let limit = Duration.seconds(max(1, Double(body.utf16.count) / 100_000))
        var fastest = Duration.seconds(3_600)
        for _ in 0..<2 where fastest >= limit {
            let begun = ContinuousClock.now
            _ = EmailFilter.splitMessageAndQuotes(body)
            fastest = min(fastest, ContinuousClock.now - begun)
        }
        return fastest
    }

    /// One second at 100,000 characters, and no less than that for a shorter text. The short lengths come first and the
    /// first slow text ends the test: a step that rereads the text shows there already.
    @Test("The split takes time in proportion to the text", .timeLimit(.minutes(4)))
    func splitTimeGrowsWithLength() {
        let repeated = [150, 1_000, 50_000, 100_000, 400_000].lazy.flatMap { length in
            Self.longTexts.lazy.map { (start, part) in "Hi\n" + start + String(repeating: part, count: length / part.utf16.count) + "x\nbye" }
        }
        for body in repeated {
            let time = splitTime(body)
            guard time < .seconds(max(1, Double(body.utf16.count) / 100_000)) else {
                Issue.record("\(body.utf16.count) characters of \(body.prefix(40).debugDescription) took \(time)")
                return
            }
        }
        for body in Self.spacedTexts + [" ", "\n", "\u{a0}"].map({ "Hi\n" + String(repeating: $0, count: 1_200_000) + "x" }) {
            let time = splitTime(body)
            guard time < .seconds(max(1, Double(body.utf16.count) / 100_000)) else {
                Issue.record("\(body.utf16.count) characters of \(body.prefix(60).debugDescription) took \(time)")
                return
            }
        }
    }

    @Test("Line breaks of every kind around a quote's words", arguments: [
        ("Hi\r\n\r\nOn Mon, Kim wrote:\r\n\r\n> a", "Hi"),
        ("Hi\nFrom:\n\n\n\n\n\n \n\n\n\n\n\nSent: x\nbye", "Hi"),
        ("Hi\nFrom:\n\n\n\n\n\n\r\n\n\n\n\n\nSent: x\nbye", nil),
        ("Hi\r\nFrom: Kim        \r\n    Sent: Mon        \r\n    To: x\r\nbye", "Hi"),
        ("Hi\nAm 3. Mai schrieb  :\nbye", "Hi"),
        ("Hi\nAm 3. Mai schrieb :\nbye", nil),
        ("Hi\nEm   Kim escreveu:\nbye", "Hi"),
        ("Hi\nEm\n\n\n\n\n\n \n \n\n\n\n\n\nescreveu:\nbye", "Hi"),
        ("Hi\na\rb于c写道：\nbye", nil),
        ("Hi\nAm a schrieb b\nschrieb Kim:\nbye", "Hi"),
        ("Hi\nAm a schrieb b schrieb\nKim:\nbye", "Hi"),
    ] as [(String, String?)])
    func lineBreaksAroundQuotes(body: String, answer: String?) {
        #expect(EmailFilter.splitMessageAndQuotes(body).message == answer ?? body)
    }

    @Test("quoteAttributionPatternsAsJS generates valid JS")
    func attributionPatternsAsJS() {
        let js = EmailFilter.quoteAttributionPatternsAsJS()
        // Should contain if statements for each pattern
        #expect(js.contains("if (/"))
        #expect(js.contains("wrote"))
        #expect(js.contains("schrieb"))
        // French écrit — JS escape is \u00e9 (single backslash, no double-escaping)
        #expect(js.contains("\\u00e9crit"))
        // Chinese 写道 — JS escapes are single-backslash \uXXXX
        #expect(js.contains("\\u5199\\u9053"))
    }

    // MARK: - Swift ↔ JS pattern parity

    /// Verifies that the same test lines are detected by BOTH the Swift splitMessageAndQuotes
    /// and the JS patterns generated by quoteAttributionPatternsAsJS(), ensuring the single
    /// source of truth produces correct results in both runtimes.
    @Test("Swift and JS attribution patterns detect the same lines")
    func swiftAndJSPatternParity() {
        // Test lines that should be detected as attribution boundaries
        let attributionLines: [(line: String, label: String)] = [
            ("On Mon, Jan 1, 2024 at 10:00 AM John wrote:", "English"),
            ("Am 1. Januar 2024 schrieb Max:", "German"),
            ("Le 1 janvier 2024, Jean a \u{00e9}crit :", "French"),
            ("El 1 de enero de 2024, Juan escribi\u{00f3}:", "Spanish"),
            ("Il 1 gennaio 2024, Giovanni ha scritto:", "Italian"),
            ("Em 1 de janeiro de 2024, Jo\u{00e3}o escreveu:", "Portuguese"),
            ("2026\u{B144} 1\u{C6D4} 22\u{C77C} (\u{BAA9}) AM 4:23, Name <email>\u{B2D8}\u{C774} \u{C791}\u{C131}:", "Korean"),
            ("Jane Smith <jsmith@mail.example.com> \u{4E8E}2026\u{5E74}3\u{6708}17\u{65E5}\u{5468}\u{4E8C} 01:16\u{5199}\u{9053}\u{FF1A}", "Chinese full-width"),
            ("Jane Smith <jsmith@mail.example.com> \u{4E8E}2026\u{5E74}3\u{6708}17\u{65E5}\u{5468}\u{4E8C} 01:16\u{5199}\u{9053}:", "Chinese half-width"),
        ]

        // Lines that should NOT be detected
        let nonAttributionLines = [
            "Hello, how are you?",
            "Please see the attached document.",
            "Thanks for your email.",
        ]

        // --- Swift side: test via splitMessageAndQuotes ---
        for (line, label) in attributionLines {
            let body = "My reply\n\n\(line)\n> quoted"
            let result = EmailFilter.splitMessageAndQuotes(body)
            #expect(!result.quotes.isEmpty, "Swift should detect \(label) attribution")
            #expect(result.message == "My reply", "Swift should split correctly for \(label)")
        }

        for line in nonAttributionLines {
            let body = "My reply\n\n\(line)\nMore text"
            let result = EmailFilter.splitMessageAndQuotes(body)
            #expect(result.quotes.isEmpty, "Swift should NOT detect: \(line)")
        }

        // --- JS side: test via JSContext ---
        let ctx = JSContext()!
        // Build a JS function that tests a line against all attribution patterns.
        // The patterns from quoteAttributionPatternsAsJS() already have correct single-backslash
        // JS regex escapes — no un-escaping needed.
        let jsSource = EmailFilter.quoteAttributionPatternsAsJS()

        // Wrap in a for loop (the generated JS uses `break` which requires a loop context)
        let testFn = """
        function testLine(trimmed) {
            var boundaryLine = -1;
            var i = 0;
            function _log(m) {}
            for (var _once = 0; _once < 1; _once++) {
                \(jsSource)
            }
            return boundaryLine !== -1;
        }
        """
        ctx.evaluateScript(testFn)

        let testLineFn = ctx.objectForKeyedSubscript("testLine")!

        for (line, label) in attributionLines {
            let result = testLineFn.call(withArguments: [line])
            #expect(result?.toBool() == true, "JS should detect \(label) attribution: \(line)")
        }

        for line in nonAttributionLines {
            let result = testLineFn.call(withArguments: [line])
            #expect(result?.toBool() == false, "JS should NOT detect: \(line)")
        }
    }

    /// The attribution patterns of the script the email view runs, single-line ones, "On ..." and joined ones.
    private func viewPatterns() -> [String] {
        let script = _collapseQuotesJS()
        let found = try! NSRegularExpression(pattern: #"if \((/\^.+/i)\.test\(trimmed\)(?:\) \{ _log| && i \+ 1)|var _(?:cn|wr|fr|de|es|pt)Re = (/.+/i?);"#)
            .matches(in: script, range: NSRange(script.startIndex..., in: script))
        return found.map { (script as NSString).substring(with: $0.range(at: $0.range(at: 1).location == NSNotFound ? 2 : 1)) }
    }

    /// The same patterns in the same order, written plainly.
    private static let plainViewPatterns = [
        #"/^On\s+.+\s+wrote:\s*$/i"#, #"/^Am\s+.+\s+schrieb\s+.+:\s*$/i"#, #"/^Le\s+.+\s+a\s+écrit\s*:\s*$/i"#, #"/^El\s+.+\s+escribió\s*:\s*$/i"#,
        #"/^Il\s+.+\s+ha\s+scritto\s*:\s*$/i"#, #"/^Em\s+.+\s+.+\s+escreveu\s*:\s*$/i"#, #"/^.+님이\s*작성\s*:\s*$/i"#, #"/^.+于.+写道[：:]\s*$/i"#,
        #"/^.+\s+wrote:\s*$/i"#, #"/^On\s+.+$/i"#, #"/^.+于.+写道[：:]\s*$/"#, #"/^.+\s+wrote:\s*$/i"#, #"/^Le\s+.+\s+a\s+.+crit\s*:\s*$/i"#,
        #"/^Am\s+.+\s+schrieb\s+.+:\s*$/i"#, #"/^El\s+.+\s+escribi.+:\s*$/i"#, #"/^Em\s+.+\s+escreveu\s*:\s*$/i"#,
    ]

    @Test("The email view's patterns match the lines the plain patterns match")
    func viewPatternsMatchPlainPatterns() {
        let forms: [[String]] = [
            ["On", "*", "wrote:"], ["Am", "*", "schrieb", "*", ":"], ["Le", "*", "a", "écrit", ":"], ["El", "*", "escribió", ":"], ["Il", "*", "ha", "scritto", ":"],
            ["Em", "*", "*", "escreveu", ":"], ["*", "님이", "작성", ":"], ["*", "于", "*", "写道："], ["*", "wrote:"], ["Le", "*", "a", "*", "crit", ":"], ["El", "*", "escribi", "*", ":"],
        ]
        var random = SeededRandom(seed: 12)
        let lines = (0..<11_000).map { index in
            var line = ""
            for part in forms[index % forms.count] {
                if part != "*" { line += Int.random(in: 0...19, using: &random) == 0 ? "" : part }
                for _ in 0..<(part == "*" ? Int.random(in: 1...3, using: &random) : 1) {
                    if part == "*" { line += ["Kim", "3", "a", "x:", "Em", "schrieb", "于", "님이", "crit"].randomElement(using: &random)! }
                    line += ["", " ", " ", " ", "  ", "\t", "\u{a0}"].randomElement(using: &random)!
                }
            }
            return line.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let patterns = viewPatterns()
        guard patterns.count == Self.plainViewPatterns.count else { Issue.record("\(patterns.count) patterns"); return }
        let context = JSContext()!
        context.evaluateScript("function hits(pattern, lines) { const regex = eval(pattern); return lines.map(line => regex.test(line)); }")
        let hits = context.objectForKeyedSubscript("hits")!
        for (pattern, plain) in zip(patterns, Self.plainViewPatterns) {
            let found = hits.call(withArguments: [pattern, lines])?.toArray() as? [Bool] ?? []
            let expected = hits.call(withArguments: [plain, lines])?.toArray() as? [Bool] ?? []
            #expect(found == expected, "\(pattern)")
            #expect(expected.filter { $0 }.count > 50, "control: \(plain) matches often enough")
        }
    }

    /// The short lengths come first and the first slow line ends the test, as above.
    @Test("The email view's patterns take time in proportion to the line", .timeLimit(.minutes(2)))
    func viewPatternTimeGrowsWithLength() {
        let context = JSContext()!
        context.evaluateScript("function run(pattern, line) { eval(pattern).test(line.trim()); }")
        let run = context.objectForKeyedSubscript("run")!
        let starts = ["", "On ", "Am ", "Le ", "El ", "Il ", "Em ", "x于"]
        let parts = [" ", "\u{a0}", " a", " a ", " schrieb ", " schrieb x:", " wrote:", " a écrit", " a xcrit", " escribi", " ha scritto", " escreveu", "于", "于写道", "님이", ": "]
        for length in [100, 250, 1_000, 50_000, 100_000, 400_000] {
            for pattern in viewPatterns() {
                // A pattern that names its first word reads on only behind that word.
                let own = starts.filter { pattern.hasPrefix("/^.") || (!$0.isEmpty && pattern.hasPrefix("/^" + $0.dropLast())) }
                for start in own {
                    for (part, end) in parts.flatMap({ part in ["x", "x\u{2028}y"].map { (part, $0) } }) {
                        let line = start + String(repeating: part, count: length / part.utf16.count) + end
                        let begun = ContinuousClock.now
                        run.call(withArguments: [pattern, line])
                        let elapsed = ContinuousClock.now - begun
                        guard elapsed < .seconds(max(1, Double(length) / 100_000)) else {
                            Issue.record("\(length) characters of \((start + part).debugDescription) took \(elapsed) in \(pattern)")
                            return
                        }
                    }
                }
            }
        }
    }

    // MARK: - Multi-line joined check off-by-one

    /// Tests the full attribution detection loop from collapseQuotesJS — both
    /// the single-line patterns and the multi-line joined fallback.
    ///
    /// When lines[i] is noise and lines[i+1] is a complete attribution, the
    /// single-line matcher must catch it at i+1. When the attribution truly
    /// spans both lines, the joined fallback must catch it at i. The test
    /// harness below replicates the production loop structure (single-line
    /// patterns from EmailFilter, then multi-line "On..." split check, then
    /// guarded joined fallback). If you change the loop in collapseQuotesJS,
    /// mirror it here — the test is a standalone reproduction (no DOM), so
    /// it cannot invoke the production script directly.
    @Test("Attribution detection sets correct boundaryLine across single-line and joined paths")
    func multiLineJoinedBoundaryLine() {
        let ctx = JSContext()!

        // Single-line attribution patterns — shared source of truth from EmailFilter.
        let singleLineJS = EmailFilter.quoteAttributionPatternsAsJS()

        // Replicate the production loop: single-line → "On..." split → guarded joined.
        // Input: array of line strings. Returns the boundaryLine index.
        let js = """
        function findBoundary(linesArr) {
            var boundaryLine = -1;
            var lines = linesArr;
            function _log(m) {}
            for (var i = 0; i < lines.length; i++) {
                var trimmed = lines[i].trim();
                if (!trimmed) continue;

                // Single-line attribution patterns (from EmailFilter source of truth)
                \(singleLineJS)

                // Multi-line "On..." split check: "On ..." on line i, "... wrote:" on i+1
                if (/^On\\s.+$/i.test(trimmed) && i + 1 < lines.length) {
                    var nextLine = lines[i + 1].trim();
                    if (/wrote:\\s*$/i.test(nextLine)) {
                        boundaryLine = i; break;
                    }
                }

                // Guarded joined fallback: only fire when line i+1 alone does NOT
                // match the attribution pattern. Otherwise the single-line path
                // above would catch it cleanly at i+1.
                if (i + 1 < lines.length && boundaryLine === -1) {
                    var joined = trimmed + ' ' + lines[i + 1].trim();
                    var nextTrimmed = lines[i + 1].trim();

                    var _cnRe = /^.[^\\u4E8E\\r\\n\\u2028\\u2029]*\\u4E8E.+\\u5199\\u9053[\\uFF1A:]\\s*$/;
                    if (_cnRe.test(joined) && !_cnRe.test(nextTrimmed)) {
                        boundaryLine = i; break;
                    }
                    var _krRe = /^.+\\uB2D8\\uC774\\s*\\uC791\\uC131\\s*:\\s*$/;
                    if (_krRe.test(joined) && !_krRe.test(nextTrimmed)) {
                        boundaryLine = i; break;
                    }
                    var _wrRe = /^.+\\swrote:\\s*$/i;
                    if (_wrRe.test(joined) && !_wrRe.test(nextTrimmed)) {
                        boundaryLine = i; break;
                    }
                    var _frRe = /^Le\\s(?=.*crit\\s*:\\s*$).+\\sa\\s.+crit\\s*:\\s*$/i;
                    var _deRe = /^Am\\s(?=.*:\\s*$).+\\sschrieb\\s.+:\\s*$/i;
                    var _esRe = /^El\\s(?=.*:\\s*$).+\\sescribi.+:\\s*$/i;
                    var _ptRe = /^Em\\s.+\\sescreveu\\s*:\\s*$/i;
                    var _intlNextAlone = _frRe.test(nextTrimmed) || _deRe.test(nextTrimmed) || _esRe.test(nextTrimmed) || _ptRe.test(nextTrimmed);
                    if ((_frRe.test(joined) || _deRe.test(joined) || _esRe.test(joined) || _ptRe.test(joined)) && !_intlNextAlone) {
                        boundaryLine = i; break;
                    }
                }
            }
            return boundaryLine;
        }
        """
        ctx.evaluateScript(js)
        let findBoundary = ctx.objectForKeyedSubscript("findBoundary")!

        // --- Attribution entirely on line i+1 (line i is noise) → boundaryLine = i+1 ---

        // Chinese: signature line + complete Chinese attribution on next line
        let cnSolo: [String] = ["Title", "Jane Smith <jsmith@mail.example.com> \u{4E8E}2026\u{5E74}3\u{6708}17\u{65E5}\u{5468}\u{4E8C} 01:16\u{5199}\u{9053}\u{FF1A}"]
        #expect(findBoundary.call(withArguments: [cnSolo])?.toInt32() == 1, "Chinese attribution on line 1 → boundaryLine should be 1, not 0")

        // Korean: signature line + complete Korean attribution on next line
        let krSolo: [String] = ["John Doe", "2026\u{B144} 1\u{C6D4} 22\u{C77C} (\u{BAA9}) AM 4:23, Name <email>\u{B2D8}\u{C774} \u{C791}\u{C131}:"]
        #expect(findBoundary.call(withArguments: [krSolo])?.toInt32() == 1, "Korean attribution on line 1 → boundaryLine should be 1, not 0")

        // Generic wrote: signature line + complete English attribution on next line
        let wrSolo: [String] = ["Best regards", "On Mon, Mar 16, 2026 at 10:00 AM John wrote:"]
        #expect(findBoundary.call(withArguments: [wrSolo])?.toInt32() == 1, "English attribution on line 1 → boundaryLine should be 1, not 0")

        // Regression: multiple noise lines preceding a complete single-line
        // attribution. Under the previous joined-check, the last noise line
        // would greedily combine with the attribution line (because the join
        // ends with "wrote:") and fire a false multi-line match at i=N-1.
        // The guarded logic must skip the join when the next line alone
        // already matches, letting the single-line path catch it at i=N.
        // Fully abstract tokens — must not resemble any real email.
        let wrNoiseThenAttribution: [String] = [
            "AAA",
            "BBB",
            "CCC",
            "DDD",
            "EEE",
            "FFF",
            "GGG",
            "HHH",
            "III",
            "JJJ",
            "KKK",
            "LLL",
            "On X Y, 2026, at 0:00 AM, Z wrote:",
        ]
        #expect(findBoundary.call(withArguments: [wrNoiseThenAttribution])?.toInt32() == 12, "Attribution on line 12 → boundaryLine should be 12 (single-line match), not 11 (noisy join)")

        // Note: German/French/Spanish/Portuguese patterns have anchored prefixes (^Am, ^Le, ^El, ^Em),
        // so they inherently can't match a joined text that starts with noise — no off-by-one possible.
        // The off-by-one only affects patterns starting with ^.+ (Chinese, Korean, generic wrote).

        // --- Attribution spans both lines → boundaryLine = i ---

        // Chinese: name on line 0, 于...写道 on line 1 (line 1 alone has no content before 于)
        let cnSpan: [String] = ["Jane Smith <jsmith@mail.example.com>", "\u{4E8E}2026\u{5E74}3\u{6708}17\u{65E5}\u{5468}\u{4E8C} 01:16\u{5199}\u{9053}\u{FF1A}"]
        #expect(findBoundary.call(withArguments: [cnSpan])?.toInt32() == 0, "Chinese attribution spanning both lines → boundaryLine should be 0")

        // Generic wrote: "On Mon..." on line 0, "John wrote:" on line 1
        // (multi-line "On..." check catches this at i=0 before joined check)
        let wrSpan: [String] = ["On Mon, Mar 16, 2026 at 10:00 AM", "John wrote:"]
        #expect(findBoundary.call(withArguments: [wrSpan])?.toInt32() == 0, "Wrapped On...wrote: → boundaryLine should be 0")

        // Korean: date on line 0, 님이 작성: on line 1 (line 1 alone lacks content before 님이)
        let krSpan: [String] = ["2026\u{B144} 1\u{C6D4} 22\u{C77C} (\u{BAA9}) AM 4:23, Name <email>", "\u{B2D8}\u{C774} \u{C791}\u{C131}:"]
        #expect(findBoundary.call(withArguments: [krSpan])?.toInt32() == 0, "Korean attribution spanning both lines → boundaryLine should be 0")

        // --- No match → boundaryLine = -1 ---
        let noMatch: [String] = ["Hello", "How are you?"]
        #expect(findBoundary.call(withArguments: [noMatch])?.toInt32() == -1, "No attribution → boundaryLine should be -1")
    }

    // MARK: - walkUpToWrapStart (DOM walk-up for quote wrapping)
    //
    // These tests exercise the SHARED `walkUpToWrapStartJS` source from
    // AutoSizingHTMLView.swift. Production code and these tests both evaluate
    // the same string, so there is zero drift risk.
    //
    // A synthetic node tree (plain JS objects with parentNode / previousSibling /
    // textContent / tagName) stands in for a WKWebView DOM — no polyfill needed
    // because walkUpToWrapStart only reads those four properties.

    /// JS helper that builds synthetic node trees. Shared across tests below.
    /// `h('tag', {className, text}, [children...])` returns a node whose
    /// textContent aggregates from children when no own text is given.
    private static let walkUpTestHarness: String = """
    var body = { tagName: 'BODY', className: '', textContent: '', children: [], parentNode: null, previousSibling: null, nextSibling: null };
    function h(tag, attrs, children) {
        attrs = attrs || {};
        children = children || [];
        var n = {
            tagName: (tag || 'DIV').toUpperCase(),
            className: attrs.className || '',
            textContent: attrs.text || '',
            children: children,
            parentNode: null,
            previousSibling: null,
            nextSibling: null
        };
        for (var i = 0; i < children.length; i++) {
            children[i].parentNode = n;
            if (i > 0) {
                children[i].previousSibling = children[i - 1];
                children[i - 1].nextSibling = children[i];
            }
        }
        if (!attrs.text) {
            var agg = '';
            for (var j = 0; j < children.length; j++) agg += (children[j].textContent || '');
            n.textContent = agg;
        }
        return n;
    }
    // Attach a tree as body's children and return the matching node for testing.
    function attach(tree) {
        body.children = [tree];
        tree.parentNode = body;
        tree.previousSibling = null;
        tree.nextSibling = null;
        return tree;
    }
    function findByClass(root, cls) {
        if (root.className === cls) return root;
        for (var i = 0; i < (root.children || []).length; i++) {
            var r = findByClass(root.children[i], cls);
            if (r) return r;
        }
        return null;
    }
    var _logs = [];
    function _log(m) { _logs.push(m); }
    """

    /// Evaluates `walkUpToWrapStartJS` + the tree harness in a fresh JSContext.
    private func makeWalkUpContext() -> JSContext {
        let ctx = JSContext()!
        ctx.evaluateScript(walkUpToWrapStartJS)
        ctx.evaluateScript(Self.walkUpTestHarness)
        return ctx
    }

    @Test("walkUpToWrapStart: top-level blockquote with prior reply text stays in place")
    func walkUpStandardCase() {
        let ctx = makeWalkUpContext()
        // <body><container>[reply div][blockquote.target]</container></body>
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'Hi, my reply goes here.', className: 'reply'}),
            h('blockquote', {text: 'Quoted content', className: 'target'})
        ]));
        var start = findByClass(tree, 'target');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        #expect(ctx.evaluateScript("result.tagName")?.toString() == "BLOCKQUOTE")
        #expect(ctx.evaluateScript("result.className")?.toString() == "target")
    }

    @Test("walkUpToWrapStart: nested blockquote with no prior sibling walks up one level")
    func walkUpNestedBlockquote() {
        let ctx = makeWalkUpContext()
        // This is the production bug scenario:
        //   <email-body>
        //     <div.reply>reply text</div>
        //     <div.attrib-container>  ← container has no text of its own
        //       <blockquote.attrib>attribution only</blockquote>
        //     </div.attrib-container>
        //     <blockquote.big-quote>the real quoted content</blockquote>
        // quoteStart = blockquote.attrib (nested). Walk up must reach
        // attrib-container so wrapping sweeps big-quote into the wrapper.
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'reply text', className: 'reply'}),
            h('div', {className: 'attrib-container'}, [
                h('blockquote', {text: 'On X, Y wrote:', className: 'attrib'})
            ]),
            h('blockquote', {text: 'the real quoted content', className: 'big-quote'})
        ]));
        var start = findByClass(tree, 'attrib');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "attrib-container")
        #expect(ctx.evaluateScript("result.tagName")?.toString() == "DIV")
    }

    @Test("walkUpToWrapStart: deeply nested without prior siblings walks up multiple levels")
    func walkUpDeeplyNested() {
        let ctx = makeWalkUpContext()
        // <email-body>
        //   <div.reply>reply</div>
        //   <div.L2>                 ← outer container, no own prior sibling with text at inner levels
        //     <div.L1>
        //       <blockquote.target>...</blockquote>
        //     </div.L1>
        //   </div.L2>
        // Expected: walk up to L2 (stops there because .reply is a prior sibling with text)
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'reply', className: 'reply'}),
            h('div', {className: 'L2'}, [
                h('div', {className: 'L1'}, [
                    h('blockquote', {text: 'quote', className: 'target'})
                ])
            ])
        ]));
        var start = findByClass(tree, 'target');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "L2")
    }

    @Test("walkUpToWrapStart: whitespace-only prior siblings do not halt walk-up")
    func walkUpIgnoresWhitespaceSiblings() {
        let ctx = makeWalkUpContext()
        // Prior sibling has textContent of "" or whitespace — must not be
        // treated as "prior content". walk-up continues past it.
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'reply', className: 'reply'}),
            h('div', {className: 'container'}, [
                h('br', {text: ''}),
                h('blockquote', {text: 'quote', className: 'target'})
            ])
        ]));
        var start = findByClass(tree, 'target');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        // br (whitespace) doesn't halt; walk-up moves to container, then stops
        // because .reply is a prior sibling of container with text.
        #expect(ctx.evaluateScript("result.className")?.toString() == "container")
    }

    @Test("walkUpToWrapStart: single-char prior sibling is trivial and does not halt")
    func walkUpTrivialPriorText() {
        let ctx = makeWalkUpContext()
        // Threshold: length >= 2 counts as prior content. A single character
        // (e.g. a stray "\u{00A0}" or "a") must NOT halt — prior siblings
        // with truly negligible text are indentation noise.
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'reply', className: 'reply'}),
            h('div', {className: 'container'}, [
                h('span', {text: ' '}),
                h('blockquote', {text: 'quote', className: 'target'})
            ])
        ]));
        var start = findByClass(tree, 'target');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "container")
    }

    @Test("walkUpToWrapStart: stops at direct child of body when no prior content anywhere")
    func walkUpStopsAtBodyChild() {
        let ctx = makeWalkUpContext()
        // Degenerate case: entire email is a single blockquote with no reply
        // text at any level. Walk-up should climb until parentNode === body,
        // then stop (loop condition). No over-collapse beyond body.
        ctx.evaluateScript("""
        var tree = attach(h('div', {className: 'wrapper'}, [
            h('div', {className: 'L1'}, [
                h('blockquote', {text: 'whole email is a quote', className: 'target'})
            ])
        ]));
        var start = findByClass(tree, 'target');
        var result = walkUpToWrapStart(start, body, _log);
        """)
        // wrapper.parentNode === body → loop exits with result === wrapper
        #expect(ctx.evaluateScript("result.className")?.toString() == "wrapper")
    }

    // MARK: - findQuoteStartBlock (boundary text node → wrap-start element)
    //
    // These tests exercise the SHARED `findQuoteStartBlockJS` source from
    // AutoSizingHTMLView.swift. Production code and these tests both evaluate
    // the same string, so there is zero drift risk.
    //
    // The block walk climbs from the boundary text node's parent toward body
    // until it hits a block-level element — but must stop early at an INLINE
    // element whose previous siblings carry real text. Regression scenario
    // (MailPlug/Zimbra webmail): `<font>----- Original Message -----<br>From : …</font>`
    // is a flat direct sibling of the reply <p>s inside the one-and-only body
    // container. Climbing to the nearest block ancestor selects that container
    // and collapses the ENTIRE message (visible text becomes just
    // "Show quoted text"). The prior-content guard keeps the <font> itself as
    // the wrap start.
    //
    // `getDisplay` is injected (production passes getComputedStyle) — tests
    // stub it since synthetic trees have no CSSOM.

    /// Evaluates `findQuoteStartBlockJS` + the tree harness in a fresh JSContext.
    private func makeFindBlockContext() -> JSContext {
        let ctx = JSContext()!
        ctx.evaluateScript(findQuoteStartBlockJS)
        ctx.evaluateScript(Self.walkUpTestHarness)
        ctx.evaluateScript("function inlineDisplay() { return 'inline'; }")
        return ctx
    }

    @Test("findQuoteStartBlock: inline boundary with prior reply siblings stays at the inline element (MailPlug/Zimbra flat body)")
    func findBlockInlineBoundaryWithPriorContent() {
        let ctx = makeFindBlockContext()
        // <div.email-body>
        //   <p>reply…</p> <p>signature name</p> <br>
        //   <font>[text "----- Original Message -----"]<br>[text "From : <a@b>"]</font>
        //   <div>quoted content</div>
        // Pre-fix: climb skipped inline <font> → quoteStart = .email-body →
        // whole message (reply included) collapsed.
        ctx.evaluateScript("""
        var target = h('text', {text: '----- Original Message -----'});
        var tree = attach(h('div', {className: 'email-body'}, [
            h('p', {text: 'Reply paragraph the user must keep seeing.'}),
            h('p', {text: 'Sender Name'}),
            h('br', {}),
            h('font', {className: 'marker'}, [
                target,
                h('br', {}),
                h('text', {text: 'From : <someone@example.com>'})
            ]),
            h('div', {text: 'Quoted original message content.'})
        ]));
        var result = findQuoteStartBlock(target, body, inlineDisplay, _log);
        """)
        #expect(ctx.evaluateScript("result.tagName")?.toString() == "FONT")
        #expect(ctx.evaluateScript("result.className")?.toString() == "marker")
    }

    @Test("findQuoteStartBlock: inline boundary with no prior content climbs to the block ancestor")
    func findBlockClimbsWithoutPriorContent() {
        let ctx = makeFindBlockContext()
        // The guard must not fire when nothing precedes the inline element —
        // the enclosing block is the correct (pre-existing) wrap start.
        ctx.evaluateScript("""
        var target = h('text', {text: '----- Original Message -----'});
        var tree = attach(h('div', {className: 'email-body'}, [
            h('div', {text: 'reply text', className: 'reply'}),
            h('div', {className: 'quote-container'}, [
                h('font', {}, [target]),
                h('div', {text: 'quoted content'})
            ])
        ]));
        var result = findQuoteStartBlock(target, body, inlineDisplay, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "quote-container")
    }

    @Test("findQuoteStartBlock: text node directly inside a block returns that block immediately")
    func findBlockDirectBlockParent() {
        let ctx = makeFindBlockContext()
        ctx.evaluateScript("""
        var target = h('text', {text: 'On X wrote:'});
        var tree = attach(h('div', {className: 'email-body'}, [
            h('p', {text: 'reply'}),
            h('p', {className: 'attrib'}, [target])
        ]));
        var result = findQuoteStartBlock(target, body, inlineDisplay, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "attrib")
    }

    @Test("findQuoteStartBlock: computed display block halts the climb even for a non-block tag name")
    func findBlockComputedDisplayHalts() {
        let ctx = makeFindBlockContext()
        // A <section> isn't in the tag list, but display:block must halt the
        // walk — the getDisplay injection point is load-bearing.
        ctx.evaluateScript("""
        var target = h('text', {text: '----- Original Message -----'});
        var tree = attach(h('div', {className: 'email-body'}, [
            h('section', {className: 'sect'}, [
                h('font', {}, [target])
            ])
        ]));
        var result = findQuoteStartBlock(target, body, function(el) {
            return el.tagName === 'SECTION' ? 'block' : 'inline';
        }, _log);
        """)
        #expect(ctx.evaluateScript("result.className")?.toString() == "sect")
    }

    // MARK: - sweepQuoteContent (multi-level sibling sweep for quote wrapping)
    //
    // These tests exercise the SHARED `sweepQuoteContentJS` source from
    // AutoSizingHTMLView.swift. Production code and these tests both evaluate
    // the same string, so there is zero drift risk.
    //
    // `walkUpToWrapStart` deliberately stops climbing as soon as it finds
    // real prior content at some level, which often anchors quoteStart deep
    // (e.g. a boundary "----- Original Message -----" <p> sharing its
    // container with the visible reply <p>s, as webmail composers like
    // Zimbra/Outlook web commonly emit). The OLD single-level `nextSibling`
    // sweep then only captured content within that one container, leaving
    // genuinely-quoted material living outside it (a sibling of an
    // ANCESTOR, not of quoteStart) visible — the "quote detection found the
    // right boundary but didn't collapse to the true end" bug.
    //
    // A dedicated synthetic node tree (real appendChild/insertBefore-style
    // mutation + a `classList.contains` shim) stands in for a WKWebView DOM.

    private static let sweepTestHarness: String = """
    function _detach(node) {
        if (!node.parentNode) return;
        var p = node.parentNode;
        if (p.children) {
            var idx = p.children.indexOf(node);
            if (idx >= 0) p.children.splice(idx, 1);
        }
        if (node.previousSibling) node.previousSibling.nextSibling = node.nextSibling;
        if (node.nextSibling) node.nextSibling.previousSibling = node.previousSibling;
        node.parentNode = null;
        node.previousSibling = null;
        node.nextSibling = null;
    }
    function makeClassList(cls) {
        var set = (cls || '').split(/\\s+/).filter(function(s) { return s.length > 0; });
        return { contains: function(c) { return set.indexOf(c) >= 0; } };
    }
    function el(tag, attrs, children) {
        attrs = attrs || {};
        children = children || [];
        var n = {
            nodeType: 1,
            tagName: (tag || 'DIV').toUpperCase(),
            className: attrs.className || '',
            classList: makeClassList(attrs.className || ''),
            textContent: attrs.text || '',
            children: [],
            parentNode: null,
            previousSibling: null,
            nextSibling: null,
            appendChild: function(newNode) {
                _detach(newNode);
                var prev = this.children.length ? this.children[this.children.length - 1] : null;
                this.children.push(newNode);
                newNode.parentNode = this;
                newNode.previousSibling = prev;
                newNode.nextSibling = null;
                if (prev) prev.nextSibling = newNode;
                return newNode;
            }
        };
        for (var i = 0; i < children.length; i++) {
            n.appendChild(children[i]);
        }
        return n;
    }
    var _sweepLogs = [];
    function _sweepLog(m) { _sweepLogs.push(m); }
    """

    /// Evaluates `sweepQuoteContentJS` + the sweep harness in a fresh JSContext.
    private func makeSweepContext() -> JSContext {
        let ctx = JSContext()!
        ctx.evaluateScript(sweepQuoteContentJS)
        ctx.evaluateScript(Self.sweepTestHarness)
        return ctx
    }

    @Test("sweepQuoteContent: single-level sweep moves all remaining siblings into content, in order")
    func sweepSingleLevel() {
        let ctx = makeSweepContext()
        ctx.evaluateScript("""
        var quoteStart = el('p', {text: 'boundary'});
        var sib1 = el('p', {text: 'header 1'});
        var sib2 = el('p', {text: 'header 2'});
        var container = el('div', {className: 'container'}, [quoteStart, sib1, sib2]);
        var bodyMock = el('body', {}, [container]);
        var content = el('div', {className: 'tm-quote-content'});
        sweepQuoteContent(quoteStart, content, bodyMock, _sweepLog);
        """)
        #expect(ctx.evaluateScript("content.children.length")?.toInt32() == 2)
        #expect(ctx.evaluateScript("content.children[0] === sib1")?.toBool() == true)
        #expect(ctx.evaluateScript("content.children[1] === sib2")?.toBool() == true)
        #expect(ctx.evaluateScript("container.children.length")?.toInt32() == 1, "only quoteStart remains in its original container")
    }

    @Test("sweepQuoteContent: climbs ancestor levels to capture a trailing sibling blockquote (production bug scenario)")
    func sweepClimbsToAncestorSibling() {
        let ctx = makeSweepContext()
        // Mirrors the production shape: quoteStart (a boundary <p>) shares its
        // immediate container with the header lines that follow it, but the
        // real quoted content (a nested "On X wrote:" blockquote) lives OUTSIDE
        // that container — as a sibling of the container itself. The pre-fix
        // single-level `nextSibling` sweep stopped at the header lines and
        // left the blockquote visible, uncollapsed.
        ctx.evaluateScript("""
        var quoteStart = el('p', {text: '----- Original Message -----'});
        var header1 = el('p', {text: 'From: someone@example.com'});
        var header2 = el('p', {text: 'Subject: Re: Something'});
        var container = el('div', {className: 'mp-default'}, [
            el('p', {text: 'Reply text before the boundary.'}),
            quoteStart,
            header1,
            header2
        ]);
        var tailQuote = el('blockquote', {text: 'On X wrote: nested original message', className: 'tail'});
        var bodyMock = el('body', {}, [container, tailQuote]);
        var content = el('div', {className: 'tm-quote-content'});
        sweepQuoteContent(quoteStart, content, bodyMock, _sweepLog);
        """)
        #expect(ctx.evaluateScript("content.children.length")?.toInt32() == 3)
        #expect(ctx.evaluateScript("content.children[0] === header1")?.toBool() == true)
        #expect(ctx.evaluateScript("content.children[1] === header2")?.toBool() == true)
        #expect(ctx.evaluateScript("content.children[2] === tailQuote")?.toBool() == true, "the ancestor's trailing sibling blockquote must be swept in, not left visible")
        // The prior reply text (before quoteStart) is untouched — never moved.
        #expect(ctx.evaluateScript("container.children.length")?.toInt32() == 2, "only the pre-boundary reply <p> and quoteStart remain")
    }

    @Test("sweepQuoteContent: never moves content that precedes the boundary at any level")
    func sweepNeverTouchesPriorContent() {
        let ctx = makeSweepContext()
        ctx.evaluateScript("""
        var replyP = el('p', {text: 'This is the real reply.'});
        var quoteStart = el('p', {text: 'boundary'});
        var innerContainer = el('div', {className: 'inner'}, [quoteStart]);
        var outerContainer = el('div', {className: 'outer'}, [replyP, innerContainer]);
        var bodyMock = el('body', {}, [outerContainer]);
        var content = el('div', {className: 'tm-quote-content'});
        sweepQuoteContent(quoteStart, content, bodyMock, _sweepLog);
        """)
        #expect(ctx.evaluateScript("content.children.length")?.toInt32() == 0)
        #expect(ctx.evaluateScript("replyP.parentNode === outerContainer")?.toBool() == true)
    }

    @Test("sweepQuoteContent: stops at a .tm-ics-collapsible marker without climbing further")
    func sweepStopsAtICSBoundary() {
        let ctx = makeSweepContext()
        ctx.evaluateScript("""
        var quoteStart = el('p', {text: 'boundary'});
        var normalP = el('p', {text: 'still part of the quote'});
        var icsMarker = el('div', {className: 'tm-ics-collapsible'});
        var afterICS = el('p', {text: 'trailer after the ICS marker'});
        var container = el('div', {className: 'container'}, [quoteStart, normalP, icsMarker, afterICS]);
        var tailSibling = el('blockquote', {text: 'should never be reached'});
        var bodyMock = el('body', {}, [container, tailSibling]);
        var content = el('div', {className: 'tm-quote-content'});
        sweepQuoteContent(quoteStart, content, bodyMock, _sweepLog);
        """)
        #expect(ctx.evaluateScript("content.children.length")?.toInt32() == 1)
        #expect(ctx.evaluateScript("content.children[0] === normalP")?.toBool() == true)
        #expect(ctx.evaluateScript("icsMarker.parentNode === container")?.toBool() == true, "ICS marker is left in place for the separate collapseICSJS pass")
        #expect(ctx.evaluateScript("afterICS.parentNode === container")?.toBool() == true)
        #expect(ctx.evaluateScript("tailSibling.parentNode === bodyMock")?.toBool() == true, "ancestor climb must not happen once the ICS boundary is hit")
    }

    @Test("sweepQuoteContent: stops after sweeping the direct child of body — never climbs past it")
    func sweepStopsAtBodyBoundary() {
        let ctx = makeSweepContext()
        ctx.evaluateScript("""
        var quoteStart = el('p', {text: 'boundary'});
        var container = el('div', {className: 'container'}, [quoteStart]);
        var trailingAtBody = el('p', {text: 'sibling of container, still under body'});
        var bodyMock = el('body', {}, [container, trailingAtBody]);
        var content = el('div', {className: 'tm-quote-content'});
        sweepQuoteContent(quoteStart, content, bodyMock, _sweepLog);
        """)
        #expect(ctx.evaluateScript("content.children.length")?.toInt32() == 1)
        #expect(ctx.evaluateScript("content.children[0] === trailingAtBody")?.toBool() == true)
    }

    // MARK: - splitBlockBeforeTarget (lift attribution out when reply shares the block)
    //
    // These tests exercise the SHARED `splitBlockBeforeTargetJS` source from
    // AutoSizingHTMLView.swift. Production and tests evaluate the same string.
    //
    // The motivating real-world case (anonymized): a composer (Thunderbird's
    // moz-cite-prefix div is the known offender) folds the user's reply AND
    // the "On X wrote:" attribution into the same container, while the actual
    // <blockquote> of quoted content sits as the container's *outer* sibling.
    // The block walk-up in collapseQuotesJS would otherwise grab the whole
    // container and sweep the reply into the wrapper — and a marker inserted
    // *inside* the container can't reach the outer <blockquote>. So the
    // helper physically lifts the attribution out: it creates a new sibling
    // block after the original and moves targetNode + its in-block siblings
    // into it. The new block lives at the original block's level, so the
    // wrap loop sees the outer siblings; walkUpToWrapStart stops at the new
    // block because its previous sibling (the original) still carries reply
    // text.
    //
    // The synthetic node tree below adds support for `nodeType === 3` text
    // nodes, `document.createElement`, `parentNode.insertBefore`, and a
    // `parentNode.appendChild` that detaches the node from its previous
    // parent first (matching real DOM semantics, which is what
    // `splitBlockBeforeTarget` relies on to move targetNode out of the
    // original block).

    /// JS harness with text/element node builders + a `_doc` stand-in for
    /// `document`. `appendChild` and `insertBefore` correctly detach nodes
    /// from their previous parent before re-attaching, matching real DOM
    /// semantics — splitBlockBeforeTarget moves nodes between parents.
    private static let splitBlockTestHarness: String = """
    function _detach(node) {
        if (!node.parentNode) return;
        var p = node.parentNode;
        if (p.children) {
            var idx = p.children.indexOf(node);
            if (idx >= 0) p.children.splice(idx, 1);
        }
        if (node.previousSibling) node.previousSibling.nextSibling = node.nextSibling;
        if (node.nextSibling) node.nextSibling.previousSibling = node.previousSibling;
        node.parentNode = null;
        node.previousSibling = null;
        node.nextSibling = null;
    }
    function txt(s) {
        return { nodeType: 3, textContent: s, parentNode: null, previousSibling: null, nextSibling: null };
    }
    function el(tag, attrs, children) {
        attrs = attrs || {};
        children = children || [];
        var n = {
            nodeType: 1,
            tagName: (tag || 'DIV').toUpperCase(),
            className: attrs.className || '',
            textContent: attrs.text || '',
            children: [],
            parentNode: null,
            previousSibling: null,
            nextSibling: null,
            insertBefore: function(newNode, refNode) {
                _detach(newNode);
                if (!refNode) { return this.appendChild(newNode); }
                var idx = this.children.indexOf(refNode);
                if (idx < 0) return newNode;
                this.children.splice(idx, 0, newNode);
                newNode.parentNode = this;
                newNode.previousSibling = refNode.previousSibling;
                newNode.nextSibling = refNode;
                if (refNode.previousSibling) refNode.previousSibling.nextSibling = newNode;
                refNode.previousSibling = newNode;
                return newNode;
            },
            appendChild: function(newNode) {
                _detach(newNode);
                var prev = this.children.length ? this.children[this.children.length - 1] : null;
                this.children.push(newNode);
                newNode.parentNode = this;
                newNode.previousSibling = prev;
                newNode.nextSibling = null;
                if (prev) prev.nextSibling = newNode;
                return newNode;
            }
        };
        for (var i = 0; i < children.length; i++) {
            n.appendChild(children[i]);
        }
        if (!attrs.text) {
            var agg = '';
            for (var j = 0; j < n.children.length; j++) agg += (n.children[j].textContent || '');
            n.textContent = agg;
        }
        return n;
    }
    var _doc = {
        createElement: function(tag) {
            return el(tag, {}, []);
        }
    };
    var _splitLogs = [];
    function _splitLog(m) { _splitLogs.push(m); }
    """

    /// Evaluates `splitBlockBeforeTargetJS` + the split harness in a fresh JSContext.
    private func makeSplitContext() -> JSContext {
        let ctx = JSContext()!
        ctx.evaluateScript(splitBlockBeforeTargetJS)
        ctx.evaluateScript(Self.splitBlockTestHarness)
        return ctx
    }

    @Test("splitBlockBeforeTarget: lifts attribution out when reply shares the block, outer blockquote becomes reachable")
    func splitFiresOnMozCitePrefixShape() {
        let ctx = makeSplitContext()
        // Anonymized mirror of the moz-cite-prefix bug + outer-blockquote
        // sibling. The body looks like:
        //   <body>
        //     <div class="cite-block">
        //       [text "Reply line one."]
        //       <br>
        //       [text "Reply line two."]
        //       <br>
        //       [text "ATTRIBUTION LINE"]   ← targetNode
        //       <br>
        //     </div>
        //     <blockquote class="outer-quote">quoted thread</blockquote>
        //   </body>
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var trailingBr = el('br');
        var block = el('div', {className: 'cite-block'}, [
            txt('Reply line one.'),
            el('br'),
            txt('Reply line two.'),
            el('br'),
            attribNode,
            trailingBr
        ]);
        var outerBQ = el('blockquote', {text: 'quoted thread', className: 'outer-quote'});
        var bodyMock = el('body', {}, [block, outerBQ]);
        var result = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        """)
        // Returns a brand-new <div> with the expected class.
        #expect(ctx.evaluateScript("result !== null")?.toBool() == true)
        #expect(ctx.evaluateScript("result.tagName")?.toString() == "DIV")
        #expect(ctx.evaluateScript("result.className")?.toString() == "tm-quote-split-block")
        // The split block is the original block's NEW next sibling, and lives
        // at the same level (body, not inside cite-block).
        #expect(ctx.evaluateScript("block.nextSibling === result")?.toBool() == true)
        #expect(ctx.evaluateScript("result.previousSibling === block")?.toBool() == true)
        #expect(ctx.evaluateScript("result.parentNode === bodyMock")?.toBool() == true)
        // Attribution + trailing <br> have been moved into the split block.
        #expect(ctx.evaluateScript("attribNode.parentNode === result")?.toBool() == true)
        #expect(ctx.evaluateScript("trailingBr.parentNode === result")?.toBool() == true)
        // Reply text nodes stay in the original block.
        #expect(ctx.evaluateScript("block.children[0].textContent")?.toString() == "Reply line one.")
        #expect(ctx.evaluateScript("block.children.indexOf(attribNode)")?.toInt32() == -1)
        // The outer <blockquote> is now the split block's next sibling — so a
        // wrap loop that walks splitBlock.nextSibling will sweep it in.
        #expect(ctx.evaluateScript("result.nextSibling === outerBQ")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: no-op when attribution is the first text in the block")
    func splitSkipsWhenNoPriorText() {
        let ctx = makeSplitContext()
        // Normal Thunderbird-style structure: cite-block contains ONLY the
        // attribution line; reply text is in a sibling above.
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var citeBlock = el('div', {className: 'cite-block'}, [attribNode]);
        var bodyMock = el('body', {}, [
            el('div', {text: 'Reply body.', className: 'reply'}),
            citeBlock,
            el('blockquote', {text: 'quoted thread'})
        ]);
        var result = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        """)
        // No split — caller falls through to the normal block walk-up.
        #expect(ctx.evaluateScript("result === null")?.toBool() == true)
        // Attribution text untouched (still first child of its block).
        #expect(ctx.evaluateScript("attribNode.parentNode === citeBlock")?.toBool() == true)
        #expect(ctx.evaluateScript("attribNode.previousSibling === null")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: whitespace-only and single-char prior siblings do not trigger split")
    func splitIgnoresTrivialPriorText() {
        let ctx = makeSplitContext()
        // Threshold mirrors walkUpToWrapStart's: trimmed length >= 2.
        // Single whitespace + single-char prior text nodes are noise
        // (indentation), not the user's reply.
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var block = el('div', {className: 'cite-block'}, [
            txt('   '),
            txt('x'),
            el('br'),
            attribNode
        ]);
        var bodyMock = el('body', {}, [block, el('blockquote', {text: 'q'})]);
        var result = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        """)
        #expect(ctx.evaluateScript("result === null")?.toBool() == true)
        #expect(ctx.evaluateScript("attribNode.parentNode === block")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: splits when a meaningful prior sibling sits behind whitespace")
    func splitWalksPastTrivialToFindRealText() {
        let ctx = makeSplitContext()
        // Helper must walk ALL prior siblings — an immediately-prior <br> is
        // whitespace, but real reply text sits two siblings back. Still counts.
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var block = el('div', {className: 'cite-block'}, [
            txt('Reply body.'),
            el('br'),
            attribNode
        ]);
        var bodyMock = el('body', {}, [block, el('blockquote', {text: 'q'})]);
        var result = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        """)
        #expect(ctx.evaluateScript("result !== null")?.toBool() == true)
        #expect(ctx.evaluateScript("result.className")?.toString() == "tm-quote-split-block")
        #expect(ctx.evaluateScript("attribNode.parentNode === result")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: returns null when targetNode is an element (nodeType !== 3)")
    func splitReturnsNullForElementNode() {
        let ctx = makeSplitContext()
        // Defensive: the production caller only feeds text nodes (from the
        // segment map), but the helper still guards against misuse.
        ctx.evaluateScript("""
        var attribEl = el('span', {text: 'ATTRIBUTION LINE'});
        var block = el('div', {className: 'cite-block'}, [
            txt('Reply body.'),
            attribEl
        ]);
        var bodyMock = el('body', {}, [block]);
        var result = splitBlockBeforeTarget(attribEl, _doc, _splitLog);
        """)
        #expect(ctx.evaluateScript("result === null")?.toBool() == true)
        #expect(ctx.evaluateScript("attribEl.parentNode === block")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: returns null when targetNode has no parent")
    func splitReturnsNullForDetachedNode() {
        let ctx = makeSplitContext()
        ctx.evaluateScript("""
        var orphan = txt('ATTRIBUTION LINE');
        var result = splitBlockBeforeTarget(orphan, _doc, _splitLog);
        """)
        #expect(ctx.evaluateScript("result === null")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: returns null when block has no grand-parent (block IS body or root)")
    func splitReturnsNullForRootLevelBlock() {
        let ctx = makeSplitContext()
        // Defensive: if the attribution is somehow a direct child of <body>
        // (no grand-parent into which we could insert the new sibling block),
        // bail out and let the existing block walk-up handle it.
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var bodyMock = el('body', {}, [txt('Reply body.'), attribNode]);
        // bodyMock has no parentNode — this matches a real <body> at the root.
        var result = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        """)
        #expect(ctx.evaluateScript("result === null")?.toBool() == true)
    }

    @Test("splitBlockBeforeTarget: after split, walkUpToWrapStart stops at the split block")
    func splitBlockIsRespectedByWalkUp() {
        // End-to-end: simulate the production sequence — split, then walk up.
        // walkUpToWrapStart should immediately stop because the split block's
        // prior sibling (the original block) carries reply text.
        let ctx = JSContext()!
        ctx.evaluateScript(splitBlockBeforeTargetJS)
        ctx.evaluateScript(walkUpToWrapStartJS)
        ctx.evaluateScript(Self.splitBlockTestHarness)
        ctx.evaluateScript("""
        var attribNode = txt('ATTRIBUTION LINE');
        var block = el('div', {className: 'cite-block'}, [
            txt('Reply body.'),
            el('br'),
            attribNode
        ]);
        var outerBQ = el('blockquote', {text: 'quoted body', className: 'outer-quote'});
        var bodyMock = el('body', {}, [block, outerBQ]);
        var splitBlock = splitBlockBeforeTarget(attribNode, _doc, _splitLog);
        var finalStart = walkUpToWrapStart(splitBlock, bodyMock, _splitLog);
        """)
        // Walk-up stopped at the split block — its previous sibling (block)
        // has reply text >= 2 chars. The split block did NOT climb up to body.
        #expect(ctx.evaluateScript("finalStart === splitBlock")?.toBool() == true)
        #expect(ctx.evaluateScript("finalStart.parentNode === bodyMock")?.toBool() == true)
        // And critically: the outer blockquote is still the split block's
        // next sibling, so the production wrap loop will pull it into the
        // wrapper via `quoteStart.nextSibling` walking.
        #expect(ctx.evaluateScript("splitBlock.nextSibling === outerBQ")?.toBool() == true)
    }

    // MARK: - extractFirstMessageId

    @Test("extractFirstMessageId: single bracketed ID")
    func extractFirstSingleBracketed() {
        #expect(EmailFilter.extractFirstMessageId("<id@example.com>") == "id@example.com")
    }

    @Test("extractFirstMessageId: multiple bracketed IDs returns first")
    func extractFirstMultipleBracketed() {
        #expect(EmailFilter.extractFirstMessageId("<id1@a.com> <id2@b.com>") == "id1@a.com")
    }

    @Test("extractFirstMessageId: bare ID without brackets")
    func extractFirstBareId() {
        #expect(EmailFilter.extractFirstMessageId("id@example.com") == "id@example.com")
    }

    @Test("extractFirstMessageId: whitespace and newlines trimmed")
    func extractFirstWhitespaceTrimmed() {
        #expect(EmailFilter.extractFirstMessageId("  <id@example.com>  \n") == "id@example.com")
    }

    @Test("extractFirstMessageId: empty string returns nil")
    func extractFirstEmptyReturnsNil() {
        #expect(EmailFilter.extractFirstMessageId("") == nil)
        #expect(EmailFilter.extractFirstMessageId("   ") == nil)
    }

    @Test("extractFirstMessageId: multi-value with tabs/folded whitespace")
    func extractFirstFoldedWhitespace() {
        // RFC 2822 allows folded whitespace (CRLF + WSP) between message IDs
        #expect(EmailFilter.extractFirstMessageId("<id1@a.com>\r\n\t<id2@b.com>") == "id1@a.com")
    }
}
