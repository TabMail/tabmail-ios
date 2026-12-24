import Foundation
import GRDB
import Testing
@testable import TabMail

/// RootView's launch task connects every account and drains the queues once the account list fills. The app does both at
/// launch; the host of a unit-test run does neither, since its accounts are the running test's own (#1595).
@MainActor
@Suite("The launch task connects the accounts, but not in a unit-test run", .serialized, .processGlobalState)
struct LaunchConnectionTests {
    @Test("An account in a test's database is not connected by the host app, and its queued email is left alone")
    func theHostConnectsNothing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("tabmail.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let id = "launch-\(UUID().uuidString)"
        try await pool.write { db in
            var account = Account(emailAddress: "ann@example.com", displayName: "Ann", provider: .gmail)
            account.id = id
            try account.insert(db)
        }
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let previous = current
            current = appDb
            return previous
        }
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }

        // The host's account list reads the installed database again, and goes from empty to one account.
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline, await AccountManager.shared.provider(accountId: id) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let connected = await AccountManager.shared.provider(accountId: id) != nil
        #expect(!connected, "the host app connected the test's account")
        await AccountManager.shared.unregisterProviderForTesting(accountId: id)
    }

    @Test("The app connects every active account and then drains its queues at launch: only screenshots and unit tests skip it")
    func theAppStillDoesBoth() throws {
        let root = try Self.source("TabMail/Views/RootView.swift")
        let start = try #require(root.range(of: ".task(id: navigationStore.accounts.isEmpty) {"))
        let end = try #require(root.range(of: "DeviceSyncService.shared.aiCacheProbeHandler", range: start.upperBound..<root.endIndex))
        let task = String(root[start.upperBound..<end.lowerBound])

        // The ways out before the work: no account yet, and the two that never sync.
        let connect = try #require(task.range(of: "try? await manager.connectAccount(account)"))
        let before = String(task[..<connect.lowerBound])
        #expect(before.components(separatedBy: "return").count - 1 == 2, "nothing else leaves the task early")
        #expect(before.contains("guard !navigationStore.accounts.isEmpty else { return }"))
        #expect(before.contains("guard !ScreenshotMode.isActive, !ForegroundPollStart.isUnitTestHost else { return }"))
        #expect(before.contains("for account in accounts where account.isActive {"))
        #expect(task[connect.upperBound...].contains("await manager.reconcilePendingOperations()"))

        // Outside a debug build the app is never the host of a unit-test run.
        let poll = try Self.source("TabMail/Views/ForegroundPollStart.swift")
        #expect(poll.contains(
            "static let isUnitTestHost: Bool = { #if DEBUG "
            + "ProcessInfo.processInfo.environment[\"XCTestConfigurationFilePath\"] != nil #else false #endif }()"))
    }

    /// The file's code without its comments, with every run of whitespace made one space.
    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lines = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n").filter { !$0.drop(while: \.isWhitespace).hasPrefix("//") }
        return lines.joined(separator: "\n").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
