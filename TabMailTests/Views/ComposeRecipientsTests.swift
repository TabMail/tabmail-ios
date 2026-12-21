/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The compose's To, Cc and Bcc fields (ADR-IOS-092). Every change the compose
/// makes goes through `ComposeDraftGuards.Recipients`, so these tests check
/// that each change lands in the field it names and nowhere else: a Bcc
/// recipient that reached To or Cc would be shown to everyone the message goes to.
@Suite("Compose recipient fields keep each role's recipients")
struct ComposeRecipientsTests {
    typealias Role = ComposeDraftGuards.RecipientRole

    /// Fields that each hold their own address and text, so a change that
    /// lands in the wrong field shows.
    private static let start = ComposeDraftGuards.Recipients(
        to: .init(tokens: ["to@example.com"]),
        cc: .init(tokens: ["cc@example.com"]),
        bcc: .init(tokens: ["bcc@example.com"]))

    /// Expects `result` to differ from `start` only in `role`'s field.
    private static func expectOnly(_ role: Role, changed result: ComposeDraftGuards.Recipients,
                                   _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for other in Role.allCases where other != role {
            #expect(result[other] == start[other], "\(label): \(other) changed", sourceLocation: sourceLocation)
        }
        #expect(result[role] != start[role], "\(label): \(role) unchanged", sourceLocation: sourceLocation)
    }

    @Test("Each role reads and writes its own field", arguments: Role.allCases)
    func subscriptRoles(role: Role) {
        var value = Self.start
        value[role].tokens.append("new@example.com")
        Self.expectOnly(role, changed: value, "subscript")
        #expect(value[role].tokens.last == "new@example.com")
    }

    @Test("Typing, a contact pick, a fill and an AI edit change only the field they name", arguments: Role.allCases)
    func changesLandInTheirField(role: Role) {
        let typed = Self.start.committing("new@example.com,", typing: "", to: role)
        Self.expectOnly(role, changed: typed, "typing")
        #expect(typed[role].tokens.last == "new@example.com")

        let picked = Self.start.picking("new@example.com", name: "New", to: role)
        Self.expectOnly(role, changed: picked, "pick")
        #expect(picked[role].tokens.last == "new@example.com")
        #expect(picked[role].displayNames["new@example.com"] == "New")

        let entry = RecipientEntry("new@example.com, leftover")
        let filled: ComposeDraftGuards.Recipients
        switch role {
        case .to: filled = Self.start.filling(to: entry)
        case .cc: filled = Self.start.filling(cc: entry)
        case .bcc: filled = Self.start.filling(bcc: entry)
        }
        Self.expectOnly(role, changed: filled, "fill")
        #expect(filled[role].tokens == ["new@example.com"])
        #expect(filled[role].rejected == ["leftover"])
        #expect(filled[role].input.isEmpty)

        let delta = RecipientEntryTests.delta(add: ["new@example.com"], remove: ["*"])
        let edited: ComposeDraftGuards.Recipients
        switch role {
        case .to: edited = Self.start.applying(to: delta, cc: nil, bcc: nil)
        case .cc: edited = Self.start.applying(to: nil, cc: delta, bcc: nil)
        case .bcc: edited = Self.start.applying(to: nil, cc: nil, bcc: delta)
        }
        Self.expectOnly(role, changed: edited, "AI edit")
        #expect(edited[role].tokens == ["new@example.com"])
    }

    /// An AI edit that adds someone the field already holds, spelled in another case, with a name:
    /// the field keeps its one token, and the name is kept under it, where the chip and the card
    /// read it (ios#1179). A new address keeps its own spelling and name (control).
    @Test("An AI add of a held address in another case keeps the name under the field's own token",
          arguments: Role.allCases)
    func readdInAnotherCaseKeepsTheName(role: Role) throws {
        let held = try #require(Self.start[role].tokens.first)
        let delta = RecipientDelta(
            adds: RecipientEntry(["\"Dana Roe\" <\(held.uppercased())>", "\"New Person\" <New@example.com>"]),
            removes: [])
        let edited: ComposeDraftGuards.Recipients
        switch role {
        case .to: edited = Self.start.applying(to: delta, cc: nil, bcc: nil)
        case .cc: edited = Self.start.applying(to: nil, cc: delta, bcc: nil)
        case .bcc: edited = Self.start.applying(to: nil, cc: nil, bcc: delta)
        }
        Self.expectOnly(role, changed: edited, "AI edit")
        #expect(edited[role].tokens == [held, "New@example.com"], "one token for the held address, as the field spells it")
        #expect(edited[role].displayNames == [held: "Dana Roe", "New@example.com": "New Person"],
                "each name is kept under the token the field holds: \(edited[role].displayNames)")
    }

    /// The field holds the address in mixed case, with a name; the edit spells it in lower case
    /// with another name: still one token, as the field spells it, now with the edit's name
    /// (ios#1179). Matching must ignore case on the field's side too, or the person is added twice.
    @Test("An AI add of a mixed-case held address in lower case keeps one token and gives it the edit's name")
    func readdOfAMixedCaseTokenKeepsOneToken() {
        var field = ComposeDraftGuards.RecipientField(tokens: ["Dana@Example.com", "to@example.com"])
        field.displayNames["Dana@Example.com"] = "Dana"
        let delta = RecipientDelta(adds: RecipientEntry(["\"Dana Roe\" <dana@example.com>"]), removes: [])
        let edited = ComposeDraftGuards.applying(delta, to: field)
        #expect(edited.tokens == ["Dana@Example.com", "to@example.com"], "one token, in the field's spelling: \(edited.tokens)")
        #expect(edited.displayNames == ["Dana@Example.com": "Dana Roe"], "the edit's name, under that token: \(edited.displayNames)")
    }

    /// Text that names no address is kept as a rejected entry of the field it
    /// was given to, saved there, and refuses Send until the user edits it.
    @Test("A commit and an AI add keep text that names no address in their field, and a tap edits it",
          arguments: Role.allCases)
    func rejectedTextStaysInItsField(role: Role) {
        func stored(_ value: ComposeDraftGuards.Recipients) -> [String] {
            let all = value.stored
            return role == .to ? all.to : role == .cc ? all.cc : all.bcc
        }
        let typed = Self.start.committing("bob,", typing: "", to: role)
        Self.expectOnly(role, changed: typed, "typing")
        #expect(typed[role].tokens == Self.start[role].tokens)
        #expect(typed[role].rejected == ["bob"])
        #expect(stored(typed) == Self.start[role].tokens + ["bob"])

        let delta = RecipientDelta(adds: RecipientEntry("Jane"), removes: [])
        #expect(!delta.isEmpty)
        let edited: ComposeDraftGuards.Recipients
        switch role {
        case .to: edited = Self.start.applying(to: delta, cc: nil, bcc: nil)
        case .cc: edited = Self.start.applying(to: nil, cc: delta, bcc: nil)
        case .bcc: edited = Self.start.applying(to: nil, cc: nil, bcc: delta)
        }
        Self.expectOnly(role, changed: edited, "AI add")
        #expect(edited[role].rejected == ["Jane"])
        #expect(stored(edited) == Self.start[role].tokens + ["Jane"])

        for (label, value, text) in [("typing", typed, "bob"), ("AI add", edited, "Jane")] {
            guard case .refused(let message) = value.pendingCommitted.sendRecipients else {
                Issue.record("\(label): Send was not refused")
                continue
            }
            #expect(message.contains(text), "\(label): \(message)")
        }

        let tapped = typed.editingRejected(at: 0, in: role)
        Self.expectOnly(role, changed: tapped, "tap")
        #expect(tapped[role].rejected.isEmpty)
        #expect(tapped[role].input == "bob")
        let fixed = tapped.committing("bob@example.com,", typing: "", to: role)
        #expect(fixed[role].tokens == Self.start[role].tokens + ["bob@example.com"])
        #expect(fixed[role].rejected.isEmpty)
    }

    @Test("A fill keeps display names the field already knows")
    func fillKeepsKnownNames() {
        var value = Self.start
        value.bcc.displayNames["bcc@example.com"] = "Hidden"
        let filled = value.filling(bcc: RecipientEntry(["bcc@example.com", "Other <other@example.com>"]))
        #expect(filled.bcc.displayNames == ["bcc@example.com": "Hidden", "other@example.com": "Other"])
    }

    @Test("Send and a save take each field's own recipients, input text included")
    func sendAndSaveKeepRoles() {
        var value = Self.start
        value.to.input = "to2@example.com"
        value.cc.input = "cc2@example.com"
        value.bcc.input = "bcc2@example.com"
        let stored = value.stored
        #expect(stored.to == ["to@example.com", "to2@example.com"])
        #expect(stored.cc == ["cc@example.com", "cc2@example.com"])
        #expect(stored.bcc == ["bcc@example.com", "bcc2@example.com"])
        let committed = value.pendingCommitted
        #expect(committed.sendRecipients == .send(
            to: ["to@example.com", "to2@example.com"],
            cc: ["cc@example.com", "cc2@example.com"],
            bcc: ["bcc@example.com", "bcc2@example.com"]))
        #expect(committed.stored.bcc == ["bcc@example.com", "bcc2@example.com"])
    }

    @Test("The recipient cap counts every field", arguments: Role.allCases)
    func capCountsEveryField(role: Role) {
        var value = ComposeDraftGuards.Recipients()
        let others = Role.allCases.filter { $0 != role }
        let full = (0..<(SyncConfig.outboxMaxRecipients - 1)).map { "r\($0)@example.com" }
        value[others[0]].tokens = Array(full.prefix(full.count / 2))
        value[others[1]].tokens = Array(full.dropFirst(full.count / 2))
        #expect(value.canAddMore)
        let result = value.committing("a@example.com b@example.com", typing: "", to: role)
        #expect(result[role].tokens == ["a@example.com"])
        #expect(ComposeDraftGuards.trimmedInput(result[role].input) == "b@example.com")
        #expect(result.total == SyncConfig.outboxMaxRecipients)
        #expect(!result.canAddMore)
    }
}
