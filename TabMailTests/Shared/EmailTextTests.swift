/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail
import Testing
@testable import TabMail

/// Which texts of an email become its page, and in what order. `SeveralTextsTests` has the whole emails, through the readers.
@Suite("EmailText")
struct EmailTextTests {
    private func page(_ text: String, _ versions: [EmailText.Version] = []) -> EmailText { .init(isPage: true, text: text, versions: versions) }
    private func words(_ text: String, _ versions: [EmailText.Version] = []) -> EmailText { .init(isPage: false, text: text, versions: versions) }

    @Test("One page is itself, byte for byte, and plain texts alone make none")
    func single() {
        #expect(EmailText.page(of: [page("<p>hi</p>\r\n")]) == "<p>hi</p>\r\n")
        #expect(EmailText.page(of: [words("hi"), words("there")]) == nil)
        #expect(EmailText.plain(of: [words("hi\r\n"), words(" "), words("there")]) == "hi\r\n there")
        #expect(EmailText.page(of: [page("<p></p>"), words(" ")]) == "<p></p>", "nothing to show instead of it")
        #expect(EmailText.page(of: []) == nil)
        #expect(EmailText.plain(of: [page("<p>hi</p>")]) == nil)
    }

    @Test("One line parts a plain text from a page, and none stands between two of a kind")
    func line() throws {
        let html = try #require(EmailText.page(of: [words("one"), words("two"), page("<p>three</p>"), page("<p>four</p>"), words("five")]))
        #expect(html.components(separatedBy: "<hr").count == 3)
        let places = ["one", "two", "<hr", "three", "four"].compactMap { html.range(of: $0)?.lowerBound }
        #expect(places.count == 5)
        #expect(places == places.sorted())
        #expect(html.hasSuffix(EmailFilter.plainTextToPagePart("five")))
    }

    @Test("A plain text beside a page stays text, also when it looks like a part of a page")
    func wordsAreNoMarkup() throws {
        let html = try #require(EmailText.page(of: [page("<p>Page</p>"), words("Write <img src=x> & \"cid:a\"")]))
        #expect(!html.contains("<img"))
        #expect(html.contains("&lt;img src=x&gt; &amp; "))
        #expect(!html.contains("cid:"))
    }

    @Test("Of the versions of one text the first page is shown, and of an alternative inside another one only what is shown of it")
    func versions() throws {
        let outer: (Int) -> EmailText.Version = { .init(alternative: [], branch: $0) }
        let inner: (Int) -> EmailText.Version = { .init(alternative: [1], branch: $0) }
        let html = EmailText.page(of: [
            words("plain", [outer(0)]), words("inner plain", [outer(1), inner(0)]), page("<p>inner page</p>", [outer(1), inner(1)]),
            page("<p>second page</p>", [outer(2)])])
        #expect(html == "<p>inner page</p>")
    }

    @Test("A draft opens with its last version that has something to see, or else with the last one that has a text")
    func lastToShow() {
        #expect(EmailText.lastToShow([.words, .page, nil]) == 1)
        #expect(EmailText.lastToShow([.page, .words, .nothing]) == 1)
        #expect(EmailText.lastToShow([.nothing, .nothing, nil]) == 1)
        #expect(EmailText.lastToShow([nil, nil]) == nil)
    }

    /// `parts` below an email with a page or without, on a mail server account.
    private func html(_ parts: [MessagePart]) -> String? {
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Outer")
        info.parts = parts
        return IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: Message(header: info, parts: parts), type: "text/html")
    }

    private func part(_ section: String, _ type: String, _ text: String, name: String? = nil, disposition: String? = nil, in multipart: String = "mixed") -> MessagePart {
        MessagePart(sectionString: section, contentType: type, disposition: disposition, filename: name, data: Data(text.utf8),
                    enclosingMultiparts: [EnclosingMultipart(path: [], subtype: multipart)])
    }

    @Test("Mail server: a text file beside a page is in the list of files, so its words aren't in the page",
          arguments: ["inline", nil])
    func textFile(disposition: String?) {
        let shown = html([part("1", "text/html", "<p>Page</p>"), part("2", "text/plain", "File words", name: "notes.txt", disposition: disposition),
                          part("3", "text/plain", "Footer")])
        #expect(shown?.contains("Page") == true)
        #expect(shown?.contains("Footer") == true)
        #expect(shown?.contains("File words") == false)
    }

    @Test("Mail server: a text file beside plain words only is in the list of files, so its words aren't in the page")
    func textFileBesideWords() {
        let file = "Subject: Inner\r\nContent-Type: text/plain\r\n\r\nInner words"
        let shown = html([part("1", "text/plain", "Own words"), part("2", "text/plain", "File words", name: "notes.txt"),
                          part("3", "text/plain", file, name: "inner.eml", disposition: "inline")])
        #expect(shown?.contains("Own words") == true)
        #expect(shown?.contains("Inner words") == true)
        #expect(shown?.contains("File words") == false)
    }

    @Test("Mail server: a page or an only text with a file name is still the email's text")
    func namedText() {
        let named = html([part("1", "text/html", "<p>Page</p>", name: "mail.html"), part("2", "text/plain", "Footer")])
        #expect(named?.contains("Page") == true)
        #expect(named?.contains("Footer") == true)
        let file = "Subject: Inner\r\nContent-Type: text/plain\r\n\r\nInner words"
        let only = html([part("1", "text/plain", "Only words", name: "mail.txt"), part("2", "text/plain", file, name: "inner.eml", disposition: "inline")])
        #expect(only?.contains("Only words") == true)
        #expect(only?.components(separatedBy: "Inner words").count == 2, "the attached email's words stand in its own block only")
    }
    @Test("Mail server: a text with a file name is the email's text beside a page or a text with nothing to see", arguments: ["alternative", "mixed"])
    func namedTextBesideNothing(multipart: String) {
        let blank = "<html><body><div><br></div></body></html>"
        let named = part("1", "text/plain", "Named words", name: "message.txt", in: multipart)
        #expect(html([named, part("2", "text/html", blank, in: multipart)]) == nil, "shown as plain text")
        let file = "Subject: Inner\r\nContent-Type: text/plain\r\n\r\nInner words"
        let carrying = html([named, part("2", "text/plain", " \r\n", in: multipart), part("3", "text/plain", file, name: "inner.eml", disposition: "inline")])
        #expect(carrying?.components(separatedBy: "Named words").count == 2)
        #expect(carrying?.contains("Inner words") == true)
    }

    @Test("A page stays the same on the screen with words before it") @MainActor
    func wordsBeforeADocument() throws {
        let document = "<!DOCTYPE html><html style=\"padding: 1px\"><head><meta charset=\"utf-8\">"
            + "<style>body { height: 100% !important; background: red } .note { color: blue }</style></head>"
            + "<body style=\"margin: 3px\"><p class=\"note\">Page</p></body></html>"
        let both = try #require(EmailText.page(of: [words("Notice"), page(document)]))
        let notice = EmailFilter.plainTextToPagePart("Notice")
        let start = try #require(both.range(of: notice)), end = try #require(both.range(of: document))
        let shown = EmailHTMLWrapper.wrapHTML(both), alone = EmailHTMLWrapper.wrapHTML(document)
        #expect(shown.replacingOccurrences(of: both[start.lowerBound..<end.lowerBound] + "<!DOCTYPE html>", with: "") == alone)
        #expect(shown.components(separatedBy: "<body").count == alone.components(separatedBy: "<body").count)
        let part = "<p>Part of a page</p>"
        #expect(EmailText.page(of: [words("Notice"), page(part)])?.hasPrefix(notice) == true)
    }
}
