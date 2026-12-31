/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The address of a Markdown link may hold brackets in pairs: where such a link ends, that the privacy filter reads its
/// address whole, and that an answer gives it back letter by letter. The filter, its config and the request are the
/// app's own; the backend is a fake that repeats what it was sent. Thunderbird checks the same table
/// (`test/linkAddressBrackets.test.js`).
@Suite("A link's address may hold brackets in pairs", .serialized, .processGlobalState)
struct LinkAddressBracketsTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let text: String
        var addresses: [String] = []
    }

    static let ends: [Row] = [
        Row(testDescription: "one pair", text: "[x](https://a.example/b(1)/c) z", addresses: ["https://a.example/b(1)/c"]),
        Row(testDescription: "two pairs", text: "[x](https://a.example/b(1)(2)) z", addresses: ["https://a.example/b(1)(2)"]),
        Row(testDescription: "a pair inside a pair", text: "[x](https://a.example/b(c(1))/d) z", addresses: ["https://a.example/b(c(1))/d"]),
        Row(testDescription: "a pair at the end", text: "[x](https://a.example/b(1))", addresses: ["https://a.example/b(1)"]),
        Row(testDescription: "a scheme in capitals", text: "[x](HTTP://a.example/b(1)/c)", addresses: ["HTTP://a.example/b(1)/c"]),
        Row(testDescription: "a mail address", text: "[x](mailto:pat@example.com?subject=a(1)b)", addresses: ["mailto:pat@example.com?subject=a(1)b"]),
        Row(testDescription: "a pair of which one has a backslash", text: #"[x](https://a.example/b\(1)/c)"#, addresses: [#"https://a.example/b\(1"#]),
        Row(testDescription: "a pair with backslashes", text: #"[x](https://a.example/b\(1\)/c) z"#, addresses: [#"https://a.example/b\(1\)/c"#]),
        Row(testDescription: "a pair with backslashes inside a pair", text: #"[x](https://a.example/(b\)c)/d) z"#, addresses: [#"https://a.example/(b\)c)/d"#]),
        Row(testDescription: "a link in brackets", text: "(see [x](https://a.example/b))", addresses: ["https://a.example/b"]),
        Row(testDescription: "a link right after a bracket", text: "([x](https://a.example/b(1)))", addresses: ["https://a.example/b(1)"]),
        Row(testDescription: "two links on a line", text: "[x](https://a.example/b(1)) and [y](https://a.example/c), (d)", addresses: ["https://a.example/b(1)", "https://a.example/c"]),
        Row(testDescription: "two links that touch", text: "[x](https://a.example/b(1))[y](https://a.example/c)", addresses: ["https://a.example/b(1)", "https://a.example/c"]),
        // With no bracket that matches, the first closing one ends the link.
        Row(testDescription: "only an opening bracket", text: "[x](https://a.example/b(1/c) z", addresses: ["https://a.example/b(1/c"]),
        Row(testDescription: "only a closing bracket", text: "[x](https://a.example/b)1/c) z", addresses: ["https://a.example/b"]),
        Row(testDescription: "a closing bracket first", text: "[x](https://a.example/b)(1/c) z", addresses: ["https://a.example/b"]),
        Row(testDescription: "one closing bracket more", text: "[x](https://a.example/b(1))/c) z", addresses: ["https://a.example/b(1)"]),
        Row(testDescription: "a match only after a space", text: "[x](https://a.example/b(1/c) z)", addresses: ["https://a.example/b(1/c"]),
        Row(testDescription: "an opening bracket, then text without a space", text: "([x](https://a.example/b(1),next)", addresses: ["https://a.example/b(1),next"]),
        // Only a web or mail address holds brackets.
        Row(testDescription: "a note", text: "[x](a(1)b)", addresses: ["a(1"]),
        Row(testDescription: "a space in the address", text: "[x](https://a.example/b(1) c)", addresses: ["https://a.example/b(1"]),
        Row(testDescription: "a line break in the address", text: "[x](https://a.example/b(1\n)c)"),
        Row(testDescription: "a backslash at a line end", text: "[x](https://a.example/b(1)\\\nc)", addresses: ["https://a.example/b(1"]),
        Row(testDescription: "a backslash at the end", text: #"[x](https://a.example/b(1\"#),
    ]

    @Test("Where a link ends", arguments: ends)
    func linkEnds(row: Row) {
        let scalars = Array(row.text.unicodeScalars)
        let addresses = EmailFilter.markdownLinks(scalars).map { link in
            var address = String.UnicodeScalarView()
            address.append(contentsOf: scalars[link.destination])
            return String(address)
        }
        #expect(addresses == row.addresses)
    }

    @Test("A list row shows such a link as its words, and an event's notes link the whole address")
    func readers() {
        let text = "Read [the page](https://a.example/Name_(city)) and [more](https://a.example/b)."
        #expect(EmailFilter.snippetFromPlainText(text) == "Read the page and more.")
        #expect(GraphNotesHTML.html("[the page](https://a.example/Name_(city)/map)").contains(#"<a href="https://a.example/Name_(city)/map">the page</a>"#))
    }

    static let long: [Row] = [
        Row(testDescription: "opening brackets", text: String(repeating: "(", count: 200_000)),
        Row(testDescription: "pairs inside pairs", text: String(repeating: "(", count: 100_000) + String(repeating: ")", count: 100_000)),
        Row(testDescription: "links that never end", text: String(repeating: "[x](https://a.example/(", count: 30_000)),
        Row(testDescription: "links with a pair", text: String(repeating: "[x](https://a.example/(1))", count: 8_000)),
    ]

    @Test("Many brackets are read in time that grows with the length", arguments: long)
    func longTexts(row: Row) {
        let scalars = Array(row.text.unicodeScalars)
        let start = ContinuousClock.now
        _ = EmailFilter.markdownLinks(scalars)
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(5))
    }

    static let code = "K7Q2M9"

    /// Each text with a code in a link's address.
    static let withCode: [Row] = {
        let paired = [
            ("before a pair", "https://files.example.com/a?invite=\(code)&v=(1)"),
            ("in a pair", "https://files.example.com/a?invite=(\(code))"),
            ("after a pair", "https://files.example.com/a(1)/b?invite=\(code)"),
            ("after a pair in a pair", "https://files.example.com/a(b(1))/c?invite=\(code)"),
            ("after two pairs", "https://files.example.com/a(1)(2)/c?invite=\(code)"),
            ("after an opening bracket", "https://files.example.com/a(1/b?invite=\(code)"),
        ]
        let unpaired = [
            ("after a closing bracket", "https://files.example.com/a)1/b?invite=\(code)"),
            ("after a closing and an opening bracket", "https://files.example.com/a)(1/b?invite=\(code)"),
            ("after a real backslash", #"https://files.example.com/a\(1)/b?invite="# + code),
        ]
        func written(_ address: String) -> String {
            address.map { #"\()<>;"#.contains($0) ? "\\\($0)" : String($0) }.joined()
        }
        return paired.flatMap { name, address in
            [
                Row(testDescription: "\(name), a link", text: "See [the plan](\(address)) now"),
                Row(testDescription: "\(name), a link in brackets", text: "Here (see [the plan](\(address))) now"),
                Row(testDescription: "\(name), on its own", text: "See \(address) now"),
                Row(testDescription: "\(name), a link in angle brackets", text: "See [the plan](<\(address)>) now"),
            ]
        } + (paired + unpaired).map { name, address in
            Row(testDescription: "\(name), a link as the reader writes it", text: "See [the plan](\(written(address))) now")
        }
    }()

    @Test("A code in a link's address is hidden from the model, and the answer gives the text back unchanged", arguments: withCode)
    func filter(row: Row) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            PrivacyToolLoopTests.stream(["assistant": (try? PrivacyToolLoopTests.messages(request.body))?.last?["user_message"] as? String ?? ""])
        }
        let response = try await PrivacyToolLoopTests.client(http).sendCompletionsWithToolsDirect(
            PrivacyToolLoopTests.chatRequest(row.text), privacy: try PrivacyToolLoop(.text, scope: .single()))
        let messages = try PrivacyToolLoopTests.messages(http.recordedCalls().first?.body)
        let sent = try #require(messages.last?["user_message"] as? String)
        #expect(!sent.contains(Self.code), "sent: \(sent)")
        #expect(sent.hasPrefix(row.text.prefix(4)) && sent.hasSuffix(" now"), "control: the text around the link is sent")
        #expect(response.assistant == row.text)
    }

    @Test("A text is cut before such a link, never inside its address")
    func cut() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let kept = try PrivacyRequestFilter(config: config).safeCut(
            "See [x](https://a.example/b(1)/c) now", limit: 30, context: PrivacyFilterContext(config: config))
        #expect(kept.text == "See ")
    }
}
