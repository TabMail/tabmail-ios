/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds full card numbers: groups of digits joined by short gaps of separators (`4111 1111 1111 1111`,
/// `5500-0000-0000-0004`, a number split across a table's cells), 13 to 19 digits that pass the Luhn check. No cue is
/// needed, and the whole number is hidden. A masked number (`**** 1111`) has too few digits to be found.
struct PrivacyCardDetector {
    let card: PrivacyFilterConfig.Card
    let digitUnits: Set<UInt16>
    let separatorUnits: Set<UInt16>

    init(config: PrivacyFilterConfig) {
        card = config.detection.card
        digitUnits = Set(config.detection.code.digits.utf16)
        separatorUnits = Set(card.separators.utf16)
    }

    /// The card numbers in `units`, left to right. Every chain of whole groups that is a card counts, from every group:
    /// a card next to other digits (a date's year, an amount, the next cell's number) may form a card with them too, and
    /// either way its own digits are hidden. Overlapping chains are one finding. A chain holding blocked text (a link, an
    /// app structure, a placeholder) is no card.
    func find(in units: [UInt16], blocked: [Bool]) -> [Range<Int>] {
        // Every run of digits, in order.
        var groups: [Range<Int>] = []
        var index = 0
        while index < units.count {
            guard digitUnits.contains(units[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < units.count, digitUnits.contains(units[index]) { index += 1 }
            groups.append(start..<index)
        }
        var found: [Range<Int>] = []
        for first in groups.indices {
            var last = first, digits = 0
            while last < groups.count, groups[last].count >= card.groupDigitsMinimum,
                  last == first || joined(groups[last - 1], groups[last], in: units) {
                digits += groups[last].count
                if digits > card.digitsMaximum { break }
                let number = groups[first].lowerBound..<groups[last].upperBound
                if digits >= card.digitsMinimum, passesLuhn(groups[first...last], in: units), !blocked[number].contains(true) {
                    // Chains come by start, so one overlapping the last finding joins it.
                    if let previous = found.last, number.lowerBound < previous.upperBound {
                        found[found.count - 1] = previous.lowerBound..<max(previous.upperBound, number.upperBound)
                    } else {
                        found.append(number)
                    }
                }
                last += 1
            }
        }
        return found
    }

    /// Whether only separators, and no more than the longest gap of them, stand between two groups.
    private func joined(_ left: Range<Int>, _ right: Range<Int>, in units: [UInt16]) -> Bool {
        let gap = left.upperBound..<right.lowerBound
        return gap.count <= card.gapMaximum && units[gap].allSatisfy { separatorUnits.contains($0) }
    }

    /// The Luhn check over the groups' digits: from the last, every second digit doubled (less 9 past 9), the sum a
    /// multiple of 10.
    private func passesLuhn(_ groups: ArraySlice<Range<Int>>, in units: [UInt16]) -> Bool {
        let zero = UInt16(UInt8(ascii: "0"))
        var sum = 0, doubled = false
        for group in groups.reversed() {
            for index in group.reversed() {
                var digit = Int(units[index] - zero)
                if doubled {
                    digit *= 2
                    if digit > 9 { digit -= 9 }
                }
                sum += digit
                doubled.toggle()
            }
        }
        return sum % 10 == 0
    }
}
