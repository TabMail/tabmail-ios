/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Addresses as an email has them, and as the AI reads them. The Thunderbird add-on checks the same ones.
enum ExactAddressCases {
    static let code = "c9f0f895fb98ab91"
    static let addresses = [
        "https://trips.example.com/share/8f14e45fceea167a5a36dedd4bea2543?invite=\(code)",
        "https://files.example.com/a(1)/8f14e45fceea167a5a36dedd4bea2543?invite=\(code)",
        "https://shop.example.com/r;v=2/8f14e45fceea167a5a36dedd4bea2543?invite=\(code)",
        "https://en.example.org/wiki/Name",
        "https://en.example.org/wiki/Name_(city)",
        "https://docs.example.com/guide;v=2/start",
        "https://en.example.org/~sam/New_Name_(city)/a*b[1]?page=1&view=2",
    ]

    private static func html(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// An email's link to `address`, its words "Trip plan" or the address itself.
    static func link(_ address: String, asWords: Bool) -> String {
        "<a href=\"\(html(address))\">\(asWords ? html(address) : "Trip plan")</a>"
    }

    /// `address` as the AI reads it: what the app's own reader writes for a link of an email.
    static func given(_ address: String) throws -> String {
        let html = "<p>" + link(address, asWords: false) + "</p>"
        let text = try #require(EmailFilter.extractPlainText(htmlBody: html, textBody: nil))
        let from = try #require(text.range(of: "[Trip plan](")).upperBound
        let end = try #require(text.lastIndex(of: ")"))
        return String(text[from..<end])
    }

    /// `address` as the AI reads it where it is the link's own words.
    static func givenAsWords(_ address: String) throws -> String {
        let html = "<p>" + link(address, asWords: true) + "</p>"
        let text = try #require(EmailFilter.extractPlainText(htmlBody: html, textBody: nil))
        let from = try #require(text.range(of: "[")).upperBound
        let end = try #require(text.range(of: "](https://")).lowerBound
        return String(text[from..<end])
    }

    /// `address` as a link's own words in an email's raw text: exact, but with its marks (`words`) where square
    /// brackets in it would end the words.
    static func shownAsWords(_ address: String, given words: String) -> String {
        address.contains("[") ? words : address
    }
}

/// THE SYSTEM PROPERTY: an address the AI copied from an email's text reads as the email has it
/// (`EmailFilter.exactAddresses`). Everything that is no address stays as written, and a Markdown link stays as written
/// in a bubble.
@Suite("An address the AI copied from an email reads as the email has it")
struct ExactAddressTests {

    @Test("An address given to the AI reads exact again, on its own and in a link", arguments: ExactAddressCases.addresses)
    func givenAddressIsExact(address: String) throws {
        let given = try ExactAddressCases.given(address)
        let words = try ExactAddressCases.givenAsWords(address)
        for mode in [true, false] {
            for copied in [given, words] {
                #expect(EmailFilter.exactAddresses("Here it is: \(copied) (see you)", inMarkdownLinks: mode) == "Here it is: \(address) (see you)")
            }
            #expect(EmailFilter.exactAddresses(address, inMarkdownLinks: mode) == address, "an exact address stays as it is")
        }
        let link = "Here is [the plan](\(given))."
        #expect(EmailFilter.exactAddresses(link, inMarkdownLinks: false) == link, "a bubble: as written")
        #expect(EmailFilter.exactAddresses(link, inMarkdownLinks: true) == "Here is [the plan](\(address)).", "an email's raw text: exact")
        #expect(EmailFilter.exactAddresses("[\(words)](\(given))", inMarkdownLinks: true)
            == "[\(ExactAddressCases.shownAsWords(address, given: words))](\(address))")
    }

    /// In a link of an email's raw text the marks go only where the link reads back whole with the exact text.
    @Test("A link in an email's text keeps its marks where it would not read back whole without them", arguments: [
        // Only an opening bracket, one pair inside another, a semicolon: exact.
        ("https://files.example.com/a(1/b", "https://files.example.com/a(1/b"),
        ("https://files.example.com/a(b(1))/c", "https://files.example.com/a(b(1))/c"),
        ("https://files.example.com/a;b", "https://files.example.com/a;b"),
        // Only a closing bracket, a closing and an opening one, one closing bracket more: with the marks.
        ("https://files.example.com/a)1/b", #"https://files.example.com/a\)1/b"#),
        ("https://files.example.com/a)(1/b", #"https://files.example.com/a\)\(1/b"#),
        ("https://files.example.com/a(1))/b", #"https://files.example.com/a\(1\)\)/b"#),
        // A real backslash: with the marks.
        (#"https://files.example.com/a\(1)/b"#, #"https://files.example.com/a\\\(1\)/b"#),
        (#"https://files.example.com/a\b"#, #"https://files.example.com/a\\b"#),
    ])
    func linkReadsBack(address: String, inLink: String) throws {
        let given = try ExactAddressCases.given(address)
        let link = "[the plan](\(given))"
        #expect(EmailFilter.exactAddresses("See \(link), (\(link))", inMarkdownLinks: true) == "See [the plan](\(inLink)), ([the plan](\(inLink)))")
        #expect(EmailFilter.exactAddresses("See \(link)", inMarkdownLinks: false) == "See \(link)", "a bubble: as written")
        #expect(EmailFilter.exactAddresses("See \(given)", inMarkdownLinks: true) == "See \(address)", "on its own: exact")
    }

    @Test("A link keeps its marks only in the part that needs them", arguments: [
        (#"[https://a.example/x\_y](https://a.example/x\)y)"#, #"[https://a.example/x_y](https://a.example/x\)y)"#),
        (#"[https://a.example/x\[1\]](https://a.example/x\(1\))"#, #"[https://a.example/x\[1\]](https://a.example/x(1))"#),
        // Only an opening square bracket; a real backslash.
        (#"[https://a.example/x\[1](https://a.example/y\;1)"#, #"[https://a.example/x\[1](https://a.example/y;1)"#),
        (#"[https://a.example/x\\\_y](https://a.example/y\;1)"#, #"[https://a.example/x\\\_y](https://a.example/y;1)"#),
        // No address: as written.
        (#"[a \[note\]](notes\(1\))"#, #"[a \[note\]](notes\(1\))"#),
    ])
    func eachPartOnItsOwn(link: String, exact: String) {
        #expect(EmailFilter.exactAddresses(link, inMarkdownLinks: true) == exact)
    }

    /// Every sign the app's reader writes a backslash before comes back, the backslash itself included.
    @Test("Every sign the reader marks in an address is read back", arguments: ["\\", "(", ")", "<", ">", ";"])
    func everyMarkedSign(sign: String) throws {
        let address = "https://files.example.com/a\(sign)b"
        let given = try ExactAddressCases.given(address)
        #expect(given == "https://files.example.com/a\\\(sign)b", "control: the reader marks it")
        #expect(EmailFilter.exactAddresses(given, inMarkdownLinks: false) == address)
    }

    @Test("Every sign the reader marks in a link's words is read back in an address",
          arguments: ["\\", "[", "]", "`", "*", "_", "<", ">", "~"])
    func everyMarkedSignInWords(sign: String) throws {
        let address = "https://files.example.com/a\(sign)b"
        let given = try ExactAddressCases.givenAsWords(address)
        #expect(given == "https://files.example.com/a\\\(sign)b", "control: the reader marks it")
        #expect(EmailFilter.exactAddresses(given, inMarkdownLinks: false) == address)
    }

    @Test("An ampersand marked in a link's words is read back; an address that holds `&amp;` itself keeps it",
          arguments: ["https://files.example.com/r?a=1&b=2", "https://files.example.com/r?a=1&amp;b=2"])
    func ampersand(address: String) throws {
        let given = try ExactAddressCases.given(address), words = try ExactAddressCases.givenAsWords(address)
        #expect(words == address.replacingOccurrences(of: "&", with: "&amp;"), "control: the reader marks each one")
        #expect(given == address.replacingOccurrences(of: ";", with: "\\;"), "control: the reader marks the semicolon")
        #expect(EmailFilter.exactAddresses(given, inMarkdownLinks: false) == address)
        #expect(EmailFilter.exactAddresses(words, inMarkdownLinks: false) == address)
        #expect(EmailFilter.exactAddresses("Q&amp;A", inMarkdownLinks: false) == "Q&amp;A", "no address: as written")
    }

    @Test("Only an address changes, up to its white space", arguments: [
        // No address: as written.
        (#"Use C:\(old\) and \; here"#, #"Use C:\(old\) and \; here"#),
        (#"files.example.com/a\(1\)"#, #"files.example.com/a\(1\)"#),
        // The address ends at a space or a new line.
        (#"https://a.example.com/x\(1\) and \(this\)"#, #"https://a.example.com/x(1) and \(this\)"#),
        ("https://a.example.com/x\n\\(this\\)", "https://a.example.com/x\n\\(this\\)"),
        ("https://a.example.com/x\u{A0}\\(this\\)", "https://a.example.com/x\u{A0}\\(this\\)"),
        // Another backslash in an address, and one at the end.
        (#"https://a.example.com/x\y\"#, #"https://a.example.com/x\y\"#),
        // Capital letters, a mail address, two addresses.
        (#"HTTP://A.example.com/X\(1\)"#, "HTTP://A.example.com/X(1)"),
        (#"mailto:pat@example.com?subject=a\;b"#, "mailto:pat@example.com?subject=a;b"),
        (#"https://a.example.com/\(1\) https://b.example.com/\(2\)"#, "https://a.example.com/(1) https://b.example.com/(2)"),
        // A sign that carries an accent mark.
        ("https://a.example.com/x\\(\u{301}y", "https://a.example.com/x(\u{301}y"),
        ("", ""),
    ])
    func onlyAnAddress(text: String, exact: String) {
        for mode in [true, false] {
            #expect(EmailFilter.exactAddresses(text, inMarkdownLinks: mode) == exact)
        }
    }

    @Test("An address beside a link is exact while the link stays as written")
    func besideALink() throws {
        let link = #"[the plan](https://a.example.com/x\(1\))"#
        let text = #"https://b.example.com/\(2\) \#(link) https://c.example.com/\(3\)"#
        #expect(EmailFilter.exactAddresses(text, inMarkdownLinks: false) == "https://b.example.com/(2) \(link) https://c.example.com/(3)")
        #expect(EmailFilter.exactAddresses(text, inMarkdownLinks: true)
            == "https://b.example.com/(2) [the plan](https://a.example.com/x(1)) https://c.example.com/(3)")
        // A real backslash right before a sign: the reader doubles it, and it is kept.
        let real = #"https://files.example.com/a\(b"#
        let marked = try ExactAddressCases.given(real)
        #expect(marked == #"https://files.example.com/a\\\(b"#, "control: the reader marks both")
        #expect(EmailFilter.exactAddresses(marked, inMarkdownLinks: false) == real)
        // Two links stay; a link ends the address it touches.
        let two = #"\#(link) and \#(link) https://b.example.com/\(2\)"#
        #expect(EmailFilter.exactAddresses(two, inMarkdownLinks: false) == "\(link) and \(link) https://b.example.com/(2)")
        let touching = #"https://b.example.com/x\#(link)\(d\)"#
        #expect(EmailFilter.exactAddresses(touching, inMarkdownLinks: false) == touching)
    }
}
