/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds the links in a sent text that carry personal data, judged on what each link carries, never on its words.
/// A link is hidden when it has a private part: a credential- or identity-named parameter's value, an email address,
/// an identifier-shaped component or host label, what follows an auth word in the path, userinfo, or a link in a
/// parameter value that has one of these. Forms read, in this order, a later one never inside an earlier one:
/// Markdown `[label](url)` (through `EmailFilter`'s one scanner of that grammar; a link written in the label is read
/// with the label's escapes undone), `<url>`, an HTML `href` value, then bare `http(s)://` and `mailto:` links.
/// Every scan is one pass over the text.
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

    /// Text with its writer's escapes undone (`\x` pairs in a Markdown label, `&amp;`), and for each decoded unit the
    /// view range of what was written for it.
    private struct DecodedText {
        var units: [UInt16] = []
        var writtenStart: [Int] = []
        var writtenEnd: [Int] = []

        /// The written view range of a non-empty decoded range.
        func written(_ range: Range<Int>) -> Range<Int> {
            writtenStart[range.lowerBound]..<writtenEnd[range.upperBound - 1]
        }
    }

    private let config: PrivacyFilterConfig
    private let link: PrivacyFilterConfig.Link
    private let patterns: PrivacyPlaceholderPatterns
    /// Each scheme's prefix as written before its address (`https://`, `mailto:`), lower case.
    private let prefixes: [[UInt16]]
    private let endUnits: Set<UInt16>
    private let trailingUnits: Set<UInt16>
    private let brackets: [(open: UInt16, close: UInt16)]
    /// What a label word is trimmed of at both ends before it is compared: brackets, end characters, punctuation.
    private let wordTrimUnits: Set<UInt16>
    private let identifierUnits: Set<UInt16>
    private let hexUnits: Set<UInt16>
    private let authSeparators: Set<UInt16>
    private let pieceSeparators: Set<UInt16>
    private let ellipses: [[UInt16]]

    private static let dot = UInt16(UInt8(ascii: ".")), slash = UInt16(UInt8(ascii: "/")), at = UInt16(UInt8(ascii: "@"))
    private static let space = UInt16(UInt8(ascii: " "))
    private static let lessThan = UInt16(UInt8(ascii: "<")), greaterThan = UInt16(UInt8(ascii: ">"))
    private static let equals = UInt16(UInt8(ascii: "=")), tab = UInt16(UInt8(ascii: "\t"))
    private static let backslash = UInt16(UInt8(ascii: "\\")), ampersand = UInt16(UInt8(ascii: "&"))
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
        wordTrimUnits = endUnits.union(trailingUnits).union(Set(link.bracketPairs.flatMap(\.utf16))).union(Self.quotes)
        identifierUnits = Set(link.identifierCharacters.utf16)
        hexUnits = Set(link.hexCharacters.utf16)
        authSeparators = Set(link.authWordSeparators.utf16)
        pieceSeparators = Set(link.identifierPieceSeparators.utf16)
        ellipses = link.ellipses.map { Array($0.utf16) }
    }

    /// The hidden links of `sentText` (a text already through `PrivacyTextDeletion`), and the label words that show
    /// one of them, as detections with spans in `sentText`, left to right. No two overlap.
    func detect(inSentText sentText: String) -> [PrivacyDetection] {
        let view = PrivacyReadingView(sentText: sentText, readThrough: config.detection.readThroughRanges)
        let units = view.units
        var taken = [Bool](repeating: false, count: units.count)
        var found: [Found] = []

        // Markdown links: the destination is judged unescaped and replaced as written; a link written in the label is
        // judged on the decoded label and replaced as written.
        let scalars = Array(String(decoding: units, as: UTF16.self).unicodeScalars)
        var unitOffset = [Int](repeating: 0, count: scalars.count + 1)
        for (index, scalar) in scalars.enumerated() { unitOffset[index + 1] = unitOffset[index] + scalar.utf16.count }
        for markdown in EmailFilter.markdownLinks(scalars) {
            let destination = unitOffset[markdown.destination.lowerBound]..<unitOffset[markdown.destination.upperBound]
            let source = unitOffset[markdown.source.lowerBound]..<unitOffset[markdown.source.upperBound]
            for index in source { taken[index] = true }
            let labelRange = unitOffset[markdown.label.lowerBound]..<unitOffset[markdown.label.upperBound]
            let label = decoded(units, labelRange, backslashEscapes: true)
            for range in bareLinks(label.units, taken: [Bool](repeating: false, count: label.units.count)) {
                judge(Array(label.units[range]), span: label.written(range), into: &found)
            }
            let url = Array(EmailFilter.markdownUnescaped(scalars, markdown.destination).utf16)
            guard let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else { continue }
            let privateParts = privateParts(of: parts, url: url, readsNestedLinks: true)
            guard !privateParts.isEmpty, !destination.isEmpty else { continue }
            let site = site(of: parts)
            let words = labelWords(label, url: url, privateParts: privateParts)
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
            guard !taken[index], PrivacyURLParts.asciiLowercased(units[index..<(index + attribute.count)]) == link.hrefAttribute else { continue }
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
            judge(decoded(units, valueStart..<end, backslashEscapes: false).units, span: valueStart..<end, into: &found)
            for marked in valueStart..<end { taken[marked] = true }
            index = end
        }

        // Bare links, without the punctuation that ends their sentence.
        for range in bareLinks(units, taken: taken) {
            judge(Array(units[range]), span: range, into: &found)
        }

        return resolved(found, view: view, sentText: sentText)
    }

    // MARK: - Finding and judging one link

    /// The ranges of the bare links in `units` outside `taken`: a scheme prefix (ASCII case ignored) up to an end
    /// character or taken text, less the punctuation that ends a sentence and closing brackets the link does not open.
    private func bareLinks(_ units: [UInt16], taken: [Bool]) -> [Range<Int>] {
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
    private func judge(_ url: [UInt16], span: Range<Int>, into found: inout [Found]) {
        guard let parts = PrivacyURLParts.parse(url, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme),
              !privateParts(of: parts, url: url, readsNestedLinks: true).isEmpty else { return }
        found.append(Found(span: span, evidence: span, site: site(of: parts)))
    }

    /// The components that make the link hidden. Empty for a link that carries nothing personal. A parameter value
    /// that is itself a link is private when that link has a private part, read one level deep only.
    private func privateParts(of parts: PrivacyURLParts, url: [UInt16], readsNestedLinks: Bool) -> [PrivatePart] {
        var result: [PrivatePart] = []
        func add(_ part: PrivacyURLParts.Part, identity: Bool = false) {
            result.append(PrivatePart(range: part.range, decoded: part.decoded, isIdentity: identity))
        }
        let names = parts.parameters.map(\.name)
        let values = parts.parameters.map(\.value).filter { !$0.range.isEmpty }
        // A component whose percent-encoding is malformed cannot be judged, so it is private.
        let all = [parts.userinfo, parts.host, parts.query, parts.fragment, parts.mailtoAddress].compactMap { $0 }
            + parts.pathSegments + names + values
        for part in all where part.decoded == nil { add(part) }
        if let userinfo = parts.userinfo, !userinfo.range.isEmpty { add(userinfo) }
        // Credential- and identity-named parameters; an identity value is private but stays visible in a label.
        let identityNames = Set(link.identityParameterNames)
        var identityValues = Set<Range<Int>>()
        for parameter in parts.parameters where !parameter.value.range.isEmpty {
            guard let name = parameter.name.decoded.map({ PrivacyURLParts.asciiLowercased($0.utf16) }),
                  link.parameterNames.contains(name) else { continue }
            let isIdentity = identityNames.contains(name)
            add(parameter.value, identity: isIdentity)
            if isIdentity { identityValues.insert(parameter.value.range) }
        }
        // Email addresses and identifiers in every component a value can sit in.
        let judged = names + values + parts.pathSegments + [parts.fragmentPath].compactMap { $0 }
        for part in judged where !identityValues.contains(part.range) {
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
                let label = PrivacyURLParts.Part(range: labelStart..<index, decoded: PrivacyURLParts.percentDecoded(url[labelStart..<index]))
                if let decoded = label.decoded, holdsIdentifier(decoded) { add(label) }
                labelStart = index + 1
            }
        }
        // A `mailto:` address's `+` tag, read on the decoded address.
        if let address = parts.mailtoAddress, let decoded = address.decoded, let atIndex = decoded.lastIndex(of: "@"),
           let plusIndex = decoded[..<atIndex].firstIndex(of: "+"), holdsIdentifier(String(decoded[decoded.index(after: plusIndex)..<atIndex])) {
            add(address)
        }
        if readsNestedLinks {
            for value in values where !identityValues.contains(value.range) {
                guard let decoded = value.decoded else { continue }
                let inner = Array(decoded.utf16)
                guard prefixLength(inner, at: 0) != nil,
                      let innerParts = PrivacyURLParts.parse(inner, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme),
                      !privateParts(of: innerParts, url: inner, readsNestedLinks: false).isEmpty else { continue }
                add(value)
            }
        }
        // Everything after the first auth word in the path, when anything follows it; an identity value stays one.
        for (position, segment) in parts.pathSegments.enumerated() where isAuthWord(segment) {
            var after = Array(parts.pathSegments[(position + 1)...]) + [parts.fragmentPath].compactMap { $0 }
                + values.filter { !identityValues.contains($0.range) }
            if let query = parts.query, !identityValues.contains(where: { query.range.contains($0.lowerBound) }) { after.append(query) }
            after.forEach { add($0) }
            break
        }
        return result
    }

    /// Whether a path segment is an auth word, as a whole or as a piece between the configured separators.
    private func isAuthWord(_ segment: PrivacyURLParts.Part) -> Bool {
        guard let decoded = segment.decoded else { return false }
        let lower = Array(PrivacyURLParts.asciiLowercased(decoded.utf16).utf16)
        if link.authWords.contains(String(decoding: lower, as: UTF16.self)) { return true }
        return lower.split(whereSeparator: authSeparators.contains).contains { piece in
            link.authWords.contains(String(decoding: piece, as: UTF16.self))
        }
    }

    /// The site a hidden link's placeholder shows: from the percent-decoded host, or for `mailto:` from the first
    /// address's domain. No site when a label of the site is itself an identifier.
    private func site(of parts: PrivacyURLParts) -> String? {
        var host: String?
        if let written = parts.host {
            host = written.decoded
        } else if let address = parts.mailtoAddress?.decoded {
            let first = address.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? address
            if let atIndex = first.lastIndex(of: "@") { host = String(first[first.index(after: atIndex)...]) }
        }
        guard let host, let site = PrivacySite.site(forHost: host, config: config.site) else { return nil }
        return site.split(separator: ".").contains(where: { holdsIdentifier(String($0)) }) ? nil : site
    }

    // MARK: - Label words

    /// The written view ranges of the label words that must be hidden with their link: a word that shows the
    /// destination (in full or shortened) and reaches into a private part, or a word sharing an identifier run with a
    /// private part. Each word is trimmed of surrounding brackets and punctuation first. A word holding only an
    /// ordinary word or an identity value stays.
    private func labelWords(_ label: DecodedText, url: [UInt16], privateParts: [PrivatePart]) -> [Range<Int>] {
        let destination = DestinationText(url: url, prefixes: prefixes, privateParts: privateParts)
        let shared = SharedRuns(privateParts.filter { !$0.isIdentity }.compactMap(\.decoded), detector: self)
        let whitespace = config.detection.whitespaceRanges
        var words: [Range<Int>] = []
        var wordStart: Int?
        for position in 0...label.units.count {
            let isSpace = position == label.units.count || PrivacyScalarRanges.contains(whitespace, UInt32(label.units[position]))
            if !isSpace, wordStart == nil { wordStart = position }
            guard isSpace, let start = wordStart else { continue }
            wordStart = nil
            var lower = start, upper = position
            while lower < upper, wordTrimUnits.contains(label.units[lower]) { lower += 1 }
            while upper > lower, wordTrimUnits.contains(label.units[upper - 1]), !endsWithEllipsis(label.units[lower..<upper]) { upper -= 1 }
            guard lower < upper else { continue }
            let word = label.units[lower..<upper]
            if rendersDestination(word, destination) || shared.isShared(by: word) {
                words.append(label.written(lower..<upper))
            }
        }
        return words
    }

    private func endsWithEllipsis(_ text: ArraySlice<UInt16>) -> Bool {
        ellipses.contains { text.count >= $0.count && text.suffix($0.count).elementsEqual($0) }
    }

    /// Every run of `sharedRunMinimum` identifier characters holding a digit in a link's private parts, so a label
    /// word can be checked against all of them in time linear in the word.
    private struct SharedRuns {
        private var windows = Set<[UInt16]>()
        private let length: Int
        private let identifierUnits: Set<UInt16>

        init(_ parts: [String], detector: PrivacyLinkDetector) {
            length = detector.link.sharedRunMinimum
            identifierUnits = detector.identifierUnits
            for part in parts { forEachWindow(Array(part.utf16)[...]) { windows.insert(Array($0)) } }
        }

        func isShared(by word: ArraySlice<UInt16>) -> Bool {
            var shared = false
            forEachWindow(word) { if !shared, windows.contains(Array($0)) { shared = true } }
            return shared
        }

        /// Calls `body` with each window of `length` identifier characters holding a digit, in one pass.
        private func forEachWindow(_ text: ArraySlice<UInt16>, _ body: (ArraySlice<UInt16>) -> Void) {
            var runStart = text.startIndex
            var lastDigit: Int?
            for index in text.startIndex..<text.endIndex {
                let unit = text[index]
                guard identifierUnits.contains(unit) else {
                    runStart = index + 1
                    continue
                }
                if (0x30...0x39).contains(unit) { lastDigit = index }
                let start = index - length + 1
                if start >= runStart, let digit = lastDigit, digit >= start { body(text[start...index]) }
            }
        }
    }

    /// A destination read once for every label word compared with it: lower-cased, where its address starts (after
    /// its scheme prefix and `www.`), and how many of its units up to each offset lie in a private part.
    private struct DestinationText {
        let lower: [UInt16]
        let base: Int
        private let privateUnitsBefore: [Int]

        init(url: [UInt16], prefixes: [[UInt16]], privateParts: [PrivatePart]) {
            var isPrivate = [Bool](repeating: false, count: url.count)
            for part in privateParts { for index in part.range { isPrivate[index] = true } }
            var before = [0]
            for flag in isPrivate { before.append(before[before.count - 1] + (flag ? 1 : 0)) }
            privateUnitsBefore = before
            lower = Array(PrivacyURLParts.asciiLowercased(url).utf16)
            let lower = lower
            let afterPrefix = prefixes.first { lower.starts(with: $0) }?.count ?? 0
            base = afterPrefix + (lower[afterPrefix...].starts(with: PrivacyLinkDetector.www) ? PrivacyLinkDetector.www.count : 0)
        }

        func touchesPrivatePart(_ range: Range<Int>) -> Bool {
            privateUnitsBefore[range.upperBound] > privateUnitsBefore[range.lowerBound]
        }
    }

    /// Whether `word` shows the destination, read from its start: with any scheme prefix and `www.` left out of both,
    /// the text before its first ellipsis is the destination's start and the text after its last ellipsis, if any,
    /// is the destination's end, compared without ASCII case. Text between two ellipses is part of the gap. It must
    /// show a `.` or `/` of the destination (an ordinary word never does) and reach into a private part.
    private func rendersDestination(_ word: ArraySlice<UInt16>, _ destination: DestinationText) -> Bool {
        let lowerURL = destination.lower
        let base = destination.base
        var shown = Array(PrivacyURLParts.asciiLowercased(word).utf16)[...]
        if let prefix = prefixes.first(where: { shown.starts(with: $0) }) { shown = shown.dropFirst(prefix.count) }
        if shown.starts(with: Self.www) { shown = shown.dropFirst(Self.www.count) }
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

    /// Whether `text` holds an identifier: a run of identifier characters at least the mixed minimum long with a
    /// piece (between the piece separators) holding both an ASCII letter and digit, or a run of hex characters at
    /// least the hex minimum long holding a digit. A slug of words and numbers (`top-10-tips`) is not one.
    private func holdsIdentifier(_ text: String) -> Bool {
        let units = Array(text.utf16)
        var length = 0, hasMixedPiece = false, pieceDigit = false, pieceLetter = false
        for unit in units + [0] {
            if identifierUnits.contains(unit) {
                length += 1
                if pieceSeparators.contains(unit) {
                    pieceDigit = false
                    pieceLetter = false
                } else {
                    pieceDigit = pieceDigit || Self.isASCIIDigit(unit)
                    pieceLetter = pieceLetter || Self.isASCIILetter(unit)
                    hasMixedPiece = hasMixedPiece || (pieceDigit && pieceLetter)
                }
                continue
            }
            if length >= link.mixedIdentifierMinimum, hasMixedPiece { return true }
            length = 0
            hasMixedPiece = false
            pieceDigit = false
            pieceLetter = false
        }
        var hexLength = 0, hexDigit = false
        for unit in units + [0] {
            if hexUnits.contains(unit) {
                hexLength += 1
                hexDigit = hexDigit || Self.isASCIIDigit(unit)
                continue
            }
            if hexLength >= link.hexIdentifierMinimum, hexDigit { return true }
            hexLength = 0
            hexDigit = false
        }
        return false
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

    /// `units` in `range` with `&amp;` read as `&`, and with `backslashEscapes` each `\x` pair read as `x`.
    private func decoded(_ units: [UInt16], _ range: Range<Int>, backslashEscapes: Bool) -> DecodedText {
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
            } else if units[index..<range.upperBound].starts(with: Self.ampersandEntity) {
                append([Self.ampersand], written: index..<(index + Self.ampersandEntity.count))
                index += Self.ampersandEntity.count
            } else {
                append(units[index..<(index + 1)], written: index..<(index + 1))
                index += 1
            }
        }
        return text
    }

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

    private static func isASCIIDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }
    private static func isASCIILetter(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) }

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
            return Found(span: span, evidence: found.evidence.lowerBound..<max(span.upperBound, min(found.evidence.upperBound, start)), site: found.site)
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
                                    original: String(decoding: sentUnits[span], as: UTF16.self), site: found.site)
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
