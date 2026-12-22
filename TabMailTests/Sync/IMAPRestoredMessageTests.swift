/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A message another client marks `\Deleted` and then un-deletes, while the
/// folder's older-mail walk is held (#984). The phone holds a listed folder from
/// the lowest UID its window listing named, so the message is shown again on the
/// next change read, with no wait for the walk. Driven through the real first
/// sync, change pass and catch-up against `FakeIMAPServer`, on a QRESYNC and on a
/// CONDSTORE-only server.
@Suite("IMAP restored message, older-mail walk held", .serialized, .processGlobalState)
struct IMAPRestoredMessageTests {
    typealias E = IMAPChangeEngineTests

    enum Mode: CaseIterable {
        case qresync, condstore
        var capabilities: [String] {
            self == .qresync ? E.qresync : FakeIMAPServer.defaultCapabilities + ["ENABLE", "CONDSTORE"]
        }
    }

    /// More than one window: UIDs from 1, the listing names only the newest
    /// `SyncConfig.syncMessageLimit`.
    static let extra = 10
    static let serverUIDs = Array(1...(SyncConfig.syncMessageLimit + extra))
    static let windowFloor = extra + 1

    static func account(_ w: E.World) throws -> Account {
        let id = w.account.id
        return try #require(try w.pool.read { db in try Account.fetchOne(db, key: id) })
    }

    static func pass(_ w: E.World) async throws {
        _ = try await w.engine.performChangePass(account: try account(w), provider: w.provider, inboxOnly: true)
    }

    /// A phone in Low Power Mode off power (the walk is held, the scans run),
    /// after its first full sync and first catch-up: the folder is tracked, its
    /// one whole-folder check is done, and the walk has not started.
    static func withListedFolder(
        _ name: String, _ mode: Mode, serverUIDs: [Int], localUIDs: [Int], emptyWhenListed: Bool = false,
        _ body: (E.World) async throws -> Void
    ) async throws {
        SyncEngine.backfillPowerStateForTesting.withLock {
            $0 = (fastSync: false, lowPowerMode: true, onPower: false, batteryLevel: 0.5)
        }
        defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
        try await E.withWorld("\(name)-\(mode)", capabilities: mode.capabilities, serverUIDs: serverUIDs, localUIDs: localUIDs) { w in
            if emptyWhenListed { w.server.setMessages([], in: E.path) }
            _ = try? await w.engine.sync(account: try account(w))
            _ = await w.engine.runCatchUpRun(account: try account(w), run: .snapshot(deadline: Date().addingTimeInterval(30)))
            await w.engine.resetBackfill(accountId: w.account.id)
            let folder = try w.folder()
            try #require(FolderChangeState(raw: folder.changeState).tracking, "setup: tracked, so it gets no more listings")
            try #require(IMAPCatchUpState.decode(folder.catchUpState)?.lastCompletedAt != nil, "setup: the catch-up completed")
            try #require(folder.backfillUidCursor == nil && !folder.backfillComplete, "setup: the walk has not started")
            try await body(w)
        }
    }

    static func deleteThenRestore(_ w: E.World, uid: Int) async throws {
        w.server.setFlags(["\\Deleted"], in: E.path, uid: uid)
        try await pass(w)
        let afterDelete = try w.uids()
        try #require(!afterDelete.contains(String(uid)), "setup: the deleted message left the device")
        w.server.setFlags([], in: E.path, uid: uid)
        try await pass(w)
    }

    @Test("Restored before the walk has started: shown again on the next pass", arguments: Mode.allCases)
    func beforeTheWalk(mode: Mode) async throws {
        let uid = Self.serverUIDs.last! - 1
        try await Self.withListedFolder("rst-start", mode, serverUIDs: Self.serverUIDs,
                                        localUIDs: Array(Self.serverUIDs.suffix(SyncConfig.syncMessageLimit))) { w in
            try await Self.deleteThenRestore(w, uid: uid)
            #expect(try w.uids().contains(String(uid)))
        }
    }

    /// The lowest message the phone holds: its removal moves the lowest held row
    /// above it, so a CONDSTORE read that asked only from that row up would not
    /// even ask about it.
    @Test("The lowest held message, restored before the walk has started: shown again", arguments: Mode.allCases)
    func lowestHeldMessage(mode: Mode) async throws {
        try await Self.withListedFolder("rst-lowest", mode, serverUIDs: Self.serverUIDs,
                                        localUIDs: Array(Self.serverUIDs.suffix(SyncConfig.syncMessageLimit))) { w in
            try await Self.deleteThenRestore(w, uid: Self.windowFloor)
            #expect(try w.uids().contains(String(Self.windowFloor)))
        }
    }

    @Test("Restored while the walk is held at its start position: shown again", arguments: Mode.allCases)
    func walkHeldAtItsStart(mode: Mode) async throws {
        let uid = Self.serverUIDs.last! - 1
        try await Self.withListedFolder("rst-held", mode, serverUIDs: Self.serverUIDs,
                                        localUIDs: Array(Self.serverUIDs.suffix(SyncConfig.syncMessageLimit))) { w in
            let folderId = w.folderId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillUidCursor = ? WHERE id = ?",
                               arguments: [Self.serverUIDs.last!, folderId])
            }
            try await Self.deleteThenRestore(w, uid: uid)
            #expect(try w.uids().contains(String(uid)))
        }
    }

    @Test("A folder empty when it was listed: a message that arrived, was deleted and restored is shown again", arguments: Mode.allCases)
    func emptyWhenListed(mode: Mode) async throws {
        try await Self.withListedFolder("rst-empty", mode, serverUIDs: [1, 2], localUIDs: [], emptyWhenListed: true) { w in
            w.server.setMessages([IMAPChangeReaderTests.message(3)], in: E.path)
            try await Self.pass(w)
            try #require(try w.uids() == ["3"], "setup: it arrived")
            try await Self.deleteThenRestore(w, uid: 3)
            #expect(try w.uids() == ["3"])
        }
    }

    /// Older mail stays the walk's to download: a change below the window
    /// listing's lowest UID brings nothing in and asks for no message.
    @Test("A change below the listed window is left to the walk: nothing fetched, nothing inserted", arguments: Mode.allCases)
    func belowTheWindow(mode: Mode) async throws {
        try await Self.withListedFolder("rst-below", mode, serverUIDs: Self.serverUIDs,
                                        localUIDs: Array(Self.serverUIDs.suffix(SyncConfig.syncMessageLimit))) { w in
            let held = try w.uids()
            w.server.setFlags(["\\Seen"], in: E.path, uid: Self.windowFloor - 1)
            let start = w.server.recordedCommands().count
            try await Self.pass(w)
            let sent = w.server.recordedCommands().dropFirst(start).map { $0.uppercased() }
            let selects = sent.filter { $0.contains("SELECT") }
            #expect(!selects.isEmpty, "setup: the pass read the folder")
            let messageFetches = sent.filter { $0.contains("UID FETCH") && !$0.contains("CHANGEDSINCE") }
            #expect(messageFetches.isEmpty, "\(messageFetches)")
            #expect(try w.uids() == held)
        }
    }

    // MARK: - What the engine tells the reader

    static func listedFrom(
        catchUpState: String?, tracking: Bool, epoch: Int? = E.epoch, walkComplete: Bool = false
    ) -> Int? {
        var folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "a")
        folder.lastKnownUidValidity = epoch
        folder.catchUpState = catchUpState
        folder.changeState = FolderChangeState(tracking: tracking).encoded
        folder.backfillComplete = walkComplete
        return SyncEngine.changeFolder(folder, isSynced: true).listedFrom
    }

    @Test("The listed range: the window floor of the folder's epoch; the whole folder when a finished listing named nothing; none when never listed")
    func listedRange() {
        let floor = #"{"windowFloor":{"uid":11,"epoch":\#(E.epoch)}}"#
        let otherEpoch = #"{"windowFloor":{"uid":11,"epoch":\#(E.epoch + 1)}}"#
        #expect(Self.listedFrom(catchUpState: floor, tracking: true) == 11)
        #expect(Self.listedFrom(catchUpState: floor, tracking: false) == 11, "a listing named it, whatever covers the folder now")
        #expect(Self.listedFrom(catchUpState: nil, tracking: true) == 1, "listed, and empty then: all its mail came later")
        #expect(Self.listedFrom(catchUpState: nil, tracking: false) == nil, "never listed: a folder outside the synced set")
        #expect(Self.listedFrom(catchUpState: otherEpoch, tracking: false) == nil, "a floor of another numbering is not this folder's")
        #expect(Self.listedFrom(catchUpState: floor, tracking: true, epoch: nil) == nil, "no numbering known")
    }
}
