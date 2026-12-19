/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Finds the values a sent text carries that are hidden from the AI: links that carry personal data (with the label
/// words hidden with them), one-time codes, recovery codes, passwords and other credentials (after a label or by their
/// shape), full card numbers, and random-looking ids and keys. Links come first and own their text:
/// nothing inside a link, hidden or kept, is another kind's. Among the other kinds the longest span wins, and on equal
/// spans the config's kind order. No detection starts inside text shaped like a placeholder.
struct PrivacyDetector {
    /// One detection before it is mapped to the sent text, in view offsets.
    struct Finding {
        let kind: String
        let span: Range<Int>
        let evidence: Range<Int>
        let site: String?
        let spreads: Bool
    }

    let config: PrivacyFilterConfig
    let patterns: PrivacyPlaceholderPatterns
    let links: PrivacyLinkDetector
    let codes: PrivacyCodeDetector
    let passwords: PrivacyPasswordDetector
    let cards: PrivacyCardDetector
    let credentials: PrivacyCredentialDetector
    let randoms: PrivacyRandomDetector
    let codeCues: PrivacyCues
    let nonCues: PrivacyCues

    static let space = UInt16(UInt8(ascii: " ")), closeBracket = UInt16(UInt8(ascii: "]"))

    init(config: PrivacyFilterConfig) throws {
        self.config = config
        patterns = try PrivacyPlaceholderPatterns(config: config)
        links = PrivacyLinkDetector(config: config)
        codes = PrivacyCodeDetector(config: config)
        passwords = PrivacyPasswordDetector(config: config)
        cards = PrivacyCardDetector(config: config)
        credentials = PrivacyCredentialDetector(config: config)
        randoms = PrivacyRandomDetector(config: config)
        codeCues = PrivacyCues(config.detection.code.cues)
        nonCues = PrivacyCues(config.detection.code.nonCues)
    }

    /// `cues` less each one inside a non-cue phrase (`postal code`).
    func withoutNonCues(_ cues: [Range<Int>], in text: PrivacyScalarText, count: Int) -> [Range<Int>] {
        // reach[i]: the furthest end of a non-cue starting at or before i.
        var reach = [Int](repeating: -1, count: count + 1)
        for phrase in nonCues.matches(in: text) { reach[phrase.range.lowerBound] = max(reach[phrase.range.lowerBound], phrase.range.upperBound) }
        for index in stride(from: 1, through: count, by: 1) { reach[index] = max(reach[index], reach[index - 1]) }
        return cues.filter { reach[$0.lowerBound] < $0.upperBound }
    }

    /// The detections of `sentText` (a text already through `PrivacyTextDeletion`), with spans in `sentText`, left to
    /// right. No two overlap.
    func detect(inSentText sentText: String) -> [PrivacyDetection] {
        detect(in: PrivacyReadingView(sentText: sentText, readThrough: config.detection.readThroughRanges), sentText: sentText).detections
    }

    /// The same on the reading view of `sentText`, with what detection read on the way, in view units: the extent of
    /// every link found (kept links included) and the placeholder-shaped ranges.
    func detect(in view: PrivacyReadingView, sentText: String)
        -> (detections: [PrivacyDetection], linkExtents: [Range<Int>], placeholders: [Range<Int>]) {
        let units = view.units
        let placeholders = placeholderRanges(view)
        let found = links.find(in: view)
        let linkFindings = clippedAtPlaceholders(found.links.map {
            Finding(kind: config.siteKind, span: $0.span, evidence: $0.evidence, site: $0.site, spreads: $0.spreads)
        }, placeholders: placeholders, count: units.count)

        // Text no other kind may take: every link, the app's structures, and placeholder-shaped text.
        var blocked = [Bool](repeating: false, count: units.count)
        for range in found.extents + linkFindings.map(\.span) + placeholders + codes.structureRanges(in: units, isEnd: links.isEnd) {
            for index in range { blocked[index] = true }
        }
        let text = PrivacyScalarText(units: units)
        let cues = withoutNonCues(codeCues.matches(in: text).map(\.range), in: text, count: units.count)
        let candidates = codes.find(in: units, cues: cues, blocked: blocked).map {
            Finding(kind: config.detection.code.kind, span: $0.span, evidence: $0.evidence, site: nil, spreads: true)
        } + passwords.find(in: units, text: text, codeCues: cues, blocked: blocked).map {
            Finding(kind: config.detection.password.kind, span: $0.span, evidence: $0.evidence, site: nil, spreads: true)
        } + cards.find(in: units, blocked: blocked).map {
            Finding(kind: config.detection.card.kind, span: $0, evidence: $0, site: nil, spreads: true)
        } + credentials.credentials(in: units, blocked: blocked).map {
            Finding(kind: config.detection.credential.kind, span: $0.span, evidence: $0.evidence, site: nil, spreads: true)
        } + credentials.recoveryCodes(in: units, text: text, blocked: blocked).map {
            Finding(kind: config.detection.recovery.kind, span: $0.span, evidence: $0.evidence, site: nil, spreads: true)
        } + randoms.find(in: units, blocked: blocked).map {
            Finding(kind: config.detection.random.kind, span: $0, evidence: $0, site: nil, spreads: true)
        }

        let sentUnits = Array(sentText.utf16)
        let detections = (linkFindings + resolved(candidates, count: units.count)).sorted { $0.span.lowerBound < $1.span.lowerBound }.map { finding in
            let span = view.sentRange(finding.span)
            // A link's value is read with its writer's escapes undone; any other value as written (a password may
            // hold a backslash).
            let value = finding.kind == config.siteKind
                ? links.decoded(units, finding.span, backslashEscapes: true).units : Array(units[finding.span])
            return PrivacyDetection(kind: finding.kind, span: span, evidence: view.sentRange(finding.evidence),
                                    original: String(decoding: sentUnits[span], as: UTF16.self), site: finding.site,
                                    spread: finding.spreads ? String(decoding: value, as: UTF16.self) : nil)
        }
        return (detections, found.extents, placeholders)
    }

    /// The candidates left when overlaps are resolved: longest first, then by the config's kind order, then the
    /// earlier; a candidate overlapping one already kept is dropped. Two equal findings are one.
    private func resolved(_ candidates: [Finding], count: Int) -> [Finding] {
        let order = config.detection.overlapOrder
        let ranked = candidates.sorted { left, right in
            if left.span.count != right.span.count { return left.span.count > right.span.count }
            let leftRank = order.firstIndex(of: left.kind) ?? order.count, rightRank = order.firstIndex(of: right.kind) ?? order.count
            if leftRank != rightRank { return leftRank < rightRank }
            if left.span.lowerBound != right.span.lowerBound { return left.span.lowerBound < right.span.lowerBound }
            // The widest evidence for one span (a value found from two labels).
            return left.evidence.count > right.evidence.count
        }
        var taken = [Bool](repeating: false, count: count)
        var kept: [Finding] = []
        for candidate in ranked where !taken[candidate.span].contains(true) {
            for index in candidate.span { taken[index] = true }
            kept.append(candidate)
        }
        return kept
    }

    /// The links without any that start inside text shaped like a placeholder; one that ends inside it ends where it
    /// starts, and one holding it whole is kept.
    private func clippedAtPlaceholders(_ findings: [Finding], placeholders: [Range<Int>], count: Int) -> [Finding] {
        // placeholderStart[i]: where the placeholder-shaped text holding offset i strictly inside it starts.
        var placeholderStart = [Int?](repeating: nil, count: count + 1)
        for range in placeholders where range.count > 1 {
            for index in (range.lowerBound + 1)..<range.upperBound { placeholderStart[index] = range.lowerBound }
        }
        return findings.compactMap { finding -> Finding? in
            guard placeholderStart[finding.span.lowerBound] == nil else { return nil }
            guard let start = placeholderStart[finding.span.upperBound] else { return finding }
            let span = finding.span.lowerBound..<max(finding.span.lowerBound, start)
            return Finding(kind: finding.kind, span: span,
                           evidence: finding.evidence.lowerBound..<max(span.upperBound, min(finding.evidence.upperBound, start)),
                           site: finding.site, spreads: finding.spreads)
        }.filter { !$0.span.isEmpty }
    }

    /// The view ranges of text shaped like a placeholder (`[KIND_tag]`, `[LINK_tag site]`), issued or not, in any
    /// spelling the placeholder grammar accepts once the answer normalizer has read it (`PrivacyLiteralProjection`):
    /// each range is the text as written.
    private func placeholderRanges(_ view: PrivacyReadingView) -> [Range<Int>] {
        let projection = PrivacyLiteralProjection(view.units)
        let units = projection.units
        let text = String(decoding: units, as: UTF16.self)
        let matches = patterns.tagShaped.matches(in: text, range: NSRange(location: 0, length: units.count))
        return matches.map { match in
            var end = match.range.location + match.range.length
            if units[end - 1] == Self.space {
                var cursor = end
                while cursor < units.count, patterns.hostCharacters.contains(units[cursor]) { cursor += 1 }
                if cursor < units.count, units[cursor] == Self.closeBracket { end = cursor + 1 }
            }
            return projection.sourceRange(match.range.location..<end)
        }
    }
}
