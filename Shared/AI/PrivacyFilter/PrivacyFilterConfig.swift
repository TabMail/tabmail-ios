/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A filter step that cannot complete. The request it belongs to is not sent (fail closed), and no retry resends it.
enum PrivacyFilterError: Error, Equatable {
    /// `privacy-filter-config.json` is missing, does not decode, or breaks a fixed point of the placeholder format.
    case invalidConfig(String)
    /// The tag drawer reached its configured redraw cap without a usable tag.
    case tagDrawExhausted
}

/// The filter's shared config, read from `privacy-filter-config.json`. Thunderbird and Voice ship the same bytes, and
/// the shared test vectors record its SHA-256, so the apps cannot drift apart. Every number, alphabet and list the
/// filter uses comes from here. The placeholder patterns are built from its parts (`PrivacyPlaceholder`).
struct PrivacyFilterConfig: Decodable, Equatable {
    struct Tag: Decodable, Equatable {
        let length: Int
        let firstAlphabet: String
        let alphabet: String
        let digits: String
        let minimumDigits: Int
        let maximumDraws: Int
    }

    struct Site: Decodable, Equatable {
        /// The characters a site label may hold once the host is in ASCII form.
        let characters: String
        /// The longest host label, in octets (DNS's 63). A longer label gets no site.
        let maximumLabelLength: Int
        /// Country second-level forms (`co.uk`): a host ending in one keeps its last three labels as the site.
        let countrySecondLevel: [String]
    }

    struct Deletion: Decodable, Equatable {
        /// Closed code-point ranges deleted from every text before detection: the characters the backend deletes
        /// before the model.
        let codePointRanges: [[UInt32]]
    }

    let version: Int
    let kinds: [String]
    let siteKind: String
    let tag: Tag
    let site: Site
    let deletion: Deletion

    static let resourceName = "privacy-filter-config"

    /// The bundled config, read and checked once. A config that is missing or breaks a fixed point is an error for
    /// every caller, never replaced by built-in values.
    static let bundled: Result<PrivacyFilterConfig, PrivacyFilterError> = load(from: .main)

    static func load(from bundle: Bundle) -> Result<PrivacyFilterConfig, PrivacyFilterError> {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            return .failure(.invalidConfig("missing"))
        }
        do {
            return decode(try Data(contentsOf: url))
        } catch {
            return .failure(.invalidConfig("unreadable"))
        }
    }

    static func decode(_ data: Data) -> Result<PrivacyFilterConfig, PrivacyFilterError> {
        guard let config = try? JSONDecoder().decode(PrivacyFilterConfig.self, from: data) else {
            return .failure(.invalidConfig("undecodable"))
        }
        if let problem = config.problem { return .failure(.invalidConfig(problem)) }
        return .success(config)
    }

    /// The first fixed point of the placeholder format this config breaks, or nil. The tag is at least five
    /// characters, starts with a lower-case letter and holds a digit, from lower-case letters and digits only: the
    /// guess space and the unresolved rules rely on all of it, so a longer tag is allowed and nothing narrower is.
    var problem: String? {
        let lower = "abcdefghijklmnopqrstuvwxyz"
        let digitSet = "0123456789"
        if tag.length < 5 { return "tag length" }
        if Set(tag.firstAlphabet) != Set(lower) || tag.firstAlphabet.count != lower.count { return "tag first alphabet" }
        if Set(tag.alphabet) != Set(lower + digitSet) || tag.alphabet.count != lower.count + digitSet.count { return "tag alphabet" }
        if Set(tag.digits) != Set(digitSet) || tag.digits.count != digitSet.count { return "tag digits" }
        // Exactly one: a higher minimum removes tags from the space, which only a longer tag may grow.
        if tag.minimumDigits != 1 { return "tag minimum digits" }
        if tag.maximumDraws < 1 { return "tag maximum draws" }
        if kinds.isEmpty || Set(kinds).count != kinds.count { return "kinds" }
        // Per scalar, not per Character: `B` + U+0301 is one Character that a Character range would accept.
        let upper = UInt32(UInt8(ascii: "A"))...UInt32(UInt8(ascii: "Z"))
        if kinds.contains(where: { $0.isEmpty || !$0.unicodeScalars.allSatisfy({ upper.contains($0.value) }) }) { return "kind spelling" }
        if !kinds.contains(siteKind) { return "site kind" }
        // Exactly the host characters of a link placeholder's site within a label (the dot separates labels): the
        // tag-dropped-link rule and the exact spelling of a link placeholder rely on this set, so a config may not
        // widen or narrow it.
        let siteSet = lower + digitSet + "-"
        if Set(site.characters) != Set(siteSet) || site.characters.count != siteSet.count { return "site characters" }
        if site.maximumLabelLength < 1 || site.maximumLabelLength > 63 { return "site label length" }
        // Every app must delete the same text, and an app that deletes by UTF-16 code unit can neither address a
        // scalar above the BMP nor tell a surrogate in a pair from an unpaired one, so a range stays below 0xD800.
        if deletion.codePointRanges.contains(where: { $0.count != 2 || $0[0] > $0[1] || $0[1] >= 0xD800 }) { return "deletion ranges" }
        return nil
    }
}
