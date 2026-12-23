/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// One case of `ChangeApplyTests.firstReadInsertsWithinTheHeldRange`: the
/// folder's held range (days back; nil: none), whether its older-mail walk has
/// completed, the message's age in days, and whether the first read inserts it.
/// At file scope: a `@Test` trait cannot name a static member of its own type.
struct FirstReadHeldRangeCase: Sendable, CustomTestStringConvertible {
    let heldDaysAgo: Double?
    let walkComplete: Bool
    let messageDaysAgo: Double
    let inserts: Bool

    var testDescription: String {
        let range = heldDaysAgo.map { "held from \(Int($0)) days back" } ?? "no held range"
        let walk = walkComplete ? "walk completed" : "walk not completed"
        return "\(range), \(walk), message \(Int(messageDaysAgo)) days old: \(inserts ? "inserted" : "not inserted")"
    }
}

let firstReadHeldRangeCases: [FirstReadHeldRangeCase] = [
    FirstReadHeldRangeCase(heldDaysAgo: nil, walkComplete: false, messageDaysAgo: 2, inserts: false),
    FirstReadHeldRangeCase(heldDaysAgo: nil, walkComplete: true, messageDaysAgo: 2, inserts: true),
    FirstReadHeldRangeCase(heldDaysAgo: nil, walkComplete: true, messageDaysAgo: 400, inserts: true),
    FirstReadHeldRangeCase(heldDaysAgo: 30, walkComplete: false, messageDaysAgo: 60, inserts: false),
    FirstReadHeldRangeCase(heldDaysAgo: 30, walkComplete: true, messageDaysAgo: 60, inserts: false),
    FirstReadHeldRangeCase(heldDaysAgo: 30, walkComplete: true, messageDaysAgo: 2, inserts: true),
]

/// The generic change apply (ADR-IOS-111), driven through the public entry
/// (`SyncEngine.performDeltaSync`) with a scripted `MockEmailProvider` reader, so
/// every rule is checked independently of any provider's reader.
///
/// `.serialized, .processGlobalState`: these tests swap `AppDatabase.shared` and
/// write `AccountManager.shared`'s recently-completed set.
@Suite("Change apply: the generic rules", .serialized, .processGlobalState)
struct ChangeApplyTests {

    struct World {
        let pool: DatabasePool
        let accountId: String
        let mock: MockEmailProvider

        var inboxId: String { "\(accountId):INBOX" }
        var archiveId: String { "\(accountId):Archive" }
        var draftsId: String { "\(accountId):Drafts" }

        func account() throws -> Account {
            try pool.read { db in try Account.fetchOne(db, key: accountId) }!
        }

        /// Script the next reads: each call takes the next builder.
        func script(_ builders: [@Sendable (ChangeCursor, ChangeRequest) -> ChangeSet]) async {
            let queue = Mutex(builders)
            await mock.setChangeReader { cursor, request in
                let next = queue.withLock { $0.isEmpty ? nil : $0.removeFirst() }
                return next?(cursor, request) ?? ChangeSet(account: .keep, folderList: nil, folders: [])
            }
        }

        @discardableResult
        func pass() async throws -> (succeeded: Bool, hadChanges: Bool) {
            try await SyncEngine().performDeltaSync(account: try account(), provider: mock)
        }

        func outcome() async throws -> ChangePassOutcome {
            try await SyncEngine().performChangePass(account: try account(), provider: mock)
        }

        func row(_ messageId: String, in folderId: String) throws -> MessageHeader? {
            try pool.read { db in
                try MessageHeader.filter(Column("messageId") == messageId && Column("folderId") == folderId).fetchOne(db)
            }
        }

        func state(_ folderId: String) throws -> FolderChangeState {
            FolderChangeState(raw: try pool.read { db in try Folder.fetchOne(db, key: folderId)?.changeState })
        }

        func insertRow(_ messageId: String, in folderId: String, path: String, isRead: Bool = false, isFlagged: Bool = false) throws {
            var header = MessageHeader(
                messageId: messageId, subject: "apply \(messageId)", from: "Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com",
                date: Date().addingTimeInterval(-3 * 86_400), snippet: "apply fixture",
                folderId: folderId, accountId: accountId, folderPath: path, isInInbox: path == "INBOX")
            header.rfc822MessageId = ChangeApplyTests.rfc(messageId)
            header.isRead = isRead
            header.isFlagged = isFlagged
            header.headerComplete = true
            try pool.write { db in try header.insert(db) }
        }

        func insertOp(_ type: OperationType, ids: [String], path: String) throws {
            var op = PendingOperation(type: type, messageIds: ids, accountId: accountId, folderPath: path)
            try pool.write { db in try op.insert(db) }
        }
    }

    static func rfc(_ id: String) -> String { "\(id)-apply@example.com" }

    static func info(_ id: String, isRead: Bool = false, isFlagged: Bool = false, labels: [String] = [],
                     isReplied: Bool = false, actionTag: ActionTag? = nil,
                     date: Date = Date().addingTimeInterval(-2 * 86_400), hasAttachments: Bool = false) -> MessageHeaderInfo {
        var info = MessageHeaderInfo(
            messageId: id, rfc822MessageId: rfc(id), inReplyTo: nil,
            references: ["parent-\(id)@example.com"], threadId: nil, subject: "apply \(id)", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
            date: date, snippet: "apply snippet",
            isRead: isRead, isFlagged: isFlagged, hasAttachments: hasAttachments,
            isReplied: isReplied, isForwarded: false, actionTag: actionTag)
        info.userLabelIds = labels
        // Both readers send the message's whole label set (#882).
        info.userLabelIdsAreAuthoritative = true
        return info
    }

    static func withWorld(_ body: (World) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let accountId = "capply-\(UUID().uuidString.prefix(8).lowercased())"
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        var account = Account(emailAddress: "\(accountId)@example.com", displayName: "Apply", provider: .gmail)
        account.id = accountId
        account.lastHistoryId = "100"
        account.lastFullSyncAt = Date()
        let toInsert = account
        try await pool.write { db in
            try toInsert.insert(db)
            for (path, role) in [("INBOX", FolderRole.inbox), ("Archive", .archive), ("Drafts", .drafts)] {
                try Folder(name: path, path: path, role: role, accountId: accountId).insert(db)
            }
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        let world = World(pool: pool, accountId: accountId, mock: MockEmailProvider())
        try await body(world)
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        await UnreadCountManager.shared.awaitIdleForTesting()
    }

    /// A tracked read naming only the given folders' changes.
    static func tracked(
        _ request: ChangeRequest, cursor: String = "200", addressEpoch: Int? = nil,
        records: [String: [ChangeRecord]] = [:], removals: [String: [String]] = [:]
    ) -> ChangeSet {
        ChangeSet(account: .set(cursor), folderList: nil, folders: request.folders.map {
            FolderChanges(folderId: $0.id, status: .tracked, addressEpoch: addressEpoch,
                          records: records[$0.id] ?? [], removals: removals[$0.id] ?? [])
        })
    }

    // MARK: - A first read's held range (#1363)

    /// A first-read (baseline) record for a message the folder does not hold
    /// inserts it only within the folder's held range (`Folder.oldestSyncedDate`).
    /// With no range, it inserts once the folder's older-mail walk has completed
    /// (`Folder.backfillComplete`: the walk found the folder empty, so the
    /// device holds the whole folder), whatever the message's date, and inserts
    /// nothing before. A completed walk never widens a range. The apply reads
    /// both from the folder row in its own transaction.
    @Test("A first read inserts a message the folder lacks within its held range only; with no range, every one once the folder's older-mail walk has completed and none before",
          arguments: firstReadHeldRangeCases)
    func firstReadInsertsWithinTheHeldRange(_ c: FirstReadHeldRangeCase) async throws {
        try await Self.withWorld { w in
            let archiveId = w.archiveId
            let heldSince = c.heldDaysAgo.map { Date().addingTimeInterval(-$0 * 86_400) }
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET oldestSyncedDate = ?, backfillComplete = ? WHERE id = ?",
                               arguments: [heldSince, c.walkComplete, archiveId])
            }
            let info = Self.info("fr-1", date: Date().addingTimeInterval(-c.messageDaysAgo * 86_400))
            let changes = FolderChanges(folderId: archiveId, status: .baselining, records: [ChangeRecord(header: info)])
            _ = try await w.pool.write { db in try SyncEngine.applyFolderChanges(changes, db: db) }
            let stored = try w.row("fr-1", in: archiveId) != nil
            #expect(stored == c.inserts, "\(c.testDescription)")
        }
    }

    // MARK: - Insert, merge, cursor

    @Test("A full record inserts the row with its fields, references and user labels; the cursor is stored last")
    func insertsAndStoresCursor() async throws {
        try await Self.withWorld { w in
            let inboxId = w.inboxId
            await w.script([{ _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("a1", labels: ["Label_7"]))]])
            }])
            let result = try await w.pass()
            #expect(result.succeeded && result.hadChanges)
            let row = try #require(try w.row("a1", in: w.inboxId))
            #expect(row.rfc822MessageId == Self.rfc("a1") && row.subject == "apply a1" && row.isInInbox)
            let refs = try await w.pool.read { db in
                try String.fetchAll(db, sql: "SELECT referencedRfc822Id FROM messageReference WHERE messageHeaderId = ?", arguments: [row.id])
            }
            #expect(!refs.isEmpty, "the references rows are written")
            let labels = try await w.pool.read { db in
                try String.fetchAll(db, sql: "SELECT ul.providerLabelId FROM messageUserLabel mul JOIN userLabel ul ON ul.id = mul.userLabelId WHERE mul.messageId = ?", arguments: [row.id])
            }
            #expect(labels == ["Label_7"])
            #expect(try w.account().lastHistoryId == "200")
        }
    }

    @Test("A partial record writes only the fields it carries")
    func partialRecordMergesPresentFieldsOnly() async throws {
        try await Self.withWorld { w in
            try w.insertRow("p1", in: w.inboxId, path: "INBOX", isRead: false, isFlagged: true)
            let inboxId = w.inboxId
            await w.script([{ _, request in
                var record = ChangeRecord(messageId: "p1")
                record.isRead = true
                return Self.tracked(request, records: [inboxId: [record]])
            }])
            try await w.pass()
            let row = try #require(try w.row("p1", in: w.inboxId))
            #expect(row.isRead == true, "the present field is written")
            #expect(row.isFlagged == true, "an absent field never overwrites")
            #expect(row.rfc822MessageId == Self.rfc("p1"), "an absent identity is kept")
        }
    }

    @Test("Replaying the same read leaves the same rows")
    func replayIsIdempotent() async throws {
        try await Self.withWorld { w in
            let inboxId = w.inboxId
            let build: @Sendable (ChangeCursor, ChangeRequest) -> ChangeSet = { _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("r1"))]])
            }
            await w.script([build, build])
            try await w.pass()
            try await w.pass()
            let count = try await w.pool.read { db in
                try MessageHeader.filter(Column("accountId") == w.accountId).fetchCount(db)
            }
            #expect(count == 1)
        }
    }

    // MARK: - Shields and the re-read list

    @Test("A flag change kept back under a pending flag op is re-read and lands once the op is gone")
    func flagShieldRechecks() async throws {
        try await Self.withWorld { w in
            try w.insertRow("f1", in: w.inboxId, path: "INBOX")
            try w.insertOp(.markUnread, ids: ["f1"], path: "INBOX")
            let inboxId = w.inboxId
            let flagged = ChangeRecord(header: Self.info("f1", isRead: true, isFlagged: true))
            let reads = Mutex(0)
            // The server reports the change once; afterwards only a re-read brings it.
            let asked = await Self.answerRereads(w, first: { request in
                let isFirst = reads.withLock { $0 += 1; return $0 == 1 }
                return Self.tracked(request, records: isFirst ? [inboxId: [flagged]] : [:])
            }, onGroup: { _, request in
                ChangeSet(account: .unchanged, folderList: nil, folders: request.folders.map {
                    FolderChanges(folderId: $0.id, status: .notRun, records: $0.id == inboxId ? [flagged] : [])
                })
            })
            try await w.pass()
            #expect(try w.row("f1", in: w.inboxId)?.isFlagged == false, "kept back under the shield")
            #expect(try w.state(w.inboxId).recheck == ["f1"], "and put on the re-read list")

            try await w.pool.write { db in _ = try PendingOperation.deleteAll(db) }
            try await w.pass()
            let row = try w.row("f1", in: w.inboxId)
            #expect(row?.isFlagged == true && row?.isRead == true, "the re-read lands once nothing shields it")
            #expect(try w.state(w.inboxId).recheck.isEmpty, "and leaves the list")
            #expect(asked().filter { $0.scope == .rereads }.map(\.recheck) == [[inboxId: ["f1"]]],
                    "only the pass after the one that kept it back read it again, once")
        }
    }

    // MARK: - User labels and replied/forwarded on a stored row (#882)

    /// The stored row's user labels, as their provider values.
    static func labels(_ w: World, _ messageId: String, in folderId: String) throws -> Set<String> {
        let rowId = try #require(try w.row(messageId, in: folderId)).id
        return try w.pool.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT ul.providerLabelId FROM messageUserLabel mul JOIN userLabel ul ON ul.id = mul.userLabelId
                WHERE mul.messageId = ?
                """, arguments: [rowId]))
        }
    }

    /// A user label on a stored row, as a sync or the user's own gesture left it.
    static func addLabel(_ w: World, _ providerLabelId: String, to messageId: String, in folderId: String) throws {
        let rowId = try #require(try w.row(messageId, in: folderId)).id
        let label = UserLabel(accountId: w.accountId, providerLabelId: providerLabelId, name: providerLabelId, isSystem: false)
        try w.pool.write { db in
            try label.insert(db, onConflict: .ignore)
            try MessageUserLabel(messageId: rowId, userLabelId: label.id).insert(db)
        }
    }

    @Test("A label change kept back under a pending label op is re-read and lands once the op is gone")
    func labelShieldRechecks() async throws {
        try await Self.withWorld { w in
            try w.insertRow("l1", in: w.inboxId, path: "INBOX")
            // The user's own label, applied locally; its op has not reached the server.
            try Self.addLabel(w, "Label_mine", to: "l1", in: w.inboxId)
            try w.insertOp(.addUserLabel, ids: ["l1"], path: "INBOX")
            let inboxId = w.inboxId
            let build: @Sendable (ChangeCursor, ChangeRequest) -> ChangeSet = { _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("l1", isRead: true, labels: ["Label_web"]))]])
            }
            await w.script([build, build])
            try await w.pass()
            #expect(try Self.labels(w, "l1", in: w.inboxId) == ["Label_mine"], "the queued label is not overwritten by the read")
            #expect(try w.row("l1", in: w.inboxId)?.isRead == true, "the read state, not shielded, still lands")
            #expect(try w.state(w.inboxId).recheck == ["l1"], "and the message is put on the re-read list")

            try await w.pool.write { db in _ = try PendingOperation.deleteAll(db) }
            try await w.pass()
            #expect(try Self.labels(w, "l1", in: w.inboxId) == ["Label_web"], "the server's set lands once nothing shields it")
            #expect(try w.state(w.inboxId).recheck.isEmpty, "and leaves the list")
        }
    }

    @Test("A record whose label set is not known (the label catalog not loaded) leaves the stored labels and settles nothing")
    func unknownLabelSetKeepsStoredLabels() async throws {
        try await Self.withWorld { w in
            try w.insertRow("l2", in: w.inboxId, path: "INBOX")
            try Self.addLabel(w, "Label_kept", to: "l2", in: w.inboxId)
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?",
                               arguments: [FolderChangeState(recheck: ["l2"]).encoded, w.inboxId])
            }
            let inboxId = w.inboxId
            await w.script([{ _, request in
                // Gmail before its catalog loads: an empty, non-authoritative list.
                var info = Self.info("l2", isRead: true, labels: [])
                info.userLabelIdsAreAuthoritative = false
                return Self.tracked(request, records: [inboxId: [ChangeRecord(header: info)]])
            }])
            try await w.pass()
            #expect(try Self.labels(w, "l2", in: w.inboxId) == ["Label_kept"], "an unknown set never wipes the labels")
            #expect(try w.row("l2", in: w.inboxId)?.isRead == true)
            #expect(try w.state(w.inboxId).recheck == ["l2"], "a record without the label set settles nothing")
        }
    }

    @Test("A record whose label set is not known keeps a held row's labels and inserts a new row with the labels it knows")
    func unknownLabelSetKeepsHeldAndInsertsKnown() async throws {
        try await Self.withWorld { w in
            // A Gmail record carrying a label id the catalog does not know (a
            // label created on the web after the catalog loaded); the reader lists
            // such a message itself (`rereadLater`).
            try w.insertRow("lu1", in: w.inboxId, path: "INBOX")
            try Self.addLabel(w, "Label_old", to: "lu1", in: w.inboxId)
            let inboxId = w.inboxId
            await w.script([{ _, request in
                var held = Self.info("lu1", isRead: true, labels: ["Label_known"])
                held.userLabelIdsAreAuthoritative = false
                var fresh = Self.info("lu2", labels: ["Label_known"])
                fresh.userLabelIdsAreAuthoritative = false
                return ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
                    FolderChanges(folderId: $0.id, status: .tracked,
                                  records: $0.id == inboxId ? [ChangeRecord(header: held), ChangeRecord(header: fresh)] : [],
                                  rereadLater: $0.id == inboxId ? ["lu1", "lu2"] : [])
                })
            }])
            try await w.pass()
            #expect(try Self.labels(w, "lu1", in: w.inboxId) == ["Label_old"], "an incomplete set never replaces the stored one")
            #expect(try w.row("lu1", in: w.inboxId)?.isRead == true, "the fields the record knows still land")
            #expect(try Self.labels(w, "lu2", in: w.inboxId) == ["Label_known"], "a new message is inserted with the labels the header knows")
            #expect(Set(try w.state(w.inboxId).recheck) == ["lu1", "lu2"], "both stay listed for a read that knows the set")
        }
    }

    @Test("A just-completed label action keeps a stale, different label set back; it lands once the shield lifts")
    func completedLabelActionShieldsStaleSet() async throws {
        try await Self.withWorld { w in
            try w.insertRow("lc1", in: w.inboxId, path: "INBOX")
            // The user's label, whose op just reached the server; the read began before it.
            try Self.addLabel(w, "Label_A", to: "lc1", in: w.inboxId)
            await AccountManager.shared.recordRecentlyCompleted(messageIds: ["lc1"])
            let inboxId = w.inboxId
            let build: @Sendable (ChangeCursor, ChangeRequest) -> ChangeSet = { _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("lc1", labels: []))]])
            }
            await w.script([build, build])
            try await w.pass()
            #expect(try Self.labels(w, "lc1", in: w.inboxId) == ["Label_A"], "the stale read does not undo the completed action")
            #expect(try w.state(w.inboxId).recheck == ["lc1"], "and the message is put on the re-read list")

            await AccountManager.shared.clearRecentlyCompletedForTesting()
            try await w.pass()
            #expect(try Self.labels(w, "lc1", in: w.inboxId).isEmpty, "the server's set lands once the shield lifts")
            #expect(try w.state(w.inboxId).recheck.isEmpty, "and leaves the list")
        }
    }

    @Test("A shielded record whose label set already equals the stored one settles the message")
    func shieldedEqualLabelSetSettles() async throws {
        try await Self.withWorld { w in
            try w.insertRow("le1", in: w.inboxId, path: "INBOX")
            try Self.addLabel(w, "Label_A", to: "le1", in: w.inboxId)
            try w.insertOp(.addUserLabel, ids: ["le1"], path: "INBOX")
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?",
                               arguments: [FolderChangeState(recheck: ["le1"]).encoded, w.inboxId])
            }
            let inboxId = w.inboxId
            await w.script([{ _, request in
                // The server already has the user's label: nothing is kept back.
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("le1", labels: ["Label_A"]))]])
            }])
            try await w.pass()
            #expect(try Self.labels(w, "le1", in: w.inboxId) == ["Label_A"])
            #expect(try w.state(w.inboxId).recheck.isEmpty, "a set equal to the stored one settles under the shield")
        }
    }

    @Test("A label op shields the message by its RFC id and in every folder copy")
    func labelOpShieldsByAnyKey() async throws {
        try await Self.withWorld { w in
            // An op whose member is the RFC id.
            try w.insertRow("lk1", in: w.inboxId, path: "INBOX")
            try Self.addLabel(w, "Label_mine", to: "lk1", in: w.inboxId)
            try w.insertOp(.addUserLabel, ids: [Self.rfc("lk1")], path: "INBOX")
            // An op admitted on the Inbox copy; the record is for the Archive copy.
            try w.insertRow("lk2", in: w.inboxId, path: "INBOX")
            try w.insertRow("lk2", in: w.archiveId, path: "Archive")
            try Self.addLabel(w, "Label_mine", to: "lk2", in: w.archiveId)
            try w.insertOp(.removeUserLabel, ids: ["lk2"], path: "INBOX")
            let inboxId = w.inboxId
            let archiveId = w.archiveId
            await w.script([{ _, request in
                Self.tracked(request, records: [
                    inboxId: [ChangeRecord(header: Self.info("lk1", labels: []))],
                    archiveId: [ChangeRecord(header: Self.info("lk2", labels: []))],
                ])
            }])
            try await w.pass()
            #expect(try Self.labels(w, "lk1", in: w.inboxId) == ["Label_mine"], "an op keyed by the RFC id shields the row")
            #expect(try w.state(w.inboxId).recheck == ["lk1"])
            #expect(try Self.labels(w, "lk2", in: w.archiveId) == ["Label_mine"], "an op on another copy shields this copy")
            #expect(try w.state(w.archiveId).recheck == ["lk2"])
        }
    }

    @Test("A change read keeps a stored replied or forwarded mark: no reader carries one")
    func repliedAndForwardedMarksStay() async throws {
        try await Self.withWorld { w in
            try w.insertRow("rp1", in: w.inboxId, path: "INBOX")
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET isReplied = 1, isForwarded = 1 WHERE messageId = 'rp1'")
            }
            let inboxId = w.inboxId
            await w.script([{ _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("rp1", isRead: true))]])
            }])
            try await w.pass()
            let row = try #require(try w.row("rp1", in: w.inboxId))
            #expect(row.isRead == true, "precondition: the record applied")
            #expect(row.isReplied && row.isForwarded, "the header's parser default (false) is not the server's state")
        }
    }

    /// Moves the row keyed in INBOX to Archive, as a no-op optimistic move leaves it.
    static func leaveInArchive(_ w: World, _ messageId: String) throws {
        let archiveId = w.archiveId
        let rowId = "\(w.accountId):INBOX:\(messageId)"
        try w.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET folderId = ?, folderPath = 'Archive', isInInbox = 0 WHERE id = ?",
                           arguments: [archiveId, rowId])
        }
    }

    @Test("Stable ids: a row left in another folder under this folder's key is taken back by the record for it")
    func provenOrphanIsReclaimed() async throws {
        try await Self.withWorld { w in
            try w.insertRow("o1", in: w.inboxId, path: "INBOX")
            try Self.leaveInArchive(w, "o1")
            let inboxId = w.inboxId
            await w.script([{ _, request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("o1", isRead: true))]])
            }])
            try await w.pass()
            let row = try #require(try w.row("o1", in: w.inboxId), "the row is back in INBOX")
            #expect(row.id == "\(w.accountId):INBOX:o1" && row.isRead)
            #expect(try w.row("o1", in: w.archiveId) == nil)
        }
    }

    @Test("A pending user tag survives a record that would insert or take back the message: nothing is written, the id is read again")
    func pendingTagSurvivesInsertAndReclaim() async throws {
        try await Self.withWorld { w in
            // Reclaim: the user's tag sits on the row left in Archive.
            try w.insertRow("tg1", in: w.inboxId, path: "INBOX")
            try Self.leaveInArchive(w, "tg1")
            let reclaimId = "\(w.accountId):INBOX:tg1"
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET actionTag = ?, tagSortOrder = ? WHERE id = ?",
                               arguments: [ActionTag.reply.rawValue, ActionTag.reply.sortOrder, reclaimId])
            }
            try w.insertOp(.setTag, ids: ["tg1"], path: "INBOX")
            // Insert: a new message whose tag the user is changing.
            try w.insertOp(.setTag, ids: ["tg2"], path: "INBOX")
            let inboxId = w.inboxId
            await w.script([{ _, request in
                Self.tracked(request, records: [inboxId: [
                    ChangeRecord(header: Self.info("tg1", isReplied: true)),
                    ChangeRecord(header: Self.info("tg2", isReplied: true, actionTag: .reply)),
                ]])
            }])
            try await w.pass()
            let kept = try #require(try await w.pool.read { db in try MessageHeader.fetchOne(db, key: reclaimId) })
            #expect(kept.actionTag == .reply, "the user's tag is kept")
            #expect(kept.folderPath == "Archive", "the row is not taken back while the tag op is pending")
            #expect(try w.row("tg2", in: w.inboxId) == nil, "no row is inserted with a tag of its own")
            #expect(Set(try w.state(w.inboxId).recheck).isSuperset(of: ["tg1", "tg2"]))
        }
    }

    @Test("An insert kept back under a pending destructive op or a recent completion goes on the re-read list")
    func insertShieldsRecheck() async throws {
        try await Self.withWorld { w in
            try w.insertOp(.archive, ids: ["d1"], path: "INBOX")
            await AccountManager.shared.recordRecentlyCompleted(messageIds: ["d2"])
            let archiveId = w.archiveId
            await w.script([{ _, request in
                Self.tracked(request, records: [archiveId: [
                    ChangeRecord(header: Self.info("d1")), ChangeRecord(header: Self.info("d2")),
                ]])
            }])
            try await w.pass()
            #expect(try w.row("d1", in: w.archiveId) == nil)
            #expect(try w.row("d2", in: w.archiveId) == nil)
            #expect(Set(try w.state(w.archiveId).recheck) == ["d1", "d2"])
        }
    }

    @Test("A removal is kept back by the user's op on the same message in ANY folder when ids are stable")
    func removalAccountWideIdentity() async throws {
        try await Self.withWorld { w in
            try w.insertRow("x1", in: w.inboxId, path: "INBOX")
            try w.insertOp(.markRead, ids: ["x1"], path: "Archive")
            let inboxId = w.inboxId
            await w.script([{ _, request in Self.tracked(request, removals: [inboxId: ["x1"]]) }])
            try await w.pass()
            #expect(try w.row("x1", in: w.inboxId) != nil, "the account-wide identity term protects it")
            #expect(try w.state(w.inboxId).recheck == ["x1"])
        }
    }

    @Test("With an address epoch the identity term stays folder-scoped")
    func removalEpochScoped() async throws {
        try await Self.withWorld { w in
            try w.insertRow("u1", in: w.inboxId, path: "INBOX")
            try w.insertOp(.markRead, ids: ["u1"], path: "Archive")
            let inboxId = w.inboxId
            // The folder stores the generation the read names (the binding check).
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 7 WHERE id = ?", arguments: [inboxId])
            }
            await w.script([{ _, request in Self.tracked(request, addressEpoch: 7, removals: [inboxId: ["u1"]]) }])
            try await w.pass()
            #expect(try w.row("u1", in: w.inboxId) == nil, "the same id in another folder is another message")
        }
    }

    @Test("A recent completion keeps a row the read removes, for one pass")
    func removalRecentCompletion() async throws {
        try await Self.withWorld { w in
            try w.insertRow("rc1", in: w.inboxId, path: "INBOX")
            await AccountManager.shared.recordRecentlyCompleted(messageIds: ["rc1"])
            let inboxId = w.inboxId
            let build: @Sendable (ChangeCursor, ChangeRequest) -> ChangeSet = { _, request in
                Self.tracked(request, removals: [inboxId: ["rc1"]])
            }
            await w.script([build, build])
            try await w.pass()
            #expect(try w.row("rc1", in: w.inboxId) != nil)
            await AccountManager.shared.clearRecentlyCompletedForTesting()
            try await w.pass()
            #expect(try w.row("rc1", in: w.inboxId) == nil, "the removal converges once the protection lifts")
            #expect(try w.state(w.inboxId).recheck.isEmpty)
        }
    }

    /// #917: nothing else would read these messages' labels again.
    @Test("Every declined change is kept on the re-read list, however many one pass declines, and no catch-up is armed")
    func recheckKeepsEveryId() async throws {
        try await Self.withWorld { w in
            let ids = (0..<1_000).map { "ov\($0)" }
            try w.insertOp(.archive, ids: ids, path: "INBOX")
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET catchUpState = '{}' WHERE id = ?", arguments: [w.archiveId])
            }
            let archiveId = w.archiveId
            await w.script([{ _, request in
                Self.tracked(request, records: [archiveId: ids.map { ChangeRecord(header: Self.info($0)) }])
            }])
            try await w.pass()
            #expect(Set(try w.state(w.archiveId).recheck) == Set(ids), "no declined change is left out")
            let lapses = try await w.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT json_extract(catchUpState, '$.' || ?) FROM folder WHERE id = ?",
                                 arguments: [CatchUpLapse.countKey, w.archiveId])
            }
            #expect(lapses == nil, "nothing is left out, so no catch-up is armed")
        }
    }

    // MARK: - Drafts and Sent placeholders

    @Test("A Drafts insert replaces the placeholder with the same rfc822 and carries its body")
    func draftsPlaceholderDedup() async throws {
        try await Self.withWorld { w in
            try w.insertRow("draft-local", in: w.draftsId, path: "Drafts")
            let oldId = MessageIdentity.headerId(accountId: w.accountId, folderPath: "Drafts", messageId: "draft-local")
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = ? WHERE id = ?", arguments: [Self.rfc("srv-draft"), oldId])
                try MessageBody(contentKey: ContentKey(rawValue: oldId), htmlContent: "kept body").insert(db)
            }
            let draftsId = w.draftsId
            await w.script([{ _, request in
                Self.tracked(request, records: [draftsId: [ChangeRecord(header: Self.info("srv-draft"))]])
            }])
            try await w.pass()
            let rows = try await w.pool.read { db in try MessageHeader.filter(Column("folderId") == w.draftsId).fetchAll(db) }
            guard rows.count == 1 else { Issue.record("expected one Drafts row, got \(rows.count)"); return }
            #expect(rows[0].messageId == "srv-draft")
            let body = try await w.pool.read { db in try MessageBody.fetchOne(db, key: ContentKey(rawValue: rows[0].id)) }
            #expect(body?.htmlContent == "kept body")
        }
    }

    /// A draft uploaded from the phone keeps the phone's save time as its order date until the server
    /// lists it. The change reader then writes the server's (#545), from the listed header alone: Gmail
    /// and IMAP send no separate current header.
    @Test("A listed change to an uploaded draft gives its row the server's order date and keeps the shown date")
    func listedDraftChangeTakesTheServersOrderDate() async throws {
        try await Self.withWorld { w in
            try w.insertRow("srv-draft", in: w.draftsId, path: "Drafts")
            let rowId = MessageIdentity.headerId(accountId: w.accountId, folderPath: "Drafts", messageId: "srv-draft")
            let phoneDate = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 3_600).rounded())
            let serverDate = phoneDate.addingTimeInterval(-86_400)
            try await w.pool.write { db in
                _ = try MessageHeader.filter(key: rowId).updateAll(
                    db, Column("providerDate").set(to: phoneDate), Column("date").set(to: phoneDate))
            }
            let draftsId = w.draftsId
            await w.script([{ _, request in
                Self.tracked(request, records: [draftsId: [ChangeRecord(header: Self.info("srv-draft", date: serverDate))]])
            }])
            try await w.pass()
            let stored = try await w.pool.read { db in try MessageHeader.fetchOne(db, key: rowId) }
            let row = try #require(stored)
            #expect(row.providerDate == serverDate)
            #expect(row.date == phoneDate, "the list still shows when the draft was saved")
        }
    }

    /// The chat's chips and invite (`ChatExtras`) travel with the body they describe (`BodyCarry`),
    /// also when a cleanup took the body before the copy arrived. A placeholder whose body is
    /// dropped (the copy lists attachments, `carriesPlaceholderBody`) still gives the copy its
    /// value, which the chat shows until the copy's own fetch computes one (#2049).
    @Test("A Drafts insert that replaces the placeholder carries its chat extras, with its body or without it",
          arguments: [(false, false), (true, false), (false, true)])
    func draftsPlaceholderCarriesChatExtras(bodyTakenFirst: Bool, copyListsAttachments: Bool) async throws {
        try await Self.withWorld { w in
            // A synthetic placeholder id, so the copy's attachment list decides the carry.
            try w.insertRow("draft-local", in: w.draftsId, path: "Drafts")
            let oldId = MessageIdentity.headerId(accountId: w.accountId, folderPath: "Drafts", messageId: "draft-local")
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = ? WHERE id = ?", arguments: [Self.rfc("srv-draft"), oldId])
                try ChatExtrasTests.insertBodyAndExtras(db, headerId: oldId)
                if bodyTakenFirst {
                    try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [oldId])
                }
            }
            let draftsId = w.draftsId
            let copy = Self.info("srv-draft", hasAttachments: copyListsAttachments)
            await w.script([{ _, request in
                Self.tracked(request, records: [draftsId: [ChangeRecord(header: copy)]])
            }])
            try await w.pass()
            let rows = try await w.pool.read { db in try MessageHeader.filter(Column("folderId") == w.draftsId).fetchAll(db) }
            guard rows.count == 1 else { Issue.record("expected one Drafts row, got \(rows.count)"); return }
            #expect(rows[0].id != oldId, "precondition: the copy replaced the placeholder")
            if copyListsAttachments {
                let bodyCarried = try ChatExtrasTests.bodyExists(w.pool, rows[0].id)
                #expect(!bodyCarried, "precondition: the placeholder's body is not carried")
            }
            let after = try await ChatExtrasTests.extrasAfterCleanup(w.pool, rows[0])
            ChatExtrasTests.expectFixtureExtras(after, "the copy, after a cleanup")
        }
    }

    // MARK: - Failure, refusal, candidate

    @Test("A failed read applies the removals it has, keeps the cursor and throws")
    func failedReadAppliesRemovalsAndThrows() async throws {
        struct ReadFailed: Error {}
        try await Self.withWorld { w in
            try w.insertRow("gone1", in: w.inboxId, path: "INBOX")
            let inboxId = w.inboxId
            await w.script([{ _, request in
                ChangeSet(account: .keep, folderList: nil, folders: request.folders.map {
                    FolderChanges(folderId: $0.id, status: .failed(ReadFailed()), removals: $0.id == inboxId ? ["gone1"] : [])
                })
            }])
            await #expect(throws: ReadFailed.self) { try await w.pass() }
            #expect(try w.row("gone1", in: w.inboxId) == nil, "the removal is applied")
            #expect(try w.account().lastHistoryId == "100", "the cursor is kept")
        }
    }

    @Test("A refusal clears the bookmark, untracks every folder, marks a lapse, makes the full sync due, and reads again with no bookmark")
    func refusalHandlerAndReread() async throws {
        try await Self.withWorld { w in
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ?, catchUpState = '{}' WHERE accountId = ?",
                               arguments: [FolderChangeState(tracking: true).encoded, w.accountId])
            }
            let cursors = Mutex<[String?]>([])
            await w.script([
                { cursor, request in
                    cursors.withLock { $0.append(cursor.account) }
                    return .uniform(request, account: .clear, status: .refused(.expired))
                },
                { cursor, request in
                    cursors.withLock { $0.append(cursor.account) }
                    return .uniform(request, account: .candidate("300"), status: .baselineReady)
                },
            ])
            let outcome = try await w.outcome()
            #expect(cursors.withLock { $0 } == ["100", nil], "the same pass reads again without a bookmark")
            #expect(outcome.succeeded == false && outcome.needsListing && outcome.candidate == "300")
            let account = try w.account()
            #expect(account.lastHistoryId == nil && account.lastFullSyncAt == nil)
            #expect(try w.state(w.inboxId).tracking == false)
            let lapses = try await w.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT json_extract(catchUpState, '$.' || ?) FROM folder WHERE id = ?",
                                 arguments: [CatchUpLapse.countKey, w.inboxId])
            }
            #expect(lapses == 1, "exactly one lapse mark")
        }
    }

    @Test("A candidate is stored after the listings with no lapse mark, and only the folders listed become tracked")
    func candidateCommitsAfterListings() async throws {
        try await Self.withWorld { w in
            try await w.pool.write { db in
                _ = try Account.filter(Column("id") == w.accountId).updateAll(db, Column("lastHistoryId").set(to: nil as String?))
                try db.execute(sql: "UPDATE folder SET catchUpState = '{}' WHERE accountId = ?", arguments: [w.accountId])
            }
            await w.script([{ _, request in .uniform(request, account: .candidate("400"), status: .baselineReady) }])
            let outcome = try await w.outcome()
            #expect(try w.account().lastHistoryId == nil, "a candidate is not stored by the read")
            #expect(try w.account().lastFullSyncAt == nil, "the full sync is due")

            // Only the Inbox's listing finished: Archive's and Drafts' failed.
            try await SyncEngine().commitChangeBaseline(account: try w.account(), outcome: outcome, listedFolderIds: [w.inboxId])
            #expect(try w.account().lastHistoryId == "400", "a folder whose listing failed does not hold the bookmark back")
            #expect(try w.state(w.inboxId).tracking)
            #expect(try !w.state(w.archiveId).tracking && !w.state(w.draftsId).tracking,
                    "a folder not listed stays untracked, so a later full sync lists it")
            let lapses = try await w.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM folder WHERE accountId = ? AND json_extract(catchUpState, '$.' || ?) IS NOT NULL",
                                 arguments: [w.accountId, CatchUpLapse.countKey])
            }
            #expect(lapses == 0, "no lapse mark (#783)")
        }
    }

    // MARK: - The re-read step (#917)

    /// One request the scripted reader got: its scope and the ids it asks for.
    struct Asked: Sendable {
        let scope: ChangeScope
        let recheck: [String: [String]]
        var ids: [String] { recheck.values.flatMap { $0 } }
    }

    /// A reader that answers the pass's own read with `first`, and every group of
    /// re-reads with a full record for each id asked for, in the folder listing it.
    /// Returns what it was asked, in order.
    static func answerRereads(
        _ w: World, first: @escaping @Sendable (ChangeRequest) -> ChangeSet = { tracked($0) },
        onGroup: @escaping @Sendable (Int, ChangeRequest) async throws -> ChangeSet? = { _, _ in nil }
    ) async -> @Sendable () -> [Asked] {
        let asked = AskedLog()
        await w.mock.setChangeReader { _, request in
            let groups = asked.append(Asked(scope: request.scope, recheck: request.recheck))
            guard request.scope == .rereads else { return first(request) }
            if let answer = try await onGroup(groups, request) { return answer }
            return reread(request)
        }
        return { asked.all }
    }

    static func reread(_ request: ChangeRequest) -> ChangeSet {
        ChangeSet(account: .unchanged, folderList: nil, folders: request.folders.map { folder in
            FolderChanges(folderId: folder.id, status: .notRun,
                          records: (request.recheck[folder.id] ?? []).map { ChangeRecord(header: info($0, isRead: true)) })
        })
    }

    final class AskedLog: Sendable {
        private let log = Mutex<[Asked]>([])
        var all: [Asked] { log.withLock { $0 } }
        /// Returns how many groups of re-reads were asked for before this one.
        func append(_ asked: Asked) -> Int {
            log.withLock { log in
                defer { log.append(asked) }
                return log.count { $0.scope == .rereads }
            }
        }
    }

    func list(_ w: World, _ ids: [String], in folderId: String) async throws {
        try await w.pool.write { db in
            try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?",
                           arguments: [FolderChangeState(recheck: ids).encoded, folderId])
        }
    }

    @Test("One pass reads every noted message again, a group at a time after its own read, each id asked for once")
    func onePassReadsEveryNotedMessage() async throws {
        try await Self.withWorld { w in
            let group = SyncConfig.changeRereadGroupSize
            let inboxIds = (0..<(group * 4 + 3)).map { String(format: "rb-inbox-%03d", $0) }
            let archiveIds = (0..<5).map { "rb-archive-\($0)" }
            try await list(w, inboxIds, in: w.inboxId)
            try await list(w, archiveIds, in: w.archiveId)
            let asked = await Self.answerRereads(w)

            try await w.pass()

            let requests = asked()
            #expect(requests.first?.scope == .all && requests.first?.ids.isEmpty == true, "the pass's own read comes first and asks for no noted message")
            let groups = requests.dropFirst()
            #expect(groups.allSatisfy { $0.scope == .rereads && !$0.ids.isEmpty && $0.ids.count <= group })
            #expect(groups.flatMap(\.ids).sorted() == (inboxIds + archiveIds).sorted(), "every noted message is asked for, once")
            #expect(groups.first?.recheck[w.archiveId] == archiveIds, "a short list is not starved by a long one")
            #expect(try w.state(w.inboxId).recheck.isEmpty && w.state(w.archiveId).recheck.isEmpty, "none is left")
        }
    }

    @Test("One group counts distinct ids and takes the lists position by position")
    func nextRereadsTakesListsInTurn() {
        let chosen = SyncEngine.nextRereads([["a1", "a2", "a3"], ["b1"], ["a1", "c2"]], count: 3)
        #expect(chosen == ["a1", "b1", "a2"])
        #expect(SyncEngine.nextRereads([["a1"], ["a1"]], count: 3) == ["a1"])
    }

    /// Sync timing promise: new mail never waits for older work of the same pass.
    @Test("New mail and the bookmark are stored, and the inbox told to reload, before the first noted message is read")
    func newMailLandsBeforeTheRereads() async throws {
        try await Self.withWorld { w in
            try await list(w, ["noted"], in: w.inboxId)
            let inboxId = w.inboxId
            let told = Mutex(false)
            let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: nil) { _ in
                told.withLock { $0 = true }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let seen = Mutex<(row: Bool, cursor: String?, told: Bool)?>(nil)
            let asked = await Self.answerRereads(w, first: { request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("new-mail"))]])
            }, onGroup: { _, _ in
                let row = try w.row("new-mail", in: inboxId) != nil
                let cursor = try w.account().lastHistoryId
                seen.withLock { $0 = (row, cursor, told.withLock { $0 }) }
                return nil
            })
            try await w.pass()
            #expect(asked().count == 2, "precondition: the noted message was read")
            let atFirstGroup = try #require(seen.withLock { $0 })
            #expect(atFirstGroup.row, "the new mail is stored")
            #expect(atFirstGroup.cursor == "200", "the bookmark is stored")
            #expect(atFirstGroup.told, "the inbox reloads now, not at the end of the sync")
        }
    }

    /// Sync timing promise: work waiting for the account's turn waits for one
    /// group of re-reads at most.
    @Test("The re-reads stop after the group during which new mail asked for a sync; the rest stays noted")
    func rereadsYieldToWaitingWork() async throws {
        try await Self.withWorld { w in
            let ids = (0..<(SyncConfig.changeRereadGroupSize * 3)).map { String(format: "yield-%03d", $0) }
            try await list(w, ids, in: w.inboxId)
            let engine = SyncEngine()
            let accountId = w.accountId
            let asked = await Self.answerRereads(w, onGroup: { _, _ in
                await engine.wantFollowUpForTesting(accountId: accountId)
                return nil
            })
            _ = try await engine.performChangePass(account: try w.account(), provider: w.mock)
            #expect(asked().count == 2, "the pass's own read and one group")
            #expect(try w.state(w.inboxId).recheck == Array(ids.dropFirst(SyncConfig.changeRereadGroupSize)))
        }
    }

    @Test("Work waiting in line for the account's turn stops the re-reads; a waiting catch-up slice does not")
    func waitingWorkIsSeen() async throws {
        try await Self.withWorld { w in
            let engine = SyncEngine()
            let accountId = w.accountId
            let gate = AsyncStream<Void>.makeStream()
            let holder = Task {
                await engine.oneSyncAtATime(accountId: accountId) { for await _ in gate.stream { break } }
            }
            func waitUntilWaiting(_ count: Int) async -> Bool {
                for _ in 0..<500 {
                    if await engine.syncPassWaiterCountForTesting(accountId: accountId) == count { return true }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return false
            }
            while await !engine.syncPassRunning.contains(accountId) { await Task.yield() }
            #expect(await !engine.otherWorkWaitsForTurn(accountId: accountId), "nothing waits")
            let slice = Task { await engine.oneSyncAtATime(accountId: accountId, place: .backgroundChunk) {} }
            #expect(await waitUntilWaiting(1), "precondition: the slice waits")
            #expect(await !engine.otherWorkWaitsForTurn(accountId: accountId), "a catch-up slice waits for the whole pass")
            let listing = Task { await engine.oneSyncAtATime(accountId: accountId, place: .aheadOfBackgroundChunks) {} }
            #expect(await waitUntilWaiting(2), "precondition: the listing waits")
            #expect(await engine.otherWorkWaitsForTurn(accountId: accountId), "a folder the user opened does not")
            gate.continuation.yield()
            await holder.value
            await listing.value
            await slice.value
        }
    }

    @Test("The re-reads end with the pass's read budget; what is left stays noted")
    func rereadsEndWithTheReadBudget() async throws {
        try await Self.withWorld { w in
            let ids = (0..<(SyncConfig.changeRereadGroupSize * 3)).map { String(format: "late-%03d", $0) }
            try await list(w, ids, in: w.inboxId)
            let start = Date()
            let now = Mutex(start)
            let engine = SyncEngine(changeReadClock: { now.withLock { $0 } })
            let asked = await Self.answerRereads(w, onGroup: { groups, _ in
                if groups == 1 { now.withLock { $0 = start.addingTimeInterval(SyncConfig.changeReadBudgetSeconds) } }
                return nil
            })
            _ = try await engine.performChangePass(account: try w.account(), provider: w.mock)
            #expect(asked().count == 3, "the pass's own read and the two groups that started in time")
            #expect(try w.state(w.inboxId).recheck == Array(ids.dropFirst(SyncConfig.changeRereadGroupSize * 2)))
        }
    }

    @Test("A push or background pass reads the Inbox's noted messages only")
    func inboxOnlyPassReadsTheInboxList() async throws {
        try await Self.withWorld { w in
            try await list(w, ["in-1"], in: w.inboxId)
            try await list(w, ["ar-1"], in: w.archiveId)
            let asked = await Self.answerRereads(w)
            _ = try await SyncEngine().performChangePass(account: try w.account(), provider: w.mock, inboxOnly: true)
            #expect(asked().last?.recheck == [w.inboxId: ["in-1"]])
            #expect(try w.state(w.archiveId).recheck == ["ar-1"], "the rest waits for a pass over every folder")
        }
    }

    /// A push reads the Inbox's list only (#917). Whatever it, and an app opened
    /// only for a moment, leave is read by the next foreground passes.
    @Test("What a background pass left noted in the other folders is read by foreground passes, a group each when the app is only opened briefly")
    func briefForegroundPassesReadWhatABackgroundPassLeft() async throws {
        try await Self.withWorld { w in
            let group = SyncConfig.changeRereadGroupSize
            let ids = (0..<(group * 2 + 5)).map { String(format: "left-%03d", $0) }
            try await list(w, ids, in: w.archiveId)
            let start = Date()
            let now = Mutex(start)
            let asked = await Self.answerRereads(w, onGroup: { _, _ in
                // The app is closed during the group: no later one starts in this pass.
                now.withLock { $0 = $0.addingTimeInterval(SyncConfig.changeReadBudgetSeconds) }
                return nil
            })
            let engine = SyncEngine(changeReadClock: { now.withLock { $0 } })
            _ = try await engine.performChangePass(account: try w.account(), provider: w.mock, inboxOnly: true)
            #expect(try w.state(w.archiveId).recheck == ids, "precondition: the background pass leaves the Archive's list")
            #expect(asked().allSatisfy { $0.ids.isEmpty }, "precondition: it read none of it")

            for opened in 1...3 {
                _ = try await engine.performChangePass(account: try w.account(), provider: w.mock)
                #expect(try w.state(w.archiveId).recheck == Array(ids.dropFirst(group * opened)), "opening \(opened) reads the next group")
            }
            #expect(asked().flatMap(\.ids).sorted() == ids, "every one is read, once")
        }
    }

    /// Every new bookmark, as on a pass after a refusal or a new install.
    static func newBookmarks(_ request: ChangeRequest) -> ChangeSet {
        .uniform(request, account: .candidate("400"), status: .baselineReady)
    }

    @Test("A foreground pass that lists its folders reads the noted messages after the listings, in the same pass")
    func listingsThenRereads() async throws {
        try await Self.withWorld { w in
            try await list(w, ["n-1", "n-2"], in: w.archiveId)
            await w.mock.setFolders([
                FolderInfo(name: "INBOX", path: "INBOX", role: .inbox, unreadCount: 0, totalCount: 0),
                FolderInfo(name: "Archive", path: "Archive", role: .archive, unreadCount: 0, totalCount: 0),
                FolderInfo(name: "Drafts", path: "Drafts", role: .drafts, unreadCount: 0, totalCount: 0),
            ])
            let mock = w.mock
            let listedBefore = Mutex<[Bool]>([])
            let asked = await Self.answerRereads(w, first: Self.newBookmarks, onGroup: { _, _ in
                let calls = await mock.callLog
                let listed = ["INBOX", "Archive"].allSatisfy { path in calls.contains { $0.hasPrefix("fetchMessages(folder:\(path),") } }
                listedBefore.withLock { $0.append(listed) }
                return nil
            })
            let engine = SyncEngine()
            await engine.register(accountId: w.accountId, provider: mock, workQueue: ProviderWorkQueue(provider: mock, maxConcurrency: 1))
            _ = try await engine.sync(account: try w.account())
            await engine.remove(accountId: w.accountId)
            #expect(asked().map(\.scope) == [.all, .rereads])
            #expect(asked().last?.recheck == [w.archiveId: ["n-1", "n-2"]])
            #expect(listedBefore.withLock { $0 } == [true], "the listings, with their new mail, came first")
            #expect(try w.state(w.archiveId).recheck.isEmpty)
        }
    }

    @Test("A pass with no listing to follow reads the noted messages itself, also when its read left the listings due")
    func rereadsWithoutListings() async throws {
        try await Self.withWorld { w in
            try await list(w, ["n-1"], in: w.inboxId)
            let asked = await Self.answerRereads(w, first: Self.newBookmarks)
            _ = try await SyncEngine().performDeltaSync(account: try w.account(), provider: w.mock, inboxOnly: true)
            #expect(asked().map(\.scope) == [.inboxOnly, .rereads], "a folder that stays without a bookmark holds back none of them")
            #expect(try w.state(w.inboxId).recheck.isEmpty)
        }
    }

    @Test("A failed group ends the re-reads, never the pass: its new mail and bookmark stand and every id stays noted")
    func failedRereadKeepsThePass() async throws {
        try await Self.withWorld { w in
            let ids = (0..<(SyncConfig.changeRereadGroupSize + 1)).map { String(format: "fail-%03d", $0) }
            try await list(w, ids, in: w.inboxId)
            let inboxId = w.inboxId
            let asked = await Self.answerRereads(w, first: { request in
                Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("new-mail"))]])
            }, onGroup: { _, _ in throw URLError(.notConnectedToInternet) })
            let outcome = try await w.outcome()
            #expect(asked().count == 2, "no second group after a failed one")
            #expect(outcome.succeeded && outcome.hadChanges)
            #expect(try w.row("new-mail", in: w.inboxId) != nil)
            #expect(try w.account().lastHistoryId == "200")
            #expect(try w.state(w.inboxId).recheck == ids)
        }
    }

    @Test("A folder whose re-reads always fail holds back no other folder: the others are read to the end, and the pass reports their rows")
    func failingFolderHoldsBackNoOther() async throws {
        try await Self.withWorld { w in
            let group = SyncConfig.changeRereadGroupSize
            let inboxIds = (0..<(group * 2 + 1)).map { String(format: "ok-%03d", $0) }
            let archiveIds = (0..<(group + 1)).map { String(format: "refused-%03d", $0) }
            try await list(w, inboxIds, in: w.inboxId)
            try await list(w, archiveIds, in: w.archiveId)
            let archiveId = w.archiveId
            let asked = await Self.answerRereads(w, onGroup: { _, request in
                var answer = Self.reread(request)
                answer.folders = answer.folders.map {
                    $0.folderId == archiveId && request.recheck[archiveId] != nil
                        ? FolderChanges(folderId: archiveId, status: .failed(URLError(.noPermissionsToReadFile))) : $0
                }
                return answer
            })
            let outcome = try await w.outcome()
            #expect(try w.state(w.inboxId).recheck.isEmpty, "the folder that answers is read to the end")
            #expect(try w.state(w.archiveId).recheck == archiveIds, "the failing folder's messages stay noted")
            #expect(outcome.succeeded && outcome.hadChanges, "the rows the re-reads wrote are reported")
            let ids = asked().dropFirst().flatMap(\.ids)
            #expect(Set(ids).count == ids.count, "no message is asked for twice")
        }
    }

    @Test("A group that gets no usable answer ends the re-reads: no further group is sent, and every id stays noted")
    func unusableGroupEndsTheRereads() async throws {
        try await Self.withWorld { w in
            let ids = (0..<(SyncConfig.changeRereadGroupSize + 1)).map { String(format: "later-%03d", $0) }
            try await list(w, ids, in: w.inboxId)
            let asked = await Self.answerRereads(w, onGroup: { _, request in
                ChangeSet(account: .unchanged, folderList: nil, folders: request.folders.map {
                    FolderChanges(folderId: $0.id, status: .notRun, rereadLater: request.recheck[$0.id] ?? [])
                })
            })
            let outcome = try await w.outcome()
            #expect(asked().count == 2, "the pass's own read and one group")
            #expect(outcome.succeeded)
            #expect(try w.state(w.inboxId).recheck.sorted() == ids)
        }
    }

    @Test("A cancelled re-read cancels the pass")
    func cancelledRereadCancels() async throws {
        try await Self.withWorld { w in
            try await list(w, ["c-1"], in: w.inboxId)
            _ = await Self.answerRereads(w, onGroup: { _, _ in throw CancellationError() })
            await #expect(throws: CancellationError.self) { _ = try await w.outcome() }
        }
    }

    @Test("A noted message the pass's own read answered in full is not read again; one with a partial record is")
    func answeredIdsAreNotReadAgain() async throws {
        try await Self.withWorld { w in
            for id in ["full", "partial"] { try w.insertRow(id, in: w.inboxId, path: "INBOX") }
            // The user's own action keeps both changes back, so both stay noted.
            try w.insertOp(.markUnread, ids: ["full", "partial"], path: "INBOX")
            try await list(w, ["full", "partial"], in: w.inboxId)
            let inboxId = w.inboxId
            let asked = await Self.answerRereads(w, first: { request in
                var partial = ChangeRecord(messageId: "partial")
                partial.isRead = true
                return Self.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("full", isRead: true)), partial]])
            })
            try await w.pass()
            #expect(asked().dropFirst().map(\.recheck) == [[w.inboxId: ["partial"]]])
        }
    }

    @Test("A re-read id kept back again goes to the back of its list, behind the ids the pass did not read")
    func keptBackAgainGoesToTheBack() async throws {
        try await Self.withWorld { w in
            try w.insertRow("rot-a", in: w.inboxId, path: "INBOX")
            try w.insertRow("rot-b", in: w.inboxId, path: "INBOX")
            try w.insertOp(.markRead, ids: ["rot-a"], path: "INBOX")
            try await list(w, ["rot-a", "rot-b", "rot-c"], in: w.inboxId)
            let inboxId = w.inboxId
            _ = await Self.answerRereads(w, onGroup: { _, request in
                ChangeSet(account: .unchanged, folderList: nil, folders: [
                    FolderChanges(folderId: inboxId, status: .notRun, records: [
                        ChangeRecord(header: Self.info("rot-a", isRead: true)),
                        ChangeRecord(header: Self.info("rot-b", isRead: true)),
                    ]),
                ])
            })
            try await w.pass()
            #expect(try w.state(w.inboxId).recheck == ["rot-c", "rot-a"],
                    "rot-b applied and left; rot-a was kept back again and waits behind rot-c")
        }
    }

    @Test("The folder list carried by the read is applied: a new folder appears, a vanished one goes")
    func folderListApplied() async throws {
        try await Self.withWorld { w in
            await w.script([{ _, request in
                var set = Self.tracked(request)
                set.folderList = .complete([
                    FolderInfo(name: "INBOX", path: "INBOX", role: .inbox, unreadCount: 0, totalCount: 0),
                    FolderInfo(name: "Archive", path: "Archive", role: .archive, unreadCount: 0, totalCount: 0),
                    FolderInfo(name: "Projects", path: "Label_9", role: .custom, unreadCount: 0, totalCount: 0),
                ])
                return set
            }])
            let outcome = try await w.outcome()
            let paths = try await w.pool.read { db in
                Set(try Folder.filter(Column("accountId") == w.accountId).fetchAll(db).map(\.path))
            }
            #expect(paths == ["INBOX", "Archive", "Label_9"])
            #expect(outcome.fromReader, "the folder list came through the change reader's pass")
        }
    }

    @Test("A provider without a reader keeps its pre-existing change path")
    func noReaderFallsThrough() async throws {
        try await Self.withWorld { w in
            let outcome = try await w.outcome()
            #expect(outcome.fromReader == false && outcome.succeeded == false)
        }
    }

    @Test("A change state stored before the self-heal mark reads back as stored, unmarked; a marked state is stored and reads back marked")
    func changeStateWithoutTheSelfHealMarkReadsBack() throws {
        let stored = FolderChangeState(raw: #"{"v":1,"tracking":true,"recheck":["5"]}"#)
        #expect(stored.tracking, "the tracking a stored state carries is kept")
        #expect(stored.recheck == ["5"])
        #expect(!stored.selfHealDue)
        var marked = FolderChangeState()
        marked.selfHealOwed = 1
        let encoded = try #require(marked.encoded, "an untracked state owed a self-heal pass is stored")
        let readBack = FolderChangeState(raw: encoded)
        #expect(readBack.selfHealDue && !readBack.tracking)
    }
}

extension SyncEngine {
    /// A new-mail trigger that found the account busy (`oneSyncAtATimeOrFollowUp`).
    fileprivate func wantFollowUpForTesting(accountId: String) {
        syncFollowUpWanted.insert(accountId)
    }
}
