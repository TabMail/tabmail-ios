/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An email another client moves, trashes or deletes while the phone loads the
/// page of older mail that holds it (#998). The page was answered before the
/// move, the change pass reads the move while the page is still under way, and
/// the page is stored after it.
///
/// The invariant: an email stands in the folders the server has it in, and in
/// no other. A page that is on its way is remembered only while it is.
///
/// Real: the walk (`runBackfillWalk`), the scroll's load (`fetchOlderMessages`),
/// the change pass (`performDeltaSync`), both providers, the database and the
/// action queue. Made up: the mail server, and the moment the page's last answer
/// is let go.
///
/// `.serialized, .processGlobalState`: these tests replace `AppDatabase.shared`.
@Suite("An email moved elsewhere while its page of older mail loads", .serialized, .processGlobalState)
struct MovedEmailDuringPageTests {
    typealias G = GmailDeltaApplyInvariantTests
    typealias O = OutlookChangeReadingTests

    enum Elsewhere: String, CaseIterable, Sendable { case moved, trashed, deleted }
    /// Where the page stands when the move and the change pass happen: its list
    /// answered, or every email but one downloaded as well.
    enum PageAt: String, CaseIterable, Sendable { case listed, downloading }

    private static let old = "old-1"
    private static let neighbour = "old-2"
    private static let holdSeconds: Double = 20

    private static func reached(_ hold: StatefulGmailActionServer.WalkListHold) async -> Bool {
        await Task.detached { hold.waitUntilReached(seconds: holdSeconds) }.value
    }

    private static func until(_ holds: () throws -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(holdSeconds)
        while Date() < end {
            if try holds() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try holds()
    }

    private static func engine(_ accountId: String, _ provider: any EmailProvider) async -> SyncEngine {
        let engine = SyncEngine()
        await engine.register(
            accountId: accountId, provider: provider,
            workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        return engine
    }

    // MARK: - Gmail

    /// Two older Inbox emails the phone doesn't hold yet; every folder tracked.
    /// Only the Inbox is still to be walked.
    private static func withGmail(unread: Bool = false, _ body: (G.World, SyncEngine) async throws -> Void) async throws {
        try await G.withWorld(seeds: [
            G.seed(old, labels: unread ? ["INBOX", "UNREAD"] : ["INBOX"], date: G.daysAgo(200)),
            G.seed(neighbour, labels: ["INBOX"], date: G.daysAgo(201)),
        ]) { w in
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = (path <> 'INBOX'), changeState = ? WHERE accountId = ?",
                               arguments: [FolderChangeState(tracking: true).encoded, w.accountId])
            }
            try await w.completedDelta()
            #expect(try w.rows(old).isEmpty, "precondition: the phone doesn't hold the email yet")
            let engine = await engine(w.accountId, w.provider)
            do { try await body(w, engine) } catch {
                await engine.remove(accountId: w.accountId)
                throw error
            }
            await engine.remove(accountId: w.accountId)
        }
    }

    private static func change(_ w: G.World, _ what: Elsewhere) {
        switch what {
        case .moved: w.server.applyLabelChange(providerMessageId: old, add: [G.userLabelId], remove: ["INBOX"])
        case .trashed: w.server.applyLabelChange(providerMessageId: old, add: ["TRASH"], remove: ["INBOX"])
        case .deleted: w.server.removeMessage(providerMessageId: old)
        }
    }

    /// The walk's Inbox page with the change and the change pass inside it.
    private static func gmailPage(_ w: G.World, _ engine: SyncEngine, _ what: Elsewhere, at: PageAt = .listed) async throws {
        let hold = at == .listed ? w.server.holdNextWalkList() : w.server.holdNextGetAnswer(providerMessageId: neighbour)
        let account = try w.account()
        let walk = Task { await engine.runBackfillWalk(account: account) }
        let arrived = await reached(hold)
        #expect(arrived, "precondition: the page is under way")
        if at == .downloading {
            let fetched = try await until { w.server.messageGets().contains(old) }
            #expect(fetched, "precondition: the email itself is downloaded")
        }
        change(w, what)
        do { try await w.completedDelta() } catch {
            hold.release.signal()
            _ = await walk.value
            throw error
        }
        hold.release.signal()
        _ = await walk.value
        #expect(try w.row(neighbour, in: w.inbox) != nil, "precondition: the page was stored")
    }

    private static func gmailPlaces(_ w: G.World) throws -> Set<String> {
        Set(try w.rows(old).map(\.folderPath))
    }

    @Test("Gmail: the walk's page doesn't put the email back in its old folder", arguments: Elsewhere.allCases, PageAt.allCases)
    func gmailWalk(what: Elsewhere, at: PageAt) async throws {
        try await Self.withGmail { w, engine in
            try await Self.gmailPage(w, engine, what, at: at)
            let places = try Self.gmailPlaces(w)
            #expect(!places.contains("INBOX"))
        }
    }

    @Test("Gmail: the page a scroll loads doesn't put the email back in its old folder", arguments: Elsewhere.allCases)
    func gmailScroll(what: Elsewhere) async throws {
        try await Self.withGmail { w, engine in
            let hold = w.server.holdNextGetAnswer(providerMessageId: Self.neighbour)
            let inbox = w.inbox
            let scroll = Task { try await engine.fetchOlderMessages(folders: [inbox]) }
            let arrived = await Self.reached(hold)
            #expect(arrived, "precondition: the page is under way")
            let fetched = try await Self.until { w.server.messageGets().contains(Self.old) }
            #expect(fetched, "precondition: the email itself is downloaded")
            Self.change(w, what)
            try await w.completedDelta()
            hold.release.signal()
            _ = try await scroll.value
            #expect(try w.row(Self.neighbour, in: w.inbox) != nil, "precondition: the page was stored")
            let places = try Self.gmailPlaces(w)
            #expect(!places.contains("INBOX"))
        }
    }

    @Test("Gmail, control: a change pass after the page takes the email out of its old folder", arguments: Elsewhere.allCases)
    func gmailChangePassAfterThePage(what: Elsewhere) async throws {
        try await Self.withGmail { w, engine in
            let hold = w.server.holdNextWalkList()
            let account = try w.account()
            let walk = Task { await engine.runBackfillWalk(account: account) }
            let arrived = await Self.reached(hold)
            #expect(arrived, "precondition: the page is under way")
            Self.change(w, what)
            hold.release.signal()
            _ = await walk.value
            try await w.completedDelta()
            let places = try Self.gmailPlaces(w)
            #expect(!places.contains("INBOX"))
        }
    }

    @Test("Gmail: the wrong copy of an unread email isn't counted in its old folder")
    func gmailUnreadCount() async throws {
        try await Self.withGmail(unread: true) { w, engine in
            #expect(try w.unreadCount(of: w.inbox) == 0, "precondition: nothing is counted yet")
            try await Self.gmailPage(w, engine, .moved)
            await UnreadCountManager.shared.awaitIdleForTesting()
            let counted = try w.unreadCount(of: w.inbox)
            #expect(counted == 0)
        }
    }

    // MARK: - Moved away and back, and nothing moved

    @Test("Gmail: an email moved away and back while its page loads stands in its folder", arguments: [true, false])
    func gmailAwayAndBack(passBetween: Bool) async throws {
        try await Self.withGmail { w, engine in
            let hold = w.server.holdNextGetAnswer(providerMessageId: Self.neighbour)
            let account = try w.account()
            let walk = Task { await engine.runBackfillWalk(account: account) }
            let arrived = await Self.reached(hold)
            #expect(arrived, "precondition: the page is under way")
            Self.change(w, .moved)
            if passBetween { try await w.completedDelta() }
            w.server.applyLabelChange(providerMessageId: Self.old, add: ["INBOX"], remove: [G.userLabelId])
            try await w.completedDelta()
            hold.release.signal()
            _ = await walk.value
            #expect(try w.row(Self.neighbour, in: w.inbox) != nil, "precondition: the page was stored")
            #expect(try w.row(Self.old, in: w.inbox) != nil)
        }
    }

    @Test("Gmail: a page in which nothing moved is stored whole and finishes the folder")
    func gmailNothingMoved() async throws {
        try await Self.withGmail { w, engine in
            let hold = w.server.holdNextGetAnswer(providerMessageId: Self.neighbour)
            let account = try w.account()
            let walk = Task { await engine.runBackfillWalk(account: account) }
            let arrived = await Self.reached(hold)
            #expect(arrived, "precondition: the page is under way")
            try await w.completedDelta()
            hold.release.signal()
            _ = await walk.value
            #expect(try w.row(Self.old, in: w.inbox) != nil)
            #expect(try w.row(Self.neighbour, in: w.inbox) != nil)
            try Self.expectWalked(w)
        }
    }

    @Test("Gmail: a page whose email moved away counts as done and isn't asked for again")
    func gmailPageIsDone() async throws {
        try await Self.withGmail { w, engine in
            try await Self.gmailPage(w, engine, .moved, at: .downloading)
            try Self.expectWalked(w)
            let downloads = w.server.messageGets().filter { $0 == Self.neighbour }.count
            #expect(downloads == 1)
        }
    }

    private static func expectWalked(_ w: G.World) throws {
        let inboxId = w.inbox.id
        let inbox = try w.pool.read { db in try Folder.fetchOne(db, key: inboxId) }
        #expect(inbox?.backfillComplete == true)
        #expect(inbox?.backfillPageToken == nil)
    }

    // MARK: - The list is read in the write that stores the page

    /// The move is read while the page waits to be stored: the database's one writer is taken until then. A slow machine
    /// can only let a wrong order pass here, never fail a right one.
    @Test("Gmail: an email whose move is read right before the page is stored isn't put back", arguments: Loader.allCases)
    func readInTheStoringWrite(loader: Loader) async throws {
        try await Self.withGmail { w, engine in
            let inbox = w.inbox
            let account = try w.account()
            let hold = w.server.holdNextGetAnswer(providerMessageId: Self.neighbour)
            let load = Task {
                switch loader {
                case .walk: _ = await engine.runBackfillWalk(account: account)
                case .scroll: _ = try? await engine.fetchOlderMessages(folders: [inbox])
                }
            }
            let arrived = await Self.reached(hold)
            #expect(arrived, "precondition: the page is under way")
            let fetched = try await Self.until { w.server.messageGets().contains(Self.old) }
            #expect(fetched, "precondition: the email itself is downloaded")
            Self.change(w, .moved)

            let taken = Mutex(false), letGo = DispatchSemaphore(value: 0), pool = w.pool
            let changes = FolderChanges(folderId: inbox.id, status: .tracked, removals: [Self.old])
            let read = Task.detached {
                try await pool.write { db in
                    taken.withLock { $0 = true }
                    _ = letGo.wait(timeout: .now() + Self.holdSeconds)
                    return try SyncEngine.applyFolderChanges(changes, db: db).rejected
                }
            }
            let waiting = try await Self.until { taken.withLock { $0 } }
            #expect(waiting, "precondition: the writer is taken")
            hold.release.signal()
            try await Task.sleep(for: .seconds(1))
            #expect(try w.row(Self.neighbour, in: inbox) == nil, "precondition: the page isn't stored yet")
            letGo.signal()
            let rejected = try await read.value
            #expect(!rejected, "precondition: the move was read")
            await load.value
            #expect(try w.row(Self.neighbour, in: inbox) != nil, "precondition: the page was stored")
            #expect(try w.row(Self.old, in: inbox) == nil)
        }
    }

    // MARK: - A page is remembered only while it is on its way

    enum Loader: String, CaseIterable, Sendable { case walk, scroll }
    enum End: String, CaseIterable, Sendable { case done, listFails, cancelled }

    @Test("A page is forgotten when it ends", arguments: Loader.allCases, End.allCases)
    func forgottenAtItsEnd(loader: Loader, end: End) async throws {
        try await Self.withGmail { w, engine in
            let inbox = w.inbox
            let account = try w.account()
            #expect(OpenOlderMailPage.openCountForTesting(folderId: inbox.id) == 0, "precondition: no page is on its way")
            let hold = end == .listFails ? nil : w.server.holdNextGetAnswer(providerMessageId: Self.neighbour)
            if end == .listFails { w.server.failListings(status: 403) }
            let load = Task {
                switch loader {
                case .walk: _ = await engine.runBackfillWalk(account: account)
                case .scroll: _ = try? await engine.fetchOlderMessages(folders: [inbox])
                }
            }
            if let hold {
                let arrived = await Self.reached(hold)
                #expect(arrived, "precondition: the page is under way")
                #expect(OpenOlderMailPage.openCountForTesting(folderId: inbox.id) == 1)
                if end == .cancelled { load.cancel() }
                hold.release.signal()
            }
            await load.value
            if end == .listFails { #expect(w.server.listingFailuresServedCount() > 0, "precondition: the list failed") }
            if end == .done { #expect(try w.row(Self.neighbour, in: inbox) != nil, "precondition: the page was stored") }
            #expect(OpenOlderMailPage.openCountForTesting(folderId: inbox.id) == 0)
        }
    }

    @Test("A page notes only what is said of its own folder, and an email that came back is off its list again")
    func whatAPageNotes() {
        let page = OpenOlderMailPage.begin(folderId: "page-test:INBOX")
        let second = OpenOlderMailPage.begin(folderId: "page-test:INBOX")
        let other = OpenOlderMailPage.begin(folderId: "page-test:Label_1")
        defer { for open in [page, second, other] { open.close() } }
        OpenOlderMailPage.note(folderId: "page-test:INBOX", gone: ["a", "b"], present: ["c"])
        #expect(page.emailsGone == ["a", "b"])
        #expect(second.emailsGone == ["a", "b"])
        #expect(other.emailsGone.isEmpty)
        second.close()
        OpenOlderMailPage.note(folderId: "page-test:INBOX", gone: ["d"], present: ["a"])
        #expect(page.emailsGone == ["b", "d"])
        #expect(second.emailsGone == ["a", "b"], "a page that ended hears nothing more")
    }

    enum Applied: String, CaseIterable, Sendable { case plain, addressGeneration, folderBeingReset }

    /// The change pass's own write tells the pages, and only when it applies. A mail server's numbers
    /// (an address generation) have a guard of their own.
    @Test("What a change read took out of the folder reaches the folder's open page", arguments: Applied.allCases)
    func applyTellsThePage(applied: Applied) async throws {
        try await Self.withGmail { w, _ in
            let inboxId = w.inbox.id
            let page = OpenOlderMailPage.begin(folderId: inboxId)
            defer { page.close() }
            let changes = FolderChanges(folderId: inboxId, status: .tracked,
                                        addressEpoch: applied == .addressGeneration ? 7 : nil, removals: [Self.old])
            let rejected = try await w.pool.write { db in
                switch applied {
                case .plain: break
                case .addressGeneration:
                    try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 7 WHERE id = ?", arguments: [inboxId])
                case .folderBeingReset:
                    try db.execute(sql: "UPDATE folder SET uidValidityResetPendingAt = ? WHERE id = ?", arguments: [Date(), inboxId])
                }
                return try SyncEngine.applyFolderChanges(changes, db: db).rejected
            }
            #expect(rejected == (applied == .folderBeingReset))
            #expect(page.emailsGone == (applied == .plain ? [Self.old] : []))
            guard applied == .plain else { return }
            let back = FolderChanges(folderId: inboxId, status: .tracked, records: [ChangeRecord(messageId: Self.old)])
            _ = try await w.pool.write { db in try SyncEngine.applyFolderChanges(back, db: db) }
            #expect(page.emailsGone.isEmpty, "the email is back in the folder")
        }
    }

    // MARK: - Any timing

    /// Emails move away, back, to the Trash and out of the mailbox at random moments while the page that holds them loads,
    /// with change passes in between. After one last pass the Inbox holds what the server's Inbox holds.
    @Test("Gmail: whatever moves while a page loads, the Inbox ends as the server has it", arguments: UInt64(1)...12)
    func anyTiming(seed: UInt64) async throws {
        var random = SplitMix64(seed: seed)
        let ids = (1...8).map { "any-\($0)" }
        try await G.withWorld(seeds: ids.enumerated().map { G.seed($1, labels: ["INBOX"], date: G.daysAgo(200 + Double($0))) }) { w in
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = (path <> 'INBOX'), changeState = ? WHERE accountId = ?",
                               arguments: [FolderChangeState(tracking: true).encoded, w.accountId])
            }
            try await w.completedDelta()
            let engine = await Self.engine(w.accountId, w.provider)
            let account = try w.account(), inbox = w.inbox
            let last = w.server.holdNextGetAnswer(providerMessageId: ids.randomElement(using: &random)!)
            let scrolls = Bool.random(using: &random)
            let load = Task {
                if scrolls { _ = try? await engine.fetchOlderMessages(folders: [inbox]) } else { _ = await engine.runBackfillWalk(account: account) }
            }
            let arrived = await Self.reached(last)
            #expect(arrived, "precondition: the page is under way")
            var deleted = Set<String>()
            let releaseAt = Int.random(in: 0..<10, using: &random)
            for step in 0..<10 {
                if step == releaseAt { last.release.signal() }
                let id = ids.randomElement(using: &random)!
                if !deleted.contains(id) {
                    switch Int.random(in: 0..<5, using: &random) {
                    case 0, 1: w.server.applyLabelChange(providerMessageId: id, add: [G.userLabelId], remove: ["INBOX"])
                    case 2: w.server.applyLabelChange(providerMessageId: id, add: ["INBOX"], remove: [G.userLabelId, "TRASH"])
                    case 3: w.server.applyLabelChange(providerMessageId: id, add: ["TRASH"], remove: ["INBOX", G.userLabelId])
                    default: w.server.removeMessage(providerMessageId: id); deleted.insert(id)
                    }
                }
                if Bool.random(using: &random) { _ = try? await w.delta() }
                try await Task.sleep(for: .milliseconds(Int.random(in: 0...15, using: &random)))
            }
            await load.value
            await engine.remove(accountId: w.accountId)
            try await w.completedDelta()
            let shown = try await w.pool.read { db in
                Set(try MessageHeader.filter(Column("folderId") == inbox.id).fetchAll(db).map(\.messageId))
            }
            let served = Set(ids.filter { w.server.snapshot(providerMessageId: $0)?.labels.contains("INBOX") == true })
            #expect(shown == served, "seed \(seed)")
            #expect(OpenOlderMailPage.openCountForTesting(folderId: inbox.id) == 0)
        }
    }

    // MARK: - Outlook

    /// The same two emails on Outlook. Only the Inbox is still to be walked.
    private static func withOutlook(_ body: (O.World, SyncEngine) async throws -> Void) async throws {
        try await O.withWorld(seeds: [
            O.seed(old, in: O.inbox, daysAgo: 200), O.seed(neighbour, in: O.inbox, daysAgo: 201),
        ]) { w in
            try await w.baselineAll()
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = (path <> ?) WHERE accountId = ?",
                               arguments: [O.inbox, w.accountId])
            }
            #expect(try w.rowIds(in: w.inbox).isEmpty, "precondition: the phone doesn't hold the emails yet")
            let engine = await engine(w.accountId, w.provider)
            do { try await body(w, engine) } catch {
                await engine.remove(accountId: w.accountId)
                throw error
            }
            await engine.remove(accountId: w.accountId)
        }
    }

    /// The walk's Inbox page with the change and the change pass inside it.
    private static func outlookPage(_ w: O.World, _ engine: SyncEngine, _ what: Elsewhere, passInside: Bool = true) async throws {
        let hold = w.server.holdNextGetAnswer(providerMessageId: neighbour)
        let account = try w.account()
        let walk = Task { await engine.runBackfillWalk(account: account) }
        let arrived = await reached(hold)
        #expect(arrived, "precondition: the page is under way")
        let fetched = try await until { OutlookCatchUpTests.messageGets(w, old) > 0 }
        #expect(fetched, "precondition: the email itself is downloaded")
        // Its answer is on its way back; give the app time to take it in.
        try await Task.sleep(for: .milliseconds(200))
        switch what {
        case .moved: w.server.moveFromOtherClient(providerMessageId: old, to: O.archive)
        case .trashed: w.server.moveFromOtherClient(providerMessageId: old, to: O.trash)
        case .deleted: w.server.deleteFromOtherClient(providerMessageId: old)
        }
        if passInside { await pass(w) }
        hold.release.signal()
        _ = await walk.value
        #expect(try w.row(neighbour, in: w.inbox) != nil, "precondition: the page was stored")
        if !passInside { await pass(w) }
    }

    private static func pass(_ w: O.World) async {
        let read = try? await w.delta()
        #expect(read?.succeeded == true, "precondition: the change pass ran")
    }

    @Test("Outlook: the walk's page doesn't put the email back in its old folder", arguments: Elsewhere.allCases)
    func outlookWalk(what: Elsewhere) async throws {
        try await Self.withOutlook { w, engine in
            try await Self.outlookPage(w, engine, what)
            let inbox = try w.rowIds(in: w.inbox)
            #expect(inbox == [Self.neighbour])
            if what == .moved {
                let archive = try w.rowIds(in: w.archive)
                #expect(archive == w.server.messageIds(inFolder: O.archive), "the email stands in its new folder")
            }
        }
    }

    @Test("Outlook, control: a change pass after the page takes the email out of its old folder", arguments: Elsewhere.allCases)
    func outlookChangePassAfterThePage(what: Elsewhere) async throws {
        try await Self.withOutlook { w, engine in
            try await Self.outlookPage(w, engine, what, passInside: false)
            let inbox = try w.rowIds(in: w.inbox)
            #expect(inbox == [Self.neighbour])
        }
    }
}
