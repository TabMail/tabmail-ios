/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Outlook's change reader (ADR-IOS-111): one Graph message delta per folder,
/// read below the seam. It only reads; the engine's generic apply writes.
///
/// **Bookmarks.** Each folder keeps its own (`ChangeFolder.cursor`, an
/// `OutlookFolderCursor`): the link to read next, whether the folder is still in
/// its first round (its baseline) or tracking, and which `$select` its round
/// chain uses. The account part (`ChangeCursor.account`, an
/// `OutlookAccountCursor`) holds the mail-folder delta link only.
///
/// **Two selections, chosen by role when a folder's chain starts.** A delta chain
/// keeps the `$select` it started with, so the choice is stored in the cursor:
/// - the Inbox selects the header fields (`GraphAPI.headerOnlySelection`), so new
///   Inbox mail arrives in the delta page itself;
/// - every other folder selects the message state (`GraphAPI.stateSelection`).
///   A change to a message the phone holds applies from that record. A message
///   the folder does not hold, whose record carries `receivedDateTime` (a new or
///   moved-in message), gets its headers fetched (`fetchMessageDetails`, in
///   `$batch`es) when the folder is tracking, or during its baseline when the
///   message is within the folder's held range (`ChangeFolder.heldSince`; with
///   no range, the whole folder once its older-mail walk has completed). The
///   folder's bookmark never passes a page until every such header is in, read
///   as gone, or reported unreadable (`rereadLater`); a page cut short is read
///   again on the next pass, which fetches only what is still missing.
///
/// **Last verb (replied, forwarded; #890).** The delta cannot carry Outlook's
/// PidTagLastVerbExecuted (`$expand` on delta is a 400), so in a tracking round
/// every message whose record is taken from the page is also read by id
/// (`fetchMessageDetails`, which expands it) after EVERY folder's delta in the
/// pass, out of the allowance left, so they never delay paging or new mail, and
/// they never hold a page: a message whose verb
/// was not read (budget, throttle, failed batch, unusable answer) goes on the
/// re-read list, whose full read carries it. The replied and forwarded marks
/// join the record, and the threading ids (In-Reply-To, References; #1559) its
/// header, which only the apply's insert of a new row reads. A baseline reads
/// none (it lists the folder as it is).
///
/// **Re-read lists.** Every listed folder's list is read (`reread`): a synced
/// folder's after its delta, also during its baseline; on a `.all` pass, a folder
/// outside the synced set has its list read alone, with no delta and no bookmark
/// or coverage change (`.notRun`). Each listed message is read by id and
/// answered for that folder by its `parentFolderId`.
///
/// **Network.** Every baseline, the Inbox's and a state baseline, runs on any
/// network, battery level and power mode, as the catch-up does: a scan always
/// runs; only downloads wait (#1063).
///
/// **Budget.** No request starts after `ChangeContext.deadline`, every request is
/// given up after `SyncConfig.changeReadRequestTimeoutSeconds`, and one read
/// sends at most `SyncConfig.graphChangeReadRequestsPerSecond` times its read
/// budget, a `$batch` charged its width before it is sent.
///
/// **Other-folder runs** (scope `.otherFolders`, #1110): each slice reads the
/// run's folders, every one a delta as above, with no folder list and no re-read
/// list; a folder the slice can send nothing for is `.notRun`, and a baseline
/// read that passed no page (the slice's time, or a held page, ended it) is
/// `.baselining` with `FolderChanges.readCut`, so the run does not read the same
/// page again in every slice (#1358).
///
/// **Folder list** (scope `.all`): the mail-folder delta is a change signal. A
/// record for a folder already stored updates its name and counts
/// (`FolderListUpdate.updated`); a new folder, a removed one or no link yet runs
/// the complete tree listing (`fetchFolders`, `FolderListUpdate.complete`), with
/// the new link minted before it.
///
/// **Failures.** A refused folder bookmark (`graphRefusedDeltaToken`) is that
/// folder's `.refused(.rejected(status))`; a refused saved baseline continuation
/// first restarts the baseline at page 1, once per pass. A server error, a page
/// that cannot be decoded or a next link that repeats counts towards
/// `SyncConfig.changeReadFailureLapseSeconds`, after which the folder is
/// `.refused(.failingTooLong)`. A throttle, a timeout, an authorization failure
/// or a dropped connection keeps the bookmark and counts nothing. A round's
/// length is never a failure: a round that moves page after page is saved page
/// by page, and every pass is bounded by its budget and request allowance.
/// One message whose header fetch cannot be used (a server error or a 4xx about
/// that message) goes on the folder's re-read list and the page moves on.
extension ExchangeProvider {

    func fetchChanges(since cursor: ChangeCursor, request: ChangeRequest) async throws -> ChangeSet? {
        let context = request.context
        // A pass whose turn started with no read budget left reads nothing and
        // keeps every bookmark (`SyncEngine.changeReadEnd`).
        guard context.hasBudget() else {
            return .uniform(request, account: .keep, status: .notRun)
        }
        adoptWellKnownFolderIds(request.folders)
        var allowance = ChangeReadAllowance(context: context)

        var account: AccountCursorUpdate = .unchanged
        var folderList: FolderListUpdate?
        if request.scope == .all {
            (account, folderList) = try await readFolderList(
                stored: cursor.account, folders: request.folders, allowance: &allowance)
        }

        var results: [String: FolderChanges] = [:]
        var verbIdsByFolder: [(folder: ChangeFolder, ids: [String])] = []
        for folder in Self.foldersToRead(request) {
            // A slice of an other-folder run reports a folder it can send nothing
            // for `.notRun`, so the run reads it in a later slice (#1110); a pass
            // reports such a folder from its stored phase.
            if request.scope == .otherFolders, !allowance.canSend(1) { break }
            let read = try await readFolder(folder, request: request, allowance: &allowance)
            results[folder.id] = read.changes
            if !read.verbIds.isEmpty { verbIdsByFolder.append((folder, read.verbIds)) }
        }
        // Last verbs (#890) are read only after every folder's delta, out of the
        // allowance left, so they never delay paging or new mail. Those not read
        // here go on the folder's re-read list, whose full read carries them.
        for (folder, ids) in verbIdsByFolder {
            guard var changes = results[folder.id] else { continue }
            changes.rereadLater += try await readLastVerbs(
                ids, folder: folder, context: context, allowance: &allowance, changes: &changes)
            results[folder.id] = changes
        }
        // A folder outside the synced set has no delta read, but its re-read
        // list is read: each listed message by id, answered for this folder (a
        // record where the server holds it, a removal where it does not). It
        // changes no bookmark and no coverage (`.notRun`).
        if request.scope == .all {
            for folder in request.folders where !folder.isSynced && results[folder.id] == nil {
                guard let asked = request.recheck[folder.id], !asked.isEmpty else { continue }
                var changes = FolderChanges(folderId: folder.id, status: .notRun)
                var collected = CollectedChanges()
                try await reread(asked, folder: folder, context: context, allowance: &allowance,
                                 collected: &collected, changes: &changes)
                changes.records = collected.records
                changes.removals = collected.removals
                results[folder.id] = changes
            }
        }
        let folders = request.folders.map { results[$0.id] ?? FolderChanges(folderId: $0.id, status: .notRun) }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Exchange] change read: \(results.count) folder(s) read, \(allowance.requestsLeft) request(s) of the allowance left")
        }
        return ChangeSet(account: account, folderList: folderList, folders: folders)
    }

    /// The folders this read covers, in order: those already tracking before
    /// those in their baseline, the Inbox first in each, else in the request's
    /// order. Scope `.all` reads every folder the full sync syncs; `.inboxOnly`
    /// reads the Inbox only; `.otherFolders` reads the run's folders (#1110) in
    /// the request's order, which the engine sets (those read longest ago first),
    /// so a folder still in its baseline is never kept behind tracked ones run
    /// after run.
    nonisolated static func foldersToRead(_ request: ChangeRequest) -> [ChangeFolder] {
        let eligible = request.folders.filter { folder in
            switch request.scope {
            case .all, .otherFolders: return folder.isSynced
            case .inboxOnly: return folder.role == .inbox
            }
        }
        if request.scope == .otherFolders { return eligible }
        return eligible.enumerated().sorted { lhs, rhs in
            let l = (Self.isBaselinePhase(lhs.element) ? 1 : 0, lhs.element.role == .inbox ? 0 : 1, lhs.offset)
            let r = (Self.isBaselinePhase(rhs.element) ? 1 : 0, rhs.element.role == .inbox ? 0 : 1, rhs.offset)
            return l < r
        }.map(\.element)
    }

    private nonisolated static func isBaselinePhase(_ folder: ChangeFolder) -> Bool {
        OutlookFolderCursor(raw: folder.cursor)?.phase != .tracking
    }

    /// The well-known folder ids, from the stored folders' roles (a Graph folder's
    /// path is its id), so a process whose full sync skipped discovery still has
    /// the Inbox id the legacy category strip needs (ADR-IOS-036).
    private func adoptWellKnownFolderIds(_ folders: [ChangeFolder]) {
        for folder in folders {
            switch folder.role {
            case .inbox: inboxFolderId = folder.path
            case .archive: archiveFolderId = folder.path
            case .trash: deletedItemsFolderId = folder.path
            default: break
            }
        }
    }

    // MARK: - One folder

    /// One folder's delta and re-read list, and the ids whose last verb the
    /// caller reads after every folder's delta (#890).
    private func readFolder(
        _ folder: ChangeFolder, request: ChangeRequest, allowance: inout ChangeReadAllowance
    ) async throws -> (changes: FolderChanges, verbIds: [String]) {
        let context = request.context
        let stored = OutlookFolderCursor(raw: folder.cursor)
        var state = stored ?? OutlookFolderCursor.fresh(role: folder.role)
        var changes = FolderChanges(folderId: folder.id, status: .notRun)
        var collected = CollectedChanges()
        var verbOrder: [String] = []

        var ending = FolderReadEnding.cut
        var restartedBaseline = false
        var pagePassed = false
        pages: while true {
            guard allowance.canSend(1) else { ending = .cut; break }
            let link = state.next
            allowance.charge(1)
            let page: DeltaPage
            do {
                page = try await readDeltaPage(folder: folder, link: link, select: state.select)
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                if Self.graphRefusedDeltaToken(error) {
                    if state.phase == .baseline, link != nil, !restartedBaseline {
                        // A saved baseline continuation Graph no longer serves:
                        // start the baseline again from page 1, once this pass.
                        BackgroundSyncLogger.logDebug("[Exchange] change read: baseline continuation refused, starting again")
                        restartedBaseline = true
                        collected = CollectedChanges()
                        state.restartBaseline()
                        continue
                    }
                    ending = .refused(httpStatus(of: error) ?? 0)
                } else {
                    ending = .failed(error, counted: Self.countsAsFolderFailure(error))
                }
                break
            }

            // The page's records, with the headers it is missing.
            let held: Set<String>
            do {
                held = try await heldIds(folder: folder, ids: page.records.map(\.id), request: request)
            } catch {
                ending = .failed(error, counted: false)
                break
            }
            var missing: [String] = []
            // A tracking round's changed messages taken from the page itself:
            // their last verb (replied, forwarded) is read by id, since the
            // delta cannot carry it (#890). A baseline lists the folder as it
            // is, not changes, so it reads none.
            var verbIds: Set<String> = []  // this page's
            for record in page.records {
                if record.removed != nil {
                    // A baseline lists the folder as it is: it never removes.
                    if state.phase == .tracking { collected.remove(record.id) }
                    continue
                }
                if held.contains(record.id) || state.select == .header {
                    collected.add(Self.changeRecord(record, header: page.headers[record.id]))
                    if state.phase == .tracking { verbIds.insert(record.id) }
                } else if Self.needsHeader(record, phase: state.phase, heldSince: folder.heldSince, olderMailComplete: folder.olderMailComplete) {
                    missing.append(record.id)
                }
            }

            var pageHeld = false
            var heldError: (any Error)?
            var heldCounted = false
            var pending = missing[...]
            while !pending.isEmpty {
                let width = min(pending.count, SyncConfig.graphBatchMaxRequests, allowance.requestsLeft)
                guard width > 0, context.hasBudget() else {
                    // The budget ends inside the page: it is read again next pass,
                    // which fetches only what is still missing.
                    pageHeld = true
                    break
                }
                let ids = Array(pending.prefix(width))
                pending = pending.dropFirst(width)
                allowance.charge(width)
                context.onProgress(width)
                let batch: ExchangeDetailBatch
                do {
                    batch = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                        try await self.fetchMessageDetails(ids: ids, asDrafts: folder.role == .drafts)
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled { throw error }
                    pageHeld = true
                    heldError = error
                    heldCounted = heldCounted || Self.countsAsFolderFailure(error)
                    continue
                }
                for detail in batch.details where detail.parentFolderId == folder.path {
                    collected.add(Self.fullRecord(detail.header))
                }
                // Gone, or now in another folder: that folder's own round reports
                // it. Nothing is inserted here and the page may pass. A message
                // whose own answer cannot be used is read again later from the
                // re-read list, so it never holds back the folder's later changes.
                changes.rereadLater += batch.unreadable
                if !batch.unanswered.isEmpty {
                    // A throttle, a timeout, an authorization failure or no answer:
                    // the page is read again next pass; nothing counts as a failure.
                    pageHeld = true
                    heldError = heldError ?? ProviderError.networkError(
                        underlying: HTTPError.networkError(statusCode: batch.unanswered.values.max() ?? 0))
                }
            }
            if pageHeld {
                ending = heldError.map { .failed($0, counted: heldCounted) } ?? .cut
                break
            }

            // The page passes; its last verbs are read after every folder's delta.
            for id in page.records.map(\.id) where verbIds.contains(id) && !verbOrder.contains(id) {
                verbOrder.append(id)
            }

            // Every header the page needed is in: the bookmark passes it.
            guard let next = page.nextLink ?? page.deltaLink else {
                ending = .failed(Self.unreadablePage("no next or delta link"), counted: true)
                break
            }
            if page.nextLink != nil, next == link {
                ending = .failed(Self.unreadablePage("next link repeats"), counted: true)
                break
            }
            state.next = next
            state.failingSince = nil
            pagePassed = true
            if page.deltaLink != nil {
                if state.phase == .baseline {
                    state.phase = .tracking
                    ending = .baselineDone
                } else {
                    ending = .roundDone
                }
                break pages
            }
        }

        // Messages kept back on an earlier pass, read again.
        if !Self.isRefusal(ending) {
            let alreadyAnswered = collected.answeredIds
            let asked = (request.recheck[folder.id] ?? []).filter { !alreadyAnswered.contains($0) }
            try await reread(asked, folder: folder, context: context, allowance: &allowance,
                             collected: &collected, changes: &changes)
        }

        var finished = Self.finish(
            changes, collected: collected, state: state, stored: stored, ending: ending, now: context.clock())
        // A run's baseline read that passed no page did not move the folder,
        // whatever held rows it applies: the run counts it as cut, not as a
        // baseline under way, so a slow link cannot keep the run on this page
        // in every slice (#1358).
        if request.scope == .otherFolders, !pagePassed, case .baselining = finished.status {
            finished.readCut = true
        }
        // Only records that travel with the result need their verb.
        let carried = Set(finished.records.map(\.messageId))
        return (finished, verbOrder.filter { carried.contains($0) })
    }

    /// The folder's result from how its read ended. Records and the bookmark
    /// travel together: what was read up to the bookmark is applied with it.
    private nonisolated static func finish(
        _ changes: FolderChanges, collected: CollectedChanges, state: OutlookFolderCursor,
        stored: OutlookFolderCursor?, ending: FolderReadEnding, now: Date
    ) -> FolderChanges {
        var changes = changes
        var state = state
        changes.records = collected.records
        changes.removals = collected.removals
        switch ending {
        case .baselineDone:
            changes.status = .baselineReady
        case .roundDone:
            changes.status = .tracked
        case .cut:
            changes.status = state.phase == .tracking ? .tracked : .baselining
        case .refused(let status):
            return refused(changes, .rejected(status))
        case .failed(let error, let counted):
            if counted {
                let since = state.failingSince ?? now
                state.failingSince = since
                if now.timeIntervalSince(since) >= SyncConfig.changeReadFailureLapseSeconds {
                    return refused(changes, .failingTooLong)
                }
            }
            // A baseline's records stay baseline records (applied within the held
            // range only), so a baseline that read something reports its progress;
            // one that read nothing reports the failure.
            if state.phase == .baseline, !(collected.records.isEmpty && collected.removals.isEmpty) {
                changes.status = .baselining
            } else {
                changes.status = .failed(error)
            }
        }
        changes.cursor = state != stored ? state.encoded : nil
        return changes
    }

    /// A refused bookmark: nothing read under it is applied, and the engine
    /// clears it with the folder's coverage.
    private nonisolated static func refused(_ changes: FolderChanges, _ reason: ChangeRefusal) -> FolderChanges {
        FolderChanges(folderId: changes.folderId, status: .refused(reason), rereadLater: changes.rereadLater)
    }

    private nonisolated static func isRefusal(_ ending: FolderReadEnding) -> Bool {
        if case .refused = ending { return true }
        return false
    }

    /// Re-read messages a change was kept back for: in this folder = a full
    /// record; gone or in another folder = a removal here; an unusable answer =
    /// read again later. Ids not asked for within the budget stay listed.
    private func reread(
        _ ids: [String], folder: ChangeFolder, context: ChangeContext, allowance: inout ChangeReadAllowance,
        collected: inout CollectedChanges, changes: inout FolderChanges
    ) async throws {
        var pending = ids[...]
        while !pending.isEmpty {
            let width = min(pending.count, SyncConfig.graphBatchMaxRequests, allowance.requestsLeft)
            guard width > 0, context.hasBudget() else { return }
            let chunk = Array(pending.prefix(width))
            pending = pending.dropFirst(width)
            allowance.charge(width)
            context.onProgress(width)
            let batch: ExchangeDetailBatch
            do {
                batch = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                    try await self.fetchMessageDetails(ids: chunk, asDrafts: folder.role == .drafts)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                return
            }
            for detail in batch.details {
                if detail.parentFolderId == folder.path {
                    collected.add(Self.fullRecord(detail.header))
                } else {
                    collected.remove(detail.header.messageId)
                }
            }
            for id in batch.gone { collected.remove(id) }
            changes.rereadLater += batch.unreadable
        }
    }

    /// Reads the last verb (replied, forwarded) of messages whose records came
    /// from a delta page, in `$batch`es within the allowance, and sets those
    /// records' marks. The same answer carries the threading ids, which the
    /// delta page cannot (#1559): they go on the record's header, which only the
    /// apply's insert reads, so a new message threads under the one it answers
    /// and a stored row's chain and thread stay (`fullRecord`). The whole header
    /// goes on the record too (`ChangeRecord.currentHeader`), which a Drafts
    /// folder's merge takes an in-place edit from (#1069). Returns the ids
    /// not read: past the budget or allowance, a failed batch, a throttle or an
    /// unusable answer. A message gone or now in another folder needs nothing
    /// (that folder's round reports it).
    private func readLastVerbs(
        _ ids: [String], folder: ChangeFolder, context: ChangeContext, allowance: inout ChangeReadAllowance,
        changes: inout FolderChanges
    ) async throws -> [String] {
        var pending = ids[...]
        var notRead: [String] = []
        while !pending.isEmpty {
            let width = min(pending.count, SyncConfig.graphBatchMaxRequests, allowance.requestsLeft)
            guard width > 0, context.hasBudget() else { break }
            let chunk = Array(pending.prefix(width))
            pending = pending.dropFirst(width)
            allowance.charge(width)
            context.onProgress(width)
            do {
                let batch = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                    try await self.fetchMessageDetails(ids: chunk, asDrafts: folder.role == .drafts)
                }
                let verbs = Dictionary(
                    batch.details.filter { $0.parentFolderId == folder.path }.map { ($0.header.messageId, $0.header) },
                    uniquingKeysWith: { first, _ in first })
                for index in changes.records.indices {
                    guard let header = verbs[changes.records[index].messageId] else { continue }
                    changes.records[index].isReplied = header.isReplied
                    changes.records[index].isForwarded = header.isForwarded
                    changes.records[index].header?.inReplyTo = header.inReplyTo
                    changes.records[index].header?.references = header.references
                    changes.records[index].currentHeader = header
                }
                notRead += batch.unreadable + batch.unanswered.keys
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                notRead += chunk
            }
        }
        notRead += pending
        if !notRead.isEmpty, DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Exchange] change read: \(notRead.count) last verb(s) left for a re-read")
        }
        return notRead
    }

    // MARK: - Records

    /// A record from a whole Graph message. Its references stay unset, so a
    /// stored row's chain stays; a new row takes its threading ids from the
    /// header, present when the read expanded them (#1559). The header is also
    /// the message as read now (`currentHeader`), so a draft whose read was
    /// left for a re-read still takes its edit (#1069).
    private nonisolated static func fullRecord(_ header: MessageHeaderInfo) -> ChangeRecord {
        var change = ChangeRecord(header: header)
        change.references = nil
        change.currentHeader = header
        return change
    }

    /// The record for a message the apply can take as it is: a full record when
    /// the page carried its header fields (the Inbox's selection), otherwise the
    /// state fields present. Either way the fields the merge writes into a stored
    /// row come only from what the record carries: Graph may leave a field out,
    /// and the parser's default for an absent one (unread, not flagged) is not
    /// the message's value. An absent field never overwrites a stored one.
    private nonisolated static func changeRecord(_ record: GraphDeltaMessage, header: MessageHeaderInfo?) -> ChangeRecord {
        if let header {
            var change = fullRecord(header)
            change.isRead = record.isRead
            change.isFlagged = record.flag.map { $0.flagStatus == "flagged" }
            return change
        }
        var change = ChangeRecord(messageId: record.id)
        change.isRead = record.isRead
        if let flag = record.flag { change.isFlagged = flag.flagStatus == "flagged" }
        // A Graph category IS the user label; the record's `categories`, when
        // sent, is the message's whole set (Graph replaces the array as a whole).
        // The same legacy `tm_*` filter as `parseGraphMessage`.
        change.userLabelIds = record.categories.map { $0.filter { !Self.isLegacyActionTagCategory($0) } }
        return change
    }

    /// A message the folder does not hold needs its headers fetched when its
    /// record carries `receivedDateTime` (a new or moved-in message; an update
    /// carries only what changed) and, during the baseline, that date is within
    /// the folder's held range. Below the range the apply would insert nothing,
    /// so nothing is fetched. With no range yet, the whole folder is in range
    /// once its older-mail walk has completed (`olderMailComplete`: the walk
    /// found it empty, so it holds no date; IMAP's rule, "every UID once the walk
    /// has completed"); before that, nothing is fetched (#1363).
    nonisolated static func needsHeader(_ record: GraphDeltaMessage, phase: OutlookFolderCursor.Phase, heldSince: Date?, olderMailComplete: Bool) -> Bool {
        guard let raw = record.receivedDateTime, let date = Date.fromISO8601(raw) else { return false }
        switch phase {
        case .tracking: return true
        case .baseline:
            guard let heldSince else { return olderMailComplete }
            return date >= heldSince
        }
    }

    private func heldIds(folder: ChangeFolder, ids: [String], request: ChangeRequest) async throws -> Set<String> {
        guard let localRows = request.localRows, !ids.isEmpty else { return [] }
        return Set(try await localRows.rows(folderId: folder.id, ids: ids).map(\.messageId))
    }

    // MARK: - Requests

    /// One page of a folder's message delta. Page 1 of a new round chain is built
    /// from the folder id and the chain's selection; every later page is the link
    /// Graph returned, which carries the selection itself.
    private func readDeltaPage(folder: ChangeFolder, link: String?, select: OutlookFolderCursor.Selection) async throws -> DeltaPage {
        let pageSize = ["Prefer": "odata.maxpagesize=\(SyncConfig.graphChangeReadPageSize)"]
        let selection = select.selection
        let data: Data
        if let link {
            data = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                try await self.requestAbsolute(url: link, extraHeaders: pageSize)
            }
        } else {
            let encodedFolder = try Self.encodedGraphPathSegment(folder.path, context: "Graph folder id")
            let path = "/mailFolders/\(encodedFolder)/messages/delta?\(selection.queryParameter)"
            data = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                try await self.request(path: path, extraHeaders: pageSize)
            }
        }
        let response = try JSONDecoder().decode(GraphDeltaResponse<GraphDeltaMessage>.self, from: data)
        var headers: [String: MessageHeaderInfo] = [:]
        if select == .header {
            // The header fields are on the page: a record with `receivedDateTime`
            // is a full record; one without is an update.
            let full = try JSONDecoder().decode(GraphDeltaResponse<GraphDeltaFullMessage>.self, from: data)
            for entry in full.value where entry.removed == nil {
                guard let message = entry.message, message.receivedDateTime != nil,
                      let header = parseGraphMessage(message, selection: selection) else { continue }
                headers[message.id] = header
            }
        }
        return DeltaPage(
            records: response.value, headers: headers,
            nextLink: response.odataNextLink, deltaLink: response.odataDeltaLink)
    }

    /// A server error or an answer that cannot be decoded counts towards the
    /// folder's failure lapse; a throttle, a timeout, an authorization failure or
    /// a dropped connection does not.
    nonisolated static func countsAsFolderFailure(_ error: any Error) -> Bool {
        if error is DecodingError { return true }
        if case ProviderError.networkError(let underlying) = error,
           case HTTPError.networkError(let status) = underlying {
            return status >= 500
        }
        return false
    }

    private nonisolated static func unreadablePage(_ reason: String) -> any Error {
        DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Graph delta page: \(reason)"))
    }

    // MARK: - Folder list

    /// The folder list for scope `.all` and the account part to store.
    private func readFolderList(
        stored: String?, folders: [ChangeFolder], allowance: inout ChangeReadAllowance
    ) async throws -> (AccountCursorUpdate, FolderListUpdate?) {
        if let link = OutlookAccountCursor(raw: stored)?.folders {
            let round: FolderDeltaRound
            do {
                round = try await readFolderDeltaRound(from: link, allowance: &allowance)
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                guard Self.graphRefusedDeltaToken(error) else {
                    BackgroundSyncLogger.logDebug("[Exchange] change read: folder delta failed: \(error)")
                    return (.unchanged, nil)
                }
                BackgroundSyncLogger.logDebug("[Exchange] change read: folder delta link refused, listing again")
                return try await mintFolderLinkAndList(allowance: &allowance)
            }
            guard let round else { return (.unchanged, nil) }
            let account: AccountCursorUpdate = round.deltaLink == link
                ? .unchanged : .set(OutlookAccountCursor(folders: round.deltaLink).encoded)
            let known = Dictionary(folders.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            var updates: [FolderInfo] = []
            for record in round.records where record.odataType != Self.mailSearchFolderType {
                guard record.removed == nil, let folder = known[record.id],
                      let name = record.displayName, let total = record.totalItemCount else {
                    // A new folder, a removed one, or a record without its name and
                    // count: the complete listing decides.
                    let listed = try await completeFolderList(context: allowance.context)
                    return listed.map { (.set(OutlookAccountCursor(folders: round.deltaLink).encoded), .complete($0)) }
                        ?? (.unchanged, nil)
                }
                updates.append(FolderInfo(
                    name: name, path: folder.path, role: folder.role,
                    unreadCount: record.unreadItemCount ?? 0, totalCount: total))
            }
            return (account, .updated(updates))
        }
        return try await mintFolderLinkAndList(allowance: &allowance)
    }

    /// No folder link yet, or a refused one: mint the link FIRST (its whole first
    /// round, whose records the listing supersedes), then list every folder, so a
    /// change made during the listing is in the next round.
    private func mintFolderLinkAndList(allowance: inout ChangeReadAllowance) async throws -> (AccountCursorUpdate, FolderListUpdate?) {
        let round: FolderDeltaRound
        do {
            round = try await readFolderDeltaRound(from: nil, allowance: &allowance)
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            BackgroundSyncLogger.logDebug("[Exchange] change read: folder delta link not minted: \(error)")
            return (.unchanged, nil)
        }
        guard let round, let listed = try await completeFolderList(context: allowance.context) else { return (.unchanged, nil) }
        return (.set(OutlookAccountCursor(folders: round.deltaLink).encoded), .complete(listed))
    }

    /// The complete folder tree (`fetchFolders`), bounded so it ends by the read
    /// budget plus one request's timeout. Nil when it could not finish: the full
    /// sync then runs its own discovery.
    private func completeFolderList(context: ChangeContext) async throws -> [FolderInfo]? {
        guard context.hasBudget() else { return nil }
        let seconds = context.secondsLeft + SyncConfig.changeReadRequestTimeoutSeconds
        do {
            return try await withTimeout(seconds: seconds) { try await self.fetchFolders() }
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            BackgroundSyncLogger.logDebug("[Exchange] change read: folder listing failed: \(error)")
            return nil
        }
    }

    /// One whole round of the mail-folder delta, from `link` (nil: a new chain).
    /// Nil when the budget ends before the round does: nothing is stored and the
    /// next read starts it again (a folder round is a few pages).
    private func readFolderDeltaRound(from link: String?, allowance: inout ChangeReadAllowance) async throws -> FolderDeltaRound {
        var records: [GraphDeltaFolder] = []
        var next = link
        var seen = Set<String>()
        while true {
            guard allowance.canSend(1) else { return nil }
            allowance.charge(1)
            let current = next
            let data: Data
            if let current {
                data = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                    try await self.requestAbsolute(url: current)
                }
            } else {
                data = try await withTimeout(seconds: SyncConfig.changeReadRequestTimeoutSeconds) {
                    try await self.request(path: "/mailFolders/delta?$select=displayName,unreadItemCount,totalItemCount")
                }
            }
            let page = try JSONDecoder().decode(GraphDeltaResponse<GraphDeltaFolder>.self, from: data)
            records += page.value
            if let deltaLink = page.odataDeltaLink {
                return (records, deltaLink)
            }
            guard let nextLink = page.odataNextLink, seen.insert(nextLink).inserted else {
                throw Self.unreadablePage("folder delta has no next link, or repeats one")
            }
            next = nextLink
        }
    }
}

// MARK: - Bookmarks

/// The account part of an Outlook change bookmark (`Account.lastHistoryId`):
/// `{"v":1,"folders":"<mail-folder delta link>"}`. Anything else stored there
/// (an older build's Inbox delta link) reads as no bookmark.
struct OutlookAccountCursor: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var v = OutlookAccountCursor.currentVersion
    let folders: String

    init(folders: String) { self.folders = folders }

    init?(raw: String?) {
        guard let raw, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(OutlookAccountCursor.self, from: data),
              decoded.v == Self.currentVersion else { return nil }
        self = decoded
    }

    var encoded: String {
        guard let data = try? JSONEncoder().encode(self), let text = String(data: data, encoding: .utf8) else {
            preconditionFailure("OutlookAccountCursor always encodes")
        }
        return text
    }
}

/// One folder's Outlook change bookmark (`Folder.changeCursor`).
struct OutlookFolderCursor: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum Phase: String, Codable, Sendable {
        /// The chain's first round: every message in the folder.
        case baseline
        /// Later rounds: what changed since the last one.
        case tracking
    }

    enum Selection: String, Codable, Sendable {
        /// The header fields (`ExchangeGraphMessageRequest.readChanges`, the Inbox).
        case header
        /// `GraphAPI.stateSelection` (every other folder).
        case state

        var selection: GraphMessageSelection {
            switch self {
            case .header: return ExchangeGraphMessageRequest.readChanges.selection
            case .state: return GraphAPI.stateSelection
            }
        }
    }

    var v = OutlookFolderCursor.currentVersion
    var phase: Phase
    var select: Selection
    /// The link to read next: a baseline's next page, a round's next page, or the
    /// delta link of the last completed round. Nil = page 1 of a new chain.
    var next: String?
    /// The first counted failure since the folder's last good page.
    var failingSince: Date?

    static func fresh(role: FolderRole) -> OutlookFolderCursor {
        OutlookFolderCursor(phase: .baseline, select: role == .inbox ? .header : .state)
    }

    init(phase: Phase, select: Selection, next: String? = nil, failingSince: Date? = nil) {
        self.phase = phase
        self.select = select
        self.next = next
        self.failingSince = failingSince
    }

    /// Nil when absent, unreadable or of another version: the folder starts a
    /// new chain.
    init?(raw: String?) {
        guard let raw, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(OutlookFolderCursor.self, from: data),
              decoded.v == Self.currentVersion else { return nil }
        self = decoded
    }

    var encoded: String {
        guard let data = try? JSONEncoder().encode(self), let text = String(data: data, encoding: .utf8) else {
            preconditionFailure("OutlookFolderCursor always encodes")
        }
        return text
    }

    /// Page 1 of the same baseline.
    mutating func restartBaseline() {
        next = nil
    }
}

// MARK: - Read state

/// What one read may still send: `SyncConfig.graphChangeReadRequestsPerSecond`
/// times its read budget, and nothing once the budget has ended.
struct ChangeReadAllowance {
    let context: ChangeContext
    private(set) var requestsLeft: Int

    init(context: ChangeContext) {
        self.context = context
        let allowed = (SyncConfig.graphChangeReadRequestsPerSecond * context.secondsLeft).rounded(.down)
        self.requestsLeft = Int(min(allowed, Double(Int.max / 2)))
    }

    func canSend(_ requests: Int) -> Bool { context.hasBudget() && requestsLeft >= requests }

    /// Charged before the requests are sent.
    mutating func charge(_ requests: Int) { requestsLeft -= requests }
}

/// Records and removals collected for one folder, collapsed by message id (the
/// latest wins). A page cut short keeps what it did read: a record never moves
/// the bookmark by itself, so applying it early only saves the next pass a
/// header fetch.
struct CollectedChanges {
    private var order: [String] = []
    private var recordsById: [String: ChangeRecord] = [:]
    private var removed: Set<String> = []

    mutating func add(_ record: ChangeRecord) {
        if recordsById[record.messageId] == nil, !removed.contains(record.messageId) { order.append(record.messageId) }
        removed.remove(record.messageId)
        recordsById[record.messageId] = record
    }

    mutating func remove(_ id: String) {
        if recordsById[id] == nil, !removed.contains(id) { order.append(id) }
        recordsById[id] = nil
        removed.insert(id)
    }

    var records: [ChangeRecord] { order.compactMap { recordsById[$0] } }
    var removals: [String] { order.filter { removed.contains($0) } }
    /// Messages this read has answered for the re-read list: removed, or with a
    /// record carrying every field the apply keeps back (read state, flag, user
    /// labels). A message with only a partial record is still read again in full.
    var answeredIds: Set<String> {
        Set(recordsById.filter { $0.value.carriesKeptBackFields }.keys).union(removed)
    }
}

private enum FolderReadEnding {
    case baselineDone
    case roundDone
    case cut
    case refused(Int)
    case failed(any Error, counted: Bool)
}

private struct DeltaPage {
    let records: [GraphDeltaMessage]
    /// Full headers by id, for a page that carried the header fields.
    let headers: [String: MessageHeaderInfo]
    let nextLink: String?
    let deltaLink: String?
}

private typealias FolderDeltaRound = (records: [GraphDeltaFolder], deltaLink: String)?

/// A message delta record decoded as a full message (the Inbox's selection),
/// or a removal.
private struct GraphDeltaFullMessage: Decodable {
    let removed: GraphRemoved?
    let message: GraphMessage?

    enum CodingKeys: String, CodingKey { case removed = "@removed" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        removed = try container.decodeIfPresent(GraphRemoved.self, forKey: .removed)
        message = removed == nil ? try GraphMessage(from: decoder) : nil
    }
}
