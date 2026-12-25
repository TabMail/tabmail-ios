/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A draft already uploaded has one Drafts entry, under its server copy's key.
/// Saving it again before the next upload lands, by an Undo Send or by an edit
/// made offline, keeps that ONE entry with the latest words, and the next upload
/// sends those words to the same server copy.
///
/// The first upload runs the production push (`DraftStore.pushDraftToServer`)
/// against `MockEmailProvider`, which moves the Drafts entry to the server key.
/// Every header in the Drafts folder is counted, native and placeholder alike.
/// IMAP and demo name the moved entry by the row's server id; Gmail by the
/// copy's message id (`Draft.serverDraftMessageId`), while the row's server id
/// is the draft resource id (ios#1094).
///
/// `.serialized` + `.processGlobalState`: rebinds `AppDatabase.shared` and uses
/// `PendingSendService.shared`. example.com addresses only; every instant
/// derives from `Date()`.
@Suite("An uploaded draft keeps one Drafts entry", .serialized, .processGlobalState)
@MainActor
struct UploadedDraftSingleEntryTests {
    enum Kind: String, CaseIterable, Sendable {
        case imap, demo, gmail

        var runtimeKind: DraftRuntimeIdentityKind {
            switch self {
            case .imap: .imap
            case .demo: .demo
            case .gmail: .gmail
            }
        }

        func accountId() -> String {
            self == .demo ? DemoSeed.demoAccountId : "uploaded-\(rawValue)-\(UUID().uuidString)"
        }

        /// The Gmail draft resource: kept by every upload of the draft, and the
        /// id of no Drafts entry.
        static let gmailResourceId = "gmail-draft-r4242"

        var created: DraftCreatedAddress {
            switch self {
            case .imap: .imap(folder: UploadedDraftSingleEntryTests.draftsPath,
                              uidValidity: UploadedDraftSingleEntryTests.imapEpoch, uid: 4242)
            case .demo: .demo(localId: "demo-draft-4242")
            case .gmail: .gmail(resourceId: Self.gmailResourceId, containedMessageId: "gmail-message-4242")
            }
        }

        /// The id the server copy's Drafts entry is keyed by.
        var serverId: String {
            switch self {
            case .imap: "4242"
            case .demo: "demo-draft-4242"
            case .gmail: "gmail-message-4242"
            }
        }

        /// The row's `serverDraftId` after the first upload.
        var serverDraftId: String { self == .gmail ? Self.gmailResourceId : serverId }

        /// The address a replacement upload returns: the old copy is deleted and
        /// the new one appended under a different id. A Gmail update keeps the
        /// draft resource and returns its new copy's message id.
        var replacement: DraftCreatedAddress {
            switch self {
            case .imap: .imap(folder: UploadedDraftSingleEntryTests.draftsPath,
                              uidValidity: UploadedDraftSingleEntryTests.imapEpoch, uid: 4343)
            case .demo: .demo(localId: "demo-draft-4343")
            case .gmail: .gmail(resourceId: Self.gmailResourceId, containedMessageId: "gmail-message-4343")
            }
        }

        var replacementServerId: String {
            switch self {
            case .imap: "4343"
            case .demo: "demo-draft-4343"
            case .gmail: "gmail-message-4343"
            }
        }

        /// The row's `serverDraftId` after the replacement upload.
        var replacementServerDraftId: String { self == .gmail ? Self.gmailResourceId : replacementServerId }

        var identity: DraftDeleteIdentity {
            switch self {
            case .imap: .imap(folder: UploadedDraftSingleEntryTests.draftsPath,
                              uidValidity: UploadedDraftSingleEntryTests.imapEpoch, uid: 4242)
            case .demo: .demo(localId: "demo-draft-4242")
            case .gmail: .gmail(resourceId: Self.gmailResourceId)
            }
        }
    }

    nonisolated static let draftsPath = "Drafts"
    nonisolated static let imapEpoch = 7

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
        let kind: Kind
        var draftsFolderId: String { "\(accountId):\(UploadedDraftSingleEntryTests.draftsPath)" }
    }

    private func makeFixture(_ kind: Kind) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let accountId = kind.accountId()
        try pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: "sender@example.com", displayName: "Sender", provider: .imap)
            account.id = accountId
            try account.insert(db)
            var drafts = Folder(name: Self.draftsPath, path: Self.draftsPath, role: .drafts, accountId: accountId)
            // Only an IMAP mailbox has a UIDVALIDITY; a demo folder never does.
            if kind == .imap { drafts.lastKnownUidValidity = Self.imapEpoch }
            try drafts.insert(db)
        }
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prior = current
            current = appDatabase
            return prior
        }
        return Fixture(pool: pool, directory: directory, previous: previous, accountId: accountId, kind: kind)
    }

    private func finish(_ fixture: Fixture) {
        PendingSendService.shared.dismiss()
        InstalledTestDatabaseLifetime.finish(
            previous: fixture.previous, pool: fixture.pool, directory: fixture.directory)
    }

    private func row(_ fixture: Fixture, _ id: String) async throws -> Draft {
        try #require(try await fixture.pool.read { db in try Draft.fetchOne(db, key: id) })
    }

    private func allDraftsEntries(_ fixture: Fixture) async throws -> [(MessageHeader, MessageBody?)] {
        try await fixture.pool.read { db in
            try MessageHeader
                .filter(Column("folderId") == fixture.draftsFolderId)
                .fetchAll(db)
                .map { header in (header, try MessageBody.filter(Column("id") == header.id).fetchOne(db)) }
        }
    }

    /// Writes `body` through `cursor` as the compose does, at a time after the
    /// row's own.
    private func write(
        _ fixture: Fixture, draftId: String, body: String, cursor: ComposeGenerationCursor
    ) async throws {
        let now = Date().timeIntervalSince1970
        var draft = try await fixture.pool.read { db in try Draft.fetchOne(db, key: draftId) }
            ?? Draft(
                id: draftId, accountId: fixture.accountId,
                toJSON: Draft.encodeStringArray(["recipient@example.com"]),
                ccJSON: Draft.encodeStringArray([]), bccJSON: Draft.encodeStringArray([]),
                subject: "Quarterly plan", body: body,
                replyToId: nil, isForward: false, editHistoryJSON: nil,
                createdAt: now, updatedAt: now)
        draft.body = body
        draft.updatedAt = max(draft.updatedAt + 1, now)
        let snapshot = draft
        let result = try await cursor.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(snapshot, epoch: epoch, expectedPredecessor: predecessor)
        }
        #expect(result == .applied)
    }

    private func push(
        _ fixture: Fixture, draftId: String, mock: MockEmailProvider
    ) async throws -> DraftStore.PushDisposition {
        let epoch = try #require(try await row(fixture, draftId).instanceEpoch)
        return try await DraftStore.shared.pushDraftToServer(
            draftId: draftId, accountId: fixture.accountId, expectedInstanceEpoch: epoch, provider: mock,
            runtimeKind: fixture.kind.runtimeKind, draftsFolderPath: Self.draftsPath)
    }

    /// A draft saved and uploaded through production: one Drafts entry, now
    /// under the server copy's key.
    private func uploadedDraft(
        _ fixture: Fixture, mock: MockEmailProvider
    ) async throws -> (draftId: String, cursor: ComposeGenerationCursor, serverHeaderId: String) {
        let draftId = "draft-\(UUID().uuidString)"
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        try await write(fixture, draftId: draftId, body: "First version of the plan.", cursor: cursor)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: fixture.accountId) == .queued)
        #expect(try await push(fixture, draftId: draftId, mock: mock) == .completed)

        let serverHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath, messageId: fixture.kind.serverId)
        let entries = try await allDraftsEntries(fixture)
        try #require(entries.map(\.0.id) == [serverHeaderId],
                     "precondition: the upload left \(entries.map(\.0.id))")
        #expect(try await row(fixture, draftId).serverDraftId == fixture.kind.serverDraftId)
        return (draftId, cursor, serverHeaderId)
    }

    /// The Drafts entry under `headerId`, and whether an ordinary action on it
    /// (flag, mark read, move) is admitted now, by the check every such gesture
    /// passes (`AccountManager.admittedOrdinaryActionTargets`).
    private func entryAndAdmission(
        _ fixture: Fixture, headerId: String
    ) async throws -> (entry: MessageHeader, admittedIds: [String]) {
        try await fixture.pool.read { db in
            let found = try MessageHeader.fetchOne(db, key: headerId)
            let entry = try #require(found, "no Drafts entry at \(headerId)")
            let admission = try AccountManager.admittedOrdinaryActionTargets(
                [entry], accountId: fixture.accountId, folderPath: Self.draftsPath, db: db)
            return (entry, admission?.providerIds ?? [])
        }
    }

    /// Exactly one Drafts entry, the server copy's, showing `words`; and the next
    /// upload sends `words` to that same server copy.
    private func expectOneEntryAndUpload(
        _ fixture: Fixture, draftId: String, serverHeaderId: String,
        mock: MockEmailProvider, words: String
    ) async throws {
        let entries = try await allDraftsEntries(fixture)
        #expect(entries.count == 1, "Drafts shows \(entries.count) entries: \(entries.map(\.0.id))")
        guard entries.count == 1 else { return }
        #expect(entries[0].0.id == serverHeaderId)
        if fixture.kind == .imap {
            // The server copy's entry keeps the epoch its UID was observed under.
            #expect(entries[0].0.observedUidValidity == Self.imapEpoch,
                    "the entry's epoch became \(String(describing: entries[0].0.observedUidValidity))")
        }
        #expect(entries[0].0.snippet.contains(words))
        #expect(entries[0].1?.htmlContent?.contains(words) == true)
        #expect(try await row(fixture, draftId).serverDraftId == fixture.kind.serverDraftId)

        #expect(try await push(fixture, draftId: draftId, mock: mock) == .completed)
        let payloads = await mock.savedDraftPayloads
        let last = try #require(payloads.last)
        #expect(last.draft.body.contains(words), "the upload sent \(last.draft.body)")
        #expect(last.existingIdentity == fixture.kind.identity,
                "the upload named \(String(describing: last.existingIdentity))")
    }

    /// After a replacement upload that returned a new id: exactly one Drafts
    /// entry, under the new id, and it is this draft's (its words, its message
    /// id and the row's RFC Message-ID).
    private func expectOneEntryAfterReplacement(
        _ fixture: Fixture, draftId: String, words: String
    ) async throws {
        let newHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath,
            messageId: fixture.kind.replacementServerId)
        let draft = try await row(fixture, draftId)
        #expect(draft.serverDraftId == fixture.kind.replacementServerDraftId)
        let entries = try await allDraftsEntries(fixture)
        #expect(entries.count == 1, "Drafts shows \(entries.count) entries: \(entries.map(\.0.id))")
        guard entries.count == 1 else { return }
        #expect(entries[0].0.id == newHeaderId)
        #expect(entries[0].0.messageId == fixture.kind.replacementServerId)
        #expect(entries[0].0.rfc822MessageId == draft.rfc822MessageId)
        #expect(entries[0].0.snippet.contains(words))
        #expect(entries[0].1?.htmlContent?.contains(words) == true)
    }

    @Test("Undo Send of an uploaded draft keeps one Drafts entry with the words sent", arguments: Kind.allCases)
    func undoOfUploadedDraftKeepsOneEntry(_ kind: Kind) async throws {
        let fixture = try makeFixture(kind)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)
        let latest = "Final version of the plan, with the new dates."

        // Edited offline, then sent; Undo.
        try await write(fixture, draftId: uploaded.draftId, body: latest, cursor: uploaded.cursor)
        var outbox = OutboxMessage(
            accountId: fixture.accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: latest))
        outbox.draftId = uploaded.draftId
        outbox.instanceEpoch = uploaded.cursor.newEpoch
        outbox.holdUntil = Date().addingTimeInterval(
            SyncConfig.outboxUndoHoldSeconds + SyncConfig.outboxClaimBufferSeconds)
        let held = outbox
        try await fixture.pool.write { db in try held.insert(db) }
        PendingSendService.shared.present(
            outboxId: held.id, draftId: uploaded.draftId, instanceEpoch: uploaded.cursor.newEpoch,
            toSummary: "To: recipient@example.com", holdUntil: held.holdUntil)
        let snapshot = try #require(PendingSendService.shared.tapToastUndo(), "the Undo was not confirmed")
        #expect(snapshot.returnedToDrafts)

        try await expectOneEntryAndUpload(
            fixture, draftId: uploaded.draftId, serverHeaderId: uploaded.serverHeaderId,
            mock: mock, words: latest)
    }

    @Test("Moving a send of an uploaded draft from the Outbox to Drafts keeps one Drafts entry with the words sent",
          arguments: Kind.allCases)
    func outboxMoveOfUploadedDraftKeepsOneEntry(_ kind: Kind) async throws {
        let fixture = try makeFixture(kind)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)
        let latest = "Final version of the plan, moved back from the Outbox."

        // Edited offline, then sent and left failed in the Outbox; moved to Drafts.
        try await write(fixture, draftId: uploaded.draftId, body: latest, cursor: uploaded.cursor)
        var outbox = OutboxMessage(
            accountId: fixture.accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Quarterly plan", body: latest))
        outbox.draftId = uploaded.draftId
        outbox.instanceEpoch = uploaded.cursor.newEpoch
        outbox.status = OutboxStatus.failed.rawValue
        let failed = outbox
        try await fixture.pool.write { db in try failed.insert(db) }
        // The move's own server save: this draft, its generation, the sending
        // account and the Drafts folder.
        let draftId = uploaded.draftId
        let epoch = uploaded.cursor.newEpoch
        let accountId = fixture.accountId
        let movesSaves: @Sendable (Database) throws -> Int = { db in
            try PendingOperation.fetchAll(db).filter {
                $0.type == .saveDraft && $0.draftId == draftId && $0.instanceEpoch == epoch
                    && $0.accountId == accountId && $0.folderPath == Self.draftsPath
            }.count
        }
        let savesBefore = try await fixture.pool.read(movesSaves)

        let result = AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(failed.id)
        #expect(result == .moved)
        let savesAfter = try await fixture.pool.read(movesSaves)
        #expect(savesAfter == savesBefore + 1, "the move must queue its own server save: \(savesBefore) -> \(savesAfter)")

        try await expectOneEntryAndUpload(
            fixture, draftId: uploaded.draftId, serverHeaderId: uploaded.serverHeaderId,
            mock: mock, words: latest)
    }

    @Test("A replacement upload with a new id leaves one Drafts entry, this draft's", arguments: Kind.allCases)
    func replacementUploadMovesTheOneEntry(_ kind: Kind) async throws {
        let fixture = try makeFixture(kind)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)
        let edited = "Edited before the replacement upload."

        try await write(fixture, draftId: uploaded.draftId, body: edited, cursor: uploaded.cursor)
        #expect(await AccountManager.shared.queueDraftSave(
            draftId: uploaded.draftId, accountId: fixture.accountId) == .queued)
        let oldKey = ContentKey(rawValue: uploaded.serverHeaderId)
        let newKey = ContentKey(rawValue: MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath, messageId: kind.replacementServerId))
        defer { Task { try? await SearchIndex.shared.removeMessages(contentKeys: [oldKey, newKey]) } }
        try #require(try await SearchIndex.shared.isIndexed(contentKey: oldKey),
                     "precondition: the server copy's entry is searchable before the replacement")
        try #require(try await SearchIndex.shared.bodyText(contentKey: oldKey)?.contains(edited) == true,
                     "precondition: its search entry holds the latest words")

        await mock.setSaveDraftResult(.created(kind.replacement))
        #expect(try await push(fixture, draftId: uploaded.draftId, mock: mock) == .completed)

        try await expectOneEntryAfterReplacement(fixture, draftId: uploaded.draftId, words: edited)
        #expect(try await !SearchIndex.shared.isIndexed(contentKey: oldKey),
                "the replaced address is still in search")
        #expect(try await SearchIndex.shared.isIndexed(contentKey: newKey),
                "the new address is not in search")
        let newBody = try await SearchIndex.shared.bodyText(contentKey: newKey)
        #expect(newBody?.contains(edited) == true, "the new search entry holds \(newBody ?? "nothing")")

        // Every IMAP re-save APPENDs a new UID under the epoch the folder already
        // holds: the new entry records that epoch, so an action on it goes through
        // now rather than waiting for the next Drafts sync.
        if kind == .imap {
            let (entry, admittedIds) = try await entryAndAdmission(fixture, headerId: newKey.rawValue)
            #expect(entry.observedUidValidity == Self.imapEpoch,
                    "the replacement entry's epoch is \(String(describing: entry.observedUidValidity))")
            #expect(admittedIds == [Kind.imap.replacementServerId],
                    "an action on the replacement entry admitted \(admittedIds)")
        }
    }

    /// A view or a saved chat holding the draft's Drafts entry follows each
    /// upload: from the placeholder to the server's copy, then from that copy to
    /// the one a replacement upload returns. Each move is posted once its write
    /// commits, and the saved chat moves to the new row in that write.
    @Test("Each upload's move of the Drafts entry is posted, and the saved chat follows it")
    func eachUploadPostsItsMoveAndTheChatFollows() async throws {
        let fixture = try makeFixture(.imap)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(Kind.imap.created))
        let draftId = "draft-\(UUID().uuidString)"
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let firstId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath, messageId: Kind.imap.serverId)
        let secondId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath, messageId: Kind.imap.replacementServerId)
        let posted = PlaceholderCopyRekeyTests.PostedRekeys(accountId: fixture.accountId)
        let token = posted.start()
        defer { NotificationCenter.default.removeObserver(token) }

        try await write(fixture, draftId: draftId, body: "First version of the plan.", cursor: cursor)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: fixture.accountId) == .queued)
        let admitted = try await allDraftsEntries(fixture).map(\.0)
        try #require(admitted.count == 1, "precondition: the save admitted one entry, got \(admitted.map(\.id))")
        let placeholder = admitted[0]
        defer {
            let keys = [placeholder.id, firstId, secondId].map { ContentKey(rawValue: $0) }
            Task { try? await SearchIndex.shared.removeMessages(contentKeys: keys) }
        }
        let tag = "upload-chat-\(UUID().uuidString.prefix(8))"
        let session = SavedChatFixture.sessionId(accountId: fixture.accountId, stableId: placeholder.stableId)
        try await fixture.pool.write { db in
            try SavedChatFixture.insert(tag: tag, sessionId: session, namingHeaderId: placeholder.id, db: db)
        }
        #expect(try await push(fixture, draftId: draftId, mock: mock) == .completed)
        // The epoch the copy's UID was observed under, as the next Drafts sync records it.
        try await fixture.pool.write { db in
            try db.execute(
                sql: "UPDATE messageHeader SET observedUidValidity = ? WHERE id = ?",
                arguments: [Self.imapEpoch, firstId])
        }
        let storedFirst = try await fixture.pool.read { try MessageHeader.fetchOne($0, key: firstId) }
        let first = try #require(storedFirst, "precondition: the upload moved the entry to the server's copy")

        try await write(fixture, draftId: draftId, body: "Edited before the replacement upload.", cursor: cursor)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: fixture.accountId) == .queued)
        let storedBeforeReplacement = try await fixture.pool.read { try MessageHeader.fetchOne($0, key: firstId) }
        let beforeReplacement = try #require(storedBeforeReplacement, "precondition: the save kept the copy's entry")
        await mock.setSaveDraftResult(.created(Kind.imap.replacement))
        #expect(try await push(fixture, draftId: draftId, mock: mock) == .completed)
        let storedSecond = try await fixture.pool.read { try MessageHeader.fetchOne($0, key: secondId) }
        let second = try #require(storedSecond, "precondition: the replacement moved the entry to the new copy")

        let moves = [
            HeaderRekeyRecord(
                oldHeaderId: placeholder.id, newHeaderId: firstId, newProviderMessageId: Kind.imap.serverId,
                carriesProviderAuthority: false, stableIds: StableIds(from: placeholder, to: first)),
            HeaderRekeyRecord(
                oldHeaderId: firstId, newHeaderId: secondId, newProviderMessageId: Kind.imap.replacementServerId,
                carriesProviderAuthority: false, stableIds: StableIds(from: beforeReplacement, to: second)),
        ]
        let postedMoves = posted.all
        #expect(postedMoves == moves)
        let chat = try await fixture.pool.read { try SavedChatFixture.read(tag: tag, db: $0) }
        let chatFollowed = SavedChatFixture.expected(
            sessionId: SavedChatFixture.sessionId(accountId: fixture.accountId, stableId: second.stableId),
            namingHeaderId: secondId)
        #expect(chat == chatFollowed)
    }

    @Test("An uploaded IMAP draft's entry records the server's UIDVALIDITY and takes an action at once")
    func uploadRecordsTheEpochOfTheNewUid() async throws {
        let fixture = try makeFixture(.imap)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(Kind.imap.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)

        let (entry, admittedIds) = try await entryAndAdmission(fixture, headerId: uploaded.serverHeaderId)
        #expect(entry.observedUidValidity == Self.imapEpoch,
                "the entry's epoch is \(String(describing: entry.observedUidValidity))")
        #expect(admittedIds == [Kind.imap.serverId], "an action on the entry admitted \(admittedIds)")
    }

    @Test("An upload into a Drafts folder that has not yet seen a UIDVALIDITY records no epoch")
    func uploadBeforeTheFolderHasAnEpochRecordsNone() async throws {
        let fixture = try makeFixture(.imap)
        defer { finish(fixture) }
        // Drafts is still in its first-sync window: no epoch observed yet.
        try await fixture.pool.write { db in
            try db.execute(
                sql: "UPDATE folder SET lastKnownUidValidity = NULL WHERE accountId = ? AND path = ?",
                arguments: [fixture.accountId, Self.draftsPath])
        }
        let mock = MockEmailProvider(saveDraftResult: .created(Kind.imap.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)

        // Unrecorded, so the folder's first sync records it; never a stamp the
        // folder's first epoch could contradict.
        let (entry, _) = try await entryAndAdmission(fixture, headerId: uploaded.serverHeaderId)
        #expect(entry.observedUidValidity == nil,
                "the entry's epoch is \(String(describing: entry.observedUidValidity))")
    }

    @Test("A replacement UID from a UIDVALIDITY the folder has not reached is not given the old copy's epoch")
    func replacementUnderANewEpochRecordsNoEpoch() async throws {
        let fixture = try makeFixture(.imap)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(Kind.imap.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)
        let edited = "Edited before the mailbox was renumbered."

        // A Drafts sync has seen the uploaded copy under the folder's epoch.
        try await fixture.pool.write { db in
            try db.execute(
                sql: "UPDATE messageHeader SET observedUidValidity = ? WHERE id = ?",
                arguments: [Self.imapEpoch, uploaded.serverHeaderId])
        }
        // The server renumbered Drafts and appended the new copy under the new
        // epoch; the folder still holds the old one until its next sync.
        let newEpoch = Self.imapEpoch + 1
        try await write(fixture, draftId: uploaded.draftId, body: edited, cursor: uploaded.cursor)
        #expect(await AccountManager.shared.queueDraftSave(
            draftId: uploaded.draftId, accountId: fixture.accountId) == .queued)
        await mock.setSaveDraftResult(.created(.imap(
            folder: Self.draftsPath, uidValidity: newEpoch, uid: 4343)))
        #expect(try await push(fixture, draftId: uploaded.draftId, mock: mock) == .completed)

        let newHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: Self.draftsPath,
            messageId: Kind.imap.replacementServerId)
        let (entry, admittedIds) = try await entryAndAdmission(fixture, headerId: newHeaderId)
        // Neither the old copy's epoch (UID 4343 was never in that numbering) nor
        // the new one (the folder has not confirmed it): unrecorded, so the next
        // Drafts sync records it and an action waits for that, never refused for good.
        #expect(entry.observedUidValidity == nil,
                "the entry's epoch is \(String(describing: entry.observedUidValidity))")
        #expect(admittedIds.isEmpty, "an action on the entry admitted \(admittedIds)")
    }

    @Test("After a UIDVALIDITY reset, saving an uploaded draft leaves the message now at its UID unchanged")
    func uidValidityResetLeavesOtherMessageUnchanged() async throws {
        let fixture = try makeFixture(.imap)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(Kind.imap.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)

        // The mailbox is renumbered; UID 4242 now belongs to another message.
        let otherSubject = "Another message"
        let otherBody = "<p>Words of another message.</p>"
        let newEpoch = Self.imapEpoch + 1
        try await fixture.pool.write { db in
            var folder = try #require(try Folder.fetchOne(db, key: fixture.draftsFolderId))
            folder.lastKnownUidValidity = newEpoch
            try folder.update(db)
            var other = try #require(try MessageHeader.fetchOne(db, key: uploaded.serverHeaderId))
            other.subject = otherSubject
            other.snippet = "Words of another message."
            other.observedUidValidity = newEpoch
            try other.update(db)
            try MessageBody(contentKey: ContentKey(rawValue: uploaded.serverHeaderId), htmlContent: otherBody).save(db)
        }

        let edited = "Edited after the reset."
        try await write(fixture, draftId: uploaded.draftId, body: edited, cursor: uploaded.cursor)
        #expect(await AccountManager.shared.queueDraftSave(
            draftId: uploaded.draftId, accountId: fixture.accountId) == .queued)

        let entries = try await allDraftsEntries(fixture)
        let other = try #require(entries.first { $0.0.id == uploaded.serverHeaderId })
        #expect(other.0.subject == otherSubject)
        #expect(other.0.snippet == "Words of another message.")
        #expect(other.0.observedUidValidity == newEpoch)
        #expect(other.1?.htmlContent == otherBody)
        let own = entries.filter { $0.0.id != uploaded.serverHeaderId }
        #expect(own.count == 1, "the draft's own entry: \(own.map(\.0.id))")
        guard own.count == 1 else { return }
        #expect(own[0].1?.htmlContent?.contains(edited) == true)
    }

    @Test("Saving a Gmail draft adopted from another app keeps its one Drafts entry")
    func savedAdoptedGmailDraftKeepsOneEntry() async throws {
        let fixture = try makeFixture(.gmail)
        defer { finish(fixture) }
        let messageId = Kind.gmail.serverId
        var listed = MessageHeader(
            messageId: messageId, subject: "Quarterly plan", from: "sender@example.com",
            fromAddress: "sender@example.com", to: "recipient@example.com", date: Date(), snippet: "",
            folderId: fixture.draftsFolderId, accountId: fixture.accountId, folderPath: Self.draftsPath,
            isInInbox: false)
        listed.rfc822MessageId = "adopted-\(UUID().uuidString)@example.com"
        let header = listed
        let adopted = try await fixture.pool.write { db -> String? in
            try header.insert(db)
            return try ExternalDraftAdoption.insertAdoptedDraft(
                db: db, header: header,
                address: .gmail(resourceId: Kind.gmailResourceId, containedMessageId: messageId),
                runtimeKind: .gmail,
                content: .init(subject: "Quarterly plan", to: "recipient@example.com", cc: "", bcc: "",
                               body: "Written in another app.", attachmentsDirName: nil, attachmentCount: 0))
        }
        let draftId = try #require(adopted, "precondition: the listed copy was adopted")
        let edited = "Edited after opening it in TabMail."

        let loaded = try await row(fixture, draftId)
        let observed = loaded.instanceEpoch.flatMap { $0.isEmpty ? nil : $0 }
        let cursor = ComposeGenerationCursor(
            newEpoch: observed ?? UUID().uuidString, initialExpectedPredecessor: observed)
        try await write(fixture, draftId: draftId, body: edited, cursor: cursor)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: fixture.accountId) == .queued)

        let entries = try await allDraftsEntries(fixture)
        #expect(entries.map(\.0.id) == [header.id], "Drafts shows \(entries.map(\.0.id))")
        #expect(entries.first?.0.snippet.contains(edited) == true)
    }

    @Test("An offline edit-save of an uploaded draft keeps one Drafts entry with the new words", arguments: Kind.allCases)
    func offlineEditOfUploadedDraftKeepsOneEntry(_ kind: Kind) async throws {
        let fixture = try makeFixture(kind)
        defer { finish(fixture) }
        let mock = MockEmailProvider(saveDraftResult: .created(kind.created))
        let uploaded = try await uploadedDraft(fixture, mock: mock)
        let edited = "Edited while offline."

        // The reopened draft's compose builds its cursor from the row, as its loader does.
        let loaded = try await row(fixture, uploaded.draftId)
        let observed = loaded.instanceEpoch.flatMap { $0.isEmpty ? nil : $0 }
        let composeCursor = ComposeGenerationCursor(
            newEpoch: observed ?? UUID().uuidString, initialExpectedPredecessor: observed)
        try await write(fixture, draftId: uploaded.draftId, body: edited, cursor: composeCursor)
        #expect(await AccountManager.shared.queueDraftSave(
            draftId: uploaded.draftId, accountId: fixture.accountId) == .queued)

        try await expectOneEntryAndUpload(
            fixture, draftId: uploaded.draftId, serverHeaderId: uploaded.serverHeaderId,
            mock: mock, words: edited)
    }
}
