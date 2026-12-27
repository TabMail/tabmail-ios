/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import Testing
import UIKit
import WebKit
@testable import TabMail

/// What a person can read when they open an email that is attached to another one, and in the email that carries it.
/// The attached email's block is built as every provider builds it (`EmlMarker.build`) and shown by the app's own web
/// view, so the step that folds quoted text away runs as it does in the app.
@MainActor
@Suite("An attached email's text is shown", .serialized)
struct AttachedEmailTextIsShownTests {
    nonisolated static let filename = "inner.eml"

    /// An attached email with the headers a real one has.
    nonisolated static func attached(_ bodyHTML: String, filename: String = Self.filename) -> String {
        EmlMarker.build(
            filename: filename, partSection: "2",
            envelope: .init(
                subject: "Inner", from: "Sam <sam@example.com>", date: Date(), to: ["Ana <ana@example.com>"], cc: []),
            bodyHtml: bodyHTML)
    }

    /// As it was stored before the end of an attached email was marked.
    nonisolated static func withoutEndMark(_ html: String) -> String { html.replacingOccurrences(of: "<!--tm-eml-end-->", with: "") }

    /// What the page shows: its visible text, the fold's label included.
    private func shown(
        _ html: String, sheet: Bool, filename: String = Self.filename, style: UIUserInterfaceStyle = .light,
        thenTapFold: Bool = false, reading: String = "document.body.innerText"
    ) async throws -> String {
        let view = try #require(await HostedRenderView(
            html: html, headerId: nil, previewFilename: sheet ? filename : nil, userInterfaceStyle: style))
        defer { view.tearDown() }
        #expect(await CanaryKit.waitForInitialLoad(view.webView))
        if thenTapFold {
            _ = await CanaryKit.eval(view.webView, "document.querySelectorAll('.tm-quote-toggle').forEach(t => t.click())")
        }
        return await CanaryKit.eval(view.webView, reading)
    }

    // MARK: - The sheet

    @Test("The sheet shows the attached email's text", arguments: [
        ("<html><body><p>Inner words here.</p></body></html>", UIUserInterfaceStyle.light),
        ("<html><body><p>Inner words here.</p></body></html>", .dark),
        (EmailFilter.plainTextToHTML("Inner words here.\nSecond line."), .light),
        (EmailFilter.plainTextToHTML("Inner words here.\nSecond line."), .dark),
        ("Inner words here.", .light),
    ])
    func sheetShowsTheText(_ body: String, _ style: UIUserInterfaceStyle) async throws {
        let text = try await shown("<p>Outer words.</p>" + Self.attached(body), sheet: true, style: style)
        #expect(text.contains("Inner words here."))
        #expect(!text.contains("Outer words."))
        #expect(!text.contains("Show quoted text"))
    }

    @Test("A quote inside the opened attached email is folded, and its toggle shows it")
    func quoteInTheAttachedEmailFolds() async throws {
        let body = "<p>Inner answer.</p><div>On Mon, Sam wrote:</div><blockquote><p>Older words.</p></blockquote>"
        let html = "<p>Outer words.</p>" + Self.attached("<p>Other words.</p>", filename: "other.eml") + Self.attached(body)
        let folded = try await shown(html, sheet: true)
        #expect(folded.contains("Inner answer."))
        #expect(folded.contains("Show quoted text"))
        #expect(!folded.contains("Older words."))
        let open = try await shown(html, sheet: true, thenTapFold: true)
        #expect(open.contains("Inner answer."))
        #expect(open.contains("Older words."))
    }

    /// Text that stands directly in the attached email's body, not in a block of its own.
    @Test("A quote after loose text is folded and the text above it stays")
    func quoteAfterLooseTextFolds() async throws {
        let body = "Inner answer.<br>On Mon, Sam wrote:<br><blockquote>Older words.</blockquote>"
        let html = "<p>Outer words.</p>" + Self.attached(body)
        let folded = try await shown(html, sheet: true)
        #expect(folded.contains("Inner answer."))
        #expect(folded.contains("Show quoted text"))
        #expect(!folded.contains("Older words."))
        #expect(try await shown(html, sheet: true, thenTapFold: true).contains("Older words."))
    }

    @Test("An attached email that begins with a forward or a quote shows its words", arguments: [
        "<div>From: Bo &lt;bo@example.com&gt;</div><div>Date: Monday</div><div>To: Sam</div><div>Subject: Older</div><p>Forwarded words.</p>",
        "<div>---------- Forwarded message ----------</div><div>From: Bo</div><p>Forwarded words.</p>",
        "<div>On Mon, Bo wrote:</div><blockquote>Forwarded words.</blockquote>",
        // Apple Mail, with its own line inside the quote or above it.
        "<blockquote type=\"cite\"><div>Begin forwarded message:</div><div>From: Bo &lt;bo@example.com&gt;</div><div>Subject: Older</div><div>Date: Monday</div><div>To: Sam</div><p>Forwarded words.</p></blockquote>",
        "<div>Begin forwarded message:</div><blockquote type=\"cite\"><div>From: Bo &lt;bo@example.com&gt;</div><div>Subject: Older</div><div>Date: Monday</div><div>To: Sam</div></blockquote><blockquote type=\"cite\"><p>Forwarded words.</p></blockquote>",
    ])
    func forwardKeepsItsWords(_ body: String) async throws {
        let text = try await shown("<p>Outer words.</p>" + Self.attached(body), sheet: true)
        #expect(text.contains("Forwarded words."))
    }

    @Test("The sheet shows only the attached email that was opened")
    func onlyTheOpenedOne() async throws {
        let html = "<p>Outer words.</p><div>On Mon, Sam wrote:</div><blockquote>Outer quote.</blockquote>"
            + Self.attached("<p>Other words.</p>", filename: "other.eml")
            + Self.attached("<p>Inner words here.</p>")
        let text = try await shown(html, sheet: true)
        #expect(text.contains("Inner words here."))
        #expect(!text.contains("Other words."))
        #expect(!text.contains("Outer words."))
        #expect(!text.contains("Outer quote."))
        #expect(!text.contains("Show quoted text"))
    }

    /// An attached email as IMAP lists it, with its own HTML when it has any.
    private static func email(_ section: String, _ filename: String, _ html: String?) -> [MessagePart] {
        let carried = MessagePart(
            sectionString: section, contentType: "message/rfc822", filename: filename,
            embeddedMessageInfo: MessageInfo(
                sequenceNumber: SequenceNumber(0), subject: "Older", from: "bo@example.com",
                to: ["sam@example.com"], cc: [], date: Date()))
        return [carried] + (html.map { [part(section + ".1", $0)] } ?? [])
    }

    private static func part(_ section: String, _ html: String) -> MessagePart {
        MessagePart(sectionString: section, contentType: "text/html; charset=utf-8", data: Data(html.utf8))
    }

    /// The HTML the app stores for an IMAP email with these parts.
    private static func stored(_ parts: [MessagePart]) throws -> String {
        let message = Message(header: MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Outer"), parts: parts)
        return try #require(IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"))
    }

    /// IMAP writes an email that the attached one carries into the attached one's block, below its header rows.
    @Test("An email inside the attached one isn't folded away", arguments: ["<p>Inner words here.</p>", nil])
    func emailInsideTheAttachedOneIsShown(_ body: String?) async throws {
        let html = try Self.stored([Self.part("1", "<p>Outer words.</p>")] + Self.email("2", Self.filename, body)
            + Self.email("2.2", "inside.eml", "<p>Words of the email inside.</p>"))
        let text = try await shown(html, sheet: true)
        #expect(text.contains("Words of the email inside."))
        #expect(text.contains("bo@example.com"))
        #expect(text.contains("Inner words here.") == (body != nil))
        #expect(!text.contains("Show quoted text"))
    }

    /// Most mail apps send each email's HTML as a whole document, so one document lies inside another.
    @Test("Each attached email shows its own text when any of the emails is a whole HTML document",
          arguments: [true, false], [(true, true), (true, false), (false, true), (false, false)])
    func wholeDocumentsInsideEachOther(_ outerIsWhole: Bool, _ innerAreWhole: (Bool, Bool)) async throws {
        func html(_ words: String, _ whole: Bool) -> String {
            whole ? "<html><head></head><body><p>\(words)</p></body></html>" : "<p>\(words)</p>"
        }
        let parts = [Self.part("1", html("Outer words.", outerIsWhole))]
            + Self.email("2", Self.filename, html("Inner words here.", innerAreWhole.0))
            + Self.email("2.2", "inside.eml", html("Words of the email inside.", innerAreWhole.1))
            + Self.email("3", "next.eml", html("Words of the next one.", true))
        // The app adds an invitation's details after the attached emails.
        let stored = try Self.stored(parts) + "<p>Added words.</p>"

        let carrying = try await shown(stored, sheet: false)
        #expect(carrying.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) } == ["Outer words.", "Added words."])
        let opened = try await shown(stored, sheet: true)
        #expect(opened.contains("Inner words here."))
        #expect(opened.contains("Words of the email inside."))
        #expect(!opened.contains("Words of the next one."))
        let next = try await shown(stored, sheet: true, filename: "next.eml")
        #expect(next.contains("Words of the next one."))
        #expect(!next.contains("Inner words here."))
    }

    /// A file placed inside the text splits it into several HTML parts, and each can be a whole document.
    @Test("Every HTML part of an attached email is shown, and only in its own sheet", arguments: [true, false])
    func severalHTMLParts(_ carriesAnother: Bool) async throws {
        func document(_ words: String) -> String { "<html><head></head><body><p>\(words)</p></body></html>" }
        var parts = [Self.part("1", document("Outer words."))]
            + Self.email("2", Self.filename, document("First words."))
            + [Self.part("2.2", document("Second words."))]
        if carriesAnother {
            parts += Self.email("2.3", "inside.eml", document("First words inside."))
                + [Self.part("2.3.2", document("Second words inside."))]
        }
        parts += Self.email("3", "next.eml", document("Words of the next one."))
        let stored = try Self.stored(parts) + "<p>Added words.</p>"

        let carrying = try await shown(stored, sheet: false)
        #expect(carrying.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) } == ["Outer words.", "Added words."])
        let opened = try await shown(stored, sheet: true)
        for words in ["First words.", "Second words."] + (carriesAnother ? ["First words inside.", "Second words inside."] : []) {
            #expect(opened.contains(words), "\(words)")
        }
        #expect(!opened.contains("Words of the next one."))
        #expect(try await shown(stored, sheet: true, filename: "next.eml").contains("Words of the next one."))
    }

    /// The line below the quote would be an answer between two quotes if the quote of the email inside counted.
    @Test("The opened attached email's own quote is folded when an email inside it has a quote too")
    func quoteWithAnEmailInside() async throws {
        let html = try Self.stored([Self.part("1", "<p>Outer words.</p>")]
            + Self.email("2", Self.filename, "<p>Inner answer.</p><div>On Mon, Sam wrote:</div><blockquote>Older words.</blockquote><p>Sent from my phone.</p>")
            + Self.email("2.2", "inside.eml", "<p>Words of the email inside.</p><blockquote>Its quote.</blockquote>"))
        let folded = try await shown(html, sheet: true)
        #expect(folded.contains("Inner answer."))
        #expect(folded.contains("Show quoted text"))
        #expect(!folded.contains("Older words."))
        let open = try await shown(html, sheet: true, thenTapFold: true)
        #expect(open.contains("Older words."))
        #expect(open.contains("Words of the email inside."))
    }

    /// One closing tag too many puts the rest of the email directly into the app's block for it.
    @Test("With a closing tag too many, the opened attached email's quote stays in the sheet")
    func quoteAfterAnExtraClosingTag() async throws {
        let body = "<div>Hello.</div></div>Inner answer.<br>On Mon, Sam wrote:<br><blockquote>Older words.</blockquote>"
        let text = try await shown("<p>Outer words.</p>" + Self.attached(body), sheet: true, thenTapFold: true)
        #expect(text.contains("Inner answer."))
        #expect(text.contains("Older words."))
    }

    /// Too many closing tags end the app's block as well, so the rest of the attached email stands behind it.
    @Test("With several closing tags too many, the sheet shows all of its attached email and nothing of the other one", arguments: ["2", "3"])
    func textAfterSeveralExtraClosingTags(_ section: String) async throws {
        func attached(_ section: String) -> String {
            EmlMarker.build(filename: Self.filename, partSection: section, envelope: .init(),
                            bodyHtml: "<p>First words of \(section).</p></div></div></div><p>Last words of \(section).</p>")
        }
        let stored = "<p>Outer words.</p>" + attached("2") + attached("3")
        let text = try await shown(try #require(EmailFilter.emlSheetHtml(stored, partSection: section)), sheet: true)
        #expect(text.contains("First words of \(section).") && text.contains("Last words of \(section)."))
        #expect(!text.contains("words of \(section == "2" ? "3" : "2")") && !text.contains("Outer words."))
    }

    /// Without the mark, what stands behind surplus closing tags can be the carrying email's, so it stays hidden.
    @Test("What follows the last attached email never shows in its sheet", arguments: [true, false], ["", "</div></div></div>"])
    func nothingOfTheCarryingEmail(_ hasEndMark: Bool, _ surplus: String) async throws {
        let block = Self.attached("<p>Inner words.</p>" + surplus + "<p>Last inner words.</p>")
        let stored = "<p>Outer words.</p>" + (hasEndMark ? block : Self.withoutEndMark(block))
            + "<p>Later words.</p><div class=\"tm-ics-collapsible\">Invitation.</div>"
        let text = try await shown(try #require(EmailFilter.emlSheetHtml(stored, partSection: "2")), sheet: true)
        #expect(text.contains("Inner words."))
        #expect(text.contains("Last inner words.") == (hasEndMark || surplus.isEmpty))
        #expect(!text.contains("Outer words.") && !text.contains("Later words."))
        #expect(!text.contains("Invitation.") && !text.contains("invite details"))
    }

    /// The sender of the attached email writes the app's own class names into it.
    @Test("Class names a sender copies from the app don't hide the attached email's text", arguments: [
        "<p>Inner words here.</p><div class=\"tm-eml-headers\">On Mon, Bo wrote:</div><p>More words.</p>",
        "<p>Inner words here.</p><div class=\"tm-eml-section\" data-filename=\"x.eml\">On Mon, Bo wrote:</div><p>More words.</p>",
        "<p>Inner words here.</p><div class=\"tm-quote-wrapper\"></div><p>More words.</p>",
        "<p>Inner words here.</p><div>More words.<div class=\"tm-eml-headers\">x</div>On Mon, Bo wrote:<br><blockquote>Older words.</blockquote></div>",
    ])
    func copiedClassNamesHideNothing(_ body: String) async throws {
        let text = try await shown("<p>Outer words.</p>" + Self.attached(body), sheet: true)
        #expect(text.contains("Inner words here."))
        #expect(text.contains("More words."))
    }

    // MARK: - The email that carries it

    @Test("The carrying email shows its own text and no fold for the attached one", arguments: [
        "<p>Outer words.</p>", "Outer words.", "<html><body><div><p>Outer words.</p></div></body></html>",
    ], [true, false])
    func carryingEmailShowsItsText(_ body: String, _ hasEndMark: Bool) async throws {
        let inner = Self.attached("<p>Inner answer.</p><div>On Mon, Sam wrote:</div><blockquote>Older words.</blockquote>")
        let text = try await shown(body + (hasEndMark ? inner : Self.withoutEndMark(inner)), sheet: false)
        #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == "Outer words.")
    }

    @Test("An email with nothing but an attached one shows no fold")
    func emptyCarryingEmailShowsNoFold() async throws {
        let text = try await shown(Self.attached("<p>Inner words here.</p>"), sheet: false)
        #expect(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("The carrying email's own quote is folded whatever the attached one holds", arguments: [
        "<p>Outer words.</p><div>On Mon, Bo wrote:</div><blockquote>Older outer words.</blockquote>",
        "<p>Outer words.</p><p>&gt; Older outer words.</p><p>&gt; A second line.</p>",
    ], [true, false])
    func carryingEmailsQuoteFolds(_ body: String, _ hasEndMark: Bool) async throws {
        let lines = (1...12).map { "<p>Inner line \($0).</p>" }.joined()
        let inner = Self.attached("<blockquote>Inner quote.</blockquote>" + lines + "<blockquote>Last.</blockquote>")
        let html = body + (hasEndMark ? inner : Self.withoutEndMark(inner))
        let folded = try await shown(html, sheet: false)
        #expect(folded.contains("Outer words."))
        #expect(folded.contains("Show quoted text"))
        #expect(!folded.contains("Older outer words."))
        #expect(!folded.contains("Inner"))
        let open = try await shown(html, sheet: false, thenTapFold: true)
        #expect(open.contains("Older outer words."))
        #expect(!open.contains("Inner"))
    }

    @Test("An answer between quoted lines stays shown whatever the attached email holds", arguments: [true, false])
    func answerBetweenQuotedLinesStays(_ hasEndMark: Bool) async throws {
        let body = "<p>&gt; First question.</p><p>&gt; Its second line.</p><p>My answer.</p>"
            + "<p>&gt; Second question.</p><p>&gt; Its second line.</p>"
        let inner = Self.attached("<blockquote>Inner quote.</blockquote>")
        let text = try await shown(body + (hasEndMark ? inner : Self.withoutEndMark(inner)), sheet: false)
        #expect(text.contains("My answer."))
        #expect(text.contains("First question."))
        #expect(!text.contains("Show quoted text"))
    }

    /// The app hides these blocks in every email; what stands around them stays.
    @Test("The app's class name in a sender's own email hides nothing more than before", arguments: [
        "<p>Own words.</p><div class=\"tm-eml-section\">On Mon, Bo wrote:</div><p>More words.</p>",
        "<div>Own words.<div class=\"tm-eml-section\">x</div>On Tue, Bo wrote:<br><blockquote>Older words.</blockquote></div>",
    ])
    func copiedClassNameInAnOrdinaryEmail(_ html: String) async throws {
        let text = try await shown(html, sheet: false)
        #expect(text.contains("Own words."))
        #expect(!text.contains("On Mon, Bo wrote:"))
    }

    /// The control: an email without an attached one is folded as before, also when it is nothing but a forward.
    @Test("An email without an attached one is folded as before", arguments: [
        ("<p>Own words.</p><div>On Mon, Bo wrote:</div><blockquote>Older words.</blockquote>", "Show quoted text", true),
        ("<div>---------- Forwarded message ----------</div><div>From: Bo</div><p>Older words.</p>", "Show forwarded message", false),
        ("<div class=\"tm-eml-headers\"><p>Own words.</p><div>On Mon, Bo wrote:</div><blockquote>Older words.</blockquote></div>", "Show quoted text", true),
    ])
    func otherEmailsFoldAsBefore(_ body: String, _ label: String, _ hasOwnWords: Bool) async throws {
        let folded = try await shown(body, sheet: false)
        #expect(folded.contains("Own words.") == hasOwnWords)
        #expect(folded.contains(label))
        #expect(!folded.contains("Older words."))
        #expect(try await shown(body, sheet: false, thenTapFold: true).contains("Older words."))
    }

    @Test("The quote of an email whose text stands directly in the page is folded as before")
    func quoteAfterLooseTextInAnOrdinaryEmail() async throws {
        let body = "Own words.<br>On Mon, Bo wrote:<br><blockquote>Older words.</blockquote>"
        #expect(try await shown(body, sheet: false).contains("Own words."))
        let folds = try await shown(body, sheet: false, reading: "String(document.querySelectorAll('.tm-quote-wrapper').length)")
        #expect(folds == "1")
    }
}
