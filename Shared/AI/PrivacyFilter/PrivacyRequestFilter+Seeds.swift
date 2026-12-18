/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// `prepared` with the values a request seeds (`PrivacyHiddenValue`, stored beside a text the request sends) added
    /// as originals it collected, so the second pass hides each wherever it stands whole, as it hides a value cued in
    /// another text. A value the search reads again joins the scan-only detections; a link, which the search never
    /// reads, is placed as a detection at each whole occurrence in a sent text, as a detected link is. A seed never
    /// fails a request: an entry is dropped, and the request sent as without it, when its kind is not one of the
    /// config's kinds or is the literal kind, its value is empty, holds a line break, is shorter than its kind's
    /// configured minimum, or is a value its kind never hides (a year as a code), when it stands whole in no sent text,
    /// or when it already stands bare in `sentBefore` (what the chain sent in earlier rounds, read as the frozen-prefix
    /// check reads it: hiding it now would only fail the round).
    func seeding(_ prepared: Prepared, with values: [PrivacyHiddenValue], sentBefore: [String]) -> Prepared {
        guard !values.isEmpty, !prepared.sent.isEmpty else { return prepared }
        var collected: [PrivacyDetection] = []
        var placed: [PrivacyDetection] = []
        for entry in PrivacyHiddenValue.list(values) where accepts(entry) {
            if let detection = seedDetection(entry) {
                if searchedAgain(Array((detection.spread ?? "").utf16)) { collected.append(detection) } else { placed.append(detection) }
            }
        }
        collected = standingWhole(collected, in: prepared.views)
        placed = placed.filter { link in prepared.sent.contains { !Self.wholeOccurrences(of: link.original, in: $0).isEmpty } }
        if !sentBefore.isEmpty {
            collected = notBare(collected, in: sentBefore)
            let before = sentBefore.map { PrivacyTextDeletion.delete(from: $0, config: config.deletion) }
            placed = placed.filter { link in before.allSatisfy { Self.wholeOccurrences(of: link.original, in: $0).isEmpty } }
        }
        guard !collected.isEmpty || !placed.isEmpty else { return prepared }

        var detections = prepared.detections
        for position in prepared.sent.indices where !placed.isEmpty {
            let sent = prepared.sent[position]
            let units = Array(sent.utf16)
            for link in placed {
                for span in Self.wholeOccurrences(of: link.original, in: sent) {
                    detections[position].append(PrivacyDetection(
                        kind: link.kind, span: span, evidence: span, original: String(decoding: units[span], as: UTF16.self),
                        site: link.site, spread: link.spread))
                }
            }
            detections[position].sort { $0.span.lowerBound < $1.span.lowerBound }
        }
        return Prepared(texts: prepared.texts, sent: prepared.sent, views: prepared.views, detections: detections,
                        extents: prepared.extents, placeholders: prepared.placeholders, scanned: prepared.scanned + collected)
    }

    /// Whether an entry passes the checks that read the entry alone.
    private func accepts(_ entry: PrivacyHiddenValue) -> Bool {
        let units = Array(entry.value.utf16)
        guard config.kinds.contains(where: { $0.utf16.elementsEqual(entry.kind.utf16) }),
              !entry.kind.utf16.elementsEqual(config.literalKind.utf16), !units.isEmpty else { return false }
        let lineBreaks = Set(config.detection.lineBreaks.utf16)
        if units.contains(where: lineBreaks.contains) { return false }
        if let minimum = seedMinimum(of: entry.kind), units.count < minimum { return false }
        if entry.kind == config.detection.code.kind, detector.codes.holdsYear(0..<units.count, in: units) { return false }
        return true
    }

    /// The shortest value of `kind` its detectors hide, where every detector of that kind has a minimum length: a code
    /// (digits or letters and digits), a recovery code, a password after a label, a card. A shorter seed would hide
    /// ordinary words and numbers.
    func seedMinimum(of kind: String) -> Int? {
        let detection = config.detection
        let minimums: [(kind: String, minimum: Int)] = [
            (detection.code.kind, min(detection.code.digitsMinimum, detection.code.mixedMinimum)),
            (detection.recovery.kind, detection.recovery.minimum),
            (detection.password.kind, detection.password.minimumLength),
            (detection.card.kind, detection.card.digitsMinimum),
        ]
        return minimums.filter { $0.kind == kind }.map(\.minimum).min()
    }

    /// A seed as an original the first pass collects: its value read as detection reads it, and for a link its link as
    /// read and, for the link kind, the site derived from it as a kept link's is. Nil when the value reads as nothing.
    private func seedDetection(_ entry: PrivacyHiddenValue) -> PrivacyDetection? {
        let units = Array(entry.value.utf16)
        let whole = 0..<units.count
        if !searchedAgain(units) {
            let url = detector.links.decoded(units, whole, backslashEscapes: true).units
            let parts = PrivacyURLParts.parse(url, webSchemes: config.detection.link.schemes,
                                              mailtoScheme: config.detection.link.mailtoScheme)
            let site = entry.kind == config.siteKind ? parts.flatMap { detector.links.site(of: $0) } : nil
            return PrivacyDetection(kind: entry.kind, span: whole, evidence: whole, original: entry.value, site: site,
                                    spread: String(decoding: url, as: UTF16.self))
        }
        let read = PrivacyReadingView(sentText: entry.value, readThrough: config.detection.readThroughRanges).units
        guard !read.isEmpty else { return nil }
        return PrivacyDetection(kind: entry.kind, span: whole, evidence: whole, original: entry.value, site: nil,
                                spread: String(decoding: read, as: UTF16.self))
    }

    /// The seeds whose value as read stands whole in a sent text, as the second pass searches for it (its JSON string
    /// form included).
    private func standingWhole(_ seeds: [PrivacyDetection], in views: [PrivacyReadingView]) -> [PrivacyDetection] {
        guard !seeds.isEmpty else { return [] }
        let (index, owners) = Self.seedIndex(seeds)
        var found = Set<Int>()
        for view in views {
            for occurrence in index.wholeOccurrences(in: view.units) { found.insert(owners[occurrence.value]) }
        }
        return seeds.indices.filter(found.contains).map { seeds[$0] }
    }

    /// The seeds that stand bare nowhere in `sentBefore`, each earlier text read as the frozen-prefix check reads it.
    /// The search reports the longest value at each start, so a seed inside a longer bare one is found only once that
    /// one is dropped: the search runs again until it drops nothing, and every seed kept stands bare nowhere.
    private func notBare(_ seeds: [PrivacyDetection], in sentBefore: [String]) -> [PrivacyDetection] {
        var kept = seeds
        while !kept.isEmpty {
            let (index, owners) = Self.seedIndex(kept)
            var bare = Set<Int>()
            for found in knownValuesFound(in: sentBefore, index: index).joined() {
                switch found {
                case .link(let link):
                    for value in valuesHeld(byLink: link, index: index) { bare.insert(owners[value]) }
                case .occurrence(_, let value):
                    bare.insert(owners[value])
                }
            }
            guard !bare.isEmpty else { break }
            kept = kept.indices.filter { !bare.contains($0) }.map { kept[$0] }
        }
        return kept
    }

    /// An occurrence search over the seeds' values as read and their JSON string forms, and for each searched value
    /// the seed it belongs to.
    private static func seedIndex(_ seeds: [PrivacyDetection]) -> (PrivacyOccurrenceIndex, [Int]) {
        var values: [[UInt16]] = []
        var owners: [Int] = []
        for (number, seed) in seeds.enumerated() {
            let value = Array((seed.spread ?? "").utf16)
            for form in [value] + [jsonForm(of: value)].compactMap({ $0 }) {
                values.append(form)
                owners.append(number)
            }
        }
        return (PrivacyOccurrenceIndex(values), owners)
    }

    /// The UTF-16 ranges of each whole occurrence of `value` in `text`, as the occurrence search finds them.
    static func wholeOccurrences(of value: String, in text: String) -> [Range<Int>] {
        PrivacyOccurrenceIndex([Array(value.utf16)]).wholeOccurrences(in: Array(text.utf16)).map(\.range)
    }
}
