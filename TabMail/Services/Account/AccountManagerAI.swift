/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import UIKit
import UserNotifications

// MARK: - T4.V7: AI-write identity guard
//
// `MessageHeader.id` (`accountId:folderPath:messageId`) is an ADDRESS, not an
// IDENTITY. Every automatic-AI write captures a target, performs slow async work
// (an LLM round trip up to `SyncConfig.llmJobDeadlineSeconds`), then re-reads the
// row at that composite key to write the result back. Between capture and write
// the row at that key can become a DIFFERENT physical message — an IMAP
// UIDVALIDITY turnover reassigns the UID space, and the purge-and-resync reaction
// (`AccountManager.runUidValidityResetReaction`) deletes the old rows and inserts
// new-epoch rows under the same `accountId:folderPath:uid` addresses. Writing
// then binds message X's summary / action tag / reply draft / `notified` stamp
// onto message Y — a wrong-message BIND, which the hard invariant C3 forbids.
//
// `AIWriteTarget` is captured ONCE at job start and every downstream header write
// re-resolves through it, dropping cleanly (no mutation, no success side effect)
// when the captured identity no longer holds. Dropping is safe here in a way it
// is NOT for user gestures: these eleven sites — predicate, comments excluded so
// this sentence cannot satisfy it:
//   `rg -n --pcre2 '^(?!\s*(///|//)).*aiGuardedHeaderWrite\(db, target:'
//    TabMail/ Shared/ TabMailNotificationService/` → **11**
//   (`AccountManagerAI` ×5, `ActiveAIQueue` ×4, `ComposeView` ×2)
// — ten of them write DERIVED AI METADATA, which is
// recomputable — the queue's own GRDB arbiter (`ActiveAIQueue.readJobOutcome`)
// sees the field still empty and re-drives the job. Compose's recompute
// (`ComposeView.recomputedReply`) is a manual control, but what it stores is the
// same derived reply: a dropped write leaves the replacement email's own reply in
// place, and the suggestion is still shown in compose. This leniency does NOT
// generalize to any user-intention path (see `Core Philosophy: Never Drop User
// Intention`). The eleventh, `ComposeView.writeCachedReplyToDB`, stores a user's
// edit of the suggestion, but only into the reopen-time cache; the edit itself
// stays in the open compose, so a refused write costs that convenience only.

/// Outcome of a guarded AI header write. `Sendable` because it is produced inside
/// an async `dbPool.write` and returned across the await boundary.
enum AIWriteOutcome: Sendable, Equatable { case written, dropped }

/// Snapshot of WHICH physical message an AI job captured, taken once at job start
/// from a row the caller already holds. `resolveCurrentHeader` returns the current
/// row for that captured identity ONLY if it is still the same physical message;
/// otherwise `nil` → the caller drops the write.
///
/// PORT of `v2final`'s `AIWriteTarget`, with two deliberate subtractions:
///
///  - **SUBTRACT the rfc-less capture refusal, and the RFC match's NECESSITY —
///    but not the RFC id itself.** The reference stores a normalized RFC 822
///    Message-ID, refuses to capture at
///    all when `normalizedRfc == nil && observedUidValidity == nil`, and requires
///    an RFC match in `resolveCurrentHeader`. A `nil` capture makes the WHOLE AI
///    job a no-op, and on v3 that harm is reachable, not theoretical: the epoch
///    side of that condition is nil in three states enumerated by
///    `AccountManager.newGestureRefusedForUnknownEpoch`'s own comment block — the
///    entire first-sync window of any IMAP/iCloud folder, PERMANENTLY for the demo
///    account (`DemoSeed.seedAccount` stores `provider: .imap` while `DemoProvider`
///    serves it, so no SELECT ever runs and nothing can stamp the column), and
///    `ScreenshotMode`'s raw-SQL folders, which insert without the column at all.
///    An rfc-less message in any of those states would be permanently un-writable
///    by AI — no summary, no action tag, no reply, no `notified` stamp, ever, with
///    no error and no retry. That is a silent product break, not a fail-closed
///    safety win. So v3 keeps the CAPTURE unconditional and demotes the RFC match
///    from a NECESSARY condition to a SUFFICIENT one: `resolveCurrentHeader` arm 6
///    admits on a positive RFC agreement, and rows without one fall through to the
///    epoch arms instead of being refused outright.
///
///    ⚠ AUDIT ROUND 4 (`IOS-ROUND3-D6`): that is a statement about CAPTURE, which
///    stays unconditional, and it must not be read as a promise about the WRITE.
///    The epoch arms a witnessless row falls through to now demand POSITIVE
///    evidence (arm 7 as amended), so such a row is carried only while its
///    folder's numbering is known. Two of the three states enumerated just above
///    never reach those arms at all: the demo account, and `ScreenshotMode`'s only
///    account that is given messages (`.gmail`), both exit at arm 4.
///
///    ⚠ AUDIT ROUND 2 restored the field after round 1 had dropped it entirely.
///    Dropping it left the guard with epoch evidence only, and an epoch proves
///    NUMBERING, not IDENTITY — there was then no instrument at all that could tell
///    the captured message apart from a replacement seated at the same UID under
///    the same epoch state. See arm 6.
///  - **SUBTRACT `observedLastUidValidityResetAt`.** The reference's epoch tuple is
///    `(lastKnownUidValidity, lastUidValidityResetAt)`. v3's `Folder` has no
///    `lastUidValidityResetAt` — its omission is deliberate and documented on
///    `Folder.uidValidityResetPendingAt`. The v3 tuple is
///    `(lastKnownUidValidity, uidValidityResetPendingAt)`.
///
/// ⚑ ONE deliberate DIFFERENCE, not a subtraction: `observedUidValidity` here is
/// the CAPTURED HEADER ROW's own `MessageHeader.observedUidValidity` — the epoch
/// the exact SELECT/FETCH that supplied this row's UID reported — where the
/// reference had to snapshot the FOLDER's `lastKnownUidValidity` because
/// `v2final`'s `MessageHeader` carries no epoch of its own. This is the same
/// v3-native substitution `AttachmentCacheIdentity.stamp(for:)` documents. It is
/// STRICTLY the operand a turnover moves: after a reset the impostor row at the
/// same address carries the NEW epoch, so comparing the impostor's live stamp
/// against the live folder epoch would agree and admit the wrong write — the
/// captured stamp is what disagrees.
extension AIWriteTarget {
    /// Whether the row `message` was read from is still that email: the identity guard every AI
    /// writer uses, for a read that must not run against another email seated at its address.
    nonisolated static func stillHolds(_ message: MessageHeader, db: Database) throws -> Bool {
        guard let target = try capture(message: message, db: db) else { return false }
        return try target.resolveCurrentHeader(db: db) != nil
    }
}

struct AIWriteTarget: Sendable, Equatable {
    let headerId: String
    let accountId: String
    let folderId: String
    let messageId: String
    let provider: AccountProvider
    /// The captured row's own `MessageHeader.observedUidValidity`. `nil` for a
    /// stable-provider row (never stamped by design), for a row whose address was
    /// invalidated by a move or a re-key (`AccountManagerActions
    /// .optimisticMoveToFolder`, `SyncEngineDeltaSync`, `SyncEngineFullSync`,
    /// `BackfillBodyQueue` all null it), and for any row predating the column.
    ///
    /// ⚠ A nil here is an ORDINARY state, not a signal: far more production
    /// statements write only `nil` to this column than write a proven epoch.
    /// **That ratio is the ARGUMENT — invert it and this conclusion inverts — so it
    /// has ONE owner and this is not it.** See `AIWriteTarget.resolveCurrentHeader`
    /// below, whose own note routes to the doc comment on
    /// `SearchView.resolveLocalResultHeaderId` ("THE COUNT, WITH ITS PREDICATE AND
    /// ITS MEMBERS") for the predicate, the members by enclosing symbol, and the
    /// exclusive/inclusive split. **Re-derive there and update there; do not
    /// restate a bare integer here.** This sentence carried "15 … against only 4"
    /// until R14-F5, which was the figure `e4751e438` introduced and the correcting
    /// pass never reached — the same staleness `resolveCurrentHeader` had already
    /// recorded for its own copy, in the same file, one screen down (`MIS-031`: a
    /// fix's scope is every sentence that describes the thing, not the one the
    /// finding named). So a nil is neither evidence
    /// of a turnover NOR, on its own, grounds to admit. It is simply the absence of
    /// a numbering proof, and `resolveCurrentHeader` treats it as exactly that: the
    /// numbering arm (8) needs a positive stamp, and a row that has none must be
    /// carried by the content witness (arm 6) instead.
    let observedUidValidity: Int?

    /// The captured row's RFC 2822 Message-ID, verbatim from the column — the
    /// content's own device-independent name, and the ONLY captured field that
    /// identifies the MESSAGE rather than its address. `nil`/empty for mail that
    /// carried no `Message-ID` header; such a row is not refused, it just has no
    /// content witness and must satisfy `resolveCurrentHeader`'s epoch arms.
    ///
    /// Not normalized: both sides of the comparison are read from this same column
    /// (capture reads the row, resolve reads whatever row now occupies the address),
    /// so normalizing would add a transform without adding agreement.
    let rfc822MessageId: String?

    /// Whether this target's address space can be RENUMBERED under it. Account-side
    /// mirror of `staleWindowMode == .uid`, matching
    /// `AccountManager.admittedOrdinaryActionTargets`: `.icloud` is IMAP, and
    /// the demo account is stored as `.imap` but served by `DemoProvider`, so it has
    /// no server, no SELECT and no epoch, ever.
    private var isEpochAddressed: Bool {
        accountId != DemoSeed.demoAccountId && (provider == .imap || provider == .icloud)
    }

    /// Capture once, before any await. Returns `nil` ONLY when the account row is
    /// missing (the provider cannot be determined). That arm cannot silently
    /// disable AI for a live message: `AccountManager.removeAccountRowsTxn`
    /// cascades account → folders → messageHeaders, so an absent account row
    /// implies the header row is gone too and every write would be a no-op anyway.
    static func capture(message: MessageHeader, db: Database) throws -> AIWriteTarget? {
        guard let account = try Account.fetchOne(db, key: message.accountId) else { return nil }
        return AIWriteTarget(
            headerId: message.id,
            accountId: message.accountId,
            folderId: message.folderId,
            messageId: message.messageId,
            provider: account.provider,
            observedUidValidity: message.observedUidValidity,
            rfc822MessageId: message.rfc822MessageId
        )
    }

    /// The current row for the captured identity iff it is STILL the same physical
    /// message; `nil` on any disagreement (⇒ the caller drops the write, and the
    /// next recompute heals).
    ///
    /// **The governing rule: a WRITE needs positive evidence, and this function
    /// returns a row only when the captured identity is still positively
    /// established.** This is the C3 direction, and it is the OPPOSITE of the
    /// never-drop direction that governs a durable `PendingOperation`: there, an
    /// unknown epoch must never retire the user's intention; here, an unknown epoch
    /// must never authorize a mutation. An AI write-back is recomputable derived
    /// metadata — refusing costs one recompute, admitting on an unproven identity
    /// binds message X's summary to message Y and cannot be undone. The two rules
    /// point in opposite directions because the cost of being wrong does.
    ///
    /// The earlier text here said "only a POSITIVE, PROVEN disagreement authorizes
    /// dropping" and arm 6 implemented it literally, admitting the write whenever
    /// the CAPTURED epoch was nil. That is the defect corrected below (arm 6):
    /// it is exactly backwards for a mutation path.
    ///
    /// Arms, in evaluation order:
    ///  1. **row gone** ⇒ `nil`. Structural: there is no row bearing the captured
    ///     address, so there is nothing to mutate. Not an "unknown".
    ///  2. **`(accountId, folderId, messageId)` drift** ⇒ `nil`. Also structural —
    ///     the row occupying the key demonstrably does not bear the captured
    ///     address. Defense-in-depth: `headerId` is a concatenation of exactly
    ///     these three, so a disagreement means a malformed row.
    ///  3. **account gone / provider changed** ⇒ `nil`. Defense-in-depth against a
    ///     changed row; unreachable as a cause of a false permanent drop, per the
    ///     cascade argument on `capture`.
    ///  4. **not epoch-addressed** (Gmail / Outlook / CalDAV / demo) ⇒ PROCEED.
    ///     Those id spaces are never renumbered, so the address IS the identity.
    ///  5. **`uidValidityResetPendingAt != nil`** ⇒ `nil`. The folder is mid
    ///     purge-and-resync (T4.S6): its rows either belong to an epoch the server
    ///     abandoned or have been purged and not yet resynced. TRANSIENT — the next
    ///     job recomputes.
    ///  6. **CONTENT PROOF — captured `rfc822MessageId` non-empty and EQUAL to the
    ///     current row's** ⇒ PROCEED, whatever the epochs say. Arms 1–3 proved only
    ///     that the row bears the captured composite ADDRESS, and on IMAP
    ///     `messageId` IS the UID — an address, not an identity. This arm supplies
    ///     the identity: an RFC 2822 Message-ID is device-independent and is the
    ///     content's own name, so the same non-empty id in the same account+folder
    ///     is the same email regardless of what UID it now occupies or which
    ///     numbering seated it. That is why the write is safe here even with a nil
    ///     stamp on both sides, and it is the architecturally correct instrument:
    ///     an AI summary is DERIVED CONTENT, and derived content keys by RFC id
    ///     (the same scheme `MessageAICache` and the FTS/body stores use), while
    ///     provider ids key the ACTION queue because actions must distinguish
    ///     physical copies. A replacement is a different email and therefore
    ///     carries a different Message-ID, so this witness cannot admit one.
    ///  7. **NO CONTENT WITNESS ⇒ the folder must be PRESENT and its numbering
    ///     POSITIVELY OBSERVED.** An ABSENT `Folder` row ⇒ `nil`; a present one
    ///     whose `lastKnownUidValidity` is nil ⇒ `nil`. Both are the ABSENCE of a
    ///     numbering proof, and the governing rule at the head of this comment
    ///     says an unknown epoch must never authorize a mutation.
    ///
    ///     ⚠ THIS ARM USED TO BE `guard let liveEpoch = folder?
    ///     .lastKnownUidValidity else { return header }` — an ADMIT, and
    ///     optional-chaining made a MISSING folder satisfy it as readily as a
    ///     never-observed one (the `uidValidityResetPendingAt` arm above is
    ///     likewise vacuous on a missing row). Its premise — *"no SELECT has ever
    ///     reported an epoch here, so no turnover can have been observed either,
    ///     and there is nothing this address could have been re-seated FROM"* —
    ///     is sound for a folder row that EXISTS with a nil column and FALSE for
    ///     an ABSENT one, where nothing was looked up at all. It is also false for
    ///     the present-but-nil row once arm 6 has failed by POSITIVE
    ///     DISAGREEMENT (both RFC ids present and different), which is precisely
    ///     the replacement this guard exists to catch. Registered as
    ///     `IOS-ROUND3-D6`.
    ///
    ///     The reachable chain, each step verified in code: an RFC-less header
    ///     survives its folder's deletion — `SyncEngine.fullSync`'s
    ///     vanished-folder cleanup deletes the `Folder` row and migration
    ///     `v2_dropMessageHeaderFolderFK` left `messageHeader.folderId` a plain
    ///     column with NO foreign key, so only `accountId` cascades; the path
    ///     re-appears at a new epoch and re-adopts those orphans under the
    ///     deterministic `"\(accountId):\(path)"` id with a NIL stamp, because
    ///     `uidValidityBootstrapWrite(observed:stored:folderHoldsRows:)` refuses
    ///     to stamp a folder that already holds rows and
    ///     `SyncEngine.verifyAndBootstrapPrePopulatedFolderEpoch` returns
    ///     `.unobservable` on an all-RFC-less population; and the merge then
    ///     seats a DIFFERENT message at the same canonical address, which
    ///     `SyncEngine.providerAddressOwnershipProven` admits on the canonical-PK
    ///     hit. Arm 7 then bound X's summary / action tag / reply / `notified`
    ///     stamp onto Y — misattribution, which C3 forbids as squarely as a
    ///     wrong-message mutation.
    ///
    ///     **The cost, stated plainly, because it is real and is why the arm
    ///     existed:** an epoch-addressed row with no content witness gets no AI
    ///     write until its folder's numbering is observed. That is exactly the
    ///     posture the durable-gesture path already takes on the SAME two states —
    ///     `AccountManager.newGestureRefusedForUnknownEpoch` refuses on both an
    ///     absent `Folder` row and a nil `lastKnownUidValidity` (`IOS-EPOCH-001`) —
    ///     so the two consumers of one question now agree instead of answering it
    ///     in opposite directions. It is recoverable: `runSyncMessages` stamps a
    ///     folder inside the same write transaction that first populates it, a
    ///     folder that is already populated earns its epoch through the verified
    ///     door, and a refused AI write leaves `summaryBlurb` nil so the queue's
    ///     own arbiter re-drives the job. `ScreenshotMode` is NOT affected — the
    ///     only account it gives messages to is `.gmail`, so arm 4 returns first —
    ///     and neither is the demo account, Outlook or CalDAV.
    ///  8. **NUMBERING PROOF — the fallback when there is no content witness.**
    ///     Requires all three of: a non-nil CAPTURED stamp, the CURRENT ROW's own
    ///     stamp equal to it, and the folder's live epoch equal to it. Anything
    ///     less ⇒ `nil`.
    ///
    ///     ⚠ AUDIT ROUND 2. This replaces a pair (6a/6b) that compared the CAPTURED
    ///     stamp against FOLDER state and **never read the current row's stamp at
    ///     all**. That conflation was wrong in BOTH directions at once. It admitted
    ///     a replacement bearing a `nil` stamp while the folder stayed on the
    ///     captured epoch — arms 6a, 6b and 7 all passed on a row that was not the
    ///     captured message, binding X's summary onto Y (a C3 hole). And it refused
    ///     an UNREPLACED row whose stamp was merely absent — **production writes of
    ///     `nil` to that column outnumber writes of a proven epoch by a wide margin
    ///     (the enumeration, with its predicate and its members, is owned by
    ///     `SearchView.resolveLocalResultHeaderId`)**, so absence is the ORDINARY
    ///     state, not evidence of a turnover — which left `summaryBlurb`/`actionTag`
    ///     nil, so `needsSummary`/`needsAction` stayed true, so the next open
    ///     re-ran the LLM and dropped it again: a paid API call repeated forever
    ///     for a summary that could never land.
    ///
    ///     ⚠️ **That ratio is the ARGUMENT, not decoration — invert it and this
    ///     conclusion inverts — so it has ONE owner and this is not it.** The
    ///     figure said "15 against 4"; it entered at `e4751e438` and the
    ///     correcting pass landed in `SearchView.swift` only, leaving this
    ///     sibling stale for a whole train. The predicate, the members by
    ///     enclosing symbol, and the exclusive/inclusive split live in the
    ///     doc comment on `SearchView.resolveLocalResultHeaderId`
    ///     ("THE COUNT, WITH ITS PREDICATE AND ITS MEMBERS"). **Re-derive there
    ///     and update there; do not restate a bare integer here.** ⚠️ **This
    ///     paragraph DID restate them — "18 … (20 …) against 5" — two paragraphs
    ///     below its own prohibition, and the restatement was removed 2026-08-06
    ///     when the owning census grew a member.** The DIRECTION is what this arm
    ///     depends on and it is stated above; the integers are not, and a second
    ///     copy of them is a second thing to keep true. That is the whole reason
    ///     the prohibition exists — the "15 against 4" instance it was written
    ///     about failed exactly this way.
    ///
    ///     Reading the row's own stamp closes the first half. It does NOT close the
    ///     second, and must not be mistaken for doing so: captured-nil against
    ///     row-nil is an absence matching an absence, which a replacement seated at
    ///     the same UID satisfies just as easily as the original. Only arm 6's
    ///     positive content witness distinguishes those, which is why the epoch
    ///     arms here demand a POSITIVE stamp and refuse on nil.
    func resolveCurrentHeader(db: Database) throws -> MessageHeader? {
        guard let header = try MessageHeader.fetchOne(db, key: headerId) else { return nil }
        guard header.accountId == accountId,
              header.folderId == folderId,
              header.messageId == messageId else { return nil }
        guard let account = try Account.fetchOne(db, key: accountId),
              account.provider == provider else { return nil }

        guard isEpochAddressed else { return header }

        let folder = try Folder.fetchOne(db, key: folderId)
        guard folder?.uidValidityResetPendingAt == nil else { return nil }
        // 6 — CONTENT PROOF.
        if let capturedRfc = rfc822MessageId, !capturedRfc.isEmpty,
           capturedRfc == header.rfc822MessageId {
            return header
        }
        // 7 — no content witness ⇒ the folder must be PRESENT and OBSERVED.
        //     Absent folder, or a present folder whose numbering was never
        //     observed, is an ABSENCE of evidence — and this is a write.
        guard let folder,
              let liveEpoch = SyncEngine.knownUidValidity(folder.lastKnownUidValidity)
        else { return nil }
        // 8 — NUMBERING PROOF. All three must agree, and all must be positive.
        guard let capturedEpoch = SyncEngine.knownUidValidity(observedUidValidity) else { return nil }
        guard header.observedUidValidity == capturedEpoch else { return nil }
        guard capturedEpoch == liveEpoch else { return nil }
        return header
    }
}

/// One database-snapshot input for the user-opened AI path. Keeping the body,
/// current header, and write authority together prevents a UID re-key between
/// separate reads from turning a recoverable identity change into missing work.
struct OpenedAIProcessingSnapshot: Sendable {
    let body: MessageBody
    let current: MessageHeader
    let target: AIWriteTarget

    static func capture(headerId: String, db: Database) throws -> Self? {
        guard let body = try MessageBody.fetchOne(db, key: headerId),
              let current = try MessageHeader.fetchOne(db, key: headerId),
              let target = try AIWriteTarget.capture(message: current, db: db)
        else { return nil }
        return Self(body: body, current: current, target: target)
    }
}

extension AccountManager {

    /// The ONE central guarded AI header write. Call INSIDE a `dbPool.write`.
    /// Re-resolves the captured identity and runs `mutate` — which mutates the
    /// RE-RESOLVED row and writes any `MessageAICache` keyed off it — only when the
    /// row at the captured `headerId` is still the same physical message. Returns
    /// `.dropped` WITHOUT mutating on identity drift / vanished row / mid-reset, and
    /// the caller then fires NO success side effect. A thrown DB error PROPAGATES
    /// (distinct from `.dropped`) so it is never swallowed into a fake success.
    ///
    /// PORT of `v2final`'s `AccountManager.aiGuardedHeaderWrite`. SUBTRACT: the
    /// reference's `#if DEBUG aiGuardBypassResolveForTesting` mutex seam, which
    /// existed to make each site flip from `.dropped` to `.written` under test. v3
    /// proves the same two-sidedness without production surface — the tests perform
    /// a BARE `MessageHeader.fetchOne` + `save` on the impostor row to establish it
    /// really is present and really is writable, then show the guarded write refuses
    /// it while an unchanged target still lands.
    nonisolated static func aiGuardedHeaderWrite(
        _ db: Database,
        target: AIWriteTarget,
        _ mutate: (_ msg: inout MessageHeader, _ db: Database) throws -> Void
    ) throws -> AIWriteOutcome {
        guard let resolved = try target.resolveCurrentHeader(db: db) else {
            if DebugModeManager.isLoggingEnabled() {
                print("[AI] T4.V7 dropping guarded write for \(target.headerId) — captured identity no longer resolves")
            }
            return .dropped
        }
        var msg = resolved
        try mutate(&msg, db)
        return .written
    }
}

extension AccountManager {
    /// Stores `value` as the AI Suggestion of the email `target` names, by the one rule
    /// (`MessageHeader.replaceSuggestion`): only while that row is still the captured email and
    /// still holds `expected`. The row and its AI cache entry are written in this one transaction,
    /// so a header rebuilt from the cache (`MessageAICache.restoreIfCached`) gets this value.
    /// `.dropped` when the identity moved or the stored suggestion is no longer `expected`.
    /// `value` is the stored form (each hidden value its token) and `values` the entries for its tokens.
    nonisolated static func storeSuggestion(
        _ value: ReplyResult, values: PrivacyValues, replacing expected: ReplyResult?, target: AIWriteTarget,
        generatedAt: Date? = nil, db: Database
    ) throws -> AIWriteOutcome {
        var replaced = false
        let outcome = try aiGuardedHeaderWrite(db, target: target) { msg, db in
            guard msg.replaceSuggestion(with: value, ifStill: expected) else { return }
            replaced = true
            msg.keepValues(adding: values, patterns: try MessageHeader.storedPatterns())
            try msg.save(db)
            // The filtered sentinel (an empty body) is not cached: there is nothing to restore.
            guard !value.body.isEmpty else { return }
            try MessageAICache.writeThrough(
                accountId: msg.accountId, folderPath: msg.folderPath, rfc822MessageId: msg.rfc822MessageId,
                reply: value, replyGeneratedAt: generatedAt, values: values, db: db)
        }
        return replaced ? outcome : .dropped
    }
}

extension AccountManager {

    // MARK: - Direct Path (User-Opened Messages)

    /// Direct priority path for user-opened messages (matches TB's onMessagesDisplayed).
    /// Called when the user opens a message in MessageDetailView — bypasses the queue
    /// and processes AI immediately, mirroring how TB processes the displayed email
    /// inline rather than through the background drain loop. `aiService` is a test seam, as `processMessage`'s.
    func processOpenedMessage(_ message: MessageHeader, aiService: AIService = .shared) async {
        let prompts = await RequestPromptSettings.current()
        // T4.V7: co-read the body AND capture the AI-write identity in ONE read.
        // The target is captured from the CURRENT row at `message.id`, never from
        // the caller's (possibly stale) snapshot — the caller's `observedUidValidity`
        // could predate a resync. Zero extra round trips: the body read was already
        // here.
        //
        // ADR-IOS-078 pathway regating (owner directive 2026-08-19): a manual
        // open is window-EXEMPT — the `recentInboxWindowContains` guard that
        // used to run inside this read is removed, so opening (or the failure
        // bubble's Retry on) an out-of-window Inbox message now processes it.
        // The `isInInbox` guard below STAYS: AI processing remains inbox-scoped;
        // the exemption removed the window, not the scope.
        //
        // ⚠️ SCOPE of the Retry clause — it holds ONCE THE BODY IS DURABLE, not in
        // every body state (comment corrected 2026-08-20, iOS #66, matching the same
        // correction in ADR-IOS-078, which read "in every state" until that date).
        // `SummaryBubbleView`'s Retry button calls THIS function and nothing else, and
        // `OpenedAIProcessingSnapshot.capture` guards on `MessageBody.fetchOne` first —
        // so while the `MessageBody` row does not yet exist, Retry falls through the
        // `guard let opened` below and is a no-op regardless of the window. The other
        // body states are covered elsewhere and must not be attributed to this path:
        // a not-yet-fetched body is covered by the open's OWN fetch (`fetchBody` →
        // `fetchAndProcess(aiWindowExempt: true)`), a STAGED body by the NSE merge's
        // own `windowExempt: true` enqueue, and the `ActiveBodyQueue`-owned poll arm
        // (`loadBody` → `isQueuedOrInFlight` → `startBodyPoll` → `adoptReadyBody`)
        // by `MessageDetailViewModel.processOpenedMessageAfterPollAdoption`, which
        // calls THIS function on the adopted id once the poll adopts a durable body
        // (iOS #67, 2026-09-14 — until then that arm was the coordinator-DEFERRED
        // body-arrival auto-trigger and got no AI until Retry/reopen). Do NOT widen
        // the sweep for any of these — `repopulationCandidates` is window-bounded
        // on purpose (the install-flood door).
        let opened = (try? await dbPool.read { db -> OpenedAIProcessingSnapshot? in
            try OpenedAIProcessingSnapshot.capture(headerId: message.id, db: db)
        }) ?? nil
        // body not yet fetched — fetchBody will trigger processMessage
        guard let opened, opened.current.isInInbox else { return }
        let body = opened.body
        let target = opened.target
        let current = opened.current

        // No-content message: set action=delete, summary directly (no AI needed)
        let bodyEmpty = body.htmlContent == nil || body.htmlContent?.isEmpty == true
        let hasAttachments = !body.attachments.isEmpty
        let needsSummary = current.summaryBlurb == nil || current.summaryBlurb?.isEmpty == true
        let needsAction = current.actionTag == nil
        if bodyEmpty && !hasAttachments && (needsSummary || needsAction) {
            // T4.V7 site 8. A thrown DB error maps to `.dropped` here (the local
            // no-content shortcut has no failure-signal path) — either way NO
            // success side effect fires.
            let outcome = (try? await dbPool.write { db in
                try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                    msg.summaryBlurb = MessageHeader.noContentSummary
                    // A local summary has no text message; an earlier one goes with its summary.
                    msg.summaryTextMessage = nil
                    // Delete only fills an empty tag, as an AI answer does.
                    if msg.actionTag == nil { msg.setActionTag(.delete) }
                    try msg.save(db)
                }
            }) ?? .dropped
            if outcome == .written {
                NotificationCenter.default.post(name: .messageDataDidChange, object: message.id)
            } else {
                // A move can safely re-key the row while this direct task is
                // running. The guarded write must still refuse its stale
                // address, but immediately let the ordinary queue rediscover
                // the current Inbox row instead of leaving the UI spinning
                // until an unrelated later maintenance pass.
                //
                // SCOPE (ADR-IOS-078): this rediscovery is WINDOW-BOUNDED —
                // `repopulationCandidates` selects only the newest
                // `SyncConfig.maxRecentEmails` Inbox rows — so for an
                // OUT-OF-WINDOW row it is a no-op. Before the pathway regating
                // this branch was unreachable for such rows (the removed window
                // guard returned nil from the co-read first); the exemption made
                // it reachable. Fail-closed and one-gesture recoverable: reopen
                // or Retry re-enters this exempt path. Registered as a residual
                // in ADR-IOS-078 / IOS-AI-004.
                await ActiveAIQueue.shared.repopulateFromDatabase()
            }
            return
        }

        // The one reply-done check: a confirmed-empty email wants no reply, so opening it does
        // not ask for one and report a failure (#1735).
        let needsReply = !ActiveAIQueue.replyDone(current, forChat: false)
        guard needsSummary || needsAction || needsReply else { return } // already fully processed

        let aiDisabled = AIService.isAIOff
        let deviceSyncEnabled = UserDefaults.standard.object(forKey: "device_sync_auto_enabled") as? Bool ?? true
        let hasSession = TabMailAuthService.hasSession()
        guard hasSession && (!aiDisabled || deviceSyncEnabled) else { return }

        guard let account = try? await dbPool.read({ db in try Account.fetchOne(db, key: current.accountId) }) else {
            NotificationCenter.default.post(name: .aiDidFailForMessage, object: current.id)
            return
        }
        BackgroundSyncLogger.logDebug("[AI] Priority direct path for opened message \(current.messageId)")
        await processMessage(current, body: body, account: account, target: target, prompts: prompts, aiService: aiService)
    }

    /// Process a single message after its body is fetched (priority path for user-opened messages).
    /// Handles AI summary + action classification, matching TB's processMessage().
    /// `target` is the T4.V7 identity captured at the direct-path entry; every
    /// header write below re-resolves through it. `prompts`: the settings as
    /// the email was opened. `aiService` is a test seam
    /// (precedent: `AIService(backendClient:)`); production uses `shared`.
    func processMessage(
        _ message: MessageHeader,
        body: MessageBody,
        account: Account,
        target: AIWriteTarget,
        prompts: RequestPromptSettings,
        aiService: AIService = .shared
    ) async {
        // `processOpenedMessage` captured this body, header and write target in
        // one database snapshot. Re-reading by `message.id` here opened a
        // needless race where an ordinary UID re-key made the body appear
        // missing before the guarded-write/redrive path could run.
        guard let bodyHtml = body.htmlContent, !bodyHtml.isEmpty else {
            NotificationCenter.default.post(name: .aiDidFailForMessage, object: message.id)
            return
        }

        let plainText = EmailFilter.htmlToPlainText(bodyHtml)

        let headerId = message.id
        let messageId = message.messageId
        let rfc822MessageId = message.rfc822MessageId
        let accountEmail = account.emailAddress
        let subject = message.subject
        let from = message.from
        let fromAddress = message.fromAddress
        let date = message.date
        let htmlContent = body.htmlContent
        let hasExistingAction = message.actionTag != nil
        let hasSummary = message.summaryBlurb != nil && message.summaryBlurb?.isEmpty == false
        let hasReply = message.suggestion != nil
        let toRecipients = message.to
        let ccRecipients = message.cc
        // T4.V7: the `folderPath` job-start snapshot is GONE — every AI-cache
        // write-through below keys off the RE-RESOLVED row (`msg.folderPath`), so a
        // snapshot copy would only be a way to key X's result under a stale path.
        let userName = account.displayName
        // "cc" needs positive evidence: the RECEIVING account's address in the
        // Cc header (claim set). All registered accounts feed the suppress set
        // only — a cross-account To/From hit prevents a claim, never makes one.
        let (allAccountEmails, folderRole) = (try? await dbPool.read { db in
            (try Account.fetchAll(db).map(\.emailAddress), try Folder.fetchOne(db, key: message.folderId)?.role)
        }) ?? ([], nil)
        let recipientStatus = PromptVariables.classifyRecipientStatus(
            toField: toRecipients, ccField: ccRecipients, fromField: message.fromAddress,
            claimEmails: [account.emailAddress], suppressEmails: allAccountEmails
        )
        // The user's own email (a copy to themselves, or from another of their accounts) is asked
        // for in the user's voice, as the queue asks (`PromptVariables.isSentByUser`).
        let isSentByUser = PromptVariables.isSentByUser(
            fromAddress: message.fromAddress, userAddresses: allAccountEmails, inSentFolder: folderRole == .sent)
        let kbText = prompts.kbText
        let actionPrompt = prompts.actionPrompt
        let compositionPrompt = prompts.compositionPrompt
        let accountId = account.id

        Task { @Sendable in
            // Request extended background execution time for in-flight AI call
            let bgTaskId = Mutex<UIBackgroundTaskIdentifier>(.invalid)
            let taskId = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "ai-priority-\(messageId)") {
                    let id = bgTaskId.withLock { $0 }
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
            bgTaskId.withLock { $0 = taskId }
            defer {
                let id = bgTaskId.withLock { $0 }
                if id != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(id) }
                }
            }

            let dbPool = self.dbPool

            // Double-check: fully processed by another path?
            if let msg = try? await dbPool.read({ db in try MessageHeader.fetchOne(db, key: headerId) }),
               msg.summaryBlurb != nil, msg.summaryBlurb?.isEmpty == false,
               msg.actionTag != nil, msg.suggestion != nil {
                return
            }

            let needsSA = !hasSummary || !hasExistingAction

            // Launch SA and R in parallel — R does not depend on summary/action output.
            // Queue dedup prevents the queue from re-processing what the direct path
            // already did (because GRDB fields will be non-nil after we write them).
            async let saTask: Void = {
                guard needsSA else { return }

                if !hasSummary {
                    // Full processing: summary + action
                    do {
                        guard let (summary, action, peerReply) = try await aiService.process(
                            messageId: messageId,
                            rfc822MessageId: rfc822MessageId,
                            accountEmail: accountEmail,
                            subject: subject,
                            from: from,
                            fromAddress: fromAddress,
                            date: date,
                            bodyText: plainText,
                            htmlContent: htmlContent,
                            hasExistingAction: hasExistingAction,
                            userName: userName,
                            kbText: kbText,
                            actionPrompt: actionPrompt,
                            recipientStatus: recipientStatus,
                            isSentByUser: isSentByUser
                        ) else {
                            return // in-flight dedup (AIService level)
                        }

                        guard let blurb = summary.blurb, !blurb.isEmpty else {
                            BackgroundSyncLogger.logDebug("[AI] No blurb for direct path \(messageId)")
                            NotificationCenter.default.post(name: .aiDidFailForMessage, object: headerId)
                            return
                        }

                        // T4.V7 site 5. The AI-cache write-through is keyed off the
                        // RE-RESOLVED row's `folderPath`/`rfc822MessageId`, not the
                        // job-start snapshot's, so a dropped write cannot leak X's
                        // result into Y's cache key either.
                        let outcome = (try? await dbPool.write { db in
                            try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                                msg.summaryBlurb = blurb
                                msg.summaryTodos = summary.todos
                                msg.reminderDate = summary.reminderDate
                                msg.reminderTime = summary.reminderTime
                                msg.reminderContent = summary.reminderContent
                                msg.summaryTextMessage = summary.textMessage

                                var cacheActionTag: ActionTag?
                                // An AI answer only fills an empty tag: one set during the model
                                // call (the user's, a notification's) stays, here and in the cache.
                                if let action, !hasExistingAction, msg.actionTag == nil {
                                    let effectiveAction = (action == .reply && msg.isReplied) ? ActionTag.none : action
                                    msg.setActionTag(effectiveAction)
                                    cacheActionTag = action
                                    if effectiveAction != action {
                                        if DebugModeManager.isLoggingEnabled() {
                                            print("[ReplyDetect] AI direct: reply→none for \(messageId)")
                                        }
                                    }
                                }

                                var peerReplyValues = PrivacyValues.empty
                                if let peerReply, !peerReply.text.isEmpty,
                                   msg.replaceSuggestion(with: ReplyResult(body: peerReply.text, textMessage: nil), ifStill: nil) {
                                    peerReplyValues = peerReply.values
                                    if DebugModeManager.isLoggingEnabled() {
                                        print("[AI] Device Sync reply applied for direct path \(messageId)")
                                    }
                                }

                                // Stored as answered, each hidden value its token, with the entries for them.
                                msg.keepValues(adding: summary.values.merging(peerReplyValues), patterns: try MessageHeader.storedPatterns())
                                try msg.save(db)

                                try MessageAICache.writeThrough(
                                    accountId: accountId,
                                    folderPath: msg.folderPath,
                                    rfc822MessageId: msg.rfc822MessageId,
                                    summaryBlurb: blurb,
                                    summaryTodos: summary.todos,
                                    reminderDate: summary.reminderDate,
                                    reminderTime: summary.reminderTime,
                                    reminderContent: summary.reminderContent,
                                    summaryTextMessage: summary.textMessage,
                                    actionTag: cacheActionTag,
                                    reply: msg.suggestion,
                                    values: msg.storedPrivacyValues,
                                    db: db
                                )
                            }
                        }) ?? .dropped
                        guard outcome == .written else {
                            if DebugModeManager.isLoggingEnabled() {
                                BackgroundSyncLogger.logDebug("[AI] T4.V7 direct combined write dropped for \(messageId)")
                            }
                            await ActiveAIQueue.shared.repopulateFromDatabase()
                            return
                        }

                        NotificationCenter.default.post(name: .messageDataDidChange, object: headerId)

                        // Post active local notification when this message is reply-tagged
                        // (if not already notified by NSE). Gate lives inside via
                        // `EmailNotificationBuilder.isImportant` — matches the NSE rule.
                        Task { @MainActor in
                            guard UIApplication.shared.applicationState != .active else { return }
                            try? await self.postReplyNotificationIfNeeded(target: target)
                        }

                        BackgroundSyncLogger.logDebug("[AI] Processed single message \(messageId)")
                    } catch {
                        BackgroundSyncLogger.logDebug("[AI] Single message failed for \(messageId): \(error)")
                        NotificationCenter.default.post(name: .aiDidFailForMessage, object: headerId)
                    }
                } else if !hasExistingAction {
                    // Action-only: summary exists but action missing
                    do {
                        // Use the summary captured with the body and write
                        // target. Re-reading by the pre-move header id is not
                        // authoritative and can disappear during a UID re-key;
                        // the guarded write below owns current-row validation.
                        let existingSummary = SummaryResult(
                            blurb: message.summaryBlurb,
                            todos: message.summaryTodos,
                            reminderDate: message.reminderDate,
                            reminderTime: message.reminderTime,
                            reminderContent: message.reminderContent,
                            textMessage: message.summaryTextMessage,
                            // Stored AI text: sent with the row's entries, so its own tokens are carried.
                            values: message.storedPrivacyValues
                        )
                        let action = try await aiService.classifyAction(
                            subject: subject,
                            from: from,
                            fromAddress: fromAddress,
                            bodyText: plainText,
                            htmlContent: htmlContent,
                            summary: existingSummary,
                            userName: userName,
                            actionPrompt: actionPrompt,
                            recipientStatus: recipientStatus
                        )
                        if let action {
                            // T4.V7 site 6. The `?? action` false-success is REMOVED:
                            // a `.dropped` (or a thrown write) must fire NO side
                            // effect, and reporting the requested tag as if it had
                            // landed is exactly the misattribution this guards.
                            let written: (outcome: AIWriteOutcome, effective: ActionTag)? =
                                try? await dbPool.write { db in
                                    var effective = action
                                    let outcome = try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                                        // Only an empty tag is filled, as in the combined write above.
                                        if let kept = msg.actionTag {
                                            effective = kept
                                            return
                                        }
                                        let resolved = (action == .reply && msg.isReplied) ? ActionTag.none : action
                                        effective = resolved
                                        msg.setActionTag(resolved)
                                        try msg.save(db)
                                        try MessageAICache.writeThrough(
                                            accountId: accountId,
                                            folderPath: msg.folderPath,
                                            rfc822MessageId: msg.rfc822MessageId,
                                            actionTag: action,
                                            db: db
                                        )
                                    }
                                    return (outcome, effective)
                                }
                            guard let written, written.outcome == .written else {
                                if DebugModeManager.isLoggingEnabled() {
                                    BackgroundSyncLogger.logDebug("[AI] T4.V7 direct action-only write dropped for \(messageId)")
                                }
                                await ActiveAIQueue.shared.repopulateFromDatabase()
                                return
                            }
                            let effectiveAction = written.effective
                            if effectiveAction != action {
                                BackgroundSyncLogger.logDebug("[ReplyDetect] AI direct action-only: reply→none for \(messageId)")
                            }
                            NotificationCenter.default.post(name: .messageDataDidChange, object: headerId)
                            BackgroundSyncLogger.logDebug("[AI] Action-only for single message \(messageId): \(effectiveAction.displayName)")
                        }
                    } catch {
                        BackgroundSyncLogger.logDebug("[AI] Action-only failed for single message \(messageId): \(error)")
                    }
                }
            }()

            async let rTask: Void = {
                guard !hasReply else { return }

                // `hasReply` came from the same captured header/body/target
                // snapshot. A second lookup by the old header id could vanish
                // after an ordinary UID re-key and skip both the guarded write
                // and its redrive. Let the identity guard make the one
                // authoritative decision instead.
                do {
                    let answered = try await aiService.processReply(
                        messageId: messageId,
                        rfc822MessageId: rfc822MessageId,
                        accountEmail: accountEmail,
                        subject: subject,
                        from: from,
                        fromAddress: fromAddress,
                        to: toRecipients,
                        cc: ccRecipients,
                        date: date,
                        bodyText: plainText,
                        htmlContent: htmlContent,
                        userName: userName,
                        kbText: kbText,
                        compositionPrompt: compositionPrompt
                    )
                    if let answered {
                        // Stored as answered, each hidden value its token, with its entries.
                        let reply = answered.stored
                        // T4.V7 site 7.
                        // This path runs only for a row with no reply stored (`needsReply`), so it
                        // stores only over none: a reply or an edit stored meanwhile wins.
                        let outcome = (try? await dbPool.write { db in
                            try AccountManager.storeSuggestion(
                                reply, values: answered.values, replacing: nil, target: target, generatedAt: Date(), db: db)
                        }) ?? .dropped
                        if DebugModeManager.isLoggingEnabled() {
                            print("[AI] Reply \(reply.body.isEmpty ? "filtered (sentinel)" : "precomputed") for direct path \(messageId), stored: \(outcome == .written)")
                        }
                        guard outcome == .written else {
                            if DebugModeManager.isLoggingEnabled() {
                                BackgroundSyncLogger.logDebug("[AI] T4.V7 direct reply write dropped for \(messageId)")
                            }
                            await ActiveAIQueue.shared.repopulateFromDatabase()
                            return
                        }
                        NotificationCenter.default.post(name: .messageDataDidChange, object: headerId)
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[AI] Reply precompute failed for direct path \(messageId): \(error)")
                }
            }()

            // Wait for both SA and R to complete
            _ = await (saTask, rTask)
        }
    }

    // MARK: - Manual Tag Teaching (port of TB contextMenus.js applyManualTags)

    /// Apply a manual tag override from the user (long-press context menu).
    /// Matches TB addon's "Tag as Reply/None/Archive/Delete" flow:
    /// 1. Update GRDB state (optimistic UI) and the persistent AI cache, in one transaction
    /// 2. Fire-and-forget: auto-update user_action.md via LLM patch
    ///
    /// An empty tag means "not tagged yet", and only an empty tag is ever filled by an AI or a
    /// notification's answer. The user's choice is never empty (every menu offers Reply, None,
    /// Archive and Delete, and None is a stored value), so it stays without any marker.
    func applyManualTag(_ message: MessageHeader, tag: ActionTag?) async {
        // Block self-sent tagging (matches TB's isInternalSender check)
        guard let account = try? await dbPool.read({ db in try Account.fetchOne(db, key: message.accountId) }) else {
            BackgroundSyncLogger.logDebug("[ManualTag] No account for message \(message.messageId)")
            return
        }

        if message.fromAddress.lowercased() == account.emailAddress.lowercased() {
            BackgroundSyncLogger.logDebug("[ManualTag] Blocking manual tag on self-sent message \(message.messageId)")
            return
        }

        let previousTag = message.actionTag
        let accountId = message.accountId
        let messageId = message.messageId
        let folderPath = message.folderPath
        let rfc822MessageId = message.rfc822MessageId

        // Capture data for auto-update prompt BEFORE changing the tag
        let subject = message.subject
        let from = message.from
        let summaryBlurb = message.summaryBlurb
        let summaryTodos = message.summaryTodos
        let originalAction = previousTag?.rawValue ?? ""
        let userManualTag = tag?.rawValue ?? ""

        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[ManualTag] START messageId=\(messageId) previousTag=\(previousTag?.rawValue ?? "nil") newTag=\(tag?.rawValue ?? "nil") subjectLen=\(subject.count) fromLen=\(from.count)") }
        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[ManualTag] summaryBlurbLen=\(summaryBlurb?.count ?? 0) summaryTodosLen=\(summaryTodos?.count ?? 0)") }

        // A staged-only row (ADR-IOS-049) isn't in GRDB yet — Step 1's
        // fetchOne-guarded write would silently no-op and the user's tag
        // would vanish with no error and no retry (round-2 audit). Force the
        // row durable first, mirroring markRead/markUnread/markFlagged/move.
        await ensureDurable([message])

        // Step 1: Update GRDB state immediately (optimistic UI). Refused when
        // this gesture's view of the row predates its folder's id reset: the
        // row at this id may be a different email, and neither the tag nor the
        // cache and teaching steps below may be attributed to it.
        let folderId = MessageIdentity.folderId(accountId: accountId, folderPath: folderPath)
        let allowed: Bool
        do {
            allowed = try await dbPool.write { db -> Bool in
                guard !FolderResetGeneration.refuses(folderId: folderId) else { return false }
                // The cache holds the choice from the same moment the row does: a move into the
                // Inbox, an Undo and a rebuilt row all take the tag from it.
                try MessageAICache.writeThrough(
                    accountId: accountId,
                    folderPath: folderPath,
                    rfc822MessageId: rfc822MessageId,
                    actionTag: tag,
                    db: db
                )
                guard var msg = try MessageHeader.fetchOne(db, key: message.id) else { return true }
                msg.setActionTag(tag)
                try msg.save(db)
                return true
            }
        } catch {
            // The write never ran its check; a failed write still may not
            // attribute the tag below to a re-seated row.
            allowed = !FolderResetGeneration.refuses(folderId: folderId)
        }
        guard allowed else {
            BackgroundSyncLogger.logDebug("[ManualTag] refused: '\(folderPath)' was reset after the gesture for \(messageId)")
            return
        }

        Task { @MainActor in NotificationCenter.default.post(name: .inboxDataDidChange, object: nil) }

        // Step 2 runs asynchronously
        Task {
            BackgroundSyncLogger.logDebug("[ManualTag] Applied \(tag?.displayName ?? "remove") to \(messageId)")

            // Step 2: Enqueue auto-update user_action.md for durable retry via BackfillAIQueue.
            // Previously a fire-and-forget LLM call — now persisted to GRDB first so it
            // survives app kill / suspend / network drop. The queue drains on BGProcessing
            // and foreground. `currentUserActionMd` is read live at drain time.
            // A demo sample's re-tag is dropped inside `enqueueActionRefine`
            // (ADR-IOS-038): it must never teach the real action prompt.
            if tag != nil, originalAction != userManualTag {
                BackgroundSyncLogger.logDebug("[ManualTag] Step 2: enqueuing actionRefine original=\(originalAction) userTag=\(userManualTag)")
                let snapshot = ActionRefineSnapshot(
                    tagged: message, space: account.provider.contentKeySpace,
                    originalAction: originalAction, userManualTag: userManualTag
                )
                await BackfillAIQueue.shared.enqueueActionRefine(snapshot)
                BackgroundSyncLogger.logDebug("[ManualTag] Step 2: actionRefine enqueued")
            } else {
                BackgroundSyncLogger.logDebug("[ManualTag] Step 2: skipped actionRefine — tag=\(tag?.rawValue ?? "nil") original=\(originalAction) userTag=\(userManualTag)")
            }
        }
    }

    // MARK: - Reply-based Local Notification

    /// The notification for a reply-tagged `header`, nil when it is not important enough to ping. Its `userInfo` and
    /// its identifier name the email by `MessageHeader.notifiedEmail`; with none, they name no email.
    nonisolated static func replyRequest(for header: MessageHeader) -> UNNotificationRequest? {
        let signal = EmailNotificationBuilder.Signal(
            senderName: header.from,
            senderEmail: header.fromAddress,
            subject: header.subject,
            // Stored AI text, shown in the banner decoded from the row's entries.
            summaryBlurb: header.shown(header.summaryBlurb),
            actionTag: header.actionTag?.rawValue,
            reminderContent: header.shown(header.reminderContent),
            dueDate: header.reminderDate,
            dueTime: header.reminderTime
        )
        guard EmailNotificationBuilder.isImportant(signal) else { return nil }
        let email = header.notifiedEmail
        let content = UNMutableNotificationContent()
        EmailNotificationBuilder.fill(
            content, signal: signal,
            accountId: email?.accountId ?? "", messageId: email?.messageId ?? "",
            rfc822MessageId: email == nil ? nil : header.rfc822MessageId,
            observedUidValidity: header.observedUidValidity
        )
        let identifier = email.map {
            EmailNotificationBuilder.identifier(accountId: $0.accountId, messageId: $0.messageId)
        } ?? "reply_\(header.id)"
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    /// The order that never leaves an email with no notification (#1997): the older banner goes only once the new one
    /// is posted and recorded. A post that fails, a record that fails or is dropped, and a suspension anywhere in
    /// between all keep it.
    @MainActor
    static func postReplacingOlderBanner(
        post: () async throws -> Void, record: () async throws -> AIWriteOutcome,
        withdraw: () -> Void, removeOlder: () async -> Void
    ) async throws -> AIWriteOutcome {
        try await post()
        let outcome = try await record()
        switch outcome {
        case .written: await removeOlder()
        case .dropped: withdraw()
        }
        return outcome
    }

    /// Post an active local notification when a newly-processed message is
    /// reply-tagged (`EmailNotificationBuilder.isImportant`). Gate matches
    /// the NSE — reply is the single source of "important enough to ping".
    /// Reminder fields flesh out the body when present but do not drive the
    /// active/passive decision.
    ///
    /// Skips when the NSE has already notified for this message
    /// (`header.notified == true`).
    ///
    /// T4.V7 site 9: the header is RE-RESOLVED through `target` before the banner is
    /// built, and `notified` is stamped only inside the identity-verified guarded
    /// write. If identity moves between the `add` and the write, the banner already
    /// added carries the OLD message's payload — so we remove ONLY the exact request
    /// THIS call added (safe: it is the identifier this call created) and do NOT
    /// stamp. Stamping the impostor would suppress ITS own future notification.
    ///
    /// A row whose move into the inbox is pending names no email (`replyRequest`), so a tap only opens the app and
    /// the buttons change nothing (#2086).
    @MainActor
    private func postReplyNotificationIfNeeded(target: AIWriteTarget) async throws {
        guard let header = try await dbPool.read({ db in try target.resolveCurrentHeader(db: db) }),
              !header.notified,
              let request = Self.replyRequest(for: header) else { return }
        let notificationId = request.identifier

        let outcome = try await Self.postReplacingOlderBanner(
            post: { try await UNUserNotificationCenter.current().add(request) },
            record: {
                try await dbPool.write { db in
                    try AccountManager.aiGuardedHeaderWrite(db, target: target) { msg, db in
                        msg.notified = true
                        try msg.save(db)
                    }
                }
            },
            withdraw: {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationId])
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [notificationId])
            },
            removeOlder: {
                // The extension's banner keeps the push's system identifier, so it is found by content (#1997).
                guard let email = header.notifiedEmail else { return }
                await NotificationCleanupService.removeEmailBanners(naming: [email], keeping: notificationId)
            })
        if outcome == .dropped {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[AI] Reply notification dropped (identity moved) for \(target.headerId)")
            }
            return
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[AI] Posted reminder notification for \(target.headerId)")
        }
    }
}
