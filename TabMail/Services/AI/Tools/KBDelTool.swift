/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `kb_del` tool matching TB addon's `kb_del.js`.
/// Removes a single knowledge statement from user_kb.md via KBPatchApplier.
/// The user confirms on a card that shows the entry itself, not the model's words for it (ADR-IOS-024).
/// Registered in `ToolRegistry` at app startup.
struct KBDelTool: AgentTool, Sendable {
    let name = "kb_del"

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // The call belongs to the mode it started in (DS-DEMO): the demo-switch count is taken before anything
        // awaits and the prompt store compares it when the call's turn comes.
        let entered = PromptStore.switchesSeen
        guard case .string(let raw) = arguments["statement"] else {
            BackgroundSyncLogger.logDebug("[KBDelTool] Missing or empty 'statement'")
            return #"{"error": "missing statement"}"#
        }

        let statement = AIService.normalizeUnicode(raw).trimmingCharacters(in: .whitespaces)
        guard !statement.isEmpty else {
            BackgroundSyncLogger.logDebug("[KBDelTool] Empty statement after normalization")
            return #"{"error": "missing statement"}"#
        }

        BackgroundSyncLogger.logDebug("[KBDelTool] Starting (statement len=\(statement.count))")

        // The entry the statement names, as it reads now.
        let entry: String
        switch await PromptStore.shared.readBeforeAI(.kb, "kb_del tool", entered: entered) {
        case .refused(let outcome):
            return KBToolEdit.refusal(outcome) ?? #"{"error": "failed to delete from knowledge base"}"#
        case .read(let kb):
            guard !kb.text.isEmpty else {
                BackgroundSyncLogger.logDebug("[KBDelTool] Knowledge base is empty")
                return #"{"error": "knowledge base is empty"}"#
            }
            guard let found = KBPatchApplier.entry(in: PrivacyEncodedText(text: kb.text, values: kb.values), matching: statement) else {
                BackgroundSyncLogger.logDebug("[KBDelTool] No matching entry")
                return #"{"error": "failed to delete from knowledge base (statement not found)"}"#
            }
            entry = found
        }

        let (confirmed, card) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            action: .knowledgeRemove, text: .init(text: KBPatchApplier.shown(entry)), via: invocation.uiSink)
        guard confirmed else {
            BackgroundSyncLogger.logDebug("[KBDelTool] User declined")
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": "User declined to remove this from the knowledge base.",
            ] as [String: Any]))
        }

        // One read-change-save of the KB through the prompt store (DS-CAPTURE); the commit sends it (Device Sync).
        // Exactly the entry the card showed: one changed meanwhile stays.
        let outcome = await PromptStore.shared.edit("kb_del tool", entered: entered) { hold in
            try hold.editText(.kb) { KBPatchApplier.removing(entry, from: $0) }
        }
        guard outcome == .saved else {
            BackgroundSyncLogger.logDebug("[KBDelTool] Not saved (\(outcome))")
            await KBToolEdit.showUnsaved(on: card)
            if let refusal = KBToolEdit.refusal(outcome) { return refusal }
            return outcome == .unchanged
                ? #"{"error": "failed to delete from knowledge base (statement not found)"}"#
                : #"{"error": "failed to delete from knowledge base"}"#
        }

        BackgroundSyncLogger.logDebug("[KBDelTool] Success")
        return "Removed from knowledge base."
    }
}
