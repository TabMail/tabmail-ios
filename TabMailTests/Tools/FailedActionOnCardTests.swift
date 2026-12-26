/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A card whose action was accepted and then not done says so, and one whose action was done says that. Read as the user
/// reads it: the card's own heading and the reason under it.
@MainActor
@Suite("A card says when its accepted action failed", .serialized, .processGlobalState)
struct FailedActionOnCardTests {
    private let store = PromptStore.shared
    private static let templateId = "failed-card-template"

    private func context() async throws -> ToolContext {
        let translator = MockChatIdTranslator()
        await translator.seed(Self.templateId, as: 1)
        return ToolContext(db: try DatabaseQueue(), translator: translator)
    }

    /// Runs `body` with one template in the store, and puts the user's templates back after.
    private func withTemplate(_ body: () async throws -> Void) async throws {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        DemoModeStore.shared._resetForTests()
        let saved = store.templates
        defer { store.applySyncedTemplates(saved) }
        store.applySyncedTemplates([ReplyTemplate(id: Self.templateId, name: "Thanks", instructions: ["Be brief"], exampleReply: "Thank you.")])
        try await body()
    }

    /// The heading and the failure under it, of the one card shown.
    private func shown(_ sink: CardAnswerSink) throws -> (heading: String, reason: String?) {
        #expect(sink.cards.count == 1)
        let card = try #require(sink.cards.first)
        return (ActionConfirmationCard(confirmation: card).headerText, card.responseState.failureReason)
    }

    // MARK: - Contacts

    enum Contact: CaseIterable, Sendable { case deleted, gone, refused }

    @Test("contacts_delete: the card says deleted only when the contact was", arguments: Contact.allCases)
    func contactDelete(_ contact: Contact) async throws {
        DemoModeStore.shared._resetForTests()
        final class Calls: Sendable { let reads = Mutex(0); let deletes = Mutex(0) }
        let calls = Calls()
        var tool = ContactDeleteTool(context: try await context())
        tool.requestAccess = { true }
        tool.fetch = { _ in
            let isFirst = calls.reads.withLock { $0 += 1; return $0 == 1 }
            if contact == .gone, !isFirst { throw CocoaError(.fileNoSuchFile) }
            let found = CNMutableContact()
            found.givenName = "Kim"
            return found
        }
        tool.delete = { _ in
            if contact == .refused { throw CocoaError(.fileWriteUnknown) }
            calls.deletes.withLock { $0 += 1 }
        }
        let sink = CardAnswerSink(accept: true)
        let result = try await tool.execute(arguments: ["contact_id": .string("contact-a")], invocation: sink.invocation)
        let card = try shown(sink)
        let deletes = calls.deletes.withLock { $0 }
        if contact == .deleted {
            #expect(card.heading == "Deleted this contact")
            #expect(card.reason == nil)
            #expect(deletes == 1)
        } else {
            #expect(card.heading == "Failed to delete this contact")
            #expect(card.reason?.hasPrefix("The contact was not deleted: ") == true)
            #expect(result.contains("\"error\""))
            #expect(deletes == 0)
        }
    }

    // MARK: - Templates kept on the device

    enum Local: String, CaseIterable, Sendable {
        case create, download, edit, delete

        var did: String {
            switch self {
            case .create: "Created this template"
            case .download: "Downloaded this template"
            case .edit: "Edited this template"
            case .delete: "Deleted this template"
            }
        }
        var failed: String { "Failed to \(rawValue) this template" }
        var reason: String {
            switch self {
            case .create, .download: "The template was not saved."
            case .edit: "The template was not changed."
            case .delete: "The template was not deleted."
            }
        }
    }

    private func run(_ tool: Local, sink: CardAnswerSink) async throws -> String {
        let context = try await context()
        switch tool {
        case .create:
            return try await TemplateCreateTool(context: context).execute(
                arguments: ["name": .string("Card probe"), "example_reply": .string("Hello.")], invocation: sink.invocation)
        case .download:
            let body = Data(#"{"template":{"id":"card-download","name":"Card probe","instructions":[],"exampleReply":"Hello."}}"#.utf8)
            return try await TemplateDownloadTool(context: context, fetch: { _ in .body(body) }).execute(
                arguments: ["template_id": .int(1)], invocation: sink.invocation)
        case .edit:
            return try await TemplateEditTool(context: context).execute(
                arguments: ["template_id": .int(1), "name": .string("Card probe")], invocation: sink.invocation)
        case .delete:
            return try await TemplateDeleteTool(context: context).execute(arguments: ["template_id": .int(1)], invocation: sink.invocation)
        }
    }

    /// Whether the template the call was about is as the call wanted it.
    private func isDone(_ tool: Local) -> Bool {
        tool == .delete ? !store.templates.contains { $0.id == Self.templateId && !$0.deleted }
            : store.templates.contains { $0.name == "Card probe" && !$0.deleted }
    }

    @Test("A template that was saved, changed or deleted: the card says so", arguments: Local.allCases)
    func templateDone(_ tool: Local) async throws {
        try await withTemplate {
            let sink = CardAnswerSink(accept: true)
            let result = try await run(tool, sink: sink)
            let card = try shown(sink)
            #expect(card.heading == tool.did)
            #expect(card.reason == nil)
            #expect(!result.contains("\"error\""))
            #expect(isDone(tool))
        }
    }

    /// The store refuses a save when it changed since the call began, here by a demo switch and back while the card is up.
    @Test("A template that could not be saved, changed or deleted: the card says so", arguments: Local.allCases)
    func templateNotDone(_ tool: Local) async throws {
        try await withTemplate {
            let sink = CardAnswerSink(accept: true) {
                try? await PromptStore.shared.enterDemo()
                try? await PromptStore.shared.leaveDemo()
            }
            let result = try await run(tool, sink: sink)
            let card = try shown(sink)
            #expect(card.heading == tool.failed)
            #expect(card.reason == tool.reason)
            #expect(result.contains("\"error\""))
            #expect(!isDone(tool))
        }
    }

    @Test("template_edit of a template deleted while its card was up: the card says it was not changed")
    func editedTemplateIsGone() async throws {
        try await withTemplate {
            let sink = CardAnswerSink(accept: true) { PromptStore.shared.deleteTemplate(id: Self.templateId) }
            _ = try await run(.edit, sink: sink)
            let card = try shown(sink)
            #expect(card.heading == "Failed to edit this template")
            #expect(card.reason == "The template was not changed.")
        }
    }

    // MARK: - Sharing

    /// How the marketplace answers, and what the card then says.
    enum Answer: CaseIterable, Sendable {
        case stored, updated, notSignedIn, sessionNotRefreshed, offline, refused, refusedInWords, serverError, lost, notHTTP

        var status: Int? {
            switch self {
            case .stored: 201
            case .updated: 200
            case .refused: 400
            case .refusedInWords: 429
            case .serverError: 500
            default: nil
            }
        }
        var body: String {
            switch self {
            case .refused: #"{"error":"rate_limit_unavailable"}"#
            case .refusedInWords: #"{"error":"rate_limited","message":"Please wait a moment."}"#
            case .serverError: #"{"error":"Failed to share template"}"#
            default: #"{"success":true}"#
            }
        }
        var isShared: Bool { self == .stored || self == .updated }
        /// The failure under the heading; nil when it was shared, or when that isn't known.
        var reason: String? {
            switch self {
            case .notSignedIn, .sessionNotRefreshed, .refused: "The template was not shared."
            case .offline: "The template was not shared: TabMail couldn't connect."
            case .refusedInWords: "The template was not shared: Please wait a moment."
            case .stored, .updated, .serverError, .lost, .notHTTP: nil
            }
        }
    }

    @Test("template_share: the card says shared, not shared, or that it isn't known", arguments: Answer.allCases)
    func share(_ answer: Answer) async throws {
        try await withTemplate {
            final class Sent: Sendable { let count = Mutex(0) }
            let sent = Sent()
            var tool = TemplateShareTool(context: try await context())
            tool.validToken = {
                switch answer {
                case .notSignedIn: .noSession
                case .sessionNotRefreshed: .transientFailure
                default: .success("test-token")
                }
            }
            tool.send = { request in
                sent.count.withLock { $0 += 1 }
                if answer == .offline { throw URLError(.notConnectedToInternet) }
                if answer == .lost { throw URLError(.networkConnectionLost) }
                let url = try #require(request.url)
                guard let status = answer.status else {
                    return (Data(), URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
                }
                let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                return (Data(answer.body.utf8), response)
            }
            let sink = CardAnswerSink(accept: true)
            let result = try await tool.execute(arguments: ["template_id": .int(1)], invocation: sink.invocation)
            let card = try shown(sink)
            let outcome = sink.cards.first?.responseState.outcome
            let times = sent.count.withLock { $0 }
            #expect(times == ([.notSignedIn, .sessionNotRefreshed].contains(answer) ? 0 : 1), "never sent twice: a repeat could add a second template")
            #expect(card.reason == answer.reason)
            #expect(result.contains("\"error\"") == !answer.isShared)
            if answer.isShared {
                #expect(card.heading == "Shared this template")
                #expect(outcome == nil)
            } else if answer.reason != nil {
                #expect(card.heading == "Failed to share this template")
                #expect(outcome == nil)
            } else {
                #expect(card.heading == "Share this template?", "neither shared nor failed")
                #expect(outcome == TemplateShareTool.notKnown)
                #expect(result.contains("do not share it again by yourself"))
            }
        }
    }
}
