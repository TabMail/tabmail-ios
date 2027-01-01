/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A Gmail or Outlook account the Keychain holds no sign-in for, as after moving to another iPhone (#2481).
///
/// THE SYSTEM PROPERTY: the user is asked to sign in again exactly when the sign-in is not there. A Keychain that can't
/// answer now (a locked iPhone) asks for nothing, and a sign-in that turns up takes the question back.
/// Accounts with a password: `AccountPasswordUpdateTests`. What waits in the Outbox: `OutboxWaitingTests`.
@Suite("An account without a stored sign-in", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
struct MissingSignInTests {
    private static let goodTokens = ProviderCredentialStore.Tokens(
        accessToken: "access", refreshToken: "refresh", expiresAt: Date().addingTimeInterval(3600))

    /// Asks for a token as every mail and calendar request of the account does.
    private static func token(_ id: String, _ store: ProviderCredentialStore) async -> String? {
        let accessor = await AccountManager.shared.makeOAuthAccessor(
            accountId: id, email: "sam@example.com", store: store, refreshCoordinator: OAuthRefreshCoordinator()
        ) { _ in throw URLError(.notConnectedToInternet) }
        return try? await accessor(false)
    }

    private static func isAsked(_ id: String) async -> Bool {
        await AccountManager.shared.authFailedAccounts.contains(id)
    }

    @Test("The account asks to sign in again when it connects, and its email waits without a counted try",
          arguments: [AccountProvider.gmail, .outlook])
    func missing(kind: AccountProvider) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let account = try FolderEpochTestFixture.makeAccount(id: "missing-" + UUID().uuidString, provider: kind, pool: pool)
        await #expect(throws: (any Error).self) { try await AccountManager.shared.connectAccount(account) }
        #expect(await Self.isAsked(account.id))

        var message = OutboxMessage(
            accountId: account.id, draft: DraftMessage(to: ["recipient@example.com"], subject: "Waits", body: "Body"))
        message.holdUntil = Date().addingTimeInterval(-60)
        let queued = message
        try await pool.write { db in try queued.insert(db) }
        for _ in 0..<4 {
            await AccountManager.shared.drainOutbox()
            try #require(await OutboxDrainLatch.waitForClear())
        }
        let row = try #require(try await pool.read { db in try OutboxMessage.fetchOne(db, key: queued.id) })
        #expect(row.outboxStatus == .waits && row.holdUntil == nil)
        #expect(row.retryCount == 0)

        try await pool.write { db in try db.execute(sql: "DELETE FROM outboxMessage") }
        await AccountManager.shared.disconnectAccount(account)
        await AccountManager.shared.clearAuthFailed(account.id)
        #expect(await OutboxDrainLatch.waitForClear())
    }

    @Test("A Keychain that can't answer now asks for nothing, with a sign-in in it or not, and mail works once it can",
          arguments: [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable, errSecMissingEntitlement, errSecDecode],
          [false, true])
    func unreadable(status: OSStatus, isStored: Bool) async throws {
        let h = CredentialTestHarness(), id = "unreadable-" + UUID().uuidString
        if isStored { try h.provider.install(accountId: id, tokens: Self.goodTokens) }
        h.backend.failSharedReads(status: status)
        #expect(await Self.token(id, h.provider) == nil)
        #expect(await !Self.isAsked(id))
        h.backend.failSharedReads(status: nil)
        #expect(await Self.token(id, h.provider) == (isStored ? "access" : nil))
        #expect(await Self.isAsked(id) == !isStored)
        await AccountManager.shared.clearAuthFailed(id)
    }

    @Test("A sign-in that is there but damaged, or still in the old form, is not missing",
          arguments: [ProviderCredentialStore.pointerPrefix, "accessToken:", "refreshToken:"])
    func stillThere(prefix: String) async throws {
        let h = CredentialTestHarness(), id = "there-" + UUID().uuidString
        h.backend.insertShared(account: prefix + id, data: Data("synthetic".utf8))
        #expect(await Self.token(id, h.provider) == nil)
        #expect(await !Self.isAsked(id))
    }

    @Test("A sign-in that turns up takes the question back with the next request, but not another warning")
    func foundLater() async throws {
        let h = CredentialTestHarness(), id = "found-" + UUID().uuidString
        #expect(await Self.token(id, h.provider) == nil)
        try #require(await Self.isAsked(id))
        try h.provider.install(accountId: id, tokens: Self.goodTokens)
        #expect(await Self.token(id, h.provider) == "access")
        #expect(await !Self.isAsked(id))

        await AccountManager.shared.markAuthFailed(id)
        #expect(await Self.token(id, h.provider) == "access")
        #expect(await Self.isAsked(id), "a calendar permission can be missing while the mail works")
        await AccountManager.shared.clearAuthFailed(id)
    }

    @Test("A removed account and the demo account ask for nothing")
    func nobodyToAsk() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let removed = try FolderEpochTestFixture.makeAccount(id: "removed-" + UUID().uuidString, provider: .gmail, pool: pool)
        let h = CredentialTestHarness()
        let accessor = await AccountManager.shared.makeOAuthAccessor(
            accountId: removed.id, email: removed.emailAddress, store: h.provider, refreshCoordinator: OAuthRefreshCoordinator()
        ) { _ in throw URLError(.notConnectedToInternet) }
        // Removed between the request's first check and its look at the Keychain.
        let isRemoved = Mutex(false)
        h.backend.observeReads { _ in
            guard isRemoved.withLock({ old in defer { old = true }; return !old }) else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await AccountManager.shared.disconnectAccount(removed, deletingCredentials: [])
                done.signal()
            }
            done.wait()
        }
        _ = try? await accessor(false)
        #expect(AccountManager.shared.isRuntimeRemoved(removed.id))
        #expect(await !Self.isAsked(removed.id))

        let demo = try FolderEpochTestFixture.makeAccount(id: DemoSeed.demoAccountId, provider: .imap, pool: pool)
        // Other suites send from an account under this fixed id and may have left its mark.
        await AccountManager.shared.clearAuthFailed(demo.id)
        await #expect(throws: (any Error).self) { try await AccountManager.shared.connectAccount(demo) }
        #expect(await !Self.isAsked(demo.id))
    }
}
