/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// PORT — v2final `TabMail/Services/AI/DraftSessionRegistry.swift` in full
/// (commit `d2f0c96a3`). The set of compose sessions the user currently has OPEN.
///
/// Background maintenance automatically garbage-collects chat turns (turns without
/// a draft, TTL sweeps, memory caps); it never deletes a draft (#1685). None of
/// those may delete an email's compose chat turns WHILE the user has that compose
/// on screen — that would silently drop its AI edit history, destroying authored
/// user bytes. Every automatic (non-user-initiated) deletion
/// site consults this registry and EXEMPTS active compose sessions. Explicit,
/// user-initiated destructive ops (discard, send, session-clear, account-cascade
/// delete) are NOT vetoed — the user asked for those.
///
/// 🚨 **CONSULTING THIS REGISTRY MEANS ASKING IT AT THE DELETION DECISION, NOT
/// BEFORE THE TRANSACTION.** A deletion site that reads `snapshot()` /
/// `activeComposeSessionIds()` once and then opens a write transaction has only a
/// STALE answer: a compose that calls `register` in between is invisible to it, and
/// the sweep deletes the turns the user is adding to. The draft clean-up did
/// exactly that until 2026-08-05, and so did all THREE of `ChatStore`'s consumers
/// (`enforceTurnBudgets` via `appendTurn`, `evictHistoryBeyondCapImpl`,
/// `evictComposeSessionsImpl`) until later the same day — the rule is a statement
/// about every consumer, so the census is
/// `rg -ln 'DraftSessionRegistry' TabMail/` (11 production files: this one, the two
/// stores with `DraftStoreServerGone`, the two producers, `ComposeView` and `ChatNewThreadView`, a new
/// email's chat in the chat view, `ChatNewEmailCover`, which gives that chat's mark back when the email
/// does not come back, `ComposeDraftKey`, which asks before a saved draft is opened again, and three that
/// use the upload wait below, `DynamicIslandChatButton`, `ComposeLeaveSave` and `AccountOperationSchedulingPolicy`). Use the snapshot as a cheap
/// first filter if you like, but re-ask `isActive(_:)` / `activeComposeSessionIds()`
/// INSIDE the write block — both are nonisolated synchronous `Mutex` reads precisely
/// so that is legal.
///
/// 🚨 **AND A LIVE RE-ASK IS STILL NOT SUFFICIENT BY ITSELF.** A `register` that
/// lands after a row/session has already been examined is invisible to every
/// per-row check, because that row's deletion is by then staged inside the open
/// transaction. So all five consumers ALSO record `registrationGeneration()` beside
/// their live read and re-check it as the LAST statement of their write scope,
/// throwing `ComposeRegisteredDuringEviction` to roll the deletions back. Rollback
/// SCOPE differs by consumer and is not interchangeable: the three pure-eviction
/// sweeps and `removeGoneFromServer` roll back their whole transaction, while `ChatStore.enforceTurnBudgets`
/// uses a SAVEPOINT because its caller's transaction also carries the user's
/// brand-new chat turn, which must survive.
///
/// REFCOUNTED: one id can be registered more than once, for example by a reply
/// opened again while the one taken away still saves its words. One compose
/// holds one mark (`ComposeLeaveSave.isMarkedOpen`). The per-email reply and forward keys
/// (`reply:{accountId}:{stableId}` / `forward:…`) are shared by every compose of
/// that email, but the app presents one compose at a time, and a compose whose
/// per-email row an Outbox row holds takes a key of its own
/// (`ComposeDraftKey.resolve`, which relies on that single binder). A plain `Set`
/// would collapse two registrations so the FIRST unregister exposes a still-open
/// compose. The refcount keeps the id protected until the LAST registration goes.
///
/// In-memory only. A missed `unregister` (SwiftUI does not guarantee `.onDisappear`)
/// over-RETAINS (the safe direction — chat turns are kept, never wrongly deleted) and
/// self-heals at launch: the dict starts empty, and at launch no compose is open,
/// so the next maintenance pass reclaims anything genuinely stale.
///
/// ⚠️ **THAT SENTENCE IS ABOUT A MISSED `unregister` ONLY — it is NOT a statement
/// that this registry has just one failure direction.** A missed `unregister` is
/// safe. A LATE `register` — one that lands after a deletion site sampled the
/// registry — is the opposite and is NOT safe: it reads as "no compose is open" and
/// the sweep deletes live authored bytes. That is why the rule above is about
/// *when* the registry is asked, not merely *that* it is asked.
///
/// SUBTRACT — this is the ONE file carried from the reference's draft-lineage
/// bucket. Its open set depends on nothing but `Synchronization`, so `DraftStoreStageAB`,
/// `DraftLineage`, `ComposeCloseState` and `ComposeGenerationCursor` do not arrive
/// with it. It stores a PLAIN `draftId`, never a generation-bearing key, because
/// the durable consumers (the `compose:<id>` / `demo:compose:<id>` sessions) read
/// the bare form.
///
/// Thread-safe (a `Mutex` from Synchronization, per the project rule over
/// `nonisolated(unsafe)`) so the nonisolated background-maintenance thread can read it.
final class DraftSessionRegistry: Sendable {
    static let shared = DraftSessionRegistry()
    private init() {}

    private struct State {
        /// draftId → open-view count. An id is "active" while its count > 0.
        var counts: [String: Int] = [:]
        /// Monotonic count of `register` calls, for deletion sites that need to ask
        /// *"did ANY compose open while I was working?"* rather than *"is this
        /// particular id open?"*. It lives in the same `Mutex` payload as `counts`
        /// so a registration and its generation bump are one atomic event — a
        /// reader can never observe the bump without the count, or vice versa.
        ///
        /// 🚨 **ONLY `register` BUMPS IT.** Not `unregister`, not any read. That is
        /// the difference between a bounded check and eviction starvation: a
        /// compose that is already open and untouched must not keep tripping later
        /// sweeps, or chat turns accumulate without bound while any compose is on
        /// screen. `&+` because wrapping after 2^64 registrations is still a
        /// CHANGE, which is all the check tests for.
        var registrations: UInt64 = 0
        /// `registrations` as each draft was last opened, kept when it closes.
        var lastOpened: [String: UInt64] = [:]
        /// The open drafts whose queued upload waits (ADR-IOS-126): an AI edit, or the unfinished email
        /// when the user leaves the app, is saved, and its upload queued, at once, but the queue sends
        /// it only when the user saves or closes. In memory only: the queued upload is on disk, so an app that ends meanwhile uploads it at
        /// the next launch, where nothing is held.
        var heldUploads: Set<String> = []
    }

    private let active = Mutex<State>(State())

    /// A compose opened. Increments the refcount.
    func register(_ draftId: String) {
        active.withLock {
            $0.counts[draftId, default: 0] += 1
            $0.registrations &+= 1
            $0.lastOpened[draftId] = $0.registrations
        }
    }

    /// Whether a compose opened this draft since `generation` (`registrationGeneration`), closed again or not.
    func wasOpened(_ draftId: String, since generation: UInt64) -> Bool {
        active.withLock { ($0.lastOpened[draftId] ?? 0) > generation }
    }

    /// A compose closed. Decrements the refcount; drops the id at zero. A spurious
    /// unregister for an id at zero is a no-op (never goes negative). The last close
    /// of a draft whose upload waited for it starts the queue.
    func unregister(_ draftId: String) {
        let uploads = active.withLock { state -> Bool in
            guard let count = state.counts[draftId] else { return false }
            guard count <= 1 else {
                state.counts[draftId] = count - 1
                return false
            }
            state.counts[draftId] = nil
            return state.heldUploads.remove(draftId) != nil
        }
        if uploads { Task { await AccountManager.shared.drainPendingQueue() } }
    }

    /// An AI edit, or the email the user leaves the app with, is about to be saved: the draft's upload waits until the user saves or closes it.
    /// Does nothing when the draft is no longer open, so an edit that lands after the close uploads.
    func holdUploadWhileOpen(_ draftId: String) {
        active.withLock { state in
            guard state.counts[draftId] != nil else { return }
            state.heldUploads.insert(draftId)
        }
    }

    /// The user saved the draft: nothing waits any more.
    func releaseUpload(_ draftId: String) {
        active.withLock { _ = $0.heldUploads.remove(draftId) }
    }

    /// Whether the queue leaves this draft's upload waiting.
    func isUploadHeld(_ draftId: String) -> Bool {
        active.withLock { $0.heldUploads.contains(draftId) }
    }

    /// Whether the user currently has this draftId open in any ComposeView.
    func isActive(_ draftId: String) -> Bool {
        active.withLock { ($0.counts[draftId] ?? 0) > 0 }
    }

    /// How many composes have this draftId open.
    func openCount(_ draftId: String) -> Int {
        active.withLock { $0.counts[draftId] ?? 0 }
    }

    /// Snapshot of the active draftIds (tests read it).
    func snapshot() -> Set<String> {
        active.withLock { Set($0.counts.keys) }
    }

    /// How many composes have EVER registered. Compare two readings: an unchanged
    /// value proves no compose opened in between, which is the only question a
    /// deletion site can still get wrong after it has re-asked `isActive` per row —
    /// a compose that registers AFTER its own row was examined is invisible to a
    /// per-row check, and a compose that is still OPENING has nothing in memory to
    /// re-save, so what it loses is authored bytes. A nonisolated synchronous
    /// `Mutex` read, cheap enough for the last statement inside a write transaction.
    func registrationGeneration() -> UInt64 {
        active.withLock { $0.registrations }
    }

    /// The `chatTurn` / `chatHistory` sessionId forms for every active compose
    /// draftId — both the plain `compose:<id>` and the demo-scoped
    /// `demo:compose:<id>` variants the eviction SQL / loops match. Used by the
    /// ChatStore eviction sites to exempt active compose sessions.
    func activeComposeSessionIds() -> Set<String> {
        active.withLock { state in
            let dict = state.counts
            var out = Set<String>()
            out.reserveCapacity(dict.count * 2)
            for id in dict.keys {
                out.insert("compose:\(id)")
                out.insert("demo:compose:\(id)")
            }
            return out
        }
    }
}

/// Thrown as the last statement of a background eviction's write scope when
/// `DraftSessionRegistry.registrationGeneration()` moved while that sweep was
/// running, so the deletions it had already staged are rolled back.
///
/// It lives beside the counter rather than inside one store because it is ONE
/// mechanism with FOUR users, and forking a second error type per store is how a
/// guard drifts apart: `DraftStore.deleteOrphanedComposeSessions` (whole transaction),
/// `ChatStore.enforceTurnBudgets` (a SAVEPOINT — its caller's transaction also
/// carries the user's brand-new turn, which must NOT roll back with the sweep),
/// `ChatStore.evictHistoryBeyondCapImpl` and `ChatStore.evictComposeSessionsImpl`
/// (whole transaction). Every one of them catches it and reports "evicted
/// nothing"; no caller above them ever sees it.
struct ComposeRegisteredDuringEviction: Error {}
