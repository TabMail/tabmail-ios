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
    let drawer: PrivacyTagDrawer

    init(config: PrivacyFilterConfig) throws {
        self.config = config
        detector = try PrivacyDetector(config: config)
        drawer = PrivacyTagDrawer(config: config.tag)
    }

    func filter(texts: [String], scanOnly: [String] = [], context: PrivacyFilterContext) throws -> Filtered {
        try filter(texts: texts, scanOnly: scanOnly, context: context) { try drawer.draw(excluding: $0) }
    }

    /// `draw` issues a tag not in the given set; tests inject a seeded one.
    func filter(texts: [String], scanOnly: [String], context: PrivacyFilterContext,
                draw: (Set<String>) throws -> String) throws -> Filtered {
        // Detection reads no map, so it runs before the context is locked. Everything after it (the placeholders, the
        // search and the rewrite) runs under the lock, so a caller stays off the main actor.
        let sent = texts.map { PrivacyTextDeletion.delete(from: $0, config: config.deletion) }
        let views = sent.map { PrivacyReadingView(sentText: $0, readThrough: config.detection.readThroughRanges) }
        let detected = zip(views, sent).map { detector.detect(in: $0, sentText: $1) }
        let firstPass = detected.map(\.detections), extents = detected.map(\.linkExtents)
        let placeholderRanges = detected.map(\.placeholders)
        let scanned = scanOnly.flatMap { detector.detect(inSentText: PrivacyTextDeletion.delete(from: $0, config: config.deletion)) }

        return try context.transaction { map in
            func placeholder(_ detection: PrivacyDetection) throws -> PrivacyPlaceholder {
                let issued: PrivacyPlaceholder
                let original = Array(detection.original.utf16)
                if let existing = map.byOriginal[original] {
                    issued = existing
                } else {
                    let tag = try draw(map.tags)
                    map.tags.insert(tag)
                    issued = PrivacyPlaceholder(kind: detection.kind, tag: tag, site: detection.kind == config.siteKind ? detection.site : nil)
                    map.byOriginal[original] = issued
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
            for detection in firstPass.joined() + scanned { _ = try placeholder(detection) }
            // Fail before the search is built from a map past the bound, not after: its size follows the map.
            try context.checkBound(map)

            // The values searched for again. A link is left out: wherever it appears it is a link again, hidden by
            // its own rules, and its length would make the search the largest structure in the call.
            let searched = map.bySpread.filter { detector.links.prefixLength($0.key, at: 0) == nil }
            let values = searched.map(\.key), holders = searched.map(\.value)
            let index = PrivacyOccurrenceIndex(values)

            var written: [PrivacyPlaceholder] = []
            var seen: Set<PrivacyPlaceholder> = []
            var filtered: [String] = []
            var offsets: [PrivacyOffsetMap] = []
            for position in sent.indices {
                let view = views[position]
                let units = Array(sent[position].utf16)
                // Sent units a replacement already takes, so each overlap test costs its own span only.
                var taken = [Bool](repeating: false, count: units.count)
                var replacements: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
                func take(_ span: Range<Int>, _ issued: PrivacyPlaceholder) {
                    for unit in span { taken[unit] = true }
                    replacements.append((span, issued))
                }
                for detection in firstPass[position] { take(detection.span, try placeholder(detection)) }

                // A link detection kept that holds a known value is hidden whole, with that value as its private part.
                // Extents that read as links go first, so a destination that does not (`<https://...` left unclosed)
                // is hidden whole only when no link inside it was.
                var candidates: [LinkCandidate] = []
                for found in extents[position] where !found.isEmpty {
                    // A Markdown destination written `<url>`: the link is inside the angle brackets, as detection reads it,
                    // and an empty one holds no link.
                    var extent = found
                    if extent.count >= 2, view.units[extent.lowerBound] == PrivacyLinkDetector.lessThan,
                       view.units[extent.upperBound - 1] == PrivacyLinkDetector.greaterThan {
                        extent = (extent.lowerBound + 1)..<(extent.upperBound - 1)
                    }
                    guard !extent.isEmpty else { continue }
                    candidates.append(linkCandidate(view: view, extent: extent))
                }
                for candidate in candidates.filter({ $0.parts != nil }) + candidates.filter({ $0.parts == nil }) {
                    let span = view.sentRange(candidate.extent)
                    guard !span.contains(where: { taken[$0] }),
                          let link = linkHoldingKnownValue(candidate, view: view, span: span, units: units, index: index) else { continue }
                    take(span, try placeholder(link))
                }

                // Second pass: every whole occurrence of a known value outside placeholder-shaped text. A link holding
                // one is already taken whole above, so an occurrence left inside a link's extent is beside a hidden
                // link that overlaps it, and is hidden on its own.
                var blocked = [Bool](repeating: false, count: view.units.count)
                for range in placeholderRanges[position] {
                    for unit in range { blocked[unit] = true }
                }
                for occurrence in index.wholeOccurrences(in: view.units) where !occurrence.range.contains(where: { blocked[$0] }) {
                    let span = view.sentRange(occurrence.range)
                    guard !span.contains(where: { taken[$0] }) else { continue }
                    take(span, holders[occurrence.value])
                }

                replacements.sort { $0.span.lowerBound < $1.span.lowerBound }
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

    /// A kept link's extent with the link read the way detection reads one (the writer's escapes undone) and parsed.
    struct LinkCandidate {
        let extent: Range<Int>
        let url: [UInt16]
        let parts: PrivacyURLParts?
    }

    private func linkCandidate(view: PrivacyReadingView, extent: Range<Int>) -> LinkCandidate {
        let url = detector.links.decoded(view.units, extent, backslashEscapes: true).units
        let parts = PrivacyURLParts.parse(url, webSchemes: config.detection.link.schemes, mailtoScheme: config.detection.link.mailtoScheme)
        return LinkCandidate(extent: extent, url: url, parts: parts)
    }

    /// A kept link as a detection of the whole link when it holds a whole occurrence of a known value: in the link as
    /// written, as read (escapes undone), or in a component as decoded (a percent-encoded copy). A component sits
    /// between characters that are not letters or digits, so one that decodes to its own text holds no occurrence the
    /// link as read does not, and one inside a component already decoded (a parameter in its query) none that
    /// component does not: neither is searched again, so each unit of the link is searched at most three times.
    private func linkHoldingKnownValue(_ candidate: LinkCandidate, view: PrivacyReadingView, span: Range<Int>, units: [UInt16],
                                       index: PrivacyOccurrenceIndex) -> PrivacyDetection? {
        let written = Array(view.units[candidate.extent])
        let url = candidate.url
        var readings = [written]
        if url != written { readings.append(url) }
        // Every component is bounded by `/ ? # & = @ :` or the link's end, none a letter or digit, and an escape never
        // spans one of them. So a component inside a decoded query or fragment reads the same there, between the same
        // kind of neighbours: a whole occurrence in it is whole in that reading too, and it is not searched again. Two
        // containers at most, so the test per component stays constant.
        let containers = [candidate.parts?.query, candidate.parts?.fragment].compactMap { $0 }.filter { $0.decoded != nil }
        let leaves = (candidate.parts.map(Self.leafComponents) ?? []).filter { part in
            !containers.contains { $0.range.lowerBound <= part.range.lowerBound && part.range.upperBound <= $0.range.upperBound }
        }
        for part in containers + leaves {
            guard let decoded = part.decoded else { continue }
            let decodedUnits = Array(decoded.utf16)
            if decodedUnits[...] != url[part.range] { readings.append(decodedUnits) }
        }
        guard readings.contains(where: { !index.wholeOccurrences(in: $0).isEmpty }) else { return nil }
        // No site when the host as written, the mailto address, or the site derived from them holds a known value.
        let parts = candidate.parts
        var site = parts.flatMap { detector.links.site(of: $0) }
        let hosts = [parts?.host?.decoded, parts?.mailtoAddress?.decoded, site].compactMap { $0 }
        if hosts.contains(where: { !index.wholeOccurrences(in: Array($0.utf16)).isEmpty }) { site = nil }
        return PrivacyDetection(kind: config.siteKind, span: span, evidence: span,
                                original: String(decoding: units[span], as: UTF16.self), site: site,
                                spread: String(decoding: url, as: UTF16.self))
    }

    /// Every component of a link but the query and the fragment that hold others, each with its percent-decoded text.
    private static func leafComponents(_ parts: PrivacyURLParts) -> [PrivacyURLParts.Part] {
        var all: [PrivacyURLParts.Part?] = [parts.userinfo, parts.host, parts.mailtoAddress, parts.fragmentPath, parts.routeQuery]
        all += parts.pathSegments.map(Optional.some) + parts.routeSegments.map(Optional.some)
        all += parts.parameters.flatMap { [Optional.some($0.name), Optional.some($0.value)] }
        return all.compactMap { $0 }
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
    /// Each value's length, by its position in the values given.
    private let lengths: [Int]
    /// The automaton's edges, keyed by node and unit (`node << 16 | unit`).
    private var next: [Int: Int] = [:]
    private var fail: [Int] = [0]
    /// The value that ends at a node, or -1.
    private var ending: [Int] = [-1]
    /// The nearest node on the failure chain where a value ends, or -1.
    private var endingLink: [Int] = [-1]

    init(_ values: [[UInt16]]) {
        lengths = values.map(\.count)
        var edges: [[(unit: UInt16, child: Int)]] = [[]]
        for (number, value) in values.enumerated() where !value.isEmpty {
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

    /// Each occurrence's range and the position of its value in the values given.
    func wholeOccurrences(in units: [UInt16]) -> [(range: Range<Int>, value: Int)] {
        guard fail.count > 1 else { return [] }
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
                let start = end - lengths[value]
                // Ends come in rising order, so a later match at the same start is the longer one.
                if start == 0 || !Self.isWordUnit(units[start - 1]) { longest[start] = (end, value) }
                match = endingLink[match]
            }
        }
        var found: [(range: Range<Int>, value: Int)] = []
        var start = 0
        while start < units.count {
            if let best = longest[start] {
                found.append((start..<best.end, best.value))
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
