/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds the links in a sent text that carry personal data, judged on what each link carries, never on its words.
/// A link is hidden when it has a private part: a credential- or identity-named parameter's value, an email address,
/// an identifier-shaped component or host label, what follows an auth word in the path, or userinfo. Forms read, in
/// this order, a later one never inside an earlier one: Markdown `[label](url)` (through `EmailFilter`'s one scanner
/// of that grammar), `<url>`, an HTML `href` value, then bare `http(s)://` and `mailto:` links. Every scan is one
/// pass over the text.
struct PrivacyLinkDetector {
    private struct Found {
        let span: Range<Int>
        let evidence: Range<Int>
        let site: String?
    }

    private struct PrivatePart {
        let range: Range<Int>
        let decoded: String?
        /// An email address, or the value of an identity-named parameter: it stays visible in a label.
        let isIdentity: Bool
    }

    private let config: PrivacyFilterConfig
    private let link: PrivacyFilterConfig.Link
    private let patterns: PrivacyPlaceholderPatterns
    /// Each scheme's prefix as written before its address (`https://`, `mailto:`), lower case.
    private let prefixes: [[UInt16]]
    private let endUnits: Set<UInt16>
    private let trailingUnits: Set<UInt16>
    private let brackets: [(open: UInt16, close: UInt16)]
    private let identifierUnits: Set<UInt16>
    private let hexUnits: Set<UInt16>
    private let ellipses: [[UInt16]]

    private static let dot = UInt16(UInt8(ascii: ".")), slash = UInt16(UInt8(ascii: "/")), at = UInt16(UInt8(ascii: "@"))
    private static let plus = UInt16(UInt8(ascii: "+")), comma = UInt16(UInt8(ascii: ",")), space = UInt16(UInt8(ascii: " "))
    private static let lessThan = UInt16(UInt8(ascii: "<")), greaterThan = UInt16(UInt8(ascii: ">"))
    private static let equals = UInt16(UInt8(ascii: "=")), tab = UInt16(UInt8(ascii: "\t"))
    private static let quotes: Set<UInt16> = [UInt16(UInt8(ascii: "\"")), UInt16(UInt8(ascii: "'"))]
    private static let closeBracket = UInt16(UInt8(ascii: "]"))
    fileprivate static let www = Array("www.".utf16)
    private static let ampersandEntity = Array("&amp;".utf16)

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
        identifierUnits = Set(link.identifierCharacters.utf16)
        hexUnits = Set(link.hexCharacters.utf16)
        ellipses = link.ellipses.map { Array($0.utf16) }
    }

    /// The hidden links of `sentText` (a text already through `PrivacyTextDeletion`), and the label words that show
    /// one of them, as detections with spans in `sentText`, left to right. No two overlap.
    func detect(inSentText sentText: String) -> [PrivacyDetection] {
        let view = PrivacyReadingView(sentText: sentText, readThrough: config.detection.readThroughRanges)
        let units = view.units
        var taken = [Bool](repeating: false, count: units.count)
        var found: [Found] = []

        // Markdown links: the destination is judged unescaped and replaced as written.
        let scalars = Array(String(decoding: units, as: UTF16.self).unicodeScalars)
        var unitOffset = [Int](repeating: 0, count: scalars.count + 1)
        for (index, scalar) in scalars.enumerated() { unitOffset[index + 1] = unitOffset[index] + scalar.utf16.count }
        for markdown in EmailFilter.markdownLinks(scalars) {
            let destination = unitOffset[markdown.destination.lowerBound]..<unitOffset[markdown.destination.upperBound]
            let source = unitOffset[markdown.source.lowerBound]..<unitOffset[markdown.source.upperBound]
            // The whole link but its label is taken: a link written in the label ends at the label's `]`.
            let label = unitOffset[markdown.label.lowerBound]..<unitOffset[markdown.label.upperBound]
            for index in source where !label.contains(index) { taken[index] = true }
            let url = Array(EmailFilter.markdownUnescaped(scalars, markdown.destination).utf16)
            guard let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else { continue }
            let privateParts = privateParts(of: parts, url: url)
            guard !privateParts.isEmpty, !destination.isEmpty else { continue }
            let site = site(of: parts, url: url)
            let words = labelWords(scalars, markdown.label, unitOffset: unitOffset, url: url, privateParts: privateParts)
            found.append(Found(span: destination, evidence: words.isEmpty ? destination : source, site: site))
            found += words.map { Found(span: $0, evidence: source, site: site) }
        }

        // `<url>`: the URL between the angle brackets.
        var index = 0
        while index < units.count {
            defer { index += 1 }
            guard units[index] == Self.lessThan, !taken[index], let prefix = prefixLength(units, at: index + 1) else { continue }
            var end = index + 1 + prefix
            while end < units.count, !taken[end], !isEnd(units[end]) { end += 1 }
            guard end < units.count, units[end] == Self.greaterThan, end > index + 1 + prefix else { continue }
            judge(Array(units[(index + 1)..<end]), span: (index + 1)..<end, into: &found)
            for marked in index...end { taken[marked] = true }
            index = end
        }

        // An HTML `href` value, judged with `&amp;` read as `&`.
        let attribute = Array(link.hrefAttribute.utf16)
        index = 0
        while index + attribute.count < units.count {
            defer { index += 1 }
            guard !taken[index], index == 0 || !isNameUnit(units[index - 1]),
                  PrivacyURLParts.asciiLowercased(units[index..<(index + attribute.count)]) == link.hrefAttribute else { continue }
            var cursor = index + attribute.count
            while cursor < units.count, units[cursor] == Self.space || units[cursor] == Self.tab { cursor += 1 }
            guard cursor < units.count, units[cursor] == Self.equals else { continue }
            cursor += 1
            while cursor < units.count, units[cursor] == Self.space || units[cursor] == Self.tab { cursor += 1 }
            guard cursor < units.count, Self.quotes.contains(units[cursor]) else { continue }
            let quote = units[cursor]
            let valueStart = cursor + 1
            var end = valueStart
            while end < units.count, units[end] != quote, !taken[end], !isControl(units[end]) { end += 1 }
            guard end < units.count, units[end] == quote, end > valueStart else { continue }
            judge(Self.replacingAmpersandEntities(Array(units[valueStart..<end])), span: valueStart..<end, into: &found)
            for marked in valueStart..<end { taken[marked] = true }
            index = end
        }

        // Bare links, without the punctuation that ends their sentence.
        index = 0
        while index < units.count {
            defer { index += 1 }
            guard !taken[index], index == 0 || !Self.isASCIILetterOrDigit(units[index - 1]),
                  let prefix = prefixLength(units, at: index) else { continue }
            var end = index + prefix
            while end < units.count, !taken[end], !isEnd(units[end]) { end += 1 }
            end = trimmedEnd(units, start: index, end: end)
            guard end > index + prefix else { continue }
            judge(Array(units[index..<end]), span: index..<end, into: &found)
            for marked in index..<end { taken[marked] = true }
            index = end - 1
        }

        return resolved(found, view: view, sentText: sentText)
    }

    // MARK: - Judging one link

    /// Adds `url` (found at `span`) to `found` when it has a private part.
    private func judge(_ url: [UInt16], span: Range<Int>, into found: inout [Found]) {
        guard let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme),
              !privateParts(of: parts, url: url).isEmpty else { return }
        found.append(Found(span: span, evidence: span, site: site(of: parts, url: url)))
    }

    /// The components that make the link hidden. Empty for a link that carries nothing personal.
    private func privateParts(of parts: PrivacyURLParts, url: [UInt16]) -> [PrivatePart] {
        var result: [PrivatePart] = []
        func add(_ part: PrivacyURLParts.Part, identity: Bool = false) {
            result.append(PrivatePart(range: part.range, decoded: part.decoded, isIdentity: identity))
        }
        // A component whose percent-encoding is malformed cannot be judged, so it is private.
        let all = [parts.userinfo, parts.host, parts.query, parts.fragment, parts.mailtoAddress].compactMap { $0 }
            + parts.pathSegments + parts.parameters.flatMap { [$0.name, $0.value] }
        for part in all where part.decoded == nil { add(part) }
        if let userinfo = parts.userinfo, !userinfo.range.isEmpty { add(userinfo) }
        let identityNames = Set(link.identityParameterNames)
        for parameter in parts.parameters where !parameter.value.range.isEmpty {
            guard let name = parameter.name.decoded.map({ PrivacyURLParts.asciiLowercased($0.utf16) }),
                  link.parameterNames.contains(name) else { continue }
            add(parameter.value, identity: identityNames.contains(name))
        }
        let values = parts.parameters.map(\.value) + parts.pathSegments + [parts.fragment].compactMap { $0 }
        for part in values {
            guard let decoded = part.decoded else { continue }
            if Self.isEmailAddress(decoded) {
                add(part, identity: true)
            } else if holdsIdentifier(decoded) {
                add(part)
            }
        }
        if let host = parts.host {
            var labelStart = host.range.lowerBound
            for index in host.range.lowerBound...host.range.upperBound where index == host.range.upperBound || url[index] == Self.dot {
                let label = PrivacyURLParts.Part(range: labelStart..<index, decoded: String(decoding: url[labelStart..<index], as: UTF16.self))
                if holdsIdentifier(label.decoded ?? "") { add(label) }
                labelStart = index + 1
            }
        }
        if let address = parts.mailtoAddress, let atIndex = url[address.range].lastIndex(of: Self.at),
           let plusIndex = url[address.range.lowerBound..<atIndex].firstIndex(of: Self.plus) {
            let tag = PrivacyURLParts.Part(range: (plusIndex + 1)..<atIndex, decoded: PrivacyURLParts.percentDecoded(url[(plusIndex + 1)..<atIndex]))
            if let decoded = tag.decoded, holdsIdentifier(decoded) { add(tag) }
        }
        for (position, segment) in parts.pathSegments.enumerated() {
            guard let word = segment.decoded.map({ PrivacyURLParts.asciiLowercased($0.utf16) }), link.authWords.contains(word) else { continue }
            let after = Array(parts.pathSegments[(position + 1)...]) + [parts.query, parts.fragment].compactMap { $0 }
                + parts.parameters.map(\.value).filter { !$0.range.isEmpty }
            after.forEach { add($0) }
        }
        return result
    }

    /// The site a hidden link's placeholder shows: from the host, or for `mailto:` from the first address's domain.
    private func site(of parts: PrivacyURLParts, url: [UInt16]) -> String? {
        if let host = parts.host {
            return PrivacySite.site(forHost: String(decoding: url[host.range], as: UTF16.self), config: config.site)
        }
        guard let address = parts.mailtoAddress?.decoded else { return nil }
        let first = address.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? address
        guard let atIndex = first.lastIndex(of: "@") else { return nil }
        return PrivacySite.site(forHost: String(first[first.index(after: atIndex)...]), config: config.site)
    }

    // MARK: - Label words

    /// The written view ranges of the label words that must be hidden with their link: a word that shows the
    /// destination (in full or shortened) and reaches into a private part, or a word holding a private part that is
    /// itself identifier-shaped. A word holding only an ordinary word or an identity value stays.
    private func labelWords(_ scalars: [Unicode.Scalar], _ label: Range<Int>, unitOffset: [Int], url: [UInt16],
                            privateParts: [PrivatePart]) -> [Range<Int>] {
        // The label decoded (escape pairs and `&amp;` read as the writer meant them), with each decoded scalar's
        // written scalar range.
        var decoded: [(scalar: Unicode.Scalar, written: Range<Int>)] = []
        var index = label.lowerBound
        let ampersand = Array("&amp;".unicodeScalars)
        while index < label.upperBound {
            if scalars[index] == "\\", index + 1 < label.upperBound {
                decoded.append((scalars[index + 1], index..<(index + 2)))
                index += 2
            } else if index + ampersand.count <= label.upperBound, Array(scalars[index..<(index + ampersand.count)]) == ampersand {
                decoded.append(("&", index..<(index + ampersand.count)))
                index += ampersand.count
            } else {
                decoded.append((scalars[index], index..<(index + 1)))
                index += 1
            }
        }
        var privateRuns = Set<[UInt16]>()
        for part in privateParts where !part.isIdentity {
            if let text = part.decoded { privateRuns.formUnion(identifierRuns(Array(text.utf16))) }
        }
        let destination = DestinationText(url: url, prefixes: prefixes, privateParts: privateParts)
        let whitespace = config.detection.whitespaceRanges
        var words: [Range<Int>] = []
        var wordStart: Int?
        for position in 0...decoded.count {
            let isSpace = position == decoded.count || PrivacyScalarRanges.contains(whitespace, decoded[position].scalar.value)
            if !isSpace, wordStart == nil { wordStart = position }
            guard isSpace, let start = wordStart else { continue }
            wordStart = nil
            var wordScalars = String.UnicodeScalarView()
            wordScalars.append(contentsOf: decoded[start..<position].map(\.scalar))
            let word = Array(String(wordScalars).utf16)
            let rendersIntoPrivate = rendersDestination(word, destination)
            let holdsPrivate = !identifierRuns(word).isDisjoint(with: privateRuns)
            if rendersIntoPrivate || holdsPrivate {
                words.append(unitOffset[decoded[start].written.lowerBound]..<unitOffset[decoded[position - 1].written.upperBound])
            }
        }
        return words
    }

    /// A destination read once for every label word compared with it: lower-cased, where its address starts (after
    /// its scheme prefix and `www.`), and how many of its units up to each offset lie in a private part.
    private struct DestinationText {
        let lower: [UInt16]
        let prefix: [UInt16]?
        let base: Int
        let hasWWW: Bool
        private let privateUnitsBefore: [Int]

        init(url: [UInt16], prefixes: [[UInt16]], privateParts: [PrivatePart]) {
            var isPrivate = [Bool](repeating: false, count: url.count)
            for part in privateParts { for index in part.range { isPrivate[index] = true } }
            var before = [0]
            for flag in isPrivate { before.append(before[before.count - 1] + (flag ? 1 : 0)) }
            privateUnitsBefore = before
            lower = Array(PrivacyURLParts.asciiLowercased(url).utf16)
            let lower = lower
            prefix = prefixes.first { lower.starts(with: $0) }
            let afterPrefix = prefix?.count ?? 0
            hasWWW = lower[afterPrefix...].starts(with: PrivacyLinkDetector.www)
            base = afterPrefix + (hasWWW ? PrivacyLinkDetector.www.count : 0)
        }

        func touchesPrivatePart(_ range: Range<Int>) -> Bool {
            privateUnitsBefore[range.upperBound] > privateUnitsBefore[range.lowerBound]
        }
    }

    /// Whether `word` shows the destination, read from its start: the text before its first ellipsis is the
    /// destination's start (its scheme and `www.` optional), and the text after its last ellipsis, if any, is the
    /// destination's end, compared without ASCII case. Text between two ellipses is part of the gap. It must show a
    /// `.` or `/` of the destination (an ordinary word never does) and reach into a private part.
    private func rendersDestination(_ word: [UInt16], _ destination: DestinationText) -> Bool {
        let lowerURL = destination.lower
        let base = destination.base
        var shown = Array(PrivacyURLParts.asciiLowercased(word).utf16)[...]
        if let prefix = destination.prefix, shown.starts(with: prefix) { shown = shown.dropFirst(prefix.count) }
        if destination.hasWWW, shown.starts(with: Self.www) { shown = shown.dropFirst(Self.www.count) }
        var head = shown
        var tail: ArraySlice<UInt16>?
        if let first = firstEllipsis(in: shown) {
            head = shown[shown.startIndex..<first.lowerBound]
            tail = shown[lastEllipsisEnd(in: shown)...]
        }
        guard !head.isEmpty || !(tail?.isEmpty ?? true) else { return false }
        var matched: [Range<Int>] = []
        if !head.isEmpty {
            guard lowerURL[base...].starts(with: head) else { return false }
            matched.append(base..<(base + head.count))
        }
        if let tail, !tail.isEmpty {
            let start = lowerURL.count - tail.count
            guard start >= base + head.count, lowerURL[start...].elementsEqual(tail) else { return false }
            matched.append(start..<lowerURL.count)
        }
        let showsStructure = matched.contains { range in lowerURL[range].contains { $0 == Self.dot || $0 == Self.slash } }
        return showsStructure && matched.contains(where: destination.touchesPrivatePart)
    }

    private func firstEllipsis(in text: ArraySlice<UInt16>) -> Range<Int>? {
        var index = text.startIndex
        while index < text.endIndex {
            if let ellipsis = ellipses.first(where: { text[index...].starts(with: $0) }) { return index..<(index + ellipsis.count) }
            index += 1
        }
        return nil
    }

    /// The index just past the last ellipsis in `text` (which holds one).
    private func lastEllipsisEnd(in text: ArraySlice<UInt16>) -> Int {
        var end = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            if let ellipsis = ellipses.first(where: { text[index...].starts(with: $0) }) {
                index += ellipsis.count
                end = index
            } else {
                index += 1
            }
        }
        return end
    }

    // MARK: - Identifiers and addresses

    /// Whether `text` holds an identifier: a run of identifier characters at least the mixed minimum long holding an
    /// ASCII letter and digit, or a run of hex characters at least the hex minimum long holding a digit.
    private func holdsIdentifier(_ text: String) -> Bool {
        !identifierRuns(Array(text.utf16)).isEmpty
    }

    /// Every maximal run in `units` that passes the identifier rule, under either of its two definitions.
    private func identifierRuns(_ units: [UInt16]) -> Set<[UInt16]> {
        var runs = Set<[UInt16]>()
        func collect(_ characters: Set<UInt16>, minimum: Int, needsLetter: Bool) {
            var start: Int?
            for index in 0...units.count {
                if index < units.count, characters.contains(units[index]) {
                    if start == nil { start = index }
                    continue
                }
                guard let runStart = start else { continue }
                start = nil
                let run = units[runStart..<index]
                guard run.count >= minimum, run.contains(where: Self.isASCIIDigit) else { continue }
                if needsLetter, !run.contains(where: Self.isASCIILetter) { continue }
                runs.insert(Array(run))
            }
        }
        collect(identifierUnits, minimum: link.mixedIdentifierMinimum, needsLetter: true)
        collect(hexUnits, minimum: link.hexIdentifierMinimum, needsLetter: false)
        return runs
    }

    /// `local@domain`: one `@`, a local part of the address characters, and a domain of two or more ASCII labels.
    static func isEmailAddress(_ text: String) -> Bool {
        let units = Array(text.utf16)
        guard let atIndex = units.firstIndex(of: at), units.lastIndex(of: at) == atIndex, atIndex > 0 else { return false }
        let localCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.!#$%&'*+/=?^_`{|}~-".utf16)
        guard units[..<atIndex].allSatisfy(localCharacters.contains) else { return false }
        let labels = units[(atIndex + 1)...].split(separator: dot, omittingEmptySubsequences: false)
        let labelCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-".utf16)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy(labelCharacters.contains) }
    }

    // MARK: - Scanning helpers

    /// The length of the scheme prefix starting at `index` (ASCII case ignored), or nil.
    private func prefixLength(_ units: [UInt16], at index: Int) -> Int? {
        for prefix in prefixes where index + prefix.count <= units.count {
            if PrivacyURLParts.asciiLowercased(units[index..<(index + prefix.count)]).utf16.elementsEqual(prefix) { return prefix.count }
        }
        return nil
    }

    /// Whitespace, a control character, or a configured end character.
    private func isEnd(_ unit: UInt16) -> Bool {
        endUnits.contains(unit) || isControl(unit) || PrivacyScalarRanges.contains(config.detection.whitespaceRanges, UInt32(unit))
    }

    private func isControl(_ unit: UInt16) -> Bool {
        PrivacyScalarRanges.contains(config.detection.candidateEndRanges, UInt32(unit))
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

    private func isNameUnit(_ unit: UInt16) -> Bool {
        Self.isASCIILetterOrDigit(unit) || unit == UInt16(UInt8(ascii: "-")) || unit == UInt16(UInt8(ascii: "_"))
    }

    private static func isASCIIDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }
    private static func isASCIILetter(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) }
    private static func isASCIILetterOrDigit(_ unit: UInt16) -> Bool { isASCIIDigit(unit) || isASCIILetter(unit) }

    private static func replacingAmpersandEntities(_ units: [UInt16]) -> [UInt16] {
        var out: [UInt16] = []
        var index = 0
        while index < units.count {
            if units[index...].starts(with: ampersandEntity) {
                out.append(UInt16(UInt8(ascii: "&")))
                index += ampersandEntity.count
            } else {
                out.append(units[index])
                index += 1
            }
        }
        return out
    }

    // MARK: - Result

    /// The found links without any that touch text shaped like a placeholder, longest first where two overlap,
    /// mapped to the sent text, left to right.
    private func resolved(_ found: [Found], view: PrivacyReadingView, sentText: String) -> [PrivacyDetection] {
        var blocked = [Bool](repeating: false, count: view.units.count)
        for range in placeholderRanges(view) { for index in range { blocked[index] = true } }
        let ordered = found.filter { !$0.span.isEmpty }.sorted {
            $0.span.count != $1.span.count ? $0.span.count > $1.span.count : $0.span.lowerBound < $1.span.lowerBound
        }
        var accepted: [Found] = []
        for candidate in ordered where !blocked[candidate.span].contains(true) {
            for index in candidate.span { blocked[index] = true }
            accepted.append(candidate)
        }
        let sentUnits = Array(sentText.utf16)
        return accepted.sorted { $0.span.lowerBound < $1.span.lowerBound }.map { found in
            let span = view.sentRange(found.span)
            return PrivacyDetection(kind: config.siteKind, span: span, evidence: view.sentRange(found.evidence),
                                    original: String(decoding: sentUnits[span], as: UTF16.self), site: found.site)
        }
    }

    /// The view ranges of text shaped like a placeholder (`[KIND_tag]`, `[LINK_tag site]`), issued or not: no
    /// detection may touch one.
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
