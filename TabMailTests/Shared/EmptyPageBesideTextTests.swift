/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@preconcurrency import SwiftMail
@testable import TabMail

/// Some programs send an HTML version with nothing in it beside a plain one with the words (#2324).
@Suite("An HTML version with nothing to see")
struct EmptyPageBesideTextTests {
    private static let words = "Words of the plain version."
    private static let emptyPage = "<html><body><div><br></div></body></html>"

    @Test("It counts as empty", arguments: [
        "", " \r\n", emptyPage,
        "<!DOCTYPE html><HTML><HEAD><META charset=\"utf-8\"><TITLE>Plans</TITLE><STYLE>p { color: red }</STYLE></HEAD><BODY></BODY></HTML>",
        "<div dir=\"ltr\"><font size=\"2\"><span style=\"background-color:white\">&nbsp;&#8203;</span></font><br/></div>",
        "<table><tbody><tr><td> </td></tr></tbody></table>", "<p class=\"MsoNormal\"><o:p>&nbsp;</o:p></p>",
        "<!-- a note --><p></p>", "<div style=\"display:none\">Hidden</div>",
        "<base href=\"https://example.com\"><link rel=\"stylesheet\"><center><b><i><u><em><strong>&nbsp;<wbr></strong></em></u></i></b></center>",
    ])
    func empty(page: String) {
        #expect(EmailFilter.isEmptyPage(page, beside: Self.words))
        let versions = [EmailText(isPage: false, text: Self.words, versions: [.init(alternative: [], branch: 0)]),
                        EmailText(isPage: true, text: page, versions: [.init(alternative: [], branch: 1)])]
        #expect(EmailText.page(of: versions) == nil)
        #expect(EmailText.plain(of: versions) == Self.words)
    }

    @Test("When in doubt it counts as the email's page", arguments: [
        "<p>Hi</p>", "<p>.</p>", "<p>&#128077;</p>",
        "<img src=\"https://example.com/a.png\">", "<IMG SRC='cid:photo@example.com'>", "<a href=\"https://example.com\"></a>",
        "<table><tr><td><img alt=\"\" src=\"x\"></td></tr></table>", "<hr>", "<svg></svg>", "<video src=\"x\"></video>",
        "<button></button>", "<input value=\"Yes\">", "<body background=\"https://example.com/a.png\"></body>",
        "<div style=\"background-image: URL(https://example.com/a.png)\"></div>",
        "<style>p::before { content: \"Hi\" }</style><p></p>", "<center-stage></center-stage>",
        // The screen shows these words, though they stand in a head that is never closed.
        "<html><head><title>Plans</title><p>The new time is 3 pm.</p></html>", "<HTML><HEAD><p>The new time is 3 pm.</p><body></body></html>",
    ])
    func somethingToSee(page: String) {
        #expect(!EmailFilter.isEmptyPage(page, beside: Self.words))
    }

    @Test("Above an invitation the words of the plain version stand")
    func aboveAnInvitation() async throws {
        let ics = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:walk@example.com", "SUMMARY:Walk", "DTSTART:20990101T100000Z",
                   "DTEND:20990101T110000Z", "END:VEVENT", "END:VCALENDAR"].joined(separator: "\r\n")
        let versions = [EnclosingMultipart(path: [], subtype: "mixed"), EnclosingMultipart(path: [1], subtype: "alternative")]
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Walk")
        info.parts = [
            MessagePart(sectionString: "1.1", contentType: "text/plain", data: Data(Self.words.utf8), enclosingMultiparts: versions),
            MessagePart(sectionString: "1.2", contentType: "text/html", data: Data(Self.emptyPage.utf8), enclosingMultiparts: versions),
            MessagePart(sectionString: "2", contentType: "text/calendar; method=REQUEST", filename: "invite.ics", data: Data(ics.utf8)),
        ]
        let rendered = await IMAPFetchMapping.renderBody(info: info, message: Message(header: info, parts: info.parts))
        let html = try #require(rendered.htmlContent)
        let words = try #require(html.range(of: Self.words)), invitation = try #require(html.range(of: "Walk"))
        #expect(words.upperBound < invitation.lowerBound)
        #expect(rendered.textContent?.contains(Self.words) == true)
    }

    /// The oracle is the size: ten times the page may not take a hundred times as long.
    @Test("A huge page of nothing takes a time that grows with its size only", arguments: ["<div><span>", "<", "<style>content     </style>"])
    func hugePages(piece: String) {
        func time(_ count: Int) -> Duration {
            let page = String(repeating: piece, count: count)
            return ContinuousClock().measure { _ = EmailFilter.isEmptyPage(page, beside: Self.words) }
        }
        _ = time(1_000)
        #expect(time(100_000) < time(10_000) * 60 + .milliseconds(500))
    }

    @Test("Without words in the plain version the page stays", arguments: [nil, "", " \r\n\u{A0}"] as [String?])
    func noWordsBeside(text: String?) {
        #expect(!EmailFilter.isEmptyPage(Self.emptyPage, beside: text))
    }

    /// The email's own text beside an attached email, and that of an attached one. The answers are in their documented shape.
    enum Whose: String, CaseIterable, Sendable {
        case ownOnGmail, ownOnAServer, attachedOnGmail, attachedOnAServer, uploadedFile

        func page() async throws -> String? {
            let empty = EmptyPageBesideTextTests.emptyPage, words = EmptyPageBesideTextTests.words, other = "<p>Other words</p>"
            switch self {
            case .ownOnGmail, .attachedOnGmail:
                let versions: [[String: Any]] = [gmail("text/plain", words), gmail("text/html", empty)]
                let alternative: [String: Any] = ["mimeType": "multipart/alternative", "filename": "", "parts": versions]
                let isOwn = self == .ownOnGmail
                let attached: [String: Any] = ["mimeType": "message/rfc822", "filename": "inner.eml", "body": ["size": 9, "attachmentId": "e1"],
                                               "parts": [isOwn ? gmail("text/html", other) : alternative]]
                let http = FakeHTTP.Scenario()
                defer { http.close() }
                let answer: [String: Any] = [
                    "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"],
                    "payload": ["mimeType": "multipart/mixed", "headers": [["name": "From", "value": "sam@example.com"]],
                                "parts": [isOwn ? alternative : gmail("text/html", other), attached]] as [String: Any]]
                http.register(path: "/messages/g1", response: .json(raw: String(
                    decoding: try JSONSerialization.data(withJSONObject: answer), as: UTF8.self)))
                return try await GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
                    .fetchMessage(id: "g1", folder: "INBOX").htmlBody
            case .ownOnAServer:
                return server(part("1.1", "text/plain", words), part("1.2", "text/html", empty), attached, part("2.1", "text/html", other))
            case .attachedOnAServer:
                return server(part("1", "text/html", other), attached, part("2.1", "text/plain", words), part("2.2", "text/html", empty))
            case .uploadedFile:
                let eml = "From: sam@example.com\r\nSubject: Inner\r\nMIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=b\r\n\r\n"
                    + "--b\r\nContent-Type: text/plain\r\n\r\n\(words)\r\n--b\r\nContent-Type: text/html\r\n\r\n\(empty)\r\n--b--\r\n"
                return EmlParsing.parse(rawBytes: Data(eml.utf8))?.bodyHtml
            }
        }

        private var attached: MessagePart {
            MessagePart(sectionString: "2", contentType: "message/rfc822", filename: "inner.eml",
                        embeddedMessageInfo: MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Inner"))
        }

        private func gmail(_ type: String, _ text: String) -> [String: Any] {
            ["mimeType": type, "filename": "", "body": ["size": text.utf8.count, "data": Data(text.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")] as [String: Any]]
        }

        private func part(_ section: String, _ type: String, _ text: String) -> MessagePart {
            MessagePart(sectionString: section, contentType: type, data: Data(text.utf8))
        }

        private func server(_ parts: MessagePart...) -> String? {
            var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Outer")
            info.parts = parts
            return IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: Message(header: info, parts: parts), type: "text/html")
        }
    }

    @Test("The words are in the page, for the email and for an attached one", arguments: Whose.allCases)
    func attachedEmails(whose: Whose) async throws {
        let page = try #require(try await whose.page())
        #expect(page.components(separatedBy: Self.words).count == 2, "\(page)")
        #expect(!page.contains("<div><br></div>"), "the empty page is gone")
        #expect(whose == .uploadedFile || page.contains("Other words"), "control: the other email's page is there")
    }

    /// A named text with a Content-ID is a file, unless it is the text the sheet shows (#2331).
    @Test("Inside an uploaded .eml the words shown for an empty page are no file; beside a page with words they are one", arguments: [true, false])
    func shownWordsAreNoFile(isEmpty: Bool) throws {
        let page = isEmpty ? Self.emptyPage : "<p>Words of the page.</p>"
        let eml = "From: sam@example.com\r\nSubject: Inner\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n"
            + "--b\r\nContent-Type: text/html\r\n\r\n\(page)\r\n"
            + "--b\r\nContent-Type: text/plain; name=\"words.txt\"\r\nContent-ID: <words@example.com>\r\n\r\n\(Self.words)\r\n"
            + "--b\r\nContent-Type: application/pdf; name=\"plan.pdf\"\r\nContent-ID: <plan@example.com>\r\n\r\nPLAN\r\n--b--\r\n"
        let parsed = try #require(EmlParsing.parse(rawBytes: Data(eml.utf8)))
        #expect(parsed.bodyHtml.contains(isEmpty ? Self.words : "Words of the page."))
        #expect(parsed.nested.map(\.filename) == (isEmpty ? ["plan.pdf"] : ["words.txt", "plan.pdf"]))
        let plan = try #require(parsed.nested.last)
        #expect(EmlParsing.nestedBytes(rawBytes: Data(eml.utf8), index: plan.index).map { String(decoding: $0, as: UTF8.self) }?.hasPrefix("PLAN") == true)
    }
}
