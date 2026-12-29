/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A saved draft whose From is changed (ios#2134): the next save moves it to the account picked. It
/// is in that account's Drafts only, its copy on the first account's server is removed at its own
/// proved address, and nothing queued or running for the first account brings it back.
///
/// And a draft saved again, sent or thrown away while its upload runs (#1291): the copy that upload made has an owner,
/// or it is removed.
///
/// Saves run compose's own writer (`ComposeDraftSave.run`), uploads `DraftStore.pushDraftToServer`
/// against `MockEmailProvider`; the last test runs the real queue against two `FakeIMAPServer`s.
/// No provider is registered for the mock accounts, so the queue leaves their entries to be read.
@Suite("A draft follows a changed From", .serialized, .processGlobalState)
@MainActor
struct DraftFromChangedTests {
    enum Kind: String, CaseIterable, Sendable {
        case imap, gmail, outlook

        var runtimeKind: DraftRuntimeIdentityKind {
            switch self {
            case .imap: .imap
            case .gmail: .gmail
            case .outlook: .outlook
            }
        }

        var accountProvider: AccountProvider {
            switch self {
            case .imap: .imap
            case .gmail: .gmail
            case .outlook: .outlook
            }
        }

        /// What the server answers to the upload numbered `n`.
        func created(_ n: Int, epoch: Int = DraftFromChangedTests.epoch) -> DraftCreatedAddress {
            switch self {
            case .imap: .imap(folder: DraftFromChangedTests.drafts, uidValidity: epoch, uid: n)
            case .gmail: .gmail(resourceId: "resource-\(n)", containedMessageId: "message-\(n)")
            case .outlook: .outlook(graphId: "graph-\(n)")
            }
        }

        /// The id of upload `n`'s Drafts entry, which is also the address its removal names.
        func copyId(_ n: Int) -> String {
            switch self {
            case .imap: String(n)
            case .gmail: "message-\(n)"
            case .outlook: "graph-\(n)"
            }
        }

        var removalKind: DraftDeleteAddressKind { self == .gmail ? .gmailContainedMessage : .providerResource }

        /// The address of upload `n`'s copy as a draft row keeps it, which the next upload replaces and Discard deletes.
        func known(_ n: Int) -> DraftDeleteIdentity {
            switch self {
            case .imap: .imap(folder: DraftFromChangedTests.drafts, uidValidity: DraftFromChangedTests.epoch, uid: n)
            case .gmail: .gmail(resourceId: "resource-\(n)")
            case .outlook: .outlook(graphId: "graph-\(n)")
            }
        }
    }

    nonisolated static let drafts = "Drafts"
    nonisolated static let epoch = 7

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let kind: Kind
        let first: String
        let second: String
    }

    private func makeFixture(_ kind: Kind, secondHasDrafts: Bool = true) async throws -> Fixture {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let first = "first-\(UUID().uuidString)", second = "second-\(UUID().uuidString)"
        try await pool.write { db in
            for id in [first, second] {
                var account = Account(emailAddress: "\(id)@example.com", displayName: "Sender", provider: kind.accountProvider)
                account.id = id
                try account.insert(db)
                guard id == first || secondHasDrafts else { continue }
                var folder = Folder(name: Self.drafts, path: Self.drafts, role: .drafts, accountId: id)
                if kind == .imap { folder.lastKnownUidValidity = Self.epoch }
                try folder.insert(db)
            }
        }
        return Fixture(pool: pool, directory: directory, previous: previous, kind: kind, first: first, second: second)
    }

    private func finish(_ f: Fixture) {
        InstalledTestDatabaseLifetime.finish(previous: f.previous, pool: f.pool, directory: f.directory)
    }

    private func newCursor() -> ComposeGenerationCursor {
        ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
    }

    /// Compose's Save with From on `account`: the row, then its upload queued to the account the save
    /// names. A clock tick after the row, as two taps are.
    @discardableResult
    private func save(
        _ pool: DatabasePool, _ draftId: String, from account: String, body: String, cursor: ComposeGenerationCursor
    ) async throws -> AccountManager.DraftQueueing {
        try await write(pool, draftId, from: account, body: body, cursor: cursor)
        return await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: account)
    }

    /// The save alone, before anything is queued for it.
    private func write(
        _ pool: DatabasePool, _ draftId: String, from account: String, body: String, cursor: ComposeGenerationCursor
    ) async throws {
        let outcome = try await attempt(pool, draftId, from: account, body: body, cursor: cursor)
        guard case .committed(_, let savedTo) = outcome else {
            Issue.record("the save ended as \(outcome)")
            return
        }
        #expect(savedTo == account, "the save names the account picked in From")
    }

    private func attempt(
        _ pool: DatabasePool, _ draftId: String, from account: String, body: String, cursor: ComposeGenerationCursor
    ) async throws -> ComposeDraftSave.Outcome {
        let last = try await pool.read { db in try Draft.fetchOne(db, key: draftId)?.updatedAt } ?? 0
        return await ComposeDraftSave.run(
            draftId: draftId, accountId: account, attachments: [], now: max(last + 1, Date().timeIntervalSince1970),
            fields: { _ in
                ComposeDraftSave.Fields(
                    to: ["recipient@example.com"], cc: [], bcc: [], subject: "Quarterly plan", body: body,
                    replyTo: nil, isForward: false, isReplyAll: false)
            },
            admit: { draft in
                try await cursor.admit { epoch, predecessor in
                    try await DraftStore.shared.saveAsync(draft, epoch: epoch, expectedPredecessor: predecessor)
                }
            })
    }

    private func upload(
        _ f: Fixture, _ draftId: String, account: String, to mock: MockEmailProvider
    ) async throws -> DraftStore.PushDisposition {
        try await DraftStore.shared.pushDraftToServer(
            draftId: draftId, accountId: account,
            expectedInstanceEpoch: try #require(try await row(f, draftId).instanceEpoch), provider: mock,
            runtimeKind: f.kind.runtimeKind, draftsFolderPath: Self.drafts)
    }

    /// A draft saved in the first account and uploaded there as copy 1, with nothing left queued.
    private func uploadedDraft(_ f: Fixture, draftId: String, cursor: ComposeGenerationCursor) async throws {
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(f.kind.created(1)))
        try #require(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        try await f.pool.write { db in _ = try PendingOperation.deleteAll(db) }
        try #require(try await entries(f).map(\.id) == ["\(f.first):\(Self.drafts):\(f.kind.copyId(1))"],
                     "control: one entry, the uploaded copy's")
    }

    private func row(_ f: Fixture, _ draftId: String) async throws -> Draft {
        try #require(try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) })
    }

    /// Every entry of every Drafts list.
    private func entries(_ f: Fixture) async throws -> [MessageHeader] {
        try await f.pool.read { db in try MessageHeader.fetchAll(db) }
    }

    private func bodyCount(_ f: Fixture) async throws -> Int {
        try await f.pool.read { db in try MessageBody.fetchCount(db) }
    }

    private func queued(_ f: Fixture, _ type: OperationType) async throws -> [PendingOperation] {
        try await f.pool.read { db in try PendingOperation.fetchAll(db).filter { $0.type == type } }
    }

    /// Exactly one removal is queued: of copy `n`, on the first account, at the address its server gave it.
    private func expectRemoval(_ f: Fixture, ofCopy n: Int) async throws {
        let removals = try await queued(f, .deleteDraft)
        #expect(removals.count == 1)
        guard removals.count == 1 else { return }
        let removal = removals[0]
        #expect(removal.accountId == f.first)
        #expect(removal.folderPath == Self.drafts)
        #expect(removal.messageIds == [f.kind.copyId(n)])
        #expect(removal.draftDeleteAddressKind == f.kind.removalKind.rawValue)
        #expect(removal.draftServerUidValidity == (f.kind == .imap ? Self.epoch : nil))
    }

    /// The draft is the second account's, not on its server yet, and in its Drafts list alone.
    private func expectMoved(_ f: Fixture, _ draftId: String, body: String) async throws {
        let draft = try await row(f, draftId)
        #expect(draft.accountId == f.second)
        #expect(draft.body == body)
        #expect(draft.serverPushStatus == "dirty")
        #expect(draft.serverDraftId == nil && draft.serverDraftMessageId == nil)
        #expect(draft.serverDraftUidValidity == nil && draft.serverDraftFolderPath == nil)
        #expect(draft.rfc822MessageId == nil)
        let listed = try await entries(f)
        #expect(listed.count == 1, "Drafts lists \(listed.map(\.id))")
        guard listed.count == 1 else { return }
        #expect(listed[0].accountId == f.second)
        #expect(listed[0].snippet.contains(body))
        #expect(try await bodyCount(f) == 1, "no text of the old entry stays behind")
    }

    // MARK: - The save moves the draft

    @Test("An uploaded draft saved with another From is in that account's Drafts only, and its old copy is removed by its own address",
          arguments: Kind.allCases)
    func uploadedDraftMoves(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        // A reply to an email of the first account: its key keeps naming that email.
        let draftId = "reply:\(f.first):original@example.com"
        let cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)

        #expect(try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor) == .queued)
        try await expectMoved(f, draftId, body: "Second words")
        try await expectRemoval(f, ofCopy: 1)
        #expect(try await queued(f, .saveDraft).allSatisfy { $0.accountId == f.second })

        // The upload makes a new copy; it names nothing of the first account.
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(2)))
        #expect(try await upload(f, draftId, account: f.second, to: mock) == .completed)
        let sent = await mock.savedDraftPayloads
        #expect(sent.count == 1)
        guard sent.count == 1 else { return }
        #expect(sent[0].existingIdentity == nil)
        #expect(try await entries(f).map(\.id) == ["\(f.second):\(Self.drafts):\(kind.copyId(2))"])
    }

    @Test("The save alone, which is all Send makes, moves the entry and queues the upload")
    func saveAloneMovesTheEntry() async throws {
        let f = try await makeFixture(.imap)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await write(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        try await expectMoved(f, draftId, body: "Second words")
        try await expectRemoval(f, ofCopy: 1)
        #expect(try await queued(f, .saveDraft).map(\.accountId) == [f.second])
    }

    @Test("A draft not uploaded yet moves with nothing to remove, and the first account's waiting upload makes no request",
          arguments: Kind.allCases)
    func waitingUploadEndsWithoutARequest(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        try await expectMoved(f, draftId, body: "Second words")
        #expect(try await queued(f, .deleteDraft).isEmpty)

        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        #expect(await mock.savedDraftPayloads.isEmpty)
        try await expectMoved(f, draftId, body: "Second words")
    }

    @Test("A draft moved while its upload runs: the copy that upload made is removed too, and the draft stays the new account's",
          arguments: Kind.allCases)
    func moveDuringAnUpload(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, second) = (f.pool, f.second)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: second, body: "Second words", cursor: cursor)
            } catch { Issue.record("the save during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        try await expectRemoval(f, ofCopy: 1)
        try await expectMoved(f, draftId, body: "Second words")
    }

    @Test("A draft moved while its upload runs, and its first account then removed: nothing is queued for that account, and the draft stays the new account's",
          arguments: Kind.allCases)
    func movedAwayFromARemovedAccount(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first, second) = (f.pool, f.first, f.second)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: second, body: "Second words", cursor: cursor)
                try await pool.write { db in
                    try AccountManager.removeAccountRowsTxn(db, accountId: first, wasPrimary: false)
                }
            } catch { Issue.record("the save or the removal during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        #expect(await mock.savedDraftPayloads.count == 1, "control: the server has the copy")
        #expect(try await queued(f, .deleteDraft).isEmpty, "a removal for an account that is gone would never run")
        try await expectMoved(f, draftId, body: "Second words")
    }

    /// Copies the running upload can make for a draft that has moved, and the address their removal names: none when
    /// the answer's number belongs to a folder that was renumbered since, where it may be another email's.
    @Test("The copy a running upload made is removed only at an address its answer proves", arguments: [
        (Kind.imap, DraftCreatedAddress.imap(folder: "Drafts", uidValidity: 8, uid: 1), String?.none),
        (.gmail, .gmail(resourceId: "resource-1", containedMessageId: nil), "resource-1"),
    ])
    func copyLeftBehindIsProved(_ kind: Kind, _ answer: DraftCreatedAddress, removed: String?) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(answer))
        let (pool, second) = (f.pool, f.second)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: second, body: "Second words", cursor: cursor)
            } catch { Issue.record("the save during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        let removals = try await queued(f, .deleteDraft)
        #expect(removals.flatMap(\.messageIds) == [removed].compactMap(\.self))
        #expect(removals.allSatisfy { $0.draftDeleteAddressKind == DraftDeleteAddressKind.providerResource.rawValue })
        try await expectMoved(f, draftId, body: "Second words")
    }

    // MARK: - The draft changes during its upload

    @Test("A draft saved again, and again, during its upload keeps the last words and the copy's address, and the next upload replaces that copy",
          arguments: Kind.allCases)
    func editDuringAnUpload(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(f.kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: "Other words", cursor: cursor)
                try await self.save(pool, draftId, from: first, body: "Second words", cursor: cursor)
            } catch { Issue.record("a save during the upload failed: \(error)") }
            // A second upload that starts now makes no request and is tried again later.
            await #expect(throws: DraftStore.PushClaimError.self) {
                try await self.upload(f, draftId, account: first, to: mock)
            }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        #expect(await mock.savedDraftPayloads.count == 1)
        #expect(try await queued(f, .deleteDraft).isEmpty)
        let edited = try await row(f, draftId)
        #expect(edited.body == "Second words")
        #expect(edited.serverPushStatus == "dirty", "the new words are still to be uploaded")
        #expect(DraftStore.priorIdentity(for: edited, runtimeKind: kind.runtimeKind) == kind.known(1))
        #expect(try await entries(f).map(\.id) == ["\(f.first):\(Self.drafts):\(kind.copyId(1))"])

        let next = MockEmailProvider(saveDraftResult: .created(kind.created(2)))
        #expect(try await upload(f, draftId, account: f.first, to: next) == .completed)
        let sent = await next.savedDraftPayloads
        #expect(sent.count == 1)
        guard sent.count == 1 else { return }
        #expect(sent[0].existingIdentity == kind.known(1), "the copy of the first words is replaced")
        #expect(sent[0].draft.body.contains("Second words"))
        #expect(try await row(f, draftId).serverPushStatus == "pushed")
        #expect(try await entries(f).map(\.id) == ["\(f.first):\(Self.drafts):\(kind.copyId(2))"])
    }

    @Test("An upload whose copy has no address leaves a draft saved again meanwhile as it was")
    func editDuringAnUploadWithoutAnAddress() async throws {
        let f = try await makeFixture(.imap)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await save(f.pool, draftId, from: f.first, body: "Second words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .unaddressable)
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: "Third words", cursor: cursor)
            } catch { Issue.record("the save during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        let edited = try await row(f, draftId)
        #expect(edited.serverPushStatus == "dirty" && edited.body == "Third words")
        #expect(DraftStore.priorIdentity(for: edited, runtimeKind: .imap) == f.kind.known(1))
    }

    /// The Drafts listing right after copy `n` was made: that copy alone, with the words it was uploaded with.
    private func syncDrafts(
        _ f: Fixture, copy n: Int, words: String, messageId: String?, inReplyTo: String? = nil
    ) async throws {
        let mock = MockEmailProvider(staleWindowMode: f.kind == .imap ? .uid : .date)
        if f.kind == .imap { await mock.setMockedUidValidity(UInt32(Self.epoch), folderPath: Self.drafts) }
        await mock.setFetchMessagesResult([MessageHeaderInfo(
            messageId: f.kind.copyId(n), rfc822MessageId: messageId, inReplyTo: inReplyTo, references: [], threadId: nil,
            subject: "Quarterly plan", from: "Sender", fromAddress: "\(f.first)@example.com", to: "recipient@example.com",
            cc: "", bcc: "", replyTo: nil, date: Date(), snippet: words, isRead: true, isFlagged: false,
            hasAttachments: false, isReplied: false, isForwarded: false, actionTag: nil)])
        let folder = try #require(try await f.pool.read { db in
            try Folder.fetchOne(db, key: MessageIdentity.folderId(accountId: f.first, folderPath: Self.drafts))
        })
        _ = try await SyncEngine.runListing(
            for: folder, provider: mock, limit: 50, dbPool: PrioritizedDatabase(pool: f.pool)).requireResult()
    }

    /// Drafts lists the draft once, under copy `n`, with `words` in its row and its text.
    private func expectListedOnce(
        _ f: Fixture, copy n: Int, words: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let listed = try await entries(f)
        #expect(listed.map(\.id) == ["\(f.first):\(Self.drafts):\(f.kind.copyId(n))"], sourceLocation: sourceLocation)
        #expect(listed.allSatisfy { $0.snippet.contains(words) }, "the newer words are shown", sourceLocation: sourceLocation)
        let texts = try await f.pool.read { db in try MessageBody.fetchAll(db) }
        #expect(texts.count == 1, sourceLocation: sourceLocation)
        #expect(texts.allSatisfy { $0.htmlContent?.contains(words) == true }, sourceLocation: sourceLocation)
    }

    @Test("Drafts lists a draft saved again during its upload once, with the newer words, whether a sync lists the copy before or after the upload's answer",
          arguments: Kind.allCases, [true, false])
    func editDuringAnUploadIsListedOnce(_ kind: Kind, listedBeforeTheAnswer: Bool) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: "Second words", cursor: cursor)
                if listedBeforeTheAnswer {
                    let messageId = try await self.row(f, draftId).rfc822MessageId
                    try await self.syncDrafts(f, copy: 1, words: "First words", messageId: messageId)
                }
                try await pool.write { db in _ = try PendingOperation.deleteAll(db) }
            } catch { Issue.record("the save or the sync during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        #expect(try await queued(f, .saveDraft).isEmpty, "the second save queued its own upload; the answer queues none")
        try await expectListedOnce(f, copy: 1, words: "Second words")
        let firstId = try await row(f, draftId).rfc822MessageId
        try await syncDrafts(f, copy: 1, words: "First words", messageId: firstId)
        try await expectListedOnce(f, copy: 1, words: "Second words")

        let next = MockEmailProvider(saveDraftResult: .created(kind.created(2)))
        #expect(try await upload(f, draftId, account: f.first, to: next) == .completed)
        try await expectListedOnce(f, copy: 2, words: "Second words")
        let nextId = try await row(f, draftId).rfc822MessageId
        try await syncDrafts(f, copy: 2, words: "Second words", messageId: nextId)
        try await expectListedOnce(f, copy: 2, words: "Second words")
    }

    /// What a sync does for a copy it listed: its entry and its text go into search, and the lists show it.
    private func indexListedCopy(_ f: Fixture, copy n: Int, words: String) async throws {
        let id = "\(f.first):\(Self.drafts):\(f.kind.copyId(n))"
        let entry = try #require(try await f.pool.read { db in try MessageHeader.fetchOne(db, key: id) })
        await SyncEngine().indexHeadersForFTS([entry])
        _ = try await SearchIndex.shared.updateBodies([(contentKey: ContentKey(rawValue: id), body: words)])
    }

    /// The entries of the first account's Drafts that search finds by `word`.
    private func found(_ f: Fixture, _ word: String) async throws -> [String] {
        try await SearchIndex.shared.keywordSearch(
            query: word, folderIds: [MessageIdentity.folderId(accountId: f.first, folderPath: Self.drafts)]
        ).map(\.contentKey.rawValue)
    }

    /// The Drafts list on screen and search hold both entries when the answer comes: the one the sync made, and the
    /// draft's own. (A tap on either opens the draft editor, never an email view.)
    @Test("Once its upload is answered, the open Drafts list and search have a draft saved again meanwhile once, by its newer words only",
          arguments: Kind.allCases, [true, false])
    func theNewerWordsWinOnScreenAndInSearch(_ kind: Kind, theOlderTextIsLonger: Bool) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        let mark = UUID().uuidString.filter(\.isHexDigit).lowercased()
        let more = " and some more text that makes this version the longer one of the two"
        let older = "older\(mark)" + (theOlderTextIsLonger ? more : "")
        let newer = "newer\(mark)" + (theOlderTextIsLonger ? "" : more)
        try await save(f.pool, draftId, from: f.first, body: older, cursor: cursor)
        let folder = try #require(try await f.pool.read { db in
            try Folder.fetchOne(db, key: MessageIdentity.folderId(accountId: f.first, folderPath: Self.drafts))
        })
        let list = InboxViewModel(folders: [folder], selection: .folder(folder))
        list.start()
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: newer, cursor: cursor)
                let messageId = try await self.row(f, draftId).rfc822MessageId
                try await self.syncDrafts(f, copy: 1, words: older, messageId: messageId)
                try await self.indexListedCopy(f, copy: 1, words: older)
                await list.reloadMessages()
                #expect(list.loadedMessages.count == 2, "control: the list shows both entries")
                #expect(try await self.found(f, "older\(mark)").count == 1, "control: search has the older words")
                #expect(try await self.found(f, "newer\(mark)").count == 1, "control: search has the newer words")
            } catch { Issue.record("the save or the sync during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        let copy = "\(f.first):\(Self.drafts):\(kind.copyId(1))"
        #expect(list.loadedMessages.map(\.id) == [copy], "the open list follows at once")
        await list.reloadMessages()
        #expect(list.loadedMessages.map(\.id) == [copy])
        #expect(list.loadedMessages.allSatisfy { $0.snippet.contains("newer\(mark)") })
        #expect(try await found(f, "newer\(mark)") == [copy])
        #expect(try await found(f, "older\(mark)").isEmpty, "search still finds the older words")
        try await SearchIndex.shared.removeMessages(contentKeys: [ContentKey(rawValue: copy)])
    }

    /// The email's own view lists the replies to it, drafts included. The draft's own entry names no email it replies
    /// to; the entry a sync made for its copy does.
    @Test("An open conversation keeps a reply draft saved again during its upload, with the newer words", arguments: Kind.allCases)
    func theOpenConversationKeepsTheReply(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let parentId = "parent-\(UUID().uuidString)@example.com"
        let parent = try await f.pool.write { db in
            var inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: f.first)
            if f.kind == .imap { inbox.lastKnownUidValidity = Self.epoch }
            try inbox.insert(db)
            var email = MessageHeader(
                messageId: "900", subject: "Quarterly plan", from: "Alice", fromAddress: "alice@example.com",
                to: "\(f.first)@example.com", date: Date(), snippet: "The plan", folderId: inbox.id, accountId: f.first,
                folderPath: "INBOX", isInInbox: true)
            email.rfc822MessageId = parentId
            email.computedThreadId = email.id
            try email.insert(db)
            return email
        }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        let copy = "\(f.first):\(Self.drafts):\(kind.copyId(1))"
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let view = MessageDetailViewModel(
            messageId: parent.id, dbPool: f.pool, fetchBodyOverride: { _ in }, observeNotifications: true)
        view._testSeedMessage(parent)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: "Second words", cursor: cursor)
                let messageId = try await self.row(f, draftId).rfc822MessageId
                try await self.syncDrafts(f, copy: 1, words: "First words", messageId: messageId, inReplyTo: parentId)
                view.reloadThread()
                for _ in 0..<200 where view.threadMessages.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                #expect(view.threadMessages.map(\.id) == [copy], "control: the view shows the entry the sync made")
            } catch { Issue.record("the save or the sync during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        view.reloadThread()
        for _ in 0..<200 where view.threadMessages.first?.snippet.contains("Second words") != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(view.threadMessages.map(\.id) == [copy], "the draft left the conversation")
        #expect(view.threadMessages.allSatisfy { $0.snippet.contains("Second words") })
    }

    @Test("Without the draft's own entry, the one a sync made for its copy stays and gets the newer words", arguments: Kind.allCases)
    func theSyncsEntryStaysWhenItIsTheOnlyOne(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.save(pool, draftId, from: first, body: "Second words", cursor: cursor)
                try await pool.write { db in _ = try MessageHeader.deleteAll(db) }
                let messageId = try await self.row(f, draftId).rfc822MessageId
                try await self.syncDrafts(f, copy: 1, words: "First words", messageId: messageId)
            } catch { Issue.record("the save or the sync during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        try await expectListedOnce(f, copy: 1, words: "Second words")
    }

    /// The draft's row stays while its email is in the Outbox, in every state an email has there, so the copy does too.
    /// The end of the send removes it.
    @Test("An upload answered while the email waits, is on its way or was not sent removes nothing",
          arguments: Kind.allCases, [OutboxStatus.queued, .sending, .failed, .lookThenSend])
    func answeredWhileInTheOutbox(_ kind: Kind, _ status: OutboxStatus) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                try await self.write(pool, draftId, from: first, body: "Second words", cursor: cursor)
                _ = try await AccountManager.persistQueuedSend(
                    draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: "Second words"),
                    accountId: first, replyToHeaderId: nil, isForward: false, serverDraftId: nil, draftId: draftId,
                    instanceEpoch: cursor.newEpoch)
                try await pool.write { db in
                    try db.execute(sql: "UPDATE outboxMessage SET status = ?", arguments: [status.rawValue])
                }
            } catch { Issue.record("the send during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        let waiting = try await f.pool.read { db in try OutboxMessage.fetchAll(db) }
        #expect(waiting.map(\.status) == [status.rawValue], "control: the email is still in the Outbox")
        #expect(try await queued(f, .deleteDraft).isEmpty)
        let left = try await row(f, draftId)
        #expect(DraftStore.priorIdentity(for: left, runtimeKind: kind.runtimeKind) == kind.known(1),
                "the end of the send knows the copy")
    }

    /// The row's Message-ID says that the draft is still the one being uploaded. Compose saves with the draft it loaded,
    /// which has none, or an earlier upload's, when it was opened before this upload began: the row keeps its own.
    @Test("Saved, then sent, from a compose opened before the upload: the draft keeps that upload's Message-ID, and its copy is not removed while the email waits or was not sent",
          arguments: Kind.allCases, [false, true])
    func openedBeforeTheUpload(_ kind: Kind, uploadedBefore: Bool) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        if uploadedBefore { try await uploadedDraft(f, draftId: draftId, cursor: cursor) }
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let opened = try await row(f, draftId)
        #expect((opened.rfc822MessageId != nil) == uploadedBefore, "control: compose has none, or the earlier upload's")
        let copy = uploadedBefore ? 2 : 1
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(copy)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                let uploading = try #require(try await self.row(f, draftId).rfc822MessageId)
                #expect(uploading != opened.rfc822MessageId, "control: this upload made its own")
                for (words, forSend) in [("Second words", false), ("Third words", true)] {
                    var typed = opened
                    typed.body = words
                    typed.updatedAt = try await self.row(f, draftId).updatedAt + 1
                    let saved = typed
                    #expect(try await cursor.admit { epoch, predecessor in
                        try await DraftStore.shared.saveAsync(
                            saved, epoch: epoch, expectedPredecessor: predecessor, forSend: forSend)
                    } == .applied)
                    #expect(try await self.row(f, draftId).rfc822MessageId == uploading, "after the save of \(words)")
                }
                _ = try await AccountManager.persistQueuedSend(
                    draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: "Third words"),
                    accountId: first, replyToHeaderId: nil, isForward: false, serverDraftId: nil, draftId: draftId,
                    instanceEpoch: cursor.newEpoch)
                #expect(try await self.row(f, draftId).rfc822MessageId == uploading, "while the email waits")
            } catch { Issue.record("the save or send during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        #expect(try await pool.read { db in try OutboxMessage.fetchCount(db) } == 1, "control: the email waits")
        if kind == .imap, uploadedBefore {
            // IMAP can't change a copy: this upload is a new one, and only the copy it replaced goes.
            try await expectRemoval(f, ofCopy: 1)
        } else {
            #expect(try await queued(f, .deleteDraft).isEmpty)
        }
        let left = try await row(f, draftId)
        #expect(left.body == "Third words" && left.serverPushStatus == "dirty")
        #expect(DraftStore.priorIdentity(for: left, runtimeKind: kind.runtimeKind) == kind.known(copy))
    }

    /// Why a draft is no longer on the phone when its upload ends.
    enum Gone: CaseIterable, Sendable { case sentOrThrownAway, accountRemoved, accountUnreadable }

    /// Every send and every delete the user makes takes the row with `DraftStore.applyDelete`, as here.
    @Test("The copy an upload made for a draft that is gone is removed as its known copy would be, but kept when the account went or can't be read",
          arguments: Kind.allCases, Gone.allCases)
    func goneDuringAnUpload(_ kind: Kind, _ gone: Gone) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        try await f.pool.write { db in _ = try PendingOperation.deleteAll(db) }
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                if gone == .accountRemoved {
                    try await pool.write { db in
                        try AccountManager.removeAccountRowsTxn(db, accountId: first, wasPrimary: false)
                    }
                    return
                }
                #expect(try await DraftStore.shared.deleteAsync(id: draftId, expectedInstanceEpoch: cursor.newEpoch))
                if gone == .accountUnreadable {
                    try await pool.write { db in try db.execute(sql: "ALTER TABLE account RENAME TO accountAway") }
                }
            } catch { Issue.record("the draft did not go: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        #expect(await mock.savedDraftPayloads.count == 1, "control: the server has the copy")
        let removals = try await queued(f, .deleteDraft)
        #expect(removals.count == (gone == .sentOrThrownAway ? 1 : 0))
        guard gone == .sentOrThrownAway, removals.count == 1 else { return }
        #expect(removals[0].accountId == f.first && removals[0].folderPath == Self.drafts)
        #expect(removals[0].messageIds == [kind == .gmail ? "resource-1" : kind.copyId(1)])
        #expect(removals[0].draftDeleteAddressKind == DraftDeleteAddressKind.providerResource.rawValue)
        #expect(removals[0].draftServerUidValidity == (kind == .imap ? Self.epoch : nil))
    }

    enum Successor: CaseIterable, Sendable { case answeredAgain, thereAndBack }

    /// The row under the draft's id is another draft by the time the answer comes: the email was answered again after
    /// the first reply went, or From was changed and changed back.
    @Test("The copy an upload made is removed when its draft's id has another draft by then, which is uploaded as a copy of its own",
          arguments: Kind.allCases, Successor.allCases)
    func anotherDraftDuringAnUpload(_ kind: Kind, _ successor: Successor) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor(), later = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created(1)))
        let (pool, first, second) = (f.pool, f.first, f.second)
        await mock.setSaveDraftHook { @MainActor in
            do {
                switch successor {
                case .answeredAgain:
                    #expect(try await DraftStore.shared.deleteAsync(id: draftId, expectedInstanceEpoch: cursor.newEpoch))
                    try await self.save(pool, draftId, from: first, body: "Second words", cursor: later)
                case .thereAndBack:
                    try await self.save(pool, draftId, from: second, body: "Other words", cursor: cursor)
                    try await self.save(pool, draftId, from: first, body: "Second words", cursor: cursor)
                }
            } catch { Issue.record("a save during the upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .notApplied)
        #expect(await mock.savedDraftPayloads.count == 1, "control: the server has the copy")
        let removals = try await queued(f, .deleteDraft)
        #expect(removals.map(\.accountId) == [f.first])
        #expect(removals.map(\.messageIds) == [[kind == .gmail ? "resource-1" : kind.copyId(1)]])
        #expect(removals.allSatisfy { $0.draftDeleteAddressKind == DraftDeleteAddressKind.providerResource.rawValue })
        let draft = try await row(f, draftId)
        #expect(draft.body == "Second words" && draft.serverPushStatus != "pushed")
        #expect(DraftStore.priorIdentity(for: draft, runtimeKind: kind.runtimeKind) == nil, "the copy being removed is not its own")

        let next = MockEmailProvider(saveDraftResult: .created(kind.created(2)))
        #expect(try await upload(f, draftId, account: f.first, to: next) == .completed)
        let sent = await next.savedDraftPayloads
        #expect(sent.count == 1)
        guard sent.count == 1 else { return }
        #expect(sent[0].existingIdentity == nil, "a copy of its own")
        #expect(sent[0].draft.body.contains("Second words"))
        #expect(try await entries(f).map(\.id) == ["\(f.first):\(Self.drafts):\(kind.copyId(2))"])
    }

    /// So a draft gone during its upload was sent or thrown away: what takes a draft off because its server copy has
    /// gone, or was changed by another app, leaves it alone meanwhile.
    @Test("A draft is not taken off as gone from the server, nor reloaded, while its upload runs", arguments: [true, false])
    func notTakenOffDuringAnUpload(savedAgain: Bool) async throws {
        let f = try await makeFixture(.gmail)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        let judged = try await row(f, draftId)
        #expect(judged.serverPushStatus == "pushed", "precondition")
        try await save(f.pool, draftId, from: f.first, body: "Second words", cursor: cursor)
        let mock = MockEmailProvider(saveDraftResult: .created(f.kind.created(1)))
        let (pool, first) = (f.pool, f.first)
        await mock.setSaveDraftHook { @MainActor in
            do {
                if savedAgain {
                    try await self.save(pool, draftId, from: first, body: "Third words", cursor: cursor)
                }
                let now = try await self.row(f, draftId)
                #expect(now.serverPushStatus == (savedAgain ? "dirty" : "pushing"), "precondition")
                for draft in [judged, now] {
                    #expect(try await !DraftStore.removeGoneFromServer(draft, dbPool: PrioritizedDatabase(pool: pool)))
                }
                let elsewhere = ExternalDraftAdoption.ServerContent(
                    subject: "Quarterly plan", to: "recipient@example.com", cc: "", bcc: "", body: "Other words",
                    attachmentsDirName: nil, attachmentCount: 0)
                let reload = try await pool.write { db in
                    try ExternalDraftAdoption.applyReload(db: db, decided: judged, content: elsewhere)
                }
                #expect(reload == .unchanged)
                #expect(!ExternalDraftAdoption.reloadsBeforeOpen(
                    serverPushStatus: now.serverPushStatus, identity: f.kind.known(1)))
            } catch { Issue.record("looking at the draft during its upload failed: \(error)") }
        }
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        #expect(try await row(f, draftId).body == (savedAgain ? "Third words" : "Second words"))
    }

    @Test("A copy uploaded before another Drafts folder was picked is removed from the folder that holds it")
    func copyInTheDraftsFolderBefore() async throws {
        let f = try await makeFixture(.imap)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await f.pool.write { db in
            var folder = Folder(name: "My drafts", path: "My drafts", role: .custom, accountId: f.first)
            folder.lastKnownUidValidity = Self.epoch
            try folder.insert(db)
            try FolderRoleEdit.assign(.drafts, to: folder.id, accountId: f.first, db: db)
        }
        try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        try await expectMoved(f, draftId, body: "Second words")
        try await expectRemoval(f, ofCopy: 1)
    }

    /// The number the row holds may be another email's there now.
    @Test("A renumbered IMAP Drafts folder: nothing is removed there, and the draft still moves")
    func renumberedFolderKeepsTheCopy() async throws {
        let f = try await makeFixture(.imap)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await f.pool.write { db in
            try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = ? WHERE accountId = ?", arguments: [Self.epoch + 1, f.first])
        }
        try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        #expect(try await queued(f, .deleteDraft).isEmpty)
        #expect(try await row(f, draftId).accountId == f.second)
        let listed = Set(try await entries(f).map(\.accountId))
        #expect(listed == [f.first, f.second], "the entry that may be another email's now is left alone")
    }

    @Test("From changed and changed back: one entry, on the first account, uploaded as a new copy")
    func thereAndBack() async throws {
        let f = try await makeFixture(.gmail)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        try await save(f.pool, draftId, from: f.first, body: "Third words", cursor: cursor)
        try await expectRemoval(f, ofCopy: 1)
        let mock = MockEmailProvider(saveDraftResult: .created(f.kind.created(2)))
        #expect(try await upload(f, draftId, account: f.second, to: mock) == .notApplied)
        #expect(try await upload(f, draftId, account: f.first, to: mock) == .completed)
        let sent = await mock.savedDraftPayloads
        #expect(sent.count == 1)
        guard sent.count == 1 else { return }
        #expect(sent[0].existingIdentity == nil, "the copy being removed is not updated")
        #expect(sent[0].draft.body.contains("Third words"))
        #expect(try await entries(f).map(\.id) == ["\(f.first):\(Self.drafts):\(f.kind.copyId(2))"])
    }

    @Test("Save with an account that has no Drafts folder is refused and changes nothing: the draft stays in the first account's Drafts and on its server",
          arguments: [true, false])
    func newAccountWithoutADraftsFolder(uploaded: Bool) async throws {
        let f = try await makeFixture(.imap, secondHasDrafts: false)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        if uploaded {
            try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        } else {
            try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        }
        let (before, listed, waiting) = (try await row(f, draftId), try await entries(f).map(\.id), try await queued(f, .saveDraft).count)
        #expect(listed.count == 1, "precondition")

        #expect(try await attempt(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor) == .noDraftsFolder)
        let after = try await row(f, draftId)
        #expect(after.accountId == f.first && after.body == "First words")
        #expect(after.serverDraftId == before.serverDraftId && after.serverPushStatus == before.serverPushStatus)
        #expect((after.serverDraftId != nil) == uploaded, "precondition")
        #expect(try await entries(f).map(\.id) == listed)
        #expect(try await queued(f, .deleteDraft).isEmpty, "the only good copy is on its way out")
        #expect(try await queued(f, .saveDraft).count == waiting)

        // Back on the first account, the same editor saves as before.
        try await write(f.pool, draftId, from: f.first, body: "Second words", cursor: cursor)
        #expect(try await row(f, draftId).body == "Second words")
    }

    // MARK: - Send

    @Test("A draft saved, then sent from another account: it is accepted, nothing asks that account to delete the old address, and Undo puts it in that account's Drafts",
          arguments: Kind.allCases)
    func sentFromAnotherAccount(_ kind: Kind) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        // Send: the row as it was, the save, the Outbox.
        let before = try await row(f, draftId)
        try await write(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        let replaced = ComposeDraftGuards.serverCopyReplacedBySend(before, sendingAccountId: f.second)
        let queuedSend = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: "Second words"),
            accountId: f.second, replyToHeaderId: nil, isForward: false,
            serverDraftId: replaced?.serverDraftId, draftUidValidity: replaced?.serverDraftUidValidity,
            draftServerFolderPath: replaced?.serverDraftFolderPath,
            draftId: draftId, instanceEpoch: cursor.newEpoch)

        // Undo, tried and rolled back, so that the same email can also go out below.
        try await f.pool.write { db in
            try db.inSavepoint {
                let undone = try AccountManager.cancelReturningKeptDraft(
                    db: db, messageId: queuedSend.outboxId, authority: nil, allowCancelWithoutReturn: false)
                #expect(undone.admission != nil)
                let listed = try MessageHeader.fetchAll(db)
                #expect(listed.map(\.accountId) == [f.second])
                return .rollback
            }
        }

        let cleanup = try await f.pool.write { db -> CompletedSendCleanupDisposition? in
            try db.execute(
                sql: "UPDATE outboxMessage SET status = 'sending', sentAt = ?, appendedToSent = 1 WHERE id = ?",
                arguments: [Date(), queuedSend.outboxId])
            return try AccountManager.deleteCompletedSendAtomic(outboxId: queuedSend.outboxId, db: db)
        }
        #expect(cleanup != nil, "control: the send was finished off")
        #expect(cleanup?.serverDraftCleanup == nil, "the second account is asked to delete nothing")
        #expect(try await entries(f).isEmpty)
        try await expectRemoval(f, ofCopy: 1)
    }

    /// Both ways into the queued draft removal, one after the other: the move takes the first account's
    /// copy, the Delete the second account's when there is one.
    @Test("A draft moved to another account, sent from there and deleted from the chat after the send failed: each server copy is removed once",
          arguments: Kind.allCases, [false, true])
    func movedThenDeletedUnsent(_ kind: Kind, uploadedAgain: Bool) async throws {
        let f = try await makeFixture(kind)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        try await write(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        if uploadedAgain {
            let mock = MockEmailProvider(saveDraftResult: .created(kind.created(2)))
            try #require(try await upload(f, draftId, account: f.second, to: mock) == .completed)
        }
        let before = try await row(f, draftId)
        #expect((before.serverDraftId != nil) == uploadedAgain, "control: whether the second account's server has a copy")
        let replaced = ComposeDraftGuards.serverCopyReplacedBySend(before, sendingAccountId: f.second)
        let queuedSend = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: "Second words"),
            accountId: f.second, replyToHeaderId: nil, isForward: false,
            serverDraftId: replaced?.serverDraftId, draftUidValidity: replaced?.serverDraftUidValidity,
            draftServerFolderPath: replaced?.serverDraftFolderPath,
            draftId: draftId, instanceEpoch: cursor.newEpoch)

        let deleted = try await f.pool.write { db in
            try db.execute(sql: "UPDATE outboxMessage SET status = 'failed' WHERE id = ?", arguments: [queuedSend.outboxId])
            return try AccountManager.deleteHeldOutboxRowAndDraft(
                db: db, messageId: queuedSend.outboxId, draftKinds: [f.second: kind.runtimeKind]).cancel.deleted
        }

        #expect(deleted)
        #expect(try await f.pool.read { db in try Draft.fetchCount(db) + OutboxMessage.fetchCount(db) } == 0)
        // Gmail names a draft it deletes by the draft's own id, and the copy a move left by its message's.
        let second = kind == .gmail ? "resource-2" : kind.copyId(2)
        let removals = try await queued(f, .deleteDraft)
        let removed = Set(removals.map { "\($0.accountId) \($0.messageIds)" })
        #expect(removals.count == (uploadedAgain ? 2 : 1), "each copy once")
        #expect(removed == Set(["\(f.first) \([kind.copyId(1)])"] + (uploadedAgain ? ["\(f.second) \([second])"] : [])))
    }

    @Test("Send works from an account without a Drafts folder: the email is in the Outbox, and the first account's copy goes")
    func sentFromAnAccountWithoutADraftsFolder() async throws {
        let f = try await makeFixture(.imap, secondHasDrafts: false)
        defer { finish(f) }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await uploadedDraft(f, draftId: draftId, cursor: cursor)
        var sending = try await row(f, draftId)
        sending.accountId = f.second
        sending.updatedAt += 1
        let draft = sending
        let saved = try await cursor.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(draft, epoch: epoch, expectedPredecessor: predecessor, forSend: true)
        }
        #expect(saved == .applied)
        let queuedSend = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: "First words"),
            accountId: f.second, replyToHeaderId: nil, isForward: false, serverDraftId: nil,
            draftId: draftId, instanceEpoch: cursor.newEpoch)
        #expect(try await f.pool.read { db in try OutboxMessage.fetchOne(db, key: queuedSend.outboxId) }?.accountId == f.second)
        #expect(try await entries(f).isEmpty)
        try await expectRemoval(f, ofCopy: 1)
        #expect(try await queued(f, .saveDraft).isEmpty)
    }

    @Test("Send names the server copy it replaces only on the account it sends from")
    func copyReplacedBySend() {
        let draft = Draft(
            id: "draft", accountId: "first", toJSON: "[]", ccJSON: "[]", bccJSON: "[]", subject: "", body: "",
            replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: 0, updatedAt: 0, serverDraftId: "4242")
        #expect(ComposeDraftGuards.serverCopyReplacedBySend(draft, sendingAccountId: "first")?.serverDraftId == "4242")
        #expect(ComposeDraftGuards.serverCopyReplacedBySend(draft, sendingAccountId: "second") == nil)
        #expect(ComposeDraftGuards.serverCopyReplacedBySend(nil, sendingAccountId: "first") == nil)
    }

    /// Source fence on the wiring only: what the values do is tested above.
    @Test("Compose's Send hands the Outbox the copy it replaces, and holds a moved draft's upload before it saves")
    func sendIsWired() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for wiring in [
            "let replacedCopy = ComposeDraftGuards.serverCopyReplacedBySend(draftRecord, sendingAccountId: snapshot.account.id)",
            "serverDraftId: replacedCopy?.serverDraftId, draftUidValidity: replacedCopy?.serverDraftUidValidity, "
                + "draftServerFolderPath: replacedCopy?.serverDraftFolderPath, serverDraftGmailMessageId: { "
                + "guard replacedCopy != nil,",
            "if let draftRecord, draftRecord.accountId != snapshot.account.id { "
                + "DraftSessionRegistry.shared.holdUploadWhileOpen(snapshot.draftId) } "
                + "guard try await saveThroughGeneration(ownedDraft, forSend: true) == .applied else {",
        ] {
            #expect(source.contains(wiring), "Send lacks `\(wiring)`")
        }
    }

    // MARK: - The real queue

    @Test("Through the real queue, two IMAP servers: the draft leaves the first server's Drafts and is in the second's")
    func throughTheQueue() async throws {
        let f = try await makeFixture(.imap)
        var servers: [FakeIMAPServer] = [], providers: [IMAPProvider] = []
        for account in [f.first, f.second] {
            let server = FakeIMAPServer(mailboxes: ["INBOX": [], Self.drafts: []])
            server.setUidValidity(Self.epoch, for: "INBOX")
            server.setUidValidity(Self.epoch, for: Self.drafts)
            try server.start()
            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await provider.connect()
            await AccountManager.shared.registerProviderForTesting(accountId: account, provider: provider)
            servers.append(server)
            providers.append(provider)
        }
        func copies() -> [Int] { servers.map { $0.messageIDs(in: Self.drafts).count } }
        let draftId = "draft-\(UUID().uuidString)", cursor = newCursor()
        try await save(f.pool, draftId, from: f.first, body: "First words", cursor: cursor)
        await settle()
        #expect(copies() == [1, 0], "control: uploaded to the first account")
        try await save(f.pool, draftId, from: f.second, body: "Second words", cursor: cursor)
        await settle()
        #expect(copies() == [0, 1])
        let draft = try await row(f, draftId)
        #expect(draft.accountId == f.second && draft.serverPushStatus == "pushed")
        #expect(try await entries(f).map(\.accountId) == [f.second])
        #expect(try await f.pool.read { db in try PendingOperation.fetchCount(db) } == 0)

        for account in [f.first, f.second] {
            await AccountManager.shared.unregisterProviderForTesting(accountId: account)
        }
        for provider in providers { try? await provider.disconnect() }
        for server in servers { server.stop() }
        finish(f)
    }

    /// Runs the queue until no run is going on or asked for.
    private func settle() async {
        for _ in 0..<200 {
            await AccountManager.shared.drainPendingQueue()
            try? await Task.sleep(for: .milliseconds(10))
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { return }
        }
        Issue.record("the queue never came to rest")
    }
}
