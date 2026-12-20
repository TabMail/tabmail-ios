/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Cut texts and search excerpts resolved and filtered in one call: `filter(parts:)` with `.pieces` parts and `Pieces`
/// JSON values, and the shared `pieceParts` vectors. Serialized, so the timing runs on its own.
@Suite(.serialized)
struct PrivacyPiecesTests {
    static func piece(_ raw: Any) throws -> PrivacyRequestFilter.Piece {
        let object = try #require(raw as? [String: Any])
        if let text = object["text"] as? String { return .text(text) }
        if let text = object["cut"] as? String {
            let limit = try #require(object["limit"] as? Int)
            let keepingEnd = try #require(object["keepingEnd"] as? Bool)
            return .cut(text, limit: limit, keepingEnd: keepingEnd, unheldEnd: object["unheldEnd"] as? Bool ?? false)
        }
        let excerpt = try #require(object["excerpt"] as? String)
        let sources = try #require(object["sources"] as? [String])
        let withheld = try #require(object["withheld"] as? String)
        return .excerpt(excerpt, sources: sources, marks: PrivacyExcerptTests.marks, withheld: withheld)
    }

    /// A vector's JSON tree with each `{"$pieces": [...]}` object read as a `Pieces` value.
    static func tree(_ raw: Any) throws -> Any {
        switch raw {
        case let array as [Any]:
            return try array.map(tree)
        case let object as [String: Any]:
            if let pieces = object["$pieces"] as? [Any] { return PrivacyRequestFilter.Pieces(pieces: try pieces.map(piece)) }
            return try object.mapValues(tree)
        default:
            return raw
        }
    }

    static func part(_ raw: Any) throws -> PrivacyRequestFilter.Part {
        let object = try #require(raw as? [String: Any])
        if let text = object["text"] as? String { return .text(text) }
        if let pieces = object["pieces"] as? [Any] { return .pieces(try pieces.map(piece)) }
        let structural = try #require(object["structural"] as? [String])
        return .json(try tree(try #require(object["json"])), structural: Set(structural))
    }

    /// Each vector: the parts sent, the range kept of each cut, which excerpts were withheld, and no value left.
    @Test func piecePartsVectors() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let vectors = try PrivacyFilterChainTests.section("pieceParts")
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let contextTexts = try #require(vector["contextTexts"] as? [String], "\(name)")
            let parts = try #require(vector["parts"] as? [Any], "\(name)").map(Self.part)
            let scanOnly = try #require(vector["scanOnly"] as? [String], "\(name)")
            let wanted = try #require(vector["filtered"] as? [Any], "\(name)").map(PrivacyFilterChainTests.normalized)
            let wantedCuts = try #require(vector["cuts"] as? [[Int]], "\(name)")
            let wantedWithheld = try #require(vector["withheld"] as? [Bool], "\(name)")
            let absent = try #require(vector["absent"] as? [String], "\(name)")
            let context = PrivacyFilterContext(config: config)
            if !contextTexts.isEmpty { _ = try filter.filter(texts: contextTexts, context: context) }
            let result = try filter.filter(parts: parts, scanOnly: scanOnly, context: context)
            var numbering = PrivacyFilterChainTests.Numbering()
            numbering.add(result.filtered.written)
            let spelled = result.parts.map(numbering.spell)
            let same = (spelled as NSArray).isEqual(to: wanted)
            #expect(same, "\(name): \(spelled)")
            let cuts = result.cuts.map { [$0.lowerBound, $0.upperBound] }
            #expect(cuts == wantedCuts, "\(name)")
            #expect(result.withheld == wantedWithheld, "\(name)")
            for text in result.filtered.texts {
                for value in absent { #expect(!text.contains(value), "\(name): \(value)") }
            }
        }
    }

    /// The call cuts and aligns exactly as `safeCut` and `alignedExcerpt` do, and filters the result as a second call
    /// on an unchanged context would, with the sources as scan-only texts.
    @Test func oneCallMatchesItsSteps() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let text = "Your verification code is 482193. Use 482193 now."
        let source = "Your verification code is 482193. Thanks."
        let excerpt = "…\u{1}482193\u{2}. Thanks."
        let sibling = "Reminder: the code 482193 expires soon."
        let steps = PrivacyFilterContext(config: config)
        let cut = try filter.safeCut(text, limit: 12, keepingEnd: true, scanOnly: [sibling, source], context: steps)
        let alignment = try filter.alignedExcerpt(excerpt, sources: [source], marks: PrivacyExcerptTests.marks,
                                                  scanOnly: [sibling, text], context: steps)
        let aligned = try #require(alignment)
        let stepped = try filter.filter(texts: [sibling, cut.text + aligned.text], scanOnly: [text, source], context: steps)
        let oneCall = try filter.filter(parts: [.text(sibling), .pieces([
            .cut(text, limit: 12, keepingEnd: true),
            .excerpt(excerpt, sources: [source], marks: PrivacyExcerptTests.marks, withheld: ""),
        ])], context: PrivacyFilterContext(config: config))
        var stepNumbers = PrivacyFilterChainTests.Numbering()
        stepNumbers.add(stepped.written)
        var callNumbers = PrivacyFilterChainTests.Numbering()
        callNumbers.add(oneCall.filtered.written)
        let callTexts = oneCall.filtered.texts.map(callNumbers.spell)
        let stepTexts = stepped.texts.map(stepNumbers.spell)
        let cutCount = oneCall.cuts.first?.count
        #expect(callTexts == stepTexts)
        #expect(cutCount == cut.text.utf16.count)
        #expect(oneCall.withheld == [false])
    }

    /// Pieces under a structural key, directly or at any depth below one, are assembled plainly and never read: a
    /// credential the uncut text would show is sent as it is, and nothing of it reaches the context.
    @Test func structuralPiecesStayOutOfTheContext() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let context = PrivacyFilterContext(config: config)
        let pieces = PrivacyRequestFilter.Pieces(pieces: [.text("token: "), .cut("Ab3dE9fK2q77", limit: 30, keepingEnd: false)])
        let deeper = PrivacyRequestFilter.Pieces(pieces: [.text("password: "), .cut("Xk7mQ2p9Lw", limit: 30, keepingEnd: false)])
        let tree: [String: Any] = ["uniqueId": pieces, "meta": ["inner": [["value": deeper]]], "body": "plain"]
        let result = try filter.filter(parts: [.json(tree, structural: ["uniqueId", "meta"])], context: context)
        let after = context.snapshot
        let sent = result.filtered.texts
        #expect(after.byOriginal.isEmpty)
        #expect(after.bySpread.isEmpty)
        #expect(sent == ["plain"])
        #expect(result.cuts == [0..<10, 0..<12])
    }

    /// Every limit, keeping the start or the end, of a cut beside a text piece, with the value or its cue on either
    /// side: wherever the text the call reads uncut hides the value, no piece of three or more of its characters is
    /// sent.
    @Test func noNeighbourPieceLeavesPartOfAValue() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let value = Array("482193")
        let fragments = (0...(value.count - 3)).map { String(value[$0..<($0 + 3)]) }
        let shapes: [(Int, Bool) -> [PrivacyRequestFilter.Piece]] = [
            { [.text("Your verification code is "), .cut("482193 expires in ten minutes.", limit: $0, keepingEnd: $1)] },
            { [.cut("Please note: 482193", limit: $0, keepingEnd: $1), .text(" is your verification code.")] },
            { [.text("482193 "), .cut("is your verification code. More text follows.", limit: $0, keepingEnd: $1)] },
            { [.cut("More text first. Your verification code is", limit: $0, keepingEnd: $1), .text(" 482193")] },
        ]
        for (index, shape) in shapes.enumerated() {
            let uncut = shape(Int.max, false).map { piece -> String in
                switch piece {
                case .text(let text), .cut(let text, _, _, _), .excerpt(let text, _, _, _, _): return text
                case .encoded(let encoded): return encoded.text
                }
            }.joined()
            let whole = try filter.filter(texts: [uncut], context: PrivacyFilterContext(config: config))
            let hidden = whole.texts.allSatisfy { !$0.contains(String(value)) }
            #expect(hidden, "shape \(index) is hidden when sent uncut")
            for keepingEnd in [false, true] {
                for limit in 0...uncut.utf16.count {
                    let result = try filter.filter(parts: [.pieces(shape(limit, keepingEnd))],
                                                   context: PrivacyFilterContext(config: config))
                    var rest = try #require(result.filtered.texts.first)
                    for placeholder in result.filtered.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "\u{0}") }
                    let left = fragments.filter { rest.contains($0) }
                    #expect(left.isEmpty, "shape \(index) limit \(limit) keepingEnd \(keepingEnd): \(rest)")
                }
            }
        }
    }

    /// A stored text's values are known to a cut by its entries, not only by its cues: a value it holds with no cue
    /// (an answer "It is [CODE_…]."), standing bare in a cut text, is kept whole, wherever the limit falls, on a context
    /// that has never seen it, exactly as when a text in the call cues it. The stored text is a part of its own, a piece
    /// of another part, or an excerpt of stored AI text.
    @Test func aStoredTextsValueIsKeptWholeWithOrWithoutItsCue() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let value = "482193"
        let id = PrivacyEncodedInputTests.id("CODE", value)
        let values = PrivacyValues([PrivacyValue(kind: "CODE", id: id, value: value)])
        let fragments = (0...(value.count - 3)).map { String(Array(value)[$0..<($0 + 3)]) }
        let cutText = "Reminder 482193 tail. More text follows here."
        let cue = "Your verification code is 482193."
        var compared = 0
        for stored in ["It is [CODE_\(id)].", "Your verification code is [CODE_\(id)]."] {
            let holders: [(String, PrivacyRequestFilter.Part)] = [
                ("a part", .encoded(PrivacyEncodedText(text: stored, values: values))),
                ("a piece", .pieces([.encoded(PrivacyEncodedText(text: stored, values: values))])),
                ("an excerpt", .pieces([.excerpt("\u{1}Memory\u{2} note. \(stored)", sources: ["Memory note. \(stored)"],
                                                 marks: PrivacyExcerptTests.marks, withheld: "", values: values)])),
            ]
            for (holding, holder) in holders {
                for keepingEnd in [false, true] {
                    for limit in 0...cutText.utf16.count {
                        let cutPart = PrivacyRequestFilter.Part.pieces([.cut(cutText, limit: limit, keepingEnd: keepingEnd)])
                        let label = "\(stored) as \(holding), limit \(limit) keepingEnd \(keepingEnd)"
                        let result = try filter.filter(parts: [holder, cutPart], context: PrivacyFilterContext(config: config))
                        var rest = try #require(result.filtered.texts.last)
                        for placeholder in result.filtered.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "\u{0}") }
                        #expect(fragments.allSatisfy { !rest.contains($0) }, "\(label): \(rest)")
                        // The cut kept is the one made when a text in the call cues the value.
                        let cued = try filter.filter(parts: [.text(cue), cutPart], context: PrivacyFilterContext(config: config))
                        #expect(result.cuts.last == cued.cuts.first, "\(label)")
                        compared += 1
                    }
                }
            }
        }
        #expect(compared == 2 * 3 * 2 * (cutText.utf16.count + 1))
    }

    /// A search page whose sources hold nearly the context's bound in links is cut, aligned and filtered, twice with
    /// different links: the dry run reads the sources on a copy it keeps nothing of, and the context keeps only what
    /// each page sends, so the second page fits as the first did.
    @Test func linkHeavyPagesDoNotPileUpInTheContext() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let context = PrivacyFilterContext(config: config)
        let perSource = config.context.maximumEntries / 21
        for page in 0..<2 {
            let results = (0..<20).map { number -> PrivacyRequestFilter.Piece in
                let links = (0..<perSource).map { "Open https://example.com/track?token=a1b2c3d4e5f6p\(page)r\(number)n\($0) now." }
                let body = "Hello kinkajou there. " + links.joined(separator: " ")
                return .excerpt("\u{1}Hello\u{2} kinkajou there.\u{2026}", sources: ["Notes \(number)", body],
                                marks: PrivacyExcerptTests.marks, withheld: "")
            }
            // A cut of a link-heavy text runs the dry run over its links too.
            let cutText = "Hello kinkajou there. " + (0..<perSource).map { "Open https://example.com/track?token=a1b2c3d4e5f6p\(page)c\($0) now." }
                .joined(separator: " ")
            let parts: [PrivacyRequestFilter.Part] = results.map { .pieces([$0]) } + [.pieces([.cut(cutText, limit: 15, keepingEnd: false)])]
            let result = try filter.filter(parts: parts, context: context)
            let withheld = result.withheld
            let sent = result.filtered.texts
            #expect(withheld == Array(repeating: false, count: 20))
            #expect(sent == Array(repeating: "Hello kinkajou there.\u{2026}", count: 20) + ["Hello kinkajou "])
            #expect(context.snapshot.byOriginal.isEmpty)
            #expect(context.snapshot.bySpread.isEmpty)
            #expect(context.snapshot.ids.isEmpty)
        }
    }

    /// A call past the context's bound throws and leaves the context as it was, its pieces included.
    @Test func failureLeavesTheContextUnchanged() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 1, maximumBytes: 1 << 20)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: ["Your verification code is 482193."], context: context)
        let before = context.snapshot
        #expect(throws: PrivacyFilterError.contextBound) {
            try filter.filter(parts: [.pieces([.cut("Password: Xk7/mQ2p9 and the code 482193.", limit: 30,
                                                    keepingEnd: false)])], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
        #expect(after.bytes == before.bytes)
    }

    /// One search page in one call: 20 results with seven sources each, every body 100,000 units that share a long
    /// prefix with the context's values, each result's excerpt found at every place of its body, and the context one
    /// entry short of its bound. One prepare and one dry run serve the page.
    @Test func searchPageStaysInsideTheBudget() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let body = String(repeating: "a09999 ", count: 14_285)
        let excerpt = "\u{2026}a09999 a09999 \u{1}a09999\u{2} a09999 a09999 a09999 a09999 a09999\u{2026}"
        let results = (0..<20).map { number -> PrivacyRequestFilter.Piece in
            let sources = ["msg\(number)@example.com", "Notes \(number)", "Sam <sam@example.com>", "Alex <alex@example.com>",
                           "", "invoice.pdf", body]
            return .excerpt(excerpt, sources: sources, marks: PrivacyExcerptTests.marks, withheld: "")
        }
        var result: PrivacyRequestFilter.FilteredParts?
        let elapsed = try ContinuousClock().measure {
            result = try filter.filter(parts: results.map { .json(PrivacyRequestFilter.Pieces(pieces: [$0]), structural: []) },
                                       context: context)
        }
        #if DEBUG
        let budget = Duration.seconds(60)
        #else
        let budget = Duration.seconds(5)
        #endif
        let withheld = result?.withheld
        #expect(elapsed < budget)
        #expect(withheld == Array(repeating: false, count: 20))
    }
}
