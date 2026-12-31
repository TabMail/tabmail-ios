/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// An email reminder is stored AI text (`MessageHeader.reminderContent`) with its row's entries: `reminder_del` matches
/// it decoded, as the user and the model read it, and gives it back stored, its own id carried (TB:
/// `deleteEmailReminder`).
@MainActor
@Suite("Email reminders' stored text", .serialized, .processGlobalState)
struct ReminderStoredTextTests {
    nonisolated static let token = "[CODE_k3m9q2x7wd]"
    nonisolated static let entries = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")])

    /// Runs `body` with an installed database holding one inbox row whose reminder reads "Pay `token` for `tag`", with
    /// the row's entries, and an empty disabled-reminders map. With `second`, another row's reads "Call Sam for `tag`".
    private func withReminder(due: String? = nil, gap: String = " ", second: Bool = false, _ body: @MainActor (_ tag: String, _ defaults: UserDefaults) async throws -> Void) async throws {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reminder-stored-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { s in
            let old = s
            s = app
            return old
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let tag = "invoice-" + UUID().uuidString.prefix(8).lowercased()
        try await pool.write { db in
            let account = Account(emailAddress: "user@example.com", displayName: "User", provider: .gmail)
            try account.save(db)
            let folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: account.id)
            try folder.save(db)
            var header = MessageHeader(messageId: tag, subject: "Invoice", from: "Sender", fromAddress: "sender@example.com",
                                       to: "user@example.com", date: Date(), snippet: "", folderId: folder.id,
                                       accountId: account.id, folderPath: "INBOX", isInInbox: true)
            header.reminderContent = "Pay \(Self.token)\(gap)for \(tag)"
            header.reminderDate = due
            header.reminderTime = due == nil ? nil : "09:30"
            header.privacyValues = Self.entries.json
            header.rfc822MessageId = "<" + tag + "@example.com>"
            try header.save(db)
            guard second else { return }
            header = MessageHeader(messageId: tag + "-2", subject: "Call", from: "Sender", fromAddress: "sender@example.com",
                                   to: "user@example.com", date: Date(), snippet: "", folderId: folder.id,
                                   accountId: account.id, folderPath: "INBOX", isInInbox: true)
            header.reminderContent = "Call Sam for \(tag)"
            header.rfc822MessageId = "<" + tag + "-2@example.com>"
            try header.save(db)
        }
        ReminderBuilder.invalidateCache()
        defer { ReminderBuilder.invalidateCache() }
        let suite = "reminder-stored-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("{}".utf8), forKey: "disabled_reminders_v2")
        try await body(tag, defaults)
    }

    @Test("The built reminder keeps its row's entries; a screen reads it decoded")
    func builtReminderKeepsEntries() async throws {
        try await withReminder { tag, defaults in
            let reminders = await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { await ReminderBuilder.buildReminderList(includeDisabled: true) }
            }.value
            let reminder = try #require(reminders.first { $0.content.hasSuffix(tag) })
            #expect(reminder.content == "Pay \(Self.token) for \(tag)", "the stored form, which its hash keys on")
            #expect(reminder.values == Self.entries)
            #expect(reminder.shownContent == "Pay 482913 for \(tag)")
        }
    }

    /// The AI wrote the reminder with an address it read in an email, a backslash before each bracket.
    @Test("An email's reminder shows the email's own address; reminder_del finds it by the words the model read")
    func anAddressIsShownExact() async throws {
        try await withReminder(gap: #" at https://en.example.org/wiki/Name_\(city\) "#) { tag, defaults in
            let exact = "Pay 482913 at https://en.example.org/wiki/Name_(city) for \(tag)"
            let reminders = await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { await ReminderBuilder.buildReminderList(includeDisabled: true) }
            }.value
            let reminder = try #require(reminders.first { $0.content.hasSuffix(tag) })
            #expect(reminder.shownContent == exact)
            #expect(ProactiveNotifyService.dueContent(for: reminder, fallbackLabel: "Today").body.hasSuffix(": " + exact), "its notice")

            let sink = CardAnswerSink(accept: false)
            let output = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { try await PrivacyToolHarness.output(
                    of: ReminderDelTool(), arguments: ["text": .string(#"Name_\(city\) for "# + tag)], sink: sink) }
            }.value
            #expect(output.contains("snoozed"), "\(output)")
            #expect(sink.notices == ["Reminder turned off: " + exact])
        }
    }

    private nonisolated static func reminder(_ content: String, source: String) -> Reminder {
        Reminder(type: "reminder", content: content, dueDate: nil, dueTime: nil, source: source, hash: "h", enabled: true,
                 action: nil, messageId: nil, uniqueId: nil, subject: nil, from: nil, instruction: nil, scheduleDays: nil,
                 scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil, values: .empty)
    }

    @Test("A reminder in the knowledge base is shown as it is written there, in its notifications too")
    func aKBReminderStaysAsWritten() {
        let written = #"See https://en.example.org/wiki/Name_\(city\)"#
        let reminder = Self.reminder(written, source: "kb")
        #expect(reminder.shownContent == written)
        #expect(ProactiveNotifyService.nudgeRequest(for: reminder, header: nil).content.body == written)
        #expect(ProactiveNotifyService.dueContent(for: reminder, fallbackLabel: "Upcoming").body == "Upcoming: \(written)")
    }

    @Test("A link with words in an email's reminder stays as written")
    func aLinkWithWordsStaysAsWritten() {
        let written = #"See [the page](https://en.example.org/wiki/Name_\(city\))"#
        #expect(Self.reminder(written, source: "message").shownContent == written)
    }

    @Test("The app's new-email notifications show the address as the email has it, in a summary and in a reminder")
    func newEmailNotificationsShowTheExactAddress() throws {
        let given = #"See https://en.example.org/wiki/Name_\(city\)"#, exact = "See https://en.example.org/wiki/Name_(city)"
        #expect(ProactiveNotifyService.nudgeRequest(for: Self.reminder(given, source: "message"), header: nil).content.body == exact)
        var header = MessageHeader(messageId: "m1", subject: "Plan", from: "Sender", fromAddress: "sender@example.com",
                                   to: "user@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
                                   accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        header.actionTag = .reply
        header.summaryBlurb = given
        #expect(try #require(AccountManager.replyRequest(for: header)).content.body == exact, "a summary")
        header.reminderContent = given
        #expect(try #require(AccountManager.replyRequest(for: header)).content.body == exact, "a reminder")
    }

    @Test("reminder_del matches the decoded text and gives the reminder back with its id carried, never its value", arguments: [false, true])
    func deleteMatchesDecodedAndGivesStored(dated: Bool) async throws {
        let due = dated ? Date(timeIntervalSinceNow: 5 * 86_400).formatted(.iso8601.year().month().day()) : nil
        try await withReminder(due: due) { tag, defaults in
            let sink = CardAnswerSink(accept: false)
            let output = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { try await PrivacyToolHarness.output(of: ReminderDelTool(), arguments: ["text": .string("482913 for \(tag)")], sink: sink) }
            }.value
            #expect(sink.notices == ["Reminder turned off: \(due.map { "Due \($0) 09:30, " } ?? "")Pay 482913 for \(tag)"], "the chat shows it as the user reads it")
            #expect(output.contains("snoozed"), "the decoded text matched: \(output)")
            #expect(output.contains(Self.token), "the id is sent as written: \(output)")
            #expect(!output.contains("482913"))
        }
    }

    @Test("reminder_del finds an email's reminder across a line break, in the reminder or in the words", arguments: ["\n", " "])
    func deleteMatchesAcrossALineBreak(gap: String) async throws {
        try await withReminder(gap: gap) { tag, defaults in
            let output = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { try await PrivacyToolHarness.output(of: ReminderDelTool(), arguments: ["text": .string("482913\nfor \(tag)\n")],
                                                           sink: CardAnswerSink(accept: nil)) }
            }.value
            #expect(output.contains("snoozed"), "\(output)")
        }
    }

    @Test("reminder_del finds an email's reminder written with a curly apostrophe or a no-break space, by the same words or plain ones",
          arguments: [("\u{2019}s bill ", "'s bill "), ("\u{A0}", " ")], [true, false])
    func deleteMatchesTheTypedForm(gap: (typed: String, plain: String), plainWords: Bool) async throws {
        try await withReminder(gap: gap.typed, second: true) { tag, defaults in
            let words = "Pay 482913\(plainWords ? gap.plain : gap.typed)for \(tag)"
            let output = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task { try await PrivacyToolHarness.output(of: ReminderDelTool(), arguments: ["text": .string(words)],
                                                           sink: CardAnswerSink(accept: nil)) }
            }.value
            #expect(output.contains("snoozed"), "\(output)")
            let map = try JSONDecoder().decode([String: DisabledRemindersStore.DisabledEntry].self,
                                               from: try #require(defaults.data(forKey: "disabled_reminders_v2")))
            #expect(map.count == 1, "only the named one")
        }
    }

    @Test("reminder_del turns off only the one email's reminder its words name", arguments: [
        ("482913 for ", "snoozed"), ("for ", "be more specific"), ("Pay Sam for ", "No reminder found"),
    ])
    func deleteTurnsOffOnlyTheOneNamed(words: String, answer: String) async throws {
        try await withReminder(second: true) { tag, defaults in
            let (output, reminders) = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task {
                    let reminders = await ReminderBuilder.buildReminderList(includeDisabled: true).filter { $0.content.hasSuffix(tag) }
                    let output = try await PrivacyToolHarness.output(
                        of: ReminderDelTool(), arguments: ["text": .string(words + tag)], sink: CardAnswerSink(accept: nil))
                    return (output, reminders)
                }
            }.value
            #expect(reminders.count == 2, "control: both reminders are there")
            #expect(output.contains(answer), "\(output)")
            let map = try JSONDecoder().decode([String: DisabledRemindersStore.DisabledEntry].self,
                                               from: try #require(defaults.data(forKey: "disabled_reminders_v2")))
            let named = reminders.filter { answer == "snoozed" && $0.shownContent.contains(words) }.map(\.hash)
            #expect(Set(map.keys) == Set(named))
            #expect(named.count == (answer == "snoozed" ? 1 : 0))
        }
    }

    @Test("reminder_del with no recorder throws before it snoozes anything")
    func deleteWithNoRecorderWritesNothing() async throws {
        try await withReminder { tag, defaults in
            await #expect(throws: PrivacyFilterError.noRecorder) {
                try await DisabledRemindersStore.withTestDefaults(defaults) {
                    Task { try await ReminderDelTool().execute(arguments: ["text": .string("482913 for \(tag)")]) }
                }.value
            }
            let map = try JSONDecoder().decode([String: DisabledRemindersStore.DisabledEntry].self,
                                               from: try #require(defaults.data(forKey: "disabled_reminders_v2")))
            #expect(map.isEmpty, "nothing was snoozed")
        }
    }
}
