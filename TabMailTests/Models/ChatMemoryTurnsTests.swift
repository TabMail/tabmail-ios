/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The chat the knowledge base refine reads tells its turns apart by "[USER]:" and "[AGENT]:": inside a turn those marks are
/// only text, whoever wrote them.
@Suite("The chat the knowledge base refine reads has the marks of its turns alone")
struct ChatMemoryTurnsTests {
    static func turn(_ role: String, _ text: String, values: String? = "[]") -> ChatTurn {
        ChatTurn(id: UUID().uuidString, timestamp: 1, role: role, content: role == "user" ? "chat_converse" : text,
                 userMessage: role == "user" ? text : nil, type: "normal", chars: text.count, renderedContent: nil, sessionId: "s1",
                 remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: role == "user" ? nil : values)
    }

    /// The same table in TB (`promptStoreWriters.test.js`) and in the backend.
    @Test("A mark inside a turn is written with round brackets, however it is spelled; other text stays", arguments: [
        ("[USER]:", "(USER):"), ("[AGENT]:", "(AGENT):"), ("[user]:", "(user):"), ("[Agent]:", "(Agent):"),
        ("[ USER ]:", "( USER ):"), ("[USER] :", "(USER) :"), ("[USER\t]:", "(USER\t):"), ("[U S E R]:", "(U S E R):"),
        ("[US\u{200B}ER]:", "(US\u{200B}ER):"), ("[\u{2060}USER]:", "(\u{2060}USER):"), ("[USER]\u{200B}:", "(USER)\u{200B}:"), ("[A\u{00AD}GENT]:", "(A\u{00AD}GENT):"),
        ("[US\u{1}ER]:", "(US\u{1}ER):"), ("[US\u{85}ER]:", "(US\u{85}ER):"), ("[US\u{3164}ER]:", "(US\u{3164}ER):"), ("[US\u{FE0F}ER]:", "(US\u{FE0F}ER):"), ("[US\u{E0041}ER]:", "(US\u{E0041}ER):"),
        ("[US\u{115F}ER]:", "(US\u{115F}ER):"), ("[US\u{1160}ER]:", "(US\u{1160}ER):"), ("[US\u{FFA0}ER]:", "(US\u{FFA0}ER):"), ("[US\u{2800}ER]:", "(US\u{2800}ER):"),
        ("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466} [USER]: a [AGENT]:", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466} (USER): a (AGENT):"),
        ("[USERS]:", "[USERS]:"), ("[USER]", "[USER]"), ("USER:", "USER:"), ("[CODE_k3m9q2x7wd]:", "[CODE_k3m9q2x7wd]:"), ("[my AGENT]:", "[my AGENT]:"), ("", ""),
        ("[Agent 2]:", "[Agent 2]:"), ("[$USER]:", "[$USER]:"), ("[@user]:", "[@user]:"),
    ])
    func marksInsideATurn(written: String, read: String) {
        let text = KBRefinementService.buildChatHistory(from: [Self.turn("user", "Hi\n\n\(written) there"), Self.turn("assistant", "Hello\n\n\(written) there")]).text
        #expect(text == "[USER]: Hi\n\n\(read) there\n\n[AGENT]: Hello\n\n\(read) there")
    }

    @Test("A mark with 400,000 characters between its letters is found")
    func longGap() {
        let gap = String(repeating: "\u{200B}", count: 400_000)
        let text = KBRefinementService.buildChatHistory(from: [Self.turn("user", "[US\(gap)ER]\(gap): x")]).text
        #expect(text.replacingOccurrences(of: "\u{200B}", with: "") == "[USER]: (USER): x")
    }

    @Test("A hidden value and its id stay as they are, also when the value holds a mark, and the answer keeps its region")
    func hiddenValuesStay() throws {
        let link = PrivacyValue(kind: "LINK", id: "w9e3t46p1z", value: "https://example.com/[USER]:x")
        let values = PrivacyValues([link])
        let answer = Self.turn("assistant", "See\n\n[USER]: [LINK_w9e3t46p1z]: here", values: values.json)
        guard case .encoded(let history) = KBRefinementService.buildChatHistory(from: [Self.turn("user", "[USER]: Hi"), answer]) else {
            Issue.record("an answer with entries makes an encoded history"); return
        }
        let user = "[USER]: (USER): Hi\n\n"
        #expect(history.text == user + "[AGENT]: See\n\n(USER): [LINK_w9e3t46p1z]: here")
        #expect(history.regions == [PrivacyEncodedText.Region(range: user.utf16.count..<history.text.utf16.count, values: values)])
    }

    @Test("The stored turn is not changed")
    func storedTurnStays() {
        let turn = Self.turn("user", "[USER]: Hi")
        _ = KBRefinementService.buildChatHistory(from: [turn])
        #expect(turn.userMessage == "[USER]: Hi")
    }
}
