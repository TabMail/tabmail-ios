/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension DictationCleanup {
    /// One dictation's request inputs, prepared once (with its first upload) and used by every send: each upload, its
    /// retries and the long-dictation polish. Real values without markers: each send filters them with its own fresh
    /// privacy context (`filtered`), so no send carries a placeholder its context did not issue.
    struct Prepared: Sendable, Equatable {
        let context: DictationContext
        /// The user's words, one per line in the cleanup's `dictionary` (ADR-IOS-086).
        let dictionary: [String]
        /// The words to spell as given (`DictationVocabulary.list`).
        let vocabulary: [String]
        /// The body of the email the dictation is about, read on this device for terms: never sent, read for values
        /// to hide.
        let emailBody: String?
        /// Smart Dictation on: the cleanup is sent (`SmartDictation`).
        let sendsCleanup: Bool

        /// The texts the requests do not send whose values they hide: the context uncut, and the email's body.
        var scanOnly: [String] { [context.termsText] + [emailBody].compactMap { $0 } }
    }

    /// What one send carries beside its audio, filtered.
    struct Filtered: Sendable {
        /// The vocabulary without the entries the filter would hide.
        let vocabulary: [String]
        /// The cleanup prompt's variables other than the transcript; nil when no cleanup is sent.
        let cleanup: [String: String]?
        /// The polish's joined transcript, filtered; nil when none was given.
        let dictation: String?
        /// What the request carries: the placeholders left in its texts once cut.
        let sent: PrivacyExchange.Sent
    }

    /// `prepared` filtered for one send by `exchange`, made fresh for that send, all its texts in one filter call so
    /// that a value cued in one is hidden in every other; `dictation` is the polish's joined transcript.
    /// - A vocabulary or dictionary entry the filter changes, or that equals, holds or is a word of an original, is
    ///   left out (the user's dictionary is unchanged).
    /// - The markers go around the filtered field, their offsets moved through the replacements.
    /// - Each field is cut to its limit after filtering, on the side it is cut today, never through a placeholder.
    /// Any failure throws: nothing is sent unfiltered.
    static func filtered(_ prepared: Prepared, dictation: String? = nil, by exchange: PrivacyExchange) throws -> Filtered {
        let context = prepared.context
        var seen = Set<String>()
        let entries = (prepared.dictionary + prepared.vocabulary).filter { seen.insert($0).inserted }
        let texts = [context.windowTitle, context.screen, context.field] + entries + [dictation].compactMap { $0 }
        let result = try exchange.filtered(texts: texts)
        let originals = exchange.originals()
        var leftOut = Set<String>()
        for (entry, filtered) in zip(entries, result.texts[3..<(3 + entries.count)])
        where filtered != entry || originals.contains(where: { holds(entry, $0) }) {
            leftOut.insert(entry)
        }
        let filteredDictation = dictation == nil ? nil : result.texts[texts.count - 1]

        var carried = Set<PrivacyPlaceholder>()
        if let filteredDictation {
            carried.formUnion(PrivacyAnswerCheck.exactMatches(in: filteredDictation, carried: result.written).map(\.placeholder))
        }
        var cleanup: [String: String]?
        if prepared.sendsCleanup {
            func cut(_ text: String, limit: Int, keepingEnd: Bool = false) -> String {
                let cut = PrivacyRequestFilter.placeholderSafeCut(text, limit: limit, keepingEnd: keepingEnd, written: result.written)
                carried.formUnion(cut.kept)
                return cut.text
            }
            let field = markedField(result.texts[2], typed: context.field, offsets: result.offsets[2])
            let screen = result.texts[1].isEmpty ? field : result.texts[1] + "\n" + field
            // Bounds the cleanup model's input only (its context window): the most recent text, ending at the caret.
            // Nothing is stored.
            let screenLimit = min(DictationConfig.cleanupFieldMaxUTF16, String(screen.suffix(DictationConfig.contextMaxScreenChars)).utf16.count)
            let limit = DictationConfig.cleanupFieldMaxUTF16
            // The window title is the email's subject, which its sender chooses: over the backend's limit on a cleanup
            // field the backend would refuse the dictation itself.
            cleanup = [
                "app_name": DictationConfig.contextAppName,
                "web_host": "",
                "terminal_program": "",
                "window_title": cut(result.texts[0], limit: limit),
                "screen_text": cut(screen, limit: screenLimit, keepingEnd: true),
                "dictionary": cut(prepared.dictionary.filter { !leftOut.contains($0) }.joined(separator: "\n"), limit: limit),
            ]
        }
        let sent = try exchange.sent(carrying: carried)
        #if DEBUG
        BackgroundSyncLogger.logDebug("[PrivacyFilter] dictation: \(carried.count) placeholders, flagged=\(sent.flagged), \(leftOut.count) word(s) left out")
        #endif
        return Filtered(
            vocabulary: prepared.vocabulary.filter { !leftOut.contains($0) }, cleanup: cleanup, dictation: filteredDictation, sent: sent)
    }

    /// The backend's cleaned-up text as the dictation reads it: one holding any placeholder (one the upload carried, or
    /// placeholder-shaped text the restore cannot resolve) is no cleanup (`""`), so the transcript is pasted as heard,
    /// as for a failed cleanup. Nil (no cleanup ran) stays nil.
    static func cleanedText(_ cleaned: String?, sent: PrivacyExchange.Sent, by exchange: PrivacyExchange) -> String? {
        guard let cleaned else { return nil }
        let holdsPlaceholder = !PrivacyAnswerCheck.exactMatches(in: cleaned, carried: sent.carried.placeholders).isEmpty
            || (try? exchange.restore(text: cleaned, sent: sent)) == nil
        guard holdsPlaceholder else { return cleaned }
        BackgroundSyncLogger.logDebug("[Dictation] cleaned text holds a placeholder; treated as no cleanup")
        return ""
    }

    /// The field as the cleanup prompt reads it: each line after `» `, and `‸` at its end, where the caret is. The
    /// markers' offsets in the field as typed go through `offsets` into `filtered`, the filtered field, so a marker
    /// never lands inside a value.
    static func markedField(_ filtered: String, typed: String, offsets: PrivacyOffsetMap) -> String {
        var lineStarts = [0]
        for (index, unit) in typed.utf16.enumerated() where unit == 0x0A { lineStarts.append(index + 1) }
        let marks = Set(lineStarts.map(offsets.filteredOffset))
        let caret = offsets.filteredOffset(typed.utf16.count)
        let units = Array(filtered.utf16)
        var marked: [UInt16] = []
        for position in 0...units.count {
            if marks.contains(position) { marked += "» ".utf16 }
            if position == caret { marked += "‸".utf16 }
            if position < units.count { marked.append(units[position]) }
        }
        return String(decoding: marked, as: UTF16.self)
    }

    /// Whether `entry` holds `original`, or stands in it as a whole word: with no letter or digit next to either end.
    static func holds(_ entry: String, _ original: String) -> Bool {
        guard !entry.isEmpty, !original.isEmpty else { return false }
        if entry.contains(original) { return true }
        var from = original.startIndex
        while let range = original.range(of: entry, range: from..<original.endIndex) {
            let before = range.lowerBound > original.startIndex ? original[original.index(before: range.lowerBound)] : nil
            let after = range.upperBound < original.endIndex ? original[range.upperBound] : nil
            if !isWordCharacter(before), !isWordCharacter(after) { return true }
            from = original.index(after: range.lowerBound)
        }
        return false
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        character.map { $0.isLetter || $0.isNumber } ?? false
    }
}
