/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

// MARK: - Reminder Struct Tests

@Suite("Reminder Struct")
struct ReminderTests {

    @Test("Reminder init with all fields")
    func initAllFields() {
        let r = Reminder(
            type: "reminder",
            content: "Follow up with Bob",
            dueDate: "2024-03-20",
            dueTime: "14:00",
            source: "message",
            hash: "abc123",
            enabled: true,
            action: "reply",
            messageId: "msg1",
            uniqueId: "u1",
            subject: "Re: Budget",
            from: "bob@test.com",
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
        #expect(r.content == "Follow up with Bob")
        #expect(r.dueDate == "2024-03-20")
        #expect(r.dueTime == "14:00")
        #expect(r.source == "message")
        #expect(r.hash == "abc123")
        #expect(r.enabled == true)
        #expect(r.action == "reply")
        #expect(r.messageId == "msg1")
        #expect(r.subject == "Re: Budget")
    }

    @Test("Reminder with minimal fields (KB source)")
    func kbSourceReminder() {
        let r = Reminder(
            type: "reminder",
            content: "Weekly standup every Monday",
            dueDate: nil,
            dueTime: nil,
            source: "kb",
            hash: "kb_hash_1",
            enabled: true,
            action: nil,
            messageId: nil,
            uniqueId: nil,
            subject: nil,
            from: nil,
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
        #expect(r.source == "kb")
        #expect(r.dueDate == nil)
        #expect(r.messageId == nil)
    }

    @Test("Reminder disabled state")
    func disabledReminder() {
        let r = Reminder(
            type: "reminder",
            content: "Disabled reminder",
            dueDate: nil, dueTime: nil,
            source: "message", hash: "h1", enabled: false,
            action: nil, messageId: nil, uniqueId: nil,
            subject: nil, from: nil,
            instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil, values: .empty
        )
        #expect(r.enabled == false)
    }
}

// MARK: - isUrgent Tests

@Suite("ReminderBuilder.isUrgent")
struct IsUrgentTests {

    /// Helper to make a Reminder with a given dueDate string.
    private func makeReminder(dueDate: String?, dueTime: String? = nil) -> Reminder {
        Reminder(
            type: "reminder",
            content: "test",
            dueDate: dueDate,
            dueTime: dueTime,
            source: "kb",
            hash: "h",
            enabled: true,
            action: nil,
            messageId: nil,
            uniqueId: nil,
            subject: nil,
            from: nil,
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
    }

    @Test("No due date is not urgent")
    func noDueDate() {
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: nil)) == false)
    }

    @Test("Malformed date is not urgent")
    func malformedDate() {
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: "not-a-date")) == false)
    }

    @Test("Incomplete date parts is not urgent")
    func incompleteDateParts() {
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: "2024-03")) == false)
    }

    @Test("Non-numeric date parts is not urgent")
    func nonNumericDateParts() {
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: "abc-def-ghi")) == false)
    }

    @Test("Today's date is urgent")
    func todayIsUrgent() {
        let calendar = Calendar.current
        let today = Date()
        let y = calendar.component(.year, from: today)
        let m = calendar.component(.month, from: today)
        let d = calendar.component(.day, from: today)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: dateStr)) == true)
    }

    @Test("Tomorrow's date is urgent")
    func tomorrowIsUrgent() {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date())!
        let y = calendar.component(.year, from: tomorrow)
        let m = calendar.component(.month, from: tomorrow)
        let d = calendar.component(.day, from: tomorrow)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: dateStr)) == true)
    }

    @Test("Yesterday (overdue) is urgent")
    func overdueIsUrgent() {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: Date())!
        let y = calendar.component(.year, from: yesterday)
        let m = calendar.component(.month, from: yesterday)
        let d = calendar.component(.day, from: yesterday)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: dateStr)) == true)
    }

    @Test("Far past overdue is urgent")
    func farPastIsUrgent() {
        let calendar = Calendar.current
        let pastDate = calendar.date(byAdding: .day, value: -30, to: Date())!
        let y = calendar.component(.year, from: pastDate)
        let m = calendar.component(.month, from: pastDate)
        let d = calendar.component(.day, from: pastDate)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: dateStr)) == true)
    }

    @Test("Day after tomorrow is not urgent")
    func dayAfterTomorrowNotUrgent() {
        let calendar = Calendar.current
        let future = calendar.date(byAdding: .day, value: 2, to: Date())!
        let y = calendar.component(.year, from: future)
        let m = calendar.component(.month, from: future)
        let d = calendar.component(.day, from: future)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: dateStr)) == false)
    }

    @Test("Far future date is not urgent")
    func farFutureNotUrgent() {
        #expect(ReminderBuilder.isUrgent(makeReminder(dueDate: "2099-12-31")) == false)
    }
}

// MARK: - formatDueLabelForCard Tests

@Suite("ReminderBuilder.formatDueLabelForCard")
struct FormatDueLabelForCardTests {

    private func makeReminder(dueDate: String?, dueTime: String? = nil) -> Reminder {
        Reminder(
            type: "reminder",
            content: "test",
            dueDate: dueDate,
            dueTime: dueTime,
            source: "kb",
            hash: "h",
            enabled: true,
            action: nil,
            messageId: nil,
            uniqueId: nil,
            subject: nil,
            from: nil,
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
    }

    @Test("No due date returns nil")
    func noDueDate() {
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: nil)) == nil)
    }

    @Test("Malformed date returns nil")
    func malformedDate() {
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: "bad")) == nil)
    }

    @Test("Incomplete date parts returns nil")
    func incompleteParts() {
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: "2024-03")) == nil)
    }

    @Test("Non-numeric parts returns nil")
    func nonNumericParts() {
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: "abc-def-ghi")) == nil)
    }

    @Test("Today shows 'Today'")
    func today() {
        let calendar = Calendar.current
        let now = Date()
        let y = calendar.component(.year, from: now)
        let m = calendar.component(.month, from: now)
        let d = calendar.component(.day, from: now)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr)) == "Today")
    }

    @Test("Today with time shows 'Today at HH:MM'")
    func todayWithTime() {
        let calendar = Calendar.current
        let now = Date()
        let y = calendar.component(.year, from: now)
        let m = calendar.component(.month, from: now)
        let d = calendar.component(.day, from: now)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr, dueTime: "14:30")) == "Today at 14:30")
    }

    @Test("Tomorrow shows 'Tomorrow'")
    func tomorrow() {
        let calendar = Calendar.current
        let tmrw = calendar.date(byAdding: .day, value: 1, to: Date())!
        let y = calendar.component(.year, from: tmrw)
        let m = calendar.component(.month, from: tmrw)
        let d = calendar.component(.day, from: tmrw)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr)) == "Tomorrow")
    }

    @Test("Tomorrow with time shows 'Tomorrow at HH:MM'")
    func tomorrowWithTime() {
        let calendar = Calendar.current
        let tmrw = calendar.date(byAdding: .day, value: 1, to: Date())!
        let y = calendar.component(.year, from: tmrw)
        let m = calendar.component(.month, from: tmrw)
        let d = calendar.component(.day, from: tmrw)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr, dueTime: "09:00")) == "Tomorrow at 09:00")
    }

    @Test("Yesterday shows overdue 1 day")
    func yesterdayOverdue() {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: Date())!
        let y = calendar.component(.year, from: yesterday)
        let m = calendar.component(.month, from: yesterday)
        let d = calendar.component(.day, from: yesterday)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr)) == "Overdue (1 day)")
    }

    @Test("3 days overdue shows plural days")
    func threeDaysOverdue() {
        let calendar = Calendar.current
        let past = calendar.date(byAdding: .day, value: -3, to: Date())!
        let y = calendar.component(.year, from: past)
        let m = calendar.component(.month, from: past)
        let d = calendar.component(.day, from: past)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        #expect(ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr)) == "Overdue (3 days)")
    }

    @Test("Future date shows 'Due EEE, MMM d'")
    func futureDate() {
        let calendar = Calendar.current
        let future = calendar.date(byAdding: .day, value: 7, to: Date())!
        let y = calendar.component(.year, from: future)
        let m = calendar.component(.month, from: future)
        let d = calendar.component(.day, from: future)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        let result = ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr))
        #expect(result != nil)
        #expect(result!.hasPrefix("Due "))
    }

    @Test("Future date with time includes time suffix")
    func futureDateWithTime() {
        let calendar = Calendar.current
        let future = calendar.date(byAdding: .day, value: 7, to: Date())!
        let y = calendar.component(.year, from: future)
        let m = calendar.component(.month, from: future)
        let d = calendar.component(.day, from: future)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        let result = ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr, dueTime: "16:00"))
        #expect(result != nil)
        #expect(result!.hasPrefix("Due "))
        #expect(result!.hasSuffix(" at 16:00"))
    }

    @Test("Overdue does not include time suffix")
    func overdueNoTimeSuffix() {
        let calendar = Calendar.current
        let past = calendar.date(byAdding: .day, value: -2, to: Date())!
        let y = calendar.component(.year, from: past)
        let m = calendar.component(.month, from: past)
        let d = calendar.component(.day, from: past)
        let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
        // Overdue format doesn't include time
        let result = ReminderBuilder.formatDueLabelForCard(makeReminder(dueDate: dateStr, dueTime: "10:00"))
        #expect(result == "Overdue (2 days)")
    }
}

// MARK: - remindersTree Tests

@Suite("ReminderBuilder.remindersTree")
struct FormatRemindersJSONTests {

    /// The tree's items as the field's JSON reads them (a tree with no stored text encodes as it is).
    static func items(_ tree: JSONValue) throws -> [[String: Any]] {
        try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(tree)) as? [[String: Any]])
    }

    @Test("No reminders is an empty array")
    func emptyArray() async throws {
        #expect(try Self.items(await ReminderBuilder.remindersTree([])).isEmpty)
    }

    @Test("Single reminder with all fields produces valid JSON")
    func singleReminderAllFields() async throws {
        let r = Reminder(
            type: "reminder",
            content: "Follow up",
            dueDate: "2024-03-20",
            dueTime: "14:00",
            source: "message",
            hash: "h1",
            enabled: true,
            action: "reply",
            messageId: "msg1",
            uniqueId: "u1",
            subject: "Budget",
            from: "bob@test.com",
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
        let parsed = try Self.items(await ReminderBuilder.remindersTree([r]))
        #expect(parsed.count == 1)
        let item = parsed[0]
        #expect(item["content"] as? String == "Follow up")
        #expect(item["source"] as? String == "message")
        #expect(item["dueDate"] as? String == "2024-03-20")
        #expect(item["dueTime"] as? String == "14:00")
        #expect(item["subject"] as? String == "Budget")
        #expect(item["from"] as? String == "bob@test.com")
        #expect(item["action"] as? String == "reply")
        // uniqueId and messageId are translated to numeric IDs
        #expect(item["uniqueId"] != nil)
        #expect(item["messageId"] != nil)
    }

    @Test("KB reminder with nil optional fields omits them from JSON")
    func kbReminderMinimalFields() async throws {
        let r = Reminder(
            type: "reminder",
            content: "Weekly standup",
            dueDate: nil,
            dueTime: nil,
            source: "kb",
            hash: "h2",
            enabled: true,
            action: nil,
            messageId: nil,
            uniqueId: nil,
            subject: nil,
            from: nil,
            instruction: nil,
            scheduleDays: nil,
            scheduleDate: nil,
            scheduleTime: nil,
            timezone: nil, rawLine: nil, values: .empty
        )
        let parsed = try Self.items(await ReminderBuilder.remindersTree([r]))
        #expect(parsed.count == 1)
        let item = parsed[0]
        #expect(item["content"] as? String == "Weekly standup")
        #expect(item["source"] as? String == "kb")
        // Nil fields should not be present
        #expect(item["dueDate"] == nil)
        #expect(item["dueTime"] == nil)
        #expect(item["subject"] == nil)
        #expect(item["from"] == nil)
        #expect(item["action"] == nil)
        #expect(item["uniqueId"] == nil)
        #expect(item["messageId"] == nil)
    }

    @Test("Multiple reminders produce array with correct count")
    func multipleReminders() async throws {
        let reminders = [
            Reminder(type: "reminder", content: "First", dueDate: nil, dueTime: nil, source: "kb", hash: "h1", enabled: true, action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil, instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil, values: .empty),
            Reminder(type: "reminder", content: "Second", dueDate: "2024-06-01", dueTime: nil, source: "message", hash: "h2", enabled: true, action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil, instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil, values: .empty),
            Reminder(type: "reminder", content: "Third", dueDate: nil, dueTime: nil, source: "kb", hash: "h3", enabled: true, action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil, instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil, values: .empty),
        ]
        let parsed = try Self.items(await ReminderBuilder.remindersTree(reminders))
        #expect(parsed.count == 3)
    }

    @Test("A reminder's content goes encoded with its entries, and as plain text with none")
    func contentCarriesTheEntries() async throws {
        let entries = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")])
        func reminder(_ values: PrivacyValues) -> Reminder {
            Reminder(type: "reminder", content: "Use [CODE_k3m9q2x7wd]", dueDate: nil, dueTime: nil, source: "message",
                     hash: "h", enabled: true, action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil,
                     instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil,
                     values: values)
        }
        guard case .array(let stored) = await ReminderBuilder.remindersTree([reminder(entries)]),
              case .dictionary(let item) = stored.first, case .encoded(let content) = item["content"] else {
            Issue.record("the content is an encoded text"); return
        }
        #expect(content.text == "Use [CODE_k3m9q2x7wd]")
        #expect(content.values == entries)
        #expect(reminder(entries).shownContent == "Use 482913", "a screen reads it decoded")
        let plain = try Self.items(await ReminderBuilder.remindersTree([reminder(.empty)]))
        #expect(plain.first?["content"] as? String == "Use [CODE_k3m9q2x7wd]")
    }
}

// MARK: - Cache Integration Tests

@Suite("ReminderBuilder Cache Integration")
struct ReminderBuilderCacheIntegrationTests {

    @Test("invalidateCache clears both parser and list caches with explicit lazy rebuild")
    func invalidateCacheClearsAll() async {
        ReminderBuilder.invalidateCache()
        ReminderBuilder.invalidateCache()
        _ = await ReminderBuilder.buildReminderList(includeDisabled: true)
    }
}

#if DEBUG
@Suite("ReminderBuilder rebuild policy", .serialized)
struct ReminderBuilderRebuildPolicyTests {
    @Test("injected XCTest environments skip only the proactive warm-up")
    func injectedEnvironmentDecision() {
        #expect(ReminderRebuildPolicy.decision(environment: [:]) == .proactive)
        #expect(ReminderRebuildPolicy.decision(environment: [
            "XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"
        ]) == .skippedUnitTestHost)
        #expect(ReminderRebuildPolicy.decision(environment: [
            "XCTestBundlePath": "/tmp/TabMailTests.xctest"
        ]) == .skippedUnitTestHost)
    }

    @Test("ordinary app-hosted unit-test host skips proactive warm-up")
    func unitTestHostSkipsProactiveWarmup() {
        let environment = ProcessInfo.processInfo.environment
        let isXCTestHost = environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
        #expect(isXCTestHost, "this invariant must run in the ordinary XCTest app host")
        #expect(ReminderRebuildPolicy.hostDecision == .skippedUnitTestHost)
    }
}
#endif
