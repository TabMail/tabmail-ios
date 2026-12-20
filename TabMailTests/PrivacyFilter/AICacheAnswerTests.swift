/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A device's answer to another device's AI-cache probe, built from one stored row: each text goes as stored, with the
/// entries for the ids it holds, so the asking device reads the values; an entry for a text not sent never leaves.
@Suite("A probe's answer for one row: each text with its own entries")
struct AICacheAnswerTests {
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
    static let door = PrivacyValue(kind: "CODE", id: "h5j7w3c9qz", value: "550123")
    static let card = PrivacyValue(kind: "CODE", id: "p4n8r2t6vy", value: "482913")
    /// The row's entries: one for the blurb, one for the todos, one for the reply.
    static let row = PrivacyValues([gate, door, card])

    static func answer(blurb: String? = "Gate [CODE_k3m9q2x7wd].", todos: String? = "• Open door [CODE_h5j7w3c9qz]",
                       reminderContent: String? = nil, action: String? = "reply",
                       reply: String? = "Use [CODE_p4n8r2t6vy].") -> AICacheResult? {
        AICacheAnswer.result(blurb: blurb, todos: todos, reminderDate: nil, reminderTime: nil,
                             reminderContent: reminderContent, action: action, reply: reply, values: row)
    }

    @Test("The summary carries the entries of its blurb and todos, the reply carries its own, and neither carries the other's")
    func eachTextCarriesItsOwnEntries() throws {
        let result = try #require(Self.answer())
        #expect(result.summary?.blurb == "Gate [CODE_k3m9q2x7wd].", "the text goes as stored")
        #expect(result.summary?.values == PrivacyValues([Self.gate, Self.door]))
        #expect(result.reply == "Use [CODE_p4n8r2t6vy].")
        #expect(result.replyValues == PrivacyValues([Self.card]))
        #expect(result.action == "reply")
    }

    @Test("A reminder's id carries its entry in the summary")
    func reminderCarriesItsEntry() throws {
        let result = try #require(Self.answer(todos: nil, reminderContent: "Pay with [CODE_p4n8r2t6vy]", reply: nil))
        #expect(result.summary?.values == PrivacyValues([Self.gate, Self.card]))
    }

    @Test("A text not asked for goes with no entries of its own")
    func unaskedTextLeavesNoEntries() throws {
        let summaryOnly = try #require(Self.answer(action: nil, reply: nil))
        #expect(summaryOnly.reply == nil)
        #expect(summaryOnly.replyValues == .empty, "no entry for the reply leaves when no reply is sent")
        #expect(summaryOnly.summary?.values == PrivacyValues([Self.gate, Self.door]))

        let replyOnly = try #require(Self.answer(blurb: nil, action: nil))
        #expect(replyOnly.summary == nil)
        #expect(replyOnly.replyValues == PrivacyValues([Self.card]))
    }

    /// The probe handler in `RootView` reads the database inside the view's setup, with no seam short of a running app:
    /// its source, read as text, must give each branch's answer the row's own entries.
    @MainActor
    @Test("The probe handler answers from the header and from the AI cache each with that row's own entries")
    func probeHandlerPassesEachRowsEntries() throws {
        let source = try PrivacySingleShotCallerTests.source("TabMail/Views/RootView.swift")
        let start = try #require(source.range(of: "aiCacheProbeHandler = {"))
        let end = try #require(source.range(of: "return results", range: start.upperBound..<source.endIndex))
        let handler = String(source[start.lowerBound..<end.upperBound])
        #expect(handler.components(separatedBy: "AICacheAnswer.result(").count - 1 == 2, "control: both branches build the answer with the one function")
        #expect(handler.components(separatedBy: "values: header.storedPrivacyValues)").count - 1 == 1,
                "the header branch answers with the header's entries")
        #expect(handler.components(separatedBy: "values: cached.storedPrivacyValues)").count - 1 == 1,
                "the AI-cache branch answers with the cache row's entries")
    }

    @Test("A row with no text to send answers nothing; an empty reply is not sent")
    func nothingToSendIsNil() {
        #expect(Self.answer(blurb: nil, action: nil, reply: nil) == nil)
        #expect(Self.answer(blurb: nil, action: nil, reply: "") == nil)
        let actionOnly = Self.answer(blurb: nil, reply: "")
        #expect(actionOnly?.action == "reply", "control: the action alone still answers")
        #expect(actionOnly?.reply == nil)
    }
}
