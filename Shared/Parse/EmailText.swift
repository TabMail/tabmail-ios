/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One text of an email, as a mail server or Gmail reader hands it over: a page (`text/html`) or a plain one.
struct EmailText: Sendable {
    /// What a text has to show.
    enum Content: Int, Comparable, Sendable {
        case nothing, words, page
        static func < (one: Content, other: Content) -> Bool { one.rawValue < other.rawValue }
    }

    let isPage: Bool
    let text: String
    let content: Content
    /// Every `multipart/alternative` around it, and which of its versions this text belongs to.
    let versions: [Version]

    struct Version: Sendable {
        /// Where the alternative stands in the email.
        let alternative: [Int]
        let branch: Int
    }

    init(isPage: Bool, text: String, versions: [Version]) {
        self.isPage = isPage
        self.text = text
        self.versions = versions
        content = if isPage { HTMLText.showsNothing(text) ? .nothing : .page } else { text.allSatisfy(\.isWhitespace) ? .nothing : .words }
    }

    /// The page that shows all of `texts` in the email's order. Nil when none of them is a page with something to see:
    /// the email is its plain text then, which `orWords` makes a page too.
    ///
    /// The versions of an alternative are one text (RFC 2046, 5.1.4), of which one is shown. All others are independent of
    /// each other and stand in the order the email has them (5.1.3), such as a mailing list's footer after a page. A
    /// thin line parts a plain text from a page.
    static func page(of texts: [EmailText], orWords: Bool = false) -> String? {
        let shown = shownVersions(of: texts).filter { $0.content != .nothing }
        guard shown.contains(where: { $0.isPage || orWords }) else {
            // Pages with nothing to see stay as they were sent, when there are no words to show instead.
            let pages = texts.filter(\.isPage)
            return shown.isEmpty && !pages.isEmpty ? joined(pages) : nil
        }
        return joined(shown)
    }

    /// The page of an attached email. Its block holds no whole HTML document, so each page goes into it without its own
    /// tags and hidden parts, and nothing of a blank one.
    static func attachedPage(of texts: [EmailText], orWords: Bool) -> String? {
        page(of: texts.filter { !$0.text.allSatisfy(\.isWhitespace) }.map {
            $0.isPage ? EmailText(isPage: true, text: EmlMarker.extractBodyContent(from: $0.text), versions: $0.versions) : $0
        }, orWords: orWords)
    }

    /// The email's plain texts in its order, one version of each alternative. Nil when it has none.
    static func plain(of texts: [EmailText]) -> String? {
        let plain = texts.filter { !$0.isPage }
        return plain.isEmpty ? nil : shownVersions(of: plain).map(\.text).joined()
    }

    /// Whether another version of a text with these `versions` is one of the `pages`, and has something to see.
    static func isCovered(_ versions: [Version], by pages: [[Int]: Int]) -> Bool {
        versions.contains { version in pages[version.alternative].map { $0 != version.branch } ?? false }
    }

    /// The version that is shown of each alternative with something to see: the first with a page, or else the first
    /// with words.
    static func shownBranches(of texts: [EmailText]) -> [[Int]: Int] {
        var best: [[Int]: (branch: Int, content: Content)] = [:]
        for text in texts {
            for version in text.versions where text.content > best[version.alternative]?.content ?? .nothing {
                best[version.alternative] = (version.branch, text.content)
            }
        }
        return best.mapValues(\.branch)
    }

    /// The version a draft opens with, of an alternative whose versions have `contents` to show (nil: no text): the last
    /// one, the richest (RFC 2046, 5.1.4), that has something to see. A save replaces the draft on the server, so a
    /// version with nothing in it must not stand for the words beside it. When none has anything, the last one.
    static func lastToShow(_ contents: [Content?]) -> Int? {
        contents.lastIndex { ($0 ?? .nothing) != .nothing } ?? contents.lastIndex { $0 != nil }
    }

    private static func shownVersions(of texts: [EmailText]) -> [EmailText] {
        let shown = shownBranches(of: texts)
        return texts.filter { !isCovered($0.versions, by: shown) }
    }

    private static func joined(_ texts: [EmailText]) -> String {
        var page = "", before: EmailText?
        // The screen takes a page that starts as a whole document out of its `<html>` and `<body>`. Words before it must not
        // keep it from that, or the styles it has for them would be the app's own.
        if texts.first?.isPage == false, texts.contains(where: { $0.isPage && EmailFilter.looksLikeHTMLDocument($0.text) }) {
            page = "<!DOCTYPE html>"
        }
        for text in texts {
            if let before, before.isPage != text.isPage {
                page += "<hr style=\"border:0;border-top:1px solid rgba(128,128,128,0.4);margin:12px 0;\">"
            }
            page += text.isPage ? text.text : EmailFilter.plainTextToPagePart(text.text)
            before = text
        }
        return page
    }
}
