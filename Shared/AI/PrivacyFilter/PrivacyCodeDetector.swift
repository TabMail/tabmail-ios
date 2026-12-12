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
    let hyphen = UInt16(UInt8(ascii: "-"))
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
        // Chains: pieces joined by exactly one split character (see `joins`). A chain of three or more is a longer
        // number (a card, a date) and holds no code; a pair that fails together is tried piece by piece.
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        let longestCue = cues.map(\.count).max() ?? 0
        // Which units are in a cue; each unit is marked once, so overlapping cues stay linear.
        var inCue = [Bool](repeating: false, count: units.count + 1)
        var reach = 0
        for cue in cues where cue.upperBound > reach {
            for index in max(cue.lowerBound, reach)..<cue.upperBound { inCue[index] = true }
            reach = cue.upperBound
        }
        var first = 0
        while first < pieces.count {
            var last = first
            while last + 1 < pieces.count, joins(pieces[last], pieces[last + 1], in: units, cues: inCue) { last += 1 }
            if last - first < 2 {
                let chain = Array(pieces[first...last])
                if let match = candidate(chain, in: units, cues: cues, longestCue: longestCue, blocked: blocked) {
                    found.append(match)
                } else if chain.count == 2 {
                    // A pair that is no code together may be a code beside another piece (`482193 X1Y2`), so each is
                    // tried alone; this also hides a number beside one (`12345 67890` near a cue), the safer error.
                    for piece in chain {
                        if let match = candidate([piece], in: units, cues: cues, longestCue: longestCue, blocked: blocked) { found.append(match) }
                    }
                }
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
            // Compared unit by unit, ASCII letters folded, so no position allocates.
            guard let prefix = structurePrefixes.first(where: { index + $0.count <= units.count
                && zip(units[index..<(index + $0.count)], $0).allSatisfy { unit, wanted in ((0x41...0x5A).contains(unit) ? unit + 0x20 : unit) == wanted } }) else {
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

    /// A run of exactly four digits in `piece` that is a year in the configured range.
    private func holdsYear(_ piece: Range<Int>, in units: [UInt16]) -> Bool {
        var index = piece.lowerBound
        while index < piece.upperBound {
            guard digitUnits.contains(units[index]) else {
                index += 1
                continue
            }
            var end = index
            while end < piece.upperBound, digitUnits.contains(units[end]) { end += 1 }
            if end - index == 4, let year = Int(String(decoding: units[index..<end], as: UTF16.self)), (code.years[0]...code.years[1]).contains(year) { return true }
            index = end
        }
        return false
    }

    private func holdsDigit(_ range: Range<Int>, in units: [UInt16]) -> Bool {
        units[range].contains { digitUnits.contains($0) }
    }

    /// Two pieces with one split character between them, neither in a cue and each only upper-case letters and
    /// digits, join when both hold a digit (`4821 9302`; across a hyphen, a digits-only piece needs
    /// `hyphenDigitsMinimum` digits), or, across a hyphen, when a digits-only piece is a code's length (`KXR-T4P`,
    /// `ABCD-1234`; not `PIN-1234`'s cue or `AES-256`). A word, any piece with another character (`x1`, `ref`), never
    /// joins a code, so the code beside it is still found alone (`482193 ab12`, `ref-482193`). A space never joins a
    /// word to a code (`PIN 1234`, `CODE IS 123456`).
    private func joins(_ left: Range<Int>, _ right: Range<Int>, in units: [UInt16], cues inCue: [Bool]) -> Bool {
        guard right.lowerBound == left.upperBound + 1, splitUnits.contains(units[left.upperBound]),
              // A cue never joins a code (`2FA 482193`, `PIN-1234`).
              ![left, right].contains(where: { piece in piece.contains { inCue[$0] } }),
              // Only a code's own characters join; a word stays out.
              [left, right].allSatisfy({ piece in units[piece].allSatisfy { digitUnits.contains($0) || upperUnits.contains($0) } })
        else { return false }
        let isHyphen = units[left.upperBound] == hyphen
        if holdsDigit(left, in: units), holdsDigit(right, in: units) {
            // Two short numbers across a hyphen are a range or a date part (`10-15 minutes`, `12-09`).
            let isShortNumber = { (piece: Range<Int>) in piece.count < code.hyphenDigitsMinimum && units[piece].allSatisfy { digitUnits.contains($0) } }
            return !(isHyphen && (isShortNumber(left) || isShortNumber(right)))
        }
        guard isHyphen else { return false }
        // Letters and a short number across a hyphen name a standard or a variant (`AES-256`, `COVID-19`).
        let numbers = [left, right].filter { piece in units[piece].allSatisfy { digitUnits.contains($0) } }
        return numbers.allSatisfy { $0.count >= code.digitsMinimum }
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
        // A year anywhere in it: a lone year, a quarter or month with its year (`Q4 2024`, `2024-12`), `FY2024`.
        if chain.contains(where: { holdsYear($0, in: units) }) { return nil }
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
