/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The calendar the assistant uses for an account of its own server (ADR-IOS-132), beside the account's own.
struct AssistantCalendar: Sendable {
    let provider: GoogleAssistantCalendarProvider
    let account: Account
}

/// How a calendar change is sent.
enum CalendarSend: Sendable {
    /// Confirmed on the app's own card.
    case first
    /// Confirmed by nobody yet: the calendar asks the user about it before it changes anything.
    case unasked
    /// Once more, with the choice the user tapped under Google's question about it.
    case answer(GoogleAssistantConnection.OpenQuestion, choice: String)
}

/// Which calendar the assistant's requests and changes go to. An account of the assistant's own server is never
/// reached any other way for the assistant, also not when the sign-in there is missing. Everything the user does
/// without the assistant keeps the account's own calendar.
extension AccountManager {

    /// Whether the assistant reaches this account only through Google's server for assistants: a Google account, in
    /// a build that has the assistant's client ID. It asks about the account, never about what is connected right
    /// now: a connection can be missing for a moment.
    nonisolated func assistantUsesOwnServer(_ account: Account) -> Bool {
        account.provider == .gmail && !assistantClientId.isEmpty
    }

    /// Connects a Google account's calendar and, where the assistant has its own server, the assistant's beside it,
    /// in one step: there is never one without the other.
    func connectGoogleCalendar(_ own: any CalendarProvider, for account: Account, service: OAuthService) {
        calendarProviders[account.id] = own
        guard assistantUsesOwnServer(account) else {
            assistantCalendars[account.id] = nil
            return
        }
        // A new connection of the same account keeps the list of its calendars.
        guard assistantCalendars[account.id] == nil else { return }
        let connection = assistantConnection(for: account, service: service)
        assistantCalendars[account.id] = AssistantCalendar(
            provider: GoogleAssistantCalendarProvider(
                address: { try await Self.googleAddress(of: connection.accessToken, service: service) }, connection: connection,
                // Only a tool can ask the user (`CalendarProviderDispatch`), the queue can't.
                askAboutRead: { _ in nil }),
            account: account)
    }

    /// The assistant's own connection for this account's calendar and mail, with the assistant's own sign-in.
    nonisolated func assistantConnection(for account: Account, service: OAuthService) -> GoogleAssistantConnection {
        let accessToken = makeAssistantAccessor(accountId: account.id) { refreshToken in
            try await service.refreshGoogleAssistantToken(refreshToken: refreshToken)
        }
        return GoogleAssistantConnection(accessToken: accessToken, calls: GoogleAssistantCalls(accountId: account.id))
    }

    /// The address Google has for the account the assistant is signed in to.
    private static func googleAddress(
        of accessToken: @Sendable (GoogleAssistantPermission, Bool) async throws -> String, service: OAuthService
    ) async throws -> String {
        do {
            return try await service.fetchGoogleUserInfo(accessToken: accessToken(.calendar, false)).email
        } catch is DecodingError {
            throw GoogleAssistantError.unreadableAnswer
        }
    }

    /// The calendar a queued change goes to and is read back from. A change that an older version queued
    /// (`neverWaits` is false) keeps the account's own. Without a `send` the change was sent before, and is only read.
    func calendar(ofChangeTo accountId: String, neverWaits: Bool, send: CalendarSend? = nil) -> (any CalendarProvider)? {
        guard let own = calendarProviders[accountId] else { return nil }
        let assistant = neverWaits ? assistantCalendars[accountId]?.provider : nil
        switch send {
        // The answer belongs to the assistant's server, and to nothing else.
        case .answer(let open, let choice): return assistant?.answering(open, choice: choice)
        case .first, .unasked: return assistant ?? own
        case nil: return assistant?.finishing() ?? own
        }
    }

    /// The user looks at their calendars, where new ones can be: the assistant's next request lists them again.
    func forgetAssistantCalendarLists() {
        for calendar in assistantCalendars.values { calendar.provider.forgetCalendars() }
    }

    /// What the app knows from Google through the assistant's sign-in (the account's address, the list of its
    /// calendars) ends with that sign-in, and with everybody's when the demo starts (`accountId` nil).
    func forgetWhatGoogleSaid(accountId: String? = nil) {
        for (id, calendar) in assistantCalendars where accountId == nil || id == accountId {
            assistantCalendars[id] = AssistantCalendar(provider: calendar.provider.anew(), account: calendar.account)
        }
    }

    /// `op` was made. When nobody was asked about it, the app's own card comes first from now on. Called before the row
    /// goes, so that it isn't lost with the app.
    func noteIfUnasked(_ op: PendingCalendarOperation) {
        if op.isUnasked { AssistantAsksFirst.fromNowOn(.calendar, accountId: op.accountId) }
    }

    // MARK: - The assistant's sign-in

    /// The assistant's sign-in to an account. `id` is another one after every new sign-in.
    struct AssistantSignIn: Sendable, Equatable {
        let id: String
        let permissions: Set<GoogleAssistantPermission>
    }

    nonisolated func assistantSignIn(accountId: String, store: ProviderCredentialStore = .shared) -> AssistantSignIn? {
        let entry = ProviderCredentialStore.assistantEntry(accountId)
        guard !isRuntimeRemoved(accountId), let id = store.activation(accountId: entry)?.generation,
              let tokens = store.current(accountId: entry, generation: id) else { return nil }
        return AssistantSignIn(id: id, permissions: GoogleAssistantPermission.granted(tokens.scope))
    }

    /// Deletes it on this device only (`ProviderCredentialStore.removeAssistantSignIn`).
    func removeAssistantSignIn(accountId: String) throws {
        try ProviderCredentialStore.shared.removeAssistantSignIn(accountId: accountId)
        forgetWhatGoogleSaid(accountId: accountId)
    }
}

// MARK: - What an error says

extension GoogleAssistantError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .signInNeeded, .signInIncomplete: "the assistant isn't signed in to Google. You can sign in under Settings, in the account"
        case .permissionMissing(.calendar): "the assistant may not use Google Calendar. You can allow it under Settings, in the account"
        case .permissionMissing(.mail): "the assistant may not use Gmail. You can allow it under Settings, in the account"
        case .wrongAccount: "another Google account signed in"
        case .refused(429): "Google takes no more requests from TabMail right now"
        case .refused: "Google refused the request"
        case .toolFailed: "Google couldn't do this"
        case .eventNotFound: "the event no longer exists"
        case .declined: "the user said no to Google's question, or gave no answer"
        case .cannotAsk: "Google asked a question TabMail can't show"
        case .unreadableAnswer: "Google's answer can't be read"
        case .usedUp(let kind, let day):
            "the assistant has used up its requests to \(kind == .calendar ? "Google Calendar" : "Gmail") for now. It works again on \(FixedDateFormat.formatter("MMMM d", timeZone: .gmt).string(from: day))"
        }
    }

    /// The server took back or refused the request before it changed anything. Of any other error it isn't known.
    var provesNothingChanged: Bool {
        switch self {
        case .signInNeeded, .permissionMissing, .wrongAccount, .signInIncomplete, .declined, .cannotAsk, .usedUp: true
        // The server may still be at work on one that timed out (408) or met another change (409).
        case .refused(let code): (300..<500).contains(code) && ![408, 409].contains(code) || Self.neverStarted.contains(code)
        case .toolFailed, .eventNotFound, .unreadableAnswer: false
        }
    }

    /// The same request gets the same answer later. False when the user can sign in, or the server recovers.
    var isLasting: Bool {
        switch self {
        case .toolFailed, .eventNotFound, .declined, .cannotAsk, .unreadableAnswer: true
        case .signInNeeded, .permissionMissing, .wrongAccount, .signInIncomplete, .usedUp: false
        case .refused(let code): provesNothingChanged && code != 429
        }
    }

    /// JSON-RPC: the request is none, names an unknown method, or has wrong values.
    private static let neverStarted: Set<Int> = [-32600, -32601, -32602]
}
