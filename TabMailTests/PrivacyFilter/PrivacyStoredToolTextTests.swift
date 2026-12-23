/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Stored AI text in the knowledge-base tools: a tool stores the model's own form of its text argument, and a
/// delete matches the user's words against each stored line as it reads decoded.
@Suite("Stored AI text in the knowledge-base tools")
struct PrivacyStoredToolTextTests {
    private static let code = PrivacyValue(kind: "CODE", id: "a1b2c3d4e5", value: "482193")
    private static let kb = PrivacyEncodedText(text: "- Door code [CODE_a1b2c3d4e5]\n- Prefers short replies", values: PrivacyValues([code]))

    @Test("A delete given the decoded words removes the stored line that reads that way")
    func deleteMatchesDecoded() {
        let updated = KBPatchApplier.entry(in: Self.kb, matching: "Door code 482193").flatMap { KBPatchApplier.removing($0, from: Self.kb)?.text }
        #expect(updated == "- Prefers short replies")
    }

    @Test("A delete given the stored id form matches nothing: lines are compared as they read")
    func deleteNeverMatchesTheIdForm() {
        let updated = KBPatchApplier.entry(in: Self.kb, matching: "Door code [CODE_a1b2c3d4e5]").flatMap { KBPatchApplier.removing($0, from: Self.kb)?.text }
        #expect(updated == nil)
    }

    @Test("A delete of a line with no ids leaves every stored id in place")
    func deleteKeepsOtherLinesStored() {
        let updated = KBPatchApplier.entry(in: Self.kb, matching: "Prefers short replies").flatMap { KBPatchApplier.removing($0, from: Self.kb)?.text }
        #expect(updated == "- Door code [CODE_a1b2c3d4e5]")
    }

    @Test("A call whose chain hid nothing stores the argument as given, with no entries")
    func unflaggedCallStoresRestored() throws {
        let stored = try ToolInvocation.noninteractive.storedArgument("statement", restored: "Door code 482193")
        #expect(stored == PrivacyEncodedText(text: "Door code 482193", values: .empty))
    }

    @Test("A flagged call stores the model's own form with its entries, never the restored text")
    func flaggedCallStoresModelForm() throws {
        let modelForm = PrivacyEncodedText(text: "Door code [CODE_a1b2c3d4e5]", values: PrivacyValues([Self.code]))
        let invocation = ToolInvocation.noninteractive.with(forwardedArguments: nil, stored: ["statement": modelForm])
        #expect(try invocation.storedArgument("statement", restored: "Door code 482193") == modelForm)
    }

    @Test("A flagged call without the argument's model form is refused, never stored restored")
    func flaggedCallWithoutModelFormThrows() {
        let invocation = ToolInvocation.noninteractive.with(forwardedArguments: nil, stored: [:])
        #expect(throws: PrivacyFilterError.self) { try invocation.storedArgument("statement", restored: "Door code 482193") }
    }
}
