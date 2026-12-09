/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The bundled config keeps the placeholder format's fixed points, and a config that breaks one is refused rather
/// than replaced by built-in values.
struct PrivacyFilterConfigTests {
    static func bundledConfig() throws -> PrivacyFilterConfig {
        try PrivacyFilterConfig.bundled.get()
    }

    @Test func bundledConfigLoads() throws {
        let config = try Self.bundledConfig()
        #expect(config.kinds == ["CODE", "LINK", "PASSWORD", "PHONE", "ADDRESS", "ACCOUNT", "CARD"])
        #expect(config.siteKind == "LINK")
    }

    /// The tag space is at least 26 × (36^4 − 26^4): a lower-case first letter, then four letters or digits with at
    /// least one digit. The unresolved rules and the guess-space argument both rely on it.
    @Test func tagSpaceIsAtLeastTheFormatsFigure() throws {
        let tag = try Self.bundledConfig().tag
        let first = Double(tag.firstAlphabet.count)
        let all = Double(tag.alphabet.count)
        let letters = all - Double(tag.digits.count)
        let rest = Double(tag.length - 1)
        let space = first * (pow(all, rest) - pow(letters, rest))
        let formatsFigure: Double = 26 * (pow(36.0, 4.0) - pow(26.0, 4.0))
        #expect(tag.minimumDigits == 1)
        #expect(space >= formatsFigure)
    }

    /// Each edit that would narrow the tag or break a pattern part makes the config fail to load.
    @Test(arguments: [
        ("tag length", #""length": 5"#, #""length": 4"#),
        ("tag alphabet", #""alphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""alphabet": "abcdefghijklmnopqrstuvwxyzABC0123456789""#),
        ("tag alphabet", #""alphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""alphabet": "abcdefghijklmnopqrstuvwxyz012345678""#),
        ("tag alphabet", #""alphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""alphabet": "aabcdefghijklmnopqrstuvwxyz0123456789""#),
        ("tag first alphabet", #""firstAlphabet": "abcdefghijklmnopqrstuvwxyz""#, #""firstAlphabet": "aabcdefghijklmnopqrstuvwxyz""#),
        ("tag digits", #""digits": "0123456789""#, #""digits": "00123456789""#),
        ("tag minimum digits", #""minimumDigits": 1"#, #""minimumDigits": 5"#),
        ("tag first alphabet", #""firstAlphabet": "abcdefghijklmnopqrstuvwxyz""#, #""firstAlphabet": "abcdefghijklmnopqrstuvwxyz0""#),
        ("tag digits", #""digits": "0123456789""#, #""digits": "012345678""#),
        ("tag minimum digits", #""minimumDigits": 1"#, #""minimumDigits": 0"#),
        ("tag minimum digits", #""minimumDigits": 1"#, #""minimumDigits": 2"#),
        // Same length, one character swapped: the exact-set half of each check, not the count.
        ("tag first alphabet", #""firstAlphabet": "abcdefghijklmnopqrstuvwxyz""#, #""firstAlphabet": "abcdefghijklmnopqrstuvwxy0""#),
        ("tag alphabet", #""alphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""alphabet": "abcdefghijklmnopqrstuvwxyz012345678A""#),
        ("tag digits", #""digits": "0123456789""#, #""digits": "012345678a""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789_""#),
        ("tag maximum draws", #""maximumDraws": 64"#, #""maximumDraws": 0"#),
        ("kind spelling", #""CODE", "LINK""#, #""Code", "LINK""#),
        ("kind spelling", #""CODE", "LINK""#, #""CODE", "", "LINK""#),
        ("kind spelling", #""CODE", "LINK""#, #""COD\u0301E", "LINK""#),
        ("kinds", #""CODE", "LINK""#, #""CODE", "CODE", "LINK""#),
        ("site kind", #""siteKind": "LINK""#, #""siteKind": "URL""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-.""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-]""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-_""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": """#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789--""#),
        ("site label length", #""maximumLabelLength": 63"#, #""maximumLabelLength": 64"#),
        ("site label length", #""maximumLabelLength": 63"#, #""maximumLabelLength": 0"#),
        ("deletion ranges", #"[127, 127]"#, #"[127]"#),
        ("deletion ranges", #"[127, 127]"#, #"[127, 55296]"#),
        ("deletion ranges", #"[127, 127]"#, #"[127, 126]"#),
        ("detection ranges", #""candidateEndRanges": [[0, 31]"#, #""candidateEndRanges": [[31, 0]"#),
        ("detection ranges", #"[917504, 921599]"#, #"[917504, 1114112]"#),
        ("detection ranges", #"[65533, 65533]"#, #"[55296, 55296]"#),
        ("detection ranges", #"[65533, 65533]"#, #"[55295, 57344]"#),
        ("detection ranges", #""whitespaceRanges": [[9, 13]"#, #""whitespaceRanges": [[9]"#),
        ("link schemes", #""schemes": ["http", "https"]"#, #""schemes": []"#),
        ("link schemes", #""mailtoScheme": "mailto""#, #""mailtoScheme": """#),
        ("link bracket pairs", #""bracketPairs": ["()", "[]""#, #""bracketPairs": ["(", "[]""#),
        ("link names case", #""token", "code", "otp""#, #""Token", "code", "otp""#),
        ("link names case", #""login", "signin""#, #""Login", "signin""#),
        ("link identifier minimum", #""mixedIdentifierMinimum": 20"#, #""mixedIdentifierMinimum": 0"#),
        ("link identifier minimum", #""hexIdentifierMinimum": 8"#, #""hexIdentifierMinimum": 0"#),
        ("undecodable", #""mailtoScheme": "mailto","#, ""),
        ("link schemes", #""schemes": ["http", "https"]"#, #""schemes": ["http", "HTTPS"]"#),
        ("link schemes", #""mailtoScheme": "mailto""#, #""mailtoScheme": "Mailto""#),
        ("link bracket pairs", #""bracketPairs": ["()", "[]""#, #""bracketPairs": ["()", "[\uD83D\uDE00""#),
        ("link identifier characters", #""hexCharacters": "0123456789abcdefABCDEF""#, #""hexCharacters": """#),
        ("link identifier characters", #""identifierPieceSeparators": "-_""#, #""identifierPieceSeparators": "-_.""#),
        ("detection ranges", #""readThroughRanges": [[173, 173]"#, #""readThroughRanges": [[10, 10], [173, 173]"#),
        ("link characters", #""trailingPunctuation": ".,;:!?'"#, #""trailingPunctuation": ".,;:!?'\uD83D\uDE00"#),
        ("link characters", #""mailtoAddressSeparator": ",""#, #""mailtoAddressSeparator": ",;""#),
        ("link characters", #""emailDomainCharacters": "#, #""emailDomainCharacters": "", "unused": "#),
        ("link identifier characters", #""identifierCharacters": "#, #""identifierCharacters": "", "unused": "#),
        ("link names", #""parameterNames": ["#, #""parameterNames": ["","#),
        ("link names", #""authWords": ["#, #""authWords": ["sign-","#),
        ("link entities", #""ampersandEntities": ["&amp;""#, #""ampersandEntities": ["amp;""#),
        ("detection ranges", #""whitespaceRanges": [[9, 13]"#, #""whitespaceRanges": [[9, 13], [917504, 917504]"#),
        ("link schemes", #""schemes": ["http", "https"]"#, #""schemes": ["http", ""]"#),
        ("link schemes", #""schemes": ["http", "https"]"#, #""schemes": ["http", "https:"]"#),
        ("link bracket pairs", #""bracketPairs": ["#, #""bracketPairs": [], "unused": ["#),
        ("link characters", #""trailingPunctuation": ""#, #""trailingPunctuation": "", "unused": ""#),
        ("link characters", #""endCharacters": "#, #""endCharacters": "", "unused": "#),
        ("link characters", #""wordSeparators": "-_.[]""#, #""wordSeparators": """#),
        ("link characters", #""identifierPieceSeparators": "-_""#, #""identifierPieceSeparators": """#),
        ("link characters", #""labelWordJoiners": "'’-""#, #""labelWordJoiners": "'\uD83D\uDE00""#),
        ("link names", #""parameterNames": ["#, #""parameterNames": [], "unused": ["#),
        ("link names", #""authWords": ["#, #""authWords": [], "unused": ["#),
        ("link entities", #""ampersandEntities": ["&amp;""#, #""ampersandEntities": [], "unused": ["&amp;""#),
        ("link entities", #""ampersandEntities": ["&amp;""#, #""ampersandEntities": ["&", "&amp;""#),
        ("link characters", #""emailLocalCharacters": "#, #""emailLocalCharacters": "", "unused": "#),
        ("link schemes", #""schemes": ["http", "https"]"#, #""schemes": ["http", "ht/tps"]"#),
        ("detection ranges", #""readThroughRanges": [[173, 173]"#, #""readThroughRanges": [[32, 32], [173, 173]"#),
        ("detection ranges", #""readThroughRanges": ["#, #""readThroughRanges": [], "unused": ["#),
        ("detection ranges", #""candidateEndRanges": ["#, #""candidateEndRanges": [], "unused": ["#),
        ("detection ranges", #""whitespaceRanges": ["#, #""whitespaceRanges": [], "unused": ["#),
        ("detection ranges", #""whitespaceRanges": [[9, 13]"#, #""whitespaceRanges": [[9, 13], [65536, 65536]"#),
        ("link characters", #""emailDomainCharacters": ""#, #""emailDomainCharacters": "@"#),
        ("link characters", #""emailLocalCharacters": ""#, #""emailLocalCharacters": "@"#),
        ("link bracket pairs", #""bracketPairs": ["()""#, #""bracketPairs": ["\uD83D\uDE00""#),
        ("link characters", #""endCharacters": ""#, #""endCharacters": "\uD83D\uDE00"#),
        ("link characters", #""wordSeparators": ""#, #""wordSeparators": "\uD83D\uDE00"#),
        ("link characters", #""identifierCharacters": ""#, #""identifierCharacters": "\uD83D\uDE00"#),
        ("link characters", #""identifierPieceSeparators": ""#, #""identifierPieceSeparators": "\uD83D\uDE00"#),
        ("link characters", #""hexCharacters": ""#, #""hexCharacters": "\uD83D\uDE00"#),
        ("link characters", #""emailLocalCharacters": ""#, #""emailLocalCharacters": "\uD83D\uDE00"#),
        ("link characters", #""emailDomainCharacters": ""#, #""emailDomainCharacters": "\uD83D\uDE00"#),
        ("detection ranges", #""candidateEndRanges": [[0, 31], [127, 159]]"#, #""candidateEndRanges": [[0, 31], [127, 159], [65536, 65536]]"#),
        ("detection ranges", #""readThroughRanges": [[173, 173]"#, #""readThroughRanges": [[1, 1], [173, 173]"#),
    ])
    func brokenConfigIsRefused(problem: String, original: String, broken: String) throws {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains(original))
        let edited = text.replacingOccurrences(of: original, with: broken)
        let bundled = try Self.bundledConfig()
        #expect(PrivacyFilterConfig.decode(Data(edited.utf8)) == .failure(.invalidConfig(problem)))
        #expect(PrivacyFilterConfig.decode(Data(text.utf8)) == .success(bundled))
    }

    /// A longer tag only grows the space, so it loads.
    @Test func aLongerTagLoads() throws {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains(#""length": 5"#))
        let edited = text.replacingOccurrences(of: #""length": 5"#, with: #""length": 6"#)
        let config = try PrivacyFilterConfig.decode(Data(edited.utf8)).get()
        #expect(config.tag.length == 6)
    }

    @Test func undecodableConfigIsRefused() {
        #expect(PrivacyFilterConfig.decode(Data("{}".utf8)) == .failure(.invalidConfig("undecodable")))
    }

    @Test func missingConfigIsRefused() {
        #expect(PrivacyFilterConfig.load(from: Bundle(for: Token.self)) == .failure(.invalidConfig("missing")))
    }

    private final class Token {}
}
