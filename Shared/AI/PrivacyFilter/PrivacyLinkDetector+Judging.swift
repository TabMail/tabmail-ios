/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// What makes a link hidden: it has a private part, which is a credential- or identity-named parameter's value, an
/// email address, an identifier-shaped component or host label, what follows an auth word in the path or a hash route,
/// userinfo, a `mailto:` address's identifier tag, or a parameter value that is itself a link with one of these.
extension PrivacyLinkDetector {
    struct PrivatePart {
        let range: Range<Int>
        let decoded: String?
        /// An email address, or the value of an identity-named parameter: it stays visible in a label.
        let isIdentity: Bool
    }

    /// The components that make the link hidden. Empty for a link that carries nothing personal. A parameter value
    /// that is itself a link is read one level deep only.
    func privateParts(of parts: PrivacyURLParts, url: [UInt16], readsNestedLinks: Bool) -> [PrivatePart] {
        var result: [PrivatePart] = []
        var identityRanges = Set<Range<Int>>()
        func add(_ part: PrivacyURLParts.Part, identity: Bool = false) {
            result.append(PrivatePart(range: part.range, decoded: part.decoded, isIdentity: identity))
            if identity { identityRanges.insert(part.range) }
        }
        let names = parts.parameters.map(\.name)
        let values = parts.parameters.map(\.value).filter { !$0.range.isEmpty }
        // A component whose percent-encoding is malformed cannot be judged, so it is private.
        let all = [parts.userinfo, parts.host, parts.query, parts.fragment, parts.mailtoAddress].compactMap { $0 }
            + parts.pathSegments + parts.routeSegments + names + values
        for part in all where part.decoded == nil { add(part) }
        if let userinfo = parts.userinfo, !userinfo.range.isEmpty { add(userinfo) }
        // Credential- and identity-named parameters.
        for parameter in parts.parameters where !parameter.value.range.isEmpty {
            guard let name = parameter.name.decoded, let isIdentity = nameKind(name) else { continue }
            add(parameter.value, identity: isIdentity)
        }
        // Email addresses and identifiers in every component a value can sit in.
        let judged = names + values + parts.pathSegments + parts.routeSegments + [parts.fragmentPath].compactMap { $0 }
        for part in judged where !identityRanges.contains(part.range) {
            guard let decoded = part.decoded else { continue }
            if isEmailAddress(decoded) {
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
        // A parameter value that is a link: a `mailto:` naming an address carries that address; any other link is
        // private when it has a private part of its own.
        if readsNestedLinks {
            for value in values where !identityRanges.contains(value.range) {
                guard let decoded = value.decoded else { continue }
                let inner = Array(decoded.utf16)
                guard prefixLength(inner, at: 0) != nil,
                      let innerParts = PrivacyURLParts.parse(inner, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else { continue }
                let addresses = innerParts.mailtoAddress?.decoded?.split(separator: Character(link.mailtoAddressSeparator)) ?? []
                if addresses.contains(where: { isEmailAddress(String($0)) }) {
                    add(value, identity: true)
                } else if !privateParts(of: innerParts, url: inner, readsNestedLinks: false).isEmpty {
                    add(value)
                }
            }
        }
        // Everything after the first auth word, when anything follows it: for one in the path, the later segments
        // (hash route segments included) and the query; for one in a hash route, its later segments and its query.
        // A plain anchor does not follow it, and identity values stay identity values.
        let segments = parts.pathSegments + parts.routeSegments
        if let position = segments.firstIndex(where: isAuthSegment) {
            let inPath = position < parts.pathSegments.count
            let followingQuery = inPath ? parts.query : parts.fragment
            var after = Array(segments[(position + 1)...])
            if let followingQuery {
                after += values.filter { followingQuery.range.contains($0.range.lowerBound) }
                if inPath, !identityRanges.contains(where: { followingQuery.range.contains($0.lowerBound) }) { after.append(followingQuery) }
            }
            for part in after where !identityRanges.contains(part.range) { add(part) }
        }
        return result
    }

    /// Whether a parameter name is listed: nil when it is not, else whether its value is an identity. A name matches
    /// as a whole (ASCII case ignored) or, for an entry of two or more characters, as one of its pieces between the
    /// word separators. A name matching a credential entry is a credential even when another piece is an identity.
    func nameKind(_ name: String) -> Bool? {
        let lower = PrivacyURLParts.asciiLowercased(name.utf16)
        let pieces = lower.utf16.split(whereSeparator: wordSeparatorUnits.contains).map { String(decoding: $0, as: UTF16.self) }
        let matches = link.parameterNames.filter { entry in
            entry == lower || (entry.count >= 2 && pieces.contains(entry))
        }
        guard !matches.isEmpty else { return nil }
        return matches.allSatisfy(link.identityParameterNames.contains)
    }

    /// Whether a path or route segment holds an auth word: the word's pieces as a run of whole pieces of the segment
    /// between the word separators, ASCII case ignored (`reset-password`, `sign-in-link`, `login.php`).
    func isAuthSegment(_ segment: PrivacyURLParts.Part) -> Bool {
        guard let decoded = segment.decoded else { return false }
        let pieces = PrivacyURLParts.asciiLowercased(decoded.utf16).utf16.split(whereSeparator: wordSeparatorUnits.contains)
            .map { String(decoding: $0, as: UTF16.self) }
        return authWordPieces.contains { word in
            !word.isEmpty && word.count <= pieces.count
                && (0...(pieces.count - word.count)).contains { start in pieces[start..<(start + word.count)].elementsEqual(word) }
        }
    }

    /// The site a hidden link's placeholder shows: from the percent-decoded host, or for `mailto:` from the first
    /// address's domain. No site when a label of the site is itself an identifier.
    func site(of parts: PrivacyURLParts) -> String? {
        var host: String?
        if let written = parts.host {
            host = written.decoded
        } else if let address = parts.mailtoAddress?.decoded {
            let first = address.split(separator: Character(link.mailtoAddressSeparator), omittingEmptySubsequences: false).first.map(String.init) ?? address
            if let atIndex = first.lastIndex(of: "@") { host = String(first[first.index(after: atIndex)...]) }
        }
        guard let host, let site = PrivacySite.site(forHost: host, config: config.site) else { return nil }
        return site.split(separator: ".").contains(where: { holdsIdentifier(String($0)) }) ? nil : site
    }

    // MARK: - Identifiers and addresses

    /// Whether `text` holds an identifier: a run of identifier characters at least the mixed minimum long with a
    /// piece (between the piece separators) holding both an ASCII letter and digit, or a run of hex characters at
    /// least the hex minimum long holding a digit. A slug of words and numbers (`top-10-tips`) is not one.
    func holdsIdentifier(_ text: String) -> Bool {
        let units = Array(text.utf16)
        var length = 0, hasMixedPiece = false, pieceDigit = false, pieceLetter = false
        for unit in units + [0] {
            if identifierUnits.contains(unit) {
                length += 1
                if pieceSeparatorUnits.contains(unit) {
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

    /// `local@domain`: one `@`, a non-empty local part of the configured characters, and two or more non-empty labels
    /// of the configured domain characters.
    func isEmailAddress(_ text: String) -> Bool {
        let units = Array(text.utf16)
        guard let atIndex = units.firstIndex(of: Self.at), units.lastIndex(of: Self.at) == atIndex, atIndex > 0,
              units[..<atIndex].allSatisfy(emailLocalUnits.contains) else { return false }
        let labels = units[(atIndex + 1)...].split(separator: Self.dot, omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy(emailDomainUnits.contains) }
    }

    static func isASCIIDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }
    static func isASCIILetter(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) }
}
