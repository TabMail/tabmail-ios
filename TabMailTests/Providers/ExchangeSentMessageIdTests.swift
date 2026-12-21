/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An Outlook send asks Graph to give the message the Message-ID the Outbox keys
/// its optimistic Sent row by. Graph answers a send with no id, so that row is
/// replaced only when sync finds a Sent Items copy whose `internetMessageId`
/// matches it; a copy with an id Graph made up leaves the row beside it, and a
/// reply to the row names an id no recipient has. The id goes as the message's
/// `internetMessageId`, which Graph lets a draft set, on both send routes:
/// `sendMail` for a message without files, and the draft create before
/// `/messages/{id}/send` for one with files. A reply's In-Reply-To and References
/// travel beside it as the MAPI properties Exchange writes those headers from.
@Suite("Outlook sends carry the Outbox's Message-ID")
struct ExchangeSentMessageIdTests {

    private static let file = DraftAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("file".utf8))

    private func draft(
        messageId: String, files: [DraftAttachment] = [],
        inReplyTo: String? = nil, references: [String] = []
    ) -> DraftMessage {
        var draft = DraftMessage(
            to: ["recipient@example.com"], subject: "Plan", body: "Text",
            inReplyTo: inReplyTo, references: references, attachments: files)
        draft.messageId = messageId
        return draft
    }

    private func provider(_ http: FakeHTTP.Scenario) -> ExchangeProvider {
        ExchangeProvider(userEmail: "owner@example.com", accessToken: { _ in "token" }, session: http.session)
    }

    /// The message a request hands Graph: the `sendMail` body wraps it in
    /// `message`, a draft create or update is the message itself.
    private func requestedMessage(_ body: Data?, wrappedInMessage: Bool) throws -> [String: Any] {
        let top = try #require(try JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any])
        return wrappedInMessage ? try #require(top["message"] as? [String: Any]) : top
    }

    /// The Message-ID the request asks Graph to give the message, or nil.
    private func requestedMessageId(_ body: Data?, wrappedInMessage: Bool) throws -> String? {
        try requestedMessage(body, wrappedInMessage: wrappedInMessage)["internetMessageId"] as? String
    }

    /// Every extended property the request sets, by property id.
    private func requestedProperties(_ body: Data?, wrappedInMessage: Bool) throws -> [String: String] {
        let message = try requestedMessage(body, wrappedInMessage: wrappedInMessage)
        let properties = message["singleValueExtendedProperties"] as? [[String: String]] ?? []
        var byId: [String: String] = [:]
        for property in properties {
            let id = try #require(property["id"])
            #expect(byId[id] == nil, "property \(id) is set twice")
            byId[id] = property["value"]
        }
        return byId
    }

    @Test("A send without files asks sendMail for the Outbox's Message-ID",
          arguments: ["<outbox-1@example.com>", "outbox-1@example.com"])
    func sendMailCarriesTheMessageId(messageId: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/sendMail", method: "POST", response: .status(202))

        try await provider(http).send(draft: draft(messageId: messageId))

        let send = try #require(http.recordedCalls().first { $0.url.contains("/sendMail") })
        let requested = try requestedMessageId(send.body, wrappedInMessage: true)
        #expect(requested == "<outbox-1@example.com>",
                "the sent copy must carry the id the optimistic Sent row is keyed by")
        #expect(requested.map(EmailFilter.normalizeMessageId) == EmailFilter.normalizeMessageId(messageId),
                "sync reads the copy's id into the same key the row holds")
    }

    @Test("A send with files creates its draft with the Outbox's Message-ID, then sends it")
    func sendWithFilesCarriesTheMessageId() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        ExchangeSentMessageIdHarness.registerDraftRoutes(http)

        try await provider(http).send(draft: draft(messageId: "<outbox-2@example.com>", files: [Self.file]))

        let calls = http.recordedCalls()
        let create = try #require(calls.first { $0.method == "POST" && $0.url.contains("/mailFolders/drafts/messages") })
        #expect(try requestedMessageId(create.body, wrappedInMessage: false) == "<outbox-2@example.com>")
        #expect(calls.contains { $0.method == "POST" && $0.url.contains("/messages/g1/send") },
                "the draft carrying the id is the message sent")
    }

    /// Every Outbox send carries a Message-ID, so every Outlook reply carries the
    /// id and its threading together.
    @Test("A reply carries its Message-ID, In-Reply-To and References, and nothing else, on both send routes",
          arguments: [false, true])
    func replyCarriesTheMessageIdAndItsThreading(withFiles: Bool) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/sendMail", method: "POST", response: .status(202))
        ExchangeSentMessageIdHarness.registerDraftRoutes(http)
        let reply = draft(
            messageId: "<reply-1@example.com>", files: withFiles ? [Self.file] : [],
            inReplyTo: "parent@example.com", references: ["<root@example.com>", "parent@example.com"])

        try await provider(http).send(draft: reply)

        let calls = http.recordedCalls()
        let carrier = try #require(withFiles
            ? calls.first(where: { $0.method == "POST" && $0.url.contains("/mailFolders/drafts/messages") })
            : calls.first(where: { $0.url.contains("/sendMail") }))
        #expect(try requestedMessageId(carrier.body, wrappedInMessage: !withFiles) == "<reply-1@example.com>")
        #expect(try requestedProperties(carrier.body, wrappedInMessage: !withFiles) == [
            "String 0x1042": "<parent@example.com>",
            "String 0x1039": "<root@example.com> <parent@example.com>",
        ], "the reply threads for its recipients only if In-Reply-To and References go with the id")
    }

    @Test("A draft save does not set the Message-ID")
    func draftSaveLeavesTheMessageIdToGraph() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        ExchangeSentMessageIdHarness.registerDraftRoutes(http)
        let saved = draft(messageId: "<draft-1@example.com>")

        _ = try await provider(http).saveDraft(saved, existingIdentity: nil, draftsFolderPath: "Drafts")
        _ = try await provider(http).saveDraft(saved, existingIdentity: .outlook(graphId: "g1"), draftsFolderPath: "Drafts")

        let calls = http.recordedCalls()
        let create = try #require(calls.first { $0.method == "POST" && $0.url.contains("/mailFolders/drafts/messages") })
        let createMessage = try requestedMessage(create.body, wrappedInMessage: false)
        #expect(createMessage["subject"] as? String == "Plan", "precondition: this is the draft's create")
        #expect(createMessage["internetMessageId"] == nil)
        let update = try #require(calls.first { $0.method == "PATCH" })
        let updateMessage = try requestedMessage(update.body, wrappedInMessage: false)
        #expect(updateMessage["subject"] as? String == "Plan", "precondition: this is the draft's update")
        #expect(updateMessage["internetMessageId"] == nil)
    }
}

/// The Outbox hands its claimed Message-ID to the provider. Driving the real
/// Outbox send for an Outlook account pins the whole chain: the id Graph is asked
/// for is the id the optimistic Sent row is keyed by, which is the claim's id.
@Suite("An Outlook Outbox send keys its Sent row by the id it asks Graph for", .serialized, .processGlobalState)
struct ExchangeOutboxSentMessageIdTests {

    @Test("The Outbox send asks Graph for the id its Sent row and claim hold, on both send routes",
          arguments: [false, true])
    func outboxSendAsksGraphForTheRowsId(withFiles: Bool) async throws {
        let accountId = "outlook-sent-id-\(UUID().uuidString)"
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "SentItems", role: .sent, pool: pool)

        let files = withFiles
            ? [DraftAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("file".utf8))]
            : []
        let messageId = "<outbox-claim-\(UUID().uuidString)@example.com>"
        var claimed = OutboxMessage(
            accountId: accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Outbox send", body: "Body", attachments: files))
        claimed.status = OutboxStatus.sending.rawValue
        claimed.sentMessageId = messageId
        try OutboxMessage.saveAttachments(files, dirName: claimed.id)
        defer { claimed.deleteAttachments() }
        let toInsert = claimed
        try await pool.write { db in try toInsert.insert(db) }

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/sendMail", method: "POST", response: .status(202))
        ExchangeSentMessageIdHarness.registerDraftRoutes(http)
        // The post-send Sent sync's listing reads which Sent rows exist the
        // moment it is asked for: the optimistic row the send left. This fake's
        // Sent folder is empty, so the row is read here, before that sync's
        // stale pass can act on it (it now keeps the row for a while, #548).
        let sentRowsAtListing = Mutex<[String?]?>(nil)
        let sentFolderId = "\(accountId):SentItems"
        http.register(path: Self.sentListingPath, method: "GET") { [pool] _ in
            let keys = (try? pool.read { db in
                try MessageHeader.filter(Column("folderId") == sentFolderId).fetchAll(db).map(\.rfc822MessageId)
            }) ?? []
            sentRowsAtListing.withLock { first in if first == nil { first = keys } }
            return .json(raw: #"{"value":[]}"#)
        }
        let provider = ExchangeProvider(userEmail: "\(accountId)@example.com", accessToken: { _ in "token" }, session: http.session)

        try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            await AccountManager.shared.sendClaimedOutboxMessageForTesting(claimed, messageId: messageId)
            // A finished send starts a Sent-folder sync on the account's work
            // queue without waiting for it. That sync uses this scenario's
            // session, so it must end before `http.close()` invalidates the
            // session: a request on an invalidated session raises an exception
            // Swift cannot catch, which ends the whole test process.
            let queue = try #require(await AccountManager.shared.workQueues[accountId])
            #expect(await Self.postSendSentSyncEnded(http: http, queue: queue, accountId: accountId),
                    "the post-send Sent sync reached the fake and finished")
        }

        let calls = http.recordedCalls()
        #expect(calls.contains { $0.url.contains(withFiles ? "/messages/g1/send" : "/sendMail") },
                "precondition: the message went out on the \(withFiles ? "files" : "sendMail") route")
        let carrier = try #require(withFiles
            ? calls.first(where: { $0.method == "POST" && $0.url.contains("/mailFolders/drafts/messages") })
            : calls.first(where: { $0.url.contains("/sendMail") }))
        let top = try #require(try JSONSerialization.jsonObject(with: carrier.body ?? Data()) as? [String: Any])
        let message = try #require(withFiles ? top : (top["message"] as? [String: Any]))
        let wireId = try #require(message["internetMessageId"] as? String,
                                  "the Outbox send must ask Graph for the claim's Message-ID")

        let rows = try #require(sentRowsAtListing.withLock { $0 }, "the post-send Sent sync listed the Sent folder")
        #expect(rows.count == 1, "the send leaves one optimistic Sent row")
        guard rows.count == 1 else { return }
        #expect(EmailFilter.normalizeMessageId(wireId) == rows[0],
                "sync replaces the row only with a Sent copy whose id matches the row's key")
        #expect(rows[0] == EmailFilter.normalizeMessageId(messageId),
                "the row is keyed by the claim's id, which a retry sends again")
    }

    /// Where Graph refuses an Outlook send: `sendMail` for a message without
    /// files, or, for one with files, the draft create or its `/send`.
    enum RefusedStep: String, CaseIterable, Sendable {
        case sendMail, draftCreate, draftSend
    }

    /// The Outbox parks a row as failed after its third counted refusal.
    private static let countedAttempts = 3
    private static let refusalStatus = 400

    @Test("A refused Outlook send asks Graph for the first claim's id on every attempt, and parks after its counted attempts",
          arguments: RefusedStep.allCases)
    func refusedSendKeepsItsIdAndParks(step: RefusedStep) async throws {
        let accountId = "outlook-refused-\(UUID().uuidString)"
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "SentItems", role: .sent, pool: pool)

        let files = step == .sendMail
            ? []
            : [DraftAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("file".utf8))]
        let queued = OutboxMessage(
            accountId: accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Refused send", body: "Body", attachments: files))
        try OutboxMessage.saveAttachments(files, dirName: queued.id)
        defer { queued.deleteAttachments() }
        try await pool.write { db in try queued.insert(db) }

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let refusal = FakeHTTP.CannedResponse.status(Self.refusalStatus)
        http.register(path: "/sendMail", method: "POST", response: step == .sendMail ? refusal : .status(202))
        http.register(path: "/mailFolders/drafts/messages", method: "POST",
                      response: step == .draftCreate ? refusal : .json(raw: #"{"id":"g1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
        http.register(path: "/messages/g1/attachments", method: "POST", response: .json(raw: #"{"id":"a1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/send", method: "POST", response: step == .draftSend ? refusal : .status(202))
        http.register(path: "/messages/g1", method: "DELETE", response: .status(204))
        let provider = ExchangeProvider(userEmail: "\(accountId)@example.com", accessToken: { _ in "token" }, session: http.session)

        // Each attempt is the drain's own pair: the claim, then the send of the
        // row the claim left, with the id the claim stored.
        var claimIds: [String?] = []
        var afterAttempts: [OutboxMessage] = []
        try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            for _ in 0..<Self.countedAttempts {
                #expect(await AccountManager.shared.atomicClaimForTesting(queued),
                        "a refusal leaves the row claimable until it is parked")
                let claimed = try #require(try await pool.read { db in try OutboxMessage.fetchOne(db, key: queued.id) })
                claimIds.append(claimed.sentMessageId)
                let messageId = try #require(claimed.sentMessageId, "the claim stores the id it sends under")
                await AccountManager.shared.sendClaimedOutboxMessageForTesting(claimed, messageId: messageId)
                afterAttempts.append(try #require(try await pool.read { db in try OutboxMessage.fetchOne(db, key: queued.id) }))
            }
        }

        let firstId = try #require(claimIds.first ?? nil)
        #expect(claimIds.allSatisfy { $0 == firstId }, "every claim reuses the first claim's Message-ID")
        let carriers = http.recordedCalls().filter {
            $0.method == "POST" && $0.url.contains(step == .sendMail ? "/sendMail" : "/mailFolders/drafts/messages")
        }
        #expect(carriers.count == Self.countedAttempts, "each attempt reached Graph once")
        for carrier in carriers {
            let top = try #require(try JSONSerialization.jsonObject(with: carrier.body ?? Data()) as? [String: Any])
            let message = try #require(step == .sendMail ? (top["message"] as? [String: Any]) : top)
            #expect((message["internetMessageId"] as? String).map(EmailFilter.normalizeMessageId)
                        == EmailFilter.normalizeMessageId(firstId),
                    "every attempt asks Graph for the first claim's id")
        }

        #expect(afterAttempts.map(\.retryCount) == Array(1...Self.countedAttempts), "each refusal is counted")
        #expect(afterAttempts.map(\.outboxStatus)
                    == Array(repeating: OutboxStatus.queued, count: Self.countedAttempts - 1) + [.failed],
                "the row is retried until its last counted attempt, then shown as failed")
        #expect(afterAttempts.allSatisfy { $0.sentAt == nil && $0.sentMessageId == firstId },
                "a refused row is never marked sent and keeps its id for Retry")
        let sentRows = try await pool.read { db in
            try MessageHeader.filter(Column("folderId") == "\(accountId):SentItems").fetchCount(db)
        }
        #expect(sentRows == 0, "a refused send leaves no Sent row")
    }

    // MARK: - The Sent row while Graph files its copy (#548)

    /// What a send through `sendWithSentListing` leaves for its checks.
    struct SentContext {
        let pool: DatabasePool
        let accountId: String
        let provider: ExchangeProvider
        /// The claim's Message-ID, which the Sent row is keyed by.
        let rfc822: String
        /// The Sent placeholder's message id (`sent-<outbox id>`).
        let placeholderId: String
        var sentFolderId: String { "\(accountId):SentItems" }
        /// When the send started and when its post-send Sent sync had ended.
        let sendStarted: Date
        let syncEnded: Date

        func sentRows() async throws -> [MessageHeader] {
            try await pool.read { db in
                try MessageHeader.filter(Column("folderId") == sentFolderId).fetchAll(db)
            }
        }
    }

    /// Sends one message without files through the real Outbox for an Outlook
    /// account whose Sent listing answers with `listed` (the messages Graph lists
    /// in Sent Items), waits for the post-send Sent sync to end, then runs `then`
    /// with the provider still registered. The send names no Sent copy, as
    /// Graph's never does, so the Sent row is the placeholder. The placeholder's
    /// shield entry is ended before returning, so no later test sees it.
    private static func sendWithSentListing(
        listed: @escaping @Sendable (_ rfc822: String) -> [[String: Any]],
        then: (SentContext) async throws -> Void
    ) async throws {
        let accountId = "outlook-sent-placeholder-\(UUID().uuidString)"
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "SentItems", role: .sent, pool: pool)

        let rfc822 = "<outbox-claim-\(UUID().uuidString)@example.com>"
        var claimed = OutboxMessage(
            accountId: accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Outbox send", body: "Body"))
        claimed.status = OutboxStatus.sending.rawValue
        claimed.sentMessageId = rfc822
        let toInsert = claimed
        try await pool.write { db in try toInsert.insert(db) }
        let placeholderId = AccountManager.sentPlaceholderMessageId(outboxId: claimed.id)

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/sendMail", method: "POST", response: .status(202))
        http.register(path: sentListingPath, method: "GET") { _ in
            let body = (try? JSONSerialization.data(withJSONObject: ["value": listed(rfc822)])) ?? Data()
            return .json(raw: String(decoding: body, as: UTF8.self))
        }
        let provider = ExchangeProvider(userEmail: "\(accountId)@example.com", accessToken: { _ in "token" }, session: http.session)

        let sendStarted = Date()
        try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            await AccountManager.shared.sendClaimedOutboxMessageForTesting(claimed, messageId: rfc822)
            // The post-send Sent sync must end before `http.close()` (see
            // `outboxSendAsksGraphForTheRowsId`).
            let queue = try #require(await AccountManager.shared.workQueues[accountId])
            #expect(await postSendSentSyncEnded(http: http, queue: queue, accountId: accountId),
                    "the post-send Sent sync reached the fake and finished")
            let context = SentContext(
                pool: pool, accountId: accountId, provider: provider, rfc822: rfc822,
                placeholderId: placeholderId, sendStarted: sendStarted, syncEnded: Date())
            do {
                try await then(context)
            } catch {
                await AccountManager.shared.recordRecentlyCompleted(messageIds: [placeholderId], ttl: 0)
                throw error
            }
            await AccountManager.shared.recordRecentlyCompleted(messageIds: [placeholderId], ttl: 0)
        }
    }

    /// Graph's Sent Items copy of the send: its own id, the Message-ID the send
    /// asked for.
    private static func graphSentCopy(id: String, rfc822: String) -> [String: Any] {
        [
            "id": id,
            "subject": "Outbox send",
            "from": ["emailAddress": ["name": "Owner", "address": "owner@example.com"]],
            "toRecipients": [["emailAddress": ["name": "Recipient", "address": "recipient@example.com"]]],
            "ccRecipients": [], "bccRecipients": [], "replyTo": [],
            "receivedDateTime": Date().iso8601String(),
            "sentDateTime": Date().iso8601String(),
            "isRead": true,
            "flag": ["flagStatus": "notFlagged"],
            "hasAttachments": false,
            "internetMessageId": rfc822,
            "conversationId": "conversation-\(id)",
            "categories": [],
            "bodyPreview": "Body",
            "parentFolderId": "SentItems",
        ]
    }

    @Test("A just-sent Outlook message keeps its Sent row through a post-send listing that does not list Graph's copy yet")
    func sentRowSurvivesTheListingBeforeGraphFilesItsCopy() async throws {
        try await Self.sendWithSentListing(listed: { _ in [] }) { sent in
            let rows = try await sent.sentRows()
            #expect(rows.map(\.messageId) == [sent.placeholderId],
                    "the Sent row stays until Graph lists its copy; it vanished until a later sync (#548)")
            #expect(rows.first?.rfc822MessageId == EmailFilter.normalizeMessageId(sent.rfc822),
                    "the row is still keyed by the Message-ID Graph's copy will carry")
        }
    }

    @Test("The Sent row's shield lasts the configured two minutes from the send's finish")
    func sentRowShieldLastsTwoMinutes() async throws {
        #expect(SyncConfig.sentPlaceholderProtectionSeconds == 120, "two minutes (owner 2026-12-21)")
        try await Self.sendWithSentListing(listed: { _ in [] }) { sent in
            let entry = await AccountManager.shared.recentlyCompleted[sent.placeholderId]
            let expiry = try #require(entry, "the finished send shields its Sent placeholder")
            let window = SyncConfig.sentPlaceholderProtectionSeconds
            #expect(expiry >= sent.sendStarted.addingTimeInterval(window),
                    "the shield is counted from the send's finish, not from before it")
            #expect(expiry <= sent.syncEnded.addingTimeInterval(window),
                    "the shield ends two minutes after the send finished")
        }
    }

    @Test("Once the shield ends, a listing still without Graph's copy removes the Sent row, as before")
    func sentRowGoesOnceTheShieldEnds() async throws {
        try await Self.sendWithSentListing(listed: { _ in [] }) { sent in
            let before = try await sent.sentRows().map(\.messageId)
            #expect(before == [sent.placeholderId], "precondition: the row survived the post-send listing")
            await AccountManager.shared.recordRecentlyCompleted(messageIds: [sent.placeholderId], ttl: 0)
            let folder = try #require(try await sent.pool.read { db in try Folder.fetchOne(db, key: sent.sentFolderId) })
            _ = try await AccountManager.shared.syncEngine.syncFolderMessages(folder: folder, provider: sent.provider)
            let after = try await sent.sentRows()
            #expect(after.isEmpty, "a copy Graph never lists does not keep its placeholder for good")
        }
    }

    @Test("A post-send listing that lists Graph's copy swaps the Sent row for it, shield or not")
    func listedCopyReplacesTheSentRow() async throws {
        let copyId = "graph-sent-copy-1"
        try await Self.sendWithSentListing(listed: { rfc822 in [Self.graphSentCopy(id: copyId, rfc822: rfc822)] }) { sent in
            let shield = await AccountManager.shared.recentlyCompleted[sent.placeholderId]
            #expect(shield != nil, "precondition: the shield is on")
            let rows = try await sent.sentRows()
            #expect(rows.map(\.messageId) == [copyId],
                    "one Sent row, Graph's copy, with no placeholder left beside it")
            #expect(rows.first?.rfc822MessageId == EmailFilter.normalizeMessageId(sent.rfc822))
        }
    }

    private static let sentListingPath = "/mailFolders/SentItems/messages"

    private static let settleAttempts = 500
    private static let settleInterval = Duration.milliseconds(10)

    /// True once the post-send Sent sync has begun (its listing request reached
    /// the fake) and ended. That listing runs inside the account's sync turn, not
    /// in a work-queue slot, and the fake records its request before the answer
    /// is applied: so once the request is seen, this takes the account's turn
    /// once, which it gets only after the listing's write has committed. The
    /// work queue is idle too (nothing else of the send still running).
    /// Checking the request first closes the start race: everything is also
    /// idle before the unstructured sync has been scheduled at all.
    private static func postSendSentSyncEnded(
        http: FakeHTTP.Scenario, queue: ProviderWorkQueue, accountId: String
    ) async -> Bool {
        for _ in 0..<settleAttempts {
            let began = http.recordedCalls().contains { $0.method == "GET" && $0.url.contains(sentListingPath) }
            if began {
                await AccountManager.shared.syncEngine.oneSyncAtATime(accountId: accountId) {}
                let idle = await queue.activeOperations == 0
                let empty = await queue.waitingCount == 0
                if idle && empty { return true }
            }
            try? await Task.sleep(for: settleInterval)
        }
        return false
    }
}

/// Graph routes for a draft create, its files, and its send.
private enum ExchangeSentMessageIdHarness {
    static func registerDraftRoutes(_ http: FakeHTTP.Scenario) {
        http.register(path: "/mailFolders/drafts/messages", method: "POST", response: .json(raw: #"{"id":"g1"}"#, statusCode: 201))
        http.register(path: "/messages/g1", method: "PATCH", response: .json(raw: #"{"id":"g1"}"#))
        http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
        http.register(path: "/messages/g1/attachments", method: "POST", response: .json(raw: #"{"id":"a1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/send", method: "POST", response: .status(202))
    }
}
