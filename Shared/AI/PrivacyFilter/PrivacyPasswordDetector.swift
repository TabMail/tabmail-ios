/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds passwords and other credentials given after a label (`Password: Xk7mQ2pL9`), hiding the value and keeping
/// the label. A value is taken only when it passes the guard (long enough with a digit near its start, or a long
/// mixed-case run of letters), so an ordinary word after a label (`Password: required`) stays.
struct PrivacyPasswordDetector {
    let password: PrivacyFilterConfig.Password
    let labels: PrivacyCues
    let separatorWords: PrivacyCues
    let separatorOnly: Set<Int>
    let separatorUnits: Set<UInt16>
    let borderUnits: Set<UInt16>
    let trailingUnits: Set<UInt16>
    let quotes: [UInt16: UInt16]
    let brackets: [(open: UInt16, close: UInt16)]
    let lineBreakUnits: Set<UInt16>
    /// What a number-shaped value (a time, an amount, a date) is made of, and what makes it one besides its digits.
    let digitUnits: Set<UInt16>
    let numberMarkUnits: Set<UInt16>
    /// The letters of the letters-only rule.
    let upperUnits: Set<UInt16>
    let lowerUnits: Set<UInt16>
    /// What closes a bracketed label (`【パスワード】`).
    let closingBracketUnits: Set<UInt16>
    let valueRanges: [[UInt32]]
    let whitespaceRanges: [[UInt32]]
    let controlRanges: [[UInt32]]

    init(config: PrivacyFilterConfig) {
        let password = config.detection.password
        self.password = password
        labels = PrivacyCues(password.labels)
        separatorWords = PrivacyCues(password.separatorWords)
        let only = Set(password.separatorOnlyLabels.map(PrivacyCues.folded))
        separatorOnly = Set(password.labels.indices.filter { only.contains(PrivacyCues.folded(password.labels[$0])) })
        separatorUnits = Set(password.separators.utf16)
        borderUnits = Set(password.cellBorders.utf16)
        trailingUnits = Set(password.trailingPunctuation.utf16)
        var quotes: [UInt16: UInt16] = [:]
        for pair in password.quotePairs {
            let units = Array(pair.utf16)
            quotes[units[0]] = units[1]
        }
        self.quotes = quotes
        brackets = password.bracketPairs.map { pair in
            let units = Array(pair.utf16)
            return (units[0], units[1])
        }
        lineBreakUnits = Set(config.detection.lineBreaks.utf16)
        let code = config.detection.code
        digitUnits = Set(code.digits.utf16)
        upperUnits = Set(code.upperCaseLetters.utf16)
        lowerUnits = Set(code.lowerCaseLetters.utf16)
        closingBracketUnits = Set(password.bracketPairs.map { Array($0.utf16)[1] })
        valueRanges = password.valueRanges
        numberMarkUnits = Set((code.numberSeparators + code.currencySymbols + code.splitCharacters).utf16)
        whitespaceRanges = config.detection.whitespaceRanges
        controlRanges = config.detection.candidateEndRanges
    }

    /// The passwords in `units` (scalars in `text`), each with its span (the value) and evidence (label through
    /// value). A label inside one of `codeCues` is not a label; nothing touching a `blocked` unit is a value.
    func find(in units: [UInt16], text: PrivacyScalarText, codeCues: [Range<Int>], blocked: [Bool]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        // Most text holds no label: nothing else is read.
        let labelMatches = labels.matches(in: text)
        guard !labelMatches.isEmpty else { return [] }
        let lines = Lines(units: units, isBreak: { lineBreakUnits.contains($0) }, isClean: { isSpace($0) || borderUnits.contains($0) },
                          isRunEnd: { !PrivacyScalarRanges.contains(valueRanges, UInt32($0)) || isWhitespace($0) || isControl($0) },
                          isBorder: { borderUnits.contains($0) }, isDigit: { digitUnits.contains($0) }, isControl: { isControl($0) },
                          blocked: blocked, brackets: brackets, quotes: quotes)
        var wordEnd: [Int: Int] = [:]
        for match in separatorWords.matches(in: text) { wordEnd[match.range.lowerBound] = max(wordEnd[match.range.lowerBound] ?? 0, match.range.upperBound) }
        // Code cues by start; a label inside a longer one is part of it (`one-time password`), while a label that
        // is a whole cue itself (`passcode`) stays a label.
        var cueEnd = [Int](repeating: -1, count: units.count + 1)
        for cue in codeCues { cueEnd[cue.lowerBound] = max(cueEnd[cue.lowerBound], cue.upperBound) }
        // reachBefore[i]: the furthest end of a cue starting before i.
        var reachBefore = [Int](repeating: -1, count: units.count + 1)
        var reach = -1
        for index in 0...units.count {
            reachBefore[index] = reach
            reach = max(reach, cueEnd[index])
        }

        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        for match in labelMatches {
            let label = match.range
            // Inside a longer cue starting earlier. A cue starting with a label (`mot de passe à usage unique`) needs no
            // check: no configured one continues with a separator, a separator word or a line end, and its next word
            // is no row value, so its label finds no value.
            if reachBefore[label.lowerBound] >= label.upperBound { continue }
            let onlySeparator = separatorOnly.contains(match.word)
            guard let value = afterSeparator(label, onlySeparator: onlySeparator, in: units, lines: lines, wordEnd: wordEnd)
                    ?? (onlySeparator ? nil : inRow(label, in: units, lines: lines)) else { continue }
            if lines.isBlocked(value) { continue }
            found.append((value, label.lowerBound..<value.upperBound))
        }
        return found
    }

    // MARK: - Value forms

    /// The value after a separator character, a separator word (with or without a separator character after it,
    /// `is:`) or the end of the label's line: on the same line, or alone on the next line. A separator-only label
    /// takes only a separator character directly after it.
    private func afterSeparator(_ label: Range<Int>, onlySeparator: Bool, in units: [UInt16], lines: Lines, wordEnd: [Int: Int]) -> Range<Int>? {
        var index = onlySeparator ? label.upperBound : skipSpaces(from: label.upperBound, in: units)
        if !onlySeparator, label.upperBound < units.count, closingBracketUnits.contains(units[label.upperBound]) {
            // A bracketed label (`【パスワード】 X`, `[Password] X`), with or without a separator after it.
            index = skipSpaces(from: label.upperBound + 1, in: units)
            if index < units.count, separatorUnits.contains(units[index]) { index += 1 }
        } else if index < units.count, separatorUnits.contains(units[index]) {
            index += 1
        } else if !onlySeparator, let end = wordEnd[index] {
            // The word's own boundary keeps it apart from the label (`passwordis` holds no word).
            index = skipSpaces(from: end, in: units)
            if index < units.count, separatorUnits.contains(units[index]) { index += 1 }
        } else if !onlySeparator, index < units.count, lineBreakUnits.contains(units[index]) {
            // The label ends its line; the value may be alone on the next one.
        } else {
            return nil
        }
        index = skipSpaces(from: index, in: units)
        if index < units.count, !lineBreakUnits.contains(units[index]) {
            return guarded(value(at: index, in: units, lines: lines, labelLine: lines.start(of: label.lowerBound)..<label.lowerBound), in: units, lines: lines)
        }
        // The value alone on the next line.
        guard index < units.count else { return nil }
        let next = lines.end(of: index) + lines.breakLength(at: lines.end(of: index))
        guard next < units.count else { return nil }
        // Past up to the configured number of blank lines.
        var start = skipSpaces(from: next, in: units)
        var blankLines = 0
        while start < units.count, lineBreakUnits.contains(units[start]), blankLines < password.blankLinesBeforeValue {
            blankLines += 1
            start = skipSpaces(from: start + lines.breakLength(at: start), in: units)
        }
        guard start < units.count, !lineBreakUnits.contains(units[start]), let value = value(at: start, in: units, lines: lines, labelLine: nil) else { return nil }
        // Alone on its line, judged from the run's own end, so a value past the cap or before its sentence's period
        // is hidden up to the cap rather than dropped.
        let closing = closingLength(value, in: units)
        let after = closing > 0 ? value.upperBound + closing : min(lines.runEnd(from: start), lines.end(of: start))
        guard skipSpaces(from: after, in: units) == lines.end(of: start) else { return nil }
        return guarded(value, in: units, lines: lines)
    }

    /// The value of a row: a line holding only cell borders and spaces, the label (with an optional separator
    /// character), and one value.
    private func inRow(_ label: Range<Int>, in units: [UInt16], lines: Lines) -> Range<Int>? {
        let lineEnd = lines.end(of: label.lowerBound)
        guard lines.isCleanBefore(label.lowerBound) else { return nil }
        var index = label.upperBound
        if index < lineEnd, separatorUnits.contains(units[index]) { index += 1 }
        let gapStart = index
        while index < lineEnd, isSpace(units[index]) || borderUnits.contains(units[index]) { index += 1 }
        // The value is one run, up to a space or a cell border, hidden up to the cap; only borders and spaces after
        // the whole run.
        let end = min(lineEnd, lines.runEnd(from: index), lines.borderEnd(from: index))
        guard index > gapStart, end > index, lines.isCleanAfter(end) else { return nil }
        return guarded(index..<min(end, index + password.maximumLength), in: units, lines: lines)
    }

    // MARK: - The value

    /// The value starting at `start`: the text inside matching quotes on the line with no control character, or the
    /// run up to whitespace (at
    /// most the configured length) less its sentence's ending punctuation and a closing bracket opened in
    /// `labelLine`. Nil when empty.
    private func value(at start: Int, in units: [UInt16], lines: Lines, labelLine: Range<Int>?) -> Range<Int>? {
        let lineEnd = lines.end(of: start)
        // A quoted value: its closing quote on the line, within the cap, with no control character before it.
        if let end = lines.quoteClose(after: start), end < lineEnd, end - start - 1 <= password.maximumLength, lines.controlEnd(from: start + 1) >= end {
            // The inside, less the spaces some languages write inside quotes (`« X »`).
            var inner = start + 1, innerEnd = end
            while inner < innerEnd, isSpace(units[inner]) { inner += 1 }
            while innerEnd > inner, isSpace(units[innerEnd - 1]) { innerEnd -= 1 }
            if innerEnd > inner { return inner..<innerEnd }
        }
        let end = min(lineEnd, start + password.maximumLength, lines.runEnd(from: start))
        guard end - start < password.maximumLength else { return start..<end }
        var trimmed = end
        while trimmed > start {
            let last = units[trimmed - 1]
            if trailingUnits.contains(last) {
                trimmed -= 1
            } else if let labelLine, let pair = brackets.firstIndex(where: { $0.close == last }),
                      lines.balance(of: pair, in: start..<trimmed) < 0, lines.balance(of: pair, in: labelLine) > 0 {
                trimmed -= 1
            } else {
                break
            }
        }
        return trimmed > start ? start..<trimmed : nil
    }

    /// The value when it passes the guard and is not a number (a time, an amount, a date), else nil.
    private func guarded(_ value: Range<Int>?, in units: [UInt16], lines: Lines) -> Range<Int>? {
        guard let value else { return nil }
        let characters = units[value]
        if characters.allSatisfy({ digitUnits.contains($0) || numberMarkUnits.contains($0) }), characters.contains(where: { numberMarkUnits.contains($0) }) { return nil }
        if characters.count >= password.minimumLength, lines.holdsDigit(value.lowerBound..<min(value.upperBound, value.lowerBound + password.digitWithin)) { return value }
        // A generated mixed-case letters-only value.
        let afterFirst = characters.dropFirst()
        if characters.count >= password.lettersOnlyMinimum, characters.allSatisfy({ upperUnits.contains($0) || lowerUnits.contains($0) }),
           characters.contains(where: lowerUnits.contains), afterFirst.contains(where: upperUnits.contains) { return value }
        return nil
    }

    // MARK: - Helpers

    /// The length of what closes a quoted value after it (spaces and the closing quote), else 0.
    private func closingLength(_ value: Range<Int>, in units: [UInt16]) -> Int {
        var open = value.lowerBound, close = value.upperBound
        while open > 0, isSpace(units[open - 1]) { open -= 1 }
        while close < units.count, isSpace(units[close]) { close += 1 }
        return open > 0 && close < units.count && quotes[units[open - 1]] == units[close] ? close + 1 - value.upperBound : 0
    }

    private func isWhitespace(_ unit: UInt16) -> Bool { PrivacyScalarRanges.contains(whitespaceRanges, UInt32(unit)) }
    private func isControl(_ unit: UInt16) -> Bool { PrivacyScalarRanges.contains(controlRanges, UInt32(unit)) }

    /// Whitespace that does not end a line.
    private func isSpace(_ unit: UInt16) -> Bool { isWhitespace(unit) && !lineBreakUnits.contains(unit) }

    private func skipSpaces(from index: Int, in units: [UInt16]) -> Int {
        var index = index
        while index < units.count, isSpace(units[index]) { index += 1 }
        return index
    }

    /// What the rules read about a text, computed once so each label costs constant time beyond its value's checks:
    /// where each line starts and ends, whether the line is only spaces and cell borders before or after an offset,
    /// each bracket pair's running balance, where the next run end, cell border and digit are, and which units are
    /// blocked.
    struct Lines {
        private let startOf: [Int]
        private let endOf: [Int]
        private let units: [UInt16]
        /// cleanBefore[i]: the line holding i has only spaces and borders before i; cleanAfter[i]: from i to its end.
        private let cleanBefore: [Bool]
        private let cleanAfter: [Bool]
        /// balance[p][i]: opening minus closing brackets of pair p in the text before i.
        private let balance: [[Int]]
        /// The first offset at or after i of whitespace or a control character, of a cell border, and of a digit.
        private let runEnds: [Int]
        private let borderEnds: [Int]
        private let digits: [Int]
        /// blockedBefore[i]: how many units before i are blocked.
        private let blockedBefore: [Int]
        /// The first control character at or after i.
        private let controls: [Int]
        /// For each opening quote, the offset of the first matching closing quote after it.
        private let quoteCloses: [Int: Int]

        init(units: [UInt16], isBreak: (UInt16) -> Bool, isClean: (UInt16) -> Bool, isRunEnd: (UInt16) -> Bool,
             isBorder: (UInt16) -> Bool, isDigit: (UInt16) -> Bool, isControl: (UInt16) -> Bool, blocked: [Bool],
             brackets: [(open: UInt16, close: UInt16)], quotes: [UInt16: UInt16]) {
            let count = units.count
            func nextOffsets(_ matches: (UInt16) -> Bool) -> [Int] {
                var next = [Int](repeating: count, count: count + 1)
                for index in stride(from: count - 1, through: 0, by: -1) { next[index] = matches(units[index]) ? index : next[index + 1] }
                return next
            }
            runEnds = nextOffsets(isRunEnd)
            borderEnds = nextOffsets(isBorder)
            digits = nextOffsets(isDigit)
            controls = nextOffsets(isControl)
            // One backward pass: the nearest later closing quote of each kind, read at each opening quote.
            var nextClose: [UInt16: Int] = [:]
            var quoteCloses: [Int: Int] = [:]
            let closers = Set(quotes.values)
            for index in stride(from: count - 1, through: 0, by: -1) {
                if let close = quotes[units[index]], let end = nextClose[close] { quoteCloses[index] = end }
                if closers.contains(units[index]) { nextClose[units[index]] = index }
            }
            self.quoteCloses = quoteCloses
            var blockedBefore = [0]
            for flag in blocked { blockedBefore.append(blockedBefore[blockedBefore.count - 1] + (flag ? 1 : 0)) }
            self.blockedBefore = blockedBefore
            var startOf = [Int](repeating: 0, count: count + 1)
            var endOf = [Int](repeating: count, count: count + 1)
            var cleanBefore = [Bool](repeating: true, count: count + 1)
            var cleanAfter = [Bool](repeating: true, count: count + 1)
            var start = 0
            var clean = true
            for index in 0..<count {
                startOf[index] = start
                cleanBefore[index] = clean
                if isBreak(units[index]) {
                    start = index + 1
                    clean = true
                } else if !isClean(units[index]) {
                    clean = false
                }
            }
            startOf[count] = start
            cleanBefore[count] = clean
            var end = count
            clean = true
            for index in stride(from: count - 1, through: 0, by: -1) {
                if isBreak(units[index]) {
                    end = index
                    clean = true
                } else if !isClean(units[index]) {
                    clean = false
                }
                endOf[index] = end
                cleanAfter[index] = clean
            }
            self.balance = brackets.map { pair in
                var running = [0]
                for unit in units { running.append(running[running.count - 1] + (unit == pair.open ? 1 : unit == pair.close ? -1 : 0)) }
                return running
            }
            self.startOf = startOf
            self.endOf = endOf
            self.units = units
            self.cleanBefore = cleanBefore
            self.cleanAfter = cleanAfter
        }

        func isCleanBefore(_ index: Int) -> Bool { cleanBefore[index] }
        func runEnd(from index: Int) -> Int { runEnds[index] }
        func borderEnd(from index: Int) -> Int { borderEnds[index] }
        func holdsDigit(_ range: Range<Int>) -> Bool { digits[range.lowerBound] < range.upperBound }
        func controlEnd(from index: Int) -> Int { controls[index] }
        /// The closing quote after the opening one at `index`, or nil.
        func quoteClose(after index: Int) -> Int? { quoteCloses[index] }
        func isBlocked(_ range: Range<Int>) -> Bool { blockedBefore[range.upperBound] > blockedBefore[range.lowerBound] }
        func isCleanAfter(_ index: Int) -> Bool { cleanAfter[index] }
        /// Opening minus closing brackets of pair `pair` in `range`.
        func balance(of pair: Int, in range: Range<Int>) -> Int { balance[pair][range.upperBound] - balance[pair][range.lowerBound] }

        /// The start of the line holding `index`.
        func start(of index: Int) -> Int { startOf[index] }
        /// The end (the break, or the text's end) of the line holding `index`.
        func end(of index: Int) -> Int { endOf[index] }
        /// The length of the line break at `index`: 2 for CR LF, else 1, 0 at the end.
        func breakLength(at index: Int) -> Int {
            guard index < units.count else { return 0 }
            return units[index] == 0x0D && index + 1 < units.count && units[index + 1] == 0x0A ? 2 : 1
        }
    }
}
