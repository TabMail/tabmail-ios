/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The read text as scalars, each with its case folded and its UTF-16 offset, so words are matched the same way in
/// every app.
struct PrivacyScalarText {
    /// Each scalar's value with its case folded (`PrivacyCues.fold`).
    let folded: [UInt32]
    /// The UTF-16 offset of each scalar, and one past the last.
    let unitOffset: [Int]

    init(units: [UInt16]) {
        var folded: [UInt32] = []
        var offsets = [0]
        for scalar in String(decoding: units, as: UTF16.self).unicodeScalars {
            folded.append(PrivacyCues.fold(scalar))
            offsets.append(offsets[offsets.count - 1] + scalar.utf16.count)
        }
        self.folded = folded
        self.unitOffset = offsets
    }
}

/// A list of words (code cues, password labels) found in a text with case ignored. A word whose first or last
/// character is an ASCII letter or digit matches only where the text does not continue it with another ASCII letter
/// or digit there; no other boundary is checked, so a word in a script written without spaces matches inside a
/// sentence. Every app reads the same boundaries, whatever its regular-expression engine thinks a word is.
struct PrivacyCues {
    /// Each word's scalars, folded.
    private let words: [[UInt32]]
    /// The indexes of the words starting with each folded scalar.
    private let byFirst: [UInt32: [Int]]

    init(_ words: [String]) {
        self.words = words.map { $0.unicodeScalars.map(Self.fold) }
        var byFirst: [UInt32: [Int]] = [:]
        for (index, word) in self.words.enumerated() where !word.isEmpty { byFirst[word[0], default: []].append(index) }
        self.byFirst = byFirst
    }

    /// A scalar's lower case when that is one scalar, else the scalar itself.
    static func fold(_ scalar: Unicode.Scalar) -> UInt32 {
        let lower = scalar.properties.lowercaseMapping.unicodeScalars
        return lower.count == 1 ? lower[lower.startIndex].value : scalar.value
    }

    /// `text` with every scalar folded.
    static func folded(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars { scalars.append(Unicode.Scalar(fold(scalar)) ?? scalar) }
        return String(scalars)
    }

    /// The word boundary is ASCII letters and digits by design: every app's matcher writes the same test, where a
    /// regular-expression `\b` differs between engines.
    static func isASCIIWordCharacter(_ value: UInt32) -> Bool {
        (value >= 0x30 && value <= 0x39) || (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A)
    }

    /// Every occurrence of every word in `text`, as UTF-16 ranges with the word's index, by start.
    func matches(in text: PrivacyScalarText) -> [(range: Range<Int>, word: Int)] {
        let folded = text.folded
        var found: [(range: Range<Int>, word: Int)] = []
        for start in folded.indices {
            guard let candidates = byFirst[folded[start]] else { continue }
            for index in candidates {
                let word = words[index]
                let end = start + word.count
                guard end <= folded.count, folded[start..<end].elementsEqual(word) else { continue }
                if Self.isASCIIWordCharacter(word[0]), start > 0, Self.isASCIIWordCharacter(folded[start - 1]) { continue }
                if Self.isASCIIWordCharacter(word[word.count - 1]), end < folded.count, Self.isASCIIWordCharacter(folded[end]) { continue }
                found.append((text.unitOffset[start]..<text.unitOffset[end], index))
            }
        }
        return found
    }
}
