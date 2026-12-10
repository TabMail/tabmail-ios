/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The chat view's closed field (ADR-IOS-114 decision 10, amended 2026-12-09), end to end from
/// the backend's answer to the card: the words are a text message to the people of the email, so
/// a recipient change in the answer never reaches the card. "Thanks, CC Priya" asks Sam to cc
/// Priya; the app never adds her.
///
/// It goes through the real request and reader (`AIService.performComposeText`) over a fake
/// backend that answers in the compose edit's form, recipient fields included, which is what the
/// backend sent before it dropped them.
@Suite("The closed field's Send changes no recipient, end to end", .serialized, .processGlobalState)
@MainActor
struct ChatFieldNoRecipientChangeTests {

    @Test("An answer adding Priya to Cc and dropping a To: the card still goes to the suggestion's people alone")
    func strayRecipientChangeFromTheBackendChangesNothing() async throws {
        // AITestSetting.with's body is not Sendable, so a main-actor test sets and restores by hand.
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        do {
            let field = ChatFieldComposeTests()
            let fixture = try await field.fixture()
            let answer = ComposeEditJSON.make(
                response: "Added Priya to Cc.", removeTo: ["recipient@example.com"],
                addCc: [["name": "Priya Example", "email": "priya@example.org"]], subject: "Re: Offsite",
                body: "Hi Sam,\n\nThanks for letting me know. Can you CC Priya?\n\nBest,\nAlex",
                textMessage: "Thanks for letting me know. Can you CC Priya?", changeCommand: "")
            let backend = ComposeTextRequestTests.Backend(assistant: answer)
            let service = ComposeTextRequestTests.service(backend)
            let compose = ChatFieldCompose(context: fixture.ctx, composeText: { mode, words, subject, context in
                try await service.performComposeText(mode, userText: words, subject: subject, context: context)
            })
            let invocation = field.invocation(fixture.header)
            let task = Task { @MainActor in await compose.reply("Thanks, CC Priya", invocation: invocation) }
            let card = try #require(await field.waitForCard(fixture.router), "control: the card opened")
            #expect(backend.requests.count == 1, "control: the backend was asked once")
            #expect(RecipientEntry(card.to).addresses.map { $0.lowercased() } == ["sender@example.com", "recipient@example.com"])
            #expect(card.cc.isEmpty && card.bcc.isEmpty, "no one added: Cc \(card.cc), Bcc \(card.bcc)")
            #expect(card.isReplyAll)
            card.onOutcome(.cancelled)
            _ = await task.value
        }
    }
}
