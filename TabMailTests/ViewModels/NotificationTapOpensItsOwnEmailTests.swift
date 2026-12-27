/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
import UserNotifications
@testable import TabMail

/// A tap on a new email's notification opens that email while it is staged but not yet stored
/// (ADR-IOS-049). An IMAP UID counts per folder, so another folder can hold a different email with
/// the same number: that one is never shown, fetched or marked read. Gmail and Outlook ids name one
/// email in every folder, so there a copy found in another folder is the same email, moved.
@Suite("A notification tap opens its own email, never another folder's with the same number", .serialized, .processGlobalState)
@MainActor
struct NotificationTapOpensItsOwnEmailTests {

    /// Where the tap finds the app.
    nonisolated enum Start: CaseIterable, Sendable {
        /// The push is in the staged snapshot when the tap arrives: the page opens with its header.
        case running
        /// Nothing is staged yet: the page opens as a skeleton, and the snapshot comes while it waits.
        case cold
    }

    /// Which of the page's two tasks reaches the lookup first.
    nonisolated enum First: CaseIterable, Sendable { case load, markRead }

    nonisolated static let number = "500"

    private struct Fixture {
        let pool: DatabasePool
        let accountId: String
        let pushed: StagedInboxRow
        let archived: MessageHeader
        let dir: URL
        let previous: AppDatabase?
        let afterHeaderMiss: AfterHeaderMiss

        @MainActor func finish() {
            NSEDataBridge.latestStagedRows.withLock { $0 = [] }
            NSEDataBridge.latestStagedBodies.withLock { $0 = [:] }
            AccountManager.shared.removeOverlayEntries(ids: [pushed.headerId, archived.id])
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
    }

    /// Runs a test's step inside the lookup's own read: when it asks for the account, right after the email's
    /// row was not found. The read's snapshot stands by then, so it can't see what the step stores.
    private final class AfterHeaderMiss: @unchecked Sendable {
        private let lock = NSLock()
        private var headerId = ""
        private var step: (@Sendable () -> Void)?

        func arm(_ headerId: String, _ step: @escaping @Sendable () -> Void) {
            lock.withLock { (self.headerId, self.step) = (headerId, step) }
        }

        /// `asked`: this read has looked for the email's row.
        func ran(_ sql: String, asked: inout Bool) {
            if sql.hasPrefix("BEGIN") { asked = false }
            let due = lock.withLock { () -> (@Sendable () -> Void)? in
                guard step != nil else { return nil }
                if sql.contains("FROM \"messageHeader\""), sql.contains("'" + headerId + "'") { asked = true }
                guard asked, sql.contains("FROM \"account\"") else { return nil }
                defer { step = nil }
                return step
            }
            due?()
        }
    }

    /// An unread email stored in the Archive, and a pushed inbox email under the same number.
    private func makeFixture(_ provider: AccountProvider) async throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tap-own-email-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let afterHeaderMiss = AfterHeaderMiss()
        config.prepareDatabase { db in
            var asked = false
            db.trace(options: .statement) { event in afterHeaderMiss.ran(event.expandedDescription, asked: &asked) }
        }
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        NSEDataBridge.latestStagedBodies.withLock { $0 = [:] }
        let accountId = "tap-" + UUID().uuidString.lowercased()
        let epoch: Int? = provider == .gmail || provider == .outlook ? nil : 7
        let archived = try await pool.write { db -> MessageHeader in
            var account = Account(emailAddress: accountId + "@example.com", displayName: "Account", provider: provider)
            account.id = accountId
            try account.insert(db)
            for (path, role) in [("INBOX", FolderRole.inbox), ("Archive", .archive)] {
                var folder = Folder(name: path, path: path, role: role, accountId: accountId)
                folder.lastKnownUidValidity = epoch
                try folder.insert(db)
            }
            var archived = MessageHeader(
                messageId: Self.number, subject: "Archived", from: "Other", fromAddress: "other@example.com",
                to: "me@example.com", date: Date(), snippet: "", folderId: accountId + ":Archive",
                accountId: accountId, folderPath: "Archive", isInInbox: false)
            archived.headerComplete = true
            archived.rfc822MessageId = "<archived-" + accountId + "@example.com>"
            archived.observedUidValidity = epoch
            try archived.insert(db)
            return archived
        }
        return Fixture(
            pool: pool, accountId: accountId, pushed: staged(accountId, "INBOX", subject: "Pushed", epoch: epoch),
            archived: archived, dir: dir, previous: previous, afterHeaderMiss: afterHeaderMiss)
    }

    private func staged(_ accountId: String, _ folderPath: String, subject: String, epoch: Int? = nil) -> StagedInboxRow {
        var row = StagedInboxRow(
            accountId: accountId, folderPath: folderPath, messageId: Self.number,
            rfc822MessageId: "<pushed-" + accountId + "@example.com>", threadId: nil, inReplyTo: nil, references: [],
            subject: subject, senderName: "Sender", senderAddress: "sender@example.com", to: "me@example.com",
            snippet: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false, isReplied: false,
            isForwarded: false, actionTag: nil, summaryBlurb: nil)
        row.observedUidValidity = epoch
        return row
    }

    private func notification(for fixture: Fixture) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        EmailNotificationBuilder.fill(
            content,
            signal: .init(senderName: "Sender", subject: fixture.pushed.subject),
            accountId: fixture.accountId, messageId: Self.number,
            rfc822MessageId: fixture.pushed.rfc822MessageId, observedUidValidity: fixture.pushed.observedUidValidity)
        return content
    }

    /// The page a tap on the pushed email's notification opens, through the app's own link.
    private func tap(_ fixture: Fixture, fetches: Fetches) throws -> MessageDetailViewModel {
        let content = notification(for: fixture)
        // The link the tap handler makes (`tapHandlerMakesTheLink`). The handler itself also tells the test
        // host's own window, which opens a second page for this email in the middle of the test.
        guard case .message(let id, let accountId, let rfc822MessageId)? = NotificationDelegate.nseMessageDeepLink(from: content.userInfo)?.link else {
            throw TapLost()
        }
        let openId = MessageDetailViewModel.notificationOpenId(
            messageId: id, accountId: accountId, rfc822MessageId: rfc822MessageId, stagedRows: NSEDataBridge.latestStagedRows.withLock { $0 })
        let page = MessageDetailViewModel(messageId: openId, dbPool: fixture.pool, fetchBodyOverride: { message in
            fetches.record(message.id)
        }, expectedRfc822MessageId: rfc822MessageId)
        page._tapResolvePollMsOverride = 10
        return page
    }

    private struct TapLost: Error {}

    private typealias Told = Fetches

    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var ids: [String] { lock.withLock { asked } }
        func record(_ id: String) { lock.withLock { asked.append(id) } }
    }

    /// Notes when the tapped email leaves the staged list, for a failure's message: a merge replaces the
    /// whole list, so the bystander goes with it; a folder's reset takes only that folder's rows.
    private final class StagedListWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var noted: String?
        private var watching: Task<Void, Never>?
        var report: String { lock.withLock { noted ?? "the staged list still held the email" } }

        init(_ fixture: Fixture, bystander: StagedInboxRow) {
            let (pushedId, bystanderId, pool) = (fixture.pushed.headerId, bystander.headerId, fixture.pool)
            let start = ContinuousClock.now
            watching = Task.detached { [weak self] in
                while !Task.isCancelled {
                    let ids = NSEDataBridge.latestStagedRows.withLock { $0.map(\.headerId) }
                    if !ids.contains(pushedId) {
                        let stored = try? await pool.read { db in try MessageHeader.fetchOne(db, key: pushedId) != nil }
                        let by = ids.contains(bystanderId) ? "a folder's reset" : "a merge, or a new list"
                        self?.note("the staged list lost the email after \(ContinuousClock.now - start), by \(by); stored then: \(stored.map(String.init) ?? "unknown")")
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
        }

        private func note(_ text: String) { lock.withLock { noted = text } }
        func stop() { watching?.cancel() }
    }

    private func publish(_ rows: [StagedInboxRow]) {
        NSEDataBridge.latestStagedRows.withLock { $0 = rows }
    }

    @Test("Opened before the email is stored: the page shows it, and only it is read",
          arguments: [AccountProvider.imap, .icloud], Start.allCases)
    func opensAndReadsTheTappedEmail(_ provider: AccountProvider, start: Start) async throws {
        for first in First.allCases {
            let fixture = try await makeFixture(provider)
            defer { fixture.finish() }
            let fetches = Fetches()
            let bystander = staged("bystander", "INBOX", subject: "Bystander")
            if start == .running { publish([fixture.pushed, bystander]) }
            let watch = start == .running ? StagedListWatch(fixture, bystander: bystander) : nil
            defer { watch?.stop() }
            let page = try tap(fixture, fetches: fetches)
            #expect(page.message?.subject == (start == .running ? "Pushed" : nil), "\(first): the first frame")

            // The page's two tasks; the snapshot arrives while a cold page waits.
            async let staging: Void = publishSoon(fixture, start: start)
            switch first {
            case .load:
                await page.loadBody()
                #expect(page.message?.subject == "Pushed", "\(first): on screen after the load; \(watch?.report ?? "cold")")
                await page.markReadOnOpenIfNeeded()
            case .markRead:
                // The queued read write waits for the load. It runs the merge first, which here
                // finds an empty staging file and empties the snapshot without storing the email.
                let held = await holdWrites()
                defer { held.finish() }
                await page.markReadOnOpenIfNeeded()
                #expect(page.message?.subject == "Pushed", "\(first): on screen after the read; \(watch?.report ?? "cold")")
                await page.loadBody()
            }
            await staging
            await AccountManager.shared.awaitWriteQueueDrain()

            #expect(page.message?.id == fixture.pushed.headerId, "\(first): on screen")
            #expect(page.message?.isRead == true, "\(first): the opened email shows as read")
            #expect(!page.messageNotFound, "\(first): \(watch?.report ?? "cold")")
            let fetched = fetches.ids
            #expect(!fetched.contains(fixture.archived.id), "\(first): fetched \(fetched)")
            let archivedId = fixture.archived.id
            let (archived, queued) = try await fixture.pool.read { db in
                (try MessageHeader.fetchOne(db, key: archivedId), try PendingOperation.fetchAll(db))
            }
            #expect(archived?.isRead == false, "\(first): the other folder's email stays unread")
            #expect(!queued.contains { $0.folderPath == "Archive" }, "\(first): nothing is sent for the other folder")

            // The merge stores the email: the same page reads it from the database now.
            publish([])
            var stored = fixture.pushed.toMessageHeader()
            stored.subject = "Pushed, stored"
            stored.headerComplete = true
            let row = stored
            try await fixture.pool.write { db in try row.insert(db) }
            await page.refetchBody()
            #expect(page.message?.id == fixture.pushed.headerId, "\(first): on screen once stored")
            #expect(page.message?.subject == "Pushed, stored", "\(first): the stored email")
        }
    }

    /// Queued writes wait until the returned stream is finished.
    private func holdWrites() async -> AsyncStream<Void>.Continuation {
        let (stream, held) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        return held
    }

    @Test("With the email in the staging file, as on a phone: the merge stores it, and only it is read",
          arguments: [AccountProvider.imap, .icloud], First.allCases)
    func mergeStoresTheTappedEmail(_ provider: AccountProvider, first: First) async throws {
        let fixture = try await makeFixture(provider)
        defer { fixture.finish() }
        let staging = try makeStagingFile(fixture)
        defer { TestDatabaseTeardown.closeThenUnlinkNow(queue: staging.queue, directory: staging.dir) }
        let fetches = Fetches()
        let page = try tap(fixture, fetches: fetches)

        // The merge starts while the page waits for the tapped email. It publishes the staged
        // email, then stores it. The read write runs after the page has loaded.
        let held = await holdWrites()
        defer { held.finish() }
        async let merging: Void = mergeSoon(staging.path)
        switch first {
        case .load:
            await page.loadBody()
            await page.markReadOnOpenIfNeeded()
        case .markRead:
            await page.markReadOnOpenIfNeeded()
            await page.loadBody()
        }
        #expect(page.message?.id == fixture.pushed.headerId, "on screen")
        await merging
        held.finish()
        await AccountManager.shared.awaitWriteQueueDrain()
        await page.refetchBody()

        #expect(page.message?.id == fixture.pushed.headerId, "on screen once stored")
        #expect(page.message?.isRead == true, "the opened email shows as read")
        #expect(!page.messageNotFound)
        let fetched = fetches.ids
        #expect(!fetched.contains(fixture.archived.id), "fetched \(fetched)")
        let (pushedId, archivedId) = (fixture.pushed.headerId, fixture.archived.id)
        let (stored, archived, queued) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: pushedId), try MessageHeader.fetchOne(db, key: archivedId),
             try PendingOperation.fetchAll(db))
        }
        #expect(stored?.isRead == true, "the merge stored the tapped email, and it is marked read")
        #expect(archived?.isRead == false, "the other folder's email stays unread")
        #expect(queued.map(\.folderPath) == ["INBOX"], "only the tapped email's read goes to the server")
    }

    /// A staging file with the pushed email, as the notification extension leaves it.
    private func makeStagingFile(_ fixture: Fixture) throws -> (path: String, queue: DatabaseQueue, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tap-staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try DatabaseQueue(path: path)
        let (row, now) = (fixture.pushed, Date().timeIntervalSince1970)
        try queue.write { db in
            // The extension adds this column itself (`NSEStagingDB.ensureObservedUidValidityColumn`).
            if try !db.columns(in: "nse_processed_message").contains(where: { $0.name == "observedUidValidity" }) {
                try db.execute(sql: "ALTER TABLE nse_processed_message ADD COLUMN observedUidValidity INTEGER")
            }
            try db.execute(sql: """
                INSERT INTO nse_processed_message
                    (id, accountId, accountEmail, provider, messageId, rfc822MessageId, folderPath, subject,
                     senderName, senderEmail, snippet, date, processedAt, aiCompleted, notified,
                     observedUidValidity, populated)
                VALUES (?, ?, ?, 'imap_new_mail', ?, ?, ?, ?, 'Sender', 'sender@example.com', '', ?, ?, 0, 1, ?, 1)
                """, arguments: [
                    row.accountId + ":" + row.messageId, row.accountId, row.accountId + "@example.com",
                    row.messageId, row.rfc822MessageId, row.folderPath, row.subject, now, now,
                    row.observedUidValidity
                ])
        }
        return (path, queue, dir)
    }

    private func mergeSoon(_ stagingPath: String) async {
        try? await Task.sleep(for: .milliseconds(60))
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: stagingPath)
    }

    private func publishSoon(_ fixture: Fixture, start: Start) async {
        guard start == .cold else { return }
        try? await Task.sleep(for: .milliseconds(60))
        publish([fixture.pushed])
    }

    nonisolated enum Server: CaseIterable, Sendable { case notConnected, refuses, neverAnswers }

    /// When the email is stored: during the lookup's database read, or between it and the look at the pushed copies.
    nonisolated enum Moment: CaseIterable, Sendable { case insideTheRead, afterTheRead }

    nonisolated static let lookups: [(server: Server, first: First)] = Server.allCases.flatMap { server in
        First.allCases.map { (server: server, first: $0) }
    }

    @Test("The email is stored in the middle of the page's own lookup: the page finds it without the server, and marks it read",
          arguments: lookups, Moment.allCases)
    func storedDuringALookup(_ lookup: (server: Server, first: First), at moment: Moment) async throws {
        let (server, first) = lookup
        let fixture = try await makeFixture(.imap)
        defer { fixture.finish() }
        let answer = OneShotGate()
        defer { answer.open() }
        let mail = MockEmailProvider(staleWindowMode: .uid)
        if server == .refuses { await mail.refuseListings() }
        if server == .neverAnswers { await mail.setFetchMessagesHook { _ in await answer.wait() } }
        if server != .notConnected {
            await AccountManager.shared.registerProviderForTesting(accountId: fixture.accountId, provider: mail)
        }
        let fetches = Fetches()
        let page = MessageDetailViewModel(
            messageId: fixture.pushed.headerId, dbPool: fixture.pool,
            fetchBodyOverride: { message in fetches.record(message.id) })
        try #require(page.message == nil, "control: the page starts empty, so both ways look the email up")
        // Another folder's pushed email with the same number stands first in the list.
        publish([staged(fixture.accountId, "Projects", subject: "Other", epoch: 7), fixture.pushed])
        var arriving = fixture.pushed.toMessageHeader()
        arriving.headerComplete = true
        let (row, pool) = (arriving, fixture.pool)
        // As the merge does it: the row is stored, then its staged copy goes. Once.
        let stored = Told()
        let store: @Sendable () -> Void = {
            guard stored.ids.isEmpty, (try? pool.write({ db in try row.insert(db) })) != nil else { return }
            stored.record(row.id)
            NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        }
        switch moment {
        case .insideTheRead:
            // On another thread: the read holds this one, and a write may not start inside a read.
            fixture.afterHeaderMiss.arm(row.id) {
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread { store(); done.signal() }
                done.wait()
            }
        case .afterTheRead:
            page._displayReadHook = { point in if point == .resolveStagedLook { store() } }
        }
        let held = await holdWrites()
        defer { held.finish() }
        let opening = Task { @MainActor in
            if first == .markRead { await page.markReadOnOpenIfNeeded() }
            await page.loadBody()
        }
        for _ in 0..<300 where page.message == nil && !page.messageNotFound {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stored.ids == [row.id], "control: the email was stored during the lookup")
        #expect(page.message?.id == fixture.pushed.headerId, "shown while the server says nothing")
        #expect(!page.messageNotFound)
        answer.open()
        await opening.value
        if first == .load { await page.markReadOnOpenIfNeeded() }
        #expect(page.message?.isRead == true)
        await AccountManager.shared.unregisterProviderForTesting(accountId: fixture.accountId)
        held.finish()
        await AccountManager.shared.awaitWriteQueueDrain()

        let fetched = fetches.ids
        #expect(!fetched.contains(fixture.archived.id), "fetched \(fetched)")
        let (pushedId, archivedId) = (fixture.pushed.headerId, fixture.archived.id)
        let (kept, archived, queued) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: pushedId), try MessageHeader.fetchOne(db, key: archivedId),
             try PendingOperation.fetchAll(db))
        }
        #expect(kept?.isRead == true)
        #expect(archived?.isRead == false, "the other folder's email stays unread")
        #expect(queued.map(\.type) == [.markRead], "one read goes to the server")
        #expect(queued.map(\.folderPath) == ["INBOX"])
        #expect(queued.map(\.messageIds) == [[Self.number]])
    }

    @Test("The tap handler stores the link these tests open, and tells the running app the same email")
    func tapHandlerMakesTheLink() async throws {
        let fixture = try await makeFixture(.imap)
        defer { fixture.finish() }
        let content = notification(for: fixture)
        guard case .message(let id, let accountId, let rfc822MessageId)? = NotificationDelegate.nseMessageDeepLink(from: content.userInfo)?.link else {
            throw TapLost()
        }
        let (stored, told) = await tapThroughTheHandler(content, openId: MessageDetailViewModel.notificationOpenId(
            messageId: id, accountId: accountId, rfc822MessageId: rfc822MessageId, stagedRows: []))
        guard case .message(let storedId, let storedAccount, _)? = stored else { throw TapLost() }
        #expect(storedId == Self.number && storedAccount == fixture.accountId)
        #expect(id == storedId && accountId == storedAccount)
        #expect(told == [Self.number, fixture.accountId])
    }

    /// The app's own tap handler. The test host's window hears it too, and is told at once to close the page
    /// (`openId`) again, before it is drawn: that page would mark the email read and run a merge of its own.
    private func tapThroughTheHandler(
        _ content: UNNotificationContent, openId: String
    ) async -> (stored: PendingDeepLink?, told: [String]) {
        _ = PendingDeepLinkStore.consume()
        let told = Told()
        let observer = NotificationCenter.default.addObserver(
            forName: .proactiveNotificationTapped, object: nil, queue: nil
        ) { note in
            told.record(note.userInfo?["messageId"] as? String ?? "")
            told.record(note.userInfo?["accountId"] as? String ?? "")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let delegate = NotificationDelegate(readiness: { true }, action: { _, _, _, _ in })
        delegate.handleNotificationResponse(
            actionId: UNNotificationDefaultActionIdentifier, userInfo: content.userInfo) {}
        let stored = PendingDeepLinkStore.consume()
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .notificationTapUnresolved, object: nil, userInfo: ["messageId": openId])
                DispatchQueue.main.async { done.resume() }
            }
        }
        return (stored, told.ids)
    }

    @Test("Gmail and Outlook: the email found in another folder is the same one, moved",
          arguments: [AccountProvider.gmail, .outlook])
    func movedCopyStillOpens(_ provider: AccountProvider) async throws {
        let fixture = try await makeFixture(provider)
        defer { fixture.finish() }
        let page = MessageDetailViewModel(
            messageId: fixture.pushed.headerId, dbPool: fixture.pool, fetchBodyOverride: { _ in })
        await page.loadBody()
        #expect(page.message?.id == fixture.archived.id)
    }

    @Test("A pushed email under the same number in another folder is opened only where the id names one email",
          arguments: [AccountProvider.imap, .icloud, .gmail, .outlook])
    func stagedInAnotherFolder(_ provider: AccountProvider) async throws {
        let fixture = try await makeFixture(provider)
        defer { fixture.finish() }
        publish([fixture.pushed])
        // An id of a third folder, stored nowhere.
        let asked = MessageIdentity.headerId(accountId: fixture.accountId, folderPath: "Projects", messageId: Self.number)
        let archivedId = fixture.archived.id
        _ = try await fixture.pool.write { db in try MessageHeader.deleteOne(db, key: archivedId) }
        let page = MessageDetailViewModel(messageId: asked, dbPool: fixture.pool, fetchBodyOverride: { _ in })
        await page.loadBody()
        let sameEmail = provider == .gmail || provider == .outlook
        #expect(page.message?.id == (sameEmail ? fixture.pushed.headerId : nil))
        #expect(page.messageNotFound == !sameEmail)
    }

    @Test("An account that isn't stored any more: no other folder's email is opened")
    func unknownAccount() async throws {
        let fixture = try await makeFixture(.gmail)
        defer { fixture.finish() }
        publish([staged("gone", "INBOX", subject: "Pushed")])
        let page = MessageDetailViewModel(messageId: "gone:Projects:" + Self.number, dbPool: fixture.pool, fetchBodyOverride: { _ in })
        await page.loadBody()
        #expect(page.message == nil)
        #expect(page.messageNotFound)
    }
}

private extension MockEmailProvider {
    func refuseListings() { fetchMessagesThrows = URLError(.notConnectedToInternet) }
}
