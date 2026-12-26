/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A session that is there but could not be refreshed just now (no network, the sign-in service is
/// down) is not a signed-out one (ios#2119): the user is told to try again, never to sign in.
@Suite("A session that couldn't be refreshed isn't told as signed out", .processGlobalState)
struct SessionNotRefreshedTextTests {
    private static let retry = "Connection failed. Please check your network and try again."

    /// The session's state, and whether the user has to sign in again.
    enum Session: CaseIterable, Sendable {
        case notRefreshed, none, refused

        var result: TabMailTokenCoordinator.RefreshResult {
            switch self {
            case .notRefreshed: .transientFailure
            case .none: .noSession
            case .refused: .permanentFailure
            }
        }
    }

    @Test("The template marketplace's screens", arguments: Session.allCases)
    func marketplace(_ session: Session) async throws {
        let client = TemplateMarketplaceClient(validToken: { session.result })
        let template = ReplyTemplate(id: "t", name: "Thanks", instructions: ["Be brief"], exampleReply: "Thank you.")
        let calls: [@Sendable () async throws -> Void] = [
            { _ = try await client.listTemplates() },
            { _ = try await client.downloadTemplate(id: "t") },
            { _ = try await client.uploadTemplate(template) },
            { _ = try await client.myTemplates() },
            { try await client.unshareTemplate(id: "t") },
        ]
        for call in calls {
            do {
                try await call()
                Issue.record("a request went out without a sign-in")
            } catch {
                let expected = session == .notRefreshed ? Self.retry : "Please sign in to browse templates"
                #expect(error.localizedDescription == expected)
                #expect(error.userFacingDescription == expected)
            }
        }
    }

    @Test("The assistant's template download", arguments: Session.allCases)
    func templateDownload(_ session: Session) async {
        guard case .failure(let text) = await TemplateDownloadTool.fetchFromMarketplace("t", validToken: { session.result }) else {
            Issue.record("a request went out without a sign-in")
            return
        }
        #expect(text == (session == .notRefreshed ? Self.retry : "Authentication not available. Please sign in first."))
    }

    @Test("The assistant's template read", arguments: Session.allCases)
    func templateRead(_ session: Session) async throws {
        #expect(try await readError(session) == (session == .notRefreshed
            ? Self.retry : "Template not found locally and authentication not available for marketplace."))
    }

    /// What `template_read` answers with `session`, or with the app's own when that is nil.
    private func readError(_ session: Session?) async throws -> String? {
        let translator = MockChatIdTranslator()
        await translator.seed("no-such-template-\(UUID().uuidString)", as: 1)
        var tool = TemplateReadTool(context: ToolContext(db: try DatabaseQueue(), translator: translator))
        if let session { tool.validToken = { session.result } }
        return try error(in: await tool.execute(arguments: ["template_id": .int(1)]))
    }

    @Test("The assistant's template share", arguments: Session.allCases)
    func templateShare(_ session: Session) async throws {
        #expect(try await shareError(session) == (session == .notRefreshed ? Self.retry : "Authentication not available. Please sign in first."))
    }

    /// What `template_share` answers with `session`, or with the app's own when that is nil.
    @MainActor
    private func shareError(_ session: Session?) async throws -> String? {
        let store = PromptStore.shared
        let saved = store.templates
        defer { store.applySyncedTemplates(saved) }
        let id = "session-text-\(UUID().uuidString)"
        store.applySyncedTemplates([ReplyTemplate(id: id, name: "Thanks", instructions: ["Be brief"], exampleReply: "Thank you.")])
        let translator = MockChatIdTranslator()
        await translator.seed(id, as: 1)
        var tool = TemplateShareTool(context: ToolContext(db: try DatabaseQueue(), translator: translator))
        if let session { tool.validToken = { session.result } }
        tool.send = { _ in
            Issue.record("a request went out without a sign-in")
            throw URLError(.badURL)
        }
        let sink = CardAnswerSink(accept: true)
        return try error(in: await tool.execute(arguments: ["template_id": .int(1)], invocation: sink.invocation))
    }

    @Test("The check of an own API key", arguments: Session.allCases)
    func apiKeyCheck(_ session: Session) async {
        let result = await BackendClient().listBYOKModels(provider: "openai", apiKey: "made-up", session: session.result)
        #expect(!result.ok)
        #expect(result.error_code == (session == .notRefreshed ? "transport_error" : "unauthorized"))
        #expect(result.error_detail == (session == .notRefreshed ? Self.retry : "Not signed in"))
    }

    /// The way from the session the app has stored to each text, with nothing put in between. The token has run out in
    /// both cases, and neither gets as far as a request: a session that names no user can't be refreshed now, and one
    /// without a refresh token has to be signed in again.
    @Test("With the stored session itself, every place says the same", arguments: [true, false])
    @MainActor
    func storedSession(canBeTriedAgain: Bool) async throws {
        try await SignedInUserForTesting.withNobody {
            let session = try JSONSerialization.data(withJSONObject: [
                "access_token": "run-out", "refresh_token": canBeTriedAgain ? "made-up" : "",
                "expires_at": Int(Date().addingTimeInterval(-3600).timeIntervalSince1970),
                "user": ["id": canBeTriedAgain ? "" : "session-text", "email": "session@example.com"],
            ] as [String: Any])
            _ = try TabMailSessionStore.shared.installNewSession(session)

            let key = await BackendClient().listBYOKModels(provider: "openai", apiKey: "made-up")
            #expect(key.error_detail == (canBeTriedAgain ? Self.retry : "Not signed in"))
            do {
                _ = try await TemplateMarketplaceClient().listTemplates()
                Issue.record("a request went out without a sign-in")
            } catch {
                #expect(error.localizedDescription == (canBeTriedAgain ? Self.retry : "Please sign in to browse templates"))
            }
            let signInFirst = "Authentication not available. Please sign in first."
            let translator = MockChatIdTranslator()
            await translator.seed("t", as: 1)
            let download = TemplateDownloadTool(context: ToolContext(db: try DatabaseQueue(), translator: translator))
            #expect(try error(in: await download.execute(arguments: ["template_id": .int(1)])) == (canBeTriedAgain ? Self.retry : signInFirst))
            #expect(try await readError(nil) == (canBeTriedAgain
                ? Self.retry : "Template not found locally and authentication not available for marketplace."))
            #expect(try await shareError(nil) == (canBeTriedAgain ? Self.retry : signInFirst))
        }
    }

    private func error(in result: String) throws -> String? {
        let object = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        return object?["error"] as? String
    }
}
