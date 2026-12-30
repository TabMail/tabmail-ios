/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// What an email's page becomes before the app shows it: which tags go, which are renamed, and that all else stays as
/// it was written.
@Suite("An email's page made ready to show")
struct EmailPageForDisplayTests {
    struct Page: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let html: String
        let shown: String

        init(_ name: String, _ html: String, _ shown: String) {
            testDescription = name
            self.html = html
            self.shown = shown
        }
    }

    static let lettersBesideTags = (
        html: """
        <!DOCTYPE html \u{0600}>\u{0301}\u{0600}<html><head x=\u{0600}>\u{0301}<style>p{a:b}</style>\u{0600}</head>\u{0301}<meta name=\u{0600}>\u{0301}\
        \u{0600}<body title=\u{0600}>\u{0301}one<p>two</p>\u{0600}</body>\u{0301}</html>\u{0301}
        """,
        shown: """
        \u{0301}\u{0600}<div><style>p{a:b}</style>\u{0301}\u{0301}\
        \u{0600}<div class="tm-email-body" title=\u{0600}>\u{0301}one<p>two</p>\u{0600}</div>\u{0301}</div>\u{0301}
        """
    )

    static let wholePages = [
        Page(
            "a whole page",
            """
            <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0//EN"><html lang="en"><head><meta charset="utf-8"><title>T</title>\
            <style type="text/css">p{color:red}</style><style>b{color:blue}</style></head><body bgcolor="white"><p>Hello</p></body></html>
            """,
            """
            <div lang="en"><style type="text/css">p{color:red}</style>
            <style>b{color:blue}</style><div class="tm-email-body" bgcolor="white"><p>Hello</p></div></div>
            """
        ),
        Page(
            "a body with a class", "<html><body class=\"mail\"><p>é 👋🏽</p></body></html>",
            "<div><div class=\"tm-email-body mail\"><p>é 👋🏽</p></div></div>"
        ),
        Page("letters that join the tags beside them", lettersBesideTags.html, lettersBesideTags.shown),
        Page(
            "a page that quotes a whole page",
            "<html><body>a<blockquote><html><body>b</body></html></blockquote>c</body></html>",
            "<div><div class=\"tm-email-body\">a<blockquote><html><body>b</body></html></blockquote>c</div></div>"
        ),
        Page(
            "a page in capitals", "<HTML><HEAD><TITLE>T</TITLE><STYLE>p{a:b}</STYLE></HEAD><BODY>x</BODY></HTML>",
            "<div><STYLE>p{a:b}</STYLE><div class=\"tm-email-body\">x</div></div>"
        ),
        Page(
            "meta tags among the words", "<html><body>One<meta name=\"a\">, two<meta name=\"b\"/> and <META name=\"c\">three</body></html>",
            "<div><div class=\"tm-email-body\">One, two and <META name=\"c\">three</div></div>"
        ),
        Page(
            "a tag whose name begins like html", "<htmlx>a</htmlx><html><body>b</body></html>",
            "<htmlx>a</htmlx><div><div class=\"tm-email-body\">b</div></div>"
        ),
        Page(
            "a tag whose name begins like body", "<html><bodyx>a</bodyx><body>b</body></html>",
            "<div><bodyx>a</bodyx><div class=\"tm-email-body\">b</div></div>"
        ),
        Page(
            "rules for the page itself",
            "<html><head><style><!-- body{margin:0} html, .a{b:c} :root{d:e} @media print{ BODY , p{f:g} } .z{} --></style></head><body>x</body></html>",
            "<div><style>.tm-email-body{margin:0}.a{b:c} @media print{ BODY , p{f:g} } .z{} </style><div class=\"tm-email-body\">x</div></div>"
        ),
        Page(
            "styles in the body",
            "<html><body>é<style>body,td{a:b}</style>one<STYLE media=\"all\">html{c:d}p{e:f}</STYLE>two<style></style></body></html>",
            "<div><div class=\"tm-email-body\">é<style>.tm-email-body, td{a:b}</style>one<STYLE media=\"all\">p{e:f}</STYLE>two<style></style></div></div>"
        ),
    ]

    @Test("A whole page becomes a part of the app's own page", arguments: wholePages)
    func wholePage(_ page: Page) {
        #expect(Array(EmailHTMLWrapper.unwrapFullHTMLDocument(page.html).utf8) == Array(page.shown.utf8))
    }

    @Test("A page that Foundation hands over becomes the same")
    func pageFromFoundation() {
        let (html, shown) = Self.lettersBesideTags
        let fromFoundation = NSMutableString(string: html).copy() as! NSString as String
        #expect(Array(EmailHTMLWrapper.unwrapFullHTMLDocument(fromFoundation).utf8) == Array(shown.utf8))
    }

    static let parts = [
        Page(
            "style sheet links",
            "<p>a<link rel=\"stylesheet\" href=\"https://example.com/a.css\">b<LINK href='https://example.com/b.css' REL = stylesheet/>c</p>",
            "<p>abc</p>"
        ),
        Page(
            "other links", "<p>a<link rel=\"icon\" href=\"https://example.com/a.png\">b</p>",
            "<p>a<link rel=\"icon\" href=\"https://example.com/a.png\">b</p>"
        ),
        Page(
            "a style sheet link after another link",
            "<p>a<link rel=\"icon\" href=\"https://example.com/a.png\">b<link rel=\"stylesheet\" href=\"https://example.com/a.css\">c</p>",
            "<p>a<link rel=\"icon\" href=\"https://example.com/a.png\">bc</p>"
        ),
        Page(
            "pictures from the web",
            "<p>é<img alt=\"A\" src=\"https://example.com/a.png\" width=\"1\">b<IMG\nSRC = 'http://example.com/b.png'>c</p>",
            "<p>é<img alt=\"A\" data-tmsrc=\"https://example.com/a.png\" width=\"1\">b<IMG data-tmsrc = 'http://example.com/b.png'>c</p>"
        ),
        Page(
            "pictures in several sizes",
            "<p><img src=\"cid:a\" srcset=\"cid:a 1x, https://example.com/a.png 2x, https://example.com/b.png 3x\"><img srcset='https://example.com/c.png'></p>",
            "<p><img src=\"cid:a\" data-tmsrcset=\"cid:a 1x, https://example.com/a.png 2x, https://example.com/b.png 3x\"><img data-tmsrcset='https://example.com/c.png'></p>"
        ),
        Page(
            "pictures of the email's own", "<p><img src=\"cid:a\" srcset=\"cid:b 2x\"><img src='data:image/gif;base64,AA'><img alt=\"none\"></p>",
            "<p><img src=\"cid:a\" srcset=\"cid:b 2x\"><img src='data:image/gif;base64,AA'><img alt=\"none\"></p>"
        ),
        Page(
            "an address with a greater-than sign",
            "<p><img src=\"https://example.com/?a>b\"><img srcset='https://example.com/?a>b 2x'></p>",
            "<p><img data-tmsrc=\"https://example.com/?a>b\"><img data-tmsrcset='https://example.com/?a>b 2x'></p>"
        ),
        Page(
            "a tag whose name begins like link", "<p>a<linkx rel=\"stylesheet\" href=\"https://example.com/a.css\">b</p>",
            "<p>a<linkx rel=\"stylesheet\" href=\"https://example.com/a.css\">b</p>"
        ),
        Page(
            "a tag whose name begins like img", "<p><imgx src=\"https://example.com/a.png\"></p>",
            "<p><imgx src=\"https://example.com/a.png\"></p>"
        ),
        Page("signs that mean something in a pattern", "<p>$1 \\1 <img src=\"https://example.com/$1?a=\\2\"></p>", "<p>$1 \\1 <img data-tmsrc=\"https://example.com/$1?a=\\2\"></p>"),
    ]

    @Test("Links to style sheets go, pictures from the web wait, all else stays", arguments: parts)
    func part(_ page: Page) {
        #expect(EmailHTMLWrapper.wrapHTML(page.html).contains(page.shown))
    }

    /// A picture or a font written into the page itself.
    static let file = String(repeating: "iVBORw0KGgo", count: 40_000)

    @Test("A web picture behind a picture written into the page waits too")
    func pictureBehindAnEmbeddedOne() {
        let embedded = "<img src=\"data:image/png;base64,\(Self.file)\">"
        let web = "<img src=\"https://example.com/a.png\"><img srcset='https://example.com/b.png 2x'>"
        let isShown = EmailHTMLWrapper.wrapHTML("<p>\(embedded)\(web)</p>")
            .contains(embedded + web.replacingOccurrences(of: " src", with: " data-tmsrc"))
        #expect(isShown)
    }

    @Test("Rules for the page itself behind a font written into it go too")
    func rulesBehindAnEmbeddedFont() {
        let font = "@font-face{font-family:A;src:url(data:font/woff2;base64,\(Self.file))}"
        let page = EmailHTMLWrapper.unwrapFullHTMLDocument(
            "<html><head><style>\(font)body{margin:0}html{a:b}p{c:d}</style></head><body>x</body></html>"
        )
        let isShown = page == "<div><style>\(font).tm-email-body{margin:0}p{c:d}</style><div class=\"tm-email-body\">x</div></div>"
        #expect(isShown)
    }
}
