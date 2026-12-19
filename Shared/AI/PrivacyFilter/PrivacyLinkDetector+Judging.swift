/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// What makes a link hidden: it has a private part, which is a credential- or identity-named parameter's value, an
/// email address, an identifier-shaped component or host label, what follows an auth word in the path or a hash route,
/// userinfo, a `mailto:` address's identifier tag, or a parameter value that is itself a link with one of these.
extension PrivacyLinkDetector {
    /// Whether the link has a private part. A parameter value that is itself a link is read one level deep only.
    func hasPrivatePart(_ parts: PrivacyURLParts, readsNestedLinks: Bool) -> Bool {
        let names = parts.parameters.map(\.name)
        let values = parts.parameters.map(\.value).filter { !$0.range.isEmpty }
        // A component whose percent-encoding is malformed cannot be judged, so it is private.
        let all = [parts.userinfo, parts.host, parts.query, parts.fragment, parts.routeQuery, parts.mailtoAddress].compactMap { $0 }
            + parts.pathSegments + parts.routeSegments + names + values
        if all.contains(where: { $0.decoded == nil }) { return true }
        if let userinfo = parts.userinfo, !userinfo.range.isEmpty { return true }
        // A listed parameter name with a value.
        if parts.parameters.contains(where: { !$0.value.range.isEmpty && $0.name.decoded.map(isListedName) == true }) { return true }
        // An email address or an identifier in a component a value can sit in, or in a host label.
        let judged = names + values + parts.pathSegments + parts.routeSegments + [parts.fragmentPath].compactMap { $0 }
        if judged.contains(where: { $0.decoded.map { emailAddress(in: $0) != nil || holdsIdentifier($0) } == true }) { return true }
        if let host = parts.host, host.decoded?.split(separator: ".").contains(where: { holdsIdentifier(String($0)) }) == true { return true }
        // A `mailto:` address's `+` tag, read on the decoded address.
        if let decoded = parts.mailtoAddress?.decoded, hasIdentifierTag(decoded) { return true }
        // A parameter value that is a link, or a relative link starting with `/`: a `mailto:` naming an address
        // carries that address; any other link counts when it has a private part of its own.
        if readsNestedLinks {
            for value in values {
                guard let decoded = value.decoded else { continue }
                // A relative link (`/verify?code=...`) is read with the first scheme and an empty host in front.
                var inner = Array(decoded.utf16)
                if inner.first == Self.slash { inner = prefixes[0] + inner }
                guard prefixLength(inner, at: 0) != nil,
                      let innerParts = PrivacyURLParts.parse(inner, webSchemes: link.schemes, mailtoScheme: link.mailtoScheme) else { continue }
                let addresses = innerParts.mailtoAddress?.decoded?.split(separator: Character(link.mailtoAddressSeparator)) ?? []
                if addresses.contains(where: { emailAddress(in: String($0)) != nil }) { return true }
                if hasPrivatePart(innerParts, readsNestedLinks: false) { return true }
            }
        }
        // Anything after the first auth word: for one in the path, a later segment (hash route segments included), the
        // query, any parameter or a hash route's query; for one in a hash route, a later route segment or the route's
        // query. A plain anchor does not follow it.
        let segments = parts.pathSegments + parts.routeSegments
        if let position = segments.firstIndex(where: isAuthSegment) {
            if position + 1 < segments.count { return true }
            if position < parts.pathSegments.count {
                return parts.query != nil || !values.isEmpty || parts.routeQuery != nil
            }
            return parts.routeQuery != nil
        }
        return false
    }

    /// Whether a parameter name is listed: as a whole (ASCII case ignored) or, for an entry of two or more characters,
    /// as one of its `wordPieces`.
    func isListedName(_ name: String) -> Bool {
        let lower = PrivacyURLParts.asciiLowercased(name.utf16)
        let pieces = wordPieces(name)
        return link.parameterNames.contains { entry in entry == lower || (entry.count >= 2 && pieces.contains(entry)) }
    }

    /// The non-empty pieces of a name or segment, ASCII lower-cased: split at the word separators and where an ASCII
    /// lower-case letter or digit is followed by an ASCII upper-case one (`verificationCode`, `resetPassword`).
    func wordPieces(_ text: String) -> [String] {
        var pieces: [[UInt16]] = [[]]
        var previous: UInt16?
        for unit in text.utf16 {
            if wordSeparatorUnits.contains(unit) {
                pieces.append([])
            } else {
                if let previous, Self.isASCIIUpper(unit), Self.isASCIIDigit(previous) || (Self.isASCIILetter(previous) && !Self.isASCIIUpper(previous)) {
                    pieces.append([])
                }
                pieces[pieces.count - 1].append(unit)
            }
            previous = wordSeparatorUnits.contains(unit) ? nil : unit
        }
        return pieces.filter { !$0.isEmpty }.map { PrivacyURLParts.asciiLowercased($0) }
    }

    /// Whether a path or route segment holds an auth word: the word's pieces as a run of whole pieces of the segment
    /// between the word separators, ASCII case ignored (`reset-password`, `sign-in-link`, `login.php`).
    func isAuthSegment(_ segment: PrivacyURLParts.Part) -> Bool {
        guard let decoded = segment.decoded else { return false }
        let pieces = wordPieces(decoded)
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
    /// piece (between the piece separators) holding both an ASCII letter and digit, a run of hex characters at
    /// least the hex minimum long holding a digit, or a run the random-value rule hides (`cus_NffrFeUfNVHib`). A slug
    /// of words and numbers (`top-10-tips`) is not one. Every caller (a link part, a host label, the site, the mailto
    /// `+` tag, a label word's spread) takes all three tests, so the third only ever hides more.
    func holdsIdentifier(_ text: String) -> Bool {
        if randoms.holdsRandomValue(text) { return true }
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

    /// The first email address held in `text`, with or without text glued around it (`jane@example.com。`,
    /// `jane@example.comから`): around an `@`, the longest run of the configured local characters before it and of
    /// domain characters and dots after it (less its final dots), when that is a non-empty local part and two or more
    /// non-empty labels.
    func emailAddress(in text: String) -> String? {
        let units = Array(text.utf16)
        for atIndex in units.indices where units[atIndex] == Self.at {
            var start = atIndex
            while start > 0, emailLocalUnits.contains(units[start - 1]) { start -= 1 }
            var end = atIndex + 1
            while end < units.count, emailDomainUnits.contains(units[end]) || units[end] == Self.dot { end += 1 }
            while end > atIndex + 1, units[end - 1] == Self.dot { end -= 1 }
            let labels = units[(atIndex + 1)..<end].split(separator: Self.dot, omittingEmptySubsequences: false)
            if start < atIndex, labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) {
                return String(decoding: units[start..<end], as: UTF16.self)
            }
        }
        return nil
    }

    /// Whether an address's `+` tag (between its first `+` and its last `@`) holds an identifier.
    func hasIdentifierTag(_ address: String) -> Bool {
        guard let atIndex = address.lastIndex(of: "@"), let plusIndex = address[..<atIndex].firstIndex(of: "+") else { return false }
        return holdsIdentifier(String(address[address.index(after: plusIndex)..<atIndex]))
    }

    static func isASCIIDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }
    static func isASCIIUpper(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) }
    static func isASCIILetter(_ unit: UInt16) -> Bool { (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) }
}
