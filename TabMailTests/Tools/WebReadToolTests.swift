/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

@Suite("WebReadTool Argument Validation")
struct WebReadToolArgumentTests {

    @Test("Tool name is web_read")
    func toolName() {
        let tool = WebReadTool()
        #expect(tool.name == "web_read")
    }

    @Test("Missing url returns error")
    func missingUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: [:])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Non-string url (int) returns error")
    func intUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .int(42)])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Non-string url (bool) returns error")
    func boolUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .bool(true)])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Non-string url (array) returns error")
    func arrayUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .array([.string("http://example.com")])])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Non-string url (dictionary) returns error")
    func dictUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .dictionary(["k": .string("v")])])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Empty string url returns error")
    func emptyUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("")])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("Whitespace-only url returns error")
    func whitespaceUrl() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("   ")])
        #expect(result.contains("invalid or missing url"))
    }

    @Test("ftp:// scheme returns error")
    func ftpScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("ftp://example.com/file.txt")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }

    @Test("file:// scheme returns error")
    func fileScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("file:///etc/passwd")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }

    @Test("mailto: scheme returns error")
    func mailtoScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("mailto:user@example.com")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }

    @Test("URL without scheme returns error")
    func noScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("example.com/page")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }

    @Test("javascript: scheme returns error")
    func javascriptScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("javascript:alert(1)")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }

    @Test("data: scheme returns error")
    func dataScheme() async throws {
        let tool = WebReadTool()
        let result = try await PrivacyToolHarness.output(of: tool, arguments: ["url": .string("data:text/html,<h1>hello</h1>")])
        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
    }
}

@Suite("web_read reads pages over https only")
struct WebReadToolHTTPSOnlyTests {

    private static func read(_ url: String, over http: FakeHTTP.Scenario) async throws -> String {
        try await PrivacyToolHarness.output(of: WebReadTool(session: http.session), arguments: ["url": .string(url)])
    }

    @Test("An http address is refused and nothing is requested",
          arguments: ["http://example.com/page", "HTTP://example.com/page", "http://192.0.2.10/page"])
    func httpAddressIsRefused(_ url: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/page", response: .bytes(Data("page text".utf8), contentType: "text/plain"))

        let result = try await Self.read(url, over: http)

        #expect(PrivacyToolHarness.error(result) == "Only https:// URLs are supported")
        #expect(http.recordedCalls().isEmpty)
    }

    @Test("A redirect to an http address is not followed, and the answer says why")
    func redirectToHTTPIsNotFollowed() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/start", response: .redirect(to: "http://example.com/page"))
        http.register(path: "/page", response: .bytes(Data("page text".utf8), contentType: "text/plain"))

        let result = try await Self.read("https://example.com/start", over: http)

        #expect(PrivacyToolHarness.error(result)
                == "The page redirects to an http:// address, and only https:// URLs are supported")
        #expect(http.recordedCalls().map(\.url) == ["https://example.com/start"])
    }

    @Test("A redirect to an https address is followed", arguments: ["https://www.example.com/page", "/page"])
    func redirectToHTTPSIsFollowed(_ location: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/start", response: .redirect(to: location))
        http.register(path: "/page", response: .bytes(Data("page text".utf8), contentType: "text/plain"))

        let result = try await Self.read("https://example.com/start", over: http)

        #expect(result.contains("page text"))
        #expect(http.recordedCalls().count == 2)
    }
}

@Suite("WebReadTool HTML Text Extraction")
struct WebReadToolHTMLTests {

    @Test("Strips HTML tags")
    func stripsHTMLTags() {
        let html = "<p>Hello <b>world</b></p>"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("Hello"))
        #expect(text.contains("world"))
        #expect(!text.contains("<p>"))
        #expect(!text.contains("<b>"))
    }

    @Test("Removes script tags and content")
    func removesScriptTags() {
        let html = "<p>Keep this</p><script>var x = 1;</script><p>And this</p>"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("Keep this"))
        #expect(text.contains("And this"))
        #expect(!text.contains("var x"))
    }

    @Test("Removes style tags and content")
    func removesStyleTags() {
        let html = "<style>.red { color: red; }</style><p>Visible</p>"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("Visible"))
        #expect(!text.contains("color"))
    }

    @Test("br tags become newlines")
    func brBecomesNewline() {
        let html = "Line 1<br>Line 2<br/>Line 3"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("Line 1"))
        #expect(text.contains("Line 2"))
        #expect(text.contains("Line 3"))
    }

    @Test("Decodes common HTML entities")
    func decodesHTMLEntities() {
        let html = "&amp; &lt; &gt; &quot; &#39; &nbsp;"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("&"))
        #expect(text.contains("<"))
        #expect(text.contains(">"))
        #expect(text.contains("\""))
        #expect(text.contains("'"))
    }

    @Test("Decodes numeric HTML entities")
    func decodesNumericEntities() {
        let html = "&#65;&#66;&#67;"  // ABC
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("ABC"))
    }

    @Test("Decodes hex HTML entities")
    func decodesHexEntities() {
        let html = "&#x41;&#x42;&#x43;"  // ABC
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("ABC"))
    }

    @Test("Removes nav, footer, header, aside blocks")
    func removesLayoutBlocks() {
        let html = "<nav>Menu</nav><p>Content</p><footer>Footer</footer>"
        let text = WebReadTool.extractTextFromHTML(html)
        #expect(text.contains("Content"))
        #expect(!text.contains("Menu"))
        #expect(!text.contains("Footer"))
    }

    @Test("Collapses multiple newlines")
    func collapsesNewlines() {
        let html = "<p>A</p><p></p><p></p><p>B</p>"
        let text = WebReadTool.extractTextFromHTML(html)
        // Should not have more than 2 consecutive newlines
        #expect(!text.contains("\n\n\n"))
    }

    @Test("Empty HTML returns empty")
    func emptyHTML() {
        let text = WebReadTool.extractTextFromHTML("")
        #expect(text.isEmpty)
    }
}

// MARK: - Linear-time conversion

/// The conversion gives exactly what the earlier regex-only conversion gave (kept below as the oracle), on fixed pages,
/// edge cases and seeded random pages, and a page of unusual markup converts in time linear in its size.
@Suite("WebReadTool HTML Text Extraction Cost")
struct WebReadToolHTMLCostTests {

    /// The earlier conversion, verbatim: the oracle.
    static func legacyExtract(_ html: String) -> String {
        var text = html

        // Remove script/style/nav/footer/header/aside/iframe/noscript blocks
        let tagsToRemove = ["script", "style", "nav", "footer", "header", "aside", "iframe", "noscript"]
        for tag in tagsToRemove {
            // Pattern: <tag ...>...</tag> (non-greedy, case-insensitive)
            if let regex = try? NSRegularExpression(
                pattern: "<\(tag)\\b[^>]*>.*?</\(tag)>",
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            ) {
                text = regex.stringByReplacingMatches(
                    in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
                )
            }
        }

        // Replace <br>, <br/>, <p>, <div>, <li>, <tr> with newlines
        if let brRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</div>|</li>|</tr>", options: .caseInsensitive) {
            text = brRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n"
            )
        }

        // Strip remaining HTML tags
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            text = tagRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
            )
        }

        // Decode common HTML entities
        text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Decode numeric HTML entities (&#NNN; and &#xHHH;)
        if let numericRegex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let nsText = text as NSString
            let matches = numericRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let codeStr = nsText.substring(with: match.range(at: 1))
                if let code = UInt32(codeStr), let scalar = Unicode.Scalar(code) {
                    text = (text as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        if let hexRegex = try? NSRegularExpression(pattern: "&#x([0-9a-fA-F]+);") {
            let nsText = text as NSString
            let matches = hexRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let codeStr = nsText.substring(with: match.range(at: 1))
                if let code = UInt32(codeStr, radix: 16), let scalar = Unicode.Scalar(code) {
                    text = (text as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }

        // Collapse multiple newlines and spaces
        if let multiNewline = try? NSRegularExpression(pattern: "\\n\\s*\\n\\s*\\n") {
            text = multiNewline.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\n"
            )
        }
        if let multiSpace = try? NSRegularExpression(pattern: "[ \\t]+") {
            text = multiSpace.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
            )
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let pages: [String] = [
        "<html><head><title>T</title><style>p { color: red }</style></head><body><nav>Menu</nav><p>Hello &amp; welcome</p><script>var a = '<p>';</script><footer>F</footer></body></html>",
        "<div>One<br>Two<br />Three</div><ul><li>A</li><li>B</li></ul><table><tr><td>1</td></tr></table>",
        "<SCRIPT type=x>bad</SCRIPT><Style>x</sTyle>kept<NoScript>n</NOSCRIPT>",
        "<navbar>kept</navbar><nav>gone</nav><header>h</header><headers>kept</headers>",
        "<script>never closed and <p>text</p> after",
        "<script <script <script </script> tail",
        "a < b and c > d and e < f",
        "x <script\u{301}>accent</script> y <script_x>u</script> <script1>d</script>",
        "&#65;&#x42;&#1114112;&#xD800;&#x1F600;&#0;&#99999999999; &amp;#65; &#39;",
        "Line\r\n\r\n\r\n\r\nNext\n \n \n end\t\t tabs",
        "emoji 😀 <b>bold</b> 中文 <p>é</p>",
        "<iframe src=x></iframe><aside>s</aside><><a href='>'>link</a>",
        "",
        ">>>",
        "<<<<<<",
        // A format or combining character after a tag name: ICU's `\b` finds no boundary there, so no block.
        "<nav\u{AD}>a</nav>b", "<script\u{200B}>c</script>d", "<style\u{FEFF}>e</style>f", "<nav\u{200D}>g</nav>h",
        "<nav\u{200C}>i</nav>j", "<nav\u{20DD}>k</nav>l", "<nav\u{1D165}>m</nav>n", "<aside\u{E0020}>o</aside>p",
        // A spacing mark that is neither a grapheme extender nor alphabetic: a word character all the same.
        "<nav\u{0F3E}>q</nav>r", "<style\u{ABEC}>s</style>t",
        // A closing tag right after the opener's name, and a block between words.
        "a<script</script>b", "a<script>x</script>b",
    ]

    @Test func fixedPagesMatchTheEarlierConversion() {
        for page in Self.pages {
            #expect(WebReadTool.extractTextFromHTML(page) == Self.legacyExtract(page), "\(page)")
        }
    }

    /// Browsers read tag names in ASCII only: a Unicode case variant (`<ſcript>`, which the earlier pattern's case
    /// folding matched) is no block.
    @Test func aNonASCIITagSpellingIsNoBlock() {
        let text = WebReadTool.extractTextFromHTML("<\u{17F}cript>a</script>b")
        #expect(text.contains("a") && text.contains("b"))
    }

    /// The same for a closing tag: `</ſcript>` ends no block, so the block runs to the ASCII one.
    @Test func aNonASCIIClosingTagEndsNoBlock() {
        #expect(WebReadTool.extractTextFromHTML("<script>a</\u{17F}cript>b</script>c") == "c")
    }

    /// Pages built from HTML fragments in random order, seeded so a failure reproduces. Tag names are spelled in ASCII:
    /// the earlier pattern also matched a Unicode case variant (`<ſcript>`), which no browser reads as a tag.
    @Test func randomPagesMatchTheEarlierConversion() {
        let fragments = ["<script", "<script>", "</script>", "<SCRIPT x>", "</Script>", "<style>", "</style>", "<nav", "<navbar>",
                         "</nav>", "<noscript>", "</noscript>", "<", ">", "</", "<br>", "<br/>", "<BR  />", "</p>", "<p>", "</div>",
                         "</li>", "</tr>", "<b>", "&amp;", "&lt;", "&#65;", "&#x42;", "&#x1F600;", "&#xD800;", "&#;", "a", "word",
                         " ", "  ", "\t", "\n", "\r\n", "é", "😀", "\u{301}", "_", "1", "\u{AD}", "\u{200B}", "\u{200D}", "\u{20DD}"]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int(truncatingIfNeeded: (z ^ (z >> 31)) >> 1)
        }
        var mismatches = 0
        for _ in 0..<3000 {
            let page = (0..<(next() % 60)).map { _ in fragments[next() % fragments.count] }.joined()
            if WebReadTool.extractTextFromHTML(page) != Self.legacyExtract(page) {
                mismatches += 1
                Issue.record("mismatch: \(page.debugDescription)")
                if mismatches > 5 { break }
            }
        }
        #expect(mismatches == 0)
    }

    /// Pages of 200,000 characters of unclosed block openers, unclosed angle brackets and numeric entities. The earlier
    /// conversion took time that grew with the square of the size on each.
    @Test func unusualPagesConvertInLinearTime() {
        let size = 200_000
        let shapes = [
            String(repeating: "<script ", count: size / 8),
            String(repeating: "<script>x", count: size / 9),
            "<p>" + String(repeating: "< ", count: size / 2),
            String(repeating: "&#65;", count: size / 5),
            String(repeating: "&#x42;", count: size / 6),
        ]
        for page in shapes {
            let elapsed = ContinuousClock().measure { _ = WebReadTool.extractTextFromHTML(page) }
            #expect(elapsed < .seconds(2), "\(page.prefix(12).debugDescription): \(elapsed)")
        }
    }
}
