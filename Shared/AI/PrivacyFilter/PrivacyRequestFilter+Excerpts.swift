/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// The marks a producer adds to an excerpt it cuts where the detectors do not run (SQLite's `snippet()`: a mark
    /// before and after each matched term, an ellipsis where it cut). The producer is asked for match marks the
    /// filter's deletion removes (U+0001 and U+0002), so the excerpt after deletion is its source's text with an
    /// ellipsis at a cut edge, and a mark is never mistaken for source text nor sent. The ellipsis is one UTF-16 unit.
    struct ExcerptMarks {
        let open: Unicode.Scalar
        let close: Unicode.Scalar
        let ellipsis: Unicode.Scalar
    }

    /// `excerpt`, cut by its producer from one of `sources` and marked with `marks`, protected as if the source had
    /// been sent: found in the source, its start moved forward and its end back out of every range `safeCut` keeps
    /// whole (a value and its cue, a span the filter would replace, a Markdown link). Every place the excerpt is found,
    /// in every source, counts when it agrees with the producer's ellipses: an excerpt with no leading ellipsis starts
    /// its source, one with no trailing ellipsis ends it. The result is source text with the producer's ellipses.
    /// `scanOnly` holds every other text of the request (the other excerpts' sources, the texts sent with it), so a
    /// value labelled there and cut here is protected. Nil withholds the excerpt whole: its match marks are not ones the
    /// deletion removes, its ellipsis is not one UTF-16 unit or is one the deletion removes, it holds no text, is found
    /// nowhere, or nothing of it lies outside the protected ranges. The context is read, never changed.
    ///
    /// A seam never calls this: `filter(parts:scanOnly:context:)` aligns an `.excerpt` piece and filters it in one
    /// context transaction. This is the step that call composes, tested on its own by the shared vectors.
    func alignedExcerpt(_ excerpt: String, sources: [String], marks: ExcerptMarks, scanOnly: [String],
                        context: PrivacyFilterContext) throws -> Cut? {
        let prepared = prepare(texts: sources, scanOnly: scanOnly)
        let protected = ProtectedRanges(try protectedRanges(prepared, map: context.snapshot, context: context))
        guard let text = aligned(excerpt, in: Array(prepared.sent.indices), of: prepared, protected: protected,
                                 marks: marks) else { return nil }
        return Cut(text: text, scanOnly: scanOnly + sources)
    }

    /// Each prepared text's protected ranges sorted by start, with their starts and the running farthest end, so the
    /// ranges about any place are found by binary search.
    struct ProtectedRanges {
        let ranges: [[Range<Int>]]
        let starts: [[Int]]
        let reach: [[Int]]

        init(_ unsorted: [[Range<Int>]]) {
            ranges = unsorted.map { $0.sorted { $0.lowerBound < $1.lowerBound } }
            starts = ranges.map { $0.map(\.lowerBound) }
            reach = ranges.map { ranges in ranges.reduce(into: [Int]()) { $0.append(max($0.last ?? Int.min, $1.upperBound)) } }
        }
    }

    /// `excerpt` aligned with the prepared texts at `sources` (indices into `prepared`), whose protected ranges are
    /// `protected`: source text with the producer's ellipses, or nil to withhold it, as `alignedExcerpt` says.
    func aligned(_ excerpt: String, in sources: [Int], of prepared: Prepared, protected: ProtectedRanges,
                 marks: ExcerptMarks) -> String? {
        let deleted = [marks.open, marks.close].allSatisfy {
            PrivacyTextDeletion.delete(from: String($0), config: config.deletion).isEmpty
        }
        let ellipsisKept = !PrivacyTextDeletion.delete(from: String(marks.ellipsis), config: config.deletion).isEmpty
        guard deleted, ellipsisKept, marks.ellipsis.utf16.count == 1, let ellipsis = marks.ellipsis.utf16.first else {
            return nil
        }
        var core = Array(PrivacyTextDeletion.delete(from: excerpt, config: config.deletion).utf16)
        let leading = core.first == ellipsis
        if leading { core.removeFirst() }
        let trailing = core.last == ellipsis
        if trailing { core.removeLast() }
        guard !core.isEmpty else { return nil }

        // Every place the excerpt is found that agrees with its ellipses: its source and where it starts there.
        var places: [(source: Int, start: Int)] = []
        for index in sources {
            let units = Array(prepared.sent[index].utf16)
            for start in Self.occurrences(of: core, in: units)
            where (leading || start == 0) && (trailing || start + core.count == units.count) {
                places.append((index, start))
            }
        }
        guard !places.isEmpty else { return nil }

        // The protected ranges of every place, in the excerpt's coordinates.
        var outside = Set<Range<Int>>()
        for (source, start) in places {
            let ranges = protected.ranges[source]
            let end = start + core.count
            let first = Self.firstIndex(notBelow: start, in: protected.starts[source])
            // Ranges that begin before the excerpt and reach into it cover its start up to the farthest end.
            if first > 0, protected.reach[source][first - 1] > start {
                outside.insert(-1..<(protected.reach[source][first - 1] - start))
            }
            for range in ranges[first...] {
                guard range.lowerBound < end else { break }
                if !range.isEmpty { outside.insert((range.lowerBound - start)..<(range.upperBound - start)) }
            }
        }

        guard let kept = Self.inward(String(decoding: core, as: UTF16.self), outside: Array(outside)) else { return nil }
        // An edge with no ellipsis is its source's edge, inside no range, so only an edge that had one moves.
        var units: [UInt16] = leading ? [ellipsis] : []
        units += core[kept]
        if trailing { units.append(ellipsis) }
        return String(decoding: units, as: UTF16.self)
    }

    /// The start of every occurrence of `pattern` (not empty) in `text`, overlapping ones included (Knuth-Morris-Pratt).
    private static func occurrences(of pattern: [UInt16], in text: [UInt16]) -> [Int] {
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
