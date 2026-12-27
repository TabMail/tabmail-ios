/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Testing
@testable import TabMail

/// A file its sender's program marked `Content-Disposition: inline`.
///
/// THE SYSTEM PROPERTY: every named file of an email is there for the user, shown in the text or listed as a file, on every
/// kind of account, in the app and in the notification; a listed file opens.
///
/// The mail server answers with the raw BODYSTRUCTURE, so the mail library's own parser reads the disposition too.
@Suite("A file marked as inline is listed", .serialized, .processGlobalState)
struct InlineFileListedTests {
    indirect enum Part: Sendable {
        case leaf(Leaf)
        case multipart(String, [Part])
        /// An attached email, itself marked as inline.
        case email(String, Part)
    }

    struct Leaf: Sendable {
        var type: String
        var name: String?
        /// The name as it stands in the header, when that isn't the name itself.
        var written: String?
        var disposition: String? = "inline"
        var id: String?
        var content: Data
    }

    private static func text(_ kind: String, _ words: String) -> Part {
        .leaf(Leaf(type: "TEXT/\(kind)", disposition: nil, content: Data(words.utf8)))
    }

    private static func file(_ type: String, _ name: String, written: String? = nil, as disposition: String = "inline",
                             id: String? = nil, _ content: String = "%PDF-1.4 bytes of the file") -> Part {
        .leaf(Leaf(type: type, name: name, written: written, disposition: disposition, id: id, content: Data(content.utf8)))
    }

    static let invitation = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:walk@example.com", "SUMMARY:Walk",
                             "DTSTART:20990101T100000Z", "DTEND:20990101T110000Z", "ORGANIZER;CN=Sam:mailto:sam@example.com",
                             "END:VEVENT", "END:VCALENDAR", ""].joined(separator: "\r\n")

    enum Email: String, CaseIterable, Sendable {
        case betweenTwoTexts, amongOtherFiles, wholeEmail, besideAPage, withAnIdNothingNames, pictureOfAnUnknownType, winmail, encodedName
        case table, notesBesideAPage, notesInTheVersionWithPages, invitation, inSignedContent, attachedEmail, attachedEmailWithNotes
        // Shown in the text: not listed.
        case notesInAPlainEmail, notesBesideAnAttachedPage, notesBesideAnAttachedEmailWithAPage
        case versionsWithNames, versionsBesideAFile, versionsInAnAttachedEmail, versionsTwoEmailsDeep, pictureInThePage

        var part: Part {
            let pdf = file("APPLICATION/PDF", "plan.pdf"), words = text("PLAIN", "Own words."), page = text("HTML", "<p>Own words.</p>")
            let versions = Part.multipart("alternative", [
                file("TEXT/PLAIN", "body.txt", "Own words."), file("TEXT/HTML", "body.html", "<p>Own words.</p>")])
            return switch self {
            case .betweenTwoTexts: .multipart("mixed", [words, pdf, text("PLAIN", "More words.")])
            case .amongOtherFiles:
                .multipart("mixed", [
                    page, file("APPLICATION/PDF", "first.pdf", as: "attachment"), pdf, file("IMAGE/PNG", "photo.png"),
                    file("APPLICATION/PDF", "last.pdf", as: "attachment")])
            case .wholeEmail: pdf
            case .besideAPage: .multipart("mixed", [page, pdf])
            case .withAnIdNothingNames: .multipart("mixed", [page, file("APPLICATION/PDF", "plan.pdf", id: "one@example.com")])
            case .pictureOfAnUnknownType:
                .multipart("related", [
                    text("HTML", "<p>Own words.</p><img src=\"cid:one@example.com\">"),
                    file("APPLICATION/OCTET-STREAM", "photo.png", id: "one@example.com")])
            case .winmail: .multipart("mixed", [words, file("APPLICATION/MS-TNEF", "winmail.dat")])
            case .encodedName:
                .multipart("mixed", [words, file("APPLICATION/PDF", "\u{DC}bersicht.pdf", written: "=?UTF-8?Q?=C3=9Cbersicht.pdf?=")])
            case .table: .multipart("mixed", [words, file("TEXT/CSV", "table.csv", "a,b")])
            case .notesBesideAPage: .multipart("mixed", [page, file("TEXT/PLAIN", "notes.txt", "Words of the notes.")])
            case .notesInTheVersionWithPages:
                .multipart("alternative", [
                    words, .multipart("mixed", [page, file("TEXT/PLAIN", "notes.txt", "Words of the notes."), text("HTML", "<p>More.</p>")])])
            case .invitation:
                .multipart("mixed", [page, file("TEXT/CALENDAR", "invite.ics", InlineFileListedTests.invitation)])
            case .inSignedContent:
                .multipart("signed", [.multipart("mixed", [words, pdf]), file("APPLICATION/PKCS7-SIGNATURE", "smime.p7s")])
            case .attachedEmail: .multipart("mixed", [words, .email("Inner", .multipart("mixed", [text("PLAIN", "Inner words."), pdf]))])
            case .attachedEmailWithNotes:
                .multipart("mixed", [
                    page, .email("Inner", .multipart("mixed", [
                        text("PLAIN", "Inner words."), pdf, file("TEXT/PLAIN", "notes.txt", "Words of the notes.")]))])
            case .notesInAPlainEmail: .multipart("mixed", [words, file("TEXT/PLAIN", "notes.txt", "Words of the notes.")])
            case .notesBesideAnAttachedPage:
                .multipart("mixed", [
                    words, file("TEXT/PLAIN", "notes.txt", "Words of the notes."),
                    file("TEXT/HTML", "report.html", as: "attachment", "<p>The report.</p>")])
            case .notesBesideAnAttachedEmailWithAPage:
                .multipart("mixed", [
                    words, file("TEXT/PLAIN", "notes.txt", "Words of the notes."), .email("Inner", .multipart("mixed", [page]))])
            case .versionsWithNames: versions
            case .versionsBesideAFile: .multipart("mixed", [versions, pdf])
            case .versionsInAnAttachedEmail: .multipart("mixed", [words, .email("Inner", versions)])
            case .versionsTwoEmailsDeep:
                .multipart("mixed", [words, .email("Inner", .multipart("mixed", [page, .email("Deeper", versions)]))])
            case .pictureInThePage:
                .multipart("related", [
                    text("HTML", "<p>Own words.</p><img src=\"cid:one@example.com\">"),
                    file("IMAGE/PNG", "photo.png", id: "one@example.com")])
            }
        }

        /// The files a mail server account lists.
        var files: [String] {
            switch self {
            case .betweenTwoTexts, .wholeEmail, .besideAPage, .withAnIdNothingNames, .inSignedContent, .versionsBesideAFile: ["plan.pdf"]
            case .amongOtherFiles: ["first.pdf", "plan.pdf", "last.pdf", "photo.png"]
            case .pictureOfAnUnknownType: ["photo.png"]
            case .winmail: ["winmail.dat"]
            case .encodedName: ["\u{DC}bersicht.pdf"]
            case .table: ["table.csv"]
            case .notesBesideAPage, .notesInTheVersionWithPages: ["notes.txt"]
            case .invitation: ["invite.ics"]
            case .attachedEmail: ["Inner.eml", "plan.pdf"]
            case .attachedEmailWithNotes: ["Inner.eml", "plan.pdf", "notes.txt"]
            case .notesBesideAnAttachedPage: ["report.html"]
            case .notesBesideAnAttachedEmailWithAPage, .versionsInAnAttachedEmail: ["Inner.eml"]
            case .versionsTwoEmailsDeep: ["Inner.eml", "Deeper.eml"]
            case .notesInAPlainEmail, .versionsWithNames, .pictureInThePage: []
            }
        }

        var hasAttachedEmail: Bool { files.contains("Inner.eml") }

        /// Gmail lists them in the email's order. A mail server account's list has a picture the page doesn't show at its end.
        var filesOnGmail: [String] { self == .amongOtherFiles ? ["first.pdf", "plan.pdf", "photo.png", "last.pdf"] : files }

        /// Gmail lists whatever has a name, also what the text shows. A name it gives an attached email is its own.
        var isListedAlikeOnGmail: Bool {
            !files.isEmpty && !hasAttachedEmail && self != .notesBesideAnAttachedPage && self != .versionsBesideAFile
        }
    }

    // MARK: - As a mail server answers it

    private struct Wire {
        var structure = "", headers = ""
        var body = Data()
        var parts: [String: Data] = [:]
    }

    /// `section`: the part's own number, empty for a whole email.
    private static func wire(_ part: Part, section: String = "") -> Wire {
        switch part {
        case .leaf(let leaf):
            let types = leaf.type.split(separator: "/").map(String.init), isText = types[0] == "TEXT"
            let data = isText ? leaf.content : Data(leaf.content.base64EncodedString().utf8), encoding = isText ? "7BIT" : "BASE64"
            let name = (leaf.written ?? leaf.name).map { "\"\($0)\"" }
            func quoted(_ value: String?) -> String { value.map { "\"\($0)\"" } ?? "NIL" }
            let disposition = leaf.disposition.map { kind in
                "(\"\(kind.uppercased())\" \(name.map { "(\"FILENAME\" \($0))" } ?? "NIL"))"
            }
            var wire = Wire(body: data, parts: [section.isEmpty ? "1" : section: data])
            wire.structure = "(\"\(types[0])\" \"\(types[1])\" \(name.map { "(\"NAME\" \($0))" } ?? "(\"CHARSET\" \"UTF-8\")") "
                + "\(quoted(leaf.id.map { "<\($0)>" })) NIL \"\(encoding)\" \(data.count)\(isText ? " 1" : "")"
                + "\(disposition.map { " NIL \($0)" } ?? ""))"
            wire.headers = leaf.type.lowercased() + (name.map { "; name=\($0)" } ?? "; charset=UTF-8")
                + "\r\nContent-Transfer-Encoding: \(encoding.lowercased())"
                + (leaf.disposition.map { "\r\nContent-Disposition: \($0)" + (name.map { "; filename=\($0)" } ?? "") } ?? "")
                + (leaf.id.map { "\r\nContent-ID: <\($0)>" } ?? "")
            return wire
        case let .multipart(subtype, children):
            let boundary = "b\(section.replacingOccurrences(of: ".", with: "-"))e"
            var all = Wire(headers: "multipart/\(subtype); boundary=\(boundary)")
            for (index, child) in children.enumerated() {
                let next = wire(child, section: section.isEmpty ? "\(index + 1)" : "\(section).\(index + 1)")
                all.structure += next.structure
                all.parts.merge(next.parts) { $1 }
                all.body += Data("--\(boundary)\r\nContent-Type: \(next.headers)\r\n\r\n".utf8) + next.body + Data("\r\n".utf8)
            }
            all.body += Data("--\(boundary)--\r\n".utf8)
            all.structure = "(\(all.structure) \"\(subtype.uppercased())\")"
            return all
        case let .email(subject, content):
            let inner = wire(content, section: section)
            let raw = Data(("From: inner@example.com\r\nTo: recipient@example.com\r\nSubject: \(subject)\r\n"
                + "Message-ID: <inner@example.com>\r\nContent-Type: \(inner.headers)\r\n\r\n").utf8) + inner.body
            let sender = "((NIL NIL \"inner\" \"example.com\"))"
            let envelope = "(NIL \"\(subject)\" \(sender) \(sender) \(sender) ((NIL NIL \"recipient\" \"example.com\")) NIL NIL NIL \"<inner@example.com>\")"
            return Wire(
                structure: "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"\(subject).eml\") NIL NIL \"7BIT\" \(raw.count) \(envelope) "
                    + "\(inner.structure) 10 NIL (\"INLINE\" (\"FILENAME\" \"\(subject).eml\")))",
                headers: "message/rfc822; name=\"\(subject).eml\"\r\nContent-Disposition: inline; filename=\"\(subject).eml\"",
                body: raw, parts: inner.parts.merging([section: raw]) { $1 })
        }
    }

    // MARK: - As Gmail answers it

    private static func gmail(_ part: Part, _ loaded: inout [String: Data]) -> [String: Any] {
        switch part {
        case .leaf(let leaf):
            var body: [String: Any] = ["size": leaf.content.count]
            if leaf.name == nil {
                body["data"] = base64URL(leaf.content)
            } else {
                let id = "content-\(loaded.count)-end"
                loaded[id] = leaf.content
                body["attachmentId"] = id
            }
            var headers = [["name": "Content-Type", "value": leaf.type.lowercased()]]
            if let kind = leaf.disposition { headers.append(["name": "Content-Disposition", "value": "\(kind); filename=\"\(leaf.name ?? "")\""]) }
            if let id = leaf.id { headers.append(["name": "Content-ID", "value": "<\(id)>"]) }
            return ["mimeType": leaf.type.lowercased(), "filename": leaf.name ?? "", "headers": headers, "body": body]
        case let .multipart(subtype, children):
            var parts: [[String: Any]] = []
            for child in children { parts.append(gmail(child, &loaded)) }
            return ["mimeType": "multipart/\(subtype)", "filename": "", "body": ["size": 0], "parts": parts]
        case let .email(subject, content):
            return ["mimeType": "message/rfc822", "filename": "\(subject).eml", "body": ["size": 1], "parts": [gmail(content, &loaded)]]
        }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private static func contents(_ part: Part) -> [String: Data] {
        switch part {
        case .leaf(let leaf): leaf.name.map { [$0: leaf.content] } ?? [:]
        case .multipart(_, let children): children.reduce(into: [:]) { $0.merge(contents($1)) { $1 } }
        case .email(_, let content): contents(content)
        }
    }

    // MARK: - Tests

    @Test("Every file is listed and opens, in the app and in the notification; what the text shows isn't listed", arguments: Email.allCases)
    func onAMailServer(email: Email) async throws {
        let wire = Self.wire(email.part), contents = Self.contents(email.part)
        let reads = try await IMAPContentIdPartWireTests.read(
            contentType: wire.headers, body: wire.body, bodystructure: wire.structure, partBodies: wire.parts)
        #expect(reads.app.attachments.map(\.filename) == email.files, "app")
        #expect(reads.nse.body.attachments.map(\.filename) == email.files, "notification")
        #expect(reads.app.header.hasAttachments == !email.files.isEmpty, "the paperclip")
        #expect(reads.nse.metadata.hasAttachments == !email.files.isEmpty, "the notification's paperclip")
        for file in reads.app.attachments where !file.filename.hasSuffix(".eml") {
            #expect(reads.appFiles[file.section] == contents[file.filename], "opens: \(file.filename)")
        }

        // What the open email lists, a forward carries and the assistant reads is the stored list.
        let rendered = await BodyFetchProcessor.renderBody(headerId: "inline-file-\(UUID().uuidString)", fullMessage: reads.app)
        #expect(rendered.body.attachments.map(\.filename) == email.files, "stored")
        let own = rendered.body.attachments.filter { $0.parentEmlSection == nil }
        #expect(own.map(\.filename) == (email.hasAttachedEmail ? ["Inner.eml"] : email.files), "in a forward")
        if email.hasAttachedEmail {
            // Once it has any, the attached email's sheet offers these alone.
            let inner = rendered.body.attachments.filter { $0.parentEmlSection != nil }
            #expect(inner.map(\.filename) == email.files.filter { $0 != "Inner.eml" }, "in the attached email's sheet")
            #expect(inner.allSatisfy { $0.parentEmlSection == own.first?.section })
        }
        if email.files == ["plan.pdf"] {
            let chosen = try AttachmentReadPdfTool.chooseAttachment(own, requestedName: "").get()
            #expect(chosen.filename == "plan.pdf", "the assistant's PDF")
        }

        // The files that were listed before keep their ids and their order.
        if email == .amongOtherFiles {
            #expect(rendered.body.attachments.map(\.section) == ["2", "3", "5", "4"])
        }
        // An invitation is shown and listed.
        if email == .invitation { #expect(rendered.body.htmlContent?.contains("Walk") == true) }

        // The words of a text file once: in the text, or as a file.
        if String(describing: email.part).contains("notes.txt") {
            let shown = rendered.body.htmlContent ?? ""
            #expect(shown.contains("Words of the notes.") == !email.files.contains("notes.txt"), "shown or listed: \(shown)")
        }
        if email == .pictureInThePage {
            #expect(rendered.body.htmlContent?.contains("cid:") == false, "control: the page shows the picture")
        }
    }

    /// Reads `part` in a Gmail account.
    private static func onGmail(_ part: Part, _ check: (GmailProvider, FullMessageInfo) async throws -> Void) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        var loaded: [String: Data] = [:]
        var payload = gmail(part, &loaded)
        payload["headers"] = (payload["headers"] as? [[String: String]] ?? [])
            + [["name": "Subject", "value": "Plans"], ["name": "From", "value": "sam@example.com"]]
        http.register(path: "/messages/g1", response: .json(raw: try json([
            "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "", "payload": payload])))
        for (id, data) in loaded {
            http.register(path: "/messages/g1/attachments/\(id)",
                          response: .json(raw: try json(["data": base64URL(data), "size": data.count])))
        }
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        try await check(provider, try await provider.fetchMessage(id: "g1", folder: "INBOX"))
    }

    private static func onAMailServer(_ part: Part) async throws -> FullMessageInfo {
        let wire = wire(part)
        return try await IMAPContentIdPartWireTests.read(
            contentType: wire.headers, body: wire.body, bodystructure: wire.structure, partBodies: wire.parts).app
    }

    @Test("A Gmail account lists the same files", arguments: Email.allCases.filter(\.isListedAlikeOnGmail))
    func onGmail(email: Email) async throws {
        try await Self.onGmail(email.part) { provider, message in
            #expect(message.attachments.map(\.filename) == email.filesOnGmail)
            #expect(message.header.hasAttachments)
            guard email == .invitation else { return }
            let rendered = await BodyFetchProcessor.renderBody(headerId: "inline-file-gmail", fullMessage: message) { section, _ in
                try await provider.fetchAttachment(messageId: "g1", attachmentId: section)
            }
            #expect(rendered.body.htmlContent?.contains("Walk") == true)
            #expect(rendered.body.attachments.map(\.filename) == email.files)
        }
    }

    enum ManyParts: CaseIterable, Sendable { case versions, attachedEmails }

    /// Every read of a header asks for the paperclip, also of an email built to make that slow.
    @Test("An email of thousands of parts doesn't hold up the reading of headers", arguments: ManyParts.allCases)
    func thousandsOfParts(kind: ManyParts) {
        // So many that a rule comparing every text with every page takes several times the limit.
        let count = 40_000
        func part(_ path: [Int], _ type: String, name: String? = nil, in multipart: EnclosingMultipart) -> MessagePart {
            MessagePart(section: Section(path), contentType: type, disposition: name == nil ? nil : "inline", filename: name,
                        enclosingMultiparts: [multipart])
        }
        let all = EnclosingMultipart(path: [], subtype: kind == .versions ? "alternative" : "mixed")
        let parts: [MessagePart] = (1...count).flatMap { number in
            switch kind {
            case .versions:
                [part([2 * number - 1], "text/plain", name: "\(number).txt", in: all), part([2 * number], "text/html", in: all)]
            case .attachedEmails:
                [part([number], "message/rfc822", name: "\(number).eml", in: all),
                 part([number, 1], "text/plain", name: "\(number).txt", in: all)]
            }
        }
        let clock = ContinuousClock(), start = clock.now
        let files = IMAPFetchMapping.listedFiles(of: parts).count
        let time = clock.now - start
        #expect(files == (kind == .versions ? 0 : 2 * count))
        #expect(time < .seconds(5), "took \(time)")
    }

    // MARK: - An email without text

    enum WithoutText: String, CaseIterable, Sendable {
        case inlineOnAMailServer, attachmentOnAMailServer, inlineOnGmail, attachmentOnGmail
        /// Neither text nor file.
        case nothing

        func read() async throws -> FullMessageInfo {
            let isInline = self == .inlineOnAMailServer || self == .inlineOnGmail
            let file = InlineFileListedTests.file("APPLICATION/PDF", "plan.pdf", as: isInline ? "inline" : "attachment")
            if self == .inlineOnAMailServer || self == .attachmentOnAMailServer {
                return try await InlineFileListedTests.onAMailServer(file)
            }
            var message: FullMessageInfo?
            try await InlineFileListedTests.onGmail(self == .nothing ? .multipart("mixed", []) : file) { message = $1 }
            return try #require(message)
        }
    }

    /// What `read` gives, as the app is about to store it for `header`.
    private static func fetched(_ read: FullMessageInfo, for header: MessageHeader) async -> BodyFetchProcessor.FetchResult {
        let rendered = await BodyFetchProcessor.renderBody(headerId: header.id, fullMessage: read)
        return BodyFetchProcessor.FetchResult(
            item: BodyFetchProcessor.Item(
                headerId: header.id, accountId: header.accountId, folderPath: header.folderPath,
                messageId: header.messageId, isInInbox: true),
            renderedBody: rendered.body, plainText: rendered.plainText,
            hasAttachments: rendered.body.attachmentsJSON != nil, hasUnresolvedICS: false,
            fetchedRfc822MessageId: AITextMessageCallerTests.Fixture.rfc)
    }

    @Test("An email of files only isn't taken for an empty one, nor tagged Delete; an empty one is",
          arguments: WithoutText.allCases, [false, true])
    func withoutText(email: WithoutText, opened: Bool) async throws {
        let read = try await email.read(), isEmpty = email == .nothing
        try await AITestSetting.with(aiOff: true) {
            let fixture = try AITextMessageCallerTests.Fixture(), backend = AITextMessageCallerTests.Backend()
            defer { backend.close(); fixture.close() }
            let header = fixture.header, fetched = await Self.fetched(read, for: header)
            #expect(fetched.plainText?.isEmpty != false && fetched.renderedBody.htmlContent == nil, "control: it has no text")
            try await fixture.pool.write { db in
                // Its third read: the one that takes an email for empty.
                try db.execute(sql: "UPDATE messageHeader SET emptyFetchCount = 2 WHERE id = ?", arguments: [header.id])
                try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [header.id])
                if opened { try fetched.renderedBody.insert(db) }
            }
            if opened {
                await AccountManager.shared.processOpenedMessage(header, aiService: backend.service)
            } else {
                let (result, _) = await BodyFetchProcessor.process(fetchResult: fetched, enableAI: false)
                #expect(result == (isEmpty ? .confirmedEmpty : .success))
            }
            let row = try #require(try fixture.row())
            #expect((row.summaryBlurb == MessageHeader.noContentSummary) == isEmpty)
            #expect((row.actionTag == .delete) == isEmpty)
        }
    }

    @Test("Pulled down, an email once taken for empty shows its file and loses the Delete tag")
    func takenForEmptyBefore() async throws {
        let read = try await WithoutText.inlineOnAMailServer.read()
        let fixture = try AITextMessageCallerTests.Fixture()
        defer { fixture.close() }
        let header = fixture.header, fetched = await Self.fetched(read, for: header)
        // As it was stored: no text and no file.
        let stored = BodyFetchProcessor.FetchResult(
            item: fetched.item, renderedBody: MessageBody.create(contentKey: ContentKey(rawValue: header.id), htmlBody: nil),
            plainText: nil, hasAttachments: false, hasUnresolvedICS: false, fetchedRfc822MessageId: fetched.fetchedRfc822MessageId)
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET emptyFetchCount = 2 WHERE id = ?", arguments: [header.id])
            try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [header.id])
        }
        _ = await BodyFetchProcessor.process(fetchResult: stored, enableAI: false)
        let before = try #require(try fixture.row())
        #expect(before.actionTag == .delete, "control: it was taken for empty")

        let (result, _) = await BodyFetchProcessor.process(fetchResult: fetched, enableAI: false, replaceExistingBody: true)
        #expect(result == .success)
        let row = try #require(try fixture.row())
        #expect(row.summaryBlurb == nil && row.actionTag == nil, "both are asked for anew")
        let body = try await fixture.pool.read { try MessageBody.fetchOne($0, key: header.id) }
        #expect(body?.attachments.map(\.filename) == ["plan.pdf"])
    }
}
