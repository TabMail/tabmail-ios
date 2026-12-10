/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// A text cut by `safeCut`, with the scan-only texts its filter call takes: the caller's, plus the uncut text when
    /// it was cut, so a value whose cue was cut away is still known when the cut text is filtered.
    struct Cut: Equatable {
        let text: String
        let scanOnly: [String]
    }

    /// `text` cut to at most `limit` UTF-16 units so that no value the filter hides is cut to a fragment: the cut never
    /// lands inside a detection's evidence (a value and the cue that makes it one) or inside a span the filter would
    /// replace (a whole occurrence of a value the context or `scanOnly` holds, a link holding one). It lands on a
    /// character boundary (an extended grapheme cluster's edge) and moves out of each such range: back to the range's
    /// start when the start of the text is kept, forward to its end when the end is kept. The cut text is a prefix or
    /// suffix of the text after deletion, which the filter makes anyway. `scanOnly` holds the texts the cut text is
    /// sent with and any source the caller names, so a value cued there is protected here too.
    ///
    /// The result is filtered as `filter(texts: [cut.text], scanOnly: cut.scanOnly, context:)` on the same context,
    /// with no other filter call on that context in between: the cut protects the values the context holds now. The
    /// context is read, never changed.
    func safeCut(_ text: String, limit: Int, keepingEnd: Bool = false, scanOnly: [String] = [],
                 context: PrivacyFilterContext) throws -> Cut {
        let sent = PrivacyTextDeletion.delete(from: text, config: config.deletion)
        guard sent.utf16.count > limit else { return Cut(text: sent, scanOnly: scanOnly) }
        let prepared = prepare(texts: [text], scanOnly: scanOnly)
        var map = context.snapshot
        let replaced = try rewrite(prepared, map: &map, context: context) { try drawer.draw(excluding: $0) }.replaced[0]
        let protected = replaced + prepared.detections[0].map(\.evidence)
        let kept = Self.cut(sent, limit: limit, keepingEnd: keepingEnd, outside: protected)
        return Cut(text: String(decoding: Array(sent.utf16)[kept], as: UTF16.self), scanOnly: scanOnly + [text])
    }

    /// `text`, filtered, cut to at most `limit` UTF-16 units so that every placeholder in `written` is kept whole or
    /// dropped whole, with the written placeholders still whole in the cut text, in the order given: the ones the
    /// request carries.
    static func placeholderSafeCut(_ text: String, limit: Int, keepingEnd: Bool = false,
                                   written: [PrivacyPlaceholder]) -> (text: String, kept: [PrivacyPlaceholder]) {
        let units = Array(text.utf16)
        var position: [[UInt16]: Int] = [:]
        for (index, placeholder) in written.enumerated() where position[Array(placeholder.text.utf16)] == nil {
            position[Array(placeholder.text.utf16)] = index
        }
        // One pass: a placeholder holds no bracket inside, so each one is the run from the last "[" to the next "]".
        let open = UInt16(ascii: "["), close = UInt16(ascii: "]")
        var found: [(range: Range<Int>, index: Int)] = []
        var start: Int?
        for (offset, unit) in units.enumerated() {
            if unit == open {
                start = offset
            } else if unit == close, let first = start {
                if let index = position[Array(units[first...offset])] { found.append((first..<(offset + 1), index)) }
                start = nil
            }
        }
        let window = cut(text, limit: limit, keepingEnd: keepingEnd, outside: found.map(\.range))
        let inside = Set(found.filter { window.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= window.upperBound }.map(\.index))
        let kept = written.indices.filter { inside.contains($0) }.map { written[$0] }
        return (String(decoding: units[window], as: UTF16.self), kept)
    }

    /// The UTF-16 range of the longest prefix (or, keeping the end, suffix) of `text` within `limit` units whose edge
    /// is a character boundary outside every range in `outside`. The whole text when it is within the limit.
    static func cut(_ text: String, limit: Int, keepingEnd: Bool, outside: [Range<Int>]) -> Range<Int> {
        let count = text.utf16.count
        guard count > limit else { return 0..<count }
        // A range past the text's ends would never let the edge out: keep only its part inside the text.
        let ranges = outside.map { $0.clamped(to: 0..<count) }
        // Character boundaries as UTF-16 offsets, ascending, both ends included (the text is not empty here).
        var boundaries = text.indices.map { $0.utf16Offset(in: text) }
        boundaries.append(count)
        // The position of the first boundary not below `offset`.
        func firstBoundary(notBelow offset: Int) -> Int {
            var low = 0, high = boundaries.count
            while low < high {
                let middle = (low + high) / 2
                if boundaries[middle] < offset { low = middle + 1 } else { high = middle }
            }
            return low
        }
        if keepingEnd {
            // The suffix starts at `edge`; an edge inside a range moves to its end, then up to a boundary.
            var edge = count - max(limit, 0)
            while true {
                edge = boundaries[firstBoundary(notBelow: edge)]
                guard let inside = ranges.first(where: { $0.lowerBound < edge && edge < $0.upperBound }) else { break }
                edge = inside.upperBound
            }
            return edge..<count
        }
        // The prefix ends at `edge`; an edge inside a range moves to its start, then down to a boundary.
        var edge = max(limit, 0)
        while true {
            edge = boundaries[firstBoundary(notBelow: edge + 1) - 1]
            guard let inside = ranges.first(where: { $0.lowerBound < edge && edge < $0.upperBound }) else { break }
            edge = inside.lowerBound
        }
        return 0..<edge
    }
}
