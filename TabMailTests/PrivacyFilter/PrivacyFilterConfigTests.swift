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
        #expect(config.kinds == ["CODE", "LINK", "PASSWORD", "PHONE", "ADDRESS", "ACCOUNT", "CARD", "ID", "TEXT"])
        #expect(config.siteKind == "LINK")
        #expect(config.literalKind == "TEXT")
    }

    /// The id is ten Crockford base32 characters (50 bits of the keyed hash) and the shaped run reads lower-case letters
    /// and digits: the shared vectors and the token grammar rely on both.
    @Test func idFormatIsTheVectorsFormat() throws {
        let id = try Self.bundledConfig().id
        #expect(id.length == PrivacyKey.idLength)
        #expect(id.alphabet == PrivacyKey.alphabet)
        #expect(id.shapedAlphabet == "abcdefghijklmnopqrstuvwxyz0123456789")
    }

    /// Each edit that would change the id or break a pattern part makes the config fail to load.
    @Test(arguments: [
        ("id length", #""length": 10"#, #""length": 9"#),
        ("id length", #""length": 10"#, #""length": 11"#),
        ("id alphabet", #""alphabet": "0123456789abcdefghjkmnpqrstvwxyz""#, #""alphabet": "0123456789abcdefghijkmnpqrstvwxy""#),
        // Same set, another order: the order is the encoding.
        ("id alphabet", #""alphabet": "0123456789abcdefghjkmnpqrstvwxyz""#, #""alphabet": "1023456789abcdefghjkmnpqrstvwxyz""#),
        ("id shaped alphabet", #""shapedAlphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""shapedAlphabet": "abcdefghijklmnopqrstuvwxyz012345678""#),
        ("id shaped alphabet", #""shapedAlphabet": "abcdefghijklmnopqrstuvwxyz0123456789""#, #""shapedAlphabet": "abcdefghijklmnopqrstuvwxyz012345678A""#),
        ("site characters", #""characters": "abcdefghijklmnopqrstuvwxyz0123456789-""#, #""characters": "abcdefghijklmnopqrstuvwxyz0123456789_""#),
        ("context bound", #""maximumEntries": 4096"#, #""maximumEntries": 0"#),
        ("context bound", #""maximumBytes": 393216"#, #""maximumBytes": 0"#),
        ("tool source bounds", #""excerptSourceMaximumUnits": 30000"#, #""excerptSourceMaximumUnits": 0"#),
        ("tool source bounds", #""webReadMaximumBytes": 400000"#, #""webReadMaximumBytes": 0"#),
        ("tool source bounds", #""webReadMaximumUnits": 100000"#, #""webReadMaximumUnits": 0"#),
        ("kind spelling", #""CODE", "LINK""#, #""Code", "LINK""#),
        ("kind spelling", #""CODE", "LINK""#, #""CODE", "", "LINK""#),
        ("kind spelling", #""CODE", "LINK""#, #""COD\u0301E", "LINK""#),
        ("kinds", #""CODE", "LINK""#, #""CODE", "CODE", "LINK""#),
        ("site kind", #""siteKind": "LINK""#, #""siteKind": "URL""#),
        ("literal kind", #""literalKind": "TEXT""#, #""literalKind": "QUOTE""#),
        ("literal kind", #""literalKind": "TEXT""#, #""literalKind": "LINK""#),
        // The literal kind is never detected, so no detector may write it and the overlap order leaves it out.
        ("overlap order", #""overlapOrder": ["CARD""#, #""overlapOrder": ["TEXT", "CARD""#),
        ("detection kinds", #""code": {\#n      "kind": "CODE""#, #""code": {\#n      "kind": "TEXT""#),
        ("detection kinds", #""password": {\#n      "kind": "PASSWORD""#, #""password": {\#n      "kind": "TEXT""#),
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
        ("link bracket pairs", #""bracketPairs": ["()", "[]""#, #""bracketPairs": [], "unused": ["()", "[]""#),
        ("link characters", #""trailingPunctuation": ".,;:"#, #""trailingPunctuation": "", "unused": ".,;:"#),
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
        ("link bracket pairs", #""bracketPairs": ["()", "[]""#, #""bracketPairs": ["\uD83D\uDE00", "[]""#),
        ("link characters", #""endCharacters": ""#, #""endCharacters": "\uD83D\uDE00"#),
        ("link characters", #""wordSeparators": ""#, #""wordSeparators": "\uD83D\uDE00"#),
        ("link characters", #""identifierCharacters": ""#, #""identifierCharacters": "\uD83D\uDE00"#),
        ("link characters", #""identifierPieceSeparators": ""#, #""identifierPieceSeparators": "\uD83D\uDE00"#),
        ("link characters", #""hexCharacters": ""#, #""hexCharacters": "\uD83D\uDE00"#),
        ("link characters", #""emailLocalCharacters": ""#, #""emailLocalCharacters": "\uD83D\uDE00"#),
        ("link characters", #""emailDomainCharacters": ""#, #""emailDomainCharacters": "\uD83D\uDE00"#),
        ("detection ranges", #""candidateEndRanges": [[0, 31], [127, 159]]"#, #""candidateEndRanges": [[0, 31], [127, 159], [65536, 65536]]"#),
        ("detection ranges", #""readThroughRanges": [[173, 173]"#, #""readThroughRanges": [[1, 1], [173, 173]"#),
        ("overlap order", #""overlapOrder": ["CARD", "ACCOUNT", "PASSWORD", "ID", "PHONE", "CODE", "ADDRESS"]"#, #""overlapOrder": ["CARD", "ACCOUNT", "PASSWORD", "ID", "PHONE", "CODE"]"#),
        ("overlap order", #""overlapOrder": ["CARD", "ACCOUNT", "PASSWORD", "ID", "PHONE", "CODE", "ADDRESS"]"#, #""overlapOrder": ["CARD", "ACCOUNT", "PASSWORD", "ID", "PHONE", "CODE", "LINK"]"#),
        ("detection kinds", #""code": {\#n      "kind": "CODE""#, #""code": {\#n      "kind": "OTP""#),
        ("detection kinds", #""password": {\#n      "kind": "PASSWORD""#, #""password": {\#n      "kind": "LINK""#),
        ("detection kinds", #""password": {\#n      "kind": "PASSWORD""#, #""password": {\#n      "kind": "CODE""#),
        ("code and password characters", #""lineBreaks": "\n\u000b\u000c\r\u0085\u2028\u2029""#, #""lineBreaks": """#),
        ("code and password characters", #""splitCharacters": " -\u00a0\u202f\u2009""#, #""splitCharacters": " -\u00a0\u202f\u2009\uD83D\uDE00""#),
        ("code and password characters", #""splitCharacters": " -\u00a0\u202f\u2009""#, #""splitCharacters": " -\u00a0\u202f\u2009_""#),
        ("code and password characters", #""upperCaseLetters": "ABCDEFGHIJKLMNOPQRSTUVWXYZ""#, #""upperCaseLetters": "ABCDEFGHIJKLMNOPQRSTUVWXYZ\u00C4""#),
        ("code and password characters", #""currencySymbols": "$"#, #""currencySymbols": "", "x": "$"#),
        ("code cues", #""cues": ["code", "#, #""cues": ["", "code", "#),
        ("password labels", #""labels": ["password", "#, #""labels": ["", "password", "#),
        ("password labels", #""separatorOnlyLabels": ["pass", "PW"]"#, #""separatorOnlyLabels": ["passe", "PW"]"#),
        ("password labels", #""separatorWords": ["is", "was","#, #""separatorWords": ["is", "","#),
        ("code structures", #""structurePrefixes": ["unique_id", "contact_id", "event_id", "calendar_id", "addressbook_id", "tabmail://"]"#, #""structurePrefixes": []"#),
        ("password pairs", #""quotePairs": ["\"\"", "#, #""quotePairs": ["\"\"\"", "#),
        ("password pairs", #""bracketPairs": ["()", "（）", "【】", "[]"]"#, #""bracketPairs": ["()", "\uD83D\uDE00", "【】", "[]"]"#),
        ("code lengths", #""cueWindow": 100"#, #""cueWindow": 0"#),
        ("code lengths", #""digitsMinimum": 4"#, #""digitsMinimum": 0"#),
        ("code lengths", #""digitsMaximum": 8"#, #""digitsMaximum": 3"#),
        ("code lengths", #""mixedMaximum": 8"#, #""mixedMaximum": 5"#),
        ("code years", #""years": [1900, 2099]"#, #""years": [2099, 1900]"#),
        ("password lengths", #""minimumLength": 6"#, #""minimumLength": 1"#),
        ("password lengths", #""digitWithin": 201"#, #""digitWithin": 0"#),
        ("password lengths", #""lettersOnlyMinimum": 12"#, #""lettersOnlyMinimum": 5"#),
        ("password lengths", #""maximumLength": 512"#, #""maximumLength": 11"#),
        ("code cues", #""nonCues": ["postal code", "#, #""nonCues": ["", "postal code", "#),
        ("code lengths", #""hyphenDigitsMinimum": 3"#, #""hyphenDigitsMinimum": 0"#),
        ("code lengths", #""hyphenDigitsMinimum": 3"#, #""hyphenDigitsMinimum": 9"#),
        ("password lengths", #""blankLinesBeforeValue": 1"#, #""blankLinesBeforeValue": -1"#),
        ("detection kinds", #""kind": "CARD""#, #""kind": "CODE""#),
        ("detection kinds", #""kind": "CARD""#, #""kind": "BANK""#),
        ("detection kinds", #""kind": "CARD""#, #""kind": "LINK""#),
        ("detection kinds", #""kind": "CARD""#, #""kind": "TEXT""#),
        ("detection kinds", #""kind": "CARD""#, #""kind": "PASSWORD""#),
        ("card characters", #""separators": " \t\u00a0\u202f\u2009-\u2010\u2011\u2012\u2013\u2014.|""#, #""separators": """#),
        ("card characters", #""separators": " \t"#, #""separators": "😀 \t"#),
        ("card characters", #""digits": "0123456789",\#n      "upperCaseLetters""#, #""digits": "0123456789٠",\#n      "upperCaseLetters""#),
        ("card lengths", #""gapMaximum": 3"#, #""gapMaximum": 0"#),
        ("card lengths", #""groupDigitsMinimum": 3"#, #""groupDigitsMinimum": 0"#),
        ("card lengths", #""groupDigitsMinimum": 3"#, #""groupDigitsMinimum": 14"#),
        ("card lengths", #""digitsMaximum": 19"#, #""digitsMaximum": 12"#),
        ("password lengths", #""blankLinesBeforeValue": 1"#, #""blankLinesBeforeValue": 513"#),
        ("password labels", #""separatorWords": ["is", "was", "#, #""separatorWords": [], "unused": ["is", "was", "#),
        ("password lengths", #""digitWithin": 201,\#n      "lettersOnlyMinimum": 12,\#n      "maximumLength": 512"#, #""digitWithin": 10,\#n      "lettersOnlyMinimum": 12,\#n      "maximumLength": 11"#),
        ("code and password characters", #""lowerCaseLetters": "abcdefghijklmnopqrstuvwxyz""#, #""lowerCaseLetters": """#),
        ("password value characters", #""valueRanges": [[33, 126]]"#, #""valueRanges": []"#),
        ("password value characters", #""valueRanges": [[33, 126]]"#, #""valueRanges": [[33, 65536]]"#),
        ("password value characters", #""valueRanges": [[33, 126]]"#, #""valueRanges": [[126, 33]]"#),
        ("code lengths", #""cueWindow": 100"#, #""cueWindow": 4294967296"#),
        ("password lengths", #""maximumLength": 512"#, #""maximumLength": 4294967296"#),
        ("password lengths", #""digitWithin": 201"#, #""digitWithin": 513"#),
        ("code and password characters", #""upperCaseLetters": "ABCDEFGHIJKLMNOPQRSTUVWXYZ""#, #""upperCaseLetters": """#),
        ("code cues", #""cues": ["code", "#, #""cues": [], "unused": ["code", "#),
        ("password labels", #""labels": ["password", "#, #""labels": [], "unused": ["password", "#),
        ("detection kinds", #""password": {\#n      "kind": "PASSWORD""#, #""password": {\#n      "kind": "SECRET""#),
        ("detection kinds", #""code": {\#n      "kind": "CODE""#, #""code": {\#n      "kind": "LINK""#),
        ("password pairs", #""bracketPairs": ["()", "（）", "【】", "[]"]"#, #""bracketPairs": ["()", "(\uD83D\uDE00", "【】", "[]"]"#),
        ("code and password characters", #""pieceCharacters": "ABC"#, #""pieceCharacters": "\uD83D\uDE00ABC"#),
        ("code and password characters", #"_",\#n      "digits": "0123456789""#, #"_",\#n      "digits": """#),
        ("code and password characters", #""numberSeparators": ".,:/""#, #""numberSeparators": """#),
        ("code and password characters", #""separators": ":：=—–""#, #""separators": """#),
        ("code and password characters", #""cellBorders": "|""#, #""cellBorders": """#),
        ("code and password characters", #""trailingPunctuation": ".,;""#, #""trailingPunctuation": """#),
        ("code lengths", #""mixedMinimum": 6"#, #""mixedMinimum": 0"#),
        ("code years", #""years": [1900, 2099]"#, #""years": [1900]"#),
        ("password pairs", #""quotePairs": ["\"\"", "#, #""quotePairs": [], "x": ["#),
        ("password pairs", #""bracketPairs": ["()", "（）", "【】", "[]"]"#, #""bracketPairs": []"#),
        ("code structures", #""structurePrefixes": ["unique_id", "contact_id", "event_id", "calendar_id", "addressbook_id", "tabmail://"]"#, #""structurePrefixes": ["unique_id", ""]"#),
        ("tool call arguments", #""deviceURLArguments": {"web_read": ["url"], "web_open": ["url"]}"#, #""deviceURLArguments": {}"#),
        ("tool call arguments", #""deviceURLArguments": {"web_read": ["url"], "web_open": ["url"]}"#, #""deviceURLArguments": {"web_read": [], "web_open": ["url"]}"#),
        ("tool call arguments", #""deviceURLArguments": {"web_read": ["url"], "web_open": ["url"]}"#, #""deviceURLArguments": {"web_read": [""], "web_open": ["url"]}"#),
        ("tool call arguments", #""nameArguments": {"template_read""#, #""nameArguments": {"": ["x"], "template_read""#),
        ("tool call arguments", #""modelFormArguments": {"template_search": ["query", "category", "sort"]"#, #""modelFormArguments": {"template_search": []"#),
        ("tool call results", #""privateLink": "This link is private to the user and cannot be opened.""#, #""privateLink": " ""#),
        ("tool call results", #""unavailable": "A value this call needs was not available, so it was not run.""#, #""unavailable": """#),
        ("tool call results", #""undecodable": "The arguments of this call could not be read, so it was not run.""#, #""undecodable": "\n""#),
        ("tool call results", #""privateName": "This value is private to the user and cannot be used here.""#, #""privateName": """#),
        // The credential shapes and recovery codes: each rule's own field, so none silently turns off.
        ("credential kinds", #""credential": {\#n      "kind": "PASSWORD""#, #""credential": {\#n      "kind": "CODE""#),
        ("credential kinds", #""recovery": {\#n      "kind": "CODE""#, #""recovery": {\#n      "kind": "PASSWORD""#),
        ("credential characters", #""jsonWebToken": {"start": "eyJ""#, #""jsonWebToken": {"start": """#),
        ("credential characters", #""stops": "/""#, #""stops": """#),
        ("credential characters", #""joiner": "-""#, #""joiner": "--""#),
        ("recovery characters", #""joiner": "-""#, #""joiner": "a""#),
        ("credential lengths", #""wordsMaximum": 40"#, #""wordsMaximum": 5"#),
        ("credential lengths", #""minimum": 35"#, #""minimum": 0"#),
        ("credential prefixes", #""prefixes": ["npm_"]"#, #""prefixes": []"#),
        ("credential prefixes", #""keepPrefix": false, "body": "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ", "minimum": 16"#, #""keepPrefix": false, "body": "", "minimum": 16"#),
        ("recovery cues", #""cues": ["recovery code", "#, #""cues": ["", "recovery code", "#),
        ("recovery lengths", #""window": 400"#, #""window": 0"#),
        ("recovery lengths", #""maximum": 32"#, #""maximum": 5"#),
        ("credential characters", #""wordCharacters": "ABC"#, #""wordCharacters": "𐀀ABC"#),
        ("credential characters", #""part": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-""#, #""part": """#),
        ("credential characters", #""words": "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ""#, #""words": """#),
        ("credential characters", #""body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=""#, #""body": "𐀀ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=""#),
        ("credential characters", #""schemeCharacters": "ABC"#, #""schemeCharacters": "𐀀ABC"#),
        ("credential characters", #""characters": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789","#, #""characters": "𐀀ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789","#),
        ("credential characters", #""userEnd": ":""#, #""userEnd": "::""#),
        ("credential characters", #""passwordEnd": "@""#, #""passwordEnd": """#),
        ("credential characters", #""begin": "-----BEGIN ""#, #""begin": """#),
        ("credential characters", #""end": "-----END ""#, #""end": """#),
        ("credential characters", #""label": "PRIVATE KEY""#, #""label": """#),
        ("credential characters", #""close": "-----""#, #""close": """#),
        ("credential characters", #""start": "://""#, #""start": """#),
        ("recovery characters", #""characters": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789","#, #""characters": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz","#),
        ("credential prefixes", #""prefixes": ["hf_"]"#, #""prefixes": [""]"#),
        ("credential prefixes", #""prefixed": [\#n        {"prefixes": ["Bearer"], "ignoreCase": true, "wordEdge": true, "spaces": true, "keepPrefix": true, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~+/=-", "minimum": 16, "exact": false},\#n        {"prefixes": ["sk-"], "ignoreCase": false, "wordEdge": true, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-", "minimum": 16, "exact": false},\#n        {"prefixes": ["sk_live_", "rk_live_", "pk_live_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false},\#n        {"prefixes": ["sk_test_", "rk_test_", "pk_test_"], "ignoreCase": false, "wordEdge": true, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false},\#n        {"prefixes": ["whsec_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false},\#n        {"prefixes": ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false},\#n        {"prefixes": ["github_pat_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_", "minimum": 16, "exact": false},\#n        {"prefixes": ["glpat-"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-", "minimum": 16, "exact": false},\#n        {"prefixes": ["AKIA", "ASIA"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ", "minimum": 16, "exact": true},\#n        {"prefixes": ["AIza"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_-", "minimum": 35, "exact": true},\#n        {"prefixes": ["xoxa-", "xoxb-", "xoxe-", "xoxp-", "xoxr-", "xoxs-"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-", "minimum": 16, "exact": false},\#n        {"prefixes": ["npm_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false},\#n        {"prefixes": ["hf_"], "ignoreCase": false, "wordEdge": false, "spaces": false, "keepPrefix": false, "body": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "minimum": 16, "exact": false}\#n      ],"#, #""prefixed": [],"#),
        ("recovery cues", #""cues": ["recovery code", "recovery codes", "backup code", "backup codes", "backup verification code", "backup verification codes"]"#, #""cues": []"#),
        ("recovery lengths", #""minimum": 6,"#, #""minimum": 0,"#),
        ("credential lengths", #""wordsMaximum": 40"#, #""wordsMaximum": 2147483648"#),
        ("credential lengths", #""minimum": 35"#, #""minimum": 2147483648"#),
        ("recovery lengths", #""window": 400"#, #""window": 2147483648"#),
        ("recovery lengths", #""maximum": 32"#, #""maximum": 2147483648"#),
        ("detection kinds", #""kind": "ID""#, #""kind": "CARD""#),
        ("random lengths", #""minimumPiece": 8"#, #""minimumPiece": 0"#),
        ("random lengths", #""paddingMaximum": 2"#, #""paddingMaximum": -1"#),
        ("random characters", #""padding": "=""#, #""padding": "==""#),
        ("random characters", #""separators": "-_+/""#, #""separators": "-_+/a""#),
        ("random characters", #""prefixJoiner": "_""#, #""prefixJoiner": ".""#),
        ("random characters", #""addressLocalPart": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._%+-""#, #""addressLocalPart": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._%+-@""#),
        ("random characters", #""addressDomain": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-""#, #""addressDomain": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.""#),
        ("random prefixes", #""prefixes": ["cus","#, #""prefixes": ["Cus","#),
        ("random prefixes", #""prefixes": ["cus", "sub", "pi", "ch", "pm", "in", "evt", "acct", "price", "prod", "seti", "si", "txn", "po"]"#, #""prefixes": []"#),
        ("detection kinds", #""kind": "ID""#, #""kind": "BANK""#),
        ("detection kinds", #""kind": "ID""#, #""kind": "LINK""#),
        ("detection kinds", #""kind": "ID""#, #""kind": "TEXT""#),
        ("detection kinds", #""kind": "ID""#, #""kind": "CODE""#),
        ("detection kinds", #""kind": "ID""#, #""kind": "PASSWORD""#),
        ("random lengths", #""minimumRun": 16"#, #""minimumRun": 0"#),
        ("random lengths", #""minimumSwitches": 2"#, #""minimumSwitches": 0"#),
        ("random characters", #""kind": "ID",\#n      "letters": "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz""#, #""kind": "ID",\#n      "letters": """#),
        ("random characters", #""digits": "0123456789",\#n      "separators": "-_+/""#, #""digits": "0123456789\#u{0660}",\#n      "separators": "-_+/""#),
        ("random characters", #""digits": "0123456789",\#n      "separators": "-_+/""#, #""digits": "0123456789a",\#n      "separators": "-_+/""#),
        ("random characters", #""separators": "-_+/""#, #""separators": "-_+/=""#),
        ("random characters", #""prefixJoiner": "_""#, #""prefixJoiner": "__""#),
        ("random prefixes", #""prefixes": ["cus","#, #""prefixes": ["cu5","#),
        ("random prefixes", #""prefixes": ["cus","#, #""prefixes": ["", "cus","#),
    ])
    func brokenConfigIsRefused(problem: String, original: String, broken: String) throws {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let text = try String(contentsOf: url, encoding: .utf8)
        // Exactly once, so the edit breaks only the field the row names.
        #expect(text.components(separatedBy: original).count == 2)
        let edited = text.replacingOccurrences(of: original, with: broken)
        let bundled = try Self.bundledConfig()
        #expect(PrivacyFilterConfig.decode(Data(edited.utf8)) == .failure(.invalidConfig(problem)))
        #expect(PrivacyFilterConfig.decode(Data(text.utf8)) == .success(bundled))
    }

    @Test func undecodableConfigIsRefused() {
        #expect(PrivacyFilterConfig.decode(Data("{}".utf8)) == .failure(.invalidConfig("undecodable")))
    }

    @Test func missingConfigIsRefused() {
        #expect(PrivacyFilterConfig.load(from: Bundle(for: Token.self)) == .failure(.invalidConfig("missing")))
    }

    private final class Token {}
}
