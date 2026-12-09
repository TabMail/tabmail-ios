/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The words of a hidden Markdown link's label that are hidden with it.
extension PrivacyLinkDetector {
    /// The written view ranges of the label words hidden with their link, each trimmed of surrounding brackets,
    /// quotes and punctuation (an ellipsis at either end stays): a word showing part of an address (a configured mark
    /// such as `/` or `@`, or an ellipsis with a `.`), unless the word is an email address, which stays like every
    /// identity value; and a word sharing an identifier run with a private part that is not an identity value.
    func labelWords(_ label: DecodedText, privateParts: [PrivatePart]) -> [Range<Int>] {
        let shared = SharedRuns(privateParts.filter { !$0.isIdentity }.compactMap(\.decoded), detector: self)
        var words: [Range<Int>] = []
        var wordStart: Int?
        for position in 0...label.units.count {
            let isBreak = position == label.units.count || isWhitespace(label.units[position]) || isControl(label.units[position])
            if !isBreak, wordStart == nil { wordStart = position }
            guard isBreak, let start = wordStart else { continue }
            wordStart = nil
            var lower = start, upper = position
            while lower < upper, wordTrimUnits.contains(label.units[lower]), ellipsis(startingAt: lower, in: label.units[..<upper]) == nil { lower += 1 }
            while upper > lower, wordTrimUnits.contains(label.units[upper - 1]), !endsWithEllipsis(label.units[lower..<upper]) { upper -= 1 }
            guard lower < upper else { continue }
            let word = label.units[lower..<upper]
            if showsAddress(word) || shared.isShared(by: word) {
                words.append(label.written(lower..<upper))
            }
        }
        return words
    }

    /// Whether a word shows part of an address: it holds a configured mark, or an ellipsis and a `.` outside it. An
    /// email address does not, so an identity value stays.
    private func showsAddress(_ word: ArraySlice<UInt16>) -> Bool {
        if isEmailAddress(String(decoding: word, as: UTF16.self)) { return false }
        var hasEllipsis = false, hasDot = false
        var index = word.startIndex
        while index < word.endIndex {
            if let ellipsis = ellipsis(startingAt: index, in: word) {
                hasEllipsis = true
                index += ellipsis.count
                continue
            }
            if markUnits.contains(word[index]) { return true }
            hasDot = hasDot || word[index] == Self.dot
            index += 1
        }
        return hasEllipsis && hasDot
    }

    private func ellipsis(startingAt index: Int, in text: ArraySlice<UInt16>) -> [UInt16]? {
        ellipses.first { text[index...].starts(with: $0) }
    }

    private func endsWithEllipsis(_ text: ArraySlice<UInt16>) -> Bool {
        ellipses.contains { text.count >= $0.count && text.suffix($0.count).elementsEqual($0) }
    }

    /// Every run of `sharedRunMinimum` identifier characters holding a digit in a link's private parts, so a label
    /// word can be checked against all of them in time linear in the word.
    struct SharedRuns {
        private var windows = Set<[UInt16]>()
        private let length: Int
        private let identifierUnits: Set<UInt16>

        init(_ parts: [String], detector: PrivacyLinkDetector) {
            length = detector.link.sharedRunMinimum
            identifierUnits = detector.identifierUnits
            for part in parts { forEachWindow(Array(part.utf16)[...]) { windows.insert(Array($0)) } }
        }

        func isShared(by word: ArraySlice<UInt16>) -> Bool {
            var shared = false
            forEachWindow(word) { if !shared, windows.contains(Array($0)) { shared = true } }
            return shared
        }

        /// Calls `body` with each window of `length` identifier characters holding a digit, in one pass.
        private func forEachWindow(_ text: ArraySlice<UInt16>, _ body: (ArraySlice<UInt16>) -> Void) {
            var runStart = text.startIndex
            var lastDigit: Int?
            for index in text.startIndex..<text.endIndex {
                let unit = text[index]
                guard identifierUnits.contains(unit) else {
                    runStart = index + 1
                    continue
                }
                if PrivacyLinkDetector.isASCIIDigit(unit) { lastDigit = index }
                let start = index - length + 1
                if start >= runStart, let digit = lastDigit, digit >= start { body(text[start...index]) }
            }
        }
    }
}
