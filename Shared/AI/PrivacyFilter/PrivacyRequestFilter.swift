/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Filters one request as a whole, in two passes over all of its texts. The first pass detects in every text and every
/// scan-only text (a source the request does not send) and gives each original a placeholder in the context. The
/// second pass writes each sent text with its detections replaced and every whole occurrence of every value the
/// context holds replaced too, so a value cued in one text stays hidden where another text repeats it bare. A known
/// value inside a link hides the whole link, never the value alone, which would break the link. Any failure throws and
/// returns no text: nothing partial exists to send.
struct PrivacyRequestFilter {
    struct Filtered {
        /// The sent texts, filtered, in the order given.
        let texts: [String]
        /// The placeholders written into `texts`, each once, in first-written order: the tokens this request carries.
        let written: [PrivacyPlaceholder]
        /// Per text, moves an offset in the caller's text to the filtered text.
        let offsets: [PrivacyOffsetMap]
    }

    let config: PrivacyFilterConfig
    let detector: PrivacyDetector
    let links: PrivacyLinkDetector
    let drawer: PrivacyTagDrawer

    init(config: PrivacyFilterConfig) throws {
        self.config = config
        detector = try PrivacyDetector(config: config)
        links = PrivacyLinkDetector(config: config)
        drawer = PrivacyTagDrawer(config: config.tag)
    }

    func filter(texts: [String], scanOnly: [String] = [], context: PrivacyFilterContext) throws -> Filtered {
        try filter(texts: texts, scanOnly: scanOnly, context: context) { try drawer.draw(excluding: $0) }
    }

    /// `draw` issues a tag not in the given set; tests inject a seeded one.
    func filter(texts: [String], scanOnly: [String], context: PrivacyFilterContext,
                draw: (Set<String>) throws -> String) throws -> Filtered {
        let sent = texts.map { PrivacyTextDeletion.delete(from: $0, config: config.deletion) }
        let scans = scanOnly.map { PrivacyTextDeletion.delete(from: $0, config: config.deletion) }
        return try context.transaction { map in
            func placeholder(_ detection: PrivacyDetection) throws -> PrivacyPlaceholder {
                let issued: PrivacyPlaceholder
                if let existing = map.byOriginal[detection.original] {
                    issued = existing
                } else {
                    let tag = try draw(map.tags)
                    map.tags.insert(tag)
                    issued = PrivacyPlaceholder(kind: detection.kind, tag: tag, site: detection.kind == config.siteKind ? detection.site : nil)
                    map.byOriginal[detection.original] = issued
                    map.bytes += detection.original.utf8.count
                }
                if let spread = detection.spread, !spread.isEmpty {
                    let units = Array(spread.utf16)
                    if map.bySpread[units] == nil {
                        map.bySpread[units] = issued
                        map.bytes += spread.utf8.count
                    }
                }
                return issued
            }

            // First pass: every text, the scan-only ones included, gives its originals to the context.
            let views = sent.map { PrivacyReadingView(sentText: $0, readThrough: config.detection.readThroughRanges) }
            var detections = sent.map { detector.detect(inSentText: $0) }
            for detection in detections.joined() { _ = try placeholder(detection) }
            for scan in scans {
                for detection in detector.detect(inSentText: scan) { _ = try placeholder(detection) }
            }

            // A link holding a known value is hidden whole, with that value as its private part.
            var index = PrivacyOccurrenceIndex(map.bySpread.keys)
            let found = views.map { links.find(in: $0) }
            for position in sent.indices {
                let added = linksHoldingKnownValues(view: views[position], extents: found[position].extents,
                                                    sentText: sent[position], detections: detections[position], index: index)
                for detection in added { _ = try placeholder(detection) }
                detections[position] = (detections[position] + added).sorted { $0.span.lowerBound < $1.span.lowerBound }
            }
            index = PrivacyOccurrenceIndex(map.bySpread.keys)

            // Second pass: each sent text with its detections and every whole occurrence of a known value replaced.
            var written: [PrivacyPlaceholder] = []
            var seen: Set<PrivacyPlaceholder> = []
            var filtered: [String] = []
            var offsets: [PrivacyOffsetMap] = []
            for position in sent.indices {
                let view = views[position]
                var replacements: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
                for detection in detections[position] {
                    guard let issued = map.byOriginal[detection.original] else { continue }
                    replacements.append((detection.span, issued))
                }
                // Text an occurrence may not take: the detections, every link (whole or not at all), and
                // placeholder-shaped text.
                var blocked = [Bool](repeating: false, count: view.units.count)
                for range in found[position].extents + detector.placeholderRanges(view) {
                    for unit in range { blocked[unit] = true }
                }
                let taken = replacements.map(\.span)
                for occurrence in index.wholeOccurrences(in: view.units) {
                    guard !occurrence.range.contains(where: { blocked[$0] }) else { continue }
                    let span = view.sentRange(occurrence.range)
                    guard !taken.contains(where: { $0.overlaps(span) }), let issued = map.bySpread[occurrence.value] else { continue }
                    replacements.append((span, issued))
                }
                replacements.sort { $0.span.lowerBound < $1.span.lowerBound }
                let units = Array(sent[position].utf16)
                var out: [UInt16] = []
                out.reserveCapacity(units.count)
                var cursor = 0
                for replacement in replacements {
                    out += units[cursor..<replacement.span.lowerBound]
                    out += replacement.placeholder.text.utf16
                    cursor = replacement.span.upperBound
                    if seen.insert(replacement.placeholder).inserted { written.append(replacement.placeholder) }
                }
                out += units[cursor...]
                filtered.append(String(decoding: out, as: UTF16.self))
                offsets.append(PrivacyOffsetMap(original: texts[position], deletion: config.deletion,
                                                replacements: replacements.map { ($0.span, $0.placeholder.text.utf16.count) }))
            }
            return Filtered(texts: filtered, written: written, offsets: offsets)
        }
    }

    /// The links of a text, kept by detection, that hold a whole occurrence of a known value: in the link as written,
    /// or in a component as decoded (a percent-encoded copy). Each becomes a detection of the whole link. Its site is
    /// left out when it holds a known value itself.
    private func linksHoldingKnownValues(view: PrivacyReadingView, extents: [Range<Int>], sentText: String,
                                         detections: [PrivacyDetection], index: PrivacyOccurrenceIndex) -> [PrivacyDetection] {
        let sentUnits = Array(sentText.utf16)
        var added: [PrivacyDetection] = []
        for extent in extents where !extent.isEmpty {
            let span = view.sentRange(extent)
            guard !detections.contains(where: { $0.span.overlaps(span) }), !added.contains(where: { $0.span.overlaps(span) }) else { continue }
            let url = links.decoded(view.units, extent, backslashEscapes: false).units
            let parts = PrivacyURLParts.parse(url, webSchemes: config.detection.link.schemes, mailtoScheme: config.detection.link.mailtoScheme)
            let components = parts.map(Self.decodedComponents) ?? []
            let holdsKnown = !index.wholeOccurrences(in: Array(view.units[extent])).isEmpty
                || components.contains { !index.wholeOccurrences(in: Array($0.utf16)).isEmpty }
            guard holdsKnown else { continue }
            var site = parts.flatMap { links.site(of: $0) }
            if let shown = site, !index.wholeOccurrences(in: Array(shown.utf16)).isEmpty { site = nil }
            added.append(PrivacyDetection(kind: config.siteKind, span: span, evidence: span,
                                          original: String(decoding: sentUnits[span], as: UTF16.self), site: site,
                                          spread: String(decoding: url, as: UTF16.self)))
        }
        return added
    }

    /// Every component of a link as decoded, where a percent-encoded copy of a value reads as the value.
    private static func decodedComponents(_ parts: PrivacyURLParts) -> [String] {
        var all: [PrivacyURLParts.Part?] = [parts.userinfo, parts.host, parts.query, parts.fragment, parts.fragmentPath,
                                            parts.routeQuery, parts.mailtoAddress]
        all += parts.pathSegments.map(Optional.some) + parts.routeSegments.map(Optional.some)
        all += parts.parameters.flatMap { [Optional.some($0.name), Optional.some($0.value)] }
        return all.compactMap { $0?.decoded }
    }
}

/// Finds the whole occurrences of a set of values in a text: an occurrence is whole when no ASCII letter or digit
/// touches it on either side, the same boundary cues use. At each start the longest value wins, and occurrences never
/// overlap.
///
/// Why an automaton (Aho-Corasick) and not a plain comparison of every value at every start: a context may hold 4096
/// values (the config's bound), and a hostile mail can make them all share a first character. A plain comparison then
/// costs the text's length times 4096. Measured on 4096 values sharing a first character against a text of about
/// 100,000 characters, the plain comparison took 0.15 to 0.22 s in an optimized build but 9 to 21 s in a debug build,
/// past the 5 s budget the hostile-input tests hold every scan to. This one pass took 1 to 3 ms optimized and about
/// 24 ms in debug on the same inputs. Every app that ports the filter has the same budget, so it ports the automaton
/// too. The tests keep the plain comparison as the oracle this type must agree with.
struct PrivacyOccurrenceIndex {
    private let values: [[UInt16]]
    /// The automaton's edges, keyed by node and unit (`node << 16 | unit`).
    private var next: [Int: Int] = [:]
    private var fail: [Int] = [0]
    /// The value that ends at a node, or -1.
    private var ending: [Int] = [-1]
    /// The nearest node on the failure chain where a value ends, or -1.
    private var endingLink: [Int] = [-1]

    init(_ values: some Sequence<[UInt16]>) {
        self.values = values.filter { !$0.isEmpty }
        var edges: [[(unit: UInt16, child: Int)]] = [[]]
        for (number, value) in self.values.enumerated() {
            var node = 0
            for unit in value {
                if let child = next[node << 16 | Int(unit)] {
                    node = child
                } else {
                    let child = fail.count
                    next[node << 16 | Int(unit)] = child
                    edges[node].append((unit, child))
                    edges.append([])
                    fail.append(0)
                    ending.append(-1)
                    endingLink.append(-1)
                    node = child
                }
            }
            ending[node] = number
        }
        // Failure links breadth first, so a node's failure target is final before its children need it.
        var queue = edges[0].map(\.child)
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            for (unit, child) in edges[node] {
                var target = fail[node]
                while target != 0, next[target << 16 | Int(unit)] == nil { target = fail[target] }
                if node != 0, let found = next[target << 16 | Int(unit)], found != child { fail[child] = found }
                endingLink[child] = ending[fail[child]] >= 0 ? fail[child] : endingLink[fail[child]]
                queue.append(child)
            }
        }
    }

    func wholeOccurrences(in units: [UInt16]) -> [(range: Range<Int>, value: [UInt16])] {
        guard !values.isEmpty else { return [] }
        // For each start, the end and value of its longest whole occurrence.
        var longest = [(end: Int, value: Int)?](repeating: nil, count: units.count)
        var node = 0
        for (index, unit) in units.enumerated() {
            while node != 0, next[node << 16 | Int(unit)] == nil { node = fail[node] }
            node = next[node << 16 | Int(unit)] ?? 0
            let end = index + 1
            guard end == units.count || !Self.isWordUnit(units[end]) else { continue }
            var match = ending[node] >= 0 ? node : endingLink[node]
            while match >= 0 {
                let value = ending[match]
                let start = end - values[value].count
                // Ends come in rising order, so a later match at the same start is the longer one.
                if start == 0 || !Self.isWordUnit(units[start - 1]) { longest[start] = (end, value) }
                match = endingLink[match]
            }
        }
        var found: [(range: Range<Int>, value: [UInt16])] = []
        var start = 0
        while start < units.count {
            if let best = longest[start] {
                found.append((start..<best.end, values[best.value]))
                start = best.end
            } else {
                start += 1
            }
        }
        return found
    }

    /// An ASCII letter or digit.
    static func isWordUnit(_ unit: UInt16) -> Bool {
        (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
    }
}

/// Moves a UTF-16 offset in a caller's text to the filtered text, through the deletion and the replacements: an
/// offset inside a replaced span moves to the end of its placeholder, and one at a span's start stays before it. A
/// caller's caret or marker offsets go through this, never into the text before filtering, where they could split a
/// value.
struct PrivacyOffsetMap {
    /// For each offset in the caller's text, the same offset in the text after the deletion.
    private let sentOffset: [Int]
    /// Spans in the text after the deletion, left to right, with their placeholders' lengths.
    private let replacements: [(span: Range<Int>, length: Int)]

    init(original: String, deletion: PrivacyFilterConfig.Deletion, replacements: [(span: Range<Int>, length: Int)]) {
        var sentOffset: [Int] = []
        sentOffset.reserveCapacity(original.utf16.count + 1)
        var kept = 0
        for scalar in original.unicodeScalars {
            let deleted = PrivacyScalarRanges.contains(deletion.codePointRanges, scalar.value)
            for _ in 0..<scalar.utf16.count { sentOffset.append(kept) }
            if !deleted { kept += scalar.utf16.count }
        }
        sentOffset.append(kept)
        self.sentOffset = sentOffset
        self.replacements = replacements
    }

    /// The filtered offset of `offset`, an offset in the caller's text from 0 to its UTF-16 length.
    func filteredOffset(_ offset: Int) -> Int {
        let sent = sentOffset[min(max(offset, 0), sentOffset.count - 1)]
        var shift = 0
        for replacement in replacements {
            if sent <= replacement.span.lowerBound { break }
            if sent < replacement.span.upperBound {
                return replacement.span.lowerBound + shift + replacement.length
            }
            shift += replacement.length - replacement.span.count
        }
        return sent + shift
    }
}
