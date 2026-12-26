/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Shared utilities for ActionPatchApplier and KBPatchApplier.
/// Extracted from duplicated implementations in both appliers.
enum PatchApplierUtils {

    /// A chat tool's text as the one line it is stored and shown as: each line break or other control character is one
    /// space. Characters nobody sees are dropped: the marks that turn the reading direction of the text after them, and
    /// the tag characters. The joiners and the marks inside a right-to-left word stay, as do repeated spaces.
    static func oneLine(_ text: String) -> String {
        var line = String.UnicodeScalarView()
        var afterReturn = false
        for scalar in text.unicodeScalars {
            if isUnseen(scalar) { continue }
            if !(afterReturn && scalar == "\n") { line.append(breaksLine(scalar) ? " " : scalar) }
            afterReturn = scalar == "\r"
        }
        return String(line).trimmingCharacters(in: .whitespaces)
    }

    /// `text` for comparing with other words: on one line, letter case and Unicode form (a curly apostrophe, a no-break
    /// space) aside. A text and the words that name it both go through it.
    static func comparable(_ text: String) -> String {
        oneLine(AIService.normalizeUnicode(text)).lowercased()
    }

    /// A mark that turns the reading direction of the text after it, or a tag character.
    static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x202A...0x202E, 0x2066...0x2069, 0xE0000...0xE007F: true
        default: false
        }
    }

    static func breaksLine(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// Normalize text to ensure proper markdown bullet and sentence ending.
    /// Matches TB's `normalizeContent()`.
    static func normalizeContent(_ text: String) -> String {
        // Remove existing bullet if present
        var normalized = text.hasPrefix("- ") ? String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces) : text.trimmingCharacters(in: .whitespaces)

        // Add period if missing
        if !normalized.hasSuffix(".") {
            normalized += "."
        }

        return "- \(normalized)"
    }

    /// Check if content already exists in the given lines (case-insensitive).
    /// When `unicodeNormalize` is true, applies Unicode normalization (used by KB patch applier).
    static func isDuplicate(contentLines: [String], normalizedContent: String, unicodeNormalize: Bool = false) -> Bool {
        let normalizedText: String
        if unicodeNormalize {
            normalizedText = AIService.normalizeUnicode(normalizedContent).lowercased().trimmingCharacters(in: .whitespaces)
        } else {
            normalizedText = normalizedContent.lowercased().trimmingCharacters(in: .whitespaces)
        }
        return contentLines.contains { line in
            let lineText: String
            if unicodeNormalize {
                lineText = AIService.normalizeUnicode(line).lowercased().trimmingCharacters(in: .whitespaces)
            } else {
                lineText = line.lowercased().trimmingCharacters(in: .whitespaces)
            }
            return lineText == normalizedText
        }
    }

    /// Parsed patch operation (ADD or DEL with optional action type).
    struct PatchOperation {
        let operation: String // "ADD" or "DEL"
        let actionType: String? // nil for KB, "delete"/"archive"/"reply"/"none" for actions
        let content: String
    }

    /// Parse multiple ADD/DEL operations from patch text.
    /// When `hasActionType` is true, expects an action type line between the operation and content (action patches).
    /// When false, content follows directly after the operation line (KB patches).
    static func parseOperations(_ patchText: String, hasActionType: Bool) -> [PatchOperation] {
        var operations: [PatchOperation] = []
        let lines = patchText.replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        var i = 0

        while i < lines.count {
            let operation = lines[i].trimmingCharacters(in: .whitespaces).uppercased()

            guard operation == "ADD" || operation == "DEL" else {
                i += 1
                continue
            }

            let actionType: String?
            let contentStartIndex: Int

            if hasActionType {
                guard i + 2 < lines.count else {
                    break
                }
                actionType = lines[i + 1].trimmingCharacters(in: .whitespaces).lowercased()
                contentStartIndex = i + 2
            } else {
                guard i + 1 < lines.count else {
                    break
                }
                actionType = nil
                contentStartIndex = i + 1
            }

            // Collect content lines until next operation or end
            var contentLines: [String] = []
            var j = contentStartIndex
            while j < lines.count {
                let nextLine = lines[j].trimmingCharacters(in: .whitespaces).uppercased()
                if nextLine == "ADD" || nextLine == "DEL" {
                    break
                }
                contentLines.append(lines[j])
                j += 1
            }

            guard !contentLines.isEmpty else {
                i = j
                continue
            }

            let content = contentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            operations.append(PatchOperation(operation: operation, actionType: actionType, content: content))
            i = j
        }

        return operations
    }
}
