import Foundation
import Testing
@testable import TabMail

/// The first start after the user opened the app keeps the connections the launch is
/// making (#2084). Every other start drops them, as they may have died in the background.
///
/// Each test runs what `syncStartup` runs for its first reads, in that order: the
/// scheduler's `dropConnectionsIfStale`, then the quick sync of every account
/// (`AccountManager.backgroundPollRun`), against real IMAP accounts on a fake server.
/// The suite's harness and isolation are `ForegroundStartEffectTests`'.
extension ForegroundStartEffectTests {

    /// What the app went through before its first start.
    enum BeforeTheStart: String, CaseIterable, Sendable {
        case openedByTheUser
        case startedByIOSThenOpened
        case openedThenInTheBackground
        case neverSeenInFront
        case alreadyStartedOnce

        var keepsConnections: Bool { self == .openedByTheUser }

        /// Drives the app's own lifecycle handlers.
        @MainActor func happen() async {
            let app = DatabaseSuspension.shared
            switch self {
            case .openedByTheUser:
                app.appWillEnterForeground()
            case .startedByIOSThenOpened:
                app.beginBackgroundWork("silent-push")
                app.endBackgroundWork("silent-push")
                app.appWillEnterForeground()
            case .openedThenInTheBackground:
                app.appWillEnterForeground()
                app.appDidEnterBackground()
                app.appWillEnterForeground()
            case .neverSeenInFront:
                break
            case .alreadyStartedOnce:
                app.appWillEnterForeground()
                await SyncScheduler.shared.dropConnectionsIfStale(runResumeRecovery: true)
            }
        }
    }

    private func firstReads() async -> AccountManager.SyncResult {
        await SyncScheduler.shared.dropConnectionsIfStale(runResumeRecovery: true)
        return await AccountManager.shared.backgroundPollRun(accountEmail: nil, inboxOnly: false)
    }

    @Test("An account still connecting when the app's first sync starts: after a launch by the user it signs in once and its first sync succeeds; in every other case its connection is dropped",
          arguments: BeforeTheStart.allCases)
    func connectingAccountAtTheFirstStart(_ before: BeforeTheStart) async throws {
        try await withWorld { world in
            let server = world.server
            server.setMessages([Self.message(uid: 1)], in: "INBOX")
            let account = try await world.addAccount(connect: false)
            await before.happen()

            server.holdGreetings()
            defer { server.releaseGreetings() }
            let connect = Task { () -> Bool in
                do { try await AccountManager.shared.connectAccount(account); return true } catch { return false }
            }
            let connecting = await eventually { server.heldGreetingCount() == 1 }
            try #require(connecting, "precondition: the launch's connect waits for the server")

            let reads = Task { await self.firstReads() }
            await settle()
            server.releaseGreetings()
            let connected = await connect.value
            let run = await reads.value

            #expect(connected == before.keepsConnections, "\(before)")
            if before.keepsConnections {
                #expect(!run.failed, "the account's first sync succeeded")
                let dropped = server.logoutFdLog().count
                #expect(dropped == 0, "no connection was dropped: \(server.recordedCommands())")
            }
        }
    }

    @Test("A connection the launch made that died before the first sync is replaced within that sync's time limit")
    func deadConnectionAtLaunchIsReplaced() async throws {
        try await withWorld { world in
            let server = world.server
            server.setMessages([Self.message(uid: 1)], in: "INBOX")
            let account = try await world.addAccount(connect: false)
            await BeforeTheStart.openedByTheUser.happen()
            try await AccountManager.shared.connectAccount(account)
            let signInsBefore = server.recordedCommands().filter { $0.hasPrefix("LOGIN") }.count
            let died = server.dropLastLoggedInSession()
            try #require(died, "precondition: the launch's connection was live and is now dead")

            let start = ContinuousClock.now
            let run = await firstReads()
            let live = await AccountManager.shared.provider(for: account)
            let provider = try #require(live)
            // The user's next action needs the connection that died.
            let folders = try await provider.fetchFolders()
            let took = ContinuousClock.now - start

            #expect(!run.failed, "the first sync read the account")
            #expect(!folders.isEmpty)
            let signInsAfter = server.recordedCommands().filter { $0.hasPrefix("LOGIN") }.count
            #expect(signInsAfter > signInsBefore, "a new connection replaced the dead one")
            #expect(took < .seconds(SyncConfig.backgroundPerAccountTimeoutSeconds))
        }
    }

    @Test("The first start after a launch by the user leaves live IDLE alone; a start after the background replaces it",
          arguments: [BeforeTheStart.openedByTheUser, .openedThenInTheBackground])
    func liveIdleAtTheFirstStart(_ before: BeforeTheStart) async throws {
        try await withWorld(realIdle: true) { world in
            let server = world.server
            let account = try await world.addAccount(connect: true)
            await before.happen()
            let installed = await AccountManager.shared.provider(for: account) as? IMAPProvider
            let provider = try #require(installed)
            await provider.startIdle { _, _ in }
            let live = await eventually(seconds: 10) { server.idlingSessionCount() == 1 }
            try #require(live, "precondition: IDLE is live")

            await SyncScheduler.shared.dropConnectionsIfStale(runResumeRecovery: true)

            func idles() -> Int { server.recordedCommands().filter { $0.hasPrefix("IDLE") }.count }
            if before.keepsConnections {
                await settle()
                let count = idles()
                #expect(count == 1, "IDLE was not stopped and started again")
            } else {
                let replaced = await eventually(seconds: 10) { idles() == 2 && server.idlingSessionCount() == 1 }
                #expect(replaced, "IDLE came back on a new connection")
            }
        }
    }
}
