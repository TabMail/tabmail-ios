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

    /// The line of `kb` that `statement` names, decoded, as `kb_del`'s card shows it and `removing` takes it. The
    /// statement is the user's or the model's restored words, so the lines are compared decoded.
    static func entry(in kb: PrivacyEncodedText, matching statement: String) -> String? {
        let decoded = kb.text.components(separatedBy: "\n").map { PrivacyStoredText.decode($0, values: kb.values) }
        return entryIndex(in: decoded, matching: statement).map { decoded[$0] }
    }

    /// `kb` without the line that reads exactly `entry`; nil when it holds none.
    static func removing(_ entry: String, from kb: PrivacyEncodedText) -> PrivacyEncodedText? {
        var lines = kb.text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { PrivacyStoredText.decode($0, values: kb.values) == entry }) else { return nil }
        lines.remove(at: index)
        return PrivacyEncodedText(text: lines.joined(separator: "\n"), values: kb.values)
    }

    /// What each kind of item link points to, and what a saved text says in its place. The words are Thunderbird's
    /// (`chat/modules/kbEntry.js`).
    private static let items = [
        "email": (item: "an email", instead: "the email's subject or the person's name, or what to look for (e.g., 'emails from Alice'),"),
        "event": (item: "an event", instead: "the event's title and day, or what to look for (e.g., 'meetings today'),"),
        "contact": (item: "a contact", instead: "the person's name"),
        "template": (item: "a template", instead: "the template's name"),
    ]

    /// The links that point to an item: "[Email](2)" and the form the chat shows, "[📧 Subject](tabmail://email/2)". A web
    /// address may be the target.
    private static let itemLinks = [
        "\\[(email|event|contact|template)\\]\\((?!https?:)[^)]+\\)",
        "tabmail://(email|event|contact|template)/",
    ]

    /// An item's ID after its name ("unique_id 2"), which may also stand in a web address's query. Only an ASCII letter,
    /// digit or underscore before the name makes it another word: `\b` would also count the letters of a text written without spaces.
    private static let itemID = "(?<![?&a-z0-9_])(?:unique|message|event|contact|template|calendar|addressbook)_ids?(?:\\s*[:=]\\s*\\S+|\\s*\\d)"

    /// Why the assistant can't save this text as a reminder or an entry, or nil when it can: it names an item by the
    /// chat's number or by its ID. The number belongs to the chat; a saved text is read later, when it can stand for
    /// another item (#2452). The answer says what to write instead, so the wish can still be saved,
    /// and repeats nothing of the text.
    static func itemReferenceError(_ text: String) -> String? {
        for pattern in itemLinks {
            guard let link = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]),
                  let kind = text.range(of: "email|event|contact|template", options: [.regularExpression, .caseInsensitive], range: link),
                  let (item, instead) = items[text[kind].lowercased()] else { continue }
            return "A saved text must not point to \(item) by its number or ID: a number belongs to this chat and can stand for something else later. Call the tool again with \(instead) instead."
        }
        if text.range(of: itemID, options: [.regularExpression, .caseInsensitive]) != nil {
            return "A saved text must not include item IDs (unique_id, message_id, etc.): they can stand for something else later. Call the tool again with the email's subject, the person's name, or the event's or template's title instead."
        }
        // The chat shows "(email 2)" as a link too (`ChatIdTranslator.processResponseForDisplay`).
        guard text.contains(/\(email \d+\)/) else { return nil }
        return "A saved text must not name an email by its number, also not in plain words like \"Email 2\": it is shown as a link to the email with that number, which can be another one later. Call the tool again with the email's subject or the person's name, or, if you mean a count or a time, with the number in words."
    }

    /// A tool's finished entry as it is stored: one line, also once its ids are decoded. A hidden value that spans lines
    /// or holds an unseen character stays hidden: it is kept as the one line its card shows, under that line's own id
    /// (one id never stands for two values). The model may write an id in capitals (`PrivacyStoredText.decode`). With no
    /// key to make the id, nothing is saved.
    static func entryLine(_ text: String, values: PrivacyValues) throws -> PrivacyEncodedText {
        var line = PatchApplierUtils.oneLine(text)
        let entries = try values.entries.map { entry in
            guard entry.value.unicodeScalars.contains(where: { PatchApplierUtils.breaksLine($0) || PatchApplierUtils.isUnseen($0) }) else { return entry }
            let value = PatchApplierUtils.oneLine(entry.value)
            let id = try PrivacyKeyStore.current().id(kind: entry.kind, value: Array(value.utf16))
            line = line.replacingOccurrences(of: "[\(entry.kind)_\(entry.id)", with: "[\(entry.kind)_\(id)", options: [.literal, .caseInsensitive])
            return PrivacyValue(kind: entry.kind, id: id, value: value)
        }
        return PrivacyEncodedText(text: line, values: PrivacyValues(entries))
    }

    /// An entry as a card or a chat line shows it: without its bullet, and a reminder without its `[Reminder]`.
    static func shown(_ line: String, reminder: Bool = false) -> String {
        let text = PatchApplierUtils.oneLine(line).replacingOccurrences(of: "^-\\s*", with: "", options: .regularExpression)
        return reminder ? withoutReminderTag(text) : text
    }

    static func withoutReminderTag(_ statement: String) -> String {
        statement.replacingOccurrences(of: "^(?:Reminder:\\s*|\\[Reminder\\]\\s*)", with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// The first bullet of `lines` that reads as `statement` on one line: case, Unicode form and a last period aside.
    private static func entryIndex(in lines: [String], matching statement: String) -> Int? {
        func comparable(_ line: String) -> String {
            PatchApplierUtils.comparable(line).replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
        }
        let wanted = comparable(PatchApplierUtils.normalizeContent(statement))
        return lines.firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("- ") && comparable($0) == wanted }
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
            guard let index = entryIndex(in: contentLines, matching: contentText) else {
                BackgroundSyncLogger.logDebug("[KBPatchApplier] Content not found for deletion (len=\(normalizedContent.count))")
                return nil
            }
            let removedLine = contentLines.remove(at: index)
            BackgroundSyncLogger.logDebug("[KBPatchApplier] Successfully removed content (len=\(removedLine.count))")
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

    /// The card of an accepted change that was not made says so.
    static func showUnsaved(on card: AgentToolRouter.ActionConfirmation.ResponseState) async {
        await MainActor.run { card.failureReason = "The knowledge base was not changed." }
    }
}
