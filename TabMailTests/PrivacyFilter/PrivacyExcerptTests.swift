/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// An excerpt cut and marked where the detectors do not run (SQLite's `snippet()`), aligned with the source it came
/// from: `alignedExcerpt` and the shared `excerpts` vectors. Serialized, so the timing runs on its own.
@Suite(.serialized)
struct PrivacyExcerptTests {
    static let marks = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "\u{2}", ellipsis: "\u{2026}")

    /// Each vector: the excerpt sent (or withheld), the scan-only texts it is filtered with (the sources join them),
    /// and the result filtered that way holds none of the vector's values.
    @Test func excerptsVectors() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let root = try #require(json as? [String: Any])
        let vectors = try #require(root["excerpts"] as? [[String: Any]])
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let contextTexts = try #require(vector["contextTexts"] as? [String], "\(name)")
            let sources = try #require(vector["sources"] as? [String], "\(name)")
            let excerpt = try #require(vector["excerpt"] as? String, "\(name)")
            let scanOnly = try #require(vector["scanOnly"] as? [String], "\(name)")
            let wanted = vector["result"] as? String
            let absent = try #require(vector["absent"] as? [String], "\(name)")
            let context = PrivacyFilterContext(config: config)
            if !contextTexts.isEmpty { _ = try filter.filter(texts: contextTexts, context: context) }
            let cut = try filter.alignedExcerpt(excerpt, sources: sources, marks: Self.marks, scanOnly: scanOnly,
                                                context: context)
            #expect(cut?.text == wanted, "\(name)")
            guard let cut else { continue }
            #expect(cut.scanOnly == scanOnly + sources, "\(name)")
            let filtered = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context)
            let sent = try #require(filtered.texts.first, "\(name)")
            for value in absent { #expect(!sent.contains(value), "\(name): \(value)") }
        }
    }

    private final class Token {}

    /// The alignment reads the context and leaves it as it was.
    @Test func excerptChangesNoContext() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [PrivacyCutTests.cue], context: context)
        let before = context.snapshot
        let cut = try filter.alignedExcerpt("…Reminder: 739104 \u{1}expires\u{2} soon.",
                                            sources: ["Password: Xk7/mQ2p9 and Reminder: 739104 expires soon."],
                                            marks: Self.marks, scanOnly: ["Your code is 739104."], context: context)
        #expect(cut != nil)
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.tags == before.tags)
        #expect(after.bytes == before.bytes)
    }

    /// An excerpt whose source holds more values than the context's bound is aligned and sent: the context keeps only
    /// the value the excerpt sends, so it stays inside the bound.
    @Test func excerptOfMoreValuesThanTheBoundIsSent() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 1, maximumBytes: 1 << 20)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let aligned = try #require(try filter.alignedExcerpt("…your verification code is \u{1}482193\u{2}.",
                                                             sources: ["Password: Xk7/mQ2p9 and your verification code is 482193."],
                                                             marks: Self.marks, scanOnly: [], context: context))
        #expect(context.snapshot.byOriginal.isEmpty)
        let sent = try filter.filter(texts: [aligned.text], scanOnly: aligned.scanOnly, context: context)
        let placeholder = try #require(sent.written.first)
        #expect(sent.texts == ["…your verification code is \(placeholder.text)."])
        let map = context.snapshot
        #expect(Array(map.byOriginal.keys) == [Array("482193".utf16)])
    }

    /// Match marks the deletion keeps, either one of the two (they could be read as source text), an ellipsis that is
    /// not one UTF-16 unit or that the deletion removes (the cut edges would be lost), or an excerpt that is only marks is withheld; a usable one is sent as source text without
    /// its marks, with the caller's scan-only texts before the sources.
    @Test func unusableMarksOrNoTextWithhold() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let context = PrivacyFilterContext(config: config)
        let visible = PrivacyRequestFilter.ExcerptMarks(open: "[", close: "]", ellipsis: "\u{2026}")
        let visibleMarks = try filter.alignedExcerpt("[Hello] there", sources: ["[Hello] there"], marks: visible,
                                                     scanOnly: [], context: context)
        #expect(visibleMarks == nil)
        let visibleClose = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "]", ellipsis: "\u{2026}")
        let visibleCloseMark = try filter.alignedExcerpt("\u{1}Hello] there", sources: ["Hello] there"],
                                                         marks: visibleClose, scanOnly: [], context: context)
        #expect(visibleCloseMark == nil)
        let visibleOpen = PrivacyRequestFilter.ExcerptMarks(open: "[", close: "\u{2}", ellipsis: "\u{2026}")
        let visibleOpenMark = try filter.alignedExcerpt("[Hello\u{2} there", sources: ["[Hello there"],
                                                        marks: visibleOpen, scanOnly: [], context: context)
        #expect(visibleOpenMark == nil)
        let wide = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "\u{2}", ellipsis: "\u{1F600}")
        let wideEllipsis = try filter.alignedExcerpt("\u{1}Hello\u{2} there", sources: ["Hello there"], marks: wide,
                                                     scanOnly: [], context: context)
        #expect(wideEllipsis == nil)
        let deletedEllipsis = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "\u{2}", ellipsis: "\u{3}")
        let deletedEllipsisMark = try filter.alignedExcerpt("\u{1}Hello\u{2} there", sources: ["Hello there"],
                                                            marks: deletedEllipsis, scanOnly: [], context: context)
        #expect(deletedEllipsisMark == nil)
        let onlyMarks = try filter.alignedExcerpt("…\u{1}\u{2}…", sources: ["Hello there"], marks: Self.marks,
                                                  scanOnly: [], context: context)
        #expect(onlyMarks == nil)
        let sent = try filter.alignedExcerpt("\u{1}Hello\u{2} there", sources: ["Hello there"], marks: Self.marks,
                                             scanOnly: ["Hi"], context: context)
        #expect(sent == PrivacyRequestFilter.Cut(text: "Hello there", scanOnly: ["Hi", "Hello there"]))
    }

    /// Every window SQLite could cut from a text with codes, passwords and links (each run of up to its token count,
    /// from a token's start to a token's end or the text's end, with the first, middle or last token marked and every
    /// other token of the same text, or with a two-token phrase marked), aligned
    /// and filtered in one call as an `.excerpt` piece, holds no piece of four or more characters of any value the whole text
    /// hides, outside its placeholders.
    @Test func noExcerptLeavesPartOfAValue() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let text = "Hello there. Your verification code is 482193. Later: 482193 again. See "
            + "https://example.com/page?ref=482193 and https://example.com/t?uid=8f3a9c2e71b4d605 here. "
            + "[Open your file](https://example.com/f\\;jsessionid=1A2B3C?uid=8f3a9c2e71b4d605) then. "
            + "Password: Xk7/mQ2p9 done. Password: QzKmbTrwPLsx end."
        let whole = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [text], context: whole)
        let originals = whole.snapshot.byOriginal.keys.map { String(decoding: $0, as: UTF16.self) }
        #expect(originals.count >= 6)
        let pieces = Set(originals.flatMap { original -> [String] in
            let units = Array(original.utf16)
            guard units.count >= 4 else { return [original] }
            return (0...(units.count - 4)).map { String(decoding: units[$0..<($0 + 4)], as: UTF16.self) }
        })
        // Tokens as SQLite's unicode61 tokenizer reads them: runs of letters and digits.
        let units = Array(text.utf16)
        var tokens: [Range<Int>] = []
        var offset = 0
        for scalar in text.unicodeScalars {
            let width = scalar.utf16.count
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                if let last = tokens.last, last.upperBound == offset { tokens[tokens.count - 1] = last.lowerBound..<(offset + width) }
                else { tokens.append(offset..<(offset + width)) }
            }
            offset += width
        }
        func string(_ range: Range<Int>) -> String { String(decoding: units[range], as: UTF16.self) }
        var sentCount = 0
        for first in tokens.indices {
            for last in first..<min(first + SearchConfig.snippetTokens, tokens.count) {
                let start = first == 0 ? 0 : tokens[first].lowerBound
                let end = last == tokens.count - 1 ? units.count : tokens[last].upperBound
                // Each marking: the marked runs of tokens, as token index ranges, in order.
                var markings = Set([first, (first + last) / 2, last]).map { marked in
                    (first...last).filter { string(tokens[$0]).lowercased() == string(tokens[marked]).lowercased() }.map { $0...$0 }
                }
                if last > first { markings.append([first...(first + 1)]) }
                for marking in markings {
                    var excerpt = first == 0 ? "" : "\u{2026}"
                    var offset = start
                    for run in marking {
                        excerpt += string(offset..<tokens[run.lowerBound].lowerBound) + "\u{1}"
                            + string(tokens[run.lowerBound].lowerBound..<tokens[run.upperBound].upperBound) + "\u{2}"
                        offset = tokens[run.upperBound].upperBound
                    }
                    excerpt += string(offset..<end) + (last == tokens.count - 1 ? "" : "\u{2026}")
                    let context = PrivacyFilterContext(config: config)
                    let piece = PrivacyRequestFilter.Piece.excerpt(excerpt, sources: [text], marks: Self.marks, withheld: "")
                    let result = try filter.filter(parts: [.pieces([piece])], context: context)
                    guard result.withheld == [false] else { continue }
                    sentCount += 1
                    var rest = try #require(result.filtered.texts.first)
                    for placeholder in result.filtered.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "\u{0}") }
                    let left = pieces.filter { rest.contains($0) }
                    #expect(left.isEmpty, "\(excerpt) -> \(rest)")
                }
            }
        }
        // Most windows are sent: withholding is for an excerpt with nothing outside a protected range.
        #expect(sentCount > tokens.count * 2)
    }

    /// An alignment and its filter call with the context one entry short of its bound, against about 100,000
    /// characters that hold no value but share a long prefix with thousands, with an excerpt that aligns at every
    /// one of them: both finish inside the limit.
    @Test func hostileExcerptAndFilterStayInsideTheBudget() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let source = String(repeating: "a09999 ", count: 14_285)
        let excerpt = "\u{2026}a09999 a09999 \u{1}a09999\u{2} a09999 a09999 a09999 a09999 a09999\u{2026}"
        var sent: [String] = []
        let elapsed = try ContinuousClock().measure {
            let aligned = try filter.alignedExcerpt(excerpt, sources: [source], marks: Self.marks, scanOnly: [],
                                                    context: context)
            let cut = try #require(aligned)
            sent = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context).texts
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        let unmarked = excerpt.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{2}", with: "")
        #expect(elapsed < budget)
        #expect(sent.first == unmarked)
    }

    /// The same against about 100,000 characters where every period holds a code and its cue, with an excerpt that
    /// aligns at every period and starts and ends inside one: the union of the places' ranges and the edge moves
    /// finish inside the limit, and the excerpt keeps only what lies between two codes.
    @Test func hostileExcerptWithRangesStaysInsideTheBudget() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let source = String(repeating: "Code: 482 193. ", count: 6_666)
        let excerpt = "\u{2026}482 193. \u{1}Code\u{2}: 482 193. \u{1}Code\u{2}: 482\u{2026}"
        var cut: PrivacyRequestFilter.Cut?
        var sent: [String] = []
        let elapsed = try ContinuousClock().measure {
            cut = try filter.alignedExcerpt(excerpt, sources: [source], marks: Self.marks, scanOnly: [], context: context)
            if let cut { sent = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context).texts }
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        let text = cut?.text
        let leaked = sent.contains { $0.contains("482") }
        #expect(elapsed < budget)
        #expect(text == "\u{2026}. Code: 482 193. \u{2026}")
        #expect(!leaked)
    }

    /// The same with the shapes that make a search for visible marks slow: a column of 100,000 units of brackets and
    /// punctuation sent whole, and a window holding a long run of the source's brackets between two terms, which
    /// repeats through the source: each is found in time linear in the source, and sent as its source text.
    @Test func hostileBracketShapesStayInsideTheBudget() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let column = String(repeating: "[,", count: 50_000) + "x"
        let markedColumn = String(repeating: "[,", count: 50_000) + "\u{1}x\u{2}"
        let gap = String(repeating: ",,[", count: 33_000)
        let source = "a[b[c[d x" + gap + " y[z"
        let window = "\u{2026}c[d \u{1}x\u{2}" + gap + " y\u{2026}"
        let periodic = "\u{2026}" + String(repeating: ",,[", count: 1_000) + "\u{2026}"
        var sent: [String?] = []
        let elapsed = try ContinuousClock().measure {
            for (excerpt, text) in [(markedColumn, column), (window, source), (periodic, source)] {
                sent.append(try filter.alignedExcerpt(excerpt, sources: [text], marks: Self.marks, scanOnly: [],
                                                      context: context)?.text)
            }
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        let wanted: [String?] = [column, "\u{2026}c[d x" + gap + " y\u{2026}", periodic]
        #expect(elapsed < budget)
        #expect(sent == wanted)
    }
}
