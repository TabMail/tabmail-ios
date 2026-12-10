/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// The marks a producer adds to an excerpt it cuts where the detectors do not run (SQLite's `snippet()`: a mark
    /// before and after each matched term, an ellipsis where it cut). Each is one UTF-16 unit. The match marks are read
    /// to find the excerpt in its source and never sent; the ellipses are. `maximumMarks` is the most match marks the
    /// producer writes into one excerpt (SQLite: two per highlighted phrase, at most twice its token count); a reading
    /// that needs more is not one the producer wrote, so a long run of source brackets is never walked as marks.
    struct ExcerptMarks {
        let open: Unicode.Scalar
        let close: Unicode.Scalar
        let ellipsis: Unicode.Scalar
        let maximumMarks: Int
    }

    /// `excerpt`, cut by its producer from one of `sources` and decorated with `marks`, protected as if the source had
    /// been sent: aligned with the source, its start moved forward and its end back out of every range `safeCut` keeps
    /// whole (a value and its cue, a span the filter would replace, a Markdown link). Every place the excerpt aligns,
    /// in every source, counts when it agrees with the producer's ellipses: an excerpt with no leading ellipsis starts
    /// its source, one with no trailing ellipsis ends it. The result is source text with the producer's ellipses where it was cut and no match
    /// marks: a mark kept beside source text can make syntax the filter reads differently (a `]` before a `(` makes a
    /// Markdown link). `scanOnly` holds every other text of the request (the other excerpts' sources, the texts sent
    /// with it), so a value labelled there and cut here is protected. The result is filtered as
    /// `filter(texts: [cut.text], scanOnly: cut.scanOnly, context:)` on the same context with no other filter call in
    /// between; its scan-only texts hold the sources too, so a whole value whose cue lies outside the excerpt is
    /// replaced. Nil withholds the excerpt whole: a mark is not one UTF-16 unit, the excerpt holds no text, aligns
    /// nowhere (a reading needing more than `marks.maximumMarks` marks counts as none), reads differently at two
    /// places, or nothing of it lies outside the protected ranges. The context is read, never changed.
    func alignedExcerpt(_ excerpt: String, sources: [String], marks: ExcerptMarks, scanOnly: [String],
                        context: PrivacyFilterContext) throws -> Cut? {
        guard let open = Self.unit(marks.open), let close = Self.unit(marks.close),
              let ellipsis = Self.unit(marks.ellipsis) else { return nil }
        var core = Array(PrivacyTextDeletion.delete(from: excerpt, config: config.deletion).utf16)
        let leading = core.first == ellipsis
        if leading { core.removeFirst() }
        let trailing = core.last == ellipsis
        if trailing { core.removeLast() }
        let isMark = { (unit: UInt16) in unit == open || unit == close }
        guard let anchor = Self.longestRun(in: core, excluding: isMark) else { return nil }

        let prepared = prepare(texts: sources, scanOnly: scanOnly)
        // Every place the excerpt aligns: its source, where it starts there, and which of its units are marks.
        var places: [(source: Int, start: Int)] = []
        var markUnits: [Int]?
        var plainCount = 0
        for (index, sent) in prepared.sent.enumerated() {
            let units = Array(sent.utf16)
            for position in Self.occurrences(of: core[anchor], in: units) {
                guard let place = Self.align(core, anchor: anchor, at: position, in: units, isMark: isMark,
                                             maximumMarks: marks.maximumMarks),
                      leading || place.start == 0, trailing || place.end == units.count else { continue }
                // Two places that read the excerpt differently would protect different texts.
                if let markUnits, markUnits != place.marks { return nil }
                markUnits = place.marks
                plainCount = place.end - place.start
                places.append((index, place.start))
            }
        }
        guard let markUnits else { return nil }

        // The protected ranges of every place, in the excerpt's coordinates (its text without marks).
        let protected = try protectedRanges(prepared, context: context).map { $0.sorted { $0.lowerBound < $1.lowerBound } }
        let starts = protected.map { $0.map(\.lowerBound) }
        let reach = protected.map { ranges in ranges.reduce(into: [Int]()) { $0.append(max($0.last ?? Int.min, $1.upperBound)) } }
        var outside = Set<Range<Int>>()
        for (source, start) in places {
            let ranges = protected[source]
            let end = start + plainCount
            let first = Self.firstIndex(notBelow: start, in: starts[source])
            // Ranges that begin before the excerpt and reach into it cover its start up to the farthest end.
            if first > 0, reach[source][first - 1] > start { outside.insert(-1..<(reach[source][first - 1] - start)) }
            for range in ranges[first...] {
                guard range.lowerBound < end else { break }
                if !range.isEmpty { outside.insert((range.lowerBound - start)..<(range.upperBound - start)) }
            }
        }

        let markSet = Set(markUnits)
        let plain = core.indices.filter { !markSet.contains($0) }.map { core[$0] }
        let text = String(decoding: plain, as: UTF16.self)
        guard let kept = Self.inward(text, outside: Array(outside)) else { return nil }
        // An edge with no ellipsis is its source's edge, inside no range, so only an edge that had one moves.
        var units: [UInt16] = leading ? [ellipsis] : []
        units += plain[kept]
        if trailing { units.append(ellipsis) }
        return Cut(text: String(decoding: units, as: UTF16.self), scanOnly: scanOnly + sources)
    }

    /// The scalar as its one UTF-16 unit; nil outside the BMP.
    private static func unit(_ scalar: Unicode.Scalar) -> UInt16? {
        scalar.utf16.count == 1 ? scalar.utf16.first : nil
    }

    /// The longest run of `units` holding no mark; nil when there is no unit that is not a mark.
    private static func longestRun(in units: [UInt16], excluding isMark: (UInt16) -> Bool) -> Range<Int>? {
        var best: Range<Int>?
        var start = 0
        for index in 0...units.count where index == units.count || isMark(units[index]) {
            if index > start, index - start > best?.count ?? 0 { best = start..<index }
            start = index + 1
        }
        return best
    }

    /// The start of every occurrence of `pattern` (not empty) in `text`, overlapping ones included (Knuth-Morris-Pratt).
    private static func occurrences(of pattern: ArraySlice<UInt16>, in text: [UInt16]) -> [Int] {
        let pattern = Array(pattern)
        var failure = [Int](repeating: 0, count: pattern.count)
        var matched = 0
        for index in pattern.indices.dropFirst() {
            while matched > 0 && pattern[index] != pattern[matched] { matched = failure[matched - 1] }
            if pattern[index] == pattern[matched] { matched += 1 }
            failure[index] = matched
        }
        var starts: [Int] = []
        matched = 0
        for (index, unit) in text.enumerated() {
            while matched > 0 && unit != pattern[matched] { matched = failure[matched - 1] }
            if unit == pattern[matched] { matched += 1 }
            if matched == pattern.count {
                starts.append(index + 1 - matched)
                matched = failure[matched - 1]
            }
        }
        return starts
    }

    /// The excerpt `core` read as `source` from where its `anchor` run lies at `position`, every mark unit either the
    /// source's own or an inserted mark: the source range it covers and the units taken as marks, ascending. Greedy (a
    /// unit equal to the source's is the source's): if any reading exists, so does one where each such unit is the
    /// source's, by exchanging it with the equal unit the other reading takes from the source next (only marks lie
    /// between). So greedy also takes the fewest marks of any reading there. Nil when the excerpt does not read as the
    /// source there, or only with more than `maximumMarks` marks.
    private static func align(_ core: [UInt16], anchor: Range<Int>, at position: Int, in source: [UInt16],
                              isMark: (UInt16) -> Bool, maximumMarks: Int) -> (start: Int, end: Int, marks: [Int])? {
        var marks: [Int] = []
        var unit = anchor.upperBound, offset = position + anchor.count
        while unit < core.count {
            if offset < source.count && core[unit] == source[offset] {
                offset += 1
            } else if isMark(core[unit]) && marks.count < maximumMarks {
                marks.append(unit)
            } else {
                return nil
            }
            unit += 1
        }
        let end = offset
        unit = anchor.lowerBound
        offset = position
        while unit > 0 {
            if offset > 0 && core[unit - 1] == source[offset - 1] {
                offset -= 1
            } else if isMark(core[unit - 1]) && marks.count < maximumMarks {
                marks.append(unit - 1)
            } else {
                return nil
            }
            unit -= 1
        }
        return (offset, end, marks.sorted())
    }

    /// The part of `text` left when its start moves forward and its end back, each to a character boundary and out of
    /// every range in `outside` it falls in, until both are outside; nil when nothing is left.
    private static func inward(_ text: String, outside: [Range<Int>]) -> Range<Int>? {
        let boundaries = characterBoundaries(text)
        var start = 0, end = text.utf16.count
        while start < end {
            start = boundaries[firstIndex(notBelow: start, in: boundaries)]
            end = boundaries[firstIndex(notBelow: end + 1, in: boundaries) - 1]
            guard start < end else { break }
            if let range = outside.first(where: { $0.lowerBound < start && start < $0.upperBound }) {
                start = range.upperBound
            } else if let range = outside.first(where: { $0.lowerBound < end && end < $0.upperBound }) {
                end = range.lowerBound
            } else {
                return start..<end
            }
        }
        return nil
    }
}
