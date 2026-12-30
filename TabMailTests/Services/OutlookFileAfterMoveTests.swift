/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Outlook gives an email a new id with every move, and each of its files too: a file's old id is not found under the
/// email's new one. A file of an email that is already on the device opens after a move all the same.
@Suite("Files of a moved Outlook email", .serialized, .processGlobalState)
@MainActor
struct OutlookFileAfterMoveTests {
    nonisolated fileprivate static let inbox = "graph-inbox", archive = "graph-archive"
    nonisolated fileprivate static let rfc = "files-after-move@example.com"

    enum Kind: String, CaseIterable, Sendable {
        case file, secondOfTheSameName, inAnAttachedEmail, inAnUploadedEmail
        /// The uploaded email's own files aren't in the email's list: they were read from its bytes when it was opened.
        case inAnUploadedEmailReadOnATap
        /// A picture inside the email that its text doesn't show is listed as a file.
        case pictureNotInTheText
    }

    @Test("A file opens after the email was moved here", arguments: Kind.allCases)
    func opensAfterAMove(kind: Kind) async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            try await Self.expectOpens(kind, in: Self.archive, pool: pool, outlook: outlook)
        }
    }

    @Test("A file opens after the move was undone")
    func opensAfterAnUndo() async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            try await Self.move(try await Self.stored(pool), to: Self.inbox, pool: pool)
            try await Self.expectOpens(.file, in: Self.inbox, pool: pool, outlook: outlook)
        }
    }

    @Test("An attached email and the list of its files open after the email was moved")
    func attachedEmailOpensAfterAMove() async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            let moved = try await Self.stored(pool)
            let attached = try #require(try await Self.files(of: moved, pool).first { $0.filename == "Attached" })
            let files = try await Self.files(of: moved, pool)
            let names = try await AccountManager.shared.fetchAttachedEmailAttachments(
                for: moved, section: attached.section, among: files).map(\.filename)
            #expect(names == ["inner.pdf"])
            let opened = try await AccountManager.shared.fetchAttachedEmail(
                for: moved, section: attached.section, among: files, encoding: nil)
            guard case .marker = opened else { Issue.record("the attached email came without its text"); return }
        }
    }

    @Test("All files at once open after the email was moved, each with its own text")
    func allAtOnceAfterAMove() async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            let moved = try await Self.stored(pool), files = try await Self.files(of: moved, pool)
            let sections = files.filter { $0.contentType == "application/pdf" }.map(\.section)
            let reads = sections.map { section in
                Task { try await AccountManager.shared.fetchAttachment(for: moved, section: section, among: files, encoding: nil) }
            }
            var texts: [String] = []
            for read in reads { texts.append(String(decoding: try await read.value, as: UTF8.self)) }
            #expect(texts == ["first", "other"])
        }
    }

    @Test("A picture in the text comes back after a move, also when its copy on the device was removed")
    func pictureAfterAMove() async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            let moved = try await Self.stored(pool), key = ContentKey(rawValue: moved.id)
            _ = await BodyAssetMaintenance.dropMessage(contentKey: key, inlineCount: 1)
            #expect(try await pool.read { try MessageBody.fetchOne($0, key: key) } == nil, "control: the stored text goes with it")
            try await AccountManager.shared.fetchBody(for: moved)
            let body = try #require(try await pool.read { try MessageBody.fetchOne($0, key: key) })
            Self.expectShowsThePicture(body)
        }
    }

    // MARK: - A file that can't be told

    @Test("When the email's list has changed so that the file can't be told, none is opened")
    func changedListOpensNothing() async throws {
        try await withEmail { email, pool, outlook in
            try await Self.move(email, to: Self.archive, pool: pool)
            outlook.files.withLock { files in files.removeAll { $0.text == "first" } }
            let asked = try await Self.expectNotThere(for: .secondOfTheSameName, pool: pool, outlook: outlook)
            #expect(asked.first == "bytes ?" && asked.contains("list"), "\(asked)")
            #expect(!asked.contains("bytes 3"), "the one left isn't asked for")
        }
    }

    @Test("A file is the one of the same name, type, size and place; one whose number changed is none")
    func theSameFile() {
        func file(_ section: String, _ name: String = "a.pdf", type: String = "application/pdf", size: Int = 5, of parent: String? = nil) -> AttachmentInfo {
            AttachmentInfo(filename: name, contentType: type, section: section, size: size, encoding: nil, parentEmlSection: parent)
        }
        let before = [file("1"), file("2", "b.pdf"), file("3", type: "text/plain"), file("4", size: 6), file("5"), file("4|eml-nested|0", of: "4")]
        // Listed in another order, so that only what a file is can tell it; the two alike keep their own order.
        let now = [file("n4", size: 6), file("n3", type: "text/plain"), file("n2", "b.pdf"), file("n1"), file("n5"), file("n4|eml-nested|0", of: "n4")]
        for (old, new) in ["1": "n1", "2": "n2", "3": "n3", "4": "n4", "5": "n5", "4|eml-nested|0": "n4|eml-nested|0", "4|eml-nested|7": "n4|eml-nested|7"] {
            #expect(AccountManager.section(ofFileAt: old, in: before, now: now) == new)
        }
        #expect(AccountManager.section(ofFileAt: "5", in: before, now: now + [file("n6")]) == nil)
        #expect(AccountManager.section(ofFileAt: "5", in: before, now: [file("n1")]) == nil)
        #expect(AccountManager.section(ofFileAt: "9", in: before, now: now) == nil)
        #expect(AccountManager.section(ofFileAt: "9|eml-nested|0", in: before, now: now) == nil)
        // A file inside another one isn't a file of the email, whichever list has it.
        #expect(AccountManager.section(ofFileAt: "1", in: [file("1")], now: [file("n4|eml-nested|0", of: "n4"), file("n1")]) == "n1")
        // The files of a signed email are its own; the signed file itself isn't listed.
        let signed = [file("7|eml-nested|0"), file("7|eml-nested|1", "b.pdf")], signedNow = [file("n7|eml-nested|0"), file("n7|eml-nested|1", "b.pdf")]
        #expect(AccountManager.section(ofFileAt: "7|eml-nested|1", in: signed, now: signedNow) == "n7|eml-nested|1")
        // A type nobody named.
        #expect(AccountManager.section(ofFileAt: "1", in: [file("1", type: "")], now: [file("n1", type: "application/octet-stream")]) == "n1")
        #expect(AccountManager.section(ofFileAt: "1", in: [file("1", type: "")], now: [file("n1")]) == nil)
    }

    @Test("An email that is gone is looked for once more, then the server's answer stands")
    func goneEmail() async throws {
        try await withEmail { email, pool, outlook in
            outlook.server.state.value.withLock { $0.messagesByProviderId.removeAll() }
            let asked = try await Self.expectNotThere(for: .file, pool: pool, outlook: outlook)
            #expect(asked == ["bytes ?"], "the email isn't there, so its files aren't listed")
        }
    }

    @Test("A file that is still listed as it was isn't asked for twice")
    func sameSectionIsNotAskedForTwice() async throws {
        try await withEmail { email, pool, outlook in
            outlook.refusal.withLock { $0 = 404 }
            let asked = try await Self.expectNotThere(for: .file, pool: pool, outlook: outlook)
            #expect(asked.filter { $0 == "bytes 1" }.count == 1)
            #expect(asked.contains("list"), "control: the list was read again")
        }
    }

    @Test("After another refusal the email isn't read again")
    func anotherRefusalStands() async throws {
        try await withEmail { email, pool, outlook in
            outlook.refusal.withLock { $0 = 403 }
            outlook.asked.withLock { $0 = [] }
            let files = try await Self.files(of: email, pool), file = try #require(files.first { $0.filename == "report.pdf" })
            await #expect(throws: (any Error).self) {
                try await AccountManager.shared.fetchAttachment(for: email, section: file.section, among: files, encoding: nil)
            }
            #expect(outlook.asked.withLock { $0 } == ["bytes 1"])
        }
    }

    @Test("The error line for a file that isn't there says so in plain words")
    func errorLine() {
        let gone: [any Error] = [ProviderError.messageNotFound, ProviderError.networkError(underlying: HTTPError.networkError(statusCode: 404))]
        for error in gone { #expect(AttachmentListView.downloadFailure(error) == AttachmentListView.fileNotThereMessage) }
        let refused = AttachmentListView.downloadFailure(ProviderError.networkError(underlying: HTTPError.networkError(statusCode: 403)))
        #expect(refused.hasPrefix("Download failed: "))
        #expect(AttachmentListView.downloadFailure(ProviderError.notConnected) != AttachmentListView.fileNotThereMessage)
    }

    /// Asks for the file as a tap does, expects "not there", and returns what the server was asked for.
    private static func expectNotThere(for kind: Kind, pool: DatabasePool, outlook: Outlook) async throws -> [String] {
        let email = try await stored(pool), files = try await files(of: email, pool)
        let named = files.filter { $0.filename == "report.pdf" }
        let file = try #require(kind == .secondOfTheSameName ? named.last : named.first)
        outlook.asked.withLock { $0 = [] }
        do {
            let data = try await AccountManager.shared.fetchAttachment(for: email, section: file.section, among: files, encoding: nil)
            Issue.record("opened: \(String(decoding: data, as: UTF8.self))")
        } catch {
            #expect(ProviderMemberAbsence.isAuthoritative(error), "\(error)")
        }
        return outlook.asked.withLock { $0 }
    }

    // MARK: - The email

    /// An email with files in the Inbox, read and stored by the app's own reader.
    private func withEmail(
        _ body: @MainActor (MessageHeader, DatabasePool, Outlook) async throws -> Void
    ) async throws {
        let accountId = "outlook-files-\(UUID().uuidString)"
        let outlook = Outlook()
        defer { outlook.server.close() }
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        // The destination isn't stored as a folder: a move then ends without a sync, which would read the email anew.
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: Self.inbox, role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "graph-1", subject: "Files", from: "Sam", fromAddress: "sam@example.com", to: "user@example.com",
            date: Date(), snippet: "", folderId: MessageIdentity.folderId(accountId: accountId, folderPath: Self.inbox),
            accountId: accountId, folderPath: Self.inbox, isInInbox: true)
        header.rfc822MessageId = Self.rfc
        header.headerComplete = true
        let email = header
        try await pool.write { try email.insert($0) }
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: outlook.server.provider())
        do {
            try await AccountManager.shared.fetchBody(for: email)
            for kind in Kind.allCases { try await Self.expectOpens(kind, in: Self.inbox, pool: pool, outlook: outlook) }
            Self.expectShowsThePicture(try #require(try await pool.read { try MessageBody.fetchOne($0, key: ContentKey(rawValue: email.id)) }))
            try await body(email, pool, outlook)
        } catch {
            await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
            throw error
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
    }

    private static func stored(_ pool: DatabasePool) async throws -> MessageHeader {
        let all = try await pool.read { try MessageHeader.fetchAll($0) }
        #expect(all.count == 1)
        return try #require(all.first)
    }

    private static func files(of email: MessageHeader, _ pool: DatabasePool) async throws -> [AttachmentInfo] {
        let body = try await pool.read { try MessageBody.fetchOne($0, key: ContentKey(rawValue: email.id)) }
        return try #require(body, "the stored email went away with the move").attachments
    }

    private static func move(_ email: MessageHeader, to folder: String, pool: DatabasePool) async throws {
        await AccountManager.shared.move([email], to: folder)
        for _ in 0..<300 {
            let isEmpty = try await pool.read { try PendingOperation.fetchCount($0) == 0 }
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() {
                if isEmpty { break }
                await AccountManager.shared.drainPendingQueue()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await stored(pool).messageId != email.messageId, "the email kept its id, so nothing was tried")
    }

    /// What a tap on the file asks for, from the stored email as it is now.
    private static func expectOpens(
        _ kind: Kind, in folder: String, pool: DatabasePool, outlook: Outlook
    ) async throws {
        let email = try await stored(pool)
        #expect(outlook.server.snapshots(rfc822MessageId: rfc).map(\.folderId) == [folder])
        #expect(outlook.server.snapshots(rfc822MessageId: rfc).map(\.providerMessageId) == [email.messageId])
        var files = try await files(of: email, pool)
        let whole = files
        // What the screen lists for the email itself, without the files inside another one.
        let listed = files.filter { $0.parentEmlSection == nil }
        #expect(!listed.contains { $0.filename == "picture.png" }, "the text shows the picture")
        let file: AttachmentInfo
        switch kind {
        case .file: file = try #require(files.first { $0.filename == "report.pdf" })
        case .secondOfTheSameName: file = try #require(files.last { $0.filename == "report.pdf" })
        case .pictureNotInTheText: file = try #require(files.first { $0.filename == "scan.png" })
        case .inAnUploadedEmail: file = try #require(files.first { $0.filename == "notes.txt" })
        case .inAnUploadedEmailReadOnATap:
            let uploaded = try #require(listed.first { $0.filename == "uploaded.eml" })
            let opened = try await AccountManager.shared.fetchAttachedEmail(for: email, section: uploaded.section, among: listed, encoding: nil)
            guard case .bytes(let bytes) = opened else { Issue.record("the uploaded email came without its bytes"); return }
            let inside = try #require(EmlParsing.parse(rawBytes: bytes))
            file = try #require(AttachmentInfo.files(of: inside, section: uploaded.section, encoding: nil).first)
        case .inAnAttachedEmail:
            let attached = try #require(files.first { $0.filename == "Attached" })
            files = try await AccountManager.shared.fetchAttachedEmailAttachments(for: email, section: attached.section, among: files)
            file = try #require(files.first)
        }
        // A file inside another email is asked for by that email's sheet, which has the whole list.
        let sheet = EmlAttachmentPreview(
            html: "", filename: "", parentMessage: email, emailFiles: kind == .inAnUploadedEmailReadOnATap ? listed : whole) {}
        let data = switch kind {
        case .inAnAttachedEmail, .inAnUploadedEmail, .inAnUploadedEmailReadOnATap: try await sheet.fetchFile(file)
        default: try await AccountManager.shared.fetchAttachment(
            for: email, section: file.section, among: listed, encoding: file.encoding)
        }
        let expected = switch kind {
        case .file: "first"
        case .secondOfTheSameName: "other"
        case .inAnAttachedEmail: "inner"
        case .pictureNotInTheText: "a scan"
        case .inAnUploadedEmail, .inAnUploadedEmailReadOnATap: "Some notes"
        }
        #expect(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == expected)
    }

    private static func expectShowsThePicture(_ body: MessageBody) {
        let html = body.htmlContent ?? ""
        #expect(html.contains("src=\"\(BodyAssetConfig.urlScheme)://") && !html.contains("cid:"), "the text shows the picture: \(html)")
    }

    // MARK: - Outlook

    private struct File: Sendable {
        let number: Int
        let name: String
        let type: String
        let text: String
    }

    /// Outlook with one email. Each file's id begins with the email's current id; another id is not found.
    private final class Outlook: Sendable {
        let server = StatefulExchangeActionServer(messages: [
            .init(rfc822MessageId: OutlookFileAfterMoveTests.rfc, providerMessageId: "graph-1", folderId: OutlookFileAfterMoveTests.inbox, hasAttachments: true),
        ])
        let files = Mutex<[File]>([])
        /// The status every request for a file's bytes ends in; nil = it is answered.
        let refusal = Mutex<Int?>(nil)
        /// "list", or "bytes" and the file's number ("?" = an id that isn't there), in order.
        let asked = Mutex<[String]>([])

        init() {
            let uploaded = [
                "From: Ana <ana@example.com>", "To: user@example.com", "Subject: Uploaded", "Date: Wed, 1 Oct 2025 12:00:00 +0000",
                "MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=b", "", "--b", "Content-Type: text/plain", "", "Hello",
                "--b", "Content-Type: text/plain; name=\"notes.txt\"", "Content-Disposition: attachment; filename=\"notes.txt\"", "",
                "Some notes", "--b--", "",
            ].joined(separator: "\r\n")
            files.withLock {
                $0 = [
                    File(number: 1, name: "report.pdf", type: "application/pdf", text: "first"),
                    File(number: 2, name: "picture.png", type: "image/png", text: "a picture"),
                    File(number: 3, name: "report.pdf", type: "application/pdf", text: "other"),
                    File(number: 4, name: "uploaded.eml", type: "application/octet-stream", text: uploaded),
                    File(number: 5, name: "Attached", type: "", text: ""),
                    File(number: 6, name: "scan.png", type: "image/png", text: "a scan"),
                ]
            }
            server.state.value.withLock { $0.messagesByProviderId["graph-1"]?.htmlBody = "<p>Files</p><img src=\"cid:picture@example.com\">" }
            server.http.register(path: "/attachments") { [unowned self] in answer($0) }
        }

        private func answer(_ request: FakeHTTP.Request) -> FakeHTTP.CannedResponse {
            // Split before decoding: an email's id can hold a slash.
            let path = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            let parts = path.split(separator: "/").map { String($0).removingPercentEncoding ?? "" }
            guard let messages = parts.firstIndex(of: "messages"), parts.count > messages + 2 else { return .status(404) }
            let email = parts[messages + 1], files = files.withLock { $0 }
            guard server.state.value.withLock({ $0.messagesByProviderId[email] != nil }) else {
                asked.withLock { $0.append(parts.count > messages + 3 ? "bytes ?" : "list") }
                return .graphNotFound()
            }
            guard parts.count > messages + 3 else {
                asked.withLock { $0.append("list") }
                return Self.json(["value": files.map { row($0, of: email) }])
            }
            let file = files.first { parts[messages + 3] == "\(email)-file\($0.number)" }
            asked.withLock { $0.append("bytes \(file.map { String($0.number) } ?? "?")") }
            guard let file else { return .graphNotFound() }
            if let status = refusal.withLock({ $0 }) { return status == 404 ? .graphNotFound() : .status(status) }
            var one = row(file, of: email)
            if file.name != "Attached" {
                one["contentBytes"] = Data(file.text.utf8).base64EncodedString()
                if file.type == "image/png" { one["contentId"] = file.name.replacingOccurrences(of: ".png", with: "@example.com") }
            } else if request.url.query?.contains("expand") == true {
                one["item"] = [
                    "subject": "Attached", "from": ["emailAddress": ["name": "Ana", "address": "ana@example.com"]],
                    "body": ["contentType": "html", "content": "<p>Inner words</p>"], "hasAttachments": true,
                    "attachments": [["id": "\(email)-inner", "name": "inner.pdf", "contentType": "application/pdf", "size": 5,
                                     "isInline": false, "contentBytes": Data("inner".utf8).base64EncodedString()]],
                ] as [String: Any]
            }
            return Self.json(one)
        }

        private func row(_ file: File, of email: String) -> [String: Any] {
            guard file.name != "Attached" else {
                return ["@odata.type": "#microsoft.graph.itemAttachment", "id": "\(email)-file\(file.number)", "name": file.name,
                        "size": 900, "isInline": false]
            }
            return ["@odata.type": "#microsoft.graph.fileAttachment", "id": "\(email)-file\(file.number)", "name": file.name,
                    "contentType": file.type, "size": file.text.utf8.count, "isInline": file.type == "image/png"]
        }

        private static func json(_ value: [String: Any]) -> FakeHTTP.CannedResponse {
            .bytes((try? JSONSerialization.data(withJSONObject: value)) ?? Data(), contentType: "application/json")
        }
    }
}
