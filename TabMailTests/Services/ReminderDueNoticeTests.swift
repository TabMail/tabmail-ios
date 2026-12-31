/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
import UserNotifications
@testable import TabMail

/// A reminder is told shortly before it is due (ADR-IOS-026, #2418).
/// THE INVARIANT: what iOS holds planned is what the reminders and the settings say now, whatever was told before, and
/// without waiting for the next email the AI works on.
/// Real: the email's row, the merge of what the notification extension stored, the app's own calls, the list, the planner
/// and iOS's notification centre. Made up: the emails, and the results of their AI.
@MainActor
@Suite("What is planned with iOS follows the reminders", .serialized, .processGlobalState)
struct ReminderDueNoticeTests {
    private nonisolated static func planned() async -> Set<String> {
        Set(await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("due_") })
    }

    private nonisolated static func hash(_ words: String) async throws -> String {
        try #require(await ReminderBuilder.buildReminderList().first { $0.content.contains(words) }).hash
    }

    private nonisolated static func dayAfterTomorrow(_ separator: String) throws -> String {
        let due = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date().addingTimeInterval(2 * 86_400))
        return try String(format: "%04d%@%02d%@%02d", #require(due.year), separator, #require(due.month), separator, #require(due.day))
    }

    /// Two emails in the Inbox without a reminder, nothing told yet and nothing planned.
    private func withInbox(
        account: String = "acc1", trace: (@Sendable (String) -> Void)? = nil, _ body: (DatabasePool, URL) async throws -> Void
    ) async throws {
        let center = UNUserNotificationCenter.current()
        try #require(try await center.requestAuthorization(options: [.alert, .sound, .provisional]))
        let saved = Self.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for key in Self.keys { UserDefaults.standard.removeObject(forKey: key) }
        // Not a first launch: that one switches off what was due before it.
        UserDefaults.standard.set(true, forKey: "didAutoDisableOverdueReminders")
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB(trace: trace)
        ReminderBuilder.setupCacheInvalidation()
        await ProactiveNotifyService.shared.startAsNewProcessForTesting()
        ReminderRebuildPolicy.rebuildsForTesting.withLock { $0 = true }
        defer {
            ReminderRebuildPolicy.rebuildsForTesting.withLock { $0 = false }
            ReminderBuilder.invalidateCache()
            center.removeAllPendingNotificationRequests()
            for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool, lastKnownUidValidity: 10)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Archive", role: .archive, pool: pool, lastKnownUidValidity: 10)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Trash", role: .trash, pool: pool, lastKnownUidValidity: 10)
        try FolderEpochTestFixture.insertHeaders(accountId: account, path: "INBOX", uids: [1, 2], pool: pool)
        try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET isInInbox = 1, observedUidValidity = 10") }
        try await body(pool, dir)
        await ProactiveNotifyService.shared.startAsNewProcessForTesting()
    }

    private static let keys = [
        "proactive.reached_out_ids", "disabled_reminders_v2", "didAutoDisableOverdueReminders",
        ProactiveNotifyService.enabledKey, ProactiveNotifyService.windowDaysKey, ProactiveNotifyService.advanceMinutesKey,
    ]

    /// An email has a reminder, or another one than before: its row says so, and the app is told as after every change.
    private func setReminder(_ messageId: String, _ words: String?, day: String? = nil, time: String? = nil, _ pool: DatabasePool) async throws {
        let day = try day ?? Self.dayAfterTomorrow("-")
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE messageHeader SET reminderContent = ?, reminderDate = ?, reminderTime = ?, actionTag = 'reply' WHERE messageId = ?",
                arguments: [words, day, time, messageId])
        }
        NotificationCenter.default.post(name: .messageDataDidChange, object: nil)
    }

    /// Each planned due notice with the minute iOS shows it.
    private nonisolated static func plannedTimes() async -> [String: Date] {
        var times: [String: Date] = [:]
        for request in await UNUserNotificationCenter.current().pendingNotificationRequests() where request.identifier.hasPrefix("due_") {
            times[request.identifier] = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
        }
        return times
    }

    private nonisolated static func minute(_ day: String, _ time: String, before minutes: Int) throws -> Date {
        let midnight = try #require(FixedDateFormat.gregorianDay(day, timeZone: .current))
        let parts = time.split(separator: ":").compactMap { Int($0) }
        try #require(parts.count == 2)
        let due = try #require(Calendar(identifier: .gregorian).date(bySettingHour: parts[0], minute: parts[1], second: 0, of: midnight))
        return due.addingTimeInterval(-Double(minutes) * 60)
    }

    private nonisolated static func waitFor(_ seconds: Double = 5, _ holds: @Sendable () async -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if await holds() { return true }; try await Task.sleep(for: .milliseconds(50)) }
        return await holds()
    }

    private func change(_ setting: String, _ value: JSONValue) async throws {
        let answer = try await ChangeSettingTool().execute(arguments: ["setting": .string(setting), "value": value])
        try #require(answer.contains("\"ok\""), "\(answer)")
    }

    /// The app's AI finished an email with a reminder: its row has it, the list is read anew, and the planner is called.
    private func appFinished(_ messageId: String, _ words: String, _ pool: DatabasePool) async throws {
        let day = try Self.dayAfterTomorrow("-")
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET reminderContent = ?, reminderDate = ?, actionTag = 'reply' WHERE messageId = ?", arguments: [words, day, messageId])
        }
        ReminderBuilder.invalidateCache()
        await ProactiveNotifyService.shared.onInboxUpdated()
    }

    @Test("Told by the app on arrival, it stays planned once another reminder comes")
    func toldByTheApp() async throws {
        try await withInbox { pool, _ in
            try await appFinished("1", "Bring the salad", pool)
            let first = "due_\(try await Self.hash("Bring the salad"))"
            // The rebuild's own planning may be the one that runs: the AI run's call then returns before it is done.
            let before = try await Self.plannedOnce { $0 == [first] }
            try #require(before == [first], "control: planned on arrival")
            try #require(ReachedOutStore.hasNotified(hash: await Self.hash("Bring the salad")), "control: told on arrival")
            try await appFinished("2", "Call Sam", pool)
            let second = "due_\(try await Self.hash("Call Sam"))"
            let after = try await Self.plannedOnce { $0 == [first, second] }
            #expect(after == [first, second])
        }
    }

    @Test("Told by the new-mail notification, it is planned for its due time", arguments: [true, false])
    func toldByTheNewMailNotification(notified: Bool) async throws {
        try await withInbox { pool, dir in
            let path = dir.appendingPathComponent("nse_staging.sqlite").path
            #expect(AppDatabase.createNSEStagingDB(atPath: path))
            let staging = try #require(NSEStagingDB.open(path: path))
            defer { try? staging.close() }
            var email = NSEMessageMetadata(
                messageId: "3", threadId: nil, rfc822MessageId: "salad-\(notified)@example.com",
                senderName: "Sam", senderEmail: "sam@example.com",
                to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
                inReplyTo: nil, references: [], subject: "Picnic", snippet: "s",
                dateString: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
                isReplied: false, isForwarded: false, providerLabels: [], folderPath: "INBOX")
            email.observedUidValidity = 10
            #expect(NSEStagingDB.persistProcessedMessage(
                db: staging, accountId: "acc1", accountEmail: "acc1@example.com", provider: "imap",
                message: email, summaryBlurb: "A picnic.", summaryTodos: nil, actionTag: "reply",
                reminderDate: try Self.dayAfterTomorrow("-"), reminderTime: nil, reminderContent: "Bring the salad",
                historyId: nil, aiCompleted: true, notified: notified))
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let first = "due_\(try await Self.hash("Bring the salad"))"
            let after = try await Self.plannedOnce { $0 == [first] }
            #expect(after == [first])
        }
    }

    // MARK: - A planned notice follows its reminder

    /// How a reminder goes: the email leaves the Inbox or is answered, or the person turns the reminder off.
    enum Going: String, CaseIterable, Sendable { case archived, deleted, answered, switchedOff, offByAssistant, noticesOff }

    /// Looks every 50 ms, up to 3 s, until `wanted` holds; the last look either way.
    private nonisolated static func plannedOnce(_ wanted: @Sendable (Set<String>) -> Bool) async throws -> Set<String> {
        var now = await planned()
        for _ in 0..<60 where !wanted(now) { try await Task.sleep(for: .milliseconds(50)); now = await planned() }
        return now
    }

    @Test("A planned notice goes with its reminder", arguments: Going.allCases)
    func noticeGoes(_ going: Going) async throws {
        try await withInbox { pool, _ in
            try await setReminder("1", "Bring the salad", pool)
            let hash = try await Self.hash("Bring the salad")
            let before = try await Self.plannedOnce { $0 == ["due_\(hash)"] }
            try #require(before == ["due_\(hash)"], "control: planned")
            let email = try #require(try await pool.read { try MessageHeader.filter(Column("messageId") == "1").fetchOne($0) })
            switch going {
            case .archived: _ = await AccountManager.shared.archive([email])
            case .deleted: _ = await AccountManager.shared.delete([email])
            case .answered:
                let parents = try await pool.write { db in
                    try ReplyParentResolver.markParentsReplied(
                        sentCopies: [.init(inReplyTo: email.rfc822MessageId, subject: "Re: Picnic")], folderRole: .sent, accountId: "acc1", db: db)
                }
                try #require(parents == [email.id])
                ReplyParentResolver.postParentNotifications(parents)
            case .switchedOff: DisabledRemindersStore.setEnabled(hash: hash, enabled: false)
            case .offByAssistant:
                let answer = try await PrivacyToolHarness.output(
                    of: ReminderDelTool(), arguments: ["text": .string("Bring the salad")], sink: CardAnswerSink(accept: true))
                try #require(answer.contains("snoozed"), "\(answer)")
            case .noticesOff: try await change("notifications.proactive_enabled", .bool(false))
            }
            if going == .archived || going == .deleted {
                let left = try await pool.read { try MessageHeader.filter(Column("isInInbox") == true).filter(Column("reminderContent") != nil).fetchCount($0) }
                try #require(left == 0, "control: the email left the Inbox")
            }
            let after = try await Self.plannedOnce { $0.isEmpty }
            #expect(after.isEmpty)
        }
    }

    @Test("With their account removed, its reminders and their planned notices go", .timeLimit(.minutes(1)))
    func noticeGoesWithTheAccount() async throws {
        // An id of its own: the app refuses a removed account's id until it ends, in the suites after this one too.
        let id = "removed-\(UUID().uuidString)"
        try await withInbox(account: id) { pool, _ in
            let words = "Account notes \(UUID().uuidString.prefix(8))"
            try await setReminder("1", words, pool)
            let notice = "due_\(try await Self.hash(words))"
            let before = try await Self.plannedOnce { $0 == [notice] }
            try #require(before == [notice], "control: planned")
            let suite = "ReminderDueNoticeTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let mirrors = try #require(UserDefaults(suiteName: "group.ai.tabmail"))
            let savedMirrors = ["nse.accountMap", "nse.imapAccounts"].map { ($0, mirrors.object(forKey: $0)) }
            let server = RemovedAccountPushCleanupTests.MockCleanupClient()
            await server.setShouldFail(false)
            await PushNotificationService.shared._setRemovedAccountCleanupDependenciesForTesting(
                client: server, defaults: SendableRemovedAccountCleanupDefaults(value: defaults))
            let account = try #require(try await pool.read { try Account.fetchOne($0, key: id) })
            let removal = await Task { try await AccountManager.shared.removeAccount(account, warnedSavedFiles: 0, warnedUnsentEmails: 0) }.result
            await PushNotificationService.shared._setRemovedAccountCleanupDependenciesForTesting(client: nil, defaults: nil)
            for (key, value) in savedMirrors { mirrors.set(value, forKey: key) }
            defaults.removePersistentDomain(forName: suite)
            try removal.get()
            let left = try await pool.read { try MessageHeader.fetchCount($0) }
            #expect(left == 0, "control: the account's emails are gone")
            let after = try await Self.plannedOnce { $0.isEmpty }
            #expect(after.isEmpty)
            let list = await ReminderBuilder.buildReminderList(includeDisabled: true).filter { $0.content.contains(words) }
            #expect(list.isEmpty)
        }
    }

    @Test("A planned notice goes with an email the server no longer has in the Inbox", .timeLimit(.minutes(2)))
    func noticeGoesWithTheServersEmail() async throws {
        let date = FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss Z", timeZone: .gmt).string(from: Date().addingTimeInterval(-3_600))
        let messages = (1...2).map { uid in
            FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: Sam <sam@example.com>\r\nTo: Recipient <recipient@example.com>\r\n"
                + "Subject: Picnic \(uid)\r\nDate: \(date)\r\nMessage-ID: <picnic-\(uid)@example.com>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHello.\r\n")
        }
        let server = FakeIMAPServer(mailboxes: ["INBOX": messages, "Archive": [], "Trash": []])
        for mailbox in ["INBOX", "Archive", "Trash"] { server.setUidValidity(41, for: mailbox) }
        try server.start()
        defer { server.stop() }
        try await withInbox { pool, _ in
            let id = "due-notice-\(UUID().uuidString.prefix(8))"
            let account = try FolderEpochTestFixture.makeAccount(id: id, provider: .imap, pool: pool)
            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await provider.connect()
            await AccountManager.shared.registerProviderForTesting(accountId: id, provider: provider)
            try await Self.sync(account, provider)
            let day = try Self.dayAfterTomorrow("-")
            try await pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET reminderContent = 'Bring the salad', reminderDate = ?, actionTag = 'reply' WHERE accountId = ? AND messageId = '1'", arguments: [day, id])
            }
            NotificationCenter.default.post(name: .messageDataDidChange, object: nil)
            let before = try await Self.plannedOnce { $0.count == 1 }
            try #require(before.count == 1, "control: planned")
            server.setMessages([messages[1]], in: "INBOX")
            try await Self.sync(account, provider)
            let left = try await pool.read { try MessageHeader.filter(Column("isInInbox") == true).filter(Column("reminderContent") != nil).fetchCount($0) }
            try #require(left == 0, "control: the email left the Inbox")
            // As the account's pass does when it ends (`SyncEngine.foregroundPass`), which calls this sync.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let after = try await Self.plannedOnce { $0.isEmpty }
            #expect(after.isEmpty)
            try await provider.disconnect()
        }
    }

    private nonisolated static func sync(_ account: Account, _ provider: IMAPProvider) async throws {
        let engine = await AccountManager.shared.syncEngine
        _ = try await engine.oneSyncAtATime(accountId: account.id) { try await engine.fullSync(account: account, provider: provider) }
    }

    @Test("A reminder the assistant writes is planned at once, and its notice goes when the assistant deletes it")
    func writtenByTheAssistant() async throws {
        let syncKey = "device_sync_auto_enabled"
        let savedSync = UserDefaults.standard.object(forKey: syncKey)
        UserDefaults.standard.set(false, forKey: syncKey)
        DeviceSyncService.shared.disconnect()
        defer { UserDefaults.standard.set(savedSync, forKey: syncKey) }
        let tag = PromptStoreTestCleanup.tag()
        let due = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute], from: Date().addingTimeInterval(3 * 3_600))
        let day = try String(format: "%04d/%02d/%02d", #require(due.year), #require(due.month), #require(due.day))
        let time = try String(format: "%02d:%02d", #require(due.hour), #require(due.minute))
        try await withInbox { _, _ in
            let saved = try await PrivacyToolHarness.output(
                of: ReminderAddTool(), arguments: ["text": .string("Pay rent \(tag)"), "due_date": .string(day), "due_time": .string(time)],
                sink: CardAnswerSink(accept: true))
            try #require(saved.contains("ok"), "\(saved)")
            let first = "due_\(try await Self.hash(tag))"
            let written = try await Self.plannedOnce { $0.contains(first) }
            #expect(written.contains(first))
            let gone = try await PrivacyToolHarness.output(of: ReminderDelTool(), arguments: ["text": .string(tag)], sink: CardAnswerSink(accept: true))
            try #require(gone.contains("removed"), "\(gone)")
            let after = try await Self.plannedOnce { !$0.contains(first) }
            #expect(!after.contains(first))
        }
        await PromptStoreTestCleanup.remove(tag: tag, from: PromptStore.shared)
        ReminderBuilder.invalidateCache()
    }

    // MARK: - Dates and settings

    @Test("Another due time, other minutes before due and a shorter window each move or remove the planned notice at once")
    func movesWithItsTime() async throws {
        try await withInbox { pool, _ in
            let day = try Self.dayAfterTomorrow("-")
            try await setReminder("1", "Bring the salad", time: "14:00", pool)
            let id = "due_\(try await Self.hash("Bring the salad"))"
            func expect(_ time: String, before minutes: Int, _ what: Comment) async throws {
                let wanted = [id: try Self.minute(day, time, before: minutes)]
                _ = try await Self.waitFor { await Self.plannedTimes() == wanted }
                let times = await Self.plannedTimes()
                #expect(times == wanted, what)
            }
            try await expect("14:00", before: 30, "as written")
            try await setReminder("1", "Bring the salad", time: "16:15", pool)
            try await expect("16:15", before: 30, "the same email's other time")
            try await change("notifications.due_reminder_advance_minutes", .int(60))
            try await expect("16:15", before: 60, "the other minutes before due")
            try await change("notifications.new_reminder_window_days", .int(1))
            let after = try await Self.plannedOnce { $0.isEmpty }
            #expect(after.isEmpty, "due in two days, outside a window of one")
        }
    }

    @Test("A change on the settings page is planned at once")
    func settingsPage() async throws {
        try await withInbox { pool, _ in
            try await setReminder("1", "Bring the salad", pool)
            let id = "due_\(try await Self.hash("Bring the salad"))"
            try #require(try await Self.plannedOnce { $0 == [id] } == [id], "control: planned")
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(
                rootView: NavigationStack { TabMailSettingsView() }.environment(NavigationStore()))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            window.layoutIfNeeded()
            try await Task.sleep(for: .seconds(1))
            // The page's switch writes this value, and the page shows a value written elsewhere.
            UserDefaults.standard.set(false, forKey: ProactiveNotifyService.enabledKey)
            let off = try await Self.plannedOnce { $0.isEmpty }
            #expect(off.isEmpty, "turned off")
            UserDefaults.standard.set(true, forKey: ProactiveNotifyService.enabledKey)
            let on = try await Self.plannedOnce { $0 == [id] }
            #expect(on == [id], "turned on again")
            let day = try Self.dayAfterTomorrow("-")
            UserDefaults.standard.set(75, forKey: ProactiveNotifyService.advanceMinutesKey)
            let earlier = try Self.minute(day, "09:00", before: 75)
            _ = try await Self.waitFor { await Self.plannedTimes() == [id: earlier] }
            let times = await Self.plannedTimes()
            #expect(times == [id: earlier], "other minutes before due")
            UserDefaults.standard.set(1, forKey: ProactiveNotifyService.windowDaysKey)
            let outside = try await Self.plannedOnce { $0.isEmpty }
            #expect(outside.isEmpty, "due in two days, outside a window of one")
        }
    }

    // MARK: - What iOS is given

    /// Stands in for iOS taking a request: counts, can refuse, and can act while one is being taken.
    private final class Taking: Sendable {
        let taken = Mutex<[String]>([])
        let refuses = Mutex<UNError.Code?>(nil)
        let during = Mutex<(@Sendable () async throws -> Void)?>(nil)
        func add(_ request: UNNotificationRequest) async throws {
            taken.withLock { $0.append(request.identifier) }
            if let act = during.withLock({ let act = $0; $0 = nil; return act }) { try await act() }
            if let code = refuses.withLock({ $0 }) { throw UNError(code) }
            try await UNUserNotificationCenter.current().add(request)
        }
        func takeAll() -> [String] { taken.withLock { let all = $0; $0 = []; return all } }
    }

    /// Two reminders are planned, through `taking`.
    private func withTwoPlanned(_ body: (DatabasePool, Taking, _ first: String, _ second: String) async throws -> Void) async throws {
        let taking = Taking()
        try await withInbox { pool, _ in
            await ProactiveNotifyService.shared.startAsNewProcessForTesting { try await taking.add($0) }
            try await setReminder("1", "Bring the salad", time: "10:00", pool)
            try await setReminder("2", "Call Sam", time: "11:00", pool)
            let first = "due_\(try await Self.hash("Bring the salad"))", second = "due_\(try await Self.hash("Call Sam"))"
            try #require(try await Self.plannedOnce { $0 == [first, second] } == [first, second], "control: both planned")
            try await settle()
            _ = taking.takeAll()
            try await body(pool, taking, first, second)
        }
    }

    /// Every rebuild and planning under way is done: another one is asked for and ends.
    private func settle() async throws {
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(150))
            _ = try await Self.waitFor { ReminderBuilder.keptUserReminders() != nil }
            await ProactiveNotifyService.shared.planDueNotifications()
        }
    }

    /// What iOS is given once `count` requests have come, and nothing more follows.
    private func given(_ count: Int, _ taking: Taking) async throws -> [String] {
        _ = try await Self.waitFor { taking.taken.withLock { $0.count } >= count }
        try await Task.sleep(for: .milliseconds(150))
        return taking.takeAll()
    }

    @Test("A rebuild that changes nothing gives iOS nothing; a change gives it that one notice")
    func onlyDifferences() async throws {
        try await withTwoPlanned { pool, taking, first, second in
            for _ in 0..<5 { NotificationCenter.default.post(name: .inboxDataDidChange, object: nil) }
            try await settle()
            let same = taking.takeAll()
            #expect(same.isEmpty)
            try await setReminder("2", "Call Sam", time: "12:00", pool)
            try await settle()
            let changed = taking.takeAll()
            #expect(changed == [second])
            let now = await Self.planned()
            #expect(now == [first, second])
        }
    }

    @Test("Changes in a row read the emails at most once each, and the planner reads none")
    func oneReadForEachChange() async throws {
        let reads = Mutex(0)
        let trace: @Sendable (String) -> Void = { sql in
            if sql.hasPrefix("SELECT"), sql.contains("\"reminderContent\" IS NOT NULL") { reads.withLock { $0 += 1 } }
        }
        try await withInbox(trace: trace) { pool, _ in
            try await setReminder("1", "Bring the salad", pool)
            let id = "due_\(try await Self.hash("Bring the salad"))"
            try #require(try await Self.plannedOnce { $0 == [id] } == [id], "control: planned")
            try await settle()
            let before = reads.withLock { $0 }
            try #require(before > 0, "control: reads are counted")
            for _ in 0..<50 { NotificationCenter.default.post(name: .messageDataDidChange, object: nil) }
            try await settle()
            for _ in 0..<5 { await ProactiveNotifyService.shared.planDueNotifications() }
            let after = reads.withLock { $0 } - before
            #expect((1...50).contains(after), "50 changes read the emails \(after) times")
        }
    }

    @Test("Other words, or another id of its email, are what the planned notice says")
    func saysWhatTheReminderSays() async throws {
        try await withTwoPlanned { pool, taking, first, second in
            try await setReminder("2", "Call Sam about lunch", time: "11:00", pool)
            let words = try await given(1, taking)
            #expect(words == [second])
            let body = await Self.notice(second)?.body
            #expect(body?.contains("Call Sam about lunch") == true, "\(body ?? "none")")
            // The same email under another id of its provider, its row's key with it: its Message-ID, words and time stay.
            let key = MessageIdentity.headerId(accountId: "acc1", folderPath: "INBOX", messageId: "22")
            try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET id = ?, messageId = '22' WHERE messageId = '2'", arguments: [key]) }
            NotificationCenter.default.post(name: .messageDataDidChange, object: nil)
            let id = try await given(1, taking)
            #expect(id == [second])
            let email = await Self.notice(second)?.email
            #expect(email == "22")
            let now = await Self.planned()
            #expect(now == [first, second])
        }
    }

    /// What iOS holds under `identifier`: its text, and the provider's id of the email it names.
    private nonisolated static func notice(_ identifier: String) async -> (body: String, email: String?)? {
        let request = await UNUserNotificationCenter.current().pendingNotificationRequests().first { $0.identifier == identifier }
        return request.map { ($0.content.body, $0.content.userInfo["messageId"] as? String) }
    }

    @Test("While the notices are replaced, none is ever missing")
    func replacedOneByOne() async throws {
        try await withTwoPlanned { _, taking, first, second in
            let seen = Mutex<[Set<String>]>([])
            taking.during.withLock { $0 = { let now = await Self.planned(); seen.withLock { $0.append(now) } } }
            try await change("notifications.due_reminder_advance_minutes", .int(60))
            let taken = try await given(2, taking)
            #expect(taken == [first, second], "both replaced, the sooner one first")
            #expect(seen.withLock { $0 } == [[first, second]])
        }
    }

    @Test("A notice iOS refused is tried again at the next planning; without permission, one try is enough each time")
    func refused() async throws {
        try await withTwoPlanned { _, taking, first, second in
            taking.refuses.withLock { $0 = .notificationInvalidNoDate }
            try await change("notifications.due_reminder_advance_minutes", .int(60))
            let refused = try await given(2, taking)
            #expect(refused == [first, second])
            taking.refuses.withLock { $0 = .notificationsNotAllowed }
            await ProactiveNotifyService.shared.planDueNotifications()
            let notAllowed = taking.takeAll()
            #expect(notAllowed == [first])
            taking.refuses.withLock { $0 = nil }
            await ProactiveNotifyService.shared.planDueNotifications()
            let taken = taking.takeAll()
            #expect(taken == [first, second])
            let day = try Self.dayAfterTomorrow("-")
            let times = await Self.plannedTimes()
            #expect(try times == [first: Self.minute(day, "10:00", before: 60), second: Self.minute(day, "11:00", before: 60)])
        }
    }

    @Test("A new process takes over what an earlier one planned: what is gone goes, what changed is replaced")
    func newProcess() async throws {
        try await withTwoPlanned { pool, _, _, second in
            // The app ends before it plans: its list is rebuilt by the next process.
            ReminderRebuildPolicy.rebuildsForTesting.withLock { $0 = false }
            try await setReminder("1", nil, pool)
            try await setReminder("2", "Call Sam", time: "12:00", pool)
            await ProactiveNotifyService.shared.startAsNewProcessForTesting()
            // One that is not a due notice stays. (iOS does not keep one without words.)
            let center = UNUserNotificationCenter.current(), words = UNMutableNotificationContent()
            words.title = "Something else"
            try await center.add(UNNotificationRequest(
                identifier: "other", content: words,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 86_400, repeats: false)))
            ReminderRebuildPolicy.rebuildsForTesting.withLock { $0 = true }
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let wanted = [second: try Self.minute(Self.dayAfterTomorrow("-"), "12:00", before: 30)]
            _ = try await Self.waitFor { await Self.plannedTimes() == wanted }
            let times = await Self.plannedTimes()
            #expect(times == wanted)
            let all = await center.pendingNotificationRequests().map(\.identifier)
            #expect(Set(all) == [second, "other"])
        }
    }

    @Test("Two copies of one email have one notice, the sooner one, and a rebuild leaves it alone")
    func twoCopies() async throws {
        let taking = Taking()
        try await withInbox { pool, _ in
            await ProactiveNotifyService.shared.startAsNewProcessForTesting { try await taking.add($0) }
            try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET rfc822MessageId = 'salad@example.com'") }
            try await setReminder("1", "Bring the salad", time: "14:00", pool)
            try await setReminder("2", "Bring the salad", time: "10:00", pool)
            let wanted = ["due_m:salad@example.com": try Self.minute(Self.dayAfterTomorrow("-"), "10:00", before: 30)]
            _ = try await Self.waitFor { await Self.plannedTimes() == wanted }
            let times = await Self.plannedTimes()
            #expect(times == wanted)
            try await settle()
            _ = taking.takeAll()
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try await settle()
            let again = taking.takeAll()
            #expect(again.isEmpty)
        }
    }

    // MARK: - Overlaps

    @Test("Turned off while a planning runs, nothing stays planned")
    func turnedOffDuringAPlanning() async throws {
        try await withTwoPlanned { _, taking, _, _ in
            taking.during.withLock {
                $0 = {
                    UserDefaults.standard.set(false, forKey: ProactiveNotifyService.enabledKey)
                    await ProactiveNotifyService.shared.planDueNotifications()
                }
            }
            try await change("notifications.due_reminder_advance_minutes", .int(60))
            _ = try await Self.plannedOnce { $0.isEmpty }
            try await Task.sleep(for: .milliseconds(300))
            let after = await Self.planned()
            #expect(after.isEmpty)
        }
    }

    @Test("The demo entered while a planning runs: iOS is given nothing more, and leaving it finishes the planning")
    func demoDuringAPlanning() async throws {
        try await withoutSync {
            try await withTwoPlanned { _, taking, first, second in
                taking.during.withLock { $0 = { try await PromptStore.shared.enterDemo() } }
                try await change("notifications.due_reminder_advance_minutes", .int(60))
                try #require(try await Self.waitFor { DemoModeStore.isDemoActive }, "control: entered")
                try await Task.sleep(for: .milliseconds(500))
                let inDemo = taking.takeAll()
                #expect(inDemo == [first])
                let kept = await Self.planned()
                #expect(kept == [first, second], "the user's own notices stay in the demo")
                _ = await ReminderBuilder.buildReminderList()
                let demoList = ReminderBuilder.keptUserReminders()?.count
                #expect(demoList == nil, "the demo's list is never the user's")
                UserDefaults.standard.set(false, forKey: ProactiveNotifyService.enabledKey)
                await ProactiveNotifyService.shared.planDueNotifications()
                let off = await Self.planned()
                #expect(off == [first, second], "nor does a setting change them there")
                UserDefaults.standard.set(true, forKey: ProactiveNotifyService.enabledKey)
                try await PromptStore.shared.leaveDemo()
                let day = try Self.dayAfterTomorrow("-")
                let wanted = [first: try Self.minute(day, "10:00", before: 60), second: try Self.minute(day, "11:00", before: 60)]
                _ = try await Self.waitFor { await Self.plannedTimes() == wanted }
                let times = await Self.plannedTimes()
                #expect(times == wanted)
            }
        }
    }

    private func withoutSync(_ body: () async throws -> Void) async throws {
        let syncKey = "device_sync_auto_enabled"
        let savedSync = UserDefaults.standard.object(forKey: syncKey)
        UserDefaults.standard.set(false, forKey: syncKey)
        DeviceSyncService.shared.disconnect()
        DemoModeStore.shared._resetForTests()
        defer {
            DemoModeStore.shared._resetForTests()
            PromptStore.removeDemoOverlayKeys()
            UserDefaults.standard.set(savedSync, forKey: syncKey)
        }
        try await body()
    }

    @Test("A read that began before a change and ends after it brings nothing back")
    func anOlderReadDoesNotWin() async throws {
        // Holds the read that is armed right after it has its rows, at the end of its transaction.
        enum Hold { case off, armed, hasRows, holding }
        let hold = Mutex(Hold.off)
        let release = DispatchSemaphore(value: 0)
        let trace: @Sendable (String) -> Void = { sql in
            let holds = hold.withLock { state -> Bool in
                if state == .armed, sql.hasPrefix("SELECT"), sql.contains("reminderContent") { state = .hasRows; return false }
                if state == .hasRows, sql.hasPrefix("COMMIT") { state = .holding; return true }
                return false
            }
            if holds { _ = release.wait(timeout: .now() + 20) }
        }
        try await withInbox(trace: trace) { pool, _ in
            try await setReminder("1", "Bring the salad", pool)
            let id = "due_\(try await Self.hash("Bring the salad"))"
            try #require(try await Self.plannedOnce { $0 == [id] } == [id], "control: planned")
            hold.withLock { $0 = .armed }
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try #require(try await Self.waitFor { hold.withLock { $0 } == .holding }, "control: the older read has its rows")
            try await setReminder("1", nil, pool)
            let gone = try await Self.plannedOnce { $0.isEmpty }
            #expect(gone.isEmpty, "the newer read planned")
            release.signal()
            try await Task.sleep(for: .seconds(1))
            let list = await ReminderBuilder.buildReminderList().map(\.content)
            #expect(list.isEmpty)
            await ProactiveNotifyService.shared.planDueNotifications()
            let after = await Self.planned()
            #expect(after.isEmpty)
        }
    }

    /// What iOS holds at the end is what the last state says, in whatever order the parts ran.
    @Test("Changes, AI runs, the settings and the demo at once, in random order: the last state is what is planned", .timeLimit(.minutes(3)))
    func overlaps() async throws {
        try await withoutSync {
            for _ in 0..<15 {
                let seed = UInt64.random(in: 0..<1_000_000)
                let random = Mutex(SplitMix(state: seed))
                guard try await overlap(seed: seed, next: { upTo in random.withLock { Int($0.next() % UInt64(upTo)) } }) else { return }
            }
        }
    }

    private struct SplitMix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// One round; whether it ended as wanted.
    private func overlap(seed: UInt64, next: @escaping @Sendable (Int) -> Int) async throws -> Bool {
        var ends = false
        try await withInbox { pool, _ in
            let day = try Self.dayAfterTomorrow("-")
            let last = Mutex<[String: String]>([:])
            var parts: [Task<Void, any Error>] = []
            // Each email's reminder changes by itself; what it ends with is known.
            for (messageId, words) in [("1", "Bring the salad"), ("2", "Call Sam")] {
                parts.append(Task {
                    for _ in 0..<6 {
                        try await Task.sleep(for: .milliseconds(next(25)))
                        let time = next(4) == 0 ? nil : String(format: "%02d:%02d", 10 + next(8), next(60))
                        try await setReminder(messageId, time == nil ? nil : words, time: time, pool)
                        last.withLock { $0[messageId] = time }
                    }
                })
            }
            parts.append(Task { for _ in 0..<6 { try await Task.sleep(for: .milliseconds(next(25))); await ProactiveNotifyService.shared.onInboxUpdated() } })
            parts.append(Task {
                for _ in 0..<2 {
                    try await Task.sleep(for: .milliseconds(next(40)))
                    try await PromptStore.shared.enterDemo()
                    try await Task.sleep(for: .milliseconds(next(20)))
                    try await PromptStore.shared.leaveDemo()
                }
            })
            let on = next(3) != 0
            parts.append(Task {
                for value in [false, true, on] {
                    try await Task.sleep(for: .milliseconds(next(40)))
                    UserDefaults.standard.set(value, forKey: ProactiveNotifyService.enabledKey)
                    await ProactiveNotifyService.shared.planDueNotifications()
                }
            })
            for part in parts { try await part.value }
            var wanted: [String: Date] = [:]
            if on {
                for (messageId, time) in last.withLock({ $0 }) {
                    wanted["due_m:\(try #require(try await rfc822(messageId, pool)))"] = try Self.minute(day, time, before: 30)
                }
            }
            let expected = wanted
            _ = try await Self.waitFor(3) { await Self.plannedTimes() == expected }
            try await Task.sleep(for: .milliseconds(100))
            let times = await Self.plannedTimes()
            ends = times == expected
            #expect(times == expected, "seed \(seed), on \(on)")
        }
        return ends
    }

    /// The email's Message-ID as a reminder's hash has it.
    private func rfc822(_ messageId: String, _ pool: DatabasePool) async throws -> String? {
        let header = try await pool.read { try MessageHeader.filter(Column("messageId") == messageId).fetchOne($0) }
        guard let header else { return nil }
        return header.rfc822MessageId.flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) } ?? header.id
    }

    // MARK: - An entry under an older key

    @Test("A reminder switched off under its older key stays off, its list settles, and it can be switched on again")
    func movedToItsKeyOnce() async throws {
        try await withInbox { pool, _ in
            try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET rfc822MessageId = 'salad@example.com' WHERE messageId = '1'") }
            let email = try #require(try await pool.read { try MessageHeader.filter(Column("messageId") == "1").fetchOne($0) })
            DisabledRemindersStore.setEnabled(hash: "m:\(email.id)", enabled: false)
            try await setReminder("1", "Bring the salad", pool)
            #expect(try await Self.waitFor { ReminderBuilder.keptUserReminders() != nil }, "the list settles")
            let off = await ReminderBuilder.buildReminderList(includeDisabled: true).map(\.enabled)
            #expect(off == [false])
            DisabledRemindersStore.setEnabled(hash: "m:salad@example.com", enabled: true)
            let after = try await Self.plannedOnce { $0 == ["due_m:salad@example.com"] }
            #expect(after == ["due_m:salad@example.com"])
        }
    }
}
