/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// An email's text is its own, never that of an email it carries, whichever of the two Gmail readers read it: the
/// app's (`GmailProvider`) or the notification's (`GmailAPI`).
///
/// The structure is what Gmail answers: the part of an attached email is an empty container whose only child is the
/// attached email, with that email's headers; a delivery report's status is a container with a text part of its own.
@Suite("Gmail: an email's text is its own", .serialized)
struct GmailOwnTextTests {
    enum Reader: String, CaseIterable, Sendable { case app, notification }
    typealias Part = [String: Any]

    /// What one reader made of the email. `shown` is what the email's own view shows: an attached email's section,
    /// hidden there, is left out. `text` is what the search index and the AI get.
    struct Read {
        let shown: String
        let html: String
        let text: String
        let files: [String]
        let requests: [String]
    }

    static func text(_ mime: String, _ value: String, largeAs id: String? = nil) -> Part {
        // Gmail gives a large text its size without its content.
        let body: Part = id.map { ["size": 3_000_000, "attachmentId": $0] } ?? ["size": value.utf8.count, "data": base64URL(value)]
        return ["mimeType": mime, "filename": "", "body": body]
    }

    static func container(_ mime: String, _ parts: [Part]) -> Part {
        ["mimeType": mime, "filename": "", "body": ["size": 0], "parts": parts]
    }

    static func attached(_ content: Part, as mime: String = "message/rfc822") -> Part {
        var inner = content
        inner["headers"] = [["name": "Subject", "value": "Inner"], ["name": "From", "value": "Sam <sam@example.com>"]]
        return container(mime, [inner])
    }

    private static func base64URL(_ value: String) -> String {
        Data(value.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func json(_ value: Part) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private func read(
        _ parts: [Part], as mime: String = "multipart/mixed", with reader: Reader, large: [String: String] = [:]
    ) async throws -> Read {
        try await read(Self.container(mime, parts), with: reader, large: large)
    }

    private func read(_ email: Part, with reader: Reader, large: [String: String] = [:]) async throws -> Read {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        var payload = email
        payload["headers"] = [["name": "Subject", "value": "Outer"], ["name": "From", "value": "outer@example.com"]]
            + (email["headers"] as? [[String: String]] ?? [])
        let message: Part = ["id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"],
                             "snippet": "", "payload": payload]
        http.register(path: "/messages/g1", response: .json(raw: try Self.json(message)))
        for (id, value) in large {
            http.register(path: "/messages/g1/attachments/\(id)",
                          response: .json(raw: try Self.json(["data": Self.base64URL(value), "size": value.utf8.count])))
        }
        let html: String?, text: String?, files: [String]
        switch reader {
        case .app:
            let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
            let message = try await provider.fetchMessage(id: "g1", folder: "INBOX")
            let rendered = await BodyFetchProcessor.renderBody(headerId: "own-text-\(UUID().uuidString)", fullMessage: message) { section, _ in
                try await provider.fetchAttachment(messageId: "g1", attachmentId: section)
            }
            (html, text, files) = (rendered.body.htmlContent, rendered.plainText, rendered.body.attachments.map(\.filename))
        case .notification:
            let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .gmail,
                                    logLabel: "OwnText", session: http.session)
            let (_, rendered) = try await GmailAPI.messageFull(http: authed, id: "g1")
            (html, text, files) = (rendered.htmlContent, rendered.textContent, rendered.attachments.map(\.filename))
        }
        return Read(shown: EmailFilter.stripEmbeddedEmlSections(html ?? ""), html: html ?? "", text: text ?? "",
                    files: files, requests: http.recordedCalls().map(\.url))
    }

    /// The attached email as HTML or as plain text, in front of the email's own text or after it.
    @Test("A plain-text email with an attached one shows its own text",
          arguments: Reader.allCases, ["text/html", "text/plain"])
    func plainTextEmail(reader: Reader, attachedMime: String) async throws {
        let own = Self.text("text/plain", "Own words.\nSecond line.")
        let other = Self.attached(Self.text(attachedMime, "Other words."))
        for parts in [[own, other], [other, own]] {
            let read = try await read(parts, with: reader)
            #expect(read.shown.contains("Own words."))
            #expect(read.shown.contains("Second line."))
            #expect(!read.shown.contains("Other words."))
            #expect(read.text.contains("Own words."))
        }
    }

    enum EmptyPart: String, CaseIterable, Sendable {
        case html, text
        var ownParts: [Part] {
            typealias Tests = GmailOwnTextTests
            let own = Tests.text("text/plain", "Own words.")
            return switch self {
            case .html: [Tests.container("multipart/alternative", [own, Tests.text("text/html", "\r\n")])]
            case .text: [Tests.container("multipart/mixed", [Tests.text("text/plain", "")]), own]
            }
        }
    }

    /// Some senders put an HTML part with nothing in it beside the text, and Gmail can answer a part without content.
    @Test("An empty part doesn't hide the email's own text",
          arguments: Reader.allCases, EmptyPart.allCases)
    func emptyPart(reader: Reader, empty: EmptyPart) async throws {
        let other = Self.attached(Self.text("text/html", "<p>Other words.</p>"))
        let read = try await read(empty.ownParts + [other], with: reader)
        #expect(read.shown.contains("Own words."))
        #expect(!read.shown.contains("Other words."))
        #expect(read.text.contains("Own words."))
    }

    /// A mailing list can put a text of its own in front of the email it passes on.
    @Test("Own text at two levels is shown in full")
    func ownTextAtTwoLevels() async throws {
        let passedOn = Self.container("multipart/mixed", [
            Self.text("text/plain", "Own words."), Self.attached(Self.text("text/html", "<p>Other words.</p>"))])
        let read = try await read([Self.text("text/plain", "List notice. "), passedOn], with: .app)
        let notice = try #require(read.shown.range(of: "List notice.")), own = try #require(read.shown.range(of: "Own words."))
        #expect(notice.upperBound < own.lowerBound)
        #expect(!read.shown.contains("Other words."))
        #expect(read.text.contains("Own words."))
        #expect(read.html.contains("Other words."))
    }

    /// A mailing list can also put a text of its own after the email's.
    @Test("A second text after the email's own doesn't replace it", arguments: Reader.allCases)
    func secondTextPart(reader: Reader) async throws {
        let read = try await read([Self.text("text/plain", "Own words."), Self.text("text/plain", "List footer.")], with: reader)
        #expect(read.shown.contains("Own words."))
        #expect(read.text.contains("Own words."))
    }

    @Test("The type of an attached email's part counts in any letter case", arguments: Reader.allCases)
    func letterCase(reader: Reader) async throws {
        let other = Self.attached(Self.text("text/html", "<p>Other words.</p>"), as: "Message/RFC822")
        let read = try await read([other, Self.text("text/plain", "Own words.")], with: reader)
        #expect(read.shown.contains("Own words."))
        #expect(!read.shown.contains("Other words."))
    }

    @Test("An HTML email with an attached one shows its own text, once", arguments: Reader.allCases)
    func htmlEmail(reader: Reader) async throws {
        let own = Self.container("multipart/alternative", [
            Self.text("text/plain", "Own words."), Self.text("text/html", "<p>Own words.</p><p>Only in the HTML.</p>")])
        let other = Self.attached(Self.text("text/html", "<p>Other words.</p>"))
        for parts in [[own, other], [other, own]] {
            let read = try await read(parts, with: reader)
            #expect(read.shown.components(separatedBy: "Own words.").count == 2)
            #expect(read.shown.contains("Only in the HTML."))
            #expect(!read.shown.contains("Other words."))
            #expect(read.text.contains("Own words."))
        }
    }

    @Test("The app keeps the attached email's text for its own sheet", arguments: ["text/plain", "text/html"], [false, true])
    func attachedTextIsKept(ownMime: String, inAContainer: Bool) async throws {
        let other = Self.attached(Self.text("text/html", "<p>Other words.</p>"))
        let read = try await read(
            [Self.text(ownMime, "Own words."), inAContainer ? Self.container("multipart/mixed", [other]) : other], with: .app)
        #expect(read.shown.contains("Own words."))
        #expect(read.html.contains("tm-eml-section"))
        #expect(read.html.contains("Other words."))
    }

    @Test("What the search index reads by itself has the email's own text too")
    func searchText() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let payload = Self.container("multipart/mixed", [
            Self.text("text/plain", "Own words."), Self.attached(Self.text("text/html", "<p>Other words.</p>"))])
        http.register(path: "/messages/g1", response: .json(raw: try Self.json(["id": "g1", "payload": payload])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let read = try #require(try await provider.fetchTextBodies(ids: ["g1"], folder: "INBOX").first)
        let text = EmailFilter.extractPlainText(htmlBody: read.htmlBody, textBody: read.textBody) ?? ""
        #expect(text.contains("Own words."))
        var older: [BackfillResult] = []
        for await result in await provider.fetchBackfillBatch(ids: ["g1"], concurrency: 1) { older.append(result) }
        #expect(older.map(\.htmlBody) == [read.htmlBody])
        #expect(older.map(\.textBody) == [read.textBody])
    }

    @Test("A plain-text email without an attached one stays plain text")
    func plainTextAlone() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let payload = Self.container("multipart/mixed", [Self.text("text/plain", "Own words.")])
        http.register(path: "/messages/g1", response: .json(raw: try Self.json(["id": "g1", "payload": payload])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let read = try #require(try await provider.fetchTextBodies(ids: ["g1"], folder: "INBOX").first)
        #expect(read.htmlBody == nil)
        #expect(read.textBody == "Own words.")
    }

    /// Gmail hands an uploaded `.eml` over as a file; the app reads the email in it for the sheet.
    @Test("A plain-text email with an uploaded .eml shows its own text")
    func uploadedEml() async throws {
        let file: Part = ["mimeType": "application/octet-stream", "filename": "other.eml", "body": ["size": 80, "attachmentId": "eml"]]
        let read = try await read(
            [Self.text("text/plain", "Own words."), file], with: .app,
            large: ["eml": "From: sam@example.com\r\nSubject: Inner\r\nContent-Type: text/html\r\n\r\n<p>Other words.</p>"])
        #expect(read.shown.contains("Own words."))
        #expect(!read.shown.contains("Other words."))
        #expect(read.html.contains("Other words."))
    }

    /// The attached email has a section of its own, so its words aren't the email's text too.
    @Test("An uploaded .eml that is sent as a web page is an attached email all the same")
    func uploadedEmlAsAPage() async throws {
        let file: Part = ["mimeType": "text/html", "filename": "other.eml", "body": ["size": 80, "attachmentId": "eml"]]
        let read = try await read(
            [file], with: .app,
            large: ["eml": "From: sam@example.com\r\nSubject: Inner\r\nContent-Type: text/html\r\n\r\n<p>Other words.</p>"])
        #expect(!read.shown.contains("Other words."))
        #expect(read.html.components(separatedBy: "Other words.").count == 2)
    }

    @Test("An email with an invitation shows its own words too", arguments: [false, true])
    func invitation(withPage: Bool) async throws {
        let plain = Self.text("text/plain", "Own words.")
        let own = withPage
            ? Self.container("multipart/alternative", [plain, Self.text("text/html", "<p>Own words.</p>")]) : plain
        let ics = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:walk@example.com", "SUMMARY:Walk",
                   "DTSTART:20990101T100000Z", "DTEND:20990101T110000Z", "ORGANIZER;CN=Sam:mailto:sam@example.com",
                   "END:VEVENT", "END:VCALENDAR"].joined(separator: "\r\n")
        let file: Part = ["mimeType": "text/calendar", "filename": "invite.ics",
                          "body": ["size": ics.utf8.count, "attachmentId": "ics"]]
        let read = try await read([own, file], with: .app, large: ["ics": ics])
        let words = try #require(read.shown.range(of: "Own words."))
        let invitation = try #require(read.shown.range(of: "Walk"))
        #expect(words.upperBound < invitation.lowerBound)
        #expect(read.text.contains("Own words."))
        #expect(read.files == ["invite.ics"])
    }

    @Test("A large text is loaded once, and never an attached email's as the email's own", arguments: Reader.allCases)
    func largeTexts(reader: Reader) async throws {
        let read = try await read(
            [Self.text("text/plain", "", largeAs: "own"), Self.attached(Self.text("text/html", "", largeAs: "other"))],
            with: reader, large: ["own": "Own words.", "other": "<p>Other words.</p>"])
        #expect(read.shown.contains("Own words."))
        #expect(!read.shown.contains("Other words."))
        #expect(read.requests.filter { $0.hasSuffix("/attachments/own") }.count == 1)
        #expect(read.requests.filter { $0.hasSuffix("/attachments/other") }.count == (reader == .app ? 1 : 0))
    }

    enum Returned: String, CaseIterable, Sendable {
        case wholeEmail, unreadable, headersOnly
        var part: Part {
            switch self {
            case .wholeEmail: GmailOwnTextTests.attached(GmailOwnTextTests.text("text/html", "<p>Other words.</p>"))
            case .unreadable: ["mimeType": "message/global", "filename": "", "body": ["size": 900, "attachmentId": "returned"]]
            case .headersOnly: GmailOwnTextTests.text("text/rfc822-headers", "Subject: Other words.")
            }
        }
    }

    /// The person must see that their email wasn't delivered, not the email they once sent.
    @Test("A plain-text delivery failure shows the notice", arguments: Reader.allCases, Returned.allCases)
    func deliveryFailure(reader: Reader, returned: Returned) async throws {
        let status = Self.container("message/delivery-status", [Self.text("text/plain", "Status: 5.1.1")])
        let notice = Self.text("text/plain", "Your email was not delivered.")
        for parts in [[notice, status, returned.part], [status, notice, returned.part]] {
            let read = try await read(parts, as: "multipart/report", with: reader)
            #expect(read.shown.contains("Your email was not delivered."))
            #expect(!read.shown.contains("Status: 5.1.1"))
            #expect(!read.shown.contains("Other words."))
            #expect(read.text.contains("Your email was not delivered."))
            #expect(!read.text.contains("Status: 5.1.1"))
        }
    }

    @Test("An email with nothing but an attached one has no text of its own", arguments: Reader.allCases)
    func noOwnText(reader: Reader) async throws {
        let read = try await read([Self.attached(Self.text("text/html", "<p>Other words.</p>"))], with: reader)
        #expect(!read.shown.contains("Other words."))
        // Nothing from the notification: the app then reads the email itself.
        #expect(read.html.isEmpty == (reader == .notification))
        #expect(reader == .notification || read.html.hasPrefix("<div class=\"tm-eml-section\""))
    }

    // MARK: Attached files

    /// A text part with a file name, as Gmail answers it: an attachment id and no content.
    static func file(_ mime: String, _ name: String = "report.html", as disposition: String = "attachment") -> Part {
        ["mimeType": mime, "filename": name, "body": ["size": 32, "attachmentId": "file"],
         "headers": [["name": "Content-Type", "value": "\(mime); name=\"\(name)\""],
                     ["name": "Content-Disposition", "value": "\(disposition); filename=\"\(name)\""]]]
    }

    private static let fileWords = ["file": "<p>File words.</p>"]

    @Test("An attached text file isn't the email's text",
          arguments: Reader.allCases, [("text/plain", "text/html"), ("text/html", "text/plain"), ("text/html", "text/html"), ("text/plain", "text/plain")])
    func attachedTextFile(reader: Reader, mimes: (own: String, file: String)) async throws {
        let own = Self.text(mimes.own, "Own words."), file = Self.file(mimes.file), shownInPlace = Self.file(mimes.file, as: "inline")
        for parts in [[own, file], [file, own], [Self.container("multipart/alternative", [own]), file], [shownInPlace, own]] {
            let read = try await read(parts, with: reader, large: Self.fileWords)
            #expect(read.shown.contains("Own words."))
            #expect(!read.shown.contains("File words."))
            #expect(read.text.contains("Own words."))
            #expect(!read.text.contains("File words."))
            #expect(read.files == ["report.html"])
            #expect(!read.requests.contains { $0.hasSuffix("/attachments/file") })
        }
    }

    @Test("A file that only has a name isn't the text beside a large text, nor a level below it", arguments: Reader.allCases)
    func namedFileBesideTheText(reader: Reader) async throws {
        let file = Self.file("text/html", as: "inline"), large = Self.text("text/plain", "", largeAs: "own")
        for parts in [[large, file], [Self.text("text/plain", "Own words."), Self.container("multipart/mixed", [file])]] {
            let read = try await read(parts, with: reader, large: Self.fileWords.merging(["own": "Own words."]) { $1 })
            #expect(read.shown.contains("Own words."))
            #expect(!read.shown.contains("File words."))
            #expect(!read.text.contains("File words."))
        }
    }

    /// The parts of one draft, as Gmail answered them: a text, an attached email with a file name, one without,
    /// and a web page as a file.
    @Test("Among attached emails and a file, the email's text is its own", arguments: Reader.allCases)
    func amongAttachedEmailsAndAFile(reader: Reader) async throws {
        var named = Self.attached(Self.text("text/html", "<p>Named words.</p>"))
        named["filename"] = "inner.eml"
        named["body"] = ["size": 264, "attachmentId": "inner"]
        let read = try await read(
            [Self.text("text/plain", "Own words."), named, Self.attached(Self.text("text/html", "<p>Unnamed words.</p>")),
             Self.file("text/html", "report.html")], with: reader, large: Self.fileWords)
        #expect(read.shown.contains("Own words."))
        for other in ["Named words.", "Unnamed words.", "File words."] { #expect(!read.shown.contains(other)) }
        #expect(read.text.contains("Own words."))
        #expect(!read.text.contains("File words."))
        #expect(reader == .notification || (read.html.contains("Named words.") && read.html.contains("Unnamed words.")))
    }

    @Test("A named text is the email's beside an attached email or a delivery status with a text",
          arguments: Reader.allCases, ["message/rfc822", "message/delivery-status"])
    func namedTextBesideAMessagePart(reader: Reader, mime: String) async throws {
        let other = Self.attached(Self.text("text/plain", "Other words."), as: mime)
        let read = try await read([Self.file("text/html", as: "inline"), other], with: reader, large: Self.fileWords)
        #expect(read.shown.contains("File words."))
        #expect(!read.shown.contains("Other words."))
    }

    /// Some senders name the only text they send, and some put an empty text in front of it.
    @Test("A named text is the email's when there is no other", arguments: Reader.allCases, [false, true])
    func onlyANamedText(reader: Reader, besideAnEmptyOne: Bool) async throws {
        let read = try await read(
            (besideAnEmptyOne ? [Self.text("text/plain", "\r\n")] : []) + [Self.file("text/html", "newsletter.html", as: "inline")],
            with: reader, large: Self.fileWords)
        #expect(read.shown.contains("File words."))
    }

    /// The screen then says that the email has no content, above its file.
    @Test("An email that is only an attached file doesn't show the file as its text", arguments: Reader.allCases, ["attachment", "Attachment"])
    func onlyAnAttachedFile(reader: Reader, disposition: String) async throws {
        let file = Self.file("text/html", as: disposition), other = Self.attached(Self.text("text/html", "<p>Other words.</p>"))
        for email in [file, Self.container("multipart/mixed", [file]), Self.container("multipart/mixed", [file, other])] {
            let read = try await read(email, with: reader, large: Self.fileWords)
            #expect(!read.html.contains("File words."))
            #expect(!read.text.contains("File words."))
            #expect(!read.shown.contains("Other words."))
            // The app also lists the attached email, whose text is stored. The notification stores none.
            let listsOther = reader == .app && (email["parts"] as? [Any])?.count == 2
            #expect(read.files == ["report.html"] + (listsOther ? ["attached-email.eml"] : []))
        }
    }

    /// Without an attachment id a file isn't in the app's list of attachments, and without a name in neither list. Its
    /// words are shown rather than lost.
    @Test("A text that can't be listed as a file is shown", arguments: Reader.allCases, ["name", "attachment id"])
    func textThatIsNoFile(reader: Reader, missing: String) async throws {
        var part = Self.file("text/html")
        if missing == "name" { part["filename"] = "" } else { part["body"] = Self.text("text/html", "<p>File words.</p>")["body"] }
        let read = try await read([part], with: reader, large: Self.fileWords)
        #expect(read.shown.contains("File words."))
    }

    /// The attached email has a text of its own beside the file, so the outer email's text doesn't decide it.
    @Test("An attached email's text isn't a file attached to it",
          arguments: [("text/plain", "text/html"), ("text/html", "text/html"), ("text/plain", "text/plain")], ["attachment", "inline"])
    func fileInAnAttachedEmail(mimes: (other: String, file: String), disposition: String) async throws {
        let other = Self.attached(Self.container(
            "multipart/mixed", [Self.file(mimes.file, as: disposition), Self.text(mimes.other, "Other words.")]))
        for own in [[Self.text("text/plain", "Own words.")], []] {
            let read = try await read(own + [other], with: .app, large: Self.fileWords)
            #expect(own.isEmpty || read.shown.contains("Own words."))
            #expect(read.html.contains("Other words."))
            #expect(!read.html.contains("File words."))
            #expect(!read.text.contains("File words."))
        }
    }

    @Test("A named text is an attached email's when that has no other", arguments: ["text/html", "text/plain"])
    func onlyANamedTextInAnAttachedEmail(mime: String) async throws {
        let other = Self.attached(Self.container("multipart/mixed", [Self.file(mime, as: "inline")]))
        let read = try await read([Self.text("text/plain", "Own words."), other], with: .app, large: Self.fileWords)
        #expect(read.html.contains("File words."))
        #expect(!read.shown.contains("File words."))
    }
}
