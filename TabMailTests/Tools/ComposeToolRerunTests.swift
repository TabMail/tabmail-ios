/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// No agent tool refuses a re-run: asked to reply to, or forward, an email it has
/// just replied to or forwarded, the agent opens compose again. A user may reply
/// twice, for example to add something they forgot.
@Suite("An agent reply or forward re-run on the same email opens compose again")
@MainActor
struct ComposeToolRerunTests {

    private func makeContext() throws -> (ToolContext, DatabaseQueue, MockChatIdTranslator, AgentToolRouter) {
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        let router = AgentToolRouter()
        return (ToolContext(db: db, translator: translator, router: router), db, translator, router)
    }

    private func waitForPendingCompose(
        on router: AgentToolRouter,
        timeout seconds: Double = 2.0
    ) async -> AgentToolRouter.ComposeRequest? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let request = router.pendingCompose { return request }
            await Task.yield()
        }
        return router.pendingCompose
    }

    /// Runs the tool, then sends from the compose it opens, as the user would.
    /// Returns the compose request it opened, or nil when it opened none.
    private func runAndSend(
        _ tool: any AgentTool,
        _ arguments: [String: JSONValue],
        router: AgentToolRouter
    ) async throws -> AgentToolRouter.ComposeRequest? {
        let task = Task { @MainActor () -> String in
            try await tool.execute(arguments: arguments)
        }
        guard let request = await waitForPendingCompose(on: router) else {
            let refused = try await task.value
            Issue.record("No compose opened; the tool answered: \(refused)")
            return nil
        }
        request.onOutcome(.sent)
        let result = try await task.value
        #expect(result.contains("sent successfully"), "the tool answered: \(result)")
        // The compose window closes, as the hosting view does on dismissal.
        router.pendingCompose = nil
        router.resetComposeQueueForTesting()
        return request
    }

    @Test("A second agent reply to the same email opens compose after the first was sent")
    func secondReplyOpensCompose() async throws {
        let (ctx, db, translator, router) = try makeContext()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let header = try TestDatabase.insertMessageHeader(db, messageId: "msgRerun1", subject: "Hi", rfc822MessageId: "rfc-rerun-1")
        await translator.seed(header.id, as: 31)
        let tool = EmailReplyTool(context: ctx)

        for attempt in 1...2 {
            let request = try await runAndSend(tool, ["unique_id": .int(31)], router: router)
            let mode = request?.mode
            let replyToId = request?.replyTo?.id
            #expect(mode == .reply, "reply \(attempt) must open a reply compose")
            #expect(replyToId == header.id, "reply \(attempt) must answer the same email")
        }
    }

    @Test("A second agent forward of the same email opens compose after the first was sent")
    func secondForwardOpensCompose() async throws {
        let (ctx, db, translator, router) = try makeContext()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let header = try TestDatabase.insertMessageHeader(db, messageId: "msgRerun2", subject: "Hi", rfc822MessageId: "rfc-rerun-2")
        await translator.seed(header.id, as: 32)
        let tool = EmailForwardTool(context: ctx)
        // An explicit body: the tool opens compose without asking the AI to write one.
        let arguments: [String: JSONValue] = [
            "unique_id": .int(32),
            "to": .array([.string("someone@example.com")]),
            "body": .string("For you.")
        ]

        for attempt in 1...2 {
            let request = try await runAndSend(tool, arguments, router: router)
            let mode = request?.mode
            let replyToId = request?.replyTo?.id
            #expect(mode == .forward, "forward \(attempt) must open a forward compose")
            #expect(replyToId == header.id, "forward \(attempt) must forward the same email")
        }
    }
}
