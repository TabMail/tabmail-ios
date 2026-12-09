/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One hidden value's stand-in in model text: `[KIND_tag]`, or for the site kind `[LINK_tag site]` / `[LINK_tag]`.
/// The kind is upper case, the tag is the drawer's random tag, and the site is `PrivacySite`'s ASCII site. This is
/// the only spelling the filter writes and the only one restore fills.
struct PrivacyPlaceholder: Hashable {
    let kind: String
    let tag: String
    /// Only for the config's site kind; nil writes the placeholder with no site.
    let site: String?

    /// The written placeholder.
    var text: String {
        if let site { return "[\(kind)_\(tag) \(site)]" }
        return "[\(kind)_\(tag)]"
    }

    /// Every spelling of this placeholder that restore fills: the written one, and for a placeholder with a site
    /// also the one with no site. The same tag with another site is not one of them.
    var fillableSpellings: [String] {
        guard site != nil else { return [text] }
        return [text, "[\(kind)_\(tag)]"]
    }
}

/// The two pattern-shaped forms that make an answer unresolved, built from the config's parts. Each app builds the
/// same patterns from the same parts; the shared vectors pin that they match the same strings.
struct PrivacyPlaceholderPatterns {
    /// `[` + a configured kind + `_` + a run of tag-alphabet characters + `]` or a space: any tag-shaped
    /// placeholder, issued or not. Upper-case or underscored text after the kind is not a tag run.
    let tagShaped: NSRegularExpression
    /// `[` + the site kind + one space: the start of a link placeholder whose tag was dropped.
    let tagDroppedLinkStart: [UInt16]
    /// The host characters of a tag-dropped link: the site characters in either case, and the dot.
    let hostCharacters: Set<UInt16>

    init(config: PrivacyFilterConfig) throws {
        let kinds = config.kinds.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let tagRun = Self.characterClass(config.tag.alphabet)
        tagDroppedLinkStart = Array("[\(config.siteKind) ".utf16)
        hostCharacters = Set((config.site.characters + config.site.characters.uppercased() + ".").utf16)
        do {
            tagShaped = try NSRegularExpression(pattern: "\\[(?:\(kinds))_\(tagRun)+[\\] ]")
        } catch {
            throw PrivacyFilterError.invalidConfig("patterns")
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
