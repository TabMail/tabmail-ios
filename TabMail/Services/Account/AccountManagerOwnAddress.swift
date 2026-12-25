/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// A Google or Outlook account is stored under the mailbox's own address: push, sign-in and "is this
/// my address" all go by it. Settings once let the user change it (#2203).
extension AccountManager {
    struct OwnAddressQuestion: Hashable {
        let accountId: String
        let signIn: String
        let stored: String
        let profile: [String]
    }

    /// Puts the mailbox's own address back when the account is stored under another one. Called after a
    /// connect, which has just read the profile, so an account in order costs no request.
    ///
    /// The profile only says that the address differs. The new one comes from the function that names it
    /// when an account is added, so one valid name of the mailbox never replaces another. Some mailboxes
    /// have two names for good, so it is asked once per app start for the same difference. Nothing changes
    /// when another account in the app has the address, or when the account was removed, signed in again or
    /// edited meanwhile, or TabMail signed out.
    func storeOwnAddress(
        of account: Account, connected provider: any EmailProvider,
        register: @Sendable (Account) async -> Void = { await PushNotificationService.shared.subscribeAccount($0) }
    ) async {
        let profile = await provider.ownAddresses()
        guard !profile.isEmpty, !Self.names(profile, account.emailAddress) else { return }
        let session = TabMailSessionStore.shared.loadActiveSession()?.generation
        let signIn = ProviderCredentialStore.shared.activation(accountId: account.id)?.generation
        guard session != nil, let signIn else { return }
        let question = OwnAddressQuestion(
            accountId: account.id, signIn: signIn, stored: account.emailAddress, profile: profile)
        guard ownAddressQuestions.insert(question).inserted else { return }
        do {
            let oauth = await oauthService
            let own: [String]
            switch account.provider {
            case .gmail:
                own = [try await oauth.fetchGoogleUserInfo(accessToken: try await freshAccessToken(for: account)).email]
            case .outlook:
                own = try await oauth.fetchMicrosoftUserInfo(accessToken: try await freshAccessToken(for: account)).addresses
            case .imap, .icloud, .caldav:
                return
            }
            guard let address = own.first, !Self.names(own, account.emailAddress) else { return }
            let (stored, taken) = try await dbPool.write { db -> (Account?, Bool) in
                guard !self.isRuntimeRemoved(account.id),
                      TabMailSessionStore.shared.loadActiveSession()?.generation == session,
                      ProviderCredentialStore.shared.activation(accountId: account.id)?.generation == signIn else { return (nil, false) }
                let accounts = try Account.fetchAll(db)
                guard !accounts.contains(where: { $0.id != account.id && Account.isSameAddress($0.emailAddress, address) }) else {
                    return (nil, true)
                }
                try db.execute(
                    sql: "UPDATE account SET emailAddress = ? WHERE id = ? AND emailAddress = ?",
                    arguments: [address, account.id, account.emailAddress])
                guard db.changesCount == 1, var stored = accounts.first(where: { $0.id == account.id }) else { return (nil, false) }
                stored.emailAddress = address
                return (stored, false)
            }
            if taken { BackgroundSyncLogger.logDebug("[AccountManager] Own address not stored: another account has it") }
            guard let stored else { return }
            // The notification extension finds the account by its address, so it learns the new one before
            // push is registered under it.
            NSEDataBridge.mirrorAccountIdentity()
            EmailFilter.invalidateUserEmailCache()
            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            await register(stored)
        } catch {
            BackgroundSyncLogger.logDebug("[AccountManager] Own address not stored: \(type(of: error))")
        }
    }

    private static func names(_ addresses: [String], _ address: String) -> Bool {
        addresses.contains { Account.isSameAddress($0, address) }
    }
}
