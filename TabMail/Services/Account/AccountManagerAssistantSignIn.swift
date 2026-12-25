/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The assistant's own sign-in to an account's Google calendar and mail.
///
/// It is kept beside the account's own (`ProviderCredentialStore.assistantEntry`) and the two never mix:
/// this one goes only to Google's servers for assistants (`GoogleAssistantConnection`) and to Google's
/// account page, the account's own never goes to those servers. Its refusal never marks the account as
/// "sign in again" and never ends a waiting change (`GoogleAssistantError.signInNeeded`).
///
/// The app only forgets it on this device and never ends it at Google: that would end the account's own
/// sign-in too, since both belong to one Google project.
extension AccountManager {

    /// Signs the assistant in to `account` and returns what the user allowed it to do. Call it only after
    /// the user's tap. Nothing is kept unless the same Google account signed in and gave at least one of
    /// the permissions.
    ///
    /// The account is compared by Google's own number, not by address: one account can have several
    /// addresses. The mail sign-in is asked first, so the user isn't sent to Google for a sign-in that
    /// can't be checked.
    @discardableResult
    func signInAssistant(
        for account: Account,
        service: OAuthService? = nil,
        store: ProviderCredentialStore = .shared,
        mailToken: (@Sendable () async throws -> String)? = nil
    ) async throws -> Set<GoogleAssistantPermission> {
        guard account.provider == .gmail else { throw ReauthenticationError.signInMethodMismatch }
        let google: OAuthService
        if let service { google = service } else { google = await oauthService }
        let mail = if let mailToken { try await mailToken() } else { try await freshAccessToken(for: account) }
        guard let expected = try await google.fetchGoogleUserInfo(accessToken: mail).id, !expected.isEmpty else {
            throw GoogleAssistantError.signInIncomplete
        }

        let tokens = try await google.authenticateGoogleAssistant(loginHint: account.emailAddress)
        guard tokens.refreshToken?.isEmpty == false else { throw GoogleAssistantError.signInIncomplete }
        let granted = GoogleAssistantPermission.granted(tokens.scope)
        guard !granted.isEmpty else { throw GoogleAssistantError.permissionMissing(.calendar) }
        guard let signedIn = try await google.fetchGoogleUserInfo(accessToken: tokens.accessToken).id, !signedIn.isEmpty else {
            throw GoogleAssistantError.signInIncomplete
        }
        guard signedIn == expected else { throw GoogleAssistantError.wrongAccount }

        // The account may have been removed while the user was at Google. No suspension from here on.
        guard !isRuntimeRemoved(account.id) else { throw ProviderError.authenticationFailed }
        try store.install(
            accountId: ProviderCredentialStore.assistantEntry(account.id),
            tokens: .init(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken,
                          expiresAt: tokens.expiresAt, scope: tokens.scope))
        forgetWhatGoogleSaid(accountId: account.id)
        return granted
    }

    /// The assistant's token for `GoogleAssistantConnection`, renewed when it runs out. Throws
    /// `GoogleAssistantError` when the user has to do something, and never falls back to the account's own
    /// sign-in.
    nonisolated func makeAssistantAccessor(
        accountId: String,
        store: ProviderCredentialStore = .shared,
        refresher: @escaping @Sendable (_ refreshToken: String) async throws -> OAuthTokens
    ) -> @Sendable (GoogleAssistantPermission, Bool) async throws -> String {
        let entry = ProviderCredentialStore.assistantEntry(accountId)
        let coordinator = OAuthRefreshCoordinator(store: store)
        return { permission, forceRefresh in
            guard !self.isRuntimeRemoved(accountId),
                  let generation = store.activation(accountId: entry)?.generation,
                  let tokens = store.current(accountId: entry, generation: generation) else {
                throw GoogleAssistantError.signInNeeded
            }
            guard GoogleAssistantPermission.granted(tokens.scope).contains(permission) else {
                throw GoogleAssistantError.permissionMissing(permission)
            }
            if !forceRefresh, !tokens.accessToken.isEmpty,
               tokens.expiresAt.map({ $0 > Date().addingTimeInterval(60) }) ?? true {
                return tokens.accessToken
            }
            do {
                return try await coordinator.refresh(accountId: entry, email: "", using: refresher)
            } catch OAuthError.tokenExchangeFailed(let reason) where Self.isSignInAgainOAuthFailure(reason) {
                await self.forgetRefusedAssistantSignIn(accountId: accountId, generation: generation, store: store)
                throw GoogleAssistantError.signInNeeded
            } catch ProviderError.authenticationFailed {
                throw GoogleAssistantError.signInNeeded
            }
        }
    }

    /// Google refused to renew this sign-in, so it is of no more use. One that the user has made since is
    /// kept: the check and the removal run in one turn of this actor, where a sign-in is also installed.
    private func forgetRefusedAssistantSignIn(accountId: String, generation: String, store: ProviderCredentialStore) {
        guard store.activation(accountId: ProviderCredentialStore.assistantEntry(accountId))?.generation == generation else { return }
        try? store.removeAssistantSignIn(accountId: accountId)
        forgetWhatGoogleSaid(accountId: accountId)
    }
}
