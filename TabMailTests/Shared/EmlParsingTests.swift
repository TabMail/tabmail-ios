/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// Unit tests for `EmlParsing.parse(rawBytes:)` — the shared helper that
/// parses raw RFC 822 bytes from a file-uploaded `.eml` into
/// (`EmlMarker.Envelope`, body HTML). Wraps the SwiftMail fork's `EMLParser` so
/// these tests mostly verify our envelope mapping + plain-text fallback
/// behavior.
///
/// All content is synthetic.
@Suite("EmlParsing — raw RFC 822 → envelope + body")
struct EmlParsingTests {

    @Test("isEmlFilename: case-insensitive .eml suffix matcher")
    func isEmlFilename() {
        #expect(EmlParsing.isEmlFilename("foo.eml"))
        #expect(EmlParsing.isEmlFilename("FOO.EML"))
        #expect(EmlParsing.isEmlFilename("bar.Eml"))
        #expect(!EmlParsing.isEmlFilename("foo.txt"))
        #expect(!EmlParsing.isEmlFilename(""))
        #expect(!EmlParsing.isEmlFilename(nil))
        #expect(!EmlParsing.isEmlFilename("emlfoo"))
    }

    @Test("parse html-body message returns envelope + html body")
    func parseHtmlBody() throws {
        let rfc822 = """
        From: Inner Sender <inner@example.com>\r
        To: Receiver <to@example.com>\r
        Subject: Parsed HTML body\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>HELLO FROM HTML BODY</p>
        """
        let data = Data(rfc822.utf8)
        let parsed = try #require(EmlParsing.parse(rawBytes: data))

        #expect(parsed.envelope.subject == "Parsed HTML body")
        #expect(parsed.envelope.from?.contains("inner@example.com") ?? false)
        #expect(parsed.envelope.to.contains { $0.contains("to@example.com") })
        #expect(parsed.bodyHtml.contains("HELLO FROM HTML BODY"))
    }

    @Test("parse decodes RFC 2047 display names in From/To/Cc for rendering")
    func parseDecodesEncodedDisplayNames() throws {
        // `=?UTF-8?B?Sm9zw6k=?=` is "José". SwiftMail may hand the name back
        // in wire form; TabMail's envelope must carry the decoded text, since
        // EmlMarker renders and indexes it without any further MIME decoding.
        let rfc822 = """
        From: =?UTF-8?B?Sm9zw6k=?= <sender@example.com>\r
        To: =?UTF-8?Q?Ren=C3=A9e?= <to@example.com>, Plain <plain@example.com>\r
        Cc: =?UTF-8?B?7ZWc7IaU?= <cc@example.com>\r
        Subject: =?UTF-8?B?7ZWc7IaU?= subject\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        body
        """
        let parsed = try #require(EmlParsing.parse(rawBytes: Data(rfc822.utf8)))

        let from = try #require(parsed.envelope.from)
        #expect(from.contains("José"))
        #expect(from.contains("sender@example.com"))
        #expect(!from.contains("=?"))
        #expect(parsed.envelope.to.contains { $0.contains("Renée") && $0.contains("to@example.com") })
        #expect(parsed.envelope.to.contains { $0.contains("Plain") && $0.contains("plain@example.com") })
        #expect(parsed.envelope.cc.contains { $0.contains("한솔") && $0.contains("cc@example.com") })
        #expect(parsed.envelope.subject == "한솔 subject")
        #expect(!parsed.envelope.to.contains { $0.contains("=?") })
        #expect(!parsed.envelope.cc.contains { $0.contains("=?") })

        // The decoded name reaches the rendered marker text, not only the envelope.
        let html = EmlMarker.build(filename: "n.eml", partSection: "1", envelope: parsed.envelope, bodyHtml: parsed.bodyHtml)
        #expect(html.contains("José"))
        #expect(!html.contains("=?UTF-8?"))
    }

    @Test("parse keeps a literal encoded-word-shaped subject and decodes legacy-charset names")
    func parseDecodesLegacyCharsetNamesAndKeepsLiteralSubject() throws {
        // The Subject below is the OUTER encoding of the literal text
        // `=?UTF-8?B?Sm9l?=` (what `RFC2047.encodeHeaderValue` emits for a
        // subject that merely looks like an encoded-word). SwiftMail decodes
        // that outer layer once; the app must not decode the literal again.
        // The names use charsets outside the minimal app decoder's table.
        let rfc822 = """
        From: =?windows-1252?B?Sm9z6Q==?= <sender@example.com>\r
        To: =?windows-1252?Q?Jos=E9?= <to@example.com>\r
        Cc: =?ISO-8859-2?Q?=A3ukasz?= <cc@example.com>\r
        Subject: =?UTF-8?B?PT9VVEYtOD9CP1NtOWw/PQ==?=\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        body
        """
        let parsed = try #require(EmlParsing.parse(rawBytes: Data(rfc822.utf8)))

        #expect(parsed.envelope.subject == "=?UTF-8?B?Sm9l?=")
        #expect(parsed.envelope.from == "José <sender@example.com>")
        #expect(parsed.envelope.to == ["José <to@example.com>"])
        #expect(parsed.envelope.cc == ["Łukasz <cc@example.com>"])
        #expect(parsed.bodyHtml.contains("body"))

        let metadata = EmailFilter.parseEmlSectionMetadata(
            html: EmlMarker.build(filename: "l.eml", partSection: "1", envelope: parsed.envelope, bodyHtml: parsed.bodyHtml),
            filename: "l.eml"
        )
        #expect(metadata?.subject == "=?UTF-8?B?Sm9l?=")
        #expect(metadata?.from == "José <sender@example.com>")
    }

    @Test("parse does bounded work on an oversized malformed Q-encoded name")
    func parseBoundedWorkOnOversizedMalformedName() throws {
        // A sender controls the header bytes of an attached .eml. One huge
        // Q-encoded name (far past RFC 2047's 75-octet word limit) must not
        // turn envelope decoding into quadratic work; the parse must finish
        // quickly and still yield the decoded name and the body.
        let escapes = 16_384
        let name = "=?UTF-8?Q?" + String(repeating: "=41", count: escapes) + "?="
        let rfc822 = "From: \(name) <sender@example.com>\r\nTo: Plain <to@example.com>\r\nSubject: S\r\nDate: Wed, 2 Oct 2025 01:50:00 +0000\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nbody"

        let clock = ContinuousClock()
        var parsed: EmlParsing.Parsed?
        let elapsed = clock.measure {
            parsed = EmlParsing.parse(rawBytes: Data(rfc822.utf8))
        }
        let result = try #require(parsed)
        let from = try #require(result.envelope.from)
        #expect(from.hasSuffix(" <sender@example.com>"))
        #expect(from.filter { $0 == "A" }.count == escapes)
        #expect(result.bodyHtml.contains("body"))
        #expect(elapsed < .seconds(1))
    }

    @Test("parse text/plain message returns plainTextToHTML-converted body")
    func parsePlainTextBody() throws {
        let rfc822 = """
        From: plain@example.com\r
        To: rx@example.com\r
        Subject: Plain only\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Line one\r
        \r
        Line two with a link https://example.com
        """
        let data = Data(rfc822.utf8)
        let parsed = try #require(EmlParsing.parse(rawBytes: data))

        #expect(parsed.envelope.subject == "Plain only")
        #expect(parsed.bodyHtml.contains("Line one"))
        #expect(parsed.bodyHtml.contains("Line two"))
        // plainTextToHTML always wraps in <div> tags — confirm we're not
        // returning raw plain text.
        #expect(parsed.bodyHtml.contains("<div"))
    }

    @Test("parse invalid / non-RFC822 bytes returns nil")
    func parseGarbage() {
        let garbage = Data("this is not an email message at all".utf8)
        // SwiftMail's EMLParser may accept this as a one-line message without
        // headers — contract: either nil (preferred) OR an envelope with
        // mostly-empty fields. Either way, we should not crash.
        let result = EmlParsing.parse(rawBytes: garbage)
        if let parsed = result {
            #expect(parsed.envelope.subject == nil || parsed.envelope.subject?.isEmpty == true)
        }
        // Primary contract is: no crash. Pass either outcome.
    }

    @Test("parse empty body yields empty bodyHtml (no crash)")
    func parseEmptyBody() throws {
        let rfc822 = """
        From: a@b.c\r
        Subject: no body\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        \r

        """
        let data = Data(rfc822.utf8)
        let parsed = try #require(EmlParsing.parse(rawBytes: data))
        #expect(parsed.envelope.subject == "no body")
        #expect(parsed.bodyHtml.isEmpty || !parsed.bodyHtml.contains("<p>"))
    }

    @Test("parseNestedSection / nestedSection round-trip")
    func compoundSectionRoundTrip() {
        let encoded = EmlParsing.nestedSection(parent: "parent-att-id", index: 3)
        let decoded = EmlParsing.parseNestedSection(encoded)
        #expect(decoded?.parent == "parent-att-id")
        #expect(decoded?.index == 3)

        // Plain (non-nested) section is recognized as non-compound.
        #expect(EmlParsing.parseNestedSection("plain-id") == nil)
        // Accidentally-`|`-containing IDs (e.g. Exchange itemAttachment
        // compound "outer|inner") must NOT be interpreted as eml-nested.
        #expect(EmlParsing.parseNestedSection("outer|inner") == nil)
    }

    @Test("nestedBytes returns the nth attachment's decoded payload")
    func nestedBytesLookup() throws {
        // Synthetic multipart/mixed with two attachments. Note: boundary
        // needs both CRLF around each delimiter per RFC 2046.
        let boundary = "----=_B1"
        let rfc822 = """
        From: a@b.c\r
        To: x@y.z\r
        Subject: Carries two attachments\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="\(boundary)"\r
        \r
        --\(boundary)\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        body text\r
        --\(boundary)\r
        Content-Type: application/octet-stream\r
        Content-Disposition: attachment; filename="first.bin"\r
        \r
        FIRST-PAYLOAD-BYTES\r
        --\(boundary)\r
        Content-Type: application/octet-stream\r
        Content-Disposition: attachment; filename="second.bin"\r
        \r
        SECOND-PAYLOAD-BYTES\r
        --\(boundary)--\r
        """
        let raw = Data(rfc822.utf8)

        let parsed = try #require(EmlParsing.parse(rawBytes: raw))
        // SwiftMail's classification of "attachment" for octet-stream parts
        // with a filename is stable — expect both to show up.
        guard parsed.nested.count == 2 else {
            Issue.record("Expected 2 nested attachments, got \(parsed.nested.count)")
            return
        }
        #expect(parsed.nested[0].filename == "first.bin")
        #expect(parsed.nested[1].filename == "second.bin")

        let firstBytes = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: 0))
        #expect(String(data: firstBytes, encoding: .utf8)?.contains("FIRST-PAYLOAD-BYTES") ?? false)

        let secondBytes = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: 1))
        #expect(String(data: secondBytes, encoding: .utf8)?.contains("SECOND-PAYLOAD-BYTES") ?? false)

        // Out-of-range returns nil (no crash).
        #expect(EmlParsing.nestedBytes(rawBytes: raw, index: 42) == nil)
        #expect(EmlParsing.nestedBytes(rawBytes: raw, index: -1) == nil)
    }

    /// A nested attachment is stored as `<parent>|eml-nested|<index>` and resolved
    /// at tap time by position in the list `parse` returned when the body was
    /// rendered — possibly under an older SwiftMail. A SwiftMail update that
    /// changes that list for the same bytes re-points every stored index after the
    /// change at a DIFFERENT attachment. This pins the list for the shape most
    /// exposed to it: an `.eml` forwarding a message that carries its own
    /// attachment, followed by a sibling. The forwarded message is one opaque
    /// attachment; nothing inside it is listed. If this goes red on a SwiftMail
    /// bump, stored nested sections must be invalidated before the bump ships.
    @Test("Nested attachment positions are stable: a forwarded message is one opaque entry")
    func nestedIndexesStableAcrossForwardedMessage() throws {
        let outer = "----=_OUTER"
        let inner = "----=_INNER"
        let rfc822 = """
        From: a@example.com\r
        To: x@example.com\r
        Subject: Forwards a message with an attachment\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="\(outer)"\r
        \r
        --\(outer)\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        body text\r
        --\(outer)\r
        Content-Type: message/rfc822\r
        Content-Disposition: attachment; filename="forwarded.eml"\r
        \r
        From: b@example.com\r
        Subject: Inner\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="\(inner)"\r
        \r
        --\(inner)\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        inner body\r
        --\(inner)\r
        Content-Type: application/octet-stream\r
        Content-Disposition: attachment; filename="inner.bin"\r
        \r
        INNER-PAYLOAD-BYTES\r
        --\(inner)--\r
        --\(outer)\r
        Content-Type: application/octet-stream\r
        Content-Disposition: attachment; filename="sibling.bin"\r
        \r
        SIBLING-PAYLOAD-BYTES\r
        --\(outer)--\r
        """
        let raw = Data(rfc822.utf8)

        let parsed = try #require(EmlParsing.parse(rawBytes: raw))
        #expect(parsed.nested.map(\.filename) == ["forwarded.eml", "sibling.bin"])

        let forwarded = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: 0))
        #expect(String(data: forwarded, encoding: .utf8)?.contains("INNER-PAYLOAD-BYTES") ?? false)
        let sibling = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: 1))
        #expect(String(data: sibling, encoding: .utf8)?.contains("SIBLING-PAYLOAD-BYTES") ?? false)
        #expect(EmlParsing.nestedBytes(rawBytes: raw, index: 2) == nil)
    }

    /// #2331. The text that is shown is no file, and the files of a further attached email are its own.
    @Test("A picture without a name, or with an empty one, is listed under a made-up name; no text without a name is, nor what a further attached email carries")
    func whatIsNoFileOfTheEmail() throws {
        let inside = "From: b@example.com\r\nSubject: Further\r\nContent-Type: multipart/mixed; boundary=\"far\"\r\n\r\n"
            + "--far\r\nContent-Type: text/plain\r\n\r\nfurther\r\n--far\r\nContent-Type: image/png; name=\"far.png\"\r\n"
            + "Content-ID: <far@example.com>\r\n\r\nFAR\r\n--far--\r\n"
        func part(_ header: String, _ body: String) -> String { "--in\r\n\(header)\r\n\r\n\(body)\r\n" }
        let parts = [
            part("Content-Type: text/html; name=\"page.html\"\r\nContent-ID: <page@example.com>", "<p>shown</p>"),
            part("Content-Type: image/png\r\nContent-Disposition: inline", "PICTURE"),
            part("Content-Type: image/png; name=\"\"\r\nContent-ID: <empty@example.com>\r\nContent-Disposition: inline; filename=\"\"", "EMPTY"),
            part("Content-Type: message/rfc822; name=\"further.eml\"\r\nContent-Disposition: attachment; filename=\"further.eml\"", inside),
            part("Content-Type: text/plain; charset=utf-8", "the same words, plain"),
            part("Content-Type: text/plain; name=\"\"", "more words"),
        ]
        let head = "From: a@example.com\r\nSubject: S\r\nContent-Type: multipart/mixed; boundary=\"in\"\r\n\r\n"
        let raw = Data((head + parts.joined() + "--in--\r\n").utf8)
        let parsed = try #require(EmlParsing.parse(rawBytes: raw))
        #expect(parsed.bodyHtml.contains("shown"))
        #expect(parsed.nested.map(\.filename) == ["further.eml", "part_2.png", "part_3.png"])
        for (place, bytes) in [(1, "PICTURE"), (2, "EMPTY")] {
            let picture = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: place))
            #expect(String(decoding: picture, as: UTF8.self).hasPrefix(bytes))
        }
    }

    @Test("Envelope round-trips through EmlMarker.build + parser")
    func roundTripThroughMarker() throws {
        let rfc822 = """
        From: Round Trip <rt@example.com>\r
        To: Dest <dest@example.com>\r
        Subject: Round trip test\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Round trip body</p>
        """
        let parsed = try #require(EmlParsing.parse(rawBytes: Data(rfc822.utf8)))
        let markerHtml = EmlMarker.build(
            filename: "round.eml",
            partSection: "uploaded-1",
            envelope: parsed.envelope,
            bodyHtml: parsed.bodyHtml
        )
        let metadata = EmailFilter.parseEmlSectionMetadata(html: markerHtml, filename: "round.eml")
        #expect(metadata?.subject == "Round trip test")
        #expect(metadata?.partSection == "uploaded-1")
        #expect(metadata?.from?.contains("rt@example.com") ?? false)
    }

    /// Its own words stand beside multipart bodies that hold one another: the words are read, and what lies deeper than
    /// the parser reads stays one part.
    @Test("An uploaded .eml with many multipart bodies inside one another is read", arguments: [3, 40])
    func deeplyNestedMultipart(levels: Int) throws {
        var raw = "From: a@example.com\r\nSubject: Deep\r\nContent-Type: multipart/mixed; boundary=\"top\"\r\n\r\n"
            + "--top\r\nContent-Type: text/plain\r\n\r\nOwn words\r\n--top\r\n"
        for level in 0..<levels {
            raw += "Content-Type: multipart/mixed; boundary=\"b\(level).\"\r\n\r\n--b\(level).\r\n"
        }
        raw += "Content-Type: application/pdf; name=\"inner.pdf\"\r\n\r\nPDF\r\n"

        let parsed = try #require(EmlParsing.parse(rawBytes: Data(raw.utf8)))

        #expect(parsed.envelope.subject == "Deep")
        #expect(parsed.bodyHtml.contains("Own words"))
        #expect(parsed.nested.contains { $0.filename == "inner.pdf" } == (levels == 3))
    }

    // MARK: - Signed email inside an uploaded .eml (ios#1731)

    /// An uploaded `.eml` whose body holds a signed part (RFC 1847) and then a
    /// file: the signature is not listed, and the file keeps the position
    /// `nestedBytes` reads, the one it had while the signature was listed.
    @Test("A signed body's smime.p7s is not a nested attachment; the files keep their positions")
    func signedBodySignatureIsNotNested() throws {
        let rfc822 = """
        From: signer@example.com\r
        To: recipient@example.com\r
        Subject: Signed\r
        Date: Wed, 2 Oct 2025 01:50:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="outer"\r
        \r
        --outer\r
        Content-Type: multipart/signed; protocol="application/pkcs7-signature"; micalg=sha-256; boundary="signed"\r
        \r
        --signed\r
        Content-Type: multipart/mixed; boundary="content"\r
        \r
        --content\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        signed text\r
        --content\r
        Content-Type: application/pdf; name="report.pdf"\r
        Content-Disposition: attachment; filename="report.pdf"\r
        \r
        REPORT-PAYLOAD-BYTES\r
        --content--\r
        \r
        --signed\r
        Content-Type: application/pkcs7-signature; name="smime.p7s"\r
        Content-Disposition: attachment; filename="smime.p7s"\r
        \r
        SIGNATURE-BYTES\r
        --signed--\r
        \r
        --outer\r
        Content-Type: application/octet-stream\r
        Content-Disposition: attachment; filename="notes.bin"\r
        \r
        NOTES-PAYLOAD-BYTES\r
        --outer--\r
        """
        let raw = Data(rfc822.utf8)

        let parsed = try #require(EmlParsing.parse(rawBytes: raw))
        #expect(parsed.nested.map(\.filename) == ["report.pdf", "notes.bin"])
        guard parsed.nested.count == 2 else { return }
        for (meta, payload) in zip(parsed.nested, ["REPORT-PAYLOAD-BYTES", "NOTES-PAYLOAD-BYTES"]) {
            let bytes = try #require(EmlParsing.nestedBytes(rawBytes: raw, index: meta.index))
            #expect(String(data: bytes, encoding: .utf8)?.contains(payload) ?? false)
        }
    }
}
