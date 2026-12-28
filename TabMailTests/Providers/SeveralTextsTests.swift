/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Emails whose text is split into several parts, as Apple Mail sends one with a file or a picture between the words.
///
/// Each email is built once and then answered as Gmail does (`payload`, in the documented shape) and as a mail server
/// does (`BODYSTRUCTURE` and the parts), so a Gmail account has to show what a mail server account shows.
@Suite("Emails with several texts", .serialized)
struct SeveralTextsTests {
    /// One part of an email, and what is in it.
    indirect enum Part: Sendable {
        case text(String, String, charset: String = "UTF-8")
        /// Its type, its name, and what the sender's program marked it as.
        case file(String, String, as: String = "attachment")
        /// A picture the page names by its Content-ID.
        case picture(String)
        case multipart(String, [Part])
        /// An attached email, "inner.eml".
        case email(Part)
    }

    private static let pixels = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    enum Email: String, CaseIterable, Sendable {
        // One text: nothing changes.
        case onlyPlain, onlyPage, plainAndPage
        // Several texts.
        case plainAroundAPDF, plainAroundAnInlinePDF, plainAroundAPhoto, pageAroundAPDF, plainAndPagesAroundAPDF, tenTexts, blankFirstText
        case anotherCharacterSet, picturesInBothPages, pagesAroundAPicture, noticeAroundAnEmail
        // An HTML version with nothing to see: the plain one has the words.
        case emptyPageBesidePlain, emptyPageThenPlain, emptyPageAndPlainAroundAPDF
        // Plain texts and pages that aren't versions of each other, such as a mailing list's footer.
        case pageThenPlain, plainAndPageThenPlain, plainThenPage, plainAroundPages, pageThenPlainInOneVersion

        /// "Greetings" in Russian: read in any other character set it is something else.
        static let greeting = "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}."

        var part: Part {
            let first = Part.text("PLAIN", "First words.\r\n"), last = Part.text("PLAIN", "Last words.")
            let firstPage = Part.text("HTML", "<html><body><p>First words.</p></body></html>")
            let lastPage = Part.text("HTML", "<html><body><p>Last words.</p></body></html>")
            let emptyPage = "<html><head><title>Plans</title><style>p { margin: 0 }</style></head><body><div><br>&nbsp;</div></body></html>"
            let pdf = Part.file("APPLICATION/PDF", "plan.pdf"), photo = Part.file("IMAGE/JPEG", "photo.jpeg", as: "inline")
            return switch self {
            case .onlyPlain: first
            case .onlyPage: firstPage
            case .plainAndPage: .multipart("alternative", [first, firstPage])
            case .plainAroundAPDF: .multipart("mixed", [first, pdf, last])
            case .plainAroundAnInlinePDF: .multipart("mixed", [first, .file("APPLICATION/PDF", "plan.pdf", as: "inline"), last])
            case .plainAroundAPhoto: .multipart("mixed", [first, photo, last])
            case .pageAroundAPDF: .multipart("mixed", [firstPage, pdf, lastPage])
            case .plainAndPagesAroundAPDF:
                .multipart("alternative", [
                    .text("PLAIN", "First words.\r\nLast words."), .multipart("mixed", [firstPage, pdf, lastPage])])
            case .tenTexts: .multipart("mixed", (1...10).map { .text("PLAIN", "Text number \($0).\r\n") })
            case .blankFirstText: .multipart("mixed", [.text("PLAIN", "\r\n"), pdf, last])
            case .anotherCharacterSet:
                .multipart("mixed", [first, pdf, .text("PLAIN", Email.greeting, charset: "WINDOWS-1251")])
            case .picturesInBothPages:
                .multipart("mixed", [
                    .multipart("related", [
                        .text("HTML", "<html><body><p>First words.</p><img src=\"cid:one@example.com\"></body></html>"),
                        .picture("one@example.com")]),
                    pdf,
                    .multipart("related", [
                        .text("HTML", "<html><body><img src=\"cid:two@example.com\"><p>Last words.</p></body></html>"),
                        .picture("two@example.com")])])
            case .pagesAroundAPicture:
                .multipart("related", [
                    .text("HTML", "<html><body><p>First words.</p><img src=\"cid:one@example.com\"></body></html>"),
                    .picture("one@example.com"), lastPage])
            case .noticeAroundAnEmail:
                .multipart("mixed", [
                    .text("PLAIN", "List notice.\r\n"), .multipart("mixed", [first, pdf]), .text("PLAIN", "List footer.")])
            case .emptyPageBesidePlain: .multipart("alternative", [first, .text("HTML", emptyPage)])
            case .emptyPageThenPlain: .multipart("mixed", [.text("HTML", emptyPage), first])
            case .emptyPageAndPlainAroundAPDF:
                .multipart("mixed", [.multipart("alternative", [first, .text("HTML", emptyPage)]), pdf, last])
            case .pageThenPlain: .multipart("mixed", [firstPage, last])
            case .plainAndPageThenPlain: .multipart("mixed", [.multipart("alternative", [first, firstPage]), last])
            case .plainThenPage: .multipart("mixed", [first, lastPage])
            case .plainAroundPages:
                .multipart("mixed", [
                    .text("PLAIN", "List notice.\r\n"), .multipart("alternative", [first, firstPage]), pdf, lastPage,
                    .text("PLAIN", "List footer.")])
            case .pageThenPlainInOneVersion:
                .multipart("alternative", [
                    .text("PLAIN", "First words.\r\nLast words."), .multipart("mixed", [firstPage, pdf, last])])
            }
        }

        /// What the email shows, in this order and each once.
        var words: [String] {
            switch self {
            case .onlyPlain, .onlyPage, .plainAndPage, .emptyPageBesidePlain, .emptyPageThenPlain:
                ["First words."]
            case .plainAroundAPDF, .plainAroundAnInlinePDF, .plainAroundAPhoto, .pageAroundAPDF, .plainAndPagesAroundAPDF,
                 .picturesInBothPages, .pagesAroundAPicture, .emptyPageAndPlainAroundAPDF, .pageThenPlain, .plainAndPageThenPlain, .plainThenPage,
                 .pageThenPlainInOneVersion:
                ["First words.", "Last words."]
            case .plainAroundPages: ["List notice.", "First words.", "Last words.", "List footer."]
            case .tenTexts: (1...10).map { "Text number \($0)." }
            case .blankFirstText: ["Last words."]
            case .anotherCharacterSet: ["First words.", Email.greeting]
            case .noticeAroundAnEmail: ["List notice.", "First words.", "List footer."]
            }
        }

        var files: [String] {
            switch self {
            case .plainAroundAPhoto: ["photo.jpeg"]
            case .plainAroundAPDF, .plainAroundAnInlinePDF, .pageAroundAPDF, .plainAndPagesAroundAPDF, .blankFirstText, .anotherCharacterSet,
                 .picturesInBothPages, .noticeAroundAnEmail, .emptyPageAndPlainAroundAPDF, .plainAroundPages,
                 .pageThenPlainInOneVersion: ["plan.pdf"]
            default: []
            }
        }
    }

    /// What one reader made of an email: what is shown, what search and the AI get, and the files listed.
    struct Read {
        let html: String
        let text: String
        let files: [String]
    }

    // MARK: - As Gmail answers it

    private static func bytes(_ text: String, _ charset: String) -> Data {
        text.data(using: charset == "UTF-8" ? .utf8 : .windowsCP1251)!
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    /// Gmail's answer for the part. What it only names by an attachment id goes into `loaded`. With `large`, that is so
    /// for the texts too.
    private static func gmail(_ part: Part, large: Bool, loaded: inout [String: Data]) -> [String: Any] {
        func leaf(_ type: String, _ name: String, _ headers: [String: String], _ data: Data, isLarge: Bool) -> [String: Any] {
            var body: [String: Any] = ["size": data.count]
            if isLarge {
                let id = "content-\(loaded.count)-end"
                loaded[id] = data
                body["attachmentId"] = id
            } else {
                body["data"] = base64URL(data)
            }
            return ["mimeType": type, "filename": name, "body": body,
                    "headers": headers.map { ["name": $0.key, "value": $0.value] }]
        }
        switch part {
        case let .text(kind, text, charset):
            let type = "text/\(kind.lowercased())"
            return leaf(type, "", ["Content-Type": "\(type); charset=\(charset)"], bytes(text, charset), isLarge: large)
        case let .file(type, name, mark):
            return leaf(type.lowercased(), name, ["Content-Disposition": "\(mark); filename=\(name)"], pixels, isLarge: true)
        case let .picture(id):
            return leaf("image/png", "", ["Content-ID": "<\(id)>"], pixels, isLarge: true)
        case let .multipart(subtype, parts):
            var children: [[String: Any]] = []
            for child in parts { children.append(gmail(child, large: large, loaded: &loaded)) }
            return ["mimeType": "multipart/\(subtype)", "filename": "", "body": ["size": 0], "parts": children]
        case let .email(inner):
            var child = gmail(inner, large: large, loaded: &loaded)
            child["headers"] = (child["headers"] as? [[String: String]] ?? []) + [["name": "Subject", "value": "Inner"]]
            return ["mimeType": "message/rfc822", "filename": "inner.eml", "body": ["size": 900, "attachmentId": "inner"], "parts": [child]]
        }
    }

    /// Answers `part` as Gmail for the time of `use`. `broken` changes what a loaded content answers.
    private static func withGmail<Result>(
        _ part: Part, large: Bool = false, broken: [String: FakeHTTP.CannedResponse] = [:],
        change: (inout [String: Any]) -> Void = { _ in }, _ use: (URLSession) async throws -> Result
    ) async throws -> Result {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        var loaded: [String: Data] = [:]
        var payload = gmail(part, large: large, loaded: &loaded)
        change(&payload)
        payload["headers"] = (payload["headers"] as? [[String: String]] ?? [])
            + [["name": "Subject", "value": "Plans"], ["name": "From", "value": "sam@example.com"]]
        http.register(path: "/messages/g1", response: .json(raw: try json([
            "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
            "payload": payload])))
        for (id, data) in loaded {
            http.register(path: "/messages/g1/attachments/\(id)", response: try broken[id]
                ?? .json(raw: json(["data": base64URL(data), "size": data.count])))
        }
        return try await use(http.session)
    }

    private static func provider(_ session: URLSession) -> GmailProvider {
        GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: session)
    }

    private static func gmailNotification(_ session: URLSession) async throws -> (metadata: MessageMetadata, body: RenderedBody) {
        let http = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .gmail,
                              logLabel: "SeveralTexts", session: session)
        return try await GmailAPI.messageFull(http: http, id: "g1")
    }

    // MARK: - As a mail server answers it

    private struct Wire {
        var structure = ""
        var type = ""
        var content = Data()
        var parts: [String: Data] = [:]
    }

    private static func wire(_ part: Part, section: String = "") -> Wire {
        func leaf(_ type: String, _ headers: String, _ data: Data, _ structure: (Int) -> String) -> Wire {
            Wire(structure: structure(data.count), type: type, content: data, parts: [section.isEmpty ? "1" : section: data])
        }
        switch part {
        case let .text(kind, text, charset):
            let raw = bytes(text, charset)
            let isPlain = charset == "UTF-8", data = isPlain ? raw : Data(raw.base64EncodedString().utf8)
            return leaf("text/\(kind.lowercased()); charset=\(charset)\r\nContent-Transfer-Encoding: \(isPlain ? "7bit" : "base64")", "", data) {
                "(\"TEXT\" \"\(kind)\" (\"CHARSET\" \"\(charset)\") NIL NIL \"\(isPlain ? "7BIT" : "BASE64")\" \($0) 1)"
            }
        case let .file(type, name, mark):
            let types = type.split(separator: "/").map(String.init)
            return leaf("\(type.lowercased())\r\nContent-Disposition: \(mark); filename=\(name)\r\nContent-Transfer-Encoding: base64", "",
                        Data(pixels.base64EncodedString().utf8)) {
                "(\"\(types[0])\" \"\(types[1])\" (\"NAME\" \"\(name)\") NIL NIL \"BASE64\" \($0) NIL (\"\(mark.uppercased())\" (\"FILENAME\" \"\(name)\")))"
            }
        case let .picture(id):
            return leaf("image/png\r\nContent-ID: <\(id)>\r\nContent-Transfer-Encoding: base64", "",
                        Data(pixels.base64EncodedString().utf8)) {
                "(\"IMAGE\" \"PNG\" NIL \"<\(id)>\" NIL \"BASE64\" \($0))"
            }
        case let .multipart(subtype, children):
            let boundary = "b\(section.replacingOccurrences(of: ".", with: "-"))e"
            var all = Wire(type: "multipart/\(subtype); boundary=\(boundary)")
            for (index, child) in children.enumerated() {
                let next = wire(child, section: section.isEmpty ? "\(index + 1)" : "\(section).\(index + 1)")
                all.structure += next.structure
                all.parts.merge(next.parts) { $1 }
                all.content += Data("--\(boundary)\r\nContent-Type: \(next.type)\r\n\r\n".utf8) + next.content + Data("\r\n".utf8)
            }
            all.content += Data("--\(boundary)--\r\n".utf8)
            all.structure = "(\(all.structure) \"\(subtype.uppercased())\")"
            return all
        case let .email(inner):
            // The parts of a multipart inside it are numbered right below it, a single text is its part 1.
            let isMultipart = if case .multipart = inner { true } else { false }
            let next = wire(inner, section: isMultipart ? section : "\(section).1")
            let content = Data("Subject: Inner\r\nMIME-Version: 1.0\r\nContent-Type: \(next.type)\r\n\r\n".utf8) + next.content
            let envelope = "(NIL \"Inner\" NIL NIL NIL NIL NIL NIL NIL NIL)"
            return Wire(structure: "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(content.count) \(envelope) \(next.structure) 1 NIL "
                            + "(\"ATTACHMENT\" (\"FILENAME\" \"inner.eml\")))",
                        type: "message/rfc822\r\nContent-Disposition: attachment; filename=inner.eml", content: content, parts: next.parts)
        }
    }

    private static func render(_ message: FullMessageInfo, as headerId: String) async -> Read {
        let rendered = await BodyFetchProcessor.renderBody(headerId: headerId, fullMessage: message)
        return Read(html: rendered.body.htmlContent ?? "", text: rendered.plainText ?? "",
                    files: rendered.body.attachments.map(\.filename))
    }

    // MARK: - Tests

    private func expectWords(of email: Email, in read: Read, _ reader: String) {
        for shown in [read.html, read.text] {
            var rest = shown[...]
            for word in email.words {
                let found = rest.range(of: word)
                #expect(found != nil, "\(reader): \(word)")
                #expect(shown.components(separatedBy: word).count == 2, "\(reader): once: \(word)")
                if let found { rest = rest[found.upperBound...] }
            }
        }
        #expect(read.files == email.files, "\(reader)")
    }

    @Test("A Gmail account shows what a mail server account shows", arguments: Email.allCases, [false, true])
    func sameAsOnAMailServer(email: Email, large: Bool) async throws {
        let key = "several-texts-\(UUID().uuidString)"
        let wire = Self.wire(email.part)
        let server = try await IMAPContentIdPartWireTests.read(
            contentType: wire.type, body: wire.content, bodystructure: wire.structure, partBodies: wire.parts)
        let onServer = await Self.render(server.app, as: key)
        expectWords(of: email, in: onServer, "mail server")

        let message = try await Self.withGmail(email.part, large: large) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        let onGmail = await Self.render(message, as: key)
        expectWords(of: email, in: onGmail, "Gmail")
        #expect(onGmail.html == onServer.html)
        #expect(onGmail.text == onServer.text)
        #expect(message.htmlBody == server.app.htmlBody)
        // Beside a page nobody reads the plain text; where one version has a page and a plain text, the two differ there.
        #expect(message.textBody == server.app.textBody || email == .pageThenPlainInOneVersion)

        let notified = try await Self.withGmail(email.part, large: large) { try await Self.gmailNotification($0).body }
        let inNotification = Read(html: notified.htmlContent ?? "", text: notified.textContent ?? "",
                                  files: notified.attachments.map(\.filename))
        expectWords(of: email, in: inNotification, "Gmail's notification")
        #expect(notified.textContent == server.nse.body.textContent)
        #expect(!notified.hasUnresolvedCIDs)
    }

    /// An attached email of plain texts only is asked of Gmail alone: a mail server account reads it on the tap.
    @Test("An attached email shows every text of its own too, on both kinds of account",
          arguments: [Email.plainAroundAPDF, .pageAroundAPDF, .plainAndPage, .pageThenPlain, .plainAndPageThenPlain, .plainThenPage, .plainAroundPages, .pageThenPlainInOneVersion])
    func attachedEmail(email: Email) async throws {
        let whole = Part.multipart("mixed", [.text("HTML", "<html><body><p>Outer words.</p></body></html>"), .email(email.part)])
        let wire = Self.wire(whole)
        let server = try await IMAPContentIdPartWireTests.read(
            contentType: wire.type, body: wire.content, bodystructure: wire.structure, partBodies: wire.parts)
        let onGmail = try await Self.withGmail(whole) { try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX") }
        let onServer = email == .plainAroundAPDF ? [] : [("mail server", server.app.htmlBody)]
        for (reader, page) in onServer + [("Gmail", onGmail.htmlBody)] {
            let html = try #require(page, "\(reader)")
            let start = try #require(html.range(of: "tm-eml-section"), "\(reader): the attached email is there")
            #expect(html[..<start.lowerBound].contains("Outer words."), "\(reader): control")
            var rest = html[start.upperBound...]
            for word in email.words {
                #expect(html.components(separatedBy: word).count == 2, "\(reader): once: \(word)")
                let found = rest.range(of: word)
                #expect(found != nil, "\(reader): in order: \(word)")
                if let found { rest = rest[found.upperBound...] }
            }
        }
    }

    /// Each picture is shown once, in the page it belongs to, and isn't listed as a file.
    @Test("Pictures between the texts keep their place")
    func picturesKeepTheirPlace() async throws {
        let message = try await Self.withGmail(Email.picturesInBothPages.part) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        let read = await Self.render(message, as: "several-texts-\(UUID().uuidString)")
        #expect(read.html.components(separatedBy: "<img").count == 3)
        #expect(!read.html.contains("cid:"))
        let places = ["First words.", "<img", "<img", "Last words."]
        var rest = read.html[...]
        for place in places {
            let found = rest.range(of: place)
            #expect(found != nil, "\(place)")
            if let found { rest = rest[found.upperBound...] }
        }
        #expect(read.files == ["plan.pdf"])
    }

    @Test("An email with one text is read as it was, byte for byte", arguments: [false, true])
    func oneTextIsUnchanged(large: Bool) async throws {
        let page = "<html><body><p>First words.</p></body></html>", plain = "First words.\r\n"
        for (email, html, text) in [(Email.onlyPlain, nil, plain), (.onlyPage, page, nil), (.plainAndPage, page, plain)] as [(Email, String?, String?)] {
            let read = try await Self.withGmail(email.part, large: large) {
                try await Self.provider($0).fetchTextBodies(ids: ["g1"], folder: "INBOX")
            }
            #expect(read.map(\.htmlBody) == [html])
            #expect(read.map(\.textBody) == [text])
        }
    }

    @Test("Search gets every text of an older email too")
    func olderEmails() async throws {
        let (search, older) = try await Self.withGmail(Email.plainAroundAPDF.part) { session in
            let provider = Self.provider(session)
            var older: [BackfillResult] = []
            for await result in await provider.fetchBackfillBatch(ids: ["g1"], concurrency: 1) { older.append(result) }
            return (try await provider.fetchTextBodies(ids: ["g1"], folder: "INBOX"), older)
        }
        #expect(search.map(\.textBody) == ["First words.\r\nLast words."])
        #expect(older.map(\.textBody) == ["First words.\r\nLast words."])
    }

    /// Search reads the page when there is one (`EmailFilter.extractPlainText`).
    @Test("Search gets the plain text beside a page of an older email too", arguments: [Email.plainAndPageThenPlain, .plainThenPage, .plainAroundPages])
    func olderEmailsWithAPage(email: Email) async throws {
        let (search, older) = try await Self.withGmail(email.part) { session in
            let provider = Self.provider(session)
            var older: [BackfillResult] = []
            for await result in await provider.fetchBackfillBatch(ids: ["g1"], concurrency: 1) { older.append(result) }
            return (try await provider.fetchTextBodies(ids: ["g1"], folder: "INBOX"), older)
        }
        for (html, text) in search.map({ ($0.htmlBody, $0.textBody) }) + older.map({ ($0.htmlBody, $0.textBody) }) {
            let found = EmailFilter.extractPlainText(htmlBody: html, textBody: text) ?? ""
            for word in email.words { #expect(found.components(separatedBy: word).count == 2, "once: \(word)") }
        }
    }

    /// Google doesn't say whether Gmail converts a text to UTF-8. If it does, the header still names the old set.
    @Test("A text in UTF-8 is read as UTF-8, also when its header names another character set", arguments: [false, true])
    func convertedText(large: Bool) async throws {
        func nameAnother(_ payload: inout [String: Any]) {
            payload["headers"] = [["name": "Content-Type", "value": "text/plain; charset=windows-1251"]]
        }
        let email = Part.text("PLAIN", Email.greeting)
        let message = try await Self.withGmail(email, large: large, change: nameAnother) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        #expect(message.textBody == Email.greeting)
        let notified = try await Self.withGmail(email, large: large, change: nameAnother) { try await Self.gmailNotification($0).body }
        #expect(notified.textContent == Email.greeting)
    }

    /// How a text can't be read: it isn't answered, or Gmail refuses it, answers without it, or answers something that
    /// isn't base64.
    enum Broken: String, CaseIterable, Sendable {
        case noConnection, outage, refused, notFound, empty, garbled
        /// The others can come from the network, the account or Google: they say nothing about this email.
        var isAboutTheText: Bool { [.notFound, .empty, .garbled].contains(self) }
        var answer: FakeHTTP.CannedResponse {
            switch self {
            case .noConnection: .transportError(.networkConnectionLost)
            case .outage: .status(503)
            case .refused: .status(403)
            case .notFound: .status(404)
            case .empty: .json(raw: "{\"size\": 11}")
            case .garbled: .json(raw: "{\"size\": 11, \"data\": \"*\"}")
            }
        }
    }

    /// An email with a text missing would be stored as whole, and nothing would read it again.
    @Test("An email isn't taken for whole without its second text", arguments: Broken.allCases, [Email.plainAroundAPDF, .pageAroundAPDF, .plainAndPageThenPlain])
    func unreadableText(broken: Broken, email: Email) async throws {
        // The contents are numbered in their order: the third is the second text, after a file or after the first one's page.
        let answers = ["content-2-end": broken.answer]
        do {
            _ = try await Self.withGmail(email.part, large: true, broken: answers) {
                try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
            }
            Issue.record("taken for whole")
        } catch {
            #expect((error is ProviderStructureUnreadable) == broken.isAboutTheText, "\(error)")
        }
        await #expect(throws: (any Error).self) {
            _ = try await Self.withGmail(email.part, large: true, broken: answers) { try await Self.gmailNotification($0) }
        }
        let (search, older) = try await Self.withGmail(email.part, large: true, broken: answers) { session in
            let provider = Self.provider(session)
            var older: [BackfillResult] = []
            for await result in await provider.fetchBackfillBatch(ids: ["g1"], concurrency: 1) { older.append(result) }
            return (try await provider.fetchTextBodies(ids: ["g1"], folder: "INBOX"), older)
        }
        #expect(search.map { $0.error != nil } == [true])
        #expect(search.map(\.textBody) == [nil])
        // The email is in the list all the same, still to be read.
        #expect(older.map { $0.header != nil } == [true])
        #expect(older.map(\.textBody) == [nil])
        #expect(older.map(\.htmlBody) == [nil])
    }

    /// Makes the second part an email that this one carries.
    private static func carrySecond(_ payload: inout [String: Any]) {
        var parts = payload["parts"] as? [[String: Any]] ?? []
        parts[1] = ["mimeType": "message/rfc822", "filename": "", "body": ["size": 0], "parts": [parts[1]]]
        payload["parts"] = parts
    }

    /// Where the text that can't be read stands in the attached email.
    enum Place: String, CaseIterable, Sendable {
        case onlyPlain, onlyPage, pageBesideAPlainVersion, inAnEmailItCarries
        var attached: Part {
            let plain = Part.text("PLAIN", "Attached words."), page = Part.text("HTML", "<p>Attached words.</p>")
            return switch self {
            case .onlyPlain, .inAnEmailItCarries: plain
            case .onlyPage: page
            case .pageBesideAPlainVersion: .multipart("alternative", [plain, page])
            }
        }
        /// The contents are numbered in their order; the email's own text is the first.
        var content: String { self == .pageBesideAPlainVersion ? "content-2-end" : "content-1-end" }
    }

    /// Its words would be missing from the email it carries, and nothing would read it again.
    @Test("An email isn't taken for whole without the text of one it carries", arguments: Broken.allCases, Place.allCases)
    func unreadableAttachedText(broken: Broken, place: Place) async throws {
        let email = Part.multipart("mixed", [.text("PLAIN", "First words.\r\n"), place.attached])
        func carry(_ payload: inout [String: Any]) {
            Self.carrySecond(&payload)
            if place == .inAnEmailItCarries { Self.carrySecond(&payload) }
        }
        do {
            _ = try await Self.withGmail(email, large: true, broken: [place.content: broken.answer], change: carry) {
                try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
            }
            Issue.record("taken for whole")
        } catch {
            #expect((error is ProviderStructureUnreadable) == broken.isAboutTheText, "\(error)")
        }
    }

    @Test("The text of an attached email is read in the character set it names", arguments: [false, true])
    func attachedCharacterSet(large: Bool) async throws {
        let email = Part.multipart("mixed", [
            .text("PLAIN", "First words.\r\n"), .text("PLAIN", Email.greeting, charset: "WINDOWS-1251")])
        let message = try await Self.withGmail(email, large: large, change: Self.carrySecond) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        #expect(message.htmlBody?.contains(Email.greeting) == true)
        #expect(message.textBody?.contains(Email.greeting) == true)
    }

    @Test("An attached email's text of no bytes isn't loaded, and its other version is shown")
    func emptyAttachedText() async throws {
        let email = Part.multipart("mixed", [
            .text("PLAIN", "First words.\r\n"),
            .multipart("alternative", [.text("PLAIN", "Attached words."), .text("HTML", "")])])
        let message = try await Self.withGmail(email, large: true, broken: ["content-2-end": Broken.refused.answer], change: Self.carrySecond) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        #expect(message.htmlBody?.contains("Attached words.") == true)
        #expect(message.textBody?.contains("Attached words.") == true)
    }

    /// Such as an empty text file. Gmail names it by an id, but there is nothing to read.
    @Test("A text of no bytes doesn't keep the email from being read")
    func emptyText() async throws {
        let email = Part.multipart("mixed", [.text("PLAIN", "First words.\r\n"), .text("PLAIN", "")])
        let answers = ["content-1-end": Broken.refused.answer]
        let message = try await Self.withGmail(email, large: true, broken: answers) {
            try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
        }
        #expect(message.textBody == "First words.\r\n")
        let notified = try await Self.withGmail(email, large: true, broken: answers) { try await Self.gmailNotification($0).body }
        #expect(notified.textContent == "First words.\r\n")
    }

    @Test("A text that isn't base64 isn't taken for an empty one")
    func garbledTextInTheAnswer() async throws {
        func garble(_ payload: inout [String: Any]) {
            var parts = payload["parts"] as? [[String: Any]] ?? []
            parts[2]["body"] = ["size": 11, "data": "*"]
            payload["parts"] = parts
        }
        await #expect(throws: ProviderStructureUnreadable.self) {
            _ = try await Self.withGmail(Email.plainAroundAPDF.part, change: garble) {
                try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
            }
        }
        await #expect(throws: (any Error).self) {
            _ = try await Self.withGmail(Email.plainAroundAPDF.part, change: garble) { try await Self.gmailNotification($0) }
        }
    }

    /// The page is what is shown, so the notification doesn't wait for the app because of the plain version. The app
    /// stores both, so it doesn't take the email for read.
    @Test("Only the notification does without a plain version that can't be read", arguments: Broken.allCases)
    func unreadablePlainVersion(broken: Broken) async throws {
        let email = Email.plainAndPagesAroundAPDF.part, answers = ["content-0-end": broken.answer]
        await #expect(throws: (any Error).self) {
            _ = try await Self.withGmail(email, large: true, broken: answers) {
                try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX")
            }
        }
        let body = try await Self.withGmail(email, large: true, broken: answers) { try await Self.gmailNotification($0).body }
        #expect(body.htmlContent?.contains("Last words.") == true)
        #expect(body.textContent?.contains("Last words.") == true)
    }

    @Test("A notification isn't made from an HTML version with nothing to see when the plain one can't be read", arguments: Broken.allCases)
    func unreadablePlainVersionOfAnEmptyPage(broken: Broken) async throws {
        await #expect(throws: (any Error).self) {
            _ = try await Self.withGmail(Email.emptyPageBesidePlain.part, large: true, broken: ["content-0-end": broken.answer]) {
                try await Self.gmailNotification($0)
            }
        }
    }

    @Test("Of two versions of a text the first one with words is shown", arguments: ["HTML", "PLAIN"])
    func versionsOfOneText(kind: String) async throws {
        for (versions, shown) in [(["One version.", "Other version."], "One version."), ([" \r\n", "Other version."], "Other version.")] {
            let email = Part.multipart("alternative", versions.map { .text(kind, $0) })
            let message = try await Self.withGmail(email) { try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX") }
            #expect((kind == "HTML" ? message.htmlBody : message.textBody) == shown)
            let notified = try await Self.withGmail(email) { try await Self.gmailNotification($0).body }
            #expect(notified.textContent?.contains(shown) == true)
            #expect(notified.textContent?.contains(shown == "One version." ? "Other version." : "One version.") == false)
        }
    }

    @Test("The summary made in the notification reads every text", arguments: [Email.plainAroundAPDF, .pageAroundAPDF, .plainAndPagesAroundAPDF, .plainAndPageThenPlain, .plainThenPage])
    func summaryInput(email: Email) async throws {
        let (metadata, body) = try await Self.withGmail(email.part) { try await Self.gmailNotification($0) }
        let none = PrivacyEncodedText(text: "", values: .empty)
        let variables = PromptVariables.summaryVariables(
            metadata: metadata, body: body, account: AccountContext(userName: "Kim", kbText: none, actionPrompt: none))
        let input = try #require(variables["body"] as? String)
        #expect(input.contains("First words."))
        #expect(input.contains("Last words."))
    }

    @Test("The quote in a reply and in a forward has every text",
          arguments: [Email.plainAroundAPDF, .pageAroundAPDF, .pagesAroundAPicture, .plainAndPagesAroundAPDF, .emptyPageAndPlainAroundAPDF, .plainAndPageThenPlain, .plainThenPage], [false, true])
    func quote(email: Email, isForward: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pool = try DatabasePool(path: folder.appendingPathComponent("tabmail.sqlite").path)
        _ = try AppDatabase(dbPool: pool)
        let header = MessageHeader(
            messageId: "g1", subject: "Plans", from: "sam@example.com", fromAddress: "sam@example.com", to: "test@example.com",
            date: Date(), snippet: "", folderId: MessageIdentity.folderId(accountId: "acc1", folderPath: "INBOX"),
            accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        let message = try await Self.withGmail(email.part) { try await Self.provider($0).fetchMessage(id: "g1", folder: "INBOX") }
        let body = await BodyFetchProcessor.renderBody(headerId: header.id, fullMessage: message).body
        try await pool.write { db in
            var account = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            account.id = "acc1"
            try account.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1").insert(db)
            try header.insert(db)
            try body.insert(db)
        }
        let quote = try await pool.read { db in
            try Draft.resolveReplyQuote(
                draftKey: Draft.draftKey(replyTo: header.id, isForward: isForward, newId: nil), replyToId: header.id, isForward: isForward,
                expectedProviderMessageId: "g1", expectedUidValidity: nil, db: db)
        }
        let html = try #require(quote?.bodyHTML)
        let first = try #require(html.range(of: "First words."))
        #expect(html[first.upperBound...].contains("Last words."))
    }
}
