/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// **The system property: which addresses are the user's own follows the accounts at once.** An email from
/// an address added, edited or removed in this start of the app is judged by the accounts as they are now.
///
/// Drives the app's own add, address edit and removal on an installed database. Only the mail server is a
/// stand-in, on a loopback port.
@Suite("The user's own addresses follow the accounts", .serialized, .processGlobalState)
struct OwnAddressesFollowAccountsTests {
    @Test("An account added, given another address and removed: its address is the user's own exactly while it has it")
    func ownAddressesFollowTheAccounts() async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": []])
        try server.start()
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let suiteName = "OwnAddressesFollowAccountsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let nseDefaults = try #require(UserDefaults(suiteName: "group.ai.tabmail"))
        let mirrors = ["nse.accountMap", "nse.imapAccounts"].map { ($0, nseDefaults.string(forKey: $0)) }
        await PushNotificationService.shared._setRemovedAccountCleanupDependenciesForTesting(
            client: nil, defaults: SendableRemovedAccountCleanupDefaults(value: defaults))
        let manager = AccountManager.shared
        manager.setIMAPUseTLSOverrideForTesting(false)
        EmailFilter.invalidateUserEmailCache()

        var added: Account?
        do {
            try await check(server: server, pool: pool) { added = $0 }
        } catch {
            Issue.record("\(error)")
        }

        if let id = added?.id {
            if let live = await manager.provider(accountId: id) { try? await live.disconnect() }
            await manager.unregisterProviderForTesting(accountId: id)
            await manager.syncEngine.remove(accountId: id)
            KeychainHelper.delete(key: KeychainHelper.passwordKey(accountId: id))
        }
        manager.setIMAPUseTLSOverrideForTesting(nil)
        await PushNotificationService.shared._setRemovedAccountCleanupDependenciesForTesting(client: nil, defaults: nil)
        defaults.removePersistentDomain(forName: suiteName)
        for (key, value) in mirrors {
            if let value { nseDefaults.set(value, forKey: key) } else { nseDefaults.removeObject(forKey: key) }
        }
        server.stop()
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        EmailFilter.invalidateUserEmailCache()
    }

    @Test("A Google or Outlook account's address is the user's own once its row is stored, before its sign-in is", arguments: [AccountProvider.gmail, .outlook])
    func oauthAccount(provider: AccountProvider) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        EmailFilter.invalidateUserEmailCache()
        defer {
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
            EmailFilter.invalidateUserEmailCache()
        }
        let email = "own-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        #expect(!EmailFilter.isSelfSent(email), "control: read before the account is added")
        let whileSigningIn = Mutex(false)
        _ = try await AccountManager.persistNewOAuthAccount(
            Account(emailAddress: email, displayName: "Own", provider: provider), database: PrioritizedDatabase(pool: pool)
        ) { _ in whileSigningIn.withLock { $0 = EmailFilter.isSelfSent(email) } }
        #expect(whileSigningIn.withLock { $0 })
        #expect(EmailFilter.isSelfSent(email))
    }

    /// The server is on a loopback port: it holds the connection until the address was asked for, then
    /// answers with no calendar.
    @Test("A calendar account whose setup fails leaves no address behind, also when it was asked for during the setup",
          arguments: [true, false])
    func calendarAccountThatFails(askedBefore: Bool) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": []])
        try server.start()
        server.holdGreetings()
        let nseDefaults = try #require(UserDefaults(suiteName: "group.ai.tabmail"))
        let mirrors = ["nse.accountMap", "nse.imapAccounts"].map { ($0, nseDefaults.string(forKey: $0)) }
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        EmailFilter.invalidateUserEmailCache()
        defer {
            server.stop()
            for (key, value) in mirrors {
                if let value { nseDefaults.set(value, forKey: key) } else { nseDefaults.removeObject(forKey: key) }
            }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
            EmailFilter.invalidateUserEmailCache()
        }
        let email = "own-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        // Without this read the first one is during the setup, as in an app just started.
        if askedBefore { #expect(!EmailFilter.isSelfSent(email), "control: read before the account is added") }
        let port = server.port
        let adding = Task { () -> Bool in
            do {
                _ = try await AccountManager.shared.addCalDAVAccount(
                    serverURL: "https://127.0.0.1:\(port)", username: email, password: "synthetic-password", displayName: nil)
                return true
            } catch { return false }
        }
        for _ in 0..<500 where server.heldGreetingCount() == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let reached = server.heldGreetingCount()
        let duringSetup = EmailFilter.isSelfSent(email)
        server.releaseGreetings()
        let added = await adding.value

        #expect(reached > 0, "control: the setup reached the server")
        #expect(duringSetup, "the account's address while it is set up")
        #expect(!added, "control: the setup failed")
        #expect(try await pool.read { try Account.fetchCount($0) } == 0, "control: rolled back")
        #expect(!EmailFilter.isSelfSent(email))
    }

    private func check(server: FakeIMAPServer, pool: DatabasePool, added: (Account) -> Void) async throws {
        let first = "first-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        let second = "second-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        #expect(!EmailFilter.isSelfSent(first), "control: nobody's address yet, asked before the account is added")

        let account = try await AccountManager.shared.addIMAPAccount(
            displayName: "Own", email: first, username: server.username, password: server.password,
            imapHost: "127.0.0.1", imapPort: server.port, smtpHost: "127.0.0.1", smtpPort: 1)
        added(account)
        #expect(try await pool.read { try Account.fetchOne($0, key: account.id) }?.emailAddress == first, "control: added")
        #expect(EmailFilter.isSelfSent(first), "added")

        // Each step starts as after a restart, with the addresses read before it.
        EmailFilter.invalidateUserEmailCache()
        #expect(EmailFilter.isSelfSent(first), "control: read before the edit")
        try await AccountFieldPersistenceStore.persist(
            accountId: account.id, field: .emailAddress, value: .text(second), database: PrioritizedDatabase(pool: pool))
        #expect(try await pool.read { try Account.fetchOne($0, key: account.id) }?.emailAddress == second, "control: edited")
        #expect(EmailFilter.isSelfSent(second), "the new address")
        #expect(!EmailFilter.isSelfSent(first), "the address before")

        EmailFilter.invalidateUserEmailCache()
        #expect(EmailFilter.isSelfSent(second), "control: read before the removal")
        let stored = try #require(try await pool.read { try Account.fetchOne($0, key: account.id) })
        try await AccountManager.shared.removeAccount(stored, warnedSavedFiles: 0, warnedUnsentEmails: 0)
        #expect(try await pool.read { try Account.fetchCount($0) } == 0, "control: removed")
        #expect(!EmailFilter.isSelfSent(second), "removed")
    }
}
