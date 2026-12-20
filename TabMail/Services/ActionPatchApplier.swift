/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Applies ADD/DEL patches to user_action.md content.
/// Port of TB addon's `patchApplier.js` — exact same parsing and application logic.
///
/// Patch format (from backend `system_prompt_action_refine`):
/// ```
/// ADD
/// archive
/// Company newsletters about conference announcements.
/// DEL
/// reply
/// Emails that are clearly informational.
/// ```
enum ActionPatchApplier {

    // MARK: - Public

    /// Apply an action rules patch with multiple ADD/DEL operations.
    /// Returns the updated content, or nil if parsing/application failed.
    /// `values` are the entries of the ids in `content` and `patchText` (stored AI text): a line is matched as a person
    /// reads it, decoded, so a DEL or a duplicate ADD naming a value by its id finds the rule that holds the value
    /// itself (a rule stored before its values were kept as ids, or typed by hand), and the other way round.
    static func applyActionPatch(content: String, patchText: String, values: PrivacyValues = .empty) -> String? {
        let operations = PatchApplierUtils.parseOperations(patchText, hasActionType: true)

        guard !operations.isEmpty else {
            BackgroundSyncLogger.logDebug("[PatchApplier] No valid action operations found in patch")
            return nil
        }

        BackgroundSyncLogger.logDebug("[PatchApplier] Processing \(operations.count) action operation(s)")

        var current = content
        for op in operations {
            BackgroundSyncLogger.logDebug("[PatchApplier] Applying \(op.operation) for \(op.actionType ?? "") (len=\(op.content.count))")
            guard let updated = applySingleOperation(content: current, operation: op.operation, contentText: op.content, actionType: op.actionType ?? "", values: values) else {
                BackgroundSyncLogger.logDebug("[PatchApplier] Failed to apply \(op.operation) operation")
                return nil
            }
            current = updated
        }

        return current
    }

    // MARK: - Application

    /// Apply a single ADD or DEL operation.
    private static func applySingleOperation(content: String, operation: String, contentText: String, actionType: String,
                                             values: PrivacyValues) -> String? {
        // Validate action type
        let validTypes = ["delete", "archive", "reply", "none"]
        guard validTypes.contains(actionType) else {
            BackgroundSyncLogger.logDebug("[PatchApplier] Invalid action type: \(actionType)")
            return nil
        }

        guard !contentText.isEmpty else {
            BackgroundSyncLogger.logDebug("[PatchApplier] Empty content text")
            return nil
        }

        // A model's patch is untrusted text: a line holding a section-header mark or the END marker would
        // read back as a header or the skeleton and take the sections after it out of the field with it.
        guard !Bullets.isMarkerText(.action, contentText) else {
            BackgroundSyncLogger.logDebug("[PatchApplier] Content refused: it holds a section marker")
            return nil
        }

        let normalizedContent = PatchApplierUtils.normalizeContent(contentText)
        var contentLines = content.components(separatedBy: "\n")
        // Compared as shown: each id with an entry decoded to its value (the text itself is kept as written).
        let shownContent = PrivacyStoredText.decode(normalizedContent, values: values)

        if operation == "ADD" {
            // Check for duplicates
            if PatchApplierUtils.isDuplicate(contentLines: contentLines.map { PrivacyStoredText.decode($0, values: values) },
                                             normalizedContent: shownContent) {
                BackgroundSyncLogger.logDebug("[PatchApplier] Duplicate content detected, skipping (len=\(normalizedContent.count))")
                return content
            }

            // Find section header
            let sectionHeader = "# Emails to be marked as `\(actionType)` (DO NOT EDIT/DELETE THIS SECTION HEADER)"
            var sectionIndex = -1
            for i in 0..<contentLines.count {
                if contentLines[i].trimmingCharacters(in: .whitespaces) == sectionHeader {
                    sectionIndex = i
                    break
                }
            }

            guard sectionIndex >= 0 else {
                BackgroundSyncLogger.logDebug("[PatchApplier] Section not found: \(sectionHeader)")
                return nil
            }

            // Find end of section (before next section header or end)
            var insertIndex = sectionIndex + 1
            for i in (sectionIndex + 1)..<contentLines.count {
                let line = contentLines[i].trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("# ") && line.contains("Emails to be marked as") {
                    break
                }
                if line.hasPrefix("- ") {
                    insertIndex = i + 1
                }
            }

            contentLines.insert(normalizedContent, at: insertIndex)

        } else if operation == "DEL" {
            // Find and remove the specific content (case-insensitive)
            let normalizedForComparison = shownContent.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)

            var contentRemoved = false
            for i in 0..<contentLines.count {
                guard contentLines[i].trimmingCharacters(in: .whitespaces).hasPrefix("- ") else { continue }

                var lineForComparison = PrivacyStoredText.decode(contentLines[i], values: values).trimmingCharacters(in: .whitespaces).lowercased()
                lineForComparison = lineForComparison.replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)

                if lineForComparison == normalizedForComparison {
                    contentLines.remove(at: i)
                    contentRemoved = true
                    BackgroundSyncLogger.logDebug("[PatchApplier] Successfully removed content: \(contentLines.count) lines remaining")
                    break
                }
            }

            if !contentRemoved {
                BackgroundSyncLogger.logDebug("[PatchApplier] Content not found for deletion (len=\(normalizedContent.count))")
                return nil
            }
        }

        return contentLines.joined(separator: "\n")
    }
}
