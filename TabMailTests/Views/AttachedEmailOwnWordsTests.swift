/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
import UIKit
import WebKit
@testable import TabMail

/// An email attached to another one shows everything its sender wrote, also around a whole page it quotes.
///
/// Read by the app's own readers from a mail server and from Gmail, stored by its renderer, shown by its web view.
@MainActor
@Suite("An attached email keeps its sender's own words", .serialized, .timeLimit(.minutes(5)))
struct AttachedEmailOwnWordsTests {
    enum Page: String, CaseIterable, Sendable {
        case ordinary, pageInAPage, reply, forward

        var html: String {
            switch self {
            case .ordinary: "<html><body><p>My answer.</p><blockquote><p>Quoted words.</p></blockquote><p>My name.</p></body></html>"
            case .pageInAPage:
                "<html><body><p>My answer.</p><blockquote>\(Self.quoted)</blockquote><p>My name.</p></body></html>"
            // As `ComposeView.buildSendBody` writes them: no page of their own, and the original as it came.
            case .reply:
                "<div style=\"font-size: 16px;\">\nMy answer.\n</div>\n\n<br>\n<div style=\"color: #888;\">On Monday, Sam wrote:</div>\n"
                    + "<blockquote style=\"margin: 8px 0 0 0;\">\n\(Self.quoted)\n</blockquote>"
            case .forward:
                "<div style=\"font-size: 16px;\">\nMy answer.\n</div>\n\n<br>\n<div>---------- Forwarded message ----------<br>From: Sam</div>\n"
                    + "<blockquote style=\"margin: 8px 0 0 0;\">\n\(Self.quoted)\n</blockquote>"
            }
        }
        /// What a person has to see.
        var words: [String] {
            ["My answer.", "Quoted words."] + (self == .reply ? ["Sam wrote:"] : self == .forward ? ["Forwarded message"] : ["My name."])
        }
        private static let quoted = "<!DOCTYPE html><html><head><title>Its title</title><style>.x{color:red}</style></head>"
            + "<body bgcolor=\"white\"><p>Quoted words.</p></body></html>"
    }

    enum Way: String, CaseIterable, Sendable { case mailServer, mailServerFile, gmail, notAttached }

    @Test("On the screen, in the search text and in the notification's copy", arguments: Page.allCases, Way.allCases)
    func everyWord(_ page: Page, _ way: Way) async throws {
        let read = switch way {
        case .gmail: try await gmail(page.html)
        default: try await mailServer(page.html, way)
        }
        var opened: String?
        if way != .notAttached {
            let name = try #require(read.html.range(of: "data-filename=\""), "control: a block is stored")
            opened = String(read.html[name.upperBound...].prefix { $0 != "\"" })
        }
        let view = try #require(await HostedRenderView(html: read.html, headerId: nil, previewFilename: opened))
        defer { view.tearDown() }
        #expect(await CanaryKit.waitForInitialLoad(view.webView))
        _ = await CanaryKit.eval(view.webView, "document.querySelectorAll('.tm-quote-toggle').forEach(t => t.click())")
        let screen = await CanaryKit.eval(view.webView, "document.body.innerText")
        for words in page.words {
            #expect(screen.contains(words), "on the screen")
            #expect(read.search.contains(words), "in the search text")
            if let notification = read.notification { #expect(notification.contains(words), "in the notification's copy") }
        }
        for text in [screen, read.search] { #expect(!text.contains("Its title") && !text.contains("color:red")) }
    }

    private typealias Read = (html: String, search: String, notification: String?)

    private func mailServer(_ html: String, _ way: Way) async throws -> Read {
        let outer = Data("<p>Outer words.</p>".utf8), page = Data(html.utf8)
        let inner = Data(("From: sam@example.com\r\nTo: ana@example.com\r\nSubject: Inner\r\nMessage-ID: <inner@example.com>\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n\r\n").utf8) + page
        func text(_ data: Data) -> String { "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"8BIT\" \(data.count) 1)" }
        func mixed(_ header: String, _ file: Data) -> Data {
            Data("--b\r\nContent-Type: text/html\r\n\r\n".utf8) + outer + Data("\r\n--b\r\n\(header)\r\n\r\n".utf8) + file + Data("\r\n--b--\r\n".utf8)
        }
        let reads: IMAPContentIdPartWireTests.Reads
        switch way {
        case .notAttached:
            reads = try await IMAPContentIdPartWireTests.read(
                contentType: "text/html; charset=utf-8", body: page, bodystructure: text(page), partBodies: ["1": page])
        case .mailServerFile:
            let wire = Data(inner.base64EncodedString().utf8)
            reads = try await IMAPContentIdPartWireTests.read(
                contentType: "multipart/mixed; boundary=b",
                body: mixed("Content-Type: application/octet-stream; name=\"inner.eml\"\r\nContent-Transfer-Encoding: base64", wire),
                bodystructure: "(\(text(outer))(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"inner.eml\") NIL NIL \"BASE64\" \(wire.count) "
                    + "NIL (\"attachment\" (\"filename\" \"inner.eml\"))) \"MIXED\")",
                partBodies: ["1": outer, "2": wire])
        default:
            let sam = "((NIL NIL \"sam\" \"example.com\"))"
            let envelope = "(NIL \"Inner\" \(sam) \(sam) \(sam) ((NIL NIL \"ana\" \"example.com\")) NIL NIL NIL \"<inner@example.com>\")"
            reads = try await IMAPContentIdPartWireTests.read(
                contentType: "multipart/mixed; boundary=b", body: mixed("Content-Type: message/rfc822; name=\"inner.eml\"", inner),
                bodystructure: "(\(text(outer))(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"8BIT\" \(inner.count) "
                    + "\(envelope) \(text(page)) 10) \"MIXED\")",
                partBodies: ["1": outer, "2": inner, "2.1": page])
        }
        let rendered = await BodyFetchProcessor.renderBody(headerId: "own-words-\(UUID().uuidString)", fullMessage: reads.app)
        return (rendered.body.htmlContent ?? "", rendered.plainText ?? "", reads.nse.body.htmlContent ?? "")
    }

    /// Answered as Gmail does: the attached email is the only child of its part.
    private func gmail(_ html: String) async throws -> Read {
        func text(_ value: String) -> [String: Any] {
            let data = Data(value.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return ["mimeType": "text/html", "filename": "", "body": ["size": value.utf8.count, "data": data] as [String: Any]]
        }
        var inner = text(html)
        inner["headers"] = [["name": "Subject", "value": "Inner"], ["name": "From", "value": "Sam <sam@example.com>"]]
        let message: [String: Any] = [
            "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
            "payload": [
                "mimeType": "multipart/mixed", "filename": "", "body": ["size": 0],
                "headers": [["name": "Subject", "value": "Outer"], ["name": "From", "value": "outer@example.com"]],
                "parts": [text("<p>Outer words.</p>"),
                          ["mimeType": "message/rfc822", "filename": "inner.eml", "body": ["size": 0], "parts": [inner]] as [String: Any]],
            ] as [String: Any],
        ]
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(
            raw: String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let rendered = await BodyFetchProcessor.renderBody(
            headerId: "own-words-\(UUID().uuidString)", fullMessage: try await provider.fetchMessage(id: "g1", folder: "INBOX"))
        return (rendered.body.htmlContent ?? "", rendered.plainText ?? "", nil)
    }
}
