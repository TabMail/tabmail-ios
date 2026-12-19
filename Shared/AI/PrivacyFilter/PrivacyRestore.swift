/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Gives a flagged request's answer its real values back. Only the placeholders the request chain carried are filled,
/// each with the one spelling of the original it replaced; an answer holding anything placeholder-like besides them
/// is unresolved and throws, so its caller shows, stores and writes nothing from it. The check always reads the model
/// form, never restored text, and a restored value is never read again.
struct PrivacyRestore {
    let check: PrivacyAnswerCheck
    /// The kind of a placeholder-shaped literal: not a value, never listed by `hiddenValues`.
    let literalKind: String

    init(config: PrivacyFilterConfig) throws {
        check = try PrivacyAnswerCheck(config: config)
        literalKind = config.literalKind
    }

    /// The values the chain hid (`carried`) whose original stands whole in `stored`, the texts a caller stores from
    /// the restored answer after its own reshaping, as the second pass's occurrence search finds a value: the list
    /// stored beside them, so a later request that sends them hides the values again. A literal is not a value and is
    /// left out; a value that stood only in what the request sent (the email a summary was written from) is not in
    /// `stored` and is left out too. Empty when the chain carried nothing.
    func hiddenValues(in stored: [String], carried: Carried) -> [PrivacyHiddenValue] {
        let candidates = carried.placeholders.filter { $0.kind != literalKind }.compactMap { placeholder in
            carried.originals[placeholder].map { PrivacyHiddenValue(kind: placeholder.kind, value: $0) }
        }
        guard !candidates.isEmpty else { return [] }
        let index = PrivacyOccurrenceIndex(candidates.map { Array($0.value.utf16) })
        var found = Set<Int>()
        for text in stored {
            for occurrence in index.wholeOccurrences(in: Array(text.utf16)) { found.insert(occurrence.value) }
        }
        return PrivacyHiddenValue.list(found.map { candidates[$0] })
    }

    /// The scope's originals and issued tags for one answer, read from the context once.
    struct Carried {
        let placeholders: [PrivacyPlaceholder]
        let issuedIds: Set<String>
        fileprivate let originals: [PrivacyPlaceholder: String]

        /// `placeholders` are the ones the filter wrote into the texts the chain sent. Each has exactly one original in
        /// the context (a new original draws a new tag; another spelling of a value reuses its holder's placeholder
        /// with no entry of its own), so the map is inverted over them. One with no original did not come from this
        /// context, so nothing can be restored and the answer is refused.
        init(_ placeholders: Set<PrivacyPlaceholder>, context: PrivacyFilterContext) throws {
            let map = context.snapshot
            var originals: [PrivacyPlaceholder: String] = [:]
            for (original, placeholder) in map.byOriginal where placeholders.contains(placeholder) {
                originals[placeholder] = String(decoding: original, as: UTF16.self)
            }
            guard originals.count == placeholders.count else { throw PrivacyFilterError.unresolvedAnswer }
            self.placeholders = Array(placeholders)
            issuedIds = map.ids
            self.originals = originals
        }
    }

    /// A text answer: the end trim of a cut answer, the check on the trimmed model form and on the caller's
    /// `projection` of that trimmed form (its normalizer, say), then one left-to-right fill. The caller's normalizer
    /// and renderer run on the result, as they do on an answer today.
    func restore(text answer: String, carried: Carried, projection: ((String) -> String)? = nil) throws -> String {
        let trimmed = trimCutToken(answer, carried: carried.placeholders)
        // A trim that leaves no text is an error, never an empty answer an empty-answer retry would resend. An answer
        // that was empty before any trim keeps today's empty-answer path.
        if trimmed != answer, trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PrivacyFilterError.unresolvedAnswer
        }
        try requireResolved([trimmed] + (projection.map { [$0(trimmed)] } ?? []), carried: carried)
        return try fill(trimmed, carried: carried)
    }

    /// One string a caller's JSON reader decoded from the answer. `answer` is the raw answer as received: the check
    /// reads it and the decoded string, so an escape that decodes into a placeholder-shaped run is caught too. No
    /// trim: a cut JSON answer fails its reader as it does today.
    func restore(decoded string: String, answer: String, carried: Carried) throws -> String {
        try requireResolved([answer, string], carried: carried)
        return try fill(string, carried: carried)
    }

    /// A `JSONSerialization` tree decoded from `answer`: the raw answer and every string value are checked, and every
    /// string value is filled. Keys are the reader's structure and are never filled, so a key holding anything
    /// placeholder-like, a carried placeholder included, refuses the answer. The caller encodes the result again.
    func restore(jsonObject object: Any, answer: String, carried: Carried) throws -> Any {
        try requireResolved([answer], carried: carried)
        func walk(_ value: Any) throws -> Any {
            switch value {
            case let string as String:
                try requireResolved([string], carried: carried)
                return try fill(string, carried: carried)
            case let array as [Any]:
                return try array.map(walk)
            case let dictionary as [String: Any]:
                var restored: [String: Any] = [:]
                for (key, member) in dictionary {
                    if check.isUnresolved(key, carried: [], issuedIds: carried.issuedIds) {
                        throw PrivacyFilterError.unresolvedAnswer
                    }
                    restored[key] = try walk(member)
                }
                return restored
            default:
                return value
            }
        }
        return try walk(object)
    }

    /// Drops an unclosed `[` run at the very end when it is the start of a carried token's fillable spelling: the
    /// provider cut the answer inside a token. A request that carried nothing trims nothing (no spelling to start),
    /// and a complete token is never touched (a proper prefix of a spelling holds no `]`).
    func trimCutToken(_ answer: String, carried: [PrivacyPlaceholder]) -> String {
        let units = Array(answer.utf16)
        guard let start = units.lastIndex(of: UInt16(UInt8(ascii: "["))) else { return answer }
        let tail = Array(units[start...])
        let cut = carried.contains { placeholder in
            placeholder.fillableSpellings.contains { spelling in
                let full = Array(spelling.utf16)
                return tail.count < full.count && full.starts(with: PrivacyAnswerCheck.foldingIdCase(tail[...]))
            }
        }
        return cut ? String(decoding: units[..<start], as: UTF16.self) : answer
    }

    /// Throws when any of `texts`, each a model-form reading of one answer, is unresolved.
    private func requireResolved(_ texts: [String], carried: Carried) throws {
        for text in texts where check.isUnresolved(text, carried: carried.placeholders, issuedIds: carried.issuedIds) {
            throw PrivacyFilterError.unresolvedAnswer
        }
    }

    /// Every exact match of a carried spelling, replaced with its original in one left-to-right pass. `Carried` holds
    /// an original for every carried placeholder, so the refusal never runs; it keeps a placeholder from ever staying
    /// in an answer called resolved.
    private func fill(_ answer: String, carried: Carried) throws -> String {
        let units = Array(answer.utf16)
        var filled: [UInt16] = []
        var copied = 0
        for match in PrivacyAnswerCheck.exactMatches(in: answer, carried: carried.placeholders) {
            guard let original = carried.originals[match.placeholder] else { throw PrivacyFilterError.unresolvedAnswer }
            filled += units[copied..<match.range.lowerBound]
            filled += original.utf16
            copied = match.range.upperBound
        }
        filled += units[copied...]
        return String(decoding: filled, as: UTF16.self)
    }
}
