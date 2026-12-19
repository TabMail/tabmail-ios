/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

struct PrivacyRestoreTests {
    static let code = PrivacyPlaceholder(kind: "CODE", id: "h318hm4q7z", site: nil)
    static let other = PrivacyPlaceholder(kind: "CODE", id: "k2m9qw5r3t", site: nil)

    /// A context holding `originals`, as the filter would leave it.
    static func context(_ originals: [String: PrivacyPlaceholder]) throws -> PrivacyFilterContext {
        let context = PrivacyFilterContext(config: try PrivacyFilterConfigTests.bundledConfig())
        try context.transaction { map in
            for (original, placeholder) in originals {
                map.byOriginal[Array(original.utf16)] = placeholder
                map.ids.insert(placeholder.id)
            }
        }
        return context
    }

    static func restore() throws -> PrivacyRestore {
        try PrivacyRestore(config: try PrivacyFilterConfigTests.bundledConfig())
    }

    /// A carried placeholder the context holds no original for did not come from it: nothing can be filled.
    @Test func aCarriedPlaceholderWithNoOriginalIsRefused() throws {
        let context = try Self.context(["482193": Self.code])
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try PrivacyRestore.Carried([Self.code, Self.other], context: context)
        }
    }

    /// One pass: a restored value spelled like another carried placeholder is not filled again.
    @Test func aRestoredValueIsNotReadAgain() throws {
        let context = try Self.context([Self.other.text: Self.code, "482193": Self.other])
        let carried = try PrivacyRestore.Carried([Self.code, Self.other], context: context)
        let restored = try Self.restore().restore(text: "Value: \(Self.code.text)", carried: carried)
        #expect(restored == "Value: \(Self.other.text)")
    }

    /// A projection of the answer (the caller's normalized form) holding what the answer does not is unresolved.
    @Test func anUnresolvedProjectionRefusesTheAnswer() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let same = try restore.restore(text: "Code \(Self.code.text)", carried: carried, projection: { $0 })
        #expect(same == "Code 482193")
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(text: "Code \(Self.code.text)", carried: carried, projection: { $0 + " [CODE_zz9zzq4r7t]" })
        }
    }

    /// The projection is of the trimmed answer: a cut token the trim drops is not read again through it.
    @Test func theProjectionReadsTheTrimmedAnswer() throws {
        let link = PrivacyPlaceholder(kind: "LINK", id: "k2m9qw5r3t", site: "example.com")
        let context = try Self.context(["https://example.com/start?token=abc123": link])
        let carried = try PrivacyRestore.Carried([link], context: context)
        let restored = try Self.restore().restore(text: "Open [LINK_k2m9qw5r3t exa", carried: carried, projection: { $0 })
        #expect(restored == "Open ")
    }

    /// An answer that was blank before any trim keeps today's empty-answer path: it is returned, not refused.
    @Test func aBlankAnswerWithNothingTrimmedIsReturned() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let empty = try restore.restore(text: "", carried: carried)
        let blank = try restore.restore(text: "  \n", carried: carried)
        #expect(empty == "")
        #expect(blank == "  \n")
    }

    /// The check reads the model form before the fill on every path: an original holding a tag-shaped run is
    /// restored, not refused.
    @Test func anOriginalHoldingAPlaceholderShapeIsRestored() throws {
        let original = "pw[CODE_zz9zzq4r7t]x"
        let context = try Self.context([original: Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let text = try restore.restore(text: "Value: \(Self.code.text)", carried: carried)
        #expect(text == "Value: \(original)")
        let raw = #"{"summary": "Value: [CODE_h318hm4q7z]"}"#
        let decoded = try restore.restore(decoded: "Value: \(Self.code.text)", answer: raw, carried: carried)
        #expect(decoded == "Value: \(original)")
        let tree = try restore.restore(jsonObject: try JSONSerialization.jsonObject(with: Data(raw.utf8)), answer: raw, carried: carried)
        #expect((tree as? NSDictionary) == (["summary": "Value: \(original)"] as NSDictionary))
    }

    /// A decoded string and its raw answer are each checked on their own: an escape that decodes into a tag-shaped
    /// run is caught in the decoded string, and a raw answer holding one where this string does not is caught too.
    @Test func aDecodedStringAndItsRawAnswerAreEachChecked() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let escaped = #"{"summary": "\u005bCODE_zz9zzq4r7t]"}"#
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(decoded: "[CODE_zz9zzq4r7t]", answer: escaped, carried: carried)
        }
        let rawOnly = #"{"summary": "ok", "note": "[CODE_zz9zzq4r7t]"}"#
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(decoded: "ok", answer: rawOnly, carried: carried)
        }
        let raw = #"{"summary": "Code [CODE_h318hm4q7z]"}"#
        let filled = try restore.restore(decoded: "Code \(Self.code.text)", answer: raw, carried: carried)
        #expect(filled == "Code 482193")
    }

    /// A tree's raw answer is checked: an escaped closing bracket decodes into an exact carried spelling, but the raw
    /// text holds the issued tag outside one.
    @Test func aTreesRawAnswerIsChecked() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let raw = #"{"summary": "Code [CODE_h318hm4q7z\u005d"}"#
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        #expect((object as? NSDictionary) == (["summary": "Code \(Self.code.text)"] as NSDictionary))
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try Self.restore().restore(jsonObject: object, answer: raw, carried: carried)
        }
    }

    /// A tree's keys are the reader's structure: never filled, and one holding anything placeholder-like, a carried
    /// placeholder included, refuses the answer. A plain key stays as it is.
    @Test func aJSONKeyHoldingAPlaceholderIsRefused() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let plain = try restore.restore(jsonObject: ["summary": ["Code \(Self.code.text)"]], answer: "", carried: carried)
        #expect((plain as? NSDictionary) == (["summary": ["Code 482193"]] as NSDictionary))
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(jsonObject: [Self.code.text: 1], answer: "", carried: carried)
        }
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(jsonObject: ["[CODE_zz9zzq4r7t]": 1], answer: "", carried: carried)
        }
    }

    /// A tag the scope issued but this request did not carry is still refused in any form: bare in a text answer,
    /// and as a tree's key.
    @Test func aTagIssuedButNotCarriedRefusesTheAnswer() throws {
        let context = try Self.context(["482193": Self.code, "551234": Self.other])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(text: "Code \(Self.code.text), see \(Self.other.id)", carried: carried)
        }
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(jsonObject: [Self.code.id: 1], answer: "", carried: carried)
        }
    }

    /// The trim needs a carried token's start, at the last `[` of the answer.
    @Test func theTrimNeedsACarriedTokenStart() throws {
        let restore = try Self.restore()
        #expect(restore.trimCutToken("Code [CODE_h3", carried: []) == "Code [CODE_h3")
        #expect(restore.trimCutToken("Code [CODE_h3", carried: [Self.code]) == "Code ")
        #expect(restore.trimCutToken("Code [CODE_k2", carried: [Self.code]) == "Code [CODE_k2")
        // A model may write an id's letters in upper case: the cut start is still the carried token's.
        #expect(restore.trimCutToken("Code [CODE_H3", carried: [Self.code]) == "Code ")
        #expect(restore.trimCutToken("Code \(Self.code.text)", carried: [Self.code]) == "Code \(Self.code.text)")
        #expect(restore.trimCutToken("Code \(Self.code.text), again [CODE_h3", carried: [Self.code]) == "Code \(Self.code.text), again ")
    }

}
