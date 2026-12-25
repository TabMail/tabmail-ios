/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Offers the assistant's own Google sign-in in the chat when a request needs one that is missing, and lets the
/// request go on by itself after it (ADR-IOS-132).
@MainActor
final class AssistantSignInRequest {
    static let shared = AssistantSignInRequest()

    typealias SignIn = @Sendable (Account) async throws -> Set<GoogleAssistantPermission>

    private struct Place: Hashable {
        let accountId: String
        let permission: GoogleAssistantPermission
    }

    /// The user's "Not now", until the app is closed. It counts for reading only: a change always asks.
    private var notNow: Set<Place> = []
    /// A request that needs a sign-in another one is already asking for waits for the same card.
    private var open: [Place: Task<Bool, Never>] = [:]

    /// Whether the assistant may use `permission` in `account`, after asking the user for the sign-in if that is
    /// missing. No chat to ask in means no.
    func ensure(
        _ permission: GoogleAssistantPermission, account: Account, forChange: Bool, via sink: (any AgentUISink)?,
        signIn: @escaping SignIn = { try await AccountManager.shared.signInAssistant(for: $0) }
    ) async -> Bool {
        let place = Place(accountId: account.id, permission: permission)
        if isAllowed(place) { return true }
        guard let sink, forChange || !notNow.contains(place) else { return false }
        if let running = open[place] { return await running.value }
        let task = Task { await ask(place, account: account, forChange: forChange, via: sink, signIn: signIn) }
        open[place] = task
        defer { open[place] = nil }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// The user signed in, or wants to be asked again.
    func forgetNotNow(accountId: String) {
        notNow = notNow.filter { $0.accountId != accountId }
    }

    private func isAllowed(_ place: Place) -> Bool {
        AccountManager.shared.assistantSignIn(accountId: place.accountId)?.permissions.contains(place.permission) == true
    }

    private func ask(
        _ place: Place, account: Account, forChange: Bool, via sink: any AgentUISink, signIn: SignIn
    ) async -> Bool {
        let service = place.permission == .calendar ? "Google Calendar" : "Gmail"
        let (accepted, state) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            signIn: .init(service: service, address: account.emailAddress), via: sink)
        let missed = Self.notConnected(place.permission, forChange: forChange)
        guard accepted, !Task.isCancelled else {
            state.responded = true
            state.outcome = missed
            if !Task.isCancelled { notNow.insert(place) }
            return false
        }
        do {
            _ = try await signIn(account)
        } catch {
            BackgroundSyncLogger.logDebug("[AssistantSignIn] not signed in: \(type(of: error))")
            state.outcome = [Self.reason(error), missed].compactMap { $0 }.joined(separator: " ")
            return false
        }
        forgetNotNow(accountId: place.accountId)
        guard isAllowed(place) else {
            state.outcome = "\(service) was left out in the sign-in. " + missed
            return false
        }
        state.outcome = "The assistant is signed in to Google."
        return true
    }

    /// What the card says, and the assistant tells the user, without the sign-in.
    nonisolated static func notConnected(_ permission: GoogleAssistantPermission, forChange: Bool) -> String {
        let service = permission == .calendar ? "Google Calendar" : "Gmail"
        return "The assistant isn't connected to \(service)." + (forChange ? " Nothing was changed." : "")
    }

    /// Why a sign-in didn't work. Nil when the user closed Google's page.
    static func reason(_ error: Error) -> String? {
        switch error {
        case OAuthError.cancelled: nil
        case GoogleAssistantError.wrongAccount: "That was another Google account."
        default: "The sign-in didn't work."
        }
    }
}
