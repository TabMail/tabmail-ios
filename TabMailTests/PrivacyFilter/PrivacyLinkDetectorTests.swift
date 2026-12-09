/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The pieces under detection: the reading view's map back to the sent text, the URL splitter, a table row as the
/// HTML converter writes it, and time linear in the text on hostile input. What is hidden is pinned by the shared
/// vectors.
struct PrivacyLinkDetectorTests {
    static func detector() throws -> PrivacyDetector {
        try PrivacyDetector(config: try PrivacyFilterConfigTests.bundledConfig())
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
        let userinfo = parts.userinfo.map { String(decoding: url[$0.range], as: UTF16.self) }
        let host = parts.host.map { String(decoding: url[$0.range], as: UTF16.self) }
        let query = parts.query.map { String(decoding: url[$0.range], as: UTF16.self) }
        let fragment = parts.fragment?.decoded
        let names = parts.parameters.map { $0.name.decoded }
        let values = parts.parameters.map { $0.value.decoded }
        let segments = parts.pathSegments.map(\.decoded)
        #expect(userinfo == "user:pw")
        #expect(host == "a.example.com")
        #expect(segments == ["p", "q r"])
        #expect(query == "x=1&y&token=a%40b")
        #expect(names == ["x", "y", "token", "f"])
        #expect(values == ["1", "", "a@b", "2"])
        #expect(fragment == "f=2")
        #expect(parts.fragmentPath == nil)
    }

    /// A hash route: its path before `?` is judged on its own and split into segments, its query read as parameters.
    @Test func aHashRouteSplitsItsPathAndQuery() throws {
        let url = Array("https://example.com/#/invite/a1b2?ref=mail".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        let path = parts.fragmentPath?.decoded
        let routeSegments = parts.routeSegments.map(\.decoded)
        let names = parts.parameters.map { $0.name.decoded }
        #expect(path == "/invite/a1b2")
        #expect(routeSegments == ["invite", "a1b2"])
        #expect(parts.routeQuery?.decoded == "ref=mail")
        #expect(names == ["ref"])
    }

    /// A fragment that is not a route is read as parameters whole, before a later `?` too, and after that `?`.
    @Test func aFragmentIsReadAsParametersBeforeALaterQuestionMark() throws {
        let url = Array("https://example.com/#token=abc&next=/s?tab=x".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        let names = parts.parameters.map { $0.name.decoded }
        #expect(names == ["tab", "token", "next"])
        #expect(parts.routeQuery == nil)
    }

    /// A plain anchor is not a route.
    @Test func anAnchorHasNoRouteSegments() throws {
        let url = Array("https://example.com/docs/login#troubleshooting".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        let path = parts.fragmentPath?.decoded
        #expect(path == "troubleshooting")
        #expect(parts.routeSegments.isEmpty)
        #expect(parts.routeQuery == nil)
    }

    @Test func aMailtoSplitsItsAddressAndHeaders() throws {
        let url = Array("MAILTO:reply+7f3a@example.com?subject=Hi&body=x".utf16)
        let parts = try #require(PrivacyURLParts.parse(url, webSchemes: ["http", "https"], mailtoScheme: "mailto"))
        let address = parts.mailtoAddress?.decoded
        let names = parts.parameters.map { $0.name.decoded }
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

    /// A text with nothing to read, or nothing but read-through characters, has no detections.
    @Test(arguments: ["", "\u{200B}\u{FEFF}\u{FFFD}"])
    func anEmptyViewHasNoDetections(_ sent: String) throws {
        let found = try Self.detector().detect(inSentText: sent)
        #expect(found.isEmpty)
    }

    // MARK: - Converted mail

    /// A two-cell table row, or a label and its value in two blocks, reaches detection as the HTML converter writes
    /// it, with or without whitespace between the cells and after another row: the value is hidden and the label stays.
    @Test(arguments: [
        "<table><tr><td>Password</td><td>Xk7mQ2pL9</td></tr></table>",
        "<table><tr>\n  <td>Password</td>\n  <td>Xk7mQ2pL9</td>\n</tr></table>",
        "<table><tr><th>Username</th><td>jdoe</td></tr><tr><th>Password</th><td>Xk7mQ2pL9</td></tr></table>",
        "<div>Temporary password</div><div>Xk7mQ2pL9</div>",
        "<p>Temporary password</p><p>Xk7mQ2pL9</p>",
        "<b>Password</b><br>Xk7mQ2pL9",
    ])
    func aLabelAndValueThroughTheHTMLConverterHideTheValue(_ html: String) throws {
        let text = EmailFilter.htmlToPlainText(html)
        let found = try Self.detector().detect(inSentText: text)
        #expect(found.map(\.kind) == ["PASSWORD"])
        #expect(found.map(\.original) == ["Xk7mQ2pL9"])
    }

    // MARK: - Time

    /// Every scan is one pass: each hostile text, about 100,000 units, finishes well inside the limit (a quadratic
    /// path at this size takes minutes).
    @Test(arguments: hostileTexts)
    func hostileTextTakesLinearTime(_ text: String) throws {
        let detector = try Self.detector()
        let elapsed = ContinuousClock().measure {
            _ = detector.detect(inSentText: text)
        }
        #expect(elapsed < .seconds(5))
    }
}

private let hostileTexts: [String] = {
    let repeated = { (piece: String, count: Int) in String(repeating: piece, count: count) }
    return [
        repeated("[", 100_000),
        repeated("](", 50_000),
        repeated("http://", 14_000),
        "http://a" + repeated(")", 100_000),
        "https://example.com/" + repeated("%", 100_000),
        "https://" + repeated("@", 100_000),
        "https://example.com/" + repeated("?a=", 33_000),
        "https://example.com/#" + repeated("?a=", 33_000),
        repeated("<https://", 11_000),
        repeated("href=\"", 16_000),
        repeated("[CODE_a", 14_000),
        "https://" + repeated("a.", 50_000),
        "https://example.com/" + repeated("login/", 16_000),
        "[a](https://example.com/" + repeated("login/", 16_000) + ")",
        "https://example.com/?" + repeated("u=https%3A%2F%2Fx.example%2F%3Ft%3D1&", 2_500),
        "https://example.com/?" + repeated("r=https%3A%2F%2Fx.example%2F%3Ft%3D1&", 2_500),
        "https://example.com/?url=" + repeated("https://a.example/?url=", 4_300),
        "https://example.com/?url=" + repeated("https%3A%2F%2Fa.example%2F%3Furl%3D", 2_800),
        "[" + repeated("a/b… ", 20_000) + "](https://example.com/?t=1)",
        "[" + repeated("example.com/… ", 7_000) + "](https://example.com/?" + repeated("t=1&", 25_000) + ")",
        "[" + repeated("7f3a9c2e11 ", 9_000) + "](https://example.com/?t=" + repeated("7f3a9c2e11-", 9_000) + ")",
        "[" + repeated("https://a.example/?t=1 ", 4_300) + "](https://example.com/x?token=1)",
        "https://example.com/?r=" + repeated("a@b.", 25_000),
        "[" + repeated("https://a.example/?t=1 ", 4_300) + "](https://example.com/x)",
        repeated("1 ", 50_000),
        repeated("1-", 50_000),
        repeated("code 482193 ", 8_300),
        repeated("pin ", 25_000),
        repeated("unique_id", 11_000),
        repeated("password:", 11_000),
        repeated("password ", 11_000),
        "(" + repeated("password: Xk7mQ2) ", 5_500),
        repeated("| password | ", 8_300),
        repeated("password: \"", 9_000),
        repeated("password:\n", 10_000),
        "password: " + repeated("a1", 50_000),
        repeated("token: AbcdefghijkLmn ", 4_500),
        repeated("password\n", 11_000),
        repeated("A-", 50_000),
        repeated("パスワードは：", 14_000),
        repeated("FY2024 Q4-2024 ", 6_700),
        repeated("password: «", 10_000),
        repeated("password: „", 10_000),
        repeated("password: “", 10_000),
        repeated("password: 「", 10_000),
        repeated("【パスワード】", 14_000),
    ]
}()
