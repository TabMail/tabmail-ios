/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// The answer of one tool run, written by the task that runs it.
@MainActor
private final class ToolAnswer {
    var text: String?
    var error: (any Error)?
    var isDone: Bool { text != nil || error != nil }
}

/// No agent tool refuses a re-run: asked to reply to, or forward, an email it has
/// just replied to or forwarded, the agent opens compose again. A user may reply
/// twice, for example to add something they forgot.
///
/// `.processGlobalState`: the tools read the process-wide demo mode, which each
/// test pins to off.
@Suite("An agent reply or forward re-run on the same email opens compose again", .serialized, .processGlobalState)
@MainActor
struct ComposeToolRerunTests {

    private func makeContext() throws -> (ToolContext, DatabaseQueue, MockChatIdTranslator, AgentToolRouter) {
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        let router = AgentToolRouter()
        return (ToolContext(db: db, translator: translator, router: router), db, translator, router)
    }

    /// Runs `body` with demo mode off, and puts the previous mode back after.
    private func withNormalMode(_ body: () async throws -> Void) async throws {
        let prior = DemoModeStore.shared.isActive
        DemoModeStore.shared.isActive = false
        defer { DemoModeStore.shared.isActive = prior }
        try await body()
    }

    /// Waits, on a monotonic clock, until `condition` holds or the time runs out.
    private func waitUntil(timeout seconds: Double = 2.0, _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        while clock.now < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    /// Marks the original as a sent reply or forward marks it.
    private func markOriginal(_ headerId: String, column: String, in db: DatabaseQueue) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET \(column) = 1 WHERE id = ?", arguments: [headerId])
        }
    }

    /// Runs the tool from the inbox chat, then plays the compose window's life as
    /// the app does: the inbox's pill takes the request (`takeCompose(for:)`),
    /// `ComposeView` appears, the user sends (or closes it, as `outcome` says), and
    /// the window closes. The tool must answer `outcome`.
    /// Returns the compose request it opened, or nil when it opened none.
    private func runAndClose(
        _ tool: any AgentTool,
        _ arguments: [String: JSONValue],
        router: AgentToolRouter,
        outcome: ComposeOutcome = .sent
    ) async -> AgentToolRouter.ComposeRequest? {
        let answer = ToolAnswer()
        let task = Task { @MainActor in
            do {
                answer.text = try await tool.execute(arguments: arguments, invocation: ComposeTestOrigin.invocation)
            } catch {
                answer.error = error
            }
        }
        var taken: AgentToolRouter.ComposeRequest?
        let settled = await waitUntil {
            taken = taken ?? router.takeCompose(for: ComposeTestOrigin.inboxHost)
            return taken != nil || answer.isDone
        }
        guard settled, let request = taken else {
            task.cancel()
            Issue.record("No compose opened; the tool answered: \(answer.text ?? "nothing")")
            return nil
        }
        router.composePresentationDidBegin()
        request.onOutcome(outcome)
        router.composePresentationDidEnd()
        guard await waitUntil({ answer.isDone }) else {
            task.cancel()
            Issue.record("The tool did not answer after its compose was sent")
            return request
        }
        let text = answer.text ?? ""
        let expected = outcome.describeForLLM
        #expect(text == expected, "the tool answered: \(text)")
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

        try await withNormalMode {
            for attempt in 1...2 {
                let request = await runAndClose(tool, ["unique_id": .int(31)], router: router)
                let mode = request?.mode
                let replyToId = request?.replyTo?.id
                #expect(mode == .reply, "reply \(attempt) must open a reply compose")
                #expect(replyToId == header.id, "reply \(attempt) must answer the same email")
                // A sent reply marks the original replied (`markOriginalAtQueue`).
                try markOriginal(header.id, column: "isReplied", in: db)
            }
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

        try await withNormalMode {
            for attempt in 1...2 {
                let request = await runAndClose(tool, arguments, router: router)
                let mode = request?.mode
                let replyToId = request?.replyTo?.id
                #expect(mode == .forward, "forward \(attempt) must open a forward compose")
                #expect(replyToId == header.id, "forward \(attempt) must forward the same email")
                // A sent forward marks the original forwarded (`markOriginalAtQueue`).
                try markOriginal(header.id, column: "isForwarded", in: db)
            }
        }
    }

    @Test("A second agent forward of the same email, closed without sending, opens compose and reports it closed")
    func secondForwardClosedReportsClosed() async throws {
        let (ctx, db, translator, router) = try makeContext()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let header = try TestDatabase.insertMessageHeader(db, messageId: "msgRerun3", subject: "Hi", rfc822MessageId: "rfc-rerun-3")
        await translator.seed(header.id, as: 33)
        let tool = EmailForwardTool(context: ctx)
        let arguments: [String: JSONValue] = [
            "unique_id": .int(33),
            "to": .array([.string("someone@example.com")]),
            "body": .string("For you.")
        ]

        try await withNormalMode {
            let first = await runAndClose(tool, arguments, router: router)
            let firstOpened = first != nil
            #expect(firstOpened, "the first forward must open compose")
            try markOriginal(header.id, column: "isForwarded", in: db)
            let second = await runAndClose(tool, arguments, router: router, outcome: .cancelled)
            let mode = second?.mode
            #expect(mode == .forward, "the second forward must open a forward compose")
        }
    }
}
