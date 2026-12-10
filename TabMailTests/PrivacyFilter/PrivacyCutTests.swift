/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Cuts that never leave part of a hidden value: `safeCut` on real-value text, `placeholderSafeCut` on filtered text,
/// and the shared `cuts` vectors.
struct PrivacyCutTests {
    static let cue = "Your verification code is 482193."

    static func engine() throws -> (config: PrivacyFilterConfig, filter: PrivacyRequestFilter) {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        return (config, try PrivacyRequestFilter(config: config))
    }

    // MARK: - safeCut

    @Test func cutsVectors() throws {
        let (config, filter) = try Self.engine()
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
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
            let context = PrivacyFilterContext(config: config)
            if !contextTexts.isEmpty { _ = try filter.filter(texts: contextTexts, context: context) }
            let cut = try filter.safeCut(text, limit: limit, keepingEnd: keepingEnd, scanOnly: scanOnly, context: context)
            #expect(cut == wanted, "\(name)")
        }
    }

    private final class Token {}

    /// A cut on a character boundary: never inside a surrogate pair or between a letter and its combining mark.
    @Test func cutLandsOnACharacterBoundary() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        let emoji = "ab\u{1F600}cd"
        let start = try filter.safeCut(emoji, limit: 3, context: context)
        let end = try filter.safeCut(emoji, limit: 3, keepingEnd: true, context: context)
        let accented = try filter.safeCut("e\u{301}xyz", limit: 1, context: context)
        #expect(start == "ab")
        #expect(end == "cd")
        #expect(accented == "")
    }

    /// Deletion is made before the cut, so the limit counts the text as it is sent.
    @Test func cutReadsTheTextAfterDeletion() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        let within = try filter.safeCut("a\u{1}b", limit: 10, context: context)
        let over = try filter.safeCut("a\u{1}bcd", limit: 3, context: context)
        #expect(within == "ab")
        #expect(over == "abc")
    }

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

    /// A cut over the context's bound fails closed with the filter's error.
    @Test func cutPastTheBoundThrows() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 1, maximumBytes: 1 << 20)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        #expect(throws: PrivacyFilterError.contextBound) {
            try filter.safeCut("Password: Xk7/mQ2p9 and your verification code is 482193.", limit: 10, context: context)
        }
    }

    /// Wherever the limit falls, keeping the start or the end, the cut text filtered with the same context and sources
    /// holds no digit outside its placeholders: no value, and no part of one, is left.
    @Test func noCutLeavesPartOfAValue() throws {
        let (config, filter) = try Self.engine()
        let text = "Hello there. Your verification code is 482193. Later: 482193 again. See "
            + "https://example.com/page?ref=482193 and https://example.com/t?uid=8f3a9c2e71b4d605 here. Password: Xk7/mQ2p9 done."
        let scanOnly = ["Your code is 482193"]
        for keepingEnd in [false, true] {
            for limit in 0...text.utf16.count {
                let context = PrivacyFilterContext(config: config)
                let cut = try filter.safeCut(text, limit: limit, keepingEnd: keepingEnd, scanOnly: scanOnly, context: context)
                let filtered = try filter.filter(texts: [cut], scanOnly: scanOnly, context: context)
                var rest = try #require(filtered.texts.first)
                for placeholder in filtered.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "") }
                let digits = rest.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
                #expect(digits.isEmpty, "limit \(limit) keepingEnd \(keepingEnd): \(rest)")
                #expect(cut.utf16.count <= limit)
            }
        }
    }

    // MARK: - placeholderSafeCut

    static let placeholder = PrivacyPlaceholder(kind: "CODE", tag: "h318h", site: nil)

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

    /// A text within the limit is unchanged and carries every written placeholder it holds.
    @Test func placeholderCutWithinTheLimitKeepsTheText() {
        let other = PrivacyPlaceholder(kind: "CODE", tag: "k2m9q", site: nil)
        let text = "Code \(Self.placeholder.text) now"
        let result = PrivacyRequestFilter.placeholderSafeCut(text, limit: 100, written: [Self.placeholder, other])
        #expect(result.text == text)
        #expect(result.kept == [Self.placeholder])
    }

    /// The placeholder-safe cut also lands on a character boundary.
    @Test func placeholderCutLandsOnACharacterBoundary() {
        let result = PrivacyRequestFilter.placeholderSafeCut("ab\u{1F600}cd", limit: 3, written: [])
        #expect(result.text == "ab")
    }
}
