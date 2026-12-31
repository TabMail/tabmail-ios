/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

// MARK: - The change pass (ADR-IOS-111)
//
// One provider-blind pass: build the request once, ask the provider what changed
// (`EmailProvider.fetchChanges`), apply the answer with one generic apply
// (`SyncEngineChangesApply.swift`), then store the bookmark. Nothing in this file
// knows which provider it talks to: no cast to a concrete provider and no test of
// the account's provider (source fence in `ChangeSeamFenceTests`).
//
// Order of one pass:
// 1. the request, when the pass's turn starts: every folder of the account with
//    its own bookmark, the scope, the network and the read budget, which ends
//    early enough for what is read to be applied before the caller's deadline
//    (`changeReadEnd`); a turn with no budget left reads nothing and keeps every
//    bookmark;
// 2. the read;
// 3. a refused account bookmark: one transaction clears it, marks every folder
//    untracked, marks a lapse for the catch-up and makes the full sync due; then
//    the SAME pass reads again without a bookmark, for a candidate taken before
//    its listings. A refused FOLDER bookmark touches that folder only, in its own
//    transaction (step 5);
// 4. the folder list (one transaction);
// 5. one write transaction per folder (shields read inside it), with the
//    folder's own bookmark;
// 6. reply-parent notifications, search, body queue, unread recount;
// 7. the account bookmark, last, in its own transaction (a crash before it
//    replays the same changes, which the apply takes idempotently);
// 8. with what is left of the read budget, the messages noted on the folders'
//    re-read lists, a group at a time (`rereadNotedMessages`, #917), so new mail
//    never waits for them.
// A candidate bookmark (`.candidate`) is not stored here: the foreground pass
// stores it after its listings (`commitChangeBaseline`); a folder the full sync
// dropped stays untracked and the full sync stays due, so the next foreground
// pass lists it.

/// The engine-owned, provider-blind change state of one folder
/// (`Folder.changeState`). Message ids only (ADR-004).
struct FolderChangeState: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var v: Int = FolderChangeState.currentVersion
    /// The provider's change bookmark covers this folder: the full sync's window
    /// listing skips it. Turned on only after a window listing that finished in
    /// a pass whose read covered the folder; turned off by a refusal.
    var tracking: Bool = false
    /// Message ids a change was declined for under the user's own action, read
    /// again on later passes, in turn (`SyncEngine.rereadNotedMessages`), until the
    /// change applies. No limit: every id is kept (#917).
    var recheck: [String] = []
    /// How many moves retired without proof have left this folder possibly
    /// wrong since its last clean older-mail check (`MessageHeaderRekey.finishMove`,
    /// ADR-IOS-111 exit rule), whether or not it held a bookmark then. While it is
    /// above zero the folder is not tracked, and the catch-up lists it (each
    /// mark is a lapse), loading every message the server holds in the held
    /// range that no row holds, by UID (#1062). The window listing reaches only
    /// the newest messages, so one the move left in the folder below it would
    /// otherwise stay missing. Cleared by the catch-up apply when a clean listing
    /// that started at or after `selfHealLapse` completes.
    /// *Superseded (#1062):* "While it is above zero the folder gets ONE self-heal
    /// pass at each full sync (`healFoldersAfterAnUnprovenMove`) [...] a pass
    /// clears it only when no retirement was added while the pass ran."
    /// Its second writer (#983): an untracked read reporting the folder's
    /// older mail uncovered (`UntrackedObservation.olderMailUncovered`) owes a bookmarked
    /// folder one check, at most once at a time and with no lapse marked
    /// (`selfHealLapse` nil), so the catch-up lists it on the untracked schedule.
    var selfHealOwed: Int = 0

    /// The folder's catch-up lapse count right after the last owed mark (0 when
    /// its catch-up state was NULL: its first listing starts after the mark). A
    /// listing that started at a lower count began before the mark and does not
    /// clear it.
    var selfHealLapse: Int?

    /// The full sync's listing is due for this folder whatever its counters say.
    /// Set by a count check (phase 2) that did not finish (a failed SEARCH, or a
    /// ghost a shield protects), by a listing that proved nothing, by a folder
    /// holding more rows than the server counts (#755), and by the catch-up when
    /// its clean listing clears what a folder was owed after an unproven move
    /// (#1062), so the next full sync lists it and it can be tracked again.
    /// Only a phase 2 that finishes clears it, before that pass's
    /// `commitChangeBaseline`, which leaves a folder still due untracked.
    var listingDue: Bool = false

    /// Who set `listingDue` last: a fresh token on every mark. A count check
    /// clears the bit only while the token is still the one its own mark wrote,
    /// so an older check landing after a newer listing marked the folder never
    /// clears the newer mark (#755). Nil when not due.
    var listingDueToken: String?

    /// Mark the listing due under a fresh token, returned for the clear.
    @discardableResult
    mutating func markListingDue() -> String {
        let token = UUID().uuidString
        listingDue = true
        listingDueToken = token
        return token
    }

    /// Clear the listing-due bit only when `token` is still the last mark's.
    mutating func clearListingDue(ifMarkedBy token: String) {
        guard listingDueToken == token else { return }
        listingDue = false
        listingDueToken = nil
    }

    /// The folder is owed a self-heal pass before it is tracked again.
    var selfHealDue: Bool { selfHealOwed > 0 }

    init(tracking: Bool = false, recheck: [String] = []) {
        self.tracking = tracking
        self.recheck = recheck
    }

    private enum CodingKeys: String, CodingKey { case v, tracking, recheck, selfHealOwed, selfHealLapse, listingDue, listingDueToken }

    /// `selfHealOwed` is absent from a state stored before it existed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decode(Int.self, forKey: .v)
        tracking = try container.decode(Bool.self, forKey: .tracking)
        recheck = try container.decode([String].self, forKey: .recheck)
        selfHealOwed = try container.decodeIfPresent(Int.self, forKey: .selfHealOwed) ?? 0
        selfHealLapse = try container.decodeIfPresent(Int.self, forKey: .selfHealLapse)
        listingDue = try container.decodeIfPresent(Bool.self, forKey: .listingDue) ?? false
        listingDueToken = try container.decodeIfPresent(String.self, forKey: .listingDueToken)
    }

    /// The stored JSON; unreadable or absent = the untracked default.
    init(raw: String?) {
        guard let raw, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(FolderChangeState.self, from: data) else {
            self.init()
            return
        }
        self = decoded
    }

    /// The JSON to store; nil for the default (untracked, nothing to re-read,
    /// no self-heal due).
    var encoded: String? {
        guard tracking || !recheck.isEmpty || selfHealDue || listingDue,
              let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// What one change pass did, for the foreground pass that ran it.
struct ChangePassOutcome: Sendable {
    /// The pass ran through a change reader (false: the provider's remaining
    /// delta path, which still captures its cursor after the full sync).
    var fromReader = false
    /// The read completed: the account bookmark advanced, or needed no write.
    var succeeded = false
    /// The turn started with no read budget left: nothing was read.
    var outOfTime = false
    /// The read's time ended before any folder was read, and at least one was
    /// never asked (`FolderChanges.notAsked`): no mail was read, so the pass did
    /// not succeed (#2205).
    var readNoFolder = false
    /// Rows were written.
    var hadChanges = false
    /// A candidate bookmark, stored after the foreground pass's listings.
    var candidate: String?
    /// Folders the read covered (`.tracked` or `.baselineReady`).
    var trackableFolderIds: Set<String> = []
    /// The folders need a listing in this pass (a refusal, a candidate or a
    /// completed baseline).
    var needsListing = false
    /// The folder bookmark this pass left each folder with: the one its apply
    /// wrote or kept, or the one its read was issued with when nothing was
    /// applied. Present only for a folder that had one on either side (a folder
    /// of an account-wide reader never does); nil = this pass left it none.
    /// `commitChangeBaseline` tracks such a folder only while it still stores
    /// exactly this bookmark: one dropped since (an unproven move, ADR-IOS-111
    /// item 11) or never written is not tracked on the strength of this pass.
    var folderBookmarkLeft: [String: String?] = [:]
    /// The messages this read already asked the server about, by folder: the same
    /// pass does not read them again (`SyncEngine.rereadNotedMessages`).
    var askedIds: [String: Set<String>] = [:]
    /// The pass's request, when its listings come before its re-reads of the noted
    /// messages (`performChangePass(listsNext:)`).
    var rereadsLeft: ChangeRequest?
}

extension SyncEngine {

    /// Read and apply the provider's changes. Nil = the provider has no change
    /// reader; the caller keeps that provider's remaining change path.
    /// - Parameter request: the pass's request (`makeChangeRequest`), built once
    ///   in its turn before the read; its read end also bounds the pass's
    ///   turnover re-drive.
    /// - Parameter deadline: the caller's own deadline for the whole pass (its
    ///   timeout), or nil when the caller sets none. It is not account sync state.
    func readAndApplyChanges(
        account: Account, provider: any EmailProvider, request: ChangeRequest, deadline: Date? = nil, pass: UUID? = nil
    ) async throws -> ChangePassOutcome? {
        let accountId = account.id
        let outOfTime = !request.context.hasBudget()
        guard let firstRead = try await provider.fetchChanges(
            since: ChangeCursor(account: account.lastHistoryId), request: request) else { return nil }

        var changeSet = firstRead
        var refused = false
        if firstRead.isRefused {
            BackgroundSyncLogger.logDebug("[Sync] Change read refused for \(account.emailAddress) — re-listing in this pass")
            try await dbPool.write { db in try Self.applyChangeRefusal(accountId: accountId, db: db) }
            refused = true
            // The same pass reads again with no bookmark: the candidate is taken
            // BEFORE this pass's listings, so nothing made during them is lost.
            // The folder list was read already.
            let reread = ChangeRequest(
                folders: request.folders, scope: .inboxOnly, recheck: [:],
                context: request.context, localRows: request.localRows)
            if var again = try await provider.fetchChanges(since: ChangeCursor(account: nil), request: reread) {
                again.folderList = again.folderList ?? firstRead.folderList
                changeSet = again
            } else {
                changeSet = ChangeSet(account: .keep, folderList: firstRead.folderList, folders: [])
            }
        }
        var outcome = try await applyChangeSet(changeSet, account: account, request: request)
        outcome.needsListing = outcome.needsListing || refused
        for changes in changeSet.folders { outcome.askedIds[changes.folderId] = changes.askedIds }
        // Folders no bookmark can cover: listed here when they changed.
        for changes in changeSet.folders {
            guard case .untracked(let observation) = changes.status else { continue }
            switch try await refreshUntrackedFolder(
                folderId: changes.folderId, observation: observation, account: account, provider: provider,
                deadline: deadline, pass: pass) {
            case .listed: outcome.hadChanges = true
            // Recorded for this pass by `listFolder` (`unprovenListingPasses`),
            // so an error in a later folder cannot lose it.
            case .unproven: break
            case .notListed, .listingNotStarted: break
            }
        }
        outcome.outOfTime = outOfTime
        if outOfTime {
            BackgroundSyncLogger.logDebug("[Sync] Change read for \(account.emailAddress): no read budget left when the turn started — read nothing")
        }
        return outcome
    }

    /// The end of a pass's read budget, from the start of its turn: the smaller of
    /// `SyncConfig.changeReadBudgetSeconds` and the caller's deadline less one
    /// request's timeout and the apply margin (the arithmetic is beside the
    /// constants in `SyncConfig`). A request may start only before it, so the
    /// last one is given up by `deadline - changeReadApplyMarginSeconds` and what
    /// was read is applied before the caller stops waiting. At or before
    /// `turnStart` the pass reads nothing.
    nonisolated static func changeReadEnd(turnStart: Date, callerDeadline: Date?) -> Date {
        let cap = turnStart.addingTimeInterval(SyncConfig.changeReadBudgetSeconds)
        guard let callerDeadline else { return cap }
        let lastStart = callerDeadline.addingTimeInterval(
            -(SyncConfig.changeReadRequestTimeoutSeconds + SyncConfig.changeReadApplyMarginSeconds))
        return min(cap, lastStart)
    }

    /// Built ONCE when the pass's turn starts (snapshot rule). Its read end
    /// (`context.deadline`) is sampled after the folder snapshot, just before
    /// the first request, and is the one end of the pass's read budget: the
    /// pass's turnover re-drive starts reactions only before it (#1287).
    func makeChangeRequest(accountId: String, scope: ChangeScope, deadline: Date?) async throws -> ChangeRequest {
        let folders = try await storedFolders(accountId: accountId)
        let clock = changeReadClock
        let readEnd = Self.changeReadEnd(turnStart: clock(), callerDeadline: deadline)
        let synced = Set(syncableFoldersInOrder(folders).map(\.id))
        let context = ChangeContext(
            deadline: readEnd, clock: clock,
            onProgress: { count in
                guard count > 0 else { return }
                Task { @MainActor in
                    AccountManagerState.shared.setSyncPhase(.downloading(count), forAccount: accountId)
                }
            })
        return ChangeRequest(
            folders: folders.map { Self.changeFolder($0, isSynced: synced.contains($0.id)) },
            scope: scope, recheck: [:], context: context,
            localRows: SyncEngineCatchUpRowReader(pool: dbPool))
    }

    /// Every stored folder of the account.
    private func storedFolders(accountId: String) async throws -> [Folder] {
        try await dbPool.read { db in
            try Folder.filter(Column("accountId") == accountId).fetchAll(db)
        }
    }

    /// The pass's second step (#917): read the messages noted on the folders'
    /// re-read lists again, after the pass's new changes are stored and shown.
    /// `SyncConfig.changeRereadGroupSize` at a time, each group applied before the
    /// next, until none is left or
    /// - the pass's read budget ends (the one its own read had, so no pass is longer),
    ///   or the share of the mailbox's request limit that time allows is used
    ///   (`EmailProvider.changeRereadsPerSecond`);
    /// - other work waits for the account's turn (a new-mail follow-up, a folder the
    ///   user opened): it waits for one group at most;
    /// - a group gets no usable answer (throttled, offline).
    /// What is not read stays listed for the next pass. Each message is asked for
    /// once per pass, so one that keeps failing holds nothing back. A failure here
    /// never fails the pass, whose new changes and bookmark are stored. A push or
    /// background pass reads the Inbox's list only.
    /// - Returns: whether rows were written.
    func rereadNotedMessages(
        account: Account, provider: any EmailProvider, request: ChangeRequest, after read: ChangePassOutcome
    ) async throws -> Bool {
        let context = request.context
        guard context.hasBudget() else { return false }
        // Read after the pass's own read and its turnover reactions, which take
        // ids off the lists and may renumber a folder.
        let folders = try await storedFolders(accountId: account.id)
        var lists = folders.map { folder -> [String] in
            guard request.scope == .all || folder.role == .inbox else { return [] }
            let asked = read.askedIds[folder.id] ?? []
            return FolderChangeState(raw: folder.changeState).recheck.filter { !asked.contains($0) }
        }
        guard lists.contains(where: { !$0.isEmpty }) else { return false }
        if read.hadChanges {
            // The inbox reloads when the whole sync ends; new mail does not wait for this step.
            await MainActor.run { NotificationCenter.default.post(name: .inboxDataDidChange, object: nil) }
        }
        let synced = Set(syncableFoldersInOrder(folders).map(\.id))
        let named = folders.map { Self.changeFolder($0, isSynced: synced.contains($0.id)) }
        var wroteRows = false
        var left = type(of: provider).changeRereadsPerSecond
            .map { Int(min(($0 * context.secondsLeft).rounded(.down), Double(Int.max / 2))) } ?? Int.max
        while context.hasBudget(), !otherWorkWaitsForTurn(accountId: account.id) {
            let group = Self.nextRereads(lists, count: min(SyncConfig.changeRereadGroupSize, left))
            guard !group.isEmpty else { break }
            left -= group.count
            var recheck: [String: [String]] = [:]
            for index in folders.indices {
                let asked = lists[index].filter(group.contains)
                guard !asked.isEmpty else { continue }
                recheck[folders[index].id] = asked
                lists[index].removeAll(where: group.contains)
            }
            let step = ChangeRequest(
                folders: named, scope: .rereads, recheck: recheck, context: context, localRows: request.localRows)
            do {
                guard let answer = try await provider.fetchChanges(since: ChangeCursor(account: nil), request: step) else { break }
                let applied = try await applyChangeSet(answer, account: account, request: step)
                wroteRows = wroteRows || applied.hadChanges
                guard answer.folders.contains(where: { !$0.records.isEmpty || !$0.removals.isEmpty }) else { break }
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                BackgroundSyncLogger.logDebug("[Sync] Re-read of noted messages stopped for \(account.emailAddress): \(error)")
                break
            }
        }
        return wroteRows
    }

    /// The reader's view of one stored folder, for a pass's request
    /// (`makeChangeRequest`) and an other-folder run's (`readOtherFolders`, #1110).
    nonisolated static func changeFolder(_ folder: Folder, isSynced: Bool) -> ChangeFolder {
        ChangeFolder(
            id: folder.id, path: folder.path, role: folder.role, cursor: folder.changeCursor,
            isSynced: isSynced, heldSince: folder.oldestSyncedDate,
            addressEpoch: knownUidValidity(folder.lastKnownUidValidity),
            olderMailComplete: folder.backfillComplete, olderMailCursor: folder.backfillUidCursor,
            listedFrom: listedFrom(folder))
    }

    /// `ChangeFolder.listedFrom`: the window floor the folder's listings recorded in
    /// its epoch. With none, a tracked folder was empty when it was listed (tracking
    /// starts only after a finished window listing), so it is held whole; a folder
    /// not tracked may never have been listed, and nothing is claimed for it.
    private nonisolated static func listedFrom(_ folder: Folder) -> Int? {
        guard !folder.backfillComplete, let epoch = knownUidValidity(folder.lastKnownUidValidity) else { return nil }
        return CatchUpWindowFloor.read(folder.catchUpState, epoch: epoch)
            ?? (FolderChangeState(raw: folder.changeState).tracking ? 1 : nil)
    }

    /// The distinct ids one group reads again: the folders' lists taken in turn,
    /// position by position from the front, until `count` ids are chosen, so no
    /// folder's list starves another's. With the apply putting an id it keeps back
    /// again at the back of its list, every id gets its turn.
    nonisolated static func nextRereads(_ lists: [[String]], count: Int) -> Set<String> {
        var chosen = Set<String>()
        var position = 0
        while chosen.count < count, lists.contains(where: { $0.count > position }) {
            for list in lists where list.count > position {
                chosen.insert(list[position])
                if chosen.count == count { return chosen }
            }
            position += 1
        }
        return chosen
    }

    /// The account refusal handler, ONE transaction: the account bookmark
    /// cleared, every folder untracked, a lapse marked for each folder's catch-up
    /// (one whole-folder check of older mail, ADR-IOS-107) and the full sync made
    /// due. A refused FOLDER bookmark is handled in that folder's transaction
    /// (`applyFolderChanges`) and touches no other folder.
    ///
    /// In the same transaction, every stored row of the account that carries a
    /// user label goes on its folder's re-read list (#891). The changes in the
    /// gap reach no read: the listing writes no labels on a row it already holds
    /// and the catch-up carries none, so a label removed on the server in the gap
    /// would stay on the phone. The re-read's record carries the message's whole
    /// label set and the merge replaces the stored one; a queued label change of
    /// the user's own keeps its row listed until it drains (the apply's shield).
    /// Every id is kept, as the release boundary keeps its retired ids, and a long
    /// list drains over passes (`rereadNotedMessages`). A label added in the gap to a row that
    /// had none is not found this way (IOS-LABEL-005).
    nonisolated static func applyChangeRefusal(accountId: String, db: Database) throws {
        try lapseDeltaCursor(accountId: accountId, newCursor: nil, db: db)
        var labelled: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: labelledRowsSQL, arguments: [accountId]) {
            let folderId: String = row["folderId"]
            let messageId: String = row["messageId"]
            // A local placeholder (`sent-…`, `draft-…`) names nothing on the
            // server; the server's copy replaces it with its own labels.
            guard !isSyntheticPlaceholderId(messageId) else { continue }
            labelled[folderId, default: []].append(messageId)
        }
        let folders = try Folder.filter(Column("accountId") == accountId).fetchAll(db)
        for folder in folders {
            var state = FolderChangeState(raw: folder.changeState)
            let before = state
            state.tracking = false
            var listed = Set(state.recheck)
            for id in labelled[folder.id] ?? [] where listed.insert(id).inserted {
                state.recheck.append(id)
            }
            guard state != before else { continue }
            try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [state.encoded, folder.id])
        }
        try db.execute(sql: "UPDATE account SET lastFullSyncAt = NULL WHERE id = ?", arguments: [accountId])
    }

    /// The account's stored rows that carry a user label, by folder: its label
    /// rows (a small table), their messages through
    /// `idx_messageUserLabel_userLabelId`, each row by primary key. Bounded by the
    /// account's labelled rows, never a `messageHeader` scan; `CROSS JOIN` keeps
    /// that order. New query approved 2026-12-21 (#891). A row with several
    /// labels comes back once per label.
    nonisolated static let labelledRowsSQL = """
        SELECT mh.folderId, mh.messageId
        FROM userLabel ul
        CROSS JOIN messageUserLabel mul ON mul.userLabelId = ul.id
        CROSS JOIN messageHeader mh ON mh.id = mul.messageId
        WHERE ul.accountId = ?
        """

    /// The one generic apply of a read: a pass's (`readAndApplyChanges`) and an
    /// other-folder run's slice (`readOtherFolders`, #1110).
    func applyChangeSet(_ changeSet: ChangeSet, account: Account, request: ChangeRequest) async throws -> ChangePassOutcome {
        let accountId = account.id
        var outcome = ChangePassOutcome()
        outcome.fromReader = true

        var vanished: [VanishedFolder] = []
        switch changeSet.folderList {
        case .complete(let folderList):
            vanished = try await dbPool.write { db in
                try Self.applyFolderList(folderList, account: account, db: db)
            }.vanished
            try await removeVanishedFolders(vanished, accountId: accountId)
        case .updated(let updates):
            // Folders already stored, matched by path: nothing to add or remove.
            try await dbPool.write { db in try Self.applyFolderUpdates(updates, accountId: accountId, db: db) }
        case nil:
            break
        }

        var newHeaders: [MessageHeader] = []
        var editedDrafts: [MessageHeader] = []
        var removedIds: [String] = []
        var discoveredParents: [String] = []
        var failures: [any Error] = []
        var readFolders = 0
        var leftUnasked = false
        var wroteRows = false
        let issuedWith = Dictionary(request.folders.map { ($0.id, $0.cursor) }, uniquingKeysWith: { first, _ in first })
        for var changes in changeSet.folders {
            if let cursor = issuedWith[changes.folderId] { changes.readFrom = FolderChanges.ReadFrom(cursor: cursor) }
            if let issued = issuedWith[changes.folderId], let cursor = issued { outcome.folderBookmarkLeft[changes.folderId] = cursor }
            if changes.status.isTrackable { outcome.trackableFolderIds.insert(changes.folderId) }
            switch changes.status {
            case .failed(let error): failures.append(error)
            case .refused, .baselineReady: outcome.needsListing = true
            case .tracked, .baselining, .notRun, .untracked: break
            }
            if changes.notAsked {
                leftUnasked = true
            } else if case .notRun = changes.status {} else {
                readFolders += 1
            }
            // A folder with only a message to read later still writes: its re-read
            // list is the only place that message's change survives the bookmark
            // move. So does a folder whose own bookmark or coverage changed.
            guard !changes.records.isEmpty || !changes.removals.isEmpty || !changes.rereadLater.isEmpty
                || changes.cursor != nil || changes.status.changesFolderCoverage else { continue }
            let applying = changes
            let applied: FolderChangeApplyResult
            do {
                applied = try await dbPool.write { db in try Self.applyFolderChanges(applying, db: db) }
            } catch {
                // The folders before this one are stored: the emails they lost take their content with them now,
                // the next read won't name them again (#1445).
                removeHeadersFromFTS(removedIds)
                throw error
            }
            // Open views holding a replaced placeholder follow the server's copy
            // now, right after this folder's write committed: a later folder's
            // failed write must not skip it.
            await MailPointerMoves.publishRekeys(applied.headerRekeys)
            if applied.storedCursor != nil || outcome.folderBookmarkLeft[changes.folderId] != nil {
                outcome.folderBookmarkLeft[changes.folderId] = applied.storedCursor
            }
            if applied.rejected {
                // Nothing written, not even the bookmark: the folder is not
                // tracked on the strength of this read, and arms nothing.
                outcome.trackableFolderIds.remove(changes.folderId)
            }
            newHeaders += applied.newHeaders
            editedDrafts += applied.editedDrafts
            removedIds += applied.removedIds
            if !applied.removedDraftEntries.isEmpty {
                Task { [dbPool] in
                    await DraftStore.removeDraftsGoneFromServer(
                        entries: applied.removedDraftEntries, accountId: accountId, dbPool: dbPool)
                }
            }
            discoveredParents += applied.discoveredParents
            wroteRows = wroteRows || applied.wroteRows
            if let path = applied.armedTurnoverPath {
                // Only armed here, durably in the folder transaction above. The
                // apply never runs the reaction: an other-folder run's slice
                // applies through here too and must hand the account's turn on
                // first. The change pass's re-drive after its read
                // (`redriveArmedTurnovers`) is the one place a reaction starts.
                BackgroundSyncLogger.logDebug("[Sync] Change apply: folder \(path) renumbered — turnover reaction armed")
            }
        }

        ReplyParentResolver.postParentNotifications(discoveredParents)
        if !removedIds.isEmpty {
            removeHeadersFromFTS(removedIds)
            BackgroundSyncLogger.logDebug("[Sync] Change apply: removed \(removedIds.count) rows")
        }
        if wroteRows {
            // Once, after every row write is committed, before search and bodies.
            await UnreadCountManager.shared.requestRecount(folderIds: Set(request.folders.map(\.id)))
        }
        if !newHeaders.isEmpty {
            await indexHeadersForFTS(newHeaders)
            BackgroundSyncLogger.logDebug("[Sync] Change apply: +\(newHeaders.count) new messages")
            await ActiveBodyQueue.shared.enqueueBatch(newHeaders)
        }
        if !editedDrafts.isEmpty {
            // Search finds a draft edited elsewhere by its new subject and
            // recipients (the index takes the changed fields of an entry it has).
            await indexHeadersForFTS(editedDrafts)
        }
        // After this read's new mail is written, counted, indexed and queued for
        // its body, so it is never behind the purge; before a failed read can
        // throw, so the folder rows deleted above never leave their mail (#1067).
        await purgeVanishedFolders(vanished, accountId: accountId)

        // The rows the read did get are applied and every bookmark that moved is
        // stored with them. The pass fails only when every folder it read failed
        // (a reader whose read is one call for the whole account fails them all
        // alike), whatever folders its time left unasked; one folder's failure never
        // holds back the others. Re-reads never
        // fail here: a folder they did read answers `.notRun`, so it is not counted.
        if request.scope != .rereads, let failure = failures.first, failures.count == readFolders { throw failure }

        outcome.hadChanges = wroteRows
        outcome.readNoFolder = leftUnasked && readFolders == 0
        switch changeSet.account {
        case .set(let cursor):
            try await dbPool.write { db in
                _ = try Account.filter(Column("id") == accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: cursor))
            }
            outcome.succeeded = !outcome.readNoFolder
        case .unchanged:
            outcome.succeeded = !outcome.readNoFolder
        case .clear:
            // Only a second read can say this: the refusal is already applied.
            outcome.needsListing = true
        case .candidate(let candidate):
            outcome.candidate = candidate
            outcome.needsListing = true
            try await dbPool.write { db in
                try db.execute(sql: "UPDATE account SET lastFullSyncAt = NULL WHERE id = ?", arguments: [accountId])
            }
        case .keep:
            break
        }
        return outcome
    }

    /// Names of folders already stored, matched by path, column by column
    /// (`updateChanges`, which bumps no backfill version; ADR-IOS-107). A path
    /// not stored is ignored: adding and removing folders is the complete list's
    /// job. Counts are not written: a folder's counters have one writer, its
    /// listing.
    nonisolated static func applyFolderUpdates(_ updates: [FolderInfo], accountId: String, db: Database) throws {
        for info in updates {
            guard var folder = try Folder
                .filter(Column("accountId") == accountId && Column("path") == info.path)
                .fetchOne(db) else { continue }
            let original = folder
            folder.name = info.name
            _ = try folder.updateChanges(db, from: original)
        }
    }

    /// After the foreground pass's full sync (its listings and its catch-up):
    /// - every folder whose window listing finished in this pass, and which this
    ///   pass's read covered, becomes tracked;
    /// - a candidate bookmark is stored, WITHOUT a lapse mark: it was read before
    ///   the listings, so nothing between them is lost, and the catch-up is not
    ///   asked to list again (#783). It is stored also when the full sync
    ///   dropped a folder (`FullSyncListing.droppedFolder`: a lost connection
    ///   stops the listing there, so that folder and every later one; a failed
    ///   retry, a short FETCH, or an empty count the server did not confirm
    ///   (`ProviderListingUnconfirmed`), that folder) or found one not listable
    ///   (`notListableFolderIds`: SELECT refused or no usable EXISTS). Those
    ///   folders stay untracked; for a dropped one the caller keeps the full
    ///   sync due, so the next foreground pass lists them;
    ///   their changes after the candidate arrive by the reads from the bookmark
    ///   (an account-wide reader names every folder, and a full record inserts a
    ///   message the folder does not hold yet). A listing that fails any other
    ///   way (an HTTP status, an answer that cannot be decoded) fails the whole
    ///   pass before this runs, and nothing is stored.
    func commitChangeBaseline(account: Account, outcome: ChangePassOutcome, listedFolderIds: Set<String>) async throws {
        let accountId = account.id
        let nowTracked = outcome.trackableFolderIds.intersection(listedFolderIds)
        try await dbPool.write { db in
            if let candidate = outcome.candidate {
                _ = try Account.filter(Column("id") == accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: candidate))
            }
            for folderId in nowTracked {
                guard let folder = try Folder.fetchOne(db, key: folderId) else { continue }
                // A folder with a bookmark of its own is tracked only while it
                // stores the one this pass left it: a bookmark dropped since (an
                // unproven move, ADR-IOS-111 item 11), or none at all, leaves it
                // untracked until a new baseline. The compare is in the UPDATE.
                let left = outcome.folderBookmarkLeft[folderId]
                if let left, left == nil || folder.changeCursor != left { continue }
                var state = FolderChangeState(raw: folder.changeState)
                // A folder still owed its self-heal pass (after an unproven move,
                // or a read that found its older mail uncovered, #983) stays
                // untracked: the next full sync lists it and heals it again.
                // So does one whose count check is still owed (`listingDue`): a
                // tracked folder gets no listing, so the check could never finish.
                guard !state.tracking, !state.selfHealDue, !state.listingDue else { continue }
                state.tracking = true
                if let left, let bookmark = left {
                    try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ? AND changeCursor = ?", arguments: [state.encoded, folderId, bookmark])
                    guard db.changesCount > 0 else { continue }
                } else {
                    try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [state.encoded, folderId])
                }
            }
        }
        if outcome.candidate != nil {
            BackgroundSyncLogger.logDebug("[Sync] Candidate bookmark stored for \(account.emailAddress); \(nowTracked.count) listed folder(s) now tracked")
        }
    }
}

extension ChangeSet {
    /// A read that refused the ACCOUNT bookmark. A folder's own refused bookmark
    /// is that folder's alone (`applyFolderChanges`).
    var isRefused: Bool { account == .clear }
}

extension FolderChangeStatus {
    /// The status itself changes the folder's change state, so its transaction
    /// runs even with no records: a refusal clears its bookmark and coverage, and
    /// a baseline in progress or just completed is not covered yet (a coverage
    /// flag left on by a reset that raced a pass is cleared here).
    var changesFolderCoverage: Bool {
        switch self {
        case .refused, .baselining, .baselineReady, .untracked: return true
        case .tracked, .failed, .notRun: return false
        }
    }
}
