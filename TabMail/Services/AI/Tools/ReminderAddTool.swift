/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `reminder_add` tool matching TB addon's `reminder_add.js`.
/// Creates a reminder in user_kb.md with automatic formatting.
/// Format: `[Reminder] Due YYYY/MM/DD HH:MM [TZ], text`
/// Registered in `ToolRegistry` at app startup.
struct ReminderAddTool: AgentTool, Sendable {
    let name = "reminder_add"

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // The call belongs to the mode it started in (DS-DEMO): the demo-switch count is taken before anything
        // awaits and the prompt store compares it when the call's turn comes.
        let entered = PromptStore.switchesSeen
        // Extract text (required)
        guard case .string(let rawText) = arguments["text"] else {
            BackgroundSyncLogger.logDebug("[ReminderAddTool] Missing or empty 'text'")
            return #"{"error": "missing text"}"#
        }

        let text = PatchApplierUtils.oneLine(AIService.normalizeUnicode(rawText))
        guard !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[ReminderAddTool] Empty text after normalization")
            return #"{"error": "missing text"}"#
        }

        if let refusal = KBPatchApplier.itemReferenceError(text) {
            BackgroundSyncLogger.logDebug("[ReminderAddTool] Refused: the text names an item by its number")
            return ToolJSON.string(from: ["error": refusal])
        }

        // Extract optional due_date (YYYY/MM/DD)
        let dueDate: String?
        if case .string(let d) = arguments["due_date"], !d.trimmingCharacters(in: .whitespaces).isEmpty {
            let trimmed = d.trimmingCharacters(in: .whitespaces)
            let datePattern = /^\d{4}\/\d{2}\/\d{2}$/
            guard trimmed.wholeMatch(of: datePattern) != nil else {
                BackgroundSyncLogger.logDebug("[ReminderAddTool] Invalid due_date format (len=\(trimmed.count))")
                return #"{"error": "invalid due_date format, expected YYYY/MM/DD"}"#
            }
            dueDate = trimmed
        } else {
            dueDate = nil
        }

        // Extract optional due_time (HH:MM)
        let dueTime: String?
        if case .string(let t) = arguments["due_time"], !t.trimmingCharacters(in: .whitespaces).isEmpty {
            let trimmed = t.trimmingCharacters(in: .whitespaces)
            let timePattern = /^\d{2}:\d{2}$/
            guard trimmed.wholeMatch(of: timePattern) != nil else {
                BackgroundSyncLogger.logDebug("[ReminderAddTool] Invalid due_time format (len=\(trimmed.count))")
                return #"{"error": "invalid due_time format, expected HH:MM"}"#
            }
            dueTime = trimmed
        } else {
            dueTime = nil
        }

        // Build formatted KB entry (matching TB's formatReminderEntry)
        let entry = formatReminderEntry(text: text, dueDate: dueDate, dueTime: dueTime)
        BackgroundSyncLogger.logDebug("[ReminderAddTool] Formatted entry (len=\(entry.count))")

        // Stored AI text: the knowledge base keeps the model's own form of the text, its ids in place, with their
        // entries. The result the model reads is the entry as the call gave it (the round's filter hides it again).
        let stored = try invocation.storedArgument("text", restored: text)
        let storedEntry = try KBPatchApplier.entryLine(formatReminderEntry(
            text: PatchApplierUtils.oneLine(AIService.normalizeUnicode(stored.text)), dueDate: dueDate, dueTime: dueTime),
            values: stored.values)
        let patchText = "ADD\n\(storedEntry.text)"

        // One read-change-save of the KB through the prompt store (DS-CAPTURE); the commit sends it
        // (Device Sync).
        let edit = await { @MainActor () async -> KBToolEdit in
            var patched = false
            let outcome = await PromptStore.shared.edit("reminder_add tool", entered: entered) { hold in
                try hold.editText(.kb) { current in
                    guard let updated = KBPatchApplier.applyKBPatch(content: current.text, patchText: patchText) else { return nil }
                    patched = true
                    return PrivacyEncodedText(text: updated, values: current.values.merging(storedEntry.values))
                }
            }
            return KBToolEdit(patched: patched, outcome: outcome)
        }()

        // Refused before the patch ran: the model is told why.
        if let refusal = KBToolEdit.refusal(edit.outcome) { return refusal }

        guard edit.patched else {
            BackgroundSyncLogger.logDebug("[ReminderAddTool] applyKBPatch returned nil")
            return #"{"error": "failed to update knowledge base"}"#
        }

        switch edit.outcome {
        case .saved:
            BackgroundSyncLogger.logDebug("[ReminderAddTool] Persisted user_kb.md")
        case .unchanged:
            BackgroundSyncLogger.logDebug("[ReminderAddTool] No-op (duplicate)")
            return "No change (duplicate reminder)."
        case .unsaved, .dropped, .busy:
            BackgroundSyncLogger.logDebug("[ReminderAddTool] Not saved (\(edit.outcome))")
            return #"{"error": "failed to update knowledge base"}"#
        }

        BackgroundSyncLogger.logDebug("[ReminderAddTool] Success")
        // No card: the chat shows what was saved, in the app's own words (ADR-IOS-024).
        let saved = KBPatchApplier.shown(
            PrivacyStoredText.decode(PatchApplierUtils.normalizeContent(storedEntry.text), values: storedEntry.values), reminder: true)
        await invocation.uiSink?.deliverNotice("Reminder saved: \(saved)")
        // Return JSON matching TB's return format
        let resultDict: [String: Any] = ["ok": true, "reminder": entry]
        return ToolJSON.string(from: resultDict)
    }

    // MARK: - Formatting

    /// Build a formatted KB reminder entry from structured params.
    /// Includes the user's IANA timezone when a due date is present.
    /// Matches TB's `formatReminderEntry()` in `reminder_add.js`.
    private func formatReminderEntry(text: String, dueDate: String?, dueTime: String?) -> String {
        let tz = dueDate != nil ? TimeZone.current.identifier : nil
        let tzSuffix = tz.map { " [\($0)]" } ?? ""

        if let dueDate, let dueTime {
            return "[Reminder] Due \(dueDate) \(dueTime)\(tzSuffix), \(text)"
        }
        if let dueDate {
            return "[Reminder] Due \(dueDate)\(tzSuffix), \(text)"
        }
        return "[Reminder] \(text)"
    }
}
