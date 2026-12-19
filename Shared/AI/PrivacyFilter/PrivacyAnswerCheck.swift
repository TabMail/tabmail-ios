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

    /// Every fillable spelling of a carried placeholder in `answer`, left to right, its id in any letter case (a
    /// model that upper-cases an id still writes the same id; the kind is matched as written). A spelling runs from a
    /// `[` to the next `]` and holds no other bracket, so matches never overlap. The `]` is looked for only as far as
    /// the longest carried spelling reaches, so a long run of brackets costs linear time.
    static func exactMatches(in answer: String, carried: [PrivacyPlaceholder]) -> [Match] {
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
            if let placeholder = spellings[Self.foldingIdCase(units[index...end])] {
                matches.append(Match(range: index..<(end + 1), placeholder: placeholder))
                index = end + 1
            } else {
                index += 1
            }
        }
        return matches
    }

    /// `spelling` with every ASCII upper-case letter after its first `_` in lower case: the id (and a site, which is
    /// written in lower case) read in any letter case, the kind before it as written.
    static func foldingIdCase(_ spelling: ArraySlice<UInt16>) -> [UInt16] {
        let underscore = UInt16(UInt8(ascii: "_"))
        let upper = UInt16(UInt8(ascii: "A"))...UInt16(UInt8(ascii: "Z"))
        var folded = Array(spelling)
        guard let start = folded.firstIndex(of: underscore) else { return folded }
        for index in start..<folded.count where upper.contains(folded[index]) { folded[index] += 0x20 }
        return folded
    }

    /// Whether `answer` holds, besides the fillable spellings of `carried`: (1) an id this scope issued in any form
    /// (bare, another kind, escaped), matched after NFKC folding and lower-casing at ASCII letter-and-digit
    /// boundaries; (2) a token-shaped run; (3) a link placeholder whose id was dropped.
    func isUnresolved(_ answer: String, carried: [PrivacyPlaceholder], issuedIds: Set<String>) -> Bool {
        let original = Array(answer.utf16)
        var units: [UInt16] = []
        var copied = 0
        for match in Self.exactMatches(in: answer, carried: carried) {
            units += original[copied..<match.range.lowerBound]
            units.append(Self.matchStandIn)
            copied = match.range.upperBound
        }
        units += original[copied...]
        // The token forms are read as the literal rule reads the request (`PrivacyLiteralProjection`), so a literal
        // the request sent as a `[TEXT_n]` is a token here in every spelling that one was.
        let projected = String(decoding: PrivacyLiteralProjection(units).units, as: UTF16.self)
        if patterns.tagShaped.firstMatch(in: projected, range: NSRange(location: 0, length: projected.utf16.count)) != nil { return true }
        if patterns.holdsTagDroppedLink(projected) { return true }
        let folded = String(decoding: units, as: UTF16.self).precomposedStringWithCompatibilityMapping
        let tags = Set(issuedIds.union(carried.map(\.id)).map { Array($0.lowercased().utf16) })
        return Self.holdsBareTag(Array(folded.lowercased().utf16), tags: tags)
    }

    /// Whether a maximal run of ASCII letters and digits in `units` equals one of `tags`, that is, a tag with no ASCII
    /// letter or digit right before or after it (tags are ASCII letters and digits only). Read on UTF-16 code units in
    /// one pass, never on Characters: a scalar that joins the next one into a grapheme (a Prepend mark, a combining
    /// mark) cannot move or hide the boundary.
    static func holdsBareTag(_ units: [UInt16], tags: Set<[UInt16]>) -> Bool {
        var runStart: Int?
        for index in 0...units.count {
            if index < units.count, isTagUnit(units[index]) {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                if tags.contains(Array(units[start..<index])) { return true }
                runStart = nil
            }
        }
        return false
    }

    private static let tagUnitRanges = [("0", "9"), ("a", "z"), ("A", "Z")].map { UInt16(UInt8(ascii: $0.0))...UInt16(UInt8(ascii: $0.1)) }

    private static func isTagUnit(_ unit: UInt16) -> Bool {
        tagUnitRanges.contains { $0.contains(unit) }
    }
}
