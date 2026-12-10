/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// `text` cut to at most `limit` UTF-16 units so that no value the filter hides is cut to a fragment: the cut never
    /// lands inside a detection's evidence (a value and the cue that makes it one) or inside a span the filter would
    /// replace (a whole occurrence of a value the context or `scanOnly` holds, a link holding one). It lands on a
    /// character boundary and moves out of each such range: back to the range's start when the start of the text is
    /// kept, forward to its end when the end is kept. The result is a prefix or suffix of the text after deletion, which
    /// the filter makes anyway. `scanOnly` holds the texts the cut text is sent with and any source the caller names, so
    /// a value cued there is protected here too. The context is read, never changed.
    func safeCut(_ text: String, limit: Int, keepingEnd: Bool = false, scanOnly: [String] = [],
                 context: PrivacyFilterContext) throws -> String {
        let prepared = prepare(texts: [text], scanOnly: scanOnly)
        let sent = prepared.sent[0]
        guard sent.utf16.count > limit else { return sent }
        var map = context.snapshot
        let replaced = try rewrite(prepared, map: &map, context: context) { try drawer.draw(excluding: $0) }.replaced[0]
        let protected = replaced + prepared.detections[0].map(\.evidence)
        return Self.cut(sent, limit: limit, keepingEnd: keepingEnd, outside: protected)
    }

    /// `text`, filtered, cut to at most `limit` UTF-16 units so that every placeholder in `written` is kept whole or
    /// dropped whole, with the written placeholders still in the cut text, in the order given: the ones the request
    /// carries.
    static func placeholderSafeCut(_ text: String, limit: Int, keepingEnd: Bool = false,
                                   written: [PrivacyPlaceholder]) -> (text: String, kept: [PrivacyPlaceholder]) {
        guard text.utf16.count > limit else { return (text, written.filter { text.contains($0.text) }) }
        let units = Array(text.utf16)
        var ranges: [Range<Int>] = []
        for placeholder in written {
            let spelled = Array(placeholder.text.utf16)
            guard !spelled.isEmpty, spelled.count <= units.count else { continue }
            for start in 0...(units.count - spelled.count) where units[start..<(start + spelled.count)].elementsEqual(spelled) {
                ranges.append(start..<(start + spelled.count))
            }
        }
        let clipped = Self.cut(text, limit: limit, keepingEnd: keepingEnd, outside: ranges)
        return (clipped, written.filter { clipped.contains($0.text) })
    }

    /// The longest prefix (or, keeping the end, suffix) of `text` within `limit` UTF-16 units whose edge is a character
    /// boundary outside every range in `outside`.
    static func cut(_ text: String, limit: Int, keepingEnd: Bool, outside ranges: [Range<Int>]) -> String {
        let units = text.utf16
        guard units.count > limit else { return text }
        // Character boundaries as UTF-16 offsets, ascending, both ends included.
        var boundaries = text.indices.map { $0.utf16Offset(in: text) }
        boundaries.append(units.count)
        if keepingEnd {
            // The suffix starts at `edge`; an edge inside a range moves to its end, then up to a boundary.
            var edge = units.count - max(limit, 0)
            while true {
                edge = boundaries.first { $0 >= edge } ?? units.count
                guard let inside = ranges.first(where: { $0.lowerBound < edge && edge < $0.upperBound }) else { break }
                edge = inside.upperBound
            }
            return String(decoding: Array(units)[edge...], as: UTF16.self)
        }
        // The prefix ends at `edge`; an edge inside a range moves to its start, then down to a boundary.
        var edge = max(limit, 0)
        while true {
            edge = boundaries.last { $0 <= edge } ?? 0
            guard let inside = ranges.first(where: { $0.lowerBound < edge && edge < $0.upperBound }) else { break }
            edge = inside.lowerBound
        }
        return String(decoding: Array(units)[..<edge], as: UTF16.self)
    }
}
