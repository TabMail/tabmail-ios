/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// Pins the user-visible contract for editable account fields:
///
/// - typing changes presentation immediately;
/// - persistence never blocks the MainActor behind the single GRDB writer;
/// - rapid edits reach disk in accepted order, so the last value wins; and
/// - only a failure of the latest value for that field is shown to the user.
@Suite("Account field persistence is ordered and non-blocking", .serialized, .processGlobalState)
@MainActor
struct AccountDetailFieldPersistenceTests {
    private struct Environment {
        let pool: DatabasePool
        let database: PrioritizedDatabase
        let directory: URL
        let accountId: String
        let previousDatabase: AppDatabase?
    }

    @MainActor
    private final class Heartbeat {
        private(set) var ticks = 0
        private var task: Task<Void, Never>?

        func start() {
            task = Task { @MainActor in
                while !Task.isCancelled {
                    ticks += 1
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }

        func stop() {
            task?.cancel()
            task = nil
        }
    }

    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiter in
                waiters.append(waiter)
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    private enum ProbeError: Error {
        case refused
    }

    private final class LifetimeProbe {}

    /// Represents one disposable AccountDetailView lifetime. The production
    /// persistence owner is intentionally injected rather than owned here.
    @MainActor
    private struct AccountDetailLifetime {
        let persistence: AccountFieldPersistenceStore

        func setDisplayName(_ value: String, environment: Environment) -> Task<Void, Never> {
            persistence.accept(
                accountId: environment.accountId,
                field: .displayName,
                value: .text(value),
                persist: {
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: .displayName,
                        value: .text(value),
                        database: environment.database
                    )
                }
            )
        }
    }

    private func makeEnvironment(accountId: String = "acc1", provider: AccountProvider = .gmail) throws -> Environment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("account-field-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(5)
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: configuration
        )
        try AppDatabase.runMigrations(on: pool)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previousDatabase = AppDatabase.shared.withLock { current -> AppDatabase? in
            let previous = current
            current = appDatabase
            return previous
        }

        var account = Account(
            emailAddress: "user@example.com",
            displayName: "Original",
            provider: provider
        )
        account.id = accountId
        try pool.write { db in try account.insert(db) }

        return Environment(
            pool: pool,
            database: PrioritizedDatabase(pool: pool),
            directory: directory,
            accountId: account.id,
            previousDatabase: previousDatabase
        )
    }

    private func finish(_ environment: Environment) {
        AppDatabase.shared.withLock { $0 = environment.previousDatabase }
        TestDatabaseTeardown.retire(pool: environment.pool, directory: environment.directory)
    }

    /// Holds the sole writer on a dedicated GCD thread. The continuation resumes
    /// only after GRDB has entered the write closure, so the account-field write
    /// must genuinely wait for that same serialized writer.
    private func holdWriter(_ pool: DatabasePool, for interval: TimeInterval) async {
        await withCheckedContinuation { (acquired: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                try? pool.write { _ in
                    acquired.resume()
                    Thread.sleep(forTimeInterval: interval)
                }
            }
        }
    }

    /// Deterministically holds the sole writer until the caller signals release.
    private func holdWriter(_ pool: DatabasePool, until release: DispatchSemaphore) async {
        await withCheckedContinuation { (acquired: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                try? pool.write { _ in
                    acquired.resume()
                    release.wait()
                }
            }
        }
    }

    private func eventually(
        attempts: Int = 1_000,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @Test("Rapid edits update immediately, suspend behind the writer, and persist last-write-wins")
    func rapidEditsStayResponsiveAndOrdered() async throws {
        let environment = try makeEnvironment()
        defer { finish(environment) }

        let heartbeat = Heartbeat()
        heartbeat.start()
        try await Task.sleep(for: .milliseconds(80))
        await holdWriter(environment.pool, for: 0.35)

        let persistence = AccountFieldPersistenceStore()
        var displayedName = "Original"
        var latestTask: Task<Void, Never>?
        let ticksBefore = heartbeat.ticks
        let start = CFAbsoluteTimeGetCurrent()

        for value in ["A", "Al", "Alice"] {
            displayedName = value
            latestTask = persistence.accept(
                accountId: environment.accountId,
                field: .displayName,
                value: .text(value),
                persist: {
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: .displayName,
                        value: .text(value),
                        database: environment.database
                    )
                }
            )
        }

        // No await has occurred since the three applies: the rendered state is
        // already the last keystroke even though the writer is still occupied.
        #expect(displayedName == "Alice")

        await latestTask?.value
        let wallMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        let ticksDuring = heartbeat.ticks - ticksBefore
        heartbeat.stop()

        let storedName = try await environment.pool.read { db in
            try Account.fetchOne(db, key: environment.accountId)?.displayName
        }
        print("[AccountFieldPersistence] wall=\(wallMs)ms ticks=\(ticksDuring) stored=\(storedName ?? "nil")")

        #expect(wallMs >= 250, "test did not create a real serialized-writer wait")
        #expect(
            ticksDuring >= 8,
            "main actor was starved during a \(wallMs)ms writer wait (\(ticksDuring) ticks)"
        )
        #expect(storedName == "Alice")
    }

    @Test("Ordered queue suppresses stale failures but reports the latest failed value")
    func latestFailureIsHonest() async {
        let persistence = AccountFieldPersistenceStore()
        let gate = Gate()
        let events = Mutex<[String]>([])
        var displayedName = "Original"

        displayedName = "A"
        _ = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("A"),
            persist: {
                events.withLock { $0.append("A:start") }
                await gate.wait()
                events.withLock { $0.append("A:failed") }
                throw ProbeError.refused
            }
        )
        displayedName = "Al"
        let second = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("Al"),
            persist: {
                events.withLock { $0.append("Al:start") }
                events.withLock { $0.append("Al:succeeded") }
            }
        )

        #expect(displayedName == "Al")
        await gate.open()
        await second.value

        #expect(events.withLock { $0 } == ["A:start", "A:failed", "Al:start", "Al:succeeded"])
        #expect(
            persistence.failures(accountId: "acc1").isEmpty,
            "the failed A value was already superseded by Al"
        )

        displayedName = "Alice"
        let latest = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("Alice"),
            persist: { throw ProbeError.refused }
        )
        #expect(displayedName == "Alice")
        await latest.value

        #expect(
            persistence.failures(accountId: "acc1").map(\.field) == [.displayName],
            "the latest failed value must produce the visible retry state"
        )
    }

    @Test("Two view lifetimes share one blocked-writer ordering owner")
    func navigationLifetimeDoesNotResetAcceptedOrder() async throws {
        let environment = try makeEnvironment()
        defer { finish(environment) }

        let persistence = AccountFieldPersistenceStore()
        let releaseWriter = DispatchSemaphore(value: 0)
        await holdWriter(environment.pool, until: releaseWriter)

        // First AccountDetailView lifetime accepts a value and disappears while
        // its write is still blocked. The NavigationStore-owned persistence
        // object survives that disposable view.
        let first: Task<Void, Never>
        do {
            let firstLifetime = AccountDetailLifetime(persistence: persistence)
            first = firstLifetime.setDisplayName("First", environment: environment)
        }

        // A newly-created view accepts the later value through the SAME owner.
        let second: Task<Void, Never>
        do {
            let secondLifetime = AccountDetailLifetime(persistence: persistence)
            second = secondLifetime.setDisplayName("Second", environment: environment)
        }

        releaseWriter.signal()
        await first.value
        await second.value

        let storedName = try await environment.pool.read { db in
            try Account.fetchOne(db, key: environment.accountId)?.displayName
        }
        #expect(storedName == "Second")
    }

    @Test("Navigation refresh preserves pending value and reconciles after commit")
    func refreshKeepsCausalOverlayUntilDiskObservation() async throws {
        let environment = try makeEnvironment()
        defer { finish(environment) }

        let navigationStore = NavigationStore()
        await navigationStore.refresh()
        #expect(navigationStore.accounts.first?.displayName == "Original")

        navigationStore.accounts[0].displayName = "Optimistic"
        let writeStarted = Gate()
        let releaseWrite = Gate()
        let write = navigationStore.accountFieldPersistence.accept(
            accountId: environment.accountId,
            field: .displayName,
            value: .text("Optimistic"),
            persist: {
                await writeStarted.open()
                await releaseWrite.wait()
                try await AccountFieldPersistenceStore.persist(
                    accountId: environment.accountId,
                    field: .displayName,
                    value: .text("Optimistic"),
                    database: environment.database
                )
            }
        )
        await writeStarted.wait()

        // The database still says Original. A real NavigationStore refresh must
        // not overwrite the accepted presentation while persistence is pending.
        await navigationStore.refresh()
        #expect(navigationStore.accounts.first?.displayName == "Optimistic")
        #expect(navigationStore.accountFieldPersistence.hasOutstandingValues)

        await releaseWrite.open()
        await write.value

        // Even after commit, a stale snapshot remains overlaid until a refresh
        // positively observes the committed value. This call observes it.
        await navigationStore.refresh()
        #expect(navigationStore.accounts.first?.displayName == "Optimistic")
        #expect(!navigationStore.accountFieldPersistence.hasOutstandingValues)

        // Once reconciled, later database truth is no longer pinned by an old edit.
        try await environment.pool.write { db in
            try db.execute(
                sql: "UPDATE account SET displayName = ? WHERE id = ?",
                arguments: ["Remote", environment.accountId]
            )
        }
        await navigationStore.refresh()
        #expect(navigationStore.accounts.first?.displayName == "Remote")
    }

    @Test("Failures remain per account and field, and each retry clears only on success")
    func fieldFailuresAreStableAndIndependentlyRetryable() async {
        let persistence = AccountFieldPersistenceStore()
        let nameAttempts = Mutex(0)
        let emailAttempts = Mutex(0)

        let name = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("Alice"),
            persist: {
                let attempt = nameAttempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw ProbeError.refused }
            }
        )
        let email = persistence.accept(
            accountId: "acc1",
            field: .emailAddress,
            value: .text("alice@example.com"),
            persist: {
                let attempt = emailAttempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw ProbeError.refused }
            }
        )
        await name.value
        await email.value

        #expect(persistence.failures(accountId: "acc1").map(\.field) == [.displayName, .emailAddress])

        guard let nameFailure = persistence.failures(accountId: "acc1").first(where: {
            $0.field == .displayName
        }), let nameRetry = persistence.retry(nameFailure.key) else {
            Issue.record("display-name failure was not retryable")
            return
        }
        #expect(
            persistence.failures(accountId: "acc1").first(where: { $0.field == .displayName })?.isRetrying == true
        )
        await nameRetry.value
        #expect(persistence.failures(accountId: "acc1").map(\.field) == [.emailAddress])

        guard let emailFailure = persistence.failures(accountId: "acc1").first,
              let emailRetry = persistence.retry(emailFailure.key) else {
            Issue.record("email failure was not retryable")
            return
        }
        await emailRetry.value
        #expect(persistence.failures(accountId: "acc1").isEmpty)
    }

    @Test("Editable field mapping persists display name, email, username, signature, and placement")
    func representativeCallersWriteTheirOwnedColumns() async throws {
        let environment = try makeEnvironment()
        defer { finish(environment) }

        guard let original = try await environment.pool.read({ db in
            try Account.fetchOne(db, key: environment.accountId)
        }) else {
            Issue.record("seed account disappeared")
            return
        }

        let persistence = AccountFieldPersistenceStore()
        let changes: [(AccountEditableField, AccountEditableValue)] = [
            (.displayName, .text("Alice")),
            (.emailAddress, .text("alice@example.com")),
            (.imapUsername, .text("imap-user")),
            (.signature, .text("Regards")),
            (.signatureBelowQuote, .boolean(true)),
        ]
        var latest: Task<Void, Never>?
        for (field, value) in changes {
            latest = persistence.accept(
                accountId: environment.accountId,
                field: field,
                value: value,
                persist: {
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: field,
                        value: value,
                        database: environment.database
                    )
                }
            )
        }
        await latest?.value

        // A stale refresh projects every accepted caller value, including the
        // optional text fields and the Boolean signature-placement field.
        guard let projected = persistence.applyingOverlay(to: [original]).first else {
            Issue.record("projected account disappeared")
            return
        }
        #expect(projected.displayName == "Alice")
        #expect(projected.emailAddress == "alice@example.com")
        #expect(projected.imapUsername == "imap-user")
        #expect(projected.signature == "Regards")
        #expect(projected.signatureBelowQuote)
        #expect(persistence.hasOutstandingValues)

        guard let stored = try await environment.pool.read({ db in
            try Account.fetchOne(db, key: environment.accountId)
        }) else {
            Issue.record("seed account disappeared")
            return
        }
        #expect(stored.displayName == "Alice")
        #expect(stored.emailAddress == "alice@example.com")
        #expect(stored.imapUsername == "imap-user")
        #expect(stored.signature == "Regards")
        #expect(stored.signatureBelowQuote)
        _ = persistence.applyingOverlay(to: [stored])
        #expect(!persistence.hasOutstandingValues)
        #expect(AccountEditableField.allCases.map(\.displayLabel) == [
            "Name", "Email", "Signature placement", "IMAP username", "Signature",
        ])
    }

    @Test("Discard purges failures and overlays, releases queued closures, and fences queued writes")
    func discardPurgesAllRetainedStateAndQueuedWork() async {
        let persistence = AccountFieldPersistenceStore()

        let failed = persistence.accept(
            accountId: "acc1",
            field: .emailAddress,
            value: .text("failed@example.com"),
            persist: { throw ProbeError.refused }
        )
        await failed.value
        #expect(persistence.failures(accountId: "acc1").map(\.field) == [.emailAddress])

        let started = Gate()
        let release = Gate()
        _ = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("running"),
            persist: {
                await started.open()
                await release.wait()
            }
        )
        await started.wait()

        let queuedInvocations = Mutex(0)
        var queuedProbe: LifetimeProbe? = LifetimeProbe()
        weak let weakQueuedProbe = queuedProbe
        let queued = persistence.accept(
            accountId: "acc1",
            field: .signature,
            value: .text("must not persist"),
            persist: { [queuedProbe] in
                withExtendedLifetime(queuedProbe) {
                    queuedInvocations.withLock { $0 += 1 }
                }
            }
        )
        queuedProbe = nil
        #expect(weakQueuedProbe != nil, "the queued entry must initially own its retry closure")

        let discard = Task { @MainActor in
            await persistence.discardAccount("acc1")
        }
        #expect(await eventually { !persistence.hasOutstandingValues })
        #expect(persistence.failures(accountId: "acc1").isEmpty)
        #expect(weakQueuedProbe == nil, "discard must release a queued persistence closure immediately")

        var fresh = Account(emailAddress: "fresh@example.com", displayName: "Fresh", provider: .gmail)
        fresh.id = "acc1"
        #expect(persistence.applyingOverlay(to: [fresh]).first?.displayName == "Fresh")

        await release.open()
        await discard.value
        await queued.value
        #expect(queuedInvocations.withLock { $0 } == 0)

        let postDiscardInvocations = Mutex(0)
        let rejected = persistence.accept(
            accountId: "acc1",
            field: .displayName,
            value: .text("resurrected"),
            persist: { postDiscardInvocations.withLock { $0 += 1 } }
        )
        await rejected.value
        #expect(postDiscardInvocations.withLock { $0 } == 0)
        #expect(!persistence.hasOutstandingValues)
    }

    @Test("One blocked account neither stalls nor loses another account's state")
    func accountQueuesAndDiscardAreIsolated() async {
        let persistence = AccountFieldPersistenceStore()
        let accountAStarted = Gate()
        let releaseAccountA = Gate()
        _ = persistence.accept(
            accountId: "account-a",
            field: .displayName,
            value: .text("A"),
            persist: {
                await accountAStarted.open()
                await releaseAccountA.wait()
            }
        )
        await accountAStarted.wait()

        let accountBStarted = Mutex(false)
        let accountB = persistence.accept(
            accountId: "account-b",
            field: .displayName,
            value: .text("B"),
            persist: {
                accountBStarted.withLock { $0 = true }
                throw ProbeError.refused
            }
        )
        #expect(
            await eventually { accountBStarted.withLock { $0 } },
            "account B must not queue behind account A's blocked write"
        )
        await accountB.value

        let discardA = Task { @MainActor in
            await persistence.discardAccount("account-a")
        }
        #expect(await eventually { persistence.failures(accountId: "account-a").isEmpty })
        #expect(persistence.failures(accountId: "account-b").map(\.field) == [.displayName])

        await releaseAccountA.open()
        await discardA.value
        #expect(persistence.failures(accountId: "account-b").map(\.field) == [.displayName])
    }

    @Test("Demo id recreation waits admitted work, fences queued work, and accepts only the new lifetime")
    func fixedDemoIdRecreationCannotInheritOldEdits() async throws {
        let environment = try makeEnvironment(accountId: DemoSeed.demoAccountId)
        defer { finish(environment) }

        let persistence = AccountFieldPersistenceStore()
        let releaseWriter = DispatchSemaphore(value: 0)
        await holdWriter(environment.pool, until: releaseWriter)
        let admittedToWriterQueue = Mutex(false)
        await DatabaseWriteQueue.shared.setTestObserverForTesting { _, label in
            if label == "account.settings.displayName" {
                admittedToWriterQueue.withLock { $0 = true }
            }
        }
        do {
            let admitted = persistence.accept(
                accountId: environment.accountId,
                field: .displayName,
                value: .text("admitted-old-lifetime"),
                persist: {
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: .displayName,
                        value: .text("admitted-old-lifetime"),
                        database: environment.database
                    )
                }
            )
            #expect(
                await eventually { admittedToWriterQueue.withLock { $0 } },
                "the first old-lifetime write never acquired the shared writer slot"
            )
            let queuedInvocations = Mutex(0)
            let queued = persistence.accept(
                accountId: environment.accountId,
                field: .displayName,
                value: .text("queued-old-lifetime"),
                persist: {
                    queuedInvocations.withLock { $0 += 1 }
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: .displayName,
                        value: .text("queued-old-lifetime"),
                        database: environment.database
                    )
                }
            )

            let discard = Task { @MainActor in
                await persistence.discardAccount(environment.accountId)
            }
            #expect(await eventually { !persistence.hasOutstandingValues })
            releaseWriter.signal()
            await admitted.value
            await discard.value
            await queued.value

            let valueBeforeRemoval = try await environment.pool.read { db in
                try Account.fetchOne(db, key: environment.accountId)?.displayName
            }
            #expect(valueBeforeRemoval == "admitted-old-lifetime")
            #expect(queuedInvocations.withLock { $0 } == 0)

            try await environment.pool.write { db in
                _ = try Account.deleteOne(db, key: environment.accountId)
                var replacement = Account(
                    emailAddress: "demo@example.com",
                    displayName: "replacement",
                    provider: .imap
                )
                replacement.id = environment.accountId
                try replacement.insert(db)
            }
            persistence.reactivateAccount(environment.accountId)

            let replacementWrite = persistence.accept(
                accountId: environment.accountId,
                field: .displayName,
                value: .text("new-lifetime"),
                persist: {
                    try await AccountFieldPersistenceStore.persist(
                        accountId: environment.accountId,
                        field: .displayName,
                        value: .text("new-lifetime"),
                        database: environment.database
                    )
                }
            )
            await replacementWrite.value
            let replacementValue = try await environment.pool.read { db in
                try Account.fetchOne(db, key: environment.accountId)?.displayName
            }
            #expect(replacementValue == "new-lifetime")
            #expect(persistence.failures(accountId: environment.accountId).isEmpty)
        } catch {
            releaseWriter.signal()
            await DatabaseWriteQueue.shared.setTestObserverForTesting(nil)
            throw error
        }
        await DatabaseWriteQueue.shared.setTestObserverForTesting(nil)
    }

    @Test("A zero-row UPDATE tombstones the missing account instead of reporting success or retry")
    func missingAccountUpdateIsAuthoritativeRemoval() async throws {
        let environment = try makeEnvironment()
        defer { finish(environment) }
        try await environment.pool.write { db in
            _ = try Account.deleteOne(db, key: environment.accountId)
        }

        let persistence = AccountFieldPersistenceStore()
        let write = persistence.accept(
            accountId: environment.accountId,
            field: .displayName,
            value: .text("gone"),
            persist: {
                try await AccountFieldPersistenceStore.persist(
                    accountId: environment.accountId,
                    field: .displayName,
                    value: .text("gone"),
                    database: environment.database
                )
            }
        )
        await write.value

        #expect(!persistence.hasOutstandingValues)
        #expect(persistence.failures(accountId: environment.accountId).isEmpty)
        let laterInvocations = Mutex(0)
        await persistence.accept(
            accountId: environment.accountId,
            field: .signature,
            value: .text("must not run"),
            persist: { laterInvocations.withLock { $0 += 1 } }
        ).value
        #expect(laterInvocations.withLock { $0 } == 0)
    }

    @Test("The address of a Google or Outlook account can't be edited, its name can", arguments: [AccountProvider.gmail, .outlook])
    func providersAddressIsNotAField(provider: AccountProvider) async throws {
        let environment = try makeEnvironment(provider: provider)
        defer { finish(environment) }
        let row = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId) }
        let account = try #require(row, "control: the account is stored")
        let store = NavigationStore(accountFieldPersistence: AccountFieldPersistenceStore())
        store.accounts = [account]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { AccountDetailView(account: account) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func fields(in view: UIView) -> [String] {
            ((view as? UITextField)?.text).map { [$0] } ?? view.subviews.flatMap { fields(in: $0) }
        }
        for _ in 0..<50 where !fields(in: window).contains("Original") { try await Task.sleep(for: .milliseconds(100)) }
        let shown = fields(in: window)
        #expect(shown.contains("Original"), "control: the row above it is on the screen as a field")
        #expect(!shown.contains(account.emailAddress))
        // Corrected at a connect while the page is open (`AccountManager.storeOwnAddress`).
        try await HostedAccessibility.withAutomation {
            @MainActor func reads(_ address: String) -> Bool {
                HostedAccessibility.elements(under: window).contains {
                    ($0.accessibilityLabel ?? "").contains(address) || ($0.accessibilityValue ?? "").contains(address)
                }
            }
            for _ in 0..<50 where !reads(account.emailAddress) { try await Task.sleep(for: .milliseconds(100)) }
            #expect(reads(account.emailAddress), "the address is on the screen as text")
            try await environment.pool.write { db in
                try db.execute(sql: "UPDATE account SET emailAddress = 'own@example.com' WHERE id = ?", arguments: [environment.accountId])
            }
            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            for _ in 0..<50 where !reads("own@example.com") { try await Task.sleep(for: .milliseconds(100)) }
            #expect(reads("own@example.com"), "the open page shows the corrected address")
        }
        // Leaving the page stores a mail server account's address (`addressIsStoredWhenEditingEnds`), not this one.
        window.rootViewController = UIViewController()
        try await Task.sleep(for: .seconds(1))
        let kept = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId)?.emailAddress }
        #expect(kept == "own@example.com", "leaving the page does not put the old address back")
    }

    static func type(_ text: String, into field: UITextField, focused: Bool = true) async throws {
        if focused { field.becomeFirstResponder() }
        // The page learns of the focus on its next update.
        try await Task.sleep(for: .milliseconds(300))
        field.text = text
        field.sendActions(for: .editingChanged)
        try await Task.sleep(for: .milliseconds(300))
    }

    @Observable @MainActor
    final class AppPhase { var value = ScenePhase.active }

    /// The account page with the scene phase the test gives it.
    private struct PhasedPage: View {
        let account: Account
        let phase: AppPhase
        var body: some View {
            NavigationStack { AccountDetailView(account: account) }.environment(\.scenePhase, phase.value)
        }
    }

    /// Every email sent carries the stored address, so a half-typed one must never be stored (#2281).
    @Test("An address is stored once editing ends, not while it is typed or when the app is left meanwhile, and an empty one is not stored")
    func addressIsStoredWhenEditingEnds() async throws {
        let environment = try makeEnvironment(provider: .imap)
        defer { finish(environment) }
        let row = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId) }
        let account = try #require(row, "control: the account is stored")
        let store = NavigationStore(accountFieldPersistence: AccountFieldPersistenceStore())
        store.accounts = [account]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        let phase = AppPhase()
        window.rootViewController = UIHostingController(
            rootView: PhasedPage(account: account, phase: phase).environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func field(reading text: String, in view: UIView) -> UITextField? {
            if let field = view as? UITextField, field.text == text { return field }
            return view.subviews.lazy.compactMap { field(reading: text, in: $0) }.first
        }
        func stored() async throws -> String? {
            try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId)?.emailAddress }
        }
        for _ in 0..<50 where field(reading: account.emailAddress, in: window) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let email = try #require(field(reading: account.emailAddress, in: window), "control: the address is a field")

        try await Self.type("half", into: email)
        #expect(email.isFirstResponder, "control: still typing")
        #expect(try await stored() == account.emailAddress)
        #expect(store.accounts.map(\.emailAddress) == [account.emailAddress])
        for next in [ScenePhase.inactive, .background, .inactive, .active] {
            phase.value = next
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(try await stored() == account.emailAddress, "the app was left in the middle of typing")
        #expect(email.text == "half", "the field keeps its text")
        try await Self.type("whole@example.com", into: email)
        #expect(try await stored() == account.emailAddress)

        window.endEditing(true)
        for _ in 0..<50 where try await stored() != "whole@example.com" { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try await stored() == "whole@example.com")

        try await Self.type(" ", into: email)
        window.endEditing(true)
        for _ in 0..<50 where email.text != "whole@example.com" { try await Task.sleep(for: .milliseconds(100)) }
        #expect(email.text == "whole@example.com", "the field shows the address the account has")
        #expect(try await stored() == "whole@example.com")

        // Leaving the page, in the middle of typing or with a change that came after the field lost the focus
        // (a keyboard that finishes its word).
        for (address, focused) in [("left@example.com", true), ("late@example.com", false)] {
            let current = try #require(store.accounts.first)
            window.rootViewController = UIHostingController(
                rootView: PhasedPage(account: current, phase: phase).environment(store))
            for _ in 0..<50 where field(reading: current.emailAddress, in: window) == nil { try await Task.sleep(for: .milliseconds(100)) }
            let open = try #require(field(reading: current.emailAddress, in: window), "control: the page is open again")
            try await Self.type(address, into: open, focused: focused)
            #expect(open.isFirstResponder == focused, "control")
            #expect(try await stored() == current.emailAddress, "control: nothing is stored yet")
            window.rootViewController = UIViewController()
            for _ in 0..<50 where try await stored() != address { try await Task.sleep(for: .milliseconds(100)) }
            #expect(try await stored() == address)
        }
    }

    @Test("An address being typed for a mail server account stays when the page reads the account again before it is stored")
    func typedAddressSurvivesAReload() async throws {
        let environment = try makeEnvironment(provider: .imap)
        defer { finish(environment) }
        let row = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId) }
        let account = try #require(row, "control: the account is stored")
        let store = NavigationStore(accountFieldPersistence: AccountFieldPersistenceStore())
        store.accounts = [account]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { AccountDetailView(account: account) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func field(reading text: String, in view: UIView) -> UITextField? {
            if let field = view as? UITextField, field.text == text { return field }
            return view.subviews.lazy.compactMap { field(reading: text, in: $0) }.first
        }
        for _ in 0..<50 where field(reading: account.emailAddress, in: window) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let email = try #require(field(reading: account.emailAddress, in: window), "control: the address is a field")

        // The write waits, so the database still has the old address when the page reads it.
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await holdWriter(environment.pool, until: release)
        try await Self.type("typed@example.com", into: email)
        window.endEditing(true)
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        // Longer than the page waits before it reads again.
        try await Task.sleep(for: .seconds(2))
        let stored = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId)?.emailAddress }
        #expect(stored == account.emailAddress, "control: the typed address is not stored yet")
        #expect(field(reading: "typed@example.com", in: window) != nil, "the field keeps what was typed")
        func title(in view: UIView) -> String? {
            (view as? UINavigationBar)?.topItem?.title ?? view.subviews.lazy.compactMap { title(in: $0) }.first
        }
        #expect(title(in: window) == "typed@example.com", "the page's title too")
        #expect(store.accounts.map(\.emailAddress) == ["typed@example.com"])
    }

    @Test("An address pasted with spaces and a line break around it is stored without them, and nothing stays unsaved (#1245)")
    func pastedAddressIsTrimmed() async throws {
        let environment = try makeEnvironment(provider: .imap)
        defer { finish(environment) }
        let row = try await environment.pool.read { db in try Account.fetchOne(db, key: environment.accountId) }
        let account = try #require(row, "control: the account is stored")
        let persistence = AccountFieldPersistenceStore()
        let store = NavigationStore(accountFieldPersistence: persistence)
        store.accounts = [account]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { AccountDetailView(account: account) }.environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func field(in view: UIView) -> UITextField? {
            if let text = view as? UITextField, text.text == account.emailAddress { return text }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        for _ in 0..<50 where field(in: window) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let email = try #require(field(in: window), "control: the screen shows the account's address in a field")

        try await Self.type(" new@example.com \n", into: email)
        window.endEditing(true)
        var stored = account.emailAddress
        for _ in 0..<50 where stored == account.emailAddress {
            try await Task.sleep(for: .milliseconds(100))
            stored = try await environment.pool.read { db in
                try Account.fetchOne(db, key: environment.accountId)?.emailAddress ?? ""
            }
        }
        #expect(stored == "new@example.com")
        #expect(store.accounts.map(\.emailAddress) == ["new@example.com"], "every screen has the same address")
        // A refresh finds the stored value, so the edit is no longer held over it. The store learns of
        // the commit a moment after the row is readable, so this waits for it.
        let fresh = try await environment.pool.read { db in try Account.fetchAll(db) }
        for _ in 0..<50 where persistence.hasOutstandingValues {
            _ = persistence.applyingOverlay(to: fresh)
            if persistence.hasOutstandingValues { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(!persistence.hasOutstandingValues)
    }
}
