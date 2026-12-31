/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `kb_add` tool matching TB addon's `kb_add.js`.
/// Appends a single knowledge statement to user_kb.md via KBPatchApplier.
/// Entries are auto-pinned ([Pinned] prefix) since kb_add is only for explicit user requests.
/// The user confirms the entry on a card first (ADR-IOS-024).
/// Registered in `ToolRegistry` at app startup.
struct KBAddTool: AgentTool, Sendable {
    let name = "kb_add"

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // The call belongs to the mode it started in (DS-DEMO): the demo-switch count is taken before anything
        // awaits and the prompt store compares it when the call's turn comes.
        let entered = PromptStore.switchesSeen
        guard case .string(let raw) = arguments["statement"] else {
            BackgroundSyncLogger.logDebug("[KBAddTool] Missing or empty 'statement'")
            return #"{"error": "missing statement"}"#
        }

        let statement = PatchApplierUtils.oneLine(AIService.normalizeUnicode(raw))
        guard !statement.isEmpty else {
            BackgroundSyncLogger.logDebug("[KBAddTool] Empty statement after normalization")
            return #"{"error": "missing statement"}"#
        }

        if let refusal = KBPatchApplier.itemReferenceError(statement) {
            BackgroundSyncLogger.logDebug("[KBAddTool] Refused: the statement names an item by its number")
            return ToolJSON.string(from: ["error": refusal])
        }

        BackgroundSyncLogger.logDebug("[KBAddTool] Starting (statement len=\(statement.count))")

        // Stored AI text: the model's own form of the statement, its ids in place, with their entries.
        let stored = try invocation.storedArgument("statement", restored: statement)
        let storedStatement = PatchApplierUtils.oneLine(AIService.normalizeUnicode(stored.text))

        // Prefix with [Pinned] since kb_add is for explicit user requests (matching TB)
        let entry = try KBPatchApplier.entryLine(
            storedStatement.hasPrefix("[Pinned]") ? storedStatement : "[Pinned] \(storedStatement)", values: stored.values)
        let patchText = "ADD\n\(entry.text)"

        // An entry already there needs no card.
        switch await PromptStore.shared.readToCompare(.kb, "kb_add tool", entered: entered) {
        case .refused(let outcome):
            return KBToolEdit.refusal(outcome) ?? #"{"error": "failed to update knowledge base"}"#
        case .read(let kb):
            if KBPatchApplier.applyKBPatch(content: kb.text, patchText: patchText) == kb.text {
                BackgroundSyncLogger.logDebug("[KBAddTool] No-op (duplicate)")
                return "No change (duplicate or unchanged)."
            }
        }

        // ADR-IOS-024: the entry as it will read, whole.
        let shown = KBPatchApplier.shown(PrivacyStoredText.decode(PatchApplierUtils.normalizeContent(entry.text), values: entry.values))
        let (confirmed, card) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            action: .knowledgeAdd, text: .init(text: shown), via: invocation.uiSink)
        guard confirmed else {
            BackgroundSyncLogger.logDebug("[KBAddTool] User declined")
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": "User declined to save this to the knowledge base.",
            ] as [String: Any]))
        }

        // One read-change-save of the KB through the prompt store (DS-CAPTURE); the commit sends it
        // (Device Sync).
        let edit = await { @MainActor () async -> KBToolEdit in
            var patched = false
            let outcome = await PromptStore.shared.edit("kb_add tool", entered: entered) { hold in
                try hold.editText(.kb) { current in
                    guard let updated = KBPatchApplier.applyKBPatch(content: current.text, patchText: patchText) else { return nil }
                    patched = true
                    return PrivacyEncodedText(text: updated, values: current.values.merging(entry.values))
                }
            }
            return KBToolEdit(patched: patched, outcome: outcome)
        }()

        // Refused before the patch ran: the model is told why.
        if let refusal = KBToolEdit.refusal(edit.outcome) {
            await KBToolEdit.showUnsaved(on: card)
            return refusal
        }

        guard edit.patched else {
            BackgroundSyncLogger.logDebug("[KBAddTool] applyKBPatch returned nil")
            await KBToolEdit.showUnsaved(on: card)
            return #"{"error": "failed to update knowledge base"}"#
        }

        switch edit.outcome {
        case .saved:
            BackgroundSyncLogger.logDebug("[KBAddTool] Persisted user_kb.md")
        case .unchanged:
            BackgroundSyncLogger.logDebug("[KBAddTool] No-op (duplicate or unchanged)")
            return "No change (duplicate or unchanged)."
        case .unsaved, .dropped, .busy:
            BackgroundSyncLogger.logDebug("[KBAddTool] Not saved (\(edit.outcome))")
            await KBToolEdit.showUnsaved(on: card)
            return #"{"error": "failed to update knowledge base"}"#
        }

        BackgroundSyncLogger.logDebug("[KBAddTool] Success")
        return "Added to knowledge base."
    }
}
