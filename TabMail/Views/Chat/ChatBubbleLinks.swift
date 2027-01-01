/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI

/// A chat bubble's text with its links (ios#2433). A bubble shows only the site of a web address
/// ("accounts.example.com/…"), or a mail link's recipient. The text is what the AI, or the user, wrote, so its
/// address is only looked up: at the tap, the one address of the email itself that it stands for opens (`url(for:emailId:)`),
/// under the email view's own rules (`RenderLinkPolicy`). Nothing is read or fetched before the tap.
struct ChatBubbleLinks: Equatable {
    enum Piece: Equatable {
        case text(String)
        case link(Link)
    }

    struct Link: Equatable, Sendable {
        /// The address as the bubble's text has it.
        let written: String
        let target: Target
    }

    /// Where an address leads, as far as a bubble shows it. All of it is ASCII, and the site is in lower case, so it reads
    /// as what it is.
    enum Target: Equatable, Sendable {
        /// A web address: its host, with the port when there is one; `hasMore` when more than the site follows.
        case site(String, hasMore: Bool)
        case mail(to: String)

        /// What the bubble shows. The site is never cut.
        var shown: String {
            switch self {
            case .site(let site, let hasMore): hasMore ? site + "/\u{2026}" : site
            case .mail(let recipient): recipient
            }
        }

        /// What VoiceOver reads.
        var spoken: String {
            switch self {
            case .site(let site, _): site
            case .mail(let recipient): recipient
            }
        }

        /// VoiceOver's action for the link.
        var actionTitle: String {
            switch self {
            case .site: "Open \(spoken)"
            case .mail: "Email \(spoken)"
            }
        }

        /// The target of `address`, or nil for one that stays plain text: no web or mail address, or one that could
        /// read as another. So does one with anything outside ASCII: that can be the words written right behind an
        /// address, which the short form would leave out. The site is read from the address as written and must be the
        /// host `URL` will open.
        init?(_ address: String) {
            guard address.unicodeScalars.allSatisfy({ $0.isASCII && $0 != "\\" }),
                  let url = URL(string: address) else { return nil }
            if let request = MailtoRequest.parse(url) {
                guard request.to.count == 1, let recipient = request.to.first, let at = recipient.lastIndex(of: "@"),
                      recipient.unicodeScalars.allSatisfy({ ChatBubbleLinks.isPlain($0) || "@_+%".unicodeScalars.contains($0) }) else { return nil }
                self = .mail(to: "\(recipient[..<at])\(recipient[at...].lowercased())")
                return
            }
            guard RenderLinkPolicy.dispatch(for: url, documentURL: nil) == .openExternally,
                  let host = url.host(percentEncoded: true), let start = address.range(of: "://")?.upperBound else { return nil }
            let scalars = address[start...].unicodeScalars
            let authority = scalars.prefix { !"/?#".unicodeScalars.contains($0) }
            let site = String(authority.split(separator: "@", omittingEmptySubsequences: false).last ?? authority)
            guard site == host + (url.port.map { ":\($0)" } ?? ""),
                  site.unicodeScalars.allSatisfy({ ChatBubbleLinks.isPlain($0) || $0 == ":" }) else { return nil }
            let rest = String(scalars[authority.endIndex...])
            self = .site(site.lowercased(), hasMore: !rest.isEmpty && rest != "/")
        }
    }

    let pieces: [Piece]

    var links: [Link] {
        pieces.compactMap { if case .link(let link) = $0 { link } else { nil } }
    }

    init(_ text: String) {
        // A text that turns its reading direction could show a site it does not name: no link in it.
        guard text.contains(":"), !text.unicodeScalars.contains(where: Self.turnsDirection) else {
            pieces = [.text(text)]
            return
        }
        var pieces: [Piece] = []
        let found = Self.addresses(in: text)
        for (index, piece) in found.enumerated() {
            switch piece {
            case .text(let plain): pieces.append(.text(plain))
            case .address(let written, let words, let source):
                guard let target = Target(written) else {
                    pieces.append(.text(source))
                    continue
                }
                let link = Piece.link(Link(written: written, target: target))
                // A link's own words stay, with the site behind them, unless they are that site.
                if let words, !words.isEmpty, ![target.spoken, target.shown].contains(where: { $0.lowercased() == words.lowercased() }),
                   Target(words) != target {
                    pieces += [.text(words + " ("), link, .text(")")]
                } else if Self.standsApart(after: pieces, before: found[(index + 1)...]) {
                    pieces.append(link)
                } else {
                    pieces += [.text("("), link, .text(")")]
                }
            }
        }
        self.pieces = pieces
    }

    // MARK: - Shown

    /// The bubble's words. With `linkColor`, each link is underlined in it and can be tapped: the tap carries only the
    /// link's place in the text (`link(for:)`), never an address, so nothing can open unchecked. Without, plain words.
    /// Either way a site is set apart from the words around it (U+2066, U+2069): it reads left to right in any language.
    func shown(linkColor: Color? = nil) -> AttributedString {
        var out = AttributedString()
        var place = 0
        for piece in pieces {
            switch piece {
            case .text(let plain): out += AttributedString(plain)
            case .link(let link):
                var run = AttributedString("\u{2066}" + link.target.shown + "\u{2069}")
                if let linkColor {
                    run.link = URL(string: "\(Self.tapScheme):\(place)")
                    run.foregroundColor = linkColor
                    run.underlineStyle = .single
                }
                out += run
                place += 1
            }
        }
        return out
    }

    /// The words as VoiceOver reads them.
    var spoken: String {
        pieces.map { piece in
            switch piece {
            case .text(let plain): plain
            case .link(let link): link.target.spoken
            }
        }.joined()
    }

    /// The link a tap in `shown` stands for.
    func link(for tapped: URL) -> Link? {
        guard tapped.scheme == Self.tapScheme, let place = Int(tapped.absoluteString.dropFirst(Self.tapScheme.count + 1)),
              links.indices.contains(place) else { return nil }
        return links[place]
    }

    private static let tapScheme = "chat-bubble-link"

    // MARK: - Reading addresses

    private enum Found {
        case text(String)
        /// `words`: a Markdown link's own words. `source`: the address, or the whole Markdown link, as written.
        case address(String, words: String?, source: String)

        /// The text it stands for, as written.
        var source: String {
            switch self {
            case .text(let source), .address(_, _, let source): source
            }
        }
    }

    /// Whether a link stands by itself between the words before it (`drawn`) and behind it (`rest`); if not, its site goes in
    /// parentheses. Before it only a space, a bracket or a quote; behind it the end or a space, with closing signs before that.
    /// A "/" before that space, or a "." after it, counts as touching.
    private static func standsApart(after drawn: [Piece], before rest: ArraySlice<Found>) -> Bool {
        switch drawn.last {
        case .link: return false
        case .text(let words):
            guard let beside = words.last, spaces.contains(beside) || "([<\"\u{201C}\u{AB}".contains(beside), lastSeen(in: drawn) != "/" else { return false }
        case nil: break
        }
        guard let next = rest.first?.source else { return true }
        let behind = next.drop { ".,;:!?\u{2026})]>\"\u{201D}\u{2019}\u{BB}".contains($0) }
        guard let beside = behind.first else { return rest.count == 1 }
        return spaces.contains(beside) && behind.unicodeScalars.first(where: isSeen) != "."
    }

    /// The last sign that shows in `drawn`; nil when that is a link's.
    private static func lastSeen(in drawn: [Piece]) -> Unicode.Scalar? {
        for piece in drawn.reversed() {
            guard case .text(let words) = piece else { return nil }
            if let sign = words.unicodeScalars.last(where: isSeen) { return sign }
        }
        return nil
    }

    private static func isSeen(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint && properties.generalCategory != .control
    }

    /// The spaces as wide as they look.
    private static let spaces: Set<Character> = [" ", "\n", "\r\n", "\t", "\u{A0}", "\u{3000}"]

    /// The one finder of bare addresses, the hidden-value filter's; it needs that filter's settings file.
    private static let finder = (try? PrivacyFilterConfig.bundled.get()).map { PrivacyLinkDetector(config: $0) }

    /// `text` split at its Markdown links and its bare web and mail addresses. The one reader, for a bubble and an email.
    private static func addresses(in text: String) -> [Found] {
        EmailFilter.markdownPieces(text).flatMap { piece -> [Found] in
            switch piece {
            case .link(let label, let destination, let source):
                return [.address(destination, words: label, source: source)]
            case .text(let plain):
                guard let finder else { return [.text(plain)] }
                let units = Array(plain.utf16)
                var found: [Found] = []
                var copied = 0
                for range in finder.bareLinks(units, taken: [Bool](repeating: false, count: units.count)) {
                    if copied < range.lowerBound { found.append(.text(String(decoding: units[copied..<range.lowerBound], as: UTF16.self))) }
                    let address = String(decoding: units[range], as: UTF16.self)
                    found.append(.address(address, words: nil, source: address))
                    copied = range.upperBound
                }
                if copied < units.count { found.append(.text(String(decoding: units[copied...], as: UTF16.self))) }
                return found
            }
        }
    }

    /// An ASCII letter or digit, a dot or a hyphen.
    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
            || scalar == "." || scalar == "-"
    }

    /// An embedding, override or isolate of the reading direction.
    private static func turnsDirection(_ scalar: Unicode.Scalar) -> Bool {
        ("\u{202A}"..."\u{202E}").contains(scalar) || ("\u{2066}"..."\u{2069}").contains(scalar)
    }

    // MARK: - Opening

    /// The address of `email` (its plain text, the form the AI read it in) that `link` stands for: the very same one, byte
    /// for byte, so it leads where the bubble said. The marks the AI copies from that form are gone from a stored text before a bubble
    /// shows it (`EmailFilter.exactAddresses`).
    static func url(for link: Link, in email: String) -> URL? {
        let isItsOwn = addresses(in: email).contains { if case .address(let own, _, _) = $0 { own.utf8.elementsEqual(link.written.utf8) } else { false } }
        return isItsOwn ? URL(string: link.written) : nil
    }

    /// `url(for:in:)` for a stored email, read once, by its id, as the email's own screen reads it. Nil when its text is
    /// not on this device.
    @concurrent
    static func url(for link: Link, emailId: String) async -> URL? {
        let body = try? await AppDatabase.dbPool.pool.read { db in try MessageBody.fetchOne(db, key: emailId) }
        guard let html = body?.htmlContent, let text = EmailFilter.extractPlainText(htmlBody: html, textBody: nil) else { return nil }
        return url(for: link, in: text)
    }
}
