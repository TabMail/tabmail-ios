/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Sync timing promise 6: IMAP IDLE stays live in the foreground. The
/// UIDVALIDITY reset reaction ends every session of the account, IDLE's
/// included, so no pre-reset session outlives it. While the app is in the
/// foreground IDLE is wanted, and the reaction's teardown starts the next IDLE
/// session at once, on a fresh connection, with no further `startIdle()`. In the
/// background IDLE was already stopped, and the reaction starts none.
///
/// RED before the reaction kept the IDLE wish: it ended its sessions with
/// `disconnect()`, which turns IDLE off, so the foreground case stayed on
/// polling until the next return to the app.
///
/// Each case runs on its own fake server, database and provider.
@Suite("The UIDVALIDITY reset reaction keeps foreground IDLE live", .serialized, .processGlobalState)
struct UidValidityResetIdleTests {

    private static let oldEpoch = 710_001
    private static let newEpoch = 710_002

    enum AppState: String, CaseIterable, Sendable {
        /// IDLE started, as the app does in the foreground.
        case foreground
        /// IDLE started and then stopped, as the app does when it leaves the screen.
        case background
    }

    private static func message(uid: Int) -> FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
            From: Sender <sender@example.com>\r
            To: Receiver <receiver@example.com>\r
            Subject: reset idle \(uid)\r
            Date: \(TestFixtureDate.rfc2822(daysFromAnchor: -uid))\r
            Message-ID: <reset-idle-\(uid)@example.com>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            body\r

            """)
    }

    @Test("A UIDVALIDITY reset reaction ends the IDLE session; in the foreground the next IDLE session starts at once on a new connection, in the background none starts",
          arguments: AppState.allCases)
    func reactionKeepsForegroundIdleLive(_ state: AppState) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": [Self.message(uid: 9001)]])
        server.setUidValidity(Self.newEpoch, for: "INBOX")
        try server.start()
        defer { server.stop() }

        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let accountId = "reset-idle-\(state.rawValue)"
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: accountId, path: "INBOX", role: .inbox, pool: pool,
            totalCount: 2, lastKnownUidNext: 103, lastKnownUidValidity: Self.oldEpoch)
        try FolderEpochTestFixture.insertHeaders(accountId: accountId, path: "INBOX", uids: [101, 102], pool: pool)

        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let idleCommands = { server.recordedCommands().filter { $0.uppercased().hasPrefix("IDLE") }.count }
        await provider.startIdle { _, _ in }
        let idling = await OneSyncAtATimeTests.eventually { idleCommands() == 1 }
        let first = await provider.currentIdleServerForTesting()
        #expect(idling && first != nil, "setup: the first IDLE session never reached the wire")
        guard idling, let first else { await provider.stopIdle(); return }
        if state == .background { await provider.stopIdle() }

        await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            await AccountManager.shared.runUidValidityResetReaction(accountId: accountId, folderPath: "INBOX")
        }
        let folder = try FolderEpochTestFixture.readFolder(accountId: accountId, path: "INBOX", pool: pool)
        #expect(folder?.lastKnownUidValidity == Self.newEpoch, "setup: the reaction completed")

        switch state {
        case .foreground:
            // THE PROMISE: a new IDLE session, on a connection other than the
            // one the reaction ended, with no further startIdle().
            let resumed = await OneSyncAtATimeTests.eventually {
                guard let current = await provider.currentIdleServerForTesting() else { return false }
                return current !== first && idleCommands() >= 2
            }
            #expect(resumed, "IDLE stayed off after the reset reaction while the app was in the foreground: \(idleCommands()) IDLE command(s)")
        case .background:
            // Give a wrongly started session time to reach the wire.
            try? await Task.sleep(for: .seconds(1))
            let tracked = await provider.currentIdleServerForTesting() != nil
            #expect(!tracked && idleCommands() == 1,
                    "the reset reaction started IDLE in the background: \(idleCommands()) IDLE command(s), tracked=\(tracked)")
        }
        await provider.stopIdle()
    }

    enum Teardown: String, CaseIterable, Sendable {
        case disconnect
        case accountRemoval
    }

    /// The other side of the split teardown: ending the account's use of the provider (`disconnect()`, the
    /// account-removal teardown) clears the IDLE wish, so its IDLE session ends and none starts: no IDLE
    /// command and no sign-in after it, which would reconnect a removed account.
    @Test("Disconnecting or removing the account ends its IDLE session and starts none", arguments: Teardown.allCases)
    func teardownThatEndsTheAccountStartsNoIdle(_ teardown: Teardown) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": [Self.message(uid: 9001)]])
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()

        let commands = { (verb: String) in server.recordedCommands().filter { $0.uppercased().hasPrefix(verb) }.count }
        await provider.startIdle { _, _ in }
        let idling = await OneSyncAtATimeTests.eventually { commands("IDLE") == 1 && commands("LOGIN") > 0 }
        let started = await provider.currentIdleServerForTesting() != nil
        #expect(idling && started, "setup: the IDLE session never reached the wire")
        guard idling, started else { await provider.stopIdle(); return }
        // Every sign-in before the teardown, IDLE's included, has reached the server.
        let loginsBefore = commands("LOGIN")

        switch teardown {
        case .disconnect: try await provider.disconnect()
        case .accountRemoval: await provider.disconnectForAccountRemoval()
        }
        // Longer than an immediate relaunch takes to sign in (the foreground case's resume).
        try? await Task.sleep(for: .seconds(2))
        let tracked = await provider.currentIdleServerForTesting() != nil
        #expect(!tracked, "\(teardown.rawValue) left an IDLE session in the slot")
        #expect(commands("IDLE") == 1, "\(teardown.rawValue) started another IDLE session: \(commands("IDLE")) IDLE command(s)")
        #expect(commands("LOGIN") == loginsBefore, "\(teardown.rawValue) signed in again: \(commands("LOGIN") - loginsBefore) new LOGIN(s)")
    }
}
