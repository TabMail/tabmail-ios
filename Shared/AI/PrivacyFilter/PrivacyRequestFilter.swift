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

    init(config: PrivacyFilterConfig) throws {
        self.config = config
        detector = try PrivacyDetector(config: config)
    }

    /// Whether a value the context holds is searched for again in every text. A link is not: wherever it appears it
    /// is a link again, hidden by its own rules, and its length would make the search the largest structure in the
    /// call. The context's byte bound counts exactly these values, the ones the search is built from.
    func searchedAgain(_ value: [UInt16]) -> Bool {
        detector.links.prefixLength(value, at: 0) == nil
    }

    /// The held values the occurrence search is built from, with the placeholder each one takes.
    func searchedValues(in map: PrivacyFilterContext.Map) -> [[UInt16]: PrivacyPlaceholder] {
        map.bySpread.filter { searchedAgain($0.key) }
    }

    /// `searched` with each value's JSON string form beside it, under the same placeholder, where the two differ: a
    /// text may carry a restored answer's JSON as written (a compose edit's history resends it), where a value holding
    /// `"`, `\` or a control character is escaped. The bound counts the values, not these forms.
    static func withJSONForms(_ searched: [[UInt16]: PrivacyPlaceholder]) -> [[UInt16]: PrivacyPlaceholder] {
        var all = searched
        for (value, placeholder) in searched {
            if let form = jsonForm(of: value), all[form] == nil { all[form] = placeholder }
        }
        return all
    }

    /// `value` as a JSON string writes it, without its quotes, slashes as written; nil when that is `value` itself.
    static func jsonForm(of value: [UInt16]) -> [UInt16]? {
        let text = String(decoding: value, as: UTF16.self)
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
              let quoted = String(data: data, encoding: .utf8), quoted.count >= 2 else { return nil }
        let form = Array(quoted.dropFirst().dropLast().utf16)
        return form == value ? nil : form
    }

    /// `regions` are each text's runs with their own entries, by position, in UTF-16 units of the text (an encoded text,
    /// `PrivacyRequestText.regions`); a text past its end, or with none, is fresh.
    func filter(texts: [String], regions: [[PrivacyEncodedText.Region]] = [], scanOnly: [String] = [],
                context: PrivacyFilterContext) throws -> Filtered {
        // Detection reads no map, so it runs before the context is locked. Everything after it (the placeholders, the
        // search and the rewrite) runs under the lock, so a caller stays off the main actor.
        let prepared = prepare(texts: texts, scanned: scanned(scanOnly), regions: regions)
        return try context.transaction { map in try rewrite(prepared, map: &map, key: context.key).filtered }
    }

    /// A request's texts read for detection: the sent texts (after deletion), their reading views and detections, and
    /// the scan-only texts' detections. Reads no map.
    struct Prepared {
        let texts: [String]
        let sent: [String]
        let views: [PrivacyReadingView]
        let detections: [[PrivacyDetection]]
        let extents: [[Range<Int>]]
        let placeholders: [[Range<Int>]]
        let scanned: [PrivacyDetection]
        /// Each sent text's runs with their own entries, by position, in sent units; a text past the end has none
        /// (fresh).
        var regions: [[PrivacyEncodedText.Region]] = []

        func regions(at position: Int) -> [PrivacyEncodedText.Region] {
            position < regions.count ? regions[position] : []
        }
    }

    func prepare(texts: [String], scanOnly: [String]) -> Prepared {
        prepare(texts: texts, scanned: scanned(scanOnly))
    }

    /// The detections of scan-only texts, as `prepare` reads them.
    func scanned(_ scanOnly: [String]) -> [PrivacyDetection] {
        Self.scanOnly(scanOnly.flatMap { detector.detect(inSentText: PrivacyTextDeletion.delete(from: $0, config: config.deletion)) },
                      config: config)
    }

    /// `detections` of a text the request does not send (a scan-only text, a cut or excerpt source), less the
    /// random-value kind's: that rule needs no cue, so every
    /// value it would take from scan-only text it finds in the sent text itself, and scanning the rest would only add
    /// entries toward the context bound (a source full of hashes would refuse its request). A cut or an excerpt never
    /// splits a run, since a source's runs are protected where it is cut, so no sent fragment of one goes in clear.
    static func scanOnly(_ detections: [PrivacyDetection], config: PrivacyFilterConfig) -> [PrivacyDetection] {
        detections.filter { $0.kind != config.detection.random.kind }
    }

    /// `prepare` with the scan-only texts' detections already read (a text read once serves two prepares).
    func prepare(texts: [String], scanned: [PrivacyDetection], regions: [[PrivacyEncodedText.Region]] = []) -> Prepared {
        let sent = texts.map { PrivacyTextDeletion.delete(from: $0, config: config.deletion) }
        // Each region's bounds in sent units: deletion drops code points one by one, so a bound is its prefix's length
        // after deletion.
        let sentRegions = zip(texts, regions).map { text, regions in
            let units = Array(text.utf16)
            func sentAt(_ offset: Int) -> Int {
                PrivacyTextDeletion.delete(from: String(decoding: units[..<offset], as: UTF16.self), config: config.deletion).utf16.count
            }
            return regions.map { PrivacyEncodedText.Region(range: sentAt($0.range.lowerBound)..<sentAt($0.range.upperBound), values: $0.values) }
        }
        let views = sent.map { PrivacyReadingView(sentText: $0, readThrough: config.detection.readThroughRanges) }
        let detected = zip(views, sent).map { detector.detect(in: $0, sentText: $1) }
        return Prepared(texts: texts, sent: sent, views: views, detections: detected.map(\.detections),
                        extents: detected.map(\.linkExtents), placeholders: detected.map(\.placeholders), scanned: scanned,
                        regions: sentRegions)
    }

    /// Both passes over prepared texts against `map`, which gains the placeholders the sent texts carry: the filtered
    /// texts, and per sent text the spans replaced, in order. Every original either pass finds protects every sent text
    /// of the call, but one found only in a scan-only text stays in `map` only when a sent text carries its placeholder,
    /// so the bound counts values requests send and a call's unsent sources cannot fill it. One that stands bare in
    /// `sentBefore` (texts a request chain sent in earlier rounds) also stays, so the chain's check fails the round and
    /// a retry hides the value from its first round. The filter runs this on the
    /// context's map in a transaction, which checks the bound on the map kept; a cut's dry run runs it on a copy it keeps
    /// nothing of. Either way the values the call's search is built from are held to the bound (`checkWorkingMap`).
    func rewrite(_ prepared: Prepared, map: inout PrivacyFilterContext.Map,
                 sentBefore: [String] = [], key: PrivacyKey) throws -> (filtered: Filtered, replaced: [[Range<Int>]]) {
        // The originals and spread values this call adds, which stay only when a sent text carries their placeholder.
        var addedOriginals: [[UInt16]] = []
        var addedSpreads: [[UInt16]] = []
        func placeholder(_ detection: PrivacyDetection) throws -> PrivacyPlaceholder {
            let issued: PrivacyPlaceholder
            let original = Array(detection.original.utf16)
            if let existing = map.byOriginal[original] {
                issued = existing
            } else {
                let id = key.id(kind: detection.kind, value: original)
                // A different value already stands under this id in the scope: fail closed rather than let one id
                // restore to two values.
                guard map.ids.insert(id).inserted else { throw PrivacyFilterError.idCollision }
                issued = PrivacyPlaceholder(kind: detection.kind, id: id, site: detection.kind == config.siteKind ? detection.site : nil)
                map.byOriginal[original] = issued
                addedOriginals.append(original)
            }
            if let spread = detection.spread, !spread.isEmpty {
                let units = Array(spread.utf16)
                if map.bySpread[units] == nil {
                    map.bySpread[units] = issued
                    addedSpreads.append(units)
                    if searchedAgain(units) { map.bytes += spread.utf8.count }
                }
            }
            return issued
        }

        // The current-key placeholders of vouched tokens written under another id or site: the token is sent, so its value
        // stays in the context under this scope's id, and a bare repeat in a later call is hidden too.
        var aliased: Set<PrivacyPlaceholder> = []
        // The tokens of `sent` inside a region whose entries hold their kind and id, each with its value in the context:
        // under the id this scope's key gives it, and when the token's id or site differs, also as an alias the restore
        // fills. An id that already stands for another value fails the call closed. Every other token is left to the
        // literal rule.
        func vouched(in sent: String, regions: [PrivacyEncodedText.Region]) throws -> [(span: Range<Int>, placeholder: PrivacyPlaceholder)] {
            guard !regions.isEmpty else { return [] }
            struct Key: Hashable { let kind: String; let id: String }
            let byKey = regions.map { region in
                Dictionary(region.values.entries.map { (Key(kind: $0.kind, id: $0.id), $0.value) }, uniquingKeysWith: { _, last in last })
            }
            var found: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
            for token in detector.patterns.tokens(in: sent) {
                let written = token.placeholder
                guard let region = regions.firstIndex(where: { $0.range.lowerBound <= token.range.lowerBound && token.range.upperBound <= $0.range.upperBound }),
                      let value = byKey[region][Key(kind: written.kind, id: written.id)], !value.isEmpty else { continue }
                // Searched for as a detection's value is: read through (a stored value keeps the characters it was
                // written with). A literal is never searched for, and a link is a link again wherever it stands bare.
                let spread = written.kind == config.literalKind || written.kind == config.siteKind ? nil
                    : String(decoding: PrivacyReadingView(sentText: value, readThrough: config.detection.readThroughRanges).units, as: UTF16.self)
                let current = try placeholder(PrivacyDetection(kind: written.kind, span: token.range, evidence: token.range,
                                                               original: value, site: written.site, spread: spread))
                if current != written {
                    let units = Array(value.utf16)
                    if let held = map.aliases.first(where: { $0.key.id == written.id })?.value {
                        guard held == units else { throw PrivacyFilterError.idCollision }
                    } else if written.id != current.id {
                        guard map.ids.insert(written.id).inserted else { throw PrivacyFilterError.idCollision }
                    }
                    map.aliases[written] = units
                    aliased.insert(current)
                }
                found.append((token.range, written))
            }
            return found
        }

        // First pass: every text, the scan-only ones included, gives its originals to the call. The values the search
        // is built from are held to the bound before it is built, so the search's size has a limit even when the call's
        // texts do not; the transaction checks the bound on every entry of the map the call keeps, once its unsent
        // originals are dropped (a link the second pass hides adds an entry).
        for detection in prepared.detections.joined() + prepared.scanned { _ = try placeholder(detection) }
        // An encoded text's tokens that its own entries vouch for: each is sent as written and carried, and its value
        // joins the context like a detection's, so a bare repeat anywhere in the request is hidden too.
        var encodedTokens: [[(span: Range<Int>, placeholder: PrivacyPlaceholder)]] = []
        for position in prepared.sent.indices {
            encodedTokens.append(try vouched(in: prepared.sent[position], regions: prepared.regions(at: position)))
        }
        try checkWorkingMap(searched: searchedValues(in: map).count, bytes: map.bytes)
        let searched = Self.withJSONForms(searchedValues(in: map))
        let values = searched.map(\.key), holders = searched.map(\.value)
        let index = PrivacyOccurrenceIndex(values)

        var written: [PrivacyPlaceholder] = []
        var seen: Set<PrivacyPlaceholder> = []
        // Placeholders of spans a merge hid under another span's placeholder: their values were in a sent text, hidden.
        var absorbed: Set<PrivacyPlaceholder> = []
        var filtered: [String] = []
        var offsets: [PrivacyOffsetMap] = []
        var replaced: [[Range<Int>]] = []
        for position in prepared.sent.indices {
            let view = prepared.views[position]
            let units = Array(prepared.sent[position].utf16)
            // Sent units a replacement already takes, so each overlap test costs its own span only.
            var taken = [Bool](repeating: false, count: units.count)
            var replacements: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
            // A vouched token stands as itself; nothing inside it is detected, searched or made a literal.
            var inToken = [Bool](repeating: false, count: units.count)
            for token in encodedTokens[position] {
                for unit in token.span { taken[unit] = true; inToken[unit] = true }
                replacements.append(token)
            }
            for detection in prepared.detections[position] {
                guard !detection.span.contains(where: { inToken[$0] }) else { continue }
                for unit in detection.span { taken[unit] = true }
                replacements.append((detection.span, try placeholder(detection)))
            }

            // Second pass: kept links holding a known value, then whole occurrences of known values.
            for found in knownValues(view: view, units: units, extents: prepared.extents[position],
                                     placeholders: prepared.placeholders[position], index: index, taken: &taken) {
                switch found {
                case .link(let link):
                    replacements.append((link.span, try placeholder(link)))
                    // The values the link holds are in this sent text, hidden inside it, so they are carried.
                    for value in valuesHeld(byLink: link, index: index) { absorbed.insert(holders[value]) }
                case .occurrence(let span, let value): replacements.append((span, holders[value]))
                }
            }

            // A placeholder-shaped literal no span took travels as a placeholder of its own, whose original is the
            // literal as written, so no source text reaches the model as a token. One inside a detected original or a
            // hidden link stays in that original. Not a value: never searched again (no spread).
            for range in prepared.placeholders[position] {
                let span = view.sentRange(range)
                guard !span.isEmpty, !span.contains(where: { taken[$0] }) else { continue }
                for unit in span { taken[unit] = true }
                replacements.append((span, try placeholder(PrivacyDetection(
                    kind: config.literalKind, span: span, evidence: span, original: String(decoding: units[span], as: UTF16.self),
                    site: nil, spread: nil))))
            }

            // Spans that overlap (a known value running into a detection or a hidden link) are hidden as one: their
            // union takes the placeholder of a span that covers it, or else one of its own, of the widest span's kind,
            // so no part of either value is left bare beside the other's placeholder. Ties keep the order found, so on
            // one span a detection or link keeps its placeholder over a known value's.
            replacements = replacements.enumerated()
                .sorted { ($0.element.span.lowerBound, $0.offset) < ($1.element.span.lowerBound, $1.offset) }
                .map(\.element)
            var merged: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
            var group: [(span: Range<Int>, placeholder: PrivacyPlaceholder)] = []
            var groupEnd = 0
            func closeGroup() throws {
                defer { group.removeAll() }
                guard let first = group.first else { return }
                if group.count > 1 { absorbed.formUnion(group.map(\.placeholder)) }
                let union = first.span.lowerBound..<groupEnd
                if let covering = group.first(where: { $0.span == union }) {
                    merged.append(covering)
                    return
                }
                var widest = first
                for member in group where member.span.count > widest.span.count { widest = member }
                let kind = widest.placeholder.kind
                merged.append((union, try placeholder(PrivacyDetection(
                    kind: kind, span: union, evidence: union, original: String(decoding: units[union], as: UTF16.self),
                    site: kind == config.siteKind ? widest.placeholder.site : nil, spread: nil))))
            }
            for replacement in replacements {
                if !group.isEmpty, replacement.span.lowerBound >= groupEnd { try closeGroup() }
                groupEnd = group.isEmpty ? replacement.span.upperBound : max(groupEnd, replacement.span.upperBound)
                group.append(replacement)
            }
            try closeGroup()
            replacements = merged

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
            offsets.append(PrivacyOffsetMap(original: prepared.texts[position], deletion: config.deletion,
                                            replacements: replacements.map { ($0.span, $0.placeholder.text.utf16.count) }))
            replaced.append(replacements.map(\.span))
        }
        // An original or spread value this call added whose placeholder no sent text carries, written or hidden inside
        // a merged span, leaves the map, unless an earlier round of the chain sent it bare.
        var kept = seen.union(absorbed).union(aliased)
        let unsent = Set(addedOriginals.compactMap { map.byOriginal[$0] } + addedSpreads.compactMap { map.bySpread[$0] })
            .subtracting(kept)
        // The earlier texts are read with the call's own search, as the frozen-prefix check reads them, so the two
        // cannot disagree; a value kept that the call did not add is never trimmed. Links are not searched for, so with
        // no searched value left unsent there is nothing to find.
        if !sentBefore.isEmpty, holders.contains(where: unsent.contains) {
            for found in knownValuesFound(in: sentBefore, index: index).joined() {
                switch found {
                // A kept link holding one of these values keeps the ones its readings hold.
                case .link(let link):
                    for value in valuesHeld(byLink: link, index: index) { kept.insert(holders[value]) }
                case .occurrence(_, let value): kept.insert(holders[value])
                }
            }
        }
        for original in addedOriginals {
            guard let issued = map.byOriginal[original], !kept.contains(issued) else { continue }
            map.byOriginal[original] = nil
            map.ids.remove(issued.id)
        }
        for units in addedSpreads {
            guard let issued = map.bySpread[units], !kept.contains(issued) else { continue }
            map.bySpread[units] = nil
            if searchedAgain(units) { map.bytes -= String(decoding: units, as: UTF16.self).utf8.count }
        }
        return (Filtered(texts: filtered, written: written, offsets: offsets), replaced)
    }

    /// A span the second pass replaces in one text.
    enum KnownValue {
        /// A kept link holding a known value, hidden whole with that value as its private part.
        case link(PrivacyDetection)
        /// A whole occurrence of the known value at this position in the search's values.
        case occurrence(Range<Int>, value: Int)
    }

    /// The second pass over one sent text: every kept link holding a known value, in sent units no earlier span took,
    /// then every whole occurrence of a known value outside placeholder-shaped text, including one that runs into a
    /// span already taken (the filter hides the two as one). `taken` holds the units detection already replaced and
    /// gains each span found. The filter and the frozen-prefix check both read a text through this one step.
    func knownValues(view: PrivacyReadingView, units: [UInt16], extents: [Range<Int>], placeholders: [Range<Int>],
                     index: PrivacyOccurrenceIndex, taken: inout [Bool]) -> [KnownValue] {
        var found: [KnownValue] = []
        // A link detection kept that holds a known value is hidden whole, with that value as its private part.
        // Extents that read as links go first, so a destination that does not (`<https://...` left unclosed)
        // is hidden whole only when no link inside it was.
        var candidates: [LinkCandidate] = []
        for extent in extents where !extent.isEmpty {
            // A Markdown destination written `<url>`: the link is inside the angle brackets, as detection reads it,
            // and an empty one holds no link.
            var inner = extent
            if inner.count >= 2, view.units[inner.lowerBound] == PrivacyLinkDetector.lessThan,
               view.units[inner.upperBound - 1] == PrivacyLinkDetector.greaterThan {
                inner = (inner.lowerBound + 1)..<(inner.upperBound - 1)
            }
            guard !inner.isEmpty else { continue }
            candidates.append(linkCandidate(view: view, extent: inner))
        }
        for candidate in candidates.filter({ $0.parts != nil }) + candidates.filter({ $0.parts == nil }) {
            let span = view.sentRange(candidate.extent)
            guard !span.contains(where: { taken[$0] }),
                  let link = linkHoldingKnownValue(candidate, view: view, span: span, units: units, index: index) else { continue }
            for unit in span { taken[unit] = true }
            found.append(.link(link))
        }

        // Every whole occurrence of a known value outside placeholder-shaped text. A link holding one is already taken
        // whole above, so an occurrence left inside a link's extent is beside a hidden link that overlaps it; one that
        // overlaps a taken span is kept, and the filter hides it together with that span.
        var blocked = [Bool](repeating: false, count: view.units.count)
        for range in placeholders {
            for unit in range { blocked[unit] = true }
        }
        for occurrence in index.wholeOccurrences(in: view.units) where !occurrence.range.contains(where: { blocked[$0] }) {
            let span = view.sentRange(occurrence.range)
            for unit in span { taken[unit] = true }
            found.append(.occurrence(span, value: occurrence.value))
        }
        return found
    }

    /// Whether any of `texts`, each a text this filter produced earlier, holds a value the context now holds: a whole
    /// occurrence outside placeholder-shaped text, or a kept link holding one. Filtering such a text again would replace
    /// it. Reads a snapshot of the context and never changes it. A later round of a request
    /// chain runs this over every text the chain sent before, because a value found since may stand bare in one.
    func holdsKnownValue(in texts: [String], context: PrivacyFilterContext) -> Bool {
        knownValuesFound(in: texts, index: PrivacyOccurrenceIndex(Array(Self.withJSONForms(searchedValues(in: context.snapshot)).keys)))
            .contains { !$0.isEmpty }
    }

    /// Per text this filter produced earlier, the known values `index` is built from that stand in it bare.
    func knownValuesFound(in texts: [String], index: PrivacyOccurrenceIndex) -> [[KnownValue]] {
        texts.map { text in
            let sent = PrivacyTextDeletion.delete(from: text, config: config.deletion)
            let view = PrivacyReadingView(sentText: sent, readThrough: config.detection.readThroughRanges)
            let detected = detector.detect(in: view, sentText: sent)
            let units = Array(sent.utf16)
            // Nothing is taken: detection may now find spans that were not there when the text was written (a
            // placeholder is itself a code cue), and a known value inside one was sent bare, so it is flagged too.
            var taken = [Bool](repeating: false, count: units.count)
            return knownValues(view: view, units: units, extents: detected.linkExtents, placeholders: detected.placeholders,
                               index: index, taken: &taken)
        }
    }

    /// A link's readings a known value is searched in: as written, as read (the writer's escapes undone), and the whole
    /// link percent-decoded: every component's decoded text sits in it between the same separators, and a value across
    /// components or in the port is read too. Lenient, so a link that detection did not judge (or one with a malformed
    /// escape) is still read.
    static func readings(written: [UInt16], url: [UInt16]) -> [[UInt16]] {
        var readings = [written]
        if url != written { readings.append(url) }
        let decoded = Array(PrivacyURLParts.percentDecodedLeniently(url[...]).utf16)
        if decoded != url { readings.append(decoded) }
        return readings
    }

    /// The readings of a link the second pass hid for the known value it holds (`linkHoldingKnownValue`).
    static func readings(ofLinkHolding link: PrivacyDetection) -> [[UInt16]] {
        readings(written: Array(link.original.utf16), url: Array((link.spread ?? link.original).utf16))
    }

    /// The positions, in the search's values, of the known values a link the second pass hid holds in its readings.
    func valuesHeld(byLink link: PrivacyDetection, index: PrivacyOccurrenceIndex) -> [Int] {
        Self.readings(ofLinkHolding: link).flatMap { index.wholeOccurrences(in: $0).map(\.value) }
    }

    /// Throws when the values a call's occurrence search is built from (the context's searched values plus every one
    /// the call read, sent or not: `searched` of them, `bytes` UTF-8 bytes) are past the bound, so the bound limits
    /// that search whatever the texts hold. Links are not counted here: they are not searched, and the transaction
    /// counts the ones the call keeps. The bound itself is the limit, not a multiple of it: the search's cost follows
    /// its searched bytes (debug build, scan-only 512-character passwords filling the bytes exactly, run alone: at the
    /// 384 KiB bound, 768 of them, 4.2 s and 44 MiB more heap in use; at the earlier 512 KiB, 1,024 of them, 6.5 s and
    /// 74 MiB, past the 64 MiB memory budget; at 8 times 512 KiB, 42.3 s and 508 MiB footprint), so a larger search
    /// would miss the hostile-input time budget and the app's memory budget. Only hostile, password-flooded text comes
    /// near the bound.
    func checkWorkingMap(searched: Int, bytes: Int) throws {
        let bound = config.context
        guard searched <= bound.maximumEntries, bytes <= bound.maximumBytes else {
            throw PrivacyFilterError.contextBound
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
    /// written, as read (escapes undone), or as read and percent-decoded (a percent-encoded copy). A reading equal to
    /// the one before it is not searched again, so each unit of the link is searched at most three times.
    private func linkHoldingKnownValue(_ candidate: LinkCandidate, view: PrivacyReadingView, span: Range<Int>, units: [UInt16],
                                       index: PrivacyOccurrenceIndex) -> PrivacyDetection? {
        let readings = Self.readings(written: Array(view.units[candidate.extent]), url: candidate.url)
        guard readings.contains(where: { !index.wholeOccurrences(in: $0).isEmpty }) else { return nil }
        let url = candidate.url
        // No site when the host as written, the mailto address, or the site derived from them holds a known value.
        let parts = candidate.parts
        var site = parts.flatMap { detector.links.site(of: $0) }
        let hosts = [parts?.host?.decoded, parts?.mailtoAddress?.decoded, site].compactMap { $0 }
        if hosts.contains(where: { !index.wholeOccurrences(in: Array($0.utf16)).isEmpty }) { site = nil }
        return PrivacyDetection(kind: config.siteKind, span: span, evidence: span,
                                original: String(decoding: units[span], as: UTF16.self), site: site,
                                spread: String(decoding: url, as: UTF16.self))
    }
}

/// Finds the whole occurrences of a set of values in a text: an occurrence is whole when no ASCII letter or digit
/// touches it on either side, the same boundary cues use. At each start the longest value wins, and occurrences never
/// overlap.
///
/// Why an automaton (Aho-Corasick) and not a plain comparison of every value at every start: a call may search
/// thousands of values (up to the config's bound), and a hostile mail can make them all share a first character. A plain comparison then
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
            guard end == units.count || !PrivacyCues.isASCIIWordCharacter(UInt32(units[end])) else { continue }
            var match = ending[node] >= 0 ? node : endingLink[node]
            while match >= 0 {
                let value = ending[match]
                let start = end - lengths[value]
                // Ends come in rising order, so a later match at the same start is the longer one.
                if start == 0 || !PrivacyCues.isASCIIWordCharacter(UInt32(units[start - 1])) { longest[start] = (end, value) }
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
