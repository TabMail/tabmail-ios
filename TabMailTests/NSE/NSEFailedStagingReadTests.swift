/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// INVARIANT: an email a notification brought stays known to the app until it is stored, also when a
/// later merge cannot read the staging file (#1147); and an action the app does not know, in the
/// staging file, counts as none: the emails around it stay readable, and the app's own AI fills it (#1159).
///
/// The merges, the staging file, the databases, the chat's load, the whole-chat Archive and the write
/// queue are the app's own. Chosen by the test: the moment iOS suspends the databases, and the failing
/// read (the staging file's table is away, so SQLite refuses the statement).
///
/// `.serialized` / `.processGlobalState`: swaps `AppDatabase.shared`, uses the staged rows and the
/// `AccountManager.shared` queue, and posts the process-wide suspend and resume.
@Suite("A staging read that fails, and a staged action the app does not know", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
@MainActor
struct NSEFailedStagingReadTests {
    private nonisolated static let accountId = "acc1"
    private nonisolated static let firstRfc = "<first@example.com>"

    private struct TimedOut: Error { let what: String }

    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut(what: what)
    }

    private struct Env {
        let dir: URL
        let pool: DatabasePool
        let previous: AppDatabase?
        let path: String
        let staging: DatabaseQueue
        let inbox: Folder
    }

    private func makeEnv() throws -> Env {
        clean()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("failed-staging-read-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.journalMode = .wal
        config.foreignKeysEnabled = true
        config.observesSuspensionNotifications = true  // as the app's own database
        let pool = try DatabasePool(path: dir.appendingPathComponent("tabmail.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        let inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId)
        try pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: "user@example.com", displayName: "Test", provider: .gmail)
            account.id = Self.accountId
            try account.insert(db)
            try inbox.insert(db)
            try Folder(name: "Archive", path: "Archive", role: .archive, accountId: Self.accountId).insert(db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        return Env(dir: dir, pool: pool, previous: previous, path: path, staging: try DatabaseQueue(path: path), inbox: inbox)
    }

    private func finish(_ env: Env) {
        clean()
        InstalledTestDatabaseLifetime.finish(previous: env.previous, pool: env.pool, queues: [env.staging], directory: env.dir)
    }

    private func clean() {
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        NSEDataBridge.latestStagedBodies.withLock { $0 = [:] }
        let overlay = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(overlay.keys))
        UndoService.shared.dismissAll()
    }

    /// The chat's first email, already on the iPhone.
    private func storeFirst(_ env: Env) async throws -> MessageHeader {
        var row = MessageHeader(
            messageId: "first", subject: "Lunch", from: "Sender", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date().addingTimeInterval(-600), snippet: "body",
            folderId: env.inbox.id, accountId: Self.accountId, folderPath: "INBOX", isInInbox: true)
        row.rfc822MessageId = Self.firstRfc
        row.headerComplete = true
        let stored = row
        try await env.pool.write { try stored.insert($0) }
        return stored
    }

    /// The answer to it, as the notification extension leaves it in the staging file.
    private func stageAnswer(_ env: Env, action: String? = nil) async throws -> String {
        try await stage(in: env.staging, messageId: "answer", rfc: "<answer@example.com>", action: action)
    }

    /// Stages one finished email in the staging file and returns the id of the row it becomes.
    private func stage(in staging: DatabaseQueue, messageId: String, rfc: String, action: String?) async throws -> String {
        let now = Date().timeIntervalSince1970
        try await staging.write { db in
            try db.execute(sql: """
                INSERT INTO nse_processed_message
                    (id, accountId, accountEmail, provider, messageId, rfc822MessageId, folderPath, subject,
                     senderName, senderEmail, snippet, date, processedAt, htmlContent, textContent, hasUnresolvedCIDs,
                     inReplyTo, referencesJSON, summaryBlurb, summaryTodos, actionTag, aiCompleted, notified, populated)
                VALUES (?, 'acc1', 'user@example.com', 'gmail', ?, ?, 'INBOX',
                        'Re: Lunch', 'Sender', 'sender@example.com', '', ?, ?, '<p>At noon.</p>', 'At noon.', 0,
                        ?, ?, 'A note', '', ?, 1, 1, 1)
                """, arguments: ["acc1:\(messageId)", messageId, rfc, now, now,
                                 Self.firstRfc, MessageHeader.encodeReferences([Self.firstRfc]), action])
        }
        return MessageIdentity.headerId(accountId: Self.accountId, folderPath: "INBOX", messageId: messageId)
    }

    private func staged() -> [String] { NSEDataBridge.latestStagedRows.withLock { $0.map(\.headerId) } }
    private func stagedBodies() -> [String] { NSEDataBridge.latestStagedBodies.withLock { Array($0.keys) } }

    private func stored(_ env: Env, _ id: String) async throws -> MessageHeader? {
        try await env.pool.read { try MessageHeader.fetchOne($0, key: id) }
    }

    /// The merge a push starts just as iOS suspends the app: it reads the staging file and shows the
    /// email, and iOS refuses the write that stores it.
    private func mergeWhileSuspended(_ env: Env) async {
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
    }

    private func openChat(_ env: Env, on id: String, with other: String) async throws -> MessageDetailViewModel {
        let page = MessageDetailViewModel(messageId: id, dbPool: env.pool, fetchBodyOverride: { _ in })
        page.reloadThread()
        try await waitUntil("the chat to load") {
            page.hasLoadedThread && page.displayTurnIsIdleForTesting && page.threadMessages.contains { $0.id == other }
        }
        return page
    }

    @Test("Archive on a whole chat takes the email a notification opened, also after a merge that could not read the staging file")
    func archiveTakesTheOpenedEmail() async throws {
        let env = try makeEnv()
        defer { finish(env) }
        let first = try await storeFirst(env)
        let answer = try await stageAnswer(env)
        await mergeWhileSuspended(env)
        #expect(staged() == [answer], "control: the first merge shows the email")
        #expect(try await stored(env, answer) == nil, "control: the first merge could not store it")

        let page = try await openChat(env, on: answer, with: first.id)
        #expect(Set(page.chatRows.map(\.id)) == [first.id, answer], "control: the chat shows both emails")

        try await env.staging.write { try $0.execute(sql: "ALTER TABLE nse_processed_message RENAME TO away") }
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)
        try await env.staging.write { try $0.execute(sql: "ALTER TABLE away RENAME TO nse_processed_message") }
        #expect(staged() == [answer], "the email left the staged rows, and it is stored nowhere")
        #expect(stagedBodies() == [answer], "its text left with it")

        // The action's queued part starts with a merge (`ensureDurable`), whose file the test has to name.
        let (queueMayRun, runQueue) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var turns = queueMayRun.makeAsyncIterator()
            _ = await turns.next()
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)
        }
        let taken = page.archiveChat(page.chatRows)
        runQueue.finish()
        #expect(taken == [first.id, answer], "Archive took \(taken.sorted())")
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(try await stored(env, first.id)?.folderPath == "Archive", "control: the first email is archived")
        #expect(try await stored(env, answer)?.folderPath == "Archive", "the opened email stayed in the Inbox")
    }

    @Test("A merge that cannot read the staged emails lets the first screen show before the rest of its work, as any merge does")
    func failedReadReleasesTheFirstScreen() async throws {
        let env = try makeEnv()
        defer { finish(env) }
        let first = try await storeFirst(env)
        // An email removed on another device: the merge takes it out late, so it shows where the merge stands.
        try await env.staging.write { db in
            try db.execute(
                sql: "INSERT INTO nse_inbox_removal (id, accountId, messageId, timestamp) VALUES ('removal', ?, ?, ?)",
                arguments: [Self.accountId, first.messageId, Date().timeIntervalSince1970])
            try db.execute(sql: "ALTER TABLE nse_processed_message RENAME TO away")
        }
        let pool = env.pool
        let storedWhenReleased = Mutex<[Bool]>([])
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path, onSnapshotPublished: {
            let isStored = (try? pool.read { try MessageHeader.fetchOne($0, key: first.id) != nil }) ?? false
            storedWhenReleased.withLock { $0.append(isStored) }
        })
        #expect(storedWhenReleased.withLock { $0 } == [true], "released once, before the merge's later work")
        #expect(try await stored(env, first.id) == nil, "control: the merge went on and took the removed email out")
    }

    @Test("A merge that reads an empty staging file clears the staged emails")
    func emptyReadClears() async throws {
        let env = try makeEnv()
        defer { finish(env) }
        let answer = try await stageAnswer(env)
        await mergeWhileSuspended(env)
        #expect(staged() == [answer], "control: the first merge shows the email")
        #expect(stagedBodies() == [answer], "control: and its text")
        try await env.staging.write { try $0.execute(sql: "DELETE FROM nse_processed_message") }
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)
        #expect(staged().isEmpty)
        #expect(stagedBodies().isEmpty)
    }

    /// A staged word and the action it is: every one the app knows, its oldest spelling, and one it does not know.
    private nonisolated static let words: [(String, ActionTag?)] = [
        ("reply", .reply), ("none", ActionTag.none), ("archive", .archive), ("delete", .delete),
        ("tm_archive", .archive), ("snooze", nil),
    ]

    @Test("A staged action the app knows arrives as it is; one it does not know counts as none, and the Inbox and a whole-chat Archive work",
          arguments: words)
    func stagedAction(action: String, known: ActionTag?) async throws {
        let env = try makeEnv()
        defer { finish(env) }
        let first = try await storeFirst(env)
        let answer = try await stageAnswer(env, action: action)
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)

        // Read column by column: a whole row with a tag the app does not know cannot be read as one.
        let column: @Sendable (Database, String) throws -> String? = { db, name in
            try String.fetchOne(db, sql: "SELECT CAST(\(name) AS TEXT) FROM messageHeader WHERE id = ?", arguments: [answer])
        }
        let row = try await env.pool.read { db in
            (id: try column(db, "id"), tag: try column(db, "actionTag"),
             summary: try column(db, "summaryBlurb"), notified: try column(db, "notified"))
        }
        #expect(row.id == answer, "control: the email is stored")
        #expect(row.tag == known?.rawValue)
        #expect(row.summary == "A note")
        #expect(row.notified == "1")
        let queued = try await env.pool.read { try PendingOperation.filter(Column("type") == "setTag").fetchAll($0).map(\.tagValue) }
        // "none" is never queued.
        let expectedQueue = known.flatMap { $0 == ActionTag.none ? nil : [$0.rawValue] } ?? []
        #expect(queued == expectedQueue, "tag queued for the server: \(queued)")
        let cached = try await env.pool.read { try String.fetchAll($0, sql: "SELECT actionTag FROM messageAICache WHERE actionTag IS NOT NULL") }
        #expect(cached == (known.map { [$0.rawValue] } ?? []), "tag in the AI cache: \(cached)")

        let query = InboxListQuery(displayedFolderIds: [env.inbox.id], filterUnread: false, filterLabelIds: [],
                                   mode: .normal, targetCount: 50, before: nil)
        let list = try #require(await InboxListReader.fetch(folders: [env.inbox], query: query))
        #expect(Set(list.map(\.id)) == [first.id, answer], "the Inbox shows \(list.count) of 2 emails")
        let answerRow = try #require(AccountManager.stagedHeadersForAction(ids: [answer])[answer], "control: the email is still staged")
        let page = MessageDetailViewModel(messageId: first.id, dbPool: env.pool, fetchBodyOverride: { _ in })
        page._testSeedMessage(first)
        let taken = page.archiveChat([first, answerRow])
        #expect(taken == [first.id, answer], "Archive took \(taken.count) of 2 emails")
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    @Test("The app's own AI fills in the action of an email whose staged one it does not know")
    func ownAIFillsTheAction() async throws {
        clean()
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: false)
        let fixture = try AITextMessageCallerTests.Fixture(messageId: "plans", provider: .gmail)
        let backend = AITextMessageCallerTests.Backend()
        defer { clean(); backend.close(); fixture.close() }
        let path = fixture.dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try DatabaseQueue(path: path)
        let id = try await stage(in: staging, messageId: "plans", rfc: AITextMessageCallerTests.Fixture.rfc, action: "snooze")
        #expect(id == fixture.header.id, "control: the staged email is the stored one")
        // The reply is there: only the missing action is left for the app's AI.
        try await fixture.pool.write { try $0.execute(sql: "UPDATE messageHeader SET cachedReply = 'Sure.' WHERE id = ?", arguments: [id]) }
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)
        try staging.close()

        let merged = try #require(try fixture.row())
        #expect(merged.actionTag == nil)
        #expect(merged.summaryBlurb == "A note")
        let waiting = try await fixture.pool.read { try ActiveAIQueue.recoveryCandidateHeaderIdsForTesting(db: $0) }
        #expect(waiting == [id], "the app's AI picks the email up")

        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        _ = await queue.executeJobForTesting(
            ActiveAIQueue.AIJob(headerId: id, accountId: Self.accountId, jobType: .action),
            message: merged, plainText: "Can you send the budget?", account: fixture.account,
            target: fixture.target, aiService: backend.service)
        #expect(try fixture.row()?.actionTag == .reply)
        let cached = try fixture.cache()
        #expect(cached?.actionTag == .reply)
        #expect(cached?.summaryBlurb == "A note")
    }
}
