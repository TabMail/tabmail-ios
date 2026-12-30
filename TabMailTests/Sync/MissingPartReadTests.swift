/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Testing
@testable import TabMail

/// The HTML part of an email is missing from the server's answer. It may come a moment later, so the email is asked for
/// again: at most four times by one queue until the app returns, and whenever it is opened. A new email of which nothing
/// arrives is read again whenever the app looks for emails without their text (`repopulateFromDatabase`).
@Suite("An email whose HTML part is missing from the answer", .serialized, .processGlobalState, .timeLimit(.minutes(5)))
struct MissingPartReadTests {
    typealias Shared = IMAPMissingByUIDTests
    typealias World = IMAPMissingByUIDTests.World

    /// The two queues that download texts.
    enum Reader: String, CaseIterable, Sendable { case newMail, olderMail }

    /// One of them. `stop` is what the return of the app does to it.
    struct Queue {
        let enqueue: ([MessageHeader]) async -> Void
        let stop: () async -> Void
        let hasDownloadsLeft: () async -> Bool
        let setAside: () async -> Int
        let renumbered: (_ accountId: String, _ folderPath: String) async -> Void
        /// Takes what the database still offers, and waits for what the queue writes about an email.
        let refill: () async -> Void, written: () async -> Void

        init(_ reader: Reader) {
            switch reader {
            case .newMail:
                let queue = ActiveBodyQueue()
                enqueue = { await queue.enqueueBatch($0) }
                stop = { await queue.cancelAllInFlight(); await queue.awaitDurableWritesForTesting() }
                hasDownloadsLeft = { await queue.hasDownloadsLeft }
                setAside = { await queue.setAsideUntilReturn.count }
                renumbered = { await queue.clearOversizedDeferred(accountId: $0, folderPath: $1) }
                refill = { await queue.repopulateFromDatabase() }
                written = { await queue.awaitDurableWritesForTesting() }
            case .olderMail:
                let queue = BackfillBodyQueue()
                enqueue = { headers in
                    await queue.enqueue(headers.map {
                        BackfillBodyQueue.Item(
                            headerId: $0.id, accountId: $0.accountId, folderPath: $0.folderPath, messageId: $0.messageId, isInInbox: false)
                    })
                }
                stop = { await queue.cancelAllInFlight(); await queue.awaitDurableWritesForTesting() }
                hasDownloadsLeft = { await queue.hasDownloadsLeft }
                setAside = { await queue.setAsideUntilReturn.count }
                renumbered = { await queue.clearOversizedDeferred(accountId: $0, folderPath: $1) }
                refill = { await queue.repopulateFromDatabase() }
                written = { await queue.awaitDurableWritesForTesting() }
            }
        }
    }

    /// What UID 2 is made of. Of an email that is only a page nothing arrives when the page is missing.
    enum Parts: String, CaseIterable, Sendable {
        case twoVersions, pageOnly
        var htmlPart: String { self == .twoVersions ? "FETCH 2 (BODY.PEEK[2]" : "FETCH 2 (BODY.PEEK[1]" }
        var message: FakeIMAPServer.Message { self == .twoVersions ? MissingPartReadTests.twoVersions() : MissingPartReadTests.pageOnly() }
    }

    /// `alone`: UID 2 is given to the queue by itself. `earlierFailures`: how many reads in a row failed before, for another reason.
    struct Setup: Sendable, CustomTestStringConvertible {
        var parts = Parts.twoVersions, alone = false, earlierFailures = 0
        var testDescription: String { "\(parts.rawValue)\(alone ? ", alone" : "")\(earlierFailures > 0 ? ", after \(earlierFailures) failures" : "")" }
        var first: [Int] { alone ? [2] : [2, 3] }

        static let everyTime = [
            Setup(), Setup(earlierFailures: 3), Setup(alone: true),
            Setup(parts: .pageOnly), Setup(parts: .pageOnly, earlierFailures: 3), Setup(parts: .pageOnly, alone: true),
        ]
        static let once = Parts.allCases.flatMap { [Setup(parts: $0), Setup(parts: $0, alone: true)] }
    }

    private static func pageOnly(_ uid: Int = 2) -> FakeIMAPServer.Message {
        let page = "<p>Page words</p>"
        let top = "From: sender@example.com\r\nTo: receiver@example.com\r\nSubject: only a page\r\nMessage-ID: <missing-\(uid)@example.com>\r\n"
            + "MIME-Version: 1.0\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
        return FakeIMAPServer.makeMultipartMessage(
            uid: uid, subject: "only a page", from: "sender@example.com", to: "receiver@example.com",
            date: "Mon, 05 Oct 2020 12:00:00 +0000", internalDate: "05-Oct-2020 12:00:00 +0000", messageID: "<missing-\(uid)@example.com>",
            rawHeader: top, fullMessage: Data((top + page).utf8),
            bodystructure: "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(page.utf8.count) 1)",
            partBodies: ["1": Data(page.utf8)])
    }

    private static func twoVersions() -> FakeIMAPServer.Message {
        let words = "Plain words", page = "<p>Page words</p>"
        let top = "From: sender@example.com\r\nTo: receiver@example.com\r\nSubject: two versions\r\nMessage-ID: <missing-2@example.com>\r\n"
            + "MIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=\"b\"\r\n\r\n"
        let whole = top + "--b\r\nContent-Type: text/plain\r\n\r\n\(words)\r\n--b\r\nContent-Type: text/html\r\n\r\n\(page)\r\n--b--\r\n"
        return FakeIMAPServer.makeMultipartMessage(
            uid: 2, subject: "two versions", from: "sender@example.com", to: "receiver@example.com",
            date: "Mon, 05 Oct 2020 12:00:00 +0000", internalDate: "05-Oct-2020 12:00:00 +0000", messageID: "<missing-2@example.com>",
            rawHeader: top, fullMessage: Data(whole.utf8),
            bodystructure: "((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(words.utf8.count) 1)"
                + "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(page.utf8.count) 1) \"ALTERNATIVE\")",
            partBodies: ["1": Data(words.utf8), "2": Data(page.utf8)])
    }

    @MainActor
    private func withWorld(_ name: String, _ parts: Parts, _ body: @MainActor (World) async throws -> Void) async throws {
        try await Shared.withWorld("missing-\(name)", server: [1], local: [1]) { w in
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
            SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: false, lowPowerMode: false, onPower: true, batteryLevel: 0.8) }
            defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
            UnusualStructureReadTests.deliver([parts.message, Shared.message(3)], w)
            try await w.foregroundSync()
            var failure: (any Error)?
            do { try await DownloadGateHarness.withNetwork(expensive: false) { try await body(w) } } catch { failure = error }
            await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
            if let failure { throw failure }
        }
    }

    private func header(_ uid: Int, _ w: World) throws -> MessageHeader {
        try #require(try UnusualStructureReadTests.rows(Shared.path, w).first { $0.messageId == "\(uid)" }, "UID \(uid)")
    }

    private func page(_ w: World) throws -> String? {
        let id = try header(2, w).id
        return try w.pool.read { db in try MessageBody.fetchOne(db, key: id)?.htmlContent }
    }

    /// How often the server was asked for the HTML part.
    private func asked(_ parts: Parts, _ w: World) -> Int { w.server.recordedCommands().filter { $0.uppercased().contains(parts.htmlPart) }.count }

    /// Gives `uids` to the queue as each sync does, until `uid` has its text or 40 seconds are over. Returns how often.
    @MainActor @discardableResult
    private func sync(_ uids: [Int], until uid: Int, _ queue: Queue, _ w: World) async throws -> Int {
        let end = Date().addingTimeInterval(40)
        var times = 0
        while Date() < end {
            await queue.enqueue(try uids.map { try header($0, w) })
            times += 1
            for _ in 1...20 {
                if try header(uid, w).bodyComplete { return times }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        return times
    }

    /// Ends the case at once when `uid` stays unread.
    @MainActor
    private func requireRead(_ uid: Int, _ queue: Queue, _ w: World) async throws {
        let read = try header(uid, w).bodyComplete
        if !read { await queue.stop() }
        try #require(read, "UID \(uid)")
    }

    /// Whether the queue comes to rest within `seconds`.
    @MainActor
    private func rests(_ queue: Queue, within seconds: Double = 10) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while await queue.hasDownloadsLeft() {
            guard Date() < end else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func expectOnlyWaiting(_ w: World, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let row = try header(2, w)
        #expect(!row.bodyComplete && !row.bodyEmptyConfirmed, "never recorded as read or empty", sourceLocation: sourceLocation)
        #expect(!row.bodyMetadataOversized, "no lasting mark: it may arrive later", sourceLocation: sourceLocation)
        #expect(row.emptyFetchCount == 0, "not counted as a read without its text", sourceLocation: sourceLocation)
    }

    @Test("It is asked for four times at most until the app returns, however often the queue starts, and then read", arguments: Reader.allCases, Setup.everyTime)
    @MainActor
    func missingEveryTime(reader: Reader, setup: Setup) async throws {
        try await withWorld("always-\(reader.rawValue)-\(setup.testDescription)", setup.parts) { w in
            for _ in 0..<setup.earlierFailures { w.server.failNextCommand(containing: "BODYSTRUCTURE") }
            w.server.failEveryCommand(containing: setup.parts.htmlPart, message: "try again")
            let queue = Queue(reader)
            var syncs = 0, rested = true
            if setup.alone {
                await queue.enqueue([try header(2, w)])
                syncs += 1
                rested = try await rests(queue)
            }
            syncs += try await sync([2, 3], until: 3, queue, w)
            try await requireRead(3, queue, w)
            if setup.alone {
                let requests = w.server.recordedCommands().filter { $0.uppercased().contains("FETCH 3 (BODY.PEEK[") }.count
                #expect(requests == 1, "UID 2 is still isolated")
            }
            for uid in 4...6 {
                UnusualStructureReadTests.deliver([Shared.message(uid)], w)
                try await w.foregroundSync()
                syncs += try await sync([2, uid], until: uid, queue, w)
                try await requireRead(uid, queue, w)
            }
            let restsAtLast = try await rests(queue)
            #expect(rested && restsAtLast, "the queue comes to rest")
            // A new email of which nothing arrives: twice more at each sync.
            let triedAtEachSync = reader == .newMail && setup.parts == .pageOnly
            let count = asked(setup.parts, w), most = triedAtEachSync ? 2 + 2 * syncs : 4, aside = await queue.setAside()
            #expect(count >= 2 && count <= most, "asked \(count) times in \(syncs) syncs")
            #expect(aside == (triedAtEachSync ? 0 : 1))
            try expectOnlyWaiting(w)

            w.server.stopFailingCommands(containing: setup.parts.htmlPart)
            await queue.stop()
            try await sync([2], until: 2, queue, w)
            await queue.stop()
            #expect(try header(2, w).bodyComplete, "read after the return")
            #expect(try page(w)?.contains("Page words") == true)
        }
    }

    @Test("A new email of which nothing arrived is read at the next refill, with the app in front all the time")
    @MainActor
    func appStaysInFront() async throws {
        try await withWorld("in-front", .twoVersions) { w in
            UnusualStructureReadTests.deliver([Self.pageOnly(2), Shared.message(3)], to: "INBOX", w)
            try await w.foregroundSync()
            let rows = try UnusualStructureReadTests.rows("INBOX", w)
            func row(_ uid: Int) throws -> MessageHeader {
                try #require(try UnusualStructureReadTests.rows("INBOX", w).first { $0.messageId == "\(uid)" })
            }
            w.server.failEveryCommand(containing: Parts.pageOnly.htmlPart, message: "try again")
            let queue = ActiveBodyQueue()
            func rests() async throws {
                for _ in 1...200 where await queue.hasDownloadsLeft { try await Task.sleep(for: .milliseconds(50)) }
            }
            await queue.enqueueBatch(rows)
            try await rests()
            #expect(try row(3).bodyComplete)
            #expect(try !row(2).bodyComplete && !row(2).bodyMetadataOversized && !row(2).bodyEmptyConfirmed)
            #expect(await !queue.hasDownloadsLeft, "the queue comes to rest")
            let requests = w.server.recordedCommandsWithMailbox().filter {
                $0.mailbox == "INBOX" && $0.command.uppercased().contains(Parts.pageOnly.htmlPart.uppercased())
            }.count
            #expect(requests == 4, "at most four")
            w.server.stopFailingCommands(containing: Parts.pageOnly.htmlPart)
            await queue.repopulateFromDatabase()
            try await rests()
            #expect(try row(2).bodyComplete)
            await queue.cancelAllInFlight()
            await queue.awaitDurableWritesForTesting()
        }
    }

    @Test("Fifty emails of which nothing arrives cost four requests each, and the queue comes to rest")
    @MainActor
    func fiftyEmails() async throws {
        try await withWorld("fifty", .twoVersions) { w in
            let uids = Array(11...60)
            UnusualStructureReadTests.deliver(uids.map { Self.pageOnly($0) }, w)
            try await w.foregroundSync()
            w.server.failEveryCommand(containing: "(BODY.PEEK[1]", message: "try again")
            let queue = Queue(.olderMail), start = w.server.recordedCommands().count
            await queue.enqueue(try uids.map { try header($0, w) })
            let rested = try await rests(queue, within: 120)
            let commands = w.server.recordedCommands().dropFirst(start)
            let requests = uids.map { uid in commands.filter { $0.uppercased().contains("FETCH \(uid) (BODY.PEEK[1]") }.count }
            #expect(rested)
            #expect(requests.allSatisfy { $0 == 4 }, "\(Set(requests).sorted()) requests for an email")
            await queue.stop()
        }
    }

    @Test("A folder the server renumbers starts anew: its numbers may be other emails now", arguments: Reader.allCases)
    @MainActor
    func renumberedFolder(reader: Reader) async throws {
        try await withWorld("renumbered-\(reader.rawValue)", .twoVersions) { w in
            w.server.failEveryCommand(containing: Parts.twoVersions.htmlPart, message: "try again")
            let queue = Queue(reader), row = try header(2, w)
            try await sync([2, 3], until: 3, queue, w)
            _ = try await rests(queue)
            await queue.renumbered(row.accountId, row.folderPath + " other")
            #expect(await queue.setAside() == 1, "another folder's change")
            await queue.renumbered(row.accountId, row.folderPath)
            #expect(await queue.setAside() == 0)
            await queue.stop()
        }
    }

    @Test("An email that is only a page: a connection lost in the middle of the read sets nothing aside", arguments: Reader.allCases)
    @MainActor
    func connectionLost(reader: Reader) async throws {
        try await withWorld("lost-\(reader.rawValue)", .pageOnly) { w in
            for _ in 1...4 { w.server.killConnectionOnNextCommand(containing: Parts.pageOnly.htmlPart) }
            let queue = Queue(reader)
            try await sync([2], until: 2, queue, w)
            #expect(try header(2, w).bodyComplete)
            #expect(await queue.setAside() == 0)
            await queue.stop()
        }
    }

    @Test("A connection is kept or given up by the cause of the missing part")
    func connectionAfterAMissingPart() {
        func unusable(_ state: String) -> Bool {
            IMAPProvider.pooledConnectionUnusable(after: ProviderStructureUnreadable(underlying: IMAPError.fetchFailed(state), missing: .everyPart))
        }
        #expect(!unusable("no(try again)"))
        #expect(unusable("bad(Error in IMAP command)"))
    }

    @Test("Missing once, it is read at once", arguments: Reader.allCases, Setup.once)
    @MainActor
    func missingOnce(reader: Reader, setup: Setup) async throws {
        try await withWorld("once-\(reader.rawValue)-\(setup.testDescription)", setup.parts) { w in
            w.server.failNextCommand(containing: setup.parts.htmlPart)
            let queue = Queue(reader)
            try await sync(setup.first, until: 2, queue, w)
            await queue.stop()
            #expect(try page(w)?.contains("Page words") == true)
            #expect(try header(2, w).bodyMetadataOversized == false)
            #expect(asked(setup.parts, w) == 2)
        }
    }

    @Test("Opening it asks the server each time, also after the queue has stopped asking", arguments: Parts.allCases)
    @MainActor
    func opened(_ parts: Parts) async throws {
        try await withWorld("opened-\(parts.rawValue)", parts) { w in
            w.server.failEveryCommand(containing: parts.htmlPart, message: "try again")
            let queue = Queue(.newMail)
            await queue.enqueue([try header(2, w), try header(3, w)])
            _ = try await AccountManager.shared.fetchBody(for: try header(3, w))
            #expect(try header(3, w).bodyComplete, "UID 3")
            try await sync([2, 3], until: 3, queue, w)
            try await Task.sleep(for: .seconds(3))
            await queue.stop()
            let before = asked(parts, w)
            _ = try? await AccountManager.shared.fetchBody(for: try header(2, w))
            #expect(asked(parts, w) > before, "the server is asked")
            try expectOnlyWaiting(w)
            w.server.stopFailingCommands(containing: parts.htmlPart)
            _ = try await AccountManager.shared.fetchBody(for: try header(2, w))
            #expect(try page(w)?.contains("Page words") == true)
        }
    }
}
