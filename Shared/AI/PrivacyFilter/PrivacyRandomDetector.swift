/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds random-looking values (ids, keys, references) with no cue: a long run of ASCII letters and digits with a
/// scrambled piece, or a run holding a listed prefix (`cus_…`). All of its numbers are the config's
/// `detection.random`, so every app reads the same rule.
///
/// A **run** is the config's letters and digits joined by one or more separators, ending in at most `paddingMaximum`
/// padding characters (`=`) when no letter, digit or further padding follows them; its **pieces** are the parts between
/// separators. Anything else ends a run: a `.`, a space, a non-ASCII character, blocked text, and a separator not
/// between two pieces. Blocked text is
/// what the caller blocks (links, app structures, placeholder-shaped text) plus every email address this rule reads.
struct PrivacyRandomDetector {
    let random: PrivacyFilterConfig.Random
    let letterUnits: Set<UInt16>
    let upperCaseUnits: Set<UInt16>
    let digitUnits: Set<UInt16>
    let separatorUnits: Set<UInt16>
    let paddingUnit: UInt16
    let joinerUnit: UInt16
    let addressLocalUnits: Set<UInt16>
    let addressDomainUnits: Set<UInt16>
    let prefixes: Set<[UInt16]>

    static let at = UInt16(UInt8(ascii: "@")), dot = UInt16(UInt8(ascii: "."))

    init(config: PrivacyFilterConfig) {
        random = config.detection.random
        letterUnits = Set(random.letters.utf16)
        upperCaseUnits = Set(random.letters.filter(\.isUppercase).utf16)
        digitUnits = Set(random.digits.utf16)
        separatorUnits = Set(random.separators.utf16)
        // Validation holds each to one ASCII character.
        paddingUnit = random.padding.utf16.first ?? 0
        joinerUnit = random.prefixJoiner.utf16.first ?? 0
        addressLocalUnits = Set(random.addressLocalPart.utf16)
        addressDomainUnits = Set(random.addressDomain.utf16)
        prefixes = Set(random.prefixes.map { Array($0.utf16) })
    }

    func isLetter(_ unit: UInt16) -> Bool { letterUnits.contains(unit) }
    func isDigit(_ unit: UInt16) -> Bool { digitUnits.contains(unit) }
    func isAlphanumeric(_ unit: UInt16) -> Bool { letterUnits.contains(unit) || digitUnits.contains(unit) }

    /// The runs this rule hides in `units`, left to right, none in `blocked` text.
    func find(in units: [UInt16], blocked: [Bool]) -> [Range<Int>] {
        var stops = blocked
        for range in addresses(in: units) { for index in range { stops[index] = true } }
        func runUnit(_ index: Int) -> Bool { !stops[index] && isAlphanumeric(units[index]) }
        func separator(_ index: Int) -> Bool { !stops[index] && separatorUnits.contains(units[index]) }

        var found: [Range<Int>] = []
        var index = 0
        while index < units.count {
            guard runUnit(index) else {
                index += 1
                continue
            }
            let start = index
            var pieces: [Range<Int>] = []
            var pieceStart = index
            while true {
                while index < units.count, runUnit(index) { index += 1 }
                pieces.append(pieceStart..<index)
                // A separator joins only when a piece follows it.
                var next = index
                while next < units.count, separator(next) { next += 1 }
                guard next > index, next < units.count, runUnit(next) else { break }
                index = next
                pieceStart = next
            }
            // Padding: one to `padding` `=`, with no letter, digit or further `=` after them.
            var end = index
            var padding = index
            while padding < units.count, !stops[padding], units[padding] == paddingUnit { padding += 1 }
            let count = padding - index
            let after = padding < units.count && !stops[padding] && isAlphanumeric(units[padding])
            if count >= 1, count <= random.paddingMaximum, !after { end = padding }
            if hides(pieces: pieces, units: units) { found.append(start..<end) }
            index = end
        }
        return found
    }

    /// Whether a run of `pieces` is hidden: the long test or the prefix test.
    func hides(pieces: [Range<Int>], units: [UInt16]) -> Bool {
        let length = pieces.reduce(0) { $0 + $1.count }
        if length >= random.minimumRun, pieces.contains(where: { scrambled(units[$0]) }) { return true }
        // The prefix test: a piece that is exactly a listed prefix, one `_`, then a body piece.
        for (offset, piece) in pieces.enumerated().dropLast() {
            let body = pieces[offset + 1]
            guard body.lowerBound == piece.upperBound + 1, units[piece.upperBound] == joinerUnit,
                  prefixes.contains(Array(units[piece])) else { continue }
            if prefixedBody(units[body]) { return true }
        }
        return false
    }

    /// A piece of at least `minimumPiece` holding a letter and a digit, with at least `minimumSwitches` changes
    /// between letter and digit.
    func scrambled(_ piece: ArraySlice<UInt16>) -> Bool {
        guard piece.count >= random.minimumPiece,
              piece.contains(where: isLetter), piece.contains(where: isDigit) else { return false }
        var switches = 0
        var previous: Bool?
        for unit in piece {
            let digit = isDigit(unit)
            if let previous, previous != digit { switches += 1 }
            previous = digit
        }
        return switches >= random.minimumSwitches
    }

    /// A prefixed id's body: at least `minimumPiece` letters and digits, a letter, and a digit anywhere or an
    /// upper-case letter in any place but the first.
    func prefixedBody(_ body: ArraySlice<UInt16>) -> Bool {
        guard body.count >= random.minimumPiece, body.contains(where: isLetter) else { return false }
        return body.contains(where: isDigit) || body.dropFirst().contains(where: upperCaseUnits.contains)
    }

    /// Every email address in `units`, found from each `@` outward, so the search is linear: the longest run of the
    /// address local characters before it, and two or more labels of letters, digits and `-` joined by single dots
    /// after it. `addressLocalPart` holds no `@` (config validation), so no two searches cross.
    func addresses(in units: [UInt16]) -> [Range<Int>] {
        var found: [Range<Int>] = []
        for atIndex in units.indices where units[atIndex] == Self.at {
            var start = atIndex
            while start > 0, addressLocalUnits.contains(units[start - 1]) { start -= 1 }
            guard start < atIndex else { continue }
            var end = atIndex + 1, labels = 0
            while end < units.count, addressDomainUnits.contains(units[end]) {
                while end < units.count, addressDomainUnits.contains(units[end]) { end += 1 }
                labels += 1
                guard end + 1 < units.count, units[end] == Self.dot, addressDomainUnits.contains(units[end + 1]) else { break }
                end += 1
            }
            if labels >= 2 { found.append(start..<end) }
        }
        return found
    }

    /// Whether `text` holds a run this rule hides (the link rule's third identifier test).
    func holdsRandomValue(_ text: String) -> Bool {
        let units = Array(text.utf16)
        return !find(in: units, blocked: [Bool](repeating: false, count: units.count)).isEmpty
    }
}
