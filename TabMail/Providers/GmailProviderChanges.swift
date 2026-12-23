/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Gmail's change reader (ADR-IOS-111): the account's history, read below the
/// seam. It only reads; the engine's generic apply writes.
///
/// - Scope `.all`: the label list (`fetchFolders`, which also loads the user-label
///   catalog) is the ChangeSet's folder list, so a label created, renamed or
///   deleted on the server shows on the next pass.
/// - No bookmark: the profile's current history id is read FIRST, as a candidate,
///   and every folder is `.baselineReady`. The engine lists the folders and only
///   then stores the candidate, so a change made during the listing is read by
///   the next pass.
/// - The history cannot be read from the bookmark (expired): every folder
///   `.refused`, the bookmark cleared.
/// - Otherwise the history is read record by record within the pass's time
///   budget (`readHistory`, #491). A pass that runs out of time stops after a
///   record and stores that record's id, so the next pass resumes there with
///   nothing listed again; a pass that reads to the end stores the history's
///   current id. A deleted message is a removal in every folder; every other
///   changed message is fetched and is a record in each folder its labels put
///   it in and a removal in every other folder. A message whose own answer
///   cannot be used is put on every folder's `rereadLater` and the rest of the
///   pass lands, bookmark included. A failure about the account (connection,
///   credentials) keeps the removals, reports `.failed` and keeps the bookmark.
/// - Re-reads (`.rereads`, #917) fetch only the messages asked for and answer
///   them the same way; one that is gone is a removal everywhere.
/// - A record carries the message's user-label set only when it is complete:
///   the label catalog is loaded before any message is read, and reloaded once
///   when a message carries a label id it does not know; a set still
///   incomplete is unknown (nil) (#882).
///
/// `inboxOnly` changes nothing but the folder list: the history is one read for
/// the whole account. A turn that starts with no read budget left reads nothing.
/// An other-folder run (`.otherFolders`, #1110) reads nothing and sends nothing:
/// every pass's history read already reports every label.
extension GmailProvider {
    func fetchChanges(since cursor: ChangeCursor, request: ChangeRequest) async throws -> ChangeSet? {
        if request.scope == .otherFolders {
            return .uniform(request, account: .unchanged, status: .notRun)
        }
        // A pass whose turn started with no read budget left reads nothing and
        // keeps its bookmark (`SyncEngine.changeReadEnd`).
        guard request.context.hasBudget() else {
            return .uniform(request, account: .keep, status: .notRun)
        }
        if request.scope == .rereads { return try await rereadMessages(request) }
        let folderList: FolderListUpdate? = request.scope == .all ? .complete(try await fetchFolders()) : nil

        guard let historyId = cursor.account else {
            BackgroundSyncLogger.log("gmailDelta: \(userEmail) noHistoryId")
            // The candidate is read BEFORE any listing of this pass.
            guard let candidate = try await getCurrentHistoryId() else {
                return .uniform(request, account: .keep, status: .notRun, folderList: folderList)
            }
            return .uniform(request, account: .candidate(candidate), status: .baselineReady, folderList: folderList)
        }

        BackgroundSyncLogger.logDebug("[Sync] Gmail delta: reading history since \(historyId) for \(userEmail)")
        guard let history = try await readHistory(since: historyId, context: request.context) else {
            // Expired (404), a stop point that is not a history id past the
            // bookmark, or the page cap reached with no record taken: the
            // changes in the gap reach no read, so the engine re-lists and
            // starts a new bookmark.
            BackgroundSyncLogger.logDebug("[Sync] Gmail delta: history expired for \(userEmail)")
            BackgroundSyncLogger.log("gmailDelta: \(userEmail) historyExpired")
            return .uniform(request, account: .clear, status: .refused(.expired), folderList: folderList)
        }

        let deltaLog = "gmailDelta: \(userEmail) hid=\(historyId)→\(history.bookmark ?? "keep") records=\(history.recordCount) complete=\(history.complete) read=\(history.requested.count) -\(history.deleted.count)"
        BackgroundSyncLogger.logDebug("[Sync] \(deltaLog)")
        BackgroundSyncLogger.log(deltaLog)

        let failure = history.failure
        let account: AccountCursorUpdate = failure == nil ? history.bookmark.map { .set($0) } ?? .keep : .keep
        let deleted = history.deleted
        if deleted.isEmpty && history.requested.isEmpty {
            return .uniform(request, account: account, status: .tracked, folderList: folderList)
        }

        if let failure {
            return ChangeSet(account: account, folderList: folderList, folders: request.folders.map {
                FolderChanges(folderId: $0.id, status: .failed(failure), removals: deleted.sorted())
            })
        }
        // A changed message that is gone (404/410) is in neither `details` nor
        // `unreadable`, and is skipped: the history's own delete reports it.
        let batch = GmailDetailBatch(
            details: history.details.keys.sorted().compactMap { history.details[$0] },
            unreadable: history.unreadable.sorted())
        return ChangeSet(
            account: account, folderList: folderList,
            folders: try await folderChanges(batch, gone: deleted, status: .tracked, request: request))
    }

    /// The messages `ChangeRequest.recheck` names, each read once whichever
    /// folders list it (#917). One Gmail answers is gone is removed everywhere.
    private func rereadMessages(_ request: ChangeRequest) async throws -> ChangeSet {
        let asked = Set(request.recheck.values.joined())
        guard !asked.isEmpty else { return .uniform(request, account: .unchanged, status: .notRun) }
        // A record's user labels are the message's whole set only once the label
        // catalog has loaded (#882).
        if !isUserLabelCatalogLoaded { _ = try await fetchFolders() }
        // One round of concurrent requests at a time, each started only while the
        // read budget lasts; a message not reached is in no answer and stays listed.
        var batch = GmailDetailBatch()
        var gone = Set<String>()
        var pending = asked.sorted()[...]
        while !pending.isEmpty, request.context.hasBudget() {
            let round = pending.prefix(GmailAPI.maxConcurrentRequests)
            pending = pending.dropFirst(round.count)
            request.context.onProgress(round.count)
            let read = try await fetchMessageDetails(ids: Array(round))
            batch.details += read.details
            batch.unreadable += read.unreadable
            gone.formUnion(Set(round).subtracting(read.details.map(\.header.messageId)).subtracting(read.unreadable))
        }
        return ChangeSet(
            account: .unchanged, folderList: nil,
            folders: try await folderChanges(batch, gone: gone, status: .notRun, request: request))
    }

    /// Each folder's part of the messages read: a record where the labels put a
    /// message, a removal elsewhere, and `gone` a removal everywhere. A message
    /// whose answer could not be used is read again later, in whichever folders
    /// its labels then put it.
    private func folderChanges(
        _ read: GmailDetailBatch, gone: Set<String>, status: FolderChangeStatus, request: ChangeRequest
    ) async throws -> [FolderChanges] {
        var batch = read
        // A message carrying a label id the catalog does not know (a label
        // created on the server after the catalog loaded): reload the catalog
        // once this pass and extract the labels again. A label still unknown
        // leaves that message's set unknown (nil in its record): the apply keeps
        // the stored labels, and the message goes on the re-read list
        // (`rereadLater`) of every folder its record lands in, so a later read
        // that knows the set lands it. A failed reload leaves those sets unknown
        // the same way (#882).
        if batch.details.contains(where: { !$0.header.userLabelIdsAreAuthoritative }) {
            do {
                _ = try await fetchFolders()
                batch = reextractUserLabels(batch)
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                BackgroundSyncLogger.logDebug("[Sync] Gmail delta: label list reload failed, unknown label sets stay unknown: \(error)")
            }
        }
        let unreadable = Set(batch.unreadable).sorted()
        return request.folders.map { folder -> FolderChanges in
            var changes = FolderChanges(folderId: folder.id, status: status, removals: gone.sorted())
            changes.rereadLater = unreadable
            for detail in batch.details {
                if Self.folder(folder.path, containsMessageWithLabels: detail.labelIds) {
                    changes.records.append(ChangeRecord(header: detail.header))
                    if !detail.header.userLabelIdsAreAuthoritative {
                        changes.rereadLater.append(detail.header.messageId)
                    }
                } else {
                    changes.removals.append(detail.header.messageId)
                }
            }
            return changes
        }
    }
}
