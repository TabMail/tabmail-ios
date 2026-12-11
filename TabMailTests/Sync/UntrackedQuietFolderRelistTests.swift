/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// An untracked IMAP folder nothing changed in is listed once, then left alone:
/// a second change pass reads its STATUS and sends no listing, on every server
/// shape that leaves the folder untracked (#1893).
@Suite("A quiet untracked folder is not listed again", .serialized)
struct UntrackedQuietFolderRelistTests {
    private typealias E = IMAPChangeEngineTests

    /// The server shapes that leave every folder untracked (no change reader).
    /// - `enableNotAcknowledged`: CONDSTORE and ENABLE advertised, ENABLE
    ///   CONDSTORE answered with an empty `* ENABLED`.
    /// - `noUidPlus`: CONDSTORE and ENABLE advertised and acknowledged, no UIDPLUS.
    static let shapes = ["enableNotAcknowledged", "noUidPlus"]

    static func capabilities(_ shape: String) -> [String] {
        let base = FakeIMAPServer.defaultCapabilities + ["ENABLE", "CONDSTORE"]
        return shape == "noUidPlus" ? base.filter { $0 != "UIDPLUS" } : base
    }

    @Test("A second change pass over a quiet untracked folder lists nothing", arguments: shapes)
    func quietFolderIsListedOnce(_ shape: String) async throws {
        try await E.withWorld("quiet-relist-\(shape)", capabilities: Self.capabilities(shape),
                              serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3]) { w in
            if shape == "enableNotAcknowledged" { w.server.setIgnoresEnableCondStore(true) }
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let first = try w.folder()
            #expect(first.changeCursor == nil, "precondition: the folder is untracked")
            let start = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let fetches = w.server.recordedCommands().dropFirst(start).filter { $0.uppercased().contains("FETCH") }
            let stored = try w.folder().lastKnownHighestModSeq
            #expect(fetches.isEmpty, "nothing changed, yet the folder was listed again (stored MODSEQ \(String(describing: stored))): \(Array(fetches))")
            #expect(try w.uids() == ["1", "2", "3"])
        }
    }

    /// The case the "server reports a MODSEQ, none stored" rule exists for (#755):
    /// a read mark set elsewhere changes no count and no UIDNEXT, only MODSEQ.
    @Test("A flag changed elsewhere is read on the next pass, and the pass after lists nothing", arguments: shapes)
    func flagOnlyChangeIsReadOnce(_ shape: String) async throws {
        try await E.withWorld("quiet-flag-\(shape)", capabilities: Self.capabilities(shape),
                              serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3]) { w in
            if shape == "enableNotAcknowledged" { w.server.setIgnoresEnableCondStore(true) }
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            #expect(try Self.isRead(w, uid: 2) == false, "precondition: unread before the change")

            w.server.setFlags(["\\Seen"], in: E.path, uid: 2)
            let start = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let fetches = w.server.recordedCommands().dropFirst(start).filter { $0.uppercased().contains("FETCH") }
            #expect(!fetches.isEmpty, "a flag-only change was not read")
            #expect(try Self.isRead(w, uid: 2) == true, "the read mark set elsewhere is not shown")

            let again = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let more = w.server.recordedCommands().dropFirst(again).filter { $0.uppercased().contains("FETCH") }
            #expect(more.isEmpty, "the folder was listed again after the change was read: \(Array(more))")
        }
    }

    /// The full sync skips a non-inbox folder whose MODSEQ, count and UIDNEXT all
    /// equal what its last listing stored (`shouldSkipFolderFetch`).
    @Test("A second full sync does not list an unchanged folder on a server that does not acknowledge ENABLE CONDSTORE")
    func fullSyncSkipsAnUnchangedFolder() async throws {
        try await E.withWorld("quiet-fullsync", capabilities: Self.capabilities("enableNotAcknowledged"),
                              serverUIDs: [1], localUIDs: [1], withArchive: true) { w in
            w.server.setIgnoresEnableCondStore(true)
            let first = try await w.engine.fullSync(account: w.account, provider: w.provider)
            let archiveId = "\(w.account.id):\(E.archivePath)"
            #expect(first.listedFolderIds.contains(archiveId), "precondition: the first full sync lists the archive")
            let second = try await w.engine.fullSync(account: w.account, provider: w.provider)
            #expect(!second.listedFolderIds.contains(archiveId), "an unchanged archive was listed again")
        }
    }

    private static func isRead(_ w: E.World, uid: Int) throws -> Bool? {
        let folderId = w.folderId
        return try w.pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT isRead FROM messageHeader WHERE folderId = ? AND messageId = ?",
                              arguments: [folderId, "\(uid)"])
        }
    }
}

/// What a proven listing stores as the folder's MODSEQ (`SyncEngine.countersToStore`).
@Suite("A listing without its own MODSEQ stores the STATUS one from before it")
struct ListingCountersToStoreTests {
    static let epoch: UInt32 = 61_200

    @Test("The listing's own MODSEQ wins; without one, the STATUS one under the same UIDVALIDITY; otherwise none")
    func whichModSeqIsStored() throws {
        let status = try #require(StatusModSeq(highestModSeq: 500, uidValidity: Int(Self.epoch)))
        let own = ListingCounters(messageCount: 3, uidNext: 4, highestModSeq: 700)
        let none = ListingCounters(messageCount: 3, uidNext: 4, highestModSeq: nil)

        let keepsOwn = SyncEngine.countersToStore(own, statusBefore: status, listingEpoch: Self.epoch)
        #expect(keepsOwn == own)
        let takesStatus = SyncEngine.countersToStore(none, statusBefore: status, listingEpoch: Self.epoch)
        #expect(takesStatus == ListingCounters(messageCount: 3, uidNext: 4, highestModSeq: 500))
        let otherEpoch = SyncEngine.countersToStore(none, statusBefore: status, listingEpoch: Self.epoch + 1)
        #expect(otherEpoch == none, "a MODSEQ under another UIDVALIDITY means nothing")
        let unknownEpoch = SyncEngine.countersToStore(none, statusBefore: status, listingEpoch: nil)
        #expect(unknownEpoch == none)
        let noStatus = SyncEngine.countersToStore(none, statusBefore: nil, listingEpoch: Self.epoch)
        #expect(noStatus == none)
    }

    @Test("A STATUS MODSEQ or UIDVALIDITY that is absent or 0 gives no value")
    func unknownValuesGiveNone() {
        #expect(StatusModSeq(highestModSeq: 0, uidValidity: 61_200) == nil, "NOMODSEQ reports 0")
        #expect(StatusModSeq(highestModSeq: nil, uidValidity: 61_200) == nil)
        #expect(StatusModSeq(highestModSeq: 5, uidValidity: 0) == nil)
        #expect(StatusModSeq(highestModSeq: 5, uidValidity: nil) == nil)
        #expect(StatusModSeq(highestModSeq: 5, uidValidity: 61_200) != nil)
    }
}
