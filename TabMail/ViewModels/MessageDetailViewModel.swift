/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI

@Observable
@MainActor
final class MessageDetailViewModel {
    /// Sentinel prefix for a notification-tap open whose PROVIDER messageId has
    /// not yet been resolved to a composite header id. The deep-link handler
    /// pushes the detail view IMMEDIATELY (skeleton on screen) with
    /// `"\(notificationTapIdPrefix)<providerMessageId>"` instead of blocking
    /// navigation on the resolve ladder; the VM resolves it asynchronously
    /// (`resolveTapIfNeeded`) and rewrites `messageId` to the composite.
    /// Cannot collide with real composite ids — those start with an accountId.
    /// `nonisolated`: a plain immutable literal with no actor-dependent
    /// initialization, read by the nonisolated `notificationOpenId` routing seam
    /// as well as by main-actor callers.
    nonisolated static let notificationTapIdPrefix = "notifTap::"

    private(set) var messageId: String
    private(set) var message: MessageHeader? {
        didSet {
            if message?.id != oldValue?.id {
                dropOpenedFromThreadRows()
                if oldValue != nil, message != nil { reloadThread() }
            }
            refreshFolderRoles()
            #if DEBUG
            recordPublicationForTesting(.message)
            #endif
        }
    }
    private(set) var messageBody: MessageBody? {
        didSet {
            #if DEBUG
            recordPublicationForTesting(.messageBody)
            #endif
        }
    }
    private(set) var bodyReloadToken = 0
    var isLoading = true
    var error: String?
    var messageNotFound = false
    var threadMessages: [MessageHeader] = [] {
        didSet {
            refreshFolderRoles()
            #if DEBUG
            recordPublicationForTesting(.threadMessages)
            #endif
        }
    }
    /// The rows of the thread's emails that `threadMessages` leaves out as copies of one it shows
    /// (`ThreadDetection.related`), from the same load: another folder's or account's copy, the
    /// opened email's included. Shown nowhere; the chat acts on them with the email it shows.
    private(set) var threadCopies: [MessageHeader] = [] {
        didSet { refreshFolderRoles() }
    }
    /// The copies of the opened email the email screen's open has read (`noteOpenedCopies`).
    @ObservationIgnored private var notedOpenedCopyIds = Set<String>()

    /// Every row the chat loaded: the opened email, the thread's emails and their copies. A
    /// whole-chat action acts on exactly these, each by its own id, never on whatever else shares
    /// a Message-ID (ADR-IOS-068 D4).
    var chatRows: [MessageHeader] {
        (message.map { [$0] } ?? []) + threadMessages + threadCopies
    }

    /// What the AI queue has given up on, as this screen shows it: read again with an email it shows (`applyRefresh`).
    private(set) var givenUp = ActiveAIQueue.shared.givenUp

    /// The opened email is never also a thread row or copy, and the rows are the thread of
    /// the email that is opened now. Both hold through the `message` setter, whatever writes
    /// it: when the opened id changes, the new id leaves `threadCopies` and `threadMessages`
    /// at once (copies first, so every publication of `threadMessages` already sees rows
    /// without it), and when one opened email is replaced by another the setter queues the
    /// serialized thread reload (`reloadThread`), which rebuilds the rows from the new one in
    /// its display turn. A thread load never returns the email it starts from
    /// (`ThreadDetection.related`), so the email opened before comes back with that reload as a
    /// row or a copy whenever the load still finds it in the thread. The earlier/later split
    /// is relative to the opened email, so it is recomputed for every new one.
    private func dropOpenedFromThreadRows() {
        guard let openedId = message?.id else { return }
        if threadCopies.contains(where: { $0.id == openedId }) {
            threadCopies.removeAll { $0.id == openedId }
        }
        if threadMessages.contains(where: { $0.id == openedId }) {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ThreadDebug] opened email \(openedId.prefix(40)) left the thread rows")
            }
            threadMessages.removeAll { $0.id == openedId }
        }
        // The split is relative to the opened email, so it follows every new one, also one that
        // was a hidden copy or no row at all (a row on the same second moves to its other side).
        recomputeThreadSplit()
    }

    /// Guards against concurrent/duplicate `loadBody()` calls.
    /// `.task` and `.onAppear` both call `loadBody()` — the first caller wins.
    @ObservationIgnored private var loadBodyCalled = false

    /// Guards against concurrent/duplicate `markReadOnOpenIfNeeded()` calls.
    /// Independent of `loadBodyCalled` — mark-read must succeed even when
    /// body load is cancelled mid-DB-read.
    @ObservationIgnored private var markReadOnOpenCalled = false

    /// Guards against overlapping `retryLoad()` invocations. retryLoad
    /// unconditionally clears the single-shot latches above, so without this
    /// a double-tap on the Retry button (or a `.task` re-fire mid-retry)
    /// starts a second independent resolve ladder whose exhaustion can post
    /// `.notificationTapUnresolved` and pop the view even though the first
    /// invocation resolved. MainActor serializes accesses; retryLoad's
    /// `defer` releases it on every exit path.
    @ObservationIgnored private var retryInFlight = false

    /// Whether the owning MessageDetailView is currently on screen — set by
    /// its `.onAppear`/`.onDisappear`. Defaults to TRUE: the VM is presumed
    /// presented from init (it's constructed at push time, before the first
    /// `.onAppear` fires), and the existing exhaustion tests drive `loadBody`
    /// without any view mounted.
    ///
    /// Purpose: suppress the `.notificationTapUnresolved` pop post from a
    /// DISAPPEARED VM. Scenario: tap → VM₁ (sentinel S) ladder in flight →
    /// user navigates away (the `.task` is cancelled but the ladder await is
    /// not cancellation-aware; loadBody continues) → user re-taps the SAME
    /// notification → VM₂ for the IDENTICAL sentinel S resolves → VM₁'s
    /// abandoned ladder exhausts late and posts S →
    /// `shouldPopForUnresolvedTap(S, S)` passes on string equality — it
    /// cannot distinguish VM INSTANCES — and VM₂ is popped to the inbox while
    /// the user reads the message. Instance staleness is gated here instead.
    ///
    /// NOTE: this flag only covers NAVIGATION-away. Sheets/fullScreenCovers do
    /// NOT fire the presenting view's `onDisappear` — see
    /// `hasActivePresentation` below for that case.
    @ObservationIgnored var isViewVisible = true

    /// Whether ANY sheet/fullScreenCover of the owning MessageDetailView is
    /// currently presented — maintained by the view's single
    /// `.onChange(of: isAnyCoverPresented)`. Covers do NOT fire the presenting
    /// view's `onAppear`/`onDisappear`, so this flag is the only way the VM
    /// knows a cover is up. A `.notificationTapUnresolved` pop must NEVER tear
    /// down a view that has a live presentation on top: SwiftUI force-dismisses
    /// the presentation along with it — worst case yanking an OPEN COMPOSE
    /// DRAFT out from under the user (never-drop-user-intention). Imperative
    /// QuickLook (presented outside this view's tree by AttachmentListView) is
    /// covered separately by the global `PreviewFreezeGate.shared.isFrozen`
    /// check at the same gate.
    @ObservationIgnored var hasActivePresentation = false

    private let manager = AccountManager.shared
    private var dbPool: PrioritizedDatabase { _dbPoolOverride ?? AppDatabase.dbPool }

    /// Whether opening the message is a folder access (#1109, `SyncEngine.folderAccessed`).
    /// Always on in production; the test init leaves it off unless a test asks
    /// for it, because the access goes through the shared engine and database, not
    /// a test's own pool.
    private let accessesFolder: Bool

    /// Whether this screen loads the opened email's body. A chat shows no body: its bubbles show
    /// the emails' text messages, and its card has its own screen that loads the body when it
    /// opens. So a chat's view model (`loadsBody: false`) resolves the email, reads its thread and
    /// marks it read, and never reads, fetches or polls for the body (ios#1764).
    let loadsBody: Bool

    // Test seams — internal so @testable import can inject them
    @ObservationIgnored var _dbPoolOverride: PrioritizedDatabase?
    @ObservationIgnored var _fetchBodyOverride: ((MessageHeader) async throws -> Void)?
    /// Overrides for `resolveProviderTap`'s bounded poll (production defaults
    /// to `SyncConfig.notifTapStagedResolveWaitSeconds`/`notifTapStagedResolvePollMs`,
    /// i.e. 1.5s) so tests exercising a genuinely-exhausted ladder don't pay
    /// the full wait.
    @ObservationIgnored var _tapResolveWaitSecondsOverride: TimeInterval?
    @ObservationIgnored var _tapResolvePollMsOverride: Int?

    #if DEBUG
    /// Where a display reader has read the database and not yet published (#992).
    enum DisplayReadPoint {
        case threadScan, pollReread, markReadResolve
        /// The body poll's resolve when the opened row is missing before its tick's fetch (#1020).
        case pollTickResolve
        /// `loadBody`'s first header resolve, its resolve after `syncOriginalFolder`,
        /// and its post-fetch header re-read.
        case openResolve, openResolveAfterSync, openReread
        /// `refetchBody`'s header resolve and its post-fetch body read.
        case refetchResolve, refetchReread
        /// Inside every header resolve, between its database read and its look at the staged rows.
        case resolveStagedLook
    }
    /// Test seam: awaited at each `DisplayReadPoint`, so a test can hold a reader
    /// between its read and its publish while a newer write and refresh land.
    /// Same class as the ungated seams above: no input reaches the network, no
    /// production caller sets it.
    @ObservationIgnored var _displayReadHook: (@MainActor (DisplayReadPoint) async -> Void)?
    /// Test seam: called synchronously each time a thread scan is asked for, with the id of
    /// the opened email it starts from.
    @ObservationIgnored var _threadScanRequestHook: (@MainActor (String) -> Void)?
    /// Test seams: thread scans asked for while `_threadScanRequestHook` was set, and how many
    /// of them have ended (read and published, or skipped for a newer one). A test waits, with
    /// its own deadline, until the two match.
    @ObservationIgnored private(set) var threadScansAskedForTesting = 0
    @ObservationIgnored private(set) var threadScansEndedForTesting = 0

    /// A screen field a display publication assigns.
    enum DisplayField { case message, messageBody, threadMessages }
    /// Test seam: called synchronously on every assignment of a `DisplayField`,
    /// with the new value already in place, so a test sees every publication.
    @ObservationIgnored var _publicationHook: (@MainActor (DisplayField) -> Void)?
    /// Test seam: called synchronously INSIDE an action's read of its stored rows
    /// (`lookupChatRows`), between its folder fetch and its row fetch: the folder fetch has fixed
    /// the read's database snapshot, so a test can land a write, an overlay retire or an unstage
    /// within that read, before the rows are fetched, or throw to fail the read. Called on the
    /// read's thread, so it must not touch MainActor state. Debug builds only; no production
    /// caller sets it.
    @ObservationIgnored var _chatRowsReadHook: (@Sendable () throws -> Void)?
    /// The row changes held back while the screen is frozen, waiting for the release to replay them.
    var pendingRefreshIdsForTesting: Set<String> { pendingRefreshIds }
    /// How many times each field was assigned since init.
    @ObservationIgnored private(set) var publicationCountForTesting: [DisplayField: Int] = [:]
    /// How many times a display reader read again because a local change or an
    /// overlay change landed while it read.
    @ObservationIgnored private(set) var displayRereadCountForTesting = 0

    private func recordPublicationForTesting(_ field: DisplayField) {
        publicationCountForTesting[field, default: 0] += 1
        _publicationHook?(field)
    }
    #endif

    /// The resolved composite ID — may differ from `messageId` if the message was found
    /// via cross-folder fallback (e.g., after IMAP MOVE changed the UID).
    private var resolvedId: String { message?.id ?? messageId }

    @ObservationIgnored nonisolated(unsafe) private var aiUpdateObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var previewFreezeReleasedObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var nseMergeObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var messagesStagedObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var pointerMovesObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var movesRefusedObserver: NSObjectProtocol?
    /// The folder-reset stamp this view was opened under (ADR-IOS-115), taken
    /// as the view model is created: before any read of the rows it shows, so
    /// every row it holds was read after it. Never raised: a row the view
    /// re-reads after a reset of its folder only refuses, until it is reopened.
    let openStamp = FolderResetGeneration.current()

    /// The user's Unread taps up to this open: the screen's own marks as read leave an email with a
    /// later one alone (`UserUnread`, #1021).
    private let unreadTapsAtOpen = UserUnread.current()

    /// Each card's row as it was before this view's first pending move of it, kept from
    /// the move's recording until its queued move has run, so a refused move
    /// (`.messageMovesRefused`) puts the card back where it was.
    @ObservationIgnored private var preMoveRows: [String: MessageHeader] = [:]
    /// Poll task that checks for MessageBody in DB when body is missing.
    /// Catches cases where fetchBody succeeds but the ViewModel missed the read
    /// (e.g., lock contention caused a timeout, but a later retry wrote the body).
    	@ObservationIgnored nonisolated(unsafe) private var bodyPollTask: Task<Void, Never>?

    /// Test seam: has a body poll been started on this view model?
    ///
    /// Internal (not `private`) because `@testable import` cannot reach `private`
    /// members, and "no poll was started" is otherwise unobservable: a poll produces no
    /// synchronous effect, so an unwanted one would simply run in the background instead
    /// of failing a test. The oversized-metadata quarantine in `loadBody` depends on not
    /// starting one.
    ///
    /// (Its retry now goes through `_fetchBodyOverride` like every other fetch site, so an
    /// injected probe counts the poll's attempts too — but that is a wire oracle, not an
    /// answer to "was one started at all".)
    ///
    /// ⚠️ NOT `#if DEBUG`-gated, and that is a decision rather than an oversight. The same
    /// change gates `InboxViewModel.runSnippetBatchForTesting` (drives a network tier) and
    /// `StuckMessageDiagnostics.countForTesting` (interpolates a caller string into SQL) —
    /// the gate follows the HAZARD, not the `ForTesting` suffix. This seam and
    /// `cancelBodyPollForTesting` take no input, reach no network, and have no production
    /// caller, which puts them with the ~24 ungated seams already in the tree.
    var hasStartedBodyPollForTesting: Bool { bodyPollTask != nil }

    /// Test seam: stop a poll a test deliberately started.
    ///
    /// A poll that outlives its test is not inert — its 2s tick calls
    /// `manager.fetchBody` on the REAL `AccountManager`, so a leaked one reaches for the
    /// network from whatever test happens to be running next. `deinit` cancels it, but a
    /// test cannot control when the view model is released. Tests that exercise a poll
    /// on purpose (`refetchBody`'s trailing restart, the quarantine's poll-side gate)
    /// call this in `defer`.
    func cancelBodyPollForTesting() {
        bodyPollTask?.cancel()
        bodyPollTask = nil
    }

    /// True while pull-to-refresh is fetching a replacement. The previous body
    /// remains readable; concurrent adoption waits so the refresh has one stable
    /// visible baseline.
    @ObservationIgnored var isRefetchingBody = false

    /// Message IDs whose `.messageDataDidChange` notifications arrived while the
    /// global `PreviewFreezeGate` was active. `Set` coalesces duplicate ids so a
    /// burst of notifications during a preview replays as one refresh per id.
    /// Flushed by `flushPendingRefreshes()` when `.previewFreezeReleased` fires.
    @ObservationIgnored private var pendingRefreshIds: Set<String> = []

    /// Set when a wholesale thread-detection re-run must replay on
    /// `.previewFreezeReleased` (same contract as `pendingRefreshIds`): either
    /// `.nseMergeDidCommit` arrived while the `PreviewFreezeGate` was active,
    /// or an in-flight `loadThreadMessagesAsync` hit the frozen gate at its
    /// mutation site (its computed results are discarded, not applied — the
    /// replay recomputes from current DB state). A `Bool` (not a set): the
    /// reload is wholesale.
    @ObservationIgnored private var pendingThreadRefreshOnRelease = false

    /// Posts of `.mailPointersMoved` delivered while the `PreviewFreezeGate` was
    /// active, in post order (all of them: one can name a row an earlier one
    /// moved this view to; a post that names nothing is a no-op). Applied
    /// one post at a time on `.previewFreezeReleased`, so a chain (the
    /// placeholder replaced by the server's copy, then that copy moved) ends on
    /// the last row (same contract as `pendingRefreshIds`).
    @ObservationIgnored private var pendingMovesOnRelease: [MailPointerMoves] = []

    /// Cards whose move was refused (`.messageMovesRefused`) while the
    /// `PreviewFreezeGate` was active, each with its row before the move. Taken
    /// out of `preMoveRows` at the refusal (the queued move ends the card's pin
    /// right after it), put back on `.previewFreezeReleased` before the buffered
    /// pointer moves (same contract as `pendingRefreshIds`).
    @ObservationIgnored private var pendingRefusedOnRelease: [String: MessageHeader] = [:]

    /// Number of the newest `loadThreadMessagesAsync` scan asked for. A scan
    /// whose display turn starts after a newer one was queued is skipped: the
    /// newer scan reads later, inside its own turn, so it can only be as new.
    @ObservationIgnored private var threadLoadGeneration = 0

    /// One display read-and-publish at a time (tabmail-ios #992). Each reader
    /// that reads stored data for this screen and then publishes it does both
    /// inside one turn, so readers publish in the order they read and an older
    /// read can never land over a newer one. Before this, a thread scan that read
    /// a row before a save could finish after the per-row refresh that read it
    /// after the save, and put the old summary or reply back on screen.
    /// Server fetches stay outside the turns. First in, first out, the same
    /// pattern as ADR-IOS-104's `SyncEngine.oneSyncAtATime`.
    /// (`InboxViewModel.runReloadCoalesced` is not reused: it re-runs one
    /// reload, while these turns are different readers and each must run.)
    /// The work runs in the caller's task, so a cancelled caller's reads still
    /// throw `CancellationError` as before. A turn that publishes nothing simply
    /// ends. A turn must never wait for another turn inside `work` (deadlock);
    /// queueing one (`loadThreadMessagesAsync`) is fine.
    @ObservationIgnored private var displayTurnRunning = false
    @ObservationIgnored private var displayTurnWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG

    /// Test seams: how many readers wait for a display turn, and whether none
    /// runs or waits. Read-only, no input, no network, no production caller.
    var displayTurnWaitersForTesting: Int { displayTurnWaiters.count }
    var displayTurnIsIdleForTesting: Bool { !displayTurnRunning && displayTurnWaiters.isEmpty }
    #endif

    private func inDisplayTurn<T>(_ work: @MainActor () async -> T) async -> T {
        if displayTurnRunning {
            await withCheckedContinuation { displayTurnWaiters.append($0) }
        } else {
            displayTurnRunning = true
        }
        defer {
            if displayTurnWaiters.isEmpty {
                displayTurnRunning = false
            } else {
                displayTurnWaiters.removeFirst().resume()
            }
        }
        return await work()
    }

    /// Raised by every local change this view model paints itself (read, tag,
    /// in-place move, and a move's completion), so a display reader that took it
    /// before its database read can tell the screen changed under it and read
    /// again instead of publishing a snapshot older than the screen (#992).
    @ObservationIgnored private var localChangeEpoch = 0

    /// Runs a display reader's database read (and, in tests, its hold point) until
    /// one pass sees no local change and no overlay change. Called inside the
    /// reader's display turn, so the publish that follows is never older than a
    /// local change or a retired overlay (its write landed). Waits on nothing but
    /// the read itself.
    private func readUntilSettled<T>(_ read: () async throws -> T) async rethrows -> T {
        while true {
            let epoch = localChangeEpoch
            let overlay = manager.overlayGeneration
            let value = try await read()
            if epoch == localChangeEpoch && overlay == manager.overlayGeneration { return value }
            #if DEBUG
            displayRereadCountForTesting += 1
            #endif
        }
    }

    /// Bubble ids the user moved IN PLACE via `updateThreadMessageFolder`
    /// (archive/delete/move keeps the card visible showing its new location
    /// at ACTION time). The pin window is EXACTLY the move OPERATION's
    /// lifetime: set when the in-place mutation happens, removed by
    /// `completeLocalMove` when that op's `enqueueWrite` continuation runs
    /// (the optimistic local DB write has landed). While pinned, reloads
    /// carry the local folder fields (and re-append the card if the fresh
    /// query already excludes it); once un-pinned, the DB is authoritative —
    /// a trashed card drops as on a fresh open, an undone card heals, a
    /// UID-re-keyed row appears only under its new id. Two earlier keyings
    /// were tried and abandoned (ADR-IOS-049 rounds 4–8): view-lifetime
    /// (permanent duplicates under UID re-key, unhealable undo) and
    /// overlay-entry lifetime (the overlay coalesces ONE entry per id, so a
    /// sibling op's drain ended the window early and an undo's own entry
    /// extended it). A REFCOUNT, not a Set: two OVERLAPPING move ops on the
    /// SAME bubble (archive, then delete of the still-visible card) each
    /// pin/un-pin independently — a Set collapsed them, so the first op's
    /// completion ended the window while the second move was still queued.
    @ObservationIgnored private var localMovePins: [String: Int] = [:]

    /// Provider messageId of a notification tap that hasn't resolved to a
    /// composite header id yet (set iff `init` received the sentinel-prefixed
    /// id and the staged snapshot didn't match). Cleared by
    /// `resolveTapIfNeeded` when the ladder resolves and `messageId` is
    /// rewritten to the composite.
    @ObservationIgnored private var pendingProviderTapId: String?
    /// The account the pending notification tap belongs to, decoded from the
    /// sentinel (`notifTap::<accountId>::<providerId>`). Disambiguates the
    /// resolve when the same provider id (an IMAP UID) exists in more than one
    /// account. `nil` for legacy sentinels (`notifTap::<providerId>`) → every
    /// tap tier FAILS CLOSED (no messageId-only global match), so the ladder
    /// exhausts and the tap pops back to the inbox.
    @ObservationIgnored private var pendingTapAccountId: String?
    /// Single-flight resolve for `pendingProviderTapId` — UNSTRUCTURED so a
    /// cancelled `loadBody` (deep-link nav churn cancels `.task`) doesn't kill
    /// the resolve; `markReadOnOpenIfNeeded` awaits the same task.
    @ObservationIgnored private var tapResolveTask: Task<String?, Never>?

    /// Decode a notification-tap sentinel payload (everything after
    /// `notificationTapIdPrefix`) into `(accountId?, providerId)`. New shape is
    /// `<accountId>::<providerId>`; `accountId` is `:`-free (MessageIdentity
    /// contract) so the FIRST `::` is the unambiguous boundary. A payload with
    /// no interior `::` is a legacy account-less sentinel → `(nil, payload)`.
    static func decodeTapSentinel(_ payload: String) -> (accountId: String?, providerId: String) {
        if let sep = payload.range(of: "::") {
            return (String(payload[payload.startIndex..<sep.lowerBound]),
                    String(payload[sep.upperBound...]))
        }
        return (nil, payload)
    }

    /// Pure pop-decision for MailNavigationView's `.notificationTapUnresolved`
    /// handler: pop back to the inbox ONLY when the unresolved id (posted by
    /// the VM whose resolve ladder exhausted) still matches the
    /// currently-pushed message. A stale VM firing late (the user already
    /// navigated elsewhere), a missing selection, or a malformed post must
    /// never pop an unrelated open. Extracted from the `.onReceive` guard so
    /// the decision is unit-testable (audit finding B3 — zero coverage).
    nonisolated static func shouldPopForUnresolvedTap(postedId: String?, selectedId: String?) -> Bool {
        guard let postedId, let selectedId else { return false }
        return postedId == selectedId
    }

    /// Pure decision for MailNavigationView's selection change: an id held for one open (the
    /// email a notification tap opened, highlighted; the email the inbox's Reply tag opened, its
    /// request) stays only while that open is the selection. Any other selection ends it, so a
    /// later inbox open of the same email lands as an ordinary open.
    nonisolated static func keptAfterSelecting(_ selectedId: String?, held: String?) -> String? {
        selectedId == held ? held : nil
    }

    /// Pure routing decision for a notification message deep-link tap: the id
    /// `MailNavigationView` opens. A staged row matches ONLY when the tap
    /// carries an accountId and that row belongs to it — a nil accountId
    /// (legacy tray payload, bare watchdog fallback, an old build's
    /// reminder) must never take the global messageId-only fast path,
    /// because a provider id is not globally unique (an IMAP UID is a
    /// per-mailbox small integer) and the opened row is what
    /// `markReadOnOpenIfNeeded` durably marks read. A refused/absent staged
    /// match falls through to the sentinel, whose ladder re-checks (and itself
    /// fails closed on a nil accountId), so the tap ends at the inbox rather
    /// than on another account's message. Extracted so the nav layer's decision
    /// is unit-testable without a live View.
    ///
    /// A tap that names a Message-ID never takes the staged row's id: another email can still be stored under it
    /// (an inbox the server numbered anew), so the page needs the Message-ID, which goes with the sentinel. Its
    /// first frame shows the staged email all the same (`seedAtInit`).
    nonisolated static func notificationOpenId(
        messageId: String,
        accountId: String?,
        rfc822MessageId: String? = nil,
        stagedRows: [StagedInboxRow]
    ) -> String {
        let stagedComposite = stagedRows.first {
            $0.messageId == messageId && accountId != nil && $0.accountId == accountId
        }?.headerId
        if let stagedComposite, MessageIdentity.comparableRfc822Identity(rfc822MessageId) == nil { return stagedComposite }
        // Sentinel carries accountId so the async resolve ladder stays
        // account-scoped: `notifTap::<accountId>::<providerId>` (accountId is
        // `:`-free per MessageIdentity, so the first `::` is the boundary).
        // Legacy shape `notifTap::<providerId>` when accountId is absent.
        let sentinelPayload = accountId.map { "\($0)::\(messageId)" } ?? messageId
        return notificationTapIdPrefix + sentinelPayload
    }

    /// Whether the email with the Message-ID `found`, under a notification's provider id, is the notified one, as the
    /// opened view checks it (`openAdmits`). An older notification names no Message-ID and admits any.
    nonisolated static func tapAdmits(_ found: String?, notified: String?) -> Bool {
        guard let notified = MessageIdentity.comparableRfc822Identity(notified) else { return true }
        return MessageIdentity.comparableRfc822Identity(found) == notified
    }

    /// The Message-ID a notification tap named (`openIdentity`), nil for an older notification.
    private var tappedRfc822MessageId: String? {
        guard case .rfc822(let id)? = openIdentity?.witness else { return nil }
        return id
    }

    /// Whether a notification tap made this open: it may show its own staged row (`seedFromStagedPublish`), and marks
    /// read only after it read the stored one (`markReadOnOpenIfNeeded`).
    @ObservationIgnored private var openedByTap = false

    /// 🚨 THE OPENING GESTURE'S CONTENT WITNESS — what the caller PROVED it was
    /// opening, carried across the navigation push so this VM's own re-resolve
    /// cannot silently target a different message.
    ///
    /// THE GAP IT CLOSES. `SearchView.openResult` proves a tapped local result
    /// still names the message its row rendered
    /// (`resolveLocalResultHeaderId`, `IOS-SEARCH-001`) — and then appends only
    /// the composite ADDRESS to the navigation path. This VM re-resolves that
    /// address by primary key, and `markReadOnOpenIfNeeded` durably marks
    /// whatever it finds read (its own single-shot latch exists so mark-read
    /// "must succeed even when body load is cancelled mid-DB-read", i.e. it is
    /// deliberately independent of the body path's timing). Between the tap-time
    /// proof and that resolve the address can be re-seated — the UIDVALIDITY
    /// reset reaction purges and resyncs the folder, and the sync merge can seat
    /// a different message at a canonical address too — so the proof is taken and
    /// then thrown away. That is a durable mutation on a message the user was
    /// never shown: C3 misattribution, and nothing recovers a mark-read the user
    /// never asked for, because by construction they were shown a different
    /// message's row text and have no reason to notice.
    ///
    /// Gates the open itself (`openAdmits`, tabmail-ios #1171): a proven mismatch
    /// shows the open as gone (`refuseOpen`), also on Retry, and publishes no
    /// header, body or thread for the replacement. Showing it would present
    /// another email as the result the user tapped, and in a chat its thread's
    /// automatic effects (members and copies marked read, summaries) would run on
    /// that other thread. The mark-read is the sole durable mutation this view
    /// performs WITHOUT a user gesture, so it checks the same witness. Every
    /// other action in this view (archive, flag, move, reply) is a fresh gesture
    /// on the row the user is looking at, not a re-resolution of a discarded proof.
    ///
    /// `nil` — no witness, or an opener that has none to give — keeps today's
    /// behaviour exactly; see `ExpectedMessageIdentity` for why that population
    /// must fail open.
    /// Set at init from the opener; a re-read refusal (`rereadAdmits`) sets it to
    /// the shown email's witness, so Retry and the mark-read refuse the other
    /// email as a witnessed open's do (#1507). Like any witnessed open, Retry still
    /// opens a row with no Message-ID against a Message-ID witness; only its
    /// mark-read is refused (`openAdmits`, IOS-SEARCH-003).
    private var openIdentity: ExpectedMessageIdentity?

    /// Whether `header` may receive this open's durable mark-read. True whenever
    /// no witness was carried (fail open, by design) or the witness still agrees.
    private func markReadPermitted(for header: MessageHeader) -> Bool {
        guard let openIdentity else { return true }
        if openIdentity.matches(header) { return true }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] mark-read REFUSED for \(header.id.prefix(40)): the row at this address is not the message the opening gesture proved (C3)")
        }
        return false
    }

    /// Whether `header` may be shown as this open (tabmail-ios #1171). False only on
    /// a PROVEN different message: a different Message-ID, or a different proven
    /// address epoch (`ExpectedMessageIdentity.matches`). A row with no Message-ID of
    /// its own against a Message-ID witness proves nothing, so it still opens and
    /// only its mark-read is refused (`markReadPermitted`, `IOS-SEARCH-003`).
    private func openAdmits(_ header: MessageHeader) -> Bool {
        guard let openIdentity, !openIdentity.matches(header) else { return true }
        if case .rfc822 = openIdentity.witness,
           MessageIdentity.comparableRfc822Identity(header.rfc822MessageId) == nil {
            return true
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] open REFUSED \(header.id.prefix(40)): the row at this address is a different message than the opening gesture proved (C3)")
        }
        return false
    }

    /// Set once this open met a proven mismatch (`refuseOpen`). Every later
    /// publish of the opened header, its body or its thread checks it, so nothing
    /// brings the replacement back; `retryLoad` clears it to check again.
    @ObservationIgnored private var openRefused = false

    /// Show the open as gone (tabmail-ios #1171): the row at the opened address
    /// is another email (a UIDVALIDITY reset re-seated the address between the
    /// tap's proof and this read). Clears the header, body and thread, so a chat
    /// has no members and none of its automatic thread effects (mark-read of
    /// members and copies, summaries) run for the replacement's thread.
    private func refuseOpen() {
        openRefused = true
        showGone()
    }

    /// What the body poll's tick decided about an opened row missing before its fetch (#1020).
    private enum MissingRowAtTick {
        /// A failed read, or the view moved on while it read: decide nothing this tick.
        case undecided
        /// Shown gone or refused: the poll ends.
        case ended
        /// A copy elsewhere was admitted: the next tick's header recovery opens it.
        case copyToRecover
        /// The resolve found a row under the opened id itself (staged): fetch as before.
        case sameRow
    }

    /// Show the opened email as gone, the app's "Message Not Found" state (tabmail-ios #1020):
    /// a re-read found no row for it (deleted on the server, or moved before the move's new
    /// address reached this view). Clears the header, body and thread and ends the body poll.
    /// Unlike `refuseOpen` it sets no latch: a move posted later opens the email again at its
    /// new address (`applyPointerMoves`), and Retry or pull-to-refresh reads it again.
    private func showGone() {
        threadLoadGeneration += 1
        bodyPollTask?.cancel()
        message = nil
        messageBody = nil
        threadMessages = []
        threadCopies = []
        isLoading = false
        messageNotFound = true
    }

    init(
        messageId: String,
        expectedRfc822MessageId: String? = nil,
        expectedObservedUidValidity: Int? = nil,
        loadsBody: Bool = true
    ) {
        self.messageId = messageId
        self.accessesFolder = true
        self.loadsBody = loadsBody
        self.openIdentity = ExpectedMessageIdentity(
            capturedRfc822MessageId: expectedRfc822MessageId,
            capturedObservedUidValidity: expectedObservedUidValidity)
        // ZERO-I/O init (2026-07-03): seed only from the in-memory staged
        // snapshot. This init runs ON THE MAIN ACTOR at tap → view
        // construction, and the previous sync `dbPool.read` here is unbounded
        // under I/O pressure (page faults queue behind whatever the disk is
        // doing — measured ~4.3s MAIN THREAD STALL under an in-flight merge
        // fsync, boot_logs 6). Durable resolution is loadBody's async chain
        // (PK → cross-folder → server-sync fallback), which populates
        // `message` moments later; the view shows the loading skeleton until
        // then. `markReadOnOpenIfNeeded` has its own async resolve fallback,
        // and the optimistic overlay (`applyOverlay` on every resolve) keeps
        // a just-toggled isRead correct across the async gap.
        seedAtInit()
        startAIUpdateListener()
        startPreviewFreezeReleasedListener()
        startNSEMergeCommitListener()
        startMessagesStagedListener()
        startPointerMovesListener()
        startMovesRefusedListener()
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] VM.init vm=\(ObjectIdentifier(self)) msgId=\(messageId.prefix(40))")
        }
    }

    /// Test-only init that accepts a DatabasePool override and fetch closure.
    /// Must be set before `loadBody()` accesses `dbPool`.
    ///
    /// `observeNotifications` is opt-in (default OFF) so pre-existing
    /// test-init consumers keep their notification-free behavior: with it on,
    /// any cross-suite `.nseMergeDidCommit` (NSE merge tests post `object:
    /// nil` from real merges) would trigger wholesale thread reloads against
    /// the test's seeded state. Tests exercising the merge-commit / refresh
    /// paths pass true — the flag registers ALL of the production init's
    /// listeners (AI-update, freeze-release, merge-commit, staged, pointer
    /// moves) because they form
    /// one contract: a merge-commit buffered while the global gate is frozen
    /// needs the release listener to replay, and the AI-update listener's
    /// `applyRefresh` shares the preserve/freeze machinery under test.
    ///
    /// `accessesFolder` is opt-in (default OFF) for the same reason: the folder
    /// access (#1109) writes the follow mark and starts a catch-up through the
    /// shared engine and database, so a test that reads a private pool would
    /// mark and sync folders of whatever database is installed at that moment.
    init(
        messageId: String,
        dbPool: DatabasePool,
        fetchBodyOverride: @escaping (MessageHeader) async throws -> Void,
        observeNotifications: Bool = false,
        accessesFolder: Bool = false,
        expectedRfc822MessageId: String? = nil,
        expectedObservedUidValidity: Int? = nil,
        loadsBody: Bool = true
    ) {
        self._dbPoolOverride = PrioritizedDatabase(pool: dbPool)
        self._fetchBodyOverride = fetchBodyOverride
        self.accessesFolder = accessesFolder
        self.loadsBody = loadsBody
        self.messageId = messageId
        self.openIdentity = ExpectedMessageIdentity(
            capturedRfc822MessageId: expectedRfc822MessageId,
            capturedObservedUidValidity: expectedObservedUidValidity)
        seedAtInit()
        if observeNotifications {
            startAIUpdateListener()
            startPreviewFreezeReleasedListener()
            startNSEMergeCommitListener()
            startMessagesStagedListener()
            startPointerMovesListener()
            startMovesRefusedListener()
        }
    }

    /// Zero-I/O init seed, shared by both inits. Handles the two id shapes:
    /// - Sentinel-prefixed notification tap (`notifTap::<providerId>`): match
    ///   the staged snapshot by PROVIDER id — a fresh push usually hits here
    ///   (the NSE staged it before notifying) and resolves instantly; a miss
    ///   leaves `pendingProviderTapId` for the async ladder.
    /// - Composite header id: match the staged snapshot as before.
    private func seedAtInit() {
        if messageId.hasPrefix(Self.notificationTapIdPrefix) {
            let payload = String(messageId.dropFirst(Self.notificationTapIdPrefix.count))
            let (tapAccountId, providerId) = Self.decodeTapSentinel(payload)
            let tapped = tappedRfc822MessageId
            openedByTap = true
            // Fail closed on a nil sentinel account (legacy shape): this seed
            // becomes `self.message`, which `markReadOnOpenIfNeeded` can
            // durably mark read, so a global messageId-only match could
            // mark-read ANOTHER account's row. A miss leaves the tap pending
            // for the (equally account-scoped) ladder → pop to inbox.
            let stagedRow = NSEDataBridge.latestStagedRows.withLock { rows in
                rows.first {
                    $0.messageId == providerId && tapAccountId != nil && $0.accountId == tapAccountId
                        && Self.tapAdmits($0.rfc822MessageId, notified: tapped)
                }
            }
            if var m = stagedRow?.toMessageHeader() {
                applyOverlay(to: &m)
                self.message = m
                self.messageId = m.id
            } else {
                self.pendingProviderTapId = providerId
                self.pendingTapAccountId = tapAccountId
            }
        } else if openIdentity == nil, var m = stagedRowFallback(compositeId: messageId, exactOnly: true) {
            // A witnessed open (search) seeds nothing from the staged snapshot: its
            // copy can differ from the durable row, and the mark-read fast path marks
            // by id. Its durable row resolves in `loadBody`, through `openAdmits`.
            // exactOnly: this seed becomes `self.message`, which
            // markReadOnOpenIfNeeded can durably mark read BEFORE loadBody
            // re-resolves — never seed it from a folder-blind fuzzy match.
            applyOverlay(to: &m)
            self.message = m
        }
    }

    /// Resolve a pending notification-tap provider id to a composite header id
    /// and rewrite `messageId`. Returns false only when the full ladder
    /// (indexed durable read → bounded staged/durable poll → merge fallback)
    /// exhausts — the message is genuinely gone. Single-flight: concurrent
    /// callers (`loadBody`, `markReadOnOpenIfNeeded`) share one ladder run.
    /// No-op (true) when nothing is pending.
    private func resolveTapIfNeeded() async -> Bool {
        guard let providerId = pendingProviderTapId else { return true }
        let accountId = pendingTapAccountId
        let task: Task<String?, Never>
        if let existing = tapResolveTask {
            task = existing
        } else {
            let waitSeconds = _tapResolveWaitSecondsOverride ?? SyncConfig.notifTapStagedResolveWaitSeconds
            let pollMs = _tapResolvePollMsOverride ?? SyncConfig.notifTapStagedResolvePollMs
            let tapped = tappedRfc822MessageId
            let t = Task {
                await Self.resolveProviderTap(
                    providerId, accountId: accountId, rfc822MessageId: tapped, waitSeconds: waitSeconds, pollMs: pollMs)
            }
            tapResolveTask = t
            task = t
        }
        let composite = await task.value
        // Seeded elsewhere while the ladder ran (`seedFromStagedPublish` cleared
        // the pending state and rewrote `messageId`)? Then the open is already
        // resolved — a nil ladder result must NOT flip it to Not-Found.
        guard pendingProviderTapId != nil else { return true }
        guard let composite else { return false }
        self.messageId = composite
        self.pendingProviderTapId = nil
        return true
    }

    /// The notification-tap resolve ladder (moved from
    /// `MailNavigationView.handleNotificationDeepLink`, which now pushes the
    /// detail view IMMEDIATELY instead of blocking navigation on this — the
    /// skeleton is on screen while it runs). The push payload's `messageId` is
    /// the PROVIDER id (Gmail id / Graph id / IMAP UID), not the composite
    /// `MessageHeader.id`. Scoped to `isInInbox=true` — the tap always means
    /// "open the inbox row".
    ///
    /// Tiers (marks preserved from the old handler for log continuity):
    /// 1. staged snapshot (in-memory, instant),
    /// 2. durable indexed lookup (rawPool — PrioritizedDatabase.read would run
    ///    the read-through staging merge first, re-introducing the wait),
    /// 2.5 bounded re-poll of both (a foreground-return tap races the
    ///    tap-kicked merge's snapshot publish by ~100ms — and the
    ///    `.messagesStaged` seed observer covers the open independently the
    ///    instant the publish lands, so this poll is defense, not the gate),
    /// 3. merge fallback (rare — no merge in flight ever read staging),
    /// 4. the email's Message-ID, once, when no email under the number is the notified one: a move gives it another
    ///    number (IMAP, Outlook), and an inbox numbered anew gives its old one to another email. Last, because
    ///    another inbox email can carry the same Message-ID while the notified one is still arriving.
    ///
    /// NO staging-FILE tier here (removed 2026-07-07): a direct file read
    /// resolves the id BEFORE the merge publishes the in-memory snapshot, so
    /// every downstream snapshot consumer (header seed, mark-read, staged body)
    /// then misses — racing the publish starves the reveal. Consumers read the
    /// snapshot; the merge is its only publisher (ADR-IOS-049).
    nonisolated static func resolveProviderTap(
        _ providerId: String,
        accountId: String? = nil,
        rfc822MessageId: String? = nil,
        waitSeconds: TimeInterval = SyncConfig.notifTapStagedResolveWaitSeconds,
        pollMs: Int = SyncConfig.notifTapStagedResolvePollMs
    ) async -> String? {
        let t0 = CFAbsoluteTimeGetCurrent()
        func mark(_ tier: String, hit: Bool) {
            BootProfiler.mark("notifTap: resolved via \(tier) in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))ms (hit=\(hit))")
        }
        // accountId disambiguates the same provider id (an IMAP UID is a
        // per-mailbox small integer → COLLIDES across accounts) so account A's
        // push never opens account B's message. A `nil` accountId (legacy tray,
        // bare watchdog fallback, a reminder from an old build) must FAIL CLOSED —
        // a messageId-only global match could open + durably mark-read the wrong
        // account's row. The tap then pops to inbox (UID sweep).
        guard let accountId else { return nil }
        func stagedMatch() -> String? {
            NSEDataBridge.latestStagedRows.withLock { rows in
                rows.first {
                    $0.messageId == providerId && $0.accountId == accountId
                        && tapAdmits($0.rfc822MessageId, notified: rfc822MessageId)
                }?.headerId
            }
        }
        @Sendable func durableMatch(_ db: Database) throws -> String? {
            let request = MessageHeader
                .filter(Column("messageId") == providerId && Column("isInInbox") == true)
                .filter(Column("accountId") == accountId)
            // R16-F1 folder-native guard (sibling of
            // `NotificationActionRouter.resolveDurableInboxHeader`'s): a bare
            // inbox address match can be a DIFFERENT message optimistically
            // moved INTO the inbox at a coinciding UID.
            // `AccountManager.optimisticMoveToFolder` rewrites
            // folderId/folderPath/isInInbox to the destination but KEEPS the
            // source folder's primary key, so such a row claims inbox
            // membership while carrying the source folder's UID. The tap's true
            // target is folder-native by NSE construction; a non-native match
            // would open the WRONG message AND queue a durable mark-read
            // against it (`markReadOnOpenIfNeeded` acts on whatever this
            // resolves). Asserted through `MessageIdentity.headerId` itself so
            // the key format has exactly one definition.
            //
            // The staged tier above needs no guard: staged rows are NSE-built
            // and `StagedInboxRow.headerId` derives from that row's OWN
            // account/folder/message id, so it is folder-native by construction.
            //
            // No `fetchOne`: an impostor must not be able to occupy the one row
            // a LIMIT would return. Cardinality is bounded by the account's
            // folder count; `messageHeader_accountId_messageId` covers it.
            return try request.fetchAll(db).first { row in
                row.id == MessageIdentity.headerId(
                    accountId: row.accountId,
                    folderPath: row.folderPath,
                    messageId: row.messageId
                ) && tapAdmits(row.rfc822MessageId, notified: rfc822MessageId)
            }?.id
        }
        if let id = stagedMatch() { mark("staged", hit: true); return id }
        if let id = (try? await AppDatabase.rawPool.read(durableMatch)) ?? nil {
            mark("durable", hit: true)
            return id
        }
        let deadline = CFAbsoluteTimeGetCurrent() + waitSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            try? await Task.sleep(for: .milliseconds(pollMs))
            if let id = stagedMatch() { mark("stagedWait", hit: true); return id }
            if let id = (try? await AppDatabase.rawPool.read(durableMatch)) ?? nil {
                mark("stagedWait", hit: true)
                return id
            }
        }
        await NSEDataBridge.mergeNSEStagingData()
        if let id = (try? await AppDatabase.dbPool.read(durableMatch)) ?? nil {
            mark("mergeFallback", hit: true)
            return id
        }
        guard let moved = MessageIdentity.comparableRfc822Identity(rfc822MessageId) else {
            mark("mergeFallback", hit: false)
            return nil
        }
        let id = (try? await AppDatabase.rawPool.read { db in
            try inboxEmailId(rfc822MessageId: moved, accountId: accountId, db: db)
        }) ?? nil
        mark("messageId", hit: id != nil)
        return id
    }

    /// The one inbox email of the account with this Message-ID; nil for none, and for several, where any pick would be
    /// a guess.
    nonisolated static func inboxEmailId(rfc822MessageId: String, accountId: String, db: Database) throws -> String? {
        let ids = try String.fetchAll(db, sql: inboxEmailIdSQL, arguments: [rfc822MessageId, accountId])
        return ids.count == 1 ? ids.first : nil
    }

    /// `INDEXED BY`: `ChatStore.findByStableIdSQL`'s, which also takes emails outside the inbox and picks one of several.
    nonisolated static let inboxEmailIdSQL = """
        SELECT id FROM messageHeader INDEXED BY messageHeader_rfc822MessageId
        WHERE rfc822MessageId = ? AND accountId = ? AND isInInbox = 1
        LIMIT 2
        """

    deinit {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] VM.deinit vm=\(ObjectIdentifier(self))")
        }
        if let obs = aiUpdateObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = previewFreezeReleasedObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = nseMergeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = messagesStagedObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = pointerMovesObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = movesRefusedObserver { NotificationCenter.default.removeObserver(obs) }
        bodyPollTask?.cancel()
    }

    #if DEBUG
    /// Test seam: seed `message` directly. `init` is zero-I/O (staged snapshot
    /// only), so move/read tests that need a focused message set it here
    /// instead of driving the full async `loadBody` resolve.
    func _testSeedMessage(_ msg: MessageHeader) {
        self.message = msg
    }

    /// Test seam: seed `threadCopies` (a thread load's copies) directly.
    func _testSeedThreadCopies(_ copies: [MessageHeader]) {
        self.threadCopies = copies
    }
    #endif

    /// Listen for AI processing completion and refresh the message in-place.
    /// Ensures SummaryBubbleView updates from "Analyzing..." to actual content
    /// when the background AI task (probe or LLM) finishes writing to DB.
    private func startAIUpdateListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .messageDataDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, let updatedId = notification.object as? String else { return }
            Task { @MainActor in
                // Preview freeze: while the QL PDF preview is on screen, don't mutate
                // observable state (would cascade through MessageCardView → QL).
                // Buffer the id; release will replay via `flushPendingRefreshesIfNeeded`.
                if PreviewFreezeGate.shared.isFrozen {
                    self.pendingRefreshIds.insert(updatedId)
                    return
                }
                await self.applyRefresh(for: updatedId)
            }
        }
        aiUpdateObserver = obs
    }

    /// Re-reads the thread's emails, as a merge commit does. The chat calls it when a sent reply's
    /// Sent copy is in the database, so the copy joins the chat (`ChatUnsentReply`); the chat does
    /// not observe the database. Same preview-freeze buffering as the merge listener.
    func reloadThread() {
        if PreviewFreezeGate.shared.isFrozen {
            pendingThreadRefreshOnRelease = true
            return
        }
        loadThreadMessagesAsync()
    }

    /// Listen for the NSE merge committing staged rows to GRDB. A quick-rendered
    /// open (ADR-IOS-049: header/body synthesized from the in-memory staged
    /// snapshot) ran thread detection BEFORE the merge wrote the header +
    /// reference-junction rows, so related messages came up empty — they simply
    /// weren't queryable yet. When the merge lands (phase-1 surface and
    /// end-of-merge), re-run thread detection so the related-message bubbles
    /// appear (the focused header is deliberately NOT re-read here — see
    /// `refreshAfterMergeCommit`). Bounded: at most two posts per merge wake,
    /// and merges only run on push/foreground/boot.
    private func startNSEMergeCommitListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .nseMergeDidCommit,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Preview freeze: same buffering contract as the
                // `.messageDataDidChange` observer — replay on release.
                if PreviewFreezeGate.shared.isFrozen {
                    self.pendingThreadRefreshOnRelease = true
                    return
                }
                self.refreshAfterMergeCommit()
            }
        }
        nseMergeObserver = obs
    }

    /// The merge-commit refresh: re-run thread detection against the rows the
    /// merge just made queryable. Deliberately does NOT re-read the focused
    /// header: phase-1 writes header-ONLY rows (AI fields nil, ADR-IOS-047),
    /// so an `applyRefresh` here would REGRESS a staged-synthesized `message`
    /// that already carries the NSE's summary/action tag — the summary bubble
    /// would flash back to "Analyzing…" until phase 2 lands. AI-field updates
    /// reach the open view via the existing `.messageDataDidChange` observer.
    @MainActor
    private func refreshAfterMergeCommit() {
        // Body catch-up (boot_logs 8, 2026-07-05): a notification-tap open whose
        // loadBody got cancelled defers body-load to `startBodyPoll`, whose entry
        // fast-paths (durable read + staged snapshot) can BOTH miss when a FAST
        // merge writes the body and drains staging in the narrow window between
        // the poll's entry check and the body commit — stranding the body on the
        // fixed 2s poll cadence (measured ~2.6s open-lag: body durable at +…960ms
        // but not shown until the +…989ms poll tick). This end-of-merge signal
        // fires the instant the merge makes the body durable, so adopt it NOW,
        // event-driven. Body-only (never the header — see this method's doc
        // above): a nil → content transition is additive and cannot regress the
        // staged-synthesized AI fields. `adoptReadyBody` owns the adoption
        // invariants at its post-await mutation site (body still missing, not mid
        // pull-to-refresh) and re-runs no thread detection — the tail
        // `loadThreadMessagesAsync()` below is the SINGLE scan for this post.
        // DURABLE-ONLY (allowStagedFallback: false, round-4 audit): this fires at
        // BOTH the phase-1 and end-of-merge posts, and phase-1 precedes the phase-2
        // body write — adopting display-only STAGED bytes there would end the
        // still-running persisting poll on a body that isn't durable yet (no
        // hasBody/FTS/AI if phase-2 then fails). Adopt only once the body is
        // durable; the end-of-merge post (or the poll) covers it.
        if loadsBody, messageBody == nil {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.adoptReadyBody(source: "merge-commit catch-up", allowStagedFallback: false)
            }
        }
        loadThreadMessagesAsync()
    }

    /// Listen for the merge PUBLISHING the in-memory staged snapshot
    /// (`.messagesStaged` fires right after `latestStagedRows`/`latestStagedBodies`
    /// are replaced, BEFORE the slow durable write — the same signal the inbox's
    /// `insertStagedRows` consumes). A notification tap races this publish: the
    /// tap's `seedAtInit` + resolve ladder read the snapshot BEFORE the tap-kicked
    /// merge publishes it (~100ms later), so every in-memory tier misses, the
    /// header stays nil, and the skeleton pulses until some unrelated later event
    /// sets it (boot_logs 7: the durable merge / AI write, seconds later). React
    /// to the publish instead of racing it: the instant the snapshot is fresh,
    /// seed the header (+ body + read-flip) from it. Zero I/O — reads only the
    /// just-published in-memory snapshot.
    private func startMessagesStagedListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .messagesStaged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.seedFromStagedPublish()
            }
        }
        messagesStagedObserver = obs
    }

    /// Listen for committed pointer moves (`.mailPointersMoved`): a provider
    /// move's finish, the sync's UID remap, and the sync's replacement of a
    /// sent or saved email's placeholder by the server's copy. This view keeps
    /// its identity (`OpenedMessage` holds the screen's), so it follows the row
    /// it shows in place: a reply, a move or a thread read after the move names
    /// the row that exists. Every production poster posts on the main actor;
    /// `.main` makes delivery synchronous, so the follow is applied before the
    /// poster returns.
    private func startPointerMovesListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .mailPointersMoved,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let moves = MailPointerMoves.posted(in: notification) else { return }
            MainActor.assumeIsolated {
                self?.applyPointerMoves(moves)
            }
        }
        pointerMovesObserver = obs
    }

    /// A refused move of a card this view relabelled puts the card back:
    /// `AccountManager.move` posts `.messageMovesRefused` on the main actor
    /// before it returns, so before the queued move ends the card's pin.
    private func startMovesRefusedListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .messageMovesRefused,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let ids = MoveRefusalReceiver.refusedIds(from: notification) else { return }
            MainActor.assumeIsolated {
                self?.restoreRefusedMoves(ids)
            }
        }
        movesRefusedObserver = obs
    }

    /// Puts each refused card back to its row before the move: folder, tag and
    /// a mark-as-read the move applied on screen. Under the preview freeze the
    /// cards wait for its release. Internal for tests.
    ///
    /// A captured row, not a reconcile from the database (memory 096's rule for
    /// refused writes): after a reset the id names a different email, so the
    /// database has nothing for this card to reconcile from.
    func restoreRefusedMoves(_ ids: Set<String>) {
        var refused: [String: MessageHeader] = [:]
        for id in ids {
            if let before = preMoveRows.removeValue(forKey: id) { refused[id] = before }
        }
        guard !refused.isEmpty else { return }
        if PreviewFreezeGate.shared.isFrozen {
            // The row before the FIRST refused move is the one to show.
            pendingRefusedOnRelease.merge(refused) { kept, _ in kept }
            return
        }
        putBackRefusedCards(refused)
    }

    private func putBackRefusedCards(_ refused: [String: MessageHeader]) {
        var restored = false
        for (id, before) in refused {
            if let idx = threadMessages.firstIndex(where: { $0.id == id }) {
                threadMessages[idx] = before
                restored = true
            }
            if message?.id == id, let shown = message, shown.isRead != before.isRead {
                message?.isRead = before.isRead
                restored = true
            }
        }
        if restored { localChangeEpoch += 1 }
    }

    /// Points this view at the rows `moves` re-keyed. The opened message,
    /// each thread member and each hidden copy (`threadCopies`, which a
    /// whole-chat action acts on too, ios#1669) named by an old id take the new
    /// id, provider id and epoch in place, so no gesture after this names a row that is gone; then
    /// the opened message is re-read from its committed row and the thread read
    /// runs again (both existing reads). A view holding none of the old ids is
    /// untouched. Under the preview freeze every post waits for its release,
    /// whether or not it names this view yet: a later post can move a row an
    /// earlier buffered post moved this view to.
    /// Internal (not `private`) so tests can drive it without a sync.
    func applyPointerMoves(_ moves: MailPointerMoves) {
        if PreviewFreezeGate.shared.isFrozen {
            pendingMovesOnRelease.append(moves)
            return
        }
        // Or a copy the user set to Unread is read again under its new id (ios#2042).
        notedOpenedCopyIds = moves.following(headers: notedOpenedCopyIds)
        let opened = moves.row(movedFrom: messageId)
            ?? message.flatMap { moves.row(movedFrom: $0.id) }
        let namesMember = threadMessages.contains { moves.row(movedFrom: $0.id) != nil }
        let namesCopy = threadCopies.contains { moves.row(movedFrom: $0.id) != nil }
        guard opened != nil || namesMember || namesCopy else { return }
        // A display read taken before this follow may name a row this post
        // moved: it reads again, under the ids followed here, before it
        // publishes (`readUntilSettled`).
        localChangeEpoch += 1
        if let record = moves.row(movedFrom: messageId) { messageId = record.newHeaderId }
        if var shown = message, let record = moves.row(movedFrom: shown.id) {
            shown.follow(record)
            message = shown
        }
        if namesMember {
            for index in threadMessages.indices {
                if let record = moves.row(movedFrom: threadMessages[index].id) {
                    threadMessages[index].follow(record)
                }
            }
            recomputeThreadSplit()
        }
        if namesCopy {
            threadCopies = threadCopies.map { copy in
                guard let record = moves.row(movedFrom: copy.id) else { return copy }
                var followed = copy
                followed.follow(record)
                return followed
            }
        }
        pendingRefreshIds = moves.following(headers: pendingRefreshIds)
        if let opened {
            if messageNotFound && !openRefused {
                // The opened email was shown gone because it moved before this mapping
                // arrived (#1020): open it again at its new address, as Retry does.
                Task { @MainActor [weak self] in await self?.retryLoad() }
            } else {
                Task { @MainActor [weak self] in
                    await self?.applyRefresh(for: opened.newHeaderId)
                }
            }
        }
        loadThreadMessagesAsync()
    }

    /// Seed the focused header from the just-published staged snapshot when the
    /// open is still header-less. Two id shapes (mirrors `seedAtInit`):
    /// - Pending sentinel tap: match by PROVIDER id, account-scoped.
    /// - Resolved composite (resolve landed but `loadBody`'s durable header read
    ///   was cancelled / missed — the row isn't durable until the merge's write):
    ///   match via `stagedRowFallback`.
    /// No-op whenever `message` is already set — a durable-loaded header is never
    /// clobbered by staged bytes (durable-first invariant). No freeze-gate check:
    /// `message == nil` means the skeleton is on screen, so no attachment preview
    /// can be frozen (same rationale as `adopt`).
    @MainActor
    private func seedFromStagedPublish() async {
        guard message == nil, !openRefused else { return }
        var seeded: MessageHeader?
        let tapped = tappedRfc822MessageId
        if let providerId = pendingProviderTapId {
            // Account-scoped, and FAILS CLOSED on a nil sentinel account: this
            // seed rewrites `messageId` and re-arms `markReadOnOpenIfNeeded`
            // below, so a global messageId-only match would durably mark-read
            // another account's row (an IMAP UID collides across accounts).
            let row = NSEDataBridge.latestStagedRows.withLock { rows in
                rows.first {
                    $0.messageId == providerId
                        && pendingTapAccountId != nil && $0.accountId == pendingTapAccountId
                        && Self.tapAdmits($0.rfc822MessageId, notified: tapped)
                }
            }
            seeded = row?.toMessageHeader()
        } else {
            // A witnessed open never seeds from staged rows (see `seedAtInit`), except a notification tap's, for its
            // own email.
            guard openIdentity == nil || openedByTap else { return }
            // EXACT headerId match ONLY — deliberately NOT `stagedRowFallback`,
            // whose fuzzy accountId+messageId arm ignores folderPath: a normal
            // open of an IMAP Archive message (`acc:Archive:N`) in its skeleton
            // window would match a just-pushed INBOX message with the same UID
            // (`acc:INBOX:N`), and this seed REWRITES `messageId` + marks read —
            // sticky wrong identity + wrong message read-flipped (review round,
            // 2026-07-07). The composite branch only serves the resolved-tap
            // case, where `messageId` IS the staged row's headerId — exact match
            // is sufficient. (`seedAtInit` is exact for the same reason; only
            // `resolveMessageAsync`'s display-only self-heal keeps the fuzzy arm, for Gmail and Outlook.)
            seeded = NSEDataBridge.latestStagedRows.withLock { rows in
                rows.first { $0.headerId == messageId && Self.tapAdmits($0.rfc822MessageId, notified: tapped) }
            }?.toMessageHeader()
        }
        guard var m = seeded else { return }
        applyOverlay(to: &m)
        // Skeleton → content: dissolve (same rule as loadBody's assignment).
        withAnimation(Theme.detailContentDissolve) { message = m }
        messageId = m.id
        pendingProviderTapId = nil
        pendingTapAccountId = nil
        messageNotFound = false
        BootProfiler.mark("detail header seeded on .messagesStaged publish \(m.id.prefix(24))")
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] seedFromStagedPublish vm=\(ObjectIdentifier(self)) id=\(m.id.prefix(40))")
        }
        // Read-flip: `markReadOnOpenIfNeeded` ran on open but bailed — its resolve
        // found neither a durable row (not merged) nor a staged one (snapshot was
        // empty pre-publish). Re-arm it now that `message` is set; its fast path
        // flips isRead + registers the overlay + enqueues the durable write.
        markReadOnOpenCalled = false
        await markReadOnOpenIfNeeded()
        // Body: `latestStagedBodies` is fresh at the same publish — adopt the
        // staged body for display (durable-first inside `adoptReadyBody`; the
        // merge's phase-2 persists the same bytes). On a miss (body not staged,
        // e.g. CID-excluded) the poll's server fetch owns it — and it NEEDS the
        // header we just seeded (its fetch step guards on `self.message`).
        if !loadsBody {
            // A chat: its thread, never the body.
            loadThreadMessagesAsync()
        } else if await adoptReadyBody(source: "staged-publish seed") {
            loadThreadMessagesAsync()
        } else if messageBody == nil {
            startBodyPoll()
        }
    }

    /// Layer the AccountManager optimistic overlay on top of a DB-derived header.
    /// Mirrors `InboxViewModel.applyOverlay` so the detail view doesn't revert
    /// pending user mutations (e.g. mark-read on open) when a DB re-read races
    /// the queued local write. Without this, every site that re-reads
    /// `MessageHeader` from GRDB can clobber `self.message?.isRead = true` back
    /// to the stale `isRead = false` until the `enqueueWrite { markRead }`
    /// drain commits — visible as the unread dot persisting in the detail view
    /// while the inbox row (which does layer overlay) already shows read.
    ///
    /// Display-only fields only — `folderId`/`folderPath` are intentionally
    /// excluded because the detail view's body fetch + AI processing use those
    /// to address the IMAP folder, and an optimistic move's overlay points at
    /// the destination before the message has physically been moved there.
    ///
    /// 🚨 `tagSortOrder` IS MIRRORED HERE, AND "DISPLAY-ONLY" IS NOT A REASON
    /// TO SKIP IT (R13-U13, sibling half). `actionTag` and `tagSortOrder` are
    /// ONE fact stored twice. This view model is NOT like `InboxViewModel`,
    /// whose display array is `[MessageSnapshot]` and whose undo snapshots come
    /// from a DB-fresh `MessageHeader` via `AccountManager.overlayAdjustedSnapshot`:
    /// here `message` / `threadMessages` are `MessageHeader`s and the SAME
    /// values are handed straight to `UndoableAction(messages:)` by
    /// `archiveMessage` / `deleteMessage` / `moveMessage`. `UndoMember.init(header:)`
    /// records BOTH fields off them and `AccountManager.undoMove` writes
    /// BOTH durably, so a pair written apart on a "display" header becomes a
    /// durably corrupt row — the chip says one thing and triage files it
    /// somewhere else. That is the exact shape migration `v58` was written to
    /// heal once, and a one-time heal does not re-run.
    ///
    /// The expression is `MessageHeader.setActionTag`'s, verbatim — that
    /// function is the pairing's source of truth — and is inlined for the same
    /// reason `overlayAdjustedSnapshot` inlines it: `setActionTag` also stamps
    /// `actionTagSetAt`, which the overlay does not carry and `UndoMember` does
    /// not record, so stamping it here would invent a fact rather than mirror
    /// one.
    ///
    /// Mirroring cannot move a row under the user's finger (User Interaction
    /// Freeze Rule): the detail view orders threads by `(date, id)` only —
    /// `recomputeThreadSplit` — and nothing under `TabMail/Views/` reads
    /// `tagSortOrder`.
    private func applyOverlay(to header: inout MessageHeader) {
        let overlay = manager.snapshotOverlay()
        guard let mutation = overlay[header.id] else { return }
        if let v = mutation.isRead { header.isRead = v }
        if let v = mutation.isFlagged { header.isFlagged = v }
        if let v = mutation.actionTag {
            header.actionTag = v
            header.tagSortOrder = v?.sortOrder ?? 99
        }
        if let v = mutation.isInInbox { header.isInInbox = v }
    }

    /// Array overload — same pairing rule as the single-header overload above.
    private func applyOverlay(to headers: inout [MessageHeader]) {
        let overlay = manager.snapshotOverlay()
        guard !overlay.isEmpty else { return }
        for i in headers.indices {
            guard let mutation = overlay[headers[i].id] else { continue }
            if let v = mutation.isRead { headers[i].isRead = v }
            if let v = mutation.isFlagged { headers[i].isFlagged = v }
            if let v = mutation.actionTag {
                headers[i].actionTag = v
                headers[i].tagSortOrder = v?.sortOrder ?? 99
            }
            if let v = mutation.isInInbox { headers[i].isInInbox = v }
        }
    }

    /// Re-reads the message (and thread entry if matched) from GRDB after a
    /// `.messageDataDidChange` notification. Extracted from the observer so the
    /// same logic can be replayed when preview-freeze is released.
    @MainActor
    private func applyRefresh(for updatedId: String) async {
        await inDisplayTurn { await refreshInDisplayTurn(updatedId) }
    }

    /// `applyRefresh`'s read and publish. Runs inside a display turn, so the
    /// on-screen check and the reads see what every earlier turn published: a
    /// scan that read before the save publishes first, then this corrects it.
    private func refreshInDisplayTurn(_ updatedId: String) async {
        let givenUp = ActiveAIQueue.shared.givenUp
        if givenUp != self.givenUp {
            // A swipe or preview may have begun while this waited for its turn.
            if PreviewFreezeGate.shared.isFrozen {
                self.pendingRefreshIds.insert(updatedId)
                return
            }
            self.givenUp = givenUp
        }
        let originalId = self.messageId
        // Update main message if it matches
        if updatedId == originalId || updatedId == self.message?.id {
            let rid = self.resolvedId
            if var updated = await readUntilSettled({ try? await self.dbPool.read({ db in try MessageHeader.fetchOne(db, key: rid) }) }) {
                // Freeze re-check at the mutation site: a preview can begin
                // during the awaited read above. Re-buffer instead of mutating
                // @Observable state under the frozen gate.
                if PreviewFreezeGate.shared.isFrozen {
                    self.pendingRefreshIds.insert(updatedId)
                    return
                }
                if !openRefused, openAdmits(updated),
                   storedRowIsShownMessage(held: self.message, stored: updated) {
                    applyOverlay(to: &updated)
                    self.message = updated
                }
            }
        }

        // Update thread message if it matches (fixes "Analyzing..." stuck forever
        // when AI completes after thread detection snapshot was taken)
        if self.threadMessages.contains(where: { $0.id == updatedId }) {
            if var updated = await readUntilSettled({ try? await self.dbPool.read({ db in try MessageHeader.fetchOne(db, key: updatedId) }) }) {
                if PreviewFreezeGate.shared.isFrozen {
                    self.pendingRefreshIds.insert(updatedId)
                    return
                }
                applyOverlay(to: &updated)
                // Re-find the index AFTER the awaited read: a merge-commit
                // wholesale reload (including clear-on-empty) can replace or
                // shrink `threadMessages` during the suspension — a stale
                // index would subscript out of bounds or overwrite the wrong
                // row.
                if let idx = self.threadMessages.firstIndex(where: { $0.id == updatedId }),
                   storedRowIsShownMessage(held: self.threadMessages[idx], stored: updated) {
                    // Field-level move preserve: AI/display fields always flow
                    // from the fresh row; local folder fields survive only
                    // while the move op is in flight (see preservingLocalMove).
                    self.threadMessages[idx] = self.preservingLocalMove(
                        fresh: updated, current: self.threadMessages[idx]
                    )
                }
            }
        }
    }

    /// Whether a per-row refresh may replace the row the screen holds with the row
    /// stored under its id (tabmail-ios #1138). After a mailbox reset (a UIDVALIDITY
    /// change) a different email can be stored under an id the screen still holds.
    /// Swapping it in would show an email the screen never loaded, and an Undo
    /// snapshot taken from the shown rows would record it. Keeping the held row keeps
    /// the screen on the email it loaded, and Undo, which holds that email's witness,
    /// refuses. An action on a shown row still resolves its target by id when it
    /// runs: the view's open stamp refuses that target after a reset (`shownRowWasReset`, ADR-IOS-115).
    /// `ExpectedMessageIdentity` only refuses: on a different Message-ID, or, when
    /// the held row has none, a different proven epoch. A held row with no witness,
    /// or no held row, never refuses. It never picks a row, so ADR-IOS-068 D4 holds.
    /// A refused refresh leaves the held row as it is: the next thread load decides
    /// which thread rows are shown, and a kept opened email stays until it is opened
    /// again.
    private func storedRowIsShownMessage(held: MessageHeader?, stored: MessageHeader) -> Bool {
        guard let held, let identity = ExpectedMessageIdentity(header: held) else { return true }
        if identity.matches(stored) { return true }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] refresh KEPT the shown row \(stored.id.prefix(40)): the row stored under its id is a different message")
        }
        return false
    }

    /// Whether a re-read of the opened email may show `header` (tabmail-ios #1507):
    /// the body poll's and `loadBody`'s re-reads after a body fetch, and pull to
    /// refresh's header resolve. Besides the open's own witness (`openAdmits`), the
    /// email the screen shows must not refuse the row stored under its id
    /// (`storedRowIsShownMessage`, #1138's witness): after a mailbox reset a
    /// different email can be stored there, and the body these re-reads publish
    /// with it was fetched under that id too, so it is that email's body. The
    /// caller then shows the open as gone (`refuseOpen`); opening it again from the
    /// list recovers. On a refusal by the shown email's witness, that witness
    /// becomes the open's (`openIdentity`), so Retry, which no longer holds the
    /// shown email, refuses the other email through `openAdmits` as well, except a
    /// row with no Message-ID against a Message-ID witness, which opens with its
    /// mark-read refused, as any witnessed open of such a row does. The same
    /// check covers pull to refresh's cross-folder fallback, which only Gmail and
    /// Outlook have: on IMAP the provider id is the UID, which names a different
    /// email in another folder. A move the view followed re-keyed `message` and
    /// re-reads under its new id. No shown email, or one with no witness, never refuses.
    private func rereadAdmits(_ header: MessageHeader) -> Bool {
        guard openAdmits(header) else { return false }
        guard let held = message else { return true }
        if storedRowIsShownMessage(held: held, stored: header) { return true }
        openIdentity = ExpectedMessageIdentity(header: held)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] re-read REFUSED the open \(header.id.prefix(40)): the row stored under its id is a different message than the one shown (#1507)")
        }
        return false
    }

    /// Field-level preserve for a locally-moved thread bubble
    /// (`localMovePins`). While the move op is in flight (pin present
    /// — see `completeLocalMove` for the window's exact bounds) the DB row
    /// still shows the pre-move folder, so the local folder fields
    /// (`folderPath`/`folderId`/`isInInbox`) are carried onto the fresh row —
    /// but AI/display fields flow from the DB (a whole-row pin starved pinned
    /// bubbles of AI updates: "Analyzing…" stuck forever). Un-pinned rows
    /// pass through untouched: the DB is authoritative once the op executed.
    private func preservingLocalMove(
        fresh: MessageHeader,
        current: MessageHeader
    ) -> MessageHeader {
        guard localMovePins[fresh.id] != nil else { return fresh }
        var merged = fresh
        merged.folderPath = current.folderPath
        merged.folderId = current.folderId
        merged.isInInbox = current.isInInbox
        return merged
    }

    /// Listen for the `PreviewFreezeGate` release signal so any
    /// `.messageDataDidChange` notifications that arrived during the freeze get
    /// replayed against current DB state — no update is dropped, only coalesced
    /// (Set semantics) and deferred.
    private func startPreviewFreezeReleasedListener() {
        let obs = NotificationCenter.default.addObserver(
            forName: .previewFreezeReleased,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Re-check the SHARED gate before consuming the buffers: a
                // release post can arrive while the gate is (still or again)
                // frozen — e.g. a non-shared `PreviewFreezeGate` instance's
                // `end()` posts the same global notification, or a new preview
                // begins between the post and this hop. Consuming here would
                // silently drop the buffered refreshes; leave them for the
                // next genuine release instead.
                guard !PreviewFreezeGate.shared.isFrozen else { return }
                // Refused cards first: they name the rows this view showed
                // when the freeze began.
                let refused = self.pendingRefusedOnRelease
                self.pendingRefusedOnRelease.removeAll()
                if !refused.isEmpty { self.putBackRefusedCards(refused) }
                // Moves next, in post order: they move the ids the buffered
                // refreshes name.
                let moves = self.pendingMovesOnRelease
                self.pendingMovesOnRelease.removeAll()
                for posted in moves { self.applyPointerMoves(posted) }
                let ids = self.pendingRefreshIds
                let threadRefresh = self.pendingThreadRefreshOnRelease
                guard !ids.isEmpty || threadRefresh else { return }
                self.pendingRefreshIds.removeAll()
                self.pendingThreadRefreshOnRelease = false
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[PreviewFreeze] flushing \(ids.count) buffered .messageDataDidChange ids (threadRefresh=\(threadRefresh))")
                }
                var remaining = Array(ids)
                while let id = remaining.popLast() {
                    // A NEW preview can begin during an awaited applyRefresh —
                    // re-buffer the unapplied remainder (this id included)
                    // instead of mutating @Observable state under the
                    // re-frozen gate; the next release replays it.
                    if PreviewFreezeGate.shared.isFrozen {
                        self.pendingRefreshIds.formUnion(remaining + [id])
                        if threadRefresh { self.pendingThreadRefreshOnRelease = true }
                        return
                    }
                    await self.applyRefresh(for: id)
                }
                if threadRefresh {
                    // A preview may have begun during the LAST applyRefresh's
                    // await — re-buffer instead of launching a thread query
                    // whose result would only be discarded and re-buffered at
                    // the mutation site anyway.
                    if PreviewFreezeGate.shared.isFrozen {
                        self.pendingThreadRefreshOnRelease = true
                    } else {
                        self.refreshAfterMergeCommit()
                    }
                }
            }
        }
        previewFreezeReleasedObserver = obs
    }

    /// One-shot, display-only body adoption from already-available bytes: the
    /// durable `MessageBody` in GRDB, or (on a durable miss) the NSE staged
    /// snapshot. Pure reads — NO server fetch, so it never competes for the IMAP
    /// connection (the risky retry stays on `startBodyPoll`'s 2s cadence).
    /// Body-only: it NEVER touches `self.message`, so it cannot regress a
    /// staged-synthesized header's AI fields (the invariant `refreshAfterMergeCommit`
    /// relies on). Adoption is decided at the MUTATION SITE (`adopt`), AFTER the
    /// awaited read — the caller's pre-await guard is stale by then (a pull-to-
    /// refresh can start, or another path can set the body, during the
    /// suspension). Does NOT re-run thread detection — the caller
    /// owns that, so a merge-commit that also refreshes the thread doesn't scan
    /// twice. Returns true iff a body was adopted. Shared by `startBodyPoll`'s
    /// entry check and the `.nseMergeDidCommit` catch-up; `source` labels the
    /// boot-timeline mark so the two entry points stay distinguishable.
    /// `allowStagedFallback` (default true) controls the durable-miss branch:
    /// the entry / merge-commit callers want the in-memory staged bytes for an
    /// instant DISPLAY (the merge that staged them persists the durable row in
    /// phase 2). The 2s POLL loop passes `false` — a staged adoption is
    /// display-only and would END the poll before its server-fetch branch (the
    /// only path that PERSISTS a durable MessageBody), so a durable miss must
    /// fall through to that fetch, leaving hasBody/FTS/AI intact (round-3 audit).
    @MainActor
    @discardableResult
    func adoptReadyBody(source: String, allowStagedFallback: Bool = true) async -> Bool {
        let rid = resolvedId
        // `dbPool.pool` (raw pool), NOT `dbPool.read`: same reason as loadBody's cache-check —
        // the read-through merge would block this durable read behind an in-flight merge and
        // defeat the staged fallback below. Raw read = durable body instantly, else nil-fast
        // → staged fallback. `.pool` (not `AppDatabase.rawPool`) keeps `_dbPoolOverride` honored.
        if let body = try? await dbPool.pool.read({ db in try MessageBody.fetchOne(db, key: rid) }) {
            return adopt(body, source: source, rid: rid, mark: "detail body via \(source)")
        }
        if allowStagedFallback, let stagedBody = NSEDataBridge.stagedBodyFallback(headerId: rid) {
            return adopt(stagedBody, source: source, rid: rid, mark: "detail body from STAGED snapshot (\(source))")
        }
        return false
    }

    /// Mutation-site adoption: re-verify the invariants that `adoptReadyBody`'s
    /// awaited read may have invalidated, then adopt for display. Bails (false,
    /// no mutation) if the body already landed via another path, or a pull-to-
    /// refresh is in flight (it owns the body until its fresh fetch lands). No
    /// `PreviewFreezeGate` check: adoption's `messageBody == nil` precondition
    /// means no body is rendered in this view, so no attachment preview can be
    /// on screen to have frozen the gate (round-2 audit — the freeze re-check
    /// added in round 1 guarded an unreachable state; the merge-commit path is
    /// additionally freeze-gated at the `.nseMergeDidCommit` observer).
    @MainActor
    private func adopt(_ body: MessageBody, source: String, rid: String, mark: String) -> Bool {
        guard messageBody == nil, !isRefetchingBody, !openRefused else { return false }
        messageBody = body
        isLoading = false
        error = nil
        BootProfiler.mark("\(mark) \(rid.prefix(24))")
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[MessageDetail] Body adopted (\(source)) for \(rid.prefix(40)) vm=\(ObjectIdentifier(self))")
            BackgroundSyncLogger.logDebug("[DetailRender] adopt id=\(rid.prefix(40)) html=\(body.htmlContent?.count ?? -1) att=\(body.attachments.count) ics=\(body.icsText?.count ?? -1)")
        }
        return true
    }

    /// Header recovery for the poll (the designated un-cancelled recovery
    /// task): a cancelled `loadBody` on a screen that loads a body
    /// (`CANCELLED (initial read) → poll`; a chat reloads instead,
    /// `deferAfterCancel`) latches `loadBodyCalled` and never runs the
    /// header-resolve ladder, and
    /// for a NON-staged open (e.g. chat email pill → composite id of an older
    /// message) `seedAtInit`/`seedFromStagedPublish` can't seed either — so
    /// nothing sets `message`, and the detail view's skeleton (gated on the
    /// HEADER) pulses forever (boot_logs 8, +4026513/+4058827). Resolve the
    /// same way the cancelled `loadBody` would have (PK → cross-folder on Gmail and Outlook →
    /// staged fallback via `resolveMessageAsync`), then seed for
    /// display. Body-only recovery stays `adoptReadyBody`'s job — its
    /// header-untouched contract is load-bearing for `refreshAfterMergeCommit`.
    @MainActor
    private func recoverHeaderIfMissing() async {
        guard message == nil, pendingProviderTapId == nil, !openRefused else { return }
        guard var m = await resolveMessageAsync(compositeId: messageId) else { return }
        // Re-check across the await: a concurrent path (staged-publish seed,
        // merge-commit refresh) may have set the header while we read.
        guard message == nil, !openRefused else { return }
        guard openAdmits(m) else {
            refuseOpen()
            return
        }
        applyOverlay(to: &m)
        // Skeleton → content dissolve, same as loadBody/seedFromStagedPublish.
        withAnimation(Theme.detailContentDissolve) { message = m }
        messageNotFound = false
        BootProfiler.mark("detail header recovered via poll \(m.id.prefix(24))")
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] header recovered vm=\(ObjectIdentifier(self)) id=\(m.id.prefix(40)) messageSet=\(message != nil)")
        }
        // Body-adoption's thread load no-ops while `message` is nil — re-run
        // now that the header exists.
        if messageBody != nil {
            loadThreadMessagesAsync()
        }
    }

    /// AI trigger for a body the poll ADOPTED rather than fetched (iOS #67).
    ///
    /// `loadBody` already calls `processOpenedMessage` on its two body-present
    /// arms (durable cache hit, staged snapshot), and the open's OWN fetch
    /// enqueues window-exempt inside `flushBatch`. The third arm — the body
    /// landing through `ActiveBodyQueue`'s DEFAULT (gated) flush while this
    /// view polls — displayed the body without any AI trigger, so an
    /// out-of-window Inbox open in that state got no summary until Retry or
    /// reopen (ADR-IOS-078's deferred body-arrival auto-trigger). This is the
    /// same direct, ephemeral, window-exempt path the other two arms use,
    /// applied at the poll's adoption sites.
    ///
    /// Identity: `processOpenedMessage` uses nothing from `msg` except its id
    /// and re-captures body, header and `AIWriteTarget` from the durable row at
    /// that id; the write itself goes through `aiGuardedHeaderWrite`, which
    /// refuses on drift. No row is ever found by matching, so the `IOS-BODY-004`
    /// wrong-message hazard (recovery that GUESSED a replacement row) does not
    /// apply here. `adoptedId` is the key the body was just read under; the
    /// header may have been (re)resolved across that await, so a mismatch
    /// skips rather than processing a different identity. A nil header
    /// (cancelled-open recovery still pending) also skips — that state is the
    /// NSE deep-link path, whose merge already enqueues exempt.
    ///
    /// Internal (not `private`) so `PollAdoptionAITriggerTests` can pin the two
    /// refusals directly — the header-changed-across-the-await and nil-header
    /// states have no deterministic production-path driver. Same class as the
    /// other ungated seams here: no input reaches the network, no production
    /// caller outside this file.
    @MainActor
    func processOpenedMessageAfterPollAdoption(adoptedId: String) {
        guard let msg = message, msg.id == adoptedId else { return }
        enqueueAsShown { [manager] in
            await manager.processOpenedMessage(msg)
        }
    }

    /// Poll for MessageBody while body is missing. First checks DB (catches cases
    /// where a background path wrote the body), then re-attempts a server fetch.
    /// Primary scenario: app resumed from background with stale IMAP connection —
    /// loadBody() fails before a fresh pool connection is established. The poll
    /// retries after the connection pool self-heals.
    /// Unbounded: runs until body arrives, user navigates away (Task cancelled),
    /// or ViewModel is deallocated (weak self).
    /// Internal (not `private`) so tests can drive the immediate-cache path
    /// directly — `@testable import` cannot reach `private` members.
    func startBodyPoll() {
        bodyPollTask?.cancel()
        bodyPollTask = Task { [weak self] in
            // The email while it is on the download list. Asked before the look below: a download that
            // succeeds stores the text before the list lets go of the email, so a text stored in between is
            // still noticed. (A cancelled list lets go at once; a text it still stores shows at the first tick.)
            var listedId = self?.resolvedId
            if let id = listedId, await !ActiveBodyQueue.shared.isQueuedOrInFlight(headerId: id) { listedId = nil }
            // IMMEDIATE cache check, BEFORE the first 2s sleep. On the
            // notification-tap deep-link path the body is usually ALREADY in the DB
            // (the deep-link's own NSE merge wrote it) — loadBody just got cancelled
            // by the inbox-reload/navigation re-render churn during its initial read
            // (GRDB throws CancellationError on async reads in a cancelled task), so
            // it deferred here. This independent, un-cancelled task can read it NOW
            // and render at once instead of waiting 2s on a body that's already
            // present. Pure DB read — NO server fetch, so it doesn't compete for the
            // IMAP connection (the risky retry path stays on the 2s cadence below).
            if let self, self.messageBody == nil {
                // Cancelled-open header recovery FIRST (see recoverHeaderIfMissing) —
                // ordered before body adoption so the adopt-and-return below cannot
                // end the poll with a nil header (skeleton is gated on the header).
                await self.recoverHeaderIfMissing()
                if self.openRefused { return }
                // Entry fast-path (shared with the `.nseMergeDidCommit` catch-up):
                // the deep-link's own NSE merge usually wrote the body (durable or
                // still-staged, ADR-IOS-049) before loadBody's task got cancelled
                // by the inbox-reload/nav churn and deferred here — adopt it NOW
                // instead of waiting on the first 2s tick.
                let entryRid = self.resolvedId
                if await self.adoptReadyBody(source: "poll IMMEDIATE check") {
                    self.loadThreadMessagesAsync()
                    self.processOpenedMessageAfterPollAdoption(adoptedId: entryRid)
                    if self.message != nil { return }
                    // Body adopted but the header is still missing (cancelled
                    // non-staged open): fall into the loop, which keeps
                    // recovering the header until it lands.
                }
            }
            var fetchAttempt = 0
            while !Task.isCancelled {
                // Before the first tick: once the list is done with the email, one look on the phone.
                // Without a text there (the list gave up) the tick below is the next look.
                var waitedMs = 0
                while let id = listedId, waitedMs < SyncConfig.openedBodyPollMs {
                    try? await Task.sleep(for: .milliseconds(SyncConfig.openedBodyListCheckMs))
                    guard !Task.isCancelled else { return }
                    waitedMs += SyncConfig.openedBodyListCheckMs
                    guard await !ActiveBodyQueue.shared.isQueuedOrInFlight(headerId: id) else { continue }
                    listedId = nil
                    guard let self, self.messageBody == nil else { break }
                    let rid = self.resolvedId
                    if await self.adoptReadyBody(source: "the download list is done", allowStagedFallback: false) {
                        self.loadThreadMessagesAsync()
                        self.processOpenedMessageAfterPollAdoption(adoptedId: rid)
                        if self.message != nil { return }
                    }
                }
                listedId = nil
                try? await Task.sleep(for: .milliseconds(SyncConfig.openedBodyPollMs - waitedMs))
                guard !Task.isCancelled, let self else { return }
                if self.message == nil { await self.recoverHeaderIfMissing() }
                if self.openRefused { return }
                guard self.messageBody == nil else {
                    // Body already landed (entry fast-path above, merge-commit
                    // catch-up, …): the poll's only remaining job is the header
                    // (cancelled-open recovery) — done once it's set.
                    if self.message != nil { return }
                    continue
                }
                // Pull-to-refresh (refetchBody) owns the body for its window — it
                // deletes the durable row, nils messageBody, and runs its OWN fetch.
                // Skip this whole tick so the poll neither adopts/flashes a body nor
                // competes with refetch's IMAP fetch, and STAY ALIVE to resume next
                // tick. The poll is NOT cancelled, so it needs no restart (rounds
                // 2-5: cancelling+restarting resurrected stale staged bytes and
                // dropped the retry on the not-found early return; skipping ticks is
                // the simple provably-correct version).
                guard !self.isRefetchingBody else { continue }
                let rid = self.resolvedId
                // 1. Body appeared in DB (written by another path) — adopt via the
                // shared mutation-site helper. DURABLE-ONLY (allowStagedFallback:
                // false): a staged adoption is display-only and would end the poll
                // before the persisting server fetch below (round-3 audit) — a
                // durable miss must fall through so hasBody/FTS/AI get a real body.
                if await self.adoptReadyBody(source: "poll (DB, 2s cadence)", allowStagedFallback: false) {
                    self.loadThreadMessagesAsync()
                    self.processOpenedMessageAfterPollAdoption(adoptedId: rid)
                    return
                }
                // `adoptReadyBody` returns false EITHER on a durable miss OR because
                // `adopt` bailed on a concurrent set (e.g. the merge-commit catch-up
                // won the durable read during step-1's await). Only the former should
                // fall through to the server fetch — re-check so a body that already
                // landed doesn't trigger a redundant IMAP round-trip on the serial
                // folder lock (round-6 audit).
                guard self.messageBody == nil else { return }
                // The loop-top `!isRefetchingBody` (above) goes STALE across step-1's
                // await: a pull-to-refresh that began during that read now owns the
                // body and is running its OWN fetch. Re-check before starting ours so
                // we don't compete on the serial folder connection lock ("cannot
                // connect", cf. loadBody). `continue` (not `return`) keeps the poll
                // alive to resume after the refresh (round-7 audit). Residual: a
                // refresh that begins DURING the fetch below still competes for one
                // round-trip (`manager.fetchBody` is not cancellable); the post-fetch
                // mutation-site guard skips our write and the loop-top guard blocks
                // every subsequent tick.
                guard !self.isRefetchingBody else { continue }
                // 2. Re-attempt server fetch (connection may have recovered)
                guard let msg = self.message else { continue }
                // Oversized-metadata quarantine — a UI-STATE check, not the network
                // guard. `AccountManagerFetch.fetchBody` refuses a quarantined row at the
                // funnel, so nothing here can reach the wire. This mirrors the address
                // gate's split, whose funnel comment states the rule — "the caller-side
                // check now only decides which UI state to show".
                //
                // ⚠️ This comment used to justify the gate with "what the funnel cannot do
                // is end this poll or say anything to the user, because the catch below
                // only logs and continues". That stopped being true in the same branch: the
                // catch's FIRST statement is now `if BodyFetchRefusal.endsPolling(error)`,
                // which reaches the identical end state. Two things still make this gate
                // worth its per-tick read, and they are the reasons to keep it:
                //   - it ends the poll one tick EARLIER, without an attempt; and
                //   - it pre-empts the funnel's ADDRESS gate, which is evaluated FIRST.
                //     For a quarantined row whose move is in flight the funnel throws
                //     `ProviderError.addressPendingMove`, which `endsPolling` excludes
                //     structurally — it is not a `.networkError`, so it fails the first
                //     guard, and that is correct because a move completing IS a real state
                //     change worth waiting for. Without this gate such a row keeps polling
                //     until the move settles, even though the quarantine already decided
                //     the outcome.
                //
                // `loadBody`'s own branch cannot serve here: all three paths that start
                // this poll (`startBodyPoll(); return` on a cancelled header read, a
                // cancelled resolve, and a cancelled body cache-check) return BEFORE it.
                //
                // Read the flag FRESH rather than trusting `msg`: the body queues can mark
                // this row WHILE the poll is running, and `self.message` is only re-read
                // when it is nil. A missing row is decided just below (#1020); a failed read
                // falls through to the fetch as before. `dbPool.pool` honors a `_dbPoolOverride` test pool.
                //
                // Ends the poll (`return`, not `continue`): nothing is fetching this body
                // in the background — the flag is what removed it from both queues — so
                // there is no state change to wait for. The header-recovery half of the
                // poll's job is complete too, since we just read the row. `refetchBody`
                // (pull-to-refresh in the inbox detail, the error's Retry button in both
                // hosts) remains the user's genuine retry, and it is exempt at the funnel.
                let latestForQuarantine: MessageHeader?
                let latestReadFailed: Bool
                do {
                    latestForQuarantine = try await self.dbPool.pool.read({ db in try MessageHeader.fetchOne(db, key: rid) })
                    latestReadFailed = false
                } catch {
                    latestForQuarantine = nil
                    latestReadFailed = true
                }
                // The opened row is missing before this tick's fetch (deleted on the server and
                // removed by a sync): ask the resolve, as the re-reads after a fetch do (#1020).
                // No copy: show it gone instead of fetching it every 2 s. A copy the shown email's
                // witness refuses: refuse the open (#1507). An admitted copy: publish no header,
                // and the next tick's header recovery opens it. A failed read decides nothing.
                if !latestReadFailed, latestForQuarantine == nil {
                    let outcome = await self.inDisplayTurn { () -> MissingRowAtTick in
                        let copy: MessageHeader?
                        do {
                            copy = try await self.readUntilSettled { () async throws -> MessageHeader? in
                                let found = try await self.resolveMessageThrowing(compositeId: self.messageId)
                                #if DEBUG
                                await self._displayReadHook?(.pollTickResolve)
                                #endif
                                return found
                            }
                        } catch {
                            return .undecided
                        }
                        guard !self.isRefetchingBody, !self.openRefused, self.messageBody == nil, self.resolvedId == rid else { return .undecided }
                        guard let copy else {
                            self.showGone()
                            return .ended
                        }
                        // A row staged under this same id (a notification tap whose merge has not
                        // written it yet) is the opened email itself: fetch it as before.
                        if copy.id == rid { return .sameRow }
                        guard self.rereadAdmits(copy) else {
                            self.refuseOpen()
                            return .ended
                        }
                        self.message = nil
                        return .copyToRecover
                    }
                    switch outcome {
                    case .ended: return
                    case .undecided, .copyToRecover: continue
                    case .sameRow: break
                    }
                }
                if let latestForQuarantine, latestForQuarantine.isBodyQuarantined {
                    guard !self.isRefetchingBody else { continue }
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Poll stopping — body quarantined (oversized metadata FETCH) for \(rid.prefix(40))") }
                    self.error = BodyFetchRefusal.quarantinedMessage
                    self.isLoading = false
                    self.loadThreadMessagesAsync()
                    return
                }
                fetchAttempt += 1
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Poll fetch attempt \(fetchAttempt) for \(rid.prefix(40))") }
                do {
                    // Same injection point `loadBody` uses. Deliberately NOT
                    // `fetchBodyWithRetry` — the poll IS the retry, and wrapping a retry in
                    // a retry is what the 2s cadence replaces.
                    //
                    // The override matters beyond symmetry: without it this line reaches the
                    // live `AccountManager` from any test that leaves a poll running, and
                    // `AccountManagerFetch.fetchBody` will `connectAccount` a real provider
                    // for any account id it finds in whatever database is installed as
                    // `AppDatabase.shared` at that moment. A poll that outlives its test then
                    // opens sessions inside an unrelated suite. `hasStartedBodyPollForTesting`
                    // was added because this was unobservable; routing the fetch through the
                    // override makes it harmless as well.
                    if let override = self._fetchBodyOverride {
                        try await override(msg)
                    } else {
                        try await self.manager.fetchBody(for: msg)
                    }
                    // Read BOTH the fetched body AND the refreshed header, THEN gate
                    // on a single mutation-site `!isRefetchingBody` and write
                    // SYNCHRONOUSLY — there is no `await` between the guard and the
                    // `return`, so a concurrent pull-to-refresh cannot interleave to
                    // clobber the body or blank the header (round-4/5 audit: guarding
                    // BEFORE the reads left a window; a refresh that begins during the
                    // fetch/reads bails us to `continue`, poll stays alive).
                    // `dbPool.pool` (raw), NOT `dbPool.read`: read back what the
                    // server fetch just wrote durably; no reason to block behind
                    // an in-flight merge. Matches loadBody's post-fetch reads.
                    // Reads and writes in one display turn (#992), so a refresh that
                    // read newer data publishes after this, never before it.
                    let published = await self.inDisplayTurn { () -> Bool in
                        let reread = try? await self.readUntilSettled { () async throws -> (MessageBody?, MessageHeader?, MessageHeader?) in
                            let body = try await self.dbPool.pool.read({ db in try MessageBody.fetchOne(db, key: rid) })
                            let header = try await self.dbPool.pool.read({ db in try MessageHeader.fetchOne(db, key: rid) })
                            // A missing row is gone only when no copy resolves either (#1020).
                            let copy = header == nil ? try await self.resolveMessageThrowing(compositeId: self.messageId) : nil
                            #if DEBUG
                            await self._displayReadHook?(.pollReread)
                            #endif
                            return (body, header, copy)
                        }
                        // A failed read keeps what is on screen and the poll goes on (#1020).
                        guard let reread else { return false }
                        let (freshBody, freshHeader, copy) = reread
                        guard !self.isRefetchingBody, !self.openRefused, let freshBody else { return false }
                        if let freshHeader, !self.rereadAdmits(freshHeader) {
                            self.refuseOpen()
                            return true
                        }
                        if freshHeader == nil {
                            guard let copy else {
                                // The email and every copy of it are gone: show it gone, not an empty screen.
                                self.showGone()
                                return true
                            }
                            // On IMAP a row under the same id in another folder is a different email:
                            // the shown email's witness refuses it, as at every re-read (#1507).
                            guard self.rereadAdmits(copy) else {
                                self.refuseOpen()
                                return true
                            }
                        }
                        self.messageBody = freshBody
                        self.isLoading = false
                        self.error = nil
                        // Header refresh (AI processing may have updated it)
                        if var refreshed = freshHeader {
                            self.applyOverlay(to: &refreshed)
                            self.message = refreshed
                        } else if copy?.id != rid {
                            // A copy resolves (another label's row on Gmail): publish no header and
                            // keep polling, so the next tick's header recovery opens the copy.
                            self.message = nil
                            return false
                        }
                        // A row only staged under the opened id (the merge has not written it yet)
                        // is the opened email itself: its header stays on screen.
                        self.loadThreadMessagesAsync()
                        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Body fetched via poll for \(rid.prefix(40))") }
                        BootProfiler.mark("detail body via poll SERVER fetch \(rid.prefix(24))")
                        return true
                    }
                    // Not published (a pull-to-refresh owns the body, or no body yet):
                    // stay alive for the next tick.
                    if published { return }
                } catch {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Poll fetch failed (attempt \(fetchAttempt)): \(error)") }
                    // End the poll on a refusal nothing will retract, rather than repeating it
                    // every 2s for the life of this view model. The fresh-read quarantine gate
                    // above already covers the recorded-flag case; this covers the one it
                    // structurally cannot see — a row with `bodyComplete = 1` whose `messageBody`
                    // was evicted and whose re-fetch overflows, which no writer will flag
                    // (`AND bodyComplete = 0`) and no reader will gate (`&& !bodyComplete`).
                    // Show the failure, stop paying for it; `refetchBody` (pull-to-refresh, the
                    // error's Retry button) is still the retry.
                    // (Found by audit.)
                    if BodyFetchRefusal.endsPolling(error) {
                        guard !self.isRefetchingBody else { continue }
                        self.error = error.localizedDescription
                        self.isLoading = false
                        self.loadThreadMessagesAsync()
                        return
                    }
                    // ⚠️ **NO REKEY RECOVERY HERE — REMOVED DELIBERATELY, DO NOT RE-ADD.**
                    //
                    // Rounds 3 and 4 of the audit each found a WRONG-MESSAGE (C3) hole in an
                    // attempt to self-heal this case, and the second was found in the fix for the
                    // first. Both had the same root: after `MessageHeaderRekey.finishMove` deletes
                    // and re-inserts the row, this view holds a key that no longer exists, and
                    // every candidate for "find the row it became" is a GUESS.
                    //   - Matching account-wide on `rfc822MessageId` can return a different copy of
                    //     the message (the Sent copy of a thread), silently swapping what the user
                    //     is reading.
                    //   - Scoping to (account, folder, RFC id) and requiring a unique match still
                    //     adopts the wrong row when the primary key vanished for a reason OTHER
                    //     than a move: `MessageHeaderRekey.apply`'s collision path deletes the
                    //     losing row, so the "sole remaining RFC match" is a DIFFERENT message.
                    // Post-deletion cardinality is not evidence that a rekey is what happened.
                    //
                    // The recovery was only ever a convenience: without it the body simply does not
                    // appear until the user leaves and reopens the message, at which point
                    // resolution runs fresh against the re-keyed row and works. That is ONE
                    // ordinary gesture, which is THE MANTRA's fail-closed-and-let-it-be case — and
                    // it is what shipped `v1.6.38` does. Trading a guaranteed-correct one-gesture
                    // recovery for an automatic one that can show someone else's mail is a bad
                    // trade at any probability. Registered as `IOS-BODY-004`.
                    //
                    // A live view no longer needs the reopen when the re-key is posted: the
                    // path that changed the key posts the old-to-new mapping it holds
                    // (`MailPointerMoves`), `applyPointerMoves` re-points this view, and the
                    // next tick fetches the new row. That is a mapping the producer recorded,
                    // not a match, so the rule above stands.
                }
            }
        }
    }

    /// Explicit user Retry from the Not-Found screen. `loadBody()` alone is a
    /// permanent no-op after a failed first run — the latches below memoize
    /// the failure and each must be reset for the retry to actually re-run:
    /// - `loadBodyCalled = false`: `loadBody` is single-shot (`.task` +
    ///   `.onAppear` dedup); without this reset the retry's `loadBody()`
    ///   returns on its first line and the user stays on an inert skeleton.
    /// - `tapResolveTask = nil`: the single-flight tap-resolve ladder memoizes
    ///   its result INCLUDING a failed (nil) run — a still-pending
    ///   `pendingProviderTapId` would `await` the same exhausted task and
    ///   instantly re-fail. Clearing it makes the retry run a FRESH ladder
    ///   (the message may have been staged/synced since the first attempt).
    /// - `messageNotFound = false`: swaps the Not-Found screen back to the
    ///   loading skeleton while the retry runs (loadBody re-sets it on a
    ///   genuine repeat failure).
    /// - `markReadOnOpenCalled = false` + the trailing `markReadOnOpenIfNeeded()`:
    ///   on the ORIGINAL tap-exhausted open, the view's `.task`/`.onAppear`
    ///   already invoked `markReadOnOpenIfNeeded()` — it latched true, then
    ///   bailed at its `resolveTapIfNeeded` guard. Those callers sit on the
    ///   stable outer body and never refire, so without this reset a
    ///   successful retry renders the message but the user's implicit
    ///   read-intention is silently dropped (never-drop-user-intention).
    ///   Re-running it after `loadBody()` flips isRead via the fast path; on
    ///   a still-exhausted retry it re-latches and bails at the same guard
    ///   harmlessly. (Same re-arm pattern as `seedFromStagedPublish`.)
    ///
    /// Re-entrancy: guarded by `retryInFlight`. The resets above are
    /// unconditional, so two overlapping invocations (double-tap before the
    /// button leaves screen, or a `.task` re-fire mid-retry) would each start
    /// an independent resolve ladder — and a LOSING duplicate that exhausts
    /// posts `.notificationTapUnresolved` and pops the view even though the
    /// winner resolved. MainActor serializes the flag accesses; the `defer`
    /// releases it whether the retry resolves or exhausts.
    func retryLoad() async {
        guard !retryInFlight else { return }
        retryInFlight = true
        defer { retryInFlight = false }
        loadBodyCalled = false
        messageNotFound = false
        openRefused = false
        tapResolveTask = nil
        markReadOnOpenCalled = false
        await loadBody()
        await markReadOnOpenIfNeeded()
    }

    /// A load whose resolve was cancelled (a `.task` cancelled as the app goes to the background)
    /// hands the rest to the body poll, which runs on a task of its own. A chat has no body to
    /// poll for: it runs the same load again on a task of its own, which the cancelled view task
    /// cannot cancel, and that load ends at the chat's stop (`guard loadsBody`). Nothing else would
    /// load it: going to the background brings no new appearance, and an appearance that comes
    /// before the cancelled read ends finds the load already started (ios#1764).
    private func deferAfterCancel() {
        if loadsBody {
            startBodyPoll()
        } else {
            loadBodyCalled = false
            Task { [weak self] in await self?.loadBody() }
        }
    }

    /// Test seam: the AI queue a chat's open asks for the action tag on (`askOpenedAction`), in
    /// place of the shared one; a test gives a queue of its own with its dispatch held. No input
    /// reaches the network, no production caller sets it.
    @ObservationIgnored var _aiQueueOverride: ActiveAIQueue?

    /// A chat's open asks for the opened email's action tag, as an open with a body does
    /// (`AccountManager.processOpenedMessage`), from the local search text: no body read and no
    /// server fetch (ios#1764). Decided from the header the open resolved; the queue's executor
    /// reads the row again before any model call.
    private func askOpenedAction(_ msg: MessageHeader) {
        guard let job = ActiveAIQueue.openedActionJob(msg) else { return }
        let queue = _aiQueueOverride ?? .shared
        Task { await queue.enqueueChatJobs([job], origin: "open action", first: true) }
    }

    func loadBody() async {
        guard !loadBodyCalled else { return }
        loadBodyCalled = true
        // Tap-timeline mark (debug-gated): pairs with "notifTap:" marks so an
        // open-lag decomposes into resolve vs body-load vs render in one file.
        let loadT0 = CFAbsoluteTimeGetCurrent()
        BootProfiler.mark("detail loadBody START \(messageId.prefix(24))")
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] loadBody vm=\(ObjectIdentifier(self)) msgId=\(messageId.prefix(40))")
        }
        defer {
            let ms = Int((CFAbsoluteTimeGetCurrent() - loadT0) * 1000)
            if ms >= 50 {
                BootProfiler.mark("detail loadBody DONE in \(ms)ms (body=\(messageBody != nil))")
            }
        }

        // Pending notification tap: resolve the PROVIDER id to a composite
        // header id first (single-flight ladder; the skeleton is on screen).
        // On failure the NSE never staged the message AND sync hasn't landed
        // it yet — this branch is only reachable for tap-sentinel opens
        // (resolveTapIfNeeded returns false only when a pendingProviderTapId
        // ladder exhausted). Contract: pop the detail view and land on the
        // inbox instead of stranding the user on Message-Not-Found — the
        // message will appear at the top of the inbox once sync lands
        // seconds later. `MailNavigationView` does the actual pop/nav on
        // `.notificationTapUnresolved`; `messageNotFound`/`isLoading` stay
        // set here as a backstop for the case where that observer isn't
        // mounted (cold-start edge, multi-column layouts) — Not-Found still
        // shows rather than a blank view.
        guard await resolveTapIfNeeded() else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — notification-tap resolve exhausted for \(messageId)") }
            // Pop post only when NOTHING is over or replacing this view.
            // Three independent gates, each covering a case the others can't:
            //  - `isViewVisible` (onAppear/onDisappear) — NAVIGATION-away: a
            //    disappeared VM's late exhaustion (user left mid-ladder, then
            //    re-tapped the SAME notification → a NEWER VM for the
            //    IDENTICAL sentinel resolved) must not pop the newer view —
            //    `shouldPopForUnresolvedTap`'s string equality can't
            //    distinguish VM instances, so instance staleness gates here.
            //  - `hasActivePresentation` — SAME-VIEW covers: sheets and
            //    fullScreenCovers do NOT fire the presenting view's
            //    onDisappear, and popping the detail view force-dismisses
            //    whatever is on top — worst case an OPEN COMPOSE DRAFT
            //    (never-drop-user-intention).
            //  - `PreviewFreezeGate.shared.isFrozen` — IMPERATIVE QuickLook:
            //    presented outside this view's tree (AttachmentListView, top
            //    view controller), invisible to both flags above; the global
            //    freeze gate is its signal.
            // When suppressed, the UNCONDITIONAL `messageNotFound`/`isLoading`
            // below genuinely leave Not-Found + a working Retry underneath /
            // on re-present.
            if isViewVisible && !hasActivePresentation && !PreviewFreezeGate.shared.isFrozen {
                NotificationCenter.default.post(name: .notificationTapUnresolved, object: nil, userInfo: ["messageId": messageId])
            }
            isLoading = false
            messageNotFound = true
            return
        }

        // Resolve message from DB with proper error handling.
        // GRDB 7.x throws CancellationError on async reads when the Task is
        // cancelled (e.g., SwiftUI .task during bg→fg transitions). Using try?
        // would mask this as "not found", so we use do/catch to distinguish.
        //
        // The read and the publish share one display turn (#992), as does the
        // re-resolve after the server sync below; the sync itself stays outside.
        var msg: MessageHeader?
        var cancelledInitialRead = false
        await inDisplayTurn {
          (msg, cancelledInitialRead) = await readUntilSettled { () -> (MessageHeader?, Bool) in
            var msg: MessageHeader?
            do {
                var mid = messageId
                // `dbPool.pool` (raw), NOT `dbPool.read`: the async `dbPool.read` awaits
                // `mergeIfStagingPending()` first (PriorityGate :203), so it BLOCKS this header
                // resolve behind an in-flight merge — and it runs SEQUENTIALLY before the body
                // read below, so it gates the entire open (the ~5s that preceded the body on a
                // notif-tap, boot_logs 3). The header is already on screen from seedAtInit's
                // staged snapshot; this is the durable refresh, so a nil-fast raw read →
                // resolveMessageAsync (raw + staged fallback) keeps the open off the merge path.
                // `.pool` honors a `_dbPoolOverride` test pool.
                msg = try await dbPool.pool.read { [mid] db in try MessageHeader.fetchOne(db, key: mid) }
                // The view followed a move of its row during that read
                // (`applyPointerMoves`): what was read may be the row the move
                // deleted, so read the row the view follows now.
                while mid != messageId {
                    mid = messageId
                    msg = try await dbPool.pool.read { [mid] db in try MessageHeader.fetchOne(db, key: mid) }
                }
            } catch is CancellationError {
                return (nil, true)
            } catch {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — DB read error: \(error)") }
            }
            if msg == nil {
                msg = await resolveMessageAsync(compositeId: messageId)
            }
            #if DEBUG
            await _displayReadHook?(.openResolve)
            #endif
            return (msg, false)
          }
            if !cancelledInitialRead, let msg { publishOpened(msg) }
        }
        guard !openRefused else { return }
        if cancelledInitialRead {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — task cancelled during initial DB read, deferring (body poll, or a chat's own reload)") }
            BootProfiler.mark("detail loadBody CANCELLED (initial read) → poll")
            deferAfterCancel()
            return
        }

        // Server fallback: if still not found locally, sync the original folder and retry.
        // Skip if task was cancelled — all async DB reads fail with CancellationError
        // in a cancelled task, so nil doesn't mean "not found".
        if msg == nil && !Task.isCancelled {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — local resolve failed for \(messageId), attempting server sync fallback") }
            await syncOriginalFolder()
            await inDisplayTurn {
                msg = await readUntilSettled {
                    let resolved = await resolveMessageAsync(compositeId: messageId)
                    #if DEBUG
                    await _displayReadHook?(.openResolveAfterSync)
                    #endif
                    return resolved
                }
                if let msg { publishOpened(msg) }
            }
            guard !openRefused else { return }
        }

        guard let msg else {
            if Task.isCancelled {
                // Task cancelled (e.g., SwiftUI .task during bg→fg transition).
                // Don't mark as "not found" — defer to bodyPoll which runs in an
                // independent Task immune to parent cancellation (a chat runs its
                // load again instead: `deferAfterCancel`).
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — task cancelled, deferring (body poll, or a chat's own reload)") }
                BootProfiler.mark("detail loadBody CANCELLED (resolve) → poll")
                deferAfterCancel()
                return
            }
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — message not found after server fallback: \(messageId)") }
            isLoading = false
            messageNotFound = true
            return
        }

        // The thread's other emails are local rows, and none of what the scan reads comes with the
        // body (the body fetch writes the snippet, the body flags and the AI fields), so their read
        // starts now, not after the body, which may come from the server (ios#1757). A chat read
        // before it slides in (`ChatThreadOpened.read`) then waits for local reads only. While a
        // preview shows, the read waits for its end as any thread reload does (`reloadThread`), and
        // that read before the slide ends without it, so the tap still opens its chat.
        if PreviewFreezeGate.shared.isFrozen {
            pendingThreadRefreshOnRelease = true
            threadReadEnded = true
        } else {
            loadThreadMessagesAsync()
        }

        // User tap on a message body counts as "accessed" — bump LRU on every
        // asset (kind=0 inline images + kind=1 attachments) belonging to this
        // message so eviction doesn't drop a message the user is actively
        // reading. Single UPDATE in BodyAssetStore's manifest DB; fire-and-forget.
        // This is the SOLE bump site for opened-message access (the WKURLSchemeHandler
        // does NOT bump per-image).
        BodyAssetStore.bumpMessageAccess(contentKey: ContentKey(rawValue: msg.id))

        // Opening a message is a user action in its folder, wherever it was
        // opened from (a folder, a search result, a chat or AI answer): the folder
        // is followed and its whole content reconciled (#1109,
        // `SyncEngine.folderAccessed`). Started when this load ends, whichever way
        // it ends, on its own task: the open never waits for it, and the folder's
        // catch-up requests never queue ahead of this message's body request on a
        // provider's shared request slots.
        let accessedAccountId = msg.accountId
        let accessedFolderId = msg.folderId
        defer {
            if accessesFolder {
                Task.detached(priority: .utility) { [manager] in
                    await manager.syncEngine.folderAccessed(accountId: accessedAccountId, folderIds: [accessedFolderId])
                }
            }
        }

        // A chat stops here: the email is resolved and its thread read, and it shows no body. It
        // still asks for the opened email's action tag, from the local search text.
        guard loadsBody else {
            isLoading = false
            askOpenedAction(msg)
            return
        }

        // Mark-as-read on open lives in `markReadOnOpenIfNeeded()` — called
        // from the view's `.task`/`.onAppear` on its own unstructured Task so
        // that cancellation of this body-load path (GRDB 7.x throws
        // CancellationError on async reads in cancelled Tasks, which the
        // early-return to `startBodyPoll()` above honors) does not skip the
        // read-flip. Body load and read-flip are independent intents.

        // Check if body already loaded (use resolvedId which may differ from messageId)
        let rid = resolvedId
        do {
            // `dbPool.pool` (raw DatabasePool), NOT `dbPool.read`: the read-through
            // `PrioritizedDatabase.read` runs the staging merge FIRST, blocking this body
            // cache-check behind an in-flight merge — measured 7.8s on a notif-tap during
            // the cold-start foreground herd (merge.phase1 stalled 5s, then the read queued
            // behind the fullSync writes). Reading the raw pool: a durable body returns
            // instantly; a not-yet-merged body returns nil FAST so we fall through to the
            // STAGED fallback below (value-identical bytes the merge will commit). Uses
            // `dbPool.pool` (NOT `AppDatabase.rawPool`) so a `_dbPoolOverride` test pool is
            // still honored. Mirrors `resolveProviderTap`, whose tiers rawPool for this reason.
            if let existingBody = try await dbPool.pool.read({ db in try MessageBody.fetchOne(db, key: rid) }) {
                // Body already loaded — trigger priority AI processing if needed.
                // Matches TB's onMessagesDisplayed direct path: when user opens a message
                // with a body but missing AI state, process immediately (bypasses queue).
                BootProfiler.mark("detail body CACHE HIT \(rid.prefix(24))")
                // Fills an empty slot only (ADR-IOS-049 #992): a body another
                // reader already showed is never replaced by this late read.
                if messageBody == nil { messageBody = existingBody }
                isLoading = false
                enqueueAsShown { [manager] in
                    await manager.processOpenedMessage(msg)
                }
                return
            }
        } catch is CancellationError {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — task cancelled during body check, deferring to body poll") }
            BootProfiler.mark("detail loadBody CANCELLED (body check) → poll")
            startBodyPoll()
            return
        } catch {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — body read error: \(error)") }
        }
        // ADR-IOS-049 (notification tap): GRDB missed, but the NSE already
        // fetched + rendered this body into staging — synthesize it for DISPLAY
        // now instead of waiting on phase-2's durable write (1.5–5.6s measured
        // under backfill I/O), the 2s body-poll cadence, or a needless network
        // re-fetch. Durability stays phase-2's job; the staged bytes are the
        // SAME ones it will commit, so the later durable row is value-identical
        // (no poll needed — AI-field refreshes reach the open detail view via
        // the existing `.messageDataDidChange` observers).
        if let stagedBody = NSEDataBridge.stagedBodyFallback(headerId: rid) {
            BootProfiler.mark("detail body from STAGED snapshot (phase-2 not durable yet) \(rid.prefix(24))")
            // Fills an empty slot only, as the cache hit above.
            if messageBody == nil { messageBody = stagedBody }
            isLoading = false
            enqueueAsShown { [manager] in
                await manager.processOpenedMessage(msg)
            }
            return
        }
        // Oversized-metadata quarantine (`bodyMetadataOversized`, stop-gap for the
        // IMAP response-parser overflow). The metadata FETCH for this message
        // overflowed the parser's read buffer on a previous attempt, so the body
        // could not be retrieved and the body queues have stopped offering it.
        //
        // Present the SAME state a fetch that just failed would leave behind —
        // `error` set, not loading, no body — instead of attempting a fetch that
        // this build cannot complete. Owner decision 2026-09-01: showing "unable to
        // load" immediately is the honest, cheap answer; a real attempt here costs a
        // full TCP+TLS+LOGIN+SELECT (the parser overflow marks the folder connection
        // unhealthy, so the retry cannot reuse it) and ends in this same state.
        //
        // Deliberately NO `startBodyPoll()`: nothing is fetching this body in the
        // background — the flag is precisely what removed it from both queues — so a
        // 2s poll would spin forever against a row that cannot change.
        //
        // That is NOT the only way a poll can end up behind a flagged row, which is why
        // the poll carries the same gate. This function starts one on each of its three
        // cancelled-read exits (all of which return BEFORE this branch), and
        // `refetchBody` restarts one whenever an explicit retry produced no body. The
        // poll's own quarantine check ends those.
        //
        // Placed AFTER the durable-body and NSE-staged lookups above on purpose: if
        // bytes exist by any route, show them. The flag records one failed wire
        // attempt, not a verdict that content is unobtainable, so `refetchBody`
        // (pull-to-refresh, the error's Retry button) still performs a genuine retry — that is the user's escape
        // hatch, and it is why this returns rather than latching anything.
        // `&& !msg.bodyComplete` is a FAIL-SAFE, not the primary defence. Every success
        // write clears the flag, so a row with a body should never reach here carrying
        // one — but `bodyComplete = 1` means a body demonstrably existed, and the cache
        // deleters (`BodyAssetMaintenance.dropMessage`, `wipeAll(.inlineImage)`,
        // `SyncEngine.runEvictStaleBodies` / `runPruneIfOverBudget`) delete
        // the `messageBody` row while deliberately leaving `bodyComplete = 1`, relying
        // on THIS function's cache-miss fetch as their only recovery. Refusing that
        // fetch on a stale flag would make an already-fetched message permanently
        // unopenable, so a future writer of `bodyComplete = 1` that forgets to clear the
        // flag costs a wasted round trip here rather than a broken message.
        if msg.isBodyQuarantined {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Body quarantined (oversized metadata FETCH) — reporting load failure without a fetch for \(rid.prefix(40))") }
            BootProfiler.mark("detail body OVERSIZED-QUARANTINED → report failure \(rid.prefix(24))")
            error = BodyFetchRefusal.quarantinedMessage
            isLoading = false
            return
        }
        // Address-corroboration pre-gate (`BodyAddressGate`). `optimisticMoveToFolder`
        // leaves the row at (destination folder, SOURCE UID) with a nil epoch until the
        // drain's `finishMove` re-keys it — and on IMAP that address names a DIFFERENT
        // message. Poll instead of fetching, so the user sees the same pending state as any
        // other in-flight body rather than a blank one. The authoritative refusal is in
        // `BodyFetchProcessor.process`.
        //
        // ⚠️ **The poll never guesses a replacement row:** the catch below refuses to (every
        // version that guessed one had a wrong-message hole). It reads the view's own
        // `resolvedId` and `message` on every tick, and the view follows a committed move of
        // the row it shows by the posted move, not by matching (`applyPointerMoves`:
        // `publishMoveFinish` and the sync's UID remap post one). So after the drain's
        // `finishMove` the next tick reads the moved row's id and address. Before views
        // followed posted moves, a detail opened from Search or Reminders kept the stale id and
        // the only recovery was backing out and reopening (`IOS-BODY-004`); a detail opened
        // from a list or a chat pill was rebuilt on the new id instead. (This comment once
        // claimed "the body lands once the move completes, or once the next sync re-stamps the
        // epoch", which the poll could observe neither of.)
        if await manager.bodyFetchIsBlockedByPendingAddress(for: msg) {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — address not corroborated (move in flight), polling for \(rid.prefix(40))") }
            isLoading = true
            startBodyPoll()
            return
        }
        // If the body queue is already fetching this message, don't compete for the
        // IMAP connection — just poll until the background fetch completes. Competing
        // causes "cannot connect" errors because the folder connection is locked.
        let queuedInBackground = await ActiveBodyQueue.shared.isQueuedOrInFlight(headerId: rid)
        if queuedInBackground {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Body in-flight via background queue — polling for \(rid.prefix(40))") }
            isLoading = true
            startBodyPoll()
            return
        }

        isLoading = true
        BootProfiler.mark("detail body MISS everywhere → SERVER fetch \(rid.prefix(24))")
        // Kept so the poll decision below can inspect the refusal CLASS. `self.error` holds
        // only `localizedDescription`, and it is deliberately not set for a connection
        // error, so it cannot answer "will anything retract this?".
        var lastFetchError: Error?
        do {
            if let override = _fetchBodyOverride {
                try await override(msg)
            } else {
                try await fetchBodyWithRetry(for: msg)
            }
        } catch is CancellationError {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] loadBody — task cancelled during fetch, deferring to body poll") }
            BootProfiler.mark("detail loadBody CANCELLED (fetch) → poll")
            startBodyPoll()
            return
        } catch {
            lastFetchError = error
            if !SyncEngine.isConnectionError(error) {
                self.error = error.localizedDescription
            }
        }
        isLoading = false

        // Refetch message in case AI processing updated it during body fetch.
        // `dbPool.pool` (raw), NOT `dbPool.read`: these read back what the server
        // fetch above just wrote durably — no reason to block behind an in-flight
        // merge (`PrioritizedDatabase.read` awaits `mergeIfStagingPending` first).
        // Matches the header/body-cache reads at the top of `loadBody`.
        // Read and published in one display turn (#992).
        await inDisplayTurn {
            let postFetchId = resolvedId
            let postFetchHeader: MessageHeader?
            let copy: MessageHeader?
            do {
                (postFetchHeader, copy) = try await readUntilSettled { () async throws -> (MessageHeader?, MessageHeader?) in
                    let header = try await dbPool.pool.read({ db in try MessageHeader.fetchOne(db, key: postFetchId) })
                    // A missing row is gone only when no copy resolves either (#1020).
                    let copy = header == nil ? try await resolveMessageThrowing(compositeId: messageId) : nil
                    #if DEBUG
                    await _displayReadHook?(.openReread)
                    #endif
                    return (header, copy)
                }
            } catch {
                // A failed read keeps what is on screen (#1020).
                return
            }
            guard !openRefused else { return }
            if let postFetchHeader, !rereadAdmits(postFetchHeader) {
                refuseOpen()
                return
            }
            if postFetchHeader == nil {
                guard let copy else {
                    // The email and every copy of it are gone: show it gone, not an empty screen (#1020).
                    showGone()
                    return
                }
                // On IMAP a row under the same id in another folder is a different email:
                // the shown email's witness refuses it, as at every re-read (#1507).
                guard rereadAdmits(copy) else {
                    refuseOpen()
                    return
                }
            }
            if var refreshed = postFetchHeader {
                applyOverlay(to: &refreshed)
                message = refreshed
            } else if copy?.id != postFetchId {
                // A copy resolves (another label's row on Gmail): publish none, and the body
                // poll's header recovery opens the copy (the poll starts below).
                message = nil
            }
            // A row only staged under the opened id (the merge has not written it yet) is the
            // opened email itself: its header stays on screen.
            do {
                messageBody = try await dbPool.pool.read { db in try MessageBody.fetchOne(db, key: postFetchId) }
            } catch {
                // A failed read keeps the body on screen (#1020).
            }
        }
        // Shown gone (#1020) or refused: nothing to poll for.
        guard !openRefused, !messageNotFound else { return }
        // No thread read here: the open read the thread at once (above), and the body fetch writes no
        // other email and none of the thread's keys (ios#1757). New replies come in through sync's
        // merge refresh (`refreshAfterMergeCommit`).

        // If body is still nil after all attempts, start polling as a safety net.
        // Covers: connection errors (where self.error stays nil), lock timeouts,
        // or any transient failure. A reconnect or background path may still
        // write the body to DB later.
        //
        // ⚠️ Except behind a refusal nothing will retract. The poll re-enters
        // `AccountManagerFetch.fetchBody` every 2s and is bounded only by this view model's
        // lifetime, so for an overflow or a recorded quarantine it repeats a full
        // TCP + TLS + LOGIN + SELECT forever — the exact cost the quarantine exists to stop.
        // The quarantine case is also caught by the poll's own fresh-read gate; the OVERFLOW
        // case is not reachable there, because a row that already has `bodyComplete = 1`
        // (fetched once, `messageBody` later evicted) is invisible to both the flag's writer
        // and `isBodyQuarantined`. See `BodyFetchRefusal.endsPolling`. (Found by audit.)
        // A copy resolved at the re-read with its body already shown (`message` nil): the poll's
        // header recovery opens the copy (#1020).
        if messageBody == nil || message == nil, !(lastFetchError.map(BodyFetchRefusal.endsPolling) ?? false) {
            startBodyPoll()
        }
    }

    /// Publishes `loadBody`'s resolved header. Overlay goes on a separate copy
    /// for UI state — the caller's `msg` stays DB-faithful so downstream
    /// fetchBody/processOpenedMessage use the real (unmoved) folderPath, not an
    /// optimistic overlay value. Called inside a display turn.
    @discardableResult
    private func publishOpened(_ msg: MessageHeader) -> Bool {
        guard openAdmits(msg) else {
            refuseOpen()
            return false
        }
        var displayMsg = msg
        applyOverlay(to: &displayMsg)
        if message == nil {
            // Skeleton → content: dissolve (withAnimation at the mutation site,
            // NEVER .animation(_:value:) on the List's ancestors — feedback-loop
            // hang, see UX rules). Later refreshes assign without animation.
            withAnimation(Theme.detailContentDissolve) { message = displayMsg }
        } else {
            message = displayMsg
        }
        return true
    }

    func refetchBody() async {
        guard !openRefused else { return }
        isRefetchingBody = true
        defer { isRefetchingBody = false }
        let rid = resolvedId
        let previousBody: MessageBody?
        if let messageBody {
            previousBody = messageBody
        } else {
            previousBody = try? await dbPool.read { db in
                try MessageBody.fetchOne(db, key: rid)
            }
        }
        if messageBody == nil { messageBody = previousBody }

        if let msg = message, await manager.bodyFetchIsBlockedByPendingAddress(for: msg) {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] Skipped — address not corroborated (move in flight) for \(rid.prefix(40))") }
            return
        }
        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] Starting refetchBody for rid=\(rid.prefix(40))") }

        // Refetch message (with fallback), read and published in one display turn (#992)
        let resolved: MessageHeader? = await inDisplayTurn {
            let read: MessageHeader?
            do {
                read = try await readUntilSettled { () async throws -> MessageHeader? in
                    var msg = try await dbPool.read({ db in try MessageHeader.fetchOne(db, key: rid) })
                    if msg == nil {
                        // Throwing: a failed resolve keeps the screen, never shows it gone (#1020).
                        msg = try await resolveMessageThrowing(compositeId: messageId)
                    }
                    #if DEBUG
                    await _displayReadHook?(.refetchResolve)
                    #endif
                    return msg
                }
            } catch {
                // A failed read keeps what is on screen (#1020).
                return nil
            }
            guard var msg = read else {
                // The email has no row any more: show it gone, not the email it was (#1020).
                showGone()
                return nil
            }
            guard rereadAdmits(msg) else {
                refuseOpen()
                return nil
            }
            applyOverlay(to: &msg)
            message = msg
            return msg
        }
        guard !openRefused else { return }
        guard let msg = resolved else {
            // Shown gone in the turn above, or the read failed and the screen stays as it was.
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] No message after resolve (gone=\(messageNotFound))") }
            return
        }
        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] Resolved message: id=\(msg.id.prefix(40)) folderPath=\(msg.folderPath) messageId=\(msg.messageId.prefix(30))") }

        isLoading = messageBody == nil
        error = nil
        messageNotFound = false

        // Run fetch in an unstructured Task so .refreshable's cooperative
        // cancellation doesn't kill the URLSession request (NSURLErrorCancelled -999).
        // URLSession.data() checks Task.isCancelled and aborts the HTTP request;
        // .refreshable may cancel its task when the view tree changes mid-refresh.
        let fetchMsg = msg
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                defer { continuation.resume() }
                do {
                    if let override = self._fetchBodyOverride {
                        try await override(fetchMsg)
                    } else {
                        try await self.fetchBodyWithRetry(
                            for: fetchMsg,
                            replaceExistingBody: true)
                    }
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] fetchBodyWithRetry succeeded") }
                } catch {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Refetch] fetchBodyWithRetry failed: \(error)") }
                    if !SyncEngine.isConnectionError(error) {
                        self.error = error.localizedDescription
                    }
                }
                await self.inDisplayTurn {
                    let postRefetchId = self.resolvedId
                    let refreshedBody = try? await self.dbPool.read { db in
                        try MessageBody.fetchOne(db, key: postRefetchId)
                    }
                    #if DEBUG
                    await self._displayReadHook?(.refetchReread)
                    #endif
                    self.messageBody = refreshedBody ?? previousBody
                    if refreshedBody != nil { self.bodyReloadToken &+= 1 }
                }
                if DebugModeManager.isLoggingEnabled() {
                    let htmlLen = self.messageBody?.htmlContent?.count ?? 0
                    BackgroundSyncLogger.logDebug("[Refetch] Body loaded: htmlLen=\(htmlLen)")
                }
                self.isLoading = false
                if self.messageBody == nil {
                    self.startBodyPoll()
                }
                self.loadThreadMessagesAsync()
            }
        }
    }

    // MARK: - Gestures run under the stamp the view was opened with

    /// True when a row this view shows sits in a folder whose ids were reset
    /// after the view was opened (ADR-IOS-115): its id may now name a different
    /// email. In memory only (no read). A gesture on such a row records
    /// nothing, so the screen keeps showing the true state; reopening the email
    /// acts normally.
    private func shownRowWasReset(_ msg: MessageHeader) -> Bool {
        FolderResetGeneration.$gestureStamp.withValue(openStamp) {
            FolderResetGeneration.refuses(headerId: msg.id, accountId: msg.accountId)
        }
    }

    /// Every gesture of this view enqueues through here, never through
    /// `enqueueWriteFromSynchronousContext` directly (fenced by
    /// `GestureProducerStampFenceTests`): the queued work is checked against
    /// `openStamp` when it runs, which also covers a reset finishing between
    /// the gesture and its write.
    private func enqueueAsShown(_ work: @escaping @Sendable () async -> Void) {
        FolderResetGeneration.$gestureStamp.withValue(openStamp) {
            manager.enqueueWriteFromSynchronousContext(work)
        }
    }

    /// `registerGestureIntent` under `openStamp`; see `enqueueAsShown`.
    private func registerIntentAsShown(id: String, _ intent: AccountManager.GestureIntent) {
        FolderResetGeneration.$gestureStamp.withValue(openStamp) {
            manager.registerGestureIntent(id: id, intent)
        }
    }

    /// Returns false when the archive was a no-op (no archive folder, or the
    /// message is already in it) — callers must not dismiss/flash in that case.
    @discardableResult
    func archive() -> Bool {
        guard let message else { return false }
        return archiveMessage(message)
    }

    /// Returns false when the delete was a no-op (no trash folder, or the
    /// message is already in it) — callers must not dismiss/flash in that case.
    @discardableResult
    func delete() -> Bool {
        guard let message else { return false }
        return deleteMessage(message)
    }

    func toggleRead() {
        guard let message, !shownRowWasReset(message) else { return }
        let wasRead = message.isRead
        let newIsRead = !wasRead
        self.message?.isRead = newIsRead
        localChangeEpoch += 1
        // Gesture intents on the same id coalesce to the NET target
        // (ADR-IOS-057) — see `InboxViewModel.toggleRead`'s doc comment.
        registerIntentAsShown(id: message.id, .isRead(target: newIsRead, baseline: wasRead))
        setCopiesRead(of: message, isRead: newIsRead)
    }

    /// Returns false when the archive was a no-op (no archive folder, or the
    /// message is already in it) — callers must not dismiss/flash in that case.
    @discardableResult
    func archiveMessage(_ msg: MessageHeader) -> Bool {
        archiveMessages([msg])
    }

    /// Archives emails that share one folder (a chat's members, or one email) as ONE action: one
    /// undo entry and one queued move, as `InboxViewModel.archiveThread` does for a collapsed row.
    /// Returns false when nothing was recorded — callers must not dismiss/flash in that case.
    @discardableResult
    func archiveMessages(_ msgs: [MessageHeader]) -> Bool {
        guard let first = msgs.first else { return false }
        let stored = storedRowsForRoleMove(msgs)
        // Archive-from-Archive is a no-op: no undo entry, no overlay, no queued
        // move. Role check first — accounts can carry more than one folder of
        // the same role (e.g. iCloud "Trash" + "Deleted Messages") and the
        // canonical lookup below is fetchOne-arbitrary among them.
        guard stored.role != .archive, stored.role != .drafts else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] detail archiveMessage suppressed — already archived: \(first.id)")
            return false
        }
        guard let archiveFolder = lookupFolder(accountId: first.accountId, role: .archive) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Queue] ERROR: no archive folder for account \(first.accountId)") }
            return false
        }
        guard first.folderPath != archiveFolder.path else { return false }
        // Archive's destination is never the inbox (guarded above), so each
        // member's `isInInbox` alone determines "leaving the inbox" (F6) — clears
        // the tag in the overlay so the mid-drain window doesn't flash it.
        // `isRead` rides the same coalesced entry (mark-as-read-on-archive/
        // delete, default ON) — see `InboxViewModel.archive(_:)`.
        return recordMove([MoveGroup(msgs: stored.msgs, toPath: archiveFolder.path, toFolderId: archiveFolder.id,
                                     destIsInbox: false)], roleMove: true)
    }

    /// What an archive or delete of emails that share one folder reads as it starts, in one read:
    /// that folder's role, and `msgs` with the read state as stored (or staged) and a pending read
    /// change on top, so Undo marks unread only an email this action marked read. The open screen
    /// can hold an older read state (sync posts no per-row change for it). As `recordChatMove`, the
    /// overlay is taken before the read. An email neither stored nor staged keeps the read state
    /// shown; if the read fails, every email does and the role is unknown, and the action goes on.
    private func storedRowsForRoleMove(_ msgs: [MessageHeader]) -> (role: FolderRole?, msgs: [MessageHeader]) {
        let overlay = manager.snapshotOverlay()
        guard let stored = lookupChatRows(msgs) else { return (nil, msgs) }
        let recorded = msgs.map { msg in
            guard let row = stored.rows[msg.id] else { return msg }
            var recorded = msg
            recorded.isRead = manager.overlayAdjustedSnapshot(row, in: overlay).isRead
            return recorded
        }
        return (msgs.first.flatMap { stored.roles[$0.folderId] }, recorded)
    }

    /// Mirror the mark-as-read-on-archive/delete flip onto the in-memory rows
    /// the detail view renders, so the on-screen read state doesn't lag the DB
    /// write. Same dual-update shape as `toggleRead` / `applyManualTag`: the
    /// primary `message` when it is the one being acted on, and the matching
    /// thread card, which `updateThreadMessageFolder` deliberately KEEPS
    /// VISIBLE after an archive/delete (it only relabels its location).
    /// Called only when the action's own snapshot of the setting is on. `msg` may hold the stored
    /// read state (`recordChatMove`, `storedRowsForRoleMove`), so it does not say what the card on screen shows.
    private func markReadOnArchiveDeleteInMemory(_ msg: MessageHeader) {
        localChangeEpoch += 1
        if msg.id == message?.id { message?.isRead = true }
        if let idx = threadMessages.firstIndex(where: { $0.id == msg.id }) {
            threadMessages[idx].isRead = true
        }
    }

    /// Returns false when the delete was a no-op (no trash folder, or the
    /// message is already in it) — callers must not dismiss/flash in that case.
    @discardableResult
    func deleteMessage(_ msg: MessageHeader) -> Bool {
        deleteMessages([msg])
    }

    /// Deletes emails that share one folder as ONE action — see `archiveMessages(_:)`.
    @discardableResult
    func deleteMessages(_ msgs: [MessageHeader]) -> Bool {
        guard let first = msgs.first else { return false }
        if DebugModeManager.isLoggingEnabled() {
            for msg in msgs {
                var effective = msg
                applyOverlay(to: &effective)
                let rawRole = lookupFolderRole(msg.folderId)?.rawValue ?? "<unknown>"
                let effectiveRole = lookupFolderRole(effective.folderId)?.rawValue
                    ?? "<unknown>"
                BackgroundSyncLogger.logInbox(
                    "[RoleActionTrace] detail action=delete phase=received id=\(msg.id) "
                        + "raw={folderId=\(msg.folderId) folderPath=\(msg.folderPath) role=\(rawRole)} "
                        + "effective={folderId=\(effective.folderId) "
                        + "folderPath=\(effective.folderPath) role=\(effectiveRole)} "
                        + manager.roleActionOverlayDiagnostic(id: msg.id))
            }
        }
        AccountManager.logDeleteTrace(accountId: first.accountId, messages: msgs, callSite: "MessageDetailViewModel.deleteMessage")
        let stored = storedRowsForRoleMove(msgs)
        // Delete-from-Trash is a no-op: no undo entry, no overlay, no queued
        // move. Role check first — see archiveMessages for why.
        guard stored.role != .trash else {
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] detail action=delete phase=refused "
                    + "id=\(first.id) reason=rawRole "
                    + manager.roleActionOverlayDiagnostic(id: first.id))
            BackgroundSyncLogger.logInbox("[NoOpGuard] detail deleteMessage suppressed — already in trash: \(first.id)")
            return false
        }
        guard let trashFolder = lookupFolder(accountId: first.accountId, role: .trash) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Queue] ERROR: no trash folder for account \(first.accountId)") }
            return false
        }
        guard first.folderPath != trashFolder.path else { return false }
        for msg in msgs {
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] detail action=delete phase=record "
                    + "id=\(msg.id) source=\(msg.folderPath) "
                    + "destination=\(trashFolder.path)")
        }
        // Delete's destination is never the inbox (guarded above), so
        // `isInInbox` alone determines "leaving the inbox" (F6).
        // `isRead` rides the same coalesced entry — see `archiveMessages(_:)`.
        guard recordMove([MoveGroup(msgs: stored.msgs, toPath: trashFolder.path, toFolderId: trashFolder.id,
                                    destIsInbox: false)], roleMove: true) else { return false }
        for msg in msgs {
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] detail action=delete phase=overlayRecorded "
                    + "id=\(msg.id) "
                    + manager.roleActionOverlayDiagnostic(id: msg.id))
        }
        return true
    }

    /// One account's share of a move: its emails and the folder in that account they go to.
    private struct MoveGroup {
        let msgs: [MessageHeader]
        let toPath: String
        let toFolderId: String
        let destIsInbox: Bool
    }

    /// The one recording shape shared by archive/delete/move: ONE undo entry for every email
    /// (memory 061: a thread action is one grouped undo, never a loop of single actions), the
    /// overlay, one queued move per group, then each card relabelled in place. One group per
    /// account: a whole chat can span accounts, and each account's emails go to that account's
    /// folder. `roleMove` selects mark-as-read-on-archive/delete (archive, delete); a move
    /// to a user-CHOSEN folder is deliberately not in that scope — see
    /// `AccountManager.markReadOnArchiveDeleteKey`.
    ///
    /// Returns false, recording nothing, when nothing was recorded: no undo
    /// entry could be made, or a row's folder was reset since the view opened
    /// (`shownRowWasReset`; the whole action is refused, as it is one undo).
    @discardableResult
    private func recordMove(_ groups: [MoveGroup], roleMove: Bool) -> Bool {
        guard !groups.contains(where: { group in group.msgs.contains { shownRowWasReset($0) } }) else { return false }
        let marksRead = roleMove && AccountManager.markReadOnArchiveDeleteEnabled
        guard let undo = UndoableAction.move(
            groups.map { .init(messages: $0.msgs, toPath: $0.toPath) }, marksRead: marksRead) else { return false }
        UndoService.shared.push(undo)
        for group in groups {
            for msg in group.msgs {
                // A card moved again before its first move ran keeps the row
                // from before the first: a reset refuses both moves.
                if preMoveRows[msg.id] == nil {
                    preMoveRows[msg.id] = threadMessages.first(where: { $0.id == msg.id })
                        ?? (message?.id == msg.id ? message : nil)
                }
                manager.retainOverlayEntry(id: msg.id)
                manager.registerMutation(id: msg.id, mutation: .init(
                    isRead: marksRead ? true : nil,
                    folderId: group.toFolderId,
                    actionTag: (msg.isInInbox && !group.destIsInbox) ? .some(nil) : nil))
                if marksRead { markReadOnArchiveDeleteInMemory(msg) }
            }
            enqueueMove(group.msgs, to: group.toPath, markReadFirst: marksRead)
            for msg in group.msgs {
                updateThreadMessageFolder(msg, newFolderPath: group.toPath, newFolderId: group.toFolderId,
                                          isInInbox: group.destIsInbox)
            }
        }
        return true
    }

    /// Update a thread message's folder info in-place after a move operation.
    /// The card stays visible but shows the new location. `isInInbox` reflects the
    /// destination: archive/delete move OUT of inbox (false); a generic move may target
    /// the Inbox (true), which must re-enable inbox-only UI (tags, summary, triage).
    /// Internal (not `private`) so tests can drive the locally-moved-bubble
    /// preserve contract without a full archive/delete flow (folders + IMAP drain).
    ///
    /// The tag clear mirrors `tagSortOrder` — see `applyOverlay(to:)` for why a
    /// pair written apart on a thread header reaches a durable write.
    ///
    /// This site runs AFTER its caller's `UndoService.push`, so it cannot
    /// corrupt THAT action's member; it corrupts a LATER one. The card stays on
    /// screen showing its new location, and the row it leaves behind is
    /// `(actionTag: nil, tagSortOrder: <the old tag's bucket>)`. The next thread
    /// reload carries that exact in-memory row forward verbatim while the move
    /// is still pinned (`localMovePins` → the append-current-row branch of
    /// `loadThreadMessagesAsync`), `recomputeThreadSplit` copies it into
    /// `earlierMessages`/`laterMessages`, and `MessageDetailView.cardRow`'s
    /// swipe Delete / Move buttons hand that copy to `deleteMessage` /
    /// `moveMessage` — neither of which is guarded against a row already out of
    /// the inbox. `executeTaggedAction` is NOT a route here (it early-returns on
    /// a nil `actionTag`), which is exactly why this member is easy to miss.
    func updateThreadMessageFolder(_ msg: MessageHeader, newFolderPath: String, newFolderId: String, isInInbox newIsInInbox: Bool = false) {
        guard let idx = threadMessages.firstIndex(where: { $0.id == msg.id }) else { return }
        localChangeEpoch += 1
        threadMessages[idx].folderPath = newFolderPath
        threadMessages[idx].folderId = newFolderId
        threadMessages[idx].isInInbox = newIsInInbox
        threadMessages[idx].actionTag = nil
        threadMessages[idx].tagSortOrder = 99
        localMovePins[msg.id, default: 0] += 1
    }

    /// The single queued-move protocol shared by archive/delete/move: execute
    /// the move, drop the (coalesced) overlay entry, then end THIS op's pin
    /// window — all INSIDE the queued closure.
    /// `enqueueWriteFromSynchronousContext` returns at ADMISSION time (before
    /// the actor hop may even append the closure), so a continuation after it
    /// would un-pin before the move has executed (zero-width pin window — the
    /// round-9 defect, which shipped in three hand-kept copies; one helper
    /// keeps the protocol in lockstep).
    /// `markReadFirst` has NO DEFAULT on purpose: it selects the
    /// mark-as-read-on-archive/delete composition. It is the action's own
    /// snapshot, taken in `recordMove` as the action starts: on for archive and
    /// delete while the setting was on then, always off for a move to a chosen
    /// folder. A default would let a future caller silently pick one without the
    /// call site saying so — the same seam the `expectedIdentities` parameter
    /// on `performCoordinatedRoleMove` had to give up.
    private func enqueueMove(_ msgs: [MessageHeader], to folderPath: String, markReadFirst: Bool) {
        let manager = manager
        let ids = msgs.map(\.id)
        enqueueAsShown { [weak self, manager] in
            // Read intent BEFORE the move, in this one closure — a move
            // changes the address the read op would have to name. See
            // `AccountManager.markReadBeforeRoleMove`.
            await manager.markReadBeforeRoleMove(ids: ids, enabled: markReadFirst)
            await manager.move(msgs, to: folderPath)
            for id in ids {
                manager.releaseOverlayEntry(id: id)
                await self?.completeLocalMove(id)
            }
        }
    }


    /// Ends a bubble move's pin window — called INSIDE the archive/delete/move
    /// `enqueueWrite` closures once THIS move op has fully executed (the
    /// optimistic local DB write landed inside `manager.move`). It must NOT be
    /// called after `enqueueWrite` RETURNS — that is enqueue time ("Never
    /// blocks caller", AccountManager.enqueueWrite), which makes the pin
    /// window zero-width. The pin is
    /// deliberately keyed to the OPERATION's lifetime, NOT to the shared
    /// overlay entry: `optimisticOverlay` coalesces one `PendingMutation` per
    /// id, and (as of ADR-IOS-057) every op now retains/releases its OWN
    /// share of that entry rather than removing it outright — but a pin keyed
    /// to overlay-presence would still be wrong, because a sibling op
    /// releasing first (e.g. a mark-read queued before the archive) would end
    /// an overlay-keyed pin while the move hasn't run (card snaps back), and
    /// an undo registering its own retain under the same id would extend it
    /// (stale folder fields clobber the undo).
    /// Internal (not `private`) so tests can simulate drain completion.
    func completeLocalMove(_ id: String) {
        guard let count = localMovePins[id] else {
            preMoveRows.removeValue(forKey: id)
            return
        }
        localChangeEpoch += 1
        if count <= 1 {
            localMovePins.removeValue(forKey: id)
            preMoveRows.removeValue(forKey: id)
        } else {
            localMovePins[id] = count - 1
        }
    }

    /// True when the given folder path is the account's Inbox (role-based, not name-based).
    private func isInboxFolder(accountId: String, path: String) -> Bool {
        lookupFolder(accountId: accountId, path: path)?.role == .inbox
    }

    /// Returns false when nothing was recorded (no focused message) — callers
    /// must not dismiss the detail view then, or the row is hidden from the
    /// list with no undo entry. Same contract as `archive()`/`delete()`.
    @discardableResult
    func move(toFolderPath: String) -> Bool {
        guard let message else { return false }
        return moveMessage(message, toFolderPath: toFolderPath)
    }

    /// Returns false when nothing was recorded — callers must not dismiss or
    /// flash then. See `archiveMessage(_:)` for the full contract.
    @discardableResult
    func moveMessage(_ msg: MessageHeader, toFolderPath: String) -> Bool {
        moveMessages([msg], toFolderPath: toFolderPath)
    }

    /// Which rows of a chat a whole-chat action takes, decided per row from the snapshot's own
    /// folder (ADR-IOS-114 decision 12). A folder role only decides which rows qualify; each row is
    /// still moved by its own id, never by a role or a Message-ID (ADR-IOS-068 D4 and clause 6).
    enum ChatMoveSource: Equatable {
        /// Rows in a folder with this role, in every account (Archive takes the Inbox copies).
        case role(FolderRole)
        /// Rows in this one folder (a Move from a user folder, a Gmail label included).
        case folder(id: String)
        /// Every row (Trash).
        case everyRow

        func takes(role: FolderRole, folderId: String) -> Bool {
            switch self {
            case .role(let wanted): return role == wanted
            case .folder(let id): return folderId == id
            case .everyRow: return true
            }
        }
    }

    /// Whether any row the chat loaded is in an Inbox: the chat offers Archive only then, since a
    /// whole-chat Archive takes only the Inbox copies. The chat view reads it on every body
    /// evaluation, so it comes from the stored roles (`folderRoles`), never the database: a body
    /// that read it waited on the main thread for a free reader (ios#1815). Until a read lands the
    /// value from the rows before stays, and a failed read offers no Archive. Stored, not computed
    /// from `folderRoles`: a Bool set to what it already holds redraws nothing, so the chat redraws
    /// only when the answer changes, not on every roles read as the thread loads (a chat redrawn
    /// while it slides in can show an empty frame).
    private(set) var chatHasInboxCopy = false

    /// The roles of the folders of every row the chat loaded (`chatRows`), and the folders that
    /// read was for: a folder with no Folder row has no role. The views read these on every body
    /// evaluation (`chatHasInboxCopy`, `folderMoveIsForbidden`), so `refreshFolderRoles` reads
    /// them off the main thread whenever that set of folders changes (ios#1815, ios#1817). Until a
    /// read lands the roles from the rows before stay; a failed read stores nil.
    private(set) var folderRoles: (folderIds: Set<String>, roles: [String: FolderRole])? {
        didSet { chatHasInboxCopy = folderRoles?.roles.values.contains(.inbox) ?? false }
    }
    /// The folders the last read of `folderRoles` was asked for: only a read for the current
    /// folders sets it.
    @ObservationIgnored private var folderRolesAskedFor: Set<String>?
    /// The last read of `folderRoles`, so a test can wait for it.
    @ObservationIgnored private(set) var folderRolesRead: Task<Void, Never>?

    /// Reads `folderRoles` again when the folders of `chatRows` changed, on a reader, never on the
    /// main thread. Called by the setters of the rows.
    private func refreshFolderRoles() {
        let folderIds = Set(chatRows.map(\.folderId))
        guard folderIds != folderRolesAskedFor else { return }
        folderRolesAskedFor = folderIds
        folderRolesRead = Task { [weak self] in
            guard let self else { return }
            let roles = await self.lookupFolderRoles(folderIds)
            guard self.folderRolesAskedFor == folderIds else { return }
            self.folderRoles = roles.map { (folderIds: folderIds, roles: $0) }
        }
    }

    /// A whole-chat Archive, Delete or Move over the rows the chat loaded (`chatRows`), each by its
    /// own id and never by Message-ID (ADR-IOS-068 D4), in whichever account: the rows `source`
    /// takes, except sent copies and drafts, which stay where they are, and rows already in their
    /// destination. A copy filed elsewhere (a Gmail label, an IMAP folder) stays where it is unless
    /// `source` takes it. Each email goes to `destination` in its own account;
    /// an account without one keeps its emails where they are. The move is one action with one
    /// undo entry; Undo puts each email back in its own folder. Returns the ids it moved: empty
    /// when nothing moved, so the chat stays open. A row whose folder role cannot be read (no
    /// Folder row) may be a sent copy or a draft, so it stays; if the roles cannot be read at all,
    /// nothing moves.
    ///
    /// The undo entry records each row's folder as shown (the visible location is the undo source)
    /// and its read state, action tag and sort order as stored (or staged, for an email not stored
    /// yet), with a pending read or tag intent on top (`AccountManager.overlayAdjustedSnapshot`),
    /// read when the action starts and before this action's own overlay writes in `recordMove`. The
    /// overlay is taken before the rows are read, so a pending change whose write lands and whose
    /// overlay entry retires during that read is in the row or in the overlay. The chat's rows can
    /// hold an older read state or tag (a row change waits for its display turn or for a freeze to
    /// end, or its writer posts no per-row change, as sync does for read state, and a hidden copy is
    /// not refreshed). Undo writes the recorded tag back, and marks unread only an email the
    /// recorded read state says this action marked read. A row
    /// neither stored nor staged is not taken: there is no row to move or restore
    /// (`AccountManager.move` drops it too).
    private func recordChatMove(
        _ members: [MessageHeader], source: ChatMoveSource, roleMove: Bool,
        destination: (_ accountId: String) -> Folder?
    ) -> Set<String> {
        let overlay = manager.snapshotOverlay()
        guard let stored = lookupChatRows(members) else { return [] }
        let groups: [MoveGroup] = UndoableAction.byAccount(members).compactMap { share in
            guard let accountId = share.first?.accountId, let folder = destination(accountId) else { return nil }
            let movable: [MessageHeader] = share.compactMap { member in
                guard let row = stored.rows[member.id], let role = stored.roles[member.folderId],
                      role != .sent, role != .drafts, source.takes(role: role, folderId: member.folderId),
                      member.folderPath != folder.path else { return nil }
                let current = manager.overlayAdjustedSnapshot(row, in: overlay)
                var recorded = member
                recorded.isRead = current.isRead
                recorded.actionTag = current.actionTag
                recorded.tagSortOrder = current.tagSortOrder
                return recorded
            }
            guard !movable.isEmpty else { return nil }
            if roleMove, folder.role == .trash {
                AccountManager.logDeleteTrace(accountId: accountId, messages: movable, callSite: "MessageDetailViewModel.deleteChat")
            }
            return MoveGroup(msgs: movable, toPath: folder.path, toFolderId: folder.id, destIsInbox: folder.role == .inbox)
        }
        guard !groups.isEmpty, recordMove(groups, roleMove: roleMove) else { return [] }
        return Set(groups.flatMap { $0.msgs.map(\.id) })
    }

    /// Takes the chat out of every Inbox: only the Inbox copies move, so a labeled or filed copy
    /// stays where it is (on Gmail, archiving the Inbox copy removes only the INBOX label).
    func archiveChat(_ members: [MessageHeader]) -> Set<String> {
        recordChatMove(members, source: .role(.inbox), roleMove: true) { lookupFolder(accountId: $0, role: .archive) }
    }

    func deleteChat(_ members: [MessageHeader]) -> Set<String> {
        recordChatMove(members, source: .everyRow, roleMove: true) { lookupFolder(accountId: $0, role: .trash) }
    }

    /// Moves the copies in the folder the chat was opened from: a system folder by its role, in
    /// every account; a user folder (a Gmail label included) by itself. The opened email's account
    /// offers `path`; another account's emails go to its folder at the same path, if it has one.
    /// An opened folder whose role cannot be read moves nothing: it is not known to be a user folder.
    func moveChat(_ members: [MessageHeader], toFolderPath path: String) -> Set<String> {
        guard let opened = message, let role = lookupFolderRole(opened.folderId) else { return [] }
        let source: ChatMoveSource = role == .custom ? .folder(id: opened.folderId) : .role(role)
        return recordChatMove(members, source: source, roleMove: false) { lookupFolder(accountId: $0, path: path) }
    }

    /// Moves emails that share one folder as ONE action — see `archiveMessages(_:)`.
    @discardableResult
    func moveMessages(_ msgs: [MessageHeader], toFolderPath: String) -> Bool {
        guard let first = msgs.first, lookupFolderRole(first.folderId) != .drafts else { return false }
        // Generic move: destination CAN be the inbox, which must re-enable
        // inbox-only UI on the relabelled card, combined with each source's
        // isInInbox for the tag clear (F6).
        return recordMove([MoveGroup(
            msgs: msgs, toPath: toFolderPath, toFolderId: "\(first.accountId):\(toFolderPath)",
            destIsInbox: isInboxFolder(accountId: first.accountId, path: toFolderPath))],
            roleMove: false)
    }

    /// The badge menu's retag (`MessageCardView.actionTagBadge`) — the only
    /// route to this function.
    ///
    /// The optimistic writes mirror `tagSortOrder`: see `applyOverlay(to:)` for
    /// why a pair written apart here is not display-local. `message` and
    /// `threadMessages[idx]` are exactly the values `MessageCardView.message`
    /// resolves and hands back through `executeTaggedAction` /
    /// `handleArchive` / `handleDelete` / `handleMove` into
    /// `archiveMessage` / `deleteMessage` / `moveMessage`, which push them into
    /// `UndoableAction`. Retag → archive → undo is the reproduction.
    func applyManualTag(_ msg: MessageHeader, tag: ActionTag?) {
        guard !shownRowWasReset(msg) else { return }
        // Baseline captured from the passed header BEFORE the optimistic
        // mutations below — `msg` is the render-time snapshot (visualized
        // state), mirroring `toggleRead`'s act-on-visualized-state contract.
        let baseline = msg.actionTag
        TutorialCoordinator.shared.discovered(.retag)
        // Optimistic UI update
        localChangeEpoch += 1
        if msg.id == message?.id {
            message?.actionTag = tag
            message?.tagSortOrder = tag?.sortOrder ?? 99
        }
        if let idx = threadMessages.firstIndex(where: { $0.id == msg.id }) {
            threadMessages[idx].actionTag = tag
            threadMessages[idx].tagSortOrder = tag?.sortOrder ?? 99
        }
        // Gesture intents on the same id coalesce to the NET target
        // (ADR-IOS-057) — see `InboxViewModel.toggleRead`'s doc comment.
        registerIntentAsShown(id: msg.id, .actionTag(target: tag, baseline: baseline))
    }

    // MARK: - Lookup Helpers

    private func lookupFolder(accountId: String, role: FolderRole) -> Folder? {
        try? dbPool.read { db in
            try Folder.filter(Column("accountId") == accountId && Column("role") == role.rawValue).fetchOne(db)
        }
    }

    private func lookupFolder(accountId: String, path: String) -> Folder? {
        try? dbPool.read { db in
            try Folder.filter(Column("accountId") == accountId && Column("path") == path).fetchOne(db)
        }
    }

    private func lookupFolderRole(_ folderId: String) -> FolderRole? {
        try? dbPool.read { db in try Folder.fetchOne(db, key: folderId)?.role }
    }

    /// The roles of the folders `folderIds` name, in one read on a reader, off the main thread: a
    /// folder with no Folder row has none. Nil when the read fails. GRDB's own read, never the
    /// prioritized one, which first waits for a pending staging merge (seconds on a notification
    /// tap, see `loadBody`): the merge writes no Folder row, and the controls would wait greyed.
    private func lookupFolderRoles(_ folderIds: Set<String>) async -> [String: FolderRole]? {
        try? await dbPool.pool.read { db in
            Dictionary(try Folder.fetchAll(db, keys: Array(folderIds)).map { ($0.id, $0.role) }) { first, _ in first }
        }
    }

    /// For a whole-chat action, or an archive or delete of emails that share one folder, in one read: the roles of the rows' folders (a folder with no Folder
    /// row has none) and the rows as stored. An id the store does not hold yet is taken from the
    /// staged rows, with the projection the move's resolver uses (`AccountManager.stagedHeadersForAction`); an id neither
    /// stored nor staged is absent. Nil when the read fails. The staged rows are read first: a merge
    /// stores a row before a later merge drops it from the staged rows, so a row stored during the
    /// read is in one of the two.
    private func lookupChatRows(
        _ members: [MessageHeader]
    ) -> (roles: [String: FolderRole], rows: [String: MessageHeader])? {
        let folderIds = Array(Set(members.map(\.folderId)))
        let ids = members.map(\.id)
        let staged = AccountManager.stagedHeadersForAction(ids: ids)
        #if DEBUG
        let readHook = _chatRowsReadHook
        #endif
        guard let read = try? dbPool.read({ db -> (roles: [String: FolderRole], rows: [String: MessageHeader]) in
            let roles = Dictionary(try Folder.fetchAll(db, keys: folderIds).map { ($0.id, $0.role) }) { first, _ in first }
            #if DEBUG
            try readHook?()
            #endif
            let rows = Dictionary(try MessageHeader.fetchAll(db, keys: ids).map { ($0.id, $0) }) { first, _ in first }
            return (roles: roles, rows: rows)
        }) else { return nil }
        return (roles: read.roles, rows: read.rows.merging(staged) { stored, _ in stored })
    }

    /// Whether ordinary Archive/Move controls must be inert for this row: a draft's, or one whose
    /// folder role has not been read yet. Draft deletion is deliberately separate and remains
    /// available. The email screen asks on every body evaluation, so this reads the stored roles
    /// (`folderRoles`), never the database: a body that read them waited on the main thread for a
    /// free reader (ios#1817).
    func folderMoveIsForbidden(_ message: MessageHeader) -> Bool {
        guard let read = folderRoles, read.folderIds.contains(message.folderId) else { return true }
        return read.roles[message.folderId] == .drafts
    }

    // MARK: - Thread Messages

    /// True once a thread lookup has been applied (even one that found nothing): the chat view
    /// waits for it before its first scroll to the Unread line or a highlighted email.
    private(set) var hasLoadedThread = false
    /// True once a thread lookup has ended, applied or not (a thrown read, one a preview freeze
    /// held back, or one an open put off until a preview ends): what an open read before its chat
    /// slides in waits for (`ChatThreadOpened.read`, ios#1757), so a failed read never leaves its
    /// tap without a chat. `hasLoadedThread` stays the
    /// lookup that was applied.
    private(set) var threadReadEnded = false

    /// Thread messages that are chronologically before the focused message (oldest first).
    private(set) var earlierMessages: [MessageHeader] = []
    /// Thread messages that are chronologically after the focused message (oldest first).
    private(set) var laterMessages: [MessageHeader] = []

    /// Recompute earlier/later splits from threadMessages + focused message date.
    private func recomputeThreadSplit() {
        guard let focusDate = message?.date else {
            earlierMessages = []
            laterMessages = []
            return
        }
        let focusId = message?.id ?? ""
        earlierMessages = threadMessages
            .filter { $0.date < focusDate || ($0.date == focusDate && $0.id < focusId) }
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
        laterMessages = threadMessages
            .filter { $0.date > focusDate || ($0.date == focusDate && $0.id > focusId) }
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    /// Mark the focused message as read on first view appearance. Owns its
    /// own idempotency latch independent of `loadBody()`. Exists because
    /// `loadBody()` can be cancelled at its first cancellable `await`
    /// (GRDB 7.x throws `CancellationError` on async reads in cancelled
    /// Tasks — observed on notification deep-link navigation where split
    /// view re-layout cancels `.task`). When that cancellation hits, the
    /// early-return to `startBodyPoll()` leaves the message displayed via
    /// the poll path but never marks it read. This method is invoked from
    /// the view on an unstructured `Task { }` that does not inherit
    /// cancellation, so the read-flip survives.
    func markReadOnOpenIfNeeded() async {
        guard !markReadOnOpenCalled else { return }
        markReadOnOpenCalled = true

        // Fast path: `self.message` is already populated — seeded at init from
        // the staged snapshot, or an earlier resolve (loadBody) landed first.
        // Use it to flip the detail-view state and register the overlay BEFORE
        // any await — eliminates the perceived "popped back to inbox, row
        // still unread" beat.
        // Not for a tap that names a Message-ID: the mark goes by id, and another email can be stored under the
        // staged one's (`notificationOpenId`), so the read below checks the stored row first.
        if let msg = self.message, !(openedByTap && tappedRfc822MessageId != nil) {
            guard !msg.isRead, !UserUnread.wasSet(msg.id, after: unreadTapsAtOpen) else { return }
            // C3 — the seeded row is the ADDRESS's current occupant (an NSE staged
            // row matched by composite id, or an earlier resolve), so it needs the
            // same witness check as the resolved one below. Refusing leaves the
            // message unread; one more open fixes it.
            guard markReadPermitted(for: msg), !shownRowWasReset(msg) else { return }
            self.message?.isRead = true
            localChangeEpoch += 1
            // Guarded `!msg.isRead` above, so baseline `false` is exact — the
            // visualized state (ADR-IOS-057 coalescing).
            registerIntentAsShown(id: msg.id, .isRead(target: true, baseline: false))
            return
        }

        // Fallback: message not resolved yet — init is zero-I/O (staged
        // snapshot only) and loadBody's async resolve may not have landed.
        // Resolve here independently so the read-flip never depends on the
        // body-load path's timing. A pending notification tap resolves its
        // provider id first (shares loadBody's single-flight ladder).
        guard await resolveTapIfNeeded() else { return }
        await inDisplayTurn { await markReadResolvedInDisplayTurn() }
    }

    /// `markReadOnOpenIfNeeded`'s fallback read and publish, inside a display
    /// turn (#992): a refresh that read newer data publishes after this one.
    private func markReadResolvedInDisplayTurn() async {
        guard !openRefused else { return }
        let resolved = await readUntilSettled { () -> MessageHeader? in
            let msg = await resolveMessageAsync(compositeId: messageId)
            #if DEBUG
            await _displayReadHook?(.markReadResolve)
            #endif
            return msg
        }
        guard let msg = resolved else { return }
        guard !msg.isRead, !UserUnread.wasSet(msg.id, after: unreadTapsAtOpen) else { return }
        // C3 — this resolve is the one the opening gesture's proof was discarded
        // before. `resolveMessageAsync` walks PK → cross-folder, both of which
        // answer "what is at (or near) this address now", never "is this the
        // message that was proved". Refuse rather than mutate; the message stays
        // unread and reopening it heals.
        guard openAdmits(msg) else {
            refuseOpen()
            return
        }
        guard markReadPermitted(for: msg), !shownRowWasReset(msg) else { return }
        // Layer any concurrent pending mutations (e.g. user just flagged this
        // message in another view before init's resolve raced through nil) on
        // top of the fresh DB header, then force isRead=true. Without this,
        // self.message = msg silently drops the overlay's isFlagged/actionTag.
        var displayMsg = msg
        applyOverlay(to: &displayMsg)
        displayMsg.isRead = true
        if self.message == nil {
            // Skeleton → content dissolve (same rule as loadBody's assignment).
            withAnimation(Theme.detailContentDissolve) { self.message = displayMsg }
        } else {
            self.message = displayMsg
        }
        // Guarded `!msg.isRead` above on the RAW resolved header (this path's
        // overlay layering happens after that guard, unlike the fast path's
        // already-adjusted `self.message`), so `baseline: false` reflects the
        // raw row, not necessarily the overlay-adjusted view. Currently inert
        // either way: the executor's skip compares against resolved-header
        // truth, and the stored isRead baseline is unread groundwork
        // (ADR-IOS-057 round-3/4 notes).
        registerIntentAsShown(id: msg.id, .isRead(target: true, baseline: false))
    }

    /// Mark a thread message as read when expanded (fire-and-forget).
    func markReadIfNeeded(_ msg: MessageHeader) {
        guard !msg.isRead else { return }
        toggleReadForThread(msg)
    }

    /// Marks an email read because the open screen shows it, not because the user tapped: an email
    /// that the user has set to Unread since the screen was opened stays unread, and so does a copy
    /// of it, also one that came after the tap.
    func markReadAsShown(_ msg: MessageHeader) {
        guard !msg.isRead, !userSetUnread(msg) else { return }
        toggleReadForThread(msg)
    }

    /// The user has set `msg`, or an email of this screen that it is a copy of, to Unread since the
    /// screen was opened. The Message-ID picks only among the rows the screen holds, as in `copies(of:)`.
    private func userSetUnread(_ msg: MessageHeader) -> Bool {
        let messageId = msg.rfc822MessageId ?? ""
        let shown = messageId.isEmpty ? [] : ([message].compactMap(\.self) + threadMessages + threadCopies)
        return ([msg] + shown.filter { $0.rfc822MessageId == messageId })
            .contains { UserUnread.wasSet($0.id, after: unreadTapsAtOpen) }
    }

    /// Toggle read/unread for a thread message (not the focused message).
    func toggleReadForThread(_ msg: MessageHeader) {
        guard !shownRowWasReset(msg) else { return }
        let wasRead = msg.isRead
        let newIsRead = !wasRead
        localChangeEpoch += 1
        if let idx = threadMessages.firstIndex(where: { $0.id == msg.id }) {
            threadMessages[idx].isRead = newIsRead
        }
        if let idx = threadCopies.firstIndex(where: { $0.id == msg.id }) {
            threadCopies[idx].isRead = newIsRead
        }
        // Gesture intents on the same id coalesce to the NET target
        // (ADR-IOS-057) — see `InboxViewModel.toggleRead`'s doc comment.
        registerIntentAsShown(id: msg.id, .isRead(target: newIsRead, baseline: wasRead))
        setCopiesRead(of: msg, isRead: newIsRead)
    }

    /// The copies of `msg` the thread loaded (`threadCopies`): one email delivered twice, to two of
    /// the user's addresses, is shown once and read or unread together. A copy carries `msg`'s
    /// Message-ID, which picks only among the rows the thread already loaded (ADR-IOS-068 D4); an
    /// email without one has no copies.
    private func copies(of msg: MessageHeader) -> [MessageHeader] {
        guard let messageId = msg.rfc822MessageId, !messageId.isEmpty else { return [] }
        return threadCopies.filter { $0.id != msg.id && $0.rfc822MessageId == messageId }
    }

    /// Sets the copies of `msg` to `isRead`, each by its own row, on screen and through the same
    /// gesture intent as `msg` (a copy already in that state records nothing).
    private func setCopiesRead(of msg: MessageHeader, isRead: Bool) {
        for copy in copies(of: msg) where copy.isRead != isRead && !shownRowWasReset(copy) {
            if let idx = threadCopies.firstIndex(where: { $0.id == copy.id }) {
                threadCopies[idx].isRead = isRead
            }
            registerIntentAsShown(id: copy.id, .isRead(target: isRead, baseline: copy.isRead))
        }
    }

    /// The email screen's open reads the opened email's copies too, once each, as the thread loads
    /// them (it loads after the open): `MessageDetailView` calls this whenever `threadCopies`
    /// changes, and on its first frame. A copy the user read or unread since keeps that state.
    func noteOpenedCopies() {
        guard let message else { return }
        for copy in copies(of: message) where notedOpenedCopyIds.insert(copy.id).inserted {
            markReadAsShown(copy)
        }
    }

    /// Sets each email's read state (the chat's "Unread from here" / "Read up to here"), on
    /// screen and through the same gesture intent as the single-email toggles (an email already in
    /// that state records nothing: the intent's target equals its baseline). Each email's copies
    /// from the same load change with it (`threadCopies`: the rows `excludeCopies` left out under
    /// its Message-ID), each by its own id, as opening the chat reads them. Nothing outside that
    /// snapshot is looked up: a Message-ID never selects a row to change (ADR-IOS-068 D4).
    func setRead(_ msgs: [MessageHeader], isRead: Bool) {
        let messageIds = Set(msgs.compactMap(\.rfc822MessageId).filter { !$0.isEmpty })
        let copies = threadCopies.filter { copy in copy.rfc822MessageId.map(messageIds.contains) ?? false }
        localChangeEpoch += 1
        for msg in msgs + copies where !shownRowWasReset(msg) {
            if msg.id == message?.id { message?.isRead = isRead }
            if let idx = threadMessages.firstIndex(where: { $0.id == msg.id }) {
                threadMessages[idx].isRead = isRead
            }
            if let idx = threadCopies.firstIndex(where: { $0.id == msg.id }) {
                threadCopies[idx].isRead = isRead
            }
            // Gesture intents on the same id coalesce to the NET target
            // (ADR-IOS-057) — see `InboxViewModel.toggleRead`'s doc comment.
            registerIntentAsShown(id: msg.id, .isRead(target: isRead, baseline: msg.isRead))
        }
    }

    /// The bodies of the thread's other emails that a card expanded, by header id
    /// (`loadThreadMessageBody`). A card reads them on every body evaluation, so they are kept here,
    /// never read from the database there: a body that read them waited on the main thread for a
    /// free reader (ios#1817).
    private(set) var threadBodies: [String: MessageBody] = [:]

    /// Load body for a thread message on demand (when user expands a bubble), fetching it first
    /// when it is not stored, then keep it for the card (`threadBodies`). A body that cannot be read
    /// is not kept, so the card shows none.
    /// Its reads use GRDB's own pool, never the prioritized read that first waits for a pending
    /// staging merge (seconds on a notification tap, see `loadBody`): a stored body shows at once.
    func loadThreadMessageBody(_ threadMsg: MessageHeader) async {
        let hasBody = (try? await dbPool.pool.read { db in try HTMLCachePair.isCached(db, headerId: threadMsg.id) }) ?? false
        if !hasBody {
            do {
                if let override = _fetchBodyOverride {
                    try await override(threadMsg)
                } else {
                    try await fetchBodyWithRetry(for: threadMsg)
                }
            } catch {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] Failed to load thread message body: \(error)") }
            }
        }
        if let body = try? await dbPool.pool.read({ db in try MessageBody.fetchOne(db, key: threadMsg.id) }) {
            threadBodies[threadMsg.id] = body
        }
    }

    /// Retry fetchBody up to 3 times on transient errors (messageNotFound, connection errors).
    /// messageNotFound: IMAP actor may be mid-sync with a different mailbox selected.
    /// Connection errors: fetchBody reconnects on failure internally, retry uses the fresh connection.
    /// Delays: 200ms, 500ms — fast first retry since priority lock resolves most contention quickly.
    /// The final attempt either succeeds or propagates its error: the filtered catch clauses match
    /// only attempts one and two, so there is deliberately no post-loop guessed-row recovery.
    private func fetchBodyWithRetry(
        for msg: MessageHeader,
        replaceExistingBody: Bool = false
    ) async throws {
        let maxAttempts = 3
        let retryDelays = [200, 500] // ms — indexed by (attempt - 1)
        for attempt in 1...maxAttempts {
            do {
                try await manager.fetchBody(
                    for: msg,
                    replaceExistingBody: replaceExistingBody)
                return
            } catch ProviderError.messageNotFound where attempt < maxAttempts {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] messageNotFound (attempt \(attempt)/\(maxAttempts)), retrying...") }
                try await Task.sleep(for: .milliseconds(retryDelays[attempt - 1]))
            } catch let error where attempt < maxAttempts && SyncEngine.isConnectionError(error) {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MessageDetail] connection error (attempt \(attempt)/\(maxAttempts)): \(error), retrying...") }
                try await Task.sleep(for: .milliseconds(retryDelays[attempt - 1]))
            }
        }
    }

    // MARK: - Message Resolution

    /// Multi-strategy local message lookup. Tries:
    /// 1. Direct composite ID lookup (fastest)
    /// 2. Gmail and Outlook only: cross-folder search by messageId + accountId (finds moved messages)
    /// ADR-IOS-049: a message that is staged (NSE) but not yet durable in GRDB —
    /// e.g. a notification tapped seconds after the push, or an instant-inserted
    /// inbox row opened before its merge write lands — has no GRDB header yet.
    /// Synthesize one from the merge's latest staged snapshot so the detail view
    /// renders immediately (subject/sender/snippet); the body arrives via the
    /// existing body-poll once phase 2 commits, and later GRDB re-reads replace
    /// the synthesized header with the durable one. On the ASYNC resolve GRDB
    /// always wins (this runs only on a GRDB miss); `init` seeds from this
    /// directly (its only zero-I/O source — init never touches the DB).
    /// `exactOnly`: when true, ONLY an exact `headerId == compositeId` staged
    /// row matches — the fuzzy `(accountId, messageId)` arm is suppressed.
    /// Required for any seed that can feed a DURABLE mutation (see
    /// `seedAtInit`): the fuzzy arm ignores folderPath, so for a per-folder
    /// IMAP UID it can seed a DIFFERENT folder's same-UID message, which
    /// `markReadOnOpenIfNeeded` would then durably mark read. The fuzzy arm
    /// serves `resolveMessageThrowing` alone, after the durable read missed and
    /// only for an account whose ids name one email in every folder.
    /// `earlier`: staged rows to look in after the current ones.
    private func stagedRowFallback(
        compositeId: String, exactOnly: Bool, orIn earlier: [StagedInboxRow] = []
    ) -> MessageHeader? {
        let parts = compositeId.split(separator: ":", maxSplits: 2)
        let accountId = parts.count == 3 ? String(parts[0]) : nil
        let msgId = parts.count == 3 ? String(parts[2]) : nil
        return (NSEDataBridge.latestStagedRows.withLock { $0 } + earlier).first {
            $0.headerId == compositeId ||
            (!exactOnly && accountId != nil && $0.accountId == accountId && $0.messageId == msgId)
        }?.toMessageHeader()
    }

    /// Async multi-strategy resolve — the ONLY DB-touching resolve. `init` is
    /// deliberately zero-I/O (staged snapshot only); every durable lookup runs
    /// here, off the main-actor construction path.
    /// Returns nil immediately if the Task is cancelled — GRDB 7.x would throw
    /// CancellationError on the async read, which try? converts to nil anyway,
    /// but skipping the read avoids misleading "not found" log entries.
    private func resolveMessageAsync(compositeId: String) async -> MessageHeader? {
        try? await resolveMessageThrowing(compositeId: compositeId)
    }

    /// `resolveMessageAsync`'s reads, throwing when a read fails or the task is cancelled, so a
    /// caller can tell "nothing found" from "could not read" (#1020).
    private func resolveMessageThrowing(compositeId: String) async throws -> MessageHeader? {
        try Task.checkCancellation()
        // Taken before the read. A merge stores a staged email and then drops its staged row, so an
        // email that is in neither place below was most likely stored in between, or its folder was
        // reset or it was moved, and is in these rows.
        let stagedBeforeRead = NSEDataBridge.latestStagedRows.withLock { $0 }
        // `dbPool.pool` (raw), NOT `dbPool.read`: same reason as loadBody's header read —
        // `dbPool.read` would block on `mergeIfStagingPending()`. Raw-read the durable copy
        // (PK → cross-folder), then fall through to `stagedRowFallback` below for a
        // not-yet-merged (staged) message. Keeps notif-tap resolution off the merge path;
        // a UID-remap that lands only in the pending merge self-heals via the merge-commit
        // catch-up. `.pool` honors a `_dbPoolOverride` test pool.
        let (dbHit, idNamesOneEmail): (MessageHeader?, Bool) = try await dbPool.pool.read { db in
            if let msg = try MessageHeader.fetchOne(db, key: compositeId) { return (msg, true) }

            let parts = compositeId.split(separator: ":", maxSplits: 2)
            guard parts.count == 3 else { return (nil, false) }
            let accountId = String(parts[0])
            let msgId = String(parts[2])

            // An IMAP UID counts per folder: the same number in another folder is a different email,
            // and the caller shows it and marks it read. The account is read here because a tap can
            // start the app before any account is in memory. No such account: exact id only.
            guard try Account.fetchOne(db, key: accountId)?.provider.contentKeySpace == .stableProviderId else {
                return (nil, false)
            }

            if let msg = try MessageHeader
                .filter(Column("messageId") == msgId && Column("accountId") == accountId && Column("folderId") != "")
                .fetchOne(db) {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] resolveMessageAsync — found via cross-folder: \(msg.id)") }
                return (msg, true)
            }

            return (nil, true)
        }
        if let dbHit { return dbHit }
        // Cancellation is not "not found": don't synthesize from a cancelled read; the
        // caller defers to the poll.
        try Task.checkCancellation()
        #if DEBUG
        await _displayReadHook?(.resolveStagedLook)
        #endif
        return stagedRowFallback(compositeId: compositeId, exactOnly: !idNamesOneEmail, orIn: stagedBeforeRead)
    }

    /// Sync the original folder from the composite ID to pick up the message with its new UID.
    /// No-ops if the Task is cancelled — async DB reads and IMAP calls would all fail.
    private func syncOriginalFolder() async {
        guard !Task.isCancelled else { return }
        let parts = messageId.split(separator: ":", maxSplits: 2)
        guard parts.count == 3 else { return }
        let accountId = String(parts[0])
        let folderPath = String(parts[1])

        guard let provider = await manager.providers[accountId] else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] syncOriginalFolder — no provider for \(accountId)") }
            return
        }
        guard let folder = try? await dbPool.read({ db in
            try Folder.filter(Column("accountId") == accountId && Column("path") == folderPath).fetchOne(db)
        }) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] syncOriginalFolder — folder not found: \(folderPath)") }
            return
        }
        do {
            try await manager.syncEngine.syncFolderMessages(folder: folder, provider: provider)
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] syncOriginalFolder — completed for \(folder.name)") }
        } catch {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[MoveTrace] syncOriginalFolder — failed: \(error)") }
        }
    }

    /// Fire-and-forget async thread detection — does not block message rendering.
    /// The scan reads and publishes inside one display turn (#992); it reads
    /// `message` when its turn starts, and is skipped if a newer scan is queued.
    private func loadThreadMessagesAsync() {
        guard let msg = message else { return }
        threadLoadGeneration += 1
        let generation = threadLoadGeneration
        if DebugModeManager.isLoggingEnabled() {
            let refsStr = msg.references.isEmpty ? "[]" : "[\(msg.references.joined(separator: ", "))]"
            BackgroundSyncLogger.logDebug("[ThreadDebug] Finding related for: id=\(msg.id.prefix(40)) rfc822=\(msg.rfc822MessageId ?? "nil") inReplyTo=\(msg.inReplyTo ?? "nil") threadIdLen=\(msg.threadId?.count ?? -1) computedThreadId=\(msg.computedThreadId) references=\(refsStr) folder=\(msg.folderPath)")
        }
        let pool = dbPool
        let scan = Task { await self.inDisplayTurn {
            // A newer scan is queued behind this one and reads later: skip.
            guard generation == self.threadLoadGeneration, !self.openRefused, let msg = self.message else { return }
            // Every way out of this scan ends a read, the applied ones and the failed ones alike.
            defer { self.threadReadEnded = true }
            // Probe the DB for *any* messages that could plausibly be thread-related,
            // to distinguish "no candidates exist" from "candidates exist but chain
            // lookup missed them". Debug-gated: the probe exists ONLY to feed the
            // [ThreadDebug] prints and runs two unbounded fetchAll scans — with
            // `.nseMergeDidCommit` now re-running this per merge post, production
            // must not pay that cost for discarded output.
            if DebugModeManager.isLoggingEnabled() {
                do {
                    try await Task.detached {
                        try pool.read { db in
                            // 1. Same subject-based threadId (other messages that would group by subject)
                            if let tid = msg.threadId, !tid.isEmpty {
                                let sameTid = try MessageHeader
                                    .filter(Column("threadId") == tid && Column("id") != msg.id)
                                    .fetchAll(db)
                                BackgroundSyncLogger.logDebug("[ThreadDebug]   probe sameThreadId(len=\(tid.count)) count=\(sameTid.count)")
                                for r in sameTid.prefix(5) {
                                    let rRefs = r.references.isEmpty ? "[]" : "[\(r.references.joined(separator: ", "))]"
                                    BackgroundSyncLogger.logDebug("[ThreadDebug]     sameTid: id=\(r.id.prefix(40)) rfc822=\(r.rfc822MessageId ?? "nil") inReplyTo=\(r.inReplyTo ?? "nil") ctid=\(r.computedThreadId) references=\(rRefs)")
                                }
                            }
                            // 2. Same computedThreadId (the actual grouping key used by the inbox)
                            if !msg.computedThreadId.isEmpty {
                                let sameCtid = try MessageHeader
                                    .filter(Column("computedThreadId") == msg.computedThreadId && Column("id") != msg.id)
                                    .fetchAll(db)
                                BackgroundSyncLogger.logDebug("[ThreadDebug]   probe sameComputedThreadId(\(msg.computedThreadId.prefix(60))) count=\(sameCtid.count)")
                                for r in sameCtid.prefix(5) {
                                    BackgroundSyncLogger.logDebug("[ThreadDebug]     sameCtid: id=\(r.id.prefix(40)) rfc822=\(r.rfc822MessageId ?? "nil") inReplyTo=\(r.inReplyTo ?? "nil")")
                                }
                            }
                        }
                    }.value
                } catch {
                    BackgroundSyncLogger.logDebug("[ThreadDebug] probe failed: \(error)")
                }
            }
            do {
                let (results, copies) = try await self.readUntilSettled {
                    let read = try await Task.detached {
                        let related = try ThreadDetection.related(to: msg, in: pool.pool)
                        return (related.messages, related.copies)
                    }.value
                    #if DEBUG
                    await self._displayReadHook?(.threadScan)
                    #endif
                    return read
                }
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ThreadDebug] Found \(results.count) related messages for \(msg.id.prefix(40))")
                    for r in results {
                        BackgroundSyncLogger.logDebug("[ThreadDebug]   related: id=\(r.id.prefix(40)) rfc822=\(r.rfc822MessageId ?? "nil") inReplyTo=\(r.inReplyTo ?? "nil") folder=\(r.folderPath)")
                    }
                }
                // No ordering guard here: the display turn orders this publish
                // after every earlier read, so a stale result cannot land over a
                // newer one (#992). Empty→empty is a no-op for display.
                // A refusal can land during the scan's read (the poll's header
                // recovery runs outside display turns): publish nothing for it.
                guard !self.openRefused else { return }
                if results.isEmpty && self.threadMessages.isEmpty
                    && copies.isEmpty && self.threadCopies.isEmpty {
                    self.hasLoadedThread = true
                    return
                }
                // Freeze re-check at the MUTATION site: the detached thread
                // query can outlast a QuickLook preview appearing, and the
                // caller's entry check cannot see a freeze that began during
                // the await. Discard these results and buffer a wholesale
                // reload for the release flush.
                if PreviewFreezeGate.shared.isFrozen {
                    self.pendingThreadRefreshOnRelease = true
                    return
                }
                // The copies come from the same load, so the chat's rows are one snapshot.
                // Assigned only when they changed: nothing renders them, but the chat observes
                // them to read a copy that joins.
                var overlayedCopies = copies
                self.applyOverlay(to: &overlayedCopies)
                if overlayedCopies != self.threadCopies { self.threadCopies = overlayedCopies }
                // Remote state wins for CONTENT: an EMPTY result CLEARS stale
                // bubbles (e.g. an end-of-merge `.nseMergeDidCommit` after
                // inbox removals deleted every related member). In-flight
                // optimistic mutations survive via applyOverlay (display
                // fields) plus the FIELD-LEVEL move preserve for locally-moved
                // bubbles — folder fields are deliberately NOT in applyOverlay;
                // see preservingLocalMove for the full contract (the pin ends
                // when the move op's queued closure runs completeLocalMove).
                var overlayed = results
                self.applyOverlay(to: &overlayed)
                // The pin window is the move OP's lifetime (completeLocalMove
                // removes it when the op's continuation runs) — no overlay-
                // based pruning here: the overlay coalesces one entry per id,
                // so a sibling op's drain would end the window early and an
                // undo's own entry would extend it (ADR-IOS-049 round-8).
                if !self.localMovePins.isEmpty {
                    for i in overlayed.indices where self.localMovePins[overlayed[i].id] != nil {
                        if let current = self.threadMessages.first(where: { $0.id == overlayed[i].id }) {
                            overlayed[i] = self.preservingLocalMove(
                                fresh: overlayed[i], current: current
                            )
                        }
                    }
                    // An IN-FLIGHT moved bubble may already be EXCLUDED from
                    // fresh results (the optimistic local write can land the
                    // row in Trash before the op's continuation un-pins) —
                    // re-append its current in-memory row so the card doesn't
                    // flicker out mid-drain. Post-completion reloads (pin
                    // removed) follow fresh results: a trashed card drops,
                    // same as a fresh open of this view would show.
                    for id in self.localMovePins.keys where !overlayed.contains(where: { $0.id == id }) {
                        if let current = self.threadMessages.first(where: { $0.id == id }) {
                            overlayed.append(current)
                        }
                    }
                }
                // No-op guard: an UNRELATED merge re-runs this reload but
                // ThreadDetection returns the same set, so reassigning the
                // @Observable array + recomputing the splits would invalidate
                // the thread view for nothing (merges fire 2 posts on every
                // push/foreground/boot). Full-value equality — never a field
                // subset, which could silently drop a real thread update.
                guard overlayed != self.threadMessages else {
                    self.hasLoadedThread = true
                    return
                }
                self.threadMessages = overlayed
                self.recomputeThreadSplit()
                self.hasLoadedThread = true
            } catch {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ThreadDebug] Failed to load thread messages: \(error)")
                }
            }
        } }
        noteThreadScanRequestForTesting(scan, anchor: msg.id)
    }

    /// Test seam: counts each thread scan asked for and when it ends, so a test can see which
    /// write asked for one and wait until every scan it asked for has ended. No-op outside DEBUG.
    private func noteThreadScanRequestForTesting(_ scan: Task<Void, Never>, anchor: String) {
        #if DEBUG
        // Only while a test listens, so a debug build of the app starts no extra tasks.
        guard let hook = _threadScanRequestHook else { return }
        threadScansAskedForTesting += 1
        Task { [weak self] in
            await scan.value
            self?.threadScansEndedForTesting += 1
        }
        hook(anchor)
        #endif
    }
}
