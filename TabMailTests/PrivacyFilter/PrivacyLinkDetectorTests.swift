/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The pieces under link detection: the reading view's map back to the sent text, the URL splitter, and time linear
/// in the text on hostile input. What is hidden is pinned by the shared vectors.
struct PrivacyLinkDetectorTests {
    static func detector() throws -> PrivacyLinkDetector {
        try PrivacyLinkDetector(config: try PrivacyFilterConfigTests.bundledConfig())
    }

    // MARK: - Reading view

    /// The view leaves the read-through characters out, and a view range maps to the sent units from its first unit
    /// to its last, the left-out ones between included.
    @Test func theReadingViewMapsBackOverLeftOutCharacters() throws {
        let readThrough = try PrivacyFilterConfigTests.bundledConfig().detection.readThroughRanges
        let sent = "a\u{200B}b\u{FFFD}c\u{1F600}d\u{E0001}e"
        let view = PrivacyReadingView(sentText: sent, readThrough: readThrough)
        let viewText = String(decoding: view.units, as: UTF16.self)
        #expect(viewText == "abc\u{1F600}de")
        #expect(view.sentRange(0..<2) == 0..<3)
        #expect(view.sentRange(1..<3) == 2..<5)
        #expect(view.sentRange(3..<5) == 5..<7)
        #expect(view.sentRange(5..<7) == 7..<11)
    }

    // MARK: - URL splitter

    @Test func theSplitterReadsEveryComponent() throws {
        let url = Array("https://user:pw@a.example.com:8443/p/q%20r?x=1&y&token=a%40b#f=2".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        func text(_ part: PrivacyURLParts.Part?) -> String? {
            part.map { String(decoding: url[$0.range], as: UTF16.self) }
        }
        let names = parts.parameters.map { $0.name.decoded }
        let values = parts.parameters.map { $0.value.decoded }
        let segments = parts.pathSegments.map(\.decoded)
        #expect(parts.scheme == "https")
        #expect(text(parts.userinfo) == "user:pw")
        #expect(text(parts.host) == "a.example.com")
        #expect(segments == ["p", "q r"])
        #expect(text(parts.query) == "x=1&y&token=a%40b")
        #expect(names == ["x", "y", "token", "f"])
        #expect(values == ["1", "", "a@b", "2"])
        #expect(parts.fragment == nil)
    }

    @Test func aMailtoSplitsItsAddressAndHeaders() throws {
        let url = Array("MAILTO:reply+7f3a@example.com?subject=Hi&body=x".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        let address = parts.mailtoAddress?.decoded
        let names = parts.parameters.map { $0.name.decoded }
        #expect(parts.scheme == "mailto")
        #expect(address == "reply+7f3a@example.com")
        #expect(names == ["subject", "body"])
        #expect(parts.host == nil)
    }

    @Test(arguments: ["%", "%4", "%zz", "%C3", "%C3%28", "a%2"])
    func malformedPercentEncodingDecodesToNothing(_ written: String) {
        let decoded = PrivacyURLParts.percentDecoded(Array(written.utf16)[...])
        #expect(decoded == nil)
    }

    @Test(arguments: ["ftp://example.com/x?token=1", "example.com/x?token=1", "https:example.com", "javascript:x"])
    func otherSchemesAreNotSplit(_ written: String) {
        let parts = PrivacyURLParts.parse(Array(written.utf16), webSchemes: ["http", "https"], mailtoScheme: "mailto")
        #expect(parts == nil)
    }

    // MARK: - Results

    /// Detections come left to right, never overlap, and each one's original is the sent text at its span.
    @Test func detectionsAreOrderedDisjointAndExact() throws {
        let detector = try Self.detector()
        let sent = "[https://example.com/x?token=1](https://example.com/x?token=1) and <https://example.com/u/a@example.com> "
            + "then https://example.com/reset/abc."
        let found = detector.detect(inSentText: sent)
        let units = Array(sent.utf16)
        #expect(found.count == 4)
        for (earlier, later) in zip(found, found.dropFirst()) {
            #expect(earlier.span.upperBound <= later.span.lowerBound)
        }
        for detection in found {
            let original = String(decoding: units[detection.span], as: UTF16.self)
            #expect(original == detection.original)
            #expect(detection.evidence.contains(detection.span.lowerBound))
            #expect(detection.evidence.upperBound >= detection.span.upperBound)
        }
    }

    // MARK: - Time

    /// Every scan is one pass: each hostile text, about 100,000 units, finishes well inside the limit.
    @Test(arguments: [
        String(repeating: "[", count: 100_000),
        String(repeating: "](", count: 50_000),
        String(repeating: "http://", count: 14_000),
        "http://a" + String(repeating: ")", count: 100_000),
        "https://example.com/" + String(repeating: "%", count: 100_000),
        "https://" + String(repeating: "@", count: 100_000),
        "https://example.com/" + String(repeating: "?a=", count: 33_000),
        String(repeating: "<https://", count: 11_000),
        String(repeating: "href=\"", count: 16_000),
        String(repeating: "[CODE_a", count: 14_000),
        "https://" + String(repeating: "a.", count: 50_000),
        "[" + String(repeating: "example.com/… ", count: 7_000) + "](https://example.com/?" + String(repeating: "t=1&", count: 25_000) + ")",
        "[" + String(repeating: "7f3a9c2e11 ", count: 9_000) + "](https://example.com/?t=" + String(repeating: "7f3a9c2e11-", count: 9_000) + ")",
    ])
    func hostileTextTakesLinearTime(_ text: String) throws {
        let detector = try Self.detector()
        let elapsed = ContinuousClock().measure {
            _ = detector.detect(inSentText: text)
        }
        #expect(elapsed < .seconds(10))
    }
}
