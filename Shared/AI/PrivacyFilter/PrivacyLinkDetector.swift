/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds the links in a sent text that carry personal data, judged on what each link carries, never on its words.
/// Forms read, in this order, a later one never inside an earlier one: Markdown `[label](url)` (through
/// `EmailFilter`'s one scanner of that grammar; a link written in the label is read with the label's escapes undone),
/// `<url>`, an HTML `href` value, then bare `http(s)://` and `mailto:` links. Text that does not read as a link stays
/// for the later forms. Every scan is one pass over the text. What makes a link hidden is in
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
    let patterns: PrivacyPlaceholderPatterns
    /// Each scheme's prefix as written before its address (`https://`, `mailto:`), lower case.
    let prefixes: [[UInt16]]
    let endUnits: Set<UInt16>
    let trailingUnits: Set<UInt16>
    let brackets: [(open: UInt16, close: UInt16)]
    let quoteUnits: Set<UInt16>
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

    static let dot = UInt16(UInt8(ascii: ".")), at = UInt16(UInt8(ascii: "@"))
    static let space = UInt16(UInt8(ascii: " ")), tab = UInt16(UInt8(ascii: "\t"))
    static let lessThan = UInt16(UInt8(ascii: "<")), greaterThan = UInt16(UInt8(ascii: ">"))
    static let equals = UInt16(UInt8(ascii: "=")), backslash = UInt16(UInt8(ascii: "\\"))
    static let ampersand = UInt16(UInt8(ascii: "&")), closeBracket = UInt16(UInt8(ascii: "]"))

    init(config: PrivacyFilterConfig) throws {
        self.config = config
        link = config.detection.link
        patterns = try PrivacyPlaceholderPatterns(config: config)
        prefixes = link.schemes.map { Array(($0 + "://").utf16) } + [Array((link.mailtoScheme + ":").utf16)]
        endUnits = Set(link.endCharacters.utf16)
        trailingUnits = Set(link.trailingPunctuation.utf16)
        brackets = link.bracketPairs.map { pair in
            let units = Array(pair.utf16)
            return (units[0], units[1])
        }
        quoteUnits = Set(link.attributeQuotes.utf16)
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

    /// The hidden links of `sentText` (a text already through `PrivacyTextDeletion`), and the label words hidden with
    /// them, as detections with spans in `sentText`, left to right. No two overlap.
    func detect(inSentText sentText: String) -> [PrivacyDetection] {
        let view = PrivacyReadingView(sentText: sentText, readThrough: config.detection.readThroughRanges)
        let units = view.units
        var taken = [Bool](repeating: false, count: units.count)
        var found: [Found] = []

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
            // The `[label]` is claimed whatever the destination is.
            for index in source.lowerBound..<min(labelRange.upperBound + 1, source.upperBound) { taken[index] = true }
            let label = decoded(units, labelRange, backslashEscapes: true)
            for range in bareLinks(label.units, taken: [Bool](repeating: false, count: label.units.count)) {
                judge(Array(label.units[range]), span: label.written(range), into: &found)
            }
            var url = Array(EmailFilter.markdownUnescaped(scalars, markdown.destination).utf16)
            url = decoded(url, 0..<url.count, backslashEscapes: false).units
            if destination.count >= 2, units[destination.lowerBound] == Self.lessThan, units[destination.upperBound - 1] == Self.greaterThan,
               url.count >= 2 {
                destination = (destination.lowerBound + 1)..<(destination.upperBound - 1)
                url = Array(url[1..<(url.count - 1)])
            }
            guard !destination.isEmpty, !units[destination].contains(where: { isControl(UInt32($0)) }),
                  let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else { continue }
            for index in source { taken[index] = true }
            guard hasPrivatePart(parts, readsNestedLinks: true) else { continue }
            let site = site(of: parts)
            let words = labelWords(label)
            found.append(Found(span: destination, evidence: words.isEmpty ? destination : source, site: site, spreads: true))
            found += words.map { Found(span: $0.range, evidence: source, site: $0.site ?? site, spreads: $0.spreads) }
        }

        // `<url>`: the URL between the angle brackets, judged with its `&` entities read as `&`.
        var index = 0
        while index < units.count {
            defer { index += 1 }
            guard units[index] == Self.lessThan, !taken[index], let prefix = prefixLength(units, at: index + 1) else { continue }
            var end = index + 1 + prefix
            while end < units.count, !taken[end], !isEnd(units[end]) { end += 1 }
            guard end < units.count, units[end] == Self.greaterThan, end > index + 1 + prefix else { continue }
            judge(decoded(units, (index + 1)..<end, backslashEscapes: false).units, span: (index + 1)..<end, into: &found)
            for marked in index...end { taken[marked] = true }
            index = end
        }

        // An HTML `href` value, judged with its `&` entities read as `&` and without surrounding spaces. A value
        // holding a character that ends a link, or that is not a link, is left for the bare scan.
        let attribute = Array(link.hrefAttribute.utf16)
        index = 0
        while index + attribute.count < units.count {
            defer { index += 1 }
            guard !taken[index], PrivacyURLParts.asciiLowercased(units[index..<(index + attribute.count)]) == link.hrefAttribute else { continue }
            var cursor = skipSpaces(units, from: index + attribute.count)
            guard cursor < units.count, units[cursor] == Self.equals else { continue }
            cursor = skipSpaces(units, from: cursor + 1)
            guard cursor < units.count, quoteUnits.contains(units[cursor]) else { continue }
            let quote = units[cursor]
            let valueStart = skipSpaces(units, from: cursor + 1)
            var end = valueStart
            while end < units.count, units[end] != quote, !taken[end], !isEnd(units[end]) { end += 1 }
            let close = skipSpaces(units, from: end)
            guard end > valueStart, close < units.count, units[close] == quote else { continue }
            let value = decoded(units, valueStart..<end, backslashEscapes: false).units
            guard PrivacyURLParts.parse(value, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) != nil else { continue }
            judge(value, span: valueStart..<end, into: &found)
            for marked in valueStart..<end { taken[marked] = true }
            index = end
        }

        // Bare links, without the punctuation that ends their sentence, judged with `&` entities read as `&` (an
        // anchor's text copied from HTML) and replaced as written.
        for range in bareLinks(units, taken: taken) {
            judge(decoded(units, range, backslashEscapes: false).units, span: range, into: &found)
        }

        return resolved(found, view: view, sentText: sentText)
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

    private func skipSpaces(_ units: [UInt16], from start: Int) -> Int {
        var index = start
        while index < units.count, units[index] == Self.space || units[index] == Self.tab { index += 1 }
        return index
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

    // MARK: - Result

    /// The found links without any that start inside text shaped like a placeholder, longest first where two overlap
    /// (the wider evidence on equal spans), mapped to the sent text, left to right.
    private func resolved(_ found: [Found], view: PrivacyReadingView, sentText: String) -> [PrivacyDetection] {
        // placeholderStart[i]: where the placeholder-shaped text holding offset i strictly inside it starts. A span
        // never starts there; one that ends there ends where that text starts instead; one holding it whole is kept.
        var placeholderStart = [Int?](repeating: nil, count: view.units.count + 1)
        for range in placeholderRanges(view) where range.count > 1 {
            for index in (range.lowerBound + 1)..<range.upperBound { placeholderStart[index] = range.lowerBound }
        }
        let ordered = found.compactMap { found -> Found? in
            guard placeholderStart[found.span.lowerBound] == nil else { return nil }
            guard let start = placeholderStart[found.span.upperBound] else { return found }
            let span = found.span.lowerBound..<max(found.span.lowerBound, start)
            return Found(span: span, evidence: found.evidence.lowerBound..<max(span.upperBound, min(found.evidence.upperBound, start)), site: found.site, spreads: found.spreads)
        }.filter { !$0.span.isEmpty }
            .sorted {
                if $0.span.count != $1.span.count { return $0.span.count > $1.span.count }
                if $0.span.lowerBound != $1.span.lowerBound { return $0.span.lowerBound < $1.span.lowerBound }
                return $0.evidence.count > $1.evidence.count
            }
        var used = [Bool](repeating: false, count: view.units.count)
        var accepted: [Found] = []
        for candidate in ordered where !used[candidate.span].contains(true) {
            for index in candidate.span { used[index] = true }
            accepted.append(candidate)
        }
        let sentUnits = Array(sentText.utf16)
        return accepted.sorted { $0.span.lowerBound < $1.span.lowerBound }.map { found in
            let span = view.sentRange(found.span)
            return PrivacyDetection(kind: config.siteKind, span: span, evidence: view.sentRange(found.evidence),
                                    original: String(decoding: sentUnits[span], as: UTF16.self), site: found.site,
                                    spreads: found.spreads)
        }
    }

    /// The view ranges of text shaped like a placeholder (`[KIND_tag]`, `[LINK_tag site]`), issued or not.
    private func placeholderRanges(_ view: PrivacyReadingView) -> [Range<Int>] {
        let text = String(decoding: view.units, as: UTF16.self)
        let matches = patterns.tagShaped.matches(in: text, range: NSRange(location: 0, length: view.units.count))
        return matches.map { match in
            var end = match.range.location + match.range.length
            if view.units[end - 1] == Self.space {
                var cursor = end
                while cursor < view.units.count, patterns.hostCharacters.contains(view.units[cursor]) { cursor += 1 }
                if cursor < view.units.count, view.units[cursor] == Self.closeBracket { end = cursor + 1 }
            }
            return match.range.location..<end
        }
    }
}
