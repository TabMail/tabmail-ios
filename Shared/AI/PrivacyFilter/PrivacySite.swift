/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The site a link placeholder shows: the host's last two labels, or its last three when the last two are a
/// configured country second-level form (`co.uk`). A configured rule, not the Public Suffix List, so every app gets
/// the same site. Written in ASCII: an internationalized label in its punycode form (`xn--`), as a browser's URL
/// parser gives it. No site for an IP address, a single label, or a site label holding a character outside the
/// configured set, or a label longer than DNS allows.
enum PrivacySite {

    /// Label separators: the full stop and the ideographic and full-width forms a URL parser treats as one.
    static let separators: Set<Character> = [".", "\u{3002}", "\u{FF0E}", "\u{FF61}"]

    static func site(forHost host: String, config: PrivacyFilterConfig.Site) -> String? {
        var name = host.precomposedStringWithCanonicalMapping.lowercased()
        if name.hasPrefix("[") || name.contains(":") { return nil }  // IPv6, or a host with a port
        if let last = name.last, separators.contains(last) { name.removeLast() }
        let labels = name.split(omittingEmptySubsequences: false, whereSeparator: { separators.contains($0) }).map(String.init)
        guard labels.count >= 2, !labels.contains(where: { $0.isEmpty || $0.unicodeScalars.count > config.maximumLabelLength }) else { return nil }
        guard let top = labels.last, !top.allSatisfy(\.isNumber) else { return nil }  // an IPv4 address
        let ascii = labels.map(asciiLabel)
        guard !ascii.contains(where: { $0.utf8.count > config.maximumLabelLength }) else { return nil }
        let lastTwo = ascii.suffix(2).joined(separator: ".")
        let count = ascii.count >= 3 && config.countrySecondLevel.contains(lastTwo) ? 3 : 2
        let siteLabels = Array(ascii.suffix(count))
        let allowed = Set(config.characters)
        guard siteLabels.allSatisfy({ label in label.allSatisfy { allowed.contains($0) } }) else { return nil }
        return siteLabels.joined(separator: ".")
    }

    /// A label in ASCII form: unchanged when it is ASCII, else `xn--` and its punycode.
    static func asciiLabel(_ label: String) -> String {
        if label.allSatisfy(\.isASCII) { return label }
        return "xn--" + punycode(Array(label.unicodeScalars.map(\.value)))
    }

    /// RFC 3492 punycode encoding of one label's code points. Callers pass at most the configured label length (at
    /// most DNS's 63) in code points, which keeps every step well inside `UInt32`. The numbers in here are the RFC's
    /// own parameters, not tunables.
    static func punycode(_ input: [UInt32]) -> String {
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
