/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A re-read of the opened email never shows a different email stored under its
/// id (tabmail-ios #1507).
///
/// After a mailbox reset (a UIDVALIDITY change) a different email can be stored
/// under the id the open screen holds, with its own body. The screen reads the
/// opened email back in three places besides the per-row refresh (#1138): the
/// body poll's and `loadBody`'s re-reads after a body fetch, and pull to
/// refresh's header resolve. Each test puts the other email and its body under
/// the opened id at the point the re-read would meet it, then checks that the
/// screen shows the open as gone and never published the other email's header or
/// body. Recorders see every publication, so even a brief swap fails the test.
/// The control (`reset: false`) runs the same steps with the opened email still
/// there and shows it with its body.
///
/// `.serialized`, `.processGlobalState`: the view models install the shared
/// database and read process-wide state.
@Suite("A re-read of the opened email keeps it or shows it gone (#1507)", .serialized, .processGlobalState)
struct MessageDetailRereadIdentityTests {

    private typealias Recorder<Value: Equatable> = MessageDetailRefreshIdentityTests.Recorder<Value>

    private static let openedBody = "<p>opened body</p>"
    private static let otherBody = "<p>other body</p>"

    private func makePool() throws -> (pool: DatabasePool, dir: URL, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            acc.id = "acc1"
            try acc.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1").insert(db)
            try Folder(name: "Archive", path: "Archive", role: .archive, accountId: "acc1").insert(db)
        }
        return (pool, dir, previous)
    }

    private func cleanUp(_ pool: DatabasePool, _ dir: URL, _ previous: AppDatabase?) {
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
    }

    /// A unique opened email per test: the shared `AccountManager` overlay is keyed by id.
    private func openedEmail(folderPath: String = "INBOX", messageId: String? = nil) -> MessageHeader {
        let messageId = messageId ?? "opened-\(UUID().uuidString)"
        return StagedInboxRow(
            accountId: "acc1", folderPath: folderPath, messageId: messageId,
            rfc822MessageId: "<\(messageId)@example.com>", threadId: nil, inReplyTo: nil,
            references: [], subject: "Subject opened", senderName: "Sender",
            senderAddress: "sender@example.com", to: "me@example.com", snippet: "snip",
            date: Date(), isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: "opened summary"
        ).toMessageHeader()
    }

    private func insert(_ header: MessageHeader, into pool: DatabasePool) throws {
        try pool.writeWithoutTransaction { db in try header.insert(db) }
    }

    private func storeBody(_ html: String, under id: String, in pool: DatabasePool) async throws {
        try await pool.write { db in
            _ = try MessageBody.deleteOne(db, key: id)
            try MessageBody(contentKey: ContentKey(rawValue: id), htmlContent: html).insert(db)
        }
    }

    /// The reset: a different email, with its own Message-ID and body, is stored
    /// under `id`.
    private func storeOtherEmail(under id: String, rfc822MessageId: String?, epoch: Int?, in pool: DatabasePool) async throws {
        try await pool.write { db in
            try db.execute(
                sql: """
                    UPDATE messageHeader
                    SET rfc822MessageId = ?, subject = 'Subject other', summaryBlurb = 'other summary',
                        observedUidValidity = ?
                    WHERE id = ?
                    """,
                arguments: [rfc822MessageId, epoch, id])
        }
        try await storeBody(Self.otherBody, under: id, in: pool)
    }

    /// What a body fetch does: the other email's body after a reset, else the
    /// opened email's own. Records the ids it was asked for.
    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var ids: [String] { lock.withLock { asked } }
        func record(_ id: String) { lock.withLock { asked.append(id) } }
    }

    @MainActor
    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Checks the end state: after a reset the open is gone and the other email's
    /// header and body were never published; otherwise the opened email shows with
    /// `body`.
    @MainActor
    private func expectOutcome(
        reset: Bool, vm: MessageDetailViewModel, opened: MessageHeader,
        shown: Recorder<String?>, bodies: Recorder<String?>, body: String
    ) {
        #expect(shown.isComplete)
        #expect(bodies.isComplete)
        let shownIds = shown.values.map { $0 ?? "nil" }
        let shownBodies = bodies.values.map { $0 ?? "nil" }
        if reset {
            #expect(vm.messageNotFound, "the open shows as gone")
            #expect(vm.message == nil)
            #expect(vm.messageBody == nil)
            #expect(!shownIds.contains { $0.hasPrefix("<other-") }, "shown: \(shownIds)")
            #expect(!shownBodies.contains(Self.otherBody), "bodies shown: \(shownBodies)")
        } else {
            #expect(!vm.messageNotFound, "control: the opened email shows")
            #expect(vm.message?.rfc822MessageId == opened.rfc822MessageId)
            #expect(vm.messageBody?.htmlContent == body)
        }
    }

    // MARK: - loadBody's re-read after its fetch

    @MainActor
    @Test("loadBody's re-read after its body fetch never shows a different email stored under the opened id", arguments: [true, false])
    func loadBodyRereadAfterFetch(reset: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let otherId = "<other-\(UUID().uuidString)@example.com>"
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            if reset {
                try await storeOtherEmail(under: msg.id, rfc822MessageId: otherId, epoch: nil, in: pool)
            } else {
                try await storeBody(Self.openedBody, under: msg.id, in: pool)
            }
        })
        let shown = Recorder(vm, .message) { vm.message?.rfc822MessageId }
        let bodies = Recorder(vm, .messageBody) { vm.messageBody?.htmlContent }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        let shownBeforeFetch = shown.values.contains(opened.rfc822MessageId)
        let pollStarted = vm.hasStartedBodyPollForTesting
        #expect(fetched == [opened.id], "control: the open fetched its body once: \(fetched)")
        #expect(shownBeforeFetch, "control: the opened email was shown before the fetch")
        #expect(!pollStarted, "no poll starts to read the other email, and the control has its body")
        expectOutcome(reset: reset, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)
    }

    // MARK: - The body poll's re-read after its fetch

    @MainActor
    @Test("the body poll's re-read after its fetch never shows a different email stored under the opened id", arguments: [true, false])
    func bodyPollRereadAfterFetch(reset: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let otherId = "<other-\(UUID().uuidString)@example.com>"
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            if reset {
                try await storeOtherEmail(under: msg.id, rfc822MessageId: otherId, epoch: nil, in: pool)
            } else {
                try await storeBody(Self.openedBody, under: msg.id, in: pool)
            }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)
        let shown = Recorder(vm, .message) { vm.message?.rfc822MessageId }
        let bodies = Recorder(vm, .messageBody) { vm.messageBody?.htmlContent }

        vm.startBodyPoll()
        // The poll's first fetch comes after its first 2 s wait.
        try await waitUntil(seconds: 8) { vm.messageNotFound || vm.messageBody != nil }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        #expect(fetched.first == opened.id, "control: the poll fetched the opened email's body: \(fetched)")
        expectOutcome(reset: reset, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)
    }

    // MARK: - Pull to refresh's header resolve

    @MainActor
    @Test("pull to refresh never shows a different email stored under the opened id, and fetches nothing for it", arguments: [true, false])
    func refetchResolve(reset: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(Self.openedBody, under: opened.id, in: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
        })
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.message?.rfc822MessageId == opened.rfc822MessageId, "control: the open shows the opened email")
        #expect(vm.messageBody?.htmlContent == Self.openedBody, "control: with its stored body")

        let otherId = "<other-\(UUID().uuidString)@example.com>"
        if reset {
            try await storeOtherEmail(under: opened.id, rfc822MessageId: otherId, epoch: nil, in: pool)
        }
        let shown = Recorder(vm, .message) { vm.message?.rfc822MessageId }
        let bodies = Recorder(vm, .messageBody) { vm.messageBody?.htmlContent }

        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        let expectedFetches = reset ? [] : [opened.id]
        #expect(fetched == expectedFetches, "nothing is fetched for the other email: \(fetched)")
        expectOutcome(reset: reset, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)

        // Retry checks again and still shows it gone: the refusal kept the shown
        // email's witness, so the other email is refused there too.
        guard reset else { return }
        await vm.retryLoad()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        let fetchedAfterRetry = fetches.ids
        #expect(fetchedAfterRetry.isEmpty, "Retry fetches nothing for the other email: \(fetchedAfterRetry)")
        expectOutcome(reset: true, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)
    }

    /// Without a Message-ID, a proven different epoch under the same id is a
    /// reset and shows the open as gone; without that proof the witness gives no
    /// verdict and the re-read shows the stored row, as before. With a Message-ID,
    /// the Message-ID alone decides (`witnessRefreshCases`, shared with #1138).
    @MainActor
    @Test("pull to refresh: the shown email's witness decides, as for the per-row refresh", arguments: witnessRefreshCases)
    func refetchResolveWitness(_ testCase: WitnessRefreshCase) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        var opened = openedEmail()
        if !testCase.heldHasMessageId { opened.rfc822MessageId = nil }
        opened.observedUidValidity = testCase.heldEpoch
        try insert(opened, into: pool)
        try await storeBody(Self.openedBody, under: opened.id, in: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.message?.id == opened.id, "control: the open shows the opened email")

        let storedMessageId: String? = switch testCase.storedMessageId {
        case .same: opened.rfc822MessageId
        case .missing: nil
        }
        try await storeOtherEmail(under: opened.id, rfc822MessageId: storedMessageId, epoch: testCase.storedEpoch, in: pool)
        let shown = Recorder(vm, .message) { vm.message?.subject }

        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        #expect(shown.isComplete)
        if testCase.refreshLands {
            #expect(!vm.messageNotFound)
            #expect(vm.message?.subject == "Subject other")
        } else {
            let shownSubjects = shown.values.map { $0 ?? "nil" }
            #expect(vm.messageNotFound, "the open shows as gone")
            #expect(vm.message == nil)
            #expect(!shownSubjects.contains("Subject other"), "shown: \(shownSubjects)")
            // An epoch witness (no Message-ID) is kept for Retry as well.
            guard !testCase.heldHasMessageId else { return }
            await vm.retryLoad()
            try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
            let shownAfterRetry = shown.values.map { $0 ?? "nil" }
            #expect(shown.isComplete)
            #expect(vm.messageNotFound, "Retry checks again and still shows it gone")
            #expect(vm.message == nil)
            #expect(!shownAfterRetry.contains("Subject other"), "shown: \(shownAfterRetry)")
        }
    }

    /// A refusal by a Message-ID witness, where the stored row has no Message-ID:
    /// the re-read refuses it (a Message-ID that went missing), but Retry admits it,
    /// as any witnessed open admits a row with no Message-ID (IOS-SEARCH-003). Its
    /// mark-read is still refused by the witness the refusal kept.
    @MainActor
    @Test("Retry after a refusal opens a stored row with no Message-ID but never marks it read")
    func retryNeverMarksAnUnprovenRowRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(Self.openedBody, under: opened.id, in: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.message?.rfc822MessageId == opened.rfc822MessageId, "control: the open shows the opened email")

        try await storeOtherEmail(under: opened.id, rfc822MessageId: nil, epoch: nil, in: pool)
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isRead = 0 WHERE id = ?", arguments: [opened.id])
        }
        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.messageNotFound, "the re-read refuses a row whose Message-ID went missing")

        await vm.retryLoad()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let intents = AccountManager.shared.pendingIntentCyclesForTesting().keys.filter { $0 == opened.id }
        let stored = try await pool.read { db in try MessageHeader.fetchOne(db, key: opened.id) }
        #expect(!vm.messageNotFound, "a row with no Message-ID opens on Retry (IOS-SEARCH-003)")
        #expect(vm.message?.subject == "Subject other")
        #expect(vm.message?.isRead == false, "its mark-read is refused")
        #expect(intents.isEmpty, "no read is registered for it: \(intents)")
        #expect(stored?.isRead == false)
    }

    /// A witnessed open (here from search, carrying the result's Message-ID) whose
    /// stored row has no Message-ID and no epoch opens, and the shown email then
    /// has no witness. Only the open's own witness refuses a different email stored
    /// under the id later.
    @MainActor
    @Test("pull to refresh: the open's own witness refuses a different email when the shown email has none")
    func refetchRefusedByTheOpensWitness() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let proven = openedEmail()
        var opened = proven
        opened.rfc822MessageId = nil
        opened.observedUidValidity = nil
        try insert(opened, into: pool)
        try await storeBody(Self.openedBody, under: opened.id, in: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in fetches.record(msg.id) },
            expectedRfc822MessageId: proven.rfc822MessageId)
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.message?.id == opened.id, "control: a row with no Message-ID of its own opens")

        let otherId = "<other-\(UUID().uuidString)@example.com>"
        try await storeOtherEmail(under: opened.id, rfc822MessageId: otherId, epoch: nil, in: pool)
        let shown = Recorder(vm, .message) { vm.message?.rfc822MessageId }
        let bodies = Recorder(vm, .messageBody) { vm.messageBody?.htmlContent }

        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        #expect(fetched.isEmpty, "nothing is fetched for the other email: \(fetched)")
        expectOutcome(reset: true, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)
    }

    /// When the opened row is gone, pull to refresh looks the provider id up in the
    /// account's other folders (`resolveMessageAsync`). Where the provider id is
    /// unique in the account (Gmail, Outlook: no epoch), that is the same email
    /// moved, and it shows. On IMAP the provider id is the UID, so a row found
    /// under it in another folder is a different email, and the open shows as gone.
    @MainActor
    @Test("pull to refresh follows a moved email found by its account-wide id, and refuses an IMAP UID collision in another folder",
          arguments: [CrossFolderMatch.moved, .collisionByMessageId, .collisionByEpoch])
    func refetchCrossFolderMatch(_ match: CrossFolderMatch) async throws {
        let collision = match != .moved
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let providerId = "\(collision ? "100" : "moved")-\(UUID().uuidString)"
        var opened = openedEmail(messageId: providerId)
        opened.observedUidValidity = collision ? 7 : nil
        if match == .collisionByEpoch { opened.rfc822MessageId = nil }
        try insert(opened, into: pool)
        try await storeBody(Self.openedBody, under: opened.id, in: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
        })
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        #expect(vm.message?.id == opened.id, "control: the open shows the opened email")

        var found = openedEmail(folderPath: "Archive", messageId: providerId)
        switch match {
        case .collisionByMessageId:
            found.rfc822MessageId = "<other-\(UUID().uuidString)@example.com>"
            found.subject = "Subject other"
            found.observedUidValidity = 7
        case .collisionByEpoch:
            found.rfc822MessageId = nil
            found.subject = "Subject other"
            found.observedUidValidity = 9
        case .moved:
            found.rfc822MessageId = opened.rfc822MessageId
        }
        let openedId = opened.id
        let foundRow = found
        try await pool.write { db in
            _ = try MessageHeader.deleteOne(db, key: openedId)
            try foundRow.insert(db)
        }
        let shown = Recorder(vm, .message) { vm.message?.rfc822MessageId }
        let shownSubjects = Recorder(vm, .message) { vm.message?.subject }
        let bodies = Recorder(vm, .messageBody) { vm.messageBody?.htmlContent }

        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        if collision {
            let subjects = shownSubjects.values.map { $0 ?? "nil" }
            #expect(fetched.isEmpty, "nothing is fetched for the other email: \(fetched)")
            #expect(shownSubjects.isComplete)
            #expect(!subjects.contains("Subject other"), "shown: \(subjects)")
            expectOutcome(reset: true, vm: vm, opened: opened, shown: shown, bodies: bodies, body: Self.openedBody)
        } else {
            #expect(!vm.messageNotFound, "a move is not a reset: the email shows")
            #expect(vm.message?.id == found.id)
            #expect(fetched == [found.id], "its body is fetched where it is now: \(fetched)")
        }
    }

    enum CrossFolderMatch: Sendable, CustomTestStringConvertible {
        case moved, collisionByMessageId, collisionByEpoch
        var testDescription: String {
            switch self {
            case .moved: "same email, account-wide id"
            case .collisionByMessageId: "UID collision, different Message-ID"
            case .collisionByEpoch: "UID collision, no Message-ID, different epoch"
            }
        }
    }
}
