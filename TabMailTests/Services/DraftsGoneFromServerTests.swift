/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Opens a compose for `draftId` the first time a statement containing `marker` runs after `arm()`.
private final class LateCompose: Sendable {
    private let armed = Mutex(false)
    private let fired = Mutex(false)
    private let draftId: String
    private let marker: String

    init(draftId: String, marker: String) {
        self.draftId = draftId
        self.marker = marker
    }

    var didFire: Bool { fired.withLock { $0 } }
    func arm() { armed.withLock { $0 = true } }

    func observe(_ sql: String) {
        guard sql.contains(marker) else { return }
        let fires = armed.withLock { flag -> Bool in
            defer { flag = false }
            return flag
        }
        guard fires else { return }
        DraftSessionRegistry.shared.register(draftId)
        fired.withLock { $0 = true }
    }
}

/// #1685. THE INVARIANT: a draft that is gone from the mail server is removed on the phone with its chat and its
/// files, and nothing the server doesn't hold is ever removed: not a draft with words of its own, not one that is
/// open or that an email in the Outbox needs, and never on an answer that isn't a clear "gone".
@Suite("Drafts gone from the server (#1685)", .serialized, .processGlobalState)
struct DraftsGoneFromServerTests {
    typealias World = ChangeApplyTests.World

    enum Kind: String, CaseIterable, Sendable { case gmail, outlook, imap }
    static let epoch = 41_001

    /// The id the draft's entry has in the Drafts list.
    static func entryId(_ kind: Kind) -> String {
        switch kind {
        case .gmail: "m1"
        case .outlook: "g1"
        case .imap: "7"
        }
    }

    static func provider(_ kind: Kind, _ http: FakeHTTP.Scenario) -> any EmailProvider {
        switch kind {
        case .gmail: GmailProvider(userEmail: "owner@example.com", accessToken: { _ in "token" }, session: http.session)
        case .outlook: ExchangeProvider(userEmail: "owner@example.com", accessToken: { _ in "token" }, session: http.session)
        // Never connected: with the entry the draft is gone, and nothing is asked.
        case .imap: IMAPProvider(host: "127.0.0.1", port: 1, username: "owner", password: "none",
                                 smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        }
    }

    /// A draft whose words are all on the server, with a chat turn and a file, and its entry in the Drafts list.
    @discardableResult
    static func insertDraft(_ w: World, _ kind: Kind, status: String? = "pushed", id: String = "new:gone") throws -> Draft {
        var draft = Draft(
            id: id, accountId: w.accountId,
            toJSON: Draft.encodeStringArray(["alice@example.com"]), ccJSON: "[]", bccJSON: "[]",
            subject: "Plan", body: "phone words", replyToId: nil, isForward: false, editHistoryJSON: nil,
            createdAt: 1, updatedAt: 2, serverDraftId: kind == .gmail ? "r1" : entryId(kind), serverPushStatus: status,
            rfc822MessageId: nil, attachmentsDirName: DraftAttachmentStorage.newStagingDirName())
        draft.instanceEpoch = "E1"
        if kind == .gmail { draft.serverDraftMessageId = "m1" }
        if kind == .imap {
            draft.serverDraftFolderPath = "Drafts"
            draft.serverDraftUidValidity = epoch
        }
        try DraftAttachmentStorage.saveAttachments(
            [DraftAttachment(filename: "plan.pdf", mimeType: "application/pdf", data: Data([1, 2]))],
            dirName: try #require(draft.attachmentsDirName))
        try w.insertRow(entryId(kind), in: w.draftsId, path: "Drafts")
        let row = draft
        try w.pool.write { db in
            try row.insert(db)
            try ChatTurn(
                id: "turn-\(id)", timestamp: 1, role: "user", content: "compose_edit", userMessage: "shorter",
                type: "normal", chars: 7, renderedContent: nil, sessionId: "compose:\(id)",
                remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil).insert(db)
            if kind == .imap {
                try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = ?", arguments: [epoch])
                try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = ?", arguments: [epoch])
            }
        }
        return row
    }

    static func entry(_ w: World, _ kind: Kind) throws -> MessageHeader {
        try #require(try w.row(entryId(kind), in: w.draftsId))
    }

    static func isHeld(_ w: World, _ draft: Draft) throws -> Bool {
        try w.pool.read { db in try Draft.fetchOne(db, key: draft.id) != nil }
    }

    /// Everything of the draft is there, or nothing is: a half-removed draft fails.
    static func expect(_ w: World, _ draft: Draft, isHeld held: Bool, _ what: Comment) throws {
        let turns = try w.pool.read { db in try ChatTurn.filter(Column("sessionId") == "compose:\(draft.id)").fetchCount(db) }
        let files = (try? DraftAttachmentStorage.loadAttachments(dirName: draft.attachmentsDirName).count) ?? 0
        let isRow = try isHeld(w, draft)
        #expect(isRow == held, what)
        #expect(turns == (held ? 1 : 0), what)
        #expect(files == (held ? 1 : 0), what)
        DraftAttachmentStorage.deleteAttachments(dirName: try #require(draft.attachmentsDirName))
    }

    static func withProvider(_ w: World, _ provider: any EmailProvider, _ body: () async throws -> Void) async throws {
        await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: provider)
        do { try await body() } catch {
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            throw error
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
    }

    static func remove(_ w: World, _ entries: [MessageHeader]) async {
        await DraftStore.removeDraftsGoneFromServer(
            entries: entries, accountId: w.accountId, dbPool: PrioritizedDatabase(pool: w.pool))
    }

    /// The removal runs beside the sync that found the entry gone.
    static func waitUntilGone(_ w: World, _ draft: Draft) async throws {
        for _ in 0..<200 where try isHeld(w, draft) { try await Task.sleep(for: .milliseconds(25)) }
    }

    // MARK: - Which draft an entry stands for

    @Test("A draft goes with its entry, its chat and its files; only Gmail is asked, once", arguments: Kind.allCases)
    func goneIsRemoved(kind: Kind) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, kind)
            let entry = try Self.entry(w, kind)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/drafts/r1", method: "GET", response: .status(404))
            try await Self.withProvider(w, Self.provider(kind, http)) { await Self.remove(w, [entry]) }
            try Self.expect(w, draft, isHeld: false, "gone from the server")
            #expect(http.recordedCalls().count == (kind == .gmail ? 1 : 0))
        }
    }

    @Test("A Gmail draft saved again elsewhere has a new message, and a question without an answer isn't a no: both stay",
          arguments: ["saved again", "server error", "offline", "no account connection"])
    func gmailDraftThatIsNotProvenGoneStays(answer: String) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .gmail)
            let entry = try Self.entry(w, .gmail)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let response: FakeHTTP.CannedResponse = switch answer {
            case "saved again": .json(raw: #"{"id":"r1","message":{"id":"m2"}}"#)
            case "server error": .status(500)
            default: .transportError(.notConnectedToInternet)
            }
            http.register(path: "/drafts/r1", method: "GET", response: response)
            if answer == "no account connection" {
                await Self.remove(w, [entry])
            } else {
                try await Self.withProvider(w, Self.provider(.gmail, http)) { await Self.remove(w, [entry]) }
                #expect(!http.recordedCalls().isEmpty, "control: Gmail was asked")
            }
            try Self.expect(w, draft, isHeld: true, "\(answer)")
        }
    }

    @Test("An entry that is another message's removes no draft",
          arguments: ["other id", "other folder", "other UIDVALIDITY", "UIDVALIDITY not known", "draft without one", "other account"])
    func anotherMessagesEntryRemovesNothing(difference: String) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .imap)
            var entry = try Self.entry(w, .imap)
            switch difference {
            case "other id": entry.messageId = "8"
            case "other folder": entry.folderPath = "Archive"
            case "other UIDVALIDITY": entry.observedUidValidity = Self.epoch + 1
            case "UIDVALIDITY not known": entry.observedUidValidity = nil
            case "draft without one":
                entry.observedUidValidity = nil
                try await w.pool.write { db in try db.execute(sql: "UPDATE draft SET serverDraftUidValidity = NULL") }
            default: entry.accountId = "someone-else"
            }
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let removed = entry
            try await Self.withProvider(w, Self.provider(.imap, http)) { await Self.remove(w, [removed]) }
            try Self.expect(w, draft, isHeld: true, "\(difference)")
        }
    }

    // MARK: - What is never removed

    @Test("A draft with words that aren't on the server stays, and its server copy isn't even asked about",
          arguments: [nil, "dirty", "pushing", "unconfirmed"])
    func wordsNotUploadedStay(status: String?) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .gmail, status: status)
            let entry = try Self.entry(w, .gmail)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/drafts/r1", method: "GET", response: .status(404))
            try await Self.withProvider(w, Self.provider(.gmail, http)) { await Self.remove(w, [entry]) }
            #expect(http.recordedCalls().isEmpty)
            let removed = try await DraftStore.removeGoneFromServer(draft, dbPool: PrioritizedDatabase(pool: w.pool))
            #expect(!removed)
            try Self.expect(w, draft, isHeld: true, "status \(status ?? "none")")
        }
    }

    @Test("A draft that changed after it was judged stays", arguments: ["new words", "taken over", "uploaded again"])
    func aDraftChangedMeanwhileStays(change: String) async throws {
        try await ChangeApplyTests.withWorld { w in
            let judged = try Self.insertDraft(w, .outlook)
            try await w.pool.write { db in
                var row = judged
                switch change {
                case "new words":
                    row.body = "newer words"
                    row.updatedAt = 3
                    _ = try DraftStore.applySave(row, db: db)
                case "taken over":
                    _ = try DraftStore.admitSave(row, newEpoch: "E2", expectedPredecessor: "E1", db: db)
                default:
                    row.serverDraftId = "g2"
                    try row.update(db)
                }
            }
            let removed = try await DraftStore.removeGoneFromServer(judged, dbPool: PrioritizedDatabase(pool: w.pool))
            #expect(!removed)
            try Self.expect(w, judged, isHeld: true, "\(change)")
        }
    }

    @Test("An open draft and one an email in the Outbox needs stay; the compose that asks may itself be open",
          arguments: ["open", "in the Outbox", "asked by its own compose", "open twice"])
    func openOrQueuedDraftsStay(state: String) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .outlook)
            let opens = switch state {
            case "open", "asked by its own compose": 1
            case "open twice": 2
            default: 0
            }
            for _ in 0..<opens { DraftSessionRegistry.shared.register(draft.id) }
            defer { for _ in 0..<opens { DraftSessionRegistry.shared.unregister(draft.id) } }
            if state == "in the Outbox" {
                var email = OutboxMessage(accountId: w.accountId, draft: DraftMessage(to: ["a@example.com"], subject: "Plan", body: "x"))
                email.draftId = draft.id
                let row = email
                try await w.pool.write { db in try row.insert(db) }
            }
            let isOwn = state == "asked by its own compose"
            let removed = try await DraftStore.removeGoneFromServer(
                draft, openHere: isOwn || state == "open twice" ? 1 : 0, dbPool: PrioritizedDatabase(pool: w.pool))
            #expect(removed == isOwn)
            try Self.expect(w, draft, isHeld: !isOwn, "\(state)")
        }
    }

    @Test("A compose that opens the draft while it is being removed keeps it")
    func aComposeOpeningDuringTheRemovalKeepsTheDraft() async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .outlook)
            let late = LateCompose(draftId: draft.id, marker: "DELETE FROM \"draft\"")
            defer { if late.didFire { DraftSessionRegistry.shared.unregister(draft.id) } }
            try await w.pool.write { db in db.trace(options: .statement) { late.observe($0.description) } }
            late.arm()
            let removed = try await DraftStore.removeGoneFromServer(draft, dbPool: PrioritizedDatabase(pool: w.pool))
            #expect(late.didFire, "control: the compose opened inside the write")
            #expect(!removed)
            try Self.expect(w, draft, isHeld: true, "opened during the removal")
        }
    }

    // MARK: - Every sync that takes an entry off the Drafts list

    enum SyncPath: String, CaseIterable, Sendable { case changes, countCheck, listing }

    @Test("Each way a sync removes an entry from the Drafts list removes the draft too", arguments: SyncPath.allCases)
    func everySyncPathRemovesTheDraft(path: SyncPath) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .outlook)
            let kept = try Self.insertDraft(w, .gmail, id: "new:kept")
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            try await Self.withProvider(w, Self.provider(.outlook, http)) {
                let folder = try #require(try await w.pool.read { db in try Folder.fetchOne(db, key: w.draftsId) })
                switch path {
                case .changes:
                    let draftsId = w.draftsId
                    await w.script([{ _, request in ChangeApplyTests.tracked(request, removals: [draftsId: ["g1"]]) }])
                    try await w.pass()
                case .countCheck:
                    let removed = try await SyncEngine().deleteServerConfirmedDeletions(folder: folder, ids: ["g1"], reason: "test", answerEpoch: nil)
                    #expect(removed == 1)
                case .listing:
                    // The whole folder, without the draft's entry.
                    await w.mock.setFetchMessagesResult([ChangeApplyTests.info("m1")])
                    _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: w.mock)
                }
                #expect(try w.row("g1", in: w.draftsId) == nil, "control: the sync removed the entry")
                try await Self.waitUntilGone(w, draft)
            }
            try Self.expect(w, draft, isHeld: false, "\(path)")
            try Self.expect(w, kept, isHeld: true, "its entry is still listed")
        }
    }

    @Test("A folder that left the server's list, renamed perhaps, takes no draft with it")
    func aVanishedDraftsFolderIsNoProof() async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .outlook)
            let entry = try Self.entry(w, .outlook)
            let accountId = w.accountId, draftsId = w.draftsId
            let deleted = try await w.pool.write { db in
                try SyncEngine.deleteConfirmedGhostHeadersReportingProtected(
                    folderId: draftsId, folderPath: "Drafts", accountId: accountId, folderRole: .drafts,
                    ids: [entry.messageId], idsAreUniqueInAccount: false, recentlyCompleted: [:], db: db).deleted
            }
            #expect(deleted.map(\.id) == [entry.id], "control: the shared removal took the entry")
            try await Task.sleep(for: .milliseconds(200))
            try Self.expect(w, draft, isHeld: true, "only the callers that know the server's answer remove drafts")
        }
    }
}
