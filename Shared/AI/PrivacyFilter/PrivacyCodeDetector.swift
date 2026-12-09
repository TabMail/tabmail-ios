/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds one-time codes: a run of digits, or of upper-case letters and digits, near a code cue. Never a time, an
/// amount, a date or year, part of a longer number, or anything inside a link or an app structure.
struct PrivacyCodeDetector {
    let code: PrivacyFilterConfig.Code
    let pieceUnits: Set<UInt16>
    let digitUnits: Set<UInt16>
    let upperUnits: Set<UInt16>
    let splitUnits: Set<UInt16>
    let numberSeparatorUnits: Set<UInt16>
    let currencyUnits: Set<UInt16>
    /// Each structure prefix, ASCII lower case.
    let structurePrefixes: [[UInt16]]

    init(config: PrivacyFilterConfig) {
        code = config.detection.code
        pieceUnits = Set(code.pieceCharacters.utf16)
        digitUnits = Set(code.digits.utf16)
        upperUnits = Set(code.upperCaseLetters.utf16)
        splitUnits = Set(code.splitCharacters.utf16)
        numberSeparatorUnits = Set(code.numberSeparators.utf16)
        currencyUnits = Set(code.currencySymbols.utf16)
        structurePrefixes = code.structurePrefixes.map { Array(PrivacyURLParts.asciiLowercased($0.utf16).utf16) }
    }

    /// The codes in `units`, each with its span and evidence (the span through its nearest cue). `cues` are the code
    /// cues' ranges by start; nothing touching a `blocked` unit is a code.
    func find(in units: [UInt16], cues: [Range<Int>], blocked: [Bool]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        // Pieces: maximal runs of piece characters.
        var pieces: [Range<Int>] = []
        var index = 0
        while index < units.count {
            guard pieceUnits.contains(units[index]) else {
                index += 1
                continue
            }
            var end = index
            while end < units.count, pieceUnits.contains(units[end]) { end += 1 }
            pieces.append(index..<end)
            index = end
        }
        // Chains: pieces joined by exactly one split character, each holding a digit. A chain of three or more is a
        // longer number (a card, a date) and holds no code.
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        let longestCue = cues.map(\.count).max() ?? 0
        var first = 0
        while first < pieces.count {
            var last = first
            while last + 1 < pieces.count, joins(pieces[last], pieces[last + 1], in: units) { last += 1 }
            if last - first < 2, let match = candidate(Array(pieces[first...last]), in: units, cues: cues, longestCue: longestCue, blocked: blocked) {
                found.append(match)
            }
            first = last + 1
        }
        return found
    }

    /// The view ranges of the app structures' values (`unique_id: 14`, `tabmail://...`): what follows a prefix, after
    /// any separator and spaces, up to `isEnd`.
    func structureRanges(in units: [UInt16], isEnd: (UInt16) -> Bool) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var index = 0
        let colon = UInt16(UInt8(ascii: ":")), space = UInt16(UInt8(ascii: " "))
        while index < units.count {
            guard let prefix = structurePrefixes.first(where: { index + $0.count <= units.count
                && PrivacyURLParts.asciiLowercased(units[index..<(index + $0.count)]).utf16.elementsEqual($0) }) else {
                index += 1
                continue
            }
            var end = index + prefix.count
            while end < units.count, units[end] == colon || units[end] == space { end += 1 }
            while end < units.count, !isEnd(units[end]) { end += 1 }
            ranges.append(index..<end)
            index = max(end, index + 1)
        }
        return ranges
    }

    private func holdsDigit(_ range: Range<Int>, in units: [UInt16]) -> Bool {
        units[range].contains { digitUnits.contains($0) }
    }

    private func joins(_ left: Range<Int>, _ right: Range<Int>, in units: [UInt16]) -> Bool {
        right.lowerBound == left.upperBound + 1 && splitUnits.contains(units[left.upperBound])
            && holdsDigit(left, in: units) && holdsDigit(right, in: units)
    }

    private func candidate(_ chain: [Range<Int>], in units: [UInt16], cues: [Range<Int>], longestCue: Int, blocked: [Bool]) -> (span: Range<Int>, evidence: Range<Int>)? {
        let span = chain[0].lowerBound..<chain[chain.count - 1].upperBound
        let characters = chain.flatMap { units[$0] }
        let isDigits = characters.allSatisfy { digitUnits.contains($0) }
        let isMixed = characters.allSatisfy { digitUnits.contains($0) || upperUnits.contains($0) } && characters.contains { digitUnits.contains($0) }
        guard (isDigits && (code.digitsMinimum...code.digitsMaximum).contains(characters.count))
                || (isMixed && (code.mixedMinimum...code.mixedMaximum).contains(characters.count)) else { return nil }
        // Part of a number: a time, an amount, a date, a version.
        if span.lowerBound >= 2, numberSeparatorUnits.contains(units[span.lowerBound - 1]), digitUnits.contains(units[span.lowerBound - 2]) { return nil }
        if span.upperBound + 1 < units.count, numberSeparatorUnits.contains(units[span.upperBound]), digitUnits.contains(units[span.upperBound + 1]) { return nil }
        if span.lowerBound >= 1, currencyUnits.contains(units[span.lowerBound - 1]) { return nil }
        if span.upperBound < units.count, currencyUnits.contains(units[span.upperBound]) { return nil }
        if chain.count == 1, isDigits, characters.count == 4,
           let year = Int(String(decoding: characters, as: UTF16.self)), (code.years[0]...code.years[1]).contains(year) { return nil }
        if blocked[span].contains(true) { return nil }
        guard let cue = nearestCue(to: span, in: cues, longestCue: longestCue) else { return nil }
        return (span, min(span.lowerBound, cue.lowerBound)..<max(span.upperBound, cue.upperBound))
    }

    /// The cue nearest `span` within the window on either side (an earlier one on a tie), or nil.
    private func nearestCue(to span: Range<Int>, in cues: [Range<Int>], longestCue: Int) -> Range<Int>? {
        // Cues start in order; one that can reach the span starts at most a window past its end.
        var low = 0, high = cues.count
        let limit = span.upperBound + code.cueWindow
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].lowerBound <= limit { low = middle + 1 } else { high = middle }
        }
        var best: (cue: Range<Int>, distance: Int)?
        var index = low - 1
        while index >= 0 {
            let cue = cues[index]
            // A cue that reaches the span ends at most a window before it, so one starting further back than that and
            // the longest cue's length reaches nothing, nor does any before it.
            if cue.lowerBound < span.lowerBound - code.cueWindow - longestCue { break }
            let distance = cue.upperBound <= span.lowerBound ? span.lowerBound - cue.upperBound
                : cue.lowerBound >= span.upperBound ? cue.lowerBound - span.upperBound : 0
            if distance <= code.cueWindow, distance <= (best?.distance ?? distance) { best = (cue, distance) }
            index -= 1
        }
        return best?.cue
    }
}
