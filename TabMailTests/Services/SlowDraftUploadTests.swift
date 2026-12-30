/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A draft with a big file can take minutes to upload (#2317).
///
/// THE SYSTEM PROPERTY: it arrives, once, and holds up nothing but the account's other drafts; and whatever the line
/// does, the server keeps a copy it already had until it has the newer one.
@Suite("Drafts whose upload is slow", .serialized, .processGlobalState)
@MainActor
struct SlowDraftUploadTests {
    /// Short, so a round goes on at once; `SyncConfigConstantsTests` pins the real one.
    private static let wait: TimeInterval = 1.5

    enum Kind: String, CaseIterable, Sendable {
        case gmail, outlook
        var account: AccountProvider { self == .gmail ? .gmail : .outlook }
    }

    /// The Drafts of a web mailbox. An upload it holds is answered at `release`.
    private final class WebMailbox: Sendable {
        struct Copy { var words = "", files = 0 }
        struct State {
            var copies: [String: Copy] = [:]
            var made = 0, sent = 0
            var toPass = 0, toHold = 0, held = 0, isReleased = false, answersTo = true, asksToWait = false, keepsCopies = false, refusesListing = false
            var log: [String] = []
            /// The message each Gmail draft holds now; every save gives it a new one.
            var messages: [String: String] = [:]
        }
        let http = FakeHTTP.Scenario()
        private let state = Mutex(State())
        private let released = NSCondition()

        init(_ kind: Kind) {
            for method in ["GET", "POST", "PUT", "PATCH", "DELETE"] {
                http.register(path: "https://", method: method) { [unowned self] request in
                    let parts = request.url.path.split(separator: "/").map(String.init).drop { $0 != "me" }.dropFirst()
                    if request.method == "GET", parts.last == "messages" { return listing(request) }
                    return kind == .gmail ? gmail(request, Array(parts)) : outlook(request, Array(parts))
                }
            }
        }

        var copies: [String: Copy] { state.withLock { $0.copies } }
        var held: Int { state.withLock { $0.held } }
        var sent: Int { state.withLock { $0.sent } }
        var log: [String] { state.withLock { $0.log } }
        /// The requests that carry a draft's file.
        var uploads: Int { log.count { $0.hasPrefix("upload") } }

        /// The next `count` uploads wait for `release`; `passing` more go through before them.
        func holdNext(_ count: Int, passing: Int = 0) {
            state.withLock { ($0.toPass, $0.toHold, $0.held, $0.isReleased, $0.answersTo) = (passing, count, 0, false, true) }
        }
        /// The next listing of Drafts is asked to come back shortly.
        func refuseNextListing() { state.withLock { $0.refusesListing = true } }
        /// From now on a copy can't be deleted.
        func keepCopies() { state.withLock { $0.keepsCopies = true } }
        /// `arrives` false: the line broke, and the server has none of what was held. `asksToWait`: it takes none of
        /// it either, and asks to be sent it again shortly.
        func release(arrives: Bool = true, asksToWait: Bool = false) {
            state.withLock { ($0.isReleased, $0.answersTo, $0.asksToWait) = (true, arrives, asksToWait) }
            released.lock()
            released.broadcast()
            released.unlock()
        }

        /// Runs `store` and answers; for an upload to be held, only once it is released.
        private func upload(
            _ name: String, as action: String = "upload", _ store: @escaping @Sendable (inout State) -> String?
        ) -> FakeHTTP.CannedResponse {
            let answer: @Sendable () -> FakeHTTP.CannedResponse = { [self] in
                state.withLock { store(&$0) }.map { .json(raw: $0) } ?? .json(raw: Self.gone, statusCode: 404)
            }
            let isHeld = state.withLock { state in
                state.log.append("\(action) \(name)")
                guard state.toPass == 0 else { state.toPass -= 1; return false }
                guard state.toHold > 0 else { return false }
                state.toHold -= 1
                state.held += 1
                return true
            }
            guard isHeld else { return answer() }
            return .parked { [self] in
                released.lock()
                let end = Date().addingTimeInterval(60)
                while !state.withLock({ $0.isReleased }), released.wait(until: end) {}
                released.unlock()
                guard state.withLock({ $0.answersTo }) else { return .transportError(.networkConnectionLost) }
                guard !state.withLock({ $0.asksToWait }) else { return .status(429) }
                return answer()
            }
        }

        private static let gone = #"{"error":{"code":"ErrorItemNotFound","message":"gone"}}"#

        private func note(_ line: String) { state.withLock { $0.log.append(line) } }

        private func listing(_ request: FakeHTTP.Request) -> FakeHTTP.CannedResponse {
            state.withLock { state in
                state.log.append("list \(request.url.absoluteString)")
                guard state.refusesListing else { return .status(404) }
                state.refusesListing = false
                state.log.append("list refused")
                return .status(429)
            }
        }

        private func outlook(_ request: FakeHTTP.Request, _ parts: [String]) -> FakeHTTP.CannedResponse {
            let words = Self.outlookWords(request.body)
            switch (request.method, parts.first ?? "", parts.count) {
            case ("POST", "mailFolders", _):
                let id = state.withLock { state in
                    state.made += 1
                    state.copies["c\(state.made)"] = Copy(words: words)
                    return "c\(state.made)"
                }
                return .json(raw: "{\"id\":\"\(id)\"}", statusCode: 201)
            case ("POST", "messages", 3) where parts[2] == "attachments":
                return upload(parts[1]) { state in
                    guard state.copies[parts[1]] != nil else { return nil }
                    state.copies[parts[1]]?.files += 1
                    return #"{"id":"file"}"#
                }
            case ("POST", "messages", 3) where parts[2] == "send":
                return upload(parts[1], as: "send") { $0.copies[parts[1]] = nil; $0.sent += 1; return "{}" }
            case ("GET", "messages", 2):
                guard let copy = copies[parts[1]] else { return .json(raw: Self.gone, statusCode: 404) }
                let now = ISO8601DateFormatter().string(from: Date())
                return .json(raw: """
                    {"id":"\(parts[1])","subject":"Plan","body":{"contentType":"text","content":"\(copy.words)"},"bodyPreview":"",
                    "receivedDateTime":"\(now)","sentDateTime":"\(now)","lastModifiedDateTime":"\(now)","isRead":true,"isDraft":true,
                    "hasAttachments":\(copy.files > 0),"internetMessageId":"<\(parts[1])@example.com>","conversationId":"t",
                    "toRecipients":[{"emailAddress":{"name":"To","address":"to@example.com"}}]}
                    """)
            case ("PATCH", "messages", 2) where parts[1].hasPrefix("gone"), ("GET", "messages", 2) where parts[1].hasPrefix("gone"):
                note("refused \(parts[1])")
                return .json(raw: Self.gone, statusCode: 404)
            case ("PATCH", "messages", 2) where parts[1].hasPrefix("broken"):
                note("refused \(parts[1])")
                return .status(500)
            case ("PATCH", "messages", 2):
                let isDraft = state.withLock { state in
                    guard state.copies[parts[1]] != nil else { return false }
                    state.copies[parts[1]]?.words = words
                    return true
                }
                if !isDraft { note("read \(parts[1])") }
                return .json(raw: "{\"id\":\"\(parts[1])\"}")
            case ("GET", "messages", 3) where parts[2] == "attachments":
                let files = copies[parts[1]]?.files ?? 0
                let rows = (0..<files).map { "{\"@odata.type\":\"#microsoft.graph.fileAttachment\",\"id\":\"f\($0)\",\"name\":\"photo.bin\"}" }
                return .json(raw: "{\"value\":[\(rows.joined(separator: ","))]}")
            case ("GET", "messages", 4):
                return .json(raw: #"{"name":"photo.bin","contentBytes":"BwcHBw=="}"#)
            case ("DELETE", "messages", 4):
                state.withLock { $0.copies[parts[1]]?.files -= 1 }
                return .status(204)
            case ("DELETE", "messages", 2):
                note("delete \(parts[1])")
                return state.withLock { state in
                    guard !state.keepsCopies else { return .status(403) }
                    state.copies[parts[1]] = nil
                    return .status(204)
                }
            default: return .status(404)
            }
        }

        private static func outlookWords(_ body: Data?) -> String {
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return ((json?["body"] as? [String: Any])?["content"] as? String) ?? ""
        }

        private func gmail(_ request: FakeHTTP.Request, _ parts: [String]) -> FakeHTTP.CannedResponse {
            switch (request.method, parts.first ?? "", parts.count) {
            case ("POST", "drafts", 1), ("PUT", "drafts", 2):
                let copy = Self.gmailCopy(request.body)
                return upload(parts.count == 2 ? parts[1] : "new") { state in
                    state.made += 1
                    let id = parts.count == 2 ? parts[1] : "c\(state.made)"
                    state.copies[id] = copy
                    state.messages[id] = "m\(state.made)"
                    return "{\"id\":\"\(id)\",\"message\":{\"id\":\"m\(state.made)\"}}"
                }
            case ("GET", "drafts", 1):
                let rows = state.withLock { $0.messages.map { "{\"id\":\"\($0.key)\",\"message\":{\"id\":\"\($0.value)\"}}" } }
                return .json(raw: "{\"drafts\":[\(rows.joined(separator: ","))]}")
            case ("GET", "drafts", 2):
                guard let id = state.withLock({ $0.messages[parts[1]] }) else { return .json(raw: Self.gone, statusCode: 404) }
                return .json(raw: "{\"message\":{\"id\":\"\(id)\"}}")
            case ("GET", "messages", 2):
                guard state.withLock({ $0.messages.values.contains(parts[1]) }) else { return .json(raw: Self.gone, statusCode: 404) }
                note("read copy \(parts[1])")
                return .json(raw: """
                    {"id":"\(parts[1])","threadId":"t","internalDate":"\(Int(Date().timeIntervalSince1970 * 1000))","labelIds":["DRAFT"],"snippet":"",
                    "payload":{"mimeType":"multipart/mixed","filename":"","headers":[{"name":"Subject","value":"Plan"},
                    {"name":"To","value":"to@example.com"},{"name":"From","value":"user@example.com"}],"parts":[
                    {"mimeType":"text/plain","filename":"","headers":[],"body":{"size":5,"data":"Rmlyc3Q"}},
                    {"mimeType":"application/octet-stream","filename":"photo.bin","headers":[],"body":{"size":4,"data":"BwcHBw"}}]}}
                    """)
            case ("DELETE", "drafts", 2):
                note("delete \(parts[1])")
                state.withLock { ($0.copies[parts[1]], $0.messages[parts[1]]) = (nil, nil) }
                return .status(204)
            case ("POST", "messages", 2) where parts[1] == "send":
                state.withLock { $0.sent += 1 }
                return .json(raw: #"{"id":"sent","threadId":"t"}"#)
            case ("POST", "messages", _) where parts[1].hasPrefix("gone"):
                note("refused \(parts[1])")
                return .json(raw: Self.gone, statusCode: 404)
            case ("POST", "messages", _) where parts[1].hasPrefix("broken"):
                note("refused \(parts[1])")
                return .status(500)
            case ("POST", "messages", _):
                note("read \(parts[1])")
                return .json(raw: "{\"id\":\"\(parts[1])\"}")
            default: return .status(404)
            }
        }

        private static func gmailCopy(_ body: Data?) -> Copy {
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let raw = ((json?["message"] as? [String: Any])?["raw"] as? String ?? "")
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let padded = raw + String(repeating: "=", count: (4 - raw.count % 4) % 4)
            let text = Data(base64Encoded: padded).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return Copy(words: text, files: text.components(separatedBy: "filename=\"photo.bin\"").count - 1)
        }
    }

    /// One email with a file, as compose saves it.
    private struct Email {
        let id = "draft-\(UUID().uuidString)", files = "slow-draft-\(UUID().uuidString)"
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let photo = DraftAttachment(filename: "photo.bin", mimeType: "application/octet-stream", data: Data(repeating: 7, count: 2_000))
    }

    @MainActor
    private struct World {
        let pool: DatabasePool
        let kind: Kind
        let accountId: String
        let web: WebMailbox

        /// Gives the account a new provider, as connecting it does.
        func connect() async {
            let mailbox = "\(accountId)@example.com"
            let provider: any EmailProvider = kind == .gmail
                ? GmailProvider(userEmail: mailbox, accessToken: { _ in "token" }, session: web.http.session)
                : ExchangeProvider(userEmail: mailbox, accessToken: { _ in "token" }, session: web.http.session)
            await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        }

        /// Lists the server's copy `id` as a sync does, taps it, and gives the draft that opens, or nil when none does.
        func open(_ id: String) async throws -> String? {
            var header = MessageHeader(
                messageId: id, subject: "Plan", from: "User", fromAddress: "user@example.com", to: "to@example.com",
                date: Date(), snippet: "", folderId: "\(accountId):Drafts", accountId: accountId, folderPath: "Drafts", isInInbox: false)
            header.rfc822MessageId = "\(id)@example.com"
            let row = header
            let listed = try await pool.write { db in
                if let listed = try MessageHeader.fetchOne(db, key: row.id) { return listed }
                try row.insert(db)
                return row
            }
            return try? await ServerDraftComposeLoader.resolveOpenAuthority(header: listed)?.draftId
        }

        /// Changes the words of the draft `id`, whoever wrote it, and has them uploaded.
        func edit(_ id: String) async throws {
            var draft = try #require(try await pool.read { try Draft.fetchOne($0, key: id) })
            let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: draft.instanceEpoch)
            draft.body = "Edited words"
            draft.updatedAt = Date().timeIntervalSince1970 + 1
            let edited = draft
            #expect(try await cursor.admit { epoch, predecessor in
                try await DraftStore.shared.saveAsync(edited, epoch: epoch, expectedPredecessor: predecessor)
            } == .applied)
            #expect(await AccountManager.shared.queueDraftSave(draftId: id, accountId: accountId) == .queued)
        }

        func row(_ email: Email) async throws -> Draft? {
            try await pool.read { [id = email.id] db in try Draft.fetchOne(db, key: id) }
        }
        /// This account's queued actions.
        func waiting() async throws -> [PendingOperation] {
            try await pool.read { [accountId] db in
                try PendingOperation.filter(Column("accountId") == accountId).fetchAll(db)
            }
        }
        func listed() async throws -> [String] {
            try await pool.read { [accountId] db in
                try MessageHeader.filter(Column("folderId") == "\(accountId):Drafts").fetchAll(db).map(\.messageId)
            }
        }

        func save(_ email: Email, _ words: String, forSend: Bool = false) async throws {
            if try await row(email) == nil { try DraftAttachmentStorage.saveAttachments([email.photo], dirName: email.files) }
            let before = try await row(email), now = Date().timeIntervalSince1970
            let draft = Draft(
                id: email.id, accountId: accountId, toJSON: Draft.encodeStringArray(["to@example.com"]),
                ccJSON: "[]", bccJSON: "[]", subject: "Plan", body: words, replyToId: nil, isForward: false,
                editHistoryJSON: nil, createdAt: before?.createdAt ?? now, updatedAt: max(now, (before?.updatedAt ?? 0) + 0.001),
                attachmentsDirName: email.files)
            #expect(try await email.cursor.admit { epoch, predecessor in
                try await DraftStore.shared.saveAsync(draft, epoch: epoch, expectedPredecessor: predecessor, forSend: forSend)
            } == .applied)
            guard !forSend else { return }
            #expect(await AccountManager.shared.queueDraftSave(draftId: email.id, accountId: accountId) == .queued)
        }

        /// Sends the draft as its compose does, opened from its `entry` in Drafts or not, and waits until it is out.
        func send(_ email: Email, _ words: String, entry: String? = nil) async throws {
            try await save(email, words, forSend: true)
            _ = try await AccountManager.persistQueuedSend(
                draft: DraftMessage(to: ["to@example.com"], subject: "Plan", body: words, attachments: [email.photo]),
                accountId: accountId, replyToHeaderId: nil, isForward: false, serverDraftId: try await row(email)?.serverDraftId,
                serverDraftGmailMessageId: entry, draftId: email.id, instanceEpoch: email.cursor.newEpoch, holdsForUndo: false)
            await AccountManager.shared.drainOutbox()
            try await SlowDraftUploadTests.until("the email waits for no upload") { web.sent == 1 }
            #expect(await OutboxDrainLatch.waitForClear())
        }

        /// A notification opens another email over this compose, which saves the words as it goes (#2326).
        func takeAway(_ email: Email, _ words: String) async {
            let registry = DraftSessionRegistry.shared
            registry.register(email.id)
            let saver = ComposeLeaveSave()
            saver.close(email.id, cursor: email.cursor, files: ComposeAttachmentCarryGate(), wish: {
                .keep(.init(
                    draftId: email.id, cursor: email.cursor, accountId: accountId,
                    content: .init(
                        subject: "Plan", body: words, to: ["to@example.com"], cc: [], bcc: [],
                        attachmentsFingerprint: ["photo.bin|2000"]),
                    attachments: [email.photo], replyTo: nil, isForward: false, isReplyAll: false))
            }, saved: { registry.unregister(email.id) })
            await ComposeLeaveSave.closed(email.id)
        }

        /// Marks an email read in the same mailbox, without asking for a round.
        func markRead(_ id: String) async throws {
            var header = MessageHeader(
                messageId: id, subject: "Lunch", from: "Sender", fromAddress: "sender@example.com", to: "to@example.com",
                date: Date(), snippet: "", folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = "\(id)@example.com"
            let row = header, accountId = accountId
            try await pool.write { db in
                try row.insert(db)
                var read = PendingOperation(type: .markRead, messageIds: [id], accountId: accountId, folderPath: "INBOX")
                try read.insert(db)
            }
        }

        /// The upload runs, and the round that started it is over.
        func roundWentOn() async throws {
            try await until("control: the upload is on its way") { web.held > 0 }
            try await until("the round goes on without the upload") {
                await AccountManager.shared.pendingQueueIsQuiescentForTesting()
            }
        }

        func round() async throws {
            await AccountManager.shared.drainPendingQueue()
            try await until("the round ends") { await AccountManager.shared.pendingQueueIsQuiescentForTesting() }
        }

        func settled() async throws {
            try await until("nothing is left to do") {
                guard try await waiting().isEmpty, !DraftUploadBesideQueue.isRunning(for: accountId) else { return false }
                return await AccountManager.shared.pendingQueueIsQuiescentForTesting()
            }
        }
    }

    private static func until(
        _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool
    ) async throws {
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record(what, sourceLocation: sourceLocation)
    }

    private func withWorld(_ kind: Kind, _ body: (World) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        await AccountManager.shared.setQueueOperationWaitForTesting(Self.wait)
        let world = try await addAccount(kind, pool)
        do { try await body(world) } catch { Issue.record(error) }
        await close(world)
        await AccountManager.shared.setQueueOperationWaitForTesting(SyncConfig.pendingOperationTimeoutSeconds)
    }

    private func addAccount(_ kind: Kind, _ pool: DatabasePool) async throws -> World {
        let web = WebMailbox(kind)
        let account = try FolderEpochTestFixture.makeAccount(
            id: "slow-\(UUID().uuidString.prefix(8).lowercased())", provider: kind.account, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Drafts", .drafts), ("Sent", .sent)] {
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: path, role: role, pool: pool)
        }
        let world = World(pool: pool, kind: kind, accountId: account.id, web: web)
        await world.connect()
        return world
    }

    private func close(_ world: World) async {
        world.web.release()
        try? await Self.until("the last upload ends") {
            guard !DraftUploadBesideQueue.isRunning(for: world.accountId) else { return false }
            return await AccountManager.shared.pendingQueueIsQuiescentForTesting()
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: world.accountId)
        let folders = (try? await world.pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
        folders.forEach { DraftAttachmentStorage.deleteAttachments(dirName: $0) }
        world.web.http.close()
    }

    @Test("The upload outlives the round: it arrives whole, once, however many rounds start meanwhile", arguments: Kind.allCases)
    func arrives(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            for _ in 1...2 { try await w.round() }
            #expect(w.web.uploads == 1, "no second upload beside the first")
            let waiting = try await w.waiting()
            #expect(waiting.map(\.type) == [.saveDraft], "still to be done")
            #expect(waiting.allSatisfy { $0.retryCount == 0 }, "waiting is no failure")

            // Nothing asks for a round here: the upload's end does.
            w.web.release()
            try await w.settled()
            #expect(w.web.uploads == 1)
            #expect(w.web.copies.count == 1 && w.web.copies.values.allSatisfy { $0.files == 1 && $0.words.contains("First words") })
            #expect(try await w.row(email)?.serverPushStatus == "pushed")
            #expect(try await w.listed().count == 1)
        }
    }

    @Test("Another action of the same account goes out in the same round", arguments: Kind.allCases)
    func otherActionsGoOn(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            w.web.holdNext(1)
            try await w.save(Email(), "First words")
            try await Self.until("control: the upload is on its way") { w.web.held == 1 }
            try await w.markRead("e9")
            try await w.roundWentOn()
            #expect(w.web.log.contains("read e9"), "\(w.web.log)")
            #expect(w.web.copies.values.allSatisfy { $0.files == 0 }, "control: the upload still runs")
        }
    }

    @Test("Another action that fails meanwhile ends as it always does: for an email that is gone it leaves the queue, and a refusal counts",
          arguments: Kind.allCases)
    func anotherActionFails(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            w.web.holdNext(1)
            try await w.save(Email(), "First words")
            try await w.roundWentOn()
            try await w.markRead("gone1")
            try await w.round()
            #expect(w.web.log.contains("refused gone1"), "control: the server was asked: \(w.web.log)")
            #expect(DraftUploadBesideQueue.isRunning(for: w.accountId), "control: the upload still runs")
            #expect(try await w.waiting().map(\.type) == [.saveDraft])

            try await w.markRead("broken1")
            try await w.round()
            #expect(w.web.log.contains("refused broken1"), "control: the server was asked: \(w.web.log)")
            #expect(DraftUploadBesideQueue.isRunning(for: w.accountId), "control: the upload still runs")
            let refused = try await w.waiting().filter { $0.type == .markRead }
            #expect(refused.count == 1 && refused.allSatisfy { $0.retryCount > 0 }, "a refusal counts towards the action's limit")
        }
    }

    @Test("One upload at a time in an account, beside another account's", arguments: Kind.allCases)
    func oneAtATime(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let other = try await addAccount(kind, w.pool)
            w.web.holdNext(5)
            try await w.save(Email(), "First email")
            try await w.save(Email(), "Second email")
            try await w.roundWentOn()
            try await other.save(Email(), "Another account's email")
            try await other.settled()
            #expect(other.web.copies.count == 1, "it waits for no other account")
            try await w.round()
            #expect(w.web.uploads == 1, "the second email waits for the first")

            w.web.release()
            try await w.settled()
            let copies = w.web.copies.values
            #expect(copies.count == 2 && copies.allSatisfy { $0.files == 1 })
            for words in ["First email", "Second email"] { #expect(copies.count { $0.words.contains(words) } == 1) }
            await close(other)
        }
    }

    @Test("Saved again meanwhile, by the user or as a notification takes compose away: the newer words follow into the same copy",
          arguments: Kind.allCases, [false, true])
    func savedAgain(_ kind: Kind, takenAway: Bool) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            if takenAway { await w.takeAway(email, "Second words") } else { try await w.save(email, "Second words") }
            try await w.round()
            #expect(w.web.uploads == 1)
            #expect(try await w.row(email)?.body == "Second words")

            w.web.release()
            try await w.settled()
            let copies = w.web.copies.values
            #expect(copies.count == 1 && copies.allSatisfy { $0.files == 1 && $0.words.contains("Second words") }, "\(w.web.log)")
            #expect(try await w.row(email)?.serverPushStatus == "pushed")
            #expect(try await w.listed().count == 1)
        }
    }

    @Test("Discarded meanwhile, no copy stays on the server or in the list", arguments: Kind.allCases)
    func discarded(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            #expect(await ComposeDraftDiscard.run(
                .wholeDraft, draftId: email.id, epoch: email.cursor.newEpoch, readState: .loaded,
                isSavingDraft: false, isSending: false, agentSendFence: ComposeAgentSendFence()) == .dismiss)
            try await w.round()
            w.web.release()
            try await Self.until("the copy is removed") { w.web.log.contains { $0.hasPrefix("delete") } }
            try await w.settled()
            #expect(w.web.copies.isEmpty)
            #expect(try await w.listed().isEmpty)
        }
    }

    @Test("Sent meanwhile, it goes out once and no copy stays in Drafts", arguments: Kind.allCases)
    func sent(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            try await w.send(email, "First words")
            w.web.release()
            try await Self.until("no copy is left") { w.web.copies.isEmpty }
            try await w.settled()
            #expect(w.web.sent == 1 && w.web.copies.isEmpty)
        }
    }

    // MARK: - Outlook's copy while its file is on the way

    @Test("The unfinished copy, opened from the list, costs the draft no file; once whole, it opens the user's own draft",
          arguments: [false, true])
    func unfinishedCopyOpened(connectedAgain: Bool) async throws {
        try await withWorld(.outlook) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            #expect(w.web.copies["c1"]?.files == 0, "control: the copy stands there without its file")
            if connectedAgain { await w.connect() }
            let opened = try await w.open("c1")
            #expect(opened == nil, "a copy without its file is nobody's draft")

            w.web.release()
            try await Self.until("the upload ends") { try await w.row(email)?.serverPushStatus == "pushed" }
            if let opened { try await w.edit(opened) }
            try await w.settled()
            #expect(w.web.copies.count == 1 && w.web.copies["c1"]?.files == 1, "the file is lost: \(w.web.log)")
            #expect(try await w.open("c1") == email.id)
            #expect(try await w.pool.read { try Draft.fetchCount($0) } == 1)
        }
    }

    enum Next: String, CaseIterable, Sendable { case left, saved, sent, discarded }

    @Test("Gmail: changed and saved again, the draft opens from the list while its newer words go up; what the user does then counts",
          arguments: Next.allCases)
    func opensWhileItsNewerWordsGoUp(_ next: Next) async throws {
        try await withWorld(.gmail) { w in
            let email = Email()
            try await w.save(email, "First words")
            try await w.settled()
            let entry = try #require(try await w.listed().first)
            #expect(try await w.open(entry) == email.id, "control: it opens once it is up")

            w.web.holdNext(1)
            try await w.save(email, "Second words")
            try await w.roundWentOn()
            let status = try await w.row(email)?.serverPushStatus
            #expect(status == "pushing", "control: the newer words are on their way")
            let shown = try #require(try await w.listed().first)
            #expect(try await w.open(shown) == email.id, "it opens meanwhile")
            let draft = try #require(try await w.row(email))
            #expect(draft.body == "Second words", "with the newer words")
            #expect(draft.instanceEpoch == email.cursor.newEpoch, "control: the opened compose goes on as the same one")

            switch next {
            case .left: break
            case .saved: try await w.save(email, "Edited words")
            case .sent: try await w.send(email, "Edited words", entry: shown)
            case .discarded:
                #expect(await ComposeDraftDiscard.run(
                    .wholeDraft, draftId: email.id, epoch: email.cursor.newEpoch, readState: .loaded,
                    isSavingDraft: false, isSending: false, agentSendFence: ComposeAgentSendFence()) == .dismiss)
            }
            try await w.round()
            #expect(w.web.uploads == 2, "nothing else goes up beside the running upload")

            w.web.release()
            try await w.settled()
            let copies = w.web.copies.values, listed = try await w.listed()
            #expect(w.web.sent == (next == .sent ? 1 : 0))
            guard next == .left || next == .saved else {
                #expect(copies.isEmpty && listed.isEmpty, "\(w.web.log)")
                return
            }
            let words = next == .saved ? "Edited words" : "Second words"
            #expect(copies.count == 1 && copies.allSatisfy { $0.files == 1 && $0.words.contains(words) }, "\(w.web.log)")
            #expect(listed.count == 1)
            let after = try #require(listed.first)
            #expect(try await w.open(after) == email.id, "and once they are up")
            #expect(try await w.pool.read { try Draft.fetchCount($0) } == 1, "one draft")
        }
    }

    @Test("The unfinished copy, deleted from the list, leaves the user's own draft, which arrives whole")
    func unfinishedCopyDeleted() async throws {
        try await withWorld(.outlook) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            _ = try await w.open("c1")
            #expect(await AccountManager.shared.queueDraftDelete(
                identity: .outlook(graphId: "c1"), accountId: w.accountId, folderPath: "Drafts"))
            try await Self.until("the entry's copy is deleted") { w.web.copies.isEmpty }
            #expect(try await w.row(email)?.body == "First words")

            w.web.release()
            try await Self.until("the upload ends") { !DraftUploadBesideQueue.isRunning(for: w.accountId) }
            try await w.round()
            try await w.settled()
            #expect(w.web.copies.count == 1 && w.web.copies.values.allSatisfy { $0.files == 1 && $0.words == "First words" })
            #expect(try await w.row(email)?.serverPushStatus == "pushed")
            #expect(try await w.listed().count == 1)
        }
    }

    @Test("The copy a send fills is nobody's draft until the email is out", arguments: ["its file goes up", "it is being sent"])
    func copyOfASendOpened(whileHeld: String) async throws {
        try await withWorld(.outlook) { w in
            w.web.holdNext(1, passing: whileHeld == "it is being sent" ? 1 : 0)
            let provider = try #require(await AccountManager.shared.provider(accountId: w.accountId))
            let sending = Task {
                try await provider.send(draft: DraftMessage(
                    to: ["to@example.com"], subject: "Plan", body: "First words", attachments: [Email().photo]))
            }
            try await Self.until("control: the send is on its way") { w.web.held == 1 }
            #expect(w.web.log.last == (whileHeld == "it is being sent" ? "send c1" : "upload c1"), "control")
            #expect(try await w.open("c1") == nil)
            #expect(try await w.pool.read { try Draft.fetchCount($0) } == 0)
            w.web.release()
            _ = try await sending.value
            #expect(w.web.sent == 1 && w.web.copies.isEmpty)
        }
    }

    @Test("A copy whose filling failed or was stopped, and that couldn't be removed, opens again", arguments: [false, true])
    func leftoverOpens(stopped: Bool) async throws {
        try await withWorld(.outlook) { w in
            w.web.holdNext(1)
            w.web.keepCopies()
            let provider = try #require(await AccountManager.shared.provider(accountId: w.accountId))
            let sending = Task {
                try await provider.send(draft: DraftMessage(
                    to: ["to@example.com"], subject: "Plan", body: "First words", attachments: [Email().photo]))
            }
            try await Self.until("control: the file is on its way") { w.web.held == 1 }
            #expect(try await w.open("c1") == nil)
            if stopped { sending.cancel() } else { w.web.release(arrives: false) }
            await #expect(throws: (any Error).self) { _ = try await sending.value }
            #expect(w.web.copies.count == 1, "control: it is still there")
            #expect(try await w.open("c1") != nil)
        }
    }

    @Test("When the line breaks, the draft waits for the next round and arrives with that one", arguments: Kind.allCases)
    func lineBreaks(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            w.web.release(arrives: false)
            try await Self.until("the upload ends") { !DraftUploadBesideQueue.isRunning(for: w.accountId) }
            try await Task.sleep(for: .milliseconds(500))
            #expect(w.web.uploads == 1, "a line that keeps breaking isn't sent the file again and again")
            #expect(try await w.waiting().count == 1)
            #expect(w.web.copies.isEmpty, "Outlook's copy without its file is removed")

            try await w.round()
            try await w.settled()
            #expect(w.web.copies.count == 1 && w.web.copies.values.allSatisfy { $0.files == 1 })
            #expect(try await w.row(email)?.serverPushStatus == "pushed")
        }
    }

    @Test("Asked to wait a moment at the end of a long upload, it sends the file again by itself", arguments: Kind.allCases)
    func askedToWait(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            let email = Email()
            w.web.holdNext(1)
            try await w.save(email, "First words")
            try await w.roundWentOn()
            w.web.release(asksToWait: true)
            try await w.settled()
            #expect(w.web.uploads == 2)
            #expect(w.web.copies.count == 1 && w.web.copies.values.allSatisfy { $0.files == 1 })
            #expect(try await w.row(email)?.serverPushStatus == "pushed")
        }
    }

    @Test("The round that an upload's end starts reads Drafts again when it is asked to wait a moment", arguments: Kind.allCases)
    func roundAfterTheUploadRetries(_ kind: Kind) async throws {
        try await withWorld(kind) { w in
            w.web.holdNext(1)
            try await w.save(Email(), "First words")
            try await w.roundWentOn()
            w.web.refuseNextListing()
            w.web.release()
            try await w.settled()
            let log = w.web.log
            let refused = try #require(log.firstIndex(of: "list refused"), "control: the round reads Drafts: \(log)")
            #expect(log.dropFirst(refused + 1).contains(log[refused - 1]), "the same listing is asked for again: \(log)")
        }
    }

    // MARK: - IMAP

    /// One IMAP account whose draft "First words" is on the server.
    private func withMailServer(
        withholdsNumbers: Bool = false, _ body: (FakeIMAPServer, World, Email) async throws -> Void
    ) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": [], "Drafts": []])
        for path in ["INBOX", "Drafts"] { server.setUidValidity(7, for: path) }
        try server.start()
        defer { server.stop() }
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "slow-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: account.id, path: "Drafts", role: .drafts, pool: pool, lastKnownUidValidity: 7)
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            senderEmail: "user@example.com", smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: account.id, provider: provider)
        let world = World(pool: pool, kind: .gmail, accountId: account.id, web: WebMailbox(.gmail))
        let email = Email()
        do {
            try await world.save(email, "First words")
            try await world.settled()
            try #require(server.messageIDs(in: "Drafts").count == 1, "control: the first words are on the server")
            if withholdsNumbers { server.withholdAppendUID(in: "Drafts") }
            try await body(server, world, email)
        } catch { Issue.record(error) }
        server.releaseHeldCommand(containing: "APPEND")
        await AccountManager.shared.setQueueOperationWaitForTesting(SyncConfig.pendingOperationTimeoutSeconds)
        await close(world)
        try? await provider.disconnect()
    }

    @Test("IMAP: cut off while the newer words go up, the server keeps the copy it has", arguments: [1, 2])
    func imapCutOff(rounds: Int) async throws {
        try await withMailServer { server, w, email in
            await AccountManager.shared.setQueueOperationWaitForTesting(Self.wait)
            let first = server.messageIDs(in: "Drafts")
            for round in 1...rounds {
                server.holdNextCommand(containing: "APPEND")
                if round == 1 { try await w.save(email, "Second words") } else { await AccountManager.shared.drainPendingQueue() }
                try await Self.until("control: the newer words go up") { server.isHoldingCommand(containing: "APPEND") }
                try await Self.until("the round ends") { await AccountManager.shared.pendingQueueIsQuiescentForTesting() }
                #expect(server.messageIDs(in: "Drafts") == first)
                #expect(try await w.waiting().map(\.type) == [.saveDraft])
            }
        }
    }

    @Test("IMAP: the old copy goes once the newer one is in, by its own number, also when the server gives the newer one none",
          arguments: [false, true])
    func imapOldCopyGoesLast(withholdsNumbers: Bool) async throws {
        try await withMailServer(withholdsNumbers: withholdsNumbers) { server, w, email in
            let first = server.snapshotMessagesWithFlags(in: "Drafts").map { $0.message.uid }
            let before = server.recordedCommands().count
            try await w.save(email, "Second words")
            try await w.settled()
            let left = server.snapshotMessagesWithFlags(in: "Drafts").map { $0.message.uid }
            #expect(left.count == 1 && left != first)
            let commands = server.recordedCommands().dropFirst(before).map { $0.uppercased() }
            let stored = try #require(commands.firstIndex { $0.contains("APPEND") })
            let removed = try #require(commands.firstIndex { $0.contains("UID STORE") })
            #expect(stored < removed)
            #expect(!commands.contains { $0.contains("SEARCH") && $0.contains("MESSAGE-ID") }, "\(commands)")
            #expect(try await w.row(email)?.serverPushStatus == (withholdsNumbers ? "unconfirmed" : "pushed"))
        }
    }

    /// The removals queued by an upload into Drafts over copy 5 of the mailbox `oldFolder`, numbered 7.
    private func removals(
        after outcome: DraftSaveOutcome, uploads: Int = 1, oldFolder: String = "Drafts"
    ) async throws -> [PendingOperation] {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let account = try FolderEpochTestFixture.makeAccount(id: "slow-numbers", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: account.id, path: "Drafts", role: .drafts, pool: pool, lastKnownUidValidity: 7)
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: "draft-1", accountId: account.id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]", subject: "Plan", body: "Words",
            replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now, serverDraftId: "5",
            serverPushStatus: "dirty", rfc822MessageId: nil, attachmentsDirName: nil)
        (draft.instanceEpoch, draft.serverDraftUidValidity, draft.serverDraftFolderPath) = ("E1", 7, oldFolder)
        let row = draft
        try await pool.write { try row.insert($0) }
        let provider = MockEmailProvider(saveDraftResult: outcome)
        for _ in 1...uploads {
            _ = try await DraftStore.shared.pushDraftToServer(
                draftId: "draft-1", accountId: account.id, expectedInstanceEpoch: "E1", provider: provider,
                runtimeKind: .imap, draftsFolderPath: "Drafts")
        }
        return try await pool.read { try PendingOperation.fetchAll($0) }
    }

    @Test("IMAP: the old copy's removal is queued once, at its recorded number, however often the upload is asked for again",
          arguments: [DraftSaveOutcome.created(.imap(folder: "Drafts", uidValidity: 7, uid: 6)), .unaddressable])
    func imapRemovalIsQueuedOnce(_ outcome: DraftSaveOutcome) async throws {
        let queued = try await removals(after: outcome, uploads: 3)
        #expect(queued.map(\.type) == [.deleteDraft])
        #expect(queued.first?.messageIds == ["5"] && queued.first?.draftServerUidValidity == 7)
    }

    @Test("IMAP: nothing is removed when the answer names the old number, or a mailbox numbered anew",
          arguments: [DraftSaveOutcome.created(.imap(folder: "Drafts", uidValidity: 7, uid: 5)),
                      .created(.imap(folder: "Drafts", uidValidity: 8, uid: 6))])
    func imapRemovesNothingUnproved(_ outcome: DraftSaveOutcome) async throws {
        #expect(try await removals(after: outcome).isEmpty)
    }

    @Test("IMAP: a copy in another folder than the one uploaded to stays there")
    func imapRemovesNothingElsewhere() async throws {
        let stored = DraftSaveOutcome.created(.imap(folder: "Drafts", uidValidity: 7, uid: 6))
        #expect(try await removals(after: stored, oldFolder: "Old Drafts").isEmpty)
    }
}
