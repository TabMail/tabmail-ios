/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Reads a model answer (never restored text) against the placeholders its request carried: where each one stands
/// in its exact fillable spelling, and whether anything placeholder-like is left over. An answer with anything left
/// over is unresolved: it is not shown, stored or acted on.
struct PrivacyAnswerCheck {
    struct Match: Equatable {
        /// UTF-16 offsets in the answer.
        let range: Range<Int>
        let placeholder: PrivacyPlaceholder
    }

    /// Set in place of each exact match before the leftover rules run: no rule's pattern holds it, so taking a match
    /// out can never join its two neighbours into a new match.
    static let matchStandIn: UInt16 = 0xFFFC

    let patterns: PrivacyPlaceholderPatterns

    init(config: PrivacyFilterConfig) throws {
        patterns = try PrivacyPlaceholderPatterns(config: config)
    }

    /// Every exact fillable spelling of a carried placeholder in `answer`, left to right. A spelling runs from a `[`
    /// to the next `]` and holds no other bracket, so matches never overlap. The `]` is looked for only as far as the
    /// longest carried spelling reaches, so a long run of brackets costs linear time.
    func exactMatches(in answer: String, carried: [PrivacyPlaceholder]) -> [Match] {
        var spellings: [[UInt16]: PrivacyPlaceholder] = [:]
        for placeholder in carried {
            for spelling in placeholder.fillableSpellings { spellings[Array(spelling.utf16)] = placeholder }
        }
        let open = UInt16(UInt8(ascii: "[")), close = UInt16(UInt8(ascii: "]"))
        let units = Array(answer.utf16)
        let longest = spellings.keys.map(\.count).max() ?? 0
        var matches: [Match] = []
        var index = 0
        while index < units.count {
            let reach = min(units.count, index + longest)
            guard units[index] == open, index + 1 < reach, let end = units[(index + 1)..<reach].firstIndex(of: close) else {
                index += 1
                continue
            }
            if let placeholder = spellings[Array(units[index...end])] {
                matches.append(Match(range: index..<(end + 1), placeholder: placeholder))
                index = end + 1
            } else {
                index += 1
            }
        }
        return matches
    }

    /// Whether `answer` holds, besides the exact spellings of `carried`: (1) a tag this scope issued in any form
    /// (bare, another kind, another case, escaped), matched after NFKC folding and lower-casing at letter-and-digit
    /// boundaries; (2) a tag-shaped placeholder; (3) a link placeholder whose tag was dropped.
    func isUnresolved(_ answer: String, carried: [PrivacyPlaceholder], issuedTags: Set<String>) -> Bool {
        var units = Array(answer.utf16)
        for match in exactMatches(in: answer, carried: carried).reversed() {
            units.replaceSubrange(match.range, with: [Self.matchStandIn])
        }
        let folded = String(decoding: units, as: UTF16.self).precomposedStringWithCompatibilityMapping
        let whole = NSRange(folded.startIndex..., in: folded)
        if patterns.tagShaped.firstMatch(in: folded, range: whole) != nil { return true }
        if patterns.holdsTagDroppedLink(folded) { return true }
        let lowered = folded.lowercased()
        let tags = issuedTags.union(carried.map(\.tag))
        return tags.contains { Self.holdsBare($0.lowercased(), in: lowered) }
    }

    /// Whether `tag` occurs in `text` with no ASCII letter or digit right before or after it.
    static func holdsBare(_ tag: String, in text: String) -> Bool {
        guard !tag.isEmpty else { return false }
        var searchStart = text.startIndex
        while let found = text.range(of: tag, options: .literal, range: searchStart..<text.endIndex) {
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : nil
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : nil
            if !isTagCharacter(before), !isTagCharacter(after) { return true }
            searchStart = text.index(after: found.lowerBound)
        }
        return false
    }

    private static func isTagCharacter(_ character: Character?) -> Bool {
        guard let character, character.isASCII else { return false }
        return character.isLetter || character.isNumber
    }
}
