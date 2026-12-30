/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
import UserNotifications
@testable import TabMail

/// THE INVARIANT: a read of the emails that failed says nothing about the reminders (#2419). Nobody after it is told there
/// are none, no planned notice goes, and what the person switched off stays off.
/// The read fails because its task was cancelled, as iOS's end of a background run does. Real: the database, the list, the
/// planner, iOS's notification centre. Made up: the email and its reminder, and the cancel, which comes from the test.
@MainActor
@Suite("A reminder list that could not be read", .serialized, .processGlobalState)
struct ReminderListReadFailsTests {
    private static let keys = [
        "proactive.reached_out_ids", "disabled_reminders_v2", "didAutoDisableOverdueReminders", "firstLaunchDate",
        ProactiveNotifyService.enabledKey, ProactiveNotifyService.windowDaysKey, ProactiveNotifyService.advanceMinutesKey,
    ]

    /// One email in the Inbox with a reminder due the day after tomorrow, or `daysAgo` days ago.
    private func withReminder(daysAgo: Int = -2, _ body: () async throws -> Void) async throws {
        let center = UNUserNotificationCenter.current()
        try #require(try await center.requestAuthorization(options: [.alert, .sound, .provisional]))
        let saved = Self.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for key in Self.keys { UserDefaults.standard.removeObject(forKey: key) }
        center.removeAllPendingNotificationRequests()
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            ReminderBuilder.invalidateCache()
            center.removeAllPendingNotificationRequests()
            for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool, lastKnownUidValidity: 10)
        try FolderEpochTestFixture.insertHeaders(accountId: "acc1", path: "INBOX", uids: [1], pool: pool)
        let due = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date().addingTimeInterval(-Double(daysAgo) * 86_400))
        let day = try String(format: "%04d-%02d-%02d", #require(due.year), #require(due.month), #require(due.day))
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE messageHeader SET isInInbox = 1, observedUidValidity = 10, reminderContent = 'Bring the salad', reminderDate = ?, actionTag = 'reply'",
                arguments: [day])
        }
        ReminderBuilder.invalidateCache()
        await ProactiveNotifyService.shared.startAsNewProcessForTesting()
        try await body()
        await ProactiveNotifyService.shared.startAsNewProcessForTesting()
    }

    /// `work` in a task cancelled before it runs.
    private func cancelled<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { while !Task.isCancelled { await Task.yield() }; return try await work() }
        task.cancel()
        return try await task.value
    }

    private nonisolated static func list() async -> [String] {
        await ReminderBuilder.buildReminderList(includeDisabled: true).map(\.content)
    }

    private nonisolated static func planned() async -> Int {
        await UNUserNotificationCenter.current().pendingNotificationRequests().filter { $0.identifier.hasPrefix("due_") }.count
    }

    @Test("The next reader gets the reminders")
    func nextReader() async throws {
        try await withReminder {
            let failed = try await cancelled { await ReminderBuilder.readReminderList() == nil }
            try #require(failed, "control: the read failed")
            let next = await Self.list()
            #expect(next == ["Bring the salad"])
        }
    }

    @Test("What is planned stays")
    func plannedStays() async throws {
        try await withReminder {
            await ProactiveNotifyService.shared.onInboxUpdated()
            let before = await Self.planned()
            try #require(before == 1, "control: planned")
            ReminderBuilder.invalidateCache()
            try await cancelled {
                await ProactiveNotifyService.shared.onInboxUpdated()
                await ProactiveNotifyService.shared.onForegroundReturn()
                await ProactiveNotifyService.shared.refreshActiveReminders()
            }
            await ProactiveNotifyService.shared.planDueNotifications()
            let after = await Self.planned()
            #expect(after == 1)
        }
    }

    @Test("What was switched off long ago stays off")
    func switchedOffStays() async throws {
        try await withReminder {
            let hash = try #require(await ReminderBuilder.buildReminderList(includeDisabled: true).first).hash
            let old = [hash: DisabledRemindersStore.DisabledEntry(enabled: false, ts: "1970-01-01T00:00:00Z")]
            UserDefaults.standard.set(try JSONEncoder().encode(old), forKey: "disabled_reminders_v2")
            ReminderBuilder.invalidateCache()
            _ = try await cancelled { await Self.list() }
            ReminderBuilder.invalidateCache()
            let later = await ReminderBuilder.buildReminderList(includeDisabled: true).map(\.enabled)
            #expect(later == [false])
        }
    }

    @Test("The first launch still switches off what was overdue before it")
    func firstLaunch() async throws {
        try await withReminder(daysAgo: 5) {
            UserDefaults.standard.set(Date(), forKey: "firstLaunchDate")
            _ = try await cancelled { await Self.list() }
            let later = await ReminderBuilder.buildReminderList(includeDisabled: true).map(\.enabled)
            #expect(later == [false])
        }
    }

    @Test("The assistant isn't told that there is no such reminder")
    func assistant() async throws {
        try await withReminder {
            let answer = try await cancelled { try await ReminderDelTool().execute(arguments: ["text": .string("salad")]) }
            #expect(answer.contains("could not read the reminders"), "\(answer)")
        }
    }
}
