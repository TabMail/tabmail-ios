/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One hidden value's stand-in in model text: `[KIND_id]`, or for the site kind `[LINK_id site]` / `[LINK_id]`.
/// The kind is upper case, the id is the value's keyed id (`PrivacyKey`) in lower case, and the site is
/// `PrivacySite`'s ASCII site. This is the only spelling the filter writes; restore reads the id in any letter case.
struct PrivacyPlaceholder: Hashable {
    let kind: String
    let id: String
    /// Only for the config's site kind; nil writes the placeholder with no site.
    let site: String?

    /// The written placeholder.
    var text: String {
        if let site { return "[\(kind)_\(id) \(site)]" }
        return "[\(kind)_\(id)]"
    }

    /// Every spelling of this placeholder that restore fills, its id in lower case: the written one, and for a
    /// placeholder with a site also the one with no site. The same id with another site is not one of them.
    var fillableSpellings: [String] {
        guard site != nil else { return [text] }
        return [text, "[\(kind)_\(id)]"]
    }

    /// This placeholder with no site: the one spelling a site-less token of its id reads as.
    var withoutSite: PrivacyPlaceholder { PrivacyPlaceholder(kind: kind, id: id, site: nil) }
}

/// The token grammar and the two pattern-shaped forms that make an answer unresolved, built from the config's parts.
/// Each app builds the same patterns from the same parts; the shared vectors (`idGrammar`, `answers`) pin that they
/// match the same strings.
struct PrivacyPlaceholderPatterns {
    /// `[` + a configured kind + `_` + either a run of the shaped alphabet (lower-case letters and digits, any length)
    /// or exactly an id's length of id characters in any letter case + `]` or a space: any token-shaped run, issued
    /// or not. So a mangled id (a character short, a letter ids never use) is token-shaped, and ordinary upper-case
    /// text after a kind (`[PHONE_NUMBER]`) is not.
    let tagShaped: NSRegularExpression
    /// A token: `[` + a configured kind + `_` + exactly an id's length of id characters in any letter case, then `]`,
    /// or for any kind one space, a site and `]` (`tokens(in:)` keeps a site only on the site kind).
    let token: NSRegularExpression
    let siteKind: String
    /// `[` + the site kind + one space: the start of a link placeholder whose tag was dropped.
    let tagDroppedLinkStart: [UInt16]
    /// The host characters of a tag-dropped link: the site characters in either case, and the dot.
    let hostCharacters: Set<UInt16>

    init(config: PrivacyFilterConfig) throws {
        let kinds = config.kinds.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let shapedRun = Self.characterClass(config.id.shapedAlphabet)
        let idCharacter = Self.characterClass(config.id.alphabet + config.id.alphabet.uppercased())
        let siteCharacter = Self.characterClass(config.site.characters + ".")
        let length = config.id.length
        siteKind = config.siteKind
        tagDroppedLinkStart = Array("[\(config.siteKind) ".utf16)
        hostCharacters = Set((config.site.characters + config.site.characters.uppercased() + ".").utf16)
        do {
            tagShaped = try NSRegularExpression(pattern: "\\[(?:\(kinds))_(?:\(shapedRun)+|\(idCharacter){\(length)})[\\] ]")
            token = try NSRegularExpression(pattern: "\\[(\(kinds))_(\(idCharacter){\(length)})(?: (\(siteCharacter)+))?\\]")
        } catch {
            throw PrivacyFilterError.invalidConfig("patterns")
        }
    }

    /// Every token in `text`, left to right, with its UTF-16 range: the kind as written, the id in lower case, and a
    /// site only on the site kind (a site on another kind is no token).
    func tokens(in text: String) -> [(range: Range<Int>, placeholder: PrivacyPlaceholder)] {
        let ns = text as NSString
        return token.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let kind = ns.substring(with: match.range(at: 1))
            let id = ns.substring(with: match.range(at: 2)).lowercased()
            let siteRange = match.range(at: 3)
            let site = siteRange.location == NSNotFound ? nil : ns.substring(with: siteRange)
            if site != nil, kind != siteKind { return nil }
            return (match.range.location..<(match.range.location + match.range.length), PrivacyPlaceholder(kind: kind, id: id, site: site))
        }
    }

    /// Whether `text` holds `[` + the site kind + one space + a run of host characters with a dot in it + `]`. A
    /// scan, not a regular expression: a host run holding dots would make a pattern backtrack on a long run without
    /// a closing bracket. Host characters hold no `[`, so the scans from two starts never overlap.
    func holdsTagDroppedLink(_ text: String) -> Bool {
        let units = Array(text.utf16)
        let close = UInt16(UInt8(ascii: "]")), dot = UInt16(UInt8(ascii: "."))
        var index = 0
        while index + tagDroppedLinkStart.count <= units.count {
            guard units[index..<(index + tagDroppedLinkStart.count)].elementsEqual(tagDroppedLinkStart) else {
                index += 1
                continue
            }
            var cursor = index + tagDroppedLinkStart.count
            var sawDot = false
            while cursor < units.count, hostCharacters.contains(units[cursor]) {
                if units[cursor] == dot { sawDot = true }
                cursor += 1
            }
            if sawDot, cursor < units.count, units[cursor] == close { return true }
            index = cursor
        }
        return false
    }

    /// A character class holding exactly `characters`, each escaped, so no config character acts as a range or a
    /// class operator.
    static func characterClass(_ characters: String) -> String {
        var seen = Set<UInt32>()
        var body = ""
        for scalar in characters.unicodeScalars where seen.insert(scalar.value).inserted {
            body += "\\x{" + String(scalar.value, radix: 16) + "}"
        }
        return "[" + body + "]"
    }
}

/// A text read as the apps' answer normalizer would show it, for the placeholder grammar only: each Unicode scalar
/// folded alone (NFKC, then `normalizeUnicode`'s own replacements: `【` and `】` to `[` and `]`, the special spaces to a
/// space, `…` to `...`), and a Markdown escape (a backslash before ASCII punctuation) read as the character it escapes.
/// Every projected unit keeps the source units it came from, so a match maps back to the literal's written spelling.
/// The literal rule and the answer check read text through this one projection, so a literal that a sink would show
/// as a token is a literal to both.
struct PrivacyLiteralProjection {
    /// The projected text, in UTF-16 units.
    let units: [UInt16]
    /// Per projected unit, the source units it came from.
    private let sources: [Range<Int>]

    private static let backslash = UInt16(UInt8(ascii: "\\"))
    private static let spaces: Set<Unicode.Scalar> = ["\u{00A0}", "\u{202F}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200A}",
                                                       "\u{200B}", "\u{2028}", "\u{2029}", "\u{205F}", "\u{3000}"]

    init(_ source: [UInt16]) {
        var units: [UInt16] = [], sources: [Range<Int>] = []
        units.reserveCapacity(source.count)
        sources.reserveCapacity(source.count)
        var index = 0
        while index < source.count {
            var end = index + 1
            if UTF16.isLeadSurrogate(source[index]), end < source.count, UTF16.isTrailSurrogate(source[end]) { end += 1 }
            if source[index] == Self.backslash, end < source.count, Self.isASCIIPunctuation(source[end]) {
                units.append(source[end])
                sources.append(index..<(end + 1))
                index = end + 1
                continue
            }
            for unit in Self.folded(String(decoding: source[index..<end], as: UTF16.self)).utf16 {
                units.append(unit)
                sources.append(index..<end)
            }
            index = end
        }
        self.units = units
        self.sources = sources
    }

    /// The source units of a non-empty range of projected units.
    func sourceRange(_ range: Range<Int>) -> Range<Int> {
        sources[range.lowerBound].lowerBound..<sources[range.upperBound - 1].upperBound
    }

    /// One scalar as the normalizer folds it. NFKC already gives `...` for `…` and a plain space for most of the special
    /// spaces; the cases below mirror `normalizeUnicode`'s own list so the two cannot drift apart.
    private static func folded(_ scalar: String) -> String {
        let folded = scalar.precomposedStringWithCompatibilityMapping
        switch folded {
        case "\u{3010}": return "["
        case "\u{3011}": return "]"
        case "\u{2026}": return "..."
        default:
            if folded.unicodeScalars.count == 1, let only = folded.unicodeScalars.first, spaces.contains(only) { return " " }
            return folded
        }
    }

    private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        0x21...0x2F ~= unit || 0x3A...0x40 ~= unit || 0x5B...0x60 ~= unit || 0x7B...0x7E ~= unit
    }
}
