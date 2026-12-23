/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Outlook's change reader (`ExchangeProviderChanges.swift`) against the stateful
/// Graph fake (`StatefulExchangeActionServer`), with a real `DatabasePool` and the
/// engine's own apply. Every test asserts what the user sees (rows, flags) or a
/// bound the read must keep (requests sent, bookmark position), never how the
/// reader gets there.
///
/// Two drivers:
/// - `World.read`: one read with a frozen clock and an exact request allowance,
///   each folder applied with `SyncEngine.applyFolderChanges`, as the engine does;
/// - `World.delta` / `World.foregroundPass`: the engine's own entries.
///
/// `.serialized, .processGlobalState`: these tests replace `AppDatabase.shared`.
@Suite("Outlook change reader", .serialized, .processGlobalState)
struct OutlookChangeReadingTests {

    static let inbox = "fld-inbox"
    static let archive = "fld-archive"
    static let sent = "fld-sent"
    static let drafts = "fld-drafts"
    static let trash = "fld-trash"

    // MARK: - World

    struct World: Sendable {
        let pool: DatabasePool
        let accountId: String
        let server: StatefulExchangeActionServer
        let provider: ExchangeProvider

        func folderId(_ path: String) -> String { "\(accountId):\(path)" }

        func account() throws -> Account {
            try #require(try pool.read { db in try Account.fetchOne(db, key: accountId) })
        }

        func folder(_ path: String) throws -> Folder {
            try #require(try pool.read { db in try Folder.fetchOne(db, key: folderId(path)) })
        }

        func cursor(_ path: String) throws -> OutlookFolderCursor? {
            OutlookFolderCursor(raw: try folder(path).changeCursor)
        }

        func row(_ messageId: String, in path: String) throws -> MessageHeader? {
            try pool.read { db in
                try MessageHeader.filter(Column("messageId") == messageId && Column("folderId") == folderId(path)).fetchOne(db)
            }
        }

        func rowIds(in path: String) throws -> Set<String> {
            try pool.read { db in
                Set(try MessageHeader.filter(Column("folderId") == folderId(path)).fetchAll(db).map(\.messageId))
            }
        }

        func recheck(_ path: String) throws -> [String] {
            FolderChangeState(raw: try folder(path).changeState).recheck
        }

        /// One read with a frozen clock at `now`: `requests` is the exact request
        /// allowance (nil: the foreground budget's). Each folder's changes are
        /// applied in its own transaction, and a new account part is stored.
        /// As in the engine, the folders' re-read lists are read after a read of
        /// every folder (`SyncEngine.rereadNotedMessages`), except with an exact
        /// allowance, which is the first read's own.
        @discardableResult
        func read(
            scope: ChangeScope = .all, now: Date = Date(), requests: Int? = nil,
            reader: ExchangeProvider? = nil, asked: [String: Set<String>] = [:]
        ) async throws -> ChangeSet {
            let account = try account()
            let folders = try await pool.read { db in
                try Folder.filter(Column("accountId") == accountId).fetchAll(db)
            }
            let synced = Set(SyncEngine().syncableFoldersInOrder(folders).map(\.id))
            var recheck: [String: [String]] = [:]
            for folder in folders where scope == .rereads {
                let ids = FolderChangeState(raw: folder.changeState).recheck.filter { asked[folder.id]?.contains($0) != true }
                if !ids.isEmpty { recheck[folder.id] = ids }
            }
            let deadline = requests.map { OutlookChangeReadingTests.deadline(requests: $0, from: now) }
                ?? now.addingTimeInterval(SyncConfig.changeReadBudgetSeconds)
            let context = ChangeContext(deadline: deadline, clock: { now }, onProgress: { _ in })
            let request = ChangeRequest(
                folders: folders.map {
                    ChangeFolder(id: $0.id, path: $0.path, role: $0.role, cursor: $0.changeCursor,
                                 isSynced: synced.contains($0.id), heldSince: $0.oldestSyncedDate,
                                 olderMailComplete: $0.backfillComplete)
                },
                scope: scope, recheck: recheck, context: context,
                localRows: SyncEngineCatchUpRowReader(pool: AppDatabase.syncPool))
            let set = try #require(try await (reader ?? provider).fetchChanges(
                since: ChangeCursor(account: account.lastHistoryId), request: request))
            for changes in set.folders {
                _ = try await pool.write { db in try SyncEngine.applyFolderChanges(changes, db: db) }
            }
            if case .set(let value) = set.account {
                try await pool.write { db in
                    _ = try Account.filter(Column("id") == accountId).updateAll(db, Column("lastHistoryId").set(to: value))
                }
            }
            if requests == nil, scope == .all {
                try await read(scope: .rereads, now: now, reader: reader,
                               asked: Dictionary(uniqueKeysWithValues: set.folders.map { ($0.folderId, $0.askedIds) }))
            }
            return set
        }

        /// Reads until every synced folder tracks (its first round done).
        func baselineAll(now: Date = Date()) async throws {
            for _ in 0..<10 {
                try await read(now: now)
                let phases = try [inbox, archive].map { try cursor($0)?.phase }
                if phases.allSatisfy({ $0 == .tracking }) { return }
            }
            Issue.record("precondition: the baselines completed")
        }

        var inbox: String { OutlookChangeReadingTests.inbox }
        var archive: String { OutlookChangeReadingTests.archive }

        /// One engine change pass (`SyncEngine.performDeltaSync`).
        @discardableResult
        func delta(inboxOnly: Bool = false, deadline: Date? = nil) async throws -> (succeeded: Bool, hadChanges: Bool) {
            try await SyncEngine().performDeltaSync(
                account: try account(), provider: provider, inboxOnly: inboxOnly, deadline: deadline)
        }

        /// One foreground pass with the full sync due.
        func foregroundPass() async throws {
            try await pool.write { db in
                _ = try Account.filter(Column("id") == accountId).updateAll(db,
                    Column("lastFullSyncAt").set(to: nil as Date?))
            }
            let engine = SyncEngine()
            await engine.register(
                accountId: accountId, provider: provider,
                workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: 1))
            _ = try await engine.sync(account: try account())
            await engine.remove(accountId: accountId)
        }

        /// A local row as a sync would have left it.
        func insertRow(_ messageId: String, in path: String, date: Date = OutlookChangeReadingTests.daysAgo(3),
                       isRead: Bool = false, isFlagged: Bool = false) throws {
            var header = MessageHeader(
                messageId: messageId, subject: "Held \(messageId)", from: "Fixture",
                fromAddress: "sender@example.com", to: "recipient@example.com", date: date,
                snippet: "held", folderId: folderId(path), accountId: accountId, folderPath: path,
                isInInbox: path == inbox, providerDate: date)
            header.rfc822MessageId = EmailFilter.normalizeMessageId("<\(messageId)@example.com>")
            header.isRead = isRead
            header.isFlagged = isFlagged
            header.headerComplete = true
            let toInsert = header
            try pool.write { db in try toInsert.insert(db) }
        }

        func setHeldSince(_ date: Date?, of path: String) throws {
            try pool.write { db in
                try db.execute(sql: "UPDATE folder SET oldestSyncedDate = ? WHERE id = ?", arguments: [date, folderId(path)])
            }
        }

        func setWalkComplete(_ complete: Bool, of path: String) throws {
            try pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = ? WHERE id = ?", arguments: [complete, folderId(path)])
            }
        }

        /// Message GETs by id (`/messages/{id}`), batched or not.
        func messageFetches() -> Int {
            server.batchWidths().reduce(0, +)
                + server.http.recordedCalls().filter {
                    $0.method == "GET" && $0.url.contains("/messages/") && !$0.url.contains("/messages/delta")
                        && !$0.url.contains("/mailFolders/")
                }.count
        }

        /// Ids sent in `$batch` items, in order.
        func batchedIds() -> [String] {
            server.http.recordedCalls().filter { $0.url == GraphAPI.batchURL }.flatMap { call -> [String] in
                guard let body = call.body,
                      let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let items = root["requests"] as? [[String: Any]] else { return [] }
                return items.compactMap { item in
                    (item["url"] as? String).flatMap { URL(string: "https://graph.microsoft.com/v1.0" + $0) }
                        .flatMap { StatefulExchangeActionServer.messageId(from: $0, move: false) }
                }
            }
        }

        func deltaPageRequests(_ path: String) -> Int {
            server.http.recordedCalls().filter { $0.url.contains("/mailFolders/\(path)/messages/delta") }.count
        }
    }

    static func daysAgo(_ days: Double) -> Date { Date().addingTimeInterval(-days * 86_400) }

    /// A deadline giving exactly `requests` requests of allowance at `now`.
    static func deadline(requests: Int, from now: Date) -> Date {
        now.addingTimeInterval((Double(requests) + 0.5) / SyncConfig.graphChangeReadRequestsPerSecond)
    }

    static func seed(_ id: String, in folderId: String, daysAgo days: Double = 3, isRead: Bool = false,
                     isFlagged: Bool = false, categories: [String] = []) -> StatefulExchangeActionServer.Seed {
        StatefulExchangeActionServer.Seed(
            rfc822MessageId: "\(id)@example.com", providerMessageId: id, folderId: folderId,
            isRead: isRead, isFlagged: isFlagged, receivedAt: daysAgo(days), categories: categories)
    }

    static func withWorld(
        seeds: [StatefulExchangeActionServer.Seed] = [], heldSince: Date? = daysAgo(30),
        _ body: (World) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let accountId = "olc-\(UUID().uuidString.prefix(8).lowercased())"
        let server = StatefulExchangeActionServer(messages: seeds)
        server.addFolder(id: inbox, name: "Inbox", wellKnownName: "inbox")
        server.addFolder(id: archive, name: "Archive", wellKnownName: "archive")
        server.addFolder(id: sent, name: "Sent Items", wellKnownName: "sentitems")
        server.addFolder(id: drafts, name: "Drafts", wellKnownName: "drafts")
        server.addFolder(id: trash, name: "Deleted Items", wellKnownName: "deleteditems")
        defer {
            server.close()
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        var account = Account(emailAddress: "\(accountId)@example.com", displayName: "Outlook reader", provider: .outlook)
        account.id = accountId
        account.lastFullSyncAt = Date()
        account.lastSyncedAt = Date()
        let folders = [
            (inbox, "Inbox", FolderRole.inbox), (archive, "Archive", .archive), (sent, "Sent Items", .sent),
            (drafts, "Drafts", .drafts), (trash, "Deleted Items", .trash),
        ].map { path, name, role -> Folder in
            var folder = Folder(name: name, path: path, role: role, accountId: accountId)
            folder.oldestSyncedDate = heldSince
            return folder
        }
        let toInsert = account
        try await pool.write { db in
            try toInsert.insert(db)
            for folder in folders { try folder.insert(db) }
        }
        let world = World(pool: pool, accountId: accountId, server: server, provider: server.provider())
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        do {
            try await body(world)
        } catch {
            // A test that throws after an apply leaves no download or recount of
            // this world's account running past its database.
            await BackfillBodyQueue.shared.emptyForTesting()
            await ActiveBodyQueue.shared.emptyForTesting()
            await UnreadCountManager.shared.awaitIdleForTesting()
            throw error
        }
        await UnreadCountManager.shared.awaitIdleForTesting()
    }

    // MARK: - The state set for every folder but the Inbox

    @Test("A read or flag change on a held Archive message lands from the delta record, with no header fetch")
    func stateChangeLandsWithoutAFetch() async throws {
        try await Self.withWorld(seeds: [Self.seed("a-1", in: Self.archive), Self.seed("a-2", in: Self.archive)]) { w in
            try w.insertRow("a-1", in: w.archive)
            try w.insertRow("a-2", in: w.archive)
            try await w.baselineAll()
            #expect(w.messageFetches() == 0, "precondition: an in-step baseline fetches nothing")

            w.server.setReadFromOtherClient(providerMessageId: "a-1", isRead: true)
            w.server.setFlagFromOtherClient(providerMessageId: "a-2", isFlagged: true)
            try await w.read()

            #expect(try w.row("a-1", in: w.archive)?.isRead == true, "the read change landed")
            #expect(try w.row("a-2", in: w.archive)?.isFlagged == true, "the flag change landed")
            // Each changed message is read once by id, for its last verb only (#890).
            #expect(w.messageFetches() == 2, "a change to a held message needs no header fetch")
        }
    }

    @Test("A message another client moves into the Archive gets its headers and appears, at any age")
    func movedInMessageAppears() async throws {
        try await Self.withWorld(seeds: [Self.seed("old-1", in: Self.inbox, daysAgo: 400)], heldSince: Self.daysAgo(30)) { w in
            try await w.baselineAll()
            let movedId = try #require(w.server.moveFromOtherClient(providerMessageId: "old-1", to: Self.archive))
            try await w.read()

            let row = try #require(try w.row(movedId, in: w.archive), "the moved-in message appears in the Archive")
            #expect(row.subject == "Stateful action message", "with its headers")
            #expect(w.batchedIds() == [movedId], "its headers were fetched once")
        }
    }

    @Test("A new Inbox message is inserted from its delta record, with no header fetch")
    func newInboxMessageNeedsNoFetch() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            w.server.deliver(Self.seed("new-1", in: Self.inbox, daysAgo: 0))
            try await w.read()
            #expect(try w.row("new-1", in: w.inbox) != nil)
            #expect(w.messageFetches() == 1, "one read by id, for its last verb only (#890)")
        }
    }

    /// Graph may leave the read state or the flag out of a new message's record.
    /// The message still ends with the server's read state and flag, never a
    /// default for the field the record left out.
    @Test("A new Inbox message whose record leaves out its read state or flag ends with the server's",
          arguments: ["isRead", "flag"])
    func newInboxMessageWithoutReadOrFlagEndsWithTheServers(omitted field: String) async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            w.server.omitDeltaFields([field], providerMessageId: "new-2")
            w.server.deliver(Self.seed("new-2", in: Self.inbox, daysAgo: 0, isRead: true, isFlagged: true))
            var now = Date()
            try await w.read(now: now)
            now = now.addingTimeInterval(60)
            try await w.read(now: now)

            let row = try #require(try w.row("new-2", in: w.inbox), "the new message is stored")
            let server = try #require(w.server.snapshot(providerMessageId: "new-2"))
            #expect(row.isRead == server.isRead && row.isFlagged == server.isFlagged,
                    "without \(field): stored read \(row.isRead) flag \(row.isFlagged), server read \(server.isRead) flag \(server.isFlagged)")
            #expect(try w.recheck(w.inbox).isEmpty)
        }
    }

    @Test("An in-step folder's baseline costs its pages only")
    func inStepBaselineCostsPagesOnly() async throws {
        let ids = (0..<250).map { String(format: "s-%03d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.archive) }) { w in
            for id in ids { try w.insertRow(id, in: w.archive) }
            try await w.baselineAll()
            let pageSize = SyncConfig.graphChangeReadPageSize
            #expect(w.deltaPageRequests(Self.archive) == (ids.count + pageSize - 1) / pageSize)
            #expect(w.messageFetches() == 0)
        }
    }

    /// Whether the folder's older-mail walk has completed does not widen a held
    /// range: mail older than it stays the backfill's (#1363's guard).
    @Test("Baseline: an unknown message below the held range gets no fetch; one within it is fetched and inserted; the same once the folder's older-mail walk has completed",
          arguments: [false, true])
    func baselineFetchesOnlyWithinTheHeldRange(walkComplete: Bool) async throws {
        try await Self.withWorld(
            seeds: [Self.seed("old", in: Self.archive, daysAgo: 60), Self.seed("recent", in: Self.archive, daysAgo: 5)],
            heldSince: Self.daysAgo(30)
        ) { w in
            try w.setWalkComplete(walkComplete, of: w.archive)
            try await w.baselineAll()
            #expect(w.batchedIds() == ["recent"])
            #expect(try w.row("recent", in: w.archive) != nil)
            #expect(try w.row("old", in: w.archive) == nil, "older mail is the backfill's")
        }
    }

    /// A folder whose older-mail walk completed while it was empty holds no
    /// held range, yet holds the whole folder: its first read fetches and
    /// inserts every message it lacks, whatever the message's date (#1363).
    @Test("A baseline with no held range, in a folder whose older-mail walk has completed, fetches and inserts every message the folder lacks, whatever its date")
    func baselineWithNoHeldRangeAfterTheWalkTakesEveryMessage() async throws {
        try await Self.withWorld(
            seeds: [Self.seed("landed", in: Self.archive, daysAgo: 1), Self.seed("moved-in", in: Self.archive, daysAgo: 400)],
            heldSince: nil
        ) { w in
            try w.setWalkComplete(true, of: w.archive)
            try await w.baselineAll()
            let fetched = Set(w.batchedIds())
            let rows = try w.rowIds(in: w.archive)
            #expect(fetched == ["landed", "moved-in"], "the first read fetches every message the folder lacks: \(fetched)")
            #expect(rows == ["landed", "moved-in"], "and inserts them: \(rows)")
        }
    }

    /// The reader's rule (`ExchangeProvider.needsHeader`) case by case: a
    /// tracking round fetches every new message; a baseline fetches one within
    /// the held range; with no range, every one once the folder's older-mail
    /// walk has completed and none before; a completed walk never widens a range.
    @Test("The reader fetches a message the folder lacks: tracking, every one; a baseline, within the held range only; with no range, every one once the walk has completed and none before")
    func needsHeaderRule() {
        let heldSince = Self.daysAgo(30)
        func record(_ days: Double) -> GraphDeltaMessage {
            GraphDeltaMessage(id: "n-\(days)", removed: nil, receivedDateTime: Self.daysAgo(days).iso8601String(),
                              isRead: nil, flag: nil, categories: nil)
        }
        let recent = record(5)
        let old = record(60)
        let noRangeWalked = ExchangeProvider.needsHeader(old, phase: .baseline, heldSince: nil, olderMailComplete: true)
        let noRangeWalkedRecent = ExchangeProvider.needsHeader(recent, phase: .baseline, heldSince: nil, olderMailComplete: true)
        let noRangeUnwalked = ExchangeProvider.needsHeader(recent, phase: .baseline, heldSince: nil, olderMailComplete: false)
        let belowRangeWalked = ExchangeProvider.needsHeader(old, phase: .baseline, heldSince: heldSince, olderMailComplete: true)
        let belowRangeUnwalked = ExchangeProvider.needsHeader(old, phase: .baseline, heldSince: heldSince, olderMailComplete: false)
        let withinRange = ExchangeProvider.needsHeader(recent, phase: .baseline, heldSince: heldSince, olderMailComplete: false)
        let tracking = ExchangeProvider.needsHeader(old, phase: .tracking, heldSince: heldSince, olderMailComplete: false)
        let undated = ExchangeProvider.needsHeader(
            GraphDeltaMessage(id: "u", removed: nil, receivedDateTime: nil, isRead: true, flag: nil, categories: nil),
            phase: .baseline, heldSince: nil, olderMailComplete: true)
        #expect(noRangeWalked && noRangeWalkedRecent, "no range, walk completed: every message")
        #expect(!noRangeUnwalked, "no range, walk not completed: none")
        #expect(!belowRangeWalked && !belowRangeUnwalked, "below a range: none, whether or not the walk completed")
        #expect(withinRange, "within the range")
        #expect(tracking, "tracking: every new message")
        #expect(!undated, "an update record (no received date) is never fetched")
    }

    @Test("A baseline with no held range, before the folders' older-mail walks have completed, inserts nothing and fetches nothing")
    func baselineWithNoHeldRangeInsertsNothing() async throws {
        try await Self.withWorld(seeds: [Self.seed("i-1", in: Self.inbox), Self.seed("a-1", in: Self.archive)], heldSince: nil) { w in
            try await w.baselineAll()
            #expect(try w.rowIds(in: w.inbox).isEmpty)
            #expect(try w.rowIds(in: w.archive).isEmpty)
            #expect(w.messageFetches() == 0)
        }
    }

    @Test("A read-state-only record for a message the folder does not hold is neither fetched nor inserted")
    func readOnlyRecordForUnknownMessage() async throws {
        try await Self.withWorld(seeds: [Self.seed("x-1", in: Self.archive, daysAgo: 60)]) { w in
            try await w.baselineAll()
            #expect(try w.row("x-1", in: w.archive) == nil, "precondition: below the held range, not inserted")
            w.server.setReadFromOtherClient(providerMessageId: "x-1", isRead: true)
            try await w.read()
            #expect(try w.row("x-1", in: w.archive) == nil)
            #expect(w.messageFetches() == 0)
        }
    }

    @Test("A header fetch that finds the message gone or in another folder inserts nothing, and the bookmark passes the page",
          arguments: ["gone", "elsewhere"])
    func goneOrElsewhereInsertsNothing(kind: String) async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            w.server.deliver(Self.seed("m-1", in: Self.archive, daysAgo: 1))
            if kind == "gone" {
                w.server.answerBatchItem(providerMessageId: "m-1", status: 404, body: nil)
            } else {
                // The message as another client has just moved it to Sent.
                w.server.answerBatchItem(providerMessageId: "m-1", status: 200, body: """
                    {"id":"m-1","subject":"moved on","receivedDateTime":"\(Date().iso8601String())","isRead":false,
                     "hasAttachments":false,"internetMessageId":"<m-1@example.com>","parentFolderId":"\(Self.sent)"}
                    """)
            }
            let before = try w.cursor(w.archive)
            try await w.read()
            #expect(try w.row("m-1", in: w.archive) == nil)
            #expect(try w.cursor(w.archive)?.next != before?.next, "the page was passed")
            #expect(try w.recheck(w.archive).isEmpty)
        }
    }

    /// The bookmark never passes a page until the page's missing
    /// headers are in, also when the read budget ends inside the page; the next
    /// read fetches only what is still missing.
    @Test("The bookmark never passes a page until its missing headers are in, across a budget cut")
    func bookmarkWaitsForThePageHeaders() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            let ids = (0..<30).map { String(format: "in-%02d", $0) }
            for id in ids { w.server.deliver(Self.seed(id, in: Self.archive, daysAgo: 1)) }
            let tracked = try #require(try w.cursor(w.archive))
            let now = Date()
            // Allowance: the folder-list page, the Inbox's page, the Archive's
            // page, and one batch.
            try await w.read(now: now, requests: 3 + SyncConfig.graphBatchMaxRequests)
            #expect(try w.cursor(w.archive)?.next == tracked.next, "the cut page was not passed")
            #expect(try w.rowIds(in: w.archive).count == SyncConfig.graphBatchMaxRequests, "what was fetched landed")

            try await w.read(now: now.addingTimeInterval(60))
            #expect(try w.rowIds(in: w.archive) == Set(ids), "every message of the page landed")
            #expect(try w.cursor(w.archive)?.next != tracked.next, "and then the page was passed")
            // Each header fetched once; the second read finds the first batch's
            // messages held and reads their last verb (#890).
            let fetched = w.batchedIds()
            #expect(fetched.count == ids.count + SyncConfig.graphBatchMaxRequests && Set(fetched) == Set(ids),
                    "each header fetched once, plus the held messages' last verbs")
        }
    }

    /// A large burst of missing messages is fetched in batches charged
    /// their width, every read within its allowance, and none is dropped.
    @Test("A burst of moved-in messages is paced under the request allowance and none is dropped")
    func burstIsPacedAndKept() async throws {
        let ids = (0..<150).map { String(format: "b-%03d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.inbox, daysAgo: 2) }) { w in
            for id in ids { try w.insertRow(id, in: w.inbox) }
            try await w.baselineAll()
            var moved: [String] = []
            for id in ids {
                moved.append(try #require(w.server.moveFromOtherClient(providerMessageId: id, to: Self.archive)))
            }
            let allowance = 41
            var now = Date()
            for _ in 0..<40 {
                let before = w.server.http.recordedCalls().count
                let widthsBefore = w.server.batchWidths().count
                try await w.read(now: now, requests: allowance)
                let calls = Array(w.server.http.recordedCalls().dropFirst(before))
                let widths = Array(w.server.batchWidths().dropFirst(widthsBefore))
                let pages = calls.filter { $0.url.contains("/delta") }.count
                #expect(pages + widths.reduce(0, +) <= allowance, "a read sends at most its allowance")
                #expect(widths.allSatisfy { $0 <= SyncConfig.graphBatchMaxRequests })
                if try w.rowIds(in: w.archive) == Set(moved) { break }
                now = now.addingTimeInterval(60)
            }
            #expect(try w.rowIds(in: w.archive) == Set(moved), "no moved-in message was dropped")
            #expect(try w.rowIds(in: w.inbox).isEmpty, "and each left the Inbox")
        }
    }

    /// A round longer than one pass's allowance lands in parts: each pass
    /// applies the pages it read and saves its place inside the round, and the
    /// next pass goes on from there, so no page is read twice and no pass
    /// exceeds its allowance.
    @Test("A long round lands in parts, each page read once and every pass within its allowance")
    func longRoundLandsInParts() async throws {
        let ids = (0..<250).map { String(format: "h-%03d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.archive) }) { w in
            for id in ids { try w.insertRow(id, in: w.archive) }
            try await w.baselineAll()
            for id in ids { w.server.setReadFromOtherClient(providerMessageId: id, isRead: true) }
            let tracked = try #require(try w.cursor(w.archive))
            let pageSize = SyncConfig.graphChangeReadPageSize
            let pages = (ids.count + pageSize - 1) / pageSize
            #expect(pages > 1, "precondition: the round is longer than one page")
            func landed() throws -> Set<String> {
                Set(try ids.filter { try w.row($0, in: w.archive)?.isRead == true })
            }
            // Allowance: the folder-list page, the Inbox's page and one Archive page.
            let allowance = 3
            let pagesBefore = w.deltaPageRequests(Self.archive)
            var now = Date()
            try await w.read(now: now, requests: allowance)
            #expect(try landed() == Set(ids.prefix(pageSize)), "the first page's changes landed, and nothing more")
            #expect(try w.cursor(w.archive)?.next != tracked.next, "the bookmark is saved inside the round")
            #expect(try w.cursor(w.archive)?.phase == .tracking)

            for _ in 1..<pages {
                now = now.addingTimeInterval(60)
                let before = w.server.http.recordedCalls().count
                try await w.read(now: now, requests: allowance)
                #expect(w.server.http.recordedCalls().count - before <= allowance, "a pass sends at most its allowance")
            }
            #expect(try landed() == Set(ids), "every change landed")
            #expect(w.deltaPageRequests(Self.archive) - pagesBefore == pages, "each page was read once")
        }
    }

    /// A non-Inbox state baseline is a scan: on cellular it runs on the first pass
    /// (#1063).
    @Test("On cellular, a non-Inbox state baseline runs on the first pass")
    func stateBaselineRunsOnCellular() async throws {
        try await Self.withWorld(seeds: [Self.seed("a-1", in: Self.archive)]) { w in
            try await DownloadGateHarness.withNetwork(expensive: true) { () async throws in
                try await w.delta()
            }
            #expect(w.deltaPageRequests(Self.archive) > 0, "the Archive baseline waited on cellular")
            #expect(try w.row("a-1", in: w.archive) != nil)
        }
    }

    @Test("The Wi-Fi-only setting does not hold back a change read")
    func wifiOnlyIsIgnored() async throws {
        let defaults = UserDefaults.standard
        let key = await MainActor.run { SyncScheduler.wifiOnlyKey }
        let previous = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        try await Self.withWorld(seeds: [Self.seed("a-1", in: Self.archive)]) { w in
            try await w.delta()
            #expect(w.deltaPageRequests(Self.archive) > 0)
            #expect(try w.row("a-1", in: w.archive) != nil)
        }
    }

    // MARK: - The caller's deadline

    @Test("A pass whose turn leaves too little of the caller's deadline reads nothing, and the next pass lands the change")
    func tooLittleTimeReadsNothing() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            w.server.deliver(Self.seed("late-1", in: Self.inbox, daysAgo: 0))
            let before = w.server.http.recordedCalls().count
            let tooSoon = Date().addingTimeInterval(SyncConfig.changeReadRequestTimeoutSeconds + SyncConfig.changeReadApplyMarginSeconds - 1)
            _ = try await w.delta(inboxOnly: true, deadline: tooSoon)
            #expect(w.server.http.recordedCalls().count == before, "nothing was read")
            #expect(try w.row("late-1", in: w.inbox) == nil)

            try await w.delta(inboxOnly: true, deadline: Date().addingTimeInterval(SyncConfig.backgroundPerAccountTimeoutSeconds))
            #expect(try w.row("late-1", in: w.inbox) != nil, "the next pass lands the change")
        }
    }

    /// Whatever the turn wait, a pass either applies what it read before the
    /// caller's deadline or reads nothing: run as the caller runs it, under a
    /// timeout ending at the deadline, with slow pages.
    @Test("A pass applies what it read before the caller's deadline")
    func passAppliesBeforeTheCallerDeadline() async throws {
        let ids = (0..<600).map { String(format: "p-%03d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.inbox, daysAgo: 1) }) { w in
            w.server.setDeltaPageLatency(1.5)
            let readSeconds = 2.0
            let window = readSeconds + SyncConfig.changeReadRequestTimeoutSeconds + SyncConfig.changeReadApplyMarginSeconds
            let deadline = Date().addingTimeInterval(window)
            let finished = try await withTimeout(seconds: window) {
                try await w.delta(inboxOnly: true, deadline: deadline)
                return true
            }
            #expect(finished)
            let pages = w.deltaPageRequests(Self.inbox)
            #expect(pages >= 1, "precondition: the pass read")
            #expect(try w.rowIds(in: w.inbox).count == min(ids.count, pages * SyncConfig.graphChangeReadPageSize),
                    "every page read was applied")
        }
    }

    // MARK: - Bookmarks and refusals

    @Test("A folder bookmark is discarded only when Graph refuses it",
          arguments: [(410, true), (400, true), (401, false), (403, false), (408, false), (429, false), (500, false), (503, false)])
    func bookmarkKeptUnlessRefused(status: Int, refuses: Bool) async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            let tracked = try #require(try w.cursor(w.archive))
            w.server.refuseIssuedLinks(folderId: Self.archive, status: status)
            try await w.read(scope: .all)
            if refuses {
                #expect(try w.folder(w.archive).changeCursor == nil, "a refused bookmark is cleared")
            } else {
                #expect(try w.cursor(w.archive)?.next == tracked.next, "the bookmark survives \(status)")
            }
            #expect(try w.cursor(w.inbox)?.phase == .tracking, "another folder's bookmark survives")
        }
    }

    @Test("A refused folder untracks and lapses only that folder; the folder-list link and the other folders survive")
    func refusedFolderTouchesOnlyItself() async throws {
        try await Self.withWorld { w in
            try await w.delta()
            try await w.delta()
            try await w.pool.write { db in
                for path in [Self.inbox, Self.archive] {
                    try db.execute(sql: "UPDATE folder SET changeState = ?, catchUpState = '{}' WHERE id = ?",
                                   arguments: [FolderChangeState(tracking: true).encoded, w.folderId(path)])
                }
            }
            let link = try w.account().lastHistoryId
            #expect(OutlookAccountCursor(raw: link) != nil, "precondition: the account holds the folder-list link")
            w.server.refuseIssuedLinks(folderId: Self.archive)
            try await w.delta()
            #expect(try FolderChangeState(raw: w.folder(w.archive).changeState).tracking == false)
            #expect(try FolderChangeState(raw: w.folder(w.inbox).changeState).tracking == true)
            #expect(try w.folder(w.inbox).catchUpState == "{}", "no lapse for the Inbox")
            #expect(try w.folder(w.archive).catchUpState != "{}", "a lapse for the Archive")
            #expect(OutlookAccountCursor(raw: try w.account().lastHistoryId) != nil, "the folder-list link survives")
            #expect(try w.account().lastFullSyncAt == nil, "the full sync is due")
        }
    }

    @Test("A refused saved baseline continuation starts the baseline again in the same read")
    func refusedContinuationRestarts() async throws {
        let ids = (0..<250).map { String(format: "c-%03d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.archive) }) { w in
            for id in ids { try w.insertRow(id, in: w.archive) }
            let now = Date()
            try await w.read(now: now, requests: 3)
            #expect(try w.cursor(w.archive)?.next != nil, "precondition: a baseline continuation is saved")
            w.server.refuseIssuedLinks(folderId: Self.archive)
            try await w.read(now: now)
            #expect(try w.cursor(w.archive)?.phase == .tracking, "the restarted baseline completed")
        }
    }

    @Test("A folder whose reads keep failing with a server error is started again after the lapse")
    func failingFolderLapses() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            let start = Date()
            w.server.failDeltaPages(Array(repeating: .status(500), count: 2))
            try await w.read(scope: .inboxOnly, now: start)
            #expect(try w.cursor(w.inbox)?.failingSince == start)
            try await w.read(scope: .inboxOnly, now: start.addingTimeInterval(SyncConfig.changeReadFailureLapseSeconds))
            #expect(try w.folder(w.inbox).changeCursor == nil, "the folder starts a new baseline")
        }
    }

    /// One message's server error is about that message: it goes on the
    /// folder's re-read list and the page is passed, so the folder's later
    /// changes keep landing and nothing counts towards the folder's lapse.
    @Test("A message whose header fetch answers a server error goes on the re-read list; the folder's later changes land")
    func serverErrorOnAHeaderDoesNotHoldTheFolder() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            w.server.deliver(Self.seed("s-1", in: Self.archive, daysAgo: 1))
            w.server.answerBatchItem(providerMessageId: "s-1", status: 503, body: nil)
            let tracked = try #require(try w.cursor(w.archive))
            let start = Date()
            try await w.read(now: start)
            #expect(try w.cursor(w.archive)?.next != tracked.next, "the page is passed")
            #expect(try w.recheck(w.archive) == ["s-1"], "the message waits on the re-read list")
            #expect(try w.cursor(w.archive)?.failingSince == nil, "nothing counts as the folder failing")

            // Past the lapse, with the server still failing that one message.
            w.server.deliver(Self.seed("s-2", in: Self.archive, daysAgo: 0))
            try await w.read(now: start.addingTimeInterval(SyncConfig.changeReadFailureLapseSeconds))
            #expect(try w.row("s-2", in: w.archive) != nil, "a later message lands")
            #expect(try w.cursor(w.archive)?.phase == .tracking, "the folder keeps its bookmark")
            #expect(try w.cursor(w.archive)?.failingSince == nil)
            #expect(try w.recheck(w.archive) == ["s-1"], "the message stays listed while the server fails it")

            w.server.clearBatchItemAnswers()
            try await w.read(now: start.addingTimeInterval(SyncConfig.changeReadFailureLapseSeconds + 60))
            #expect(try w.row("s-1", in: w.archive) != nil, "it lands once the server answers")
            #expect(try w.recheck(w.archive).isEmpty)
        }
    }

    /// Graph may serve fewer records per page than asked for, so a first round
    /// can run to any number of pages. Its length is never a failure: the round
    /// completes, page by page, within the pass's allowance.
    @Test("A first round of more pages than any fixed count completes and counts no failure")
    func longFirstRoundCountsNoFailure() async throws {
        let count = 2_001
        let ids = (0..<count).map { String(format: "l-%04d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.archive) }, heldSince: nil) { w in
            w.server.setDeltaMaxPageSize(1)
            try await w.read(now: Date(), requests: count + 100)
            let cursor = try #require(try w.cursor(w.archive))
            #expect(cursor.phase == .tracking, "the round completed")
            #expect(cursor.failingSince == nil, "its length counted as no failure")
            #expect(w.deltaPageRequests(Self.archive) == count, "each page read once")
        }
    }

    // MARK: - Re-read lists

    @Test("Re-read ids beyond the read budget stay listed; the rest are read")
    func rereadBeyondBudgetStaysListed() async throws {
        let ids = (0..<45).map { String(format: "r-%02d", $0) }
        try await Self.withWorld(seeds: ids.map { Self.seed($0, in: Self.archive, isRead: true) }) { w in
            for id in ids { try w.insertRow(id, in: w.archive) }
            try await w.baselineAll()
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?",
                               arguments: [FolderChangeState(recheck: ids).encoded, w.folderId(Self.archive)])
            }
            // Allowance: one batch.
            try await w.read(scope: .rereads, now: Date(), requests: SyncConfig.graphBatchMaxRequests)
            let left = try w.recheck(w.archive)
            #expect(left.count == ids.count - SyncConfig.graphBatchMaxRequests, "the ids not read stay listed")
            #expect(Set(left).isSubset(of: Set(ids)))
        }
    }

    /// A change kept back while the user's action is pending is re-read in
    /// full, even when every later record for that message is partial: a
    /// record without the flag never settles it. `cutAfterKeptBack`: the read
    /// after the user's action completes has no allowance left for the re-read,
    /// so it lands on the next read.
    @Test("A kept-back flag change converges through the re-read when only partial records follow",
          arguments: [false, true])
    func keptBackChangeConvergesThroughTheReread(cutAfterKeptBack: Bool) async throws {
        try await Self.withWorld(seeds: [Self.seed("k-1", in: Self.archive)]) { w in
            try w.insertRow("k-1", in: w.archive)
            try await w.baselineAll()
            // The user reads the message: shown read, the read queued.
            try await w.pool.write { db in
                _ = try MessageHeader.filter(Column("folderId") == w.folderId(Self.archive) && Column("messageId") == "k-1")
                    .updateAll(db, Column("isRead").set(to: true))
            }
            let op = PendingOperation(type: .markRead, messageIds: ["k-1"], accountId: w.accountId, folderPath: Self.archive)
            try await w.pool.write { db in
                var row = op
                try row.insert(db)
            }
            // Every record for the message leaves its read state out: each is partial.
            w.server.omitDeltaFields(["isRead"], providerMessageId: "k-1")
            w.server.setFlagFromOtherClient(providerMessageId: "k-1", isFlagged: true)
            var now = Date()
            try await w.read(now: now)
            #expect(try w.row("k-1", in: w.archive)?.isFlagged == false, "precondition: the flag change is kept back")
            #expect(try w.recheck(w.archive) == ["k-1"], "precondition: the message is listed")

            // The user's read completes; the next record carries only the id.
            try await w.pool.write { db in _ = try PendingOperation.deleteOne(db, key: op.id) }
            w.server.setReadFromOtherClient(providerMessageId: "k-1", isRead: true)
            now = now.addingTimeInterval(60)
            if cutAfterKeptBack {
                // Allowance: the folder-list page, the Inbox's page and the Archive's page.
                try await w.read(now: now, requests: 3)
                #expect(try w.recheck(w.archive) == ["k-1"], "a partial record settles nothing")
                now = now.addingTimeInterval(60)
            }
            try await w.read(now: now)
            let row = try #require(try w.row("k-1", in: w.archive))
            let server = try #require(w.server.snapshot(providerMessageId: "k-1"))
            #expect(row.isRead == server.isRead && row.isFlagged == server.isFlagged, "the stored state equals the server's")
            #expect(try w.recheck(w.archive).isEmpty)
        }
    }

    // MARK: - Engine entries

    @Test("An Outlook push pass reports success and records the poll")
    func inboxOnlyPassSucceeds() async throws {
        try await Self.withWorld { w in
            try await w.delta()
            let before = Date().addingTimeInterval(-3_600)
            try await w.pool.write { db in
                _ = try Account.filter(Column("id") == w.accountId).updateAll(db, Column("lastSyncedAt").set(to: before))
            }
            let engine = SyncEngine()
            await engine.register(
                accountId: w.accountId, provider: w.provider,
                workQueue: ProviderWorkQueue(provider: w.provider, maxConcurrency: 1))
            let read = try await engine.backgroundDeltaSync(account: try w.account(), inboxOnly: true)
            await engine.remove(accountId: w.accountId)
            let outcome = try #require(read, "the account was free, so the read ran")
            #expect(outcome.reason != "noCursor", "an Outlook push pass is not taken for one with no bookmark")
            let pollRecorded = try w.account().lastSyncedAt.map { $0 > before } == true
            #expect(pollRecorded, "the poll is recorded")
        }
    }

    @Test("The first pass stores the folder-list link and keeps every hidden folder")
    func folderListKeepsHiddenFolders() async throws {
        try await Self.withWorld { w in
            w.server.addFolder(id: "fld-hidden", name: "Hidden", hidden: true)
            try await w.delta()
            #expect(OutlookAccountCursor(raw: try w.account().lastHistoryId) != nil)
            let stored = try await w.pool.read { db in
                Set(try Folder.filter(Column("accountId") == w.accountId).fetchAll(db).map(\.path))
            }
            #expect(stored.contains("fld-hidden"))

            // A rename (a known folder) and a quiet round keep it too.
            w.server.renameFolder(id: Self.archive, to: "Old mail")
            try await w.delta()
            try await w.delta()
            #expect(try w.folder(Self.archive).name == "Old mail")
            let hidden = try await w.pool.read { db in try Folder.fetchOne(db, key: w.folderId("fld-hidden")) }
            #expect(hidden != nil)
        }
    }

    @Test("A new folder runs the complete listing; a removed parent takes its sub-folders with it")
    func structuralChangesRunTheCompleteListing() async throws {
        try await Self.withWorld { w in
            try await w.delta()
            w.server.addFolder(id: "fld-parent", name: "Projects")
            w.server.addFolder(id: "fld-child", name: "Alpha", parentId: "fld-parent")
            try await w.delta()
            func stored() throws -> Set<String> {
                try w.pool.read { db in Set(try Folder.filter(Column("accountId") == w.accountId).fetchAll(db).map(\.path)) }
            }
            #expect(try stored().isSuperset(of: ["fld-parent", "fld-child"]))
            w.server.removeFolder(id: "fld-parent")
            try await w.delta()
            #expect(try stored().isDisjoint(with: ["fld-parent", "fld-child"]))
        }
    }

    @Test("After a Settings reset the next foreground pass shows the newest mail, and no folder stays tracked without a bookmark")
    func settingsResetShowsNewestMail() async throws {
        try await Self.withWorld(seeds: [Self.seed("before", in: Self.inbox, daysAgo: 1)]) { w in
            try await w.foregroundPass()
            try await w.foregroundPass()
            try await w.pool.write { db in
                try db.execute(sql: "DELETE FROM messageHeader WHERE accountId = ?", arguments: [w.accountId])
                try db.execute(sql: "UPDATE account SET lastFullSyncAt = NULL, lastHistoryId = NULL WHERE id = ?", arguments: [w.accountId])
                try db.execute(sql: "UPDATE folder SET oldestSyncedDate = NULL, changeState = NULL, changeCursor = NULL WHERE accountId = ?",
                               arguments: [w.accountId])
            }
            w.server.deliver(Self.seed("after", in: Self.inbox, daysAgo: 0))
            try await w.foregroundPass()
            #expect(try w.row("after", in: w.inbox) != nil, "the newest mail shows")
            #expect(try w.row("before", in: w.inbox) != nil)
            let folders = try await w.pool.read { db in try Folder.filter(Column("accountId") == w.accountId).fetchAll(db) }
            for folder in folders where FolderChangeState(raw: folder.changeState).tracking {
                #expect(folder.changeCursor != nil, "\(folder.path) is tracked without a bookmark")
            }
        }
    }

    @Test("A pass fails only when every folder it read failed; one folder's failure holds back no other")
    func passFailsOnlyWhenEveryFolderFailed() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            let inbox = try #require(try w.cursor(w.inbox))
            w.server.deliver(Self.seed("ok-1", in: Self.archive, daysAgo: 0))
            // The Inbox is read first: its page fails, the Archive's does not.
            w.server.failDeltaPages([.status(500)])
            let outcome = try await w.delta()
            #expect(outcome.succeeded, "the pass succeeds")
            #expect(try w.row("ok-1", in: w.archive) != nil, "the Archive's change landed")
            #expect(try w.cursor(w.inbox)?.next == inbox.next, "the Inbox keeps its bookmark")
            #expect(try w.cursor(w.inbox)?.failingSince != nil, "and counts the failure")

            // Every folder's page fails.
            w.server.failDeltaPages(Array(repeating: .status(500), count: 20))
            await #expect(throws: (any Error).self, "a pass whose every folder failed fails") {
                try await w.delta()
            }
        }
    }

    @Test("A refused folder-list link is minted again with a complete listing, and the message bookmarks keep reading")
    func refusedFolderListLinkIsMintedAgain() async throws {
        try await Self.withWorld { w in
            // Two foreground passes: the folder-list link is stored and the folders track.
            try await w.foregroundPass()
            try await w.foregroundPass()
            for path in [Self.inbox, Self.archive] {
                #expect(try FolderChangeState(raw: w.folder(path).changeState).tracking, "precondition: \(path) tracks")
            }
            let link = try #require(OutlookAccountCursor(raw: try w.account().lastHistoryId)?.folders)
            w.server.refuseFolderDeltaLinks(status: 410)
            defer { w.server.refuseFolderDeltaLinks(status: nil) }
            // A folder the mail-folder delta does not list: only a complete listing finds it.
            w.server.setFolderDeltaListsHidden(false)
            w.server.addFolder(id: "fld-hidden", name: "Hidden", hidden: true)
            w.server.deliver(Self.seed("during", in: Self.inbox, daysAgo: 0))
            #expect(try await w.delta().succeeded)

            let minted = try #require(OutlookAccountCursor(raw: try w.account().lastHistoryId)?.folders)
            #expect(minted != link, "a new folder-list link is stored")
            let hidden = try await w.pool.read { db in try Folder.fetchOne(db, key: w.folderId("fld-hidden")) }
            #expect(hidden != nil, "the complete listing stored the folder")
            #expect(try w.row("during", in: w.inbox) != nil, "the Inbox read on")
            for path in [Self.inbox, Self.archive] {
                #expect(try FolderChangeState(raw: w.folder(path).changeState).tracking, "\(path) stays tracked")
            }
        }
    }

    @Test("A new hidden folder the mail-folder delta lists is stored on the next pass")
    func newHiddenFolderInTheDeltaIsStored() async throws {
        try await Self.withWorld { w in
            w.server.setFolderDeltaListsHidden(true)
            try await w.delta()
            try await w.delta()
            w.server.addFolder(id: "fld-hidden", name: "Hidden", hidden: true)
            try await w.delta()
            let hidden = try await w.pool.read { db in try Folder.fetchOne(db, key: w.folderId("fld-hidden")) }
            #expect(hidden != nil)
        }
    }

    /// A message sent from the phone shows in Sent at once (an optimistic row
    /// under a placeholder id). Once Sent is tracked, the foreground full sync
    /// does not list it, so nothing removes that row before the server's copy
    /// arrives; the server's copy then replaces it and keeps its body.
    @Test("A sent message's optimistic Sent row stays until the server's copy replaces it, with its body")
    func optimisticSentRowIsReplacedByTheServerCopy() async throws {
        try await Self.withWorld { w in
            try await w.foregroundPass()
            try await w.foregroundPass()
            #expect(try FolderChangeState(raw: w.folder(Self.sent).changeState).tracking, "precondition: Sent is tracked")

            let placeholder = "sent-\(UUID().uuidString)"
            let rfc822 = "sent-\(UUID().uuidString.prefix(8))@example.com"
            try w.insertRow(placeholder, in: Self.sent, date: Date())
            let placeholderRow = try #require(try w.row(placeholder, in: Self.sent))
            try await w.pool.write { db in
                var row = placeholderRow
                row.rfc822MessageId = EmailFilter.normalizeMessageId("<\(rfc822)>")
                try row.update(db)
                try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>sent body</p>").save(db)
            }

            try await w.foregroundPass()
            #expect(try w.rowIds(in: Self.sent) == [placeholder], "the foreground pass keeps the optimistic row")

            w.server.deliver(StatefulExchangeActionServer.Seed(
                rfc822MessageId: rfc822, providerMessageId: "srv-sent", folderId: Self.sent,
                isRead: true, isFlagged: false, receivedAt: Date()))
            try await w.read()
            #expect(try w.rowIds(in: Self.sent) == ["srv-sent"], "one Sent row, the server's")
            let serverRow = try #require(try w.row("srv-sent", in: Self.sent))
            let body = try await w.pool.read { db in try MessageBody.fetchOne(db, key: ContentKey(rawValue: serverRow.id)) }
            #expect(body != nil, "the body was carried")
        }
    }

    /// Two emails under one Message-ID (a draft copied in another app, an email
    /// sent twice by a script) are two emails: the second does not take the
    /// first one's row (#525).
    @Test("A second email with the same Message-ID gets its own row in a tracked folder", arguments: [sent, drafts])
    func secondCopyUnderOneMessageIdGetsItsOwnRow(path: String) async throws {
        try await Self.withWorld { w in
            try await w.foregroundPass()
            try await w.foregroundPass()
            #expect(try FolderChangeState(raw: w.folder(path).changeState).tracking, "precondition: the folder is tracked")
            for id in ["srv-1", "srv-2"] {
                w.server.deliver(StatefulExchangeActionServer.Seed(
                    rfc822MessageId: "shared@example.com", providerMessageId: id, folderId: path,
                    isRead: true, isFlagged: false, receivedAt: Date()))
                try await w.read()
            }
            #expect(try w.rowIds(in: path) == ["srv-1", "srv-2"])
        }
    }

    @Test("The legacy category strip finds the Inbox in a process whose full sync skipped discovery")
    func inboxIdComesFromTheRequest() async throws {
        try await Self.withWorld(seeds: [Self.seed("tagged", in: Self.inbox)]) { w in
            let fresh = w.server.provider()
            try await w.read(scope: .inboxOnly, reader: fresh)
            #expect(await fresh.inboxFolderId == Self.inbox)
            #expect(await fresh.archiveFolderId == Self.archive)
            #expect(await fresh.deletedItemsFolderId == Self.trash)
        }
    }

    // MARK: - Partial records

    /// Every field each selection asks for (`ExchangeGraphMessageRequest.readChanges`
    /// for the Inbox, `GraphAPI.stateSelection` for every other folder), except the id.
    static let selectedFields: [(folder: String, field: String)] =
        ExchangeGraphMessageRequest.readChanges.selection.fields.filter { $0 != "id" }.map { (inbox, $0) }
        + GraphAPI.stateSelection.fields.filter { $0 != "id" }.map { (archive, $0) }

    /// Graph may leave any selected field out of a record. A held message whose
    /// record leaves field F out changes only what the record does carry: every
    /// other stored field, its References chain and its labels stay as they are.
    @Test("A record that leaves out one selected field changes only what it carries", arguments: Self.selectedFields)
    func recordWithoutOneFieldChangesOnlyWhatItCarries(folder path: String, field: String) async throws {
        let omitsFlag = field == "flag"
        // Leaving out the flag, the change carried is a read change; otherwise a flag change.
        // The server holds the stored label, so a record that carries the
        // categories changes none (#882: the categories replace the stored set).
        let seed = Self.seed("o-1", in: path, isRead: !omitsFlag, isFlagged: omitsFlag, categories: ["Project"])
        try await Self.withWorld(seeds: [seed]) { w in
            try w.insertRow("o-1", in: path, isRead: !omitsFlag, isFlagged: omitsFlag)
            try await w.baselineAll()
            let held = try #require(try w.row("o-1", in: path))
            try await w.pool.write { db in
                var row = held
                row.referencesJSON = MessageHeader.encodeReferences(["<root-1@example.com>"])
                try row.update(db)
                let label = UserLabel(accountId: w.accountId, providerLabelId: "Project", name: "Project", isSystem: false)
                // The baseline read already stored the server's label (#882); the
                // rows are written here too so the precondition holds either way.
                try label.insert(db, onConflict: .ignore)
                try MessageUserLabel(messageId: row.id, userLabelId: label.id).insert(db, onConflict: .ignore)
            }
            func snapshot() throws -> [String: String] {
                let row = try #require(try w.row("o-1", in: path))
                var fields: [String: String] = [:]
                for child in Mirror(reflecting: row).children {
                    if let label = child.label { fields[label] = String(describing: child.value) }
                }
                fields["userLabels"] = try w.pool.read { db in
                    try MessageUserLabel.filter(Column("messageId") == row.id).fetchAll(db).map(\.userLabelId).sorted()
                }.description
                return fields
            }
            let before = try snapshot()

            w.server.omitDeltaFields([field], providerMessageId: "o-1")
            if omitsFlag {
                w.server.setReadFromOtherClient(providerMessageId: "o-1", isRead: true)
                // The same flag again: the record carries every selected field.
                w.server.setFlagFromOtherClient(providerMessageId: "o-1", isFlagged: true)
            } else {
                w.server.setFlagFromOtherClient(providerMessageId: "o-1", isFlagged: true)
            }
            try await w.read()

            let after = try snapshot()
            let changed = Set(before.keys.filter { before[$0] != after[$0] })
            #expect(changed == [omitsFlag ? "isRead" : "isFlagged"],
                    "without \(field): \(changed.sorted().map { "\($0) \(before[$0] ?? "nil") -> \(after[$0] ?? "nil")" })")
        }
    }

    // MARK: - Categories on a stored message (#882)

    func labels(_ w: World, _ messageId: String, in path: String) throws -> Set<String> {
        let rowId = try #require(try w.row(messageId, in: path)).id
        return try w.pool.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT ul.providerLabelId FROM messageUserLabel mul JOIN userLabel ul ON ul.id = mul.userLabelId
                WHERE mul.messageId = ?
                """, arguments: [rowId]))
        }
    }

    @Test("A category change made in Outlook web reaches a stored message, in the Inbox and in the Archive",
          arguments: [inbox, archive])
    func categoryChangeReachesStoredMessage(folder path: String) async throws {
        try await Self.withWorld(seeds: [Self.seed("c-1", in: path, categories: ["Old"])]) { w in
            try w.insertRow("c-1", in: path)
            try await w.baselineAll()
            #expect(try labels(w, "c-1", in: path) == ["Old"], "precondition: the baseline record holds the server's set")

            w.server.setCategoriesFromOtherClient(providerMessageId: "c-1", categories: ["New", "tm_reply"])
            try await w.read()
            #expect(try labels(w, "c-1", in: path) == ["New"], "the server's categories replace the stored set; a legacy tm_ one is no label")

            w.server.setCategoriesFromOtherClient(providerMessageId: "c-1", categories: [])
            try await w.read()
            #expect(try labels(w, "c-1", in: path).isEmpty, "an empty array removes them all")
        }
    }

    @Test("A record that leaves out the categories keeps the stored labels and does not settle a kept-back message")
    func recordWithoutCategoriesSettlesNothing() async throws {
        try await Self.withWorld(seeds: [Self.seed("c-2", in: Self.archive, categories: ["Mine"])]) { w in
            try w.insertRow("c-2", in: w.archive)
            try await w.baselineAll()
            #expect(try labels(w, "c-2", in: w.archive) == ["Mine"], "precondition")
            // Listed for a re-read, as a change kept back under the user's label op leaves it.
            var state = FolderChangeState(raw: try w.folder(w.archive).changeState)
            state.recheck = ["c-2"]
            let encoded = state.encoded
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [encoded, w.folderId(w.archive)])
            }
            w.server.omitDeltaFields(["categories"], providerMessageId: "c-2")
            // The full re-read this pass would settle it rightly; holding it shows
            // that the delta record alone does not.
            w.server.answerBatchItem(providerMessageId: "c-2", status: 503, body: nil)
            w.server.setFlagFromOtherClient(providerMessageId: "c-2", isFlagged: true)
            try await w.read()
            #expect(try w.row("c-2", in: w.archive)?.isFlagged == true, "precondition: the record applied")
            #expect(try labels(w, "c-2", in: w.archive) == ["Mine"])
            #expect(try w.recheck(w.archive) == ["c-2"], "a record without the categories leaves it listed")
        }
    }

    @Test("A listed message whose delta record leaves out the categories is read again in full in the same pass")
    func listedRecordWithoutCategoriesIsRereadInFull() async throws {
        try await Self.withWorld(seeds: [Self.seed("c-3", in: Self.archive, categories: ["Mine"])]) { w in
            try w.insertRow("c-3", in: w.archive)
            try await w.baselineAll()
            #expect(try labels(w, "c-3", in: w.archive) == ["Mine"], "precondition")
            // Listed for a re-read, as a change kept back under the user's label op leaves it.
            var state = FolderChangeState(raw: try w.folder(w.archive).changeState)
            state.recheck = ["c-3"]
            let encoded = state.encoded
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [encoded, w.folderId(w.archive)])
            }
            // The categories changed meanwhile; the delta record does not carry them.
            w.server.setCategoriesFromOtherClient(providerMessageId: "c-3", categories: ["Theirs"])
            w.server.omitDeltaFields(["categories"], providerMessageId: "c-3")
            let batchedBefore = w.batchedIds().count
            try await w.read()
            #expect(w.batchedIds().dropFirst(batchedBefore).contains("c-3"), "the message is read again in full")
            #expect(try labels(w, "c-3", in: w.archive) == ["Theirs"], "and the full read lands the categories")
            #expect(try w.recheck(w.archive).isEmpty, "and settles it")
        }
    }

    @Test("A partial record never overwrites a field it does not carry")
    func absentFieldKeepsStored() async throws {
        try await Self.withWorld(seeds: [Self.seed("p-1", in: Self.archive, isFlagged: true)]) { w in
            try w.insertRow("p-1", in: w.archive, isRead: false, isFlagged: true)
            try await w.baselineAll()
            w.server.setReadFromOtherClient(providerMessageId: "p-1", isRead: true)
            try await w.read()
            let row = try #require(try w.row("p-1", in: w.archive))
            #expect(row.isRead == true)
            #expect(row.isFlagged == true, "the read-only record carried no flag and left it")
            #expect(row.subject == "Held p-1", "nor any header field")
        }
    }

    // MARK: - A draft edited in another app (#1069)

    typealias Mailbox = StatefulExchangeActionServer.Mailbox

    /// How the app writes a recipient into a draft's row, and how a Drafts
    /// folder's copy reads back.
    static func text(_ mailboxes: [Mailbox]) -> String {
        mailboxes.map { IMAPFetchMapping.mailboxText(name: $0.name, address: $0.address) }.joined(separator: ", ")
    }

    /// Indexes a row's current headers for search, as a sync would have.
    static func index(_ row: MessageHeader, folderId: String) async throws {
        _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
            contentKey: ContentKey(rawValue: row.id), headerId: row.id, messageId: row.messageId,
            subject: row.subject, from: row.from, to: row.to, cc: row.cc, bcc: row.bcc,
            dateMs: Int64(row.date.timeIntervalSince1970 * 1000), folderId: folderId)])
    }

    static func searchFinds(_ word: String, row: MessageHeader, folderId: String) async throws -> Bool {
        let hits = try await SearchIndex.shared.keywordSearch(query: word, folderIds: [folderId])
        return hits.contains { $0.contentKey == ContentKey(rawValue: row.id) }
    }

    /// Outlook saves a draft in place: same id, new subject and recipients. Its
    /// Drafts delta carries only the state fields, so before #1069 the list row
    /// and search kept the old subject and recipients until the folder started
    /// over.
    @Test("A draft edited in another app takes its new subject, To, Cc and Bcc, in the list and in search; its date and preview stay")
    func draftEditedElsewhereTakesItsNewHeaders() async throws {
        try await Self.withWorld(seeds: [Self.seed("d-1", in: Self.drafts)]) { w in
            try w.insertRow("d-1", in: Self.drafts)
            try await w.baselineAll()
            try await w.read()
            let drafts = try w.folder(Self.drafts)
            #expect(try w.cursor(Self.drafts)?.phase == .tracking, "precondition: the Drafts folder tracks")
            // The order date the row had when the phone, its clock ahead, saved it.
            let draftsId = w.folderId(Self.drafts)
            try await w.pool.write { db in
                _ = try MessageHeader.filter(Column("folderId") == draftsId)
                    .updateAll(db, Column("providerDate").set(to: Date().addingTimeInterval(3_600)))
            }
            let held = try #require(try w.row("d-1", in: Self.drafts))
            try await Self.index(held, folderId: drafts.id)

            let to = [Mailbox(name: "Edited Person", address: "edited@example.com")]
            let cc = [Mailbox(name: "Copied Person", address: "copied@example.com")]
            let bcc = [Mailbox(name: "Hidden Person", address: "hidden@example.com")]
            w.server.editFromOtherClient(providerMessageId: "d-1", subject: "Zebrafinch plan", to: to, cc: cc, bcc: bcc)
            try await w.delta()

            let row = try #require(try w.row("d-1", in: Self.drafts))
            #expect(row.subject == "Zebrafinch plan", "the list row kept the old subject")
            #expect(row.to == Self.text(to), "the list row's To: \(row.to)")
            #expect(row.cc == Self.text(cc), "the list row's Cc: \(row.cc)")
            #expect(row.bcc == Self.text(bcc), "the list row's Bcc: \(row.bcc)")
            #expect(row.date == held.date, "the draft's date is its last local edit; the read does not move it")
            #expect(row.providerDate < Date().addingTimeInterval(60),
                    "the order date is the server's, not the phone's: \(row.providerDate)")
            // Outlook's header read carries no preview (the body sets it): the
            // stored one stays rather than going blank.
            #expect(row.snippet == held.snippet, "the list row's preview was blanked: \(row.snippet)")
            #expect(row.id == held.id, "the edit is the same draft, not a new row")
            let bySubject = try await Self.searchFinds("zebrafinch", row: row, folderId: drafts.id)
            #expect(bySubject, "search does not find the draft by its new subject")
            let byCc = try await Self.searchFinds("copied", row: row, folderId: drafts.id)
            #expect(byCc, "search does not find the draft by its new Cc")
            try? await SearchIndex.shared.removeMessagesForAccount(accountId: w.accountId)
        }
    }

    /// The one header field an edit changes.
    enum EditedField: String, CaseIterable, Sendable { case subject, to, cc, bcc }

    /// An edit that changes one field alone is still an edit: the list row and
    /// search follow it, whichever field it is.
    @Test("A draft whose one field alone was edited in another app takes it, in the list and in search",
          arguments: EditedField.allCases)
    func oneFieldEditIsTaken(field: EditedField) async throws {
        try await Self.withWorld(seeds: [Self.seed("d-1", in: Self.drafts)]) { w in
            try w.insertRow("d-1", in: Self.drafts)
            try await w.baselineAll()
            try await w.read()
            let drafts = try w.folder(Self.drafts)
            let to = [Mailbox(name: "First Person", address: "first@example.com")]
            let cc = [Mailbox(name: "Second Person", address: "second@example.com")]
            let bcc = [Mailbox(name: "Third Person", address: "third@example.com")]
            w.server.editFromOtherClient(providerMessageId: "d-1", subject: "Same subject", to: to, cc: cc, bcc: bcc)
            try await w.delta()
            let before = try #require(try w.row("d-1", in: Self.drafts))
            #expect(before.subject == "Same subject" && before.to == Self.text(to), "precondition: the first edit was taken")
            try await Self.index(before, folderId: drafts.id)

            let word = "kingfisher"
            let mailbox = [Mailbox(name: "Kingfisher Person", address: "kingfisher@example.com")]
            w.server.editFromOtherClient(
                providerMessageId: "d-1",
                subject: field == .subject ? "Kingfisher plan" : "Same subject",
                to: field == .to ? mailbox : to,
                cc: field == .cc ? mailbox : cc,
                bcc: field == .bcc ? mailbox : bcc)
            try await w.delta()

            let row = try #require(try w.row("d-1", in: Self.drafts))
            switch field {
            case .subject: #expect(row.subject == "Kingfisher plan", "the list row kept the old subject: \(row.subject)")
            case .to: #expect(row.to == Self.text(mailbox), "the list row kept the old To: \(row.to)")
            case .cc: #expect(row.cc == Self.text(mailbox), "the list row kept the old Cc: \(row.cc)")
            case .bcc: #expect(row.bcc == Self.text(mailbox), "the list row kept the old Bcc: \(row.bcc)")
            }
            let found = try await Self.searchFinds(word, row: row, folderId: drafts.id)
            #expect(found, "search does not find the draft by its new \(field.rawValue)")
            try? await SearchIndex.shared.removeMessagesForAccount(accountId: w.accountId)
        }
    }

    /// A draft the device does not hold yet arrives through the change read:
    /// its row is written in the form the app writes a draft's row, its own
    /// subject (empty here) and its recipients with their names.
    @Test("A new draft the change read inserts keeps its empty subject and its recipients' names")
    func newDraftIsInsertedInDraftForm() async throws {
        try await Self.withWorld { w in
            try await w.baselineAll()
            try await w.read()
            #expect(try w.cursor(Self.drafts)?.phase == .tracking, "precondition: the Drafts folder tracks")
            let to = [Mailbox(name: "Named Person", address: "named@example.com")]
            w.server.deliver(Self.seed("d-new", in: Self.drafts, daysAgo: 1))
            w.server.editFromOtherClient(providerMessageId: "d-new", subject: "", to: to)
            try await w.delta()

            let row = try #require(try w.row("d-new", in: Self.drafts), "the new draft was not inserted")
            #expect(row.subject == "", "an empty subject became \(row.subject)")
            #expect(row.to == Self.text(to), "the recipients lost their names: \(row.to)")
        }
    }

    /// Graph reports the app's own upload as an update too. Its read-back is
    /// the row as the app wrote it (an empty subject stays empty, recipients
    /// keep their names), so nothing in the row changes.
    @Test("The app's own draft upload, read back by the change read, leaves its row as the app wrote it")
    func ownUploadLeavesTheRowAlone() async throws {
        try await Self.withWorld(seeds: [Self.seed("d-1", in: Self.drafts)]) { w in
            try w.insertRow("d-1", in: Self.drafts)
            try await w.baselineAll()
            try await w.read()
            let to = [Mailbox(name: "Named Person", address: "named@example.com")]
            // The row as `admitDraftToDrafts` writes it: the draft's own subject
            // (empty here), its recipients with their names.
            try await w.pool.write { db in
                _ = try MessageHeader.filter(Column("messageId") == "d-1" && Column("folderId") == w.folderId(Self.drafts))
                    .updateAll(db, Column("subject").set(to: ""), Column("to").set(to: Self.text(to)))
            }
            let held = try #require(try w.row("d-1", in: Self.drafts))

            w.server.editFromOtherClient(providerMessageId: "d-1", subject: "", to: to)
            try await w.delta()

            let row = try #require(try w.row("d-1", in: Self.drafts))
            #expect(row.subject == "", "an empty subject became \(row.subject)")
            #expect(row.to == held.to, "the recipients lost their names: \(row.to)")
            #expect(row.date == held.date)
        }
    }

    /// The by-id read of an edited draft can be left for a later re-read (a
    /// throttle, the allowance or budget spent): the re-read takes the edit too.
    @Test("A draft edit whose read was left for a re-read is taken by the re-read")
    func deferredDraftReadTakesTheEdit() async throws {
        try await Self.withWorld(seeds: [Self.seed("d-1", in: Self.drafts)]) { w in
            try w.insertRow("d-1", in: Self.drafts)
            try await w.baselineAll()
            try await w.read()
            let to = [Mailbox(name: "Edited Person", address: "edited@example.com")]
            w.server.editFromOtherClient(providerMessageId: "d-1", subject: "Zebrafinch plan", to: to)
            w.server.injectGetFailure(providerMessageId: "d-1", status: 429)
            try await w.delta()
            #expect(w.server.getFailuresServedCount(providerMessageId: "d-1") > 0, "precondition: the read was throttled")
            #expect(try w.row("d-1", in: Self.drafts)?.subject == "Held d-1", "precondition: the edit waits for its read")
            #expect(try w.recheck(Self.drafts) == ["d-1"], "precondition: the draft is listed for a re-read")

            w.server.clearGetFailures()
            try await w.delta()

            let row = try #require(try w.row("d-1", in: Self.drafts))
            #expect(row.subject == "Zebrafinch plan", "the re-read did not take the edit")
            #expect(row.to == Self.text(to))
            #expect(try w.recheck(Self.drafts).isEmpty)
        }
    }

    @Test("A message changed in place outside the Drafts folder keeps its stored headers",
          arguments: [inbox, archive, sent])
    func messageOutsideDraftsKeepsItsHeaders(folder path: String) async throws {
        try await Self.withWorld(seeds: [Self.seed("m-1", in: path)]) { w in
            try w.insertRow("m-1", in: path)
            try await w.baselineAll()
            try await w.read()
            #expect(try w.cursor(path)?.phase == .tracking, "precondition: the folder tracks")

            w.server.editFromOtherClient(
                providerMessageId: "m-1", subject: "Changed", to: [Mailbox(name: "Other", address: "other@example.com")])
            w.server.setFlagFromOtherClient(providerMessageId: "m-1", isFlagged: true)
            try await w.read()

            let row = try #require(try w.row("m-1", in: path))
            #expect(row.isFlagged, "precondition: the change round reached the message")
            #expect(row.subject == "Held m-1", "a received or sent message's subject changed")
            #expect(row.to == "recipient@example.com", "a received or sent message's recipients changed")
        }
    }
}
