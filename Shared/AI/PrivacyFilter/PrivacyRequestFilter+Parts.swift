/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// One piece of a request: a plain text, a JSON value whose string values are filtered where they sit (a packed
    /// field before its builder serializes it, a tool output that is JSON), or a text assembled from pieces.
    enum Part {
        case text(String)
        /// A JSON tree and the keys whose values are never touched (`PrivacyJSONValues`). A string value may be a
        /// `Pieces` value, assembled and filtered as a `.pieces` part is.
        case json(Any, structural: Set<String>)
        /// A text assembled from its pieces in order: what is sent is the filtered text.
        case pieces([Piece])

        /// The texts the part holds once its pieces are assembled: a text part's text, or a JSON part's string values
        /// in `PrivacyJSONValues` order.
        var strings: [String] {
            switch self {
            case .text(let text): return [text]
            case .json(let tree, let structural): return PrivacyJSONValues.strings(in: tree, structural: structural)
            case .pieces: preconditionFailure("a part's pieces are assembled before its texts are read")
            }
        }
    }

    /// A piece of a text a seam assembles. A cut or an excerpt is resolved against the context in the same transaction
    /// that filters the assembled text, so no seam filters cut text as a second step.
    enum Piece {
        case text(String)
        /// `text` cut to at most `limit` UTF-16 units, as `safeCut` cuts it.
        case cut(String, limit: Int, keepingEnd: Bool)
        /// An excerpt its producer cut from one of `sources` and marked with `marks`, aligned as `alignedExcerpt`
        /// aligns it; `withheld` is sent in its place when it is withheld.
        case excerpt(String, sources: [String], marks: ExcerptMarks, withheld: String)
    }

    /// A JSON string value assembled from pieces (a tool output's field holding cut text).
    struct Pieces {
        let pieces: [Piece]
    }

    struct FilteredParts {
        /// The parts in the order given, each filtered; a `.pieces` part is a `.text` part, and a `Pieces` value a
        /// string.
        let parts: [Part]
        /// Every part's strings, filtered, in the order given.
        let filtered: Filtered
        /// Per `.cut` piece, in the order the parts hold them, the range of its text after deletion that was kept: a
        /// caller keeping the end moves its offsets by the start.
        let cuts: [Range<Int>]
        /// Per `.excerpt` piece, in the order the parts hold them, whether it was withheld.
        let withheld: [Bool]
    }

    /// Filters every part in one call, so a value cued in one part is hidden in all of them. The pieces are resolved
    /// in the same context transaction that filters the assembled texts: every cut text and excerpt source is read with
    /// every other text of the call as scan-only, and the assembled texts are filtered with the sources as scan-only,
    /// so a value whose cue was cut away is still hidden. Any failure throws and leaves the context as it was.
    func filter(parts: [Part], scanOnly: [String] = [], context: PrivacyFilterContext) throws -> FilteredParts {
        try filter(parts: parts, scanOnly: scanOnly, context: context) { try drawer.draw(excluding: $0) }
    }

    /// `draw` issues a tag not in the given set; tests inject a seeded one.
    func filter(parts: [Part], scanOnly: [String], context: PrivacyFilterContext,
                draw: (Set<String>) throws -> String) throws -> FilteredParts {
        let pieces = parts.flatMap { part -> [Piece] in
            switch part {
            case .text: return []
            case .json(let tree, _): return Self.pieces(in: tree).flatMap(\.pieces)
            case .pieces(let pieces): return pieces
            }
        }
        // The sources: every cut's text and every excerpt's sources, read with every other text of the call.
        var sources: [String] = []
        var others = scanOnly
        for part in parts {
            switch part {
            case .text(let text): others.append(text)
            case .json(let tree, let structural): others += PrivacyJSONValues.strings(in: tree, structural: structural)
            case .pieces: break
            }
        }
        for piece in pieces {
            switch piece {
            case .text(let text): others.append(text)
            case .cut(let text, _, _): sources.append(text)
            case .excerpt(_, let excerptSources, _, _): sources += excerptSources
            }
        }
        // Detection reads no map, so the sources are read before the context is locked. A call with no cut and no
        // excerpt reads no source and runs no dry run.
        let preparedSources = prepare(texts: sources, scanOnly: sources.isEmpty ? [] : others)
        let (assembled, cuts, withheld, filtered) = try context.transaction { map in
            let protected = sources.isEmpty ? [] : try protectedRanges(preparedSources, map: map, context: context)
            let sorted = ProtectedRanges(protected)
            var assembled: [String] = []
            var cuts: [Range<Int>] = []
            var withheld: [Bool] = []
            var source = 0
            for piece in pieces {
                switch piece {
                case .text(let text):
                    assembled.append(text)
                case .cut(_, let limit, let keepingEnd):
                    let sent = preparedSources.sent[source]
                    let kept = Self.cut(sent, limit: limit, keepingEnd: keepingEnd, outside: protected[source])
                    source += 1
                    cuts.append(kept)
                    assembled.append(String(decoding: Array(sent.utf16)[kept], as: UTF16.self))
                case .excerpt(let excerpt, let excerptSources, let marks, let replacement):
                    let indices = Array(source..<(source + excerptSources.count))
                    source += excerptSources.count
                    let text = aligned(excerpt, in: indices, of: preparedSources, protected: sorted, marks: marks)
                    withheld.append(text == nil)
                    assembled.append(text ?? replacement)
                }
            }
            let texts = Array(Self.assembling(parts, from: assembled).map(\.strings).joined())
            let prepared = prepare(texts: texts, scanOnly: scanOnly + sources)
            let filtered = try rewrite(prepared, map: &map, context: context, draw: draw).filtered
            return (assembled, cuts, withheld, filtered)
        }

        let resolved = Self.assembling(parts, from: assembled)
        var rebuilt: [Part] = []
        var start = 0
        for part in resolved {
            let count = part.strings.count
            let written = Array(filtered.texts[start..<(start + count)])
            start += count
            switch part {
            case .text, .pieces: rebuilt.append(.text(written[0]))
            case .json(let tree, let structural):
                rebuilt.append(.json(PrivacyJSONValues.replacing(in: tree, structural: structural, with: written),
                                     structural: structural))
            }
        }
        return FilteredParts(parts: rebuilt, filtered: filtered, cuts: cuts, withheld: withheld)
    }

    /// `parts` with every piece replaced by its text in `assembled` (one text per piece, in order): a `.pieces` part
    /// is a `.text` part, and a `Pieces` value a string.
    private static func assembling(_ parts: [Part], from assembled: [String]) -> [Part] {
        var next = assembled.makeIterator()
        func joined(_ count: Int) -> String { (0..<count).compactMap { _ in next.next() }.joined() }
        return parts.map { part -> Part in
            switch part {
            case .text: return part
            case .json(let tree, let structural):
                return .json(replacingPieces(in: tree) { joined($0.pieces.count) }, structural: structural)
            case .pieces(let pieces): return .text(joined(pieces.count))
            }
        }
    }

    /// The `Pieces` values of a JSON tree, at any key (a structural key's included), in `PrivacyJSONValues` order.
    private static func pieces(in tree: Any) -> [Pieces] {
        switch tree {
        case let pieces as Pieces: return [pieces]
        case let array as [Any]: return array.flatMap(pieces(in:))
        case let object as [String: Any]:
            return PrivacyJSONValues.sortedKeys(object).flatMap { key in object[key].map(pieces(in:)) ?? [] }
        default: return []
        }
    }

    /// `tree` with each `Pieces` value, in `pieces(in:)` order, replaced by the string `assemble` gives it.
    private static func replacingPieces(in tree: Any, _ assemble: (Pieces) -> String) -> Any {
        switch tree {
        case let pieces as Pieces: return assemble(pieces)
        case let array as [Any]: return array.map { replacingPieces(in: $0, assemble) }
        case let object as [String: Any]:
            var rebuilt = object
            for key in PrivacyJSONValues.sortedKeys(object) {
                if let item = object[key] { rebuilt[key] = replacingPieces(in: item, assemble) }
            }
            return rebuilt
        default: return tree
        }
    }

    /// A tool output as a request part: an output whose bytes parse as a JSON object or array is read in its decoded
    /// string values; any other output (`482193` alone included, which JSON would read as a number) is a text.
    static func part(toolOutput output: String) -> Part {
        if let tree = try? JSONSerialization.jsonObject(with: Data(output.utf8)) {
            return .json(tree, structural: [])
        }
        return .text(output)
    }

    /// Filters one round's tool outputs in one call, with the round's scan-only texts. A JSON output is encoded again
    /// from the values the filter read (sorted keys), so the model reads exactly what was filtered.
    func filter(toolOutputs: [String], scanOnly: [String] = [], context: PrivacyFilterContext) throws
        -> (outputs: [String], filtered: Filtered) {
        let result = try filter(parts: toolOutputs.map(Self.part(toolOutput:)), scanOnly: scanOnly, context: context)
        let outputs = try result.parts.map { part -> String in
            switch part {
            case .text(let text):
                return text
            case .json(let tree, _):
                return String(decoding: try JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys]), as: UTF8.self)
            case .pieces:
                preconditionFailure("a filtered part holds no pieces")
            }
        }
        return (outputs, result.filtered)
    }
}
