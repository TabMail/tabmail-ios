/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #2007: a Gmail draft that is deleted or sent leaves the Drafts list with the write that queues its removal, and
/// comes back if Gmail still has it. #1696: the draft of an email that waits in the Outbox isn't deleted from Drafts.
@Suite("Deleting a draft and its entry in the Drafts list (#2007, #1696)", .serialized, .processGlobalState)
@MainActor
struct DraftEntryDeletionTests {
    typealias World = ChangeApplyTests.World
    typealias Fixture = DraftsGoneFromServerTests

    /// `ChangeApplyTests.withWorld` for a test on the main actor.
    nonisolated private static func withWorld(_ body: @MainActor @Sendable (World) async throws -> Void) async throws {
        try await ChangeApplyTests.withWorld(body)
    }

    /// Runs `body` with a mail server of `kind` that refuses to delete a draft; what the server was asked.
    @discardableResult
    private func withRefusingServer(
        _ w: World, _ kind: Fixture.Kind = .gmail, _ body: () async throws -> Void
    ) async throws -> [String] {
        let http = FakeHTTP.Scenario()
        http.register(path: Fixture.path(kind), method: "DELETE", response: .status(400))
        var asked: [String] = []
        try await EscapedDrainTransport.withProviderAndTransport(
            accountId: w.accountId, provider: Fixture.provider(kind, http), transport: http, pool: w.pool
        ) {
            try await body()
            // Closing the server forgets what it was asked.
            try await EscapedDrainTransport.awaitPendingQueueSettled(pool: w.pool)
            asked = http.servedCallSequence()
        }
        return asked
    }

    private func removals(_ w: World) throws -> [[String]] {
        try w.pool.read { db in
            try PendingOperation.fetchAll(db).filter { $0.type == .deleteDraft }.map(\.messageIds)
        }
    }

    private func isListed(_ w: World, _ messageId: String) throws -> Bool {
        try w.row(messageId, in: w.draftsId) != nil
    }

    private func insertOutbox(_ w: World, draftId: String, change: (inout OutboxMessage) -> Void = { _ in }) throws -> String {
        var email = OutboxMessage(
            accountId: w.accountId, draft: DraftMessage(to: ["a@example.com"], subject: "Plan", body: "x"))
        email.draftId = draftId
        email.instanceEpoch = "E1"
        change(&email)
        let row = email
        try w.pool.write { db in try row.insert(db) }
        return row.id
    }

    private func draftsList(_ w: World) throws -> InboxViewModel {
        InboxViewModel(folders: [try #require(try w.pool.read { db in try Folder.fetchOne(db, key: w.draftsId) })])
    }

    // MARK: - #2007

    @Test("A discarded Gmail draft leaves the list at once; if Gmail refuses, the removal waits and the next full reading shows the draft again")
    func discardedGmailDraft() async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, .gmail)
            try w.insertRow("m2", in: w.draftsId, path: "Drafts")

            let asked = try await withRefusingServer(w) {
                let outcome = await ComposeDraftDiscard.run(
                    .wholeDraft, draftId: draft.id, epoch: "E1", readState: .loaded, isSavingDraft: false,
                    isSending: false, agentSendFence: ComposeAgentSendFence())
                #expect(outcome == .dismiss)
                let listed = [try isListed(w, "m1"), try isListed(w, "m2")]
                #expect(listed == [false, true], "another draft's entry stays")
            }

            #expect(asked.contains { $0.hasPrefix("DELETE") && $0.hasSuffix("/drafts/r1") }, "control: Gmail was asked: \(asked)")
            #expect(asked.allSatisfy { !$0.contains("m1") }, "Gmail deletes by the draft's own id only: \(asked)")
            #expect(try removals(w) == [["r1"]], "it is tried again")

            await w.mock.setFetchMessagesResult([ChangeApplyTests.info("m1"), ChangeApplyTests.info("m2")])
            let folder = try #require(try await w.pool.read { db in try Folder.fetchOne(db, key: w.draftsId) })
            _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: w.mock)
            #expect(try isListed(w, "m1"), "Gmail still has it")
        }
    }

    /// The entries a search for `word` finds. It follows once the write is committed, so `expected` is waited for.
    private func found(_ word: String, expected: Set<String>) async throws -> Set<String> {
        var found: Set<String> = []
        for _ in 0..<200 {
            found = Set(try await SearchIndex.shared.keywordSearch(query: word).map(\.contentKey.rawValue))
            if found == expected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return found
    }

    @Test("A search for a word of a removed draft no longer finds it, and still finds another draft", arguments: Fixture.Kind.allCases)
    func removedDraftLeavesSearch(kind: Fixture.Kind) async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, kind)
            try w.insertRow("m2", in: w.draftsId, path: "Drafts")
            let removed = try Fixture.entry(w, kind).id
            let other = try #require(try w.row("m2", in: w.draftsId)).id
            let word = "zebra\(UUID().uuidString.prefix(8).lowercased())"
            for entry in [removed, other] {
                _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                    contentKey: ContentKey(rawValue: entry), headerId: entry, messageId: "x", subject: "Plan",
                    from: "owner@example.com", to: "alice@example.com", dateMs: Int64(Date().timeIntervalSince1970 * 1000))])
                try await SearchIndex.shared.updateBody(contentKey: ContentKey(rawValue: entry), body: "Bring the \(word) along")
            }
            let before = try await found(word, expected: [removed, other])
            #expect(before == [removed, other], "control")

            let serverId = try #require(draft.serverDraftId)
            let identity: DraftDeleteIdentity = switch kind {
            case .gmail: .gmail(resourceId: serverId)
            case .outlook: .outlook(graphId: serverId)
            case .imap: .imap(folder: "Drafts", uidValidity: Fixture.epoch, uid: Int(serverId) ?? 0)
            }
            _ = try await w.pool.write { db in
                try AccountManager.admitDraftDelete(
                    identity: identity, gmailEntryId: draft.serverDraftMessageId, accountId: w.accountId, folderPath: "Drafts",
                    draftId: draft.id, instanceEpoch: "E1", deleteOwnedLocalDraft: true, db: db)
            }

            let after = try await found(word, expected: [other])
            #expect(after == [other])
            try await SearchIndex.shared.removeMessages(contentKeys: [ContentKey(rawValue: other)])
        }
    }

    /// Who knows the message that holds a sent draft. Saved again since the Send, the Outbox knows an older one.
    /// `outboxNotTheDraft`: the draft is still here and doesn't know it.
    enum KnownBy: CaseIterable, Sendable { case draft, outbox, outboxNotTheDraft, bothOutboxOlder }

    @Test("The draft of an email Gmail has sent leaves the list with its removal", arguments: KnownBy.allCases)
    func sentGmailDraft(knownBy: KnownBy) async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, .gmail)
            if knownBy == .outbox { try await w.pool.write { db in _ = try Draft.deleteOne(db, key: draft.id) } }
            if knownBy == .outboxNotTheDraft {
                try await w.pool.write { db in
                    try db.execute(sql: "UPDATE draft SET serverDraftMessageId = NULL WHERE id = ?", arguments: [draft.id])
                    #expect(db.changesCount == 1, "control")
                }
            }
            let outboxId = try insertOutbox(w, draftId: draft.id) {
                $0.status = OutboxStatus.sending.rawValue
                $0.sentAt = Date()
                $0.appendedToSent = true
                $0.sentMessageId = "sent@example.com"
                if knownBy != .draft {
                    $0.serverDraftId = "r1"
                    $0.serverDraftGmailMessageId = knownBy == .bothOutboxOlder ? "m0" : "m1"
                }
            }
            try #require(await OutboxDrainLatch.waitForClear())

            try await withRefusingServer(w) {
                await AccountManager.shared.reconcileOutbox()
                let left = try await w.pool.read { db in try OutboxMessage.fetchOne(db, key: outboxId) }
                #expect(left == nil, "control: the send was finished")
                #expect(try !isListed(w, "m1"))
            }
            #expect(try removals(w) == [["r1"]])
            #expect(try !Fixture.isHeld(w, draft))
            DraftAttachmentStorage.deleteAttachments(dirName: try #require(draft.attachmentsDirName))
        }
    }

    // MARK: - #1696

    /// Which of its entries the draft is deleted by.
    enum Entry: CaseIterable, Sendable { case server, placeholder }

    /// The entry the user swipes; `placeholder` is the one a save on this phone made.
    private func entry(_ w: World, _ draft: Draft, _ kind: Fixture.Kind, _ entry: Entry) throws -> MessageHeader {
        guard entry == .placeholder else { return try Fixture.entry(w, kind) }
        let id = PendingOperation.draftPlaceholderMessageId(draftId: draft.id, instanceEpoch: draft.instanceEpoch)
        try w.insertRow(id, in: w.draftsId, path: "Drafts")
        return try #require(try w.row(id, in: w.draftsId))
    }

    private func notice(_ list: InboxViewModel, _ refused: [String]) -> String? {
        DraftDeleteRefusalNotice.text(refused: refused, outboxHeld: list.outboxHeldDrafts, isDraftsContext: true)
    }

    @Test("A draft whose email waits in the Outbox isn't deleted, and the list says where to cancel it",
          arguments: Fixture.Kind.allCases, Entry.allCases)
    func draftHeldByTheOutbox(kind: Fixture.Kind, entry: Entry) async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, kind)
            let row = try self.entry(w, draft, kind, entry)
            _ = try insertOutbox(w, draftId: draft.id)
            let list = try draftsList(w)

            let asked = try await withRefusingServer(w, kind) {
                #expect(await !list.delete(row.id, stamp: list.displayStamp))
                #expect(await list.deleteThread([row.id], stamp: list.displayStamp) == [row.id])
            }

            #expect(asked.isEmpty)
            #expect(notice(list, [row.id]) == "This draft is in the Outbox. Cancel it there to delete it.")
            #expect(try isListed(w, row.messageId))
            #expect(try removals(w).isEmpty)
            try Fixture.expect(w, draft, isHeld: true, "held by the Outbox")
        }
    }

    @Test("While the Outbox can't be read, no draft is deleted")
    func unreadableOutbox() async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, .gmail)
            let row = try Fixture.entry(w, .gmail)
            let list = try draftsList(w)
            try await withRefusingServer(w) {
                try await w.pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE outboxMessage RENAME TO outboxMessageAway") }

                let isDeleted = await list.delete(row.id, stamp: list.displayStamp)

                try await w.pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE outboxMessageAway RENAME TO outboxMessage") }
                #expect(!isDeleted)
                #expect(list.outboxHeldDrafts.isEmpty, "the Outbox isn't named as the reason")
                #expect(try isListed(w, "m1"))
                #expect(try removals(w).isEmpty)
                try Fixture.expect(w, draft, isHeld: true, "nothing was read")

                #expect(await list.delete(row.id, stamp: list.displayStamp), "control: with a readable Outbox it is deleted")
                #expect(try !isListed(w, "m1"))
            }
        }
    }

    @Test("Once its email is cancelled the draft is deleted with both its entries, whatever else waits in the Outbox")
    func draftReleasedByTheOutbox() async throws {
        try await Self.withWorld { w in
            let draft = try Fixture.insertDraft(w, .gmail)
            let other = try Fixture.insertDraft(w, .outlook, id: "new:other")
            let row = try entry(w, draft, .gmail, .placeholder)
            let outboxId = try insertOutbox(w, draftId: draft.id)
            _ = try insertOutbox(w, draftId: other.id)
            let list = try draftsList(w)

            try await withRefusingServer(w) {
                #expect(await !list.delete(row.id, stamp: list.displayStamp), "control")
                #expect(list.outboxHeldDrafts == [row.id])
                try await w.pool.write { db in _ = try OutboxMessage.deleteOne(db, key: outboxId) }
                #expect(await list.delete(row.id, stamp: list.displayStamp))
                #expect(list.outboxHeldDrafts.isEmpty)
                #expect(try !isListed(w, row.messageId))
                #expect(try !isListed(w, "m1"))
            }
            #expect(try removals(w) == [["r1"]])
            try Fixture.expect(w, draft, isHeld: false, "deleted")
            try Fixture.expect(w, other, isHeld: true, "another draft")
        }
    }
}
