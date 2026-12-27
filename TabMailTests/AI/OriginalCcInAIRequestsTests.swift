/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A reply the AI writes on its own knows who was copied on the email (ios#1180), as Thunderbird's does:
/// `related_cc` is the email's stored Cc line, whole, from every producer of an AI Suggestion. The
/// email's Bcc never leaves the app with it. Until the person has answered a text that names an
/// email's recipients, `related_cc` stays empty.
///
/// `.processGlobalState`: the AI opt-out flag and `AppDatabase.shared` are process-wide.
@Suite("Who an email was copied to reaches the reply's request", .serialized, .processGlobalState)
struct OriginalCcInAIRequestsTests {
    typealias Caller = AITextMessageCallerTests

    /// Who asks for an AI Suggestion.
    enum Producer: CaseIterable, Sendable {
        case queue, openedEmail, recompute
    }

    static let copied = "\"Poe, Dana\" <dana@example.com>, lee@example.com"
    static let blind = "hidden@example.com"
    /// Far more people than any screen shows.
    static let many = (1...600).map { "Person \($0) <person\($0)@example.com>" }.joined(separator: ", ")

    @Test("Each producer sends the Cc line as stored, however long, and never the Bcc",
          arguments: Producer.allCases, [copied, "", many])
    func ccIsSentWhole(_ producer: Producer, cc: String) async throws {
        try await expectReply(from: producer, cc: cc, tells: cc) { AITestSetting.set(aiOff: false) }
    }

    @Test("Until the text that names recipients is answered, each producer asks for the reply without the Cc line",
          arguments: Producer.allCases)
    func ccWaitsForTheAnswer(_ producer: Producer) async throws {
        try await expectReply(from: producer, cc: Self.copied, tells: "") {
            AITestSetting.setRecipientsTextUnanswered()
        }
    }

    /// Asks `producer` for the reply to an email copied to `cc`, with the AI setting as `setting`
    /// leaves it, and checks the one request: `related_cc` is `told`, all else is as always.
    private func expectReply(
        from producer: Producer, cc: String, tells told: String, setting: () -> Void
    ) async throws {
        try await AITestSetting.with(aiOff: false) {
            setting()
            #expect(!AIService.isAIOff, "control: AI is on")
            let fixture = try Caller.Fixture(summarized: true, cc: cc, bcc: Self.blind)
            let backend = Caller.Backend()
            defer { backend.close(); fixture.close() }

            switch producer {
            case .queue:
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                let retry = await queue.executeJobForTesting(
                    ActiveAIQueue.AIJob(headerId: fixture.header.id, accountId: "acc1", jobType: .reply),
                    message: fixture.header, plainText: "Can you send the budget?", account: fixture.account,
                    target: fixture.target, aiService: backend.service)
                #expect(!retry)
            case .openedEmail:
                await AccountManager.shared.processMessage(
                    fixture.header, body: try fixture.body, account: fixture.account,
                    target: fixture.target, prompts: await .current(), aiService: backend.service)
                // The direct path runs detached; wait for its write, bounded.
                let deadline = Date().addingTimeInterval(20)
                while try fixture.row()?.replyTextMessage == nil, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
            case .recompute:
                let suggestion = await ComposeView.recomputedReply(
                    for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                    aiService: backend.service, dbPool: AppDatabase.dbPool)
                #expect(suggestion != nil)
            }

            let bodies = backend.http.recordedCalls().compactMap(\.body)
                .filter { Caller.Backend.prompt($0) == "system_prompt_compose" }
            #expect(bodies.count == 1, "one reply was asked for")
            guard bodies.count == 1 else { return }
            let request = try #require(try JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
            let messages = try #require(request["messages"] as? [[String: Any]])
            let sent = try #require(messages.first)
            #expect(sent["related_cc"] as? String == told)
            #expect(sent["related_to"] as? String == "acc1@example.com")
            #expect(sent["recipients_formatted"] as? String == "To: Sender <sender@example.com>\nCc: acc1@example.com",
                    "who the reply goes to is as before")
            let wire = String(decoding: bodies[0], as: UTF8.self)
            #expect(!wire.contains(Self.blind))
            if told.isEmpty { #expect(!wire.contains("dana@example.com"), "nowhere else in the request either") }
            #expect(try fixture.row()?.cachedReply == Caller.replyBody, "the reply is stored")
        }
    }
}
