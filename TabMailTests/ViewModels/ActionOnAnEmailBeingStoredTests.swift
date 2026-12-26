/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// INVARIANT: an action on an email that just arrived by push is carried out, also when the email is
/// stored while the action looks it up (#2227, #1149); and an email a mailbox reset throws out during
/// that lookup is not acted on, nor is the other email the reset stores under its number.
///
/// The merges, the reset, the mail server's side and the gestures are the app's own; only the moment
/// is chosen, by holding two database statements.
///
/// `.serialized` / `.processGlobalState`: swaps `AppDatabase.shared` and uses the staged list and the
/// `AccountManager.shared` queue.
@Suite("An action on a just pushed email while it is being stored", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
@MainActor
struct ActionOnAnEmailBeingStoredTests {

    /// Holds a write at its first matching statement until the action has looked, and the action's
    /// lookup at the end of its read until the test lets it go on.
    private final class Moment: @unchecked Sendable {
        private let lock = NSLock()
        private var headerId: String?
        private var heldWrite: (@Sendable (String) -> Bool)?
        private var writing = false
        private var armed = false
        private var looked = false
        private let mayWrite = DispatchSemaphore(value: 0)
        private let mayGoOn = DispatchSemaphore(value: 0)

        var isWriting: Bool { lock.withLock { writing } }
        var hasLooked: Bool { lock.withLock { looked } }

        /// Holds the write whose statement `matches`.
        func holdWrite(for id: String, where matches: @escaping @Sendable (String) -> Bool) {
            lock.withLock { headerId = id; heldWrite = matches }
        }
        /// Holds no write, only the lookup.
        func watch(_ id: String) { lock.withLock { headerId = id } }
        /// From here on the next read of the email's row is the action's lookup.
        func armLookup() { lock.withLock { armed = true } }
        func letTheLookupGoOn() { mayGoOn.signal() }
        /// For a run in which the lookup never came.
        func release() { mayWrite.signal(); mayGoOn.signal() }

        func willRun(_ sql: String) {
            let hold = lock.withLock { () -> Bool in
                guard let heldWrite, !writing, heldWrite(sql) else { return false }
                writing = true
                return true
            }
            if hold { _ = mayWrite.wait(timeout: .now() + 20) }
        }

        func didRun(_ sql: String) {
            let found = lock.withLock { () -> Bool in
                guard let headerId, armed, !looked, sql.hasPrefix("SELECT"), sql.contains("\"messageHeader\""), sql.contains(headerId) else { return false }
                looked = true
                return true
            }
            guard found else { return }
            mayWrite.signal()
            _ = mayGoOn.wait(timeout: .now() + 20)
        }

        nonisolated var trace: @Sendable (Database) throws -> Void {
            { db in
                db.trace(options: [.statement, .profile]) { event in
                    switch event {
                    case .statement(let statement): self.willRun(statement.expandedSQL)
                    case .profile(let statement, _): self.didRun(statement.expandedSQL)
                    }
                }
            }
        }
    }

    private struct TimedOut: Error { let what: String }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut(what: what)
    }

    /// The ways a user or the assistant acts on an email through `AccountManager.resolveHeadersForAction`.
    /// Marking unread has no case of its own when the email is being stored: a just pushed email is
    /// unread, so there is nothing to change; `archiveAndUndo` sets it back to unread.
    nonisolated enum Action: String, CaseIterable, CustomStringConvertible {
        case openReads, flag, tag, move, archive, delete
        /// With "mark as read on archive" on.
        case archiveReads
        case assistantArchive, assistantDelete
        case archiveAndUndo
        var description: String { rawValue }
        var marksReadOnArchive: Bool { self == .archiveReads || self == .archiveAndUndo }
        var destination: String? {
            switch self {
            case .move: "Clients"
            case .archive, .archiveReads, .assistantArchive: "Archive"
            case .delete, .assistantDelete: "Trash"
            case .openReads, .flag, .tag, .archiveAndUndo: nil
            }
        }
    }

    /// Runs the gesture behind a held queue, so that the reads the screen makes by itself are over
    /// before the action's lookup is watched.
    private func act(_ action: Action, on id: String, inbox: Folder, pool: DatabasePool, moment: Moment) async throws -> Task<RoleMoveAdmission?, Never> {
        let (queueMayRun, runQueue) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var turns = queueMayRun.makeAsyncIterator()
            _ = await turns.next()
        }
        defer { runQueue.finish() }
        let page = MessageDetailViewModel(messageId: id, dbPool: pool, fetchBodyOverride: { _ in })
        let shown = try #require(page.message, "control: the page opens with the staged email")
        switch action {
        case .openReads:
            await page.markReadOnOpenIfNeeded()
            #expect(page.message?.isRead == true, "control: the page shows it as read")
        case .flag:
            let list = InboxViewModel(folders: [inbox])
            if list.loadedMessages.contains(where: { $0.id == id }) {
                list.toggleFlag(id, stamp: list.displayStamp)
            } else {
                // The list no longer shows it: a tap taken just before, as the list hands it over.
                AccountManager.shared.registerGestureIntent(id: id, .isFlagged(target: true, baseline: false))
            }
        case .tag: page.applyManualTag(shown, tag: .archive)
        case .move: #expect(page.move(toFolderPath: "Clients"), "control: the move is taken")
        case .archive, .archiveReads, .archiveAndUndo: #expect(page.archive(), "control: the archive is taken")
        case .delete: #expect(page.delete(), "control: the delete is taken")
        case .assistantArchive, .assistantDelete:
            let stamp = FolderResetGeneration.current()
            moment.armLookup()
            return Task {
                await FolderResetGeneration.$gestureStamp.withValue(stamp) {
                    await AccountManager.shared.performCoordinatedRoleMove(
                        ids: [id], role: action == .assistantArchive ? .archive : .trash, expectedIdentities: [:])
                }
            }
        }
        moment.armLookup()
        return Task { nil }
    }

    private func clean() {
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        NSEDataBridge.latestStagedBodies.withLock { $0 = [:] }
        let overlay = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(overlay.keys))
        UndoService.shared.dismissAll()
        UserDefaults.standard.removeObject(forKey: AccountManager.markReadOnArchiveDeleteKey)
    }

    // MARK: - The email is stored during the lookup

    /// The email in a staging file, as the notification extension leaves it.
    private func stage(_ accountId: String, in path: String) throws -> DatabaseQueue {
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try DatabaseQueue(path: path)
        let now = Date().timeIntervalSince1970
        try queue.write { db in
            if try !db.columns(in: "nse_processed_message").contains(where: { $0.name == "observedUidValidity" }) {
                try db.execute(sql: "ALTER TABLE nse_processed_message ADD COLUMN observedUidValidity INTEGER")
            }
            try db.execute(sql: """
                INSERT INTO nse_processed_message
                    (id, accountId, accountEmail, provider, messageId, rfc822MessageId, folderPath, subject,
                     senderName, senderEmail, snippet, date, processedAt, htmlContent, textContent, hasUnresolvedCIDs,
                     summaryBlurb, summaryTodos, actionTag, aiCompleted, notified, observedUidValidity, populated)
                VALUES (?, ?, ?, 'imap_new_mail', '500', ?, 'INBOX', 'Pushed', 'Sender', 'sender@example.com', '', ?, ?,
                        '<p>At noon.</p>', 'At noon.', 0, 'A note', '', 'reply', 1, 1, 7, 1)
                """, arguments: [accountId + ":500", accountId, accountId + "@example.com",
                                 "pushed-" + accountId + "@example.com", now, now])
        }
        return queue
    }

    @Test("The email is stored, and leaves the staged list, while the action looks it up: the action is carried out",
          arguments: Action.allCases)
    func isCarriedOut(action: Action) async throws {
        clean()
        defer { clean() }
        UserDefaults.standard.set(action.marksReadOnArchive, forKey: AccountManager.markReadOnArchiveDeleteKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("being-stored-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let moment = Moment()
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase(moment.trace)
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let accountId = "being-stored-" + UUID().uuidString.lowercased()
        let id = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "500")
        let inbox = try await pool.write { db -> Folder in
            var account = Account(emailAddress: accountId + "@example.com", displayName: "Account", provider: .imap)
            account.id = accountId
            try account.insert(db)
            var inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId)
            inbox.lastKnownUidValidity = 7
            try inbox.insert(db)
            for (path, role) in [("Archive", FolderRole.archive), ("Trash", .trash), ("Clients", .custom)] {
                var folder = Folder(name: path, path: path, role: role, accountId: accountId)
                folder.lastKnownUidValidity = 7
                try folder.insert(db)
            }
            return inbox
        }
        let stagingDir = dir.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagingPath = stagingDir.appendingPathComponent("nse_staging.sqlite").path
        let staging = try stage(accountId, in: stagingPath)
        moment.holdWrite(for: id) { $0.hasPrefix("INSERT") && $0.contains("messageHeader") && $0.contains(id) }
        defer { moment.release() }

        // The merge shows the email at once and is about to store it; the next merge follows it.
        let merges = Task.detached {
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: stagingPath)
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: stagingPath)
            moment.letTheLookupGoOn()
        }
        try await waitUntil("the merge to store the email") { moment.isWriting }

        let assistant = try await act(action, on: id, inbox: inbox, pool: pool, moment: moment)
        await merges.value
        let admission = await assistant.value
        await AccountManager.shared.awaitWriteQueueDrain()

        #expect(moment.hasLooked, "control: the lookup ran while the merge was storing the email")
        #expect(NSEDataBridge.latestStagedRows.withLock { $0.isEmpty }, "control: the second merge emptied the staged list")
        let left = try await staging.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM nse_processed_message") }
        #expect(left == 0, "control: the merge took the email from the staging file")

        if action == .archiveAndUndo {
            let archived = try await pool.read { try MessageHeader.fetchOne($0, key: id) }
            #expect(archived?.folderPath == "Archive", "the archive was not carried out")
            await UndoService.shared.undo()
            await AccountManager.shared.awaitWriteQueueDrain()
        }
        let (stored, queued) = try await pool.read { db in
            (try MessageHeader.fetchOne(db, key: id), try PendingOperation.order(Column("queuePosition")).fetchAll(db))
        }
        let row = try #require(stored, "control: the email is stored")
        // The merge queues the AI's tag by itself.
        let operations = queued.filter { $0.type != .setTag }.map { "\($0.type.rawValue) \($0.messageIds) \($0.destinationPath ?? "-")" }
        #expect(row.folderPath == action.destination ?? "INBOX", "\(action): the email is in \(row.folderPath)")
        #expect(row.isRead == (action == .openReads || action == .archiveReads), "\(action): read is \(row.isRead)")
        #expect(row.isFlagged == (action == .flag), "\(action): flagged is \(row.isFlagged)")
        if action == .tag { #expect(row.actionTag == .archive, "the tag is \(String(describing: row.actionTag))") }
        if let admission { #expect(admission.admittedIds == [id], "\(action): the assistant is told \(admission.diagnosticSummary)") }
        let moved = action.destination.map { ["move [\"500\"] \($0)"] } ?? []
        switch action {
        case .openReads: #expect(operations == ["markRead [\"500\"] -"])
        case .flag: #expect(operations == ["markFlagged [\"500\"] -"])
        case .tag: #expect(operations.isEmpty, "a tag stays on the iPhone: \(operations)")
        case .archiveReads: #expect(operations == ["markRead [\"500\"] -"] + moved)
        case .archiveAndUndo: #expect(UndoService.shared.undoFailureMessage == nil, "the Undo was refused")
        case .move, .archive, .delete, .assistantArchive, .assistantDelete: #expect(operations == moved)
        }
    }

    // MARK: - The user has already archived or deleted the email

    nonisolated enum Earlier: String, CaseIterable {
        case archived, deleted
        var role: FolderRole { self == .archived ? .archive : .trash }
        var path: String { self == .archived ? "Archive" : "Trash" }
    }

    /// The staged list can still hold an email after it was stored and moved away: the merge that
    /// stores it leaves its staged row for the next merge to drop.
    @Test("""
    An email the user archived or deleted a moment ago, whose staged row goes while a late action on its \
    old id looks it up, stays where it is and as it was, on the iPhone and on the server
    """, arguments: Action.allCases, Earlier.allCases)
    func movedEmailStaysWhereItIs(action: Action, earlier: Earlier) async throws {
        clean()
        defer { clean() }
        let suite = FolderResetGenerationTests()
        let moment = Moment()
        let env = try suite.makeEnv(accountId: "\(earlier)-\(action)", prepareDatabase: moment.trace)
        do {
            try await checkStays(action, earlier, env: env, suite: suite, moment: moment)
        } catch {
            moment.release()
            await suite.finish(env)
            throw error
        }
        moment.release()
        await suite.finish(env)
    }

    private func checkStays(
        _ action: Action, _ earlier: Earlier, env: FolderResetGenerationTests.Env, suite: FolderResetGenerationTests, moment: Moment
    ) async throws {
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        let id = env.headerId
        let rfc = FolderResetGenerationTests.replacementRfc
        let epoch = FolderResetGenerationTests.newEpoch
        // The iPhone knows the server's numbering, and the email the server has at this number.
        let inbox = try await env.pool.write { db -> Folder in
            var clients = Folder(name: "Clients", path: "Clients", role: .custom, accountId: env.accountId)
            clients.lastKnownUidValidity = epoch
            try clients.insert(db)
            var row = try MessageHeader.find(db, key: id)
            row.rfc822MessageId = rfc
            row.observedUidValidity = epoch
            try row.update(db)
            var inbox = try Folder.find(db, key: env.inboxFolderId)
            inbox.lastKnownUidValidity = epoch
            try inbox.update(db)
            return inbox
        }
        env.server.expectMutation(rfc822MessageId: rfc)
        let first = await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: earlier.role, expectedIdentities: [:])
        #expect(first.admittedIds == [id], "control: the first move is taken")
        try await suite.drainToWire(env)
        #expect(suite.inboxUids(env).isEmpty, "control: the email left the inbox on the server")
        let gone = try await env.pool.read { try MessageHeader.fetchAll($0) }
        #expect(gone.count == 1 && gone.first?.folderPath == earlier.path && gone.first?.id != id,
                "control: the email has its number in \(earlier.path)")

        var staged = StagedInboxRow(
            accountId: env.accountId, folderPath: "INBOX", messageId: String(FolderResetGenerationTests.uid),
            rfc822MessageId: rfc, threadId: nil, inReplyTo: nil, references: [],
            subject: "Pushed", senderName: "Sender", senderAddress: "sender@example.com", to: "recipient@example.com",
            snippet: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: nil)
        staged.observedUidValidity = epoch
        NSEDataBridge.latestStagedRows.withLock { [staged] in $0 = [staged] }
        moment.watch(id)
        let assistant = try await act(action, on: id, inbox: inbox, pool: env.pool, moment: moment)
        try await waitUntil("the late action's lookup") { moment.hasLooked }
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        moment.letTheLookupGoOn()
        _ = await assistant.value
        await AccountManager.shared.awaitWriteQueueDrain()
        if action == .archiveAndUndo {
            await UndoService.shared.undo()
            await AccountManager.shared.awaitWriteQueueDrain()
        }
        try await suite.drainToWire(env)

        #expect(try await suite.ops(env).isEmpty, "\(action): something is left in the queue")
        let after = try await env.pool.read { try MessageHeader.fetchAll($0) }
        #expect(after.map(\.id) == gone.map(\.id), "\(action): the iPhone lists \(after.map(\.id))")
        #expect(after.first?.folderPath == earlier.path, "\(action): the email came back")
        #expect(after.first?.isRead == gone.first?.isRead && after.first?.isFlagged == gone.first?.isFlagged, "\(action): the email was changed")
        #expect(suite.inboxUids(env).isEmpty, "\(action): the email is back in the inbox on the server")
        let otherPath = earlier == .archived ? "Trash" : "Archive"
        let onServer = env.server.snapshotMessagesWithFlags(in: earlier.path)
        #expect(onServer.count == 1, "\(action): \(earlier.path) on the server holds \(onServer.count)")
        #expect(env.server.snapshotMessagesWithFlags(in: otherPath).isEmpty && env.server.wrongMessageViolations().isEmpty,
                "\(action): the server changed another email or moved this one")
    }

    // MARK: - The staged list changes during the lookup

    @Test("An email the staged list gets during the lookup is found, and a newer staged copy is taken over the older one")
    func newerStagedRowsAreTaken() async throws {
        clean()
        defer { clean() }
        let suite = FolderResetGenerationTests()
        let moment = Moment()
        let env = try suite.makeEnv(accountId: "being-staged", prepareDatabase: moment.trace)
        func staged(_ uid: Int, tag: ActionTag?) -> StagedInboxRow {
            StagedInboxRow(
                accountId: env.accountId, folderPath: "INBOX", messageId: String(uid),
                rfc822MessageId: "staged-\(uid)@example.com", threadId: nil, inReplyTo: nil, references: [],
                subject: "Pushed", senderName: "Sender", senderAddress: "sender@example.com", to: "recipient@example.com",
                snippet: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
                isReplied: false, isForwarded: false, actionTag: tag?.rawValue, summaryBlurb: nil)
        }
        let older = staged(201, tag: nil)
        let newer = staged(201, tag: .archive)
        let arriving = staged(202, tag: nil)
        NSEDataBridge.latestStagedRows.withLock { $0 = [older] }
        moment.watch(older.headerId)
        moment.armLookup()
        let ids = [arriving.headerId, older.headerId]
        let lookup = Task { await AccountManager.shared.resolveHeadersForAction(ids: ids) }
        let seen: Void? = try? await waitUntil("the lookup") { moment.hasLooked }
        NSEDataBridge.latestStagedRows.withLock { $0 = [newer, arriving] }
        moment.release()
        let found = await lookup.value
        await suite.finish(env)
        #expect(seen != nil, "control: the lookup was held")
        #expect(found.map(\.id) == ids)
        #expect(found.last?.actionTag == .archive, "the older staged copy was taken")
    }

    // MARK: - A mailbox reset throws the email out during the lookup

    nonisolated enum ResetMoment: String, CaseIterable, CustomStringConvertible {
        /// The email is thrown out; its folder has no new numbering yet.
        case underWay
        /// The new numbering is stored, and another email under the thrown out one's number.
        case finished
        var description: String { rawValue }
    }

    /// The tag is the one write that differs while the reset is under way: it is not refused but kept
    /// under the tagged email's own Message-ID, which a reset leaves alone, so that the user's tag
    /// comes back with that email and never lands on another one. That is intended.
    @Test("""
    A mailbox reset throws the email out while the action looks it up: neither it nor the other email \
    stored under its number is acted on
    """, arguments: Action.allCases, ResetMoment.allCases)
    func isRefusedAfterAReset(action: Action, reset: ResetMoment) async throws {
        clean()
        defer { clean() }
        let suite = FolderResetGenerationTests()
        let moment = Moment()
        let env = try suite.makeEnv(accountId: "being-reset-\(action)-\(reset)", prepareDatabase: moment.trace)
        do {
            try await checkRefused(action, reset, env: env, suite: suite, moment: moment)
        } catch {
            moment.release()
            await suite.finish(env)
            throw error
        }
        moment.release()
        await suite.finish(env)
    }

    private func checkRefused(
        _ action: Action, _ reset: ResetMoment, env: FolderResetGenerationTests.Env,
        suite: FolderResetGenerationTests, moment: Moment
    ) async throws {
        UserDefaults.standard.set(action.marksReadOnArchive, forKey: AccountManager.markReadOnArchiveDeleteKey)
        let id = env.headerId
        let uid = FolderResetGenerationTests.uid
        let shownAgain = uid + 100
        // The server numbers the folder anew: another email has the old number, the shown one a new one.
        env.server.setMessages([
            FakeIMAPServer.makeMessage(uid: uid, rfc822Text: FolderResetGenerationTests.rfc822(messageId: FolderResetGenerationTests.replacementRfc)),
            FakeIMAPServer.makeMessage(uid: shownAgain, rfc822Text: FolderResetGenerationTests.rfc822(messageId: FolderResetGenerationTests.shownRfc)),
        ], in: "INBOX")
        let newEpoch = FolderResetGenerationTests.newEpoch
        let inbox = try await env.pool.write { db -> Folder in
            try MessageHeader.deleteAll(db)
            var clients = Folder(name: "Clients", path: "Clients", role: .custom, accountId: env.accountId)
            clients.lastKnownUidValidity = newEpoch
            try clients.insert(db)
            return try Folder.find(db, key: env.inboxFolderId)
        }
        var pushed = StagedInboxRow(
            accountId: env.accountId, folderPath: "INBOX", messageId: String(uid),
            rfc822MessageId: FolderResetGenerationTests.shownRfc, threadId: nil, inReplyTo: nil, references: [],
            subject: "Pushed", senderName: "Sender", senderAddress: "sender@example.com", to: "recipient@example.com",
            snippet: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: nil)
        pushed.observedUidValidity = FolderResetGenerationTests.oldEpoch
        NSEDataBridge.latestStagedRows.withLock { [pushed] in $0 = [pushed] }

        // The reset waits for the actions queued before it, so the action comes when that wait is over.
        moment.holdWrite(for: id) { [folderId = env.inboxFolderId] in
            $0.hasPrefix("DELETE") && $0.contains("messageHeader") && $0.contains(folderId)
        }
        let checkpoint = AccountManager.UidValidityResetCheckpointForTesting.afterPurgeBeforeStamp(folderId: env.inboxFolderId)
        if reset == .underWay {
            AccountManager.uidValidityResetCheckpointHooksForTesting.withLock {
                $0[checkpoint] = {
                    moment.letTheLookupGoOn()
                    await AccountManager.shared.awaitWriteQueueDrain()
                }
            }
        }
        defer { AccountManager.uidValidityResetCheckpointHooksForTesting.withLock { $0 = [:] } }
        env.server.expectMutation(rfc822MessageId: FolderResetGenerationTests.shownRfc)
        let resetting = Task { try await suite.runReset(env) }
        try await waitUntil("the reset to throw the email out") { moment.isWriting }

        let assistant = try await act(action, on: id, inbox: inbox, pool: env.pool, moment: moment)
        try await resetting.value
        moment.letTheLookupGoOn()
        let admission = await assistant.value
        await AccountManager.shared.awaitWriteQueueDrain()

        #expect(moment.hasLooked, "control: the lookup ran while the reset was throwing the email out")
        try await suite.expectReseated(env)
        if action == .archiveAndUndo {
            await UndoService.shared.undo()
            await AccountManager.shared.awaitWriteQueueDrain()
        }
        if let admission { #expect(admission.admittedIds.isEmpty, "\(action): the assistant is told \(admission.diagnosticSummary)") }
        #expect(try await suite.ops(env).isEmpty, "\(action): something is queued for the server")
        try await suite.drainToWire(env)
        #expect(env.server.wrongMessageViolations().isEmpty, "\(action): \(env.server.wrongMessageViolations())")
        #expect(Set(suite.inboxUids(env)) == [uid, shownAgain], "\(action): an email left the inbox on the server")

        let againId = MessageIdentity.headerId(accountId: env.accountId, folderPath: "INBOX", messageId: String(shownAgain))
        let rows = try await env.pool.read { db in try MessageHeader.fetchAll(db) }
        #expect(Set(rows.map(\.id)) == [id, againId], "control: both emails are listed under their new numbers")
        for row in rows {
            #expect(row.folderPath == "INBOX" && !row.isRead && !row.isFlagged, "\(action): \(row.messageId) was changed")
        }
        #expect(rows.first { $0.id == id }?.actionTag == nil, "the other email under the old number has a tag")
        let kept: ActionTag? = action == .tag && reset == .underWay ? .archive : nil
        #expect(rows.first { $0.id == againId }?.actionTag == kept, "the tagged email shows \(String(describing: rows.first { $0.id == againId }?.actionTag))")
    }
}
