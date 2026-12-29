/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization

/// Persistent draft storage for compose sessions.
/// Saves/loads/deletes drafts and their associated chat turns.
actor DraftStore {
    static let shared = DraftStore()

    enum SaveResult: Sendable, Equatable {
        case applied
        case notApplied
    }

    /// ⚑ THERE IS NO "the provider threw" DISPOSITION, DELIBERATELY. A thrown
    /// provider call does not RETURN from `pushDraftToServer` at all — it is
    /// rethrown, so the caller's queue requeues the durable producer. See
    /// `restorePushableAfterProviderThrow`. The removed `.terminalUnconfirmed`
    /// case existed only to report a never-drop violation to a caller that then
    /// retired the op on it.
    ///
    /// ⚑ AND THERE IS NO "another push owns this draft" DISPOSITION, for the same
    /// reason: `PushClaimError.alreadyInFlight` is thrown, never returned. Every
    /// value of this enum that reaches `AccountManagerQueue`'s `.saveDraft` arm
    /// RETIRES the user's Save intention, so only an outcome that is one of
    /// never-drop's four exits may be expressed here. "A concurrent attempt is on
    /// the wire and I do not know how it ended" is an UNKNOWN, which clause 2 makes
    /// retryable.
    enum PushDisposition: Sendable, Equatable {
        /// The server has the copy and the row its address; a row edited meanwhile stays `"dirty"`.
        case completed
        /// The row is gone, moved, or no longer this attempt's. This producer is stale.
        case notApplied
    }

    /// Raised when a second push for the SAME draft is attempted while one is
    /// already live in this process — see `pushesInFlight`.
    ///
    /// Deliberately a plain `Error`: it must land in `executeSingleOp`'s GENERIC
    /// transient arm (tail movement for the op and its related chain +
    /// `retryCount += 1` + the account marked failed for this drain), which is
    /// the arm that preserves the durable producer. It must NOT be
    /// `ProviderError.actionIdentityResolutionFailed` (the drain's terminal-drop
    /// signal) and must NOT conform to `ProviderEvidenceUnavailable` (whose skip
    /// contract is about a provider that could not obtain a proof). Its
    /// `description` deliberately contains none of the substrings
    /// `AccountManager.isMessageNotFoundError` matches on
    /// (`no such message` / `UID not found` / `Message not found` / `NONEXISTENT`),
    /// so it cannot be misclassified as a provider-authoritative "already gone".
    enum PushClaimError: Error, CustomStringConvertible {
        case alreadyInFlight(draftId: String)

        var description: String {
            switch self {
            case .alreadyInFlight(let draftId):
                return "a draft push for \(draftId) is already live in this process"
            }
        }
    }

    enum DraftEpochAdmissionError: Error, LocalizedError {
        case staleOrReserved

        var errorDescription: String? {
            "This draft was changed by another compose session and can't be saved from here."
        }
    }

    // MARK: - Save

    /// PORT — v2final observed-predecessor generation CAS (3f2cc4c34).
    ///
    /// `forSend`: the draft goes to the Outbox next, so it may move to an account without a Drafts folder. Every
    /// other save there throws `AccountManager.NoDraftsFolder` and, rolled back, changes nothing.
    ///
    /// `goneSince`: a compose taken away then saves what came in only now, a file or an AI edit. It writes nothing once
    /// the email was opened again or its draft is gone. A draft's words change only in a compose that opened it, so
    /// newer words, a Send and a Discard stay, and a compose that found no draft isn't refused its own save by this one.
    @discardableResult
    static func admitSave(
        _ draft: Draft,
        newEpoch: String,
        expectedPredecessor: String?,
        forSend: Bool = false,
        goneSince: UInt64? = nil,
        db: Database
    ) throws -> SaveResult {
        let observed = try Draft.fetchOne(db, key: draft.id)
        // Asked inside the write: a compose marks itself as open before it reads the row.
        if let goneSince, DraftSessionRegistry.shared.wasOpened(draft.id, since: goneSince)
            || (observed == nil && expectedPredecessor != nil) { return .notApplied }
        guard let observed else {
            guard expectedPredecessor == nil else {
                throw DraftEpochAdmissionError.staleOrReserved
            }
            var inserted = draft
            inserted.instanceEpoch = newEpoch
            return try applySave(inserted, db: db)
        }
        if observed.instanceEpoch != newEpoch {
            guard observed.instanceEpoch == expectedPredecessor else {
                throw DraftEpochAdmissionError.staleOrReserved
            }
        }
        var admitted = draft
        admitted.instanceEpoch = newEpoch
        let result = try applySave(admitted, db: db)
        if result == .applied {
            try db.execute(
                sql: "UPDATE draft SET instanceEpoch = ? WHERE id = ?",
                arguments: [newEpoch, draft.id])
            if draft.accountId != observed.accountId {
                try moveBetweenDrafts(from: observed, to: draft.accountId, forSend: forSend, db: db)
            }
        }
        return result
    }

    /// The rest of a save under another account than the row's, a changed From (ios#2134), in the
    /// save's own write: the draft leaves the first account's Drafts, its copy on that server
    /// included, and enters the new account's. `left` is the row as it was before the save.
    ///
    /// The server copy is removed only at an address proved to be this draft's
    /// (`AccountManager.provedServerDraftAddress`); one that can't be proved stays as an ordinary
    /// draft. A new account without a Drafts folder takes the draft only from Send (`admitSave`), with no
    /// entry and no upload.
    private static func moveBetweenDrafts(from left: Draft, to accountId: String, forSend: Bool, db: Database) throws {
        let draftsPath = try AccountManager.draftsFolderPath(db: db, accountId: left.accountId)
        if let draftsPath {
            try removeDraftsEntry(PendingOperation.draftPlaceholderHeaderPK(
                accountId: left.accountId, draftsFolderPath: draftsPath,
                draftId: left.id, instanceEpoch: left.instanceEpoch), db: db)
        }
        if let copyPath = left.serverDraftFolderPath ?? draftsPath,
           let copy = try AccountManager.provedServerDraftAddress(
               for: left, accountId: left.accountId, folderPath: copyPath, db: db) {
            try removeDraftsEntry("\(left.accountId):\(copyPath):\(copy.encodedId)", db: db)
            try AccountManager.admitServerDraftRemoval(
                db: db, address: copy, accountId: left.accountId, folderPath: copyPath,
                draftId: left.id, instanceEpoch: left.instanceEpoch)
        }
        let admission: AccountManager.DraftsAdmission?
        do {
            admission = try AccountManager.admitDraftToDrafts(db: db, draftId: left.id, accountId: accountId)
        } catch is AccountManager.NoDraftsFolder where forSend {
            admission = nil
        }
        db.afterNextTransaction { _ in
            Task {
                if let admission {
                    await AccountManager.shared.finishDraftsAdmission(admission)
                } else {
                    NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
                    await AccountManager.shared.drainPendingQueue()
                }
            }
        }
    }

    /// Remove one entry of the Drafts list with its body, inside the caller's write, and its search
    /// copy once that has committed: search is a database of its own, and a sync clears it only for
    /// entries it removes itself.
    static func removeDraftsEntry(_ headerId: String, db: Database) throws {
        guard try MessageHeader.deleteOne(db, key: headerId) else { return }
        let contentKey = ContentKey(rawValue: headerId)
        _ = try MessageBody.deleteOne(db, key: contentKey)
        db.afterNextTransaction { _ in
            Task { await MessageContentStore.releaseUnowned([contentKey], stores: [.searchIndex]) }
        }
    }

    @discardableResult
    nonisolated func save(
        _ draft: Draft,
        epoch newEpoch: String,
        expectedPredecessor: String?
    ) throws -> SaveResult {
        try AppDatabase.dbPool.write {
            try Self.admitSave(
                draft, newEpoch: newEpoch,
                expectedPredecessor: expectedPredecessor, db: $0)
        }
    }

    @discardableResult
    nonisolated func saveAsync(
        _ draft: Draft,
        epoch newEpoch: String,
        expectedPredecessor: String?,
        forSend: Bool = false,
        goneSince: UInt64? = nil
    ) async throws -> SaveResult {
        try await AppDatabase.dbPool.write {
            try Self.admitSave(
                draft, newEpoch: newEpoch,
                expectedPredecessor: expectedPredecessor, forSend: forSend, goneSince: goneSince, db: $0)
        }
    }

    /// Saves `draft`, the words and files of `before`, over what was saved since. When the server already had
    /// `before`, and the row still records the same copy there, the row is again as that upload left it: nothing
    /// new to send, so an upload queued since ends without a request and cannot overwrite what another device wrote.
    nonisolated func putBackAsync(
        _ draft: Draft,
        before: Draft,
        epoch newEpoch: String,
        expectedPredecessor: String?
    ) async throws -> SaveResult {
        try await AppDatabase.dbPool.write { db in
            let result = try Self.admitSave(
                draft, newEpoch: newEpoch, expectedPredecessor: expectedPredecessor, db: db)
            guard result == .applied, ["pushed", "unconfirmed"].contains(before.serverPushStatus),
                  var row = try Draft.fetchOne(db, key: draft.id),
                  row.accountId == before.accountId, row.hasSameServerAddress(as: before),
                  row.rfc822MessageId == before.rfc822MessageId else { return result }
            row.serverPushStatus = before.serverPushStatus
            row.updatedAt = before.updatedAt
            try row.update(db)
            return result
        }
    }

    /// PORT — merge authored fields only and bump the Stage A/B conflict version.
    ///
    /// SUBTRACT — v2final's F3a BACK-SEED (`applySave`'s
    /// `if merged.serverDraftId == nil, let seeded = draft.serverDraftId { … }` and
    /// its `rfc822MessageId` twin) is deliberately NOT ported. Census over every v3
    /// producer of a `Draft` reaching this function — `ComposeView.saveDraftAndDismiss`
    /// (`draftToSave`), `ComposeView.send` (`ownedDraft`), and
    /// `DynamicIslandChat.autoSaveDraft` (both branches) — shows each one takes
    /// its linkage from a prior read of THIS row or leaves it nil; v3 has no
    /// `ServerDraftOpen.seedServerLinkage` equivalent, and its open path
    /// (`ServerDraftComposeLoader` → `LocallyAuthoredDraftOpenAuthority.matches`)
    /// fails closed unless the durable row ALREADY carries the exact provider-native
    /// address. So the reference's "rfc822-matched row with a nil serverDraftId"
    /// premise is unreachable here, and the only state a back-seed could restore is
    /// the linkage `applyPushCompletion`'s `.unaddressable` arm deliberately CLEARED —
    /// resurrecting a provider address the provider disowned, from a bare id that for
    /// IMAP would arrive without its `serverDraftFolderPath`/`serverDraftUidValidity`
    /// half. Do not add it back without a fresh reachability proof.
    @discardableResult
    static func applySave(_ draft: Draft, db: Database) throws -> SaveResult {
        guard let current = try Draft.fetchOne(db, key: draft.id) else {
            var inserted = draft
            if ["pushed", "unconfirmed"].contains(inserted.serverPushStatus) { inserted.serverPushStatus = "dirty" }
            try inserted.insert(db)
            return .applied
        }
        // PORT — OUT-OF-ORDER-SAVE GUARD. `save`/`saveAsync` are nonisolated, so two
        // in-flight saves are not serialized against each other: an OLDER snapshot can
        // commit AFTER a NEWER one. Writing it unconditionally would clobber the newer
        // authored content and move `updatedAt` BACKWARD (a local lost update). If the
        // incoming snapshot is older than the row already on disk, the newer edit
        // already won — SKIP the write entirely, leaving the row (including its
        // `serverPushStatus` and its provider linkage) untouched.
        // `updatedAt` is a full-precision Double of epoch seconds: an equal-`updatedAt`
        // save is a negligible no-op, and a clock-backward snapshot is a rare accepted
        // edge.
        guard draft.updatedAt >= current.updatedAt else {
            if DebugModeManager.isLoggingEnabled() {
                print("[DraftStore] applySave: skipping stale snapshot for \(draft.id) — incoming updatedAt=\(draft.updatedAt) < current=\(current.updatedAt)")
            }
            return .notApplied
        }
        var merged = current
        merged.toJSON = draft.toJSON
        merged.ccJSON = draft.ccJSON
        merged.bccJSON = draft.bccJSON
        merged.subject = draft.subject
        merged.body = draft.body
        merged.editHistoryJSON = draft.editHistoryJSON
        merged.updatedAt = draft.updatedAt
        merged.attachmentsDirName = draft.attachmentsDirName
        // The user's latest compose entry decides reply vs reply-all (#915); a
        // reply and a reply-all to one message share one `reply:` key.
        merged.isReplyAll = draft.isReplyAll
        merged.pushAttemptVersion = current.pushAttemptVersion + 1
        // `"unconfirmed"`: the words are on the server, which named no address for them
        // (`applyPushCompletion`). `pushDraftToServer` refuses it like `"pushed"`, so a save
        // must turn it into `"dirty"` or its words would never go up.
        if current.serverPushStatus == "pushed" || current.serverPushStatus == "pushing"
            || current.serverPushStatus == "unconfirmed" {
            merged.serverPushStatus = "dirty"
        }
        // The draft follows the From it is saved with (ios#2134). Its address on the first account's
        // server names nothing on the new one, and on IMAP could name another draft there.
        if draft.accountId != current.accountId {
            merged.accountId = draft.accountId
            merged.serverDraftId = nil
            merged.serverDraftMessageId = nil
            merged.serverDraftUidValidity = nil
            merged.serverDraftFolderPath = nil
            merged.rfc822MessageId = nil
            merged.serverCopyNamesParent = false
            merged.serverPushStatus = "dirty"
        }
        try merged.update(db)
        return .applied
    }

    /// #217 — insert a row adopted from another mail app's server draft
    /// (`ExternalDraftAdoption.insertAdoptedDraft`, inside its write transaction).
    ///
    /// Not `applySave`: that INSERT arm turns `"pushed"` into `"dirty"`, which would
    /// claim a local edit that does not exist. An adopted row IS the server copy, so
    /// it keeps `"pushed"` and its exact address; the user's first edit goes through
    /// `admitSave`/`applySave` like any other. A brand-new key, so like `admitSave`'s
    /// insert arm there is no predecessor generation to check.
    static func applyAdoption(_ draft: Draft, db: Database) throws {
        try draft.insert(db)
    }

    // MARK: - Load

    /// Load a draft by its key.
    /// Nonisolated: body doesn't touch actor-local state — lets sync call
    /// sites (e.g. PendingSendService.undo) avoid an actor hop.
    nonisolated func load(id: String) throws -> Draft? {
        try AppDatabase.dbPool.read { db in
            try Draft.fetchOne(db, key: id)
        }
    }

    // MARK: - Delete

    /// Delete a draft and its associated chat turns.
    /// Nonisolated: same rationale as `save` and `load`.
    /// PORT — generation-owned delete. A stale compose instance cannot erase a
    /// successor that has taken the same logical draft key.
    @discardableResult
    nonisolated func deleteAsync(
        id: String,
        expectedInstanceEpoch: String
    ) async throws -> Bool {
        let deleted = try await AppDatabase.dbPool.write { db -> Bool in
            guard let current = try Draft.fetchOne(db, key: id),
                  current.instanceEpoch == expectedInstanceEpoch else {
                return false
            }
            try Self.applyDelete(
                id: id, expectedInstanceEpoch: expectedInstanceEpoch, db: db)
            return true
        }
        if deleted {
            DraftAttachmentStorage.deleteAttachments(dirName: id)
            BackgroundSyncLogger.logDebug("[DraftStore] Deleted owned draft + turns (async) for id=\(id)")
            // The Drafts list on screen drops its entry.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        }
        return deleted
    }

    /// The delete transaction body, shared by the sync + async overloads.
    /// `unchangedSince`: also refuses a row that changed since this copy of it was read.
    static func applyDelete(
        id: String,
        expectedInstanceEpoch: String,
        unchangedSince decided: Draft? = nil,
        db: Database
    ) throws {
        guard let current = try Draft.fetchOne(db, key: id),
              current.instanceEpoch == expectedInstanceEpoch,
              decided.map({ current.isSameVersion(as: $0) }) ?? true else {
            throw DraftEpochAdmissionError.staleOrReserved
        }
        // Delete the draft record
        _ = try Draft.deleteOne(db, key: id)
        // And its entry in the Drafts list, which an upload replaces with the server copy's. A draft
        // sent or discarded before its upload has only this one, and no sync is sure to remove it:
        // a partial IMAP listing judges no entry without a UID (ADR-IOS-126).
        if let folderPath = try AccountManager.draftsFolderPath(db: db, accountId: current.accountId) {
            try removeDraftsEntry(PendingOperation.draftPlaceholderHeaderPK(
                accountId: current.accountId, draftsFolderPath: folderPath,
                draftId: current.id, instanceEpoch: current.instanceEpoch), db: db)
        }
        let sessionIds = ["compose:\(id)", "demo:compose:\(id)"]
        _ = try ChatTurn.filter(sessionIds.contains(Column("sessionId"))).deleteAll(db)
    }

    // MARK: - Query

    /// Check if a draft exists for a given key.
    func exists(id: String) throws -> Bool {
        try AppDatabase.dbPool.read { db in
            try Draft.fetchOne(db, key: id) != nil
        }
    }

    /// Load all drafts ordered by updatedAt DESC.
    func loadAll() throws -> [Draft] {
        try AppDatabase.dbPool.read { db in
            try Draft.order(Column("updatedAt").desc).fetchAll(db)
        }
    }

    // MARK: - Server Push

    /// 🚨 THE POSITIVE WITNESS THAT SEPARATES ORPHANED `"pushing"` RESIDUE FROM A
    /// LIVE ATTEMPT. It is the entire reason `pushDraftToServer`'s entry may
    /// re-admit a `"pushing"` row instead of retiring the user's Save intention on
    /// it, and the entire reason doing so is not the mirror-image defect.
    ///
    /// `performStageA` durably commits `serverPushStatus = "pushing"` BEFORE the
    /// provider call, and the DURABLE STATE ALONE CANNOT TELL ITS TWO PRODUCERS
    /// APART:
    ///  - residue from an attempt no live code will ever finish — a crash in the
    ///    network window, a `restorePushableAfterProviderThrow` write that itself
    ///    threw, an `applyPushCompletion` write that itself threw. Re-pushing it is
    ///    REQUIRED: an interrupted attempt is an UNKNOWN, and never-drop clause 2
    ///    makes an unknown retryable, never provider-authoritative.
    ///  - a row whose APPEND is on the wire RIGHT NOW. Re-pushing THAT duplicates a
    ///    draft under a live race, which is strictly worse than the bug — it is the
    ///    `IOS-OUTBOX-006` shape (`MIS-005`, the mirror image).
    ///
    /// This set is what makes the two distinguishable. `pushDraftToServer` is the
    /// only production writer of `"pushing"` (through `performStageA`, its only
    /// production caller), it inserts the draft id here BEFORE that write, and it
    /// removes the id in a `defer` that runs only after the provider call has
    /// returned or thrown AND after the completion/restore write. So membership is
    /// exactly "a push for this draft is live in THIS process", and ABSENCE is a
    /// positive proof of orphanhood rather than an inference from a process
    /// boundary.
    ///
    /// **WHY A `Mutex` AND NOT ACTOR STATE.** `DraftStore` is an `actor` and
    /// `pushDraftToServer` `await`s across the provider call, so actor isolation
    /// does NOT exclude a second attempt entering during that suspension — that
    /// reentrancy is precisely the question `KNOWN_ISSUES.md` `IOS-DRAFT-016` left
    /// open, and a claim answers it without needing a reentrancy proof. `Mutex`
    /// (SE-0433) rather than `NSLock` or `nonisolated(unsafe)` is the project
    /// Resilience Rule. Same claim/release shape as `ComposeAgentSendFence`, which
    /// arbitrates the only other pair of asynchronous compose owners that may race.
    ///
    /// ⚠ THE CLAIM IS NOT A LATCH READ BEFORE A SUSPENSION. `AccountManagerOutbox
    /// .reconcileOutbox` records the shipped bug where exactly that was done — a
    /// latch observed, then `await`ed across, then used to authorise a write on the
    /// far side. Here the claim is ACQUIRED and HELD for the whole attempt, and the
    /// decision it authorises is taken while holding it.
    private static let pushesInFlight = Mutex<Set<String>>([])

    /// Atomically claim the in-process push slot for `draftId`. `true` iff no other
    /// push for this draft was live; a successful claim MUST be paired with
    /// `releasePushSlot` in a `defer`.
    private static func claimPushSlot(_ draftId: String) -> Bool {
        pushesInFlight.withLock { $0.insert(draftId).inserted }
    }

    private static func releasePushSlot(_ draftId: String) {
        pushesInFlight.withLock { _ = $0.remove(draftId) }
    }

    /// Test-only observation of the claim set — used to prove the claim is released
    /// on every exit path (success, disposition return, and throw).
    static func isPushInFlightForTesting(_ draftId: String) -> Bool {
        pushesInFlight.withLock { $0.contains(draftId) }
    }

    /// Push a local draft to the server's Drafts folder.
    /// Builds a DraftMessage from the local Draft, calls provider.saveDraft(),
    /// and stores the returned server draft ID.
    struct StageAContext: Sendable {
        let draftId: String
        let accountId: String
        let instanceEpoch: String
        let postAPushAttemptVersion: Int
        let freshRfc: String
        let previousIdentity: DraftDeleteIdentity?
        /// Whether the uploaded copy names a reply parent (`Draft.serverCopyNamesParent`).
        let copyNamesParent: Bool
    }

    private struct HeaderMigration: Sendable {
        let oldHeaderId: String
        let newHeaderId: String
        let newMessageId: String
        /// The UIDVALIDITY the moved entry's new UID belongs to, or nil when it is
        /// not proved (see the IMAP arm of `applyPushCompletion`). Always nil for a
        /// provider with no epoch space.
        let observedUidValidity: Int?
        /// The draft's row when it was saved again during the upload, with words newer than the copy's.
        let savedAgain: Draft?
    }

    /// PORT — reduced v2final `PushCompletion.advanced` plus its independent
    /// migration payload. A successful completion may legitimately have no
    /// header to migrate; a rejected Stage-B CAS is a different outcome.
    private struct PushCompletion: Sendable {
        let applied: Bool
        let migration: HeaderMigration?
    }

    /// PORT — reduced v2final DraftStoreStageAB.performStageA.
    static func performStageA(
        initialDraft: Draft,
        expectedInstanceEpoch: String,
        previousIdentity: DraftDeleteIdentity?,
        freshRfc: String,
        copyNamesParent: Bool,
        db: Database
    ) throws -> StageAContext? {
        guard var current = try Draft.fetchOne(db, key: initialDraft.id),
              current.accountId == initialDraft.accountId,
              current.instanceEpoch == expectedInstanceEpoch,
              current.serverPushStatus == nil || current.serverPushStatus == "dirty",
              current.pushAttemptVersion == initialDraft.pushAttemptVersion else {
            return nil
        }
        let postAVersion = current.pushAttemptVersion + 1
        current.rfc822MessageId = freshRfc
        current.serverPushStatus = "pushing"
        current.pushAttemptVersion = postAVersion
        try current.update(db)
        return StageAContext(
            draftId: current.id,
            accountId: current.accountId,
            instanceEpoch: expectedInstanceEpoch,
            postAPushAttemptVersion: postAVersion,
            freshRfc: freshRfc,
            previousIdentity: previousIdentity,
            copyNamesParent: copyNamesParent)
    }

    /// The threading headers a draft upload writes. A Gmail reply names its parent
    /// as Send will (`ThreadUtils.outgoingThreadHeaders` on the parent
    /// `Draft.resolveReplyToHeader` finds), so a reload can tell TabMail's own copy
    /// from a standalone message another app put in its place (#278), and carries
    /// the parent's `threadId` under Send's conditions (same account, matching
    /// subject), so Gmail files the draft in its conversation (#431). A forward, and
    /// every other provider, writes none, as before.
    static func uploadThreadHeaders(
        for draft: Draft,
        runtimeKind: DraftRuntimeIdentityKind,
        db: Database
    ) throws -> ThreadUtils.OutgoingThreadHeaders {
        guard runtimeKind == .gmail, !draft.isForward else { return .none }
        let parent = try Draft.resolveReplyToHeader(
            draftKey: draft.id, replyToId: draft.replyToId, isForward: false,
            expectedProviderMessageId: draft.replyToProviderMessageId,
            expectedUidValidity: draft.replyToUidValidity, db: db)
        return ThreadUtils.outgoingThreadHeaders(
            replyTo: parent, isForward: false, sendAccountId: draft.accountId,
            sendSubject: draft.subject, providerKind: .gmail)
    }

    static func priorIdentity(
        for draft: Draft,
        runtimeKind: DraftRuntimeIdentityKind
    ) -> DraftDeleteIdentity? {
        guard let serverId = draft.serverDraftId, !serverId.isEmpty else {
            return nil
        }
        switch runtimeKind {
        case .gmail:
            return .gmail(resourceId: serverId)
        case .outlook:
            return .outlook(graphId: serverId)
        case .demo:
            return .demo(localId: serverId)
        case .imap:
            guard let folder = draft.serverDraftFolderPath,
                  let epoch = draft.serverDraftUidValidity,
                  let uid = Int(serverId), uid > 0 else { return nil }
            return .imap(folder: folder, uidValidity: epoch, uid: uid)
        case .unknown:
            return nil
        }
    }

    /// PORT — reduced normal-completion arm of v2final applyPushCompletion.
    /// SUBTRACT: lineage, receipts, recovery, ghost, S3 and redrive.
    private static func applyPushCompletion(
        context: StageAContext,
        outcome: DraftSaveOutcome,
        runtimeKind: DraftRuntimeIdentityKind,
        draftsFolderPath: String,
        db: Database
    ) throws -> PushCompletion {
        let current = try Draft.fetchOne(db, key: context.draftId)
        // The copy just made belongs to a draft only while a row carries the Message-ID this upload made; otherwise its
        // removal is queued, at the exact address the answer named (#1291). An account's removal or a reset takes the
        // account in the same write, and keeps the copy, as a failed read does. The removed copy goes the way a sent
        // or discarded draft's known copy goes, also when From was changed and changed back; for a draft now on another
        // account, the way `moveBetweenDrafts` removes one.
        if case .created(let address) = outcome, current?.rfc822MessageId != context.freshRfc,
           (try? Account.fetchOne(db, key: context.accountId)) != nil {
            let movedAway = current.map { $0.accountId != context.accountId } ?? false
            try removeCopyLeftBehind(
                address, asKnownCopy: !movedAway, context: context, draftsFolderPath: draftsFolderPath, db: db)
        }
        guard var draft = current,
              draft.accountId == context.accountId,
              draft.instanceEpoch == context.instanceEpoch,
              draft.rfc822MessageId == context.freshRfc else {
            return PushCompletion(applied: false, migration: nil)
        }
        let isUnchanged = draft.pushAttemptVersion == context.postAPushAttemptVersion
            && draft.serverPushStatus == "pushing"
        if !isUnchanged {
            // Saved again meanwhile: the row keeps its newer words, still to be uploaded, and takes the address of the
            // copy just made, so that the next upload replaces it, or the send's end or Discard removes it (#1291).
            guard draft.serverPushStatus == "dirty", case .created = outcome else {
                return PushCompletion(applied: false, migration: nil)
            }
        }
        // Gmail and Outlook replaced the earlier copy in place; an IMAP upload only added one. The new copy is stored,
        // so the old one goes now, by its own recorded number (#2317). Never when the answer shows that the mailbox was
        // renumbered since, or names that same number; the removal itself asks the server again before it deletes.
        if case .imap(let folder, let uidValidity, let uid) = context.previousIdentity, folder == draftsFolderPath {
            let isAnotherCopy = switch outcome {
            case .created(.imap(_, let newValidity, let newUid)): newValidity == uidValidity && newUid != uid
            case .created: false
            case .unaddressable: true
            }
            if isAnotherCopy {
                try AccountManager.admitServerDraftRemoval(
                    db: db, address: (String(uid), .providerResource, uidValidity), accountId: context.accountId,
                    folderPath: folder, draftId: context.draftId, instanceEpoch: context.instanceEpoch)
            }
        }
        // The Gmail copy this attempt replaced, whose message id keys its Drafts
        // entry; read before the arms below overwrite it.
        let previousGmailMessageId = draft.serverDraftMessageId

        switch outcome {
        case .unaddressable:
            // The words are on the server, at an address it did not name. Not nil, which reads as
            // never uploaded: the app-release boundary would upload the draft again at every app
            // update, one more copy each time (#889). The next save makes it `"dirty"`.
            draft.serverDraftId = nil
            draft.serverDraftMessageId = nil
            draft.serverDraftUidValidity = nil
            draft.serverDraftFolderPath = nil
            draft.serverPushStatus = "unconfirmed"
            try draft.update(db)
            return PushCompletion(applied: true, migration: nil)

        case .created(let address):
            let realMessageId: String?
            var addressEpoch: Int?
            switch (runtimeKind, address) {
            case (.gmail, .gmail(let resourceId, let containedMessageId)):
                draft.serverDraftId = resourceId
                draft.serverDraftUidValidity = nil
                draft.serverDraftFolderPath = nil
                // SUBTRACT — the contained MESSAGE id is display bookkeeping,
                // not Draft mutation authority. If Gmail did not return it for
                // this exact attempt, let sync create the provider header.
                realMessageId = containedMessageId
                // Kept so the next save finds the entry under this id.
                draft.serverDraftMessageId = containedMessageId
            case (.outlook, .outlook(let graphId)):
                draft.serverDraftId = graphId
                draft.serverDraftMessageId = nil
                draft.serverDraftUidValidity = nil
                draft.serverDraftFolderPath = nil
                realMessageId = graphId
            case (.imap, .imap(let folder, let uidValidity, let uid)):
                guard folder == draftsFolderPath else {
                    throw ProviderError.actionIdentityResolutionFailed(
                        "IMAP draft address returned for a different mailbox")
                }
                draft.serverDraftId = String(uid)
                draft.serverDraftMessageId = nil
                draft.serverDraftUidValidity = uidValidity
                draft.serverDraftFolderPath = folder
                realMessageId = String(uid)
                // The epoch the server assigned the new UID under, recorded on the
                // moved entry only when the Drafts folder's stored epoch agrees, as
                // a finished move records its destination
                // (`MessageHeaderRekey.finishMove`). An epoch the folder has not
                // reached yet is left unrecorded: an action on an entry whose epoch
                // differs from the folder's is refused for good, while an
                // unrecorded one waits for the next Drafts sync.
                let draftsFolderId = MessageIdentity.folderId(
                    accountId: context.accountId, folderPath: draftsFolderPath)
                let folderEpoch = try Folder.fetchOne(db, key: draftsFolderId)?.lastKnownUidValidity
                if let returned = SyncEngine.knownUidValidity(uidValidity),
                   folderEpoch == returned {
                    addressEpoch = returned
                }
            case (.demo, .demo(let localId)):
                draft.serverDraftId = localId
                draft.serverDraftMessageId = nil
                draft.serverDraftUidValidity = nil
                draft.serverDraftFolderPath = nil
                realMessageId = localId
            default:
                throw ProviderError.actionIdentityResolutionFailed(
                    "draft provider returned an address from the wrong namespace")
            }
            if isUnchanged { draft.serverPushStatus = "pushed" }
            draft.serverCopyNamesParent = context.copyNamesParent
            try draft.update(db)

            guard let realMessageId else {
                return PushCompletion(applied: true, migration: nil)
            }
            // Migrate the entry the save admitted: the placeholder at this
            // generation, or, when the draft was already uploaded, the server
            // copy's own entry under the address this attempt replaced
            // (`AccountManager.admitDraftToDrafts`). That address is used only
            // when the check draft deletion uses proves it names this folder's
            // copy, so an entry that may now be another message is never moved.
            let placeholderHeaderId = PendingOperation.draftPlaceholderHeaderPK(
                accountId: context.accountId,
                draftsFolderPath: draftsFolderPath,
                draftId: context.draftId,
                instanceEpoch: context.instanceEpoch)
            var oldHeaderId = placeholderHeaderId
            // A Gmail entry is keyed by its copy's message id, not by the draft
            // resource id `previousIdentity` names.
            let previousEntryIdentity: DraftDeleteIdentity?
            if runtimeKind == .gmail {
                previousEntryIdentity = previousGmailMessageId.map { .gmailContainedMessage(messageId: $0) }
            } else {
                previousEntryIdentity = context.previousIdentity
            }
            if try MessageHeader.fetchOne(db, key: placeholderHeaderId) == nil,
               let previous = previousEntryIdentity,
               let address = try? AccountManager.validatedDraftAddress(
                   previous, accountId: context.accountId, folderPath: draftsFolderPath, db: db) {
                oldHeaderId = "\(context.accountId):\(draftsFolderPath):\(address.encodedId)"
            }
            guard oldHeaderId != "\(context.accountId):\(draftsFolderPath):\(realMessageId)" else {
                return PushCompletion(applied: true, migration: nil)
            }
            return PushCompletion(
                applied: true,
                migration: HeaderMigration(
                    oldHeaderId: oldHeaderId,
                    newHeaderId: "\(context.accountId):\(draftsFolderPath):\(realMessageId)",
                    newMessageId: realMessageId,
                    observedUidValidity: addressEpoch,
                    savedAgain: isUnchanged ? nil : draft))
        }
    }

    /// Queue the removal of the copy an upload made for a draft that has moved to another account or, `asKnownCopy`,
    /// is gone: then Gmail deletes the draft itself, as after a send and Discard, not the message in it.
    private static func removeCopyLeftBehind(
        _ created: DraftCreatedAddress, asKnownCopy: Bool, context: StageAContext, draftsFolderPath: String,
        db: Database
    ) throws {
        let identity: DraftDeleteIdentity = switch created {
        case .imap(let folder, let uidValidity, let uid): .imap(folder: folder, uidValidity: uidValidity, uid: uid)
        case .gmail(let resourceId, _) where asKnownCopy: .gmail(resourceId: resourceId)
        case .gmail(let resourceId, let messageId):
            messageId.map { .gmailContainedMessage(messageId: $0) } ?? .gmail(resourceId: resourceId)
        case .outlook(let graphId): .outlook(graphId: graphId)
        case .demo(let localId): .demo(localId: localId)
        }
        guard let address = try? AccountManager.validatedDraftAddress(
            identity, accountId: context.accountId, folderPath: draftsFolderPath, db: db) else { return }
        try AccountManager.admitServerDraftRemoval(
            db: db, address: address, accountId: context.accountId, folderPath: draftsFolderPath,
            draftId: context.draftId, instanceEpoch: context.instanceEpoch)
        db.afterNextTransaction { _ in Task { await AccountManager.shared.drainPendingQueue() } }
    }

    /// 🚨 A THROWN PROVIDER SAVE IS AN **UNKNOWN**, AND UNKNOWN IS RETRYABLE.
    ///
    /// This used to stamp `serverPushStatus = "unconfirmed"` (today only a landed upload without
    /// an address ends there, `applyPushCompletion`) and let
    /// `pushDraftToServer` RETURN `.terminalUnconfirmed` — a normal return — so
    /// `AccountManager.executeSingleOp`'s SUCCESS path ran
    /// `PendingOperation.deleteOne` and the user's Save intention was retired
    /// after ONE attempt, on an ordinary mobile network drop. Nothing but an app
    /// update re-enqueues on `serverPushStatus` (`IOS-DRAFT-011`), so only a
    /// later authored edit could create a fresh producer. That is outside the four
    /// exits: a thrown call is none of (1) provider success, (2) a provider-
    /// AUTHORITATIVE stale/no-op verdict, (3) inverse annihilation, (4) a proven
    /// id reset — `CLAUDE.md` clause 2 names a thrown read as retryable, never
    /// authoritative. Shipped `07a4bb703` awaited the throwing call directly, so
    /// the error reached the queue's retry arm and the durable op survived; the
    /// candidate was a REGRESSION FROM SHIPPED and this restores it.
    ///
    /// `IOS-DRAFT-011`'s "K is bounded by explicit user gestures / no sweeper
    /// re-enqueues" accounting argues for the retired behaviour — but it was
    /// written about `.unaddressable`, a provider-AUTHORITATIVE "I cannot give you
    /// an address" (exit 2). A network throw is an absence of evidence. Never-drop
    /// clause 2 and Outbox Reliability Rule 4 ("Duplicate email >> lost email")
    /// both put it on the retry side.
    ///
    /// ⚠️ THE FIX IS **BOTH HALVES**, and neither alone. The row is restored to
    /// `"dirty"` AND the caller rethrows. Keeping the op queued while leaving the
    /// row `"unconfirmed"` would make every retry fall out of that entry guard with
    /// `.notApplied` forever: a permanent lane wedge, which is in the
    /// NON-recoverable set. Restoring the row without rethrowing would retire the
    /// op exactly as before.
    ///
    /// 🚨 CORRECTED 2026-08-06. This paragraph used to call `"dirty"` *"the only
    /// non-nil value `pushDraftToServer`'s entry guard admits"*. That is no longer
    /// true and the sentence was load-bearing here: the entry now ALSO admits a
    /// `"pushing"` row when this process holds no live claim on the draft
    /// (`pushesInFlight` / `reAdmitOrphanedPushingDraft`), because a row this
    /// function FAILED to restore — its `try draft.update(db)` threw — is orphaned
    /// residue, not a stale result. The restore below stays exactly as it is: it is
    /// the cheap, exact-ownership path, and the re-admission is the backstop for
    /// when it does not run.
    ///
    /// SUBTRACT — still no `v2final` recovery/ghost/redrive machinery, and none is
    /// needed: restoring shipped behaviour requires no sweeper, no reconciler and
    /// no RFC redrive. The exact-ownership guard below is UNCHANGED, so a losing
    /// racer — an authored edit or a generation replacement that won the Stage A/B
    /// CAS while the provider call was in flight — still no-ops here and its newer
    /// state is never clobbered. Authored fields and the prior provider-native
    /// linkage stay untouched.
    ///
    /// ⚠️ ACCEPTED RESIDUAL, registered as `IOS-DRAFT-015`: an attempt that
    /// actually committed on the server before its response was lost leaves one
    /// stray server draft, because the retry still carries the pre-attempt
    /// `previousIdentity`. Strays are ordinary Drafts-folder messages, synced with
    /// real UIDs and deletable by the ordinary path — the exact accounting
    /// `IOS-DRAFT-011` already accepts for the same reason.
    @discardableResult
    private static func restorePushableAfterProviderThrow(
        context: StageAContext,
        db: Database
    ) throws -> Bool {
        guard var draft = try Draft.fetchOne(db, key: context.draftId),
              draft.accountId == context.accountId,
              draft.instanceEpoch == context.instanceEpoch,
              draft.pushAttemptVersion == context.postAPushAttemptVersion,
              draft.serverPushStatus == "pushing",
              draft.rfc822MessageId == context.freshRfc else {
            return false
        }
        draft.serverPushStatus = "dirty"
        try draft.update(db)
        return true
    }

    /// Returns whether the entry moved to the server's id, and the move a view
    /// or chat holding the entry follows. The entry is the placeholder, or the
    /// uploaded copy this save replaced; either way the provider's answer to
    /// this save names the new address, so the move is posted for both (unlike
    /// the sync's dedup, which matches by Message-ID and follows a placeholder
    /// only). It carries no provider authority, as the sync's placeholder
    /// replacement does not. On a collision the server's copy already lives at
    /// the new id, so they follow it there; their saved chats move in this
    /// write either way.
    private static func migrateExactPlaceholder(
        _ migration: HeaderMigration,
        freshRfc: String,
        db: Database
    ) throws -> (rekeyed: Bool, move: HeaderRekeyRecord?) {
        guard let placeholder = try MessageHeader.fetchOne(db, key: migration.oldHeaderId) else {
            return (false, nil)
        }
        var migrated = placeholder
        migrated.id = migration.newHeaderId
        migrated.messageId = migration.newMessageId
        migrated.rfc822MessageId = freshRfc
        // The new address's epoch replaces the old entry's: a placeholder has
        // none, and a replaced server copy's belonged to its old UID.
        migrated.observedUidValidity = migration.observedUidValidity
        // 🚨 R16-2 — SAME CENSUS, SAME CARRIER. This is a header PRIMARY-KEY change,
        // so it is a member of the class enumerated by *"every code path that changes
        // a header's primary key"*, and it had the same gap
        // `BackfillBodyQueue.rekeyRemappedHeader` did: it carried the BODY and let
        // `placeholder.delete(db)` cascade `messageUserLabel` and `messageReference`
        // away. `messageReference` is the one that bites here — a REPLY draft carries
        // `In-Reply-To`, so its threading edge to the message being replied to was
        // destroyed exactly when the placeholder was promoted to the server's real
        // identity. `MessageHeaderRekey.apply` carries the labels, rebuilds the
        // references from the migrated header's own content, and its collision
        // return (`false`, after both deletes) is byte-for-byte the disposition this
        // function's own early return had — which is why the caller's `rekeyed`
        // false-branch (`MessageContentStore.releaseUnowned`) still applies unchanged.
        let rekeyed = try MessageHeaderRekey.apply(from: placeholder, to: migrated, db: db)
        let move = HeaderRekeyRecord(
            oldHeaderId: placeholder.id, newHeaderId: migrated.id,
            newProviderMessageId: migrated.messageId, carriesProviderAuthority: false,
            stableIds: StableIds(from: placeholder, to: migrated))
        try ChatStore.followRekeyedEmails([move], db: db)
        return (rekeyed, move)
    }

    /// PORT — exact pre-A initialDraft/payload + StageAContext shape. Stage A
    /// revalidates generation/version/status before provider I/O; Stage B applies
    /// only to the row that still has this attempt's generation and Message-ID; one saved again meanwhile takes the
    /// copy's address and stays `"dirty"`.
    ///
    /// `accountId` is the account the upload was queued for, whose server `provider` is. A draft that
    /// has moved to another account since (`moveBetweenDrafts`) has its own upload queued there, so
    /// this one ends without a request.
    func pushDraftToServer(
        draftId: String,
        accountId: String,
        expectedInstanceEpoch: String,
        provider: any EmailProvider,
        runtimeKind: DraftRuntimeIdentityKind,
        draftsFolderPath: String
    ) async throws -> PushDisposition {
        // ⚠️ AN UNRESOLVABLE PROVIDER KIND IS NOT AN EXIT (R11-C, 2026-08-06).
        // `.notApplied` is exit 3 — a newer generation won the Stage A/B CAS — and
        // the `.saveDraft` arm that calls this treats EVERY returned disposition as
        // a RETIREMENT of the user's Save intention. `runtimeKind == .unknown` is an
        // ABSENCE OF EVIDENCE, which never-drop clause 2 names as retryable
        // ("an unresolvable identity"), never a provider-authoritative result. So it
        // THROWS, exactly as the sibling `.deleteDraft` arm in the same switch
        // already does (`case .unknown: throw ProviderError
        // .actionIdentityResolutionFailed(encodedId)`).
        //
        // 🚨 CORRECTED 2026-08-06 (R12-T4). This paragraph used to end *"and the
        // queue's classifier REQUEUES the op instead of dropping it."* **That is
        // false, and it was the load-bearing half of the sentence.**
        // `AccountManagerQueue`'s `.actionIdentityResolutionFailed` arm is the
        // drain's TERMINAL DROP: it logs `"TERMINAL DROP: identity refused…"` and
        // executes `PendingOperation.deleteOne`. `EmailProvider`'s own declaration
        // of the case says so plainly — *"DETERMINISTIC and PRE-WIRE… The drain
        // TERMINALIZES it instead."* So this throw changes the PATH, not the
        // outcome: the op is still retired. The disposition is the one
        // `KNOWN_ISSUES.md` `IOS-QUEUE-003` item 4 adjudicates and accepts.
        //
        // ⚠️ AND DO NOT "FIX" IT BY SWAPPING THE THROW TYPE. The obvious
        // alternative, `ProviderEvidenceUnavailable`, lands in the tail-movement
        // + `retryCount += 1` + deferred-chain arm — and because
        // `draftRuntimeIdentityKind(for:)` is DETERMINISTIC PER PROVIDER CLASS,
        // every retry reproduces `.unknown` identically and forever. That is a
        // permanent wedge for this draft's chain, which the wedge corollary puts
        // in the same non-recoverable set as a dropped intention. Swapping the type trades a
        // drop for a wedge: the mirror image of this bug, which is exactly how
        // this comment came to be wrong in the first place.
        //
        // WHAT IS ACTUALLY LOST IF THIS FIRES: the op row only. The local `Draft`
        // row is untouched, so the user's authored content survives and remains
        // visible in Drafts — it simply never reaches the server until the next
        // edit re-queues a Save. That bound is why the accepted terminal drop is
        // tolerable here and why no disposition change is being made under it.
        //
        // Unreachable in production today — `AccountManager
        // .draftRuntimeIdentityKind(for:)` switches over the four concrete
        // production `EmailProvider` conformers (`GmailProvider`,
        // `ExchangeProvider`, `IMAPProvider`, `DemoProvider`) and its
        // `default: .unknown` can only be reached by a TEST conformer injected via
        // `registerProviderForTesting`. It is fixed by classification anyway,
        // because "no caller produces the value" is a property of today's callers
        // rather than an invariant, and `.unknown` cannot be removed from the enum:
        // it is the fail-closed sentinel `MailNavigationView`'s
        // `runtimeKind != .unknown` guard and the `.deleteDraft` switch both rely
        // on, and a protocol can always gain another conformer.
        guard runtimeKind != .unknown else {
            throw ProviderError.actionIdentityResolutionFailed(draftId)
        }

        // 🚨 CLAIM THE IN-PROCESS PUSH SLOT BEFORE READING THE ROW, AND HOLD IT
        // ACROSS THE PROVIDER CALL. The claim (see `pushesInFlight`) is what makes
        // a `"pushing"` row observed below PROVABLY orphaned rather than possibly
        // live, so it must be taken BEFORE the read whose verdict depends on it and
        // BEFORE Stage A's durable `"pushing"` write, and released only on the far
        // side of the provider call.
        //
        // ⚠ A REFUSED CLAIM IS AN UNKNOWN, NOT AN EXIT, so it THROWS rather than
        // returning a disposition — every disposition the `.saveDraft` arm receives
        // retires the durable Save producer. `PushClaimError` is a plain error, so
        // it lands in `executeSingleOp`'s GENERIC transient arm: the op is written
        // back `queued` with `retryCount += 1`, and the account is skipped for the
        // REMAINDER OF THIS DRAIN PASS only — `DrainContext.failedAccounts` is a
        // per-drain `var` whose own comment reads "prevents hammering within a
        // single drain". The next drain re-claims and re-attempts. Bounded and
        // recoverable: the fail-closed side of THE MANTRA.
        //
        // ⚠ AND IT IS REACHABLE IN PRODUCTION, not defensive. `executeSingleOp`
        // wraps `executeOperation` in `withTimeout`, whose own doc comment says the
        // operation task is "abandoned"; cancellation is cooperative, so a slow
        // APPEND can still be live when a later drain re-claims the same durable op
        // and calls this function again for the same draft. Without the claim that
        // second call would re-push a draft whose APPEND is on the wire.
        guard Self.claimPushSlot(draftId) else {
            throw PushClaimError.alreadyInFlight(draftId: draftId)
        }
        defer { Self.releasePushSlot(draftId) }

        guard let loadedDraft = try load(id: draftId),
              loadedDraft.instanceEpoch == expectedInstanceEpoch else {
            // Exit 3: the row is gone, or a newer generation replaced it.
            return .notApplied
        }

        // 🚨 `"pushing"` HERE IS ORPHANED RESIDUE, AND RESIDUE IS RETRYABLE.
        // We hold this process's only claim on `draftId`, and every production
        // writer of `"pushing"` holds the claim for the whole of its attempt — so a
        // `"pushing"` row read here belongs to no live attempt. It is the same
        // "nothing is in flight ⇒ orphaned" reasoning `resetOrphanedPushingDrafts`
        // uses at launch, with a POSITIVE live witness instead of the
        // process-boundary proxy, which is why it is safe to run inside a live
        // process where that proxy is not available.
        //
        // ⚠ WHY THIS IS NOT OPTIONAL. Without it the row falls out of the guard
        // below with `.notApplied` — a NORMAL RETURN — and `executeOperation`'s
        // `.saveDraft` arm falls through to `.allMembers`, so `executeSingleOp`
        // DELETES the durable Save producer. The guard tests a LOCAL ROW STATE
        // meaning "an attempt was interrupted", which is an unknown; never-drop
        // clause 2 names a failed durable write as retryable, never authoritative.
        // The launch sweep does not save it either: the producer is already gone by
        // the time the process restarts.
        //
        // ⚠ ACCEPTED COST, and it is the standing ranking rather than a new trade:
        // if the orphaned attempt had actually committed on the server, the retry
        // still carries the pre-attempt `previousIdentity`, so it leaves one stray
        // Drafts-folder message — exactly `IOS-DRAFT-015`/`IOS-DRAFT-011`'s
        // accounting, deletable by the ordinary path. "A duplicate draft is
        // recoverable, a dropped Save producer is not" (`resetOrphanedPushingDrafts`
        // adjudicates the identical trade; Outbox Reliability Rule 4).
        //
        // `let` (assigned in both arms), never a `var`: it is captured by the Stage A
        // write closure below, and a mutable capture in concurrently-executing code
        // does not compile under Swift 6 strict concurrency.
        let initialDraft: Draft
        if loadedDraft.serverPushStatus == "pushing" {
            let expectedVersion = loadedDraft.pushAttemptVersion
            guard let reAdmitted = try await AppDatabase.dbPool.write({ db in
                try Self.reAdmitOrphanedPushingDraft(
                    draftId: draftId,
                    expectedInstanceEpoch: expectedInstanceEpoch,
                    expectedPushAttemptVersion: expectedVersion,
                    db: db)
            }) else {
                // The row was deleted between the read and the write. Exit 3.
                return .notApplied
            }
            initialDraft = reAdmitted
        } else {
            initialDraft = loadedDraft
        }

        // The remaining cases ARE exit 3: `"pushed"` (this producer's work is
        // already done), a status a newer authored edit has since moved on from, or
        // a draft that is another account's now.
        guard initialDraft.accountId == accountId,
              initialDraft.serverPushStatus == nil
                || initialDraft.serverPushStatus == "dirty" else {
            return .notApplied
        }

        let domain = initialDraft.accountId.contains("@")
            ? String(initialDraft.accountId.split(separator: "@").last ?? "tabmail.local")
            : "tabmail.local"
        let freshRfc = "draft-\(UUID().uuidString)@\(domain)"

        // Compile repair for T4.D1 (not this item's scope): `loadAttachments` now
        // fails closed instead of silently returning a partial set. Hoisted above
        // the payload and above Stage A's write, so an unreadable attachment
        // directory throws BEFORE anything is persisted or sent — the producer's
        // drain retries rather than pushing a draft that lost the user's files
        // (Outbox Rule 5). Never `try?` here, and never continue with `[]`.
        let attachments = try DraftAttachmentStorage.loadAttachments(
            dirName: initialDraft.attachmentsDirName)

        // Build every provider payload field from the exact pre-A snapshot.
        // The body goes up as the plain text the user typed (#217): reopening a
        // pushed Gmail or Outlook draft reads the server copy back, and only the
        // text itself comes back with every space and line break. An HTML body
        // would not (`plainTextToHTML` joins a line ending in a space to the next).
        let threadHeaders = try await AppDatabase.dbPool.read { db in
            try Self.uploadThreadHeaders(for: initialDraft, runtimeKind: runtimeKind, db: db)
        }
        var payload = DraftMessage(
            to: initialDraft.toArray,
            cc: initialDraft.ccArray,
            bcc: initialDraft.bccArray,
            subject: initialDraft.subject,
            body: initialDraft.body,
            isHTML: false,
            inReplyTo: threadHeaders.inReplyTo,
            references: threadHeaders.references,
            attachments: attachments,
            threadId: threadHeaders.threadId)
        payload.messageId = freshRfc
        let copyNamesParent = MessageIdentity.comparableRfc822Identity(threadHeaders.inReplyTo) != nil

        guard let context = try await AppDatabase.dbPool.write({ db in
            try Self.performStageA(
                initialDraft: initialDraft,
                expectedInstanceEpoch: expectedInstanceEpoch,
                previousIdentity: Self.priorIdentity(
                    for: initialDraft, runtimeKind: runtimeKind),
                freshRfc: freshRfc,
                copyNamesParent: copyNamesParent,
                db: db)
        }) else {
            return .notApplied
        }

        let outcome: DraftSaveOutcome
        do {
            outcome = try await provider.saveDraft(
                payload,
                existingIdentity: context.previousIdentity,
                draftsFolderPath: draftsFolderPath)
        } catch {
            // Re-admit the row FIRST, then RETHROW. Both halves are load-bearing —
            // see `restorePushableAfterProviderThrow`. Rethrowing is what keeps the
            // durable `.saveDraft` producer queued: the error reaches
            // `AccountManager.executeSingleOp`'s classifier, which requeues it
            // exactly as it does for every other provider throw.
            //
            // 🚨 CORRECTED 2026-08-06. This used to end: *"If the restore WRITE
            // itself throws, that error propagates instead and the op still requeues
            // (the generic arm) — the row is then left `"pushing"` until an authored
            // edit remaps it, an accepted cost recoverable by one ordinary
            // gesture."* The first clause is still true; **the accounting was
            // false.** A `"pushing"` row inside a LIVE process was not merely
            // "stuck": the very NEXT drain re-claimed the op, this function's entry
            // guard refused the row, `.notApplied` returned normally, and
            // `executeOperation`'s `.saveDraft` arm DELETED the durable Save
            // producer — before any launch could sweep anything. The recovery the
            // sentence named did not exist. That hole is now closed at the entry
            // (`reAdmitOrphanedPushingDraft`, authorised by the in-process claim),
            // so a failed restore write costs one extra drain round trip and
            // nothing else.
            //
            // The same correction covers the sibling residue producer below: if
            // `applyPushCompletion`'s write throws after a SUCCESSFUL provider call,
            // the row is left `"pushing"` too, and the retry is re-admitted by the
            // same path (with `IOS-DRAFT-015`'s one-stray cost, since
            // `serverDraftId` was never advanced).
            try await AppDatabase.dbPool.write { db in
                _ = try Self.restorePushableAfterProviderThrow(context: context, db: db)
            }
            throw error
        }

        // Completion and the placeholder's migration to the server's id are ONE
        // write. As two writes, a draft could carry `serverDraftId` while its
        // placeholder header still said `draft-…` (between them, or for good when the
        // second write failed), and an action on that row had no address to use.
        // If this write throws, the completion rolls back with the migration and
        // the save is retried (the existing one-stray cost, see above).
        let (completion, rekeyed, move, newerWords) = try await AppDatabase.dbPool.write {
            db -> (PushCompletion, Bool, HeaderRekeyRecord?, AccountManager.DraftsAdmission?) in
            let completion = try Self.applyPushCompletion(
                context: context,
                outcome: outcome,
                runtimeKind: runtimeKind,
                draftsFolderPath: draftsFolderPath,
                db: db)
            guard completion.applied, let migration = completion.migration else {
                return (completion, false, nil, nil)
            }
            let (rekeyed, move) = try Self.migrateExactPlaceholder(
                migration, freshRfc: context.freshRfc, db: db)
            // A sync may have listed the copy before this answer came. That entry stays, with the older words,
            // which a Drafts listing never refreshes, so it gets the newer ones as a save would write them (#1291).
            var newerWords: AccountManager.DraftsAdmission?
            if let draft = migration.savedAgain,
               let entry = try MessageHeader.fetchOne(db, key: migration.newHeaderId) {
                newerWords = try AccountManager.writeDraftsEntry(
                    for: draft, accountId: context.accountId, instanceEpoch: context.instanceEpoch,
                    folderPath: draftsFolderPath, nativeHeader: entry, db: db)
            }
            return (completion, rekeyed, move, newerWords)
        }

        guard completion.applied else { return .notApplied }

        // An open view or chat holding the placeholder follows it now that the
        // write has committed; nothing here waits on the stores outside the
        // main database.
        await MailPointerMoves.publishRekeys(move.map { [$0] } ?? [])
        if let migration = completion.migration {
            if rekeyed {
                try? await SearchIndex.shared.rekeyHeaders([(
                    oldKey: ContentKey(rawValue: migration.oldHeaderId),
                    newKey: ContentKey(rawValue: migration.newHeaderId),
                    newMessageId: migration.newMessageId)])
            } else {
                await MessageContentStore.releaseUnowned(
                    [ContentKey(rawValue: migration.oldHeaderId)],
                    stores: [.searchIndex, .body])
            }
            if let newerWords { await AccountManager.shared.finishDraftsAdmission(newerWords) }
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        }
        return .completed
    }
    /// Update serverPushStatus to "dirty" (needs re-push) for a draft.
    func markDirty(id: String) throws {
        try AppDatabase.dbPool.write { db in
            _ = try Draft.filter(Column("id") == id)
                .updateAll(db, Column("serverPushStatus").set(to: "dirty"))
        }
    }

    /// LAUNCH-ONLY crash recovery for the draft push's in-flight state. Returns the
    /// number of rows re-admitted. Runs inside the caller's transaction — see
    /// `AppDatabase.recoverPreviousSessionResidue(on:)`, which is its only caller.
    /// (MOVED 2026-09-05: the caller used to be
    /// `AccountManager.reconcilePendingOperations`. Same transaction, same
    /// predicate, strictly earlier boundary — see that function's banner.)
    ///
    /// `performStageA` durably commits `"pushing"` BEFORE the provider call, and
    /// `pushDraftToServer`'s entry guard admits `nil`, `"dirty"`, and — only when
    /// this process holds no live claim on the draft — orphaned `"pushing"` residue.
    /// The commonest way a `"pushing"` row outlives its attempt is a CRASH in the
    /// network window — a jetsam, a force-quit, a `0xdead10cc` suspension kill —
    /// where no process is alive to run the in-process arms at all. Left alone, the
    /// next drain's `.notApplied` is a NORMAL return, so `executeOperation`'s
    /// `.saveDraft` arm falls through to `.allMembers` and the durable Save producer
    /// is DELETED by none of never-drop's four exits: the guard tests a local row
    /// state, and an interrupted attempt is an UNKNOWN, which clause 2 makes
    /// retryable. Both sibling queues already sweep their own in-flight state
    /// (`PendingOperation.inFlight`, `OutboxMessage.sending`); this is the third.
    ///
    /// 🚨 CORRECTED 2026-08-06 — TWO SENTENCES IN THIS BANNER WERE FALSE, AND THE
    /// FALSE ONES WERE THE LOAD-BEARING HALF OF ITS SAFETY ARGUMENT.
    ///  1. *"Every in-process failure arm already clears it (`applyPushCompletion` →
    ///     `nil`/`"pushed"`, `restorePushableAfterProviderThrow` → `"dirty"`), so
    ///     the only way a `"pushing"` row outlives its attempt is a CRASH."*
    ///     **False.** Those arms clear it only when their own WRITE succeeds. If
    ///     `restorePushableAfterProviderThrow`'s `try draft.update(db)` throws — or
    ///     `applyPushCompletion`'s, after a successful provider call — the error
    ///     propagates, the op requeues, and the row is left `"pushing"` inside a
    ///     fully LIVE process.
    ///  2. *"Do NOT add a foreground sweep: a foreground return within the same
    ///     process cannot produce `"pushing"` residue … so a foreground sweep could
    ///     only ever hit a LIVE attempt."* **False for the same reason**, and it is
    ///     what made the residue look harmless: the very next drain in that same
    ///     process re-claimed the op, was refused by the entry guard, and DELETED
    ///     the durable Save producer — long before the launch this function runs at.
    /// The remedy is NOT a foreground sweep (the objection to a blind one still
    /// stands, and it is why this one is launch-only): it is
    /// `reAdmitOrphanedPushingDraft` below, which is per-draft and authorised by the
    /// in-process claim `pushesInFlight`, so it can distinguish residue from a live
    /// attempt in a way a blind predicate sweep cannot.
    ///
    /// ⚠ WHY THE LAUNCH ENTRY, STILL. At `AppDatabase.recoverPreviousSessionResidue`
    /// nothing has drained yet IN THIS PROCESS, so no claim can be held and any
    /// `"pushing"` row is orphaned — which is what lets this carry no drain latch.
    /// CORRECTED 2026-09-05: that sentence used to name `reconcilePendingOperations`,
    /// where it was an ARGUMENT that turned out to be false — `RootView` calls that
    /// function only after every account has connected, by which time a connected
    /// account's gestures have already been draining. At the new site the premise is
    /// STRUCTURAL: the pool is not yet published as `AppDatabase.shared`, so nothing
    /// in this process can have claimed anything. That remains the
    /// correct scope for a BLIND, predicate-only, whole-table reset: read the banner
    /// on `AccountManager.reconcileOutbox`, which records a real shipped bug
    /// where a reset landed on a row whose send was already on the wire. This
    /// function is also still load-bearing after the entry re-admission, because it
    /// normalises rows no `.saveDraft` producer will ever visit (a producer already
    /// retired by the pre-fix behaviour, or one annihilated some other way) —
    /// `MailNavigationView`'s server-draft open path filters on
    /// `["pushed", "dirty"]` and would otherwise skip them forever.
    ///
    /// ⚠ THE MIRROR IMAGE, and it is worse than the bug: do NOT instead make
    /// `.notApplied` throw. That would requeue the four genuinely-stale cases forever
    /// (`instanceEpoch` mismatch, `"pushed"`, a lost Stage-A CAS, a lost Stage-B CAS)
    /// — a permanent lane wedge, which is in the non-recoverable set.
    ///
    /// ⚠ RE-PUSH DUPLICATE RISK, stated rather than hidden: if the APPEND landed
    /// server-side before the crash, the retry can create a duplicate server draft.
    /// That is exactly shipped `07a4bb703`'s behaviour, and the same trade the outbox
    /// makes explicitly ("accepts the small double-send risk"). It is the correct
    /// direction — a duplicate draft is recoverable, a dropped Save producer is not.
    static func resetOrphanedPushingDrafts(db: Database) throws -> Int {
        try Draft.filter(Column("serverPushStatus") == "pushing")
            .updateAll(db, Column("serverPushStatus").set(to: "dirty"))
    }

    /// The TARGETED, CLAIM-AUTHORISED sibling of `resetOrphanedPushingDrafts` —
    /// re-admit ONE draft's orphaned `"pushing"` residue inside a live process.
    /// Returns the row as it now stands, or `nil` if it no longer exists.
    ///
    /// Its only caller is `pushDraftToServer`, which calls it while holding that
    /// draft's `pushesInFlight` claim. THAT CLAIM IS THE WHOLE AUTHORISATION: every
    /// production writer of `"pushing"` holds the claim for the entire attempt, so a
    /// `"pushing"` row observed by the claim holder belongs to no live attempt. It is
    /// the launch sweep's "nothing is in flight ⇒ orphaned" reasoning with a POSITIVE
    /// live witness in place of the process-boundary proxy — which is exactly what
    /// makes it safe where a blind foreground sweep is not.
    ///
    /// The CAS is the same exact-ownership shape as
    /// `restorePushableAfterProviderThrow`: a row whose generation or attempt version
    /// has moved on is left untouched and returned as-is, so the caller's own entry
    /// guard adjudicates it (and a newer authored edit's `applySave` remap, which
    /// already turns `"pushing"` into `"dirty"`, still wins).
    static func reAdmitOrphanedPushingDraft(
        draftId: String,
        expectedInstanceEpoch: String,
        expectedPushAttemptVersion: Int,
        db: Database
    ) throws -> Draft? {
        guard var draft = try Draft.fetchOne(db, key: draftId) else { return nil }
        guard draft.serverPushStatus == "pushing",
              draft.instanceEpoch == expectedInstanceEpoch,
              draft.pushAttemptVersion == expectedPushAttemptVersion else {
            return draft
        }
        draft.serverPushStatus = "dirty"
        try draft.update(db)
        return draft
    }

    /// Look up the Drafts folder path for an account.
    func draftsFolderPath(accountId: String) throws -> String {
        try AppDatabase.dbPool.read { db in
            try Folder.filter(Column("accountId") == accountId && Column("role") == FolderRole.drafts.rawValue)
                .fetchOne(db)?.path ?? "Drafts"
        }
    }


    // MARK: - Chat turns without a draft

    /// Deletes the chat turns of compose sessions whose draft is gone (sent, discarded or never
    /// saved). Background maintenance; returns the number of sessions deleted.
    ///
    /// It never deletes a draft, whatever their number (#1685): a draft goes only when it is sent,
    /// discarded or gone from the mail server (`removeGoneFromServer`).
    ///
    /// A new email has chat turns before its first save, so an open compose's session looks
    /// orphaned. It is kept if it was open before the write (it may close meanwhile, its save
    /// waiting behind this write) or is open when its session is examined, inside the write. A
    /// compose that opens after its own session was examined changes the registration
    /// generation, read before the write and again as its last statement, and the whole write is
    /// rolled back; the next pass runs against a registry that holds the new compose. What is
    /// left is an open between that last read and the commit (`IOS-DRAFT-012`), which cannot be
    /// closed without a lock held across a database write.
    nonisolated static func deleteOrphanedComposeSessions(dbPool: PrioritizedDatabase) throws -> Int {
        let openAtStart = DraftSessionRegistry.shared.activeComposeSessionIds()
        let registrationsAtStart = DraftSessionRegistry.shared.registrationGeneration()
        do {
            return try dbPool.write { db in
                let orphanedSessions = try Row.fetchAll(db, sql: """
                    SELECT DISTINCT ct.sessionId
                    FROM chatTurn ct
                    LEFT JOIN draft d ON d.id = SUBSTR(ct.sessionId, 9)
                    WHERE ct.sessionId LIKE 'compose:%' AND d.id IS NULL
                """)
                var deleted = 0
                for row in orphanedSessions {
                    let sid: String = row["sessionId"]
                    if openAtStart.contains(sid)
                        || DraftSessionRegistry.shared.activeComposeSessionIds().contains(sid) { continue }
                    _ = try ChatTurn.filter(Column("sessionId") == sid).deleteAll(db)
                    deleted += 1
                }
                guard DraftSessionRegistry.shared.registrationGeneration() == registrationsAtStart else {
                    throw ComposeRegisteredDuringEviction()
                }
                return deleted
            }
        } catch is ComposeRegisteredDuringEviction {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[DraftStore] Compose session clean-up rolled back: a compose opened while it ran; the next pass tries again")
            }
            return 0
        }
    }
}
