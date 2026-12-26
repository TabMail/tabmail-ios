/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The stored form of an AI text: the entries beside it, and the answer resolved into both its restored and its
/// stored form.
struct PrivacyValuesTests {
    static let code = PrivacyRestoreTests.code
    static let link = PrivacyPlaceholder(kind: "LINK", id: "k2m9qw5r3t", site: "example.com")
    static let url = "https://example.com/start?token=abc123"

    static func carried(_ originals: [String: PrivacyPlaceholder]) throws -> PrivacyRestore.Carried {
        try PrivacyRestore.Carried(Set(originals.values), context: try PrivacyRestoreTests.context(originals))
    }

    // MARK: - The entries

    /// Sorted by id, one entry per id (the first kept), and stored as the same bytes whatever the order given.
    @Test func entriesAreSortedByIdOnePerId() {
        let a = PrivacyValue(kind: "CODE", id: "b000000000", value: "482193")
        let b = PrivacyValue(kind: "LINK", id: "a000000000", value: "https://example.com/a")
        let again = PrivacyValue(kind: "CODE", id: "b000000000", value: "615028")
        let values = PrivacyValues([a, b, again])
        #expect(values.entries == [b, a])
        #expect(values.json == PrivacyValues([b, a]).json)
        #expect(values.json == #"[{"id":"a000000000","kind":"LINK","value":"https://example.com/a"},{"id":"b000000000","kind":"CODE","value":"482193"}]"#)
        #expect(PrivacyValues(json: values.json) == values)
    }

    /// No entries store nothing (the column stays NULL), and anything malformed reads as no entry, never an error: a
    /// malformed element empties the whole field, as does one id given two different entries.
    @Test(arguments: [
        nil, "", "not json", "{}", #"{"kind":"CODE"}"#, "[]", "[1, null, \"x\"]",
        #"[{"kind":"CODE","id":"a000000000"}]"#, #"[{"kind":"CODE","id":7,"value":"482193"}]"#,
        #"[{"kind":"CODE","id":"a000000000","value":"482193"}, {"kind":1}]"#,
        #"[{"kind":"CODE","id":"a000000000","value":"482193"}, null]"#,
        #"[{"kind":"CODE","id":"a000000000","value":"482193"}, {"kind":"CODE","id":"a000000000","value":"615028"}]"#,
        #"[{"kind":"CODE","id":"a000000000","value":"482193"}, {"kind":"CODE","id":"A000000000","value":"615028"}]"#,
        #"[{"kind":"","id":"a000000000","value":"482193"}]"#, #"[{"kind":"CODE","id":"","value":"482193"}]"#,
    ] as [String?])
    func malformedOrEmptyReadsAsNoEntry(json: String?) {
        let values = PrivacyValues(json: json)
        #expect(values.isEmpty)
        #expect(values.json == nil)
    }

    /// One id under two kinds is two entries; an id is read in ASCII lower case only, so an upper-case repeat is the
    /// same entry and a Kelvin sign (U+212A) is not a `k`. A parsed field reads by the same rule as the stored text.
    @Test func entriesAreKeyedByKindAndIdInASCIILowerCase() {
        let values = PrivacyValues(json: #"[{"kind":"CODE","id":"a000000000","value":"482193"}, {"kind":"PHONE","id":"a000000000","value":"482193"}, {"kind":"CODE","id":"A000000000","value":"482193"}, {"kind":"CODE","id":"\#u{212A}000000000","value":"730461"}]"#)
        // Swift orders strings by canonical equivalence, where a Kelvin sign is an upper-case K: it sorts first.
        #expect(values.entries == [PrivacyValue(kind: "CODE", id: "\u{212A}000000000", value: "730461"),
                                   PrivacyValue(kind: "CODE", id: "a000000000", value: "482193"),
                                   PrivacyValue(kind: "PHONE", id: "a000000000", value: "482193")])
        let parsed = PrivacyValues(parsed: [["kind": "CODE", "id": "B000000000", "value": "482193"]])
        #expect(parsed.entries == [PrivacyValue(kind: "CODE", id: "b000000000", value: "482193")])
        #expect(PrivacyValues(parsed: ["kind": "CODE"]).isEmpty)
        #expect(PrivacyValues(parsed: nil).isEmpty)
    }

    /// Well-formed entries are kept with only their three fields, and an entry given twice is kept once.
    @Test func wellFormedEntriesAreReadAndARepeatIsKeptOnce() {
        let values = PrivacyValues(json: #"[{"kind":"CODE","id":"a000000000","value":"482193","extra":1}, {"kind":"CODE","id":"a000000000","value":"482193"}, {"kind":"CODE","id":"c000000000","value":"730461"}]"#)
        #expect(values.entries == [PrivacyValue(kind: "CODE", id: "a000000000", value: "482193"),
                                   PrivacyValue(kind: "CODE", id: "c000000000", value: "730461")])
    }

    /// Merging keeps both texts' entries; an id both hold keeps the receiver's.
    @Test func mergingKeepsBothAndTheReceiversEntryForAnIdBothHold() {
        let mine = PrivacyValues([PrivacyValue(kind: "CODE", id: "a000000000", value: "482193")])
        let theirs = PrivacyValues([PrivacyValue(kind: "CODE", id: "a000000000", value: "615028"),
                                    PrivacyValue(kind: "CODE", id: "c000000000", value: "730461")])
        #expect(mine.merging(theirs).entries.map(\.value) == ["482193", "730461"])
        #expect(PrivacyValues.empty.merging(mine) == mine)
    }

    /// A row keeps the entries whose tokens its texts hold, in any letter case and either text; an entry whose kind
    /// differs from the token's, or whose token is gone, is dropped.
    @Test func aRowKeepsOnlyTheEntriesItsTextsHold() throws {
        let patterns = try PrivacyPlaceholderPatterns(config: try PrivacyFilterConfigTests.bundledConfig())
        let code = PrivacyValue(kind: "CODE", id: "h318hm4q7z", value: "482193")
        let link = PrivacyValue(kind: "LINK", id: "k2m9qw5r3t", value: Self.url)
        let gone = PrivacyValue(kind: "CODE", id: "w8v2nb6c1d", value: "615028")
        let otherKind = PrivacyValue(kind: "PASSWORD", id: "xy34zf7g8j", value: "hunter2-long")
        let values = PrivacyValues([code, link, gone, otherKind])
        let texts = ["Code [CODE_H318HM4Q7Z] here.", "See [LINK_k2m9qw5r3t example.com] and [CODE_xy34zf7g8j]."]
        #expect(values.kept(in: texts, patterns: patterns).entries == [code, link])
        #expect(values.kept(in: [], patterns: patterns).isEmpty)
        // A token-shaped run that is not a token (a short id) keeps nothing.
        #expect(values.kept(in: ["[CODE_h318hm4q7]"], patterns: patterns).isEmpty)
    }

    // MARK: - The answer's two forms

    /// One pass gives both forms: the restored text has the value, the stored text keeps the token with its id in
    /// lower case whatever case the model wrote, and the entries hold exactly the tokens it keeps.
    @Test func aTextAnswerResolvesToItsRestoredAndStoredForms() throws {
        let carried = try Self.carried(["482193": Self.code, Self.url: Self.link])
        let answer = "Use [CODE_H318HM4Q7Z] at [LINK_k2m9qw5r3t example.com], then [CODE_h318hm4q7z] again."
        let resolved = try PrivacyRestoreTests.restore().resolve(text: answer, carried: carried)
        #expect(resolved.restored == "Use 482193 at \(Self.url), then 482193 again.")
        #expect(resolved.encoded.text == "Use [CODE_h318hm4q7z] at [LINK_k2m9qw5r3t example.com], then [CODE_h318hm4q7z] again.")
        #expect(resolved.encoded.values.entries == [
            PrivacyValue(kind: "CODE", id: "h318hm4q7z", value: "482193"),
            PrivacyValue(kind: "LINK", id: "k2m9qw5r3t", value: Self.url),
        ])
        #expect(try PrivacyRestoreTests.restore().restore(text: answer, carried: carried) == resolved.restored)
    }

    /// A link token the model wrote without its site is stored as written, without the site; a carried placeholder the
    /// answer does not use has no entry.
    @Test func theStoredFormKeepsTheSpellingWrittenAndOnlyTheUsedEntries() throws {
        let carried = try Self.carried(["482193": Self.code, Self.url: Self.link])
        let resolved = try PrivacyRestoreTests.restore().resolve(text: "Open [LINK_K2M9QW5R3T].", carried: carried)
        #expect(resolved.restored == "Open \(Self.url).")
        #expect(resolved.encoded.text == "Open [LINK_k2m9qw5r3t].")
        #expect(resolved.encoded.values.entries == [PrivacyValue(kind: "LINK", id: "k2m9qw5r3t", value: Self.url)])
        let plain = try PrivacyRestoreTests.restore().resolve(text: "Nothing hidden here.", carried: carried)
        #expect(plain.encoded == PrivacyEncodedText(text: "Nothing hidden here.", values: .empty))
    }

    /// An unresolved answer has neither form.
    @Test func anUnresolvedAnswerHasNoStoredForm() throws {
        let carried = try Self.carried(["482193": Self.code])
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try PrivacyRestoreTests.restore().resolve(text: "Code [CODE_zz9zzq4r7t]", carried: carried)
        }
    }

    /// A text kept whether or not it resolves (a chat's reasoning): a carried token is folded and has its entry, a token
    /// never carried stays as written with none, and a carried token cut at the very end goes, as in an answer.
    @Test func aTextKeptUnresolvedHasItsStoredForm() throws {
        let carried = try Self.carried(["482193": Self.code])
        let restore = try PrivacyRestoreTests.restore()
        let kept = try restore.encode(text: "Not [CODE_H318HM4Q7Z] but [CODE_zz9zzq4r7t]. So [CODE_h318h", carried: carried)
        #expect(kept.text == "Not [CODE_h318hm4q7z] but [CODE_zz9zzq4r7t]. So ")
        #expect(kept.values.entries == [PrivacyValue(kind: "CODE", id: "h318hm4q7z", value: "482193")])
    }

    /// A JSON answer through the exchange: both forms re-encoded for the caller's parser, every string's tokens stored
    /// in the encoded tree, every entry of every string beside it, and keys untouched.
    @Test func aJSONAnswerResolvesBothTreesForTheCallersParser() throws {
        let carried = try Self.carried(["482193": Self.code, Self.url: Self.link])
        let engine = try PrivacyExchange.Engine(config: try PrivacyFilterConfigTests.bundledConfig())
        let reader = PrivacyExchange.Reader.json { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        let answer = #"{"summary": "Code [CODE_H318HM4Q7Z].", "items": ["See [LINK_k2m9qw5r3t example.com]", 3]}"#
        let resolved = try #require(try PrivacyExchange.resolve(answer: answer, reader: reader, engine: engine, carried: carried))
        let restored = try #require(try JSONSerialization.jsonObject(with: Data(resolved.restored.utf8)) as? [String: Any])
        let encoded = try #require(try JSONSerialization.jsonObject(with: Data(resolved.encoded.text.utf8)) as? [String: Any])
        #expect(restored["summary"] as? String == "Code 482193.")
        #expect((restored["items"] as? [Any])?.first as? String == "See \(Self.url)")
        #expect(resolved.restored.contains("https://example.com/start"))
        #expect(encoded["summary"] as? String == "Code [CODE_h318hm4q7z].")
        #expect((encoded["items"] as? [Any])?.first as? String == "See [LINK_k2m9qw5r3t example.com]")
        #expect((encoded["items"] as? [Any])?.last as? Int == 3)
        #expect(resolved.encoded.values.entries.map(\.id) == ["h318hm4q7z", "k2m9qw5r3t"])
        // A reader that cannot decode the answer gives no answer, in either form.
        let refusing = PrivacyExchange.Reader.json { _ in nil }
        #expect(try PrivacyExchange.resolve(answer: answer, reader: refusing, engine: engine, carried: carried) == nil)
    }

    /// A flagged response keeps the stored form of the fields a caller stores, the answer and the refined KB, beside
    /// their restored values; a side field (an error line) is restored only.
    @Test func aFlaggedResponseCarriesTheStoredFormOfItsStoredFields() throws {
        let carried = try Self.carried(["482193": Self.code])
        let restore = try PrivacyRestoreTests.restore()
        let response = CompletionsResponse(assistant: "Code [CODE_h318hm4q7z]", token_usage: nil, error: "Failed on [CODE_h318hm4q7z]",
                                           refined_kb: "- Door code [CODE_H318HM4Q7Z]")
        let restored = try BackendClient.restored(response, answer: { try restore.resolve(text: $0, carried: carried) },
                                                  text: { try restore.resolve(text: $0, carried: carried) })
        #expect(restored.assistant == "Code 482193")
        #expect(restored.refined_kb == "- Door code 482193")
        #expect(restored.error == "Failed on 482193")
        let entry = PrivacyValue(kind: "CODE", id: "h318hm4q7z", value: "482193")
        #expect(restored.privacyEncoded?.assistant == PrivacyEncodedText(text: "Code [CODE_h318hm4q7z]", values: PrivacyValues([entry])))
        #expect(restored.privacyEncoded?.refinedKB == PrivacyEncodedText(text: "- Door code [CODE_h318hm4q7z]", values: PrivacyValues([entry])))
        #expect(response.privacyEncoded == nil)
    }

    /// An answer that came but its reader can't decode is an empty text; no answer stays none, so it is asked for again.
    @Test func anUndecodableAnswerIsNotNoAnswer() throws {
        let carried = try Self.carried(["482193": Self.code])
        let restore = try PrivacyRestoreTests.restore()
        func restored(_ assistant: String?) throws -> CompletionsResponse {
            try BackendClient.restored(CompletionsResponse(assistant: assistant, token_usage: nil, error: nil), answer: { _ in nil },
                                       text: { try restore.resolve(text: $0, carried: carried) })
        }
        let undecodable = try restored("Code [CODE_h318hm4q7z]")
        #expect(undecodable.assistant == "")
        #expect(throws: UnreadableAnswerError.self) { try undecodable.refuseUnreadable() }
        let none = try restored(nil)
        #expect(none.assistant == nil)
        try none.refuseUnreadable()
    }
}
