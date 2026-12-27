/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Invariant (#2036): an AI request that writes for the user is made with the composition rules, the action rules and
/// the knowledge base as they were when it started. A change made while it reads the database reaches the next
/// request, never the one that runs.
///
/// Real: the database and its read, which stands at its first statement until the change is saved; the prompt store,
/// changed through its own edit; the tools and the priority path. Replaced: the model's answer.
@Suite("AI requests use the prompt settings of their start", .serialized, .processGlobalState)
@MainActor
struct AISettingsAtStartTests {

    enum Request: String, CaseIterable, Sendable {
        case emailReply, emailCompose, emailForward, fieldReply, fieldNewEmail, openedEmail, sentEmail
    }

    /// Stands the first statement of a connection, once armed, until it is let go. Armed only after the transaction that
    /// installs it has ended, or its own COMMIT would stand.
    final class HeldRead: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = false
        private var isHolding = false
        private let gate = DispatchSemaphore(value: 0)
        var holding: Bool { lock.withLock { isHolding } }

        func install(on db: Database) {
            db.trace(options: .statement) { [self] _ in
                let first = lock.withLock { () -> Bool in
                    guard armed else { return false }
                    armed = false
                    isHolding = true
                    return true
                }
                if first { _ = gate.wait(timeout: .now() + 30) }
            }
        }

        func arm() { lock.withLock { armed = true } }
        func letGo() { gate.signal() }
    }

    /// What one request carried. The summary of a sent email carries no composition rules; opening an email sends the
    /// knowledge base twice, with its summary and with its reply.
    struct Sent: Sendable { let composition: String?; let knowledge: [String]; let action: String? }

    /// The words added to each setting. Each its own, so that a setting sent in another's place is seen, and plain
    /// words: a code would leave the phone as a placeholder.
    private static let styleWords = "Mention the picnic by the lighthouse"
    private static let knowledgeWords = "The garden club meets every spring"
    private static let ruleWords = "Newsletters about sailing can wait"
    private static let added: [(section: PromptSection, words: String)] = [
        (.writingStyle, styleWords), (.knowledgeBase, knowledgeWords), (.replyRules, ruleWords),
    ]

    final class SentBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Sent] = []
        func add(_ item: Sent) { lock.withLock { items.append(item) } }
        var all: [Sent] { lock.withLock { items } }
    }

    private func reached(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Adds its words to every setting a request reads, as the user's edit in Settings does.
    private func change() async {
        for (section, words) in Self.added {
            let outcome = await PromptStore.shared.edit("settings at start") { try $0.addBullet(words, to: section) }
            #expect(outcome == .saved, "control: the setting was changed")
        }
    }

    private func takeOut() async {
        for (section, words) in Self.added {
            guard let bullet = PromptStore.shared.shown(section).first(where: { $0.text == words }) else { continue }
            _ = await PromptStore.shared.edit("settings at start, cleanup") { try $0.deleteShown(bullet, from: section) }
        }
    }

    /// Starts `request` with the change made while its first database read stands, and again after it.
    @Test("A change while the database is read reaches the next request, not the running one", arguments: Request.allCases)
    func settingsOfTheStart(_ request: Request) async throws {
        let demo = DemoModeStore.shared.isActive
        DemoModeStore.shared.isActive = false
        defer { DemoModeStore.shared.isActive = demo }
        do {
            if request == .openedEmail {
                // An opened email is processed only for a signed-in user.
                try await SignedInUserForTesting.withNobody {
                    try SignedInUserForTesting.signIn("user-a", token: "settings-at-start")
                    try await check(request)
                }
            } else {
                try await check(request)
            }
        } catch {
            await takeOut()
            throw error
        }
        await takeOut()
    }

    private func check(_ request: Request) async throws {
        let running = try await sent(by: request) { await change() }
        for text in ([running.composition, running.action] + running.knowledge).compactMap({ $0 }) {
            #expect(Self.words(in: text) == [], "the settings are those of the start")
        }
        let next = try await sent(by: request) {}
        for text in next.knowledge { #expect(Self.words(in: text) == [Self.knowledgeWords], "the next request has the change") }
        if let rules = next.composition { #expect(Self.words(in: rules) == [Self.styleWords]) }
        if let action = next.action { #expect(Self.words(in: action) == [Self.ruleWords]) }
    }

    /// Which of the added words `text` holds.
    private static func words(in text: String) -> [String] { added.map(\.words).filter { text.contains($0) } }

    /// Runs `request` with its first database read held while `during` runs, and returns what it sent.
    private func sent(by request: Request, during: () async -> Void) async throws -> Sent {
        let hold = HeldRead()
        defer { hold.letGo() }
        if request == .openedEmail { return try await sentByOpening(hold, during: during) }
        if request == .sentEmail { return try await sentBySending(hold, during: during) }

        let box = SentBox()
        let fields = ChatFieldComposeTests()
        let fixture = try await fields.fixture()
        let translator = MockChatIdTranslator()
        await translator.seed(fixture.header.id, as: 31)
        let context = ToolContext(db: fixture.db, translator: translator, router: fixture.router)
        try await fixture.db.write { hold.install(on: $0) }
        hold.arm()

        let edit: EmailReplyTool.ComposeEdit = { context, _, _, _ in
            box.add(Sent(composition: context.compositionPrompt.text, knowledge: [context.kbText.text], action: nil))
            throw InlineEditFailure(message: "The email could not be written.")
        }
        let field = ChatFieldCompose(context: context, composeText: { _, _, _, context in
            box.add(Sent(composition: context.compositionPrompt.text, knowledge: [context.kbText.text], action: nil))
            throw InlineEditFailure(message: "The email could not be written.")
        })
        let invocation = ComposeTestOrigin.invocation
        let people: JSONValue = .array([.string("pat@example.com")])
        let words: JSONValue = .string("Say Friday works")
        let run = Task { @MainActor in
            switch request {
            case .emailReply:
                _ = try? await EmailReplyTool(context: context, composeEdit: edit)
                    .execute(arguments: ["unique_id": .int(31), "request": words], invocation: invocation)
            case .emailCompose:
                _ = try? await EmailComposeTool(context: context, composeEdit: edit)
                    .execute(arguments: ["to": people, "request": words], invocation: invocation)
            case .emailForward:
                _ = try? await EmailForwardTool(context: context, composeEdit: edit)
                    .execute(arguments: ["unique_id": .int(31), "to": people, "request": words], invocation: invocation)
            case .fieldReply:
                _ = await field.reply("Friday works", invocation: fields.invocation(fixture.header))
            case .fieldNewEmail:
                let origin = ComposeOrigin(sessionKey: "thread:chat", screen: .chat, fromAccountId: fixture.header.accountId)
                _ = await field.newEmail("Friday works", to: ["pat@example.com"], subject: "", invocation: ToolInvocation(composeOrigin: origin))
            case .openedEmail, .sentEmail: break
            }
        }
        let held = await reached { hold.holding }
        #expect(held, "control: the request reads the database")
        await during()
        #expect(box.all.isEmpty, "control: nothing was sent before the read ended")
        hold.letGo()
        let asked = await reached { !box.all.isEmpty }
        run.cancel()
        _ = await run.value
        #expect(asked, "control: the request was made")
        #expect(box.all.count == 1)
        return try #require(box.all.first)
    }

    /// The email opened by the user, whose reply is written on the priority path.
    private func sentByOpening(_ hold: HeldRead, during: () async -> Void) async throws -> Sent {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let fixture = try AITextMessageCallerTests.Fixture()
        let backend = AITextMessageCallerTests.Backend()
        defer { backend.close(); fixture.close() }
        let service = backend.service
        try await fixture.pool.read { hold.install(on: $0) }
        hold.arm()
        let run = Task {
            await AccountManager.shared.processOpenedMessage(fixture.header, aiService: service)
        }
        let held = await reached { hold.holding }
        #expect(held, "control: the request reads the database")
        await during()
        #expect(backend.http.recordedCalls().isEmpty, "control: nothing was sent before the read ended")
        hold.letGo()
        await run.value
        let asked = ["system_prompt_summary", "system_prompt_action", "system_prompt_compose"]
        let answered = await reached { asked.allSatisfy { backend.prompts.contains($0) } }
        #expect(answered, "control: the summary, the action and the reply were asked for")
        let stored = await reached { (try? fixture.row())??.replyTextMessage != nil }
        #expect(stored, "control: the reply was stored")
        return Sent(
            composition: Self.field("user_composition_prompt", in: backend, prompt: "system_prompt_compose"),
            knowledge: ["system_prompt_summary", "system_prompt_compose"].map { Self.field("user_kb_content", in: backend, prompt: $0) },
            action: Self.field("user_action_prompt", in: backend, prompt: "system_prompt_action"))
    }

    /// The email the user just sent, whose summary is made while it's still in the Outbox.
    private func sentBySending(_ hold: HeldRead, during: () async -> Void) async throws -> Sent {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let fixture = try AITextMessageCallerTests.Fixture()
        let backend = AITextMessageCallerTests.Backend()
        defer { backend.close(); fixture.close() }
        let service = backend.service
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "Sent", role: .sent, pool: fixture.pool)
        var queued = OutboxMessage(
            accountId: "acc1", draft: DraftMessage(to: ["pat@example.com"], subject: "Plans", body: "Friday works."))
        queued.sentMessageId = "sent-plans@example.com"
        let row = queued
        try await fixture.pool.write { try row.insert($0) }
        try await fixture.pool.read { hold.install(on: $0) }
        hold.arm()
        let run = Task { await SentEmailSummary.summarize(outboxId: row.id, aiService: service) }
        let held = await reached { hold.holding }
        #expect(held, "control: the request reads the database")
        await during()
        #expect(backend.http.recordedCalls().isEmpty, "control: nothing was sent before the read ended")
        hold.letGo()
        await run.value
        return Sent(
            composition: nil, knowledge: [Self.field("user_kb_content", in: backend, prompt: "system_prompt_summary")], action: nil)
    }

    private static func field(_ name: String, in backend: AITextMessageCallerTests.Backend, prompt: String) -> String {
        for call in backend.http.recordedCalls() where AITextMessageCallerTests.Backend.prompt(call.body) == prompt {
            let json = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            if let text = (json["messages"] as? [[String: Any]])?.first?[name] as? String { return text }
        }
        Issue.record("\(name) was not sent with \(prompt)")
        return ""
    }
}
