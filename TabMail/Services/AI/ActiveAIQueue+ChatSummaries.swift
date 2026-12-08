/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// The chat view's requests (ADR-IOS-114): what a shown chat (its open, its database observation and
/// its re-checks, a row coming on screen) and the background walk ask the queue for: summaries with
/// their text messages, and the AI Suggestion of each thread's newest email with its text message.
extension ActiveAIQueue {
    /// Whether a chat job (a summary or a reply) may be asked for this email: never for a draft. A
    /// draft's text is the user's unsent words, and they never leave the device (ADR-IOS-114 decision 8),
    /// whichever caller asks: the shown chat (its open, its database observation and its re-checks,
    /// an email joining it), a row coming on screen, the walk or a twin's hand-back. Decided from
    /// the email's OWN folder role, read with the row, so it never depends on what a screen loaded
    /// (the chat's context reads only its members' accounts' folders). An email whose folder row is
    /// missing is refused too (fail closed): its role is unknown, and the next sync writes the
    /// folder and a later ask or walk asks again.
    nonisolated static func chatSummaryAllowed(_ message: MessageHeader, db: Database) throws -> Bool {
        guard let folder = try Folder.fetchOne(db, key: message.folderId) else { return false }
        return folder.role != .drafts
    }

    /// Summaries for the emails a shown chat asks for (ADR-IOS-114): its newest
    /// `ChatViewConfig.summaryWindow` and the emails shown, newest first, at the open, each re-show
    /// and each queue rebuild; each that changed in the database; and each older email as it comes
    /// on screen. Each one that lacks a summary with a text message, the user's own included,
    /// goes to the FRONT of the queues in the order given: every request goes in front of the
    /// earlier ones. A member with its body gets a chat summary job now; one without goes to the
    /// front of the body queue (`ActiveBodyQueue`; tests pass `requestBodies`), and nothing is kept
    /// for it: the shown chat observes the row and asks again once its body lands, whatever writes
    /// it. A draft is never asked for (`chatSummaryAllowed`), whatever the caller passed: it gets no
    /// job and no body request. The caller checks `ChatViewConfig`.
    ///
    /// `newestId`: the thread's newest email, when the caller passes it among `members`. Its AI
    /// Suggestion is asked for too, after the summaries, when it lacks one with a text message
    /// (`replyDone`), unless it is the user's own email (`EmailFilter.isSelfSent`: the chat shows no
    /// suggestion on the user's turn). The caller passes it only when the chat does not count the
    /// email as the user's own (`ChatThread.newestForReply`, whose `isOwn` also knows a Sent folder). A suggestion stored before the text message existed is asked
    /// for again this way (ADR-IOS-114 decision 8). Without its body it goes to the body queue as above.
    func enqueueChatSummaries(
        _ members: [MessageHeader],
        newestId: String? = nil,
        requestBodies: (@Sendable ([MessageHeader]) async -> Void)? = nil
    ) async {
        let ids = members.map(\.id)
        guard var rows = try? await dbPool.read({ db in
            try MessageHeader.filter(keys: ids).fetchAll(db).filter { try Self.chatSummaryAllowed($0, db: db) }
        }) else { return }
        let unsummarized = rows.filter { $0.summaryBlurb?.isEmpty ?? true }.map(\.id)
        // The restore's write is its own statement, so the log and the post below sit outside it
        // in the source too (rule 12's write-context fence, `DiagnosticPrintGateTests`).
        let restored: [String: MessageHeader] = unsummarized.isEmpty ? [:] : ((try? await dbPool.write({ db in
            try Self.restoreSummariesFromCache(headerIds: unsummarized, db: db)
        })) ?? [:])
        if !restored.isEmpty {
            rows = rows.map { restored[$0.id] ?? $0 }
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatSummaries] restored \(restored.count) from cache")
            }
            // The open chat's view model re-reads a shown row's AI fields on this
            // notification, as the other AI writers post it: without it the restored summary
            // reaches the chat only at its next open (#1838).
            let restoredIds = Array(restored.keys)
            await MainActor.run {
                for id in restoredIds {
                    NotificationCenter.default.post(name: .messageDataDidChange, object: id)
                }
            }
        }
        let position = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let fresh = rows.sorted { (position[$0.id] ?? 0) < (position[$1.id] ?? 0) }
        var jobs: [AIJob] = []
        var needBody: [MessageHeader] = []
        for member in fresh where !Self.summaryDone(member, forChat: true) {
            if member.bodyComplete {
                jobs.append(Self.chatJob(member, .summary))
            } else {
                needBody.append(member)
            }
        }
        if let newest = fresh.first(where: { $0.id == newestId }), Self.chatReplyWanted(newest) {
            if newest.bodyComplete {
                jobs.append(Self.chatJob(newest, .reply))
            } else if !needBody.contains(where: { $0.id == newest.id }) {
                needBody.append(newest)
            }
        }
        if !needBody.isEmpty {
            if let requestBodies {
                await requestBodies(needBody)
            } else {
                await ActiveBodyQueue.shared.enqueueBatch(needBody, first: true)
            }
        }
        enqueueChatJobs(jobs, origin: "open", first: true)
    }

    /// Gives each of `headerIds` that has no summary the one the AI cache holds for its email
    /// (`MessageAICache.restoreIfCached`, which also finds the email's entry made in another folder
    /// of its account, #1832), before a shown chat asks the model for one: a row made again after
    /// its email moved (an archive on another client, a reset) gets its results back instead of a
    /// new model call. Reads each row in this write, so a summary written since the caller's read
    /// is kept. Returns the rows it changed, by id. The background walk (`chatWalkCandidates`) does
    /// not restore first: a walk job for such a row makes the summary again (at most one model call; the
    /// cached one stays).
    nonisolated static func restoreSummariesFromCache(headerIds: [String], db: Database) throws -> [String: MessageHeader] {
        var restored: [String: MessageHeader] = [:]
        for row in try MessageHeader.filter(keys: headerIds).fetchAll(db) where row.summaryBlurb?.isEmpty ?? true {
            var header = row
            try MessageAICache.restoreIfCached(into: &header, accountId: header.accountId, folderPath: header.folderPath, db: db)
            if try header.updateChanges(db, from: row) {
                restored[header.id] = header
            }
        }
        return restored
    }

    /// A chat job for `message`: a summary or a reply, window-exempt, any folder (`AIJob.forChat`).
    nonisolated static func chatJob(_ message: MessageHeader, _ type: AIJob.JobType) -> AIJob {
        AIJob(headerId: message.id, accountId: message.accountId, jobType: type, windowExempt: true, forChat: true)
    }

    /// Whether the chat asks for the AI Suggestion of a thread's newest email: it lacks one with
    /// a text message (`replyDone`), and it is not from one of the user's addresses
    /// (`EmailFilter.isSelfSent`: the chat shows no suggestion on the user's turn, and
    /// `processReply` filters it). An email in a Sent folder sent from an alias is the user's own
    /// too: each caller leaves it out by its folder (the walk's Sent folder ids, the open's
    /// `ChatThread.newestForReply`). Read outside any database read: the address set may be loaded from the database
    /// on first use.
    nonisolated static func chatReplyWanted(_ newest: MessageHeader) -> Bool {
        !replyDone(newest, forChat: true) && !EmailFilter.isSelfSent(newest.fromAddress)
    }

    /// The opened email's action tag, asked at a chat's open (ios#1764): the chat loads no body, so
    /// the open-time pass that came with one (`AccountManager.processOpenedMessage`) is asked here
    /// instead, read from the local search text like every queue job. Only for an Inbox email with
    /// its body downloaded and a summary but no action tag: an email without a summary gets its
    /// action from the summary job's chain (`chainedActionJob`, window-exempt after a chat summary),
    /// and one without its body waits for the body queue, as before. Window-exempt, as every open
    /// is (ADR-IOS-078); Inbox-scoped, never `forChat`. Decided from the header the caller holds,
    /// with no read: the executor reads the row again.
    nonisolated static func openedActionJob(_ message: MessageHeader) -> AIJob? {
        guard message.isInInbox, message.actionTag == nil, message.bodyComplete,
              summaryDone(message, forChat: false) else { return nil }
        return AIJob(headerId: message.id, accountId: message.accountId, jobType: .action, windowExempt: true)
    }

    /// Admit chat jobs (`chatJob`: summaries and replies, window-exempt, any folder), and the chat
    /// open's action job (`openedActionJob`). `first`: they go to the front of the queue in the
    /// given order, pending ones already queued included.
    func enqueueChatJobs(_ offered: [AIJob], origin: String, first: Bool = false) {
        var admitted = 0
        var jobs: [AIJob] = []
        for job in offered {
            guard !retiredForProcess(job) else { continue }
            jobs.append(job)
            if admitOrUpgrade(job) != .rejected { admitted += 1 }
        }
        if first { storage.moveToFront(jobs) }
        guard admitted > 0 || (first && !jobs.isEmpty) else { return }
        BackgroundSyncLogger.logAIProcessing("Enqueued \(admitted) chat job(s) (\(origin), total: \(storage.count))")
        scheduleDispatch()
    }

    /// What the background walk asks for: the summaries, then the replies (`chatWalkCandidates`).
    struct ChatWalk {
        let summaries: [AIJob]
        let replies: [AIJob]
        var jobs: [AIJob] { summaries + replies }
    }

    /// The background walk: the newest `ChatViewConfig.summaryWindow` emails of each thread of the
    /// newest `SyncConfig.maxRecentEmails` Inbox rows (any folder), each that has its body and no
    /// summary with a text message: what a chat asks for when it opens. Drafts are not the chat's
    /// to ask for, so they are left out before the window is taken: no chat job is ever asked for a
    /// draft, and the window holds the thread's newest real emails. A member whose body is not
    /// downloaded yet is picked up by a later walk once backfill has fetched it.
    ///
    /// Each thread is looked up once: an Inbox row that an earlier lookup reached through the
    /// thread's reference links, started from a row with the same `threadId`, has the same thread
    /// (`ThreadDetection.related`), so it is skipped. A row reached only through a native thread id
    /// or the thread's `computedThreadId`, or started under another one, is looked up itself, so no
    /// email of its thread is lost.
    ///
    /// It runs at the end of `repopulateFromDatabase` with the chat view on: every `syncStartup`
    /// (launch, each foreground return and foreground poll, every push wake, BGAppRefresh and
    /// BGProcessing), AI re-enable and the AI redrives; never on drain.
    ///
    /// From the same rows, each thread's newest email gets a reply job when it has its body, is not
    /// in a Sent folder (the user's own, an alias's included, as the chat's `isOwn` counts it) and
    /// the chat wants its AI Suggestion (`chatReplyWanted`), as an open asks for it: a suggestion
    /// stored before the text message existed is asked for again (ADR-IOS-114 decision 8). The
    /// folder read that finds the Drafts folders finds the Sent folders too. No other read.
    nonisolated static func chatWalkCandidates(pool: DatabasePool) throws -> ChatWalk {
        let (inbox, draftFolderIds, sentFolderIds) = try pool.read { db in
            let rows = try MessageHeader.fetchAll(db, sql: """
                SELECT * FROM messageHeader
                WHERE isInInbox = 1
                ORDER BY date DESC, id DESC
                LIMIT ?
            """, arguments: [SyncConfig.maxRecentEmails])
            let folders = try Row.fetchAll(db, Folder.select(Column("id"), Column("role"))
                .filter([FolderRole.drafts.rawValue, FolderRole.sent.rawValue].contains(Column("role"))))
            let ids: (FolderRole) -> Set<String> = { role in
                Set(folders.filter { ($0["role"] as String?) == role.rawValue }.map { $0["id"] as String })
            }
            return (rows, ids(.drafts), ids(.sent))
        }
        var seen = Set<String>()
        var members: [MessageHeader] = []
        var newestOfThreads: [MessageHeader] = []
        var seenNewest = Set<String>()
        /// Per `threadId` of the row a lookup started from: the ids its reference search reached.
        var linkedByThreadId: [String: Set<String>] = [:]
        for row in inbox {
            let threadKey = row.threadId ?? ""
            if linkedByThreadId[threadKey]?.contains(row.id) == true { continue }
            let related = try ThreadDetection.related(to: row, in: pool)
            linkedByThreadId[threadKey, default: []].formUnion(related.linkedIds)
            let thread = ([row] + related.messages)
                .filter { !draftFolderIds.contains($0.folderId) }
                .sorted { ($0.date, $0.id) > ($1.date, $1.id) }
            for member in thread.prefix(ChatViewConfig.summaryWindow) where seen.insert(member.id).inserted {
                members.append(member)
            }
            if let newest = thread.first, seenNewest.insert(newest.id).inserted {
                newestOfThreads.append(newest)
            }
        }
        return ChatWalk(
            summaries: members
                .filter { $0.bodyComplete && !Self.summaryDone($0, forChat: true) }
                .map { Self.chatJob($0, .summary) },
            replies: newestOfThreads
                .filter { $0.bodyComplete && !sentFolderIds.contains($0.folderId) && Self.chatReplyWanted($0) }
                .map { Self.chatJob($0, .reply) })
    }
}
