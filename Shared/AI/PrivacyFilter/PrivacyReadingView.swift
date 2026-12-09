/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The text detection reads: a sent text (already through `PrivacyTextDeletion`) with the config's read-through
/// characters left out, so a value split by an invisible character (`48` + U+200B + `2911`) is read as one. Every
/// offset in the view maps back to the sent text: the view only leaves characters out, so each view unit is one
/// sent unit, and a span covers every sent unit from its first unit to its last, the left-out ones between included.
struct PrivacyReadingView {
    /// The view's UTF-16 code units.
    let units: [UInt16]
    /// For each view unit, the offset of the same unit in the sent text.
    private let sentOffsets: [Int]

    init(sentText: String, readThrough: [[UInt32]]) {
        var units: [UInt16] = []
        var offsets: [Int] = []
        var offset = 0
        for scalar in sentText.unicodeScalars {
            let width = scalar.utf16.count
            if !PrivacyScalarRanges.contains(readThrough, scalar.value) {
                for (index, unit) in scalar.utf16.enumerated() {
                    units.append(unit)
                    offsets.append(offset + index)
                }
            }
            offset += width
        }
        self.units = units
        self.sentOffsets = offsets
    }

    /// The sent-text range a non-empty view range covers.
    func sentRange(_ viewRange: Range<Int>) -> Range<Int> {
        sentOffsets[viewRange.lowerBound]..<(sentOffsets[viewRange.upperBound - 1] + 1)
    }
}

/// Membership in a config's closed code-point ranges.
enum PrivacyScalarRanges {
    static func contains(_ ranges: [[UInt32]], _ value: UInt32) -> Bool {
        ranges.contains { value >= $0[0] && value <= $0[1] }
    }
}
