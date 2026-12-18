/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds credentials by their shape, with no label: keys known by their prefix, JSON web tokens, private key
/// blocks and the password in a connection string; and recovery or backup codes after their cue. A rule looks further
/// only where its first character is, and every run it measures is reused or not read again, so the whole text costs
/// time in proportion to its length whatever it holds (a hostile page read to the cap included).
struct PrivacyCredentialDetector {
    let credential: PrivacyFilterConfig.Credential
    let recovery: PrivacyFilterConfig.Recovery
    let recoveryCues: PrivacyCues
    let wordUnits: Set<UInt16>
    /// A credential is a password-kind value, so it ends as a labelled password does.
    let trailingUnits: Set<UInt16>
    let digitUnits: Set<UInt16>
    let years: ClosedRange<Int>
    let whitespaceRanges: [[UInt32]]
    let lineBreakUnits: Set<UInt16>

    private struct Prefix {
        let units: [UInt16]
        let entry: Int
    }
    private let prefixes: [Prefix]
    /// The prefixes that can start with each unit (both cases of an ASCII letter for an `ignoreCase` entry).
    private let prefixesByFirst: [UInt16: [Int]]
    /// Each entry's body set, and the index of its run table (entries with the same set share one).
    private let bodySets: [Set<UInt16>]
    private let bodyTable: [Int]

    init(config: PrivacyFilterConfig) {
        credential = config.detection.credential
        recovery = config.detection.recovery
        recoveryCues = PrivacyCues(recovery.cues)
        wordUnits = Set(credential.wordCharacters.utf16)
        trailingUnits = Set(config.detection.password.trailingPunctuation.utf16)
        digitUnits = Set(config.detection.code.digits.utf16)
        years = config.detection.code.years[0]...config.detection.code.years[1]
        whitespaceRanges = config.detection.whitespaceRanges
        lineBreakUnits = Set(config.detection.lineBreaks.utf16)
        let prefixed = config.detection.credential.prefixed
        prefixes = prefixed.indices.flatMap { entry in
            prefixed[entry].prefixes.map { Prefix(units: Array($0.utf16), entry: entry) }
        }
        var byFirst: [UInt16: [Int]] = [:]
        for (index, prefix) in prefixes.enumerated() {
            let first = prefix.units[0]
            var firsts: Set<UInt16> = [first]
            if prefixed[prefix.entry].ignoreCase {
                if (0x41...0x5A).contains(first) { firsts.insert(first + 0x20) }
                if (0x61...0x7A).contains(first) { firsts.insert(first - 0x20) }
            }
            for unit in firsts { byFirst[unit, default: []].append(index) }
        }
        prefixesByFirst = byFirst
        var sets: [Set<UInt16>] = [], table: [Int] = []
        for entry in prefixed {
            let set = Set(entry.body.utf16)
            if let index = sets.firstIndex(of: set) {
                table.append(index)
            } else {
                sets.append(set)
                table.append(sets.count - 1)
            }
        }
        bodySets = sets
        bodyTable = table
    }

    /// The credentials in `units`, each with its span (what is hidden) and evidence (the whole shape). Nothing
    /// touching a `blocked` unit is taken.
    func credentials(in units: [UInt16], blocked: [Bool]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let blockedBefore = Self.prefixCounts(blocked)
        let isFree = { (range: Range<Int>) in blockedBefore[range.upperBound] == blockedBefore[range.lowerBound] }
        let found = prefixed(in: units) + jsonWebTokens(in: units) + privateKeys(in: units) + addressPasswords(in: units)
        return found.filter { !$0.span.isEmpty && isFree($0.evidence) }
    }

    /// The recovery and backup codes in `units` (scalars in `text`): each with its span and evidence (cue through
    /// code).
    func recoveryCodes(in units: [UInt16], text: PrivacyScalarText, blocked: [Bool]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let cues = recoveryCues.matches(in: text).map(\.range)
        guard !cues.isEmpty else { return [] }
        let characters = Set(recovery.characters.utf16), joiner = Array(recovery.joiner.utf16)[0]
        let blockedBefore = Self.prefixCounts(blocked)
        // The cue each offset follows within the window: the latest one (cues come by start, so a later one
        // overwrites). Each cue marks at most a window of offsets.
        var cueAt = [Int?](repeating: nil, count: units.count + 1)
        for (index, cue) in cues.enumerated() {
            for offset in cue.upperBound..<min(units.count, cue.upperBound + recovery.window) { cueAt[offset] = index }
        }
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        var index = 0
        while index < units.count {
            guard characters.contains(units[index]) else {
                index += 1
                continue
            }
            // A token: runs of characters joined by single joiners.
            let start = index
            var end = index, count = 0
            while end < units.count {
                if characters.contains(units[end]) {
                    count += 1
                    end += 1
                } else if units[end] == joiner, end + 1 < units.count, characters.contains(units[end + 1]) {
                    end += 1
                } else {
                    break
                }
            }
            index = end
            guard let cue = cueAt[start], (recovery.minimum...recovery.maximum).contains(count),
                  units[start..<end].contains(where: digitUnits.contains), !holdsYear(start..<end, in: units),
                  blockedBefore[end] == blockedBefore[start] else { continue }
            found.append((start..<end, cues[cue].lowerBound..<end))
        }
        return found
    }

    // MARK: - Shapes

    private func prefixed(in units: [UInt16]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let count = units.count
        // The last run measured in each body set, [start, end): a body starting inside it ends where it ends, and one
        // starting before it is scanned only up to its start.
        var memoStart = [Int](repeating: -1, count: bodySets.count), memoEnd = memoStart
        func runEnd(from start: Int, table: Int) -> Int {
            if memoStart[table] <= start, start <= memoEnd[table] { return memoEnd[table] }
            var end = start
            while end < count, bodySets[table].contains(units[end]) {
                if end == memoStart[table] {
                    end = memoEnd[table]
                    break
                }
                end += 1
            }
            memoStart[table] = start
            memoEnd[table] = end
            return end
        }
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        for index in 0..<count {
            guard let candidates = prefixesByFirst[units[index]] else { continue }
            for candidate in candidates {
                let prefix = prefixes[candidate]
                guard index + prefix.units.count <= count else { continue }
                let entry = credential.prefixed[prefix.entry]
                guard Self.matches(units, at: index, prefix.units, ignoringCase: entry.ignoreCase) else { continue }
                if entry.wordEdge, index > 0, wordUnits.contains(units[index - 1]) { continue }
                var bodyStart = index + prefix.units.count
                if entry.spaces {
                    let afterPrefix = bodyStart
                    while bodyStart < count, isSpace(units[bodyStart]) { bodyStart += 1 }
                    if bodyStart == afterPrefix { continue }
                }
                guard bodyStart < count else { continue }
                // A body never takes the punctuation that ends its sentence (`Bearer <token>.`).
                var run = runEnd(from: bodyStart, table: bodyTable[prefix.entry]) - bodyStart
                while run > 0, trailingUnits.contains(units[bodyStart + run - 1]) { run -= 1 }
                guard run >= entry.minimum else { continue }
                let bodyEnd = bodyStart + (entry.exact ? entry.minimum : run)
                found.append(((entry.keepPrefix ? bodyStart : index)..<bodyEnd, index..<bodyEnd))
            }
        }
        return found
    }

    private func jsonWebTokens(in units: [UInt16]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let token = credential.jsonWebToken
        let start = Array(token.start.utf16), part = Set(token.part.utf16), dot = UInt16(UInt8(ascii: "."))
        let partEnds = Self.nextOffsets(units.count) { !part.contains(units[$0]) }
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        for index in units.indices where Self.matches(units, at: index, start, ignoringCase: false) {
            if index > 0, part.contains(units[index - 1]) { continue }
            let first = partEnds[index]
            guard first < units.count, units[first] == dot, Self.matches(units, at: first + 1, start, ignoringCase: false) else { continue }
            var end = partEnds[first + 1]
            if end + 1 < units.count, units[end] == dot, part.contains(units[end + 1]) { end = partEnds[end + 1] }
            found.append((index..<end, index..<end))
        }
        return found
    }

    private func privateKeys(in units: [UInt16]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let key = credential.privateKey
        let begin = Array(key.begin.utf16), endMark = Array(key.end.utf16)
        // The end of each header or end line naming the label, by where it starts.
        let headers = lines(in: units, starting: begin), ends = lines(in: units, starting: endMark)
        let body = Set(key.body.utf16)
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        var endIndex = 0
        for header in headers {
            while endIndex < ends.count, ends[endIndex].lowerBound < header.upperBound { endIndex += 1 }
            if endIndex < ends.count {
                let span = header.lowerBound..<ends[endIndex].upperBound
                found.append((span, span))
                continue
            }
            // A key cut off: the base64 lines after its header.
            var end = header.upperBound, last = header.upperBound
            while end < units.count, body.contains(units[end]) || isWhitespace(units[end]) {
                if body.contains(units[end]) { last = end + 1 }
                end += 1
            }
            let span = header.lowerBound..<last
            found.append((span, span))
        }
        return found
    }

    /// The `mark` + words + label + close lines of the private key rule, as ranges, left to right.
    private func lines(in units: [UInt16], starting mark: [UInt16]) -> [Range<Int>] {
        let key = credential.privateKey
        let label = Array(key.label.utf16), close = Array(key.close.utf16), words = Set(key.words.utf16)
        var found: [Range<Int>] = []
        var index = 0
        while index < units.count {
            guard Self.matches(units, at: index, mark, ignoringCase: false) else {
                index += 1
                continue
            }
            let wordsStart = index + mark.count
            var wordsEnd = wordsStart
            while wordsEnd < units.count, wordsEnd - wordsStart < key.wordsMaximum, words.contains(units[wordsEnd]) { wordsEnd += 1 }
            if wordsEnd - wordsStart >= label.count, Array(units[(wordsEnd - label.count)..<wordsEnd]) == label,
               Self.matches(units, at: wordsEnd, close, ignoringCase: false) {
                found.append(index..<(wordsEnd + close.count))
                index = wordsEnd + close.count
            } else {
                index += 1
            }
        }
        return found
    }

    private func addressPasswords(in units: [UInt16]) -> [(span: Range<Int>, evidence: Range<Int>)] {
        let address = credential.addressPassword
        let start = Array(address.start.utf16), scheme = Set(address.schemeCharacters.utf16), stops = Set(address.stops.utf16)
        let userEnd = Array(address.userEnd.utf16)[0], passwordEnd = Array(address.passwordEnd.utf16)[0]
        let count = units.count
        let ends = { (unit: UInt16) in isWhitespace(unit) || stops.contains(unit) }
        // The last address run measured after a user, [start, end), and its last `@`. A user ends before the next
        // `://`, so each user is scanned once, and a later address's password starts at or after the last run's start.
        var run = (start: -1, end: -1, lastAt: -1)
        var found: [(span: Range<Int>, evidence: Range<Int>)] = []
        for index in units.indices where index > 0 && units[index] == start[0] && scheme.contains(units[index - 1])
            && Self.matches(units, at: index, start, ignoringCase: false) {
            var user = index + start.count
            while user < count, !ends(units[user]), units[user] != userEnd, units[user] != passwordEnd { user += 1 }
            guard user < count, units[user] == userEnd else { continue }
            if !(run.start <= user + 1 && user + 1 <= run.end) {
                var end = user + 1, lastAt = -1
                while end < count, !ends(units[end]) {
                    if units[end] == passwordEnd { lastAt = end }
                    end += 1
                }
                run = (user + 1, end, lastAt)
            }
            let at = run.lastAt
            guard at > user + 1 else { continue }
            var schemeStart = index
            while schemeStart > 0, scheme.contains(units[schemeStart - 1]) { schemeStart -= 1 }
            found.append(((user + 1)..<at, schemeStart..<(at + 1)))
        }
        return found
    }

    // MARK: - Helpers

    private func holdsYear(_ range: Range<Int>, in units: [UInt16]) -> Bool {
        var index = range.lowerBound
        while index < range.upperBound {
            guard digitUnits.contains(units[index]) else {
                index += 1
                continue
            }
            var end = index
            while end < range.upperBound, digitUnits.contains(units[end]) { end += 1 }
            if end - index == 4, let year = Int(String(decoding: units[index..<end], as: UTF16.self)), years.contains(year) { return true }
            index = end
        }
        return false
    }

    private func isWhitespace(_ unit: UInt16) -> Bool { PrivacyScalarRanges.contains(whitespaceRanges, UInt32(unit)) }
    /// Whitespace that does not end a line.
    private func isSpace(_ unit: UInt16) -> Bool { !lineBreakUnits.contains(unit) && isWhitespace(unit) }

    /// next[i]: the first offset at or after i where `stops` holds, else `count`.
    private static func nextOffsets(_ count: Int, _ stops: (Int) -> Bool) -> [Int] {
        var next = [Int](repeating: count, count: count + 1)
        for index in stride(from: count - 1, through: 0, by: -1) { next[index] = stops(index) ? index : next[index + 1] }
        return next
    }

    private static func prefixCounts(_ flags: [Bool]) -> [Int] {
        var counts = [0]
        for flag in flags { counts.append(counts[counts.count - 1] + (flag ? 1 : 0)) }
        return counts
    }

    /// Whether `pattern` is at `index`, ASCII letters folded when `ignoringCase`.
    private static func matches(_ units: [UInt16], at index: Int, _ pattern: [UInt16], ignoringCase: Bool) -> Bool {
        guard index >= 0, index + pattern.count <= units.count else { return false }
        for (offset, wanted) in pattern.enumerated() {
            let unit = units[index + offset]
            if unit == wanted { continue }
            guard ignoringCase else { return false }
            let fold = { (value: UInt16) in (0x41...0x5A).contains(value) ? value + 0x20 : value }
            if fold(unit) != fold(wanted) { return false }
        }
        return true
    }
}
