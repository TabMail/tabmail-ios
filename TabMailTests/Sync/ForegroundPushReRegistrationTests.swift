/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A return's push re-registration runs beside stage 2, not before it (#1700; sync timing promise 4: a return runs
/// whatever is due at once). The return still runs the re-registration once per herd, and its consent check still
/// follows its subscribe.
///
/// Each test drives a fresh `SyncScheduler` test instance through `startForegroundPolling`. Its `foregroundWorkHook`
/// records every piece of work and takes all of it except "push", so stage 1 and the poll never sync ("poll" is
/// offered at the entry of `poll()`, so a record means stage 2 started). The push work runs for real: the app's
/// `PushNotificationService.subscribeAllAccounts` and consent check, on a test service whose worker client is a fake
/// transport (`PushRequestProtocol`) and whose worker-token read is a gate the test holds open, so `/subscribe` stays
/// pending as an expired Outlook subscription keeps it pending in the app.
/// `.processGlobalState`: the suite installs its own app database, session and push defaults.
@MainActor
@Suite("A return's push re-registration runs beside stage 2", .serialized, .processGlobalState)
struct ForegroundPushReRegistrationTests {

    /// Holds every `/subscribe` at its worker-token read until released.
    actor SubscribeGate {
        private(set) var entered = 0
        private var open = false
        private var parked: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            entered += 1
            if open { return }
            await withCheckedContinuation { parked.append($0) }
        }

        func release() {
            open = true
            for continuation in parked { continuation.resume() }
            parked = []
        }
    }

    /// A worker that knows every account's consent; counts the probes.
    final class CountingChecker: PushConsentChecking, @unchecked Sendable {
        private let probes = Mutex(0)
        var count: Int { probes.withLock { $0 } }
        func getGmailConsentStatus(userEmail: String, deviceId: String) async throws -> PushClient.PushConsentStatus {
            probes.withLock { $0 += 1 }
            return .ok
        }
        func getOutlookConsentStatus(userEmail: String, deviceId: String) async throws -> PushClient.PushConsentStatus {
            probes.withLock { $0 += 1 }
            return .ok
        }
    }

    private struct VisibleSettings: NotificationSettingsProviding {
        func currentVisibility() async -> NotificationVisibilitySnapshot {
            NotificationVisibilitySnapshot(authorizationStatus: .authorized, alertSetting: .enabled,
                lockScreenSetting: .enabled, notificationCenterSetting: .enabled)
        }
    }

    /// What one scheduler offered and started.
    @MainActor final class Record {
        var works: [String] = []
        var stageTwos: [String] = []
        func count(_ work: String) -> Int { works.filter { $0 == work }.count }
    }

    nonisolated static let email = "held@example.com"

    static func subscribes() -> Int {
        PushRequestProtocol.observed().filter { $0.path == "/subscribe" }.count
    }

    static func eventually(seconds: Double = 5, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    func makeScheduler(_ record: Record, service: PushNotificationService) -> SyncScheduler {
        let scheduler = SyncScheduler(foreground: true, stageTwo: { record.stageTwos.append($0) })
        scheduler.foregroundWorkHook = { work in
            record.works.append(work)
            return work != "push"
        }
        scheduler.pushServiceForTesting = service
        return scheduler
    }

    /// One signed-in Gmail account, a push service on the fake transport, and the gate. `body` gets the gate and the
    /// service; teardown opens the gate and waits for `herds` (the schedulers the body started) to finish before it
    /// restores the app's state, so no late subscribe or scan reaches another suite's database.
    func withWorld(
        checker: any PushConsentChecking,
        _ body: (SubscribeGate, PushNotificationService, inout [SyncScheduler]) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("t.sqlite").path, configuration: config)
        defer { TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let appDB = try AppDatabase(dbPool: pool)
        let previousDB = AppDatabase.shared.withLock { current -> AppDatabase? in
            let previous = current
            current = appDB
            return previous
        }
        defer { AppDatabase.shared.withLock { $0 = previousDB } }
        try await pool.write { db in
            var account = Account(emailAddress: Self.email, displayName: "Held", provider: .gmail)
            account.id = "held-account"
            try account.insert(db)
        }

        let previousSession = TabMailSessionStore.shared.loadActiveSession()?.data
        let previousDemo = DemoModeStore.shared.isActive
        let sessionData = try JSONSerialization.data(withJSONObject: [
            "access_token": "synthetic-worker-token", "refresh_token": "synthetic-refresh-token",
            "expires_at": Int(Date().addingTimeInterval(86400).timeIntervalSince1970),
            "user": ["id": "33333333-3333-4333-8333-333333333333", "email": "session@example.com"],
        ])
        _ = try TabMailSessionStore.shared.installNewSession(sessionData)
        DemoModeStore.shared.isActive = false
        defer {
            _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
            if let previousSession { _ = try? TabMailSessionStore.shared.installNewSession(previousSession) }
            DemoModeStore.shared.isActive = previousDemo
        }
        let standard = UserDefaults.standard
        let keys = [PushConfig.lastDeviceTokenKey, PushConfig.deviceIdKey, PushConfig.pushNotificationsEnabledKey]
        let previous = keys.map { standard.object(forKey: $0) }
        standard.set("apns-device-token", forKey: PushConfig.lastDeviceTokenKey)
        standard.set("test-device", forKey: PushConfig.deviceIdKey)
        standard.set(true, forKey: PushConfig.pushNotificationsEnabledKey)
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { standard.set(value, forKey: key) } else { standard.removeObject(forKey: key) }
            }
        }

        PushRequestProtocol.reset()
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [PushRequestProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let gate = SubscribeGate()
        let client = PushClient(baseURL: URL(string: "https://push.example.test")!, session: session,
            authTokenProvider: { await gate.pass(); return "synthetic-worker-token" })
        let service = PushNotificationService(pushClient: client, subscriptionAccessToken: { _ in "synthetic-provider-token" })
        await service._setNotificationSettingsProviderForTesting(VisibleSettings())
        await service._setConsentCheckerForTesting(checker)

        var herds: [SyncScheduler] = []
        let outcome: Result<Void, Error>
        do {
            try await body(gate, service, &herds)
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        await gate.release()
        let settled = await Self.eventually(seconds: 10) { herds.allSatisfy { !$0.herdInFlightForTesting } }
        for scheduler in herds { scheduler.stopPolling() }
        // The consent scan runs in its own task after the subscribe; give it its probe before the state goes back.
        if let counting = checker as? CountingChecker {
            _ = await Self.eventually(seconds: 2) { counting.count >= herds.count }
        }
        try outcome.get()
        #expect(settled, "a herd never finished once the re-registration was released")
    }

    /// T1, RED while stage 2 waited for the re-registration: a return whose `/subscribe` is held open must still
    /// start stage 2 (the poll, which runs the due full sync, the catch-up restart and queued actions).
    @Test("A return starts stage 2 while its push re-registration is still held open")
    func returnRunsStageTwoWhileReRegistrationHangs() async throws {
        try await withWorld(checker: CountingChecker()) { gate, service, herds in
            let record = Record()
            let scheduler = makeScheduler(record, service: service)
            herds.append(scheduler)
            let started = Date()
            scheduler.startForegroundPolling()
            let stageTwoStarted = await Self.eventually { record.count("poll") == 1 }
            // The before/after number for #1700: the return's time to stage 2 with `/subscribe` held open.
            print("fgReturn measurement: stage 2 started +\(Int(Date().timeIntervalSince(started) * 1000)) ms after the return, subscribe held")
            #expect(stageTwoStarted, "stage 2 waited for the push re-registration")
            #expect(await Self.eventually { await gate.entered == 1 }, "precondition: the subscribe reached the worker-token read")
            #expect(Self.subscribes() == 0, "precondition: the subscribe was still held when stage 2 started")
            #expect(record.count("push") == 1 && record.count("stage 1") == 1)
        }
    }

    /// T2: a second return while the first one's re-registration is held open starts no second re-registration and
    /// gets its stage 2 through the return-during-return path (promise 3: nothing skipped, bursts fold into one).
    @Test("A return during a held re-registration starts no second subscribe and runs its stage 2")
    func returnDuringAPendingReRegistrationStartsNoSecondSubscribe() async throws {
        try await withWorld(checker: CountingChecker()) { gate, service, herds in
            let record = Record()
            let scheduler = makeScheduler(record, service: service)
            herds.append(scheduler)
            scheduler.startForegroundPolling()
            #expect(await Self.eventually { await gate.entered == 1 && record.count("poll") == 1 },
                    "precondition: the first return's stage 2 ran and its subscribe is held")
            scheduler.startForegroundPolling()
            #expect(await Self.eventually { record.stageTwos == ["return during a running return"] },
                    "the second return got no stage 2")
            #expect(record.count("push") == 1 && record.count("stage 1") == 1, "the second return started a second herd")
            await gate.release()
            #expect(await Self.eventually { Self.subscribes() == 1 && !scheduler.herdInFlightForTesting })
            #expect(await gate.entered == 1, "the second return started a second re-registration")
        }
    }

    /// T3: the consent scan reaches a worker that knows this device only once `/subscribe` has landed (the
    /// installation-gated model: a probe before it fails, and the first scan hides failures). A return with a missing
    /// consent must surface it, so the scan must follow its own subscribe even though stage 2 no longer waits.
    @Test("A return's consent check follows its subscribe and surfaces a missing consent")
    func foregroundConsentCheckFollowsItsSubscribe() async throws {
        let checker = PushConsentScanTests.InstallationGatedChecker()
        let seen = Mutex<[String]?>(nil)
        let token = NotificationCenter.default.addObserver(forName: .pushConsentErrorsDetected, object: nil, queue: nil) { note in
            let emails = (note.userInfo?["emails"] as? [String]) ?? []
            seen.withLock { $0 = emails }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await withWorld(checker: checker) { gate, service, herds in
            checker.expectedDeviceId = await service.deviceId
            let record = Record()
            let scheduler = makeScheduler(record, service: service)
            herds.append(scheduler)
            scheduler.startForegroundPolling()
            #expect(await Self.eventually { await gate.entered == 1 && record.count("poll") == 1 },
                    "precondition: stage 2 ran while the subscribe is held")
            await gate.release()
            #expect(await Self.eventually { seen.withLock { $0 } != nil }, "the return never ran its consent scan")
            #expect(seen.withLock { $0 } == [Self.email], "the scan ran before the subscribe landed and hid the missing consent")
        }
    }

    /// Rule 11 fuzz: random bursts of returns at random gaps, against fresh schedulers. The gate holds `/subscribe`
    /// until its first release and then stays open, so the early iterations run against a held re-registration and
    /// the later ones race returns against herds ending. For every run: each return either starts a herd or gets the
    /// return-during-return stage 2; every herd reaches stage 2; there is exactly one re-registration per herd; and
    /// all of them land.
    @Test("Fuzz: bursts of returns around a held re-registration keep one re-registration per herd and a stage 2 for every return")
    func fuzzReturnsAroundAHeldReRegistration() async throws {
        let seed: UInt64 = 0x1700_0B5E
        var rng = SplitMix64(seed: seed)
        try await withWorld(checker: CountingChecker()) { gate, service, herds in
            for iteration in 0..<20 {
                let record = Record()
                let scheduler = makeScheduler(record, service: service)
                herds.append(scheduler)
                let returns = Int(rng.next() % 4) + 1
                let enteredBefore = await gate.entered
                for index in 0..<returns {
                    scheduler.startForegroundPolling()
                    if index == 0 {
                        let reached = await Self.eventually { record.count("poll") == 1 }
                        #expect(reached, "seed \(seed) iteration \(iteration): stage 2 waited for the re-registration")
                    }
                    try await Task.sleep(for: .milliseconds(Int(rng.next() % 15)))
                }
                let accounted = await Self.eventually { record.count("stage 1") + record.stageTwos.count == returns }
                #expect(accounted, "seed \(seed) iteration \(iteration): a return got neither a herd nor a stage 2")
                let herdsStarted = record.count("stage 1")
                let polled = await Self.eventually { record.count("poll") == herdsStarted }
                #expect(polled, "seed \(seed) iteration \(iteration): a herd skipped stage 2")
                let oneEach = await Self.eventually { await gate.entered - enteredBefore == herdsStarted }
                #expect(oneEach, "seed \(seed) iteration \(iteration): not one re-registration per herd")
                if iteration % 2 == 1 { await gate.release() }
            }
            await gate.release()
            let total = await gate.entered
            let landed = await Self.eventually(seconds: 10) {
                Self.subscribes() == total && herds.allSatisfy { !$0.herdInFlightForTesting }
            }
            #expect(landed, "seed \(seed): a held re-registration never landed")
        }
    }
}
