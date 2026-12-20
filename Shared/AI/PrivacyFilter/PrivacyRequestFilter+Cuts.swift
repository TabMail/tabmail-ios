/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// A text cut by `safeCut` or aligned by `alignedExcerpt`, with the scan-only texts its filter call takes: the
    /// caller's, plus the uncut text or the excerpt's sources, so a value whose cue was cut away is still known when the
    /// cut text is filtered.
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
    /// The cut protects the values the context holds now. The context is read, never changed. A seam never calls
    /// this: `filter(parts:scanOnly:context:)` cuts a `.cut` piece and filters it in one context transaction. This is
    /// the step that call composes, tested on its own by the shared vectors.
    func safeCut(_ text: String, limit: Int, keepingEnd: Bool = false, scanOnly: [String] = [],
                 context: PrivacyFilterContext) throws -> Cut {
        let sent = PrivacyTextDeletion.delete(from: text, config: config.deletion)
        guard sent.utf16.count > limit else { return Cut(text: sent, scanOnly: scanOnly) }
        let protected = try protectedRanges(prepare(texts: [text], scanOnly: scanOnly), map: context.snapshot, key: context.key)[0]
        let kept = Self.cut(sent, limit: limit, keepingEnd: keepingEnd, outside: protected)
        return Cut(text: String(decoding: Array(sent.utf16)[kept], as: UTF16.self), scanOnly: scanOnly + [text])
    }

    /// Per prepared text, the ranges of its sent text a cut keeps whole or drops whole: every span the filter would
    /// replace (a rewrite on a copy of `map`, which is not changed), every detection's evidence, and every Markdown
    /// link's whole source.
    func protectedRanges(_ prepared: Prepared, map: PrivacyFilterContext.Map, key: PrivacyKey) throws
        -> [[Range<Int>]] {
        var map = map
        // The copy is kept nowhere; the bound it is held to limits its search, as for every call. The texts' random-value
        // runs are left out of it, as a scan-only text's are (`scanOnly`): their evidence below protects them, and a
        // source full of them (a log mail a search found) must not pass the bound for values the request never sends.
        let unsent = Prepared(texts: prepared.texts, sent: prepared.sent, views: prepared.views,
                              detections: prepared.detections.map { Self.scanOnly($0, config: config) },
                              extents: prepared.extents, placeholders: prepared.placeholders, scanned: prepared.scanned,
                              regions: prepared.regions)
        let replaced = try rewrite(unsent, map: &map, key: key).replaced
        // A Markdown link is kept or dropped whole: its destination read without its `[label](` reads differently.
        return prepared.views.indices.map {
            replaced[$0] + prepared.detections[$0].map(\.evidence) + Self.markdownSources(in: prepared.views[$0])
        }
    }

    /// The `[label](destination)` source of every Markdown link in `view`, as ranges of the sent text.
    private static func markdownSources(in view: PrivacyReadingView) -> [Range<Int>] {
        let scalars = Array(String(decoding: view.units, as: UTF16.self).unicodeScalars)
        var unitOffset = [Int](repeating: 0, count: scalars.count + 1)
        for (index, scalar) in scalars.enumerated() { unitOffset[index + 1] = unitOffset[index] + scalar.utf16.count }
        return EmailFilter.markdownLinks(scalars).map {
            view.sentRange(unitOffset[$0.source.lowerBound]..<unitOffset[$0.source.upperBound])
        }
    }

    /// `text`, filtered, cut to at most `limit` UTF-16 units so that every placeholder in `written` is kept whole or
    /// dropped whole, with the written placeholders still whole in the cut text, in the order given: the ones the
    /// request carries.
    static func placeholderSafeCut(_ text: String, limit: Int, keepingEnd: Bool = false,
                                   written: [PrivacyPlaceholder]) -> (text: String, kept: [PrivacyPlaceholder]) {
        let matches = PrivacyAnswerCheck.exactMatches(in: text, carried: written)
        let window = cut(text, limit: limit, keepingEnd: keepingEnd, outside: matches.map(\.range))
        let inside = Set(matches.filter { window.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= window.upperBound }.map(\.placeholder))
        return (String(decoding: Array(text.utf16)[window], as: UTF16.self), written.filter { inside.contains($0) })
    }

    /// The UTF-16 range of the longest prefix (or, keeping the end, suffix) of `text` within `limit` units whose edge
    /// is a character boundary outside every range in `outside`. The whole text when it is within the limit.
    static func cut(_ text: String, limit: Int, keepingEnd: Bool, outside: [Range<Int>]) -> Range<Int> {
        let count = text.utf16.count
        guard count > limit else { return 0..<count }
        // A range past the text's ends would never let the edge out: keep only its part inside the text.
        let ranges = outside.map { $0.clamped(to: 0..<count) }
        let boundaries = characterBoundaries(text)
        func firstBoundary(notBelow offset: Int) -> Int { Self.firstIndex(notBelow: offset, in: boundaries) }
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

    /// The character boundaries (extended grapheme cluster edges) of `text` as UTF-16 offsets, ascending, both ends
    /// included.
    static func characterBoundaries(_ text: String) -> [Int] {
        text.indices.map { $0.utf16Offset(in: text) } + [text.utf16.count]
    }

    /// The position in `values` (ascending) of the first value not below `offset`.
    static func firstIndex(notBelow offset: Int, in values: [Int]) -> Int {
        var low = 0, high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
