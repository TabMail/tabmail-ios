/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `reminder_del` tool matching TB addon's `reminder_del.js`.
/// Dual-path: deletes KB reminders permanently, snoozes email-based reminders.
/// Registered in `ToolRegistry` at app startup.
struct ReminderDelTool: AgentTool, Sendable {
    let name = "reminder_del"

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    /// An email reminder's text is matched decoded (as the user and the model read it) and given back stored, through
    /// the round's recorder (`ToolInvocation.privacyRound`) with its own entries. TB: `deleteEmailReminder`.
    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // The call belongs to the mode it started in (DS-DEMO): the demo-switch count is taken before anything
        // awaits and the prompt store compares it when the call's turn comes.
        let entered = PromptStore.switchesSeen
        // The email-reminder fallback awaits the reminder build before it writes, so it carries the change
        // counter the call started with (DS-DEMO): a demo switch in between refuses its write.
        let started = ChangeCounter.device.current
        guard case .string(let rawText) = arguments["text"] else {
            BackgroundSyncLogger.logDebug("[ReminderDelTool] Missing or empty 'text'")
            return #"{"error": "missing text"}"#
        }

        let text = PatchApplierUtils.oneLine(AIService.normalizeUnicode(rawText))
        guard !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[ReminderDelTool] Empty text after normalization")
            return #"{"error": "missing text"}"#
        }

        BackgroundSyncLogger.logDebug("[ReminderDelTool] Searching for reminder (len=\(text.count))")

        // The search and the delete in one hold of the prompt store: the reminder deleted is one the
        // search found in the knowledge base as it is now, never one that arrived after an earlier read
        // (DS-CAPTURE). The commit sends it (Device Sync).
        let wanted = PatchApplierUtils.comparable(text)
        let found = await { @MainActor () async -> (matches: [String], outcome: PromptEditOutcome) in
            var matches: [String] = []
            let outcome = await PromptStore.shared.edit("reminder_del tool", entered: entered) { hold in
                try hold.editText(.kb) { current in
                    // Stored AI text: the words are matched against each line decoded; the stored line is deleted.
                    let found = Self.reminderStatements(in: current, matching: wanted)
                    matches = found.map(\.statement)
                    guard found.count == 1 else { return nil }
                    BackgroundSyncLogger.logDebug("[ReminderDelTool] Found match, deleting (len=\(matches[0].count))")
                    var lines = current.text.components(separatedBy: "\n")
                    lines.remove(at: found[0].line)
                    return PrivacyEncodedText(text: lines.joined(separator: "\n"), values: current.values)
                }
            }
            return (matches, outcome)
        }()

        // Refused before the search ran: the model is told why.
        if let refusal = KBToolEdit.refusal(found.outcome) { return refusal }

        if found.matches.isEmpty && found.outcome == .unchanged {
            // No KB match — search email-based (message) reminders and snooze if found
            BackgroundSyncLogger.logDebug("[ReminderDelTool] No KB match, searching message reminders...")
            return try await handleMessageReminderDeletion(text: text, wanted: wanted, since: started,
                                                           invocation: invocation)
        }

        if found.matches.count > 1 {
            BackgroundSyncLogger.logDebug("[ReminderDelTool] \(found.matches.count) matching reminders found, returning list for clarification")
            // Strip [Reminder] prefix for cleaner display
            let cleaned = found.matches.map(KBPatchApplier.withoutReminderTag)
            let resultDict: [String: Any] = [
                "error": "Multiple reminders match '\(text)'. Please be more specific.",
                "matches": cleaned,
            ]
            return ToolJSON.string(from: resultDict)
        }

        guard found.outcome == .saved, let statement = found.matches.first else {
            BackgroundSyncLogger.logDebug("[ReminderDelTool] applyKBPatch failed or no change (\(found.outcome))")
            return #"{"error": "failed to delete reminder from knowledge base"}"#
        }
        BackgroundSyncLogger.logDebug("[ReminderDelTool] Persisted user_kb.md")

        BackgroundSyncLogger.logDebug("[ReminderDelTool] Success")
        await invocation.uiSink?.deliverNotice("Reminder removed: \(KBPatchApplier.shown(statement, reminder: true))")
        let resultDict: [String: Any] = ["ok": true, "removed": statement]
        return ToolJSON.string(from: resultDict)
    }

    /// The KB reminder lines ("- Reminder: …" or "- [Reminder] …") whose decoded text contains `wanted`, both comparable
    /// (`PatchApplierUtils.comparable`): each line's index in the stored text, and its decoded text without the leading "- ".
    private static func reminderStatements(in kb: PrivacyEncodedText, matching wanted: String) -> [(line: Int, statement: String)] {
        let reminderPattern = /^-\s*(?:Reminder:|\[Reminder\])/.ignoresCase()
        var matches: [(line: Int, statement: String)] = []
        for (index, line) in kb.text.components(separatedBy: "\n").enumerated() {
            let trimmed = PrivacyStoredText.decode(line, values: kb.values).trimmingCharacters(in: .whitespaces)
            guard trimmed.prefixMatch(of: reminderPattern) != nil else { continue }
            if PatchApplierUtils.comparable(trimmed).contains(wanted) {
                matches.append((index, trimmed.replacingOccurrences(of: "^-\\s*", with: "", options: .regularExpression)))
            }
        }
        return matches
    }

    // MARK: - Message Reminder Snoozing

    /// Search message reminders and snooze (disable) if found.
    /// Matches TB's email-reminder fallback path in `reminder_del.js`.
    private func handleMessageReminderDeletion(text: String, wanted: String, since started: UUID,
                                               invocation: ToolInvocation) async throws -> String {
        guard let allReminders = await ReminderBuilder.readReminderList() else {
            return #"{"error": "could not read the reminders; try again"}"#
        }
        let messageMatches = allReminders.filter {
            $0.source == "message" && PatchApplierUtils.comparable($0.decodedContent).contains(wanted)
        }
        /// A match as the model reads it: its stored text, its own ids carried.
        func given(_ reminder: Reminder) throws -> String {
            if reminder.values.isEmpty { return reminder.content }
            guard let round = invocation.privacyRound else { throw PrivacyFilterError.noRecorder }
            return MemoryStoredText.piece(reminder.content, values: reminder.values, recorder: round.recorder)
        }

        if messageMatches.count == 1 {
            let reminder = messageMatches[0]
            let snoozed = try given(reminder) // before the write: a refusal writes nothing
            BackgroundSyncLogger.logDebug("[ReminderDelTool] Found email-reminder, snoozing (len=\(reminder.content.count))")
            // Refused, with nothing written, when the change counter moved since the call started (DS-DEMO).
            guard DisabledRemindersStore.setEnabled(hash: reminder.hash, enabled: false, since: started) else {
                return #"{"error": "could not save the change; try again"}"#
            }
            BackgroundSyncLogger.logDebug("[ReminderDelTool] Success (email-reminder snoozed)")
            let due = [reminder.dueDate, reminder.dueTime].compactMap { $0 }.joined(separator: " ")
            await invocation.uiSink?.deliverNotice(
                "Reminder turned off: \(due.isEmpty ? "" : "Due \(due), ")\(PatchApplierUtils.oneLine(reminder.shownContent))")
            let resultDict: [String: Any] = ["ok": true, "snoozed": snoozed, "source": "email"]
            return ToolJSON.string(from: resultDict)
        }

        if messageMatches.count > 1 {
            BackgroundSyncLogger.logDebug("[ReminderDelTool] \(messageMatches.count) matching email-reminders found")
            let resultDict: [String: Any] = [
                "error": "Multiple email reminders match '\(text)'. Please be more specific.",
                "matches": try messageMatches.map(given),
            ]
            return ToolJSON.string(from: resultDict)
        }

        BackgroundSyncLogger.logDebug("[ReminderDelTool] No matching reminder found (len=\(text.count))")
        return #"{"error": "No reminder found matching '\#(text)'."}"#
    }
}
