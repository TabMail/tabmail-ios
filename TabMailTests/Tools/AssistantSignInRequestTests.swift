/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

// The assistant's own sign-in is offered in the chat, only when a request needs it, and only a tap starts it.

@Suite("The assistant asks for its Google sign-in in the chat", .serialized, .processGlobalState)
@MainActor
struct AssistantSignInRequestTests {
    typealias Chat = GoogleQuestionCardTests.Chat
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    static let calendar = GoogleAssistantPermission.calendar.rawValue
    static let mail = GoogleAssistantPermission.mail.rawValue

    @MainActor
    final class Google {
        var pages = 0
        var scope: String? = AssistantSignInRequestTests.calendar + " " + AssistantSignInRequestTests.mail
        var failure: (any Error)?
        func signIn(_ account: Account) throws -> Set<GoogleAssistantPermission> {
            pages += 1
            if let failure { throw failure }
            try AssistantSignInRequestTests.install(account, scope: scope)
            return GoogleAssistantPermission.granted(scope)
        }
    }

    static func install(_ account: Account, scope: String?) throws {
        try ProviderCredentialStore.shared.install(accountId: ProviderCredentialStore.assistantEntry(account.id), tokens: .init(
            accessToken: "assistant-1", refreshToken: "assistant-refresh", expiresAt: Date().addingTimeInterval(3_600), scope: scope))
    }

    static func with(_ body: (Account, Chat, Google, AssistantSignInRequest) async throws -> Void) async throws {
        var account = Account(emailAddress: "sam@example.com", displayName: "Sam", provider: .gmail)
        account.id = "assistant-sign-in-\(UUID().uuidString)"
        defer { try? ProviderCredentialStore.shared.remove(accountId: account.id) }
        try await body(account, Chat(), Google(), AssistantSignInRequest())
    }

    static func ask(
        _ request: AssistantSignInRequest, _ account: Account, _ permission: GoogleAssistantPermission = .calendar, forChange: Bool,
        _ chat: Chat?, _ google: Google
    ) async -> Bool {
        await request.ensure(permission, account: account, forChange: forChange, via: chat) { try await google.signIn($0) }
    }

    static func says(_ card: Confirmation) -> String { ActionConfirmationCard(confirmation: card).resultText }

    @Test("With the sign-in nothing is asked")
    func present() async throws {
        try await Self.with { account, chat, google, request in
            try Self.install(account, scope: nil)
            #expect(await Self.ask(request, account, forChange: true, chat, google))
            #expect(chat.cards.isEmpty && google.pages == 0)
        }
    }

    @Test("The card names Google, the service and the account, and its tap opens Google's page")
    func signsIn() async throws {
        try await Self.with { account, chat, google, request in
            chat.onCard = { card in
                #expect(google.pages == 0, "Google's page opened before the tap")
                let shown = ActionConfirmationCard(confirmation: card)
                #expect(shown.headerText == "Sign in to Google?")
                #expect(shown.actionVerb == "Sign in")
                #expect(card.signIn == .init(service: "Google Calendar", address: "sam@example.com"))
                AssistantCalendarSwitchTests.answer(card, true)
                #expect(shown.resultText == "Signing in…")
            }
            #expect(await Self.ask(request, account, forChange: false, chat, google))
            #expect(google.pages == 1)
            #expect(chat.cards.map(Self.says) == ["The assistant is signed in to Google."])
        }
    }

    @Test("\"Not now\" counts for reading until the app is closed; a change asks again")
    func notNow() async throws {
        try await Self.with { account, chat, google, request in
            chat.onCard = { AssistantCalendarSwitchTests.answer($0, false) }
            #expect(await !Self.ask(request, account, forChange: false, chat, google))
            #expect(await !Self.ask(request, account, forChange: false, chat, google))
            #expect(chat.cards.count == 1)
            #expect(await !Self.ask(request, account, .mail, forChange: false, chat, google))
            #expect(chat.cards.last?.signIn?.service == "Gmail")
            #expect(await !Self.ask(request, account, forChange: true, chat, google))
            #expect(chat.cards.map(Self.says) == [
                "The assistant isn't connected to Google Calendar.", "The assistant isn't connected to Gmail.",
                "The assistant isn't connected to Google Calendar. Nothing was changed.",
            ])
            request.forgetNotNow(accountId: account.id)
            #expect(await !Self.ask(request, account, forChange: false, chat, google))
            #expect(chat.cards.count == 4)
            #expect(google.pages == 0)
        }
    }

    @Test("Without a chat nothing is asked, and nothing is taken for a \"Not now\"")
    func noChat() async throws {
        try await Self.with { account, chat, google, request in
            #expect(await !Self.ask(request, account, forChange: true, nil, google))
            chat.onCard = { AssistantCalendarSwitchTests.answer($0, true) }
            #expect(await Self.ask(request, account, forChange: false, chat, google))
        }
    }

    @Test("Two requests at once share one card")
    func shared() async throws {
        try await Self.with { account, chat, google, request in
            async let first = Self.ask(request, account, forChange: false, chat, google)
            async let second = Self.ask(request, account, forChange: false, chat, google)
            for _ in 0..<200 where chat.cards.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(50))
            #expect(chat.cards.count == 1)
            for card in chat.cards { AssistantCalendarSwitchTests.answer(card, true) }
            let both = await [first, second]
            #expect(both == [true, true])
            #expect(google.pages == 1)
        }
    }

    enum Failure: CaseIterable, Sendable {
        case closed, wrongAccount, offline
        var error: any Error {
            switch self {
            case .closed: OAuthError.cancelled
            case .wrongAccount: GoogleAssistantError.wrongAccount
            case .offline: URLError(.notConnectedToInternet)
            }
        }
        var says: String {
            switch self {
            case .closed: ""
            case .wrongAccount: "That was another Google account. "
            case .offline: "The sign-in didn't work. "
            }
        }
    }

    @Test("A sign-in that fails lets nothing go on, and the card says why", arguments: Failure.allCases)
    func fails(_ failure: Failure) async throws {
        try await Self.with { account, chat, google, request in
            google.failure = failure.error
            chat.onCard = { AssistantCalendarSwitchTests.answer($0, true) }
            #expect(await !Self.ask(request, account, forChange: true, chat, google))
            #expect(chat.cards.map(Self.says) == [failure.says + "The assistant isn't connected to Google Calendar. Nothing was changed."])
        }
    }

    @Test("A sign-in that leaves the calendar out is not enough for the calendar")
    func leftOut() async throws {
        try await Self.with { account, chat, google, request in
            google.scope = Self.mail
            chat.onCard = { AssistantCalendarSwitchTests.answer($0, true) }
            #expect(await !Self.ask(request, account, forChange: false, chat, google))
            #expect(chat.cards.map(Self.says) == ["Google Calendar was left out in the sign-in. The assistant isn't connected to Google Calendar."])
            #expect(await Self.ask(request, account, .mail, forChange: false, chat, google))
            #expect(chat.cards.count == 1)
        }
    }

    @Test("Stopping the request closes the card, and nobody signs in")
    func stopped() async throws {
        try await Self.with { account, chat, google, request in
            let task = Task { await Self.ask(request, account, forChange: false, chat, google) }
            for _ in 0..<200 where chat.cards.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            task.cancel()
            #expect(await !task.value)
            let card = try #require(chat.cards.first)
            #expect(card.responseState.responded)
            card.onRespond(true)
            #expect(google.pages == 0)
            chat.onCard = { AssistantCalendarSwitchTests.answer($0, true) }
            #expect(await Self.ask(request, account, forChange: false, chat, google), "stopping isn't \"Not now\"")
        }
    }

    @Test("Settings say that removing deletes only this iPhone's sign-in, where Google still lists it, and what removing it there ends")
    func removalText() {
        let text = AssistantSignInSection.removalNote
        for part in ["on this iPhone", "Google still lists", "Third-party apps & services", "can't get your mail either"] {
            #expect(text.contains(part))
        }
    }
}
