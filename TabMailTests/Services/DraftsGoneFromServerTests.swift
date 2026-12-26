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

    /// The one request that asks about the draft on Gmail or Outlook.
    static func path(_ kind: Kind) -> String { kind == .gmail ? "/drafts/r1" : "/messages/g1" }

    /// What the server can say about the draft of `insertDraft`.
    enum Answer: String, CaseIterable, Sendable {
        case gone, flaggedDeleted, stillThere, savedAgain, serverError, noMailbox, offline, renumbered, noSuchFolder, notConnected

        /// The ways it can be not proven gone on `kind`.
        static func notGone(_ kind: Kind) -> [Answer] {
            switch kind {
            case .gmail: [.stillThere, .savedAgain, .serverError, .offline, .notConnected]
            case .outlook: [.stillThere, .serverError, .noMailbox, .offline, .notConnected]
            case .imap: [.stillThere, .renumbered, .noSuchFolder, .offline, .notConnected]
            }
        }
    }

    /// Removes the drafts behind `entries` while the server gives `answer`; how often it was asked, on IMAP nil.
    @discardableResult
    static func remove(_ w: World, _ entries: [MessageHeader], _ kind: Kind, _ answer: Answer) async throws -> Int? {
        if answer == .notConnected {
            await remove(w, entries)
            return 0
        }
        guard kind == .imap else {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let response: FakeHTTP.CannedResponse = switch answer {
            case .gone: kind == .outlook ? .graphNotFound() : .status(404)
            case .noMailbox: .graphNotFound("MailboxNotEnabledForRESTAPI")
            case .stillThere: .json(raw: kind == .gmail ? #"{"id":"r1","message":{"id":"m1"}}"# : #"{"id":"g1"}"#)
            case .savedAgain: .json(raw: #"{"id":"r1","message":{"id":"m2"}}"#)
            case .offline: .transportError(.notConnectedToInternet)
            default: .status(500)
            }
            http.register(path: path(kind), method: "GET", response: response)
            try await withProvider(w, provider(kind, http)) { await remove(w, entries) }
            return http.recordedCalls().count
        }
        // Renumbered: the draft is there under another UID. No such folder: it was renamed, with the draft in it.
        let server = FakeIMAPServer(mailboxes: ["Drafts": answer == .stillThere || answer == .flaggedDeleted ? [FakeIMAPServer.makeMessage(
            uid: 7, rfc822Text: "From: owner@example.com\r\nSubject: Plan\r\nMessage-ID: <d7@example.com>\r\n\r\nwords\r\n")] : []])
        server.setUidValidity(answer == .renumbered ? epoch + 1 : epoch, for: "Drafts")
        if answer == .flaggedDeleted { server.setFlags(["\\Deleted"], in: "Drafts", uid: 7) }
        if answer == .noSuchFolder { server.markMailboxDeleted("Drafts", includeNonexistentCode: true) }
        try server.start()
        let imap = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await imap.connect()
        if answer == .offline { server.stop() }
        defer {
            server.stop()
            Task { try? await imap.disconnect() }
        }
        try await withProvider(w, imap) { await remove(w, entries) }
        return nil
    }

    static func provider(_ kind: Kind, _ http: FakeHTTP.Scenario) -> any EmailProvider {
        switch kind {
        case .gmail: GmailProvider(userEmail: "owner@example.com", accessToken: { _ in "token" }, session: http.session)
        case .outlook: ExchangeProvider(userEmail: "owner@example.com", accessToken: { _ in "token" }, session: http.session)
        // Never connected: it has no answer.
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

    @Test("A draft goes with its entry, its chat and its files once the server says it is gone, asked once",
          arguments: Kind.allCases.map { ($0, Answer.gone) } + [(Kind.imap, Answer.flaggedDeleted)])
    func goneIsRemoved(kind: Kind, answer: Answer) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, kind)
            let asked = try await Self.remove(w, [try Self.entry(w, kind)], kind, answer)
            #expect(asked == (kind == .imap ? nil : 1))
            try Self.expect(w, draft, isHeld: false, "gone from the server")
        }
    }

    @Test("Outlook: only an answer about the draft itself is one", arguments: [
        FakeHTTP.CannedResponse.json(raw: #"{"id":"g1"}"#), .graphNotFound(), .graphNotFound("MailboxNotEnabledForRESTAPI"), .status(404), .status(500),
    ])
    func outlookAnswers(response: FakeHTTP.CannedResponse) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/g1", method: "GET", response: response)
        let answer = try? await Self.provider(.outlook, http).draftOnServer(identity: .outlook(graphId: "g1"))
        let text = String(decoding: response.body, as: UTF8.self)
        let expected: DraftOnServer? = response.statusCode == 200 ? .held(containedMessageId: nil) : text.contains("ErrorItemNotFound") ? .gone : nil
        #expect(answer == expected)
    }

    /// A list read before an upload finished lacks a draft that is there; and a question without an answer isn't a no.
    @Test("A draft the server still has stays, and so does one it gave no clear answer about",
          arguments: Kind.allCases.flatMap { kind in Answer.notGone(kind).map { (kind, $0) } })
    func notProvenGoneStays(kind: Kind, answer: Answer) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, kind)
            let asked = try await Self.remove(w, [try Self.entry(w, kind)], kind, answer)
            if kind != .imap, answer != .notConnected { #expect(asked != 0, "control: the server was asked") }
            var expected = draft
            if answer == .savedAgain { expected.serverDraftMessageId = "m2" }
            let id = draft.id
            let row = try #require(try await w.pool.read { try Draft.fetchOne($0, key: id) })
            let (now, wanted) = (try row.databaseDictionary, try expected.databaseDictionary)
            #expect(now == wanted, "nothing else of the draft changes")
            try Self.expect(w, draft, isHeld: true, "\(kind) \(answer)")
        }
    }

    @Test("A Gmail draft saved again elsewhere and sent later is removed: its new message is remembered")
    func savedAgainThenSent() async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .gmail)
            try await Self.remove(w, [try Self.entry(w, .gmail)], .gmail, .savedAgain)
            try w.insertRow("m2", in: w.draftsId, path: "Drafts")
            let newer = try #require(try w.row("m2", in: w.draftsId))
            try await Self.remove(w, [newer], .gmail, .gone)
            try Self.expect(w, draft, isHeld: false, "sent from another app")
        }
    }

    @Test("Words typed before the new message was remembered, and saved after it, are kept")
    func aSaveOnItsWayIsNotSkipped() async throws {
        try await ChangeApplyTests.withWorld { w in
            let judged = try Self.insertDraft(w, .gmail)
            var typed = judged
            typed.body = "newest words"
            typed.updatedAt = Date().timeIntervalSince1970
            let snapshot = typed
            try await Task.sleep(for: .milliseconds(20))
            try await DraftStore.recordServerCopy("m2", of: judged, dbPool: PrioritizedDatabase(pool: w.pool))
            let saved = try await w.pool.write { try DraftStore.applySave(snapshot, db: $0) }
            #expect(saved == .applied)
            let id = judged.id
            let row = try #require(try await w.pool.read { try Draft.fetchOne($0, key: id) })
            #expect(row.body == "newest words")
            #expect(row.serverPushStatus == "dirty", "the words still go to the server")
            #expect(row.serverDraftMessageId == "m2")
            try Self.expect(w, judged, isHeld: true, "saved")
        }
    }

    @Test("A Gmail draft that changed while its message was asked for keeps its own record of it", arguments: ["new words", "uploaded again"])
    func aNewerSaveKeepsItsOwnMessageId(change: String) async throws {
        try await ChangeApplyTests.withWorld { w in
            let judged = try Self.insertDraft(w, .gmail)
            let newer = try await w.pool.write { db -> Draft? in
                var row = judged
                if change == "new words" {
                    row.body = "newer words"
                    row.updatedAt = 3
                    _ = try DraftStore.applySave(row, db: db)
                } else {
                    row.serverDraftMessageId = "m3"
                    try row.update(db)
                }
                return try Draft.fetchOne(db, key: row.id)
            }
            try await DraftStore.recordServerCopy("m2", of: judged, dbPool: PrioritizedDatabase(pool: w.pool))
            let id = judged.id
            let row = try await w.pool.read { try Draft.fetchOne($0, key: id) }
            let (now, wanted) = (try #require(row).databaseDictionary, try #require(newer).databaseDictionary)
            #expect(now == wanted)
            try Self.expect(w, judged, isHeld: true, "\(change)")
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
            let id = draft.id
            let stored = try #require(try await w.pool.read { try Draft.fetchOne($0, key: id) })
            #expect(!DraftStore.isServerCopy(entry, of: stored))
            // The server would say that the draft is gone, if it were asked.
            try await Self.remove(w, [entry], .imap, .gone)
            try Self.expect(w, draft, isHeld: true, "\(difference)")
        }
    }

    // MARK: - What is never removed

    @Test("A draft with words that aren't on the server, or whose copy there has no known address, stays, and its server copy isn't even asked about",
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

    enum SyncPath: String, CaseIterable, Sendable { case changes, countCheck, listing, catchUp }

    @Test("Each way a sync removes an entry from the Drafts list removes the draft too", arguments: SyncPath.allCases)
    func everySyncPathRemovesTheDraft(path: SyncPath) async throws {
        try await ChangeApplyTests.withWorld { w in
            let draft = try Self.insertDraft(w, .outlook)
            let kept = try Self.insertDraft(w, .gmail, id: "new:kept")
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            // The server's answer waits until the sync has come back; if the sync waits for it, it comes after a while.
            let syncIsBack = DispatchSemaphore(value: 0)
            http.register(path: "/messages/g1", method: "GET", response: .parked {
                _ = syncIsBack.wait(timeout: .now() + 5)
                return .graphNotFound()
            })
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
                case .catchUp:
                    var result = CatchUpFolderResult(folderId: w.draftsId, epoch: nil)
                    result.removedIds = ["g1"]
                    let outcome = await SyncEngine().applyCatchUpResult(result, windowMode: .date, readStartedAt: CatchUpWallClock.now())
                    guard case .applied(_, let ids, let entries) = outcome else { Issue.record("not applied: \(outcome)"); return }
                    #expect(ids.count == 1 && entries.map(\.id) == ids)
                }
                #expect(try w.row("g1", in: w.draftsId) == nil, "control: the sync removed the entry")
                #expect(try Self.isHeld(w, draft), "the sync doesn't wait for the answer")
                syncIsBack.signal()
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
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            // The server would say that the draft is gone, if it were asked.
            http.register(path: "/messages/g1", method: "GET", response: .graphNotFound())
            try await Self.withProvider(w, Self.provider(.outlook, http)) {
                await SyncEngine().purgeVanishedFolders(
                    [VanishedFolder(id: w.draftsId, path: "Drafts", role: .drafts)], accountId: w.accountId)
                #expect(try w.row("g1", in: w.draftsId) == nil, "control: the pass removed the entry")
                // A removal would run beside the pass.
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(http.recordedCalls().isEmpty)
            try Self.expect(w, draft, isHeld: true, "a folder missing from the list says nothing about its drafts")
        }
    }
}
