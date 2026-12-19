/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds the links in a sent text that carry personal data, judged on what each link carries, never on its words.
/// Forms read, in this order, a later one never inside an earlier one: Markdown `[label](url)` (through
/// `EmailFilter`'s one scanner of that grammar; a link written in the label is read with the label's escapes undone),
/// then bare `http(s)://` and `mailto:` links, which also covers a `<url>` and an HTML `href` value (a link ends at
/// `<`, `>` and `"`). Text that does not read as a link stays for the bare scan. Every scan is one pass over the text. What makes a link hidden is in
/// `PrivacyLinkDetector+Judging.swift`; which label words go with it, in `PrivacyLinkDetector+LabelWords.swift`.
struct PrivacyLinkDetector {
    struct Found {
        let span: Range<Int>
        let evidence: Range<Int>
        let site: String?
        let spreads: Bool
    }

    /// Text with its writer's escapes undone (`\x` pairs in a Markdown label, `&` entities), and for each decoded unit
    /// the view range of what was written for it.
    struct DecodedText {
        var units: [UInt16] = []
        var writtenStart: [Int] = []
        var writtenEnd: [Int] = []

        /// The written view range of a non-empty decoded range.
        func written(_ range: Range<Int>) -> Range<Int> {
            writtenStart[range.lowerBound]..<writtenEnd[range.upperBound - 1]
        }
    }

    let config: PrivacyFilterConfig
    let link: PrivacyFilterConfig.Link
    /// Each scheme's prefix as written before its address (`https://`, `mailto:`), lower case.
    let prefixes: [[UInt16]]
    let endUnits: Set<UInt16>
    let trailingUnits: Set<UInt16>
    let brackets: [(open: UInt16, close: UInt16)]
    let identifierUnits: Set<UInt16>
    let hexUnits: Set<UInt16>
    let wordSeparatorUnits: Set<UInt16>
    let pieceSeparatorUnits: Set<UInt16>
    let emailLocalUnits: Set<UInt16>
    let emailDomainUnits: Set<UInt16>
    let joinerScalars: Set<Unicode.Scalar>
    let entities: [[UInt16]]
    /// Each auth word as its pieces between the word separators.
    let authWordPieces: [[String]]
    /// The random-value rule, the identifier helper's third test.
    let randoms: PrivacyRandomDetector

    static let dot = UInt16(UInt8(ascii: ".")), at = UInt16(UInt8(ascii: "@"))
    static let slash = UInt16(UInt8(ascii: "/"))
    static let lessThan = UInt16(UInt8(ascii: "<")), greaterThan = UInt16(UInt8(ascii: ">"))
    static let backslash = UInt16(UInt8(ascii: "\\"))
    static let ampersand = UInt16(UInt8(ascii: "&"))

    init(config: PrivacyFilterConfig) {
        self.config = config
        link = config.detection.link
        randoms = PrivacyRandomDetector(config: config)
        prefixes = link.schemes.map { Array(($0 + "://").utf16) } + [Array((link.mailtoScheme + ":").utf16)]
        endUnits = Set(link.endCharacters.utf16)
        trailingUnits = Set(link.trailingPunctuation.utf16)
        brackets = link.bracketPairs.map { pair in
            let units = Array(pair.utf16)
            return (units[0], units[1])
        }
        identifierUnits = Set(link.identifierCharacters.utf16)
        hexUnits = Set(link.hexCharacters.utf16)
        wordSeparatorUnits = Set(link.wordSeparators.utf16)
        pieceSeparatorUnits = Set(link.identifierPieceSeparators.utf16)
        emailLocalUnits = Set(link.emailLocalCharacters.utf16)
        emailDomainUnits = Set(link.emailDomainCharacters.utf16)
        joinerScalars = Set(link.labelWordJoiners.unicodeScalars)
        entities = link.ampersandEntities.map { Array($0.utf16) }
        let separators = Set(link.wordSeparators)
        authWordPieces = link.authWords.map { $0.split(whereSeparator: separators.contains).map(String.init) }
    }

    /// The hidden links of `view` and the label words hidden with them (no two overlap), and every link's extent in
    /// the view, kept links and every Markdown destination included: text no other kind may take.
    func find(in view: PrivacyReadingView) -> (links: [Found], extents: [Range<Int>]) {
        let units = view.units
        var taken = [Bool](repeating: false, count: units.count)
        var found: [Found] = []
        var extents: [Range<Int>] = []

        // Markdown links: a link written in the label is judged on the decoded label and replaced as written; the
        // destination is judged unescaped and with its `&` entities read as `&` (one `<...>` pair left out) and
        // replaced as written. A destination that is
        // not a link, or holds a character that ends a candidate, is left for the later forms.
        let scalars = Array(String(decoding: units, as: UTF16.self).unicodeScalars)
        var unitOffset = [Int](repeating: 0, count: scalars.count + 1)
        for (index, scalar) in scalars.enumerated() { unitOffset[index + 1] = unitOffset[index] + scalar.utf16.count }
        for markdown in EmailFilter.markdownLinks(scalars) {
            let source = unitOffset[markdown.source.lowerBound]..<unitOffset[markdown.source.upperBound]
            let labelRange = unitOffset[markdown.label.lowerBound]..<unitOffset[markdown.label.upperBound]
            var destination = unitOffset[markdown.destination.lowerBound]..<unitOffset[markdown.destination.upperBound]
            if !destination.isEmpty { extents.append(destination) }
            // The `[label]` is claimed whatever the destination is.
            for index in source.lowerBound..<min(labelRange.upperBound + 1, source.upperBound) { taken[index] = true }
            let label = decoded(units, labelRange, backslashEscapes: true)
            // Links written in the label, judged on their own unless the destination is hidden, whose label words
            // then cover them.
            func judgeLabelLinks() {
                for range in bareLinks(label.units, taken: [Bool](repeating: false, count: label.units.count)) {
                    extents.append(label.written(range))
                    judge(Array(label.units[range]), span: label.written(range), into: &found)
                }
            }
            var url = Array(EmailFilter.markdownUnescaped(scalars, markdown.destination).utf16)
            url = decoded(url, 0..<url.count, backslashEscapes: false).units
            if destination.count >= 2, units[destination.lowerBound] == Self.lessThan, units[destination.upperBound - 1] == Self.greaterThan,
               url.count >= 2 {
                destination = (destination.lowerBound + 1)..<(destination.upperBound - 1)
                url = Array(url[1..<(url.count - 1)])
            }
            guard !destination.isEmpty, !units[destination].contains(where: { isControl(UInt32($0)) }),
                  let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else {
                judgeLabelLinks()
                continue
            }
            for index in source { taken[index] = true }
            guard hasPrivatePart(parts, readsNestedLinks: true) else {
                judgeLabelLinks()
                continue
            }
            let site = site(of: parts)
            let words = labelWords(label)
            found.append(Found(span: destination, evidence: words.isEmpty ? destination : source, site: site, spreads: true))
            found += words.map { Found(span: $0.range, evidence: source, site: site, spreads: $0.spreads) }
        }

        // Bare links, without the punctuation that ends their sentence, judged with `&` entities read as `&` and
        // replaced as written. This also finds a `<url>` (the angle brackets end it) and an HTML `href` value (the
        // quote ends it, or is trimmed as punctuation).
        for range in bareLinks(units, taken: taken) {
            extents.append(range)
            judge(decoded(units, range, backslashEscapes: false).units, span: range, into: &found)
        }
        return (found, extents)
    }

    // MARK: - Finding one link

    /// The ranges of the bare links in `units` outside `taken`: a scheme prefix (ASCII case ignored) up to an end
    /// character or taken text, less the punctuation that ends a sentence and closing brackets the link does not open.
    func bareLinks(_ units: [UInt16], taken: [Bool]) -> [Range<Int>] {
        var links: [Range<Int>] = []
        var index = 0
        while index < units.count {
            guard !taken[index], let prefix = prefixLength(units, at: index) else {
                index += 1
                continue
            }
            var end = index + prefix
            while end < units.count, !taken[end], !isEnd(units[end]) { end += 1 }
            end = trimmedEnd(units, start: index, end: end)
            if end > index + prefix {
                links.append(index..<end)
                index = end
            } else {
                index += 1
            }
        }
        return links
    }

    /// Adds `url` (found at `span`) to `found` when it has a private part.
    func judge(_ url: [UInt16], span: Range<Int>, into found: inout [Found]) {
        guard let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme),
              hasPrivatePart(parts, readsNestedLinks: true) else { return }
        found.append(Found(span: span, evidence: span, site: site(of: parts), spreads: true))
    }

    // MARK: - Scanning helpers

    /// `units` in `range` with each `&` entity read as `&`, and with `backslashEscapes` each `\x` pair read as `x`.
    func decoded(_ units: [UInt16], _ range: Range<Int>, backslashEscapes: Bool) -> DecodedText {
        var text = DecodedText()
        func append(_ decoded: ArraySlice<UInt16>, written: Range<Int>) {
            for unit in decoded {
                text.units.append(unit)
                text.writtenStart.append(written.lowerBound)
                text.writtenEnd.append(written.upperBound)
            }
        }
        var index = range.lowerBound
        while index < range.upperBound {
            if backslashEscapes, units[index] == Self.backslash, index + 1 < range.upperBound {
                let isPair = UTF16.isLeadSurrogate(units[index + 1]) && index + 2 < range.upperBound && UTF16.isTrailSurrogate(units[index + 2])
                let end = index + (isPair ? 3 : 2)
                append(units[(index + 1)..<end], written: index..<end)
                index = end
            } else if units[index] == Self.ampersand,
                      let entity = entities.first(where: { units[index..<range.upperBound].starts(with: $0) }) {
                append([Self.ampersand], written: index..<(index + entity.count))
                index += entity.count
            } else {
                append(units[index..<(index + 1)], written: index..<(index + 1))
                index += 1
            }
        }
        return text
    }

    /// The length of the scheme prefix starting at `index` (ASCII case ignored), or nil.
    func prefixLength(_ units: [UInt16], at index: Int) -> Int? {
        for prefix in prefixes where index + prefix.count <= units.count {
            if PrivacyURLParts.asciiLowercased(units[index..<(index + prefix.count)]).utf16.elementsEqual(prefix) { return prefix.count }
        }
        return nil
    }

    /// Whitespace, a control character, or a configured end character.
    func isEnd(_ unit: UInt16) -> Bool {
        endUnits.contains(unit) || isControl(UInt32(unit)) || isWhitespace(UInt32(unit))
    }

    func isControl(_ value: UInt32) -> Bool {
        PrivacyScalarRanges.contains(config.detection.candidateEndRanges, value)
    }

    func isWhitespace(_ value: UInt32) -> Bool {
        PrivacyScalarRanges.contains(config.detection.whitespaceRanges, value)
    }

    /// `end` moved back past sentence punctuation and past closing brackets the link does not open.
    private func trimmedEnd(_ units: [UInt16], start: Int, end: Int) -> Int {
        var end = end
        // Open minus close count of each pair over the link as it stands, updated as its end moves back.
        var balance = brackets.map { pair in
            units[start..<end].reduce(0) { $0 + ($1 == pair.open ? 1 : $1 == pair.close ? -1 : 0) }
        }
        while end > start {
            let last = units[end - 1]
            if trailingUnits.contains(last) {
                end -= 1
                continue
            }
            if let pairIndex = brackets.firstIndex(where: { $0.close == last }), balance[pairIndex] < 0 {
                balance[pairIndex] += 1
                end -= 1
                continue
            }
            break
        }
        return end
    }
}
