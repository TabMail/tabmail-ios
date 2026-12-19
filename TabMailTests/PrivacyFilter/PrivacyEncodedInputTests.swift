/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Stored AI text sent again (an encoded text, `PrivacyRequestText`), and stored AI text read back
/// (`PrivacyStoredText.decode`): a token is a hidden value only where the text's own entries vouch for it.
@Suite struct PrivacyEncodedInputTests {
    static let code = "482193"
    static let url = "https://example.com/start?token=abc123"

    static func engine() throws -> PrivacyExchange.Engine {
        try PrivacyExchange.Engine(config: try PrivacyFilterConfigTests.bundledConfig())
    }

    static func exchange() throws -> PrivacyExchange {
        try PrivacyExchange(reader: .text, engine: try engine())
    }

    static func id(_ kind: String, _ value: String, key: PrivacyKey = .test) -> String {
        key.id(kind: kind, value: Array(value.utf16))
    }

    static func stored(_ text: String, _ entries: [PrivacyValue]) -> PrivacyRequestText {
        .encoded(PrivacyEncodedText(text: text, values: PrivacyValues(entries)))
    }

    static func patterns() throws -> PrivacyPlaceholderPatterns {
        try PrivacyPlaceholderPatterns(config: try PrivacyFilterConfigTests.bundledConfig())
    }

    // MARK: - Encoded text as request input

    /// A token the text's entries vouch for goes out as written (its id in lower case), even after a cue that would
    /// detect a value there, and the answer that repeats it restores it and stores it with its entry.
    @Test func aVouchedTokenGoesOutAsWrittenAndItsAnswerRestores() throws {
        let id = Self.id("CODE", Self.code)
        let entry = PrivacyValue(kind: "CODE", id: id, value: Self.code)
        let exchange = try Self.exchange()
        let (texts, sent) = try exchange.filter(texts: [Self.stored("Your code is [CODE_\(id.uppercased())].", [entry])])
        #expect(texts == ["Your code is [CODE_\(id)]."])
        #expect(sent.flagged)
        let answer = try exchange.resolve(text: "Use [CODE_\(id)] now.", sent: sent)
        #expect(answer.restored == "Use \(Self.code) now.")
        #expect(answer.encoded.text == "Use [CODE_\(id)] now.")
        #expect(answer.encoded.values.entries == [entry])
    }

    /// A link token keeps its site, and restores to the whole link.
    @Test func aVouchedLinkTokenKeepsItsSite() throws {
        let id = Self.id("LINK", Self.url)
        let exchange = try Self.exchange()
        let text = "Open [LINK_\(id) example.com] to start."
        let (texts, sent) = try exchange.filter(texts: [Self.stored(text, [PrivacyValue(kind: "LINK", id: id, value: Self.url)])])
        #expect(texts == [text])
        #expect(try exchange.restore(text: "Go to [LINK_\(id) example.com].", sent: sent) == "Go to \(Self.url).")
    }

    /// Provenance: in a fresh text (a mail) a real stored id is a literal and restores only to itself, while the same
    /// id in a stored text with its entry, in the same request, is carried.
    @Test func aFreshTextsTokenIsALiteralWhileTheStoredOneIsCarried() throws {
        let id = Self.id("CODE", Self.code)
        let exchange = try Self.exchange()
        let (texts, sent) = try exchange.filter(texts: [
            .fresh("The mail says [CODE_\(id)]."),
            Self.stored("Stored [CODE_\(id)].", [PrivacyValue(kind: "CODE", id: id, value: Self.code)]),
        ])
        guard texts.count == 2 else {
            Issue.record("two texts filtered, got \(texts.count)")
            return
        }
        #expect(texts[1] == "Stored [CODE_\(id)].")
        #expect(!texts[0].contains("[CODE_\(id)]"))
        #expect(texts[0].contains("[TEXT_"))
        #expect(try exchange.restore(text: texts[0], sent: sent) == "The mail says [CODE_\(id)].")
        #expect(try exchange.restore(text: texts[1], sent: sent) == "Stored \(Self.code).")
    }

    /// A stored text's token with no entry of its own (none, another id, or the same id under another kind) is a
    /// literal, as in a fresh text.
    @Test(arguments: [
        [PrivacyValue](),
        [PrivacyValue(kind: "CODE", id: "w8v2nb6c1d", value: "615028")],
        [PrivacyValue(kind: "PASSWORD", id: PrivacyEncodedInputTests.id("CODE", PrivacyEncodedInputTests.code), value: PrivacyEncodedInputTests.code)],
    ])
    func aStoredTokenWithNoEntryIsALiteral(entries: [PrivacyValue]) throws {
        let id = Self.id("CODE", Self.code)
        let exchange = try Self.exchange()
        let (texts, sent) = try exchange.filter(texts: [Self.stored("Stored [CODE_\(id)].", entries)])
        guard let text = texts.first else {
            Issue.record("no text filtered")
            return
        }
        #expect(!text.contains("[CODE_\(id)]"))
        #expect(text.contains("[TEXT_"))
        #expect(try exchange.restore(text: text, sent: sent) == "Stored [CODE_\(id)].")
    }

    /// A stored text's value joins the request's context: a bare repeat of it in fresh text, with no cue, is hidden
    /// under the same id. Control: the same fresh text alone keeps it.
    @Test func aBareRepeatInFreshTextIsHiddenUnderTheStoredId() throws {
        let id = Self.id("CODE", Self.code)
        let fresh = "Please remember \(Self.code) for tomorrow."
        let (control, _) = try Self.exchange().filter(texts: [PrivacyRequestText.fresh(fresh)])
        #expect(control == [fresh])
        let (texts, _) = try Self.exchange().filter(texts: [
            Self.stored("Stored [CODE_\(id)].", [PrivacyValue(kind: "CODE", id: id, value: Self.code)]),
            .fresh(fresh),
        ])
        #expect(texts.last == "Please remember [CODE_\(id)] for tomorrow.")
    }

    /// A stored value keeps the characters it was written with (a code split by an invisible character); it is searched
    /// for as read, so its bare repeat in fresh text, with no cue, is hidden under its id. Control: the fresh text alone.
    @Test func aStoredValueIsSearchedForAsRead() throws {
        let split = "48\u{200B}2193"
        let id = Self.id("CODE", split)
        let fresh = "Please remember \(Self.code) for tomorrow."
        let (control, _) = try Self.exchange().filter(texts: [PrivacyRequestText.fresh(fresh)])
        #expect(control == [fresh])
        let exchange = try Self.exchange()
        let (texts, sent) = try exchange.filter(texts: [
            Self.stored("Stored [CODE_\(id)].", [PrivacyValue(kind: "CODE", id: id, value: split)]),
            .fresh(fresh),
        ])
        #expect(texts.last == "Please remember [CODE_\(id)] for tomorrow.")
        let restored = try exchange.restore(text: "[CODE_\(id)]", sent: sent)
        #expect(Array(restored.utf16) == Array(split.utf16))
    }

    /// A stored literal and a stored link are never searched for: carrying them leaves no search form in the context.
    @Test func aStoredLiteralOrLinkHasNoSearchForm() throws {
        let literal = "[CODE_\(Self.id("CODE", Self.code))]"
        let literalId = Self.id("TEXT", literal), linkId = Self.id("LINK", Self.url)
        let text = "It said [TEXT_\(literalId)]; open [LINK_\(linkId) example.com]."
        let exchange = try Self.exchange()
        let (texts, _) = try exchange.filter(texts: [Self.stored(text, [
            PrivacyValue(kind: "TEXT", id: literalId, value: literal), PrivacyValue(kind: "LINK", id: linkId, value: Self.url),
        ])])
        #expect(texts == [text])
        #expect(exchange.context.snapshot.bySpread.isEmpty)
    }

    /// An id made under another key (before the devices converged) is carried as written and restores; a bare repeat
    /// in fresh text takes the current key's id, which restores to the same value.
    @Test func anIdUnderAnotherKeyIsCarriedBesideTheCurrentOne() throws {
        let other = try #require(PrivacyKey(bytes: Data(repeating: 7, count: PrivacyKey.byteCount)))
        let oldId = Self.id("CODE", Self.code, key: other)
        let currentId = Self.id("CODE", Self.code)
        #expect(oldId != currentId)
        let exchange = try Self.exchange()
        let (texts, sent) = try exchange.filter(texts: [
            Self.stored("Stored [CODE_\(oldId)].", [PrivacyValue(kind: "CODE", id: oldId, value: Self.code)]),
            .fresh("Please remember \(Self.code) for tomorrow."),
        ])
        #expect(texts == ["Stored [CODE_\(oldId)].", "Please remember [CODE_\(currentId)] for tomorrow."])
        #expect(try exchange.restore(text: "[CODE_\(oldId)] and [CODE_\(currentId)]", sent: sent) == "\(Self.code) and \(Self.code)")
    }

    /// A value the context learned only from a token written under another key stays in the context: a later call on the
    /// same context hides a bare repeat of it, with no cue, under the current key's id. Control: a fresh context keeps it.
    @Test func aValueSeenOnlyUnderAnotherKeyIsHiddenInALaterCall() throws {
        let other = try #require(PrivacyKey(bytes: Data(repeating: 7, count: PrivacyKey.byteCount)))
        let oldId = Self.id("CODE", Self.code, key: other)
        let currentId = Self.id("CODE", Self.code)
        let later = "Is \(Self.code) still valid?"
        let (control, _) = try Self.exchange().filter(texts: [PrivacyRequestText.fresh(later)])
        #expect(control == [later])

        let exchange = try Self.exchange()
        let (first, _) = try exchange.filter(texts: [
            Self.stored("Stored [CODE_\(oldId)].", [PrivacyValue(kind: "CODE", id: oldId, value: Self.code)]),
        ])
        #expect(first == ["Stored [CODE_\(oldId)]."])
        let (second, sent) = try exchange.filter(texts: [PrivacyRequestText.fresh(later)])
        #expect(second == ["Is [CODE_\(currentId)] still valid?"])
        #expect(try exchange.restore(text: "[CODE_\(currentId)]", sent: sent) == Self.code)
    }

    /// Two values under one id in one request fail it closed: two stored texts whose entries disagree, and an id under
    /// another key that two stored texts give two values.
    @Test func twoValuesUnderOneIdFailTheRequest() throws {
        let id = Self.id("CODE", Self.code)
        #expect(throws: PrivacyFilterError.idCollision) {
            try Self.exchange().filter(texts: [
                Self.stored("A [CODE_\(id)]", [PrivacyValue(kind: "CODE", id: id, value: Self.code)]),
                Self.stored("B [CODE_\(id)]", [PrivacyValue(kind: "CODE", id: id, value: "615028")]),
            ])
        }
        let oldId = "w8v2nb6c1d"
        #expect(throws: PrivacyFilterError.idCollision) {
            try Self.exchange().filter(texts: [
                Self.stored("A [CODE_\(oldId)]", [PrivacyValue(kind: "CODE", id: oldId, value: Self.code)]),
                Self.stored("B [CODE_\(oldId)]", [PrivacyValue(kind: "CODE", id: oldId, value: "615028")]),
            ])
        }
    }

    /// The parts path (the tool loop's) takes an encoded part the same way, and gives it back as a text part.
    @Test func anEncodedPartIsFilteredAsItsText() throws {
        let id = Self.id("CODE", Self.code)
        let engine = try Self.engine()
        let context = try engine.context()
        let text = "Stored [CODE_\(id)]."
        let result = try engine.filter.filter(parts: [
            .encoded(PrivacyEncodedText(text: text, values: PrivacyValues([PrivacyValue(kind: "CODE", id: id, value: Self.code)]))),
            .text("Please remember \(Self.code) for tomorrow."),
        ], context: context)
        #expect(result.filtered.texts == [text, "Please remember [CODE_\(id)] for tomorrow."])
        guard case .text(let first) = result.parts.first else {
            Issue.record("an encoded part comes back as a text part")
            return
        }
        #expect(first == text)
        #expect(result.filtered.written.contains(PrivacyPlaceholder(kind: "CODE", id: id, site: nil)))
    }

    /// A request's variables, each marked by the caller: the encoded one's token is carried, the fresh one's literal.
    @Test func messagesMarkEachVariable() throws {
        let id = Self.id("CODE", Self.code)
        let exchange = try Self.exchange()
        let messages: [[String: PrivacyRequestText]] = [[
            "summary": Self.stored("Stored [CODE_\(id)].", [PrivacyValue(kind: "CODE", id: id, value: Self.code)]),
            "email": .fresh("The mail says [CODE_\(id)]."),
        ]]
        let (filtered, sent) = try exchange.filter(messages: messages, text: { $0 }, value: { PrivacyRequestText.fresh($0) })
        let summary = try #require(filtered.first?["summary"]).text
        let email = try #require(filtered.first?["email"]).text
        #expect(summary == "Stored [CODE_\(id)].")
        #expect(!email.contains("[CODE_\(id)]"))
        #expect(sent.flagged)
    }

    // MARK: - Decode

    /// Each token with an entry decodes to its value, in any id letter case and with a link's site; a token with no
    /// entry stays as written.
    @Test func decodeFillsOnlyTheTokensWithEntries() throws {
        let codeId = Self.id("CODE", Self.code)
        let linkId = Self.id("LINK", Self.url)
        let values = PrivacyValues([
            PrivacyValue(kind: "CODE", id: codeId, value: Self.code),
            PrivacyValue(kind: "LINK", id: linkId, value: Self.url),
        ])
        let text = "Code [CODE_\(codeId.uppercased())], link [LINK_\(linkId) example.com], other [CODE_w8v2nb6c1d]."
        #expect(PrivacyStoredText.decode(text, values: values, patterns: try Self.patterns())
            == "Code \(Self.code), link \(Self.url), other [CODE_w8v2nb6c1d].")
        #expect(PrivacyStoredText.decode(text, values: values) == PrivacyStoredText.decode(text, values: values, patterns: try Self.patterns()))
        #expect(PrivacyStoredText.decode(text, values: .empty) == text)
    }

    /// Decode is one pass: a value that holds a token-shaped string shows that string, never another entry's value.
    @Test func decodeNeverDecodesAValue() throws {
        let literalId = "k2m9qw5r3t"
        let codeId = Self.id("CODE", Self.code)
        let values = PrivacyValues([
            PrivacyValue(kind: "TEXT", id: literalId, value: "[CODE_\(codeId)]"),
            PrivacyValue(kind: "CODE", id: codeId, value: Self.code),
        ])
        #expect(PrivacyStoredText.decode("Literal [TEXT_\(literalId)].", values: values, patterns: try Self.patterns())
            == "Literal [CODE_\(codeId)].")
    }
}
