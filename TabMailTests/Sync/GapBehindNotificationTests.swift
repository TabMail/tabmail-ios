/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #1261: more than one window of email arrives on a server without change
/// tracking, and the notification extension stores the newest before the user
/// returns. The return must bring all of it. Everything runs through the app's
/// own steps: the extension's fetch and store, the hand-over, the return's sync
/// run and the worker that run starts.
@Suite("New mail behind a notification", .serialized, .processGlobalState)
struct GapBehindNotificationTests {
    typealias F = FollowedFolderIMAPTests

    static let held = Array(1...20)
    static let after = Array(1...120)

    static func missing(_ w: F.World) throws -> [Int] {
        let id = "\(w.accountId):INBOX"
        let rows = try w.pool.read { db in
            try String.fetchAll(db, sql: "SELECT messageId FROM messageHeader WHERE folderId = ?", arguments: [id])
        }
        return Set(after).subtracting(rows.compactMap(Int.init)).sorted()
    }

    /// The worker the sync run started has ended by itself.
    static func workerEnds(_ w: F.World) async throws {
        let engine = await AccountManager.shared.syncEngine
        let deadline = Date().addingTimeInterval(60)
        try await Task.sleep(for: .milliseconds(300))
        while await engine.headerBackfillTasks[w.accountId] != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await engine.headerBackfillTasks[w.accountId] == nil, "setup: the worker ended")
        await w.settle()
    }

    /// The user returns to the app: the hand-over, then the return's sync run.
    static func comeBack(_ w: F.World, staging: String?) async throws {
        if let staging { await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: staging) }
        let run = await AccountManager.shared.foregroundPollRun()
        #expect(!run.failed, "setup: the return's run read the account")
        try await workerEnds(w)
    }

    /// The extension's own fetch over the wire and its own store step.
    static func notify(_ w: F.World, uid: Int, dir: URL) async throws -> String {
        let message = try #require(await NSEIMAPConnection.fetchFromPlainTextTestServer(
            accountId: w.accountId, host: "127.0.0.1", port: w.server.port, username: w.server.username,
            password: w.server.password, rfc822MessageId: "followed-\(uid)@example.com")).metadata
        #expect(message.messageId == "\(uid)")
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let staging = try #require(NSEStagingDB.open(path: path))
        let account = try w.account()
        NSEStagingDB.stageHeader(db: staging, accountId: w.accountId, accountEmail: account.emailAddress,
                                 provider: "imap_new_mail", message: message, historyId: nil)
        try staging.close()
        return path
    }

    static func moveLastCheckBack(_ w: F.World, by seconds: TimeInterval) async throws {
        let id = "\(w.accountId):INBOX"
        let folder = try w.folder(id)
        var state = try #require(IMAPCatchUpState.decode(folder.catchUpState))
        state.lastCompletedAt = Date().addingTimeInterval(-seconds)
        let raw = try #require(state.encoded())
        try await w.pool.write { db in
            try db.execute(sql: "UPDATE folder SET catchUpState = ? WHERE id = ?", arguments: [raw, id])
        }
    }

    /// How many older-mail checks of the whole Inbox started since `index`: the
    /// first flags-only range of each one begins at UID 1.
    static func wholeChecks(_ w: F.World, since index: Int) -> Int {
        w.server.recordedCommandsWithMailbox().dropFirst(index).filter { sent in
            let command = sent.command.uppercased()
            return sent.mailbox == "INBOX" && command.hasPrefix("UID FETCH 1:") && command.contains("FLAGS")
                && !command.contains("ENVELOPE")
        }.count
    }

    /// The Inbox holds `held`, listed and checked once, as an earlier session left it. Then `body` runs.
    @MainActor
    static func withInbox(_ name: String, _ kind: F.Server = .plain, held: [Int] = held,
                          _ body: (F.World, URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await F.withWorld(name, kind) { w in
            let inbox = w.inboxId
            w.server.setMessages(held.map { F.message($0) }, in: "INBOX")
            try await w.pool.write { db in
                try db.execute(sql: "DELETE FROM messageHeader WHERE folderId = ?", arguments: [inbox])
            }
            try await comeBack(w, staging: nil)
            #expect(try missing(w) == after.filter { !held.contains($0) }, "setup: the \(held.count) are held")
            let state = try #require(IMAPCatchUpState.decode(try w.folder(inbox).catchUpState))
            #expect(state.lastCompletedAt != nil && state.listing == nil, "setup: the Inbox was checked once")
            #expect(try w.folder(inbox).lastKnownUidNext == (held.last ?? 0) + 1, "setup: the listing stored the next number")
            try await body(w, dir)
        }
    }

    @Test("After more than one window of new mail, the return brings all of it with one whole check, whether a notification stored the newest or not, and whether the Inbox was empty before",
          arguments: [true, false], [held, []])
    @MainActor
    func theReturnBringsAll(notified: Bool, held: [Int]) async throws {
        try await Self.withInbox("gap-\(notified)-\(held.count)", held: held) { w, dir in
            w.server.setMessages(Self.after.map { F.message($0) }, in: "INBOX")
            let staging = notified ? try await Self.notify(w, uid: 120, dir: dir) : nil
            let start = w.server.recordedCommandsWithMailbox().count
            try await Self.comeBack(w, staging: staging)
            let left = try Self.missing(w)
            #expect(left.isEmpty, "missing after the return: \(left)")
            #expect(Self.wholeChecks(w, since: start) == 1, "one whole check fills the gap")

            let settled = w.server.recordedCommandsWithMailbox().count
            try await Self.comeBack(w, staging: nil)
            #expect(Self.wholeChecks(w, since: settled) == 0, "the next return starts no check")
        }
    }

    @Test("New mail that the window reaches starts no whole check", arguments: [true, false])
    @MainActor
    func noGapNoCheck(notified: Bool) async throws {
        try await Self.withInbox("reach-\(notified)") { w, dir in
            // The window's 50: its lowest is the first new one.
            w.server.setMessages((1...70).map { F.message($0) }, in: "INBOX")
            let staging = notified ? try await Self.notify(w, uid: 70, dir: dir) : nil
            let start = w.server.recordedCommandsWithMailbox().count
            try await Self.comeBack(w, staging: staging)
            #expect(try Self.missing(w) == Array(71...120), "the 70 are held")
            #expect(Self.wholeChecks(w, since: start) == 0)
        }
    }

    @Test("A listing that proves nothing stores no next number, so the next one still sees the gap")
    @MainActor
    func anUnprovenListingHidesNoGap() async throws {
        try await Self.withInbox("halfway") { w, dir in
            w.server.setMessages(Self.after.map { F.message($0) }, in: "INBOX")
            let staging = try await Self.notify(w, uid: 120, dir: dir)
            // The server leaves out every new record but the newest one's: the window is short.
            w.server.suppressFetchRecord(in: "INBOX", uids: Set(21...119))
            await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: staging)
            _ = await AccountManager.shared.foregroundPollRun()
            try await Self.workerEnds(w)
            #expect(try w.folder(w.inboxId).lastKnownUidNext == 21, "the short listing stored no next number")
            #expect(try Self.missing(w) == Array(21...119), "setup: only the announced email is there")

            w.server.suppressFetchRecord(in: "INBOX", uids: [])
            try await Self.comeBack(w, staging: nil)
            let left = try Self.missing(w)
            #expect(left.isEmpty, "missing: \(left)")
            #expect(try w.folder(w.inboxId).lastKnownUidNext == 121)
        }
    }

    @Test("After the server renumbers the folder, the old numbering's next number hides nothing")
    @MainActor
    func renumbered() async throws {
        try await Self.withInbox("renumbered") { w, _ in
            // The old numbering's next number lies far above the new numbers.
            let inbox = w.inboxId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET lastKnownUidNext = 5000 WHERE id = ?", arguments: [inbox])
            }
            w.server.setMessages(Self.after.map { F.message($0, id: "renumbered-\($0)") }, in: "INBOX")
            w.server.setUidValidity(F.epoch + 1, for: "INBOX")
            for _ in 0..<2 {
                try await Self.comeBack(w, staging: nil)
                await AccountManager.shared.clearRecentlyCompletedForTesting()
            }
            let folder = try w.folder(inbox)
            #expect(folder.lastKnownUidValidity == F.epoch + 1 && folder.uidValidityResetPendingAt == nil, "setup: the reset ran")
            #expect(folder.lastKnownUidNext == 121, "the number is the new numbering's")
            let left = try Self.missing(w)
            #expect(left.isEmpty, "missing: \(left)")
        }
    }

    // MARK: - The server stops offering change tracking (#1264)

    /// The Inbox is tracked. Then the server's sessions offer no change tracking any more, and `body` runs.
    @MainActor
    private static func withTrackingLost(_ name: String, _ body: (F.World, URL) async throws -> Void) async throws {
        try await withInbox(name, .qresync) { w, dir in
            try await comeBack(w, staging: nil)
            let tracked = try w.folder(w.inboxId)
            #expect(tracked.changeCursor != nil && FolderChangeState(raw: tracked.changeState).tracking, "setup: the Inbox is tracked")
            w.server.setCapabilities(FakeIMAPServer.defaultCapabilities)
            await AccountManager.shared.markAllProvidersDirty(reason: "test: away")
            try await body(w, dir)
        }
    }

    @Test("The server stopped offering change tracking while new mail came: the return still brings all of it", arguments: [true, false])
    @MainActor
    func trackingLostWithNewMail(notified: Bool) async throws {
        try await Self.withTrackingLost("lost-new-\(notified)") { w, dir in
            w.server.setMessages(Self.after.map { F.message($0) }, in: "INBOX")
            let staging = notified ? try await Self.notify(w, uid: 120, dir: dir) : nil
            try await Self.comeBack(w, staging: staging)
            let left = try Self.missing(w)
            #expect(left.isEmpty, "missing after the return: \(left)")
            #expect(try w.folder(w.inboxId).changeCursor != nil, "the bookmark is kept for when tracking is back")

            let settled = w.server.recordedCommandsWithMailbox().count
            try await Self.comeBack(w, staging: nil)
            try await Self.comeBack(w, staging: nil)
            #expect(Self.wholeChecks(w, since: settled) == 0, "the next returns start no check")
        }
    }

    @Test("The server stopped offering change tracking: a star set elsewhere on an older email shows with the daily check, one a day")
    @MainActor
    func trackingLostDailyCheck() async throws {
        try await Self.withTrackingLost("lost-star") { w, _ in
            // Below the newest 50, which every listing reads anyway.
            w.server.setMessages(Self.after.map { F.message($0) }, in: "INBOX")
            try await Self.comeBack(w, staging: nil)
            await AccountManager.shared.clearRecentlyCompletedForTesting()
            #expect(try !w.row(uid: 5, in: w.inboxId).isFlagged, "setup: no star yet")
            w.server.setFlags(["\\Flagged"], in: "INBOX", uid: 5)
            try await Self.comeBack(w, staging: nil)
            #expect(try !w.row(uid: 5, in: w.inboxId).isFlagged, "control: nothing else brings it")

            let start = w.server.recordedCommandsWithMailbox().count
            try await Self.moveLastCheckBack(w, by: SyncConfig.catchUpFullCheckIntervalSeconds + 60)
            try await Self.comeBack(w, staging: nil)
            #expect(try w.row(uid: 5, in: w.inboxId).isFlagged, "the daily check brings the star")
            try await Self.comeBack(w, staging: nil)
            #expect(Self.wholeChecks(w, since: start) == 1, "one check that day")
        }
    }
}

/// The IMAP provider's own rule, row by row (`IMAPProvider.listingMayLeaveGap`).
@Suite("When an IMAP listing may leave a gap")
struct IMAPListingGapRuleTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        var listed: [String] = ["71", "120"]
        var storedNext: Int?
        var newestHeld: Int?
        var isTracked = false
        var isOwed = false
        let mayLeaveGap: Bool
        var testDescription: String { name }
    }

    static let rows = [
        Row(name: "the window ends above the stored next number", storedNext: 21, newestHeld: 120, mayLeaveGap: true),
        Row(name: "the window starts at the stored next number", storedNext: 71, newestHeld: 120, mayLeaveGap: false),
        Row(name: "one number between the two", storedNext: 70, newestHeld: 120, mayLeaveGap: true),
        Row(name: "the folder was empty at the last listing", storedNext: 1, newestHeld: nil, mayLeaveGap: true),
        Row(name: "nothing stored: the newest held one decides, a gap", newestHeld: 20, mayLeaveGap: true),
        Row(name: "nothing stored: the newest held one decides, none", newestHeld: 70, mayLeaveGap: false),
        Row(name: "never listed and nothing held", mayLeaveGap: false),
        Row(name: "tracked: its stored number is old", storedNext: 21, newestHeld: 120, isTracked: true, mayLeaveGap: false),
        Row(name: "tracked: above the newest held one", storedNext: 200, newestHeld: 20, isTracked: true, mayLeaveGap: true),
        Row(name: "tracked but owed a check: as untracked", storedNext: 21, newestHeld: 120, isTracked: true, isOwed: true, mayLeaveGap: true),
        Row(name: "nothing listed", listed: [], storedNext: 21, newestHeld: 20, mayLeaveGap: false),
    ]

    static func info(_ id: String) -> MessageHeaderInfo {
        MessageHeaderInfo(
            messageId: id, rfc822MessageId: "\(id)@example.com", inReplyTo: nil, references: [],
            threadId: nil, subject: "gap \(id)", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com",
            cc: "", bcc: "", replyTo: nil,
            date: Date(timeIntervalSinceNow: -86_400), snippet: "gap",
            isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil)
    }

    static func folder(_ row: Row) -> Folder {
        var folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "gap-rule")
        folder.lastKnownUidNext = row.storedNext
        if row.isTracked { folder.changeCursor = IMAPChangeCursor(uidValidity: 7, highestModSeq: 5, uidNext: 21, messageCount: 20).encoded }
        if row.isOwed {
            var state = FolderChangeState()
            state.selfHealOwed = 1
            folder.changeState = state.encoded
        }
        return folder
    }

    @Test("Each case", arguments: rows)
    func rule(_ row: Row) throws {
        let provider = IMAPProvider(host: "127.0.0.1", port: 1, username: "u", password: "p", smtpHost: "127.0.0.1", smtpPort: 1)
        let answer = provider.listingMayLeaveGap(row.listed.map(Self.info), before: Self.folder(row), newestHeldId: { row.newestHeld })
        #expect(answer == row.mayLeaveGap)
    }

    @Test("A provider that says nothing about it leaves no gap, and the newest held message is not even read")
    func theDefault() {
        let provider = MockEmailProvider()
        var asked = 0
        let answer = provider.listingMayLeaveGap(
            [Self.info("71")], before: Self.folder(Self.rows[0]), newestHeldId: { asked += 1; return 20 })
        #expect(!answer)
        #expect(asked == 0)
    }
}
