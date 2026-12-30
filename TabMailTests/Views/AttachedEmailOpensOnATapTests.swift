/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import QuickLook
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import TabMail

/// A tap on an attached email's row opens that email with its text, also when the stored email has none for it
/// (ios#1827). The row, the tap, the readers and the providers are the app's own; the mail servers are stand-ins.
@Suite("An attached email opens on a tap", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
@MainActor
struct AttachedEmailOpensOnATapTests {
    nonisolated private static let outer = "OUTER-TEXT"
    /// Plain text that mentions a picture, as many mail programs write it.
    nonisolated private static let plainOuter = "\(outer) [cid:photo@example.com]"
    nonisolated private static let inner = "INNER-TEXT"
    /// The text of an email that the attached one carries.
    nonisolated private static let deeper = "DEEPER-TEXT"

    /// What the tap opened.
    private enum Opened: Equatable {
        case email(String)
        case file
        case error(String)
        case nothing
        case noRow([String])

        var showsTheEmail: Bool { if case .email(let text) = self { text.contains(AttachedEmailOpensOnATapTests.inner) } else { false } }
    }

    // MARK: - IMAP

    @Test("On IMAP, an attached email that has only plain text")
    func imapPlainText() async throws {
        let raw = "From: Sam <sam@example.com>\r\nTo: Ana <ana@example.com>\r\nSubject: Inner\r\n"
            + "Date: Wed, 01 Oct 2025 12:00:00 +0000\r\nMessage-ID: <inner@example.com>\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n\r\n\(Self.inner)"
        let person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let envelope = "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) "
            + "((\"Ana\" NIL \"ana\" \"example.com\")) NIL NIL NIL \"<inner@example.com>\")"
        let part = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) \(envelope) "
            + "(\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(Self.inner.utf8.count) 1) 9)"
        let opened = try await imap(
            part: part, header: "Content-Type: message/rfc822; name=\"inner.eml\"", body: raw,
            bodies: ["2": Data(raw.utf8), "2.1": Data(Self.inner.utf8)], row: "inner.eml")
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    /// What an attached email that carries another one has as its own text.
    /// `blank`: an empty text part first, as a mail program writes it when nothing is typed above a forwarded email.
    /// `afterBlank`: such a part, then the text. `blankHTML`: an empty HTML part, then the text as plain text.
    nonisolated enum OwnText: CaseIterable {
        case plain, html, none, blank, afterBlank, blankHTML
        var isShown: Bool { self != .none && self != .blank }
        var parts: [(type: String, text: String)] {
            switch self {
            case .plain: [("PLAIN", inner)]
            case .html: [("HTML", "<p>\(inner)</p>")]
            case .none: []
            case .blank: [("PLAIN", "\r\n")]
            case .afterBlank: [("PLAIN", "\r\n"), ("PLAIN", inner)]
            case .blankHTML: [("HTML", "\r\n"), ("PLAIN", inner)]
            }
        }
    }

    @Test("On IMAP, an attached email that carries another email shows its own text, and the other one's only below its own sender",
          arguments: OwnText.allCases, [false, true])
    func imapCarryingAnEmail(own: OwnText, carriedIsPlain: Bool) async throws {
        let (carriedType, content) = carriedIsPlain ? ("PLAIN", Self.deeper) : ("HTML", "<p>\(Self.deeper)</p>")
        func envelope(_ subject: String, _ name: String, _ mailbox: String) -> String {
            let person = "((\"\(name)\" NIL \"\(mailbox)\" \"example.com\"))"
            return "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"\(subject)\" \(person) \(person) \(person) NIL NIL NIL NIL NIL)"
        }
        func text(_ type: String, _ text: String) -> String {
            "(\"TEXT\" \"\(type)\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(text.utf8.count) 1)"
        }
        let date = "Date: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
        let carried = "From: Bo <bo@example.com>\r\nSubject: Deeper\r\n" + date
            + "Content-Type: text/\(carriedType.lowercased()); charset=utf-8\r\n\r\n\(content)"
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\n" + date + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n"
            + own.parts.map { "--in\r\nContent-Type: text/\($0.type.lowercased()); charset=utf-8\r\n\r\n\($0.text)\r\n" }.joined()
            + "--in\r\nContent-Type: message/rfc822; name=\"deeper.eml\"\r\n\r\n\(carried)\r\n--in--\r\n"
        let carriedPart = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"deeper.eml\") NIL NIL \"7BIT\" \(carried.utf8.count) "
            + "\(envelope("Deeper", "Bo", "bo")) \(text(carriedType, content)) 6)"
        let part = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) \(envelope("Inner", "Sam", "sam")) "
            + "(\(own.parts.map { text($0.type, $0.text) }.joined())\(carriedPart) \"MIXED\") 20)"
        let place = "2.\(own.parts.count + 1)"
        var bodies = ["2": Data(raw.utf8), place: Data(carried.utf8), "\(place).1": Data(content.utf8)]
        for (index, part) in own.parts.enumerated() { bodies["2.\(index + 1)"] = Data(part.text.utf8) }
        let opened = try await imap(
            part: part, header: "Content-Type: message/rfc822; name=\"inner.eml\"", body: raw, bodies: bodies, row: "inner.eml")
        guard case .email(let shown) = opened else {
            Issue.record("opened: \(opened)")
            return
        }
        #expect(shown.contains(Self.inner) == own.isShown, "\(shown)")
        // A carried email with only plain text is a row in the sheet and no more.
        #expect(shown.contains(Self.deeper) == !carriedIsPlain, "\(shown)")
        #expect(shown.contains("bo@example.com") == !carriedIsPlain, "\(shown)")
    }

    /// The mail library names it after its subject, for the row and for the stored text.
    @Test("On IMAP, an attached email sent without a file name")
    func imapWithoutAName() async throws {
        let html = "<p>\(Self.inner)</p>"
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n\r\n\(html)"
        let person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let envelope = "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) NIL NIL NIL NIL NIL)"
        let part = "(\"MESSAGE\" \"RFC822\" NIL NIL NIL \"7BIT\" \(raw.utf8.count) \(envelope) "
            + "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(html.utf8.count) 1) 6 NIL (\"attachment\" NIL))"
        let opened = try await imap(
            part: part, header: "Content-Type: message/rfc822\r\nContent-Disposition: attachment", body: raw,
            bodies: ["2": Data(raw.utf8), "2.1": Data(html.utf8)], row: "Inner.eml")
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    /// Its text comes from its bytes, which name the file too; the email's own list has it already.
    @Test("On IMAP, a file inside an attached email that has only plain text is listed once in its sheet")
    func imapFileInside() async throws {
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n--in\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\(Self.inner)\r\n"
            + "--in\r\nContent-Type: application/pdf; name=\"inside.pdf\"\r\nContent-Disposition: attachment; filename=\"inside.pdf\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\nUERG\r\n--in--\r\n"
        let person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let part = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) "
            + "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) NIL NIL NIL NIL NIL) "
            + "((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(Self.inner.utf8.count) 1)"
            + "(\"APPLICATION\" \"PDF\" (\"NAME\" \"inside.pdf\") NIL NIL \"BASE64\" 4 NIL (\"attachment\" (\"filename\" \"inside.pdf\"))) \"MIXED\") 14)"
        try await withIMAP(part: part, header: "Content-Type: message/rfc822; name=\"inner.eml\"", body: raw,
                           bodies: ["2": Data(raw.utf8), "2.1": Data(Self.inner.utf8), "2.2": Data("UERG".utf8)]) { html, files, provider in
            #expect(files.contains { $0.filename == "inside.pdf" && $0.parentEmlSection != nil }, "control: the email's own list has it: \(files)")
            try await expectFileInSheet("inside.pdf", row: "inner.eml", html: html, files: files, id: "5", kind: .imap, provider: provider)
        }
    }

    @Test("An .eml file that can't be read as an email opens as a file")
    func unreadableFile() async throws {
        let part = "(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"up.eml\") NIL NIL \"BASE64\" 0 NIL (\"attachment\" (\"filename\" \"up.eml\")))"
        let opened = try await imap(
            part: part, header: "Content-Type: application/octet-stream; name=\"up.eml\"\r\nContent-Transfer-Encoding: base64",
            body: "", bodies: ["2": Data()], row: "up.eml")
        #expect(opened == .file, "opened: \(opened)")
    }

    private func imap(part: String, header: String, body: String, bodies: [String: Data], row: String) async throws -> Opened {
        try await withIMAP(part: part, header: header, body: body, bodies: bodies) { html, files, provider in
            try await tap(row, html: html, files: files, id: "5", kind: .imap, provider: provider)
        }
    }

    /// `pushed`: the email came with its notification, else the app read it itself. `own`: the email's own page.
    private func withIMAP<T: Sendable>(
        pushed: Bool = false, ownIsPlain: Bool = false, own: String? = nil, part: String, header: String, body: String, bodies: [String: Data],
        _ check: @MainActor (String?, [AttachmentInfo], IMAPProvider) async throws -> T
    ) async throws -> T {
        let (type, top) = ownIsPlain ? ("plain", Self.plainOuter) : ("html", own ?? "<p>\(Self.outer)</p>")
        let head = "From: Outer <outer@example.com>\r\nTo: Ana <ana@example.com>\r\nSubject: Outer\r\n"
            + "Date: Thu, 02 Oct 2025 01:50:00 +0000\r\nMessage-ID: <outer@example.com>\r\n"
            + "Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n"
        let whole = head + "--b\r\nContent-Type: text/\(type); charset=utf-8\r\n\r\n\(top)\r\n--b\r\n\(header)\r\n\r\n\(body)\r\n--b--\r\n"
        let message = FakeIMAPServer.makeMultipartMessage(
            uid: 5, subject: "Outer", from: "Outer <outer@example.com>", to: "Ana <ana@example.com>",
            date: "Thu, 02 Oct 2025 01:50:00 +0000", internalDate: "02-Oct-2025 01:50:00 +0000",
            messageID: "<outer@example.com>", rawHeader: head, fullMessage: Data(whole.utf8),
            bodystructure: "((\"TEXT\" \"\(type.uppercased())\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(top.utf8.count) 1)\(part) \"MIXED\")",
            partBodies: bodies.merging(["1": Data(top.utf8)]) { given, _ in given })
        let server = FakeIMAPServer(messages: [message])
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(host: "127.0.0.1", port: server.port, username: "testuser", password: "testpass",
                                    smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        let (html, files) = pushed
            ? try await Self.takenOver(port: server.port) : try await stored(provider.fetchMessage(id: "5", folder: "INBOX"))
        let result = try await check(html, files, provider)
        try? await provider.disconnect()
        return result
    }

    /// The email as the app has it after its notification: the extension reads and stages it, the app takes it over.
    private static func takenOver(port: Int) async throws -> (html: String?, files: [AttachmentInfo]) {
        let accountId = "pushed-\(UUID().uuidString)"
        let read = try #require(await NSEIMAPConnection.fetchFromPlainTextTestServer(
            accountId: accountId, host: "127.0.0.1", port: port, username: "testuser", password: "testpass",
            rfc822MessageId: "<outer@example.com>"))
        return try await takenOver(read.metadata, read.body, accountId: accountId, kind: .imap)
    }

    private static func takenOver(
        _ metadata: NSEMessageMetadata, _ rendered: RenderedBody, accountId: String, kind: AccountProvider
    ) async throws -> (html: String?, files: [AttachmentInfo]) {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: kind, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        let path = directory.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, queues: [staging], directory: directory) }
        NSEStagingDB.stageHeader(
            db: staging, accountId: accountId, accountEmail: "\(accountId)@example.com", provider: kind.rawValue, message: metadata, historyId: nil)
        #expect(NSEStagingDB.stageBody(db: staging, accountId: accountId, message: metadata, renderedBody: rendered))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)
        let (header, body, shown) = try await pool.read { db in
            let header = try MessageHeader.fetchOne(db)
            return (header, try MessageBody.fetchOne(db), try header.flatMap { try ChatExtras.storedValue(db, headerId: $0.id) })
        }
        let email = try #require(header), text = try #require(body)
        #expect(email.hasAttachments, "the paperclip")
        let chips = try #require(shown.flatMap(ChatExtras.decoded))
        #expect((chips.chips ?? []).count + (chips.moreAttachments ?? 0) == text.attachments.count { $0.parentEmlSection == nil }, "the chat's count")
        return (text.htmlContent, text.attachments)
    }

    /// How an email is attached on a mail server account: as an uploaded file, or as an email the server reads itself.
    nonisolated enum Attached: CaseIterable { case file, email }

    /// An attached email with files inside, as `withIMAP` takes it. Its page names no picture: a notification's text with a
    /// picture of an uploaded `.eml` in it isn't taken over, the app reads that email itself.
    private static func attached(_ kind: Attached) -> (part: String, header: String, body: String, bodies: [String: Data], inside: [String]) {
        let page = "<p>\(inner)</p>", pdf = Data("inside.pdf".utf8).base64EncodedString(), png = Data("logo.png".utf8).base64EncodedString()
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n--in\r\nContent-Type: text/html; charset=utf-8\r\n\r\n\(page)\r\n"
            + "--in\r\nContent-Type: application/pdf; name=\"inside.pdf\"\r\nContent-Disposition: attachment; filename=\"inside.pdf\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\n\(pdf)\r\n"
            + "--in\r\nContent-Type: image/png; name=\"logo.png\"\r\nContent-Disposition: inline; filename=\"logo.png\"\r\n"
            + "Content-ID: <unused@example.com>\r\nContent-Transfer-Encoding: base64\r\n\r\n\(png)\r\n--in--\r\n"
        let inside = ["inside.pdf", "logo.png"]
        if kind == .file {
            let wire = Data(raw.utf8).base64EncodedString()
            return ("(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"inner.eml\") NIL NIL \"BASE64\" \(wire.utf8.count) NIL "
                        + "(\"attachment\" (\"filename\" \"inner.eml\")))",
                    "Content-Type: application/octet-stream; name=\"inner.eml\"\r\nContent-Transfer-Encoding: base64",
                    wire, ["2": Data(wire.utf8)], inside)
        }
        let person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let part = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) "
            + "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) NIL NIL NIL NIL NIL) "
            + "((\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(page.utf8.count) 1)"
            + "(\"APPLICATION\" \"PDF\" (\"NAME\" \"inside.pdf\") NIL NIL \"BASE64\" \(pdf.utf8.count) NIL (\"attachment\" (\"filename\" \"inside.pdf\")))"
            + "(\"IMAGE\" \"PNG\" (\"NAME\" \"logo.png\") \"<unused@example.com>\" NIL \"BASE64\" \(png.utf8.count) NIL "
            + "(\"inline\" (\"filename\" \"logo.png\"))) \"MIXED\") 20)"
        return (part, "Content-Type: message/rfc822; name=\"inner.eml\"", raw,
                ["2": Data(raw.utf8), "2.1": Data(page.utf8), "2.2": Data(pdf.utf8), "2.3": Data(png.utf8)], inside)
    }

    private static func described(_ files: [AttachmentInfo]) -> [String] {
        files.map { "\($0.filename) \($0.contentType) \($0.section) \($0.size) \($0.encoding ?? "none") in \($0.parentEmlSection ?? "the email")" }.sorted()
    }

    @Test("On IMAP, the files inside an attached email are listed in its sheet alone, also after a notification (#2413)",
          arguments: Attached.allCases, [false, true])
    func filesInsideAreTheAttachedEmailsOwn(kind: Attached, pushed: Bool) async throws {
        let email = Self.attached(kind)
        func read(pushed: Bool) async throws -> [String] {
            try await withIMAP(pushed: pushed, part: email.part, header: email.header, body: email.body, bodies: email.bodies) { _, files, _ in
                Self.described(files)
            }
        }
        if pushed { #expect(try await read(pushed: true) == read(pushed: false), "one list, whoever read the email") }
        try await withIMAP(pushed: pushed, part: email.part, header: email.header, body: email.body, bodies: email.bodies) { html, files, provider in
            #expect(files.filter { $0.parentEmlSection == nil }.map(\.filename) == ["inner.eml"])
            #expect(files.filter { $0.parentEmlSection == "2" }.map(\.filename).sorted() == email.inside)
            try await expectInItsSheetAlone(email.inside, html: html, files: files, id: "5", kind: .imap, provider: provider)
        }
    }

    /// The files inside `inner.eml` have no row beside its own, and one each in its sheet.
    private func expectInItsSheetAlone(
        _ inside: [String], html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider
    ) async throws {
        try await withRows(html: html, files: files, id: id, kind: kind, provider: provider) { window, controller in
            _ = await CanaryKit.waitUntil(3) { !Self.elements("inner.eml", in: window).isEmpty }
            for name in inside { #expect(Self.elements(name, in: window).isEmpty, "\(name) is not the email's own") }
            let opened = await Self.press("inner.eml", in: window, of: controller)
            #expect(opened.showsTheEmail, "opened: \(opened)")
            _ = await CanaryKit.waitUntil(5) { !Self.elements(inside[0], in: window).isEmpty }
            for name in inside { #expect(Self.elements(name, in: window).count == 1, "\(name) in the sheet") }
        }
    }

    @Test("On IMAP, Forward takes an attached email along once after a notification, without the files inside beside it (#2413)",
          arguments: Attached.allCases)
    func forwardAfterANotification(kind: Attached) async throws {
        let email = Self.attached(kind)
        try await withIMAP(pushed: true, part: email.part, header: email.header, body: email.body, bodies: email.bodies) { html, files, provider in
            try await expectForwardedOnce(email.inside, html: html, files: files, id: "5", kind: .imap, provider: provider)
        }
    }

    /// Forward takes `inner.eml` along once, and none of the files inside beside it.
    private func expectForwardedOnce(
        _ inside: [String], html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider
    ) async throws {
        try await withScreen(html: html, files: files, id: id, kind: kind, provider: provider, showing: { email, account in
            AnyView(NavigationStack { ComposeView(replyTo: email, account: account, isForward: true) }
                .environment(NavigationStore()).environment(\.hasTabMailSession, true))
        }) { window, _ in
            let isTaken = await CanaryKit.waitUntil(10) { HostedAccessibility.labels(in: window).contains { $0.contains("inner.eml") } }
            #expect(isTaken, "\(HostedAccessibility.labels(in: window))")
            let isBeside = await CanaryKit.waitUntil(3) { HostedAccessibility.labels(in: window).contains { label in inside.contains { label.contains($0) } } }
            #expect(!isBeside, "beside it: \(HostedAccessibility.labels(in: window))")
            #expect(Self.elements("inner.eml", in: window).count == 1, "once: \(HostedAccessibility.labels(in: window))")
        }
    }

    /// Pictures of the same names stand in the email and in the attached one. The email's page shows its `logo.png`.
    @Test("On IMAP, a picture of the email itself stays its own beside one of the same name inside an attached email (#2413)",
          arguments: [false, true])
    func picturesOfTheSameName(pushed: Bool) async throws {
        func picture(_ name: String, _ id: String) -> String {
            "(\"IMAGE\" \"PNG\" (\"NAME\" \"\(name)\") \"<\(id)@example.com>\" NIL \"BASE64\" 4 NIL (\"inline\" (\"filename\" \"\(name)\")))"
        }
        func written(_ name: String, _ id: String) -> String {
            "Content-Type: image/png; name=\"\(name)\"\r\nContent-Disposition: inline; filename=\"\(name)\"\r\n"
                + "Content-ID: <\(id)@example.com>\r\nContent-Transfer-Encoding: base64"
        }
        let page = "<p>\(Self.inner)</p>", bytes = "UERG", person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n--in\r\nContent-Type: text/html; charset=utf-8\r\n\r\n\(page)\r\n"
            + "--in\r\n\(written("logo.png", "inner1"))\r\n\r\n\(bytes)\r\n--in\r\n\(written("photo.png", "inner2"))\r\n\r\n\(bytes)\r\n--in--\r\n"
        let part = picture("logo.png", "own1") + picture("photo.png", "own2")
            + "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) "
            + "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) NIL NIL NIL NIL NIL) "
            + "((\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(page.utf8.count) 1)"
            + "\(picture("logo.png", "inner1"))\(picture("photo.png", "inner2")) \"MIXED\") 20)"
        try await withIMAP(
            pushed: pushed, own: "<p>\(Self.outer)</p><img src=\"cid:own1@example.com\">", part: part, header: written("logo.png", "own1"),
            body: "\(bytes)\r\n--b\r\n\(written("photo.png", "own2"))\r\n\r\n\(bytes)\r\n"
                + "--b\r\nContent-Type: message/rfc822; name=\"inner.eml\"\r\n\r\n\(raw)",
            bodies: ["2": Data(bytes.utf8), "3": Data(bytes.utf8), "4": Data(raw.utf8), "4.1": Data(page.utf8),
                     "4.2": Data(bytes.utf8), "4.3": Data(bytes.utf8)]
        ) { _, files, _ in
            #expect(files.map { "\($0.filename) \($0.section) in \($0.parentEmlSection ?? "the email")" }.sorted() == [
                "inner.eml 4 in the email", "logo.png 4.2 in 4", "photo.png 3 in the email", "photo.png 4.3 in 4"])
        }
    }

    // MARK: - The email that carries it

    /// The attached email's HTML: whole, or with more closing tags than opening ones, inside a table cell or outside, or
    /// in a comment for Outlook's programs, which a page doesn't read.
    nonisolated enum Tags: CaseIterable {
        case even, surplusInACell, surplus, surplusInAComment
        var html: String {
            switch self {
            case .even: "<div><p>\(inner)-A</p></div><p>\(inner)-B</p>"
            case .surplusInACell: "<table><tr><td>\(inner)-A</div></div></div></td></tr></table><p>\(inner)-B</p>"
            case .surplus: "<p>\(inner)-A</p></div></div></div><p>\(inner)-B</p>"
            case .surplusInAComment: "<p>\(inner)-A</p><!--[if mso]></div></div></div><![endif]--><p>\(inner)-B</p>"
            }
        }
    }

    nonisolated enum Screen: CaseIterable { case open, sheet, reply, replyAll, forward }

    @Test("The text of an attached email shows in its sheet alone, not in the open email or the quote of a reply or forward",
          arguments: Tags.allCases, Screen.allCases)
    func attachedTextShowsInItsSheetAlone(tags: Tags, screen: Screen) async throws {
        try await expectTextInItsSheetAlone(tags: tags, screen: screen, isFile: false)
    }

    @Test("The text of an attached .eml file shows in its sheet alone, not in the open email or the quote of a reply or forward",
          arguments: Tags.allCases, Screen.allCases)
    func attachedFileTextShowsInItsSheetAlone(tags: Tags, screen: Screen) async throws {
        try await expectTextInItsSheetAlone(tags: tags, screen: screen, isFile: true)
    }

    /// ios#2324. Forwarded as an attachment, or added as a file.
    @Test("An email with only plain text shows its own text beside an attached email, whose text shows in its sheet alone",
          arguments: Screen.allCases, [false, true])
    func plainEmailShowsItsOwnText(screen: Screen, isFile: Bool) async throws {
        try await expectTextInItsSheetAlone(tags: .even, screen: screen, isFile: isFile, ownIsPlain: true)
    }

    private func expectTextInItsSheetAlone(tags: Tags, screen: Screen, isFile: Bool, ownIsPlain: Bool = false) async throws {
        let html = tags.html
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n\r\n\(html)"
        let part: String, header: String, body: String, bodies: [String: Data]
        if isFile {
            body = Data(raw.utf8).base64EncodedString()
            part = "(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"inner.eml\") NIL NIL \"BASE64\" \(body.utf8.count) NIL "
                + "(\"attachment\" (\"filename\" \"inner.eml\")))"
            header = "Content-Type: application/octet-stream; name=\"inner.eml\"\r\nContent-Transfer-Encoding: base64"
            bodies = ["2": Data(body.utf8)]
        } else {
            let person = "((\"Sam\" NIL \"sam\" \"example.com\"))"
            body = raw
            part = "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) "
                + "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(person) \(person) \(person) NIL NIL NIL NIL NIL) "
                + "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(html.utf8.count) 1) 6)"
            header = "Content-Type: message/rfc822; name=\"inner.eml\""
            bodies = ["2": Data(raw.utf8), "2.1": Data(html.utf8)]
        }
        try await withIMAP(ownIsPlain: ownIsPlain, part: part, header: header, body: body, bodies: bodies) { stored, files, provider in
            #expect(stored?.contains("\(Self.inner)-B") == true, "control: the attached email's text is stored with the email")
            if screen == .sheet {
                let opened = try await tap("inner.eml", html: stored, files: files, id: "5", kind: .imap, provider: provider)
                guard case .email(let shown) = opened else {
                    Issue.record("opened: \(opened)")
                    return
                }
                #expect(shown.contains("\(Self.inner)-A") && shown.contains("\(Self.inner)-B"), "\(shown)")
                return
            }
            try await withScreen(html: stored, files: files, id: "5", kind: .imap, provider: provider, showing: { email, account in
                AnyView(NavigationStack {
                    if screen == .open {
                        MessageDetailView(messageId: email.id)
                    } else {
                        ComposeView(replyTo: email, suggestedBody: "WRITTEN", account: account, isForward: screen == .forward,
                                    isReplyAll: screen == .replyAll, prefillTo: screen == .forward ? ["kim@example.com"] : nil)
                    }
                }.environment(NavigationStore()).environment(\.hasTabMailSession, true))
            }) { window, _ in
                _ = await CanaryKit.waitUntil(15) { Self.webView(in: window) != nil }
                let web = try #require(Self.webView(in: window), "the email's text is on screen")
                _ = await CanaryKit.waitForInitialLoad(web)
                let own = ownIsPlain ? Self.plainOuter : Self.outer
                var shown = ""
                for _ in 0..<50 where !shown.contains(own) {
                    shown = await CanaryKit.eval(web, "document.body.innerText")
                    try? await Task.sleep(for: .milliseconds(100))
                }
                #expect(shown.contains(own), "the email's own text shows: \(shown)")
                #expect(!shown.contains(Self.inner), "on screen: \(shown)")
                let selected = await CanaryKit.eval(web, "getSelection().selectAllChildren(document.body); getSelection().toString()")
                #expect(selected.contains(own), "selected to copy: \(selected)")
                guard screen != .open else { return }
                let isEnabled = { HostedAccessibility.elements(under: window).contains {
                    HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
                } }
                _ = await CanaryKit.waitUntil(15) { isEnabled() }
                try #require(HostedAccessibility.activate(ComposeView.sendButtonId, in: window), "control: Send was tapped")
                var sent: OutboxMessage?
                for _ in 0..<100 where sent == nil {
                    sent = try await AppDatabase.rawPool.read { try OutboxMessage.fetchOne($0) }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                let out = try #require(sent, "Send queued the email")
                #expect(EmailFilter.htmlToPlainText(out.body).contains(own), "it quotes the email's own text: \(out.body)")
                #expect(!out.body.contains(Self.inner), "to \(out.toJSON): \(out.body)")
            }
        }
    }

    // MARK: - Gmail

    @Test("On Gmail, an attached email of an email that came with its notification")
    func gmailPushed() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let raw = "From: Sam <sam@example.com>\r\nTo: Ana <ana@example.com>\r\nSubject: Inner\r\n"
            + "Date: Wed, 01 Oct 2025 12:00:00 +0000\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>\(Self.inner)</p>"
        http.register(path: "/messages/g1/attachments/", response: .json(raw: try Self.json(["size": raw.utf8.count, "data": Self.base64(raw)])))
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(name: "inner.eml", attachmentId: "att-inner")))
        let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .gmail,
                                logLabel: "AttachedEmail", session: http.session)
        let (_, pushed) = try await GmailAPI.messageFull(http: authed, id: "g1")
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let opened = try await tap("inner.eml", html: pushed.htmlContent, files: Self.files(pushed), id: "g1", kind: .gmail, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    @Test("On Gmail, an attached email that Gmail gives no attachment id, with or without a name", arguments: ["", "inner.eml"])
    func gmailWithoutAnId(name: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(name: name, attachmentId: nil)))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        let opened = try await tap(name.isEmpty ? "attached-email.eml" : name, html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    /// Three attached emails without an attachment id: two without a name, one with. Of the first two's files, one is in each.
    private static func gmailThreeWithoutAnId(before: String = "") throws -> String {
        try gmailMessage([
            attachedGmail("1", name: "", id: nil, text: "\(before)\(inner)-1", inside: [file("one.pdf", id: "att-one")]),
            attachedGmail("2", name: "", id: nil, text: "\(before)\(inner)-2", inside: [file("two.pdf", id: "att-two")]),
            attachedGmail("3", name: "third.eml", id: nil, text: "\(inner)-3", inside: [])])
    }

    @Test("On Gmail, each of several attached emails without an attachment id opens its own text, without a request",
          arguments: [("attached-email.eml", 0, "1"), ("attached-email.eml", 1, "2"), ("third.eml", 0, "3")])
    func gmailSeveralWithoutAnId(row: String, place: Int, number: String) async throws {
        try await gmailOpensItsOwn(row: row, place: place, number: number)
    }

    @Test("On Gmail, an attached email whose HTML leaves a <div> open keeps its text apart from the next ones",
          arguments: [("attached-email.eml", 0, "1"), ("attached-email.eml", 1, "2"), ("third.eml", 0, "3")])
    func gmailDivLeftOpen(row: String, place: Int, number: String) async throws {
        try await gmailOpensItsOwn(row: row, place: place, number: number, before: "<div>")
    }

    /// A page ignores a closing tag without an opening one, so what stands after it is part of the email's text.
    @Test("On Gmail, an attached email whose HTML has surplus closing tags shows the text after them",
          arguments: [("attached-email.eml", 0, "1"), ("attached-email.eml", 1, "2")])
    func gmailSurplusClosingTags(row: String, place: Int, number: String) async throws {
        try await gmailOpensItsOwn(
            row: row, place: place, number: number, before: "<table><tr><td>START</div></div></div></td></tr></table>")
    }

    /// The other one has a row of its own in the sheet. Its text stands in only where the attached email has none, below its own sender.
    @Test("On Gmail, an attached email that carries another email shows its own text", arguments: OwnText.allCases, [false, true])
    func gmailCarryingAnEmail(own: OwnText, carriedIsPlain: Bool) async throws {
        let carried = Self.attachedGmail(
            "1.1", name: "deeper.eml", id: "att-deeper", text: Self.deeper, inside: [], from: "Bo <bo@example.com>", subject: "Deeper",
            isPlain: carriedIsPlain)
        var attached = Self.attachedGmail("1", name: "inner.eml", id: "att-inner", text: Self.inner, inside: [carried])
        var child = try #require((attached["parts"] as? [[String: Any]])?.first)
        let ownText = own.parts.map { Self.gmailPart($0.type, $0.text, []) }
        child["parts"] = own.parts.first?.text == "\r\n" ? ownText + [carried] : [carried] + ownText
        attached["parts"] = [child]
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage([attached])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let message = try await provider.fetchMessage(id: "g1", folder: "INBOX")
        let (html, files) = try await stored(message)
        let opened = try await tap("inner.eml", html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        guard case .email(let shown) = opened else {
            Issue.record("opened: \(opened)")
            return
        }
        #expect(shown.contains(Self.inner) == own.isShown, "\(shown)")
        #expect(shown.contains(Self.deeper) == !own.isShown, "\(shown)")
        #expect(shown.contains("bo@example.com") == !own.isShown, "\(shown)")
        // The text for search is the plain one, so there an attached email with only HTML counts as one without text.
        if carriedIsPlain, !own.isShown || own == .html {
            let searched = try #require(message.textBody).components(separatedBy: Self.deeper)
            #expect(searched.count == 2 && searched[0].contains("bo@example.com"), "the text for search names its sender too")
        }
    }

    @Test("On Gmail, an attached email whose text comes after an empty text part and a picture shows it")
    func gmailTextAfterABlankOne() async throws {
        var attached = Self.attachedGmail("1", name: "inner.eml", id: "att-inner", text: "", inside: [Self.file("photo.pdf", id: "att-photo")])
        var child = try #require((attached["parts"] as? [[String: Any]])?.first)
        child["parts"] = [Self.gmailPart("PLAIN", "\r\n", []), Self.file("photo.pdf", id: "att-photo"), Self.gmailPart("PLAIN", Self.inner, [])]
        attached["parts"] = [child]
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage([attached])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        let opened = try await tap("inner.eml", html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    /// Its content is the email's own: it is no attachment, and what it carries is attached to the email itself.
    @Test("On Gmail, an email that is itself of the type of an attached one has no row for itself, and one for the email attached to it")
    func gmailEmailOfTheAttachedType() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let content: [String: Any] = [
            "mimeType": "multipart/mixed", "filename": "", "headers": [[String: String]](), "body": ["size": 0],
            "parts": [Self.gmailText(Self.outer, []), Self.attachedGmail("0.1", name: "", id: nil, text: Self.inner, inside: [])]]
        http.register(path: "/messages/g1", response: .json(raw: try Self.json([
            "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
            "payload": ["mimeType": "message/rfc822", "filename": "", "body": ["size": 0],
                        "headers": [["name": "Subject", "value": "Outer"], ["name": "From", "value": "outer@example.com"]],
                        "parts": [content]] as [String: Any]])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        #expect(html.map(EmailFilter.stripEmbeddedEmlSections)?.contains(Self.outer) == true, "\(html ?? "")")
        #expect(files.map(\.filename) == ["attached-email.eml"], "\(files)")
        let opened = try await tap("attached-email.eml", html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    /// Nothing can open it (IOS-BODY-009), and the list says so.
    @Test("On Gmail, a named attached email without an attachment id that came with its notification has a row that ends in the error line")
    func gmailPushedWithoutAnId() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1/attachments/", response: .json(raw: #"{"error":{"code":400,"message":"x"}}"#, statusCode: 400))
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(name: "inner.eml", attachmentId: nil)))
        let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .gmail,
                                logLabel: "AttachedEmail", session: http.session)
        let (_, pushed) = try await GmailAPI.messageFull(http: authed, id: "g1")
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let opened = try await tap("inner.eml", html: pushed.htmlContent, files: Self.files(pushed), id: "g1", kind: .gmail, provider: provider)
        if case .error = opened {} else { Issue.record("opened: \(opened)") }
    }

    @Test("An attached email shows its own text alone, also when the email's own HTML leaves a <div> open or has text outside any element",
          arguments: ["<div>\(outer)", "<html><head></head><body><div>\(outer)</body></html>", outer])
    func openElementInTheCarryingEmail(own: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(
            [Self.attachedGmail("1", name: "inner.eml", id: "att-inner", text: Self.inner, inside: [])], own: own)))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        let opened = try await tap("inner.eml", html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        #expect(opened == .email(Self.inner), "opened: \(opened)")
    }

    private func gmailOpensItsOwn(row: String, place: Int, number: String, before html: String = "") async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailThreeWithoutAnId(before: html)))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        let before = http.recordedCalls().count
        let opened = try await tap(row, at: place, html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        guard case .email(let text) = opened else {
            Issue.record("opened: \(opened)")
            return
        }
        #expect(text.contains("\(Self.inner)-\(number)"), "the row's own email: \(text)")
        for other in ["1", "2", "3"] where other != number { #expect(!text.contains("\(Self.inner)-\(other)"), "\(text)") }
        #expect(http.recordedCalls().count == before)
    }

    @Test("On Gmail, the files of an attached email are listed inside it only if it can be downloaded, and one inside another only then")
    func gmailListsFilesAndEmailsInside() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let picture: [String: Any] = [
            "partId": "9", "mimeType": "image/png", "filename": "", "headers": [[String: String]](),
            "body": ["size": 5, "attachmentId": "att-picture"] as [String: Any]]
        // An attached email in the newer format, which has no row; the one it carries can't be opened, so it has none either.
        let newer: [String: Any] = [
            "partId": "3", "mimeType": "message/global", "filename": "", "headers": [[String: String]](), "body": ["size": 0],
            "parts": [Self.attachedGmail("3.1", name: "unread.eml", id: nil, text: "deep", inside: [])]]
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage([
            newer,
            Self.attachedGmail("1", name: "", id: nil, text: Self.inner, inside: [
                Self.file("one.pdf", id: "att-one"), Self.attachedGmail("1.2", name: "", id: nil, text: "deep", inside: [])]),
            Self.attachedGmail("2", name: "", id: "att-second", text: Self.inner, inside: [
                Self.file("two.pdf", id: "att-two"), picture, Self.attachedGmail("2.3", name: "deep.eml", id: "att-deep", text: "deep", inside: [])])])))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let files = try await provider.fetchMessage(id: "g1", folder: "INBOX").attachments
        let listed = files.map { "\($0.filename) in \($0.parentEmlSection ?? "the email")" }.sorted()
        #expect(listed == [
            "attached-email.eml in the email", "attached-email.eml in the email", "deep.eml in att-second",
            "image in att-second", "one.pdf in the email", "two.pdf in att-second"])
    }

    /// What an email on Gmail carries, with the list of its files that both readers make of it.
    nonisolated enum Carried: CaseIterable {
        case file, emailInside, emailInsideWithoutAnId, withoutAnId, pictures, signed

        var listed: [String] {
            switch self {
            case .file: ["inner.eml in the email", "inside.pdf in att-inner", "own.pdf in the email"]
            case .emailInside: ["deep.pdf in att-deeper", "deeper.eml in att-inner", "inner.eml in the email", "inside.pdf in att-inner"]
            case .emailInsideWithoutAnId: ["deep.pdf in att-inner", "inner.eml in the email"]
            case .withoutAnId: ["inside.pdf in the email"]
            case .pictures: ["image in att-inner", "inner.eml in the email", "logo.png in att-inner", "named@example.com in att-inner", "own.png in the email"]
            case .signed: ["inner.eml in the email", "inside.pdf in att-inner"]
            }
        }
    }

    private static func carried(_ kind: Carried) throws -> [[String: Any]] {
        func email(_ inside: [[String: Any]], id: String? = "att-inner") -> [String: Any] {
            attachedGmail("1", name: id == nil ? "" : "inner.eml", id: id, text: inner, inside: inside)
        }
        func picture(_ name: String, contentId: String?, id: String) -> [String: Any] {
            ["mimeType": "image/png", "filename": name, "body": ["size": 4, "attachmentId": id] as [String: Any],
             "headers": contentId.map { [["name": "Content-ID", "value": "<\($0)>"]] } ?? []]
        }
        let inside = file("inside.pdf", id: "att-inside"), deep = file("deep.pdf", id: "att-deep")
        switch kind {
        case .file: return [email([inside]), file("own.pdf", id: "att-own")]
        case .emailInside:
            return [email([attachedGmail("1.1", name: "deeper.eml", id: "att-deeper", text: deeper, inside: [deep]), inside])]
        case .emailInsideWithoutAnId: return [email([attachedGmail("1.1", name: "", id: nil, text: deeper, inside: [deep])])]
        case .withoutAnId: return [email([inside], id: nil)]
        case .pictures:
            return [email([picture("logo.png", contentId: "logo@example.com", id: "att-logo"),
                           picture("", contentId: "named@example.com", id: "att-named"), picture("", contentId: nil, id: "att-image")]),
                    picture("own.png", contentId: "own@example.com", id: "att-own")]
        case .signed:
            var attached = email([inside])
            let content = try #require(attached["parts"] as? [[String: Any]])
            attached["parts"] = [["mimeType": "multipart/signed", "filename": "", "headers": [[String: String]](), "body": ["size": 0],
                                  "parts": content + [file("smime.p7s", id: "att-signature")]] as [String: Any]]
            return [attached]
        }
    }

    /// An email on Gmail that carries `parts`, read by the app itself or, `pushed`, taken over after its notification.
    private func withGmail<T: Sendable>(
        _ parts: [[String: Any]], pushed: Bool, _ check: @MainActor (String?, [AttachmentInfo], GmailProvider) async throws -> T
    ) async throws -> T {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1/attachments/att-inner", response: .json(raw: try Self.gmailBytesOfTheAttachedEmail()))
        http.register(path: "/messages/g1/attachments/", response: .json(raw: try Self.json(["size": 4, "data": Self.base64("file")])))
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(parts)))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let html: String?, files: [AttachmentInfo]
        if pushed {
            let accountId = "pushed-\(UUID().uuidString)"
            let store = ProviderCredentialStore.shared
            _ = try store.install(accountId: accountId, tokens: .init(
                accessToken: "synthetic-access", refreshToken: "synthetic-refresh", expiresAt: Date().addingTimeInterval(3_600)))
            defer { try? store.remove(accountId: accountId) }
            let (metadata, body) = await AuthedHTTP.$sessionOverride.withValue(http.session) {
                (await GmailNSEClient.fetchSingleMessage(messageId: "g1", accessToken: "", refreshToken: nil, accountId: accountId),
                 await GmailNSEClient.fetchRenderedBody(
                    messageId: "g1", folderPath: "INBOX", accessToken: "", refreshToken: nil, accountId: accountId))
            }
            (html, files) = try await Self.takenOver(
                #require(metadata), #require(body), accountId: accountId, kind: .gmail)
        } else {
            (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        }
        return try await check(html, files, provider)
    }

    @Test("On Gmail, the app and its notification list the same files, each with the attached email it is inside (#2416)",
          arguments: Carried.allCases)
    func gmailListsTheSameFiles(kind: Carried) async throws {
        // Only the app lists an attached email that Gmail gives neither a name nor an attachment id.
        func read(pushed: Bool) async throws -> [AttachmentInfo] {
            try await withGmail(Self.carried(kind), pushed: pushed) { _, files, _ in files.filter { $0.filename != "attached-email.eml" } }
        }
        let own = try await read(pushed: false), pushed = try await read(pushed: true)
        #expect(own.map { "\($0.filename) in \($0.parentEmlSection ?? "the email")" }.sorted() == kind.listed)
        #expect(Self.described(pushed) == Self.described(own), "one list, whoever read the email")
    }

    @Test("On Gmail, the files inside an attached email are listed in its sheet alone, also after a notification (#2416)",
          arguments: [false, true])
    func gmailFilesInsideAreTheAttachedEmailsOwn(pushed: Bool) async throws {
        try await withGmail(Self.carried(.file), pushed: pushed) { html, files, provider in
            try await expectInItsSheetAlone(["inside.pdf"], html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        }
    }

    @Test("On Gmail, Forward takes an attached email along once after a notification, without the files inside beside it (#2416)")
    func gmailForwardAfterANotification() async throws {
        try await withGmail(Self.carried(.file), pushed: true) { html, files, provider in
            try await expectForwardedOnce(["inside.pdf"], html: html, files: files, id: "g1", kind: .gmail, provider: provider)
        }
    }

    /// Forward can't fetch such an email, so its alert names each; the files inside come along by themselves.
    @Test("On Gmail, Forward names each attached email without an attachment id as not carried over and carries the files inside")
    func gmailForwardNamesEach() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        for id in ["att-one", "att-two"] {
            http.register(path: "/messages/g1/attachments/\(id)", response: .json(raw: try Self.json(["size": 4, "data": Self.base64(id)])))
        }
        http.register(path: "/messages/g1/attachments/", response: .json(raw: #"{"error":{"code":400,"message":"x"}}"#, statusCode: 400))
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailThreeWithoutAnId()))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
        try await withScreen(html: html, files: files, id: "g1", kind: .gmail, provider: provider, showing: { email, account in
            AnyView(NavigationStack { ComposeView(replyTo: email, account: account, isForward: true) }
                .environment(NavigationStore()).environment(\.hasTabMailSession, true))
        }) { window, controller in
            _ = await CanaryKit.waitUntil(15) { controller.presentedViewController is UIAlertController }
            let alert = try #require(controller.presentedViewController as? UIAlertController, "Forward says what is missing")
            #expect(alert.title == "Attachments Not Carried Over")
            let message = try #require(alert.message)
            #expect(message.components(separatedBy: "attached-email.eml").count == 3, "both without a name: \(message)")
            #expect(message.contains("third.eml") && !message.contains(".pdf"), "\(message)")
            await withCheckedContinuation { done in controller.dismiss(animated: false) { done.resume() } }
            for name in ["one.pdf", "two.pdf"] {
                let carried = await CanaryKit.waitUntil(5) { HostedAccessibility.labels(in: window).contains { $0.contains(name) } }
                #expect(carried, "\(name) goes along: \(HostedAccessibility.labels(in: window))")
            }
            #expect(!HostedAccessibility.labels(in: window).contains { $0.contains("attached-email.eml") })
        }
    }

    private static func gmailText(_ text: String, _ headers: [[String: String]], isPlain: Bool = false) -> [String: Any] {
        isPlain ? gmailPart("PLAIN", text, headers) : gmailPart("HTML", "<p>\(text)</p>", headers)
    }

    private static func gmailPart(_ type: String, _ text: String, _ headers: [[String: String]]) -> [String: Any] {
        ["mimeType": "text/\(type.lowercased())", "filename": "", "headers": headers,
         "body": ["size": text.utf8.count, "data": base64(text)] as [String: Any]]
    }

    private static func file(_ name: String, id: String) -> [String: Any] {
        ["mimeType": "application/pdf", "filename": name, "headers": [[String: String]](), "body": ["size": 4, "attachmentId": id] as [String: Any]]
    }

    /// An attached email as Gmail answers it: its part holds no text itself, its only child does.
    private static func attachedGmail(_ partId: String, name: String, id: String?, text: String, inside: [[String: Any]],
                                      from: String = "Sam <sam@example.com>", subject: String = "Inner",
                                      isPlain: Bool = false) -> [String: Any] {
        let headers = [["name": "Subject", "value": subject], ["name": "From", "value": from],
                       ["name": "Date", "value": "Wed, 1 Oct 2025 12:00:00 +0000"], ["name": "To", "value": "Ana <ana@example.com>"]]
        var body: [String: Any] = ["size": id == nil ? 0 : 200]
        body["attachmentId"] = id
        let child: [String: Any] = inside.isEmpty ? gmailText(text, headers, isPlain: isPlain) : [
            "mimeType": "multipart/mixed", "filename": "", "headers": headers, "body": ["size": 0], "parts": [gmailText(text, [])] + inside]
        return ["partId": partId, "mimeType": "message/rfc822", "filename": name, "body": body,
                "headers": [["name": "Content-Type", "value": "message/rfc822"]], "parts": [child]]
    }

    private static func gmailMessage(name: String, attachmentId: String?) throws -> String {
        try gmailMessage([attachedGmail("1", name: name, id: attachmentId, text: inner, inside: [])])
    }

    private static func gmailMessage(_ attached: [[String: Any]], own: String = "<p>\(outer)</p>") throws -> String {
        let ownText: [String: Any] = ["mimeType": "text/html", "filename": "", "headers": [[String: String]](),
                                      "body": ["size": own.utf8.count, "data": base64(own)] as [String: Any]]
        return try json([
            "id": "g1", "threadId": "g1", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
            "payload": ["mimeType": "multipart/mixed", "filename": "", "body": ["size": 0],
                        "headers": [["name": "Subject", "value": "Outer"], ["name": "From", "value": "outer@example.com"],
                                    ["name": "Message-ID", "value": "<outer@example.com>"]],
                        "parts": [ownText] + attached] as [String: Any]])
    }

    /// Gmail's answer to a download of an attached email that has `inside.pdf` in it.
    private static func gmailBytesOfTheAttachedEmail() throws -> String {
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n--in\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>\(inner)</p>\r\n"
            + "--in\r\nContent-Type: application/pdf; name=\"inside.pdf\"\r\nContent-Disposition: attachment; filename=\"inside.pdf\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\nUERG\r\n--in--\r\n"
        return try json(["size": raw.utf8.count, "data": base64(raw)])
    }

    @Test("The files inside an attached email read from its bytes are listed in its sheet")
    func filesInsideTheDownloadedEmail() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1/attachments/", response: .json(raw: try Self.gmailBytesOfTheAttachedEmail()))
        http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage(name: "inner.eml", attachmentId: "att-inner")))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let row = AttachmentInfo(filename: "inner.eml", contentType: "message/rfc822", section: "att-inner", size: 200, encoding: nil)
        try await expectFileInSheet("inside.pdf", row: "inner.eml", html: "<p>\(Self.outer)</p>", files: [row], id: "g1", kind: .gmail, provider: provider)
    }

    @Test("The files inside an attached email whose text is stored are listed in its sheet", arguments: [AccountProvider.gmail, .outlook])
    func filesInsideTheStoredEmail(kind: AccountProvider) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let (provider, id, row): (any EmailProvider, String, String)
        if kind == .gmail {
            http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage([Self.attachedGmail(
                "1", name: "inner.eml", id: "att-inner", text: Self.inner, inside: [Self.file("inside.pdf", id: "att-inside")])])))
            (provider, id, row) = (GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session), "g1", "inner.eml")
        } else {
            try Self.registerOutlook(http, type: nil, readable: true, fileInside: "inside.pdf")
            (provider, id, row) = (ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session), "o1", "Inner")
        }
        let (html, files) = try await stored(provider.fetchMessage(id: id, folder: "INBOX"))
        let section = try #require(files.first { $0.parentEmlSection == nil }?.section)
        #expect(html.flatMap { EmailFilter.emlSheetHtml($0, partSection: section) } != nil, "control: its text is stored")
        try await expectFileInSheet("inside.pdf", row: row, html: html, files: files, id: id, kind: kind, provider: provider)
    }

    private func expectFileInSheet(
        _ file: String, row: String, html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider
    ) async throws {
        try await withRows(html: html, files: files, id: id, kind: kind, provider: provider) { window, controller in
            let opened = await Self.press(row, in: window, of: controller)
            #expect(opened.showsTheEmail, "opened: \(opened)")
            let isListed = await CanaryKit.waitUntil(5) { HostedAccessibility.labels(in: window).contains { $0.contains(file) } }
            #expect(isListed, "in the sheet: \(HostedAccessibility.labels(in: window))")
            #expect(Self.elements(file, in: window).count == 1, "once: \(HostedAccessibility.labels(in: window))")
        }
    }

    /// The sheet shows no picture the `.eml` carries, so one its text refers to is listed too.
    @Test("Every file inside an uploaded .eml is listed once in its sheet and opens its own bytes, also one whose place was stored before #2331",
          arguments: [AccountProvider.imap, .gmail, .outlook])
    func everyFileInsideAnUploadedEmail(kind: AccountProvider) async throws {
        let raw = EveryFileEmlFixture.message(text: Self.inner), base64 = Data(raw.utf8).base64EncodedString()
        func check(
            _ id: String, _ provider: any EmailProvider, _ html: String?, _ files: [AttachmentInfo],
            _ bytes: (AttachmentInfo) async throws -> Data
        ) async throws {
            let parent = try #require(files.first { $0.filename == "inner.eml" })
            let inside = files.filter { $0.parentEmlSection != nil }
            #expect(inside.map(\.filename) == EveryFileEmlFixture.names)
            for file in inside { #expect(try await String(decoding: bytes(file), as: UTF8.self) == file.filename) }
            for (place, file) in EveryFileEmlFixture.listedBefore.enumerated() {
                let stored = AttachmentInfo(filename: file.name, contentType: file.type, section: "\(parent.section)|eml-nested|\(place)",
                                            size: 9, encoding: parent.encoding, parentEmlSection: parent.section)
                #expect(try await String(decoding: bytes(stored), as: UTF8.self) == file.name, "stored before")
            }
            try await withRows(html: html, files: files, id: id, kind: kind, provider: provider) { window, controller in
                let opened = await Self.press("inner.eml", in: window, of: controller)
                #expect(opened.showsTheEmail, "opened: \(opened)")
                for name in EveryFileEmlFixture.names { #expect(Self.elements(name, in: window).count == 1, "\(name)") }
            }
        }
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        switch kind {
        case .gmail:
            http.register(path: "/messages/g1/attachments/", response: .json(raw: try Self.json(["size": raw.utf8.count, "data": Self.base64(raw)])))
            http.register(path: "/messages/g1", response: .json(raw: try Self.gmailMessage([
                ["partId": "1", "mimeType": "application/octet-stream", "filename": "inner.eml", "headers": [[String: String]](),
                 "body": ["size": raw.utf8.count, "attachmentId": "att-inner"] as [String: Any]]])))
            let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
            let (html, files) = try await stored(provider.fetchMessage(id: "g1", folder: "INBOX"))
            try await check("g1", provider, html, files) { try await provider.fetchAttachment(messageId: "g1", attachmentId: $0.section) }
        case .outlook:
            let file: [String: Any] = [
                "@odata.type": "#microsoft.graph.fileAttachment", "id": "att1", "name": "inner.eml", "size": raw.utf8.count, "isInline": false,
                "contentType": "application/octet-stream"]
            try Self.registerOutlook(http, attachment: file, answer: Self.json(file.merging(["contentBytes": base64]) { given, _ in given }))
            let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
            let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
            try await check("o1", provider, html, files) { try await provider.fetchAttachment(messageId: "o1", attachmentId: $0.section) }
        default:
            try await withIMAP(
                part: "(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"inner.eml\") NIL NIL \"BASE64\" \(base64.utf8.count) NIL "
                    + "(\"attachment\" (\"filename\" \"inner.eml\")))",
                header: "Content-Type: application/octet-stream; name=\"inner.eml\"\r\nContent-Transfer-Encoding: base64",
                body: base64, bodies: ["2": Data(base64.utf8)]
            ) { html, files, provider in
                try await check("5", provider, html, files) {
                    try await provider.fetchAttachment(messageId: "5", folder: "INBOX", section: $0.section, encoding: $0.encoding)
                }
            }
        }
    }

    // MARK: - Outlook

    @Test("On Outlook, the files of an attached email whose text came on the tap are listed in its sheet")
    func outlookFilesInside() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: nil, readable: false)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        try Self.registerOutlook(http, type: nil, readable: true, fileInside: "inside.pdf")
        try await expectFileInSheet("inside.pdf", row: "Inner", html: html, files: files, id: "o1", kind: .outlook, provider: provider)
    }

    @Test("On Outlook, an attached email of an email that came with its notification, whether its answer names a type or not",
          arguments: [nil, "message/rfc822"])
    func outlookPushed(type: String?) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: type, readable: true)
        let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .graph,
                                logLabel: "AttachedEmail", session: http.session)
        let (_, pushed) = try await GraphAPI.messageFull(http: authed, id: "o1")
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let opened = try await tap("Inner", html: pushed.htmlContent, files: Self.files(pushed), id: "o1", kind: .outlook, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    @Test("On Outlook, an uploaded .eml file of an email that came with its notification opens as an email, or as a file if it isn't one",
          arguments: [true, false])
    func outlookPushedFile(isAnEmail: Bool) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let raw = isAnEmail ? "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n\r\n<p>\(Self.inner)</p>" : "\r\n"
        let file: [String: Any] = [
            "@odata.type": "#microsoft.graph.fileAttachment", "id": "att1", "name": "up.eml", "size": 900, "isInline": false,
            "contentType": "application/octet-stream"]
        let whole = file.merging(["contentBytes": Data(raw.utf8).base64EncodedString()]) { given, _ in given }
        try Self.registerOutlook(http, attachment: file, answer: Self.json(whole))
        let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .graph,
                                logLabel: "AttachedEmail", session: http.session)
        let (_, pushed) = try await GraphAPI.messageFull(http: authed, id: "o1")
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let before = http.recordedCalls().count
        let opened = try await tap("up.eml", html: pushed.htmlContent, files: Self.files(pushed), id: "o1", kind: .outlook, provider: provider)
        if isAnEmail { #expect(opened.showsTheEmail, "opened: \(opened)") } else { #expect(opened == .file, "opened: \(opened)") }
        #expect(http.recordedCalls().count == before + 1, "downloaded once")
    }

    @Test("On Outlook, a link to a file named like an email ends in the error line")
    func outlookLinkNamedLikeAnEmail() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let link: [String: Any] = [
            "@odata.type": "#microsoft.graph.referenceAttachment", "id": "att1", "name": "shared.eml", "size": 900, "isInline": false,
            "contentType": NSNull()]
        try Self.registerOutlook(http, attachment: link, answer: Self.json(link))
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        let opened = try await tap("shared.eml", html: html, files: files, id: "o1", kind: .outlook, provider: provider)
        if case .error = opened {} else { Issue.record("opened: \(opened)") }
    }

    @Test("On Outlook, an attached email whose text couldn't be read with its email")
    func outlookReadFailedBefore() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: nil, readable: false)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        #expect(EmailFilter.parseEmlSectionMetadata(html: html ?? "", filename: "Inner") == nil, "control: nothing is stored for it")
        try Self.registerOutlook(http, type: nil, readable: true)
        let opened = try await tap("Inner", html: html, files: files, id: "o1", kind: .outlook, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    @Test("On Outlook, a refusal on the tap is named in the list, and another tap opens the attached email")
    func outlookRefusesOnce() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: nil, readable: false)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        let (refused, again) = try await withRows(html: html, files: files, id: "o1", kind: .outlook, provider: provider) { window, controller in
            let refused = await Self.press("Inner", in: window, of: controller)
            #expect(!PreviewFreezeGate.shared.isFrozen, "nothing opened, so nothing stays frozen")
            try Self.registerOutlook(http, type: nil, readable: true)
            // The line of the refusal is gone once the second tap starts.
            for row in Self.elements("Inner", in: window).prefix(1) { _ = row.accessibilityActivate() }
            _ = await CanaryKit.waitUntil(10) { controller.presentedViewController != nil }
            return (refused, controller.presentedViewController != nil && Self.error(in: window) == nil)
        }
        if case .error = refused {} else { Issue.record("the refusal is named: \(refused)") }
        #expect(again, "the second tap opens it")
    }

    nonisolated enum AfterAMove: CaseIterable { case file, calendarFile, attachedEmail, filesOfAnAttachedEmail, uploadedEmail, fromTheNotification }

    /// A move gives an Outlook email's files new ids; the stored list keeps the old ones.
    @Test("On Outlook, a tap on any kind of file opens it after the email was moved", arguments: AfterAMove.allCases)
    func outlookAfterAMove(kind: AfterAMove) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        func register(_ name: String, _ type: String?, _ text: String) throws {
            let file: [String: Any] = [
                "@odata.type": "#microsoft.graph.fileAttachment", "id": "att1", "name": name, "size": text.utf8.count, "isInline": false,
                "contentType": type ?? NSNull()]
            try Self.registerOutlook(http, attachment: file, answer: Self.json(
                file.merging(["contentBytes": Data(text.utf8).base64EncodedString()]) { given, _ in given }))
        }
        switch kind {
        case .file: try register("report.txt", "text/plain", "Report")
        case .fromTheNotification: try register("report.txt", nil, "Report")
        case .calendarFile:
            try register("answer.ics", "text/calendar", "BEGIN:VCALENDAR\r\nMETHOD:REPLY\r\nBEGIN:VEVENT\r\nUID:u1\r\n"
                + "DTSTART:20251002T100000Z\r\nSUMMARY:Lunch\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
        case .attachedEmail: try Self.registerOutlook(http, type: nil, readable: false)
        case .filesOfAnAttachedEmail: try Self.registerOutlook(http, type: nil, readable: true, fileInside: "inside.pdf")
        case .uploadedEmail: try register("inner.eml", "application/octet-stream", EveryFileEmlFixture.message(text: Self.inner))
        }
        var (html, listed) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        if kind == .fromTheNotification {
            let authed = AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" }, retry: .graph,
                                    logLabel: "AttachedEmail", session: http.session)
            let (_, pushed) = try await GraphAPI.messageFull(http: authed, id: "o1")
            (html, listed) = (pushed.htmlContent, Self.files(pushed))
            #expect(listed.map(\.contentType) == [""], "control: the notification names no type")
        }
        if kind == .attachedEmail { try Self.registerOutlook(http, type: nil, readable: true) }
        func old(_ section: String) -> String { section.replacingOccurrences(of: "att1", with: "old1") }
        let files = listed.map {
            AttachmentInfo(filename: $0.filename, contentType: $0.contentType, section: old($0.section), size: $0.size, encoding: $0.encoding,
                           parentEmlSection: $0.parentEmlSection.map(old), filesListedOnOpen: $0.filesListedOnOpen == true)
        }
        #expect(!files.isEmpty && files.allSatisfy { $0.section.contains("old1") }, "control: the list is the one from before the move")
        http.register(path: "/messages/o1/attachments/old1", response: .graphNotFound())
        let row = try #require(files.first).filename
        try await withRows(html: html.map(old), files: files, id: "o1", kind: .outlook, provider: provider) { window, controller in
            switch kind {
            case .file, .fromTheNotification: #expect(await Self.press(row, in: window, of: controller) == .file)
            case .calendarFile:
                for row in Self.elements(row, in: window).prefix(1) { _ = row.accessibilityActivate() }
                let isRead = await CanaryKit.waitUntil(10) { HostedAccessibility.labels(in: window).contains("No new event to add.") }
                #expect(isRead, "\(HostedAccessibility.labels(in: window))")
            case .attachedEmail: #expect(await Self.press(row, in: window, of: controller).showsTheEmail)
            case .filesOfAnAttachedEmail:
                #expect(await Self.press(row, in: window, of: controller).showsTheEmail)
                let isListed = await CanaryKit.waitUntil(5) { HostedAccessibility.labels(in: window).contains { $0.contains("inside.pdf") } }
                #expect(isListed, "in the sheet: \(HostedAccessibility.labels(in: window))")
            case .uploadedEmail:
                #expect(await Self.press(row, in: window, of: controller).showsTheEmail)
                for name in EveryFileEmlFixture.names { #expect(Self.elements(name, in: window).count == 1, "\(name)") }
            }
        }
    }

    /// Its rows answer only to a touch, so `OutlookFileAfterMoveTests` asks for the files as the sheet does.
    @Test("The sheet of an attached email gets the email's whole file list")
    func sheetGetsTheEmailsFiles() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../TabMail/Views/Message/AttachmentListView.swift").standardizedFileURL, encoding: .utf8)
        #expect(source.contains("parentMessage: message,\n                emailFiles: attachments\n"))
    }

    @Test("On Outlook, an attached email with a slash in its name opens")
    func outlookSlashInName() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, name: "Q3/Q4", type: nil, readable: false)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        try Self.registerOutlook(http, name: "Q3/Q4", type: nil, readable: true)
        let row = AttachmentFilename.displayLabel("Q3/Q4")
        let opened = try await tap(row, html: html, files: files, id: "o1", kind: .outlook, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
    }

    @Test("An attached email whose text is stored opens without a request")
    func storedTextNeedsNoRequest() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: nil, readable: true)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        let before = http.recordedCalls().count
        let opened = try await tap("Inner", html: html, files: files, id: "o1", kind: .outlook, provider: provider)
        #expect(opened.showsTheEmail, "opened: \(opened)")
        #expect(http.recordedCalls().count == before)
    }

    @Test("An attached email that finishes downloading after its list left the screen opens nothing and freezes nothing")
    func listLeftBeforeTheDownloadEnded() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        try Self.registerOutlook(http, type: nil, readable: false)
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let (html, files) = try await stored(provider.fetchMessage(id: "o1", folder: "INBOX"))
        let release = DispatchSemaphore(value: 0)
        try Self.registerOutlook(http, type: nil, readable: true, held: release)
        // The file's own request, then the held one.
        try await expectNothingOpensAfterLeaving(
            row: "Inner", html: html, files: files, id: "o1", kind: .outlook, provider: provider,
            http: http, requests: 2, release: release)
    }

    @Test("Nor does one that is downloaded as a file")
    func listLeftBeforeTheFileArrived() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>\(Self.inner)</p>"
        let answer = try Self.json(["size": raw.utf8.count, "data": Self.base64(raw)])
        let release = DispatchSemaphore(value: 0)
        http.register(path: "/messages/g1/attachments/", response: .parked {
            _ = release.wait(timeout: .now() + 20)
            return .json(raw: answer)
        })
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let row = AttachmentInfo(filename: "inner.eml", contentType: "message/rfc822", section: "att-inner", size: 200, encoding: nil)
        try await expectNothingOpensAfterLeaving(
            row: "inner.eml", html: "<p>\(Self.outer)</p>", files: [row], id: "g1", kind: .gmail, provider: provider,
            http: http, requests: 1, release: release)
    }

    /// Taps `row`, leaves the screen once `requests` requests are out, and lets the held one answer then.
    private func expectNothingOpensAfterLeaving(
        row name: String, html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider,
        http: FakeHTTP.Scenario, requests: Int, release: DispatchSemaphore
    ) async throws {
        let before = http.recordedCalls().count
        try await withRows(html: html, files: files, id: id, kind: kind, provider: provider) { window, controller in
            _ = await CanaryKit.waitUntil(3) { !Self.elements(name, in: window).isEmpty }
            let row = try #require(Self.elements(name, in: window).first)
            #expect(row.accessibilityActivate())
            let asked = await CanaryKit.waitUntil(10) { http.recordedCalls().count >= before + requests }
            #expect(asked, "control: the download is under way")
            let next = UIViewController()
            window.rootViewController = next
            try await Task.sleep(for: .milliseconds(300))
            release.signal()
            try await Task.sleep(for: .seconds(1))
            #expect(controller.presentedViewController == nil && next.presentedViewController == nil)
            #expect(!PreviewFreezeGate.shared.isFrozen)
        }
    }

    private static func item(name: String, type: String?) -> [String: Any] {
        ["@odata.type": "#microsoft.graph.itemAttachment", "id": "att1", "name": name,
         "size": 900, "isInline": false, "contentType": type ?? NSNull()]
    }

    private static func expandedItem(name: String, type: String?, fileInside: String?) throws -> String {
        var expanded = item(name: name, type: type)
        let inside: [[String: Any]] = fileInside.map { [["id": "in1", "name": $0, "contentType": "application/pdf", "size": 3, "isInline": false]] } ?? []
        expanded["item"] = ["subject": "Inner", "from": ["emailAddress": ["name": "Sam", "address": "sam@example.com"]],
                            "receivedDateTime": "2025-10-01T12:00:00Z",
                            "toRecipients": [["emailAddress": ["name": "Ana", "address": "ana@example.com"]]],
                            "body": ["contentType": "html", "content": "<p>\(inner)</p>"], "hasAttachments": !inside.isEmpty,
                            "attachments": inside] as [String: Any]
        return try json(expanded)
    }

    /// `readable`: whether Outlook answers the request for the attached email's own text; `held`: only once it is signalled.
    private static func registerOutlook(
        _ http: FakeHTTP.Scenario, name: String = "Inner", type: String?, readable: Bool, held: DispatchSemaphore? = nil,
        fileInside: String? = nil
    ) throws {
        http.reset()  // of two answers for one address the first registered counts
        let attached = item(name: name, type: type)
        let expanded = try expandedItem(name: name, type: type, fileInside: fileInside)
        http.register(path: "/messages/o1/attachments/att1?", response: readable ? .parked {
                _ = held?.wait(timeout: .now() + 20)
                return .json(raw: expanded)
            }
            : .json(raw: #"{"error":{"code":"ErrorInternalServerError","message":"x"}}"#, statusCode: 400))
        try registerOutlook(http, attachment: attached, answer: json(attached))
    }

    /// The email with one attachment: `attachment` as its list names it, `answer` as the attachment's own address gives it.
    private static func registerOutlook(_ http: FakeHTTP.Scenario, attachment attached: [String: Any], answer: String) throws {
        http.register(path: "/messages/o1/attachments/att1", response: .json(raw: answer))
        http.register(path: "/messages/o1/attachments?", response: .json(raw: try json(["value": [attached]])))
        http.register(path: "/messages/o1?", response: .json(raw: try json([
            "id": "o1", "subject": "Outer", "from": ["emailAddress": ["name": "Outer", "address": "outer@example.com"]],
            "toRecipients": [["emailAddress": ["address": "ana@example.com"]]], "receivedDateTime": "2025-10-02T01:50:00Z",
            "isRead": true, "hasAttachments": true, "parentFolderId": "inbox-id",
            "body": ["contentType": "html", "content": "<p>\(outer)</p>"]])))
    }

    // MARK: - The tap

    /// Shows the attachment rows of an email with `html` and `files`, presses the one named `row`, and waits for what opens.
    private func tap(
        _ row: String, at place: Int = 0, html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider
    ) async throws -> Opened {
        try await withRows(html: html, files: files, id: id, kind: kind, provider: provider) { window, controller in
            await Self.press(row, at: place, in: window, of: controller)
        }
    }

    private func withRows<T: Sendable>(
        html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider,
        _ body: @MainActor (UIWindow, UIViewController) async throws -> T
    ) async throws -> T {
        try await withScreen(html: html, files: files, id: id, kind: kind, provider: provider, showing: { email, _ in
            AnyView(AttachmentListView(message: email, attachments: files, bodyHtml: html))
        }, body)
    }

    /// Stores an email with `html` and `files` and shows a screen of it.
    func withScreen<T: Sendable>(
        html: String?, files: [AttachmentInfo], id: String, kind: AccountProvider, provider: any EmailProvider,
        showing screen: @MainActor (MessageHeader, Account) -> AnyView,
        _ body: @MainActor (UIWindow, UIViewController) async throws -> T
    ) async throws -> T {
        let accountId = "attached-\(UUID().uuidString)"
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: kind, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: id, subject: "Outer", from: "Outer", fromAddress: "outer@example.com", to: "ana@example.com",
            date: Date(), snippet: "", folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "outer@example.com"
        header.headerComplete = true
        header.bodyComplete = true
        let email = header
        var text = MessageBody(contentKey: ContentKey(rawValue: email.id), htmlContent: html)
        text.attachmentsJSON = String(decoding: try JSONEncoder().encode(files), as: UTF8.self)
        let storedText = text
        try await pool.write { db in
            try email.insert(db)
            try storedText.insert(db)
        }
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let controller = UIHostingController(rootView: screen(email, account))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let result = try await HostedAccessibility.withAutomation { try await body(window, controller) }
        if controller.presentedViewController != nil {
            await withCheckedContinuation { done in controller.dismiss(animated: false) { done.resume() } }
        }
        window.isHidden = true
        window.rootViewController = nil
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        return result
    }

    private static func press(_ row: String, at place: Int = 0, in window: UIWindow, of controller: UIViewController) async -> Opened {
        _ = await CanaryKit.waitUntil(3) { elements(row, in: window).count > place }
        let rows = elements(row, in: window)
        guard rows.count > place else { return .noRow(HostedAccessibility.labels(in: window)) }
        guard rows[place].accessibilityActivate() else { return .nothing }
        _ = await CanaryKit.waitUntil(10) { controller.presentedViewController != nil || error(in: window) != nil }
        if let error = error(in: window) { return .error(error) }
        guard let presented = controller.presentedViewController else { return .nothing }
        if presented is QLPreviewController { return .file }
        _ = await CanaryKit.waitUntil(5) { webView(in: presented.view) != nil }
        guard let web = webView(in: presented.view) else { return .nothing }
        _ = await CanaryKit.waitForInitialLoad(web)
        var text = ""
        for _ in 0..<20 where !text.contains(inner) {
            text = await CanaryKit.eval(web, "document.body.innerText")
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .email(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func elements(_ row: String, in window: UIWindow) -> [NSObject] {
        HostedAccessibility.spokenElements(under: window).filter { $0.accessibilityLabel?.hasPrefix(row) == true }
    }

    private static func error(in window: UIWindow) -> String? {
        HostedAccessibility.labels(in: window).first { $0.hasPrefix("Download failed") || $0 == AttachmentListView.fileNotThereMessage }
    }

    private static func webView(in view: UIView) -> WKWebView? {
        (view as? WKWebView) ?? view.subviews.lazy.compactMap { webView(in: $0) }.first
    }

    // MARK: - What is stored

    /// The email as the app stores it after its own read.
    private func stored(_ info: FullMessageInfo) async throws -> (html: String?, files: [AttachmentInfo]) {
        let (body, _, _) = await BodyFetchProcessor.renderBody(headerId: "attached-\(UUID().uuidString)", fullMessage: info)
        let files = try body.attachmentsJSON.map { try JSONDecoder().decode([AttachmentInfo].self, from: Data($0.utf8)) } ?? []
        return (body.htmlContent, files)
    }

    /// The files the notification's reader found, as the app stores them.
    private static func files(_ body: RenderedBody) -> [AttachmentInfo] {
        body.attachments.map(AttachmentInfo.init)
    }

    private static func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
}
