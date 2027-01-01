/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization

enum AccountRemovalError: LocalizedError {
    case searchIndexCleanupFailed(String)

    var errorDescription: String? {
        switch self {
        case .searchIndexCleanupFailed(let detail):
            "The account was removed, but its search index could not be cleared: \(detail)"
        }
    }
}

/// Account removal refused before anything was changed (#718): the account's calendar changes hold
/// more saved put-back files than the user was warned of (`savedFiles` now). The user is warned
/// again with the new count, and nothing is removed until they confirm it.
struct AccountRemovalSavedFilesGrew: Error, Equatable {
    let savedFiles: Int
}

/// Account removal refused before anything was changed (#864): the account has more unsent emails
/// in the Outbox than the user was warned of (`unsentEmails` now). The user is warned again with
/// the new count, and nothing is removed until they confirm it.
struct AccountRemovalUnsentEmailsGrew: Error, Equatable {
    let unsentEmails: Int
}

extension AccountManager {

    // MARK: - Gmail Account Setup

    func addGmailAccount() async throws -> Account {
        let tokens = try await oauthService.authenticateGoogle()
        return try await addGmailAccountWithTokens(tokens)
    }

    /// Creates a Gmail account using pre-obtained tokens (merged sign-in flow)
    /// or tokens just obtained via OAuth popup.
    func addGmailAccountWithTokens(_ tokens: OAuthTokens, service: OAuthService? = nil) async throws -> Account {
        // First, so that an account already in the app keeps the sign-in it has.
        try GmailPermissionMissing.check(tokens)
        let google: OAuthService
        if let service { google = service } else { google = await oauthService }
        let userInfo = try await google.fetchGoogleUserInfo(accessToken: tokens.accessToken)
        return try await setupOAuthAccount(
            email: userInfo.email,
            displayName: userInfo.name,
            provider: .gmail,
            tokens: tokens
        )
    }

    // MARK: - Outlook Account Setup

    func addOutlookAccount() async throws -> Account {
        let tokens = try await oauthService.authenticateMicrosoft()
        return try await addOutlookAccountWithTokens(tokens)
    }

    /// Creates an Outlook account using pre-obtained tokens (merged sign-in flow)
    /// or tokens just obtained via OAuth popup.
    func addOutlookAccountWithTokens(_ tokens: OAuthTokens) async throws -> Account {
        let userInfo = try await oauthService.fetchMicrosoftUserInfo(accessToken: tokens.accessToken)
        return try await setupOAuthAccount(
            email: userInfo.email,
            displayName: userInfo.name,
            provider: .outlook,
            tokens: tokens
        )
    }

    // MARK: - Existing-Account Lookup

    /// Case-insensitive "is this address already configured?" check — the
    /// shared predicate behind both the login-screen add gate
    /// (`TabMailLoginView` decides whether to stage `PendingAccountAdd`)
    /// and `setupOAuthAccount`'s duplicate detection. See
    /// `Account.existing(forEmail:provider:in:)` for why it must be
    /// case-insensitive and must see `calendarOnly` rows.
    func existingAccount(forEmail email: String, provider: AccountProvider) async throws -> Account? {
        try await dbPool.read { db in
            try Account.existing(forEmail: email, provider: provider, in: db)
        }
    }

    /// All mail/calendar installations run on the account lifecycle actor. In the same turn the new
    /// sign-in takes down the account's "sign in again" warning; when the provider's token endpoint refuses
    /// the new one, the warning comes back.
    func installOAuthCredentials(accountId: String, tokens: OAuthTokens, expectedGeneration: String? = nil) throws {
        guard !isRuntimeRemoved(accountId) else { throw ProviderError.authenticationFailed }
        try ProviderCredentialStore.shared.migrateLegacy(accountId: accountId)
        try ProviderCredentialStore.shared.install(accountId: accountId,
            tokens: .init(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt),
            expectedGeneration: expectedGeneration)
        recordSignInOutcome(.accepted, accountId: accountId)
    }

    // MARK: - Shared OAuth Account Setup

    /// Common setup for Gmail and Outlook accounts. Handles duplicate detection,
    /// Keychain storage, GRDB insert, provider connection, initial sync, and push.
    private func setupOAuthAccount(
        email: String,
        displayName: String,
        provider: AccountProvider,
        tokens: OAuthTokens
    ) async throws -> Account {
        // Guard: if an account with the same email+provider already exists
        // (case-insensitively — SQLite's BINARY collation would treat a
        // differently-cased address as a new row and create a duplicate),
        // update its tokens and reconnect instead of creating a duplicate.
        if let existing = try await existingAccount(forEmail: email, provider: provider) {
            try installOAuthCredentials(accountId: existing.id, tokens: tokens)
            await disconnectAccount(existing)
            guard existing.calendarOnly else {
                // Fully-configured mail account — token refresh + reconnect.
                try await connectAccount(existing)
                return existing
            }
            // The matched row is calendar-first (created by
            // `CalendarSetupView` with `calendarOnly = true`). The user has
            // now explicitly gone through the MAIL add flow for the same
            // address, so upgrade the row to a full mail account by
            // clearing `calendarOnly` — a conscious decision (issue #56):
            // without it the account can never appear in the sidebar
            // (`Account.sidebarRequest` filters `calendarOnly`), so the app
            // would keep asking the user to add the account they just
            // connected. Promote to primary if no primary exists, exactly
            // as a fresh insert would.
            let matched = existing
            let upgraded = try await dbPool.write { db -> Account in
                let hasPrimary = try Account.filter(Column("isPrimary") == true && Column("isActive") == true).fetchCount(db) > 0
                var row = matched
                row.calendarOnly = false
                if !hasPrimary { row.isPrimary = true }
                try row.update(db)
                return row
            }
            try await activateMailAccount(upgraded)
            return upgraded
        }

        let account = Account(
            emailAddress: email,
            displayName: displayName,
            provider: provider
        )

        setFirstSignInBeingSaved(true, accountId: account.id)
        defer { setFirstSignInBeingSaved(false, accountId: account.id) }
        let stored = try await Self.persistNewOAuthAccount(account, database: dbPool) { account in
            try await self.installOAuthCredentials(accountId: account.id, tokens: tokens)
        }
        try await activateMailAccount(stored)
        return stored
    }

    /// Commit the cleanup/retry owner before writing any provider secret. A
    /// failed or interrupted install leaves the same account addressable by
    /// foreground migration, another sign-in, or ordinary account removal.
    nonisolated static func persistNewOAuthAccount(
        _ account: Account,
        database: PrioritizedDatabase,
        install: @Sendable (Account) async throws -> Void
    ) async throws -> Account {
        let stored = try await database.write { db in
            let hasPrimary = try Account.filter(Column("isPrimary") == true && Column("isActive") == true).fetchCount(db) > 0
            var row = account
            if !hasPrimary { row.isPrimary = true }
            try row.insert(db)
            return row
        }
        EmailFilter.invalidateUserEmailCache()
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        try await install(stored)
        return stored
    }

    /// Post-persist activation shared by a freshly-inserted mail account and
    /// a calendar-only row just upgraded to a full mail account (both arms of
    /// `setupOAuthAccount`). Extracted verbatim from the insert arm's tail:
    /// UI refresh notification, orphaned-demo purge, provider connect,
    /// background initial sync, push subscription, NSE explainer + account
    /// identity mirror, and the push-consent rescan.
    private func activateMailAccount(_ account: Account) async throws {
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)

        // Once a real account is added (not demo),
        // purge any orphaned demo rows. The login-screen demo button hides
        // automatically via `navigationStore.hasAnyAccount` once the new
        // account row commits and `.backgroundDataDidChange` propagates.
        if account.id != DemoSeed.demoAccountId {
            // Demo memory turns it can't delete stay out of real-mode searches,
            // and the next demo start wipes them first, so go on regardless.
            try? await DemoModeService.purgeOrphanedDemoData()
        }

        // Connect provider (fast — validates tokens, no data fetch)
        try await connectAccount(account)

        // Kick off initial sync in background so the UI dismisses immediately.
        // The two never run at once (`SyncEngine.oneSyncAtATime`). This initial
        // sync waits for its turn; a poll that finds the account busy sets its
        // follow-up flag instead (the sync design block in
        // SyncEngineOneSyncAtATime.swift).
        let engine = syncEngine
        Task {
            do {
                try await engine.sync(account: account)
            } catch {
                BackgroundSyncLogger.logDebug("[AccountManager] Background initial sync failed for \(account.emailAddress): \(error)")
            }
        }

        // Subscribe for push notifications
        Task { await PushNotificationService.shared.subscribeAccount(account) }

        // If NSE is already on, ask MailNavigationView to present the
        // explainer alert. On Continue, it calls
        // `ensurePushConsentAfterAccountAdd` (provider-agnostic — dispatches
        // to Gmail or Microsoft OAuth internally). No-ops here when NSE
        // is off; the flow will be triggered later on toggle ON.
        let nseEnabled = UserDefaults.standard.object(forKey: PushConfig.pushNotificationsEnabledKey) as? Bool ?? false
        if nseEnabled && account.hasPushSupport {
            NotificationCenter.default.post(
                name: .pushConsentExplainerNeeded,
                object: nil,
                userInfo: [
                    "email": account.emailAddress,
                    "provider": account.provider.rawValue,
                ]
            )
        }

        // Mirror account identity to shared UserDefaults for NSE
        NSEDataBridge.mirrorAccountIdentity()

        // Rerun the foreground consent-status scan so the banner reflects
        // the freshly-added account. Without this trigger, the banner only
        // updates on next app foreground-return / launch — confusing when
        // the user just added an account with NSE push on.
        Task { @MainActor in
            await PushNotificationService.shared.checkPushConsentStatusForForeground()
        }
    }

    // MARK: - IMAP Account Setup

    func addIMAPAccount(
        displayName: String,
        email: String,
        username: String,
        password: String,
        imapHost: String,
        imapPort: Int,
        smtpHost: String,
        smtpPort: Int
    ) async throws -> Account {
        // Test connection first — use username for auth (falls back to email if empty)
        let authUser = username.isEmpty ? email : username
        let testProvider = IMAPProvider(
            host: imapHost,
            port: imapPort,
            username: authUser,
            password: password,
            senderEmail: email,
            smtpHost: smtpHost,
            smtpPort: smtpPort,
            useTLS: imapUseTLSOverride
        )
        try await testProvider.connect()

        var account = Account(
            emailAddress: email,
            displayName: displayName.isEmpty ? email : displayName,
            provider: .imap
        )
        account.imapUsername = username.isEmpty ? nil : username
        account.imapHost = imapHost
        account.imapPort = imapPort
        account.smtpHost = smtpHost
        account.smtpPort = smtpPort

        // Store password in Keychain
        try KeychainHelper.save(password, for: KeychainHelper.passwordKey(accountId: account.id))

        // Save to GRDB — notify NavigationStore to refresh
        // Auto-promote to primary if no other primary account exists.
        let acct = account
        try await dbPool.write { db in
            let hasPrimary = try Account.filter(Column("isPrimary") == true && Column("isActive") == true).fetchCount(db) > 0
            var toInsert = acct
            if !hasPrimary { toInsert.isPrimary = true }
            try toInsert.insert(db)
        }
        EmailFilter.invalidateUserEmailCache()
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)

        // The extension resolves a push through the shared identity mirrors and
        // cannot read this database, so refresh them as soon as the row commits.
        // Without it a newly added account stays unresolvable until the next
        // launch-time mirror pass, and an IMAP reconnect push arriving in that
        // window is dropped before it can re-subscribe.
        NSEDataBridge.mirrorAccountIdentity()

        // Once a real account is added (not demo),
        // purge any orphaned demo rows. The login-screen demo button hides
        // automatically via `navigationStore.hasAnyAccount` once the new
        // account row commits and `.backgroundDataDidChange` propagates.
        if acct.id != DemoSeed.demoAccountId {
            // Demo memory turns it can't delete stay out of real-mode searches,
            // and the next demo start wipes them first, so go on regardless.
            try? await DemoModeService.purgeOrphanedDemoData()
        }

        providers[account.id] = testProvider
        let concurrency: Int
        switch account.provider {
        case .gmail: concurrency = SyncConfig.gmailWorkQueueConcurrency
        case .outlook: concurrency = SyncConfig.exchangeWorkQueueConcurrency
        default: concurrency = SyncConfig.imapMaxConnectionCeiling
        }
        let queue = ProviderWorkQueue(provider: testProvider, maxConcurrency: concurrency)
        workQueues[account.id] = queue
        await syncEngine.register(accountId: account.id, provider: testProvider, workQueue: queue)
        liveProviderConnected(account)

        // Kick off initial sync in background so the UI dismisses immediately.
        let engine = syncEngine
        let syncAccount = account
        Task { @Sendable in
            do {
                try await engine.sync(account: syncAccount)
            } catch {
                BackgroundSyncLogger.logDebug("[AccountManager] Background initial sync failed for \(syncAccount.emailAddress): \(error)")
            }
        }

        return account
    }

    // MARK: - iCloud Account Setup

    func addICloudAccount(
        email: String,
        appSpecificPassword: String,
        includeCalendar: Bool
    ) async throws -> Account {
        // Use email for IMAP auth (try full email first — Apple typically accepts this)
        let testProvider = IMAPProvider(
            host: ICloudConfig.imapHost,
            port: ICloudConfig.imapPort,
            username: email,
            password: appSpecificPassword,
            senderEmail: email,
            smtpHost: ICloudConfig.smtpHost,
            smtpPort: ICloudConfig.smtpPort
        )
        try await testProvider.connect()

        var account = Account(
            emailAddress: email,
            displayName: email.components(separatedBy: "@").first ?? email,
            provider: .icloud
        )
        account.imapHost = ICloudConfig.imapHost
        account.imapPort = ICloudConfig.imapPort
        account.smtpHost = ICloudConfig.smtpHost
        account.smtpPort = ICloudConfig.smtpPort

        // Store password in Keychain
        try KeychainHelper.save(appSpecificPassword, for: KeychainHelper.passwordKey(accountId: account.id))

        // Save to GRDB — notify NavigationStore to refresh
        let acct = account
        try await dbPool.write { db in
            let hasPrimary = try Account.filter(Column("isPrimary") == true && Column("isActive") == true).fetchCount(db) > 0
            var toInsert = acct
            if !hasPrimary { toInsert.isPrimary = true }
            try toInsert.insert(db)
        }
        EmailFilter.invalidateUserEmailCache()
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)

        // The extension resolves a push through the shared identity mirrors and
        // cannot read this database, so refresh them as soon as the row commits.
        // Without it a newly added account stays unresolvable until the next
        // launch-time mirror pass, and an IMAP reconnect push arriving in that
        // window is dropped before it can re-subscribe.
        NSEDataBridge.mirrorAccountIdentity()

        // Once a real account is added (not demo),
        // purge any orphaned demo rows. The login-screen demo button hides
        // automatically via `navigationStore.hasAnyAccount` once the new
        // account row commits and `.backgroundDataDidChange` propagates.
        if acct.id != DemoSeed.demoAccountId {
            // Demo memory turns it can't delete stay out of real-mode searches,
            // and the next demo start wipes them first, so go on regardless.
            try? await DemoModeService.purgeOrphanedDemoData()
        }

        providers[account.id] = testProvider
        let concurrency: Int
        switch account.provider {
        case .gmail: concurrency = SyncConfig.gmailWorkQueueConcurrency
        case .outlook: concurrency = SyncConfig.exchangeWorkQueueConcurrency
        default: concurrency = SyncConfig.imapMaxConnectionCeiling
        }
        let queue = ProviderWorkQueue(provider: testProvider, maxConcurrency: concurrency)
        workQueues[account.id] = queue
        await syncEngine.register(accountId: account.id, provider: testProvider, workQueue: queue)
        liveProviderConnected(account)

        // Set up CalDAV if requested. Best-effort: the email account is the
        // primary entity and its IMAP connection was already validated above,
        // so a calendar (CalDAV) failure must NOT fail the whole add. Otherwise
        // a transient iCloud CalDAV hiccup would both (a) strand the committed
        // email account behind a "failed" message and (b) block the user from
        // adding iCloud Mail at all (the onboarding form only offers
        // Mail+Calendar / Calendar-Only). iCloud uses the same app-specific
        // password for IMAP and CalDAV, so if IMAP connected a CalDAV failure
        // is almost always transient/server-side; the calendar can be
        // reconnected later.
        if includeCalendar {
            do {
                try await setupCalDAV(
                    accountId: account.id,
                    serverURL: ICloudConfig.caldavURL,
                    username: email,
                    password: appSpecificPassword,
                    displayName: "iCloud Calendar"
                )
            } catch {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[AccountManager] iCloud Calendar setup failed for \(account.emailAddress); email account kept: \(error)")
                }
                // Record the failure so the user is told: the returned account
                // drives the add-time alert; the persisted column drives the
                // persistent "Calendar not connected" note in Settings.
                account.calendarSetupFailed = true
                let failedId = account.id
                do {
                    try await dbPool.write { db in
                        try db.execute(
                            sql: "UPDATE account SET calendarSetupFailed = 1 WHERE id = ?",
                            arguments: [failedId]
                        )
                    }
                } catch let writeError {
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[AccountManager] Failed to persist calendarSetupFailed for \(failedId): \(writeError)")
                    }
                }
            }
        }

        // Kick off initial sync in background
        let engine = syncEngine
        let syncAccount = account
        Task { @Sendable in
            do {
                try await engine.sync(account: syncAccount)
            } catch {
                BackgroundSyncLogger.logDebug("[AccountManager] Background initial sync failed for \(syncAccount.emailAddress): \(error)")
            }
        }

        return account
    }

    /// Set up a CalDAV calendar for an account. Creates CalDAVConfig, runs discovery, creates provider.
    func setupCalDAV(
        accountId: String,
        serverURL: String,
        username: String,
        password: String,
        displayName: String?
    ) async throws {
        var config = CalDAVConfig(
            accountId: accountId,
            serverURL: serverURL,
            username: username,
            displayName: displayName
        )

        // Store password in Keychain
        let caldavPasswordKey = "caldav_password_\(config.id)"
        try KeychainHelper.save(password, for: caldavPasswordKey)

        do {
            // Run discovery
            guard let serverBaseURL = URL(string: serverURL) else {
                throw CalDAVError.discoveryFailed("Invalid server URL: \(serverURL)")
            }
            let client = CalDAVClient(username: username, password: password)
            let discovery = try await CalDAVDiscovery.discover(serverURL: serverBaseURL, client: client)
            config.principalURL = discovery.principalURL.absoluteString
            config.calendarHomeURL = discovery.calendarHomeURL.absoluteString

            // Save config to GRDB
            let configToInsert = config
            try await dbPool.write { db in
                try configToInsert.insert(db)
            }

            // Create and register provider
            let provider = CalDAVProvider(
                client: client,
                calendarHomeURL: discovery.calendarHomeURL,
                serverBaseURL: serverBaseURL
            )
            calendarProviders[accountId] = provider

            BackgroundSyncLogger.logDebug("[AccountManager] CalDAV set up for account \(accountId): home=\(LoggableURL.address(discovery.calendarHomeURL))")
        } catch {
            // Calendar setup failed after the password was written to the
            // Keychain but before a CalDAVConfig row exists to own it. config.id
            // is a fresh UUID, so this key is unreachable by removeAccount's
            // cleanup (which enumerates CalDAVConfig rows) — delete it here so a
            // failed attempt doesn't leak the app-specific password.
            KeychainHelper.delete(key: caldavPasswordKey)
            throw error
        }
    }

    /// Add a standalone CalDAV calendar account (no email).
    func addCalDAVAccount(
        serverURL: String,
        username: String,
        password: String,
        displayName: String?
    ) async throws -> Account {
        // Create synthetic account
        var account = Account(
            emailAddress: username,
            displayName: displayName ?? username,
            provider: .caldav
        )
        account.calendarOnly = true

        // Save to GRDB
        let acct = account
        try await dbPool.write { db in
            try acct.insert(db)
        }
        EmailFilter.invalidateUserEmailCache()

        // Set up CalDAV. Unlike addICloudAccount, the calendar IS the account
        // here (calendar-only, no email), so a CalDAV failure must fail the
        // whole add — roll back the just-inserted synthetic account so it isn't
        // left orphaned behind the error message. The FK cascade clears any
        // caldavConfig row; setupCalDAV self-cleans its Keychain entry.
        do {
            try await setupCalDAV(
                accountId: account.id,
                serverURL: serverURL,
                username: username,
                password: password,
                displayName: displayName
            )
        } catch let setupError {
            let rollbackId = account.id
            do {
                try await dbPool.write { db in
                    _ = try Account.filter(Column("id") == rollbackId).deleteAll(db)
                }
            } catch {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[AccountManager] CalDAV rollback failed to delete synthetic account \(rollbackId): \(error)")
                }
            }
            // The rollback DELETES an `account` row, so it is a mirrored-identity
            // write like any other. The insert above deliberately does not
            // refresh (a calendar-only row supplies no connection info), but a
            // concurrent convergence pass can have mirrored the doomed row in
            // between, and since this change that pass runs on every foreground
            // return rather than once per launch. Re-derive so the address does
            // not keep naming a deleted account id until the next pass.
            NSEDataBridge.mirrorAccountIdentity()
            EmailFilter.invalidateUserEmailCache()
            throw setupError
        }

        return account
    }

    // MARK: - Account Management

    /// Removes `account` and all its local data. `warnedSavedFiles` is the number of saved put-back
    /// files (#718) the user's confirmation warned would be deleted
    /// (`LateCalendarFailureStore.heldFileCount`): it is counted again in the row-delete
    /// transaction, and when it has grown the removal throws `AccountRemovalSavedFilesGrew`, with
    /// nothing changed. `warnedUnsentEmails` is the same for the account's unsent Outbox emails
    /// (#864, `unsentOutboxCount`); more than that throws `AccountRemovalUnsentEmailsGrew`.
    func removeAccount(_ account: Account, warnedSavedFiles: Int, warnedUnsentEmails: Int) async throws {
        let acctId = account.id

        // Capture every identifier needed for post-commit file/Keychain cleanup
        // while the account graph still exists. These are reads only. If either
        // fails, nothing has been changed and the error is surfaced to Settings.
        let cleanupInventory = try await dbPool.read { db -> ([String], [OutboxMessage]) in
            let caldavIds = try CalDAVConfig
                .filter(Column("accountId") == acctId)
                .fetchAll(db)
                .map(\.id)
            let outboxMessages = try OutboxMessage
                .filter(Column("accountId") == acctId)
                .fetchAll(db)
            return (caldavIds, outboxMessages)
        }
        // A raw current access token is the most we retain for the one-shot
        // upstream watch stop. It is never persisted as cleanup debt and may be
        // stale; durable worker delivery-gate removal remains authoritative.
        let upstreamAccessToken: String?
        switch account.provider {
        case .gmail, .outlook:
            upstreamAccessToken = ProviderCredentialStore.shared.current(accountId: acctId)?.accessToken
        default:
            upstreamAccessToken = nil
        }

        let push = PushNotificationService.shared
        let wasPrimary = account.isPrimary
        // Fail closed before the DB commit so process death can never leave a
        // committed deletion with usable NSE identity. If the row remains live,
        // the catch below or launch-time mirrorAllState restores both mirrors.
        NSEDataBridge.removeAccountFromMirrors(
            accountId: acctId,
            email: account.emailAddress
        )
        let cleanupGeneration = await push.prepareRemovedAccountCleanup(
            account,
            caldavConfigIds: cleanupInventory.0,
            outboxAttachmentDirNames: cleanupInventory.1.compactMap(\.attachmentsDirName)
        )

        // Account removal is authoritative over optimistic settings edits.
        // Await any write already admitted to GRDB, fence queued closures, and
        // purge retry/overlay state before the row-delete transaction begins.
        await AccountFieldPersistenceStore.production.discardAccount(acctId)
        // The account's calendar operations, whose saved put-back files (#718) go with it. They are
        // counted again inside the delete: a drain may have saved more since the user was warned
        // (a file is saved before its record is kept, so a record kept before this transaction has
        // its files on the device already). More than the warning said refuses the removal.
        let calendarOpIds: [String]
        do {
            calendarOpIds = try await dbPool.write { db -> [String] in
                let held = try LateCalendarFailureStore.heldFiles(db, accountId: acctId)
                let count = LateCalendarFailureStore.heldFileCount(held)
                if count > warnedSavedFiles { throw AccountRemovalSavedFilesGrew(savedFiles: count) }
                // The same for unsent emails (#864): one queued since the warning is not deleted unseen.
                let unsent = try Self.unsentOutboxCount(db, accountId: acctId)
                if unsent > warnedUnsentEmails { throw AccountRemovalUnsentEmailsGrew(unsentEmails: unsent) }
                let ids = try PendingCalendarOperationQueries.idsOfAccount(db, accountId: acctId)
                try Self.removeAccountRowsTxn(db, accountId: acctId, wasPrimary: wasPrimary)
                return ids
            }
        } catch {
            await AccountFieldPersistenceStore.production.reactivateAccount(acctId)
            await push.cancelPreparedRemovedAccountCleanup(generation: cleanupGeneration)
            // The DB row is still authoritative. Re-derive both maps rather
            // than restoring a possibly stale captured Account snapshot.
            NSEDataBridge.mirrorAccountIdentity()
            throw error
        }
        EmailFilter.invalidateUserEmailCache()
        // Its emails' reminders went with it: the list is read anew, and their planned notices go (#2418).
        ReminderBuilder.invalidateCache()
        // The delete committed, the account's chat words with it: the store forgets them too (ADR-IOS-117).
        await ChatFieldWords.shared.forgetAccount(acctId)
        AssistantAsksFirst.forget(accountId: acctId)
        GoogleAssistantCalls.forget(accountId: acctId)

        // Converge the mirrors now that the delete has committed. This is NOT a
        // second attempt at the pre-commit clearing above — that clearing is
        // what closes the commit-to-mirror window, and it stays. This pass
        // repairs the collateral damage the clearing can do:
        // `removeAccountFromMirrors` drops any `nse.accountMap` entry whose KEY
        // matches the removed address, not only the one whose VALUE is the
        // removed id, so removing one of two accounts that share an address
        // takes the SURVIVOR's entry with it — and `mirrorAccountMap`'s
        // mail-over-calendar precedence means the shared key normally belongs
        // to the survivor. Without this, the survivor is unresolvable to the
        // extension (`findAccountId` misses, `handleIMAPReconnect` returns
        // without re-subscribing) until the next foreground return.
        //
        // The precondition is the COMMIT above and nothing else: both halves
        // read only the `account` table, `removeAccountRowsTxn` performs an
        // unconditional `Account.deleteOne` inside that one transaction (its
        // last statement is a CONDITIONAL primary-account promotion, which
        // writes `isPrimary` — not a mirrored column — and cannot resurrect the
        // deleted row), and nothing later in this method writes that table — so
        // from here on, every point is equally safe and a re-derivation cannot
        // name the removed account.
        // ⚠️ Do NOT read the credential delete in `disconnectAccount` as part
        // of this precondition; it is irrelevant to what the pass derives. It
        // is placed as early as the commit allows on purpose: below
        // `disconnectAccount` it would hold the SURVIVOR unresolvable across a
        // network teardown (`provider.disconnect()`) and a SyncEngine hop that
        // can queue behind a running sync — which is the very outage this pass
        // exists to prevent. The cost paid for the early slot is that this actor
        // blocks on two synchronous `account`-table reads before the runtime
        // fence in `disconnectAccount` has run — and the cost that matters is
        // ACQUIRING each reader, not running the query: `IOS-PERF-001`'s
        // evidence is that the waits bottom out in `GRDB.Pool.get`, and at this
        // slot the removed account's own sync is still live and contending for
        // the same pool. Do NOT price that contention off GRDB's default pool of
        // five: `AppDatabase.makeConfiguration` sets `maximumReaderCount = 64`,
        // raised from 10 after a repro caught MainActor blocked 6.7s, against an
        // observed burst ceiling of ~15 — so `Pool.get` essentially never blocks
        // here. The early slot is cheap, not merely worth it. Quoting the library
        // default as if it were the configured value argues for moving this call
        // below the teardown, which the paragraph above forbids.
        NSEDataBridge.mirrorAccountIdentity()

        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)

        // This actor enters disconnectAccount synchronously: it tombstones the
        // account, removes every runtime route, invalidates OAuth/queue state,
        // and deletes credentials before that method reaches its first await.
        await disconnectAccount(account, deletingCredentials: cleanupInventory.0)

        await push.commitPreparedRemovedAccountCleanup(
            generation: cleanupGeneration,
            capturedOAuthAccessToken: upstreamAccessToken
        )
        for message in cleanupInventory.1 {
            message.deleteAttachments()
        }
        for opId in calendarOpIds {
            CalendarPutBackFiles.remove(opId: opId)
        }

        // The local removal is complete. Remote attempts must not hold Settings
        // open: every action was persisted before commit and foreground/launch
        // retries it after a failure or process death. Only this immediate pass
        // can use the raw token snapshot; relaunch sends an empty token, which
        // still revokes worker ownership and its subscription record.
        Task {
            await push.retryPendingRemovedAccountCleanups(
                onlyEmail: account.emailAddress
            )
        }

        // Rerun the foreground consent-status scan so the banner drops the
        // just-removed account from its error list immediately.
        Task { @MainActor in
            await PushNotificationService.shared.checkPushConsentStatusForForeground()
        }

        // FTS is derived and follows the authoritative commit, but a failure
        // still contains removed-account content. Surface the partial result
        // truthfully instead of logging false success.
        do {
            try await SearchIndex.shared.removeMessagesForAccount(accountId: acctId)
            BackgroundSyncLogger.logDebug("[AccountManager] Cleaned up FTS entries for removed account \(acctId)")
        } catch {
            BackgroundSyncLogger.logDebug("[AccountManager] Removed account but FTS cleanup failed for \(acctId): \(error)")
            throw AccountRemovalError.searchIndexCleanupFailed(error.localizedDescription)
        }
    }

    /// The whole database side of account removal, in ONE transaction.
    ///
    /// `nonisolated static` so tests can drive the real thing: `removeAccount`
    /// itself needs providers, Keychain and push unsubscription, none of which a
    /// unit test can stand up, and the invariant that matters here — **nothing of a
    /// removed account's mail is left behind** — is entirely a property of this
    /// transaction. Same idiom as `AccountManagerUidValidityReset
    /// .uidValidityResetPurgeTxn` and `SyncEngine.deleteConfirmedGhostHeaders`.
    nonisolated static func removeAccountRowsTxn(
        _ db: Database, accountId: String, wasPrimary: Bool
    ) throws {
        // Clean up non-cascaded tables first
        try PendingOperation.filter(Column("accountId") == accountId).deleteAll(db)
        try db.execute(sql: "DELETE FROM messageAICache WHERE key LIKE ? || ':%'", arguments: [accountId])
        // The account's chats' unsent words go with its AI data (ADR-IOS-117).
        try ChatFieldWords.deleteAccount(accountId, db: db)
        // Cascade: account → folders → messageHeaders → outboxMessages.
        // (messageBody is NO LONGER on this chain — see the explicit delete below.)
        try Account.deleteOne(db, key: accountId)
        // `messageBody` is keyed by CONTENT key, not by `messageHeader.id`, and
        // Stage D (`v70_dropMessageBodyHeaderFK`) removed the FK that used to carry
        // it out on the cascade. Without this the removed account's cached email
        // HTML would stay in the database with no header, and nothing reclaims a
        // body that has no header (the evict reads headers, #1433). LIKE-escaped
        // (account ids are colon-free UUIDs today, so this is hygiene rather than a
        // fix) — content keys share the header id's `accountId:folderPath:` prefix,
        // so one prefix covers every folder of the account. AFTER the cascade, so the
        // HTML-cache pair's body-delete trigger (migration v116) finds no header to
        // rewrite just before it is deleted.
        try db.execute(
            sql: #"DELETE FROM messageBody WHERE id LIKE ? ESCAPE '\'"#,
            arguments: [MessageIdentity.escapeForLike(accountId) + ":%"])

        // Promote next oldest active account to primary if we just removed the primary.
        // Only an account with mail: a calendar-only one cannot send, so with none left no
        // account is primary until the next mail account is added (#1596).
        if wasPrimary {
            try db.execute(sql: """
                UPDATE account SET isPrimary = 1
                WHERE id = (SELECT id FROM account WHERE isActive = 1 AND calendarOnly = 0 ORDER BY createdAt LIMIT 1)
            """)
        }
    }

    /// What a password update works from, read once as its first step.
    private struct PasswordUpdatePlan: Sendable {
        /// The account row as stored when the update started.
        let account: Account
        /// The account has mail: the mail server must accept the new password.
        let updatesMail: Bool
        /// The calendar the new password is checked against, if any.
        let calendar: CalDAVConfig?
        /// Whether a calendar refusal fails the whole update (`true`), or leaves
        /// the calendar as it is while the mail update goes ahead (`false`).
        let calendarMustAccept: Bool
    }

    /// Snapshot the account and its calendar for a password update.
    ///
    /// `promptAccount` is the account as it was when the password prompt opened.
    /// If it was removed since, or now signs in differently, the update stops here.
    private func passwordUpdatePlan(for promptAccount: Account, newPassword: String) async throws -> PasswordUpdatePlan {
        guard promptAccount.provider.signInMethod == .password else {
            throw ReauthenticationError.signInMethodMismatch
        }
        let accountId = promptAccount.id
        let (stored, calendar) = try await dbPool.read { db in
            (try Account.fetchOne(db, key: accountId),
             try CalDAVConfig.filter(Column("accountId") == accountId).fetchOne(db))
        }
        guard let stored, stored.signsInLike(promptAccount) else {
            throw ReauthenticationError.accountChanged
        }

        // A calendar-only account is its calendar: the calendar step alone.
        if stored.calendarOnly {
            guard let calendar else { throw ReauthenticationError.accountChanged }
            return PasswordUpdatePlan(account: stored, updatesMail: false, calendar: calendar, calendarMustAccept: true)
        }
        guard let calendar else {
            return PasswordUpdatePlan(account: stored, updatesMail: true, calendar: nil, calendarMustAccept: false)
        }
        if stored.provider.mailAndCalendarShareOnePassword {
            return PasswordUpdatePlan(account: stored, updatesMail: true, calendar: calendar, calendarMustAccept: true)
        }
        // A calendar added to a mail account follows the new mail password only
        // when it had the same password, or already has the new one (an earlier
        // update saved the calendar and then failed to save the mail). Compared
        // here in memory; no value is kept or logged.
        let mailPassword = KeychainHelper.loadString(key: KeychainHelper.passwordKey(accountId: accountId))
        let calendarPassword = KeychainHelper.loadString(key: "caldav_password_\(calendar.id)")
        let calendarFollowsMail = calendarPassword != nil
            && (calendarPassword == mailPassword || calendarPassword == newPassword)
        return PasswordUpdatePlan(
            account: stored,
            updatesMail: true,
            calendar: calendarFollowsMail ? calendar : nil,
            calendarMustAccept: false
        )
    }

    /// A calendar provider for `config` signing in with `password`, built only
    /// once the server accepted it (the discovery `setupCalDAV` runs).
    private func acceptedCalDAVProvider(config: CalDAVConfig, password: String) async throws -> CalDAVProvider {
        guard let serverURL = URL(string: config.serverURL) else {
            throw CalDAVError.discoveryFailed("Invalid server URL: \(config.serverURL)")
        }
        let client = makeCalDAVClient(username: config.username, password: password)
        let discovery = try await CalDAVDiscovery.discover(serverURL: serverURL, client: client)
        return CalDAVProvider(client: client, calendarHomeURL: discovery.calendarHomeURL, serverBaseURL: serverURL)
    }

    /// Check a new password with what it signs in to, then save it and make it
    /// live. The one entry point for every account that signs in with a password:
    /// - Mail and calendar on one password (iCloud): both must accept it, then
    ///   both are saved. Any failure saves nothing.
    /// - Mail with a calendar that had the same password, or already has the new
    ///   one: the mail must accept it; the calendar follows only if it accepts
    ///   too, and is otherwise left as it was. A calendar with a different
    ///   password is left as it is.
    /// - Calendar only: the calendar must accept it.
    ///
    /// `promptAccount` is the account as it was when the password prompt opened;
    /// if it was removed or its sign-in changed since, nothing is saved and
    /// `ReauthenticationError.accountChanged` is thrown. A refused password is
    /// thrown as `ProviderError.authenticationFailed`. The checks never mark the
    /// account for signing in again; the mail provider made live reports.
    func updatePassword(_ newPassword: String, for promptAccount: Account) async throws {
        let plan = try await passwordUpdatePlan(for: promptAccount, newPassword: newPassword)
        let account = plan.account

        // Test the mail connection with the new password before saving. The probe
        // reports only to a local flag, never to the account: a mistyped password
        // must not mark a working account.
        var mailProbe: IMAPProvider?
        if plan.updatesMail {
            let testProvider = try createIMAPProvider(for: account, passwordOverride: newPassword)
            let probe = PasswordProbeOutcome()
            testProvider.attachSignInOutcomeReporter { outcome in
                if outcome == .credentialsRefused { probe.refused.withLock { $0 = true } }
            }
            do {
                try await testProvider.connect()
            } catch {
                if probe.refused.withLock({ $0 }) { throw ProviderError.authenticationFailed }
                throw error
            }
            mailProbe = testProvider
        }

        // Then the calendar, with the same password.
        var acceptedCalendar: (config: CalDAVConfig, provider: CalDAVProvider)?
        if let config = plan.calendar {
            do {
                acceptedCalendar = (config, try await acceptedCalDAVProvider(config: config, password: newPassword))
            } catch {
                let refused = Self.isCalDAVAuthError(error)
                if refused, !plan.calendarMustAccept {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Reauth] Calendar did not accept the new password; it keeps its own (account \(account.id.prefix(8)))") }
                } else {
                    try? await mailProbe?.disconnect()
                    if refused { throw ProviderError.authenticationFailed }
                    throw error
                }
            }
        }

        guard !isRuntimeRemoved(account.id) else {
            try? await mailProbe?.disconnect()
            throw ReauthenticationError.accountChanged
        }

        // Save. The calendar goes first: if the mail save then fails, the next
        // attempt still finds what it needs to finish (iCloud saves both again; a
        // calendar that follows the mail password already has it).
        do {
            if let acceptedCalendar {
                try KeychainHelper.save(newPassword, for: "caldav_password_\(acceptedCalendar.config.id)")
            }
            if mailProbe != nil {
                try KeychainHelper.save(newPassword, for: KeychainHelper.passwordKey(accountId: account.id))
            }
        } catch {
            try? await mailProbe?.disconnect()
            throw error
        }

        if let acceptedCalendar {
            calendarProviders[account.id] = acceptedCalendar.provider
        }
        if let mailProbe {
            // Replace the active provider; it reports sign-in outcomes from here on.
            let replaced = installAcceptedPasswordProbeAsLive(mailProbe, accountId: account.id)
            let queue = ProviderWorkQueue(provider: mailProbe, maxConcurrency: SyncConfig.imapMaxConnectionCeiling)
            workQueues[account.id] = queue
            await syncEngine.register(accountId: account.id, provider: mailProbe, workQueue: queue)
            // The replaced provider's IDLE would hold it, and its open session, until
            // the server ended it: the app's own stops reach only the live provider.
            // Not `disconnect()`, which would end work still running on it; its other
            // connections close when that work lets go of it.
            await replaced?.stopIdle()
            if isRuntimeRemoved(account.id) {
                providers.removeValue(forKey: account.id)
                workQueues.removeValue(forKey: account.id)
                calendarProviders.removeValue(forKey: account.id)
                await queue.invalidate()
                await syncEngine.remove(accountId: account.id)
                try? await mailProbe.disconnect()
                throw ReauthenticationError.accountChanged
            }
        }
        authFailedAccounts.remove(account.id)
        if mailProbe != nil { liveProviderConnected(account) }
    }

    /// Re-authenticate an account that signs in with OAuth and reconnect it.
    /// Throws `ReauthenticationError.signInMethodMismatch` for an account that
    /// signs in with a password (`updatePassword` is its path).
    /// `isSameMailbox` asks the user; see `signInAgain`.
    func reauthenticateOAuth(for account: Account, isSameMailbox: @escaping SameMailboxCheck) async throws {
        switch account.provider {
        case .gmail: try await reauthenticateGmail(for: account, isSameMailbox: isSameMailbox)
        case .outlook: try await reauthenticateMicrosoft(for: account, isSameMailbox: isSameMailbox)
        case .imap, .icloud, .caldav: throw ReauthenticationError.signInMethodMismatch
        }
    }

    /// Re-authenticate Gmail via OAuth and reconnect.
    func reauthenticateGmail(
        for account: Account,
        isSameMailbox: @escaping SameMailboxCheck,
        service: OAuthService? = nil,
        reconnect: (@Sendable (Account) async throws -> Void)? = nil
    ) async throws {
        guard account.provider == .gmail else { return }
        let google: OAuthService
        if let service { google = service } else { google = await oauthService }
        try await signInAgain(to: account, isSameMailbox: isSameMailbox, reconnect: reconnect) {
            let tokens = try await google.authenticateGoogle(loginHint: account.emailAddress)
            if !account.calendarOnly { try GmailPermissionMissing.check(tokens) }
            return (tokens, [try await google.fetchGoogleUserInfo(accessToken: tokens.accessToken).email])
        }
    }

    /// Re-authenticate Outlook via OAuth and reconnect.
    func reauthenticateMicrosoft(
        for account: Account,
        isSameMailbox: @escaping SameMailboxCheck,
        service: OAuthService? = nil,
        reconnect: (@Sendable (Account) async throws -> Void)? = nil
    ) async throws {
        guard account.provider == .outlook else { return }
        let microsoft: OAuthService
        if let service { microsoft = service } else { microsoft = await oauthService }
        try await signInAgain(to: account, isSameMailbox: isSameMailbox, reconnect: reconnect) {
            let tokens = try await microsoft.authenticateMicrosoft(loginHint: account.emailAddress)
            return (tokens, try await microsoft.fetchMicrosoftUserInfo(accessToken: tokens.accessToken).addresses)
        }
    }

    /// Asks the user whether the mailbox of the address they signed in with is this account's.
    typealias SameMailboxCheck = @MainActor @Sendable (_ signedInAs: String) async -> Bool

    /// Installs what `signIn` returns, a new sign-in and the addresses the provider gives for it (never
    /// none), and reconnects. When none of those addresses is the account's own, one that belongs to
    /// another account in the app is refused, and for any other the user is asked: the stored address can
    /// have been edited in Settings (once possible) and changed at the provider. Until then the installed
    /// sign-in stays, and the stored address stays here (`storeOwnAddress` corrects it).
    private func signInAgain(
        to account: Account,
        isSameMailbox: SameMailboxCheck,
        reconnect: (@Sendable (Account) async throws -> Void)?,
        signIn: @Sendable () async throws -> (tokens: OAuthTokens, addresses: [String])
    ) async throws {
        guard !isRuntimeRemoved(account.id) else { throw ProviderError.authenticationFailed }
        try ProviderCredentialStore.shared.migrateLegacy(accountId: account.id)
        let generation = ProviderCredentialStore.shared.activation(accountId: account.id)?.generation
        let (tokens, addresses) = try await signIn()
        guard let signedInAs = addresses.first else { throw OAuthError.noAddress }
        if !addresses.contains(where: { Account.isSameAddress($0, account.emailAddress) }) {
            for address in addresses {
                if let known = try await existingAccount(forEmail: address, provider: account.provider),
                   known.id != account.id {
                    throw ReauthenticationError.differentAccount
                }
            }
            guard await isSameMailbox(signedInAs) else { throw ReauthenticationError.notConfirmed }
        }
        // No suspension from here to the install: the account may have been removed, or signed in
        // elsewhere in the app, during the sign-in or the question.
        guard !isRuntimeRemoved(account.id),
              ProviderCredentialStore.shared.activation(accountId: account.id)?.generation == generation else {
            throw ProviderError.authenticationFailed
        }
        try installOAuthCredentials(accountId: account.id, tokens: tokens, expectedGeneration: generation)

        // Reconnect with fresh tokens
        if let reconnect { try await reconnect(account) }
        else {
            await disconnectAccount(account)
            try await connectAccount(account)
        }
    }
}

/// Why a re-authentication stopped without saving anything.
enum ReauthenticationError: Error, Equatable {
    /// The account does not sign in the way the call expects (a password
    /// update for an OAuth account, or an OAuth sign-in for a password account).
    case signInMethodMismatch
    /// The account was removed, or now signs in differently, since the password
    /// prompt opened.
    case accountChanged
    /// The user signed in with another account that is in the app too.
    case differentAccount
    /// The user did not say that the address they signed in with is this account's mailbox.
    case notConfirmed
}

/// What a password probe's own sign-in reporter recorded. Local to one
/// `updatePassword` call; never reaches `authFailedAccounts`.
private final class PasswordProbeOutcome: Sendable {
    let refused = Mutex(false)
}
