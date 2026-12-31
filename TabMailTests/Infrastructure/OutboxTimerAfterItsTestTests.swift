/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// THE SYSTEM PROPERTY: what a test left never starts an Outbox round on a later test's database. An email in its undo
/// window leaves a timer, which fires seconds after the test that sent it (#1221). A connected demo account lets a round
/// start without a network.
@Suite("What a test left to the Outbox ends with that test", .serialized)
struct OutboxTimerAfterItsTestTests {
    @Test("A later test's database is never read by an earlier test's Outbox timer")
    func timerNeverReachesTheNextTest() async throws {
        let holdUntil = Mutex(Date.distantPast)
        try await ProcessGlobalTestState.withLock {
            let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
            defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
            let account = try FolderEpochTestFixture.makeAccount(id: "timer-first", provider: .imap, pool: pool)
            var message = OutboxMessage(
                accountId: account.id, draft: DraftMessage(to: ["recipient@example.com"], subject: "Hello", body: "Body"))
            let end = Date().addingTimeInterval(1.5)
            message.holdUntil = end
            holdUntil.withLock { $0 = end }
            let row = message
            try await pool.write { try row.insert($0) }
            await AccountManager.shared.drainOutbox()
            #expect(await AccountManager.shared.outboxWakeUp != nil, "control: the round left a timer")
        }

        let rounds = Mutex(0)
        try await ProcessGlobalTestState.withLock {
            let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(trace: { sql in
                if sql.contains(#""outboxMessage""#), sql.contains("SELECT") { rounds.withLock { $0 += 1 } }
            })
            defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
            try #require(holdUntil.withLock { $0 } > Date(), "control: the timer hasn't fired yet")
            rounds.withLock { $0 = 0 }
            try await Task.sleep(for: .seconds(3))
            let seen = rounds.withLock { $0 }
            #expect(seen == 0, "the earlier test's round read this test's Outbox")
            await AccountManager.shared.drainOutbox()
            let own = rounds.withLock { $0 }
            #expect(own > seen, "control: a round on this database is seen")
        }
    }

    private struct Fails: Error {}

    /// With the demo account's work queue there, a round runs without a network too: its sends need none.
    @Test("Without a network a later test's Outbox starts no round for the demo account an earlier test connected",
          arguments: [false, true])
    func demoAccountNeverReachesTheNextTest(fails: Bool) async throws {
        do {
            try await ProcessGlobalTestState.withLock {
                await AccountManager.shared.registerProviderForTesting(
                    accountId: DemoSeed.demoAccountId, provider: MockEmailProvider())
                if fails { throw Fails() }
            }
        } catch is Fails {}

        let rounds = Mutex(0)
        try await ProcessGlobalTestState.withLock {
            let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(trace: { sql in
                if sql.contains(#""outboxMessage""#), sql.contains("SELECT") { rounds.withLock { $0 += 1 } }
            })
            defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
            let wasConnected = NetworkMonitor.checkConnected()
            defer { NetworkMonitor.setConnectedForTesting(wasConnected) }
            NetworkMonitor.setConnectedForTesting(false)
            rounds.withLock { $0 = 0 }
            await AccountManager.shared.drainOutbox()
            let seen = rounds.withLock { $0 }
            #expect(seen == 0, "a round ran without a network")
            await TestProviderRegistry.withRegisteredProvider(accountId: DemoSeed.demoAccountId, provider: MockEmailProvider()) {
                await AccountManager.shared.drainOutbox()
            }
            let own = rounds.withLock { $0 }
            #expect(own > seen, "control: with the demo account a round runs, and is seen")
        }
    }
}
