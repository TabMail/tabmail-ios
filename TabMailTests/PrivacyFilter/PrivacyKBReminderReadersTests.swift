/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A knowledge-base reminder stored as AI text (its value as its id, with its entry) reads as the value everywhere a
/// reminder is read: the reminder list, its disabled hash, `reminder_del`, `kb_del` and the Reminders screen's Delete.
/// The hash is taken over the decoded text, so a reminder disabled while its line was plain stays disabled once the
/// line is stored encoded, and every app keys it the same (TB: `getTaskHash` over the decoded text).
@MainActor
@Suite("Knowledge-base reminders stored with an entry, each reader", .serialized, .processGlobalState)
struct PrivacyKBReminderReadersTests {
    let store = PromptStore.shared
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")

    /// Runs `body` with the knowledge base holding "- [Reminder] Pay rent `tag` with [CODE_k3m9q2x7wd]" and its entry,
    /// Device Sync off and an empty disabled-reminders map; the line is removed after.
    private func withReminder(_ body: @MainActor (_ tag: String, _ defaults: UserDefaults) async throws -> Void) async throws {
        let syncKey = "device_sync_auto_enabled"
        let savedSync = UserDefaults.standard.object(forKey: syncKey)
        UserDefaults.standard.set(false, forKey: syncKey)
        DeviceSyncService.shared.disconnect()
        defer { UserDefaults.standard.set(savedSync, forKey: syncKey) }
        let tag = PromptStoreTestCleanup.tag()
        let seeded = await store.edit("seed kb reminder") { hold in
            try hold.editText(.kb) { current in
                PrivacyEncodedText(text: current.text + "\n- [Reminder] Pay rent \(tag) with [CODE_k3m9q2x7wd]",
                                   values: current.values.merging(PrivacyValues([Self.gate])))
            }
        }
        #expect(seeded == .saved)
        let stored = PromptStore.storedSnapshot(.kb).text
        #expect(stored.contains("Pay rent \(tag) with [CODE_k3m9q2x7wd]"), "control: the line is stored with the id")
        #expect(!stored.contains(Self.gate.value), "control: the stored line holds no value")
        ReminderBuilder.invalidateCache()
        let suite = "kb-reminder-readers-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("{}".utf8), forKey: "disabled_reminders_v2")
        try await body(tag, defaults)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        ReminderBuilder.invalidateCache()
    }

    private func build(_ defaults: UserDefaults) async -> [Reminder] {
        ReminderBuilder.invalidateCache()
        return await DisabledRemindersStore.withTestDefaults(defaults) {
            Task { await ReminderBuilder.buildReminderList(includeDisabled: true) }
        }.value
    }

    private func kbLines(_ tag: String) -> [String] {
        PromptStore.storedSnapshot(.kb).text.split(separator: "\n").map(String.init).filter { $0.contains(tag) }
    }

    @Test("The reminder reads as the value, and its hash is the plain line's: a reminder disabled while plain stays disabled")
    func builtReminderReadsDecodedAndKeepsItsDisabledHash() async throws {
        try await withReminder { tag, defaults in
            let plain = "Pay rent \(tag) with \(Self.gate.value)"
            let plainHash = DisabledRemindersStore.hashReminder(source: "kb", content: plain, uniqueId: nil)
            let disabled = DisabledRemindersStore.withTestDefaults(defaults) {
                DisabledRemindersStore.setEnabled(hash: plainHash, enabled: false)
            }
            #expect(disabled, "control: the plain line's reminder was disabled")
            let reminder = try #require(await build(defaults).first { $0.source == "kb" && $0.content.contains(tag) })
            #expect(reminder.content == plain, "the reminder reads as the value")
            #expect(reminder.hash == plainHash, "the hash is taken over the decoded text")
            #expect(!reminder.enabled, "a reminder disabled while its line was plain stays disabled")
        }
    }

    @Test("reminder_del with the value's words deletes the stored line")
    func reminderDeleteMatchesDecoded() async throws {
        try await withReminder { tag, defaults in
            let output = try await DisabledRemindersStore.withTestDefaults(defaults) {
                Task {
                    try await PrivacyToolHarness.output(of: ReminderDelTool(),
                                                        arguments: ["text": .string("rent \(tag) with \(Self.gate.value)")])
                }
            }.value
            #expect(kbLines(tag).isEmpty, "the stored line is deleted: \(output)")
        }
    }

    @Test("kb_del with the statement as a person reads it deletes the stored line")
    func knowledgeBaseDeleteMatchesDecoded() async throws {
        try await withReminder { tag, _ in
            let output = try await PrivacyToolHarness.output(
                of: KBDelTool(), arguments: ["statement": .string("[Reminder] Pay rent \(tag) with \(Self.gate.value)")],
                sink: CardAnswerSink(accept: true))
            #expect(kbLines(tag).isEmpty, "the stored line is deleted: \(output)")
        }
    }

    @Test("The Reminders screen finds the stored bullet of a reminder that reads as the value, and deletes it")
    func remindersScreenFindsTheStoredBullet() async throws {
        try await withReminder { tag, defaults in
            let reminder = try #require(await build(defaults).first { $0.source == "kb" && $0.content.contains(tag) })
            let shown = try #require(KBReminderDeletion.shown(for: reminder, in: store.shown(.knowledgeBase)))
            #expect(shown.text.contains("[CODE_k3m9q2x7wd]"), "control: the bullet as stored holds the id: \(shown.text)")
            #expect(await KBReminderDeletion.delete(shown, in: store).value == .saved)
            #expect(kbLines(tag).isEmpty, "the stored line is deleted")
        }
    }
}
