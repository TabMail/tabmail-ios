/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Cuts that never leave part of a hidden value: `safeCut` on real-value text, `placeholderSafeCut` on filtered text,
/// and the shared `cuts` vectors. Serialized, so the timing runs on its own.
@Suite(.serialized)
struct PrivacyCutTests {
    static let cue = "Your verification code is 482193."

    static func engine() throws -> (config: PrivacyFilterConfig, filter: PrivacyRequestFilter) {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        return (config, try PrivacyRequestFilter(config: config))
    }

    // MARK: - safeCut

    /// Each vector: the cut text, the scan-only texts it is filtered with (the uncut text joins them when it was cut),
    /// and the cut text filtered that way holds none of the vector's values.
    @Test func cutsVectors() throws {
        let (config, filter) = try Self.engine()
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let root = try #require(json as? [String: Any])
        let vectors = try #require(root["cuts"] as? [[String: Any]])
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let contextTexts = try #require(vector["contextTexts"] as? [String], "\(name)")
            let text = try #require(vector["text"] as? String, "\(name)")
            let scanOnly = try #require(vector["scanOnly"] as? [String], "\(name)")
            let limit = try #require(vector["limit"] as? Int, "\(name)")
            let keepingEnd = try #require(vector["keepingEnd"] as? Bool, "\(name)")
            let wanted = try #require(vector["cut"] as? String, "\(name)")
            let absent = try #require(vector["absent"] as? [String], "\(name)")
            let context = PrivacyFilterContext(config: config)
            if !contextTexts.isEmpty { _ = try filter.filter(texts: contextTexts, context: context) }
            let cut = try filter.safeCut(text, limit: limit, keepingEnd: keepingEnd, scanOnly: scanOnly, context: context)
            let sentCount = PrivacyTextDeletion.delete(from: text, config: config.deletion).utf16.count
            let wantedScanOnly = sentCount > limit ? scanOnly + [text] : scanOnly
            #expect(cut.text == wanted, "\(name)")
            #expect(cut.scanOnly == wantedScanOnly, "\(name)")
            let filtered = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context)
            let sent = try #require(filtered.texts.first, "\(name)")
            for value in absent { #expect(!sent.contains(value), "\(name): \(value)") }
        }
    }

    private final class Token {}

    /// The cut reads the context and leaves it as it was, the values its scan-only texts and the text yield included.
    @Test func cutChangesNoContext() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.cue], context: context)
        let before = context.snapshot
        _ = try filter.safeCut("Password: Xk7/mQ2p9 and Reminder: 482193 expires soon.", limit: 20,
                               scanOnly: ["Your code is 739104."], context: context)
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.tags == before.tags)
        #expect(after.bytes == before.bytes)
    }

    /// A text holding more values than the context's bound is cut: the cut reads them on a copy it keeps nothing of,
    /// and filtering what it returns keeps only what that sends, so the bound is never reached.
    @Test func cutOfMoreValuesThanTheBoundIsSent() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 1, maximumBytes: 1 << 20)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let cut = try filter.safeCut("Password: Xk7/mQ2p9 and your verification code is 482193.", limit: 10, context: context)
        #expect(context.snapshot.byOriginal.isEmpty)
        let sent = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context)
        #expect(sent.texts == [""])
        #expect(context.snapshot.byOriginal.isEmpty)
    }

    /// Wherever the limit falls, keeping the start or the end, the text cut and filtered in one call as a `.cut` piece
    /// (with no other source) holds no piece of four or more characters of any value the whole text hides, outside its placeholders.
    @Test func noCutLeavesPartOfAValue() throws {
        let (config, filter) = try Self.engine()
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
        for keepingEnd in [false, true] {
            for limit in 0...text.utf16.count {
                let context = PrivacyFilterContext(config: config)
                let result = try filter.filter(parts: [.pieces([.cut(text, limit: limit, keepingEnd: keepingEnd)])],
                                               context: context)
                var rest = try #require(result.filtered.texts.first)
                for placeholder in result.filtered.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "\u{0}") }
                let left = pieces.filter { rest.contains($0) }
                #expect(left.isEmpty, "limit \(limit) keepingEnd \(keepingEnd): \(rest)")
                let kept = try #require(result.cuts.first)
                #expect(kept.count <= limit)
            }
        }
    }

    /// A cut and its filter call with the context one entry short of its bound, against about 100,000 characters
    /// that hold no value but share a long prefix with thousands: both finish inside the limit.
    @Test func hostileCutAndFilterStayInsideTheBudget() throws {
        let (config, filter) = try Self.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let text = String(repeating: "a09999 ", count: 14_285)
        var sent: [String] = []
        let elapsed = try ContinuousClock().measure {
            let cut = try filter.safeCut(text, limit: 50_000, context: context)
            sent = try filter.filter(texts: [cut.text], scanOnly: cut.scanOnly, context: context).texts
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        let length = sent.first?.utf16.count ?? 0
        #expect(elapsed < budget)
        #expect(length <= 50_000)
    }

    // MARK: - placeholderSafeCut

    static let placeholder = PrivacyPlaceholder(kind: "CODE", tag: "h318h", site: nil)
    static let other = PrivacyPlaceholder(kind: "LINK", tag: "k2m9q", site: "example.com")

    /// A placeholder is kept whole or dropped whole, and only the kept ones are carried.
    @Test func placeholderIsKeptOrDroppedWhole() {
        let text = "Code \(Self.placeholder.text) now"
        let inside = 8
        let start = PrivacyRequestFilter.placeholderSafeCut(text, limit: inside, written: [Self.placeholder])
        #expect(start.text == "Code ")
        #expect(start.kept.isEmpty)
        let end = PrivacyRequestFilter.placeholderSafeCut(text, limit: inside, keepingEnd: true, written: [Self.placeholder])
        #expect(end.text == " now")
        #expect(end.kept.isEmpty)
        let whole = PrivacyRequestFilter.placeholderSafeCut(text, limit: text.utf16.count - 2, written: [Self.placeholder])
        #expect(whole.text == "Code \(Self.placeholder.text) n")
        #expect(whole.kept == [Self.placeholder])
    }

    /// A text within the limit is unchanged and carries every written placeholder it holds, in the order given.
    @Test func placeholderCutWithinTheLimitKeepsTheText() {
        let text = "Open \(Self.placeholder.text) and \(Self.other.text) now"
        let result = PrivacyRequestFilter.placeholderSafeCut(text, limit: 1000, written: [Self.other, Self.placeholder])
        #expect(result.text == text)
        #expect(result.kept == [Self.other, Self.placeholder])
        let absent = PrivacyPlaceholder(kind: "CODE", tag: "z7z7z", site: nil)
        let none = PrivacyRequestFilter.placeholderSafeCut(text, limit: 1000, written: [absent])
        #expect(none.kept.isEmpty)
    }

    /// A stray bracket before a placeholder does not hide it: the placeholder is still kept or dropped whole.
    @Test func placeholderAfterAStrayBracketIsKeptOrDroppedWhole() {
        let text = "[See \(Self.placeholder.text) now"
        let start = PrivacyRequestFilter.placeholderSafeCut(text, limit: 8, written: [Self.placeholder])
        #expect(start.text == "[See ")
        #expect(start.kept.isEmpty)
        let end = PrivacyRequestFilter.placeholderSafeCut(text, limit: 8, keepingEnd: true, written: [Self.placeholder])
        #expect(end.text == " now")
        #expect(end.kept.isEmpty)
        let within = PrivacyRequestFilter.placeholderSafeCut(text, limit: 1000, written: [Self.placeholder])
        #expect(within.kept == [Self.placeholder])
    }

    /// A placeholder at the very start or end of the kept text is carried.
    @Test func placeholderAtTheWindowEdgeIsCarried() {
        let within = "\(Self.placeholder.text) and \(Self.other.text)"
        let whole = PrivacyRequestFilter.placeholderSafeCut(within, limit: 1000, written: [Self.placeholder, Self.other])
        #expect(whole.kept == [Self.placeholder, Self.other])
        let adjacent = Self.placeholder.text + Self.other.text + " end"
        let start = PrivacyRequestFilter.placeholderSafeCut(adjacent, limit: Self.placeholder.text.utf16.count + 3,
                                                            written: [Self.placeholder, Self.other])
        #expect(start.text == Self.placeholder.text)
        #expect(start.kept == [Self.placeholder])
        let mirrored = "start " + Self.placeholder.text + Self.other.text
        let end = PrivacyRequestFilter.placeholderSafeCut(mirrored, limit: Self.other.text.utf16.count + 3, keepingEnd: true,
                                                          written: [Self.placeholder, Self.other])
        #expect(end.text == Self.other.text)
        #expect(end.kept == [Self.other])
    }

    /// Keeping the end, a cut moved to a placeholder's end before a combining mark moves on past the mark.
    @Test func placeholderCutKeepingTheEndSnapsPastACombiningMark() {
        let text = "pre \(Self.placeholder.text)\u{301} more"
        let result = PrivacyRequestFilter.placeholderSafeCut(text, limit: 10, keepingEnd: true, written: [Self.placeholder])
        #expect(result.text == " more")
        #expect(result.kept.isEmpty)
    }

    /// A placeholder written twice and kept twice is carried once.
    @Test func placeholderKeptTwiceIsCarriedOnce() {
        let text = "A \(Self.placeholder.text) then B \(Self.placeholder.text) end"
        let result = PrivacyRequestFilter.placeholderSafeCut(text, limit: 1000, written: [Self.placeholder])
        #expect(result.kept == [Self.placeholder])
    }

    /// A placeholder written twice is carried when one copy is kept whole.
    @Test func placeholderKeptOnceIsCarried() {
        let text = "A \(Self.placeholder.text) then B \(Self.placeholder.text) end"
        let limit = text.utf16.count - 8
        let result = PrivacyRequestFilter.placeholderSafeCut(text, limit: limit, written: [Self.placeholder])
        #expect(result.text == "A \(Self.placeholder.text) then B ")
        #expect(result.kept == [Self.placeholder])
    }

    /// A placeholder followed by a combining mark is still found and carried.
    @Test func placeholderBeforeACombiningMarkIsCarried() {
        let text = "Password: \(Self.placeholder.text)\u{301} more"
        let within = PrivacyRequestFilter.placeholderSafeCut(text, limit: 1000, written: [Self.placeholder])
        #expect(within.kept == [Self.placeholder])
        let cut = PrivacyRequestFilter.placeholderSafeCut(text, limit: text.utf16.count - 2, written: [Self.placeholder])
        #expect(cut.kept == [Self.placeholder])
    }

    /// A written placeholder longer than the text, and a text of brackets alone, are handled.
    @Test func placeholderCutOnShortOrBracketText() {
        let short = PrivacyRequestFilter.placeholderSafeCut("ab", limit: 1, written: [Self.other])
        #expect(short.text == "a")
        #expect(short.kept.isEmpty)
        let brackets = PrivacyRequestFilter.placeholderSafeCut("[[]]][", limit: 3, written: [Self.placeholder])
        #expect(brackets.text == "[[]")
        #expect(brackets.kept.isEmpty)
    }

    /// The placeholder-safe cut also lands on a character boundary.
    @Test func placeholderCutLandsOnACharacterBoundary() {
        let result = PrivacyRequestFilter.placeholderSafeCut("ab\u{1F600}cd", limit: 3, written: [])
        #expect(result.text == "ab")
    }

    /// 4096 written placeholders (the context's bound) against about 100,000 units of placeholders, open brackets or
    /// one long bracketed run: each cut is one pass and finishes inside the limit.
    @Test(arguments: [0, 1, 2])
    func hostilePlaceholderCutStaysInsideTheBudget(_ shape: Int) throws {
        let written = (0..<4096).map { PrivacyPlaceholder(kind: "CODE", tag: String(format: "t%04d", $0), site: nil) }
        let text: String
        switch shape {
        case 0: text = String(repeating: written.map(\.text).joined(separator: " "), count: 2)
        case 1: text = String(repeating: "[", count: 100_000)
        default: text = "[" + String(repeating: "a", count: 100_000) + "]"
        }
        var kept: [PrivacyPlaceholder] = []
        let elapsed = ContinuousClock().measure {
            kept = PrivacyRequestFilter.placeholderSafeCut(text, limit: 20_000, written: written).kept
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        #expect(elapsed < budget)
        #expect(shape != 0 || !kept.isEmpty)
    }
}
