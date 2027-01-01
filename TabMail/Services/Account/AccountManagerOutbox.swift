/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail

/// One completed send's server-side draft cleanup, collected INSIDE the crash
/// recovery transaction and acted on outside it (network work must never run in
/// a write block). Carries the draft's durable rfc822 identity alongside its
/// server address so the `.deleteDraft` it queues can actually resolve — on IMAP
/// the address alone is a bare UID the provider refuses to act on. Mirrors
/// `v2final`'s `CompletedSendCleanupDisposition.ServerDraftCleanup`.
struct ServerDraftCleanup: Sendable, Equatable {
    let accountId: String
    let serverDraftId: String
    let gmailContainedMessageId: String?
    /// `queueDraftDelete`'s `gmailEntryId`.
    let gmailEntryId: String?
    let folderPath: String?
    let uidValidity: Int?
}

enum OutboxFinalizeError: Error {
    case outboxRowVanished(String)
    case outboxDeleteDidNotLand(String)
}

/// PORT — v2final `OutboxAdmissionError`, with the reference's absent-Draft
/// allowance intentionally SUBTRACTED. This forward-port requires a live exact
/// owner/generation in the same transaction that performs dedup/insert.
enum OutboxAdmissionError: LocalizedError, Equatable {
    case invalidInstanceEpoch
    case draftMissing(String)
    case draftOwnerMismatch(draftId: String)
    case draftGenerationMismatch(draftId: String)
    case inFlightGenerationMismatch(draftId: String)
    case ambiguousInFlightCandidates(draftId: String)
    case stillSending(draftId: String)

    var errorDescription: String? {
        switch self {
        case .invalidInstanceEpoch:
            "This compose session has an invalid generation. Close and reopen it before sending."
        case .draftMissing:
            "This draft changed while Send was being prepared. Close and reopen it before sending."
        case .draftOwnerMismatch:
            "This draft belongs to a different account. Close and reopen it before sending."
        case .draftGenerationMismatch:
            "This draft was changed by another compose session. Review the newer draft before sending."
        case .inFlightGenerationMismatch:
            "A different version of this draft is already being sent. Close and reopen it before sending."
        case .ambiguousInFlightCandidates:
            "More than one send is pending for this draft. Resolve the Outbox entries before sending again."
        case .stillSending:
            "TabMail is still sending this email. You can find it in the Outbox."
        }
    }
}

struct InFlightOutboxCandidate: FetchableRecord, Decodable, Equatable, Sendable {
    let id: String
    let instanceEpoch: String?
    let status: String
    /// The durable hold already stamped on this row. Carried so a DEDUPED send
    /// reports the deadline the drain will actually honour — the pre-existing
    /// row's — instead of the one the discarded new row would have had.
    let holdUntil: Date?
}

struct DraftSendAuthority: FetchableRecord, Decodable, Equatable, Sendable {
    let accountId: String
    let instanceEpoch: String?
}

struct CompletedSendCleanupDisposition: Sendable {
    let accountId: String
    let outboxDir: String?
    let draftDir: String?
    /// The original message whose row this send changed (replied/forwarded
    /// mark, or the cleared Reply tag), so an open email screen re-reads it.
    let changedOriginalHeaderId: String?
    let serverDraftCleanup: ServerDraftCleanup?
    let preservedMismatchedDraftId: String?
}


extension AccountManager {
    /// The account's Outbox emails not sent yet (queued, sending or failed, `sentAt` unset): what
    /// removing the account deletes unsent (#864). A row with `sentAt` set has gone out and only
    /// waits for its Sent copy. Read for the removal alert, and again inside the removal's delete.
    nonisolated static func unsentOutboxCount(_ db: Database, accountId: String) throws -> Int {
        try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM outboxMessage WHERE accountId = ? AND sentAt IS NULL",
            arguments: [accountId]) ?? 0
    }

    /// `unsentOutboxCount` for the removal alert. 0 when the row can't be read: the removal counts
    /// again in its own transaction and refuses when there are more than the alert said.
    nonisolated static func unsentOutboxCount(accountId: String) async -> Int {
        (try? await AppDatabase.dbPool.read { db in try unsentOutboxCount(db, accountId: accountId) }) ?? 0
    }
}

extension AccountManager {

    // MARK: - Outbox (Offline Send Queue)

    /// Queue a send operation to the outbox. Persists the draft + attachments to disk,
    /// then fires off a drain attempt. Throws if persistence fails — caller MUST
    /// surface the error to the user so the message is not silently lost.
    /// Returns the created outboxId AND the durable `holdUntil` stamped on that
    /// row, so the caller can hand both to `PendingSendService.present`. The
    /// deadline must travel with the id: it is anchored at persist START, so the
    /// caller — which only resumes once the awaited write has returned — cannot
    /// reconstruct it from its own clock (issue #76).
    ///
    /// `async`: the persistence runs through the ASYNC `dbPool.write` overload (in
    /// `persistQueuedSend`), so the `@MainActor` caller (`ComposeView.send`) is
    /// SUSPENDED — not blocked — while the single serialized writer is busy with a
    /// background write. A *synchronous* write here was the compose-dismiss freeze:
    /// the writer-serialization wait was transmitted 1:1 to the main thread (2–3 s
    /// on a contended writer). See PROJECT_MEMORY "Foreground-return UI freeze".
    ///
    /// Double-send firewall: if an in-flight (`.queued`/`.sending`) outbox row for
    /// this `draftId` already exists — a rapid double-tap, or async reentrancy
    /// during the now-suspended dismiss window — NO second row is created; the
    /// existing id is returned. (This is the persistence-layer guarantee; the UI
    /// `isSending` guard in ComposeView is the first line of defense.)
    ///
    /// `summaryService` makes the Send-time summary (`SentEmailSummary`): production uses
    /// `AIService.shared`; tests pass one built on a `FakeHTTP` session (AIService's own seam).
    ///
    /// `textVersion`: the email's text version already in hand (written with its body, sent
    /// unchanged; ADR-IOS-114 decision 10). Where the Send-time summary would run, it is kept as the
    /// user's words with the queue write (`SentEmailSummary.writeTextVersion`), apart from the
    /// summary, which is made all the same.
    ///
    /// `sentWordsKey`: the chat whose reply field asked for this email, while it keeps the words it
    /// sent (`ChatFieldWords.keepsSentWords`); they are deleted with the queue write.
    @discardableResult
    nonisolated func queueSend(
        draft: DraftMessage,
        from account: Account,
        replyToHeaderId: String? = nil,
        isForward: Bool = false,
        isReplyAll: Bool = false,
        serverDraftId: String? = nil,
        draftUidValidity: Int? = nil,
        draftServerFolderPath: String? = nil,
        serverDraftGmailMessageId: String? = nil,
        draftId: String,
        instanceEpoch: String,
        holdsForUndo: Bool = true,
        textVersion: String? = nil,
        sentWordsKey: String? = nil,
        summaryService: AIService = .shared
    ) async throws -> (outboxId: String, holdUntil: Date?) {
        let isDemo = account.id == DemoSeed.demoAccountId
        // Whether this send summarizes its email now, read once: the words and the summary follow
        // the one answer, and a setting changed meanwhile applies to the next send.
        let summarizes: Bool
        if isDemo {
            summarizes = true
        } else {
            summarizes = await SentEmailSummary.mayRun()
        }
        let writtenTextVersion = SentEmailSummary.textVersionToWrite(textVersion, summarizes: summarizes)
        let result = try await Self.persistQueuedSend(
            draft: draft,
            accountId: account.id,
            replyToHeaderId: replyToHeaderId,
            isForward: isForward,
            isReplyAll: isReplyAll,
            serverDraftId: serverDraftId,
            draftUidValidity: draftUidValidity,
            draftServerFolderPath: draftServerFolderPath,
            serverDraftGmailMessageId: serverDraftGmailMessageId,
            draftId: draftId,
            instanceEpoch: instanceEpoch,
            holdsForUndo: holdsForUndo,
            textVersion: writtenTextVersion,
            sentWordsKey: sentWordsKey
        )
        if DebugModeManager.isLoggingEnabled() {
            if result.deduped {
                BackgroundSyncLogger.logDebug("[Outbox] Deduped duplicate send for draftId=\(draftId) → existing outbox id=\(result.outboxId)")
            } else {
                BackgroundSyncLogger.logDebug("[Outbox] Queued send to \(draft.to.count) recipient(s) (id: \(result.outboxId))")
            }
        }

        // Queuing marked the original (#1490): an open email screen re-reads it
        // and the inbox shows the cleared Reply tag.
        if let originalId = result.changedOriginalHeaderId {
            NotificationCenter.default.post(name: .messageDataDidChange, object: originalId)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        }
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        // synchronous=NORMAL durability: the OutboxMessage row is committed, but NORMAL
        // does not fsync per commit. Harden the send NOW (async, off the compose-dismiss
        // path) so it survives an unclean power-off before the drain runs — a dropped send
        // is the outbox's cardinal sin. Skip on dedup (no new row was written).
        if !result.deduped {
            Task { await AppDatabase.checkpointForDurability() }
            // The chat view summarizes the email now, for its Sending bubble and its Sent copy,
            // its user's words or not (those stay apart and the bubbles show them first). The demo
            // account's sends (the tutorial's practice reply) are summarized on the device.
            let outboxId = result.outboxId
            if summarizes {
                Task {
                    if isDemo {
                        await SentEmailSummary.summarizeLocally(outboxId: outboxId)
                    } else {
                        await SentEmailSummary.summarize(outboxId: outboxId, aiService: summaryService)
                    }
                }
            }
        }
        Task { await self.drainOutbox() }
        return (result.outboxId, result.holdUntil)
    }

    /// In-flight outbox row id for `draftId`, or nil. The double-send firewall
    /// predicate: dedup ONLY against non-terminal (`.queued`/`.sending`/`.lookThenSend`/`.waits`) rows. A
    /// `.failed` row does NOT block — re-sending an explicitly-failed draft is
    /// legitimate user intention, not a duplicate. MUST be called inside the same
    /// write transaction as the insert so two concurrent sends can't both pass it
    /// (GRDB serializes writers → the 2nd transaction sees the 1st's row).
    nonisolated static func inFlightOutboxCandidates(
        accountId: String,
        draftId: String,
        db: Database
    ) throws -> [InFlightOutboxCandidate] {
        try InFlightOutboxCandidate.fetchAll(
            db,
            sql: """
                SELECT id, instanceEpoch, status, holdUntil
                FROM outboxMessage
                WHERE accountId = ? AND draftId = ?
                  AND status IN ('queued', 'sending', 'lookThenSend', 'waits')
                LIMIT 2
                """,
            arguments: [accountId, draftId])
    }

    /// Whether an Outbox row still holds this draft row: any status (queued, sending,
    /// failed, or sent and not yet finalized), since each keeps its draft until it
    /// completes or the person cancels it or moves it to Drafts. No account filter: the draft id
    /// is the draft table's primary key, and a send whose From account was changed
    /// stores that account on its Outbox row. A reply or forward compose never binds a
    /// held row (`ComposeDraftKey.resolve`), and the Drafts folder refuses to open one
    /// (`DraftOpenPreparation.prepare`, #1684). Bounded: the table holds only
    /// outstanding sends. Throws, so callers fail closed.
    nonisolated static func draftHeldByOutbox(draftId: String, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM outboxMessage WHERE draftId = ?)",
            arguments: [draftId]) ?? false
    }

    /// Pure persistence step of a queued send — the SINGLE SOURCE OF TRUTH for
    /// "turn this draft into (at most) one outbox row", with NO drain side effects
    /// (so tests can drive it deterministically). Saves attachments to disk
    /// (outside the txn), then in ONE async write transaction either dedups against
    /// an existing in-flight row (the firewall) or inserts the new row together with
    /// the original's replied/forwarded mark and cleared Reply tag
    /// (`markOriginalAtQueue`, #1490). A deduped send changes nothing.
    ///
    /// Returns the id of the outbox row that now represents this send (the freshly
    /// inserted one, or the pre-existing in-flight one when deduped), whether it
    /// deduped, that row's durable `holdUntil`, and the original message whose row
    /// this send changed, if any.
    ///
    /// `holdUntil` is returned because it is the ONLY authoritative statement of
    /// how long the send can still be undone, and it is anchored at persist START
    /// — before this function's `saveAttachments` disk write and its awaited
    /// `dbPool.write`. Any caller that offers the user an Undo affordance must
    /// bound that affordance by THIS value rather than by its own clock, or the
    /// affordance outlives the hold by exactly the persist latency (issue #76).
    nonisolated static func persistQueuedSend(
        draft: DraftMessage,
        accountId: String,
        replyToHeaderId: String?,
        isForward: Bool,
        isReplyAll: Bool = false,
        serverDraftId: String?,
        draftUidValidity: Int? = nil,
        draftServerFolderPath: String? = nil,
        serverDraftGmailMessageId: String? = nil,
        draftId: String,
        instanceEpoch: String,
        holdsForUndo: Bool = true,
        textVersion: String? = nil,
        sentWordsKey: String? = nil
    ) async throws -> (outboxId: String, deduped: Bool, holdUntil: Date?, changedOriginalHeaderId: String?) {
        guard !instanceEpoch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OutboxAdmissionError.invalidInstanceEpoch
        }
        var outbox = OutboxMessage(
            accountId: accountId,
            draft: draft,
            originalMessageHeaderId: replyToHeaderId,
            isForward: isForward
        )
        // A forward is never a reply-all; the forward mode wins if both arrive.
        outbox.isReplyAll = isReplyAll && !isForward
        outbox.serverDraftId = serverDraftId
        outbox.draftServerUidValidity = draftUidValidity
        outbox.draftServerFolderPath = draftServerFolderPath
        outbox.serverDraftGmailMessageId = serverDraftGmailMessageId
        outbox.draftId = draftId
        outbox.instanceEpoch = instanceEpoch
        // Hold the send until `queuedAt + undoHold + claimBuffer`. UI Undo button
        // is shown for `undoHold` (5 s) MEASURED FROM THE SAME `queuedAt`; drain
        // claim fires after the +1 s claim buffer. The 1 s gap eliminates TOCTOU
        // races between user-taps-Undo and the atomic claim transaction.
        //
        // `queuedAt` is captured here, at persist START, and is NOT a stored
        // column — which is why `holdUntil` is returned to the caller. The toast
        // cannot re-derive this instant: it is only reached after the awaited
        // write below returns.
        //
        // `holdsForUndo == false` (the guided tutorial's practice reply, owner
        // 2026-10-21) stores no hold: the drain may claim the row at once and
        // the toast offers no Undo, exactly as for a legacy NULL hold.
        let queuedAt = Date()
        outbox.holdUntil = holdsForUndo
            ? queuedAt.addingTimeInterval(SyncConfig.outboxUndoHoldSeconds + SyncConfig.outboxClaimBufferSeconds)
            : nil

        // Save attachments to disk first (outside DB transaction — a file I/O
        // failure must not leave an outbox row pointing at a half-written dir).
        if !draft.attachments.isEmpty {
            try OutboxMessage.saveAttachments(draft.attachments, dirName: outbox.id)
        }

        // Capture immutable, Sendable values for the @Sendable async write closure.
        let outboxToInsert = outbox
        let hadAttachments = !draft.attachments.isEmpty
        do {
            let result = try await AppDatabase.dbPool.write { db -> (outboxId: String, deduped: Bool, holdUntil: Date?, changedOriginalHeaderId: String?) in
                // PORT/SUBTRACT — the v2final authority projection and bounded
                // same-account census, strengthened to require the live Draft.
                // Replacement or disappearance fails closed before dedup/insert.
                guard let liveDraft = try DraftSendAuthority.fetchOne(
                    db,
                    sql: """
                        SELECT accountId, instanceEpoch
                        FROM draft
                        WHERE id = ?
                        LIMIT 1
                        """,
                    arguments: [draftId]) else {
                    throw OutboxAdmissionError.draftMissing(draftId)
                }
                guard liveDraft.accountId == accountId else {
                    throw OutboxAdmissionError.draftOwnerMismatch(draftId: draftId)
                }
                guard liveDraft.instanceEpoch == instanceEpoch else {
                    throw OutboxAdmissionError.draftGenerationMismatch(draftId: draftId)
                }

                let candidates = try inFlightOutboxCandidates(
                    accountId: accountId, draftId: draftId, db: db)
                guard candidates.count <= 1 else {
                    throw OutboxAdmissionError.ambiguousInFlightCandidates(draftId: draftId)
                }
                if let existing = candidates.first {
                    guard existing.instanceEpoch == instanceEpoch else {
                        throw OutboxAdmissionError.inFlightGenerationMismatch(draftId: draftId)
                    }
                    // Its `holdUntil` is no undo window: the time of its next try.
                    guard ![OutboxStatus.lookThenSend, .waits].map(\.rawValue).contains(existing.status) else {
                        throw OutboxAdmissionError.stillSending(draftId: draftId)
                    }
                    // The kept row's OWN hold governs — it was stamped when THAT
                    // send was persisted and may already have elapsed. Reporting
                    // this send's discarded deadline would offer an Undo the
                    // drain has long since stopped honouring.
                    return (existing.id, true, existing.holdUntil, nil)
                }
                // The original shows the send at once (#1490): its mark and the
                // cleared Reply tag are written in this transaction, and the row
                // records exactly what they changed, so an unsent removal undoes
                // only that (`revertQueuedOriginalChanges`).
                // The email's own Message-ID from the queue write, so a summary made at Send is
                // keyed to it (`SentEmailSummary`); the claim keeps it, and the send uses it.
                var row = outboxToInsert
                let senderEmail = try Account.fetchOne(db, key: accountId)?.emailAddress
                row.sentMessageId = AccountManager.generateMessageId(senderEmail: senderEmail ?? "user@tabmail.local")
                let changedOriginalHeaderId = try Self.markOriginalAtQueue(&row, db: db)
                // The reply field's words that asked for this email go as it is queued, so a restart
                // never brings back words already sent, nor loses words that were not (ADR-IOS-117).
                if let sentWordsKey { try ChatFieldWords.deleteKept(sentWordsKey, db: db) }
                try row.insert(db)
                // The text version already in hand goes in with the row as the user's words, so
                // the chat's Sending bubble never reads "Summarizing" for it
                // (`SentEmailSummary.writeTextVersion`).
                if let textVersion {
                    try SentEmailSummary.writeTextVersion(textVersion, outboxId: row.id, db: db)
                }
                return (row.id, false, row.holdUntil, changedOriginalHeaderId)
            }
            // Deduped → the attachments dir we just wrote (named by the discarded
            // new outbox.id) is orphaned; clean it up. The kept (existing) row owns
            // its own dir from its original queueSend.
            if result.deduped, hadAttachments {
                outbox.deleteAttachments()
            }
            return result
        } catch {
            // Clean up attachments if DB insert failed.
            outbox.deleteAttachments()
            throw error
        }
    }

    /// Generate an RFC822 Message-ID for a given sender email address.
    /// Format: <UUID@domain>
    nonisolated static func generateMessageId(senderEmail: String) -> String {
        let domain = senderEmail.split(separator: "@").last.map(String.init) ?? "tabmail.local"
        return "<\(UUID().uuidString)@\(domain)>"
    }

    /// Drain all queued outbox messages. Also retries pending Sent folder appends
    /// for messages that were sent but whose IMAP APPEND didn't complete.
    ///
    /// Serial design: picks the oldest ready (past-hold) queued message, sends it
    /// (a send longer than `outboxSendWaitSeconds` continues beside the round),
    /// sleeps `outboxMinSendGapSeconds` (global rate limit), then re-fetches. Per-
    /// iteration re-fetch catches messages whose hold expires during our sleep.
    /// An `attempted` set prevents transient-failure rows from being retried
    /// within this drain pass (they'd spin the loop forever). Two get another try in it: one
    /// its server postponed again (`.waits` with a new time), since the timer below no longer
    /// sees a time that ends during the pass, and one whose send was cut off while the network
    /// came back (`OutboxTry.allowsAnother`), once per reconnect.
    /// After the loop, if any waiting rows remain with future `holdUntil`, schedule a fire-and-
    /// forget wake-up Task for the earliest one.
    ///
    /// Only processes `.queued` messages and the `.waits` ones whose time has come — `.failed` messages require explicit
    /// user retry (swipe-to-retry sets status back to `.queued`).
    ///
    /// All DB writes use `do/catch` (never `try?`) because silent failures on
    /// status transitions can cause double-sends via crash recovery.
    ///
    /// `forLostAnswer`: the Outbox itself starts this round, for a lost answer, an email that waits, or a send that failed
    /// after the network had come back (`outboxAskedAt`).
    func drainOutbox(forLostAnswer: Bool = false) async {
        // Before the guards: a round that runs already serves this call too.
        if !forLostAnswer { outboxAskedAt = Date() }
        guard !isDrainingOutbox else {
            BackgroundSyncLogger.logDebug("[Outbox] Skipped drain — already draining")
            outboxRoundIsDue = true
            return
        }
        // This round serves it; offline, the reconnect does.
        outboxRoundIsDue = false
        // The demo account's provider is local (`DemoProvider`, no server), so
        // its sends drain offline: the tutorial's practice reply must reach
        // Sent with no network (ADR-IOS-038). Every other account waits for it.
        let online = NetworkMonitor.checkConnected()
        guard online || workQueues[DemoSeed.demoAccountId] != nil else {
            BackgroundSyncLogger.logDebug("[Outbox] Skipped drain — offline")
            return
        }
        let reachable: (String) -> Bool = { online || $0 == DemoSeed.demoAccountId }
        isDrainingOutbox = true
        defer {
            isDrainingOutbox = false
            if outboxReconcileIsDue {
                // Ends in a round, which serves `outboxRoundIsDue` too.
                Task { await reconcileOutbox() }
            } else if outboxRoundIsDue {
                // A message queued after this round's last look has no timer either. As the Outbox's own round: whoever
                // asked has set `outboxAskedAt` already.
                Task { await drainOutbox(forLostAnswer: true) }
            }
        }

        // Log non-queued messages for debugging (stuck/failed). Only fires when
        // there's something unusual to report.
        do {
            let stuckMessages = try await dbPool.read { db in
                try OutboxMessage
                    .filter(Column("status") != OutboxStatus.queued.rawValue)
                    .fetchAll(db)
            }
            for m in stuckMessages {
                BackgroundSyncLogger.logDebug("[Outbox] Stuck message: id=\(m.id) status=\(m.status) retryCount=\(m.retryCount) sentAt=\(String(describing: m.sentAt)) appendedToSent=\(m.appendedToSent) errorLen=\(m.errorMessage?.count ?? 0) toLen=\(m.to.count)")
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to check outbox state: \(error)")
        }

        // Phase 1: Retry pending Sent folder appends (sent but not yet appended)
        await drainPendingSentAppends(reachable: reachable)

        // Phase 2: Serial drain of ready (past-hold) queued messages.
        var attempted: [String: OutboxTry] = [:]
        var drainedCount = 0

        while !Task.isCancelled {
            // Before the read: what is asked during it may have come too late for it.
            outboxRoundIsDue = false
            // Fetch all queued, filter in Swift — `try?` on a closure returning
            // Optional would produce a double-Optional that doesn't auto-flatten.
            let queuedAll: [OutboxMessage] = (try? await dbPool.read { db in
                try OutboxMessage
                    .filter([OutboxStatus.queued, .waits].map(\.rawValue).contains(Column("status")))
                    .order(Column("createdAt").asc)
                    .fetchAll(db)
            }) ?? []
            guard let msg = queuedAll.first(where: {
                (attempted[$0.id]?.allowsAnother($0) ?? true) &&
                reachable($0.accountId) &&
                Self.isDue($0, at: Date()) &&
                (workQueues[$0.accountId] != nil || authFailedAccounts.contains($0.accountId))
            }) else { break }
            let thisTry = OutboxTry(msg)
            attempted[msg.id] = thisTry

            guard let (current, messageId) = await atomicClaim(msg) else { continue }

            // NOTE: local Draft deletion happens on send COMPLETION
            // (finalizeOutboxMessage), not at claim time. If SMTP fails
            // transiently, the draft stays in DraftStore so the user can
            // retry or edit.

            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            await sendWithinRound(current, messageId: messageId, reconnects: thisTry.reconnects)
            drainedCount += 1

            // Rate limit: sleep between sends. Global serial — all accounts
            // share this spacing. Acceptable trade-off for a rarely-deep outbox.
            try? await Task.sleep(
                nanoseconds: UInt64(SyncConfig.outboxMinSendGapSeconds * 1_000_000_000)
            )
        }

        if drainedCount > 0 {
            BackgroundSyncLogger.logDebug("[Outbox] Drained \(drainedCount) message(s)")
        }

        // Schedule a wake-up Task for the earliest still-pending future-hold
        // message. Handles the just-queued case AND app-relaunch: if queueSend
        // ran this session, its `Task { drainOutbox() }` triggered us and we
        // fell through the loop (hold still future); we schedule the wake-up
        // here. On relaunch, reconcileOutbox calls drainOutbox (line 854);
        // same flow.
        // `attempted` isn't in the filter: if a row was attempted and left
        // .queued (transient failure), no timer retries it — the next round does
        // (foreground, sync, queueSend, a reconnect).
        let earliest: OutboxMessage?
        do {
            let wakeNow = Date()
            earliest = try await dbPool.read { db in
                try Self.earliestFutureHoldWakeTarget(now: wakeNow, db: db)
            }
        } catch {
            earliest = nil
        }
        // After the read above: a wait that ends meanwhile is over for the look. Before the timer is armed: nothing may
        // wait between that and the end of the round, or a timer that fires at once finds the Outbox still draining.
        // Its own task, so a cancelled round starts the looks too.
        await Task { await self.startLooksForLostAnswers() }.value

        if let interval = Self.wakeUpDelay(for: earliest, at: Date()) {
            // One timer: a wait of hours outlives many rounds, and each would leave its own.
            outboxWakeUp?.cancel()
            // Only the end of a send's undo window is the user's own round.
            let forLostAnswer = earliest?.outboxStatus != .queued
            outboxWakeUp = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.drainOutbox(forLostAnswer: forLostAnswer)
            }
        }
    }

    /// The waiting row a wake-up timer must be armed for: the EARLIEST row whose
    /// `holdUntil` deadline has NOT yet elapsed.
    ///
    /// 🚨 THE FUTURE-HOLD PREDICATE IS THE WHOLE POINT (`IOS-OUTBOX-002`).
    /// Ordering by `holdUntil ASC` alone returns a legacy-NULL or already-elapsed
    /// hold FIRST — SQLite sorts NULL first under ASC, and a past instant sorts
    /// before a future one — so the caller's `hold > Date()` re-check failed on
    /// that shadowing row and NO timer was armed, even though a genuinely
    /// future-held row existed behind it. Such a row was then reached only by a
    /// later ordinary drain trigger (foreground, sync, another `queueSend`).
    ///
    /// This NARROWS the timer query; it widens nothing the drain acts on. Rows
    /// with a NULL or elapsed hold are already handled by the drain loop that
    /// runs above the timer, so excluding them from the *timer* removes no
    /// intention. `.queued`, `.lookThenSend` (the round looks for it in Sent)
    /// and `.waits` are considered; `.failed` still requires an explicit user Retry (Outbox
    /// Reliability Rule 8).
    ///
    /// `now` is a parameter, not `Date()` inside the query, so the caller's
    /// single instant decides both this selection and its own re-check.
    nonisolated static func earliestFutureHoldWakeTarget(
        now: Date,
        db: Database
    ) throws -> OutboxMessage? {
        try OutboxMessage
            .filter([OutboxStatus.queued, .lookThenSend, .waits].map(\.rawValue).contains(Column("status")))
            .filter(Column("holdUntil") > now)
            .order(Column("holdUntil").asc)
            .fetchOne(db)
    }

    /// How long the wake-up timer must sleep before the next autonomous drain,
    /// given the row `earliestFutureHoldWakeTarget` selected and the instant of
    /// the caller's re-check. `nil` ONLY when there is no such row at all.
    ///
    /// 🚨 AN ALREADY-ELAPSED DEADLINE MEANS "DRAIN NOW", NEVER "DO NOTHING".
    /// The selection and this re-check read the clock at two different instants
    /// with an `await dbPool.read` and the start of the looks in Sent between
    /// them, and the query's predicate is `holdUntil > now`. A row that was future when the query ran can therefore
    /// be past by the time the caller re-checks — and the drain loop above has
    /// already finished. A `hold > Date()` guard that simply fell through in
    /// that case armed NO timer at all and left the row `.queued` until some
    /// unrelated external trigger (foreground, sync, another `queueSend`)
    /// happened along. Clamping at zero schedules an immediate re-drain instead.
    ///
    /// **The re-drive terminates, and it claims the row.** The drain loop's own
    /// admission filter is `(holdUntil ?? .distantPast) <= Date()`, so a row
    /// whose deadline has passed is admitted by the very next pass rather than
    /// falling through again; and `earliestFutureHoldWakeTarget` filters
    /// `holdUntil > now`, so that same row is no longer a wake target and no
    /// second timer can be armed for it. There is no loop to spin.
    ///
    /// The clamp is also what keeps the caller's
    /// `UInt64(interval * 1_000_000_000)` from TRAPPING: converting a negative
    /// `Double` to `UInt64` is a runtime crash, not a saturating conversion.
    ///
    /// A still-future deadline is unaffected — `max(0, positive) == positive` —
    /// so the ordinary path is byte-identical to before.
    ///
    /// `instant` is a parameter for exactly the reason
    /// `earliestFutureHoldWakeTarget` takes `now`: the decision must be
    /// evaluable at a chosen instant, not only at whatever the wall clock
    /// happens to read while a test is running.
    nonisolated static func wakeUpDelay(for target: OutboxMessage?, at instant: Date) -> TimeInterval? {
        guard let hold = target?.holdUntil else { return nil }
        return max(0, hold.timeIntervalSince(instant))
    }

    /// Whether a round may send the row now. A `.waits` row without a time waits for a sign-in, not for a round.
    nonisolated static func isDue(_ message: OutboxMessage, at instant: Date) -> Bool {
        switch message.outboxStatus {
        case .queued: (message.holdUntil ?? .distantPast) <= instant
        case .waits: (message.holdUntil ?? .distantFuture) <= instant
        case .sending, .failed, .lookThenSend: false
        }
    }

    /// Atomic claim: re-read + status check + mark .sending + persist sentMessageId
    /// in a single write transaction. Returns nil if the row vanished (discarded)
    /// or is no longer waiting to go out. Same pattern as drainPendingQueue's atomic claim.
    private func atomicClaim(_ msg: OutboxMessage) async -> (message: OutboxMessage, messageId: String)? {
        // Look up sender email for Message-ID generation (outside the write txn).
        let senderEmail: String? = try? await dbPool.read { db in
            try Account.fetchOne(db, key: msg.accountId)?.emailAddress
        }
        do {
            return try await dbPool.write { db -> (OutboxMessage, String)? in
                guard let fetched = try OutboxMessage.fetchOne(db, key: msg.id) else {
                    return nil // vanished (discarded)
                }
                // D12: `sentAt` is THE double-send firewall (Outbox Reliability
                // Rule 3). It is stamped only after `provider.send()` returned
                // SUCCESS (`sendSingleOutboxMessage`), so a row carrying it has
                // already left the server — claiming it would transmit the
                // user's email a second time. Refuse it under EVERY status, and
                // check that BEFORE the status guard so no future status
                // transition can reopen the hole.
                //
                // This strands nothing: rows with `sentAt` belong exclusively to
                // Sent-append / finalization recovery, which selects on
                // `sentAt != nil AND appendedToSent == false` with NO status
                // predicate (`drainPendingSentAppends`) and runs as phase 1 of
                // every drain — before this send phase.
                guard fetched.sentAt == nil else {
                    if DebugModeManager.isLoggingEnabled() {
                        print("[Outbox] Refusing to claim \(fetched.id) — sentAt is already stamped (double-send firewall); Sent-append/finalization recovery owns this row")
                    }
                    return nil
                }
                // F0a: re-check the undo-hold window IN-TXN. drainOutbox's
                // non-atomic Swift pre-filter (`($0.holdUntil ?? .distantPast)
                // <= Date()`) already skips future-hold rows, but a bypassed or
                // racing caller must never claim a row before its hold elapses —
                // the claim (status→.sending) is the irreversible start of send.
                guard Self.isDue(fetched, at: Date()) else {
                    return nil // already claimed, or its time has not come
                }
                let messageId = fetched.sentMessageId ?? AccountManager.generateMessageId(senderEmail: senderEmail ?? "user@tabmail.local")
                // D12: the claim write is itself a compare-and-swap carrying the
                // same two admission conditions (the status just read AND
                // `sentAt IS NULL`), and must transition EXACTLY one row. The
                // firewall therefore travels with the UPDATE and cannot be
                // bypassed by a later refactor that moves the re-read out of
                // this transaction. A 0-row CAS fails CLOSED — no claim, the row
                // stays as it is for the next drain — never a send.
                try db.execute(
                    sql: """
                        UPDATE outboxMessage SET status = ?, sentMessageId = ?
                        WHERE id = ? AND status = ? AND sentAt IS NULL
                        """,
                    arguments: [OutboxStatus.sending.rawValue, messageId, fetched.id, fetched.status]
                )
                guard db.changesCount == 1 else {
                    if DebugModeManager.isLoggingEnabled() {
                        print("[Outbox] CRITICAL: claim CAS did not transition exactly one row for \(fetched.id) — NOT sending; row left for the next drain")
                    }
                    return nil
                }
                return (fetched, messageId)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not claim \(msg.id): \(error)")
            return nil
        }
    }

    /// Starts one claimed message's send and waits for it at most `outboxSendWaitSeconds`; a longer send continues
    /// by itself while the round goes on. A cancelled round stops waiting and leaves the send alone.
    /// `reconnects`: `NetworkMonitor.reconnects` when this try began.
    private func sendWithinRound(_ message: OutboxMessage, messageId: String, reconnects: Int) async {
        liveOutboxSends.insert(message.id)
        let (waiting, goOn) = AsyncStream<Void>.makeStream()
        Task {
            await sendSingleOutboxMessage(message, messageId: messageId, reconnects: reconnects)
            liveOutboxSends.remove(message.id)
            goOn.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: .seconds(outboxSendWaitSeconds))
            goOn.finish()
        }
        for await _ in waiting {}
        limit.cancel()
    }

    /// Send a single outbox message. Started one after the other by drainOutbox (`sendWithinRound`).
    /// Errors are self-contained: transient failures leave the row as .queued
    /// (retry on next drain), permanent failures increment retryCount and
    /// eventually flip to .failed (user-visible, manual retry).
    private func sendSingleOutboxMessage(_ current: OutboxMessage, messageId: String, reconnects: Int) async {
        guard let queue = workQueues[current.accountId] else {
            // No connection while the account asks to sign in again, mostly because it has no sign-in
            // (`createIMAPProvider`): the email waits for it.
            if authFailedAccounts.contains(current.accountId) {
                await recordWait(current, ProviderError.authenticationFailed,
                                 tries: OutboxTries(retryCount: current.retryCount), until: nil, line: nil)
                return
            }
            let requeued = await requeueClaimedOutboxMessage(current.id)
            if !requeued {
                BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: missing-provider rollback did not transition exactly one row for \(current.id) — a newer durable state won or the write failed")
            }
            return
        }
        let provider = queue.provider

        BackgroundSyncLogger.logDebug("[Outbox] Sending message \(current.id) to \(current.to.count) recipient(s)")

        do {
            let draft: DraftMessage
            do {
                draft = try current.toDraftMessage()
            } catch {
                // Attachment files corrupted/missing — mark as failed, do NOT send
                // an incomplete email (missing attachments = silent data corruption).
                BackgroundSyncLogger.logDebug("[Outbox] ERROR: Could not reconstruct draft for \(current.id): \(error)")
                // 🚨 NEVER `try?` ON AN OUTBOX STATE TRANSITION (Outbox rule 2).
                //
                // This write is the ONLY thing moving the row off `.sending`, and
                // the drain selects `.queued` only. Swallowing its failure stranded
                // the row at `.sending` / `sentAt == nil` — no drain would ever look
                // at it again and the Outbox UI offers no retry for a row that is
                // not `.failed`, so the user's message became invisible and
                // unsendable with no error shown. That is the dropped send this
                // rule exists to prevent.
                //
                // On failure we hand the row back to the drain with the SAME helper
                // the missing-provider claim uses, so the next pass re-attempts both
                // the reconstruction and this transition. Nothing was sent here, so
                // requeueing cannot double-send.
                do {
                    try await retryWrite(dbPool, label: "Outbox") { db in
                        try db.execute(
                            sql: "UPDATE outboxMessage SET status = ?, errorMessage = ? WHERE id = ?",
                            arguments: [OutboxStatus.failed.rawValue, "Attachment files could not be loaded. The message was NOT sent.", current.id]
                        )
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: could not mark \(current.id) failed after attachment-load error: \(error) — requeueing so the row stays drainable")
                    let requeued = await requeueClaimedOutboxMessage(current.id)
                    if !requeued {
                        BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: attachment-failure rollback did not transition exactly one row for \(current.id) — a newer durable state won or the write failed")
                    }
                }
                return
            }

            // Inject the pre-generated Message-ID into the draft so the provider
            // uses it for SMTP send (ensuring IMAP append uses the same ID).
            var draftWithId = draft
            draftWithId.messageId = messageId
            let draftToSend = draftWithId

            BackgroundSyncLogger.logDebug("[Outbox] Sending \(current.id) via \(type(of: provider))")
            let sentIdentity = try await queue.execute(priority: .userAction) {
                try await provider.send(draft: draftToSend)
            }
            BackgroundSyncLogger.logDebug("[Outbox] Send succeeded for \(current.id)")

            // PORT 4651d894b: a send without a truthful durable stamp may not
            // append or finalize. Reconcile accepts a possible resend, never a drop.
            guard await stampSentAt(
                outboxId: current.id, sentDate: Date()
            ) else { return }

            await fileSentMessage(current, messageId: messageId, draft: draftWithId, sentIdentity: sentIdentity, queue: queue)
        } catch {
            await recordFailedSend(current, error, reconnects: reconnects)
        }
    }

    /// Everything after a message is known to be out and stamped `sentAt`: its Sent row, its Sent copy, its end.
    private func fileSentMessage(
        _ current: OutboxMessage, messageId: String, draft: DraftMessage, sentIdentity: SentCopyIdentity?,
        queue: ProviderWorkQueue
    ) async {
        // The copy the send named is read only now, after the durable stamp:
        // a kill or suspension during that read can never resend the message.
        let sentCopy = await readSentCopy(sentIdentity, queue: queue, outboxId: current.id)

        // Optimistic Sent folder header: insert a placeholder MessageHeader so the
        // message appears in the Sent folder immediately (before IMAP APPEND + sync).
        // Written as the provider lists its copy when that copy was read;
        // otherwise sync replaces it by rfc822MessageId.
        let copyHeaderId = await insertOptimisticSentHeader(
            outboxMessage: current, messageId: messageId, draft: draft, sentCopy: sentCopy)

        // The send is filed: a view holding its outbox item follows it to
        // the Sent copy (or learns no copy was written) before the outbox
        // row can be deleted below, so a finished send is never taken for
        // an undone one. Awaited: the delete follows within milliseconds when the
        // provider files the copy itself.
        let filed = MailPointerMoves([.sent(outboxId: current.id, copyHeaderId: copyHeaderId)])
        await MainActor.run {
            MailPointerMoves.publish(filed)
        }

        // Attempt Sent folder append. If it fails, the message stays in the
        // outbox with sentAt set — drainPendingSentAppends will retry later.
        let appended = await attemptSentAppend(
            provider: queue.provider,
            draft: draft,
            accountId: current.accountId,
            messageId: messageId,
            outboxId: current.id
        )

        if appended {
            // Both send and append succeeded — finalize.
            await finalizeOutboxMessage(current)
        } else {
            BackgroundSyncLogger.logDebug("[Outbox] Sent but append to Sent folder pending — will retry (id: \(current.id))")
        }

        BackgroundSyncLogger.logDebug("[Outbox] Sent successfully (id: \(current.id))")
    }

    /// Writes what a send that threw leaves on its row.
    private func recordFailedSend(_ current: OutboxMessage, _ error: any Error, reconnects: Int) async {
        // The whole email went out and the server's answer was lost: it may be out, so it is looked for in Sent
        // before it goes out again. The same goes for a web server's own error (`HTTPAnswerLost`).
        if (error as? SMTPSendError)?.acceptance == .ambiguous || error is HTTPAnswerLost {
            await recordLostAnswer(current, serverError: (error as? HTTPAnswerLost)?.cause as? HTTPError)
            return
        }
        // Two failures only wait, and no try is counted for them: a server that asked to try again later, until the
        // growing gap is over, and a sign-in refused while the app asks the user to sign in again, until they have.
        // Neither is out: `SMTPSendError` is `.ambiguous` when it could be. Everything else:
        if let line = Self.postponedLine(error) {
            var tries = OutboxTries(retryCount: current.retryCount)
            tries.unanswered += 1
            await recordWait(current, error, tries: tries, until: Date().addingTimeInterval(tries.waitForAnotherSend), line: line)
            return
        }
        if Self.isRefusedSignIn(error), authFailedAccounts.contains(current.accountId) {
            await recordWait(current, error, tries: OutboxTries(retryCount: current.retryCount), until: nil, line: nil)
            return
        }
        // Three-tier error classification:
        // 1. Fatal (invalid recipient, message too large): immediately mark 'failed',
        //    no retries. These will never succeed without user intervention.
        // 2. Transient (connection, timeout, a 421 reply): keep
        //    'queued' indefinitely without incrementing retryCount. Resolves on its own.
        // 3. Permanent (auth with no warning in the app, any other refusal by the server, a TLS handshake that failed):
        //    increment retryCount, mark 'failed' after 3 attempts so user can retry or move it to Drafts.
        let isFatal = Self.isFatalSendError(error)
        let isTransient = !isFatal && Self.isTransientSendError(error)
        var tries = OutboxTries(retryCount: current.retryCount)
        if !isTransient { tries.refused += 1 }
        let newRetryCount = tries.retryCount
        let shouldAutoRetry = !isFatal && (isTransient || !tries.isUsedUp)
        let newStatus = shouldAutoRetry ? OutboxStatus.queued.rawValue : OutboxStatus.failed.rawValue
        // Always for a row that ends Failed: its text on screen does not name the error.
        if !shouldAutoRetry || (!(error is CancellationError) && !SyncEngine.isConnectionError(error)) {
            BackgroundSyncLogger.logError("Send failed for \(current.id): \(error.textFreeSummary)", source: "outbox:\(current.accountId)")
        }
        // Only a failed row shows its text (`OutboxView`); a queued one keeps the error's own.
        let errorDesc = shouldAutoRetry ? String(describing: error) : Self.failedSendLine(error)

        do {
            try await retryWrite(dbPool, label: "Outbox") { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ?, errorMessage = ?, retryCount = ? WHERE id = ?",
                    arguments: [newStatus, errorDesc, newRetryCount, current.id]
                )
            }
            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            // The network came back during this send, so the round of that reconnect found it still under way. Only
            // once the row is written: a send that iOS ended to freeze the app can't write, and the return sends it.
            // Its own task, because the row counts as being sent (`liveOutboxSends`) until this returns.
            if isTransient, NetworkMonitor.reconnects > reconnects {
                Task { await drainOutbox(forLostAnswer: true) }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: Could not update \(current.id) status — stays as 'sending'; the next reconcile looks for it in Sent")
        }
        if isFatal {
            BackgroundSyncLogger.logDebug("[Outbox] Send failed for \(current.id) (fatal, no retry — requires user action): \(error.textFreeSummary)")
        } else if isTransient {
            BackgroundSyncLogger.logDebug("[Outbox] Send failed for \(current.id) (transient, will auto-retry on next drain): \(error.textFreeSummary)")
        } else if shouldAutoRetry {
            BackgroundSyncLogger.logDebug("[Outbox] Send failed for \(current.id) (permanent retry \(tries.refused)/3, will auto-retry): \(error.textFreeSummary)")
        } else {
            BackgroundSyncLogger.logDebug("[Outbox] Send failed for \(current.id) after \(tries.refused) permanent failures — marked as failed: \(error.textFreeSummary)")
        }
    }

    // MARK: - Emails that wait

    /// The row waits (`OutboxStatus.waits`): until `holdUntil`, or for the account's sign-in when that is nil.
    func recordWait(
        _ current: OutboxMessage, _ error: any Error, tries: OutboxTries, until holdUntil: Date?, line: String?
    ) async {
        BackgroundSyncLogger.logError("Send failed for \(current.id): \(error.textFreeSummary)", source: "outbox:\(current.accountId)")
        do {
            try await retryWrite(dbPool, label: "Outbox") { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ?, errorMessage = ?, retryCount = ?, holdUntil = ? WHERE id = ?",
                    arguments: [OutboxStatus.waits.rawValue, line, tries.retryCount, holdUntil, current.id])
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: Could not update \(current.id) status — stays as 'sending'; the next reconcile looks for it in Sent")
            return
        }
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        if holdUntil != nil {
            // A send can outlast its round, so the round that arms the timer may be over.
            Task { await drainOutbox(forLostAnswer: true) }
        } else if !authFailedAccounts.contains(current.accountId) {
            // The user signed in while this was written: that sign-in's own go found no waiting row yet. Its own task,
            // because the row counts as being sent (`liveOutboxSends`) until this returns.
            Task { await sendWhatWaitedForSignIn(current.accountId) }
        }
    }

    /// The account's emails that waited for a sign-in go out, each with a try of its own even when another warning is up
    /// by then: a calendar permission the user left out raises one while the mail works.
    func sendWhatWaitedForSignIn(_ accountId: String) async {
        guard await queueWhatWaitedForSignIn(accountId) else { return }
        await sendInARoundOfTheirOwn()
    }

    /// For emails the person has just asked to send again. A round that runs may have had its try at them and won't take
    /// them again, so another one follows it.
    private func sendInARoundOfTheirOwn() async {
        if isDrainingOutbox { outboxReconcileIsDue = true } else { await drainOutbox() }
    }

    /// True when there was one. The next launch or return to the app tries again after a write that failed
    /// (`performOutboxReconciliation`).
    private func queueWhatWaitedForSignIn(_ accountId: String) async -> Bool {
        do {
            let queued = try await retryWrite(dbPool, label: "Outbox") { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ? WHERE accountId = ? AND status = ? AND holdUntil IS NULL AND sentAt IS NULL",
                    arguments: [OutboxStatus.queued.rawValue, accountId, OutboxStatus.waits.rawValue])
                return db.changesCount > 0
            }
            if queued { NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil) }
            return queued
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: could not queue what waited for a sign-in: \(error) — the next return to the app tries again")
            return false
        }
    }

    // MARK: - Lost answers

    /// Without an answer the message never ends as Failed, and its next try waits for a growing gap. After a
    /// `serverError` it keeps the count and the rhythm of a refusal: the next round tries it again, and the third such
    /// error ends it as Failed (not a "try again later"), both only when it isn't in Sent.
    private func recordLostAnswer(_ current: OutboxMessage, serverError: HTTPError?) async {
        var tries = OutboxTries(retryCount: current.retryCount)
        if let error = serverError {
            if !error.asksToRetryLater { tries.refused += 1 }
            BackgroundSyncLogger.logError("Send failed for \(current.id): \(error.textFreeSummary)", source: "outbox:\(current.accountId)")
        } else {
            tries.unanswered += 1
        }
        let counted = tries
        // A time in the past sets no timer (`earliestFutureHoldWakeTarget`).
        let holdUntil = Date().addingTimeInterval(serverError == nil ? counted.waitForAnotherSend : 0)
        let failedLine = serverError.map(Self.failedSendLine)
        do {
            try await retryWrite(dbPool, label: "Outbox") { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ?, errorMessage = ?, retryCount = ?, holdUntil = ? WHERE id = ?",
                    arguments: [OutboxStatus.lookThenSend.rawValue, failedLine, counted.retryCount, holdUntil, current.id])
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: could not record the lost answer of \(current.id): \(error) — stays 'sending'; the next reconcile looks for it in Sent")
            return
        }
        BackgroundSyncLogger.logDebug("[Outbox] \(current.id) may be out (answers lost \(counted.unanswered), server errors \(counted.refused)) — looking in Sent before it goes out again")
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        // A send can outlast its round, so the round that looks and arms the timer may be over.
        Task { await drainOutbox(forLostAnswer: true) }
    }

    /// Looks in Sent for every message that may already be out (`OutboxStatus.lookThenSend`). There: it is filed as
    /// sent. Not there, and its wait was over when the look began: it goes out again, by itself, or is Failed when its
    /// tries are used up. A look that fails changes nothing; the next round looks again.
    ///
    /// Only starts the looks. They run beside the rounds, so a slow one holds up no send, and one at a time per account:
    /// on a mail server they use the connection that sync and the user's actions share.
    private func startLooksForLostAnswers() async {
        for accountId in Set(await messagesToLookFor().map(\.accountId)) {
            if lostAnswerLooks[accountId] != nil {
                lostAnswerLooks[accountId] = true
            } else {
                lostAnswerLooks[accountId] = false
                Task { await lookForLostAnswers(of: accountId) }
            }
        }
    }

    private func messagesToLookFor() async -> [OutboxMessage] {
        (try? await dbPool.read { db in
            try OutboxMessage
                .filter(Column("status") == OutboxStatus.lookThenSend.rawValue && Column("sentAt") == nil)
                .fetchAll(db)
        }) ?? []
    }

    /// Every step of a look ends by itself, also on a server that stops answering: the mail library limits each
    /// connection attempt and command, `HTTPConfig` each web request. So an account never stays in `lostAnswerLooks`.
    private func lookForLostAnswers(of accountId: String) async {
        repeat {
            lostAnswerLooks[accountId] = false
            var looked: Set<String> = []
            // Read again before each look: the one before it can have taken long.
            while let message = await messagesToLookFor().first(where: { $0.accountId == accountId && !looked.contains($0.id) }) {
                looked.insert(message.id)
                if await lookForLostAnswer(message) { Task { await drainOutbox(forLostAnswer: true) } }
            }
        } while lostAnswerLooks[accountId] == true
        lostAnswerLooks[accountId] = nil
    }

    /// True when the message isn't in Sent and is queued to go out again.
    private func lookForLostAnswer(_ message: OutboxMessage) async -> Bool {
        guard let queue = workQueues[message.accountId] else { return false }
        // Only a server error leaves a text: every write that sets `lookThenSend` sets or clears it (`recordLostAnswer`,
        // `performOutboxReconciliation`). `holdUntil` is then the end of the try. The server gets the same time to file
        // its copy as after a lost answer, and the next try needs a round asked for since. Without that, several such
        // messages keep starting each other's next round, and use up their tries within a minute.
        let holdUntil = message.holdUntil ?? .distantPast
        let waitIsOver = message.errorMessage == nil
            ? holdUntil <= Date()
            : holdUntil.addingTimeInterval(SyncConfig.outboxFirstLookGapSeconds) <= Date() && holdUntil <= outboxAskedAt
        do {
            if let messageId = message.sentMessageId,
               case .found(let sentIdentity) = try await lookInSent(message, messageId: messageId, queue: queue) {
                // Before the write: a round files the copy of every stamped message no live send owns.
                liveOutboxSends.insert(message.id)
                defer { liveOutboxSends.remove(message.id) }
                guard try await leaveLookThenSend(message.id, to: .sending, sentAt: Date()) else { return false }
                // Without its attachments the next round files it (`drainPendingSentAppends`).
                guard var draft = try? message.toDraftMessage() else { return false }
                draft.messageId = messageId
                await fileSentMessage(message, messageId: messageId, draft: draft, sentIdentity: sentIdentity, queue: queue)
                return false
            }
            guard waitIsOver else { return false }
            let isUsedUp = OutboxTries(retryCount: message.retryCount).isUsedUp
            return try await leaveLookThenSend(message.id, to: isUsedUp ? .failed : .queued, sentAt: nil) && !isUsedUp
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] Look in Sent for \(message.id) failed: \(error.textFreeSummary) — the next round looks again")
            return false
        }
    }

    private func lookInSent(
        _ message: OutboxMessage, messageId: String, queue: ProviderWorkQueue
    ) async throws -> SentCopyLook {
        let accountId = message.accountId
        guard let sentPath = try await sentFolderPath(accountId: accountId) else { return .missing }
        let queuedAt = message.createdAt
        return try await queue.execute(priority: .userAction) {
            try await queue.provider.lookInSent(
                messageId: messageId, sentFolderPath: sentPath, queuedAt: queuedAt)
        }
    }

    /// Only while the row still waits: the person can have moved it to Drafts during the look.
    private func leaveLookThenSend(_ id: String, to status: OutboxStatus, sentAt: Date?) async throws -> Bool {
        let left = try await retryWrite(dbPool, label: "Outbox") { db in
            try db.execute(
                sql: "UPDATE outboxMessage SET status = ?, sentAt = ? WHERE id = ? AND status = ? AND sentAt IS NULL",
                arguments: [status.rawValue, sentAt, id, OutboxStatus.lookThenSend.rawValue])
            return db.changesCount == 1
        }
        if left { NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil) }
        return left
    }

    /// Return one exact, definitely-unsent claim to the ordinary drain after
    /// its runtime provider disappears between `atomicClaim` and send.
    ///
    /// The SQL fence is the ownership proof: a stale caller cannot overwrite a
    /// failed/requeued row, and `sentAt IS NULL` prevents a completed provider
    /// send from ever being made drainable again. No other field is changed.
    private func requeueClaimedOutboxMessage(_ outboxId: String) async -> Bool {
        do {
            return try await retryWrite(dbPool, label: "Outbox") { db in
                try db.execute(
                    sql: """
                        UPDATE outboxMessage SET status = ?
                        WHERE id = ? AND status = ? AND sentAt IS NULL
                        """,
                    arguments: [
                        OutboxStatus.queued.rawValue,
                        outboxId,
                        OutboxStatus.sending.rawValue,
                    ]
                )
                return db.changesCount == 1
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not requeue missing-provider claim \(outboxId): \(error)")
            return false
        }
    }

    // MARK: - Error Classification

    /// Classify whether a send error is definitively unrecoverable on first attempt.
    /// Fatal errors (invalid recipient, message too large) will never succeed no matter how
    /// many times we retry — mark as 'failed' immediately so the user can fix and retry.
    nonisolated static func isFatalSendError(_ error: Error) -> Bool {
        if let smtpError = error as? SMTPError {
            switch smtpError {
            case .invalidEmailAddress, .messageTooLarge:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// The line of an email whose mail server answered "try again later" (a 4yz reply), or nil for any other failure. Its
    /// row adds when the email goes out. A 421 is none: the server is closing the connection (`isClosingReply`).
    nonisolated static func postponedLine(_ error: any Error) -> String? {
        let reply: SMTPResponse?
        switch error {
        case let refusal as SMTPSendError: reply = refusal.response
        case SMTPError.unexpectedResponse(let answer): reply = answer
        case SMTPError.authenticationFailed(let words): reply = postponedSignIn(words)
        default: reply = nil
        }
        guard let reply, (400..<500).contains(reply.code), !isClosingReply(reply) else { return nil }
        return "Your mail server asked to try again later." + (serverReason(reply).map { " It said: \"\($0)\"." } ?? "")
    }

    /// The reply of a server that didn't check the password now (454). The mail library hands over a refused sign-in's
    /// words only, each way it tried ("PLAIN: 454 …; LOGIN: 454 …"): the first counts.
    nonisolated private static func postponedSignIn(_ words: String) -> SMTPResponse? {
        guard let reply = words.firstMatch(of: #/^(?:(?:PLAIN|LOGIN): )?((4\d\d)[ -].*?)(?:; LOGIN: .*)?$/#.dotMatchesNewlines()),
              let code = Int(reply.2) else { return nil }
        return SMTPResponse(code: code, message: String(reply.1))
    }

    /// The provider or the mail server refused the account's sign-in. An outage of the sign-in service looks the same, so
    /// it only counts as one while the app asks the user to sign in again.
    nonisolated static func isRefusedSignIn(_ error: any Error) -> Bool {
        if case SMTPError.authenticationFailed = error { return true }
        return InboxErrorBanner.isSignInError(error)
    }

    /// The line a failed Outbox row shows: plain words and what to do next, never a library's own
    /// text. The log names the error (`Error.textFreeSummary`). A mail server that refused the message is
    /// quoted (`serverReason`): a daily limit or blocked content is only in its words.
    nonisolated static func failedSendLine(_ error: any Error) -> String {
        if let refusal = error as? IMAPTransportSecurityError { return refusal.description }
        switch error {
        case SMTPError.tlsFailed:
            return InboxErrorBanner.encryptionMessage
        case SMTPError.invalidEmailAddress:
            return "An address isn't valid. Move the message to Drafts to correct it."
        case SMTPError.messageTooLarge:
            return "The message is too large for your mail server. Move it to Drafts to make it smaller."
        case SMTPError.authenticationFailed:
            return Self.sendSignInRefusedLine
        case AuthError.refreshFailed:
            // A refused grant and an outage of the sign-in service both arrive as this: claim no refusal.
            return "TabMail couldn't sign in to your mail account. Check the account in Settings, then retry."
        case let refusal as SMTPSendError where refusal.response != nil:
            guard let reason = refusal.response.flatMap(serverReason) else {
                return "Your mail server didn't accept the message. Check the addresses, then retry or move it to Drafts."
            }
            return "Your mail server didn't accept the message. It said: \"\(reason)\"."
        case SMTPError.unexpectedResponse(let reply):
            // Refused before the message and the sign-in: in the greeting, at EHLO or at STARTTLS.
            guard let reason = serverReason(reply) else {
                return "Your mail server refused the connection. Check the account in Settings, then retry."
            }
            return "Your mail server refused the connection. It said: \"\(reason)\"."
        default:
            if InboxErrorBanner.isSignInError(error) { return Self.sendSignInRefusedLine }
            return "The message couldn't be sent. Retry, or move it to Drafts."
        }
    }
    nonisolated private static let sendSignInRefusedLine =
        "Your mail server refused the sign-in. Check the account in Settings, then retry."

    /// The words of a mail server's reply, its lines joined, without the reply code ("550-") and the
    /// enhanced status code ("5.4.5") that start each line. `nil` when no words are left.
    nonisolated private static func serverReason(_ response: SMTPResponse) -> String? {
        let words = response.message.split(whereSeparator: \.isNewline)
            .map { $0.replacing(#/^\d{3}(?:[ -]\s*|$)(?:\d\.\d{1,3}\.\d{1,3}(?:\s+|$))?/#, with: "") }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        return words.contains(where: \.isLetter) ? words : nil
    }

    /// Classify whether a send error is transient (will resolve on its own) vs permanent.
    /// Transient errors keep the message as 'queued' indefinitely without incrementing retryCount.
    /// Permanent errors increment retryCount and mark as 'failed' after 3 attempts.
    nonisolated static func isTransientSendError(_ error: Error) -> Bool {
        // IOS-TLS-002: a refused TLS floor is DETERMINISTIC and permanent — the
        // server cannot negotiate TLS 1.2 and no number of retries changes that.
        // Classified explicitly, and FIRST, because the substring heuristic at the
        // bottom of this function decides on the error's RENDERED text — and that
        // text is now a user-facing sentence, so a later copy edit introducing the
        // word "connection" would silently flip this to transient and requeue the
        // row forever, which is exactly the send-path half of `IOS-TLS-002`.
        //
        // Deliberately NOT `isFatalSendError`: the ordinary permanent path gives
        // three bounded auto-retries before `.failed`, which is a cheap hedge if
        // this ever misclassifies, and it still ends with the actionable message
        // visible on the Outbox row rather than an infinite silent queue.
        if error is IMAPTransportSecurityError { return false }
        // iOS froze the app during the send (`IMAPProvider.send`): the server refused nothing.
        if error is CancellationError || (error as? SMTPSendError)?.reason == .cancelled { return true }
        // SMTPError cases
        if let smtpError = error as? SMTPError {
            switch smtpError {
            case .tlsFailed(let reason):
                return isTransientSTARTTLSFailure(reason)
            case .connectionFailed, .sendFailed:
                // Connection issues and send failures are transient
                return true
            case .unexpectedResponse(let reply):
                // Its greeting, or its answer to EHLO or STARTTLS.
                return isClosingReply(reply)
            case .authenticationFailed, .invalidEmailAddress, .commandFailed, .messageTooLarge, .invalidResponse:
                // Auth failures, bad addresses, server rejections are permanent
                return false
            }
        }
        if let reply = (error as? SMTPSendError)?.response {
            return isClosingReply(reply)
        }
        // A server that asked to be tried again later (the transport decides which
        // refusals mean that, ADR-IOS-103) does not say the message is wrong, so it
        // stays queued without a strike. Other server errors stay strikes: they can
        // repeat for the same message every time.
        if case ProviderError.networkError(let underlying) = error,
           let httpError = underlying as? HTTPError, httpError.asksToRetryLater {
            return true
        }
        // URL/network errors are transient
        if (error as NSError).domain == NSURLErrorDomain { return true }
        // NIO connection errors are transient
        if isTransientTransportText(String(describing: error)) { return true }
        // Default: treat as permanent to avoid infinite retries on truly broken sends
        return false
    }

    /// The mail server answered: its reply code decides, never the reply's own words, which can
    /// say "connection" in a refusal. 421 says the server is closing the connection. Every other
    /// 4yz makes the message wait (`postponedLine`), a 5yz is a strike.
    nonisolated private static func isClosingReply(_ reply: SMTPResponse) -> Bool { reply.code == 421 }

    /// How NIOSSL begins its two host-name check failures: a certificate that
    /// does not name the server, and a server name the check cannot match at all.
    /// The host follows in both, so the text can hold either marker word below.
    nonisolated static let hostnameValidationFailurePrefixes = [
        "NIOSSLExtraError.failedToValidateHostname",
        "NIOSSLExtraError.serverHostnameImpossibleToMatch",
    ]

    /// Whether the rendered text of a transport error (NIO, NIOSSL) reads as a
    /// passing connection problem or a timeout. A failed host-name check never
    /// is, and is decided by its kind before the words are read.
    nonisolated static func isTransientTransportText(_ text: String) -> Bool {
        if hostnameValidationFailurePrefixes.contains(where: { text.hasPrefix($0) }) { return false }
        return text.contains("connection") || text.contains("timeout") || text.contains("Connection")
    }

    /// How SwiftMail begins its reason for a failed SMTP STARTTLS upgrade; the
    /// error that ended the upgrade follows (`SMTPServer.applyPostEHLOTLSPolicy`).
    nonisolated static let startTLSUpgradeFailurePrefix = "STARTTLS upgrade failed: "

    /// Whether an `SMTPError.tlsFailed` may clear by itself.
    ///
    /// A failed STARTTLS upgrade whose cause came from the TLS layer (its
    /// handshake ended by an alert, a hang-up, or a certificate or host-name
    /// check) is judged as the same error is on
    /// the implicit-TLS port 465, where it arrives bare: by
    /// `isTransientTransportText`. So a certificate that does not verify takes the
    /// bounded strikes and ends Failed with Retry/Move to Drafts, as on 465, instead of
    /// staying queued for good. (A server below the TLS 1.2 floor never reaches
    /// here: `IMAPProvider.mapTransportSecurityFailure` names it first.)
    ///
    /// Every other TLS failure stays transient: a socket error
    /// during the upgrade (a reset, a read that timed out, a network that went
    /// down). SwiftMail reports each of those with one of its own `SMTPError`s
    /// after the prefix, and every `SMTPError` renders starting with "SMTP ".
    nonisolated static func isTransientSTARTTLSFailure(_ reason: String) -> Bool {
        guard reason.hasPrefix(startTLSUpgradeFailurePrefix) else { return true }
        let cause = reason.dropFirst(startTLSUpgradeFailurePrefix.count)
        if cause.hasPrefix("SMTP ") { return true }
        return isTransientTransportText(String(cause))
    }

    // MARK: - Optimistic Sent Header

    /// The existence probe used before inserting an optimistic Sent header,
    /// named so plan coverage executes production SQL.
    nonisolated static let optimisticSentDedupSQL = """
        SELECT * FROM messageHeader INDEXED BY messageHeader_rfc822MessageId
        WHERE folderId = ? AND rfc822MessageId = ?
        LIMIT 1
        """

    /// Reads the Sent copy the provider's send named (`SentCopyIdentity`; Gmail
    /// answers `users.messages.send` with the message's `id` and `threadId`)
    /// through the provider's own header listing, for the Message-ID, dates and
    /// conversation id the provider gave it (Gmail replaces the Message-ID the
    /// send wrote).
    ///
    /// Called only after `stampSentAt`, so a kill or suspension during this read
    /// never resends the message. Never throws into the send's error handling:
    /// a failed read, or an answer without the copy's Message-ID, gives `nil`,
    /// and the Sent row is then the `sent-<outbox id>` placeholder that the
    /// sync replaces with the copy it lists.
    private func readSentCopy(
        _ identity: SentCopyIdentity?, queue: ProviderWorkQueue, outboxId: String
    ) async -> ListedSentCopy? {
        guard let identity else { return nil }
        let provider = queue.provider
        do {
            let listed = try await queue.execute(priority: .userAction) {
                try await provider.fetchMessageHeaders(ids: [identity.providerMessageId])
            }
            guard let header = listed.first(where: { $0.messageId == identity.providerMessageId }),
                  let rfc822 = header.rfc822MessageId, !rfc822.isEmpty else {
                BackgroundSyncLogger.logDebug("[Outbox] Sent copy \(identity.providerMessageId) of \(outboxId) not listed with a Message-ID; placeholder row")
                return nil
            }
            return ListedSentCopy(
                identity: SentCopyIdentity(
                    providerMessageId: identity.providerMessageId,
                    threadId: header.threadId ?? identity.threadId),
                rfc822MessageId: rfc822, date: header.date, providerDate: header.providerOrderDate)
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] Reading Sent copy \(identity.providerMessageId) of \(outboxId) failed: \(error); placeholder row")
            return nil
        }
    }

    /// The message id of a send's Sent placeholder: the row written when the
    /// send named no copy of its own, which the sync replaces by Message-ID.
    nonisolated static func sentPlaceholderMessageId(outboxId: String) -> String {
        "sent-\(outboxId)"
    }

    /// Insert a placeholder MessageHeader into the Sent folder so the message appears
    /// immediately in the UI after send succeeds.
    ///
    /// When the provider's Sent copy was read (`sentCopy`, `readSentCopy`), the
    /// row is written as the sync lists that copy: the provider's id, thread id,
    /// Message-ID, date and order date. A sync that lists it later finds the row
    /// it already holds. Otherwise the row is `sent-<outbox id>` and the sync
    /// replaces it when a copy with the pre-generated Message-ID arrives (same
    /// pattern as optimistic drafts).
    ///
    /// Returns the Sent copy's header id: the row written here, or the copy a
    /// sync stored first. nil when no copy was written (no Sent folder, or the
    /// write failed).
    private func insertOptimisticSentHeader(
        outboxMessage msg: OutboxMessage, messageId: String, draft: DraftMessage, sentCopy: ListedSentCopy?
    ) async -> String? {
        // The Message-ID the send wrote, which the outbox row and the summary made at Send carry.
        let sentMessageId = EmailFilter.normalizeMessageId(messageId)
        // A copy under a Message-ID of the provider's own (Gmail): the reads that look for this
        // email's Sent copy by the send's Message-ID find it from the row's commit on.
        if let sentCopy {
            SentCopyLink.record(
                accountId: msg.accountId, sentMessageId: sentMessageId, copyMessageId: sentCopy.rfc822MessageId)
        }
        // The chips of the user's own files, which the chat shows until the copy's body is fetched.
        let ownFileChips = msg.attachmentChips()
        do {
            // Write transaction returns the copy's header id, and the FTS data
            // for post-transaction indexing when this write stored the row.
            // Same pattern as queueDraftSave — headerComplete=1 must be set via the real
            // FTS pipeline, not manually, otherwise the body queue / recovery logic misbehaves.
            // `bodyText` is nil when no local body was written.
            typealias Written = (copyHeaderId: String, ftsInfo: (record: FTSHeaderRecord, bodyText: String?)?)
            let written: Written? = try await dbPool.write { db -> Written? in
                guard let sentFolder = try Folder
                    .filter(Column("accountId") == msg.accountId && Column("role") == FolderRole.sent.rawValue)
                    .fetchOne(db) else {
                    return nil // No Sent folder — nothing to insert into
                }

                let folderId = sentFolder.id
                // The provider's own Message-ID when its copy was read (Gmail
                // replaces the one the send wrote), as the sync stores it.
                let rfc822 = sentCopy?.rfc822MessageId ?? sentMessageId

                // Don't insert if a header with this rfc822MessageId already exists (idempotent).
                // This is also a provider copy a sync stored before this write: that row is
                // kept, and takes the AI cache entry the send wrote under its own Message-ID, as
                // a row written here does. The sync's restore looked under the copy's Message-ID
                // (the provider's own, when it gave one) and found nothing there yet.
                if var stored = try MessageHeader.fetchOne(
                    db, sql: Self.optimisticSentDedupSQL, arguments: [folderId, rfc822]) {
                    let original = stored
                    try MessageAICache.restoreIfCached(
                        into: &stored, from: sentMessageId, accountId: msg.accountId, folderPath: sentFolder.path, db: db)
                    // Only the fields the restore set, by the row's key.
                    _ = try stored.updateChanges(db, from: original)
                    // And the sent files' chips, unless its body fetch already wrote its own: that
                    // write comes before `bodyComplete`, so the value itself is what tells.
                    if let ownFileChips, try ChatExtras.storedValue(db, headerId: stored.id) == nil {
                        try ChatExtras.write(db, headerId: stored.id, extras: ownFileChips)
                    }
                    return (stored.id, nil)
                }

                let senderAccount = try Account.fetchOne(db, key: msg.accountId)
                let senderEmail = senderAccount?.emailAddress ?? msg.accountId
                let senderDisplayName = senderAccount?.displayName ?? senderEmail
                let plainText = draft.isHTML ? EmailFilter.htmlToPlainText(draft.body) : draft.body
                let snippet = EmailFilter.snippetFromPlainText(plainText)
                let rowMessageId = sentCopy?.identity.providerMessageId ?? Self.sentPlaceholderMessageId(outboxId: msg.id)
                let headerId = "\(msg.accountId):\(sentFolder.path):\(rowMessageId)"
                // The copy's own date, as the sync stores it: the sync never
                // rewrites the date of a row it already holds.
                let rowDate = sentCopy?.date ?? Date()

                var header = MessageHeader(
                    messageId: rowMessageId,
                    subject: msg.subject,
                    from: senderDisplayName,
                    fromAddress: senderEmail,
                    to: msg.to.joined(separator: ", "),
                    date: rowDate,
                    snippet: snippet,
                    folderId: folderId,
                    accountId: msg.accountId,
                    folderPath: sentFolder.path,
                    isInInbox: false,
                    providerDate: sentCopy?.providerDate
                )
                header.rfc822MessageId = rfc822
                header.cc = msg.cc.joined(separator: ", ")
                header.bcc = msg.bcc.joined(separator: ", ")
                header.isRead = true
                // A row under the provider's id is the copy the sync keeps, and the
                // sync's update of a row it already holds leaves this as it is.
                header.hasAttachments = sentCopy != nil && !draft.attachments.isEmpty
                header.inReplyTo = msg.inReplyTo.map { EmailFilter.normalizeMessageId($0) }
                header.referencesJSON = MessageHeader.encodeReferences(msg.references)
                // The provider's conversation id, which a reply started from this
                // row sends (`ThreadUtils.outgoingThreadHeaders`). The sync never
                // sets it on a row it already holds.
                header.threadId = sentCopy?.identity.threadId
                // The summary made at Send, under the Message-ID the send wrote; from here on it
                // is kept under the row's (the provider's own, when it gave the copy one).
                try MessageAICache.restoreIfCached(
                    into: &header, from: sentMessageId, accountId: msg.accountId, folderPath: sentFolder.path, db: db)
                // Thread grouping so the sent message appears in the conversation
                // A forward starts its own thread, even with its subject rewritten
                // (the send records it); the sync's copy then joins this row.
                try ThreadUtils.assignComputedThreadId(
                    to: &header, nativeThreadId: sentCopy?.identity.threadId, sentAsForward: msg.isForward, db: db)
                try header.insert(db)
                if let ownFileChips {
                    try ChatExtras.write(db, headerId: headerId, extras: ownFileChips)
                }
                try ThreadUtils.insertMessageReferences(for: header, db: db)

                // Also create MessageBody so the message is viewable immediately.
                // Not for a row under the provider's own id whose message has
                // attachments: the local copy lists none, and a body fetch keeps a
                // body that is already stored, so the row fetches the provider's
                // copy like any listed message instead.
                let writesLocalBody = sentCopy == nil || draft.attachments.isEmpty
                if writesLocalBody {
                    if draft.isHTML {
                        let body = MessageBody(contentKey: ContentKey(rawValue: headerId), htmlContent: draft.body)
                        try body.save(db)
                    } else {
                        let htmlBody = MessageBody.plainTextToHTML(draft.body)
                        let body = MessageBody(contentKey: ContentKey(rawValue: headerId), htmlContent: htmlBody)
                        try body.save(db)
                    }
                }

                return (headerId, (FTSHeaderRecord(
                    contentKey: ContentKey(rawValue: headerId),
                    headerId: headerId,
                    messageId: rowMessageId,
                    subject: msg.subject,
                    from: "\(senderDisplayName) <\(senderEmail)>",
                    to: msg.to.joined(separator: ", "),
                    cc: msg.cc.joined(separator: ", "),
                    bcc: msg.bcc.joined(separator: ", "),
                    dateMs: Int64(rowDate.timeIntervalSince1970 * 1000),
                    folderId: folderId
                ), writesLocalBody ? plainText : nil))
            }

            // FTS indexing + headerComplete — runs after GRDB write succeeds.
            // Each step independently caught so failure in one doesn't block the others.
            // Without headerComplete=1, the optimistic header is invisible in the Sent folder
            // view (InboxViewModel filters by headerComplete==true).
            if let ftsInfo = written?.ftsInfo {
                do {
                    _ = try await SearchIndex.shared.indexHeaders([ftsInfo.record])
                    if let bodyText = ftsInfo.bodyText,
                       !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        _ = try await SearchIndex.shared.updateBodies([(contentKey: ftsInfo.record.contentKey, body: bodyText)])
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[Outbox] WARNING: FTS indexing failed for sent \(ftsInfo.record.headerId): \(error)")
                }
                do {
                    // bodyComplete=1: the body is already persisted locally (MessageBody row
                    // inserted above), so nothing to fetch. Without this, BackfillBodyQueue's
                    // repopulate (headerComplete=1 AND bodyComplete=0 AND isInInbox=0) picks
                    // up the placeholder and feeds its synthetic "sent-<UUID>" messageId to
                    // GmailProvider/GraphAPI → HTTP 400 invalid id, every cold start, until
                    // the delta-sync dedup (SyncEngineDeltaSync) replaces the row.
                    // Without a local body (a provider-id row with attachments) the
                    // body stays to fetch, under the provider's real id.
                    try await dbPool.write { db in
                        try db.execute(
                            sql: "UPDATE messageHeader SET headerComplete = 1, bodyComplete = ? WHERE id = ?",
                            arguments: [ftsInfo.bodyText != nil, ftsInfo.record.headerId]
                        )
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[Outbox] WARNING: headerComplete write failed for sent \(ftsInfo.record.headerId): \(error)")
                }
            }

            // Always post reload notification — UI refreshes regardless of FTS/headerComplete success.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            BackgroundSyncLogger.logDebug("[Outbox] Inserted optimistic Sent header for \(msg.id)")
            return written?.copyHeaderId
        } catch {
            // Non-fatal — the message will appear after sync
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not insert optimistic Sent header: \(error)")
            return nil
        }
    }

    private func stampSentAt(outboxId: String, sentDate: Date) async -> Bool {
        do {
            return try await retryWrite(
                dbPool, retryDelay: .milliseconds(200), label: "Outbox.sentAt"
            ) { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET sentAt = ? WHERE id = ?",
                    arguments: [sentDate, outboxId])
                return db.changesCount == 1
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not stamp sentAt for \(outboxId): \(error)")
            return false
        }
    }

    // MARK: - Sent Folder Append

    private func sentFolderPath(accountId: String) async throws -> String? {
        try await dbPool.read { db in
            try Folder
                .filter(Column("accountId") == accountId)
                .filter(Column("role") == FolderRole.sent.rawValue)
                .fetchOne(db)?
                .path
        }
    }

    /// Attempt to append a sent message to the Sent folder. Returns true if successful.
    private func attemptSentAppend(
        provider: any EmailProvider,
        draft: DraftMessage,
        accountId: String,
        messageId: String,
        outboxId: String
    ) async -> Bool {
        // Look up Sent folder path for this account
        let sentPath: String?
        do {
            sentPath = try await sentFolderPath(accountId: accountId)
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not look up Sent folder for \(accountId): \(error)")
            return false
        }

        // No local Sent row: the provider keeps the copy anyway. IMAP asks the
        // server for its Sent folder and creates "Sent" only when the server has
        // none (tabmail-ios #533). A failure retries like any append.
        if sentPath == nil {
            BackgroundSyncLogger.logDebug("[Outbox] No local Sent folder for account \(accountId) — provider will find or create one")
        }

        do {
            guard let queue = workQueues[accountId] else { return false }
            let result = try await queue.execute(priority: .userAction) {
                try await provider.appendToSentFolder(draft: draft, sentFolderPath: sentPath, messageId: messageId)
            }
            guard result else { return false }
            return await markAppendedToSent(outboxId: outboxId)
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Failed to append to Sent folder for \(outboxId): \(error)")
            return false
        }
    }

    /// Mark an outbox message as having been appended to the Sent folder.
    @discardableResult
    private func markAppendedToSent(outboxId: String) async -> Bool {
        do {
            return try await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET appendedToSent = 1 WHERE id = ?",
                    arguments: [outboxId]
                )
                return db.changesCount == 1
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not mark \(outboxId) as appended to Sent: \(error)")
            return false
        }
    }

    /// Drain pending Sent folder appends — messages that were sent via SMTP but whose
    /// IMAP APPEND to the Sent folder didn't complete (crash, connection drop, etc.).
    private func drainPendingSentAppends(reachable: (String) -> Bool) async {
        // Taken before the read: a send started by an earlier round files its own copy.
        let live = liveOutboxSends
        let pendingMessages: [OutboxMessage]
        do {
            pendingMessages = try await dbPool.read { db in
                try OutboxMessage
                    .filter(Column("sentAt") != nil)
                    .filter(Column("appendedToSent") == false)
                    .fetchAll(db)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to fetch pending sent appends: \(error)")
            return
        }

        guard !pendingMessages.isEmpty else { return }
        BackgroundSyncLogger.logDebug("[Outbox] Retrying \(pendingMessages.count) pending Sent folder appends")

        // Asked again after the read: a look in Sent can have stamped a message meanwhile, and files it itself.
        for msg in pendingMessages
        where reachable(msg.accountId) && !live.contains(msg.id) && !liveOutboxSends.contains(msg.id) {
            guard let queue = workQueues[msg.accountId] else {
                BackgroundSyncLogger.logDebug("[Outbox] No provider for \(msg.accountId) — skipping sent append")
                continue
            }
            let provider = queue.provider

            guard let messageId = msg.sentMessageId else {
                // No Message-ID stored — can't dedup. Mark as appended to unblock.
                BackgroundSyncLogger.logDebug("[Outbox] WARNING: No sentMessageId for \(msg.id) — marking as appended")
                await markAppendedToSent(outboxId: msg.id)
                await finalizeOutboxMessage(msg)
                continue
            }

            let draft: DraftMessage
            do {
                draft = try msg.toDraftMessage()
            } catch {
                // Attachments already cleaned up from a previous partial finalize.
                // Build a draft without attachments — the email was already sent,
                // we just need the content for the Sent folder copy.
                var draftWithoutAttachments = DraftMessage(
                    to: msg.to,
                    cc: msg.cc,
                    bcc: msg.bcc,
                    subject: msg.subject,
                    body: msg.body,
                    isHTML: msg.isHTML,
                    inReplyTo: msg.inReplyTo,
                    references: msg.references,
                    attachments: []
                )
                draftWithoutAttachments.messageId = messageId
                draft = draftWithoutAttachments
            }

            var draftWithId = draft
            draftWithId.messageId = messageId

            let appended = await attemptSentAppend(
                provider: provider,
                draft: draftWithId,
                accountId: msg.accountId,
                messageId: messageId,
                outboxId: msg.id
            )

            if appended {
                await finalizeOutboxMessage(msg)
            }
        }
    }

    /// Finalize an outbox message: update reply/forward flags, delete from DB, clean up attachments.
    /// Called only after BOTH send and Sent folder append have succeeded.
    /// PORT — atomic reducer from 1b8ab1e32 with owner/generation rules from
    /// 476e257a5 and 97497416b. Completion is verified by the caller, not
    /// duplicated here.
    nonisolated static func deleteCompletedSendAtomic(
        outboxId: String,
        db: Database
    ) throws -> CompletedSendCleanupDisposition {
        guard let outbox = try OutboxMessage.fetchOne(db, key: outboxId) else {
            throw OutboxFinalizeError.outboxRowVanished(outboxId)
        }

        var changedOriginalHeaderId: String?
        if let originalId = outbox.originalMessageHeaderId,
           var original = try resolveOriginalMessage(
                originalId: originalId,
                parentRfc822MessageId: Self.queuedParentRfc822MessageId(of: outbox),
                accountId: outbox.accountId,
                db: db
           ) {
            // 🚨 ADMIT THROUGH THE PROVIDER-ADDRESS PREDICATE (audit A-6).
            //
            // Both flag ops below used to name `original.stableId` — an rfc822
            // Message-ID on IMAP — with no `observedUidValidity`. That is exactly
            // the shape the drain's checkpoint A exists to refuse, so on IMAP the
            // `\Answered` / `$Forwarded` keyword was queued and never executed,
            // every time: a silently accepted, deterministically lost action.
            // ⚠ CORRECTED (audit round 2): this said "deleted unexecuted on the
            // next drain", which was checkpoint A's behaviour when the defect
            // shipped. It now SKIPS rather than deletes — an absence of evidence is
            // not an exit — so the same shape today leaves a permanently
            // unclaimable row. Same loss to the user, different wreckage.
            //
            // `nil` here means the account row, the folder row or its epoch is
            // missing — an ABSENCE of evidence. We refuse to queue rather than
            // queue an op that can only be refused. That refusal is the documented
            // `IOS-EPOCH-001` fail-closed window and it STAYS.
            //
            // 🚨 THE LOCAL FLAG AND THE DURABLE OP SHARE ONE FATE (audit round 2).
            // `original.isReplied` / `.isForwarded` used to be set OUTSIDE these
            // guards, so when the admission was nil the local flag was written and
            // no durable op was queued — no retry, no record, no disposition to the
            // caller. `isReplied` is not a private note that the user composed
            // something; it is the local mirror of the server's `\Answered`, and
            // every reader treats it as such. Writing it while withholding the
            // gesture makes the UI assert a server-side flag that was never queued
            // and never will be — a claim about the SERVER, made on the strength of
            // evidence we just admitted we do not have. The siblings that
            // decide the same question — `UserLabelMenuModel.applyLabel` /
            // `removeLabel` — both refuse
            // BEFORE the local mutation ("Refuse before the local insert so neither
            // half lands"), and this site now has the same shape rather than a
            // third one.
            //
            // ⚠ The FIX IS NOT to admit the gesture anyway. Withholding an
            // unaddressable durable op is the specified disposition; the defect was
            // only the local lie about what that withholding meant. When the
            // admission returns, the ordinary reply-detect sweep re-establishes the
            // flag from the server's own state.
            // No gesture stamp: the original is read here, at execution time,
            // not from a row someone was shown, so a stamp inherited from the
            // task that started this drain must not refuse it.
            let flagAdmission = try FolderResetGeneration.$gestureStamp.withValue(nil) {
                try AccountManager.admittedOrdinaryActionTargets(
                    [original], accountId: original.accountId,
                    folderPath: original.folderPath, db: db)
            }
            if outbox.isForward {
                if let flagAdmission {
                    original.isForwarded = true
                    var markForwardedOp = PendingOperation(
                        type: .markForwarded,
                        messageIds: flagAdmission.providerIds,
                        accountId: original.accountId,
                        folderPath: original.folderPath,
                        observedUidValidity: flagAdmission.observedUidValidity,
                        sentAt: outbox.sentAt)
                    try markForwardedOp.insert(db)
                    changedOriginalHeaderId = originalId
                }
            } else {
                if let flagAdmission {
                    original.isReplied = true
                    // #915: reply-all and the send time travel as generic payload;
                    // the provider decides what they mean on its wire.
                    var markRepliedOp = PendingOperation(
                        type: .markReplied,
                        messageIds: flagAdmission.providerIds,
                        accountId: original.accountId,
                        folderPath: original.folderPath,
                        observedUidValidity: flagAdmission.observedUidValidity,
                        replyAll: outbox.isReplyAll,
                        sentAt: outbox.sentAt)
                    try markRepliedOp.insert(db)
                    changedOriginalHeaderId = originalId
                }
                // ⚑ DELIBERATELY OUTSIDE the admission guard. An action tag is
                // LOCAL-ONLY (ADR-IOS-036) — clearing `reply` claims nothing about
                // the server, so an unaddressable parent is no reason to leave a
                // stale "needs reply" badge on a message the user just replied to.
                // Its `.setTag` op is excluded from checkpoint A for the same
                // reason, which is why it carries `stableId` and no epoch.
                if original.actionTag == .reply {
                    // `ActionTag.none` is the real tag VALUE "none", not
                    // Optional.none — so this STAMPS `actionTagSetAt`, it does
                    // not clear it.
                    original.setActionTag(ActionTag.none)
                    var setTagOp = PendingOperation(
                        type: .setTag,
                        messageIds: [original.stableId],
                        accountId: original.accountId,
                        folderPath: original.folderPath,
                        tagValue: ActionTag.none.rawValue)
                    try setTagOp.insert(db)
                    changedOriginalHeaderId = originalId
                } else if Self.isStillQueuedTagClear(of: outbox, on: original) {
                    // Queuing cleared the tag (#1490) and queued no op for it.
                    // Now that the reply has gone out, the clear gets the
                    // `.setTag` op every tag change queues (local-only, as
                    // above). A tag set since is left alone; a Reply tag is
                    // cleared by the branch above.
                    var setTagOp = PendingOperation(
                        type: .setTag,
                        messageIds: [original.stableId],
                        accountId: original.accountId,
                        folderPath: original.folderPath,
                        tagValue: ActionTag.none.rawValue)
                    try setTagOp.insert(db)
                }
            }
            // This send has gone out, so no other unsent send of the same kind
            // to this original may take back what it stands for (#1490). A
            // reply (a forward) that changed the original at its Send and is
            // removed unsent later (a failed row the user discards after
            // sending again, a held row undone) must leave the original as
            // this completion leaves it. So their records lose those changes
            // here, each on the terms this completion applied it: the mark
            // only when it admits the original (the mark and its server op
            // share one fate, above), a reply's cleared Reply tag always (the
            // clear above is local and runs whatever the admission). A reply
            // never speaks for a forward's mark, nor a forward for a reply's.
            // This row matches too and is deleted below; a row already sent
            // cannot be removed unsent. A released tag clear gets no `.setTag`
            // op: this completion did not make that clear, and the other row's
            // completion no longer finds it in its record. The op is local-only
            // (ADR-IOS-036), so only the demo account's shield against a tag
            // write-back (IOS-OUTBOX-010) is missing for it. outboxMessage
            // holds only unsent, failed and unfinalized sends.
            var released: OutboxMessage.QueuedOriginalChanges = flagAdmission != nil ? [.setMark] : []
            if !outbox.isForward { released.insert(.clearedReplyTag) }
            if !released.isEmpty {
                try db.execute(
                    sql: """
                        UPDATE outboxMessage
                        SET originalChangesAtQueue = originalChangesAtQueue & ~?
                        WHERE originalMessageHeaderId = ? AND isForward = ?
                        """,
                    arguments: [released.rawValue, originalId, outbox.isForward])
            }
            try original.update(db)
        }

        var draftDir: String?
        var cleanup: ServerDraftCleanup?
        var preservedMismatchedDraftId: String?
        if let draftId = outbox.draftId,
           let liveDraft = try Draft.fetchOne(db, key: draftId) {
            if liveDraft.accountId == outbox.accountId,
               let ownerEpoch = outbox.instanceEpoch,
               !ownerEpoch.isEmpty,
               liveDraft.instanceEpoch == ownerEpoch {
                draftDir = liveDraft.attachmentsDirName
                if let serverDraftId = liveDraft.serverDraftId ?? outbox.serverDraftId {
                    cleanup = ServerDraftCleanup(
                        accountId: outbox.accountId,
                        serverDraftId: serverDraftId,
                        gmailContainedMessageId: outbox.serverDraftGmailMessageId,
                        gmailEntryId: liveDraft.serverDraftMessageId ?? outbox.serverDraftGmailMessageId,
                        folderPath:
                            liveDraft.serverDraftFolderPath
                            ?? outbox.draftServerFolderPath,
                        uidValidity:
                            liveDraft.serverDraftUidValidity
                            ?? outbox.draftServerUidValidity)
                }
                try DraftStore.applyDelete(
                    id: liveDraft.id,
                    expectedInstanceEpoch: ownerEpoch,
                    db: db)
            } else {
                preservedMismatchedDraftId = liveDraft.id
            }
        } else if let serverDraftId = outbox.serverDraftId {
            // An absent local Draft leaves the immutable Outbox owner authoritative.
            cleanup = ServerDraftCleanup(
                accountId: outbox.accountId,
                serverDraftId: serverDraftId,
                gmailContainedMessageId: outbox.serverDraftGmailMessageId,
                gmailEntryId: outbox.serverDraftGmailMessageId,
                folderPath: outbox.draftServerFolderPath,
                uidValidity: outbox.draftServerUidValidity)
        }

        let outboxDir = outbox.attachmentsDirName
        guard try OutboxMessage.deleteOne(db, key: outbox.id) else {
            throw OutboxFinalizeError.outboxDeleteDidNotLand(outbox.id)
        }
        return CompletedSendCleanupDisposition(
            accountId: outbox.accountId,
            outboxDir: outboxDir,
            draftDir: draftDir,
            changedOriginalHeaderId: changedOriginalHeaderId,
            serverDraftCleanup: cleanup,
            preservedMismatchedDraftId: preservedMismatchedDraftId)
    }

    private func finalizeOutboxMessage(_ msg: OutboxMessage) async {
        // PORT 4651d894b: fresh completion verification before any mutation.
        do {
            guard let fresh = try await dbPool.read({
                try OutboxMessage.fetchOne($0, key: msg.id)
            }), fresh.sentAt != nil, fresh.appendedToSent else {
                return
            }
        } catch {
            return
        }

        // The write below deletes the Outbox row, and with it the protection its
        // `sentMessageId` gave the Sent placeholder in every stale check
        // (`outboxProtectedRfc822s`). A provider that files its Sent copy itself
        // after accepting the send (Outlook) may not list that copy yet when the
        // post-send listing below runs, and that listing's stale check removed the
        // placeholder until a later sync listed the copy (#548). So the
        // placeholder's id goes on the recently-completed shield first, which every
        // stale check reads inside its write: a check sees the Outbox row or the
        // shield, never neither. A listing that lists the copy still swaps the
        // placeholder for it by Message-ID; once the shield ends, a listing still
        // without the copy removes it as before. A send whose row was written
        // under the provider's own id (`readSentCopy`) has no placeholder, and the
        // entry then names no row.
        recordRecentlyCompleted(
            messageIds: [Self.sentPlaceholderMessageId(outboxId: msg.id)],
            ttl: SyncConfig.sentPlaceholderProtectionSeconds)

        let disposition: CompletedSendCleanupDisposition
        do {
            disposition = try await retryWrite(
                dbPool, label: "Outbox"
            ) { db in
                try Self.deleteCompletedSendAtomic(outboxId: msg.id, db: db)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: atomic finalize failed for \(msg.id); leaving it for reconcile")
            return
        }

        if let outboxDir = disposition.outboxDir {
            let url = OutboxMessage.attachmentsBaseDir
                .appendingPathComponent(outboxDir, isDirectory: true)
            try? FileManager.default.removeItem(at: url)
        }
        if let draftDir = disposition.draftDir {
            DraftAttachmentStorage.deleteAttachments(dirName: draftDir)
        }
        // The send's own replied/forwarded mark and its Reply-tag clear are written
        // here, at send completion (#1468), so this post refreshes the original's
        // open screen.
        if let originalId = disposition.changedOriginalHeaderId {
            NotificationCenter.default.post(
                name: .messageDataDidChange, object: originalId)
        }
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)

        if let mismatched = disposition.preservedMismatchedDraftId {
            BackgroundSyncLogger.logDebug("[Outbox] Preserved owner/generation-mismatched Draft \(mismatched)")
        }

        if let cleanup = disposition.serverDraftCleanup,
           let provider = providers[cleanup.accountId] {
            let kind = Self.draftRuntimeIdentityKind(for: provider)
            let identity: DraftDeleteIdentity?
            switch kind {
            case .gmail:
                if !cleanup.serverDraftId.isEmpty {
                    identity = .gmail(resourceId: cleanup.serverDraftId)
                } else if let contained = cleanup.gmailContainedMessageId {
                    identity = .gmailContainedMessage(messageId: contained)
                } else {
                    identity = nil
                }
            case .outlook:
                identity = .outlook(graphId: cleanup.serverDraftId)
            case .demo:
                identity = .demo(localId: cleanup.serverDraftId)
            case .imap:
                if let folder = cleanup.folderPath,
                   let epoch = cleanup.uidValidity,
                   let uid = Int(cleanup.serverDraftId), uid > 0 {
                    identity = .imap(
                        folder: folder, uidValidity: epoch, uid: uid)
                } else {
                    identity = nil
                }
            case .unknown:
                identity = nil
            }
            if let identity {
                _ = await queueDraftDelete(
                    identity: identity,
                    gmailEntryId: cleanup.gmailEntryId,
                    accountId: cleanup.accountId,
                    folderPath: cleanup.folderPath)
            }
        }

        if let queue = workQueues[disposition.accountId] {
            let accountId = disposition.accountId
            Task {
                do {
                    if let folder = try await self.dbPool.read({ db in
                        try Folder
                            .filter(Column("accountId") == accountId
                                && Column("role") == FolderRole.sent.rawValue)
                            .fetchOne(db)
                    }) {
                        // No work-queue slot around it: the listing takes the
                        // account's sync turn, and a slot held while waiting for
                        // the turn can starve the turn's holder of a slot.
                        _ = try await self.syncEngine.syncFolderMessages(
                            folder: folder, provider: queue.provider)
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[Outbox] Post-send Sent folder sync failed: \(error)")
                }
            }
        }
    }

    /// The original's Message-ID as the queued send carries it: a reply's
    /// In-Reply-To, or the last References id of a forward, which carries no
    /// In-Reply-To (`ThreadUtils.outgoingThreadHeaders`, #1483). A forward queued
    /// before that change still ends its References with the original's id, the
    /// way the builder has always appended it.
    nonisolated static func queuedParentRfc822MessageId(of outbox: OutboxMessage) -> String? {
        outbox.isForward ? outbox.references.last : outbox.inReplyTo
    }

    /// Resolve the original message for isReplied/isForwarded updates.
    ///
    /// PORT/SUBTRACT — v2final's ADR-IOS-061 F6/F7 guard, reduced to the
    /// provider-ID forward-port boundary. The exact local provider key must still
    /// belong to the sending account, and the queued send's own record of the
    /// original's Message-ID (`queuedParentRfc822MessageId`) must corroborate the
    /// row's RFC identity. Missing or disagreeing evidence fails closed. The
    /// reference's RFC candidate search, sibling expansion, and reset/redrive
    /// machinery are intentionally omitted; sync reconciles a moved or otherwise
    /// unprovable original without risking a wrong-message mutation.
    private nonisolated static func resolveOriginalMessage(
        originalId: String,
        parentRfc822MessageId: String?,
        accountId: String,
        db: Database
    ) throws -> MessageHeader? {
        guard let header = try MessageHeader.fetchOne(db, key: originalId),
              header.accountId == accountId,
              let expectedRfc = MessageIdentity.comparableRfc822Identity(parentRfc822MessageId),
              let headerRfc = MessageIdentity.comparableRfc822Identity(header.rfc822MessageId),
              expectedRfc == headerRfc else {
            return nil
        }
        return header
    }

    /// Mark the original of a reply or forward being queued (#1490), inside the
    /// queuing write, and record on `outbox` exactly what changed.
    ///
    /// The original is resolved as the completion resolves it. The mark is
    /// written only when the original is addressable now, the same admission the
    /// completion's server op needs, so the local mark never claims a flag the
    /// server cannot be sent. A reply's Reply tag goes to none, stamped with the
    /// row's `createdAt` so an unsent removal can tell the tap's own value from a
    /// later one; it is local-only, so it is cleared whatever the admission. No
    /// op is queued here: the completion queues the server's mark (and the tag
    /// clear's local-only `.setTag`) once the send has gone out, so an unsent
    /// removal has nothing to take back on the server.
    ///
    /// Returns the original's id when its row changed.
    nonisolated static func markOriginalAtQueue(
        _ outbox: inout OutboxMessage, db: Database
    ) throws -> String? {
        var changes: OutboxMessage.QueuedOriginalChanges = []
        outbox.originalChangesAtQueue = changes.rawValue
        guard let originalId = outbox.originalMessageHeaderId,
              var original = try resolveOriginalMessage(
                  originalId: originalId,
                  parentRfc822MessageId: Self.queuedParentRfc822MessageId(of: outbox),
                  accountId: outbox.accountId,
                  db: db
              ) else {
            return nil
        }
        // No gesture stamp, as at completion: the original is read here, inside
        // this write, not from a row someone was shown.
        let admitted = try FolderResetGeneration.$gestureStamp.withValue(nil) {
            try AccountManager.admittedOrdinaryActionTargets(
                [original], accountId: original.accountId,
                folderPath: original.folderPath, db: db)
        } != nil
        if outbox.isForward {
            if admitted, !original.isForwarded {
                original.isForwarded = true
                changes.insert(.setMark)
            }
        } else {
            if admitted, !original.isReplied {
                original.isReplied = true
                changes.insert(.setMark)
            }
            if original.actionTag == .reply {
                original.setActionTag(ActionTag.none, at: outbox.createdAt)
                changes.insert(.clearedReplyTag)
            }
        }
        outbox.originalChangesAtQueue = changes.rawValue
        guard !changes.isEmpty else { return nil }
        try original.update(db)
        return originalId
    }

    /// Undo what queuing `outbox` changed on its original (#1490), inside the
    /// write that removes the unsent row: Undo, Undo to Drafts, and the Outbox
    /// discard (`cancelHeldOutboxRow`). Only this row's own record is undone, so
    /// a mark another send set, or one the server already had, stays.
    ///
    /// The mark goes back to unset. The tag goes back to Reply only while it is
    /// still the tap's none (same stamp); any later tag wins. The restored Reply
    /// gets the `.setTag` op every tag change queues (action tags are
    /// local-only, ADR-IOS-036), after any clear a pass queued during the hold.
    ///
    /// A reply the user has sent since keeps both. One this device sent has
    /// already taken them off this row's record at its completion
    /// (`deleteCompletedSendAtomic`). One sent from another client is found by
    /// its copy in Sent (`ReplyParentResolver.hasStoredReply`; on Outlook, a copy
    /// stored from a read that expanded the threading ids, #1559), asked only by a reply that set the
    /// mark: its original was unreplied at Send, so a stored reply is news.
    /// Another app's forward stored there does not count, though it may name
    /// the original in In-Reply-To (`ReplyParentResolver.SentCopy.isForward`).
    /// A reply that found the original already replied gives back the Reply tag
    /// the user had.
    ///
    /// Kept to primary-key reads, that one indexed read (it visits only the
    /// stored copies naming one Message-ID), one update and at most one op insert:
    /// Undo runs this synchronously inside the hold's deadline.
    ///
    /// Returns the original's id when its row changed.
    nonisolated static func revertQueuedOriginalChanges(
        of outbox: OutboxMessage, db: Database
    ) throws -> String? {
        let changes = outbox.queuedOriginalChanges
        guard !changes.isEmpty,
              let originalId = outbox.originalMessageHeaderId,
              var original = try resolveOriginalMessage(
                  originalId: originalId,
                  parentRfc822MessageId: Self.queuedParentRfc822MessageId(of: outbox),
                  accountId: outbox.accountId,
                  db: db
              ) else {
            return nil
        }
        // The Message-ID here only stops a change; the original is the row the
        // send names by primary key (ADR-IOS-068 D4).
        if !outbox.isForward, changes.contains(.setMark),
           try ReplyParentResolver.hasStoredReply(
               toRfc822MessageId: original.rfc822MessageId,
               accountId: original.accountId,
               db: db) {
            return nil
        }
        var changed = false
        if changes.contains(.setMark) {
            if outbox.isForward, original.isForwarded {
                original.isForwarded = false
                changed = true
            } else if !outbox.isForward, original.isReplied {
                original.isReplied = false
                changed = true
            }
        }
        if Self.isStillQueuedTagClear(of: outbox, on: original) {
            original.setActionTag(.reply)
            var setTagOp = PendingOperation(
                type: .setTag,
                messageIds: [original.stableId],
                accountId: original.accountId,
                folderPath: original.folderPath,
                tagValue: ActionTag.reply.rawValue)
            try setTagOp.insert(db)
            changed = true
        }
        guard changed else { return nil }
        try original.update(db)
        return originalId
    }

    /// Whether `original` still carries the none tag queuing `outbox` wrote: the
    /// row recorded the clear, and the tag is none with the row's own stamp.
    nonisolated static func isStillQueuedTagClear(
        of outbox: OutboxMessage, on original: MessageHeader
    ) -> Bool {
        outbox.queuedOriginalChanges.contains(.clearedReplyTag)
            && original.actionTag == ActionTag.none
            && original.actionTagSetAt == outbox.createdAt
    }

    // draftsFolderPath is defined in AccountManagerActions

    /// Get the provider for an account by ID.
    private func providerForAccount(_ accountId: String) async throws -> any EmailProvider {
        guard let account = try await dbPool.read({ db in try Account.fetchOne(db, key: accountId) }),
              let provider = providers[account.id] else {
            throw NSError(domain: "AccountManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No provider for account \(accountId)"])
        }
        return provider
    }

    // MARK: - Crash Recovery

    /// On app launch, recover outbox state from any crash during the previous session.
    ///
    /// - Messages with `sentAt != nil` AND `appendedToSent == true` were fully completed
    ///   but the DB delete didn't finish — delete them now.
    /// - Messages with `sentAt != nil` AND `appendedToSent == false` were sent but the
    ///   Sent folder append didn't complete — keep them for drainPendingSentAppends.
    /// - Messages with `sentAt == nil` and status `sending` were mid-send when the app
    ///   crashed — become `lookThenSend`: looked for in Sent, and sent again only when not there.
    /// - Cleans up orphaned attachment directories that have no matching DB row.
    ///
    /// 🚨 THE DRAIN LATCH IS ACQUIRED HERE, IN THE SAME SYNCHRONOUS RUN AS THE
    /// CHECK, AND HELD ACROSS THE RESET WRITE. Do not move the check to a caller
    /// and do not "re-check it after the await" — that is the same race one
    /// frame later.
    ///
    /// The reset below is the ONE transition in the outbox that makes a
    /// `.sending` row claimable again, and durable state alone cannot tell the
    /// two producers of `.sending`/`sentAt == nil` apart: crash residue from a
    /// dead session (which MUST be reset) and a row a live in-process drain has
    /// just claimed and put on the SMTP wire (which must NOT be). `sentAt` does
    /// not separate them — it is stamped only AFTER `provider.send()` returns,
    /// so an in-flight send carries `sentAt == nil` exactly like residue.
    /// Two things together separate them. `isDrainingOutbox`: `drainOutbox` sets
    /// it synchronously and holds it for the whole round, so no message is
    /// claimed while this function holds it. `liveOutboxSends`: a send can
    /// outlast its round (`sendWithinRound`), and its message is in this set
    /// until it has written its result. The NSE never sends.
    ///
    /// So the latch and the set are what AUTHORISE the reset, and an authorising latch has
    /// to be observed no later than the write it authorises. Observing it and
    /// then suspending is not enough: `reconcileOutbox`'s first statement is an
    /// `await dbPool.read`, `AccountManager` is an actor, and
    /// `PrioritizedDatabase.read`'s async overload runs a full NSE staging merge
    /// before it reads (measured at 7.6 s on a cold-I/O boot) — and staging is
    /// pending precisely on foreground return. A drain starting in that window
    /// claimed a row, put its SMTP transaction on the wire, and this function
    /// then reset that row to `.queued` from a snapshot taken after the claim.
    /// `discardOutboxMessageConfirmed` refuses `.sending` and `sentAt != nil`,
    /// so a row reset that way became discardable WHILE ITS SEND WAS ON THE
    /// WIRE: the row and its attachments were deleted, `stampSentAt` matched no
    /// row, and the send returned at its guard — no optimistic Sent header, no
    /// Sent APPEND, no finalize. The recipient received a message the user had
    /// been told was discarded, and it never appeared in Sent. Outbox
    /// Reliability Rules 3 and 10 both forbid that.
    ///
    /// Holding the latch here closes BOTH production reconciliation entries at
    /// once — the launch one (`reconcilePendingOperations`, which had no check
    /// at all) and the foreground one (`reconcileOutboxOnForeground`) — because
    /// both funnel through this function.
    ///
    /// WHAT THE HOLD COSTS, stated as a fail-closed edge rather than hidden: a
    /// drain trigger that fires while reconciliation is running is skipped, and
    /// a reconciliation that finds a drain in flight runs when that drain ends
    /// (`outboxReconcileIsDue`). Neither drops an intention. The skipped drain is subsumed by
    /// this function's own trailing `drainOutbox()`, which runs after the latch
    /// is released and re-reads the table.
    func reconcileOutbox() async {
        guard !isDrainingOutbox else {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[Outbox] Reconcile waits: a drain owns the outbox; a send may be on the wire")
            }
            outboxReconcileIsDue = true
            return
        }
        outboxReconcileIsDue = false
        do {
            isDrainingOutbox = true
            defer { isDrainingOutbox = false }
            await performOutboxReconciliation()
        }
        // Outside the hold, so the recovered rows this pass produced are
        // actually drained. Anything a skipped trigger would have drained is
        // re-selected here.
        await drainOutbox()
    }

    /// The reconciliation itself. Split out ONLY so `reconcileOutbox` can hold
    /// `isDrainingOutbox` across all of it and release it before the trailing
    /// drain; the classification and its writes are otherwise unchanged.
    private func performOutboxReconciliation() async {
        // Taken before the read: a live send that ends during it has written its own result.
        let live = liveOutboxSends
        let stale: [OutboxMessage]
        do {
            stale = try await dbPool.read { db in
                try OutboxMessage
                    .filter(Column("status") == OutboxStatus.sending.rawValue)
                    .fetchAll(db)
            }
        } catch {
            return
        }

        for message in stale where !live.contains(message.id) {
            if message.sentAt != nil, message.appendedToSent {
                await finalizeOutboxMessage(message)
            } else if message.sentAt == nil {
                // 🚨 NEVER `try?` ON AN OUTBOX STATE TRANSITION (Outbox rule 2).
                //
                // This is the crash-recovery transition that makes a row the round
                // can see again. Nobody knows whether the email went out before the app
                // ended, so it is looked for in Sent first; not counted as a lost answer,
                // so a big upload broken off twice doesn't wait half an hour. Swallowing
                // the failure left the row at `.sending` and the `drainOutbox()`
                // call at the bottom of this function then skipped it, so a message
                // the user believes is sending sat untouched for the rest of the
                // session with nothing logged.
                //
                // The next `reconcileOutbox` re-selects `.sending` and re-attempts,
                // so the row is not permanently stranded — but the failure must be
                // VISIBLE rather than silent, which is what this rule is for.
                do {
                    try await retryWrite(dbPool, label: "Outbox") { db in
                        try db.execute(
                            sql: "UPDATE outboxMessage SET status = ?, errorMessage = NULL, holdUntil = ? WHERE id = ?",
                            arguments: [
                                OutboxStatus.lookThenSend.rawValue,
                                Date().addingTimeInterval(SyncConfig.outboxFirstLookGapSeconds), message.id,
                            ])
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[Outbox] CRITICAL: crash-recovery requeue failed for \(message.id): \(error) — row remains .sending and will NOT drain until the next reconcile")
                }
            }
        }
        // What waits for a sign-in, once no warning stands: a launch forgets the warnings, so each email gets a try. In a
        // running app it is what a failed write left waiting. The round after this pass sends it.
        let waiting = (try? await dbPool.read { db in
            try String.fetchAll(
                db, sql: "SELECT DISTINCT accountId FROM outboxMessage WHERE status = ? AND holdUntil IS NULL",
                arguments: [OutboxStatus.waits.rawValue])
        }) ?? []
        for accountId in waiting where !authFailedAccounts.contains(accountId) {
            _ = await queueWhatWaitedForSignIn(accountId)
        }
        await cleanOrphanedAttachmentDirs()
    }

    /// Second trigger for `reconcileOutbox()`: foreground return.
    ///
    /// `IOS-OUTBOX-001` — reconciliation had exactly ONE trigger, `RootView`'s
    /// launch `.task` (via `reconcilePendingOperations`). A row left `.sending`
    /// with `sentAt == nil` — the crash-mid-send state, and the state reached
    /// when the retrying status write in `sendSingleOutboxMessage` exhausts —
    /// is invisible to `drainOutbox`, which selects `.queued` only, and
    /// `OutboxView` offers the user NO gesture for it: Retry is gated on
    /// `.failed` and Outbox Reliability Rule 10 forbids discarding a `sending`
    /// row. So the user could foreground and background the app all day and the
    /// message would never send and never fail — a dropped user intention by the
    /// wedge corollary, recoverable only by a full process relaunch.
    ///
    /// ⚠️ THIS FUNCTION USED TO CARRY ITS OWN `isDrainingOutbox` GUARD, UNDER A
    /// DO-NOT-RELAX BANNER ASSERTING THAT THE GUARD PROVED NO SEND WAS IN
    /// FLIGHT. THAT ASSERTION WAS FALSE and the banner is deleted rather than
    /// softened — a wrong invariant carrying a warning is worse than none. The
    /// guard read the latch and then `await`ed `reconcileOutbox()`, whose first
    /// statement suspends this actor for as long as an NSE staging merge takes;
    /// a drain starting in that window claimed a row and put its SMTP
    /// transaction on the wire, and the reset then landed on that row anyway.
    /// Checking a latch before a suspension proves nothing about the state at
    /// the write on the far side of it.
    ///
    /// The check now lives in `reconcileOutbox`, which ACQUIRES the latch in the
    /// same synchronous run and HOLDS it across the reset — see the reasoning
    /// there. This entry deliberately keeps no logic of its own, so the launch
    /// entry (`reconcilePendingOperations`, which never had a check at all) and
    /// this one are governed by exactly one piece of code.
    ///
    /// The reconciliation itself is unchanged, so the `sentAt`-before-delete
    /// asymmetry (Outbox Reliability Rule 3) travels with this trigger exactly
    /// as it does with the launch one: a row carrying `sentAt` is finalized or
    /// left to Sent-append recovery, and is NEVER re-queued. Only
    /// `sentAt == nil` rows are reset.
    func reconcileOutboxOnForeground() async {
        await reconcileOutbox()
    }

    /// D2 — the ONE deletion decision the outbox orphan cleaner makes: an
    /// attachment directory is reclaimable only when it is BOTH unreferenced by
    /// a committed row AND older than
    /// `SyncConfig.attachmentOrphanReclaimGraceSeconds`.
    ///
    /// WHY A GRACE WINDOW (and not a marker file or a temp name adopted on
    /// commit). `queueSend` stages the attachment directory to disk via
    /// `OutboxMessage.saveAttachments` BEFORE the gated write that commits the
    /// referencing row — deliberately, so that file I/O never runs inside a DB
    /// transaction (Outbox Reliability Rule 6) and a half-written dir can never
    /// be adopted by a committed row. For the whole staging→commit window the
    /// directory is live user data that NO committed row references, so an
    /// "unreferenced ⇒ orphan" sweep DELETES it; `loadAttachments` then fails
    /// closed (Outbox Rule 5) and the send is permanently failed.
    /// - A staging marker file needs its own crash-safe lifecycle (nothing
    ///   removes a marker left by a killed process), i.e. it replaces the orphan
    ///   problem with a second orphan problem one level up.
    /// - A temp name adopted on commit cannot work on the outbox side at all:
    ///   the directory name IS the row id (`attachmentsDirName = self.id`), so
    ///   adoption would be a post-commit RENAME — reopening the identical window
    ///   on the far side of the commit.
    /// - The grace window costs only DELAYED byte reclamation. This cleaner is
    ///   pure byte reclamation, never repair (the DB always has exactly one
    ///   owner), it runs on every `reconcileOutbox`, and a deferred directory is
    ///   reclaimed by the next pass once it ages out. Sweeping inside the window
    ///   costs the user's attachments. That asymmetry decides it.
    ///
    /// SCOPE — this is a BOUNDED MITIGATION, not a proof of the invariant.
    /// Nothing in the source bounds staging-to-commit latency below the grace
    /// interval, so the loss window is narrowed by orders of magnitude, not
    /// closed.
    ///
    /// Age comes from the CREATION date — a staging directory is created
    /// immediately before its gated write, so its creation instant IS the start
    /// of the staging→commit window. An UNDETERMINABLE age is treated as
    /// in-flight and deferred: the cost of deferring is bytes, the cost of
    /// deleting is data.
    ///
    /// `now` is a test seam (age is simulated by advancing `now`, never by
    /// backdating filesystem attributes).
    nonisolated static func reclaimUnreferencedAttachmentDirs(
        baseDir: URL,
        referenced: Set<String>,
        now: Date = Date(),
        graceSeconds: TimeInterval = SyncConfig.attachmentOrphanReclaimGraceSeconds
    ) -> (reclaimed: [String], deferredInFlight: [String]) {
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.creationDateKey]
        ) else { return ([], []) }

        var reclaimed: [String] = []
        var deferredInFlight: [String] = []
        for dir in dirs {
            let dirName = dir.lastPathComponent
            guard !referenced.contains(dirName) else { continue }
            let created = try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate
            guard let created, now.timeIntervalSince(created) >= graceSeconds else {
                deferredInFlight.append(dirName)
                continue
            }
            try? FileManager.default.removeItem(at: dir)
            reclaimed.append(dirName)
        }
        return (reclaimed, deferredInFlight)
    }

    /// Remove attachment directories that have no matching outboxMessage row.
    private func cleanOrphanedAttachmentDirs() async {
        let baseDir = OutboxMessage.attachmentsBaseDir
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil) else { return }
        guard !dirs.isEmpty else { return }

        let existingIds: Set<String>
        do {
            existingIds = try await dbPool.read { db in
                let ids = try String.fetchAll(db, sql: "SELECT id FROM outboxMessage WHERE attachmentsDirName IS NOT NULL")
                return Set(ids)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] WARNING: Could not fetch outbox IDs for orphan cleanup: \(error)")
            return
        }

        let sweep = Self.reclaimUnreferencedAttachmentDirs(baseDir: baseDir, referenced: existingIds)
        if DebugModeManager.isLoggingEnabled() {
            for dirName in sweep.reclaimed {
                BackgroundSyncLogger.logDebug("[Outbox] Cleaning orphaned attachment dir: \(dirName)")
            }
        }
        if DebugModeManager.isLoggingEnabled(), !sweep.deferredInFlight.isEmpty {
            BackgroundSyncLogger.logDebug("[Outbox] Deferred \(sweep.deferredInFlight.count) unreferenced attachment dir(s) inside the staging grace window")
        }
    }

    /// Retry a failed outbox message: reset it to `.queued` and clear
    /// `retryCount` so it gets a fresh set of automatic retries. Returns true
    /// only when the reset ACTUALLY landed on exactly one row.
    ///
    /// D1 — the UPDATE is a compare-and-swap on `status = 'failed' AND sentAt IS
    /// NULL`, not a blind write keyed on id alone. Without the predicate the
    /// only gate was the SwiftUI row snapshot in `OutboxView` (`== .failed`),
    /// which `NavigationStore`'s 100 ms refresh debounce leaves visible after a
    /// first Retry already queued the row and the drain claimed it `.sending` —
    /// so a second activation off that stale snapshot reset a LIVE send back to
    /// `.queued`. `sentAt IS NULL` is equally load-bearing: `sentAt` set means
    /// the provider send already succeeded, so the row belongs exclusively to
    /// Sent-append/finalization recovery and must never re-enter the send phase
    /// (it is the double-send firewall marker — same reason
    /// `discardOutboxMessageConfirmed` refuses on it).
    ///
    /// This does NOT narrow the user's intention: a manual Retry of any unsent
    /// `.failed` row is still admitted, which is the whole protected flow. A row
    /// already `.queued`/`.sending` is *already carrying* the requested retry,
    /// so refusing a second activation drops nothing. Automatic retries never
    /// come through here (the send-failure path writes `.queued`/`.failed`
    /// directly, and reconciliation handles `.sending` rows itself).
    ///
    /// Side effects are gated on the committed change, mirroring
    /// `discardOutboxMessageConfirmed`: a refused retry must not signal success
    /// and must not kick a drain.
    @discardableResult
    nonisolated func retryOutboxMessage(_ messageId: String) -> Bool {
        do {
            // ⚠️ SYNCHRONOUS BY DESIGN — DO NOT CONVERT TO async. Deliberate design decision from the
            // IOS-PERF-010 audit (Member 4), NOT an oversight. It is held synchronous for SYMMETRY with
            // its pair discardOutboxMessageConfirmed: the two form a matched synchronous pair, and
            // converting one half of a deliberately symmetric pair is the fix-at-one-entry-of-two shape
            // IOS-OUTBOX-006 warns against. An `await` also widens the NavigationStore refresh-debounce
            // window this D1 CAS closes, so a repeat Retry off the stale `.failed` snapshot is refused
            // silently and Retry feels unresponsive. Trip-wire: if this ever starts writing holdUntil it
            // moves under Member 5's deadline proof (Proof A) and must stay synchronous for that reason
            // too. Keep it synchronous.
            let admitted: Bool = try AppDatabase.dbPool.write { db in
                try db.execute(
                    sql: """
                        UPDATE outboxMessage SET status = ?, errorMessage = NULL, retryCount = 0
                        WHERE id = ? AND status = ? AND sentAt IS NULL
                        """,
                    arguments: [
                        OutboxStatus.queued.rawValue,
                        messageId,
                        OutboxStatus.failed.rawValue,
                    ]
                )
                return db.changesCount == 1
            }
            guard admitted else {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[Outbox] Cannot retry \(messageId) — absent, not failed, or already sent")
                }
                return false
            }
            NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
            Task { await self.sendInARoundOfTheirOwn() }
            return true
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to retry \(messageId): \(error)")
            return false
        }
    }

    /// Cancel one still-queued Outbox row and report whether the delete committed.
    /// Undo reopens compose only after this exact confirmation. Sending or sent-at
    /// rows are not cancellation authority; failed-but-unsent rows remain cancellable.
    /// Used only by Undo's arm for a send that is proven not this generation; the
    /// Outbox swipe uses `cancelOutboxMessageReturningDraftConfirmed`.
    @discardableResult
    nonisolated func discardOutboxMessageConfirmed(_ messageId: String) -> Bool {
        do {
            // ⚠️ SYNCHRONOUS BY DESIGN — DO NOT CONVERT TO async. This is a deliberate, load-bearing
            // design decision from the IOS-PERF-010 audit (Member 5, Proofs A/B/C; memory 104), NOT an
            // oversight and NOT a perf smell to "fix". A future perf pass or linter that re-flags this
            // synchronous @MainActor GRDB write must stop here: converting it re-introduces the
            // IOS-OUTBOX-006 Undo-Send bug. PendingSendService.undoAndReopen() reads authority and applies this
            // discard in ONE @MainActor run before the durable hold's buffered
            // cancellation deadline. Adding an
            // `await` on this write does two irreversible things:
            //   1. It admits a second Undo tap between decision and apply (Proof B, reentrancy).
            //   2. It can overrun the outboxClaimBufferSeconds budget, so the drain's atomicClaim flips
            //      this row to `.sending` first; the discard then refuses on `.sending`, the Undo raises
            //      a truthful "cancellation wasn't confirmed" alert after the Undo button is gone — and
            //      the mail is delivered anyway (Proof A, the deadline). That is the IOS-OUTBOX-006 end
            //      state (Outbox Reliability Rules 3 and 10), which nothing recovers.
            // Keep it synchronous.
            let outcome = try AppDatabase.dbPool.write { db in
                try Self.cancelHeldOutboxRow(db: db, messageId: messageId)
            }
            guard outcome.deleted else { return false }
            finishOutboxCancellation(outcome)
            return true
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to cancel \(messageId): \(error)")
            return false
        }
    }

    /// What an Outbox cancellation committed.
    struct HeldOutboxCancellation: Sendable {
        let deleted: Bool
        /// The attachment directory the deleted row owned.
        let dir: String?
        /// The original whose queue-time changes the cancellation undid.
        let revertedOriginalHeaderId: String?
        /// The draft row the deleted Outbox row kept, as that row named it (its
        /// draft id, account and generation). Nil when the row named none.
        let keptDraft: PendingSendService.RetainedDraftAuthority?
        /// The deleted row's status as this write read it. Nil when refused.
        let status: OutboxStatus?

        static let refused = HeldOutboxCancellation(
            deleted: false, dir: nil, revertedOriginalHeaderId: nil, keptDraft: nil, status: nil)
    }

    /// The database half of `discardOutboxMessageConfirmed`, so it can join a
    /// larger write: delete the row only while it is unsent and not sending,
    /// and undo what queuing it changed on its original
    /// (`revertQueuedOriginalChanges`, #1490). Every unsent removal runs this.
    static func cancelHeldOutboxRow(
        db: Database, messageId: String
    ) throws -> HeldOutboxCancellation {
        guard let msg = try OutboxMessage.fetchOne(db, key: messageId),
              msg.outboxStatus != .sending,
              msg.sentAt == nil,
              try OutboxMessage.deleteOne(db, key: messageId) else {
            return .refused
        }
        let reverted = try revertQueuedOriginalChanges(of: msg, db: db)
        var keptDraft: PendingSendService.RetainedDraftAuthority?
        if let draftId = msg.draftId, !draftId.isEmpty,
           let epoch = msg.instanceEpoch, !epoch.isEmpty {
            keptDraft = PendingSendService.RetainedDraftAuthority(
                draftId: draftId, accountId: msg.accountId, instanceEpoch: epoch)
        }
        return HeldOutboxCancellation(
            deleted: true, dir: msg.attachmentsDirName,
            revertedOriginalHeaderId: reverted, keptDraft: keptDraft, status: msg.outboxStatus)
    }

    /// The work after an Outbox cancellation commits.
    nonisolated func finishOutboxCancellation(_ cancellation: HeldOutboxCancellation) {
        if let dirName = cancellation.dir {
            let dir = OutboxMessage.attachmentsBaseDir
                .appendingPathComponent(dirName, isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
        }
        // The original lost this send's mark or got its Reply tag back (#1490).
        if let originalId = cancellation.revertedOriginalHeaderId {
            NotificationCenter.default.post(name: .messageDataDidChange, object: originalId)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        }
        NotificationCenter.default.post(name: .backgroundDataDidChange, object: nil)
        Task { await self.drainOutbox() }
    }

    /// Delete on a chat's "Not sent" bubble: the user throws the email away, so its draft goes with it. Only this
    /// Delete does that; Undo Send and the Outbox's swipe keep the draft. A copy on the server goes as with compose's
    /// Discard: on Gmail and IMAP it can't be brought back.
    ///
    /// Not synchronous like the cancellations around it: the row's send has ended, so no hold runs out meanwhile, and
    /// a Retry that comes first wins.
    func deleteUnsentMessage(_ messageId: String) async {
        let draftKinds = providers.mapValues(Self.draftRuntimeIdentityKind(for:))
        do {
            let deletion = try await dbPool.write { db in
                try Self.deleteHeldOutboxRowAndDraft(db: db, messageId: messageId, draftKinds: draftKinds)
            }
            guard deletion.cancel.deleted else { return }
            if let dir = deletion.draftDir { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
            finishOutboxCancellation(deletion.cancel)
            // The Drafts list on screen reads again.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            Task { await drainPendingQueue() }
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to delete \(messageId): \(error)")
        }
    }

    /// The email was sent on its way again before its Delete: thrown inside the write, so nothing changes.
    struct RetriedBeforeDelete: Error {}

    /// The one write of `deleteUnsentMessage`. The draft stays when it changed hands since the Send (another
    /// generation), and when it is on the server at an address that can't be proved: without its server copy it
    /// would come back with the next sync.
    static func deleteHeldOutboxRowAndDraft(
        db: Database, messageId: String, draftKinds: [String: DraftRuntimeIdentityKind]
    ) throws -> (cancel: HeldOutboxCancellation, draftDir: String?) {
        let cancel = try cancelHeldOutboxRow(db: db, messageId: messageId)
        guard cancel.deleted else { return (cancel, nil) }
        guard cancel.status == .failed else { throw RetriedBeforeDelete() }
        guard let kept = cancel.keptDraft,
              let draft = try Draft.fetchOne(db, key: kept.draftId), kept.matches(draft) else { return (cancel, nil) }
        guard draft.serverDraftId?.isEmpty == false else {
            try DraftStore.applyDelete(id: draft.id, expectedInstanceEpoch: kept.instanceEpoch, db: db)
            return (cancel, draft.attachmentsDirName)
        }
        guard let identity = DraftStore.priorIdentity(for: draft, runtimeKind: draftKinds[draft.accountId] ?? .unknown),
              let folderPath = try draft.serverDraftFolderPath
                ?? draftsFolderPath(db: db, accountId: draft.accountId) else { return (cancel, nil) }
        do {
            return (cancel, try admitDraftDelete(
                identity: identity, gmailEntryId: draft.serverDraftMessageId, accountId: draft.accountId, folderPath: folderPath, draftId: draft.id,
                instanceEpoch: kept.instanceEpoch, deleteOwnedLocalDraft: true, db: db))
        } catch ProviderError.actionIdentityResolutionFailed {
            return (cancel, nil)
        }
    }

    /// Undo Send's confirmed cancellation, with the kept draft returned to Drafts
    /// in the SAME write, so no committed state has the Outbox row gone and the
    /// message in neither the Outbox nor Drafts (ADR-IOS-065, as superseded on v3).
    ///
    /// Synchronous like `discardOutboxMessageConfirmed`, for the same reason
    /// (its comment above): the cancellation must land in the Undo tap's own
    /// main-actor turn, before the drain's claim.
    ///
    /// In one transaction (`cancelReturningKeptDraft`): the cancellation; then, in a
    /// savepoint, the kept row saved at its own generation (`DraftStore.admitSave`
    /// with that generation as both new and expected, so it neither rotates nor is
    /// re-minted, and a row that changed generation is refused) and its Drafts
    /// admission (`admitDraftToDrafts`, the same write `queueDraftSave` makes). If
    /// the savepoint fails, the cancellation still commits and `returnedToDrafts` is
    /// false; the caller opens the compose as unsaved so Close asks to save it.
    /// `cancelled` false means nothing changed at all.
    nonisolated func discardOutboxMessageReturningDraftConfirmed(
        _ messageId: String,
        authority: PendingSendService.RetainedDraftAuthority
    ) -> (cancelled: Bool, returnedToDrafts: Bool) {
        do {
            let outcome = try AppDatabase.dbPool.write { db in
                try Self.cancelReturningKeptDraft(
                    db: db, messageId: messageId, authority: authority,
                    allowCancelWithoutReturn: true)
            }
            // A failed return is reported after the write commits: a log line
            // written inside the write would outlive a rollback.
            if let returnError = outcome.returnError {
                BackgroundSyncLogger.logDebug("[UndoSend] kept draft not returned to Drafts: \(authority.draftId) \(returnError)")
            }
            guard outcome.cancel.deleted else { return (false, false) }
            finishOutboxCancellation(outcome.cancel)
            if let admission = outcome.admission {
                Task { await self.finishDraftsAdmission(admission) }
            }
            return (true, outcome.admission != nil)
        } catch {
            BackgroundSyncLogger.logDebug("[Outbox] ERROR: Failed to cancel \(messageId): \(error)")
            return (false, false)
        }
    }

    /// What the Outbox row's swipe (Cancel Send, or Move to Drafts once the hold
    /// has passed or the send failed) did.
    enum OutboxMoveToDraftsResult: Equatable, Sendable {
        /// The row is gone and its message is back in Drafts.
        case moved
        /// The row could not be cancelled (sending, sent, or already gone);
        /// nothing changed.
        case refusedNotCancellable
        /// The kept draft could not be returned to Drafts, so nothing changed: the
        /// message is still in the Outbox with its words and attachments.
        /// `willSend`: the row was queued when the write read it, so the drain may
        /// still send it; false for a failed row, which waits for Retry.
        case refusedNotReturned(willSend: Bool)
    }

    /// The Outbox row's swipe: cancel the row and return its kept draft to Drafts,
    /// ALL OR NOTHING (#1689). Unlike Undo Send, nothing reopens the compose here,
    /// so a cancellation without the return would delete the only way back to the
    /// words, and when the kept row is gone (#1685, #1696) the last copy of them.
    /// Any failure rolls the whole write back and leaves the row as it was.
    ///
    /// Synchronous like `discardOutboxMessageConfirmed`, for the same reason (its
    /// comment above): the swipe can land just before the buffered deadline, and
    /// the cancellation must commit in the gesture's own main-actor turn, before
    /// the drain's claim. Keep it synchronous.
    nonisolated func cancelOutboxMessageReturningDraftConfirmed(_ messageId: String) -> OutboxMoveToDraftsResult {
        let outcome: CancelReturningKeptDraft
        do {
            outcome = try AppDatabase.dbPool.write { db in
                try Self.cancelReturningKeptDraft(
                    db: db, messageId: messageId, authority: nil,
                    allowCancelWithoutReturn: false)
            }
        } catch let notReturned as KeptDraftNotReturned {
            // Rolled back: the row, its attachments and the original's marks are
            // as they were, at the status this write read.
            BackgroundSyncLogger.logDebug("[Outbox] not moved to Drafts, still in the Outbox: \(notReturned)")
            return .refusedNotReturned(willSend: [.queued, .lookThenSend, .waits].contains(notReturned.status))
        } catch {
            // The write failed before or at its commit, so the row's state was not
            // confirmed: rolled back, nothing changed.
            BackgroundSyncLogger.logDebug("[Outbox] move to Drafts not confirmed: \(error)")
            return .refusedNotCancellable
        }
        guard outcome.cancel.deleted, let admission = outcome.admission else { return .refusedNotCancellable }
        finishOutboxCancellation(outcome.cancel)
        Task { await self.finishDraftsAdmission(admission) }
        return .moved
    }

    /// What `cancelReturningKeptDraft` committed.
    struct CancelReturningKeptDraft: Sendable {
        let cancel: HeldOutboxCancellation
        let admission: DraftsAdmission?
        /// Why the savepoint failed, when it threw.
        let returnError: Error?
    }

    /// The kept draft could not be returned, and the caller does not allow the
    /// cancellation alone: thrown inside the write so the whole write rolls back.
    struct KeptDraftNotReturned: Error {
        /// The row's status as the write read it, before the rollback.
        let status: OutboxStatus?
        let underlying: Error?
    }

    /// The one write body of Undo Send and the Outbox swipe: the cancellation, then
    /// in a savepoint the kept draft's return to Drafts. `authority` nil takes the
    /// kept draft the deleted row names. `allowCancelWithoutReturn` is the one
    /// difference between the callers: Undo reopens the compose from the kept row,
    /// so it may commit the cancellation alone; the swipe may not, and throws
    /// `KeptDraftNotReturned` instead.
    static func cancelReturningKeptDraft(
        db: Database, messageId: String,
        authority: PendingSendService.RetainedDraftAuthority?,
        allowCancelWithoutReturn: Bool
    ) throws -> CancelReturningKeptDraft {
        let cancel = try cancelHeldOutboxRow(db: db, messageId: messageId)
        guard cancel.deleted else {
            return CancelReturningKeptDraft(cancel: cancel, admission: nil, returnError: nil)
        }
        var admission: DraftsAdmission?
        var returnError: Error?
        if let kept = authority ?? cancel.keptDraft {
            do {
                try db.inSavepoint {
                    admission = try returnKeptDraftToDrafts(db: db, authority: kept)
                    return admission == nil ? .rollback : .commit
                }
            } catch {
                admission = nil
                returnError = error
            }
        }
        if admission == nil && !allowCancelWithoutReturn {
            throw KeptDraftNotReturned(status: cancel.status, underlying: returnError)
        }
        return CancelReturningKeptDraft(cancel: cancel, admission: admission, returnError: returnError)
    }

    /// The kept row through the normal draft save, inside the caller's write.
    /// `nil` when the row is gone or changed, or the save was not applied.
    static func returnKeptDraftToDrafts(
        db: Database, authority: PendingSendService.RetainedDraftAuthority
    ) throws -> DraftsAdmission? {
        guard var draft = try Draft.fetchOne(db, key: authority.draftId),
              authority.matches(draft) else { return nil }
        draft.updatedAt = max(draft.updatedAt, Date().timeIntervalSince1970)
        guard try DraftStore.admitSave(
            draft, newEpoch: authority.instanceEpoch,
            expectedPredecessor: authority.instanceEpoch, db: db) == .applied else { return nil }
        return try admitDraftToDrafts(db: db, draftId: authority.draftId, accountId: authority.accountId)
    }

    #if DEBUG
    /// Test seam: returns whether atomicClaim admitted the row (non-nil).
    func atomicClaimForTesting(_ msg: OutboxMessage) async -> Bool {
        await atomicClaim(msg) != nil
    }

    /// Exercises the exact post-claim send owner, including its runtime-provider
    /// guard, without an app-launch or scheduler timing harness.
    func sendClaimedOutboxMessageForTesting(
        _ message: OutboxMessage,
        messageId: String
    ) async {
        await sendSingleOutboxMessage(message, messageId: messageId, reconnects: NetworkMonitor.reconnects)
    }

    /// Exercises the rollback ownership fence independently of provider state.
    func requeueClaimedOutboxMessageForTesting(_ outboxId: String) async -> Bool {
        await requeueClaimedOutboxMessage(outboxId)
    }
    #endif
}
