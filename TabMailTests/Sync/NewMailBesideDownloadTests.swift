/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// New mail in a folder whose texts are being downloaded is listed while the
/// download runs, on a server that gives the app no way to track changes
/// (ios#2374).
@Suite("New mail beside a download in the same folder", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
struct NewMailBesideDownloadTests {
    private typealias E = IMAPChangeEngineTests

    /// CONDSTORE and ENABLE advertised, ENABLE CONDSTORE answered with an empty `* ENABLED`.
    static let capabilities = FakeIMAPServer.defaultCapabilities + ["ENABLE", "CONDSTORE", "UNSELECT"]
    /// How long the new mail may take while the download is held: a bound, never a sleep.
    static let arrivalBound: Duration = .seconds(5)
    /// The part of a message the download asks for; no listing asks for it.
    static let textPart = "BODY.PEEK[1"
    static let timingRounds = 12
    /// The widest gap, in milliseconds, between the two starts.
    static let timingSpread = 12
    /// The part every listing asks for.
    static let headers = "BODY.PEEK[HEADER]"
    /// More emails than one listing covers: `ghost`, deleted on another device, is
    /// older than the listed ones, so only the check for deleted emails finds it.
    static let longInbox = Array(1...(SyncConfig.syncMessageLimit + 20))
    static let ghost = 5
    /// As many as the check asks for in two requests; `laterGhost` is in the second.
    static let twoRequestInbox = Array(1...(SyncConfig.deletionReconcileChunkSize + SyncConfig.syncMessageLimit + 20))
    static let laterGhost = SyncConfig.deletionReconcileChunkSize + 5

    @Test("New mail in the folder that is downloading is listed before the download ends, and so is the mail after it")
    func newMailIsListedBesideTheDownload() async throws {
        try await Self.whileDownloading("beside-download") { w in
            let connections = w.server.acceptedConnectionCount()
            for uid in [4, 5] {
                Self.deliver(uid, w)
                async let pass = w.engine.performDeltaSync(account: w.account, provider: w.provider)
                #expect(await Self.eventually { Self.holds(uid, w) }, "the new mail \(uid) waited for the download")
                #expect(w.server.isHoldingCommand(containing: Self.textPart), "the download was still running")
                // Nothing left to wait for, whatever the pass found: a pass that waits ends with the download.
                if !Self.holds(uid, w) { w.server.releaseHeldCommand(containing: Self.textPart) }
                _ = try await pass
            }
            #expect(w.server.acceptedConnectionCount() == connections, "no connection was opened for it")
        }
    }

    @Test("A signal that comes during such a listing gets its follow-up, which reads the later mail beside the download too")
    func followUpReadsBesideTheDownload() async throws {
        try await Self.whileDownloading("beside-follow-up") { w in
            // No full sync is due: the pass is the change read and its listing.
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE account SET lastFullSyncAt = ? WHERE id = ?", arguments: [Date(), w.account.id])
            }
            Self.deliver(4, w)
            w.server.holdNextCommand(containing: Self.headers)
            async let pass = w.engine.syncOrFollowUp(account: w.account, deadline: nil)
            #expect(await Self.eventually { w.server.isHoldingCommand(containing: Self.headers) }, "precondition: the first listing runs")
            Self.deliver(5, w)
            let second = try await w.engine.syncOrFollowUp(account: w.account, deadline: nil)
            #expect(second == nil, "precondition: the second signal finds the turn taken and asks for a follow-up")
            async let followUp = w.engine.followUpPass(accountId: w.account.id, mayStart: { true })
            w.server.releaseHeldCommand(containing: Self.headers)
            #expect(await Self.eventually { Self.holds(5, w) }, "the later mail waited for the download")
            #expect(w.server.isHoldingCommand(containing: Self.textPart), "the download was still running")
            if !Self.holds(5, w) { w.server.releaseHeldCommand(containing: Self.textPart) }
            _ = try await (pass, followUp)
        }
    }

    @Test("A pull in the folder that is downloading reads its new mail before the download ends")
    func pullReadsBesideTheDownload() async throws {
        try await Self.whileDownloading("beside-pull") { w in
            Self.deliver(4, w)
            let folder = try w.folder()
            async let pull = w.engine.syncFolderMessages(folder: folder, provider: w.provider)
            #expect(await Self.eventually { Self.holds(4, w) }, "the pull waited for the download")
            #expect(w.server.isHoldingCommand(containing: Self.textPart), "the download was still running")
            if !Self.holds(4, w) { w.server.releaseHeldCommand(containing: Self.textPart) }
            _ = try await pull
        }
    }

    @Test("A pull after a while without a sync asks first whether the connection still answers, then reads beside the download")
    func pullOnAnIdleConnection() async throws {
        try await Self.whileDownloading("beside-pull-idle") { w in
            await w.provider.setChangeServerLastUsedForTesting(.distantPast)
            Self.deliver(4, w)
            let folder = try w.folder(), start = w.server.recordedCommands().count
            async let pull = w.engine.syncFolderMessages(folder: folder, provider: w.provider)
            #expect(await Self.eventually { Self.holds(4, w) }, "the pull waited for the download")
            #expect(w.server.isHoldingCommand(containing: Self.textPart), "the download was still running")
            #expect(w.server.recordedCommands().dropFirst(start).first?.uppercased().hasPrefix("NOOP") == true)
            if !Self.holds(4, w) { w.server.releaseHeldCommand(containing: Self.textPart) }
            _ = try await pull
        }
    }

    enum Closed: String, CaseIterable, Sendable { case longAgo, secondsAgo, duringTheListing }

    @Test("A pull whose connection the server closed does not fail: it waits for the download and shows the new mail", arguments: Closed.allCases)
    func pullOnAClosedConnection(_ closed: Closed) async throws {
        try await Self.whileDownloading("beside-pull-\(closed.rawValue)") { w in
            if closed != .duringTheListing { w.server.closeConnectionAfterAnsweringNextCommand(containing: "UNSELECT") }
            Self.deliver(4, w)
            try await Self.passBesideTheDownload(w)
            #expect(Self.holds(4, w), "precondition: the connection was used for a listing")
            #expect(await w.provider.changeServer != nil, "precondition: the app still keeps the connection")
            switch closed {
            case .longAgo: await w.provider.setChangeServerLastUsedForTesting(.distantPast)
            case .secondsAgo: await w.provider.setChangeServerLastUsedForTesting(Date().addingTimeInterval(-10))
            case .duringTheListing: w.server.killConnectionOnNextCommand(containing: Self.headers, inMailbox: E.path)
            }

            Self.deliver(5, w)
            let folder = try w.folder()
            let connections = w.server.acceptedConnectionCount(), start = w.server.recordedCommands().count
            async let pull = w.engine.syncFolderMessages(folder: folder, provider: w.provider)
            #expect(await Self.eventually { await w.provider.folderWaiterCountForTesting(folder: E.path) == 1 }, "the pull waits")
            #expect(try w.uids() == ["1", "2", "3", "4"], "nothing was removed")
            w.server.releaseHeldCommand(containing: Self.textPart)
            _ = try await pull
            #expect(try w.uids() == ["1", "2", "3", "4", "5"], "read as soon as the download has ended")
            let listings = w.server.recordedCommands().dropFirst(start).filter { $0.contains(Self.headers) }
            #expect(listings.count == (closed == .duringTheListing ? 2 : 1), "one listing, after the one cut off")
            #expect(w.server.acceptedConnectionCount() == connections, "no connection was opened for it")
        }
    }

    enum Ended: String, CaseIterable, Sendable {
        case tornDown, tornDownWhileAsking, cancelled, cancelledWhileAsking
        /// The idle connection is still being asked whether it answers.
        var isWhileAsking: Bool { self == .tornDownWhileAsking || self == .cancelledWhileAsking }
        var isTornDown: Bool { self == .tornDown || self == .tornDownWhileAsking }
    }

    @Test("A pull that is cancelled, or whose connections are torn down, ends then: it does not start again on the folder's own connection", arguments: Ended.allCases)
    func endedPullDoesNotStartAgain(_ ended: Ended) async throws {
        try await Self.untrackedInbox("beside-ended-\(ended.rawValue)") { w in
            w.server.holdNextCommand(containing: Self.textPart)
            defer { w.server.releaseHeldCommand(containing: Self.textPart) }
            let provider = w.provider
            async let download = try? provider.fetchTextBodies(ids: ["1"], folder: E.path)
            try #require(await Self.eventually { w.server.isHoldingCommand(containing: Self.textPart) }, "precondition: the download is running")

            let held = ended.isWhileAsking ? "NOOP" : Self.headers
            if ended.isWhileAsking { await w.provider.setChangeServerLastUsedForTesting(.distantPast) }
            Self.deliver(4, w)
            w.server.holdNextCommand(containing: held)
            defer { w.server.releaseHeldCommand(containing: held) }
            let over = Mutex(false)
            let pull = Task {
                defer { over.withLock { $0 = true } }
                return try await provider.fetchMessages(folder: E.path, limit: 10, offset: 0)
            }
            #expect(await Self.eventually { w.server.isHoldingCommand(containing: held) }, "precondition: the pull reads")
            let start = w.server.recordedCommands().count
            if ended.isTornDown {
                let server = await provider.changeServer
                await provider.markDirty()
                try? await server?.disconnect()
            } else {
                pull.cancel()
            }
            #expect(await Self.eventually { over.withLock { $0 } }, "the pull waits for the download")
            if !over.withLock({ $0 }) { w.server.releaseHeldCommand(containing: Self.textPart) }
            await #expect(throws: (any Error).self) { try await pull.value }
            #expect(!w.server.recordedCommands().dropFirst(start).contains { $0.contains(Self.headers) })
            w.server.releaseHeldCommand(containing: Self.textPart)
            _ = await download
        }
    }

    @Test("New mail is listed while the download is still opening the folder's connection")
    func newMailIsListedWhileTheDownloadConnects() async throws {
        try await Self.untrackedInbox("beside-opening") { w in
            _ = await w.provider.evictLRUFolderForTesting()
            let mayOpen = Mutex(false)
            await w.provider.setCreateFolderConnectionCreationTestHookForTesting {
                while !mayOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            }
            defer { mayOpen.withLock { $0 = true } }
            async let download = w.provider.fetchTextBodies(ids: ["1"], folder: E.path)
            try #require(await Self.eventually { await w.provider.folderCreating.contains(E.path) }, "precondition: the download opens the connection")
            Self.deliver(4, w)
            async let pass = w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(await Self.eventually { Self.holds(4, w) }, "the new mail waited for the connection")
            #expect(await w.provider.folderCreating.contains(E.path), "the connection was still being opened")
            mayOpen.withLock { $0 = true }
            _ = try await pass
            #expect(try await download.map(\.id) == ["1"])
            await w.provider.setCreateFolderConnectionCreationTestHookForTesting(nil)
        }
    }

    /// An account at its connection limit closes the idle change connection first.
    @Test("A folder that needs a connection does not take the one a listing beside a download is using")
    func listingKeepsItsConnection() async throws {
        try await Self.whileDownloading("beside-eviction") { w in
            Self.deliver(4, w)
            w.server.holdNextCommand(containing: Self.headers)
            defer { w.server.releaseHeldCommand(containing: Self.headers) }
            async let pass = w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(await Self.eventually { w.server.isHoldingCommand(containing: Self.headers) }, "precondition: the listing runs")
            #expect(await w.provider.closeIdleChangeConnection() == false, "the connection was taken from the listing")
            w.server.releaseHeldCommand(containing: Self.headers)
            #expect(await Self.eventually { Self.holds(4, w) }, "the new mail did not arrive")
            #expect(w.server.isHoldingCommand(containing: Self.textPart), "the download was still running")
            if !Self.holds(4, w) { w.server.releaseHeldCommand(containing: Self.textPart) }
            _ = try await pass
            #expect(await w.provider.closeIdleChangeConnection(), "after the listing it may be closed")
        }
    }

    @Test("Where the app can track the folder, new mail beside a download is read by the change read, and a pull waits as before")
    func trackedFolderIsReadAsBefore() async throws {
        try await E.withWorld("beside-tracked", capabilities: Self.capabilities, serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3], tracked: true) { w in
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            try await Self.download(w) {
                Self.deliver(4, w)
                let start = w.server.recordedCommands().count
                _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
                #expect(Self.holds(4, w))

                Self.deliver(5, w)
                let folder = try w.folder()
                async let pull = w.engine.syncFolderMessages(folder: folder, provider: w.provider)
                #expect(await Self.eventually { await w.provider.folderWaiterCountForTesting(folder: E.path) == 1 }, "the pull waits")
                #expect(!w.server.recordedCommands().dropFirst(start).contains { $0.uppercased().contains("UNSELECT") })
                w.server.releaseHeldCommand(containing: Self.textPart)
                _ = try await pull
                #expect(Self.holds(5, w))
            }
        }
    }

    /// The listing leaves the change connection with no mailbox selected: the
    /// server answers a SELECT without a MODSEQ, so a pass that asked with one
    /// would not see a flag set elsewhere.
    @Test("After a listing beside a download, a quiet folder is not listed again, and a read mark set elsewhere arrives")
    func laterPassesSeeFlagsAndStayQuiet() async throws {
        try await Self.whileDownloading("beside-flags") { w in
            Self.deliver(4, w)
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(Self.holds(4, w), "precondition: the new mail was listed")

            let quiet = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let listings = w.server.recordedCommands().dropFirst(quiet).filter { $0.contains(Self.headers) }
            #expect(listings.isEmpty, "nothing changed, yet the folder was listed again")

            w.server.setFlags(["\\Seen"], in: E.path, uid: 2)
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(try Self.isRead(2, w) == true, "the read mark set elsewhere is not shown")
        }
    }

    enum Loss: String, CaseIterable, Sendable { case whenLeavingTheFolder, passEnded }

    @Test("A listing beside a download that is cut off removes nothing, and the next pass reads the new mail", arguments: Loss.allCases)
    func cutListingIsReadByTheNextPass(_ loss: Loss) async throws {
        try await Self.whileDownloading("beside-\(loss.rawValue)") { w in
            Self.deliver(4, w)
            switch loss {
            case .whenLeavingTheFolder:
                w.server.killConnectionOnNextCommand(containing: "UNSELECT")
                _ = try? await w.engine.performDeltaSync(account: w.account, provider: w.provider)
                #expect(w.server.consumedInjectedFailureCount() == 1, "precondition: the connection was lost after the listing")
                #expect(Self.holds(4, w), "the finished listing counts")
            case .passEnded:
                w.server.holdNextCommand(containing: Self.headers)
                let pass = Task { try? await w.engine.performDeltaSync(account: w.account, provider: w.provider) }
                #expect(await Self.eventually { w.server.isHoldingCommand(containing: Self.headers) }, "precondition: the listing is running")
                pass.cancel()
                w.server.releaseHeldCommand(containing: Self.headers)
                _ = await pass.value
            }
            #expect(try w.uids().isSuperset(of: ["1", "2", "3"]), "nothing was removed")
            try await Self.passBesideTheDownload(w)
            #expect(try w.uids() == ["1", "2", "3", "4"])
        }
    }

    // MARK: - The check for deleted emails

    @Test("An email deleted on another device goes away before the download ends, and the new mail after it arrives")
    func deletedEmailGoesAwayBesideTheDownload() async throws {
        try await Self.whileDownloading("beside-deleted", uids: Self.longInbox) { w in
            let connections = w.server.acceptedConnectionCount()
            Self.remove(Self.ghost, w)
            try await Self.passBesideTheDownload(w)
            var held = Set(Self.longInbox.map(String.init))
            held.remove("\(Self.ghost)")
            #expect(try w.uids() == held, "exactly the deleted email is gone")
            #expect(w.provider.lastObservedUidValidity(folderPath: E.path) == UInt32(E.epoch), "the remembered numbering is the folder's")

            let new = Self.longInbox.count + 1
            Self.deliver(new, w)
            try await Self.passBesideTheDownload(w)
            #expect(Self.holds(new, w), "the new mail after it waited for the download")
            #expect(w.server.acceptedConnectionCount() == connections, "no connection was opened for it")
        }
    }

    enum BadAnswer: String, CaseIterable, Sendable {
        case refused, withoutAResult, namesAnEmailNotAskedFor
        case numberingMissing, numberingChanged, numberingMissingLater, numberingChangedLater

        var isLater: Bool { self == .numberingMissingLater || self == .numberingChangedLater }
        var changesNumbering: Bool { self == .numberingChanged || self == .numberingChangedLater }
        var concernsNumbering: Bool { isLater || self == .numberingMissing || self == .numberingChanged }
    }

    @Test("A check beside a download whose answer proves nothing removes no email", arguments: BadAnswer.allCases)
    func badAnswerRemovesNothing(_ bad: BadAnswer) async throws {
        let inbox = bad.isLater ? Self.twoRequestInbox : Self.longInbox
        let ghost = bad.isLater ? Self.laterGhost : Self.ghost
        let turnovers = Mutex<[[UInt32]]>([])
        AccountManager.shared.setUidValidityChangeHandlerForTesting { _, _, stored, observed in
            turnovers.withLock { $0.append([stored, observed]) }
        }
        defer { AccountManager.shared.resetUidValidityChangeHandlerForTesting() }

        try await Self.whileDownloading("beside-bad-\(bad.rawValue)", uids: inbox) { w in
            let search = "UID SEARCH"
            // The numbering changes after the listing, or between the check's two requests.
            let moment = bad.isLater ? search : "UNSELECT"
            switch bad {
            case .refused: w.server.failNextCommand(containing: search)
            case .withoutAResult: w.server.answerNextUIDSearchWithNoResult(in: E.path)
            // Leaves out five held emails too: taken at its word it would remove them.
            case .namesAnEmailNotAskedFor: w.server.answerNextUIDSearch(in: E.path, all: "1:4,11:\(inbox.count),\(inbox.count + 9)")
            default: w.server.holdNextCommand(containing: moment)
            }
            Self.remove(ghost, w)
            let start = w.server.recordedCommands().count
            try await Self.passBesideTheDownload(w) {
                guard bad.concernsNumbering else { return }
                #expect(await Self.eventually { w.server.isHoldingCommand(containing: moment) }, "precondition: the moment is reached")
                if bad.changesNumbering {
                    w.server.setUidValidity(E.epoch + 1, for: E.path)
                } else {
                    w.server.suppressSelectUidValidity(for: E.path)
                }
                w.server.releaseHeldCommand(containing: moment)
            }
            let searches = w.server.recordedCommands().dropFirst(start).filter { $0.uppercased().contains(search) }
            #expect(searches.count == (bad.isLater ? 2 : 1), "precondition: the check asked")
            #expect(try w.uids() == Set(inbox.map(String.init)), "an email was removed without proof")
            #expect(try w.folder().lastKnownUidValidity == E.epoch, "the folder keeps its own numbering")
            #expect(turnovers.withLock { $0 } == (bad.changesNumbering ? [[UInt32(E.epoch), UInt32(E.epoch + 1)]] : []))

            guard !bad.concernsNumbering else {
                // An action of ours still checks the numbering its own request reports.
                await #expect(throws: (any Error).self) {
                    try await w.provider.markRead(ids: ["2"], folder: E.path, admittedUidValidity: UInt32(E.epoch))
                }
                #expect(!w.server.recordedCommands().contains { $0.uppercased().contains("UID STORE") }, "nothing was marked")
                return
            }
            try await Self.passBesideTheDownload(w)
            #expect(try w.uids() == Set(inbox.filter { $0 != ghost }.map(String.init)), "the next check removes exactly the deleted email")
        }
    }

    @Test("A check beside a download that loses its connection removes nothing, asks again after the download, and removes exactly the deleted email")
    func checkThatLosesItsConnectionAsksAgain() async throws {
        try await Self.whileDownloading("beside-check-cut", uids: Self.longInbox) { w in
            let search = "UID SEARCH"
            w.server.killConnectionOnNextCommand(containing: search, inMailbox: E.path)
            Self.remove(Self.ghost, w)
            let start = w.server.recordedCommands().count
            func searches() -> Int { w.server.recordedCommands().dropFirst(start).filter { $0.uppercased().contains(search) }.count }
            async let pass = w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(await Self.eventually { searches() == 1 }, "precondition: the check asked")
            #expect(await Self.eventually { await w.provider.folderWaiterCountForTesting(folder: E.path) == 1 }, "it waits")
            #expect(searches() == 1, "the lost connection was not opened again for it")
            #expect(try w.uids() == Set(Self.longInbox.map(String.init)), "an email was removed without proof")
            w.server.releaseHeldCommand(containing: Self.textPart)
            _ = try await pass
            #expect(searches() == 2)
            #expect(try w.uids() == Set(Self.longInbox.filter { $0 != Self.ghost }.map(String.init)))
        }
    }

    @Test("Only the check for deleted emails asks beside a download; the same question from elsewhere waits as before")
    func otherQuestionsWait() async throws {
        try await Self.whileDownloading("beside-others") { w in
            async let answer = w.provider.searchExistingUIDs(folder: E.path, uids: [1, 2])
            #expect(await Self.eventually { await w.provider.folderWaiterCountForTesting(folder: E.path) == 1 }, "it waits")
            w.server.releaseHeldCommand(containing: Self.textPart)
            let found = try await answer.found
            #expect(found == [1, 2])
        }
    }

    /// Our own moves run on their own connection, so they may reach the server at
    /// any point of the check.
    @Test("An email we move while the check runs beside a download ends in its new folder, once", arguments: [UInt64(5), 19, 61])
    func ourMoveDuringTheCheck(seed: UInt64) async throws {
        try await Self.whileDownloading("beside-move-\(seed)", uids: Self.longInbox, withArchive: true) { w in
            await AccountManager.shared.registerProviderForTesting(accountId: w.account.id, provider: w.provider)
            var random = SplitMix64(seed: seed)
            let rounds: [(moved: Int, ghost: Int)] = [(6, 11), (7, 12), (8, 13), (9, 14)]
            for round in rounds {
                let id = "change-\(round.moved)@example.com"
                w.server.expectMutation(rfc822MessageId: id)
                let row = try await Self.prepareForMove(round.moved, id: id, w)
                let moveDelay = Duration.milliseconds(Int.random(in: 0...Self.timingSpread, using: &random))
                let passDelay = Duration.milliseconds(Int.random(in: 0...Self.timingSpread, using: &random))
                Self.remove(round.ghost, w)
                async let move: Void = {
                    try? await Task.sleep(for: moveDelay)
                    _ = await AccountManager.shared.move([row], to: E.archivePath)
                }()
                try? await Task.sleep(for: passDelay)
                try await Self.passBesideTheDownload(w)
                await move
                #expect(await Self.eventually {
                    let left = (try? await w.pool.read { db in try PendingOperation.fetchCount(db) }) ?? 1
                    if left > 0 { await AccountManager.shared.drainPendingQueue() }
                    return left == 0
                }, "the move of \(round.moved) was finished")
            }
            // A move under way can hide a deletion from one check's count; the next one sees it.
            for _ in 0..<2 { try await Self.passBesideTheDownload(w) }

            let gone = Set(rounds.flatMap { [$0.moved, $0.ghost] })
            #expect(try w.uids() == Set(Self.longInbox.filter { !gone.contains($0) }.map(String.init)))
            for round in rounds {
                let id = "change-\(round.moved)@example.com"
                #expect(w.server.uids(in: E.path, rfc822MessageId: id).isEmpty)
                #expect(w.server.uids(in: E.archivePath, rfc822MessageId: id).count == 1)
                let shown = try Self.shownIn(id: id, w)
                #expect(shown == [E.archivePath], "\(round.moved) is shown once, in its new folder")
            }
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.account.id)
        }
    }

    @Test("With no download running, the check for deleted emails asks on the folder's own connection")
    func checkWithoutADownload() async throws {
        try await Self.untrackedInbox("beside-check-nothing", uids: Self.longInbox) { w in
            Self.remove(Self.ghost, w)
            let start = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(!Self.holds(Self.ghost, w))
            #expect(!w.server.recordedCommands().dropFirst(start).contains { $0.uppercased().contains("UNSELECT") })
        }
    }

    // MARK: - Where nothing changes

    @Test("Without UNSELECT the listing waits for the folder's own connection, as with no change connection")
    func withoutUnselectTheListingWaits() async throws {
        try await Self.whileDownloading("beside-no-unselect", capabilities: Self.capabilities.filter { $0 != "UNSELECT" }) { w in
            Self.deliver(4, w)
            async let pass = w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(await Self.eventually { await w.provider.folderWaiterCountForTesting(folder: E.path) == 1 }, "the listing waits")
            #expect(!Self.holds(4, w))
            w.server.releaseHeldCommand(containing: Self.textPart)
            _ = try await pass
            #expect(Self.holds(4, w), "read as soon as the download has ended")
        }
    }

    @Test("With no download running, the folder's own connection lists, and the change connection selects nothing")
    func withoutADownloadNothingChanges() async throws {
        try await Self.untrackedInbox("beside-nothing") { w in
            Self.deliver(4, w)
            let connections = w.server.acceptedConnectionCount(), start = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(Self.holds(4, w))
            #expect(!w.server.recordedCommands().dropFirst(start).contains { $0.uppercased().contains("UNSELECT") })
            #expect(w.server.acceptedConnectionCount() == connections)
        }
    }

    /// The listing chooses its connection and takes it in one step, so whichever
    /// of the two comes first, new mail waits for one request at most, never for
    /// the download: a download that starts right after the choice waits for the
    /// listing, and one that ends right after it frees a connection nobody waits for.
    @Test("Whenever the download starts or ends around the listing, the new mail does not wait for it", arguments: [UInt64(11), 23, 47])
    func anyTimingAroundTheChoice(seed: UInt64) async throws {
        try await Self.untrackedInbox("beside-timing-\(seed)") { w in
            var random = SplitMix64(seed: seed)
            // The folder's own connection is open, as after any download.
            _ = try await w.provider.fetchTextBodies(ids: ["1"], folder: E.path)
            let connections = w.server.acceptedConnectionCount()
            for round in 0..<Self.timingRounds {
                let uid = 4 + round
                let downloadDelay = Duration.milliseconds(Int.random(in: 0...Self.timingSpread, using: &random))
                let passDelay = Duration.milliseconds(Int.random(in: 0...Self.timingSpread, using: &random))
                let endsDuringThePass = Bool.random(using: &random)
                Self.deliver(uid, w)
                w.server.holdNextCommand(containing: Self.textPart)
                async let download: [TextBodyFetchResult] = {
                    try? await Task.sleep(for: downloadDelay)
                    return try await w.provider.fetchTextBodies(ids: ["1"], folder: E.path)
                }()
                async let pass = {
                    if endsDuringThePass {
                        _ = await Self.eventually { w.server.isHoldingCommand(containing: Self.textPart) }
                    }
                    try? await Task.sleep(for: passDelay)
                    return try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
                }()
                if endsDuringThePass {
                    #expect(await Self.eventually { w.server.isHoldingCommand(containing: Self.textPart) })
                    try? await Task.sleep(for: downloadDelay)
                    w.server.releaseHeldCommand(containing: Self.textPart)
                }
                #expect(await Self.eventually { Self.holds(uid, w) }, "round \(round): the new mail waited for the download")
                if !endsDuringThePass {
                    #expect(await Self.eventually { w.server.isHoldingCommand(containing: Self.textPart) }, "round \(round): the download runs")
                    w.server.releaseHeldCommand(containing: Self.textPart)
                }
                _ = try await pass
                #expect(try await download.count == 1)
            }
            #expect(w.server.acceptedConnectionCount() == connections, "no connection was opened for any of it")
            #expect(await w.provider.inUseFolderNamesForTesting().isEmpty)
        }
    }

    // MARK: - The world

    /// An inbox on a server that lets the app track no folder, after one pass.
    private static func untrackedInbox(
        _ name: String, capabilities: [String] = capabilities, uids: [Int] = [1, 2, 3], withArchive: Bool = false,
        _ body: (E.World) async throws -> Void
    ) async throws {
        try await E.withWorld(name, capabilities: capabilities, serverUIDs: uids, localUIDs: uids, withArchive: withArchive) { w in
            w.server.setIgnoresEnableCondStore(true)
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(try w.folder().changeCursor == nil, "precondition: the folder is untracked")
            try await body(w)
        }
    }

    /// The same inbox while the text of one of its emails is being downloaded;
    /// the download ends whole after `body`.
    private static func whileDownloading(
        _ name: String, capabilities: [String] = capabilities, uids: [Int] = [1, 2, 3], withArchive: Bool = false,
        _ body: (E.World) async throws -> Void
    ) async throws {
        try await untrackedInbox(name, capabilities: capabilities, uids: uids, withArchive: withArchive) { w in
            try await download(w) { try await body(w) }
        }
    }

    private static func download(_ w: E.World, while body: () async throws -> Void) async throws {
        w.server.holdNextCommand(containing: textPart)
        defer { w.server.releaseHeldCommand(containing: textPart) }
        async let download = w.provider.fetchTextBodies(ids: ["1"], folder: E.path)
        try #require(await eventually { w.server.isHoldingCommand(containing: textPart) }, "precondition: the download is running")
        try await body()
        w.server.releaseHeldCommand(containing: textPart)
        let texts = try await download
        #expect(texts.map(\.id) == ["1"])
        #expect(texts.first?.textBody?.contains("body") == true, "the download went on and ended")
    }

    /// One pass, which has to end while the download runs; `during` acts on it.
    /// A pass that waits for the download fails the test and is let go.
    private static func passBesideTheDownload(_ w: E.World, during: () async throws -> Void = {}) async throws {
        let ended = Mutex(false)
        async let pass: Void = {
            defer { ended.withLock { $0 = true } }
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
        }()
        try await during()
        let inTime = await eventually { ended.withLock { $0 } }
        #expect(inTime && w.server.isHoldingCommand(containing: textPart), "the pass waited for the download")
        if !inTime { w.server.releaseHeldCommand(containing: textPart) }
        try await pass
    }

    private static func remove(_ uid: Int, _ w: E.World) {
        w.server.setMessages(w.server.messages(in: E.path).filter { $0.uid != uid }, in: E.path)
    }

    /// The row of `uid` with the identity the server's email has, as a listing stores it.
    private static func prepareForMove(_ uid: Int, id: String, _ w: E.World) async throws -> MessageHeader {
        let folderId = w.folderId
        let row = try await w.pool.write { db in
            try db.execute(
                sql: "UPDATE messageHeader SET rfc822MessageId = ?, observedUidValidity = ? WHERE folderId = ? AND messageId = ?",
                arguments: ["<\(id)>", E.epoch, folderId, "\(uid)"])
            return try MessageHeader.filter(Column("folderId") == folderId && Column("messageId") == "\(uid)").fetchOne(db)
        }
        return try #require(row)
    }

    /// The folders that show the email, one entry a row.
    private static func shownIn(id: String, _ w: E.World) throws -> [String] {
        try w.pool.read { db in
            try String.fetchAll(db, sql: "SELECT folderPath FROM messageHeader WHERE rfc822MessageId LIKE ?", arguments: ["%\(id)%"])
        }
    }

    private static func deliver(_ uid: Int, _ w: E.World) {
        w.server.setMessages(w.server.messages(in: E.path) + [IMAPChangeReaderTests.message(uid)], in: E.path)
    }

    private static func holds(_ uid: Int, _ w: E.World) -> Bool { (try? w.uids().contains("\(uid)")) == true }

    private static func isRead(_ uid: Int, _ w: E.World) throws -> Bool? {
        let folderId = w.folderId
        return try w.pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT isRead FROM messageHeader WHERE folderId = ? AND messageId = ?",
                              arguments: [folderId, "\(uid)"])
        }
    }

    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: arrivalBound)
        while clock.now < end {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

private extension IMAPProvider {
    /// What an account at its connection limit does first to make room.
    func closeIdleChangeConnection() -> Bool {
        var logouts: [Task<Void, Never>] = []
        return evictChangeConnectionIfIdle(&logouts)
    }
}
