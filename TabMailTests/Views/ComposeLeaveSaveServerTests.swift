/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// THE INVARIANT (#2290): what leaving the app saved and the user then took back never reaches the mail server, on
/// Gmail, Outlook and IMAP. Here the draft was also written on another device while it was open on the phone: the
/// next sync brings those words, there is still one draft, and the phone sent nothing.
@Suite("A draft taken back after leaving the app never overwrites the server's newer words", .serialized, .processGlobalState)
struct ComposeLeaveSaveServerTests {
    typealias Server = DraftsGoneFromServerTests
    private static let laptopWords = "Written on the laptop"

    /// The open compose: the user types, leaves the app, comes back, takes the change back and closes.
    @MainActor
    private static func typeLeaveAndTakeBack(_ draft: Draft, changedBack: Bool, _ pool: DatabasePool) async throws {
        let id = draft.id
        DraftSessionRegistry.shared.register(id)
        // The close: it lets a waiting upload go.
        defer { DraftSessionRegistry.shared.unregister(id) }
        let (saver, cursor) = try await typeAndLeave(draft, pool)
        if changedBack {
            await saver.leave(files: ComposeAttachmentCarryGate()) { .takeBack }
        } else {
            let outcome = await ComposeDraftDiscard.run(
                .unsavedEdits, draftId: id, epoch: cursor.newEpoch, readState: .loaded, isSavingDraft: false, isSending: false,
                agentSendFence: ComposeAgentSendFence(), putBack: saver.takeBack)
            #expect(outcome == .dismiss)
        }
    }

    @MainActor
    private static func typeAndLeave(
        _ draft: Draft, _ pool: DatabasePool
    ) async throws -> (ComposeLeaveSave, ComposeGenerationCursor) {
        let id = draft.id
        let saver = ComposeLeaveSave()
        let cursor = ComposeGenerationCursor(newEpoch: "E2", initialExpectedPredecessor: "E1")
        let files = try DraftAttachmentStorage.loadAttachments(dirName: draft.attachmentsDirName)
        let email = ComposeLeaveSave.Email(
            draftId: id, cursor: cursor, accountId: draft.accountId,
            content: .init(
                subject: draft.subject, body: "typed and left", to: draft.toArray, cc: [], bcc: [],
                attachmentsFingerprint: files.map { "\($0.filename)|\($0.data.count)" }),
            attachments: files, replyTo: nil, isForward: false, isReplyAll: false)
        await saver.leave(files: ComposeAttachmentCarryGate()) { .keep(email) }
        let left = try await pool.read { try Draft.fetchOne($0, key: id)?.body }
        #expect(left == "typed and left", "control: leaving saved it")
        return (saver, cursor)
    }

    /// The upload has read the row with the words typed before leaving, and Discard commits before the upload claims it.
    @Test("Discard between an upload's read of the draft and its claim: the upload ends without a request",
          arguments: [Server.Kind.gmail, .imap])
    func discardBeforeTheClaim(kind: Server.Kind) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.setProvider(w, kind == .gmail ? .gmail : .imap)
            let draft = try Server.insertDraft(w, kind)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let server = FakeIMAPServer(mailboxes: ["Drafts": [FakeIMAPServer.makeMessage(uid: 7, rfc822Text: """
                From: Owner <owner@example.com>\r
                Subject: Plan\r
                Message-ID: <phone@example.com>\r
                \r
                phone words\r

                """)]])
            server.setUidValidity(Server.epoch, for: "Drafts")
            try server.start()
            defer { server.stop() }
            let imap = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await imap.connect()
            let provider: any EmailProvider = kind == .imap ? imap : Server.provider(kind, http)

            let (saver, _) = try await Self.typeAndLeave(draft, w.pool)
            let id = draft.id
            let isBlocking = OneShotGate()
            let release = DispatchSemaphore(value: 0)
            let pool = w.pool
            let writer = Task.detached {
                try pool.write { _ in
                    isBlocking.open()
                    _ = release.wait(timeout: .now() + 20)
                }
            }
            await isBlocking.wait()
            // Discard asks for the one writer first, once it has staged the earlier file; then the upload does.
            let staged = try Self.stagedFolders()
            let discarding = Task { @MainActor in await saver.takeBack() }
            let deadline = Date().addingTimeInterval(10)
            while try Self.stagedFolders() == staged, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(300))
            let accountId = w.accountId
            let upload = Task {
                try await DraftStore.shared.pushDraftToServer(
                    draftId: id, accountId: accountId, expectedInstanceEpoch: "E2", provider: provider,
                    runtimeKind: kind == .gmail ? .gmail : .imap, draftsFolderPath: "Drafts")
            }
            try await Task.sleep(for: .milliseconds(500))
            let read = try await pool.read { try Draft.fetchOne($0, key: id) }
            #expect(read?.body == "typed and left" && read?.serverPushStatus == "dirty", "control: what the upload read")
            release.signal()
            #expect(await discarding.value == nil)
            _ = try await upload.value
            try await writer.value

            #expect(http.recordedCalls().isEmpty)
            #expect(server.messageIDs(in: "Drafts") == ["<phone@example.com>"])
            #expect(!server.recordedCommands().contains { $0.uppercased().contains("APPEND") })
            let back = try #require(try await pool.read { try Draft.fetchOne($0, key: id) })
            #expect(back.body == "phone words" && back.serverPushStatus == "pushed" && back.rfc822MessageId == draft.rfc822MessageId)
            if let dir = back.attachmentsDirName { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
            try? await imap.disconnect()
        }
    }

    private static func stagedFolders() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: DraftAttachmentStorage.baseDir.path))
    }

    static func settle() async {
        for _ in 0..<200 {
            await AccountManager.shared.drainPendingQueue()
            try? await Task.sleep(for: .milliseconds(10))
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { return }
        }
        Issue.record("the queue never came to rest")
    }

    /// Gmail and Outlook name a draft by an id that stays, so an upload would replace the laptop's words there.
    private static func registerLaptopCopy(_ http: FakeHTTP.Scenario, _ kind: Server.Kind) throws {
        guard kind == .gmail else {
            http.register(path: "/messages/g1", method: "GET", response: .json(raw: """
                {"id":"g1","subject":"Plan","from":{"emailAddress":{"address":"owner@example.com"}},\
                "toRecipients":[{"emailAddress":{"address":"alice@example.com"}}],\
                "receivedDateTime":"\(ISO8601DateFormatter().string(from: Date()))","isRead":true,"isDraft":true,\
                "hasAttachments":false,"body":{"contentType":"html","content":"<p>\(laptopWords)</p>"}}
                """))
            http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
            return
        }
        http.register(path: "/drafts/r1", method: "GET", response: .json(raw: #"{"id":"r1","message":{"id":"m2"}}"#))
        let message: [String: Any] = [
            "id": "m2", "internalDate": String(Int(Date().timeIntervalSince1970 * 1000)), "labelIds": ["DRAFT"],
            "payload": [
                "mimeType": "text/plain",
                "headers": [["name": "Subject", "value": "Plan"], ["name": "From", "value": "owner@example.com"],
                            ["name": "To", "value": "alice@example.com"]],
                "body": ["size": laptopWords.utf8.count, "data": Data(laptopWords.utf8).base64EncodedString()],
            ] as [String: Any],
        ]
        http.register(path: "/messages/m2", method: "GET", response: .json(
            raw: String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)))
    }

    private static func listed(_ w: Server.World) async throws -> [String] {
        let folderId = w.draftsId
        return try await w.pool.read { db in
            try MessageHeader.filter(Column("folderId") == folderId).fetchAll(db).map(\.messageId)
        }
    }

    private static func draftsFolder(_ w: Server.World) async throws -> Folder {
        let folderId = w.draftsId
        return try #require(try await w.pool.read { try Folder.fetchOne($0, key: folderId) })
    }

    private static func setProvider(_ w: Server.World, _ provider: AccountProvider) async throws {
        let raw = provider.rawValue
        try await w.pool.write { try $0.execute(sql: "UPDATE account SET provider = ?", arguments: [raw]) }
    }

    @Test("Gmail and Outlook: the next sync and open show the other device's words, in one draft",
          arguments: [Server.Kind.gmail, .outlook], [true, false])
    func keepsTheNewerWords(kind: Server.Kind, changedBack: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.setProvider(w, kind == .gmail ? .gmail : .outlook)
            let draft = try Server.insertDraft(w, kind)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            try Self.registerLaptopCopy(http, kind)
            try await Server.withProvider(w, Server.provider(kind, http)) {
                try await Self.typeLeaveAndTakeBack(draft, changedBack: changedBack, w.pool)
                await Self.settle()
                let sent = http.recordedCalls().filter { $0.method != "GET" }.map(\.method)
                #expect(sent.isEmpty, "the phone wrote to the server: \(sent)")

                // The server's list as it is after the laptop's save: Gmail gives the draft a new message.
                let newest = kind == .gmail ? "m2" : "g1"
                await w.mock.setFetchMessagesResult([ChangeApplyTests.info(newest)])
                _ = try await SyncEngine().syncFolderMessages(folder: try await Self.draftsFolder(w), provider: w.mock)
                #expect(try await Self.listed(w) == [newest], "one draft in the list")
                if kind == .gmail {
                    // Beside the sync the row learns the draft's new message, before a person can open it.
                    let id = draft.id
                    for _ in 0..<500 {
                        if try await w.pool.read({ try Draft.fetchOne($0, key: id)?.serverDraftMessageId }) == newest { break }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                await ExternalDraftAdoption.refreshBeforeOpen(draftId: draft.id, willReadServer: {})
            }
            let rows = try await w.pool.read { try Draft.fetchAll($0) }
            #expect(rows.map(\.body) == [Self.laptopWords], "the words of the other device, in one draft")
            for dir in rows.compactMap(\.attachmentsDirName) { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        }
    }

    @Test("IMAP: the server keeps the other device's copy alone, and the next sync shows it", arguments: [true, false])
    func imapKeepsTheNewerCopy(changedBack: Bool) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.setProvider(w, .imap)
            let draft = try Server.insertDraft(w, .imap)
            // The laptop's save took the old copy away and added its own.
            let server = FakeIMAPServer(mailboxes: ["Drafts": [FakeIMAPServer.makeMessage(uid: 9, rfc822Text: """
                From: Owner <owner@example.com>\r
                To: Alice <alice@example.com>\r
                Subject: Plan\r
                Message-ID: <laptop@example.com>\r
                Content-Type: text/plain\r
                \r
                \(Self.laptopWords)\r

                """)]])
            server.setUidValidity(Server.epoch, for: "Drafts")
            try server.start()
            defer { server.stop() }
            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await provider.connect()
            try await Server.withProvider(w, provider) {
                try await Self.typeLeaveAndTakeBack(draft, changedBack: changedBack, w.pool)
                await Self.settle()
                #expect(server.messageIDs(in: "Drafts") == ["<laptop@example.com>"])
                #expect(!server.recordedCommands().contains { $0.uppercased().contains("APPEND") }, "nothing went up")

                _ = try await SyncEngine().syncFolderMessages(folder: try await Self.draftsFolder(w), provider: provider)
                #expect(try await Self.listed(w) == ["9"], "one draft in the list, the newer one")
                try await Server.waitUntilGone(w, draft)
                let isHeld = try Server.isHeld(w, draft)
                #expect(!isHeld, "the phone's older draft went with its copy")
            }
            try? await provider.disconnect()
        }
    }
}
