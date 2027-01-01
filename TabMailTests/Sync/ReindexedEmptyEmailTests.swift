/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An email that came without text and files three times is taken for empty: it says so and is tagged Delete. Smart
/// Reindex has every such email read again. One that has its text by then shows it, and what was said of an empty
/// email is gone (#2332).
@Suite("Smart Reindex and an email that was taken for empty", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct ReindexedEmptyEmailTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias World = IMAPMissingByUIDTests.World

    private static func email(_ text: String) -> FakeIMAPServer.Message {
        let top = "From: sender@example.com\r\nTo: receiver@example.com\r\nSubject: plans\r\nMessage-ID: <reindexed-2@example.com>\r\n"
            + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
        return FakeIMAPServer.makeMultipartMessage(
            uid: 2, subject: "plans", from: "sender@example.com", to: "receiver@example.com",
            date: "Mon, 05 Oct 2020 12:00:00 +0000", internalDate: "05-Oct-2020 12:00:00 +0000", messageID: "<reindexed-2@example.com>",
            rawHeader: top, fullMessage: Data((top + text).utf8),
            bodystructure: "(\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(text.utf8.count) \(text.isEmpty ? 0 : 1))",
            partBodies: ["1": Data(text.utf8)])
    }

    private static func serve(_ text: String, _ w: World) {
        w.server.setMessages(w.server.messages(in: Shared.path).filter { $0.uid != 2 } + [email(text)], in: Shared.path)
    }

    /// Email 2 arrives without text and is taken for empty by the app's own three reads.
    @MainActor
    private func world(_ name: String, _ check: @MainActor (World, BackfillBodyQueue) async throws -> Void) async throws {
        try await Shared.withWorld("reindexed-\(name)", server: [1], local: [1]) { w in
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 0.8) }
            defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
            Self.serve("", w)
            let queue = BackfillBodyQueue()
            var failure: (any Error)?
            do {
                try await w.foregroundSync()
                try await DownloadGateHarness.withNetwork(expensive: false) {
                    try await read(queue, w)
                    let row = try row(w), body = try await stored(w)
                    try #require(row.bodyEmptyConfirmed && row.actionTag == .delete && row.summaryBlurb == MessageHeader.noContentSummary,
                                 "control: it was taken for empty")
                    try #require(body != nil && body?.htmlContent == nil, "control: the empty email is stored")
                    try await check(w, queue)
                }
            } catch { failure = error }
            await queue.cancelAllInFlight()
            await queue.awaitDurableWritesForTesting()
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
            if let failure { throw failure }
        }
    }

    @MainActor
    private func row(_ w: World) throws -> MessageHeader {
        try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "2" })
    }

    @MainActor
    private func stored(_ w: World) async throws -> MessageBody? {
        let id = try row(w).id
        return try await w.pool.read { db in try MessageBody.fetchOne(db, key: id) }
    }

    /// The queue takes what the database offers, as at each return to the app, until the email counts as read.
    @MainActor
    private func read(_ queue: BackfillBodyQueue, _ w: World) async throws {
        for attempt in 0..<400 {
            if attempt.isMultiple(of: 10) { await queue.repopulateFromDatabase() }
            if try row(w).bodyComplete { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        await queue.awaitDurableWritesForTesting()
        try #require(try row(w).bodyComplete, "setup: the email was read")
    }

    @MainActor
    private func expectCured(_ w: World, tag: ActionTag? = nil, summary: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let row = try row(w), body = try await stored(w)
        #expect(body?.htmlContent?.contains("Lunch at noon") == true, "shown: \(body?.htmlContent ?? "nothing")", sourceLocation: sourceLocation)
        #expect(row.summaryBlurb == summary, "summary: \(row.summaryBlurb ?? "")", sourceLocation: sourceLocation)
        #expect(row.actionTag == tag, "tag: \(String(describing: row.actionTag))", sourceLocation: sourceLocation)
        #expect(row.tagSortOrder == tag?.sortOrder ?? 99, sourceLocation: sourceLocation)
        #expect(!row.bodyEmptyConfirmed, sourceLocation: sourceLocation)
    }

    @Test("Its text is there now: after a Smart Reindex the email shows it, without the summary and the tag of an empty one")
    @MainActor
    func reindexed() async throws {
        try await world("text") { w, queue in
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            try await read(queue, w)
            let found = try await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: row(w).id)) ?? ""
            #expect(found.contains("Lunch at noon"), "control: it was read again")
            try await expectCured(w)
        }
    }

    @Test("A pull on the open email after a Smart Reindex cures it too", arguments: [false, true])
    @MainActor
    func pulledAfterwards(readBefore: Bool) async throws {
        try await world("pull-\(readBefore)") { w, queue in
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            if readBefore { try await read(queue, w) }
            try await AccountManager.shared.fetchBody(for: row(w), replaceExistingBody: true)
            try await expectCured(w)
        }
    }

    @Test("Control: a pull without a Smart Reindex cures it")
    @MainActor
    func pulled() async throws {
        try await world("pull-only") { w, _ in
            Self.serve("Lunch at noon", w)
            try await AccountManager.shared.fetchBody(for: row(w), replaceExistingBody: true)
            try await expectCured(w)
        }
    }

    @Test("Still empty: it is taken for empty again")
    @MainActor
    func stillEmpty() async throws {
        try await world("empty") { w, queue in
            await w.engine.resetCrawlState()
            #expect(try !row(w).bodyComplete, "control: it is read again")
            try await read(queue, w)
            let row = try row(w)
            #expect(row.bodyEmptyConfirmed && row.actionTag == .delete && row.summaryBlurb == MessageHeader.noContentSummary)
        }
    }

    @Test("A tag the user gave it in the meantime stays")
    @MainActor
    func ownTagStays() async throws {
        try await world("own-tag") { w, queue in
            let id = try row(w).id
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET actionTag = ?, tagSortOrder = ? WHERE id = ?",
                               arguments: [ActionTag.reply.rawValue, ActionTag.reply.sortOrder, id])
            }
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            try await read(queue, w)
            try await expectCured(w, tag: .reply)
        }
    }

    /// The notification's own process can have read the text and sent its summary.
    @Test("A summary of its text that it got in the meantime stays, and the Delete tag goes")
    @MainActor
    func ownSummaryStays() async throws {
        try await world("own-summary") { w, queue in
            let id = try row(w).id, summary = "Lunch on Monday"
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET summaryBlurb = ? WHERE id = ?", arguments: [summary, id])
            }
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            try await read(queue, w)
            try await expectCured(w, summary: summary)
        }
    }

    /// What is stored for email 2: its body and its row, every column.
    @MainActor
    private func everything(_ w: World) async throws -> [String] {
        let id = try row(w).id
        return try await w.pool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT * FROM messageHeader WHERE id = ?", arguments: [id])
            let body = try Row.fetchOne(db, sql: "SELECT * FROM messageBody WHERE id = ?", arguments: [id])
            return ["\(String(describing: row))", "\(String(describing: body))"]
        }
    }

    @Test("An email marked only as too large keeps its stored body, its summary and its tag")
    @MainActor
    func tooLargeKeepsWhatIsStored() async throws {
        try await world("large") { w, _ in
            let id = try row(w).id
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET bodyEmptyConfirmed = 0, bodyMetadataOversized = 1 WHERE id = ?", arguments: [id])
            }
            await w.engine.resetCrawlState()
            let row = try row(w), body = try await stored(w)
            #expect(!row.bodyMetadataOversized && !row.bodyComplete, "control: it is read again")
            #expect(body != nil)
            #expect(row.summaryBlurb == MessageHeader.noContentSummary)
            #expect(row.actionTag == .delete && row.tagSortOrder == ActionTag.delete.sortOrder)
        }
    }

    @Test("A raised storage limit changes nothing of an email that was taken for empty")
    @MainActor
    func storageLimitLeavesIt() async throws {
        try await world("limit") { w, _ in
            let before = try await everything(w)
            let landed = await w.engine.resetCrawlState(foldersOnly: true)
            #expect(landed, "control: the folders were reset")
            let after = try await everything(w)
            #expect(after == before)
        }
    }

    enum Download: String, CaseIterable, Sendable { case pull, queue }

    /// `pull`: the user's pull on the open email. `queue`: the download an earlier Smart Reindex started.
    @Test("A download of the email that runs while Smart Reindex is pressed lands", arguments: Download.allCases)
    @MainActor
    func downloadRunning(download: Download) async throws {
        try await world("running-\(download)") { w, queue in
            Self.serve("Lunch at noon", w)
            if download == .queue { await w.engine.resetCrawlState() }
            let header = try row(w), fetch = "UID FETCH 2 "
            w.server.holdNextCommand(containing: fetch)
            defer { w.server.releaseHeldCommand(containing: fetch) }
            let pull = Task {
                if download == .pull { try await AccountManager.shared.fetchBody(for: header, replaceExistingBody: true) }
            }
            // The queue takes an email it is done with again only after `recentlyCompletedTTLSeconds`.
            let limit = ContinuousClock.now + .seconds(SyncConfig.recentlyCompletedTTLSeconds + 10)
            while !w.server.isHoldingCommand(containing: fetch), ContinuousClock.now < limit {
                if download == .queue { await queue.repopulateFromDatabase() }
                try await Task.sleep(for: .milliseconds(200))
            }
            try #require(w.server.isHoldingCommand(containing: fetch), "setup: the download is under way: \(w.server.recordedCommands().suffix(5))")
            await w.engine.resetCrawlState()
            w.server.releaseHeldCommand(containing: fetch)
            try await pull.value
            try await read(queue, w)
            try await expectCured(w)
        }
    }

    @MainActor
    private func screen(_ w: World) throws -> MessageDetailViewModel {
        MessageDetailViewModel(messageId: try row(w).id, dbPool: w.pool,
                               fetchBodyOverride: { try await AccountManager.shared.fetchBody(for: $0, replaceExistingBody: true) })
    }

    @Test("On screen during a Smart Reindex: the email stays as it is there, and a pull shows its text")
    @MainActor
    func onScreen() async throws {
        try await world("screen") { w, queue in
            let open = try screen(w)
            defer { open.cancelBodyPollForTesting() }
            await open.loadBody()
            try #require(open.messageBody != nil && open.messageBody?.htmlContent == nil, "control: the empty email is on screen")
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            #expect(open.messageBody != nil && !open.isLoading)
            try await read(queue, w)
            #expect(open.messageBody != nil && !open.isLoading)
            await open.refetchBody()
            #expect(open.messageBody?.htmlContent?.contains("Lunch at noon") == true)
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    @Test("Opened after a Smart Reindex and before the email is read again, it shows its text")
    @MainActor
    func openedRightAfter() async throws {
        try await world("opened") { w, _ in
            Self.serve("Lunch at noon", w)
            await w.engine.resetCrawlState()
            let open = try screen(w)
            defer { open.cancelBodyPollForTesting() }
            await open.loadBody()
            for _ in 0..<500 where open.messageBody == nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(open.messageBody?.htmlContent?.contains("Lunch at noon") == true)
            await AccountManager.shared.awaitWriteQueueDrain()
            try await expectCured(w)
        }
    }

    /// The statements as the app runs them, with the plan SQLite makes for each.
    @Test("The stored bodies go by the marked emails' ids, never by a read of every body")
    @MainActor
    func plans() async throws {
        try await world("plans") { w, _ in
            let run = Mutex<[String]>([])
            try await w.pool.writeWithoutTransaction { db in
                db.trace(options: .statement) { event in run.withLock { $0.append("\(event)") } }
            }
            await w.engine.resetCrawlState()
            try await w.pool.writeWithoutTransaction { db in db.trace() }
            let statements = run.withLock { $0.filter { $0.contains("bodyEmptyConfirmed = 1") } }
            try #require(statements.count == 2, "\(statements)")
            #expect(statements[0].hasPrefix("DELETE FROM messageBody") && statements[1].hasPrefix("UPDATE messageHeader"))
            let plan = try await w.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statements[0]).map { $0["detail"] as String }
            }
            #expect(plan.contains { $0.hasPrefix("SEARCH messageBody USING") }, "\(plan)")
            #expect(!plan.contains { $0.hasPrefix("SCAN messageBody") }, "\(plan)")
        }
    }
}
