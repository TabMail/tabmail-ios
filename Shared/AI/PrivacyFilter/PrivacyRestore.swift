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

    /// The scope's originals and issued ids for one answer, read from the context once.
    struct Carried {
        let placeholders: [PrivacyPlaceholder]
        let issuedIds: Set<String>
        /// Each carried placeholder's original (a typed line's stored form reads them too, `PromptTypedLine`).
        let originals: [PrivacyPlaceholder: String]

        /// `placeholders` are the ones the filter wrote into the texts the chain sent. Each has exactly one original in
        /// the context (a new original gets an id of its own; another spelling of a value reuses its holder's placeholder
        /// with no entry of its own), so the map is inverted over them. One with no original did not come from this
        /// context, so nothing can be restored and the answer is refused.
        init(_ placeholders: Set<PrivacyPlaceholder>, context: PrivacyFilterContext) throws {
            let map = context.snapshot
            var originals: [PrivacyPlaceholder: String] = [:]
            for (original, placeholder) in map.byOriginal where placeholders.contains(placeholder) {
                originals[placeholder] = String(decoding: original, as: UTF16.self)
            }
            for (placeholder, value) in map.aliases where placeholders.contains(placeholder) {
                originals[placeholder] = String(decoding: value, as: UTF16.self)
            }
            guard originals.count == placeholders.count else { throw PrivacyFilterError.unresolvedAnswer }
            self.placeholders = Array(placeholders)
            issuedIds = map.ids
            self.originals = originals
        }
    }

    /// One resolved answer text: `restored` has the real values back, for immediate use (shown, acted on); `encoded` is
    /// the form a caller stores, each carried placeholder as written with its id in lower case, and the entries for
    /// the ones it holds.
    struct Resolution: Sendable {
        let restored: String
        let encoded: PrivacyEncodedText
    }

    /// A text answer: the end trim of a cut answer, the check on the trimmed model form and on the caller's
    /// `projection` of that trimmed form (its normalizer, say), then one left-to-right fill. The caller's normalizer
    /// and renderer run on the result, as they do on an answer today.
    func restore(text answer: String, carried: Carried, projection: ((String) -> String)? = nil) throws -> String {
        try resolve(text: answer, carried: carried, projection: projection).restored
    }

    /// `restore(text:carried:projection:)` with the stored form beside it.
    func resolve(text answer: String, carried: Carried, projection: ((String) -> String)? = nil) throws -> Resolution {
        let trimmed = trimCutToken(answer, carried: carried.placeholders)
        // A trim that leaves no text is an error, never an empty answer an empty-answer retry would resend. An answer
        // that was empty before any trim keeps today's empty-answer path.
        if trimmed != answer, trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PrivacyFilterError.unresolvedAnswer
        }
        try requireResolved([trimmed] + (projection.map { [$0(trimmed)] } ?? []), carried: carried)
        return try fill(trimmed, carried: carried)
    }

    /// The stored form alone of a text that is kept whether or not it resolves (a chat's reasoning): each carried
    /// placeholder as written with its entry, and any other token left as the text it is, which a later request hides.
    /// Only a carried token cut off at the very end is removed, as in an answer.
    func encode(text: String, carried: Carried) throws -> PrivacyEncodedText {
        try fill(trimCutToken(text, carried: carried.placeholders), carried: carried).encoded
    }

    /// One string a caller's JSON reader decoded from the answer. `answer` is the raw answer as received: the check
    /// reads it and the decoded string, so an escape that decodes into a placeholder-shaped run is caught too. No
    /// trim: a cut JSON answer fails its reader as it does today.
    func restore(decoded string: String, answer: String, carried: Carried) throws -> String {
        try requireResolved([answer, string], carried: carried)
        return try fill(string, carried: carried).restored
    }

    /// A `JSONSerialization` tree decoded from `answer`: the raw answer and every string value are checked, and every
    /// string value is filled. Keys are the reader's structure and are never filled, so a key holding anything
    /// placeholder-like, a carried placeholder included, refuses the answer. The caller encodes the result again.
    func restore(jsonObject object: Any, answer: String, carried: Carried) throws -> Any {
        try resolve(jsonObject: object, answer: answer, carried: carried).restored
    }

    /// `restore(jsonObject:answer:carried:)` with the stored form beside it: the same tree with every string value in
    /// its stored form, and the entries of every string in it.
    func resolve(jsonObject object: Any, answer: String, carried: Carried) throws -> (restored: Any, encoded: Any, values: PrivacyValues) {
        try requireResolved([answer], carried: carried)
        var values: [PrivacyValue] = []
        func walk(_ value: Any) throws -> (restored: Any, encoded: Any) {
            switch value {
            case let string as String:
                try requireResolved([string], carried: carried)
                let resolution = try fill(string, carried: carried)
                values += resolution.encoded.values.entries
                return (resolution.restored, resolution.encoded.text)
            case let array as [Any]:
                let members = try array.map(walk)
                return (members.map(\.restored), members.map(\.encoded))
            case let dictionary as [String: Any]:
                var restored: [String: Any] = [:]
                var encoded: [String: Any] = [:]
                for (key, member) in dictionary {
                    if check.isUnresolved(key, carried: [], issuedIds: carried.issuedIds) {
                        throw PrivacyFilterError.unresolvedAnswer
                    }
                    let walked = try walk(member)
                    restored[key] = walked.restored
                    encoded[key] = walked.encoded
                }
                return (restored, encoded)
            default:
                return (value, value)
            }
        }
        let (restored, encoded) = try walk(object)
        return (restored, encoded, PrivacyValues(values))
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

    /// Every exact match of a carried spelling, in one left-to-right pass: replaced with its original in the restored
    /// text, and written as the spelling it matched (its id in lower case) in the stored text, with the placeholder's
    /// entry. `Carried` holds an original for every carried placeholder, so the refusal never runs; it keeps a
    /// placeholder from ever staying in an answer called resolved.
    private func fill(_ answer: String, carried: Carried) throws -> Resolution {
        let units = Array(answer.utf16)
        var filled: [UInt16] = []
        var encoded: [UInt16] = []
        var values: [PrivacyValue] = []
        var copied = 0
        for match in PrivacyAnswerCheck.exactMatches(in: answer, carried: carried.placeholders) {
            guard let original = carried.originals[match.placeholder] else { throw PrivacyFilterError.unresolvedAnswer }
            filled += units[copied..<match.range.lowerBound]
            filled += original.utf16
            encoded += units[copied..<match.range.lowerBound]
            encoded += PrivacyAnswerCheck.foldingIdCase(units[match.range])
            values.append(PrivacyValue(kind: match.placeholder.kind, id: match.placeholder.id, value: original))
            copied = match.range.upperBound
        }
        filled += units[copied...]
        encoded += units[copied...]
        return Resolution(restored: String(decoding: filled, as: UTF16.self),
                          encoded: PrivacyEncodedText(text: String(decoding: encoded, as: UTF16.self), values: PrivacyValues(values)))
    }
}
