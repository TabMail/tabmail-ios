/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Applies ADD/DEL patch operations to knowledge base text.
/// Port of TB's `patchApplier.js` (KB mode only — no action rules).
/// ADR-IOS-008: AI processing MUST exactly replicate TB addon architecture.
enum KBPatchApplier {

    // MARK: - Public API

    /// Apply a KB patch (ADD/DEL operations) to existing content.
    /// Returns updated content, or nil if a DEL target was not found.
    /// Matches TB's `applyKBPatch()` in `patchApplier.js`.
    static func applyKBPatch(content: String, patchText: String) -> String? {
        let operations = PatchApplierUtils.parseOperations(patchText, hasActionType: false)

        if operations.isEmpty {
            BackgroundSyncLogger.logDebug("[KBPatchApplier] No valid KB operations found in patch")
            return nil
        }

        BackgroundSyncLogger.logDebug("[KBPatchApplier] Processing \(operations.count) KB operation(s)")

        var currentContent = content
        for op in operations {
            BackgroundSyncLogger.logDebug("[KBPatchApplier] Applying KB \(op.operation) (len=\(op.content.count))")
            guard let result = applySingleKBOperation(content: currentContent, operation: op.operation, contentText: op.content) else {
                BackgroundSyncLogger.logDebug("[KBPatchApplier] Failed to apply KB \(op.operation) operation")
                return nil
            }
            currentContent = result
        }

        return currentContent
    }

    /// `applyKBPatch` of a DEL patch on stored AI text (D13): `patchText`'s statements, the user's or the model's
    /// restored words, are matched against `content`'s lines decoded with `values`, and the stored lines they matched
    /// are removed. Nil when one is not found. With no entries it is `applyKBPatch`.
    static func deleteDecoded(content: String, values: PrivacyValues, patchText: String) -> String? {
        var lines = content.components(separatedBy: "\n")
        var decoded = lines.map { PrivacyStoredText.decode($0, values: values) }
        for op in PatchApplierUtils.parseOperations(patchText, hasActionType: false) {
            guard let after = applyKBPatch(content: decoded.joined(separator: "\n"), patchText: "\(op.operation)\n\(op.content)") else { return nil }
            let kept = after.components(separatedBy: "\n")
            guard let index = decoded.indices.first(where: { $0 >= kept.count || kept[$0] != decoded[$0] }) else { continue }
            lines.remove(at: index)
            decoded.remove(at: index)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Single Operation

    /// Apply a single KB operation (ADD or DEL).
    /// Matches TB's `applySingleOperation()` with actionType=null.
    private static func applySingleKBOperation(content: String, operation: String, contentText: String) -> String? {
        guard !contentText.isEmpty else {
            BackgroundSyncLogger.logDebug("[KBPatchApplier] Empty content text")
            return nil
        }

        let normalizedContent = PatchApplierUtils.normalizeContent(contentText)
        var contentLines = content.components(separatedBy: "\n")

        if operation == "ADD" {
            // Check for duplicates (with Unicode normalization)
            if PatchApplierUtils.isDuplicate(contentLines: contentLines, normalizedContent: normalizedContent, unicodeNormalize: true) {
                BackgroundSyncLogger.logDebug("[KBPatchApplier] Duplicate content detected, skipping (len=\(normalizedContent.count))")
                return content
            }

            // KB operation: append to end
            contentLines.append(normalizedContent)

        } else if operation == "DEL" {
            // Find and remove the specific content (case-insensitive with Unicode normalization)
            // Normalize by removing trailing periods from both sides for comparison
            let normalizedContentForComparison = AIService.normalizeUnicode(normalizedContent)
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
                .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)

            BackgroundSyncLogger.logDebug("[KBPatchApplier] DEL: looking for an entry (len=\(normalizedContentForComparison.count))")

            var contentRemoved = false
            for i in 0..<contentLines.count {
                var lineForComparison = AIService.normalizeUnicode(contentLines[i])
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                // Strip trailing period for consistent comparison
                lineForComparison = lineForComparison.replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)

                if contentLines[i].trimmingCharacters(in: .whitespaces).hasPrefix("- ") {
                    if lineForComparison == normalizedContentForComparison {
                        let removedLine = contentLines[i]
                        contentLines.remove(at: i)
                        contentRemoved = true
                        BackgroundSyncLogger.logDebug("[KBPatchApplier] Successfully removed content (len=\(removedLine.count))")
                        break
                    }
                }
            }

            if !contentRemoved {
                BackgroundSyncLogger.logDebug("[KBPatchApplier] Content not found for deletion (len=\(normalizedContent.count))")
                return nil
            }
        }

        return contentLines.joined(separator: "\n")
    }
}

/// A chat tool's KB patch saved through `PromptAccess.editText`: whether the patch applied, and what the
/// save did.
struct KBToolEdit: Sendable {
    let patched: Bool
    let outcome: PromptEditOutcome

    /// What a chat tool tells the model when the prompt store refused the edit, or nil.
    static func refusal(_ outcome: PromptEditOutcome) -> String? {
        switch outcome {
        case .busy: return #"{"error": "the knowledge base is busy, try again in a moment"}"#
        // A demo switch came while the call waited, or its hold ran past its lease: nothing was saved.
        case .dropped: return #"{"error": "could not save the change; try again"}"#
        case .saved, .unchanged, .unsaved: return nil
        }
    }
}
