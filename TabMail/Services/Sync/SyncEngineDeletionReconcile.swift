/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

// MARK: - IMAP External-Deletion Reconcile (ADR-IOS-051)
//
// Raw-IMAP/iCloud accounts have no provider delta feed for deletions, so a
// message deleted externally (webmail, another client) below the windowed
// stale-detection UID floor used to persist in GRDB + FTS indefinitely
// (PROJECT_MEMORY "IMAP external-deletion blind spot", audit 2026-07-02).
// Two evidence-triggered mechanisms close the hole — no periodic jobs, work
// proportional to drift, UID everywhere (never date — ADR-IOS-042):
//
// Phase 1 — IDLE `VANISHED` (RFC 7162): the server NAMES the deleted UIDs.
//   `SyncScheduler` forwards them to `handleVanishedUIDs` for targeted
//   deletes. `.expunge` events carry SEQUENCE numbers (not UIDs) and cannot
//   be mapped safely — they remain generic poll triggers.
//
// Phase 2 — count-mismatch reconcile walk: for IMAP folders, local GRDB is a
//   partial mirror of the server folder (optimistic local deletes remove rows
//   immediately, so pending user deletions only LOWER local count). Therefore
//   `localHeaderCount > server messageCount` proves ghost rows exist.
//   (`local < server` is normal — backfill incomplete.) The evidence is
//   durable and recomputable (COUNT vs latest STATUS) — no persisted walk
//   state is needed; an interrupted walk simply re-triggers, and per-chunk
//   deletion shrinks the mismatch monotonically.
//
// Every deletion flows through `deleteServerConfirmedDeletions`, which applies
// the SAME protections as the windowed stale flow (`runSyncMessages`) and the
// SAME FTS-removal channel (`removeHeadersFromFTS`) — no parallel path.

/// Outcome of one deletion-reconcile walk (Phase 2).
struct DeletionReconcileOutcome: Sendable, Equatable {
    /// Headers deleted across all chunks.
    var deletedCount = 0
    /// Chunks whose UID SEARCH threw — NOTHING was deleted from them.
    var failedChunks = 0
    /// Chunks whose UID SEARCH returned successfully.
    var searchedChunks = 0
    /// True when the walk stopped early (connection error, UIDVALIDITY change,
    /// cancellation, DB failure). The trigger predicate re-fires next sync.
    var aborted = false
    /// Debug-readable abort cause (nil when not aborted).
    var abortReason: String?
    /// T4.S6 — set when the walk aborted specifically because a chunk's SELECT
    /// reported a UIDVALIDITY that DISAGREES with the epoch this walk was judging
    /// against. Typed rather than parsed back out of `abortReason`, so the caller's
    /// reaction trigger can never drift from the abort that produced it. `nil` for
    /// every other abort cause, including "uidValidity unreported" — an unknown is
    /// not a turnover and must not purge a folder.
    var uidValidityMismatch: (expected: UInt32, observed: UInt32)?
    /// Ghosts the server proved gone that a shield (a pending or recent user
    /// action) kept back this walk.
    var shieldedCount = 0

    /// Every chunk searched, nothing stopped the walk, nothing kept back.
    var finished: Bool { !aborted && failedChunks == 0 && shieldedCount == 0 }

    static func == (lhs: DeletionReconcileOutcome, rhs: DeletionReconcileOutcome) -> Bool {
        lhs.deletedCount == rhs.deletedCount &&
        lhs.failedChunks == rhs.failedChunks &&
        lhs.searchedChunks == rhs.searchedChunks &&
        lhs.aborted == rhs.aborted &&
        lhs.shieldedCount == rhs.shieldedCount &&
        lhs.abortReason == rhs.abortReason &&
        lhs.uidValidityMismatch?.expected == rhs.uidValidityMismatch?.expected &&
        lhs.uidValidityMismatch?.observed == rhs.uidValidityMismatch?.observed
    }
}

extension SyncEngine {

    // MARK: - Pure decision functions (selectStaleHeaders style — no DB/IO)

    /// Trigger predicate: ghost rows provably exist iff the local header count
    /// exceeds the server's live message count (plus tolerance). The reverse
    /// (`local < server`) is normal — backfill incomplete — and never triggers.
    nonisolated static func shouldReconcileDeletions(localCount: Int, serverCount: Int, tolerance: Int) -> Bool {
        localCount > serverCount + tolerance
    }

    /// Ghosts in one chunk: local UIDs the server's `UID SEARCH` did NOT list.
    /// Only meaningful for a SUCCESSFUL search response — a failed/thrown
    /// SEARCH must delete nothing (callers never reach this on failure).
    nonisolated static func selectGhostUIDs(localChunk: [UInt32], serverFound: Set<UInt32>) -> [UInt32] {
        localChunk.filter { !serverFound.contains($0) }
    }

    /// Chunk planner: ascending-UID chunks of `chunkSize` covering the local
    /// UID set. Sorted so a partial walk covers a contiguous low-UID prefix.
    nonisolated static func planReconcileChunks(uids: [UInt32], chunkSize: Int) -> [[UInt32]] {
        guard chunkSize > 0, !uids.isEmpty else { return [] }
        let sorted = uids.sorted()
        return stride(from: 0, to: sorted.count, by: chunkSize).map {
            Array(sorted[$0..<min($0 + chunkSize, sorted.count)])
        }
    }

    // MARK: - Walk core (orchestration over injected effects — unit-testable)

    /// Run the reconcile walk over the folder's local UID set. Pure
    /// orchestration: all effects (SEARCH, deletion) are injected so the
    /// invariants are unit-testable without IMAP:
    ///
    /// - A thrown SEARCH chunk deletes NOTHING from that chunk. Non-connection
    ///   errors skip the chunk and continue; connection/SELECT errors — and a
    ///   typed `ProviderError.uidValidityChanged` refusal (T4.S1) — abort.
    /// - UIDVALIDITY guard: `storedUidValidity` pins the expected value; any
    ///   mismatch — or an unreported (0) value — ABORTS the walk.
    /// - **`storedUidValidity == nil` ABORTS before the first SEARCH** with
    ///   reason `"epoch unverified"` (T4.S6b). See below.
    /// - A failed deletion (e.g. DB suspension, ADR-IOS-041/046) aborts —
    ///   abandon and let the trigger predicate re-fire next sync.
    /// - Deletion circuit breaker: `maxDeletions` caps cumulative deletions at
    ///   what the count evidence supports (expected mismatch + slack). The
    ///   walk's per-ghost proof is a single source — the SEARCH response — so
    ///   a response that ever parsed as falsely EMPTY (server quirk, protocol
    ///   regression) would read the whole chunk as ghosts. The cap turns that
    ///   worst case from "folder wiped" into "walk aborted before the
    ///   offending chunk, logged"; the fresh evidence next sync re-derives a
    ///   correct cap if deletions were legitimate.
    ///
    /// 🚨 **T4.S6b — the walk REFUSES on a nil stored epoch; it no longer ADOPTS
    /// one.** It used to take its first successful chunk's SELECT epoch as the
    /// expected value and persist it (`persistUidValidity`, the ONLY writer of
    /// `Folder.lastKnownUidValidity` that existed in `v1.6.38`), then judge every
    /// local UID against it. That is an ASSERTION, not an observation: this walk
    /// only ever runs on a folder that HOLDS ROWS (its trigger is
    /// `localHeaderCount > serverCount`, and `reconcileExternallyDeletedMessages`
    /// returns early on an empty UID set), and nothing about those rows proves they
    /// belong to the epoch the server happens to report now. If the numbering HAD
    /// turned over, "the server did not list UID n" is true of every one of them and
    /// the walk deletes the whole folder — the shipped mass-deletion path.
    ///
    /// The `NOT EXISTS` term T4.S6b added to `bootstrapFolderUidValidity` makes the
    /// WRITE a no-op for a populated folder, but on its own that is STRICTLY WORSE:
    /// the walk would still adopt the epoch in memory and still delete, having lost
    /// even the durable record of what it judged against. The refusal is the half
    /// that matters. Fail-closed, and consistent with this function's own rule —
    /// never delete on uncertainty.
    ///
    /// The refusal is BOUNDED, not permanent: `SyncEngine
    /// .verifyAndBootstrapPrePopulatedFolderEpoch` runs at the head of
    /// `runSyncMessages` and at the head of full sync's reconcile loop — i.e. before
    /// every trigger that can reach this walk — and either stamps the folder (proof
    /// by FETCH) or hands it to the purge-and-resync reaction. A folder still nil
    /// here is one whose server reports no UIDVALIDITY at all, and such a server's
    /// SEARCH would abort this walk at the `result.uidValidity != 0` guard anyway.
    ///
    /// No trigger is fired on this leg. `AccountManager.fireUidValidityChangeHandler`
    /// takes a NON-OPTIONAL stored epoch, and `runUidValidityResetReaction` refuses
    /// to start on a folder whose stored epoch is nil and which is not already
    /// quarantined — there is no turnover to be right about here, only an unproven
    /// numbering, which is the verified door's subject and not this walk's.
    nonisolated static func runDeletionReconcileWalk(
        localUIDs: [UInt32],
        chunkSize: Int,
        storedUidValidity: Int?,
        maxDeletions: Int,
        interChunkDelaySeconds: TimeInterval,
        search: @Sendable ([UInt32]) async throws -> UIDExistenceResult,
        deleteGhosts: @Sendable ([UInt32]) async throws -> Int,
        outOfTime: @Sendable () -> Bool = { false }
    ) async -> DeletionReconcileOutcome {
        var outcome = DeletionReconcileOutcome()
        guard let expectedValidity = knownUidValidity(storedUidValidity)
            .flatMap({ UInt32(exactly: $0) }) else {
            outcome.aborted = true
            outcome.abortReason = "epoch unverified"
            return outcome
        }
        let chunks = planReconcileChunks(uids: localUIDs, chunkSize: chunkSize)

        for (index, chunk) in chunks.enumerated() {
            if Task.isCancelled {
                outcome.aborted = true
                outcome.abortReason = "cancelled"
                break
            }
            // A walk run by a pass with a deadline stops at it: the folder stays
            // due for its next listing, and nothing unchecked is deleted.
            if outOfTime() {
                outcome.aborted = true
                outcome.abortReason = "out of time"
                break
            }

            let result: UIDExistenceResult
            do {
                result = try await search(chunk)
            } catch {
                // Failed chunk ⟹ delete NOTHING from it (never remove on
                // uncertainty). Connection/SELECT errors abort the walk —
                // every later chunk would fail the same way; the trigger
                // predicate re-fires next sync. Other errors skip just this
                // chunk and continue.
                outcome.failedChunks += 1
                // T4.S1 — PORT of `v2final`'s arm in this same function, with its
                // ARGUMENT re-founded on v3's own throw site. A refusal that NAMES an
                // epoch disagreement is not an ordinary per-chunk failure: what is in
                // doubt is the whole mailbox's UID numbering, so `continue` would carry
                // every LATER chunk's "the server did not list UID n" into a delete
                // decision made against a numbering nothing has reconciled — the
                // mass-deletion shape this walk exists to refuse. Abort the WHOLE walk;
                // the trigger predicate is durable and re-fires next sync.
                //
                // This guards the walk's CONTRACT — `search` is an injected closure —
                // not one implementation of it, so it holds for whichever layer
                // (provider, pool, work queue) ends up raising the refusal.
                //
                // Classified BEFORE the string-matching connection/SELECT predicates,
                // as in the reference, so a typed cause is never reported as a
                // connection error.
                //
                // 🚨 NO reaction is fired from this leg — `uidValidityMismatch` stays
                // nil, per its own contract ("an unknown is not a turnover and must not
                // purge a folder"). On `v2final` the tracked SELECT inside `search`
                // threw this AND had already fired the change-reaction itself. On v3
                // the throw site is `IMAPProvider.requireUidValidity`, whose `stored`
                // is a QUEUED OPERATION's admitted epoch, not this folder's
                // `lastKnownUidValidity` — a different authority. A purge is
                // destructive and unrecoverable, so it may only ever be founded on this
                // walk's own stored-vs-observed comparison below. Aborting is the
                // fail-closed half and is sufficient: if the folder really did turn
                // over, the next pass's `verifyAndBootstrapPrePopulatedFolderEpoch` and
                // this walk's own epoch guard produce a properly founded mismatch.
                if case ProviderError.uidValidityChanged = error {
                    outcome.aborted = true
                    outcome.abortReason = "uidValidity changed: \(error)"
                    break
                }
                if isConnectionError(error) || isSelectFailedError(error) {
                    outcome.aborted = true
                    outcome.abortReason = "connection error: \(error)"
                    break
                }
                continue
            }
            outcome.searchedChunks += 1
            // An answer that arrives after the deadline is not acted on: no
            // deletion and no turnover evidence from it. The folder stays due.
            if outOfTime() {
                outcome.aborted = true
                outcome.abortReason = "out of time"
                break
            }

            // UIDVALIDITY guard — 0 means the SELECT did not report a value.
            // A changed (or unknowable) UIDVALIDITY invalidates every local
            // UID, so a "not found" result proves nothing: ABORT. The
            // UID-remap/resync machinery owns that case (ADR-IOS-051).
            guard result.uidValidity != 0 else {
                outcome.aborted = true
                outcome.abortReason = "uidValidity unreported"
                break
            }
            guard result.uidValidity == expectedValidity else {
                outcome.aborted = true
                outcome.abortReason = "uidValidity changed (\(expectedValidity) → \(result.uidValidity))"
                // T4.S6: the walk's own abort is also the strongest evidence of
                // a turnover this engine ever produces — the SELECT that served
                // this chunk reported a different epoch than the one the local
                // UIDs belong to. Recorded for the caller to fire the reaction;
                // this pure function stays free of side effects.
                outcome.uidValidityMismatch = (expected: expectedValidity, observed: result.uidValidity)
                break
            }

            let ghosts = selectGhostUIDs(localChunk: chunk, serverFound: result.found)
            if !ghosts.isEmpty {
                // Circuit breaker: deleting this chunk would exceed what the
                // count evidence supports — abort BEFORE deleting anything
                // from it (never delete on inconsistent evidence). If the
                // excess ghosts are real, next sync's fresh counts raise the
                // cap and the re-triggered walk finishes the job.
                if outcome.deletedCount + ghosts.count > maxDeletions {
                    outcome.aborted = true
                    outcome.abortReason = "deletion cap exceeded (cap=\(maxDeletions), alreadyDeleted=\(outcome.deletedCount), chunkGhosts=\(ghosts.count))"
                    break
                }
                do {
                    let deleted = try await deleteGhosts(ghosts)
                    outcome.deletedCount += deleted
                    outcome.shieldedCount += max(0, ghosts.count - deleted)
                } catch {
                    // DB write failure (e.g. suspension) — abandon the walk and
                    // retry on the next trigger (ADR-IOS-046 abandon-on-suspend).
                    outcome.aborted = true
                    outcome.abortReason = "delete failed: \(error)"
                    break
                }
            }

            if index < chunks.count - 1 && interChunkDelaySeconds > 0 {
                try? await Task.sleep(for: .seconds(interChunkDelaySeconds))
            }
        }
        return outcome
    }

    // MARK: - Shared server-confirmed deletion path (Phases 1 + 2 both land here)

    /// Delete local headers for provider ids the server has CONFIRMED absent, applying
    /// the SAME protections as the windowed stale flow in `runSyncMessages`
    /// (SyncEngineFullSync.swift): pending ops targeting this folder (source
    /// OR destination — an optimistic move places the row at the destination
    /// with the source UID), recently-completed ops (server-lag bridge), and
    /// in-flight outbox sends (sent folder only). Load pending ops INSIDE the
    /// write transaction (TOCTOU — see PendingOperationSnapshot).
    ///
    /// Protected rows survive this pass; remote-wins is settled by the existing
    /// drain conflict handling (the op no-ops server-side and is dropped), and
    /// the count-mismatch evidence re-fires the reconcile after the queue drains.
    ///
    /// `ids` are provider message ids (`MessageHeader.messageId`): the UID as a
    /// string for IMAP, the provider's own id elsewhere. This is the ONE removal
    /// path for every server-confirmed deletion — IDLE VANISHED, the count-mismatch
    /// walk and the catch-up listing (ADR-IOS-107) all land here.
    ///
    /// Returns the deleted rows (their ids go to the FTS-removal channel).
    nonisolated static func deleteConfirmedGhostHeaders(
        folderId: String,
        folderPath: String,
        accountId: String,
        folderRole: FolderRole,
        ids: [String],
        recentlyCompleted: [String: Date],
        db: Database
    ) throws -> [MessageHeader] {
        try deleteConfirmedGhostHeadersReportingProtected(
            folderId: folderId, folderPath: folderPath, accountId: accountId, folderRole: folderRole,
            ids: ids, idsAreUniqueInAccount: false, recentlyCompleted: recentlyCompleted, db: db
        ).deleted
    }

    /// The removal core itself. Also reports the provider ids of the rows a
    /// protection kept, so the change apply can read them again on the next pass
    /// (ADR-IOS-111).
    ///
    /// `idsAreUniqueInAccount`: the provider's ids name one message across the whole
    /// account (Gmail, Graph), so the user's pending action on the same message
    /// from ANY folder protects the row here too (the account-wide identity term).
    /// False for ids that are only unique in their folder (an IMAP UID), where the
    /// same id in another folder is a different message.
    nonisolated static func deleteConfirmedGhostHeadersReportingProtected(
        folderId: String,
        folderPath: String,
        accountId: String,
        folderRole: FolderRole,
        ids: [String],
        idsAreUniqueInAccount: Bool,
        recentlyCompleted: [String: Date],
        db: Database
    ) throws -> (deleted: [MessageHeader], protectedMessageIds: [String]) {
        guard !ids.isEmpty else { return ([], []) }

        // Load candidate rows by EXACT messageId membership (messageId IS the
        // UID for IMAP — pure membership, no UID/date window; ADR-IOS-042-safe).
        var candidates: [MessageHeader] = []
        let sqlChunkSize = SyncConfig.sqlChunkSize
        for start in stride(from: 0, to: ids.count, by: sqlChunkSize) {
            let end = min(start + sqlChunkSize, ids.count)
            let chunk = Array(ids[start..<end])
            candidates += try MessageHeader
                .filter(Column("folderId") == folderId && chunk.contains(Column("messageId")))
                .fetchAll(db)
        }
        guard !candidates.isEmpty else { return ([], []) }

        // SAME protection set as the stale flow (see runSyncMessages).
        let pendingOps = try PendingOperation.fetchAll(db)
        let opsTargetingThisFolder = pendingOps.filter {
            $0.accountId == accountId && ($0.folderPath == folderPath || $0.destinationPath == folderPath)
        }
        var pendingAllIds = Set(opsTargetingThisFolder.flatMap(\.messageIds))
        if idsAreUniqueInAccount {
            // The account-wide identity term: any op of this account on the same
            // message, whichever folder it was queued from.
            pendingAllIds.formUnion(pendingOps.filter { $0.accountId == accountId }.flatMap(\.messageIds))
        }

        var outboxProtectedRfc822s = Set<String>()
        if folderRole == .sent {
            let outboxRfc822s = try String.fetchAll(db, sql: """
                SELECT sentMessageId FROM outboxMessage
                WHERE accountId = ? AND sentMessageId IS NOT NULL
            """, arguments: [accountId])
            for raw in outboxRfc822s {
                outboxProtectedRfc822s.insert(EmailFilter.normalizeMessageId(raw))
            }
        }

        let isProtected: (MessageHeader) -> Bool = { msg in
            pendingAllIds.containsAnyKey(messageId: msg.messageId, rfc822MessageId: msg.rfc822MessageId) ||
            recentlyCompleted[msg.messageId] != nil ||
            (msg.rfc822MessageId.map { recentlyCompleted[$0] != nil } ?? false) ||
            (msg.rfc822MessageId.map { outboxProtectedRfc822s.contains($0) } ?? false)
        }

        let deletable = candidates.filter { !isProtected($0) }
        for msg in deletable {
            // The returned rows' ids go to `removeHeadersFromFTS`, which since Stage D
            // releases `.body` alongside `.searchIndex` — there is no FK cascade
            // behind `messageBody` any more. MessageAICache survives by design.
            try msg.delete(db)
        }
        return (deletable, candidates.filter(isProtected).map(\.messageId))
    }

    /// Instance wiring for the shared deletion path: write transaction +
    /// FTS removal via the SAME channel the stale flow uses
    /// (`staleIds → removeHeadersFromFTS`) + unread recount.
    /// Throws on DB failure so callers can abort (never mask failures).
    ///
    /// `answerEpoch`: the UIDVALIDITY the answer that named `ids` was read
    /// under. Checked INSIDE the deleting transaction against the folder's
    /// stored epoch: after a turnover (or with one armed) the answer names
    /// UIDs of an older mailbox, so nothing is deleted (#755).
    @discardableResult
    func deleteServerConfirmedDeletions(folder: Folder, ids: [String], reason: String, answerEpoch: UInt32? = nil) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let folderId = folder.id
        let folderPath = folder.path
        let accountId = folder.accountId
        let folderRole = folder.role
        let deleted: [MessageHeader] = try await dbPool.write { db in
            if let answerEpoch {
                let row = try Row.fetchOne(
                    db, sql: "SELECT lastKnownUidValidity, uidValidityResetPendingAt FROM folder WHERE id = ?",
                    arguments: [folderId])
                let stored = Self.knownUidValidity(row?["lastKnownUidValidity"] as Int?).flatMap { UInt32(exactly: $0) }
                let armed = (row?["uidValidityResetPendingAt"] as DatabaseValue?).map { !$0.isNull } ?? false
                guard stored == answerEpoch, !armed else { return [] }
            }
            // Protection set read INSIDE the transaction (expiry-filtered at read),
            // so a completion landing during the SELECT/SEARCH that produced `ids`
            // is honoured — same rule as `runSyncMessages` (issue #106).
            return try Self.deleteConfirmedGhostHeadersReportingProtected(
                folderId: folderId,
                folderPath: folderPath,
                accountId: accountId,
                folderRole: folderRole,
                ids: ids,
                idsAreUniqueInAccount: false,
                recentlyCompleted: AccountManager.shared.liveRecentlyCompleted(),
                db: db
            ).deleted
        }
        guard !deleted.isEmpty else { return 0 }
        let deletedIds = deleted.map(\.id)
        if folderRole == .drafts {
            Task { [dbPool] in await DraftStore.removeDraftsGoneFromServer(entries: deleted, accountId: accountId, dbPool: dbPool) }
        }
        // REUSED wiring: same FTS-removal channel as the stale-deletion flow.
        removeHeadersFromFTS(deletedIds)
        await UnreadCountManager.shared.requestRecount(folderId: folderId)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Reconcile] \(folder.name): removed \(deletedIds.count) server-confirmed deleted messages (\(reason))")
        }
        // Always-on: the folder ROLE only; a user-named folder stays out of the log.
        BackgroundSyncLogger.log("reconcile[\(reason)]: \(folder.role) folder removed \(deletedIds.count)")
        return deletedIds.count
    }

    // MARK: - Phase 1: IDLE VANISHED handler

    /// Targeted deletes from an IDLE `VANISHED` UID set (RFC 7162) — the server
    /// names the deleted UIDs for free. The IDLE connection monitors INBOX
    /// (see `IMAPProvider.launchIdleConnection`), so the UIDs are inbox UIDs.
    /// Unknown UIDs are no-ops; rows protected by pending/recent ops survive
    /// (remote-wins is settled by the existing drain conflict handling).
    func handleVanishedUIDs(accountEmail: String, uids: [UInt32]) async {
        guard !uids.isEmpty else { return }
        do {
            let inbox: Folder? = try await dbPool.read { db in
                guard let account = try Account
                    .filter(Column("emailAddress") == accountEmail)
                    .fetchOne(db) else { return nil }
                return try Folder
                    .filter(Column("accountId") == account.id && Column("role") == FolderRole.inbox.rawValue)
                    .fetchOne(db)
            }
            guard let inbox else {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[Reconcile] VANISHED for \(accountEmail): no inbox folder resolved — skipping")
                }
                return
            }
            try await deleteServerConfirmedDeletions(folder: inbox, ids: uids.map(String.init), reason: "IDLE VANISHED")
        } catch {
            // DB failure (e.g. suspension) — abandon; the Phase 2 count-mismatch
            // trigger re-fires on the next sync pass (ADR-IOS-046).
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[Reconcile] VANISHED handling failed for \(accountEmail): \(error)")
            }
        }
    }

    // MARK: - Phase 2: count-mismatch-triggered reconcile walk

    /// Evidence-triggered reconcile walk for one IMAP folder. Callers evaluate
    /// `shouldReconcileDeletions` first (delta sync after its windowed pass;
    /// full sync per folder). Iterates the LOCAL UID set — not the server's
    /// UID space — in chunks of `SyncConfig.deletionReconcileChunkSize`,
    /// `UID SEARCH`es each chunk's explicit UID set, and deletes the UIDs the
    /// server did not list via the shared deletion path. Walk progress is NOT
    /// persisted: the trigger predicate is durable evidence, and per-chunk
    /// deletion shrinks the mismatch monotonically.
    ///
    /// `expectedGhosts` is the trigger's `localCount − serverCount` — the walk
    /// may never delete more than this plus `SyncConfig
    /// .deletionReconcileCapSlack` (circuit breaker; see
    /// `runDeletionReconcileWalk`).
    /// ADR-IOS-051 phase 2 on one folder whose listing just ran: the live local
    /// count against `serverCount`, that listing's own count, and the walk when
    /// they disagree. A walk that does not bring the count right (a failed
    /// SEARCH, an abort, a ghost a shield protects) leaves the folder's listing
    /// due (`FolderChangeState.listingDue`), so the next pass lists it again and
    /// gives phase 2 a fresh same-pass count; one that does clears it (#755).
    /// `deadline`: the pass's own deadline, when it has one. The walk stops there
    /// and the folder stays due; a pass holding the account's turn is bounded.
    ///
    /// The folder is marked due BEFORE the walk and cleared only by a walk that
    /// finished (every chunk searched, none failed, nothing kept back by a
    /// shield) and left the counts agreeing: a walk cut short, or a local count
    /// that agrees only because a user action moved a different row away, never
    /// clears it.
    func reconcileDeletionsAfterListing(folder: Folder, provider: any EmailProvider, serverCount: Int, logPrefix: String, deadline: Date? = nil) async {
        let folderId = folder.id
        let accountId = folder.accountId
        // The rows the server can list (a never-uploaded draft's placeholder is
        // not one): the walk only searches server UIDs.
        func localCount() async throws -> Int {
            try await dbPool.read { db in try Self.heldServerRowCount(folderId: folderId, accountId: accountId, db: db) }
        }
        // This check's own mark: it clears the bit only while no newer mark
        // (a later listing, or a later check) has replaced it.
        var ownMark: String?
        func writeDue(_ due: Bool, after previous: String?) async throws -> String? {
            try await dbPool.write { db -> String? in
                guard let raw = try Row.fetchOne(db, sql: "SELECT changeState FROM folder WHERE id = ?", arguments: [folderId]) else { return previous }
                var state = FolderChangeState(raw: raw["changeState"])
                var mark = previous
                if due {
                    mark = state.markListingDue()
                } else if let previous {
                    state.clearListingDue(ifMarkedBy: previous)
                } else {
                    return previous
                }
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [state.encoded, folderId])
                return mark
            }
        }
        do {
            let wasDue = try await dbPool.read { db in
                FolderChangeState(raw: try String.fetchOne(db, sql: "SELECT changeState FROM folder WHERE id = ?", arguments: [folderId])).listingDue
            }
            let before = try await localCount()
            let mismatch = Self.shouldReconcileDeletions(
                localCount: before, serverCount: serverCount, tolerance: SyncConfig.deletionReconcileCountTolerance)
            // An owed check (set by a walk cut short, or armed by a listing that
            // saw more rows held than the server counts) is walked even when the
            // counts now agree: a different row moving away can make them agree
            // while the ghost is still held. Nothing owed and nothing to walk:
            // finished.
            var walkFinished = !(wasDue || mismatch)
            if wasDue || mismatch {
                ownMark = try await writeDue(true, after: ownMark)
                if let deadline, Date() >= deadline {
                    walkFinished = false
                } else {
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("\(logPrefix) \(folder.name): local=\(before) > server=\(serverCount) — reconciling external deletions")
                    }
                    walkFinished = await reconcileExternallyDeletedMessages(
                        folder: folder, provider: provider, expectedGhosts: max(0, before - serverCount), deadline: deadline)
                }
            }
            let after = try await localCount()
            let unresolved = !walkFinished || Self.shouldReconcileDeletions(
                localCount: after, serverCount: serverCount, tolerance: SyncConfig.deletionReconcileCountTolerance)
            ownMark = try await writeDue(unresolved, after: ownMark)
        } catch {
            // Best effort: the evidence is durable and re-fires next sync.
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("\(logPrefix) reconcile trigger check failed for \(folder.name): \(error)")
            }
        }
    }

    /// True when the walk finished (`DeletionReconcileOutcome.finished`), or
    /// there was nothing to walk.
    @discardableResult
    func reconcileExternallyDeletedMessages(folder: Folder, provider: any EmailProvider, expectedGhosts: Int, deadline: Date? = nil) async -> Bool {
        guard let workQueue = workQueues[folder.accountId] else { return false }
        // Synchronous check-and-insert (no suspension point) — race-free under
        // actor reentrancy; prevents overlapping walks for the same folder.
        guard !deletionReconcileInFlight.contains(folder.id) else { return false }
        deletionReconcileInFlight.insert(folder.id)
        defer { deletionReconcileInFlight.remove(folder.id) }

        // Snapshot the local UID set (single TEXT column for ONE folder —
        // bounded: ~6 bytes/UID; paging by numeric UID would need a
        // CAST(messageId AS INTEGER) full scan PER PAGE, which is worse) and
        // the stored UIDVALIDITY, fresh from GRDB.
        let folderId = folder.id
        let snapshot: (uids: [UInt32], storedValidity: Int?)
        do {
            snapshot = try await dbPool.read { db in
                let ids = try String.fetchAll(db,
                    MessageHeader.select(Column("messageId")).filter(Column("folderId") == folderId)
                )
                let stored = try Folder.fetchOne(db, key: folderId)?.lastKnownUidValidity
                return (ids.compactMap { UInt32($0) }, stored)
            }
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[Reconcile] \(folder.name): snapshot read failed: \(error)")
            }
            return false
        }
        guard !snapshot.uids.isEmpty else { return true }

        let maxDeletions = max(expectedGhosts, 0) + SyncConfig.deletionReconcileCapSlack
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Reconcile] \(folder.name): walk START — \(snapshot.uids.count) local UIDs, chunk=\(SyncConfig.deletionReconcileChunkSize), storedUidValidity=\(snapshot.storedValidity.map(String.init) ?? "nil"), deletionCap=\(maxDeletions)")
        }

        let folderPath = folder.path
        let capturedFolder = folder
        // Every answer the walk deletes on was read under this epoch (it aborts
        // on any other); the delete re-checks it against the folder's stored one.
        let walkEpoch = Self.knownUidValidity(snapshot.storedValidity).flatMap { UInt32(exactly: $0) }
        let outcome = await Self.runDeletionReconcileWalk(
            localUIDs: snapshot.uids,
            chunkSize: SyncConfig.deletionReconcileChunkSize,
            storedUidValidity: snapshot.storedValidity,
            maxDeletions: maxDeletions,
            interChunkDelaySeconds: SyncConfig.deletionReconcileInterChunkDelaySeconds,
            search: { chunk in
                // Backfill etiquette (ADR-IOS-014 successor): route through the
                // account work queue at headerFetch priority; the pool
                // connection is checked out per chunk, so user actions
                // interleave between chunks.
                try await workQueue.execute(priority: .headerFetch) {
                    // The deadline is checked again when the chunk is actually sent:
                    // a wait for a queue slot may outlast it, and a SEARCH sent
                    // after it is never sent (the chunk fails, nothing is deleted,
                    // the folder stays due).
                    if let deadline, Date() >= deadline { throw CancellationError() }
                    // A provider with no presence answer cannot prove an absence:
                    // the chunk fails, and nothing is deleted.
                    guard let answer = try await provider.presentIds(folder: folderPath, uids: chunk) else {
                        throw ProviderError.messageNotFound
                    }
                    return answer
                }
            },
            deleteGhosts: { ghosts in
                try await self.deleteServerConfirmedDeletions(
                    folder: capturedFolder, ids: ghosts.map(String.init), reason: "reconcile walk",
                    answerEpoch: walkEpoch
                )
            },
            outOfTime: { deadline.map { Date() >= $0 } ?? false }
        )

        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Reconcile] \(folder.name): walk DONE — deleted=\(outcome.deletedCount) searchedChunks=\(outcome.searchedChunks) failedChunks=\(outcome.failedChunks) aborted=\(outcome.aborted)\(outcome.abortReason.map { " (\($0))" } ?? "")")
        }
        if outcome.deletedCount > 0 || outcome.aborted {
            BackgroundSyncLogger.log("reconcileWalk: role=\(folder.role.rawValue) deleted=\(outcome.deletedCount) failed=\(outcome.failedChunks) aborted=\(outcome.aborted)")
        }
        // T4.S6 — the walk REFUSED to delete because the epoch moved under it. That
        // refusal is the "stop" half; the reaction is the "recover" half. Without
        // this the folder stays permanently un-reconciled: the count mismatch that
        // triggered the walk never resolves, so the walk re-runs and re-aborts on
        // every cycle. Fired AFTER the walk has fully returned — the reaction
        // disconnects the provider, and doing that from inside the walk's own chunk
        // loop would tear down the connection it is still using.
        if let mismatch = outcome.uidValidityMismatch {
            AccountManager.shared.fireUidValidityChangeHandler(
                accountId: folder.accountId, folderPath: folderPath,
                storedValue: mismatch.expected, observedValue: mismatch.observed
            )
        }
        return outcome.finished
    }

    // ⚠ `persistFolderUidValidity(folderId:uidValidity:)` USED TO LIVE HERE and is
    // DELETED (T4.S6b). It was this walk's own bootstrap — the ONLY writer of
    // `Folder.lastKnownUidValidity` that existed in `v1.6.38` — and it is
    // unreachable now that `runDeletionReconcileWalk` refuses a nil stored epoch
    // instead of adopting the first chunk's SELECT. Do not reinstate it: a writer
    // here would be stamping the folder's EXISTING rows into an epoch nothing has
    // proven they belong to, which is precisely the assertion that disarms this
    // walk's own abort guard (ADR-IOS-051). The verified door
    // (`SyncEngine.verifyAndBootstrapPrePopulatedFolderEpoch`) owns that case.
}
