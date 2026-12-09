/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The site a link placeholder shows: the host's last two labels, or its last three when the last two are a
/// configured country second-level form (`co.uk`). A configured rule, not the Public Suffix List, so every app gets
/// the same site. Written in ASCII: an internationalized label NFC-normalized, lower-cased and encoded with RFC 3492
/// punycode (`xn--`), with no UTS #46 mapping, so a host a browser maps (full-width letters, ignorables) can get an
/// `xn--` site where the browser shows ASCII; it never names another site. An IPv4 address written as four decimal
/// numbers (each 0-255, no leading zero) is its own site. No site for any other host whose last label is a number (one number, hex, octal, fewer parts: never normalized,
/// so every app agrees), an IPv6 address, a single label, a site label holding a character outside the configured
/// set, or a label longer than DNS allows.
enum PrivacySite {

    /// Label separators: the full stop and the ideographic and full-width forms a URL parser treats as one.
    static let separators: Set<Unicode.Scalar> = [".", "\u{3002}", "\u{FF0E}", "\u{FF61}"]

    static func site(forHost host: String, config: PrivacyFilterConfig.Site) -> String? {
        // Lower-cased per scalar (Swift's mapping, no final-sigma rule), then split on code points, not Characters:
        // a separator followed by a combining mark still separates, as in every other app.
        var name = Array(host.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars)
        if name.first == "[" || name.contains(":") { return nil }  // IPv6, or a host with a port
        if let last = name.last, separators.contains(last) { name.removeLast() }
        let labels = name.split(omittingEmptySubsequences: false, whereSeparator: { separators.contains($0) })
            .map { String(String.UnicodeScalarView($0)) }
        guard labels.count >= 2, !labels.contains(where: { $0.isEmpty || $0.unicodeScalars.count > config.maximumLabelLength }) else { return nil }
        if let top = labels.last, isNumeric(top) { return ipv4Site(labels) }
        let ascii = labels.map(asciiLabel)
        guard !ascii.contains(where: { $0.utf8.count > config.maximumLabelLength }) else { return nil }
        let lastTwo = ascii.suffix(2).joined(separator: ".")
        let count = ascii.count >= 3 && config.countrySecondLevel.contains(lastTwo) ? 3 : 2
        let siteLabels = Array(ascii.suffix(count))
        let allowed = Set(config.characters)
        guard siteLabels.allSatisfy({ label in label.allSatisfy { allowed.contains($0) } }) else { return nil }
        return siteLabels.joined(separator: ".")
    }

    /// Whether a label is a number as a URL parser reads an address's last label: digits, or `0x` and hex digits.
    private static func isNumeric(_ label: String) -> Bool {
        if !label.isEmpty, label.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) { return true }
        return label.hasPrefix("0x") && label.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// The site of a numeric host: the address itself when it is four decimal numbers, each 0-255 with no leading
    /// zero, as written; otherwise none. The numbers are IPv4's own format, not tunables.
    private static func ipv4Site(_ labels: [String]) -> String? {
        let octets = labels.allSatisfy { label in
            label.count <= 3 && label.allSatisfy { $0.isASCII && $0.isNumber }
                && (label == "0" || label.first != "0") && (Int(label) ?? 256) <= 255
        }
        return labels.count == 4 && octets ? labels.joined(separator: ".") : nil
    }

    /// A label in ASCII form: unchanged when it is ASCII, else `xn--` and its punycode. Private: `site(forHost:config:)`
    /// bounds a label's length first, which is what keeps `punycode` inside `UInt32`.
    private static func asciiLabel(_ label: String) -> String {
        if label.allSatisfy(\.isASCII) { return label }
        return "xn--" + punycode(Array(label.unicodeScalars.map(\.value)))
    }

    /// RFC 3492 punycode encoding of one label's code points. Callers pass at most the configured label length (at
    /// most DNS's 63) in code points, which keeps every step well inside `UInt32`. The numbers in here are the RFC's
    /// own parameters, not tunables.
    private static func punycode(_ input: [UInt32]) -> String {
        let base: UInt32 = 36, tMin: UInt32 = 1, tMax: UInt32 = 26
        var output = String(String.UnicodeScalarView(input.filter { $0 < 0x80 }.compactMap(Unicode.Scalar.init)))
        let basicCount = UInt32(output.unicodeScalars.count)
        var handled = basicCount
        if basicCount > 0 { output.append("-") }
        var n: UInt32 = 0x80
        var delta: UInt32 = 0
        var bias: UInt32 = 72
        while handled < UInt32(input.count) {
            let m = input.filter { $0 >= n }.min() ?? n
            delta += (m - n) * (handled + 1)
            n = m
            for c in input {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, points: handled + 1, first: handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            n += 1
        }
        return output
    }

    private static func digit(_ value: UInt32) -> Character {
        Character(Unicode.Scalar(value < 26 ? value + 97 : value - 26 + 48)!)
    }

    private static func adapt(_ delta: UInt32, points: UInt32, first: Bool) -> UInt32 {
        let base: UInt32 = 36, tMin: UInt32 = 1, tMax: UInt32 = 26, skew: UInt32 = 38, damp: UInt32 = 700
        var delta = first ? delta / damp : delta / 2
        delta += delta / points
        var k: UInt32 = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            k += base
        }
        return k + (base - tMin + 1) * delta / (delta + skew)
    }
}
