/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Lines a person types into the knowledge base or the action rules (Settings), as they are stored: stored AI text,
/// each hidden value as its id with its entry (the Thunderbird add-on's `encodedTyped` is the reference). The request
/// filter reads the lines as a send would, with the field beside them, so it hides each value the field holds, whole
/// (a held link only when its own rules hide it again: the filter does not search for known links), as well as what it
/// detects, under this account's key. Then a value the field holds takes the id it has there, even one issued under
/// another key. A value with no cue that the field does not hold stays as typed and is found when sent. Signed out (no
/// key) a line is stored as typed: no request reads it, and a later send detects it again.
enum PromptTypedLine {
    /// Each of `lines` as stored, read against `field` (the field as stored, with its entries) in one filter call, so a
    /// value cued in one line is hidden in all. Any failure but `noKey` throws: nothing is saved.
    @concurrent
    static func encoded(_ lines: [String], field: PrivacyEncodedText,
                        engine given: PrivacyExchange.Engine? = nil) async throws -> [PrivacyEncodedText] {
        let engine = try given ?? PrivacyExchange.Engine.bundled.get()
        let context: PrivacyFilterContext
        do {
            context = try engine.context()
        } catch PrivacyFilterError.noKey {
            return lines.map { PrivacyEncodedText(text: $0, values: .empty) }
        }
        let filtered = try engine.filter.filter(texts: lines + [field.text], regions: lines.map { _ in [] } + [field.regions],
                                                context: context)
        let carried = try PrivacyRestore.Carried(Set(filtered.written), context: context)
        // The field's spelling of each id it shows (a link's site), and the first entry it holds for each value; an entry
        // whose id the field text does not show has no spelling to lend.
        let spellings = Dictionary(engine.restore.check.patterns.tokens(in: field.text).map { (Key($0.placeholder), $0.placeholder.text) },
                                   uniquingKeysWith: { first, _ in first })
        var holders: [String: PrivacyValue] = [:]
        for entry in field.values.entries where spellings[Key(entry)] != nil && holders[entry.value] == nil {
            holders[entry.value] = entry
        }
        return try lines.indices.map { index in
            let line = filtered.texts[index]
            let units = Array(line.utf16)
            var text: [UInt16] = []
            var values: [PrivacyValue] = []
            var copied = 0
            for match in PrivacyAnswerCheck.exactMatches(in: line, carried: carried.placeholders) {
                guard let original = carried.originals[match.placeholder] else { throw PrivacyFilterError.unresolvedAnswer }
                text += units[copied..<match.range.lowerBound]
                if let holder = holders[original], let spelling = spellings[Key(holder)] {
                    text += spelling.utf16
                    values.append(holder)
                } else {
                    text += PrivacyAnswerCheck.foldingIdCase(units[match.range])
                    values.append(PrivacyValue(kind: match.placeholder.kind, id: match.placeholder.id, value: original))
                }
                copied = match.range.upperBound
            }
            text += units[copied...]
            return PrivacyEncodedText(text: String(decoding: text, as: UTF16.self), values: PrivacyValues(values))
        }
    }

    /// A kind and an id in lower case: an id read from a token and one read from an entry name the same value either way.
    private struct Key: Hashable {
        let kind: String
        let id: String

        init(_ placeholder: PrivacyPlaceholder) {
            kind = placeholder.kind
            id = placeholder.id.lowercased()
        }

        init(_ entry: PrivacyValue) {
            kind = entry.kind
            id = entry.id.lowercased()
        }
    }
}
