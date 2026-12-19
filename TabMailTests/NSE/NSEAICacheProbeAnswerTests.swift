/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// The extension reads a peer's probe answer in the shape the relay sends and the app reads (`AICacheResult`): the
/// summary's texts as stored with their entries inside it (`values`), and the action. Every shared probe vector's
/// answer goes through the extension's reader and must give the record the app keeps for it (the summary fields the
/// extension stages); the cached reply is not staged by the extension, so an answer with only a reply is no hit.
@Suite("NSE AI-cache probe reads the relay's answer shape")
struct NSEAICacheProbeAnswerTests {
    nonisolated static let probeIDs: [String] = DeviceSyncSharedFiles.probeCases.map { $0["id"] as! String }
    static let key = "acc1:INBOX:m1@example.com"

    private static func body(_ answer: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["results": [key: answer]])
    }

    @Test("Every shared probe vector reads as the app keeps it", arguments: probeIDs)
    func vector(id: String) throws {
        let vector = try #require(DeviceSyncSharedFiles.probeCases.first { $0["id"] as? String == id })
        let answer = try #require(vector["answer"] as? [String: Any])
        let kept = try #require(vector["kept"] as? [String: Any])
        let hit = NSEAICacheProbe.hit(in: try Self.body(answer), key: Self.key)
        guard let expected = kept["summary"] as? [String: Any] else {
            // No summary and (in the shared vectors) no action: nothing for the extension to stage.
            #expect(hit == nil)
            return
        }
        let read = try #require(hit)
        let reminder = expected["reminder"] as? [String: Any]
        #expect(read.summaryBlurb == expected["blurb"] as? String, "blurb")
        #expect(read.summaryTodos == expected["todos"] as? String, "todos")
        #expect(read.reminderDate == reminder?["date"] as? String, "reminder date")
        #expect(read.reminderTime == reminder?["time"] as? String, "reminder time")
        #expect(read.reminderContent == reminder?["content"] as? String, "reminder content")
        #expect(read.values == PrivacyValues(parsed: expected["values"]), "values")
        #expect(read.actionTag == nil, "action")
    }

    @Test("The action is read from `action`, with or without a summary")
    func action() throws {
        let alone = try #require(NSEAICacheProbe.hit(in: try Self.body(["action": "reply"]), key: Self.key))
        #expect(alone.actionTag == "reply")
        #expect(alone.summaryBlurb == nil)
        let both = try #require(NSEAICacheProbe.hit(
            in: try Self.body(["summary": ["blurb": "A plain summary.", "values": []], "action": "none"]), key: Self.key))
        #expect(both.actionTag == "none")
        #expect(both.summaryBlurb == "A plain summary.")
    }

    @Test("No answer for the key, or an answer with neither a summary nor an action, is no hit")
    func noHit() throws {
        #expect(NSEAICacheProbe.hit(in: try JSONSerialization.data(withJSONObject: ["results": [:]]), key: Self.key) == nil)
        #expect(NSEAICacheProbe.hit(in: try Self.body(["reply": "A plain reply.", "replyValues": []]), key: Self.key) == nil)
        #expect(NSEAICacheProbe.hit(in: Data("not json".utf8), key: Self.key) == nil)
    }

    @Test("The banner shows the summary with its hidden values; the staged text keeps the tokens")
    func bannerShowsValues() throws {
        let vector = try #require(DeviceSyncSharedFiles.probeCases.first { $0["id"] as? String == "summary-with-entries" })
        let answer = try #require(vector["answer"])
        let hit = try #require(NSEAICacheProbe.hit(in: try Self.body(answer), key: Self.key))
        #expect(hit.summaryBlurb == "Your code is [CODE_a1b2c3d4e5].")
        #expect(hit.shown(hit.summaryBlurb) == "Your code is 482193.")
        #expect(PrivacyValues(json: hit.values.json) == hit.values)
    }
}
