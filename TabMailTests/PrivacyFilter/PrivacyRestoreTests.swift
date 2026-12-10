/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

struct PrivacyRestoreTests {
    static let code = PrivacyPlaceholder(kind: "CODE", tag: "h318h", site: nil)
    static let other = PrivacyPlaceholder(kind: "CODE", tag: "k2m9q", site: nil)

    /// A context holding `originals`, as the filter would leave it.
    static func context(_ originals: [String: PrivacyPlaceholder]) throws -> PrivacyFilterContext {
        let context = PrivacyFilterContext(config: try PrivacyFilterConfigTests.bundledConfig())
        try context.transaction { map in
            for (original, placeholder) in originals {
                map.byOriginal[Array(original.utf16)] = placeholder
                map.tags.insert(placeholder.tag)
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
        #expect(try restore.restore(text: "Code \(Self.code.text)", carried: carried, projections: ["Code \(Self.code.text)"]) == "Code 482193")
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(text: "Code \(Self.code.text)", carried: carried, projections: ["Code [CODE_zz9zz]"])
        }
    }

    /// A decoded string is checked on its own: an escape in the raw answer that decodes into a tag-shaped run is
    /// unresolved, and a resolved one is filled.
    @Test func aDecodedStringIsCheckedAndFilled() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let restore = try Self.restore()
        let raw = #"{"summary": "[CODE_zz9zz]"}"#
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try restore.restore(decoded: "[CODE_zz9zz]", answer: raw, carried: carried)
        }
        let filled = try restore.restore(decoded: "Code \(Self.code.text)", answer: #"{"summary": "Code \#(Self.code.text)"}"#, carried: carried)
        #expect(filled == "Code 482193")
    }

    /// A JSON tree's keys are the reader's structure: checked, never filled.
    @Test func aJSONKeyIsNotFilled() throws {
        let context = try Self.context(["482193": Self.code])
        let carried = try PrivacyRestore.Carried([Self.code], context: context)
        let object: [String: Any] = [Self.code.text: ["Code \(Self.code.text)"]]
        let restored = try Self.restore().restore(jsonObject: object, answer: "", carried: carried)
        let wanted: [String: Any] = [Self.code.text: ["Code 482193"]]
        #expect((restored as? NSDictionary) == (wanted as NSDictionary))
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try Self.restore().restore(jsonObject: ["[CODE_zz9zz]": 1], answer: "", carried: carried)
        }
    }

    /// The trim needs a carried token: a request that carried nothing keeps a cut-looking end.
    @Test func theTrimNeedsACarriedTokenStart() throws {
        let restore = try Self.restore()
        #expect(restore.trimCutToken("Code [CODE_h3", carried: []) == "Code [CODE_h3")
        #expect(restore.trimCutToken("Code [CODE_h3", carried: [Self.code]) == "Code ")
        #expect(restore.trimCutToken("Code [CODE_k2", carried: [Self.code]) == "Code [CODE_k2")
        #expect(restore.trimCutToken("Code \(Self.code.text)", carried: [Self.code]) == "Code \(Self.code.text)")
    }
}
