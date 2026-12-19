/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import CryptoKit
import Foundation
import Testing
@testable import TabMail

/// The shared vectors: the same file runs in every app that has the filter, against the same config bytes, so the
/// apps write, check and restore placeholders identically.
struct PrivacyFilterVectorTests {
    struct Vectors: Decodable {
        struct Deletion: Decodable {
            let name: String
            let input: String?
            let inputUTF16: [UInt16]?
            let output: String
        }
        struct Site: Decodable {
            let host: String
            let site: String?
        }
        struct Placeholder: Decodable {
            let kind: String
            let id: String
            let site: String?
            /// The written spelling, given in the placeholder vectors only.
            let text: String?
        }
        struct Answer: Decodable {
            let name: String
            let answer: String
            let carried: [Placeholder]
            let issuedIds: [String]
            let exact: [[Int]]
            let unresolved: Bool
        }
        struct Detection: Decodable {
            struct Found: Decodable {
                let kind: String
                /// UTF-16 offsets in the text after deletion.
                let span: [Int]
                let evidence: [Int]
                let original: String
                let site: String?
                let spread: String?
            }
            let name: String
            let input: String
            let detections: [Found]
        }
        /// HTML through the app's converter, then detection: kinds and originals only, since each app's converter
        /// writes its own text.
        struct HTMLDetection: Decodable {
            struct Found: Decodable {
                let kind: String
                let original: String
            }
            let name: String
            let html: String
            let detections: [Found]
        }
        let configSHA256: String
        let deletion: [Deletion]
        let site: [Site]
        let placeholders: [Placeholder]
        let answers: [Answer]
        let detection: [Detection]
        /// A whole request through the filter: each written placeholder appears as `{n}`, n counting placeholders in
        /// first-written order; offsets are `[text, offset in, offset out]`.
        struct RequestFilter: Decodable {
            struct Written: Decodable {
                let kind: String
                let original: String
                let site: String?
            }
            let name: String
            let texts: [String]
            let scanOnly: [String]
            let filtered: [String]
            let written: [Written]
            let offsets: [[Int]]
            /// The context's byte count after the call, where a vector pins it: the UTF-8 bytes of the values the
            /// search is built from (links and originals do not count).
            let contextBytes: Int?
        }
        let htmlDetection: [HTMLDetection]
        let requestFilter: [RequestFilter]
        /// A request's texts through the filter, then a model answer written with `{n}` for placeholder n's written
        /// spelling, `{n-}` for its site-less spelling, `{n:k}` for its first k UTF-16 units and `{n@site}` for its tag
        /// under another site; `restored` is nil for an unresolved answer. A JSON answer is compared decoded.
        struct Restore: Decodable {
            let name: String
            let texts: [String]
            /// Texts read for values but not sent; none when absent.
            let scanOnly: [String]?
            let answer: String
            let restored: String?
            let json: Bool?
        }
        let restore: [Restore]
        /// The id each value stands under with `key` (hex).
        struct KeyedIds: Decodable {
            struct Case: Decodable {
                let name: String
                let kind: String
                let value: String
                let id: String
            }
            let key: String
            let cases: [Case]
        }
        let keyedIds: KeyedIds
        /// The tokens a text holds as written, and whether it holds a token-shaped run.
        struct Grammar: Decodable {
            let name: String
            let text: String
            let tokens: [Placeholder]
            let shaped: Bool
        }
        let idGrammar: [Grammar]
    }

    private final class Token {}

    static func vectors() throws -> Vectors {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    static func placeholder(_ vector: Vectors.Placeholder) -> PrivacyPlaceholder {
        PrivacyPlaceholder(kind: vector.kind, id: vector.id, site: vector.site)
    }

    /// The vectors were written for exactly these config bytes; a changed config fails here, never in a vector.
    @Test func vectorsMatchTheBundledConfig() throws {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        let recorded = try Self.vectors().configSHA256
        #expect(digest == recorded)
    }

    /// How many surrogate code units in `units` are not part of a lead-trail pair.
    static func loneSurrogates(in units: [UInt16]) -> Int {
        var count = 0, index = 0
        while index < units.count {
            if UTF16.isLeadSurrogate(units[index]), index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
                index += 2
                continue
            }
            if UTF16.isLeadSurrogate(units[index]) || UTF16.isTrailSurrogate(units[index]) { count += 1 }
            index += 1
        }
        return count
    }

    /// The deletion's expected output for a shared vector's units on iOS, worked out from the units: a pair kept, a
    /// lone surrogate as U+FFFD (kept), any other unit deleted when a configured range holds it.
    static func swiftOutput(units: [UInt16], deleted config: PrivacyFilterConfig.Deletion) -> String {
        var kept: [UInt16] = [], index = 0
        while index < units.count {
            let unit = units[index]
            if UTF16.isLeadSurrogate(unit), index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
                kept += [unit, units[index + 1]]
                index += 2
                continue
            }
            if UTF16.isLeadSurrogate(unit) || UTF16.isTrailSurrogate(unit) {
                kept.append(0xFFFD)
            } else if !config.codePointRanges.contains(where: { UInt32(unit) >= $0[0] && UInt32(unit) <= $0[1] }) {
                kept.append(unit)
            }
            index += 1
        }
        return String(decoding: kept, as: UTF16.self)
    }

    @Test func deletion() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().deletion
        for vector in try Self.vectors().deletion {
            if let units = vector.inputUTF16 {
                // The shared vector's units as a Swift String holds them: an unpaired surrogate reads as U+FFFD, which
                // is kept (the backend keeps it too), so the expected text has U+FFFD where the vector deletes one.
                let expected = Array(Self.swiftOutput(units: units, deleted: config).utf16)
                // The expectation is the shared one with U+FFFD in place of each deleted unpaired surrogate.
                let expectedWithoutReplacement = expected.filter { $0 != 0xFFFD }
                #expect(expectedWithoutReplacement == Array(vector.output.utf16), "\(vector.name)")
                let decoded = String(decoding: units, as: UTF16.self)
                let bridged = NSString(characters: units, length: units.count) as String
                for input in [decoded, bridged] {
                    let output = Array(PrivacyTextDeletion.delete(from: input, config: config).utf16)
                    let lone = Self.loneSurrogates(in: output)
                    #expect(lone == 0, "\(vector.name)")
                    #expect(output == expected, "\(vector.name)")
                }
            } else {
                let input = try #require(vector.input)
                let output = PrivacyTextDeletion.delete(from: input, config: config)
                #expect(output == vector.output, "\(vector.name)")
            }
        }
    }

    @Test func site() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().site
        for vector in try Self.vectors().site {
            let site = PrivacySite.site(forHost: vector.host, config: config)
            #expect(site == vector.site, "\(vector.host)")
        }
    }

    @Test func placeholderSpelling() throws {
        for vector in try Self.vectors().placeholders {
            let expected = try #require(vector.text)
            let text = Self.placeholder(vector).text
            #expect(text == expected)
        }
    }

    /// Each value's id under the vectors' key, which is also the tests' key.
    @Test func keyedIds() throws {
        let vectors = try Self.vectors().keyedIds
        let hex = Array(vectors.key.utf8)
        let bytes = try stride(from: 0, to: hex.count, by: 2).map { index in
            try #require(UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16))
        }
        let key = try #require(PrivacyKey(bytes: Data(bytes)))
        #expect(key == PrivacyKey.test)
        for vector in vectors.cases {
            #expect(key.id(kind: vector.kind, value: Array(vector.value.utf16)) == vector.id, "\(vector.name)")
        }
    }

    /// The tokens each text holds, in order, and whether it holds a token-shaped run.
    @Test func idGrammar() throws {
        let patterns = try PrivacyPlaceholderPatterns(config: try PrivacyFilterConfigTests.bundledConfig())
        for vector in try Self.vectors().idGrammar {
            let tokens = patterns.tokens(in: vector.text).map(\.placeholder)
            #expect(tokens == vector.tokens.map(Self.placeholder), "\(vector.name)")
            let range = NSRange(location: 0, length: (vector.text as NSString).length)
            let shaped = patterns.tagShaped.firstMatch(in: vector.text, range: range) != nil
            #expect(shaped == vector.shaped, "\(vector.name)")
        }
    }

    @Test func answers() throws {
        let check = try PrivacyAnswerCheck(config: try PrivacyFilterConfigTests.bundledConfig())
        for vector in try Self.vectors().answers {
            let carried = vector.carried.map(Self.placeholder)
            let exact = PrivacyAnswerCheck.exactMatches(in: vector.answer, carried: carried).map { [$0.range.lowerBound, $0.range.upperBound] }
            #expect(exact == vector.exact, "\(vector.name)")
            let unresolved = check.isUnresolved(vector.answer, carried: carried, issuedIds: Set(vector.issuedIds))
            #expect(unresolved == vector.unresolved, "\(vector.name)")
        }
    }

    /// Each input goes through the deletion, then detection: exactly the listed spans are found, as written, with
    /// their evidence ranges, sites and spread values, and nothing else.
    @Test func detection() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let detector = try PrivacyDetector(config: config)
        let vectors = try Self.vectors().detection
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let sent = PrivacyTextDeletion.delete(from: vector.input, config: config.deletion)
            let found = detector.detect(inSentText: sent)
            let kinds = found.map(\.kind), spans = found.map { [$0.span.lowerBound, $0.span.upperBound] }
            let evidence = found.map { [$0.evidence.lowerBound, $0.evidence.upperBound] }
            let originals = found.map(\.original), sites = found.map(\.site), spreads = found.map(\.spread)
            let expected = vector.detections
            #expect(kinds == expected.map(\.kind), "\(vector.name)")
            #expect(spans == expected.map(\.span), "\(vector.name)")
            #expect(evidence == expected.map(\.evidence), "\(vector.name)")
            #expect(originals == expected.map(\.original), "\(vector.name)")
            #expect(sites == expected.map(\.site), "\(vector.name)")
            #expect(spreads == expected.map(\.spread), "\(vector.name)")
        }
    }

    @Test func htmlDetection() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let detector = try PrivacyDetector(config: config)
        let vectors = try Self.vectors().htmlDetection
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let sent = PrivacyTextDeletion.delete(from: EmailFilter.htmlToPlainText(vector.html), config: config.deletion)
            let found = detector.detect(inSentText: sent)
            let kinds = found.map(\.kind), wantedKinds = vector.detections.map(\.kind)
            let originals = found.map(\.original), wantedOriginals = vector.detections.map(\.original)
            #expect(kinds == wantedKinds, "\(vector.name)")
            #expect(originals == wantedOriginals, "\(vector.name)")
        }
    }

    @Test func requestFilter() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let vectors = try Self.vectors().requestFilter
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let context = PrivacyFilterContext(config: config)
            let result = try filter.filter(texts: vector.texts, scanOnly: vector.scanOnly, context: context)
            let originals = Dictionary(uniqueKeysWithValues: context.snapshot.byOriginal.map { ($0.value, $0.key) })
            var texts = result.texts
            for (number, placeholder) in result.written.enumerated() {
                texts = texts.map { $0.replacingOccurrences(of: placeholder.text, with: "{\(number + 1)}") }
            }
            let kinds = result.written.map(\.kind), wantedKinds = vector.written.map(\.kind)
            // Compared by code units: two spellings that only render alike are two originals.
            let writtenOriginals: [[UInt16]?] = result.written.map { originals[$0] }
            let wantedOriginals: [[UInt16]?] = vector.written.map { Array($0.original.utf16) }
            let units = texts.map { Array($0.utf16) }, wantedUnits = vector.filtered.map { Array($0.utf16) }
            let sites = result.written.map(\.site), wantedSites = vector.written.map(\.site)
            #expect(units == wantedUnits, "\(vector.name)")
            #expect(kinds == wantedKinds, "\(vector.name)")
            #expect(writtenOriginals == wantedOriginals, "\(vector.name)")
            #expect(sites == wantedSites, "\(vector.name)")
            if let wantedBytes = vector.contextBytes {
                #expect(context.snapshot.bytes == wantedBytes, "\(vector.name)")
            }
            for offset in vector.offsets {
                guard offset.count == 3, result.offsets.indices.contains(offset[0]) else {
                    Issue.record("\(vector.name) \(offset): not a row of text, offset in and offset out")
                    continue
                }
                let moved = result.offsets[offset[0]].filteredOffset(offset[1])
                #expect(moved == offset[2], "\(vector.name) \(offset)")
            }
        }
    }

    /// The stored-text vectors: encoded input through the filter, the stored form of an answer, the `values` read rule
    /// and decode. A text is a fresh string or a stored `{text, values}`; entries are compared in (id, kind) order.
    struct StoredVectors: Decodable {
        struct Entry: Decodable {
            let kind: String
            let id: String
            let value: String
        }
        struct Stored: Decodable {
            let text: String
            let values: [Entry]
        }
        enum Text: Decodable {
            case fresh(String)
            case stored(Stored)

            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    self = .fresh(text)
                } else {
                    self = .stored(try container.decode(Stored.self))
                }
            }
        }
        struct Call: Decodable {
            let texts: [Text]
            let filtered: [String]?
        }
        struct Input: Decodable {
            let name: String
            let calls: [Call]
            let fails: Bool?
            let answer: String?
            let restored: String?
            let stored: Stored?
        }
        struct Decode: Decodable {
            let name: String
            let text: String
            let values: [Entry]
            let decoded: String
        }
        let encodedInput: [Input]
        let decode: [Decode]
    }

    static func storedVectors() throws -> StoredVectors {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        return try JSONDecoder().decode(StoredVectors.self, from: Data(contentsOf: url))
    }

    /// Entries as a stored `values` field, read by the read rule.
    static func values(_ entries: [StoredVectors.Entry]) -> PrivacyValues {
        PrivacyValues(parsed: entries.map { ["kind": $0.kind, "id": $0.id, "value": $0.value] })
    }

    static func ordered(_ entries: [PrivacyValue]) -> [[String]] {
        entries.map { [$0.id, $0.kind, $0.value] }.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) }
    }

    @Test func encodedInput() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let vectors = try Self.storedVectors().encodedInput
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let exchange = try PrivacyExchange(reader: .text, engine: try PrivacyExchange.Engine(config: config))
            var sent: PrivacyExchange.Sent?
            for (number, call) in vector.calls.enumerated() {
                let texts: [PrivacyRequestText] = call.texts.map {
                    switch $0 {
                    case .fresh(let text): .fresh(text)
                    case .stored(let stored): .encoded(PrivacyEncodedText(text: stored.text, values: Self.values(stored.values)))
                    }
                }
                if vector.fails == true, number == vector.calls.count - 1 {
                    #expect(throws: PrivacyFilterError.idCollision, "\(vector.name)") { _ = try exchange.filter(texts: texts) }
                    continue
                }
                let result = try exchange.filter(texts: texts)
                let units = result.texts.map { Array($0.utf16) }, wanted = (call.filtered ?? []).map { Array($0.utf16) }
                #expect(units == wanted, "\(vector.name) call \(number)")
                sent = result.sent
            }
            guard let answer = vector.answer, let sent, let stored = vector.stored else { continue }
            let resolution = try exchange.resolve(text: answer, sent: sent)
            let restored = Array(resolution.restored.utf16), wantedRestored = vector.restored.map { Array($0.utf16) }
            let text = Array(resolution.encoded.text.utf16), wantedText = Array(stored.text.utf16)
            let entries = Self.ordered(resolution.encoded.values.entries)
            let wantedEntries = Self.ordered(stored.values.map { PrivacyValue(kind: $0.kind, id: $0.id, value: $0.value) })
            #expect(restored == wantedRestored, "\(vector.name)")
            #expect(text == wantedText, "\(vector.name)")
            #expect(entries == wantedEntries, "\(vector.name)")
        }
    }

    /// The `values` read rule on any stored field, malformed ones included (read through JSON, as storage gives it).
    @Test func valuesRead() throws {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let vectors = try #require(root["valuesRead"] as? [[String: Any]])
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let field = vector["field"] is NSNull ? nil : vector["field"]
            let wanted = try #require(vector["entries"] as? [[String: String]], "\(name)")
            let entries = Self.ordered(PrivacyValues(parsed: field).entries)
            let wantedEntries = wanted.map { [$0["id"] ?? "", $0["kind"] ?? "", $0["value"] ?? ""] }.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) }
            #expect(entries == wantedEntries, "\(name)")
        }
    }

    @Test func decode() throws {
        let vectors = try Self.storedVectors().decode
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let decoded = Array(PrivacyStoredText.decode(vector.text, values: Self.values(vector.values)).utf16)
            let wanted = Array(vector.decoded.utf16)
            #expect(decoded == wanted, "\(vector.name)")
        }
    }

    /// Each exact match names the placeholder it spells, the site-less spelling of a link included.
    @Test func exactMatchesNameTheirPlaceholder() {
        let code = PrivacyPlaceholder(kind: "CODE", id: "h318hm4q7z", site: nil)
        let link = PrivacyPlaceholder(kind: "LINK", id: "k2m9qw5r3t", site: "example.com")
        let matches = PrivacyAnswerCheck.exactMatches(in: "[LINK_k2m9qw5r3t] [CODE_h318hm4q7z] [LINK_k2m9qw5r3t example.com]", carried: [code, link])
        #expect(matches.map(\.placeholder) == [link, code, link])
    }

    /// The `]` is looked for only as far as the longest carried spelling reaches: a long run of brackets with no
    /// closing one costs linear time, not a scan to the end from every bracket.
    @Test func aLongBracketRunIsReadInLinearTime() throws {
        let check = try PrivacyAnswerCheck(config: try PrivacyFilterConfigTests.bundledConfig())
        let code = PrivacyPlaceholder(kind: "CODE", id: "h318hm4q7z", site: nil)
        let answer = String(repeating: "[", count: 400_000)
        let elapsed = ContinuousClock().measure {
            _ = PrivacyAnswerCheck.exactMatches(in: answer, carried: [code])
            _ = check.isUnresolved(answer, carried: [code], issuedIds: [code.id])
        }
        #expect(elapsed < .seconds(10))
    }

    /// Restore end to end: the texts go through the filter, the answer is spelled from what it wrote, and the result
    /// is the restored text (or decoded JSON), or unresolved.
    @Test func restore() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let restore = try PrivacyRestore(config: config)
        let vectors = try Self.vectors().restore
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let context = PrivacyFilterContext(config: config)
            let written = try filter.filter(texts: vector.texts, scanOnly: vector.scanOnly ?? [], context: context).written
            let answer = try Self.spell(vector.answer, written: written)
            let carried = try PrivacyRestore.Carried(Set(written), context: context)
            if vector.json == true {
                let object = try JSONSerialization.jsonObject(with: Data(answer.utf8))
                let restored = try? restore.restore(jsonObject: object, answer: answer, carried: carried)
                let wanted = try vector.restored.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
                #expect((restored as? NSObject) == (wanted as? NSObject), "\(vector.name)")
                if let restored {
                    // The caller encodes the result again; it must stay valid JSON.
                    #expect(JSONSerialization.isValidJSONObject(restored), "\(vector.name)")
                }
            } else {
                let restored = try? restore.restore(text: answer, carried: carried)
                let units = restored.map { Array($0.utf16) }, wanted = vector.restored.map { Array($0.utf16) }
                #expect(units == wanted, "\(vector.name)")
            }
        }
    }

    /// Writes `{n}`, `{n-}`, `{n:k}` and `{n@site}` in `answer` with placeholder n of `written`. A `{` not followed by
    /// a digit is the answer's own text (a JSON answer's braces).
    static func spell(_ answer: String, written: [PrivacyPlaceholder]) throws -> String {
        var result = ""
        var rest = Substring(answer)
        func tokenStart(_ text: Substring) -> Substring.Index? {
            text.indices.first { text[$0] == "{" && text.index(after: $0) < text.endIndex && text[text.index(after: $0)].isASCII && text[text.index(after: $0)].isNumber }
        }
        while let open = tokenStart(rest), let close = rest[open...].firstIndex(of: "}") {
            result += rest[..<open]
            let token = rest[rest.index(after: open)..<close]
            let digits = token.prefix { $0.isASCII && $0.isNumber }
            let number = try #require(Int(digits))
            guard written.indices.contains(number - 1) else {
                Issue.record("\(answer): no placeholder \(number)")
                return answer
            }
            let placeholder = written[number - 1]
            let form = token.dropFirst(digits.count)
            if form.isEmpty {
                result += placeholder.text
            } else if form == "-" {
                result += "[\(placeholder.kind)_\(placeholder.id)]"
            } else if form.hasPrefix(":") {
                let count = try #require(Int(form.dropFirst()))
                result += String(decoding: Array(placeholder.text.utf16).prefix(count), as: UTF16.self)
            } else if form.hasPrefix("@") {
                result += "[\(placeholder.kind)_\(placeholder.id) \(form.dropFirst())]"
            } else {
                Issue.record("\(answer): unknown form \(form)")
            }
            rest = rest[rest.index(after: close)...]
        }
        return result + rest
    }

}
