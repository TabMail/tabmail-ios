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

    init(config: PrivacyFilterConfig) throws {
        check = try PrivacyAnswerCheck(config: config)
    }

    /// The scope's originals and issued tags for one answer, read from the context once.
    struct Carried {
        let placeholders: [PrivacyPlaceholder]
        let issuedTags: Set<String>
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
            issuedTags = map.tags
            self.originals = originals
        }
    }

    /// A text answer: the end trim of a cut answer, the check on the trimmed model form and on each of the caller's
    /// `projections` of it, then one left-to-right fill. The caller's normalizer and renderer run on the result, as
    /// they do on an answer today.
    func restore(text answer: String, carried: Carried, projections: [String] = []) throws -> String {
        let trimmed = trimCutToken(answer, carried: carried.placeholders)
        // A trim that leaves no text is an error, never an empty answer an empty-answer retry would resend.
        if trimmed != answer, trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PrivacyFilterError.unresolvedAnswer
        }
        try requireResolved([trimmed] + projections, carried: carried)
        return fill(trimmed, carried: carried)
    }

    /// One string a caller's JSON reader decoded from the answer. `answer` is the raw answer as received: the check
    /// reads it and the decoded string, so an escape that decodes into a placeholder-shaped run is caught too. No
    /// trim: a cut JSON answer fails its reader as it does today.
    func restore(decoded string: String, answer: String, carried: Carried) throws -> String {
        try requireResolved([answer, string], carried: carried)
        return fill(string, carried: carried)
    }

    /// A `JSONSerialization` tree decoded from `answer`: every key and string is checked, every string value is
    /// filled; keys are the reader's structure and stay as they are. The caller encodes the result again.
    func restore(jsonObject object: Any, answer: String, carried: Carried) throws -> Any {
        try requireResolved([answer], carried: carried)
        func walk(_ value: Any) throws -> Any {
            switch value {
            case let string as String:
                try requireResolved([string], carried: carried)
                return fill(string, carried: carried)
            case let array as [Any]:
                return try array.map(walk)
            case let dictionary as [String: Any]:
                var restored: [String: Any] = [:]
                for (key, member) in dictionary {
                    try requireResolved([key], carried: carried)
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
    /// provider cut the answer inside a token. A request that carried nothing trims nothing, and a complete token is
    /// never touched (a run holding `]` is closed).
    func trimCutToken(_ answer: String, carried: [PrivacyPlaceholder]) -> String {
        let units = Array(answer.utf16)
        let open = UInt16(UInt8(ascii: "[")), close = UInt16(UInt8(ascii: "]"))
        guard !carried.isEmpty, let start = units.lastIndex(of: open), !units[start...].contains(close) else { return answer }
        let tail = Array(units[start...])
        let cut = carried.contains { placeholder in
            placeholder.fillableSpellings.contains { spelling in
                let full = Array(spelling.utf16)
                return tail.count < full.count && full.starts(with: tail)
            }
        }
        return cut ? String(decoding: units[..<start], as: UTF16.self) : answer
    }

    /// Throws when any of `texts`, each a model-form reading of one answer, is unresolved.
    private func requireResolved(_ texts: [String], carried: Carried) throws {
        for text in texts where check.isUnresolved(text, carried: carried.placeholders, issuedTags: carried.issuedTags) {
            throw PrivacyFilterError.unresolvedAnswer
        }
    }

    /// Every exact match of a carried spelling, replaced with its original in one left-to-right pass.
    private func fill(_ answer: String, carried: Carried) -> String {
        let units = Array(answer.utf16)
        var filled: [UInt16] = []
        var copied = 0
        for match in check.exactMatches(in: answer, carried: carried.placeholders) {
            guard let original = carried.originals[match.placeholder] else { continue }
            filled += units[copied..<match.range.lowerBound]
            filled += original.utf16
            copied = match.range.upperBound
        }
        filled += units[copied...]
        return String(decoding: filled, as: UTF16.self)
    }
}
