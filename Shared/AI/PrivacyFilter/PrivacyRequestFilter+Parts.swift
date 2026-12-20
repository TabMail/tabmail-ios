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
        /// Stored or synced AI text with its own entries (`PrivacyRequestText.encoded`): filtered as a text, its vouched
        /// tokens sent as written and carried. Filtered, it is a `.text` part.
        case encoded(PrivacyEncodedText)

        /// The texts the part holds once its pieces are assembled: a text part's text, or a JSON part's string values
        /// in `PrivacyJSONValues` order.
        var strings: [String] {
            switch self {
            case .text(let text): return [text]
            case .encoded(let encoded): return [encoded.text]
            case .json(let tree, let structural): return PrivacyJSONValues.strings(in: tree, structural: structural)
            case .pieces: preconditionFailure("a part's pieces are assembled before its texts are read")
            }
        }

        /// The regions of each of `strings`, in order: an encoded part's or encoded JSON value's own, none for any other.
        var regions: [[PrivacyEncodedText.Region]] {
            switch self {
            case .text: return [[]]
            case .encoded(let encoded): return [encoded.regions]
            case .json(let tree, let structural): return PrivacyJSONValues.texts(in: tree, structural: structural).map(\.regions)
            case .pieces: preconditionFailure("a part's pieces are assembled before its texts are read")
            }
        }
    }

    /// A piece of a text a seam assembles. A cut or an excerpt is resolved against the context in the same transaction
    /// that filters the assembled text, so no seam filters cut text as a second step. A piece boundary never falls
    /// inside content: each piece is a whole field, label or text, never part of a value split across two pieces.
    enum Piece {
        case text(String)
        /// `text` cut to at most `limit` UTF-16 units, as `safeCut` cuts it. `unheldEnd` says the text's end is not
        /// the end of its source (a read stopped at its cap, so the rest is unread): the kept prefix then also ends at
        /// least `PrivacyFilterConfig.unheldEndLookAhead` units before the end of the text after deletion, so a value or
        /// a cue running past the end never reaches a sent text. Only a prefix has an unheld end.
        case cut(String, limit: Int, keepingEnd: Bool, unheldEnd: Bool = false)
        /// An excerpt its producer cut from one of `sources` and marked with `marks`, aligned as `alignedExcerpt`
        /// aligns it; `withheld` is sent in its place when it is withheld. An excerpt of stored AI text has `values`,
        /// the text's entries: aligned, it is sent as an encoded text with them, so its ids are carried; withheld, it is
        /// the plain note. Its sources are read with the same entries: each token in them is a protected range, so no id
        /// is sent half cut.
        case excerpt(String, sources: [String], marks: ExcerptMarks, withheld: String, values: PrivacyValues = .empty)
        /// Stored AI text read back with its entries, sent whole as an encoded text is: its region of the assembled
        /// text vouches for its own tokens.
        case encoded(PrivacyEncodedText)
    }

    /// A JSON string value assembled from pieces (a tool output's field holding cut text). Only `filter(parts:)` reads
    /// it: any other walker (`PrivacyJSONValues`, `Part.strings`) skips it, and `JSONSerialization` cannot encode it.
    /// Under a structural key it is assembled plainly and never read, as no structural value is: its cuts are cut at
    /// their limit with no range kept whole, its excerpts are withheld, and nothing in it reaches the context.
    struct Pieces {
        let pieces: [Piece]
    }

    struct FilteredParts {
        /// The parts in the order given, each filtered; a `.pieces` part is a `.text` part, and a `Pieces` value a
        /// string.
        let parts: [Part]
        /// Every part's strings, filtered, in the order given.
        let filtered: Filtered
        /// Per `.cut` piece, in the order the parts hold them, the range kept of its text after deletion (UTF-16
        /// offsets into the deleted text, not the caller's): a caller keeping the end maps its offsets through the
        /// deletion, then moves them by the start.
        let cuts: [Range<Int>]
        /// Per `.excerpt` piece, in the order the parts hold them, whether it was withheld.
        let withheld: [Bool]
    }

    /// Filters every part in one call, so a value cued in one part is hidden in all of them. The pieces are resolved
    /// in the same context transaction that filters the assembled texts:
    /// - every cut text and excerpt source is read with every other text of the call as scan-only, and each assembled
    ///   text holding a cut also uncut (its cuts whole), so a cue next to a cut protects the value the cut would split;
    /// - the assembled texts are filtered with the sources and those uncut texts as scan-only, so a value whose cue
    ///   was cut away is still hidden.
    /// A call whose read pieces are all texts reads its texts before the context is locked, as `filter(texts:)` does.
    /// Any failure throws and leaves the context as it was.
    /// `sentBefore` is what a request chain sent in earlier rounds: a value found only in this call's scan-only texts
    /// stays in the context when it stands bare there (`rewrite`).
    func filter(parts: [Part], scanOnly: [String] = [], sentBefore: [String] = [], context: PrivacyFilterContext) throws
        -> FilteredParts {
        // Each assembled text's pieces, in the order the parts hold them, and whether the filter reads it: a `Pieces`
        // value under a structural key is assembled plainly and never read, as no structural value is.
        let groups = parts.flatMap { part -> [PieceGroup] in
            switch part {
            case .text, .encoded: return []
            case .json(let tree, let structural): return Self.pieceGroups(in: tree, structural: structural, under: false)
            case .pieces(let pieces): return [PieceGroup(pieces: pieces, read: true)]
            }
        }
        // The sources: every read cut's text and excerpt's sources, an excerpt of stored AI text's with its entries
        // (`sourceRegions`, by position). The other texts: everything else the call sends, a stored text part or text
        // piece (`stored`) apart, so the cuts know its values by its entries, not only by its cues.
        var sources: [String] = []
        var sourceRegions: [[PrivacyEncodedText.Region]] = []
        var others: [String] = []
        var stored: [PrivacyEncodedText] = []
        var replacements: [String] = []
        for part in parts {
            switch part {
            case .text(let text): others.append(text)
            case .encoded(let encoded): stored.append(encoded)
            case .json(let tree, let structural): others += PrivacyJSONValues.strings(in: tree, structural: structural)
            case .pieces: break
            }
        }
        for group in groups where group.read {
            for piece in group.pieces {
                switch piece {
                case .text(let text): others.append(text)
                case .encoded(let encoded): stored.append(encoded)
                case .cut(let text, _, _, _):
                    sources.append(text)
                    sourceRegions.append([])
                case .excerpt(_, let excerptSources, _, let replacement, let values):
                    sources += excerptSources
                    sourceRegions += excerptSources.map { PrivacyEncodedText(text: $0, values: values).regions }
                    replacements.append(replacement)
                }
            }
        }
        let callerScanned = scanned(scanOnly)

        // Detection reads no map, so a call whose read pieces are all texts reads its texts before the context is
        // locked. An excerpt with no source takes the other path, where it is withheld.
        guard groups.contains(where: \.resolvesAgainstTheMap) else {
            let (assembled, cuts, withheld) = resolving(groups) { _ in
                preconditionFailure("a call whose read pieces are all texts resolves nothing against the map")
            }
            let resolved = Self.assembling(parts, from: assembled)
            let prepared = prepare(texts: Array(resolved.map(\.strings).joined()), scanned: callerScanned,
                                   regions: Array(resolved.map(\.regions).joined()))
            let filtered = try context.transaction { map in
                try rewrite(prepared, map: &map, sentBefore: sentBefore, key: context.key).filtered
            }
            return Self.rebuilding(resolved, with: filtered, cuts: cuts, withheld: withheld)
        }

        // Each read assembled text holding a cut, read uncut: a cue in a neighbouring piece makes a value the cut would
        // split known. An excerpt stands as its text: it has no uncut form.
        let uncut = groups.filter { $0.read && $0.pieces.contains { if case .cut = $0 { return true } else { return false } } }
            .map { group in
                group.pieces.map { piece -> String in
                    switch piece {
                    case .text(let text), .cut(let text, _, _, _), .excerpt(let text, _, _, _, _): return text
                    case .encoded(let encoded): return encoded.text
                    }
                }.joined()
            }
        let uncutScanned = scanned(uncut)
        // The stored texts are prepared after the sources, so `protectedRanges` carries their entries (each value searched
        // for like a detection's) and the sources keep their indices.
        let preparedSources = prepare(texts: sources + stored.map(\.text),
                                      scanned: callerScanned + scanned(others + replacements) + uncutScanned,
                                      regions: sourceRegions + stored.map(\.regions))
        // The sources and stored texts were read once as texts; the final filter takes those detections as its
        // scan-only ones.
        let sourceScanned = Self.scanOnly(Array(preparedSources.detections.joined()), config: config)
        let (assembled, cuts, withheld, filtered) = try context.transaction { map in
            let protected = try protectedRanges(preparedSources, map: map, key: context.key)
            let sorted = ProtectedRanges(protected)
            var source = 0
            let (assembled, cuts, withheld) = resolving(groups) { piece in
                switch piece {
                case .text(let text):
                    return (.fresh(text), nil, nil)
                case .encoded(let encoded):
                    return (.encoded(encoded), nil, nil)
                case .cut(_, let limit, let keepingEnd, let unheldEnd):
                    let sent = preparedSources.sent[source]
                    let kept = Self.cut(sent, limit: cutLimit(limit, of: sent, keepingEnd: keepingEnd, unheldEnd: unheldEnd),
                                        keepingEnd: keepingEnd, outside: protected[source])
                    source += 1
                    return (.fresh(String(decoding: Array(sent.utf16)[kept], as: UTF16.self)), kept, nil)
                case .excerpt(let excerpt, let excerptSources, let marks, let replacement, let values):
                    let indices = Array(source..<(source + excerptSources.count))
                    source += excerptSources.count
                    guard let text = aligned(excerpt, in: indices, of: preparedSources, protected: sorted, marks: marks) else {
                        return (.fresh(replacement), nil, true)
                    }
                    return (values.isEmpty ? .fresh(text) : .encoded(PrivacyEncodedText(text: text, values: values)), nil, false)
                }
            }
            let assembledParts = Self.assembling(parts, from: assembled)
            let texts = Array(assembledParts.map(\.strings).joined())
            let prepared = prepare(texts: texts, scanned: callerScanned + sourceScanned + uncutScanned,
                                   regions: Array(assembledParts.map(\.regions).joined()))
            let filtered = try rewrite(prepared, map: &map, sentBefore: sentBefore, key: context.key).filtered
            return (assembled, cuts, withheld, filtered)
        }
        return Self.rebuilding(Self.assembling(parts, from: assembled), with: filtered, cuts: cuts, withheld: withheld)
    }

    /// The pieces of one assembled text, and whether the filter reads them (false under a structural key).
    private struct PieceGroup {
        let pieces: [Piece]
        let read: Bool

        /// Whether a piece needs the protected ranges: a read cut or excerpt.
        var resolvesAgainstTheMap: Bool {
            read && pieces.contains {
                switch $0 {
                case .text, .encoded: return false
                case .cut, .excerpt: return true
                }
            }
        }
    }

    /// Each piece's text, every cut's kept range and every excerpt's withheld flag, in order. A read group's cut or
    /// excerpt is resolved by `resolve` (its text, and its kept range or withheld flag); a structural group's plainly:
    /// a cut at its limit with no range kept whole, an excerpt withheld.
    private func resolving(_ groups: [PieceGroup],
                            resolve: (Piece) -> (text: PrivacyRequestText, cut: Range<Int>?, withheld: Bool?))
        -> (texts: [PrivacyRequestText], cuts: [Range<Int>], withheld: [Bool]) {
        var texts: [PrivacyRequestText] = []
        var cuts: [Range<Int>] = []
        var withheld: [Bool] = []
        for group in groups {
            for piece in group.pieces {
                let resolved: (text: PrivacyRequestText, cut: Range<Int>?, withheld: Bool?)
                switch (piece, group.read) {
                case (.text(let text), _):
                    resolved = (.fresh(text), nil, nil)
                case (.encoded(let encoded), _):
                    resolved = (.encoded(encoded), nil, nil)
                case (.cut(let text, let limit, let keepingEnd, let unheldEnd), false):
                    let sent = PrivacyTextDeletion.delete(from: text, config: config.deletion)
                    let kept = Self.cut(sent, limit: cutLimit(limit, of: sent, keepingEnd: keepingEnd, unheldEnd: unheldEnd),
                                        keepingEnd: keepingEnd, outside: [])
                    resolved = (.fresh(String(decoding: Array(sent.utf16)[kept], as: UTF16.self)), kept, nil)
                case (.excerpt(_, _, _, let replacement, _), false):
                    resolved = (.fresh(replacement), nil, true)
                case (_, true):
                    resolved = resolve(piece)
                }
                texts.append(resolved.text)
                if let cut = resolved.cut { cuts.append(cut) }
                if let flag = resolved.withheld { withheld.append(flag) }
            }
        }
        return (texts, cuts, withheld)
    }

    /// The limit a `.cut` piece is cut at, in UTF-16 units of `sent` (its text after deletion): its own, and for an
    /// unheld end also the look-ahead back from that end, measured after deletion so deleted characters cannot cancel it.
    private func cutLimit(_ limit: Int, of sent: String, keepingEnd: Bool, unheldEnd: Bool) -> Int {
        guard unheldEnd else { return limit }
        precondition(!keepingEnd, "only a prefix has an unheld end")
        return min(limit, max(0, sent.utf16.count - config.unheldEndLookAhead))
    }

    /// The assembled parts with their strings replaced by `filtered`'s texts, in order.
    private static func rebuilding(_ resolved: [Part], with filtered: Filtered, cuts: [Range<Int>], withheld: [Bool])
        -> FilteredParts {
        var rebuilt: [Part] = []
        var start = 0
        for part in resolved {
            let count = part.strings.count
            let written = Array(filtered.texts[start..<(start + count)])
            start += count
            switch part {
            case .text, .pieces, .encoded: rebuilt.append(.text(written[0]))
            case .json(let tree, let structural):
                rebuilt.append(.json(PrivacyJSONValues.replacing(in: tree, structural: structural, with: written),
                                     structural: structural))
            }
        }
        return FilteredParts(parts: rebuilt, filtered: filtered, cuts: cuts, withheld: withheld)
    }

    /// `parts` with every piece replaced by its text in `assembled` (one text per piece, in order): a `.pieces` part
    /// is a `.text` part, and a `Pieces` value a string; either is encoded instead when an encoded piece keeps its
    /// entries on its region (`PrivacyEncodedText.joined`).
    private static func assembling(_ parts: [Part], from assembled: [PrivacyRequestText]) -> [Part] {
        var next = assembled.makeIterator()
        func joined(_ count: Int) -> PrivacyRequestText { PrivacyEncodedText.joined((0..<count).compactMap { _ in next.next() }) }
        return parts.map { part -> Part in
            switch part {
            case .text, .encoded: return part
            case .json(let tree, let structural):
                return .json(replacingPieces(in: tree) { pieces -> Any in
                    switch joined(pieces.pieces.count) {
                    case .fresh(let text): return text
                    case .encoded(let encoded): return encoded
                    }
                }, structural: structural)
            case .pieces(let pieces):
                switch joined(pieces.count) {
                case .fresh(let text): return .text(text)
                case .encoded(let encoded): return .encoded(encoded)
                }
            }
        }
    }

    /// The `Pieces` values of a JSON tree, at any key, in `PrivacyJSONValues` order, each read unless it sits under a
    /// structural key at any depth.
    private static func pieceGroups(in tree: Any, structural: Set<String>, under: Bool) -> [PieceGroup] {
        switch tree {
        case let pieces as Pieces: return [PieceGroup(pieces: pieces.pieces, read: !under)]
        case let array as [Any]: return array.flatMap { pieceGroups(in: $0, structural: structural, under: under) }
        case let object as [String: Any]:
            return PrivacyJSONValues.sortedKeys(object).flatMap { key in
                object[key].map { pieceGroups(in: $0, structural: structural, under: under || structural.contains(key)) } ?? []
            }
        default: return []
        }
    }

    /// `tree` with each `Pieces` value, in `pieceGroups(in:)` order, replaced by the string (or encoded text) `assemble`
    /// gives it.
    private static func replacingPieces(in tree: Any, _ assemble: (Pieces) -> Any) -> Any {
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
    func filter(toolOutputs: [String], scanOnly: [String] = [], sentBefore: [String] = [], context: PrivacyFilterContext) throws
        -> (outputs: [String], filtered: Filtered) {
        try filter(toolParts: toolOutputs.map(Self.part(toolOutput:)), scanOnly: scanOnly, sentBefore: sentBefore, context: context)
    }

    /// Filters one round's tool outputs given as parts (a recorder's split of the outputs, `PrivacyToolRound.parts`)
    /// in one call, each returned as the string the model reads: a JSON output encoded again from its filtered values
    /// (sorted keys), every other key keeping its value and type.
    func filter(toolParts: [Part], scanOnly: [String] = [], sentBefore: [String] = [], context: PrivacyFilterContext) throws
        -> (outputs: [String], filtered: Filtered) {
        let result = try filter(parts: toolParts, scanOnly: scanOnly, sentBefore: sentBefore, context: context)
        let outputs = try result.parts.map { part -> String in
            switch part {
            case .text(let text):
                return text
            case .json(let tree, _):
                return String(decoding: try JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys]), as: UTF8.self)
            case .pieces, .encoded:
                preconditionFailure("a filtered part is a text or JSON part")
            }
        }
        return (outputs, result.filtered)
    }
}
