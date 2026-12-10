/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A link split into the components the filter judges, by plain string rules every app can write the same way
/// (never a platform URL parser, whose leniency differs between apps). Ranges are UTF-16 offsets in the link as
/// given; each component also carries its percent-decoded text.
struct PrivacyURLParts {
    struct Part: Equatable {
        let range: Range<Int>
        /// The percent-decoded text, or nil when the percent-encoding is malformed (a lone `%`, a non-hex digit,
        /// or bytes that are not UTF-8).
        let decoded: String?
    }

    struct Parameter: Equatable {
        let name: Part
        let value: Part
    }

    /// Up to the last `@` of the authority, when there is one.
    let userinfo: Part?
    /// The host as written, brackets of an IPv6 address included.
    let host: Part?
    let pathSegments: [Part]
    /// Everything after `?` up to `#`.
    let query: Part?
    /// The query's parameters, then the fragment's: those after the fragment's first `?` when that part holds `=`,
    /// and, for a fragment that is not a hash route, the whole fragment's when it holds `=` (before a `?` included).
    let parameters: [Parameter]
    /// Everything after `#`.
    let fragment: Part?
    /// The fragment less its parameters: before its first `?` (a hash route's path), or the whole fragment when it is
    /// not read as parameters. Nil when nothing is left.
    let fragmentPath: Part?
    /// A hash route's segments: the fragment up to its first `?` split at `/`, when it starts with `/`
    /// (`#/invite/a1b2`).
    let routeSegments: [Part]
    /// A hash route's query: what follows its first `?`, when anything does.
    let routeQuery: Part?
    /// A `mailto:` link's address part, up to `?` or `#`.
    let mailtoAddress: Part?

    private static let colon = UInt16(UInt8(ascii: ":")), slash = UInt16(UInt8(ascii: "/"))
    private static let question = UInt16(UInt8(ascii: "?")), hash = UInt16(UInt8(ascii: "#"))
    private static let at = UInt16(UInt8(ascii: "@")), amp = UInt16(UInt8(ascii: "&")), equals = UInt16(UInt8(ascii: "="))
    private static let openBracket = UInt16(UInt8(ascii: "[")), closeBracket = UInt16(UInt8(ascii: "]"))

    /// Splits `url` when its scheme is one of `webSchemes` (followed by `//`) or `mailtoScheme`; nil otherwise.
    static func parse(_ url: [UInt16], webSchemes: [String], mailtoScheme: String) -> PrivacyURLParts? {
        guard let colonIndex = url.firstIndex(of: colon) else { return nil }
        let scheme = asciiLowercased(url[0..<colonIndex])
        if scheme == mailtoScheme {
            let start = colonIndex + 1
            let end = url[start...].firstIndex(where: { $0 == question || $0 == hash }) ?? url.count
            let headers = queryAndFragment(url, from: end)
            return PrivacyURLParts(userinfo: nil, host: nil, pathSegments: [], query: headers.query,
                                   parameters: headers.parameters, fragment: headers.fragment,
                                   fragmentPath: headers.fragmentPath, routeSegments: headers.routeSegments,
                                   routeQuery: headers.routeQuery, mailtoAddress: part(url, start..<end))
        }
        guard webSchemes.contains(scheme), colonIndex + 2 < url.count, url[colonIndex + 1] == slash, url[colonIndex + 2] == slash else {
            return nil
        }
        let authorityStart = colonIndex + 3
        let authorityEnd = url[authorityStart...].firstIndex(where: { $0 == slash || $0 == question || $0 == hash }) ?? url.count
        var userinfo: Part?
        var hostStart = authorityStart
        if let lastAt = url[authorityStart..<authorityEnd].lastIndex(of: at) {
            userinfo = part(url, authorityStart..<lastAt)
            hostStart = lastAt + 1
        }
        var hostEnd = authorityEnd
        if hostStart < authorityEnd, url[hostStart] == openBracket {
            if let close = url[hostStart..<authorityEnd].firstIndex(of: closeBracket) { hostEnd = close + 1 }
        } else if let portColon = url[hostStart..<authorityEnd].firstIndex(of: colon) {
            hostEnd = portColon
        }
        let pathEnd = url[authorityEnd...].firstIndex(where: { $0 == question || $0 == hash }) ?? url.count
        let segments = segments(url, authorityEnd..<pathEnd)
        let rest = queryAndFragment(url, from: pathEnd)
        return PrivacyURLParts(userinfo: userinfo, host: hostStart < hostEnd ? part(url, hostStart..<hostEnd) : nil,
                               pathSegments: segments, query: rest.query, parameters: rest.parameters,
                               fragment: rest.fragment, fragmentPath: rest.fragmentPath, routeSegments: rest.routeSegments,
                               routeQuery: rest.routeQuery, mailtoAddress: nil)
    }

    /// The non-empty pieces of `range` between `/`.
    private static func segments(_ url: [UInt16], _ range: Range<Int>) -> [Part] {
        var segments: [Part] = []
        var segmentStart = range.lowerBound
        for index in range.lowerBound...range.upperBound where index == range.upperBound || url[index] == slash {
            if index > segmentStart { segments.append(part(url, segmentStart..<index)) }
            segmentStart = index + 1
        }
        return segments
    }

    /// The query (after `?`, up to `#`) and the fragment (after `#`) of `url` from `start`, where `start` is the
    /// index of the `?` or `#` (or the end).
    private static func queryAndFragment(_ url: [UInt16], from start: Int)
        -> (query: Part?, parameters: [Parameter], fragment: Part?, fragmentPath: Part?, routeSegments: [Part], routeQuery: Part?) {
        var query: Part?
        var parameters: [Parameter] = []
        var fragment: Part?
        var fragmentPath: Part?
        var routeSegments: [Part] = []
        var routeQuery: Part?
        var fragmentStart: Int?
        if start < url.count, url[start] == question {
            let queryEnd = url[(start + 1)...].firstIndex(of: hash) ?? url.count
            if queryEnd > start + 1 {
                query = part(url, (start + 1)..<queryEnd)
                parameters += splitParameters(url, (start + 1)..<queryEnd)
            }
            if queryEnd < url.count { fragmentStart = queryEnd + 1 }
        } else if start < url.count, url[start] == hash {
            fragmentStart = start + 1
        }
        if let fragmentStart, fragmentStart < url.count {
            fragment = part(url, fragmentStart..<url.count)
            let routeQuestion = url[fragmentStart...].firstIndex(of: question)
            let parametersStart = routeQuestion.map { $0 + 1 } ?? fragmentStart
            let readsParameters = parametersStart < url.count && url[parametersStart...].contains(equals)
            if readsParameters { parameters += splitParameters(url, parametersStart..<url.count) }
            // A fragment that is not a route is also read whole, so parameters before a later `?` count.
            if url[fragmentStart] != slash, let routeQuestion, url[fragmentStart..<routeQuestion].contains(equals) {
                parameters += splitParameters(url, fragmentStart..<url.count)
            }
            let pathEnd = readsParameters ? (routeQuestion ?? fragmentStart) : url.count
            if pathEnd > fragmentStart { fragmentPath = part(url, fragmentStart..<pathEnd) }
            if url[fragmentStart] == slash {
                routeSegments = segments(url, fragmentStart..<(routeQuestion ?? url.count))
                if let routeQuestion, routeQuestion + 1 < url.count { routeQuery = part(url, (routeQuestion + 1)..<url.count) }
            }
        }
        return (query, parameters, fragment, fragmentPath, routeSegments, routeQuery)
    }

    private static func splitParameters(_ url: [UInt16], _ range: Range<Int>) -> [Parameter] {
        var parameters: [Parameter] = []
        var pairStart = range.lowerBound
        for index in range.lowerBound...range.upperBound where index == range.upperBound || url[index] == amp {
            if index > pairStart {
                let equalsIndex = url[pairStart..<index].firstIndex(of: equals) ?? index
                let valueStart = min(equalsIndex + 1, index)
                parameters.append(Parameter(name: part(url, pairStart..<equalsIndex), value: part(url, valueStart..<index)))
            }
            pairStart = index + 1
        }
        return parameters
    }

    private static func part(_ url: [UInt16], _ range: Range<Int>) -> Part {
        Part(range: range, decoded: percentDecoded(url[range]))
    }

    /// `units` with each `%XX` read as a byte and the bytes read as UTF-8; nil when an escape is malformed or the
    /// bytes are not UTF-8.
    static func percentDecoded(_ units: ArraySlice<UInt16>) -> String? {
        let read = percentBytes(units)
        return read.malformed ? nil : String(bytes: read.bytes, encoding: .utf8)
    }

    /// `units` percent-decoded whatever they hold: a `%` not followed by two hex digits stays as written, and bytes
    /// that are not UTF-8 read as U+FFFD.
    static func percentDecodedLeniently(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: percentBytes(units).bytes, as: UTF8.self)
    }

    /// The UTF-8 bytes of `units` with each `%XX` read as its byte; a `%` not followed by two hex digits stays as
    /// written, and `malformed` says whether one did.
    private static func percentBytes(_ units: ArraySlice<UInt16>) -> (bytes: [UInt8], malformed: Bool) {
        let text = String(decoding: units, as: UTF16.self)
        var bytes: [UInt8] = []
        var malformed = false
        var scalars = Array(text.unicodeScalars)[...]
        while let scalar = scalars.first {
            scalars = scalars.dropFirst()
            if scalar == "%", scalars.count >= 2, let high = hexValue(scalars[scalars.startIndex]),
               let low = hexValue(scalars[scalars.startIndex + 1]) {
                bytes.append(high << 4 | low)
                scalars = scalars.dropFirst(2)
            } else {
                malformed = malformed || scalar == "%"
                bytes += Array(String(scalar).utf8)
            }
        }
        return (bytes, malformed)
    }

    private static func hexValue(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar.value {
        case 0x30...0x39: UInt8(scalar.value - 0x30)
        case 0x41...0x46: UInt8(scalar.value - 0x41 + 10)
        case 0x61...0x66: UInt8(scalar.value - 0x61 + 10)
        default: nil
        }
    }

    /// ASCII letters lower-cased, every other unit kept.
    static func asciiLowercased<S: Sequence>(_ units: S) -> String where S.Element == UInt16 {
        String(decoding: units.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF16.self)
    }
}
