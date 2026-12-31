/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A web address in a chat answer is shown as the email has it, and the link it is drawn as opens that same address,
/// in every place the chat's bubble draws text (ios#2437). The assistant reads an email's links with Markdown's marks
/// (`Name_\(city\)`, `&amp;`) and repeats them so.
@Suite("Chat link brackets")
struct ChatLinkBracketsTests {
    private struct Drawn: Equatable, CustomStringConvertible {
        var text = ""
        var links: [String] = []
        var description: String { "\(text) -> \(links)" }
    }

    /// `content` through the chat's own steps: the text drawn, and the address each link in it opens.
    private static func drawn(_ content: String) -> Drawn {
        var drawn = Drawn()
        let (text, pills) = MarkdownChatText.extractPills(content)
        func add(_ text: String) {
            for run in MarkdownChatText.splitAtSentinels(text, pills: pills) {
                switch run {
                case .pill(let pill): drawn.text += "<\(pill.label)>"
                case .text(let attributed):
                    drawn.text += String(attributed.characters)
                    drawn.links += attributed.runs.compactMap { $0.link?.absoluteString }
                }
            }
        }
        for segment in MarkdownChatText.parseIntoLines(text).flatMap(\.segments) {
            switch segment.kind {
            case .text(let text), .header(_, let text), .blockquote(let text), .listItem(_, _, _, let text), .reminder(_, let text):
                add(text)
            case .table(let rows): rows.flatMap { $0 }.forEach(add)
            case .codeBlock(_, let code): drawn.text += code
            }
        }
        return drawn
    }

    private static let places: [(name: String, content: @Sendable (String) -> String)] = [
        ("a paragraph", { "See \($0) now" }), ("a heading", { "## See \($0) now" }), ("a list item", { "- See \($0) now" }),
        ("a numbered item", { "1. See \($0) now" }), ("a quote", { "> See \($0) now" }),
        ("a reminder", { "[reminder:abc] See \($0) now" }), ("a table cell", { "| | |\n| --- | --- |\n| See \($0) now | |" }),
        ("a table header", { "| See \($0) now | |\n| --- | --- |" }),
    ]
    private static let city = "https://en.example.org/wiki/Name_(city)"

    @Test("An address on its own is shown and opened as the email has it, in every place", arguments: [
        (#"https://en.example.org/wiki/Name_\(city\)"#, city),
        (#"https://en.example.org/wiki/Name\_(city)"#, city),
        (city, city),
        (#"https://example.com/b\(1\)/c?d=\(2\)"#, "https://example.com/b(1)/c?d=(2)"),
        ("https://example.com/o?id=1&amp;t=2", "https://example.com/o?id=1&t=2"),
        (#"https://example.com/a\_b\~c\*d"#, "https://example.com/a_b~c*d"),
        ("https://example.com/_a_/*b*/~~c~~/d", "https://example.com/_a_/*b*/~~c~~/d"),
        (#"https://example.com/a\;v=2"#, "https://example.com/a;v=2"),
    ])
    func alone(written: String, address: String) {
        for place in Self.places {
            let drawn = Self.drawn(place.content(written))
            #expect(drawn == Drawn(text: "See \(address) now", links: [address]), "\(place.name)")
        }
    }

    @Test("A link with its own words opens the whole address", arguments: [
        #"[the page](https://en.example.org/wiki/Name_\(city\))"#, "[the page](https://en.example.org/wiki/Name_(city))",
    ])
    func words(link: String) {
        for place in Self.places {
            #expect(Self.drawn(place.content(link)) == Drawn(text: "See the page now", links: [Self.city]), "\(place.name)")
        }
    }

    /// The same table as the Thunderbird add-on's.
    @Test("An address written as both parts of a link shows what it opens", arguments: [
        ("https://example.com/o?id=1&amp;t=2", "https://example.com/o?id=1&t=2"),
        (#"https://example.com/?a=1&amp\;b"#, "https://example.com/?a=1&amp;b"),
        ("https://example.com/?a=1&amp;amp;b", "https://example.com/?a=1&amp;b"),
        (#"https://example.com/Name\_\(city\)"#, "https://example.com/Name_(city)"),
        ("https://example.com/b(1)/c", "https://example.com/b(1)/c"),
    ])
    func both(written: String, address: String) {
        #expect(Self.drawn("See [\(written)](\(written)) now") == Drawn(text: "See \(address) now", links: [address]))
    }

    @Test("An address beside a pill, a link and code: each as it is")
    func beside() {
        let marked = #"https://en.example.org/wiki/Name_\(city\)"#
        let drawn = Self.drawn("[Pat](tabmail://contact/3) \(marked) [the page](\(marked)) `\(marked)` \(marked)")
        #expect(drawn == Drawn(text: "<Pat> \(Self.city) the page \(marked) \(Self.city)", links: [Self.city, Self.city, Self.city]))
    }

    @Test("Code stays as written", arguments: [
        #"`https://example.com/b\(1\)`"#, #"``a ` https://example.com/b\(1\)``"#,
        #"``a `b` https://example.com/b\(1\)``"#, "```\nhttps://example.com/b\\(1\\)&amp;\n```",
    ])
    func code(content: String) {
        let drawn = Self.drawn(content)
        #expect(drawn.links == [])
        #expect(drawn.text.contains(#"https://example.com/b\(1\)"#))
    }

    @Test("Code in a link's words, or beside an address, leaves both as they are")
    func besideCode() {
        let page = "https://example.com/a)b", address = "https://example.com/b(1)"
        // One link over all its words.
        #expect(Self.drawn(#"See [the `x` page](https://example.com/a\)b) now"#) == Drawn(text: "See the x page now", links: [page]))
        #expect(Self.drawn(#"Take \` https://example.com/b\(1\) `x`"#) == Drawn(text: "Take ` \(address) x", links: [address]))
        #expect(Self.drawn("`e`\u{301} https://example.com/b\\(1\\) now") == Drawn(text: "e\u{301} \(address) now", links: [address]))
    }

    /// The sign that stands in for code while an address is made exact, in an answer that has it itself: icon fonts use it.
    @Test("An answer that holds the stand-in sign is shown whole")
    func ownSign() {
        #expect(Self.drawn("Take \u{E002} https://example.com/b\\(1\\) and `x` now")
            == Drawn(text: "Take \u{E002} https://example.com/b(1) and x now", links: ["https://example.com/b(1)"]))
    }

    /// The answer as its turn stores it, hidden values as ids: the chat opened again decodes it before it is drawn.
    @Test("A chat opened again shows its links as before it was closed")
    func reopened() throws {
        let address = "https://example.com/pay?token=made-up-value"
        let id = "[LINK_b2c3d4e5f6 example.com]"
        let values = #"[{"kind":"LINK","id":"b2c3d4e5f6","value":"\#(address)"}]"#
        let turn = ChatTurn(
            id: "1", timestamp: 1, role: "assistant", content: "Open [\(id)](\(id)) or [the page](\(id)) or https://example.com/b\\(1\\).", userMessage: nil, type: "normal",
            chars: 1, renderedContent: nil, sessionId: nil, remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: values)
        let message = try #require(ThreadChatReader.chatMessages(for: [turn]).first)
        #expect(Self.drawn(message.content) == Drawn(
            text: "Open \(address) or the page or https://example.com/b(1).", links: [address, address, "https://example.com/b(1)"]))
    }

    @Test("A mark outside an address is Markdown's, as before")
    func outside() {
        #expect(Self.drawn(#"Take \(this\) and \*that\*, a\_b"#) == Drawn(text: "Take (this) and *that*, a_b"))
    }

    @Test("A sentence's end is no part of the address")
    func sentence() {
        #expect(Self.drawn(#"See https://example.com/b\(1\)."#) == Drawn(text: "See https://example.com/b(1).", links: ["https://example.com/b(1)"]))
        #expect(Self.drawn(#"It (https://example.com/b\(1\)) is"#) == Drawn(text: "It (https://example.com/b(1)) is", links: ["https://example.com/b(1)"]))
    }
}
