/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The words of a hidden Markdown link's label that are hidden with it: every word that is not letters only.
extension PrivacyLinkDetector {
    struct LabelWord {
        /// The written view range of the word, without the punctuation around it.
        let range: Range<Int>
        /// Whether the word's original is hidden elsewhere in the request too: only when it is an identifier and holds
        /// no email address. It shows its link's site.
        let spreads: Bool
    }

    /// The label words hidden with their link. Words are split at whitespace and control characters and trimmed of
    /// the punctuation at either end; a word stays only when what is left is letters (and marks) of any script,
    /// joined at most by single configured joiners (`don't`, `re-use`). Every other word is hidden, so no digit,
    /// address or path in the label reaches the model. Letters, marks and punctuation are read from the runtime's
    /// Unicode tables; a character one app knows and another does not is hidden by the second, never shown.
    func labelWords(_ label: DecodedText) -> [LabelWord] {
        // Each scalar of the label with its decoded unit range.
        var scalars: [(scalar: Unicode.Scalar, units: Range<Int>)] = []
        var offset = 0
        for scalar in String(decoding: label.units, as: UTF16.self).unicodeScalars {
            let length = scalar.utf16.count
            scalars.append((scalar, offset..<(offset + length)))
            offset += length
        }
        var words: [LabelWord] = []
        var wordStart: Int?
        for position in 0...scalars.count {
            let isBreak = position == scalars.count || isWhitespace(scalars[position].scalar.value) || isControl(scalars[position].scalar.value)
            if !isBreak, wordStart == nil { wordStart = position }
            guard isBreak, let start = wordStart else { continue }
            wordStart = nil
            var lower = start, upper = position
            while lower < upper, Self.isPunctuation(scalars[lower].scalar) { lower += 1 }
            while upper > lower, Self.isPunctuation(scalars[upper - 1].scalar) { upper -= 1 }
            guard lower < upper, !isPlainWord(scalars[lower..<upper].map(\.scalar)) else { continue }
            let units = scalars[lower].units.lowerBound..<scalars[upper - 1].units.upperBound
            let word = String(decoding: label.units[units], as: UTF16.self)
            words.append(LabelWord(range: label.written(units), spreads: holdsIdentifier(word) && emailAddress(in: word) == nil))
        }
        return words
    }

    /// Letters and marks only, each configured joiner standing between two of them.
    private func isPlainWord(_ scalars: [Unicode.Scalar]) -> Bool {
        for (index, scalar) in scalars.enumerated() where !Self.isLetter(scalar) {
            guard joinerScalars.contains(scalar), index > 0, index + 1 < scalars.count,
                  Self.isLetter(scalars[index - 1]), Self.isLetter(scalars[index + 1]) else { return false }
        }
        return true
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation: true
        default: false
        }
    }
}
