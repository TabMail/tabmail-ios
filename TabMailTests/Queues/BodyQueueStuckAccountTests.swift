/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// #1174: nothing waits for an email whose account has no mail connection (a removed account, or one whose
/// password cannot be read), and such emails never hold back another account's.
@Suite("Body queues never wait for an account without a connection", .serialized, .processGlobalState)
struct BodyQueueStuckAccountTests {
    enum Kind: String, CaseIterable, Sendable { case inbox, older }

    /// One of the two body queues, a fresh one per test.
    private struct Subject: Sendable {
        let kind: Kind
        let inbox = ActiveBodyQueue()
        let older = BackfillBodyQueue()

        func enqueue(_ accountId: String, _ ids: [String]) async {
            switch kind {
            case .inbox:
                await inbox.enqueueBatch(ids.map {
                    MessageHeader(
                        messageId: $0, subject: "s", from: "A", fromAddress: "a@example.com", to: "b@example.com",
                        date: Date(), snippet: "", folderId: "\(accountId):INBOX", accountId: accountId,
                        folderPath: "INBOX", isInInbox: true)
                })
            case .older:
                await older.enqueue(ids.map {
                    BackfillBodyQueue.Item(headerId: "\(accountId):Archive:\($0)", accountId: accountId, folderPath: "Archive", messageId: $0, isInInbox: false)
                })
            }
        }
        func awaitDrain() async { if kind == .inbox { await inbox.awaitDrain() } else { await older.awaitDrain() } }
        func stop() async { await inbox.cancelAllInFlight(); await older.cancelAllInFlight() }
    }

    private static let deadline: Duration = .seconds(8)

    private func withOpenGate(_ body: () async throws -> Void) async throws {
        SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 1) }
        defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
        NetworkMonitor.setConnectedForTesting(true)
        try await DownloadGateHarness.withPath(DownloadGateHarness.unmeteredWiFi, wifiOnly: true) { try await body() }
    }

    /// Runs the wait, bounded; true when it ended by itself.
    private func waitEnds(_ subject: Subject) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await subject.awaitDrain(); return !Task.isCancelled }
            group.addTask { try? await Task.sleep(for: Self.deadline); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func fetched(_ provider: MockEmailProvider) async -> Bool {
        let end = ContinuousClock.now.advanced(by: Self.deadline)
        while ContinuousClock.now < end {
            if await provider.callLog.contains(where: { $0.hasPrefix("fetchMessage") }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test("The wait ends when only emails of an account without a connection are left", arguments: Kind.allCases)
    func waitEndsWithOnlyStuckEmails(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        try await withOpenGate {
            await subject.enqueue("stuck1174-\(kind)", ["1", "2"])
            #expect(await waitEnds(subject), "the wait never ends")
        }
        await subject.stop()
    }

    @Test("Another account's email behind more than a batch of stuck ones downloads with no further event", arguments: Kind.allCases)
    func stuckEmailsHoldNobodyBack(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let healthy = "healthy1174-\(kind)"
        try await withOpenGate {
            try await TestProviderRegistry.withRegisteredProvider(accountId: healthy, provider: provider) {
                await subject.enqueue("stuck1174-\(kind)", (1...(SyncConfig.backfillBodyDispatchBatch * 2)).map(String.init))
                await subject.enqueue(healthy, ["7"])
                #expect(await fetched(provider), "the healthy account's email waits behind the stuck ones")
            }
        }
        await subject.stop()
    }

    @Test("An email looked at before its account's connection exists downloads while the job waits", arguments: Kind.allCases)
    func emailLookedAtBeforeTheConnection(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let account = "starting1174-\(kind)"
        try await withOpenGate {
            await subject.enqueue(account, ["7"])
            // Longer than the queue's debounce: its dispatch finds no connection.
            try await Task.sleep(for: .milliseconds(600))
            try await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                // What every real connect does once the provider is live.
                var connected = Account(emailAddress: "a@example.com", displayName: "A", provider: .gmail)
                connected.id = account
                await AccountManager.shared.liveProviderConnected(connected)
                let wait = Task { await subject.awaitDrain() }
                #expect(await fetched(provider), "nothing looks at the email again once the account is connected")
                wait.cancel()
            }
        }
        await subject.stop()
    }

    @Test("Control: a connected account's email downloads", arguments: Kind.allCases)
    func connectedAccountDownloads(kind: Kind) async throws {
        let subject = Subject(kind: kind)
        let provider = MockEmailProvider()
        let account = "control1174-\(kind)"
        try await withOpenGate {
            try await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
                await subject.enqueue(account, ["7"])
                #expect(await fetched(provider))
            }
        }
        await subject.stop()
    }
}
