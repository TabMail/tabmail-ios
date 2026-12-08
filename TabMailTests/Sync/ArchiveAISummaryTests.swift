/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// How a provider's reader reports an email archived on another client (a server-side move):
/// the inbox copy is removed and the archive folder gets a copy with the same RFC Message-ID.
/// IMAP gives the archive copy a new UID; Outlook a new Graph id; Gmail keeps its message id
/// (the INBOX label goes, the message joins All Mail). The generic change apply handles all
/// three the same way, so the archive folder here is the fixture's Archive for every shape.
struct ServerArchiveShape: Sendable, CustomTestStringConvertible {
    let provider: String
    let archiveMessageId: String

    var testDescription: String { provider }
}

let serverArchiveShapes: [ServerArchiveShape] = [
    ServerArchiveShape(provider: "IMAP: new UID in the archive folder", archiveMessageId: "sa-1-uid-archive"),
    ServerArchiveShape(provider: "Gmail: same message id, INBOX label removed", archiveMessageId: "sa-1"),
    ServerArchiveShape(provider: "Outlook: new Graph id in the Archive folder", archiveMessageId: "sa-1-graph-archive"),
]

/// An email's AI results follow it across the folders of its account (ADR-IOS-114 decision 5,
/// amendment 2026-12-08, #1832): a row made in another folder than the one its result was made
/// in (an archive on another client, a reset) takes the account's entry for its Message-ID, a
/// shown chat restores it before asking the model, and nothing crosses accounts. Driven through
/// the public change pass (`SyncEngine.performDeltaSync`) with a scripted reader, as
/// `ChangeApplyTests` does.
///
/// `.serialized, .processGlobalState`: `ChangeApplyTests.withWorld` swaps `AppDatabase.shared`.
@Suite("AI results follow the email across folders", .serialized, .processGlobalState)
struct ArchiveAISummaryTests {

    static let inboxMessageId = "sa-1"
    static let rfc = "sa-1-archive@example.com"
    static let blurb = "Quarterly report attached"
    static let textMessage = "They sent the quarterly report and asked for comments by Friday."
    static let otherAccountId = "other-account"

    static func info(_ id: String) -> MessageHeaderInfo {
        var info = MessageHeaderInfo(
            messageId: id, rfc822MessageId: rfc, inReplyTo: nil,
            references: [], threadId: nil, subject: "Quarterly report", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
            date: Date().addingTimeInterval(-2 * 86_400), snippet: "report",
            isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil)
        info.userLabelIds = []
        info.userLabelIdsAreAuthoritative = true
        return info
    }

    /// The inbox email with the summary and action the AI wrote for it: on the row and, written
    /// through, in the AI cache under the inbox key (`ActiveAIQueue.executeSummaryJob`).
    static func summarizedInboxEmail(_ w: ChangeApplyTests.World, action: ActionTag? = nil) async throws {
        let inboxId = w.inboxId
        let accountId = w.accountId
        var header = MessageHeader(
            messageId: inboxMessageId, subject: "Quarterly report", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com",
            date: Date().addingTimeInterval(-2 * 86_400), snippet: "report",
            folderId: inboxId, accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc
        header.headerComplete = true
        header.summaryBlurb = blurb
        header.summaryTextMessage = textMessage
        if let action { header.setActionTag(action) }
        let toInsert = header
        try await w.pool.write { db in
            try toInsert.insert(db)
            try MessageAICache.writeThrough(
                accountId: accountId, folderPath: "INBOX", rfc822MessageId: rfc,
                summaryBlurb: blurb, summaryTextMessage: textMessage, actionTag: action, db: db)
        }
    }

    /// One change pass in which the reader reports the server-side archive.
    static func serverArchive(_ w: ChangeApplyTests.World, _ shape: ServerArchiveShape) async throws {
        let inboxId = w.inboxId
        let archiveId = w.archiveId
        let archiveMessageId = shape.archiveMessageId
        await w.script([{ _, request in
            ChangeApplyTests.tracked(
                request,
                records: [archiveId: [ChangeRecord(header: Self.info(archiveMessageId))]],
                removals: [inboxId: [Self.inboxMessageId]])
        }])
        try await w.pass()
    }

    /// Every AI cache entry made older than the purge's grace, then one purge run.
    static func purgePastTheGrace(_ w: ChangeApplyTests.World) async throws {
        let expired = Date().addingTimeInterval(-Double(SyncConfig.aiCacheOrphanGraceDays + 1) * 86_400)
        try await w.pool.write { db in
            for var entry in try MessageAICache.fetchAll(db) {
                entry.updatedAt = expired
                try entry.update(db)
            }
        }
        await SyncEngine.runPurgeOrphanedAICache(
            dbPool: PrioritizedDatabase(pool: w.pool, priority: .background), checkpointWAL: {})
    }

    static func entry(_ w: ChangeApplyTests.World, accountId: String, folderPath: String) async throws -> MessageAICache? {
        let key = try #require(MessageAICache.cacheKey(accountId: accountId, folderPath: folderPath, rfc822MessageId: rfc))
        return try await w.pool.read { db in try MessageAICache.fetchOne(db, key: key) }
    }

    // MARK: - An archive done on another client

    @Test("An email archived on another client keeps its chat text summary on its archive copy",
          arguments: serverArchiveShapes)
    func serverArchiveKeepsTheChatSummary(_ shape: ServerArchiveShape) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.summarizedInboxEmail(w)
            try await Self.serverArchive(w, shape)
            let inboxCopy = try w.row(Self.inboxMessageId, in: w.inboxId)
            #expect(inboxCopy == nil, "the inbox copy is gone")
            let archived = try #require(try w.row(shape.archiveMessageId, in: w.archiveId), "the archive copy arrived")
            #expect(archived.summaryBlurb == Self.blurb, "\(shape.testDescription)")
            #expect(archived.summaryTextMessage == Self.textMessage, "\(shape.testDescription)")
            #expect(ActiveAIQueue.summaryDone(archived, forChat: true), "the chat view shows the summary, not Summarizing")
            let copy = try await Self.entry(w, accountId: w.accountId, folderPath: "Archive")
            #expect(copy?.summaryTextMessage == Self.textMessage, "the entry is copied under the archive copy's key")
            let source = try await Self.entry(w, accountId: w.accountId, folderPath: "INBOX")
            #expect(source?.summaryTextMessage == Self.textMessage, "the entry it came from is copied, not changed")
        }
    }

    @Test("After the purge's grace, an archived email's chat text summary is still found for its archive copy",
          arguments: serverArchiveShapes)
    func summarySurvivesThePurgeForTheArchiveCopy(_ shape: ServerArchiveShape) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.summarizedInboxEmail(w)
            try await Self.serverArchive(w, shape)
            try await Self.purgePastTheGrace(w)
            // The archive copy read again (a later re-creation of its row: a UIDVALIDITY reset,
            // a data reset, a reload) takes what the cache holds for it.
            let accountId = w.accountId
            let restored = try await w.pool.write { db -> MessageHeader in
                var header = try #require(try MessageHeader
                    .filter(Column("messageId") == shape.archiveMessageId && Column("folderPath") == "Archive")
                    .fetchOne(db))
                header.summaryBlurb = nil
                header.summaryTextMessage = nil
                try MessageAICache.restoreIfCached(into: &header, accountId: accountId, folderPath: "Archive", db: db)
                return header
            }
            #expect(restored.summaryTextMessage == Self.textMessage, "\(shape.testDescription)")
        }
    }

    @Test("The purge keeps the inbox-keyed entry while the archive copy is on the device",
          arguments: serverArchiveShapes)
    func purgeKeepsTheInboxEntryWhileTheArchiveCopyExists(_ shape: ServerArchiveShape) async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.summarizedInboxEmail(w)
            try await Self.serverArchive(w, shape)
            try await Self.purgePastTheGrace(w)
            let entry = try await Self.entry(w, accountId: w.accountId, folderPath: "INBOX")
            #expect(entry?.summaryTextMessage == Self.textMessage)
        }
    }

    // MARK: - Scope

    @Test("Another account's entry for the same Message-ID is never taken")
    func anotherAccountsEntryIsNeverTaken() async throws {
        try await ChangeApplyTests.withWorld { w in
            let otherKey = try #require(MessageAICache.cacheKey(
                accountId: Self.otherAccountId, folderPath: "INBOX", rfc822MessageId: Self.rfc))
            try await w.pool.write { db in
                var other = MessageAICache(key: otherKey, rfc822MessageId: Self.rfc)
                other.summaryBlurb = "Another account's summary"
                other.summaryTextMessage = "Made with another account's inputs."
                try other.insert(db)
            }
            try await Self.serverArchive(w, serverArchiveShapes[0])
            let archived = try #require(try w.row(serverArchiveShapes[0].archiveMessageId, in: w.archiveId))
            #expect(archived.summaryBlurb == nil && archived.summaryTextMessage == nil)
            let accountId = w.accountId
            let ownEntries = try await w.pool.read { db in
                try MessageAICache.filter(Column("key").like("\(accountId):%")).fetchCount(db)
            }
            #expect(ownEntries == 0, "nothing is copied into this account")
        }
    }

    @Test("A row outside the Inbox takes no action from another folder's entry; an Inbox row does")
    func actionStaysInboxScoped() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.summarizedInboxEmail(w, action: .reply)
            try await Self.serverArchive(w, serverArchiveShapes[0])
            let archived = try #require(try w.row(serverArchiveShapes[0].archiveMessageId, in: w.archiveId))
            #expect(archived.summaryTextMessage == Self.textMessage)
            #expect(archived.actionTag == nil, "an archived email shows no action")
            let copy = try await Self.entry(w, accountId: w.accountId, folderPath: "Archive")
            #expect(copy != nil && copy?.actionTag == nil, "the archive key's copy keeps no action")
            let source = try await Self.entry(w, accountId: w.accountId, folderPath: "INBOX")
            #expect(source?.actionTag == .reply, "the inbox entry keeps its action")

            // The email moved back to the Inbox on another client: a new Inbox row takes the
            // action from the archive-keyed entry's source again.
            let accountId = w.accountId
            let back = try await w.pool.write { db -> MessageHeader in
                try db.execute(sql: "DELETE FROM messageAICache WHERE key = ?",
                               arguments: [MessageAICache.cacheKey(accountId: accountId, folderPath: "INBOX", rfc822MessageId: Self.rfc)])
                try MessageAICache.writeThrough(
                    accountId: accountId, folderPath: "Archive", rfc822MessageId: Self.rfc,
                    actionTag: .reply, db: db)
                var header = MessageHeader(
                    messageId: "sa-1-back", subject: "Quarterly report", from: "Sender",
                    fromAddress: "sender@example.com", to: "recipient@example.com",
                    date: Date(), snippet: "report",
                    folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true)
                header.rfc822MessageId = Self.rfc
                try MessageAICache.restoreIfCached(into: &header, accountId: accountId, folderPath: "INBOX", db: db)
                return header
            }
            #expect(back.actionTag == .reply, "an Inbox row takes the action from another folder's entry")
        }
    }

    @Test("The newest of the account's entries for the Message-ID is taken")
    func newestEntryWins() async throws {
        try await ChangeApplyTests.withWorld { w in
            let accountId = w.accountId
            let restored = try await w.pool.write { db -> MessageHeader in
                for (folder, text, age) in [("Sent", "older", 3_600.0), ("Trash", "newer", 60.0), ("INBOX", "oldest", 7_200.0)] {
                    var entry = MessageAICache(
                        key: MessageAICache.cacheKey(accountId: accountId, folderPath: folder, rfc822MessageId: Self.rfc)!,
                        rfc822MessageId: Self.rfc)
                    entry.summaryBlurb = text
                    entry.summaryTextMessage = text
                    entry.updatedAt = Date().addingTimeInterval(-age)
                    try entry.insert(db)
                }
                var header = MessageHeader(
                    messageId: "nw-1", subject: "s", from: "Sender", fromAddress: "sender@example.com",
                    to: "recipient@example.com", date: Date(), snippet: "",
                    folderId: "\(accountId):Archive", accountId: accountId, folderPath: "Archive", isInInbox: false)
                header.rfc822MessageId = Self.rfc
                try MessageAICache.restoreIfCached(into: &header, accountId: accountId, folderPath: "Archive", db: db)
                return header
            }
            #expect(restored.summaryTextMessage == "newer")
        }
    }

    @Test("A row's own entry wins over a newer entry of another folder, and is left as it was")
    func ownEntryWinsOverAnotherFolders() async throws {
        try await ChangeApplyTests.withWorld { w in
            let accountId = w.accountId
            try await w.pool.write { db in
                var own = MessageAICache(
                    key: MessageAICache.cacheKey(accountId: accountId, folderPath: "INBOX", rfc822MessageId: Self.rfc)!,
                    rfc822MessageId: Self.rfc)
                own.summaryBlurb = "own summary"
                own.summaryTextMessage = "own text"
                own.actionTag = .reply
                own.updatedAt = Date().addingTimeInterval(-3_600)
                try own.insert(db)
                var other = MessageAICache(
                    key: MessageAICache.cacheKey(accountId: accountId, folderPath: "Archive", rfc822MessageId: Self.rfc)!,
                    rfc822MessageId: Self.rfc)
                other.summaryBlurb = "archive copy"
                other.summaryTextMessage = "archive text"
                other.updatedAt = Date()
                try other.insert(db)
            }
            // The email arrives in the Inbox again (moved back on another client).
            let inboxId = w.inboxId
            await w.script([{ _, request in
                ChangeApplyTests.tracked(request, records: [inboxId: [ChangeRecord(header: Self.info("sa-back"))]])
            }])
            try await w.pass()
            let row = try #require(try w.row("sa-back", in: w.inboxId))
            #expect(row.summaryBlurb == "own summary" && row.summaryTextMessage == "own text")
            #expect(row.actionTag == .reply, "the Inbox row keeps its own stored action")
            let own = try await Self.entry(w, accountId: accountId, folderPath: "INBOX")
            #expect(own?.summaryBlurb == "own summary" && own?.actionTag == .reply, "the own entry is not overwritten")
        }
    }

    @Test("The account lookup seeks its index even under statistics that make a scan look cheaper")
    func accountLookupSeeksUnderAdverseStatistics() async throws {
        try await ChangeApplyTests.withWorld { w in
            let accountId = w.accountId
            try await w.pool.write { db in
                // Statistics taken while the cache held one entry, then the cache grew: the
                // planner then judges a scan cheaper than the index (ADR-IOS-029).
                var first = MessageAICache(key: "\(accountId):INBOX:first@example.com", rfc822MessageId: "first@example.com")
                first.summaryBlurb = "s"
                try first.insert(db)
                try db.execute(sql: "ANALYZE")
                for i in 0..<200 {
                    var entry = MessageAICache(key: "\(accountId):INBOX:m\(i)@example.com", rfc822MessageId: "m\(i)@example.com")
                    entry.summaryBlurb = "s"
                    try entry.insert(db)
                }
            }
            func plan(_ sql: String) async throws -> String {
                try await w.pool.read { db in
                    try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: ["m1@example.com", accountId, accountId])
                        .map { $0["detail"] as String }
                        .joined(separator: " | ")
                }
            }
            let unhinted = MessageAICache.accountEntriesSQL
                .replacingOccurrences(of: " INDEXED BY messageAICache_rfc822MessageId", with: "")
            #expect(unhinted != MessageAICache.accountEntriesSQL, "the statement names its index")
            let control = try await plan(unhinted)
            #expect(control.contains("SCAN messageAICache"), "these statistics make the unhinted statement scan: \(control)")
            let production = try await plan(MessageAICache.accountEntriesSQL)
            #expect(production.contains("USING INDEX messageAICache_rfc822MessageId (rfc822MessageId=?)"), "\(production)")
            #expect(!production.contains("SCAN messageAICache"), "\(production)")
        }
    }

    // MARK: - A shown chat restores before it asks the model

    @Test("A shown chat restores an archived member's summary from the cache instead of asking for one")
    func shownChatRestoresBeforeAsking() async throws {
        try await ChangeApplyTests.withWorld { w in
            try w.insertRow("ch-1", in: w.archiveId, path: "Archive")
            let accountId = w.accountId
            let archiveId = w.archiveId
            let member = try await w.pool.write { db -> MessageHeader in
                var row = try #require(try MessageHeader
                    .filter(Column("messageId") == "ch-1" && Column("folderId") == archiveId).fetchOne(db))
                row.rfc822MessageId = Self.rfc
                row.bodyComplete = true
                try row.update(db)
                try MessageAICache.writeThrough(
                    accountId: accountId, folderPath: "INBOX", rfc822MessageId: Self.rfc,
                    summaryBlurb: Self.blurb, summaryTextMessage: Self.textMessage, db: db)
                return row
            }
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let bodies = BodyRequests()
            await queue.enqueueChatSummaries([member], requestBodies: { await bodies.add($0) })

            let stored = try #require(try w.row("ch-1", in: w.archiveId))
            #expect(stored.summaryTextMessage == Self.textMessage, "the chat shows the email's summary")
            let jobs = await queue.queuedJobsForTesting.filter { $0.headerId == member.id && $0.jobType == .summary }
            #expect(jobs.isEmpty, "no model call for a summary the cache holds (the member has its body, so without the restore it would get a job)")
            let requested = await bodies.ids
            #expect(requested.isEmpty, "no body fetch for a summary the cache holds")
        }
    }

    /// An email new in a folder (`id`, in Archive, with its body) whose summary and text message
    /// the AI made under its Inbox key: the shape of an email a server rule or another client
    /// moved before the chat opened it (#1838).
    static func movedMemberWithInboxEntry(_ w: ChangeApplyTests.World, _ id: String) async throws -> MessageHeader {
        try w.insertRow(id, in: w.archiveId, path: "Archive")
        let accountId = w.accountId
        let archiveId = w.archiveId
        return try await w.pool.write { db -> MessageHeader in
            var row = try #require(try MessageHeader
                .filter(Column("messageId") == id && Column("folderId") == archiveId).fetchOne(db))
            row.rfc822MessageId = Self.rfc
            row.bodyComplete = true
            try row.update(db)
            try MessageAICache.writeThrough(
                accountId: accountId, folderPath: "INBOX", rfc822MessageId: Self.rfc,
                summaryBlurb: Self.blurb, summaryTextMessage: Self.textMessage, db: db)
            return row
        }
    }

    /// The ids of every `.messageDataDidChange` posted while it lives.
    final class DataChangeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var posted: [String] = []
        private var token: NSObjectProtocol?

        init() {
            token = NotificationCenter.default.addObserver(forName: .messageDataDidChange, object: nil, queue: nil) { [weak self] note in
                guard let self, let id = note.object as? String else { return }
                self.lock.withLock { self.posted.append(id) }
            }
        }

        var ids: [String] { lock.withLock { posted } }

        deinit { token.map(NotificationCenter.default.removeObserver) }
    }

    @Test("A summary a shown chat restores from the cache is announced to the open views (#1838)")
    func restoredSummaryIsAnnounced() async throws {
        try await ChangeApplyTests.withWorld { w in
            let member = try await Self.movedMemberWithInboxEntry(w, "ch-3")
            // A second member with no entry in its account: the restore does not change it.
            try w.insertRow("ch-3-uncached", in: w.archiveId, path: "Archive")
            let uncached = try #require(try w.row("ch-3-uncached", in: w.archiveId))
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let changes = DataChangeRecorder()
            await queue.enqueueChatSummaries([member, uncached], requestBodies: { _ in })

            #expect(changes.ids.filter { $0 == member.id }.count == 1, "the restore posts the row's change once, as every AI write does")
            #expect(!changes.ids.contains(uncached.id), "a member the restore did not change is not announced")
            let jobs = await queue.queuedJobsForTesting.filter { $0.headerId == member.id }
            #expect(jobs.isEmpty, "no model call for a summary the cache holds")
        }
    }

    @Test("An email open in the chat shows the summary its open restored, without a reopen (#1838)")
    func openChatShowsRestoredSummary() async throws {
        try await ChangeApplyTests.withWorld { w in
            let member = try await Self.movedMemberWithInboxEntry(w, "ch-4")
            let shown = try await Self.openThenRestore(member, pool: w.pool)
            #expect(shown.before == nil, "the open read the row before the restore")
            #expect(shown.after.textMessage == Self.textMessage, "the open chat's bubble gets the restored text message")
            #expect(shown.after.blurb == Self.blurb)
        }
    }

    /// Opens `member` as the chat's view model does (its row read before any restore, listening
    /// for row changes), then lets a shown chat's ask restore its summary, and returns the text
    /// message the open view model showed before and what it shows after (waiting up to 3 s).
    @MainActor
    static func openThenRestore(
        _ member: MessageHeader, pool: DatabasePool
    ) async throws -> (before: String?, after: (textMessage: String?, blurb: String?)) {
        let vm = MessageDetailViewModel(
            messageId: member.id, dbPool: pool, fetchBodyOverride: { _ in },
            observeNotifications: true, expectedRfc822MessageId: Self.rfc)
        vm._testSeedMessage(member)
        let before = vm.message?.summaryTextMessage

        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        await queue.enqueueChatSummaries([member], requestBodies: { _ in })

        let deadline = Date().addingTimeInterval(3)
        while vm.message?.summaryTextMessage != Self.textMessage && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return (before, (vm.message?.summaryTextMessage, vm.message?.summaryBlurb))
    }

    @Test("A shown chat still asks for a member whose email has no entry in its account")
    func shownChatAsksWhenNothingIsCached() async throws {
        try await ChangeApplyTests.withWorld { w in
            try w.insertRow("ch-2", in: w.archiveId, path: "Archive")
            let member = try #require(try w.row("ch-2", in: w.archiveId))
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let bodies = BodyRequests()
            let changes = DataChangeRecorder()
            await queue.enqueueChatSummaries([member], requestBodies: { await bodies.add($0) })
            let requested = await bodies.ids
            #expect(requested == [member.id], "the member without a body goes to the body queue")
            let stored = try w.row("ch-2", in: w.archiveId)
            #expect(stored?.summaryBlurb == nil)
            #expect(!changes.ids.contains(member.id), "a row the restore did not change is not announced")
        }
    }

    /// Collects what `enqueueChatSummaries` sends to the body queue.
    private actor BodyRequests {
        var ids: [String] = []
        func add(_ headers: [MessageHeader]) { ids.append(contentsOf: headers.map(\.id)) }
    }

    // MARK: - Entries without a text message (older peers)

    @Test("An archived email whose summary has no text message is asked for again by the shown chat")
    func oldShapeSummaryOnAnArchivedEmailIsAskedForAgain() async throws {
        try await ChangeApplyTests.withWorld { w in
            try w.insertRow("old-1", in: w.archiveId, path: "Archive")
            let archiveId = w.archiveId
            let asked = try await w.pool.write { db -> (done: Bool, allowed: Bool) in
                var row = try #require(try MessageHeader
                    .filter(Column("messageId") == "old-1" && Column("folderId") == archiveId).fetchOne(db))
                row.summaryBlurb = Self.blurb
                row.summaryTextMessage = nil
                try row.update(db)
                return (ActiveAIQueue.summaryDone(row, forChat: true), try ActiveAIQueue.chatSummaryAllowed(row, db: db))
            }
            #expect(!asked.done, "a summary without a text message is not done for the chat")
            #expect(asked.allowed, "an archived email may get a chat summary")
        }
    }

    @Test("An entry without a text message never replaces a stored chat summary")
    func oldShapeEntryNeverReplacesAStoredSummary() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.summarizedInboxEmail(w)
            let accountId = w.accountId
            let inboxId = w.inboxId
            let row = try await w.pool.write { db -> MessageHeader in
                let key = try #require(MessageAICache.cacheKey(
                    accountId: accountId, folderPath: "INBOX", rfc822MessageId: Self.rfc))
                var entry = try #require(try MessageAICache.fetchOne(db, key: key))
                entry.summaryBlurb = "older blurb"
                entry.summaryTextMessage = nil
                try entry.update(db)
                var header = try #require(try MessageHeader
                    .filter(Column("messageId") == Self.inboxMessageId && Column("folderId") == inboxId).fetchOne(db))
                try MessageAICache.restoreIfCached(into: &header, accountId: accountId, folderPath: "INBOX", db: db)
                return header
            }
            #expect(row.summaryBlurb == Self.blurb && row.summaryTextMessage == Self.textMessage)
        }
    }
}
