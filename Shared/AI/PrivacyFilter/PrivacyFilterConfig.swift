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

    struct Detection: Decodable, Equatable {
        /// Closed code-point ranges detection reads through (Unicode's default-ignorable code points and U+FFFD),
        /// written out so every app reads the same set whatever Unicode version its runtime carries.
        let readThroughRanges: [[UInt32]]
        /// Closed code-point ranges (the control characters) that end every candidate.
        let candidateEndRanges: [[UInt32]]
        /// Closed code-point ranges of whitespace (Unicode `White_Space`).
        let whitespaceRanges: [[UInt32]]
        let link: Link
    }

    struct Link: Decodable, Equatable {
        /// The schemes of a web link, lower case.
        let schemes: [String]
        let mailtoScheme: String
        /// Besides whitespace and control characters, the characters that end a link outside Markdown.
        let endCharacters: String
        /// What a bare link does not take at its end: the punctuation that ends its sentence.
        let trailingPunctuation: String
        /// Opening and closing bracket pairs: a closing one at a bare link's end is not taken unless the link opens it.
        let bracketPairs: [String]
        /// Query or fragment parameter names that carry a credential or an identity, lower case. A name matches as a
        /// whole, or (for an entry of two or more characters) as one of its pieces between `wordSeparators` and at an
        /// ASCII lower-case letter or digit followed by an upper-case one.
        let parameterNames: [String]
        /// Path words after which any further segment or query is private, matched as a run of whole pieces of a
        /// segment, split as parameter names are.
        let authWords: [String]
        let wordSeparators: String
        /// The characters of an identifier run.
        let identifierCharacters: String
        /// The identifier characters that split a run into pieces.
        let identifierPieceSeparators: String
        /// An identifier run at least this long with a piece holding both a letter and a digit is an identifier (so
        /// a slug of words and numbers is not).
        let mixedIdentifierMinimum: Int
        let hexCharacters: String
        /// A run of hex characters at least this long holding a digit is an identifier.
        let hexIdentifierMinimum: Int
        /// An email address: one `@` between a local part of these characters and two or more labels of these.
        let emailLocalCharacters: String
        let emailDomainCharacters: String
        /// What separates the addresses of a `mailto:` link.
        let mailtoAddressSeparator: String
        /// The spellings of `&` that a link or a Markdown label is read with as `&`.
        let ampersandEntities: [String]
        /// What may join two letters inside a label word that stays visible (`don't`, `re-use`).
        let labelWordJoiners: String
    }

    let version: Int
    let kinds: [String]
    let siteKind: String
    let tag: Tag
    let site: Site
    let deletion: Deletion
    let detection: Detection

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
        for ranges in [detection.readThroughRanges, detection.candidateEndRanges, detection.whitespaceRanges] {
            // An empty list would silently turn its rule off.
            if ranges.isEmpty || !Self.areScalarRanges(ranges) { return "detection ranges" }
        }
        // Links are scanned one UTF-16 unit at a time, so a range that ends a link must lie in the BMP.
        if (detection.candidateEndRanges + detection.whitespaceRanges).contains(where: { $0.count == 2 && $0[1] > 0xFFFF }) { return "detection ranges" }
        // A character read through may never be one that ends a candidate, or a link would read across a line.
        for kept in detection.readThroughRanges {
            for ending in detection.candidateEndRanges + detection.whitespaceRanges where kept.count == 2 && ending.count == 2 {
                if kept[0] <= ending[1] && ending[0] <= kept[1] { return "detection ranges" }
            }
        }
        let link = detection.link
        if link.schemes.isEmpty || link.mailtoScheme.isEmpty { return "link schemes" }
        if (link.schemes + [link.mailtoScheme]).contains(where: { $0.isEmpty || $0.contains(":") || $0.contains("/") }) { return "link schemes" }
        // Matched against ASCII-lower-cased text, so an upper-case entry would silently match nothing.
        if (link.schemes + [link.mailtoScheme]).contains(where: { $0 != $0.lowercased() }) { return "link schemes" }
        // Read one UTF-16 unit per bracket: two scalars, both in the BMP.
        if link.bracketPairs.isEmpty || link.bracketPairs.contains(where: { $0.unicodeScalars.count != 2 || $0.utf16.count != 2 }) { return "link bracket pairs" }
        // Each set is read one UTF-16 unit per character.
        let unitSets = [link.endCharacters, link.trailingPunctuation, link.wordSeparators, link.identifierCharacters,
                        link.identifierPieceSeparators, link.hexCharacters, link.emailLocalCharacters, link.emailDomainCharacters,
                        link.mailtoAddressSeparator, link.labelWordJoiners]
        if unitSets.contains(where: { $0.unicodeScalars.contains { $0.value > 0xFFFF } }) { return "link characters" }
        // An empty set would silently turn its rule off.
        let required = [link.endCharacters, link.trailingPunctuation, link.wordSeparators, link.identifierPieceSeparators]
        if required.contains(where: \.isEmpty) || link.mailtoAddressSeparator.utf16.count != 1 { return "link characters" }
        if link.emailLocalCharacters.isEmpty || link.emailDomainCharacters.isEmpty { return "link characters" }
        // An address run stops at `@`, which keeps the search for addresses linear.
        if (link.emailLocalCharacters + link.emailDomainCharacters).contains("@") { return "link characters" }
        if link.identifierCharacters.isEmpty || link.hexCharacters.isEmpty { return "link identifier characters" }
        if !Set(link.identifierPieceSeparators).isSubset(of: Set(link.identifierCharacters)) { return "link identifier characters" }
        if link.parameterNames.contains(where: { $0 != $0.lowercased() }) || link.authWords.contains(where: { $0 != $0.lowercased() }) { return "link names case" }
        // An empty list would silently turn a rule off; an auth word with an empty piece would match any segment.
        if link.parameterNames.isEmpty || link.parameterNames.contains(where: \.isEmpty) { return "link names" }
        let separators = Set(link.wordSeparators)
        if link.authWords.isEmpty || link.authWords.contains(where: { $0.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).contains(where: \.isEmpty) }) { return "link names" }
        if link.ampersandEntities.isEmpty || link.ampersandEntities.contains(where: { !$0.hasPrefix("&") || $0.utf16.count < 2 }) { return "link entities" }
        if link.mixedIdentifierMinimum < 1 || link.hexIdentifierMinimum < 1 { return "link identifier minimum" }
        return nil
    }

    /// Whether every range is two scalar values in order, none of them a surrogate.
    private static func areScalarRanges(_ ranges: [[UInt32]]) -> Bool {
        ranges.allSatisfy { range in
            range.count == 2 && range[0] <= range[1] && range[1] <= 0x10FFFF
                && Unicode.Scalar(range[0]) != nil && Unicode.Scalar(range[1]) != nil && !(range[0] < 0xD800 && range[1] > 0xDFFF)
        }
    }
}
