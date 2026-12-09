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
            let tag: String
            let site: String?
            /// The written spelling, given in the placeholder vectors only.
            let text: String?
        }
        struct Answer: Decodable {
            let name: String
            let answer: String
            let carried: [Placeholder]
            let issuedTags: [String]
            let exact: [[Int]]
            let unresolved: Bool
        }
        let configSHA256: String
        let deletion: [Deletion]
        let site: [Site]
        let placeholders: [Placeholder]
        let answers: [Answer]
    }

    private final class Token {}

    static func vectors() throws -> Vectors {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    static func placeholder(_ vector: Vectors.Placeholder) -> PrivacyPlaceholder {
        PrivacyPlaceholder(kind: vector.kind, tag: vector.tag, site: vector.site)
    }

    /// The vectors were written for exactly these config bytes; a changed config fails here, never in a vector.
    @Test func vectorsMatchTheBundledConfig() throws {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        let recorded = try Self.vectors().configSHA256
        #expect(digest == recorded)
    }

    @Test func deletion() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().deletion
        for vector in try Self.vectors().deletion {
            let input: String
            if let units = vector.inputUTF16 {
                // NSString keeps unpaired surrogates, as a bridged string from the system can.
                input = NSString(characters: units, length: units.count) as String
            } else {
                input = try #require(vector.input)
            }
            let output = PrivacyTextDeletion.delete(from: input, config: config)
            #expect(output == vector.output, "\(vector.name)")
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

    @Test func answers() throws {
        let check = try PrivacyAnswerCheck(config: try PrivacyFilterConfigTests.bundledConfig())
        for vector in try Self.vectors().answers {
            let carried = vector.carried.map(Self.placeholder)
            let exact = check.exactMatches(in: vector.answer, carried: carried).map { [$0.range.lowerBound, $0.range.upperBound] }
            #expect(exact == vector.exact, "\(vector.name)")
            let unresolved = check.isUnresolved(vector.answer, carried: carried, issuedTags: Set(vector.issuedTags))
            #expect(unresolved == vector.unresolved, "\(vector.name)")
        }
    }

    /// Each exact match names the placeholder it spells, the site-less spelling of a link included.
    @Test func exactMatchesNameTheirPlaceholder() throws {
        let check = try PrivacyAnswerCheck(config: try PrivacyFilterConfigTests.bundledConfig())
        let code = PrivacyPlaceholder(kind: "CODE", tag: "h318h", site: nil)
        let link = PrivacyPlaceholder(kind: "LINK", tag: "k2m9q", site: "example.com")
        let matches = check.exactMatches(in: "[LINK_k2m9q] [CODE_h318h] [LINK_k2m9q example.com]", carried: [code, link])
        #expect(matches.map(\.placeholder) == [link, code, link])
    }

    /// The `]` is looked for only as far as the longest carried spelling reaches: a long run of brackets with no
    /// closing one costs linear time, not a scan to the end from every bracket.
    @Test func aLongBracketRunIsReadInLinearTime() throws {
        let check = try PrivacyAnswerCheck(config: try PrivacyFilterConfigTests.bundledConfig())
        let code = PrivacyPlaceholder(kind: "CODE", tag: "h318h", site: nil)
        let answer = String(repeating: "[", count: 400_000)
        let elapsed = ContinuousClock().measure {
            _ = check.exactMatches(in: answer, carried: [code])
            _ = check.isUnresolved(answer, carried: [code], issuedTags: [code.tag])
        }
        #expect(elapsed < .seconds(10))
    }
}
