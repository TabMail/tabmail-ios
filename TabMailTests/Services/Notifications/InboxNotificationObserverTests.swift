/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
@testable import TabMail

@Suite(.serialized)
struct InboxNotificationObserverTests {

    // MARK: - Helpers

    /// Thread-safe recorder for clear(accountId:messageId:) calls.
    private final class ClearRecorder: @unchecked Sendable {
        private let lock = Mutex<[(String, String)]>([])
        var calls: [(String, String)] { lock.withLock { $0 } }
        func record(_ acct: String, _ mid: String) { lock.withLock { $0.append((acct, mid)) } }
        private let batchSizes = Mutex<[Int]>([])
        /// The size of each batch `clear` was called with, one entry per call.
        var batches: [Int] { batchSizes.withLock { $0 } }
        func recordBatch(_ emails: [NotifiedEmail]) {
            batchSizes.withLock { $0.append(emails.count) }
            for email in emails { record(email.accountId, email.messageId) }
        }
    }

    /// Every statement a pool runs, from GRDB's statement trace.
    private final class StatementTape: Sendable {
        private let statements = Mutex<[String]>([])
        func record(_ sql: String) { statements.withLock { $0.append(sql) } }
        var all: [String] { statements.withLock { $0 } }
    }

    /// Make a migrated in-memory queue with the observer registered (its map
    /// starts empty, as in production) against a default account/inbox folder.
    /// Returns the observer too — caller MUST bind it (e.g. `let (q, rec, _obs) = …`).
    /// GRDB holds observers weakly at `.observerLifetime`; if the observer's only
    /// strong ref goes out of scope, events stop firing silently.
    private static func makeWired() throws -> (DatabaseQueue, ClearRecorder, InboxNotificationObserver) {
        let queue = try TestDatabase.make()
        try TestDatabase.insertAccount(queue, id: "acc1")
        try TestDatabase.insertFolder(queue, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        let rec = ClearRecorder()
        let observer = InboxNotificationObserver(clear: { rec.recordBatch($0) })
        queue.add(transactionObserver: observer)
        return (queue, rec, observer)
    }

    // MARK: - Steady state

    @Test func updateFlippingIsInInboxFalse_firesClear() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertFolder(q, name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        try TestDatabase.insertMessageHeader(q, messageId: "1", folderId: "acc1:INBOX",
                                             accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        try await q.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0, folderId = 'acc1:Archive', folderPath = 'Archive' WHERE messageId = '1'")
        }
        #expect(rec.calls.count == 1)
        guard rec.calls.count == 1 else { return }
        #expect(rec.calls[0].0 == "acc1")
        #expect(rec.calls[0].1 == "1")
    }

    @Test func deleteOfInboxRow_firesClear() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        try await q.write { db in try db.execute(sql: "DELETE FROM messageHeader WHERE messageId = '1'") }
        #expect(rec.calls.count == 1)
    }

    @Test func deleteOfNonInboxRow_doesNotFire() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertFolder(q, name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        try TestDatabase.insertMessageHeader(q, messageId: "9", folderId: "acc1:Archive",
                                             folderPath: "Archive", isInInbox: false)
        try await q.write { db in try db.execute(sql: "DELETE FROM messageHeader WHERE messageId = '9'") }
        #expect(rec.calls.isEmpty)
    }

    @Test func updateOnInboxRowKeepingIsInInboxTrue_doesNotFire() async throws {
        // Mimics markRead / markFlagged — touches the row but doesn't change isInInbox.
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isRead = 1 WHERE messageId = '1'") }
        #expect(rec.calls.isEmpty)
    }

    @Test func insertWithIsInInboxTrue_doesNotFire() async throws {
        // New inbox arrival shouldn't fire — observer only fires on EXIT.
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "42", isInInbox: true)
        #expect(rec.calls.isEmpty)
    }

    @Test func batchUpdate_acrossManyRows_clearsEveryRowThatLeftInboxInOneCall() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertFolder(q, name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        for i in 0..<5 {
            try TestDatabase.insertMessageHeader(q, messageId: "\(i)", isInInbox: true)
        }
        try TestDatabase.insertMessageHeader(q, messageId: "99", folderId: "acc1:Archive",
                                             folderPath: "Archive", isInInbox: false)
        try await q.write { db in
            // optimisticMoveToFolder-style mass update.
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0, folderId = 'acc1:Archive', folderPath = 'Archive' WHERE folderPath = 'INBOX'")
        }
        let mids = Set(rec.calls.map { $0.1 })
        #expect(mids == Set(["0", "1", "2", "3", "4"]))
        #expect(rec.batches == [5], "one clear call per commit, naming all five emails")
    }

    @Test func rollback_doesNotFireAndDoesNotMutateMap() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        struct Boom: Error {}
        do {
            try await q.write { db in
                try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '1'")
                throw Boom()
            }
        } catch {}
        #expect(rec.calls.isEmpty)
        // Subsequent real exit still fires — map intact across rollback.
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '1'") }
        #expect(rec.calls.count == 1)
    }

    @Test func multiAccount_isolation() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertAccount(q, id: "acctB", email: "b@example.com")
        try TestDatabase.insertFolder(q, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acctB")
        try TestDatabase.insertMessageHeader(q, messageId: "1", folderId: "acc1:INBOX", accountId: "acc1", isInInbox: true)
        try TestDatabase.insertMessageHeader(q, messageId: "1", folderId: "acctB:INBOX", accountId: "acctB", isInInbox: true)
        try await q.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE accountId = 'acc1'")
        }
        #expect(rec.calls.count == 1)
        guard rec.calls.count == 1 else { return }
        #expect(rec.calls[0].0 == "acc1")
    }

    // MARK: - Launch: the map starts empty

    /// An email that arrives after launch and then leaves the inbox has its banner
    /// cleared: the observer learns it from the insert.
    @Test func arrivesAfterRegistrationThenLeaves_firesClear() async throws {
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "7", isInInbox: true)
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '7'") }
        #expect(rec.calls.count == 1)
        guard rec.calls.count == 1 else { return }
        #expect(rec.calls[0].0 == "acc1")
        #expect(rec.calls[0].1 == "7")
    }

    /// Registering reads nothing, so an inbox row written before registration and
    /// never touched since is not tracked; its banner, if any, was removed when the
    /// user opened the app (`EmailBannerOpenClear`).
    @Test func inInboxBeforeRegistrationAndUntouched_isNotTracked() async throws {
        let q = try TestDatabase.make()
        try TestDatabase.insertAccount(q, id: "acc1")
        try TestDatabase.insertFolder(q, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        let rec = ClearRecorder()
        let observer = InboxNotificationObserver(clear: { for email in $0 { rec.record(email.accountId, email.messageId) } })
        q.add(transactionObserver: observer)
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '1'") }
        #expect(rec.calls.isEmpty)
        withExtendedLifetime(observer) {}
    }

    /// An inbox row written before registration is tracked from its first write
    /// after it (here a read mark), so its later exit clears its banner.
    @Test func inInboxBeforeRegistrationThenTouched_isTracked() async throws {
        let q = try TestDatabase.make()
        try TestDatabase.insertAccount(q, id: "acc1")
        try TestDatabase.insertFolder(q, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        let rec = ClearRecorder()
        let observer = InboxNotificationObserver(clear: { for email in $0 { rec.record(email.accountId, email.messageId) } })
        q.add(transactionObserver: observer)
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isRead = 1 WHERE messageId = '1'") }
        #expect(rec.calls.isEmpty)
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '1'") }
        #expect(rec.calls.count == 1)
        withExtendedLifetime(observer) {}
    }

    @Test func emptyDatabase_registrationAndDelete_doNotFire() async throws {
        let q = try TestDatabase.make()
        try TestDatabase.insertAccount(q, id: "acc1")
        try TestDatabase.insertFolder(q, name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        let rec = ClearRecorder()
        let observer = InboxNotificationObserver(clear: { for email in $0 { rec.record(email.accountId, email.messageId) } })
        q.add(transactionObserver: observer)
        try TestDatabase.insertMessageHeader(q, messageId: "1", folderId: "acc1:Archive",
                                             folderPath: "Archive", isInInbox: false)
        try await q.write { db in try db.execute(sql: "DELETE FROM messageHeader WHERE messageId = '1'") }
        #expect(rec.calls.isEmpty)
        withExtendedLifetime(observer) {}
    }

    /// Opening the database (the launch path that registers the production observer)
    /// reads no inbox rows: the whole-inbox read that used to run inside the launch
    /// write is gone. The database is migrated by a first open, then opened again
    /// with every statement traced, as a relaunch does.
    @MainActor
    @Test func openingTheDatabase_readsNoInboxRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("tabmail.sqlite").path
        var plain = Configuration()
        plain.foreignKeysEnabled = true
        let first = try DatabasePool(path: path, configuration: plain)
        let tape = StatementTape()
        var traced = Configuration()
        traced.foreignKeysEnabled = true
        traced.prepareDatabase { db in
            db.trace(options: .statement) { event in tape.record(event.expandedDescription) }
        }
        var second: DatabasePool?
        defer { TestDatabaseTeardown.retire(pools: [first] + (second.map { [$0] } ?? []), directory: dir) }

        let firstDB = try AppDatabase(dbPool: first)
        withExtendedLifetime(firstDB) {}

        let relaunch = try DatabasePool(path: path, configuration: traced)
        second = relaunch
        let reopened = try AppDatabase(dbPool: relaunch)
        let statements = tape.all
        // A read of messageHeader rows by inbox membership (DDL and triggers that
        // merely name the column are not reads). Quotes, backticks and brackets are
        // dropped and case ignored, so a read written through the query interface
        // (`FROM "messageHeader"`) is caught as well as one written by hand.
        let inboxReads = statements.filter { sql in
            let flat = sql.filter { !"\"`[]".contains($0) }.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return !flat.hasPrefix("create ")
                && flat.contains("select") && flat.contains("from messageheader") && flat.contains("isininbox")
        }
        #expect(!statements.isEmpty, "the trace saw no statement, so the check below would pass vacuously")
        #expect(inboxReads.isEmpty, "opening the database read inbox rows: \(inboxReads)")
        withExtendedLifetime(reopened) {}
    }

    @Test func updateChangingMessageIdOnInboxRow_clearsWithOriginalId() async throws {
        // Defensive — id swaps shouldn't happen in practice. When they do, the
        // observer clears using the messageId RECORDED IN THE MAP (i.e. the
        // value at the time the row entered inbox), not the post-commit value.
        // This matches notification-posting semantics: the notification id was
        // built from the original messageId, so that's the one we must clear.
        let (q, rec, _observer) = try Self.makeWired()
        _ = _observer  // observer's lifetime is load-bearing — notifications stop if it deinits
        try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true)
        try await q.write { db in
            try db.execute(sql: "UPDATE messageHeader SET messageId = '1-renamed' WHERE messageId = '1'")
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE messageId = '1-renamed'")
        }
        #expect(rec.calls.count == 1)
        guard rec.calls.count == 1 else { return }
        #expect(rec.calls[0].1 == "1")
    }
    // MARK: - HTML-cache pair writes (#1433)

    /// Records the `messageHeader` events GRDB delivers to an observer whose
    /// `observes(eventsOfKind:)` is `filter`, so a test sees which writes reach it.
    private final class EventSpy: TransactionObserver, @unchecked Sendable {
        private let filter: @Sendable (DatabaseEventKind) -> Bool
        private let events = Mutex<[Int64]>([])
        init(filter: @escaping @Sendable (DatabaseEventKind) -> Bool) { self.filter = filter }
        var delivered: [Int64] { events.withLock { $0 } }
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { filter(eventKind) }
        func databaseDidChange(with event: DatabaseEvent) {
            guard event.tableName == MessageHeader.databaseTableName else { return }
            let rowID = event.rowID
            events.withLock { $0.append(rowID) }
        }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) {}
    }

    /// The HTML-cache pair writes only `messageHeader.htmlCachedAt`: v116's triggers
    /// on every body save and delete, and the deferred fill. None of them changes
    /// inbox membership, so the observer skips them and those headers never reach
    /// its post-commit read. A spy with the observer's own filter sees none of
    /// their events, while a spy taking every `messageHeader` event sees them (so
    /// the writes do reach observers), and a statement that also writes another
    /// column is still delivered and clears its notification.
    @Test func htmlCachePairWrites_areSkipped() async throws {
        let (q, rec, observer) = try Self.makeWired()
        try TestDatabase.insertFolder(q, name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        let inboxId = try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true).id
        let archivedId = try TestDatabase.insertMessageHeader(q, messageId: "2", folderId: "acc1:Archive",
                                                              folderPath: "Archive", isInInbox: false).id
        let skipping = EventSpy(filter: { observer.observes(eventsOfKind: $0) })
        let everything = EventSpy(filter: { $0.tableName == MessageHeader.databaseTableName })
        try await q.write { db in
            db.add(transactionObserver: skipping)
            db.add(transactionObserver: everything)
        }
        let ids = [inboxId, archivedId]
        try await q.write { db in
            for id in ids {
                var body = MessageBody(contentKey: ContentKey(rawValue: id), htmlContent: "<p>cached</p>")
                body.fetchedAt = Date().addingTimeInterval(-3_600)
                try body.insert(db)
            }
        }
        try await q.write { db in
            try db.execute(sql: "UPDATE messageBody SET fetchedAt = ? WHERE id = ?", arguments: [Date(), archivedId])
        }
        // The bodies as a database upgraded with HTML already cached holds them, then the fill.
        try await q.write { db in try db.execute(sql: "UPDATE messageHeader SET htmlCachedAt = NULL") }
        try await q.write { db in try db.execute(sql: HTMLCachePair.fillSQL) }
        try await q.write { db in _ = try MessageBody.deleteOne(db, key: ContentKey(rawValue: inboxId)) }
        let skippedDelivered = skipping.delivered
        let allDelivered = everything.delivered

        try await q.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0, htmlCachedAt = NULL WHERE id = ?",
                           arguments: [inboxId])
        }
        let afterExit = skipping.delivered
        #expect(skippedDelivered.isEmpty, "the pair's writes reached the observer: rowids \(skippedDelivered)")
        #expect(allDelivered.count >= 6, "setup: the pair's writes are messageHeader events: \(allDelivered.count)")
        #expect(afterExit.count == 1, "a statement that also writes isInInbox is delivered: \(afterExit)")
        #expect(rec.calls.count == 1, "and the exit clears its notification")
        guard rec.calls.count == 1 else { return }
        #expect(rec.calls[0].1 == "1")
    }

    /// The chat's extras (`ChatExtras`) are written on the header in each body write; such a
    /// statement never changes inbox membership, so it never reaches the observer.
    @Test func chatExtrasWrites_areSkipped() async throws {
        let (q, rec, observer) = try Self.makeWired()
        let inboxId = try TestDatabase.insertMessageHeader(q, messageId: "1", isInInbox: true).id
        let skipping = EventSpy(filter: { observer.observes(eventsOfKind: $0) })
        let everything = EventSpy(filter: { $0.tableName == MessageHeader.databaseTableName })
        try await q.write { db in
            db.add(transactionObserver: skipping)
            db.add(transactionObserver: everything)
        }
        let extras = ChatExtras.make(
            attachments: [AttachmentInfo(filename: "a.pdf", contentType: "application/pdf", section: "2", size: 1, encoding: nil)],
            icsText: nil)
        try await q.write { db in try ChatExtras.write(db, headerId: inboxId, extras: extras) }
        try await q.write { db in try ChatExtras.setStoredValue(db, nil, headerId: inboxId) }
        let skippedDelivered = skipping.delivered
        let allDelivered = everything.delivered

        try await q.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0, chatExtrasJSON = NULL WHERE id = ?",
                           arguments: [inboxId])
        }
        let afterExit = skipping.delivered
        #expect(skippedDelivered.isEmpty, "the extras writes reached the observer: rowids \(skippedDelivered)")
        #expect(allDelivered.count >= 2, "setup: the extras writes are messageHeader events: \(allDelivered.count)")
        #expect(afterExit.count == 1, "a statement that also writes isInInbox is delivered: \(afterExit)")
        #expect(rec.calls.count == 1, "and the exit clears its notification")
    }
}
