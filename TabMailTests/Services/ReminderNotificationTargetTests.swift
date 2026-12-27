/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
import UserNotifications
@testable import TabMail

/// A reminder notification about an email acts on that email (#2085): a tap opens it, its Archive, Delete and
/// Mark Read buttons change it, and it is cleared when the email is read or leaves the inbox. Each test starts from an
/// inbox row, builds the reminder with the real `ReminderBuilder` and the notification with the code that posts it,
/// and hands its `userInfo` to the real response handler, so an id in the wrong form anywhere on the way fails here.
@MainActor
@Suite("A reminder or reply notification acts on its email", .serialized, .processGlobalState)
struct ReminderNotificationTargetTests {

    nonisolated struct Mailbox: Sendable, CustomTestStringConvertible {
        let provider: AccountProvider
        let messageId: String
        /// IMAP only: the epoch the UID was observed under.
        let epoch: Int?
        var testDescription: String { provider.rawValue }
    }

    nonisolated static let mailboxes = [
        Mailbox(provider: .gmail, messageId: "18f0c1d2e3a4b5c6", epoch: nil),
        Mailbox(provider: .outlook, messageId: "AQMkAGI::x-Zz_9=", epoch: nil),
        Mailbox(provider: .imap, messageId: "4711", epoch: 90),
    ]

    private struct Fixture {
        let pool: DatabasePool
        let header: MessageHeader
        let reminder: Reminder
        let dir: URL
        let previous: AppDatabase?
        let defaults: UserDefaults
        let suite: String

        @MainActor func finish() {
            defaults.removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(forKey: AccountManager.markReadOnArchiveDeleteKey)
            _ = PendingDeepLinkStore.consume()
            ReminderBuilder.invalidateCache()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
    }

    nonisolated private static func tomorrow() -> String {
        let day = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 2000, parts.month ?? 1, parts.day ?? 1)
    }

    /// One account with an unread reply reminder in its inbox, and the reminder built from it. With `movedIn`, the
    /// email's move from Archive to the inbox has not landed: the row keeps Archive's key and id and has no epoch, as
    /// `AccountManager.optimisticMoveToFolder` leaves it, and another inbox email holds the same id.
    private func makeFixture(_ mailbox: Mailbox, movedIn: Bool = false) async throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reminder-target-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
        // The move alone: the extra mark-read this setting adds is pinned by NotificationActionRouterTests.
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        let accountId = "reminder-" + UUID().uuidString.lowercased()
        let header = try await pool.write { db -> MessageHeader in
            var account = Account(emailAddress: accountId + "@example.com", displayName: "Account", provider: mailbox.provider)
            account.id = accountId
            try account.insert(db)
            var inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId)
            inbox.lastKnownUidValidity = mailbox.epoch
            try inbox.insert(db)
            for role in [FolderRole.archive, .trash] {
                let folder = Folder(name: role.rawValue, path: role.rawValue, role: role, accountId: accountId)
                try folder.insert(db)
            }
            var header = MessageHeader(
                messageId: mailbox.messageId, subject: "Budget", from: "Sender", fromAddress: "sender@example.com",
                to: "me@example.com", date: Date(), snippet: "", folderId: inbox.id, accountId: accountId,
                folderPath: movedIn ? FolderRole.archive.rawValue : "INBOX", isInInbox: true)
            header.folderPath = "INBOX"
            header.headerComplete = true
            header.rfc822MessageId = "<" + accountId + "@example.com>"
            header.observedUidValidity = movedIn ? nil : mailbox.epoch
            header.actionTag = .reply
            header.reminderContent = "Reply about the budget"
            header.reminderDate = Self.tomorrow()
            try header.insert(db)
            if movedIn {
                var other = MessageHeader(
                    messageId: mailbox.messageId, subject: "Another email", from: "Other", fromAddress: "other@example.com",
                    to: "me@example.com", date: Date(), snippet: "", folderId: inbox.id, accountId: accountId,
                    folderPath: "INBOX", isInInbox: true)
                other.headerComplete = true
                other.observedUidValidity = mailbox.epoch
                try other.insert(db)
            }
            return header
        }
        let suite = "reminder-target-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        ReminderBuilder.invalidateCache()
        let list = await DisabledRemindersStore.withTestDefaults(defaults) {
            Task { await ReminderBuilder.buildReminderList() }
        }.value
        let reminder = try #require(list.first { $0.messageId == header.id }, "the email's reminder is in the list")
        return Fixture(pool: pool, header: header, reminder: reminder, dir: dir, previous: previous,
                       defaults: defaults, suite: suite)
    }

    /// The notification response, through the app's own handler, until it has finished.
    private func respond(_ actionId: String, to content: UNNotificationContent) async throws {
        let finished = OneShotGate()
        let delegate = NotificationDelegate(readiness: { true }, action: {
            await NotificationActionRouter.execute(
                actionId: $0, messageId: $1, accountId: $2, notifiedObservedUidValidity: $3)
        })
        delegate.handleNotificationResponse(actionId: actionId, userInfo: content.userInfo) { finished.open() }
        try await withTimeout(seconds: 10) { await finished.wait() }
    }

    /// Where a tap on `content` lands: the email it opens, nil for the inbox.
    private func emailOpened(byTapOn content: UNNotificationContent) async throws -> String? {
        _ = PendingDeepLinkStore.consume()
        let delegate = NotificationDelegate(readiness: { true }, action: { _, _, _, _ in })
        delegate.handleNotificationResponse(
            actionId: UNNotificationDefaultActionIdentifier, userInfo: content.userInfo) {}
        guard case .message(let id, let accountId, let rfc822MessageId)? = PendingDeepLinkStore.consume() else { return nil }
        return await MessageDetailViewModel.resolveProviderTap(
            id, accountId: accountId, rfc822MessageId: rfc822MessageId, waitSeconds: 0.05, pollMs: 10)
    }

    @Test("A tap opens the email: the new reminder's notification, and the due and overdue ones", arguments: mailboxes)
    func tapOpensTheEmail(_ mailbox: Mailbox) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        let nudge = ProactiveNotifyService.nudgeRequest(for: fixture.reminder, header: fixture.header).content
        #expect(try await emailOpened(byTapOn: nudge) == fixture.header.id)
        let due = ProactiveNotifyService.dueContent(for: fixture.reminder, fallbackLabel: "Upcoming")
        #expect(try await emailOpened(byTapOn: due) == fixture.header.id)
    }

    @Test("Archive and Delete move the email", arguments: mailboxes, ["ARCHIVE", "DELETE"])
    func moveButtonsMoveTheEmail(_ mailbox: Mailbox, actionId: String) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        let request = ProactiveNotifyService.nudgeRequest(for: fixture.reminder, header: fixture.header)
        try await respond(actionId, to: request.content)
        let accountId = fixture.header.accountId
        let row = try await fixture.pool.read { db in
            try MessageHeader.filter(Column("accountId") == accountId).fetchOne(db)
        }
        #expect(row?.isInInbox == false)
        #expect(row?.folderPath == (actionId == "ARCHIVE" ? FolderRole.archive : .trash).rawValue)
    }

    @Test("Mark Read marks the email read", arguments: mailboxes)
    func markReadButtonMarksTheEmail(_ mailbox: Mailbox) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        let request = ProactiveNotifyService.nudgeRequest(for: fixture.reminder, header: fixture.header)
        try await respond("MARK_READ", to: request.content)
        let id = fixture.header.id
        let row = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(row?.isRead == true)
    }

    /// `NSEDataBridge.clearNotifications` removes `EmailNotificationBuilder.identifier` of each email it is handed: by a
    /// read (`AccountManager.notifiedInboxEmails`) and by `InboxNotificationObserver` when a row leaves the inbox.
    @Test("Reading the email, and moving it out of the inbox, both clear its notification", arguments: mailboxes)
    func readAndLeavingTheInboxClearIt(_ mailbox: Mailbox) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        func identifiers(_ emails: [NotifiedEmail]) -> [String] {
            emails.map { EmailNotificationBuilder.identifier(accountId: $0.accountId, messageId: $0.messageId) }
        }
        let request = ProactiveNotifyService.nudgeRequest(for: fixture.reminder, header: fixture.header)
        #expect(identifiers(AccountManager.notifiedInboxEmails([fixture.header])) == [request.identifier])

        let cleared = Mutex<[NotifiedEmail]>([])
        let observer = InboxNotificationObserver(clear: { emails in cleared.withLock { $0 += emails } })
        fixture.pool.add(transactionObserver: observer)
        let id = fixture.header.id
        // Touched while in the inbox, so the observer knows the row; then, in a later write, it leaves.
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isRead = 1 WHERE id = ?", arguments: [id])
        }
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE id = ?", arguments: [id])
        }
        #expect(identifiers(cleared.withLock { $0 }) == [request.identifier])
        withExtendedLifetime(observer) {}
    }

    /// An IMAP UID counts within one folder, so until the move lands the row's UID may be another inbox email's. The
    /// notification then names no email: a tap goes to the inbox and no button changes the other email.
    @Test("While an email's move into the inbox is pending, its reminder never acts on the inbox email with the same UID")
    func pendingMoveIntoTheInboxNamesNoEmail() async throws {
        let mailbox = Mailbox(provider: .imap, messageId: "4711", epoch: 90)
        let fixture = try await makeFixture(mailbox, movedIn: true)
        defer { fixture.finish() }
        let accountId = fixture.header.accountId
        let otherId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "4711")
        try #require(fixture.header.id != otherId, "control: the moved row keeps Archive's key")
        let control = await MessageDetailViewModel.resolveProviderTap("4711", accountId: accountId, waitSeconds: 0.05, pollMs: 10)
        #expect(control == otherId, "control: in the inbox, the UID is the other email's")

        let request = ProactiveNotifyService.nudgeRequest(for: fixture.reminder, header: fixture.header)
        #expect(request.identifier == "nudge_\(fixture.reminder.hash)")
        #expect(try await emailOpened(byTapOn: request.content) == nil)
        let due = ProactiveNotifyService.dueContent(for: fixture.reminder, fallbackLabel: "Upcoming")
        #expect(try await emailOpened(byTapOn: due) == nil)
        try #require(fixture.header.rfc822MessageId?.isEmpty == false, "control: the email has a Message-ID")
        for content in [request.content, due] as [UNNotificationContent] {
            let named = content.userInfo[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] as? String
            #expect(named == nil, "it names no email, by Message-ID either")
        }
        for actionId in ["MARK_READ", "ARCHIVE", "DELETE"] {
            try await respond(actionId, to: request.content)
        }
        let (other, ops) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: otherId), try PendingOperation.fetchAll(db))
        }
        #expect(other?.isRead == false && other?.isInInbox == true && other?.folderPath == "INBOX")
        #expect(ops.isEmpty)
    }

    /// The app's own notification for a reply-tagged email (`AccountManager.replyRequest`).
    @Test("A reply notification's tap opens the email, and its buttons change it", arguments: mailboxes)
    func replyNotificationActsOnItsEmail(_ mailbox: Mailbox) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        let id = fixture.header.id
        let request = try #require(AccountManager.replyRequest(for: fixture.header))
        #expect(request.identifier == EmailNotificationBuilder.identifier(
            accountId: fixture.header.accountId, messageId: mailbox.messageId))
        #expect(EmailNotificationBuilder.observedUidValidity(from: request.content.userInfo) == mailbox.epoch)
        #expect(try await emailOpened(byTapOn: request.content) == id)

        try await respond("MARK_READ", to: request.content)
        let read = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(read?.isRead == true)
        try await respond("ARCHIVE", to: request.content)
        let accountId = fixture.header.accountId
        let row = try await fixture.pool.read { db in
            try MessageHeader.filter(Column("accountId") == accountId).fetchOne(db)
        }
        #expect(row?.folderPath == FolderRole.archive.rawValue)
    }

    /// The running app opens the email from `.proactiveNotificationTapped`; `emailOpened` covers the cold start, which
    /// reads `PendingDeepLinkStore`.
    @Test("A tap on a reply notification tells the running app which email to open", arguments: mailboxes)
    func replyNotificationTapReachesTheRunningApp(_ mailbox: Mailbox) async throws {
        let fixture = try await makeFixture(mailbox)
        defer { fixture.finish() }
        let request = try #require(AccountManager.replyRequest(for: fixture.header))
        let posted = Mutex<[NotifiedEmail]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: .proactiveNotificationTapped, object: nil, queue: nil
        ) { note in
            let email = NotifiedEmail(
                accountId: note.userInfo?["accountId"] as? String ?? "",
                messageId: note.userInfo?["messageId"] as? String ?? "")
            posted.withLock { $0.append(email) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let finished = OneShotGate()
        let delegate = NotificationDelegate(readiness: { true }, action: { _, _, _, _ in })
        delegate.handleNotificationResponse(
            actionId: UNNotificationDefaultActionIdentifier, userInfo: request.content.userInfo) { finished.open() }
        try await withTimeout(seconds: 10) { await finished.wait() }
        #expect(posted.withLock { $0 } == [NotifiedEmail(accountId: fixture.header.accountId, messageId: mailbox.messageId)])
    }

    @Test("While an email's move into the inbox is pending, its reply notification never acts on the inbox email with the same UID")
    func replyNotificationOfAPendingMoveNamesNoEmail() async throws {
        let mailbox = Mailbox(provider: .imap, messageId: "4711", epoch: 90)
        let fixture = try await makeFixture(mailbox, movedIn: true)
        defer { fixture.finish() }
        let otherId = MessageIdentity.headerId(
            accountId: fixture.header.accountId, folderPath: "INBOX", messageId: "4711")
        try #require(fixture.header.id != otherId, "control: the moved row keeps Archive's key")

        let request = try #require(AccountManager.replyRequest(for: fixture.header), "it is still shown")
        #expect(request.content.title == "New email - Sender")
        #expect(request.content.subtitle == "Budget")
        #expect(request.content.body.contains("Reply about the budget"))
        #expect(request.content.sound != nil)
        #expect(request.identifier == "reply_\(fixture.header.id)")
        #expect(try await emailOpened(byTapOn: request.content) == nil)
        for actionId in ["MARK_READ", "ARCHIVE", "DELETE"] {
            try await respond(actionId, to: request.content)
        }
        let (other, ops) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: otherId), try PendingOperation.fetchAll(db))
        }
        #expect(other?.isRead == false && other?.isInInbox == true && other?.folderPath == "INBOX")
        #expect(ops.isEmpty)
    }

    @Test("Reading an email whose move into the inbox is pending clears no other email's notification")
    func readDuringAPendingMoveNamesNoEmail() async throws {
        let fixture = try await makeFixture(Mailbox(provider: .imap, messageId: "4711", epoch: 90), movedIn: true)
        defer { fixture.finish() }
        #expect(AccountManager.notifiedInboxEmails([fixture.header]).isEmpty)
    }

    @Test("An email not tagged Reply gets no reply notification")
    func onlyAReplyTaggedEmailIsNotified() async throws {
        let fixture = try await makeFixture(Self.mailboxes[0])
        defer { fixture.finish() }
        var header = fixture.header
        header.actionTag = .archive
        #expect(AccountManager.replyRequest(for: header) == nil)
    }

    /// `Reminder.content` is the stored form: it can hold tokens, which only the reminder's own entries decode.
    @Test("Both notifications show the reminder's text decoded, with its due day and a sound")
    func notificationsShowTheReadableText() {
        let reminder = Reminder(
            type: "reminder", content: "Use [CODE_k3m9q2x7wd]", dueDate: Self.tomorrow(), dueTime: "15:00",
            source: "message", hash: "text-hash", enabled: true, action: "reply", messageId: nil, uniqueId: nil,
            subject: "Door code", from: "Sender", instruction: nil, scheduleDays: nil, scheduleDate: nil,
            scheduleTime: nil, timezone: nil, rawLine: nil,
            values: PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")]))

        let due = ProactiveNotifyService.dueContent(for: reminder, fallbackLabel: "Upcoming")
        #expect(due.title == "Reminder")
        #expect(due.body == "Tomorrow at 15:00: Use 482913")
        #expect(due.sound != nil)

        let nudge = ProactiveNotifyService.nudgeRequest(for: reminder, header: nil).content
        #expect(nudge.title == "New email - Sender")
        #expect(nudge.subtitle == "Door code")
        #expect(nudge.body == "Tomorrow at 15:00 \u{2014} Use 482913")
        #expect(nudge.sound != nil)
    }

    @Test("A reminder with no email names none, and its tap goes to the inbox")
    func knowledgeBaseReminderNamesNoEmail() async throws {
        let reminder = Reminder(
            type: "reminder", content: "Water the plants", dueDate: Self.tomorrow(), dueTime: nil, source: "kb",
            hash: "kb-hash", enabled: true, action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil,
            instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil,
            values: .empty)
        let content = ProactiveNotifyService.dueContent(for: reminder, fallbackLabel: "Upcoming")
        #expect(content.userInfo["accountId"] == nil)
        #expect(content.userInfo["messageId"] as? String == "")
        #expect(content.userInfo["hash"] as? String == "kb-hash")
        #expect(try await emailOpened(byTapOn: content) == nil)
    }
}
