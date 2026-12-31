/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The invariant: no mutating IMAP command reaches the email re-seated at an id
/// when the user's view of that id was read before the folder's UIDVALIDITY
/// reset. A view read after the reset acts normally.
///
/// The reset is the REAL reaction (`runUidValidityResetReaction`) against a fake
/// IMAP server whose new epoch puts a DIFFERENT email at the shown row's UID, so
/// the resync re-seats it at the same header id with the new epoch, which the
/// epoch check alone admits. The wire oracle is registered on the email the user
/// SAW, so any command that touches the replacement is a recorded violation.
@Suite("Folder reset generation", .serialized, .processGlobalState)
@MainActor
struct FolderResetGenerationTests {

    static let oldEpoch = 810_001
    static let newEpoch = 810_002
    nonisolated static let uid = 101
    static let shownRfc = "shown-101@example.com"
    static let replacementRfc = "replacement-101@example.com"

    struct Env {
        let pool: DatabasePool
        let dir: URL
        let previous: AppDatabase?
        let server: FakeIMAPServer
        let accountId: String
        /// The user's mark-as-read setting before the test; nil when none was chosen.
        let markAsRead = UserDefaults.standard.object(forKey: AccountManager.markReadOnArchiveDeleteKey) as? Bool
        var headerId: String {
            MessageIdentity.headerId(
                accountId: accountId, folderPath: "INBOX",
                messageId: String(FolderResetGenerationTests.uid))
        }
        var inboxFolderId: String { MessageIdentity.folderId(accountId: accountId, folderPath: "INBOX") }
    }

    static func rfc822(messageId: String) -> String {
        """
        From: Test Sender <sender@example.com>\r
        To: Recipient <recipient@example.com>\r
        Subject: reset generation fixture\r
        Date: Thu, 01 Jan 2026 00:00:00 +0000\r
        Message-ID: <\(messageId)>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        reset generation fixture body.\r

        """
    }

    /// One IMAP account; INBOX holds the shown email at UID 101 under the old
    /// epoch, and the server's new epoch holds a different email at UID 101.
    /// `shownHasRfc == false` is the shown row without a Message-ID, which the
    /// content witness (`ExpectedMessageIdentity`) cannot check.
    /// Fails the next write transaction once, at BEGIN, as a busy database does:
    /// another connection holds the write lock with no busy wait, and the first
    /// write that meets it releases it, so every later write succeeds.
    final class OneShotWriteFailure: @unchecked Sendable {
        private let holder = Mutex<DatabaseQueue?>(nil)
        func arm(path: String) throws {
            var config = Configuration()
            config.allowsUnsafeTransactions = true
            let queue = try DatabaseQueue(path: path, configuration: config)
            try queue.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
            holder.withLock { $0 = queue }
        }
        /// Busy callback: refuse this attempt and release the lock.
        func onBusy() -> Bool {
            if let queue = holder.withLock({ q -> DatabaseQueue? in defer { q = nil }; return q }) {
                try? queue.inDatabase { try $0.execute(sql: "ROLLBACK") }
                try? queue.close()
            }
            return false
        }
    }

    func makeEnv(
        accountId: String, shownHasRfc: Bool = true, writeFailure: OneShotWriteFailure? = nil,
        prepareDatabase: (@Sendable (Database) throws -> Void)? = nil,
        archive: [FakeIMAPServer.Message] = [], trash: [FakeIMAPServer.Message] = []
    ) throws -> Env {
        let server = FakeIMAPServer(mailboxes: [
            "INBOX": [FakeIMAPServer.makeMessage(uid: Self.uid, rfc822Text: Self.rfc822(messageId: Self.replacementRfc))],
            "Archive": archive,
            "Trash": trash,
        ])
        for path in ["INBOX", "Archive", "Trash"] { server.setUidValidity(Self.newEpoch, for: path) }
        try server.start()

        let (pool, dir, previous): (DatabasePool, URL, AppDatabase?)
        if writeFailure != nil || prepareDatabase != nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var config = Configuration()
            config.foreignKeysEnabled = true
            if let writeFailure { config.busyMode = .callback { _ in writeFailure.onBusy() } }
            if let prepareDatabase { config.prepareDatabase(prepareDatabase) }
            let failingPool = try DatabasePool(path: directory.appendingPathComponent("t.sqlite").path, configuration: config)
            let appDb = try AppDatabase(dbPool: failingPool)
            let prior = AppDatabase.shared.withLock { current -> AppDatabase? in
                let prev = current; current = appDb; return prev
            }
            (pool, dir, previous) = (failingPool, directory, prior)
        } else {
            (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: accountId, path: "INBOX", role: .inbox, pool: pool,
            totalCount: 1, lastKnownUidNext: Self.uid + 1, lastKnownUidValidity: Self.oldEpoch)
        try FolderEpochTestFixture.insertFolder(
            accountId: accountId, path: "Archive", role: .archive, pool: pool, lastKnownUidValidity: Self.newEpoch)
        try FolderEpochTestFixture.insertFolder(
            accountId: accountId, path: "Trash", role: .trash, pool: pool, lastKnownUidValidity: Self.newEpoch)
        try pool.write { db in
            var header = MessageHeader(
                messageId: String(Self.uid), subject: "shown", from: "Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com",
                date: Date(), snippet: "shown",
                folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX",
                isInInbox: true)
            header.rfc822MessageId = shownHasRfc ? "<\(Self.shownRfc)>" : nil
            header.headerComplete = true
            header.observedUidValidity = Self.oldEpoch
            try header.insert(db)
        }
        return Env(pool: pool, dir: dir, previous: previous, server: server, accountId: accountId)
    }

    func finish(_ env: Env) async {
        await AccountManager.shared.unregisterProviderForTesting(accountId: env.accountId)
        env.server.stop()
        InstalledTestDatabaseLifetime.finish(previous: env.previous, pool: env.pool, directory: env.dir)
        clearOverlay()
        UndoService.shared.dismissAll()
        UserDefaults.standard.set(env.markAsRead, forKey: AccountManager.markReadOnArchiveDeleteKey)
    }

    /// Runs `body` in a new environment and awaits `finish` on every way out, a throw included,
    /// so a failed reset or wire check never leaves the installed database or the fake server
    /// behind for the next test.
    func withEnv(
        accountId: String, shownHasRfc: Bool = true, archive: [FakeIMAPServer.Message] = [],
        trash: [FakeIMAPServer.Message] = [], _ body: (Env) async throws -> Void
    ) async throws {
        let env = try makeEnv(accountId: accountId, shownHasRfc: shownHasRfc, archive: archive, trash: trash)
        do {
            try await body(env)
        } catch {
            await finish(env)
            throw error
        }
        await finish(env)
    }

    func clearOverlay() {
        let snapshot = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(snapshot.keys))
    }

    func connectedProvider(_ env: Env) async throws -> IMAPProvider {
        let provider = IMAPProvider(
            host: "127.0.0.1", port: env.server.port,
            username: env.server.username, password: env.server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        return provider
    }

    /// The real reaction, with a connected provider for the account.
    func runReset(_ env: Env) async throws {
        let provider = try await connectedProvider(env)
        await TestProviderRegistry.withRegisteredProvider(accountId: env.accountId, provider: provider) {
            await AccountManager.shared.runUidValidityResetReaction(accountId: env.accountId, folderPath: "INBOX")
        }
        try? await provider.disconnect()
    }

    /// Drains the local write queue and then the durable queue to the fake
    /// server, so an admitted move reaches the wire.
    func drainToWire(_ env: Env) async throws {
        await AccountManager.shared.awaitWriteQueueDrain()
        let provider = try await connectedProvider(env)
        await AccountManager.shared.registerProviderForTesting(accountId: env.accountId, provider: provider)
        // A drain already running (started by the action itself) makes this call
        // return at once, so drain until no operation is left (bounded).
        for _ in 0..<100 {
            await AccountManager.shared.drainPendingQueue()
            if try await ops(env).isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try? await provider.disconnect()
    }

    func row(_ env: Env) async throws -> MessageHeader? {
        try await env.pool.read { try MessageHeader.fetchOne($0, key: env.headerId) }
    }

    func ops(_ env: Env) async throws -> [PendingOperation] {
        try await env.pool.read { try PendingOperation.fetchAll($0) }
    }

    /// Non-vacuity of every refusal: the reset really re-seated a different
    /// email at the shown id, under the new epoch the epoch check accepts.
    func expectReseated(_ env: Env) async throws {
        let reseated = try #require(try await row(env), "the resync did not re-seat UID \(Self.uid)")
        #expect(reseated.rfc822MessageId?.contains(Self.replacementRfc) == true,
                "fixture: the row at the shown id is not the replacement")
        let live = try await env.pool.read { try Folder.fetchOne($0, key: env.inboxFolderId)?.lastKnownUidValidity }
        #expect(live != nil && live != Self.oldEpoch, "fixture: the reset did not stamp a new epoch")
        #expect(reseated.observedUidValidity == live,
                "fixture: the replacement does not carry the live epoch, so the epoch check alone would refuse it")
    }

    func inboxUids(_ env: Env) -> [Int] {
        env.server.snapshotMessagesWithFlags(in: "INBOX").map(\.message.uid)
    }

    // MARK: - The AI confirmation card

    /// A confirmation sink that models the hazard: the card is on screen while
    /// the folder's UIDVALIDITY reset runs to completion, then the user confirms.
    @MainActor
    private final class ResettingConfirmSink: AgentUISink {
        let reset: @MainActor () async -> Void
        nonisolated init(reset: @escaping @MainActor () async -> Void) { self.reset = reset }
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            Task { @MainActor in
                await reset()
                confirmation.onRespond(true)
            }
        }
    }

    /// Confirms at once.
    @MainActor
    private final class ConfirmSink: AgentUISink {
        nonisolated init() {}
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            confirmation.onRespond(true)
        }
    }

    @Test("A test's environment puts the user's mark-as-read setting back as it found it", arguments: [true, false, nil])
    func environmentRestoresTheMarkAsReadSetting(_ found: Bool?) async throws {
        let key = AccountManager.markReadOnArchiveDeleteKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.set(found, forKey: key)

        let env = try makeEnv(accountId: "frg-setting-\(String(describing: found))")
        UserDefaults.standard.set(false, forKey: key)
        await finish(env)
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == found)
    }

    enum CardAction: String, CaseIterable, CustomStringConvertible {
        case archive, delete
        var description: String { rawValue }
    }

    @Test("""
    An AI archive or delete card shown before a UIDVALIDITY reset and confirmed after it never \
    moves the email re-seated at the shown id; a card shown after the reset moves it
    """, arguments: CardAction.allCases, [true, false])
    func aiCardConfirmedAcrossAResetNeverMutatesTheReplacement(action: CardAction, shownBeforeReset: Bool) async throws {
        // The shown row has no Message-ID, so the content witness the card already
        // carries is blind and only the reset itself can tell the rows apart.
        let env = try makeEnv(accountId: "frg-card-\(action)-\(shownBeforeReset)", shownHasRfc: false)
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()

        if !shownBeforeReset {
            try await runReset(env)
            try await expectReseated(env)
        }
        let translator = MockChatIdTranslator()
        await translator.seed(31, realId: env.headerId)
        let context = ToolContext(db: env.pool, translator: translator)
        let sink: any AgentUISink = shownBeforeReset
            ? ResettingConfirmSink(reset: { try? await self.runReset(env) })
            : ConfirmSink()
        let invocation = ToolInvocation(uiSink: sink, sessionKey: "frg-card-\(action)-\(shownBeforeReset)")
        let arguments: [String: JSONValue] = ["unique_ids": .array([.int(31)])]
        // The oracle names the email the user saw on the card, for the whole
        // action interval.
        env.server.expectMutation(rfc822MessageId: shownBeforeReset ? Self.shownRfc : Self.replacementRfc)
        let output: String
        switch action {
        case .archive:
            output = try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: invocation)
        case .delete:
            output = try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: invocation)
        }
        if shownBeforeReset { try await expectReseated(env) }

        try await drainToWire(env)

        let after = try await row(env)
        if shownBeforeReset {
            #expect(env.server.wrongMessageViolations().isEmpty,
                    "\(action): a card shown before the reset mutated the replacement: \(env.server.wrongMessageViolations())")
            #expect(inboxUids(env).contains(Self.uid), "\(action): the replacement left INBOX on the server")
            #expect(after?.folderPath == "INBOX", "\(action): the replacement was moved locally")
            #expect(try await ops(env).isEmpty, "\(action): a durable operation was queued for the replacement")
            #expect(!output.contains("\"success\":true") && !output.contains("\"success\": true"),
                    "\(action): the tool reported success for a refused move: \(output)")
            // Terminal, never pending: a retry under the same id would act on the
            // replacement, so the agent must not be told the work is outstanding.
            #expect(output.contains("failed_ids") && !output.contains("pending_ids"),
                    "\(action): the refusal was not reported as a terminal failure: \(output)")
        } else {
            // Control: the same card on the replacement, shown after the reset,
            // reaches the wire, so an empty violation list above is not a drain
            // that never ran.
            #expect(env.server.wrongMessageViolations().isEmpty)
            #expect(!inboxUids(env).contains(Self.uid),
                    "control: \(action) of the replacement, shown after the reset, never reached the server: \(output)")
        }
        await finish(env)
    }

    @Test("""
    The card's stamp is taken before the headers it shows are read: a reset that completes \
    after the shown email's read, while the card is still being built, refuses the move
    """, arguments: CardAction.allCases)
    func aiCardStampPrecedesTheHeaderRead(action: CardAction) async throws {
        let env = try makeEnv(accountId: "frg-card-read-\(action)", shownHasRfc: false)
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()
        let translator = MockChatIdTranslator()
        await translator.seed(env.headerId, as: 31)
        // The first lookup (id 31) answers and its header is read; the reset runs
        // at the second lookup (id 32, unknown), before the card is shown.
        await translator.setOnResolve { [translator] in
            await translator.setOnResolve { @MainActor in try? await self.runReset(env) }
        }
        env.server.expectMutation(rfc822MessageId: Self.shownRfc)
        let context = ToolContext(db: env.pool, translator: translator)
        let arguments: [String: JSONValue] = ["unique_ids": .array([.int(31), .int(32)])]
        let invocation = ToolInvocation(uiSink: ConfirmSink(), sessionKey: "frg-card-read-\(action)")
        let output: String
        switch action {
        case .archive:
            output = try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: invocation)
        case .delete:
            output = try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: invocation)
        }
        try await expectReseated(env)
        try await drainToWire(env)
        #expect(env.server.wrongMessageViolations().isEmpty,
                "a card whose header was read before the reset mutated the replacement: \(output)")
        #expect(inboxUids(env).contains(Self.uid), "the replacement left INBOX on the server")
        #expect(try await ops(env).isEmpty, "a durable operation was queued for the replacement")
        await finish(env)
    }

    // MARK: - Settings "Archive old messages"

    /// When the folder's reset runs relative to the sweep: before the sweep starts
    /// (control), after its stamp but before its read, or between its read and its move.
    enum SweepReset: String, CaseIterable, CustomStringConvertible {
        case beforeSweep, beforeRead, afterRead
        var description: String { rawValue }
    }

    @Test("""
    Settings "Archive old messages" never marks read or moves the email re-seated at a row's id \
    when the folder's UIDVALIDITY reset lands after the sweep's stamp; a sweep that starts after \
    the reset archives it (and marks it read when that setting is on)
    """, arguments: SweepReset.allCases, [true, false])
    func archiveOldSweepAcrossAResetNeverMutatesTheReplacement(reset: SweepReset, markReadOnArchive: Bool) async throws {
        // No Message-ID on the swept row: only the reset itself tells the rows apart.
        let env = try makeEnv(accountId: "frg-sweep-\(reset)-\(markReadOnArchive)", shownHasRfc: false)
        clearOverlay()
        if reset == .beforeSweep {
            try await runReset(env)
            try await expectReseated(env)
        }
        let refused = reset != .beforeSweep
        env.server.expectMutation(rfc822MessageId: refused ? Self.shownRfc : Self.replacementRfc)
        let cutoff = Date().addingTimeInterval(3600)
        let swept = await SettingsView.archiveOldMessages(
            inboxFolderIds: [env.inboxFolderId], archiveCutoff: cutoff, marksRead: markReadOnArchive,
            beforeRead: { if reset == .beforeRead { try? await self.runReset(env) } },
            afterRead: { if reset == .afterRead { try? await self.runReset(env) } })
        #expect(swept == 1, "fixture: the sweep did not read the old row")
        if refused { try await expectReseated(env) }

        try await drainToWire(env)

        if refused {
            #expect(env.server.wrongMessageViolations().isEmpty,
                    "the sweep mutated the replacement: \(env.server.wrongMessageViolations())")
            #expect(inboxUids(env).contains(Self.uid), "the replacement left INBOX on the server")
            #expect(try await row(env)?.folderPath == "INBOX", "the replacement was moved locally")
            #expect(try await row(env)?.isRead == false, "the replacement was marked read locally")
            #expect(try await ops(env).isEmpty, "a durable operation was queued for the replacement")
        } else {
            // Control: a sweep that starts after the reset reaches the wire.
            #expect(env.server.wrongMessageViolations().isEmpty)
            #expect(!inboxUids(env).contains(Self.uid),
                    "control: the sweep of the replacement never reached the server")
            let archived = env.server.snapshotMessagesWithFlags(in: "Archive")
            #expect(archived.count == 1, "control: the replacement is not in Archive on the server")
            #expect(archived.allSatisfy { $0.flags.contains("\\Seen") } == markReadOnArchive,
                    "control: mark-read-on-archive (\(markReadOnArchive)) was not honoured on the server")
        }
        await finish(env)
    }

    /// An old unread email in Trash, on the device and on the server (`trashedServerCopy`, for
    /// `withEnv`'s `trash`): "Archive old messages" archives the inbox's old mail only, so this one
    /// stays in Trash, unread.
    private static let trashedUid = 55
    private static let trashedRfc = "trashed-55@example.com"
    private static var trashedServerCopy: FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: trashedUid, rfc822Text: rfc822(messageId: trashedRfc))
    }

    /// One Archive confirmation on a stable folder (its reset ran before, so nothing refuses the
    /// move), run as the Archive button runs it (`SettingsView.archiveOldMessagesAction`) on the
    /// account's folders as the sidebar lists them: an inbox holding the old row, Archive, and
    /// Trash holding an old unread email (the environment's server Trash must hold
    /// `trashedServerCopy`). The inbox's email is archived to the fake server and the Trash one is
    /// left as it was; returns whether the archived copy is read (`\Seen`) there. The action reads
    /// Mark as Read on Archive as it starts; `afterRead` runs between the sweep's read and its
    /// mark-read and move.
    private func confirmArchiveOnStableFolder(_ env: Env, afterRead: () async -> Void = {}) async throws -> Bool {
        try await runReset(env)
        try await expectReseated(env)
        env.server.expectMutation(rfc822MessageId: Self.replacementRfc)
        var trashed = MessageHeader(
            messageId: String(Self.trashedUid), subject: "trashed", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com",
            date: Date(), snippet: "trashed",
            folderId: MessageIdentity.folderId(accountId: env.accountId, folderPath: "Trash"),
            accountId: env.accountId, folderPath: "Trash", isInInbox: false)
        trashed.rfc822MessageId = "<\(Self.trashedRfc)>"
        trashed.headerComplete = true
        trashed.observedUidValidity = Self.newEpoch
        let trashedRow = trashed
        try await env.pool.write { db in try trashedRow.insert(db) }
        let trashedOnServer = env.server.snapshotMessagesWithFlags(in: "Trash").map(\.message.uid)
        #expect(trashedOnServer == [Self.trashedUid], "control: the server's Trash holds the old email")
        let folders = try await env.pool.read { db in
            try Folder.filter(Column("accountId") == env.accountId).fetchAll(db)
        }
        let inboxes = folders.filter { $0.role == .inbox }.map(\.id)
        #expect(inboxes == [env.inboxFolderId], "control: the sidebar's folders hold the account's inbox")
        let swept = await SettingsView.archiveOldMessagesAction(
            folders: folders, archiveCutoff: Date().addingTimeInterval(3600), afterRead: afterRead)
        #expect(swept == 1, "the confirmation swept the inbox's old row and nothing outside the inbox")
        try await drainToWire(env)
        #expect(env.server.wrongMessageViolations().isEmpty)
        let trashedAfter = try await env.pool.read { db in try MessageHeader.fetchOne(db, key: trashedRow.id) }
        let trashedPath = trashedAfter?.folderPath
        let trashedRead = trashedAfter?.isRead
        #expect(trashedPath == "Trash", "the old email outside the inbox stays in Trash")
        #expect(trashedRead == false, "the old email outside the inbox stays unread")
        let trashedSeen = env.server.snapshotMessagesWithFlags(in: "Trash").map { $0.flags.contains("\\Seen") }
        #expect(trashedSeen == [false], "the server's Trash still holds the old email, unread")
        let archived = env.server.snapshotMessagesWithFlags(in: "Archive")
        #expect(archived.count == 1, "the swept email is in Archive on the server")
        let seen = archived.map { $0.flags.contains("\\Seen") }
        return seen == [true]
    }

    @Test("""
    "Archive old messages" marks read as Mark as Read on Archive stood when the confirmation \
    started: flipping it once the sweep has read its rows leaves the archived email's read flag \
    on the wire as captured, and the next confirmation uses the new value
    """, arguments: [true, false])
    func archiveOldSweepUsesTheSettingCapturedAtItsStart(onAtStart: Bool) async throws {
        // The preference as the test found it, put back on every way out (absent included);
        // `finish` removes it after each environment.
        let key = AccountManager.markReadOnArchiveDeleteKey
        let savedPreference = UserDefaults.standard.object(forKey: key)
        defer {
            if let savedPreference {
                UserDefaults.standard.set(savedPreference, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        try await withEnv(accountId: "frg-sweep-flip-\(onAtStart)", shownHasRfc: false, trash: [Self.trashedServerCopy]) { first in
            UserDefaults.standard.set(onAtStart, forKey: key)
            clearOverlay()
            // The action reads the setting itself; the test only flips it once the rows are read.
            let firstRead = try await confirmArchiveOnStableFolder(first, afterRead: {
                UserDefaults.standard.set(!onAtStart, forKey: key)
            })
            let flipped = AccountManager.markReadOnArchiveDeleteEnabled
            #expect(flipped == !onAtStart, "control: the setting flipped during the sweep")
            #expect(firstRead == onAtStart, "the archived email's read flag follows the value the action read as it started")
        }

        // The first archive's completion protects UID 101 and its Message-ID for 30 s, and the
        // process-global scope clears that record only when a test starts. The second environment
        // reuses both, so its resync would skip the replacement; clear the record and the
        // completion log here, as a new test starts with them.
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        AccountManager.shared.clearActionCompletionsForTesting()

        // The next confirmation starts with the flipped value.
        try await withEnv(accountId: "frg-sweep-next-\(onAtStart)", shownHasRfc: false, trash: [Self.trashedServerCopy]) { next in
            UserDefaults.standard.set(!onAtStart, forKey: key)
            clearOverlay()
            let nextRead = try await confirmArchiveOnStableFolder(next)
            #expect(nextRead == !onAtStart, "the next confirmation uses the new value")
        }
    }

    @Test("The sweep reports nil, not 0, when it finds no old row, so Settings keeps its archive prompt")
    func archiveOldSweepWithNothingToArchiveReportsNil() async throws {
        let env = try makeEnv(accountId: "frg-sweep-none")
        let swept = await SettingsView.archiveOldMessages(
            inboxFolderIds: [env.inboxFolderId], archiveCutoff: Date().addingTimeInterval(-3600), marksRead: false)
        #expect(swept == nil)
        #expect(try await ops(env).isEmpty)
        await finish(env)
    }

    // MARK: - Manual tags

    @Test("""
    A tag intent stamped before the folder's reset never tags the email re-seated at its id; \
    stamped after it, the replacement is tagged
    The same holds when the tag's own write fails once before it runs: no cache or teaching \
    work is attributed to the replacement, and a tag the row did not get is not cached either
    """, arguments: [true, false], [false, true])
    func queuedTagAcrossAResetNeverTagsTheReplacement(stampedBeforeReset: Bool, tagWriteFails: Bool) async throws {
        let failure = tagWriteFails ? OneShotWriteFailure() : nil
        let env = try makeEnv(accountId: "frg-tag-\(stampedBeforeReset)-\(tagWriteFails)", writeFailure: failure)
        SignedInUserForTesting.set(.user("user-a"))
        defer { SignedInUserForTesting.set(nil) }
        clearOverlay()
        let preResetStamp = FolderResetGeneration.current()
        try await runReset(env)
        try await expectReseated(env)
        if let failure { try failure.arm(path: env.pool.path) }
        let stamp = stampedBeforeReset ? preResetStamp : FolderResetGeneration.current()
        FolderResetGeneration.$gestureStamp.withValue(stamp) {
            AccountManager.shared.registerGestureIntent(id: env.headerId, .actionTag(target: .reply, baseline: nil))
        }
        await AccountManager.shared.awaitWriteQueueDrain()
        // The cache and teaching steps run in their own task; wait for them on
        // the control arm (bounded), and give the refused arm the same time.
        func sideEffects() async throws -> (cache: Int, refine: Int) {
            try await env.pool.read { db in
                (try MessageAICache.fetchCount(db), try PendingAIRefinement.fetchCount(db))
            }
        }
        for _ in 0..<200 {
            let effects = try await sideEffects()
            // The cache entry is written with the row, before the teaching step's own task.
            if effects.refine > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let after = try #require(try await row(env))
        let effects = try await sideEffects()
        if stampedBeforeReset {
            #expect(after.actionTag == nil, "a tag taken before the reset was applied to the replacement")
            #expect(effects.cache == 0 && effects.refine == 0,
                    "a tag taken before the reset was cached or taught for the replacement: \(effects)")
        } else {
            #expect(after.actionTag == (tagWriteFails ? nil : .reply), "control: a tag taken after the reset was refused")
            #expect(effects.cache == (tagWriteFails ? 0 : 1), "the row and the cache take the tag together or not at all")
            #expect(effects.refine > 0,
                    "control: the teaching step never ran, so the refused arm's zero proves nothing: \(effects)")
        }
        await finish(env)
    }

    // MARK: - The outbox finalize is not a gesture

    @Test("""
    A completed reply finalized from a task carrying a pre-reset stamp still flags the original \
    it was read against after the reset
    """)
    func outboxFinalizeIgnoresAnInheritedResetStamp() async throws {
        let env = try makeEnv(accountId: "frg-outbox")
        let preResetStamp = FolderResetGeneration.current()
        try await runReset(env)
        try await expectReseated(env)
        var outbox = OutboxMessage(
            accountId: env.accountId,
            draft: DraftMessage(
                to: ["sender@example.com"], subject: "Re: reset generation fixture", body: "reply",
                inReplyTo: "<\(Self.replacementRfc)>"),
            originalMessageHeaderId: env.headerId,
            isForward: false)
        outbox.status = OutboxStatus.sending.rawValue
        outbox.sentAt = Date()
        outbox.appendedToSent = true
        let sent = outbox
        try await env.pool.writeWithoutTransaction { db in try sent.insert(db) }
        _ = try await FolderResetGeneration.$gestureStamp.withValue(preResetStamp) {
            try await env.pool.write { db in
                try AccountManager.deleteCompletedSendAtomic(outboxId: sent.id, db: db)
            }
        }
        let replied = try await ops(env).filter { $0.type == .markReplied }
        #expect(replied.count == 1, "an inherited stamp refused the reply flag of an original read after the reset")
        #expect(try await row(env)?.isReplied == true)
        await finish(env)
    }

    // MARK: - The write queue stamps work when it is enqueued

    @Test("""
    An inbox archive enqueued before the folder's reset is recorded and run after it is refused, \
    reported as a refused move, and leaves no durable operation; enqueued after it, it is admitted
    """, arguments: [true, false])
    func queuedListArchiveStampedBeforeTheResetIsRefused(enqueuedBeforeReset: Bool) async throws {
        let env = try makeEnv(accountId: "frg-queued-\(enqueuedBeforeReset)")
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()
        try await runReset(env)
        try await expectReseated(env)

        let refused = Mutex<[String]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: .messageMovesRefused, object: nil, queue: nil
        ) { note in
            refused.withLock { $0.append(contentsOf: note.object as? [String] ?? []) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Hold the queue so the gesture's closure runs only after the bump below.
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        // Hold the gesture's actor hop open too, so the bump below lands
        // between the gesture and the hop that appends it.
        // Every throwing step comes before the hold is installed, and the
        // hold is always cleared and released on the way out.
        let vm = InboxViewModel(folders: [try #require(try await env.pool.read {
            try Folder.fetchOne($0, key: env.inboxFolderId) })])
        let (hopStream, hopGate) = AsyncStream<Void>.makeStream()
        AccountManager.shared.enqueueHopHoldForTesting.withLock { hold in
            hold = { var iterator = hopStream.makeAsyncIterator(); _ = await iterator.next() }
        }
        defer {
            AccountManager.shared.enqueueHopHoldForTesting.withLock { $0 = nil }
            hopGate.finish()
            gate.finish()
        }
        let folderId = env.inboxFolderId
        if !enqueuedBeforeReset { FolderResetGeneration.recordReset(folderId: folderId) }
        // The gesture carries the stamp of the read that put its row on screen:
        // the list's own read before the bump, or (control) a read after it.
        let shownStamp = enqueuedBeforeReset ? vm.displayStamp : FolderResetGeneration.current()
        #expect(vm.archive(env.headerId, stamp: shownStamp), "fixture: the inbox did not record the gesture")
        if enqueuedBeforeReset { FolderResetGeneration.recordReset(folderId: folderId) }
        AccountManager.shared.enqueueHopHoldForTesting.withLock { $0 = nil }
        hopGate.finish()
        gate.finish()
        await AccountManager.shared.awaitWriteQueueDrain()
        // The refusal report hops to the main actor.
        for _ in 0..<200 where enqueuedBeforeReset && !refused.withLock({ $0.contains(env.headerId) }) {
            await Task.yield()
        }

        let moves = try await ops(env).filter { $0.type == .move }
        if enqueuedBeforeReset {
            #expect(moves.isEmpty, "work stamped before the reset queued a move for the replacement")
            #expect(try await row(env)?.folderPath == "INBOX")
            #expect(refused.withLock { $0.contains(env.headerId) },
                    "the refused move was not reported, so its hidden row never returns")
        } else {
            #expect(!moves.isEmpty, "control: work stamped after the reset was refused")
        }
        await finish(env)
    }

    // MARK: - A queued move the reset drops

    /// Where the queued move is dropped unexecuted (exit 4).
    enum MoveDrop: String, CaseIterable, CustomStringConvertible {
        /// The reset's own sweep, in the write that stamps the new epoch.
        case resetSweep
        /// The drain's checkpoint A, when the folder's recorded epoch moved
        /// without the sweep running.
        case drainCheckpoint
        /// The executor's checkpoint B, when the recorded epoch is still the
        /// old one and the provider's own SELECT finds the new one.
        case executorCheckpoint
        var description: String { rawValue }
    }

    @Test("""
    An inbox archive queued before the folder's UIDVALIDITY reset and dropped unexecuted is \
    reported as not moved, so the list stops hiding the id the reset can re-seat a different \
    email at
    """, arguments: MoveDrop.allCases)
    func moveDroppedByTheResetReleasesItsHiddenRow(drop: MoveDrop) async throws {
        let env = try makeEnv(accountId: "frg-dropped-move-\(drop)")
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()

        // The user archives the shown email. No provider is registered, so the
        // move stays queued under the old epoch, and the list hides its row.
        let vm = InboxViewModel(folders: [try #require(try await env.pool.read {
            try Folder.fetchOne($0, key: env.inboxFolderId) })])
        #expect(vm.archive(env.headerId, stamp: vm.displayStamp), "fixture: the inbox did not record the gesture")
        await AccountManager.shared.awaitWriteQueueDrain()
        // Let the archive's own drain finish before a provider is registered,
        // so the move cannot run ahead of the drop below.
        var quiescent = false
        for _ in 0..<300 {
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { quiescent = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(quiescent, "fixture: the archive's own drain did not go idle")
        let queued = try #require(try await ops(env).first { $0.type == .move },
                                  "fixture: the archive was not queued")
        #expect(queued.observedUidValidity == Self.oldEpoch,
                "fixture: the move was not recorded under the old epoch")
        var dismissed: Set<String> = [env.headerId]
        var fading: Set<String> = []

        let tap = MoveRefusalTap(watching: [env.headerId])
        defer { tap.stop() }
        switch drop {
        case .resetSweep:
            try await runReset(env)
            let live = try await env.pool.read {
                try Folder.fetchOne($0, key: env.inboxFolderId)?.lastKnownUidValidity }
            #expect(live == Self.newEpoch, "fixture: the reset did not stamp the new epoch")
        case .drainCheckpoint:
            let folderId = env.inboxFolderId
            let newEpoch = Self.newEpoch
            try await env.pool.write { db in
                _ = try Folder.filter(Column("id") == folderId)
                    .updateAll(db, Column("lastKnownUidValidity").set(to: newEpoch))
            }
            try await drainToWire(env)
        case .executorCheckpoint:
            // `makeEnv` already serves INBOX under the new epoch; the recorded
            // epoch stays the old one, so checkpoint A passes the move.
            try await drainToWire(env)
        }
        // The report hops to the main actor.
        for _ in 0..<200 where tap.snapshot.isEmpty { await Task.yield() }

        // Non-vacuity: the move was dropped, and it never reached the server.
        #expect(try await ops(env).filter { $0.type == .move }.isEmpty,
                "\(drop): fixture: the queued move was not dropped")
        #expect(env.server.messageIDs(in: "Archive").isEmpty && inboxUids(env) == [Self.uid],
                "\(drop): fixture: the move reached the server, so nothing was dropped unexecuted")

        MoveRefusalReceiver.apply(tap.snapshot, dismissedMessages: &dismissed, swipeFadingMessages: &fading)
        #expect(!dismissed.contains(env.headerId),
                "\(drop): the dropped move was not reported, so the list keeps hiding its id")
        await finish(env)
    }

    @Test("""
    A dropped move reports every member's id in its source folder, the ids its gesture hid (a \
    thread archive moves several); an operation that is not a move hid nothing and reports nothing
    """)
    func droppedMoveReportsEveryMemberAtItsSource() {
        let move = PendingOperation(
            type: .move, messageIds: ["101", "102"], accountId: "frg-ids",
            folderPath: "INBOX", destinationPath: "Archive")
        let reported = AccountManager.movedHeaderIds(of: move)
        #expect(reported == ["frg-ids:INBOX:101", "frg-ids:INBOX:102"],
                "a dropped two-member move must report both source ids")
        let read = PendingOperation(
            type: .markRead, messageIds: ["101", "102"], accountId: "frg-ids", folderPath: "INBOX")
        let readReported = AccountManager.movedHeaderIds(of: read)
        #expect(readReported.isEmpty, "a read change hid no row, so it reports nothing")
    }

    @Test("""
    Work queued behind an earlier admission is stamped when it is requested, not when the wait \
    ends: a reset during the wait refuses it; requested after the reset, it is admitted
    """, arguments: [true, false])
    func workWaitingBehindAnAdmissionKeepsItsRequestStamp(resetDuringWait: Bool) async throws {
        let env = try makeEnv(accountId: "frg-wait-\(resetDuringWait)")
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()
        try await runReset(env)
        try await expectReseated(env)
        if !resetDuringWait { FolderResetGeneration.recordReset(folderId: env.inboxFolderId) }

        let token = AccountManager.shared.holdWriteAdmissionForTesting()
        let headerId = env.headerId
        let pool = env.pool
        let request = Task {
            await AccountManager.shared.enqueueWriteAfterPriorAdmissions {
                guard let header = try? await pool.read({ try MessageHeader.fetchOne($0, key: headerId) }) else { return }
                await AccountManager.shared.move([header], to: "Archive")
            }
        }
        while AccountManager.shared.writeAdmissionWaitersForTesting() == 0 { await Task.yield() }
        if resetDuringWait { FolderResetGeneration.recordReset(folderId: env.inboxFolderId) }
        AccountManager.shared.releaseWriteAdmissionForTesting(token)
        await request.value
        await AccountManager.shared.awaitWriteQueueDrain()

        let moves = try await ops(env).filter { $0.type == .move }
        if resetDuringWait {
            #expect(moves.isEmpty, "work requested before the reset was re-stamped after its wait and admitted")
        } else {
            #expect(!moves.isEmpty, "control: work requested after the reset was refused")
        }
        await finish(env)
    }

    // MARK: - Intent cycles keep the oldest stamp

    enum CycleOrder: String, CaseIterable, CustomStringConvertible {
        /// A post-reset intent opens the cycle and a pre-reset one joins it.
        case oldJoinsNew
        /// A pre-reset intent opens the cycle and a post-reset one joins it.
        case newJoinsOld
        /// Both intents are post-reset (control).
        case bothNew
        var description: String { rawValue }
    }

    @Test("A cycle holding any pre-reset intent is refused whichever joined first; two post-reset intents apply",
          arguments: CycleOrder.allCases)
    func intentCycleKeepsTheOldestStamp(order: CycleOrder) async throws {
        let env = try makeEnv(accountId: "frg-cycle-\(order)")
        clearOverlay()
        let preResetStamp = FolderResetGeneration.current()
        try await runReset(env)
        try await expectReseated(env)

        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let fresh = FolderResetGeneration.current()
        FolderResetGeneration.$gestureStamp.withValue(order == .newJoinsOld ? preResetStamp : fresh) {
            AccountManager.shared.registerGestureIntent(id: env.headerId, .isRead(target: true, baseline: false))
        }
        FolderResetGeneration.$gestureStamp.withValue(order == .oldJoinsNew ? preResetStamp : fresh) {
            AccountManager.shared.registerGestureIntent(id: env.headerId, .isFlagged(target: true, baseline: false))
        }
        gate.finish()
        await AccountManager.shared.awaitWriteQueueDrain()

        let after = try #require(try await row(env))
        let flagOps = try await ops(env).filter { $0.type == .markRead || $0.type == .markFlagged }
        if order != .bothNew {
            #expect(flagOps.isEmpty, "a cycle joined by an intent from before the reset queued \(flagOps.map(\.type))")
            #expect(!after.isFlagged, "a cycle joined by an intent from before the reset flagged the replacement")
        } else {
            #expect(after.isRead && after.isFlagged, "control: two post-reset intents were refused")
        }
        await finish(env)
    }

    // MARK: - Mechanism pins

    @Test("The stamp is visible inside a GRDB write transaction (the admission reads it there)")
    func stampIsVisibleInsideTheWriteTransaction() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let seen = try await FolderResetGeneration.$gestureStamp.withValue(424_242) {
            try await pool.write { _ in FolderResetGeneration.gestureStamp }
        }
        #expect(seen == 424_242)
    }

    // MARK: - A deferred Undo recorded for the replacement

    /// How the stale request reaches `move`, and what else rides in its batch.
    enum StaleRoute: String, CaseIterable, CustomStringConvertible {
        /// The shown header straight into `move`, to Trash (retargets the Undo).
        case directRetarget
        /// The shown header straight into `move`, back to Archive (cancels the Undo).
        case directCancel
        /// A delete card of an RFC-less shown row: `performCoordinatedRoleMove`
        /// re-resolves the id to the replacement, whose row sits in Archive.
        case coordinated
        /// Batched with a member already in Trash, so nothing is movable.
        case batchedWithMemberAlreadyThere
        /// Batched with an unaffected member that is moved for real.
        case batchedWithMovableMember
        var description: String { rawValue }
        var destination: String { self == .directCancel ? "Archive" : "Trash" }
    }

    private static let otherArchiveUid = 7
    private static let otherArchiveRfc = "other-archive-7@example.com"
    private static let otherTrashUid = 9

    @Test("""
    A move stamped before the folder's reset never cancels or redirects the Undo the user recorded \
    for the email re-seated at the same id, by any route and in any batch: the replacement ends \
    where the Undo put it, the stale member is reported refused and other members act normally; \
    stamped after the reset, the move cancels or redirects the Undo as before
    """, arguments: StaleRoute.allCases, [true, false])
    func staleMoveNeverRedirectsADeferredUndoOfTheReplacement(route: StaleRoute, stampedBeforeReset: Bool) async throws {
        // RFC-less, so the content witness a card carries cannot tell the rows apart.
        let env = try makeEnv(
            accountId: "frg-deferred-\(route)-\(stampedBeforeReset)", shownHasRfc: false,
            archive: [FakeIMAPServer.makeMessage(
                uid: Self.otherArchiveUid, rfc822Text: Self.rfc822(messageId: Self.otherArchiveRfc))])
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        // Members of the same batch in folders that never reset.
        func insertOther(path: String, uid: Int) throws -> MessageHeader {
            var header = MessageHeader(
                messageId: String(uid), subject: "other", from: "Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com",
                date: Date(), snippet: "other",
                folderId: "\(env.accountId):\(path)", accountId: env.accountId, folderPath: path,
                isInInbox: false)
            header.headerComplete = true
            header.observedUidValidity = Self.newEpoch
            if path == "Archive" { header.rfc822MessageId = "<\(Self.otherArchiveRfc)>" }
            let toInsert = header
            try env.pool.write { db in try toInsert.insert(db) }
            return header
        }
        let otherInArchive = try insertOther(path: "Archive", uid: Self.otherArchiveUid)
        let otherInTrash = try insertOther(path: "Trash", uid: Self.otherTrashUid)

        // The view the stale request carries: the shown email, read before the reset.
        let shown = try #require(try await row(env))
        let preResetStamp = FolderResetGeneration.current()
        try await runReset(env)
        try await expectReseated(env)
        let replacement = try #require(try await row(env))

        // The user acts on the replacement: archive it, and press Undo while the
        // archive is in flight, so the Undo waits as a deferred successor.
        // No provider is registered, so the archive's own drain does nothing.
        await AccountManager.shared.move([replacement], to: "Archive")
        let forward = try #require(try await ops(env).first { $0.type == .move },
                                   "fixture: the archive of the replacement was not queued")
        try await env.pool.write { db in
            var op = forward
            op.status = PendingStatus.inFlight.rawValue
            try op.update(db)
        }
        let restored = await AccountManager.shared.undoMove(
            accountId: env.accountId, forwardDestinationPath: "Archive",
            members: [UndoMember(header: replacement)])
        #expect(restored == [replacement.id], "fixture: Undo of the replacement was refused")
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1,
                "fixture: the Undo was not deferred behind the in-flight archive")

        let refused = Mutex<[String]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: .messageMovesRefused, object: nil, queue: nil
        ) { note in
            refused.withLock { $0.append(contentsOf: note.object as? [String] ?? []) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // The stale request, naming the SHOWN email's id.
        let stamp = stampedBeforeReset ? preResetStamp : FolderResetGeneration.current()
        let outcome: RoleMoveAdmission = await FolderResetGeneration.$gestureStamp.withValue(stamp) {
            switch route {
            case .directRetarget, .directCancel:
                return await AccountManager.shared.move([shown], to: route.destination)
            case .coordinated:
                return await AccountManager.shared.performCoordinatedRoleMove(
                    ids: [shown.id], role: .trash,
                    expectedIdentities: [shown.id: ExpectedMessageIdentity(header: shown)!])
            case .batchedWithMemberAlreadyThere:
                return await AccountManager.shared.move([shown, otherInTrash], to: "Trash")
            case .batchedWithMovableMember:
                return await AccountManager.shared.move([shown, otherInArchive], to: "Trash")
            }
        }
        await AccountManager.shared.awaitWriteQueueDrain()
        for _ in 0..<200 where stampedBeforeReset && !refused.withLock({ $0.contains(env.headerId) }) {
            await Task.yield()
        }

        // Release the archive and drain everything to the wire.
        try await env.pool.write { db in
            var op = try #require(try PendingOperation.fetchOne(db, key: forward.id))
            op.status = PendingStatus.queued.rawValue
            try op.update(db)
        }
        try await drainToWire(env)
        await AccountManager.shared.awaitWriteQueueDrain()
        try await drainToWire(env)

        let replacementOnWire = "<\(Self.replacementRfc)>"
        let placement = "INBOX=\(env.server.messageIDs(in: "INBOX")) Archive=\(env.server.messageIDs(in: "Archive")) Trash=\(env.server.messageIDs(in: "Trash"))"
        // Non-vacuity: the archive really ran and the Undo really materialized,
        // so the replacement in INBOX is the Undo's work, not an archive that
        // never left.
        let leftover = try await ops(env)
        #expect(!leftover.contains { $0.id == forward.id },
                "\(route): the forward archive never finished: \(placement)")
        #expect(leftover.isEmpty, "\(route): the queue did not converge: \(leftover.map(\.type.rawValue))")
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0,
                "\(route): the Undo never materialized: \(placement)")
        if stampedBeforeReset {
            // A message back in INBOX by a real archive and Undo carries a new UID.
            #expect(!inboxUids(env).contains(Self.uid),
                    "\(route): the replacement never left INBOX on the server: UIDs \(inboxUids(env))")
        }
        if stampedBeforeReset {
            #expect(env.server.messageIDs(in: "INBOX") == [replacementOnWire],
                    "\(route): a request stamped before the reset changed the Undo of the replacement: \(placement)")
            #expect(outcome.failedIds.contains(env.headerId),
                    "\(route): the stale member was not refused as terminal: \(outcome.diagnosticSummary)")
            #expect(refused.withLock { $0.contains(env.headerId) },
                    "\(route): the refused member was not reported, so its hidden row never returns")
        } else {
            let undoTarget = route == .directCancel ? "Archive" : "Trash"
            #expect(env.server.messageIDs(in: undoTarget).contains(replacementOnWire),
                    "\(route) control: a request stamped after the reset did not change the Undo: \(placement)")
        }
        if route == .batchedWithMovableMember {
            #expect(env.server.messageIDs(in: "Trash").contains("<\(Self.otherArchiveRfc)>"),
                    "the unaffected member of the batch did not move: \(placement)")
        }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()
        await finish(env)
    }

    @Test("""
    A reply-draft id (extra colons after the folder) is refused by a stale stamp only when its own \
    folder was reset; in a folder that was not reset it is never refused as stale
    """, arguments: [true, false])
    func replyDraftShapedIdIsJudgedByItsOwnFolder(folderWasReset: Bool) async throws {
        let env = try makeEnv(accountId: "frg-draft-id-\(folderWasReset)")
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        clearOverlay()
        try FolderEpochTestFixture.insertFolder(
            accountId: env.accountId, path: "Drafts", role: .drafts, pool: env.pool,
            lastKnownUidValidity: Self.newEpoch)
        let path = folderWasReset ? "INBOX" : "Drafts"
        let messageId = "draft-reply:\(env.accountId):reply-source@example.com"
        var header = MessageHeader(
            messageId: messageId, subject: "draft", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com",
            date: Date(), snippet: "draft",
            folderId: "\(env.accountId):\(path)", accountId: env.accountId, folderPath: path,
            isInInbox: false)
        header.headerComplete = true
        let toInsert = header
        try await env.pool.write { db in try toInsert.insert(db) }
        #expect(header.id.split(separator: ":").count > 3, "fixture: the id is not reply-draft shaped")

        let stale = FolderResetGeneration.current()
        FolderResetGeneration.recordReset(folderId: env.inboxFolderId)
        let outcome = await FolderResetGeneration.$gestureStamp.withValue(stale) {
            await AccountManager.shared.move([header], to: "Trash")
        }
        await AccountManager.shared.awaitWriteQueueDrain()
        if folderWasReset {
            #expect(outcome.failedIds.contains(header.id),
                    "a stale request on a reset folder was not refused: \(outcome.diagnosticSummary)")
        } else {
            #expect(!outcome.failedIds.contains(header.id),
                    "a folder that was not reset refused the request as stale: \(outcome.diagnosticSummary)")
        }
        await finish(env)
    }

    @Test("A reset refuses only earlier stamps, only for its own folder, never unstamped work; the real reaction bumps once and a re-drive does not bump again")
    func generationScopeAndReDrive() async throws {
        let before = FolderResetGeneration.current()
        FolderResetGeneration.recordReset(folderId: "frg-scope:INBOX")
        let after = FolderResetGeneration.current()
        #expect(after > before)
        FolderResetGeneration.$gestureStamp.withValue(before) {
            #expect(FolderResetGeneration.refuses(folderId: "frg-scope:INBOX"))
            #expect(!FolderResetGeneration.refuses(folderId: "frg-scope:Archive"), "a reset refused another folder")
            #expect(FolderResetGeneration.refuses(headerId: "frg-scope:INBOX:101", accountId: "frg-scope"))
            #expect(!FolderResetGeneration.refuses(headerId: "frg-scope:Archive:101", accountId: "frg-scope"),
                    "an id in a folder that was not reset was refused")
            #expect(!FolderResetGeneration.refuses(headerId: "frg-scope:INBOX:101", accountId: "frg-scope-other"),
                    "a reset refused an id judged for another account")
            #expect(!FolderResetGeneration.refuses(
                headerId: "frg-scope:Drafts:draft-reply:frg-scope:a@example.com", accountId: "frg-scope"),
                    "a reply-draft id in a folder that was not reset was refused")
        }
        FolderResetGeneration.$gestureStamp.withValue(after) {
            #expect(!FolderResetGeneration.refuses(folderId: "frg-scope:INBOX"), "a post-reset gesture was refused")
        }
        #expect(!FolderResetGeneration.refuses(folderId: "frg-scope:INBOX"), "unstamped work was refused")

        let env = try makeEnv(accountId: "frg-redrive")
        let beforeReset = FolderResetGeneration.current()
        try await runReset(env)
        let afterReset = FolderResetGeneration.current()
        #expect(afterReset > beforeReset, "the real reaction did not bump the folder's generation")
        FolderResetGeneration.$gestureStamp.withValue(beforeReset) {
            #expect(FolderResetGeneration.refuses(folderId: env.inboxFolderId))
        }
        // The idempotent re-drive of step 5 (flag already cleared, epoch already
        // fresh) must not bump: gestures taken after the real reset stay admissible.
        let stamped = await AccountManager.shared.uidValidityResetStampFreshEpoch(
            accountId: env.accountId, folderPath: "INBOX", folderId: env.inboxFolderId,
            fresh: UInt32(Self.newEpoch))
        #expect(stamped, "fixture: the re-drive's stamp step did not succeed")
        #expect(FolderResetGeneration.current() == afterReset, "an idempotent re-drive bumped the generation again")
        await finish(env)
    }
}
