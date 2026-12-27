/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
import UserNotifications
@testable import TabMail

/// A notification names its email by the provider's id. An IMAP number and an Outlook id change when the email moves,
/// and an inbox the server numbers anew gives its old numbers to other emails. The tap then finds the email by its
/// Message-ID, or lands on the inbox: it never opens, and never marks read, another email.
@Suite("A notification tap after its email moved", .serialized, .processGlobalState, .timeLimit(.minutes(10)))
@MainActor
struct NotificationTapAfterAMoveTests {

    // MARK: - The tap

    /// The page a tap on `userInfo` opens: the app's own handler, its link, and the page as
    /// `MailNavigationView.handleNotificationDeepLink` makes it (`navigationHandsOverTheMessageId`).
    private func page(byTapOn userInfo: [AnyHashable: Any], pool: DatabasePool) async -> MessageDetailViewModel? {
        guard case .message(let id, let accountId, let rfc822MessageId)? = await link(byTapOn: userInfo) else { return nil }
        let openId = MessageDetailViewModel.notificationOpenId(
            messageId: id, accountId: accountId, rfc822MessageId: rfc822MessageId,
            stagedRows: NSEDataBridge.latestStagedRows.withLock { $0 })
        let page = MessageDetailViewModel(
            messageId: openId, dbPool: pool, fetchBodyOverride: { _ in },
            expectedRfc822MessageId: rfc822MessageId)
        page._tapResolveWaitSecondsOverride = 0.05
        page._tapResolvePollMsOverride = 10
        return page
    }

    /// The test host's own window hears the tap too, and is told at once to close its page again, before it is drawn:
    /// that page would look the email up and mark it read as well.
    private func link(byTapOn userInfo: [AnyHashable: Any]) async -> PendingDeepLink? {
        _ = PendingDeepLinkStore.consume()
        let delegate = NotificationDelegate(readiness: { true }, action: { _, _, _, _ in })
        delegate.handleNotificationResponse(actionId: UNNotificationDefaultActionIdentifier, userInfo: userInfo) {}
        let link = PendingDeepLinkStore.consume()
        guard case .message(let id, let accountId, let rfc822MessageId)? = link else { return link }
        let hostPage = MessageDetailViewModel.notificationOpenId(
            messageId: id, accountId: accountId, rfc822MessageId: rfc822MessageId,
            stagedRows: NSEDataBridge.latestStagedRows.withLock { $0 })
        await withCheckedContinuation { done in
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .notificationTapUnresolved, object: nil, userInfo: ["messageId": hostPage])
                DispatchQueue.main.async { done.resume() }
            }
        }
        return link
    }

    /// What the tap shows once its page has loaded and marked its email read: the subject, or "Inbox".
    private func shown(byTapOn userInfo: [AnyHashable: Any], pool: DatabasePool) async throws -> String {
        guard let page = await page(byTapOn: userInfo, pool: pool) else { return "Inbox" }
        await page.loadBody()
        await page.markReadOnOpenIfNeeded()
        await AccountManager.shared.awaitWriteQueueDrain()
        guard let subject = page.message?.subject else {
            #expect(page.messageNotFound)
            return "Inbox"
        }
        return subject
    }

    // MARK: - With the app's own sync, against the mock mail server

    nonisolated enum Change: String, CaseIterable, Sendable { case none, movedAndBack, renumbered }

    private static func message(uid: Int, _ name: String) -> FakeIMAPServer.Message {
        let date = FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss Z", timeZone: .gmt)
            .string(from: Date().addingTimeInterval(-600))
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: Sam <sam@example.com>\r\n"
            + "To: Recipient <recipient@example.com>\r\nSubject: \(name)\r\nDate: \(date)\r\n"
            + "Message-ID: <\(name)@example.com>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nText of \(name).\r\n")
    }

    private static func tomorrow() -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(
            [.year, .month, .day], from: Date().addingTimeInterval(86_400))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    @Test("A due reminder's notification and a new reminder's open their email after the server gave it another number",
          arguments: Change.allCases)
    func opensAfterASync(_ change: Change) async throws {
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        defer { NetworkMonitor.setConnectedForTesting(wasConnected) }
        try await ForegroundStartEffectTests().withWorld { world in
            world.scheduler.stageTwoHook = nil
            world.server.setUidValidity(10, for: "INBOX")
            world.server.setMessages([Self.message(uid: 1, "Mine")], in: "INBOX")
            let account = try await world.addThroughSetup()
            #expect(await ForegroundStartEffectTests().eventually(seconds: 20) { world.inboxUIDs(account) == ["1"] })
            await AccountManager.shared.syncEngine.oneSyncAtATime(accountId: account.id) { @Sendable in }
            await AccountManager.shared.syncEngine.stopBackfillWorkerForTesting(accountId: account.id)
            let accountId = account.id
            let due = Self.tomorrow()
            try await world.pool.write { db in
                try db.execute(sql: """
                    UPDATE messageHeader SET actionTag = 'reply', reminderContent = 'Reply to Sam', reminderDate = ?
                    WHERE accountId = ? AND subject = 'Mine' AND isInInbox = 1
                    """, arguments: [due, accountId])
            }
            ReminderBuilder.invalidateCache()
            let list = await ReminderBuilder.buildReminderList()
            let header = try #require(try await world.pool.read { db in
                try MessageHeader.filter(Column("accountId") == accountId && Column("subject") == "Mine").fetchOne(db)
            })
            let reminder = try #require(list.first { $0.source == "message" && $0.messageId == header.id })
            let notifications = [
                ProactiveNotifyService.dueContent(for: reminder, fallbackLabel: "Upcoming"),
                ProactiveNotifyService.nudgeRequest(for: reminder, header: header).content,
            ]

            switch change {
            case .none: break
            case .movedAndBack:
                world.server.setMessages([Self.message(uid: 2, "Mine")], in: "INBOX")
            case .renumbered:
                world.server.setUidValidity(11, for: "INBOX")
                world.server.setMessages(
                    [Self.message(uid: 1, "Another email"), Self.message(uid: 2, "Mine")], in: "INBOX")
            }
            let expected = change == .renumbered ? ["Another email", "Mine"] : ["Mine"]
            let number = change == .none ? "1" : "2"
            let inbox = InboxViewModel(folders: [])
            var stored = false
            for _ in 0..<8 where !stored {
                await inbox.refreshSync()
                let rows = try await world.pool.read { db in
                    try MessageHeader.filter(Column("accountId") == accountId && Column("isInInbox") == true).fetchAll(db)
                }
                stored = rows.map(\.subject).sorted() == expected
                    // A sync that gives a stored email its new number leaves the proof of that number to the next one.
                    && rows.contains { $0.subject == "Mine" && $0.messageId == number && $0.observedUidValidity != nil }
                if !stored { try await Task.sleep(for: .milliseconds(500)) }
            }
            try #require(stored, "control: the sync stored the inbox as the server has it now")

            for notification in notifications {
                #expect(try await shown(byTapOn: notification.userInfo, pool: world.pool) == "Mine", "\(notification.title)")
            }
            let others = expected.filter { $0 != "Mine" }
            #expect(await ForegroundStartEffectTests().eventually(seconds: 5) {
                let unread = try? world.pool.read { db in
                    try MessageHeader.filter(Column("accountId") == accountId && Column("isRead") == false).fetchAll(db)
                }
                return unread?.map(\.subject) == others
            }, "the opened email is read, and only it")
        }
        await ActiveAIQueue.shared.clearForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
    }

    // MARK: - With stored rows

    /// Counts the finished lookups by Message-ID, and runs a step once, right after the next one.
    private final class Lookups: @unchecked Sendable {
        private let lock = NSLock()
        private var found = 0
        private var step: (@Sendable () -> Void)?
        var count: Int { lock.withLock { found } }

        func afterTheNext(_ step: @escaping @Sendable () -> Void) { lock.withLock { self.step = step } }

        func ran(_ sql: String) {
            guard sql.contains("INDEXED BY messageHeader_rfc822MessageId"), sql.contains("isInInbox = 1") else { return }
            let due = lock.withLock { () -> (@Sendable () -> Void)? in
                found += 1
                defer { step = nil }
                return step
            }
            due?()
        }
    }

    private struct Fixture {
        let pool: DatabasePool
        let accountId: String
        let otherAccountId: String
        let lookups: Lookups
        let dir: URL
        let previous: AppDatabase?
        static let epoch = 10

        @MainActor func finish() {
            NSEDataBridge.latestStagedRows.withLock { $0 = [] }
            _ = PendingDeepLinkStore.consume()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }

        /// Stores an unread email of the account; `rfc` nil: one without a Message-ID.
        @discardableResult
        func store(_ subject: String, id: String, rfc: String?, in path: String = "INBOX", ofOther: Bool = false) throws -> MessageHeader {
            let account = ofOther ? otherAccountId : accountId
            var header = MessageHeader(
                messageId: id, subject: subject, from: "Sam", fromAddress: "sam@example.com", to: "me@example.com",
                date: Date(), snippet: "", folderId: account + ":" + path, accountId: account, folderPath: path,
                isInInbox: path == "INBOX")
            header.headerComplete = true
            header.rfc822MessageId = rfc.map(EmailFilter.normalizeMessageId)
            header.observedUidValidity = Fixture.epoch
            let row = header
            try pool.writeWithoutTransaction { db in try row.insert(db) }
            return header
        }

        func isRead(_ header: MessageHeader) throws -> Bool? {
            let id = header.id
            return try pool.read { db in try MessageHeader.fetchOne(db, key: id)?.isRead }
        }

        func remove(_ header: MessageHeader) throws {
            let id = header.id
            _ = try pool.writeWithoutTransaction { db in try MessageHeader.deleteOne(db, key: id) }
        }
    }

    private func makeFixture(_ provider: AccountProvider) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tap-after-move-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lookups = Lookups()
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in db.trace(options: .profile) { lookups.ran($0.description) } }
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        let ids = ["tap-", "other-"].map { $0 + UUID().uuidString.lowercased() }
        try pool.writeWithoutTransaction { db in
            for id in ids {
                var account = Account(emailAddress: id + "@example.com", displayName: "Account", provider: provider)
                account.id = id
                try account.insert(db)
                for (path, role) in [("INBOX", FolderRole.inbox), ("Archive", .archive)] {
                    var folder = Folder(name: path, path: path, role: role, accountId: id)
                    folder.lastKnownUidValidity = Fixture.epoch
                    try folder.insert(db)
                }
            }
        }
        return Fixture(pool: pool, accountId: ids[0], otherAccountId: ids[1], lookups: lookups, dir: dir, previous: previous)
    }

    nonisolated static let mine = "<mine@example.com>"

    /// The new-email notification of the email that had the id "41" (`EmailNotificationBuilder.fill`).
    private func userInfo(_ fixture: Fixture, rfc: String? = mine) -> [AnyHashable: Any] {
        let content = UNMutableNotificationContent()
        EmailNotificationBuilder.fill(
            content, signal: .init(senderName: "Sam", subject: "Mine"), accountId: fixture.accountId,
            messageId: "41", rfc822MessageId: rfc, observedUidValidity: nil)
        return content.userInfo
    }

    @Test("An email moved away and back opens under its new id", arguments: [AccountProvider.imap, .outlook])
    func opensUnderItsNewId(_ provider: AccountProvider) async throws {
        let fixture = try makeFixture(provider)
        defer { fixture.finish() }
        let moved = try fixture.store("Mine", id: "42", rfc: Self.mine)
        #expect(try await shown(byTapOn: userInfo(fixture), pool: fixture.pool) == "Mine")
        #expect(await ForegroundStartEffectTests().eventually(seconds: 5) { (try? fixture.isRead(moved)) == true })
        #expect(fixture.lookups.count == 1, "one read by Message-ID for one tap")
    }

    @Test("With its email under the notified id, the tap opens it with no read by Message-ID and adds no wait")
    func rightNumberNeedsNoLookup() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        try fixture.store("Mine", id: "41", rfc: Self.mine)
        try fixture.store("Copy", id: "43", rfc: Self.mine)
        let page = try #require(await self.page(byTapOn: userInfo(fixture), pool: fixture.pool))
        // The wait for an email still arriving would show: it is far longer than the check below.
        page._tapResolveWaitSecondsOverride = 60
        let tapped = ContinuousClock.now
        await page.loadBody()
        #expect(tapped.duration(to: .now) < .seconds(20))
        #expect(page.message?.subject == "Mine")
        #expect(fixture.lookups.count == 0)
    }

    nonisolated enum Unclear: CaseIterable, Sendable { case gone, twoCopies, onlyArchived, onlyInAnotherAccount }

    @Test("When its email can't be found for certain, the tap lands on the inbox and marks nothing read",
          arguments: Unclear.allCases, [true, false])
    func unclearLandsOnTheInbox(_ unclear: Unclear, numberTaken: Bool) async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        var rows: [MessageHeader] = []
        // Another email under the notified number, with a Message-ID of its own and without one.
        if numberTaken { rows.append(try fixture.store("Another email", id: "41", rfc: unclear == .gone ? nil : "<other@example.com>")) }
        switch unclear {
        case .gone: break
        case .twoCopies:
            rows.append(try fixture.store("Copy 1", id: "5", rfc: Self.mine))
            rows.append(try fixture.store("Copy 2", id: "6", rfc: Self.mine))
        case .onlyArchived: rows.append(try fixture.store("Archived", id: "5", rfc: Self.mine, in: "Archive"))
        case .onlyInAnotherAccount: rows.append(try fixture.store("Elsewhere", id: "5", rfc: Self.mine, ofOther: true))
        }
        #expect(try await shown(byTapOn: userInfo(fixture), pool: fixture.pool) == "Inbox")
        for row in rows { #expect(try fixture.isRead(row) == false, "\(row.subject)") }
        let queued = try await fixture.pool.read { db in try PendingOperation.fetchCount(db) }
        #expect(queued == 0)
    }

    @Test("A notification without a Message-ID opens what its number finds, as before", arguments: [true, false])
    func olderNotification(numberFound: Bool) async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        try fixture.store("Mine", id: numberFound ? "41" : "42", rfc: Self.mine)
        #expect(try await shown(byTapOn: userInfo(fixture, rfc: nil), pool: fixture.pool) == (numberFound ? "Mine" : "Inbox"))
        #expect(fixture.lookups.count == 0)
    }

    @Test("An email replaced between the lookup and the page's own read is refused and stays unread")
    func replacedAfterTheLookup() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let row = try fixture.store("Mine", id: "42", rfc: Self.mine)
        let (pool, id) = (fixture.pool, row.id)
        fixture.lookups.afterTheNext {
            try? pool.writeWithoutTransaction { db in
                try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = 'other@example.com', subject = 'Another email' WHERE id = ?",
                               arguments: [id])
            }
        }
        #expect(try await shown(byTapOn: userInfo(fixture), pool: fixture.pool) == "Inbox")
        let subject = try await pool.read { db in try MessageHeader.fetchOne(db, key: id)?.subject }
        #expect(fixture.lookups.count == 1 && subject == "Another email", "control: replaced right after the lookup")
        #expect(try fixture.isRead(row) == false)
    }

    // MARK: - With an email the extension fetched and the app has not stored

    private func staged(_ fixture: Fixture, rfc: String?, subject: String, id: String = "41") -> StagedInboxRow {
        StagedInboxRow(
            accountId: fixture.accountId, folderPath: "INBOX", messageId: id, rfc822MessageId: rfc, threadId: nil,
            inReplyTo: nil, references: [], subject: subject, senderName: "Sam", senderAddress: "sam@example.com",
            to: "me@example.com", snippet: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: nil)
    }

    @Test("A pushed email not stored yet is on the page's first frame, whether it arrived before the tap or during it")
    func stagedEmailOpensAtOnce() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let row = staged(fixture, rfc: Self.mine, subject: "Mine")
        NSEDataBridge.latestStagedRows.withLock { $0 = [row] }
        let running = try #require(await page(byTapOn: userInfo(fixture), pool: fixture.pool))
        #expect(running.message?.subject == "Mine")
        #expect(running.messageId == row.headerId)
        await running.markReadOnOpenIfNeeded()
        #expect(running.message?.isRead == true)
        await AccountManager.shared.awaitWriteQueueDrain()

        // The page was made while nothing was staged; the staged email then finds it still waiting. It is put back:
        // writing the read mark merged the extension's own store, which is empty here, and that clears what was staged.
        NSEDataBridge.latestStagedRows.withLock { $0 = [row] }
        let sentinel = MessageDetailViewModel.notificationOpenId(
            messageId: "41", accountId: fixture.accountId, rfc822MessageId: Self.mine, stagedRows: [])
        let waiting = MessageDetailViewModel(
            messageId: sentinel, dbPool: fixture.pool, fetchBodyOverride: { _ in }, expectedRfc822MessageId: Self.mine)
        #expect(waiting.message?.subject == "Mine", "the first frame of a page that carries the Message-ID")
        #expect(fixture.lookups.count == 0)
    }

    @Test("Another pushed email under the notified number is never shown, before the tap or while it waits")
    func stagedEmailOfAnotherMessageId() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let other = staged(fixture, rfc: "<other@example.com>", subject: "Another email")
        NSEDataBridge.latestStagedRows.withLock { $0 = [other] }
        let openId = MessageDetailViewModel.notificationOpenId(
            messageId: "41", accountId: fixture.accountId, rfc822MessageId: Self.mine, stagedRows: [other])
        #expect(openId.hasPrefix(MessageDetailViewModel.notificationTapIdPrefix))
        let page = await page(byTapOn: userInfo(fixture), pool: fixture.pool)
        #expect(page != nil && page?.message == nil)
        #expect(await MessageDetailViewModel.resolveProviderTap(
            "41", accountId: fixture.accountId, rfc822MessageId: Self.mine, waitSeconds: 0.05, pollMs: 10) == nil)

        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        let waiting = MessageDetailViewModel(
            messageId: openId, dbPool: fixture.pool, fetchBodyOverride: { _ in }, observeNotifications: true,
            expectedRfc822MessageId: Self.mine)
        for (rows, subject) in [([other], nil), ([staged(fixture, rfc: Self.mine, subject: "Mine")], "Mine")] as [([StagedInboxRow], String?)] {
            NSEDataBridge.latestStagedRows.withLock { $0 = rows }
            NotificationCenter.default.post(name: .messagesStaged, object: nil)
            if subject == nil {
                try await Task.sleep(for: .milliseconds(300))
            } else {
                #expect(await ForegroundStartEffectTests().eventually(seconds: 5) { waiting.message != nil })
            }
            #expect(waiting.message?.subject == subject)
        }
    }

    /// An inbox the server numbered anew: the pushed email has the number of another one the app still stores.
    @Test("A pushed email's tap never shows or marks read another email stored under its number", arguments: [true, false])
    func anotherEmailStoredUnderTheNumber(marksFirst: Bool) async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let other = try fixture.store("Another email", id: "41", rfc: "<other@example.com>")
        let row = staged(fixture, rfc: Self.mine, subject: "Mine")
        try #require(row.headerId == other.id, "control: both have one address")
        NSEDataBridge.latestStagedRows.withLock { $0 = [row] }
        let page = try #require(await page(byTapOn: userInfo(fixture), pool: fixture.pool))
        #expect(page.message?.subject == "Mine", "the first frame")
        if marksFirst { await page.markReadOnOpenIfNeeded() }
        await page.loadBody()
        if !marksFirst { await page.markReadOnOpenIfNeeded() }
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(page.message?.subject != "Another email")
        #expect(try fixture.isRead(other) == false)
        let queued = try await fixture.pool.read { db in try PendingOperation.fetchCount(db) }
        #expect(queued == 0)
    }

    @Test("A page opened from a search result takes no pushed email")
    func searchedPageTakesNoPushedEmail() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let row = staged(fixture, rfc: "<other@example.com>", subject: "Another email")
        let searched = MessageDetailViewModel(
            messageId: row.headerId, dbPool: fixture.pool, fetchBodyOverride: { _ in }, observeNotifications: true,
            expectedObservedUidValidity: Fixture.epoch)
        let plain = MessageDetailViewModel(
            messageId: row.headerId, dbPool: fixture.pool, fetchBodyOverride: { _ in }, observeNotifications: true)
        NSEDataBridge.latestStagedRows.withLock { $0 = [row] }
        NotificationCenter.default.post(name: .messagesStaged, object: nil)
        #expect(await ForegroundStartEffectTests().eventually(seconds: 5) { plain.message != nil }, "control")
        try await Task.sleep(for: .milliseconds(300))
        #expect(searched.message == nil)
    }

    /// Two emails can carry one Message-ID: one message delivered twice, or one moved away and back whose old row is
    /// still stored.
    @Test("A tap waits for the notified email that is still arriving before it takes another inbox email with its Message-ID",
          arguments: [true, false])
    func arrivingEmailComesFirst(arrives: Bool) async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let older = try fixture.store("The older one", id: "40", rfc: Self.mine)
        let page = try #require(await self.page(byTapOn: userInfo(fixture), pool: fixture.pool))
        page._tapResolveWaitSecondsOverride = arrives ? 5 : 0.05
        let opened = Task { await page.markReadOnOpenIfNeeded() }
        try await Task.sleep(for: .milliseconds(200))
        if arrives {
            let row = staged(fixture, rfc: Self.mine, subject: "Mine")
            NSEDataBridge.latestStagedRows.withLock { $0 = [row] }
        }
        await opened.value
        await AccountManager.shared.awaitWriteQueueDrain()
        #expect(page.message?.subject == (arrives ? "Mine" : "The older one"))
        let olderIsRead = try fixture.isRead(older)
        #expect(olderIsRead == !arrives)
    }

    @Test("A page whose found email is not readable yet takes it from the next pushed emails, and no other one")
    func foundEmailArrivesWithAPush() async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let row = try fixture.store("Mine", id: "42", rfc: Self.mine)
        fixture.lookups.afterTheNext { try? fixture.remove(row) }
        let sentinel = MessageDetailViewModel.notificationOpenId(
            messageId: "41", accountId: fixture.accountId, rfc822MessageId: Self.mine, stagedRows: [])
        let page = MessageDetailViewModel(
            messageId: sentinel, dbPool: fixture.pool, fetchBodyOverride: { _ in }, observeNotifications: true,
            expectedRfc822MessageId: Self.mine)
        await page.markReadOnOpenIfNeeded()
        try #require(page.messageId == row.id && page.message == nil, "control: found, then not readable")

        for (rfc, subject) in [("<other@example.com>", nil), (Self.mine, "Mine")] as [(String, String?)] {
            let pushed = staged(fixture, rfc: rfc, subject: subject ?? "Another email", id: "42")
            NSEDataBridge.latestStagedRows.withLock { $0 = [pushed] }
            NotificationCenter.default.post(name: .messagesStaged, object: nil)
            if subject == nil {
                try await Task.sleep(for: .milliseconds(300))
            } else {
                #expect(await ForegroundStartEffectTests().eventually(seconds: 5) { page.message != nil })
            }
            #expect(page.message?.subject == subject)
        }
    }

    // MARK: - What a notification carries

    @Test("A notification carries its email's Message-ID, and none when the email has no usable one")
    func carriesTheMessageId() throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        let key = EmailNotificationBuilder.rfc822MessageIdUserInfoKey
        #expect(userInfo(fixture)[key] as? String == "mine@example.com")
        for unusable in [nil, "", "  ", "<broken@example.com"] {
            #expect(userInfo(fixture, rfc: unusable)[key] == nil, "\(unusable ?? "nil")")
        }

        var header = try fixture.store("Mine", id: "41", rfc: Self.mine)
        header.actionTag = .reply
        let reply = try #require(AccountManager.replyRequest(for: header))
        #expect(reply.content.userInfo[key] as? String == "mine@example.com")
        // While its move into the inbox is pending the notification names no email, so none by Message-ID either.
        header.folderPath = "Archive"
        try #require(header.notifiedEmail == nil, "control")
        let moving = try #require(AccountManager.replyRequest(for: header))
        #expect(moving.content.userInfo[key] == nil)
    }

    @Test("The running app hears the Message-ID with the tap, from an email's notification and from a reminder's",
          arguments: [true, false])
    func runningAppHearsIt(reminder: Bool) async throws {
        let fixture = try makeFixture(.imap)
        defer { fixture.finish() }
        var info = userInfo(fixture)
        if reminder { info["hash"] = "m:hash"; info["source"] = "message" }
        let heard = Mutex<[String]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: .proactiveNotificationTapped, object: nil, queue: nil
        ) { note in
            let value = note.userInfo?[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] as? String ?? "none"
            heard.withLock { $0.append(value) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard case .message(_, _, let stored)? = await link(byTapOn: info) else {
            Issue.record("the tap stores a link to an email")
            return
        }
        #expect(stored == "mine@example.com")
        #expect(heard.withLock { $0 } == ["mine@example.com"])
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("The navigation hands the Message-ID to the page of the tapped email, and only to it")
    func navigationHandsOverTheMessageId() throws {
        let navigation = try Self.source("TabMail/Views/MailNavigationView.swift")
        for line in [
            "case .message(let id, let accountId, let rfc822MessageId):",
            "info[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] = rfc822MessageId handleNotificationDeepLink(info)",
            "let rfc822MessageId = userInfo?[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] as? String",
            "accountId: accountId, rfc822MessageId: rfc822MessageId, stagedRows:",
            "notificationRfc822MessageId = rfc822MessageId selectedMessageId = openId",
            "expectedRfc822MessageId: messageId == notificationOpenedId ? notificationRfc822MessageId : nil,",
            "messageId: openedMessage.currentId(for: messageId), expectedRfc822MessageId: expectedRfc822MessageId,",
        ] {
            #expect(navigation.components(separatedBy: line).count == 2, "\(line)")
        }
    }

    /// The value stands in the notification alone, so it goes when the notification goes; the buttons never read it.
    @Test("Only the notification, the tap and the navigation read the Message-ID a notification carries")
    func noOtherPlaceReadsIt() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var users: Set<String> = []
        for folder in ["TabMail", "Shared", "TabMailNotificationService"] {
            let files = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift",
                      try String(contentsOf: file, encoding: .utf8).contains("rfc822MessageIdUserInfoKey") else { continue }
                users.insert(file.lastPathComponent)
            }
        }
        #expect(users == ["EmailNotificationBuilder.swift", "AppDelegate.swift", "MailNavigationView.swift"])
    }
}
