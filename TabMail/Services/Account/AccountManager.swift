/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import UIKit

// MARK: - Backfill Progress Model

struct BackfillProgress {
    let accountId: String
    let email: String
    var startedAt: Date
    var isPaused: Bool
    /// True once all folders have finished header backfill (UID/page-token walk complete).
    var headersDone: Bool

    /// Total emails in FTS for this account (denominator — grows while headers are crawled)
    var totalEmails: Int = 0
    /// Emails whose body question is SETTLED for this account (numerator).
    ///
    /// Historically "emails with a non-empty FTS body", which is no longer what it
    /// counts: it is `MessageHeader.bodySettledRequest`, i.e. fetched OR confirmed-empty
    /// OR quarantined by the oversized-metadata flag. The name is kept because it is the
    /// published field; read the request for the definition.
    var ftsIndexed: Int = 0

    /// UID-based progress (IMAP): total UIDs across all folders (sum of UIDNEXT-1)
    var uidTotal: Int = 0
    /// UID-based progress (IMAP): UIDs already walked (UIDNEXT-1 minus cursor for each folder)
    var uidWalked: Int = 0

    /// Count of body-eligible headers still awaiting fetch — `headerComplete=1`,
    /// no body yet, not confirmed-empty, and not quarantined by the
    /// oversized-metadata flag. The definition lives in
    /// `MessageHeader.pendingBodyRequest`; it matches the selection criteria the body
    /// queues use (`ActiveBodyQueue.admissionSQL` / `BackfillBodyQueue.admissionSQL`),
    /// which is what makes "reaches 0" mean "the queues have nothing left to offer".
    /// The backfill body phase is done when this reaches 0. Used for completion INSTEAD
    /// of `ftsIndexed >= totalEmails`, because `totalEmails` can be a server-reported
    /// count that counts a different population than what we store (see
    /// `isFullyComplete`).
    var pendingBodyCount: Int = 0

    /// A folder's listing of older mail went past something because a request
    /// failed, and its repeat has not completed yet (`CatchUpSchedule.repeatOwed`).
    var olderMailRepeatOwed: Bool = false

    // EMA rate tracking — messages per second.
    var lastIndexedCount: Int = 0
    var lastRateUpdate: Date = .distantPast
    var emaRate: Double = 0
    var emaUpdateCount: Int = 0
    private static let emaWindowSize: Int = 10_000

    /// Linear progress: uses UID walk during header phase, FTS indexing after.
    /// UID walk progress is more accurate during backfill because UIDNEXT gives
    /// a known total scope, unlike FTS where the denominator keeps growing.
    var fractionComplete: Double {
        if !headersDone && uidTotal > 0 {
            return min(1.0, Double(uidWalked) / Double(uidTotal))
        }
        guard totalEmails > 0 else { return 0.0 }
        return min(1.0, Double(ftsIndexed) / Double(totalEmails))
    }

    /// True when the header crawl is done, every fetchable body is indexed AND no
    /// folder owes a repeat of its older-mail listing: while part of a folder may be
    /// missing, the account does not read complete. For display only: the backfill
    /// worker and the keep-awake lock follow the folders' walk (`folderWalkDone`).
    ///
    /// Gates on `pendingBodyCount == 0` rather than `ftsIndexed >= totalEmails`.
    /// `totalEmails` is a server-reported denominator for Gmail/Exchange that
    /// counts a DIFFERENT population than the mail headers we store — for
    /// Exchange it's `SUM(folder.totalItemCount)` (incl. Deleted Items, Junk,
    /// hidden/system folders, and non-mail items dropped on parse); for Gmail
    /// it's the dedup'd `messagesTotal` vs. our per-label rows. It can permanently
    /// exceed what we can ever store, so an `ftsIndexed >= totalEmails` gate would
    /// never be satisfiable and "Sync Complete" would never fire. `pendingBodyCount`
    /// is local and self-terminating, so it reaches 0 once the body queues have nothing
    /// fetchable left.
    ///
    /// ⚠️ "Self-terminating" is not one mechanism. Empty and 404 bodies terminate by
    /// CONFIRMING EMPTY (`bodyEmptyConfirmed = 1`, after three attempts). An OVERSIZED
    /// body does the opposite — the content demonstrably exists, so confirming it empty
    /// would be a data-integrity-rule-1 violation, and it terminates by being
    /// QUARANTINED (`bodyMetadataOversized = 1`) instead. This comment used to lump all
    /// three together as "confirm-empty"; that conflation is exactly what the quarantine
    /// exists to undo, and it is how a permanently searchable-but-unopenable message got
    /// shipped once already.
    ///
    /// No message count is required: `headersDone` is true only once a folder list is stored and every folder's walk is
    /// done (`SyncEngine.folderWalkDone`), so an account with no messages at all reads complete too (#1283).
    var isFullyComplete: Bool {
        headersDone && pendingBodyCount == 0 && !olderMailRepeatOwed
    }

    /// ETA in seconds based on exponential moving average of indexing rate.
    var estimatedSecondsRemaining: Double? {
        let remaining = totalEmails - ftsIndexed
        guard remaining > 0, emaRate > 0.01 else { return nil }
        return Double(remaining) / emaRate
    }

    /// Update EMA rate based on new indexed count. Call after each progress update.
    mutating func updateRate() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastRateUpdate)
        let delta = ftsIndexed - lastIndexedCount
        if elapsed >= 1.0 && delta > 0 {
            let instantRate = Double(delta) / elapsed
            emaUpdateCount = min(emaUpdateCount + 1, Self.emaWindowSize)
            let alpha = 1.0 / Double(emaUpdateCount)
            emaRate = alpha * instantRate + (1 - alpha) * emaRate
            lastIndexedCount = ftsIndexed
            lastRateUpdate = now
        } else if delta > 0 && lastRateUpdate == .distantPast {
            lastIndexedCount = ftsIndexed
            lastRateUpdate = now
        }
    }
}

/// Coalesces foreground callers; the shared store fences concurrent NSE writes.
actor OAuthRefreshCoordinator {
    private var inFlightTask: (id: UUID, generation: String, task: Task<String, any Error>)?
    private var invalidated = false
    private let store: ProviderCredentialStore

    init(invalidated: Bool = false, store: ProviderCredentialStore = .shared) {
        self.invalidated = invalidated
        self.store = store
    }

    func invalidate() {
        invalidated = true
        inFlightTask?.task.cancel()
        inFlightTask = nil
    }

    func refresh(accountId: String, email: String,
                 using refresher: @escaping @Sendable (String) async throws -> OAuthTokens) async throws -> String {
        guard !invalidated, let generation = store.activation(accountId: accountId)?.generation else {
            throw ProviderError.authenticationFailed
        }
        let taskId: UUID
        let task: Task<String, any Error>
        if let existing = inFlightTask, existing.generation == generation {
            taskId = existing.id
            task = existing.task
        } else {
            taskId = UUID()
            task = Task {
                try await CredentialRefreshBackgroundTask.run { [store] in
                    let result = try await store.refresh(accountId: accountId, generation: generation) { refresh in
                        let tokens = try await refresher(refresh)
                        return ProviderCredentialStore.Tokens(accessToken: tokens.accessToken,
                            refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt)
                    }
                    return result.accessToken
                }
            }
            inFlightTask = (taskId, generation, task)
        }
        defer { if inFlightTask?.id == taskId { inFlightTask = nil } }
        let token: String
        do { token = try await task.value }
        catch CredentialRefreshError.requiresAuthorization { throw ProviderError.authenticationFailed }
        catch CredentialRefreshError.inactive { throw ProviderError.authenticationFailed }
        guard !invalidated, store.activation(accountId: accountId)?.generation == generation else {
            throw ProviderError.authenticationFailed
        }
        return token
    }
}

actor AccountManager {
    static let shared = AccountManager()

    var providers: [String: any EmailProvider] = [:]
    var workQueues: [String: ProviderWorkQueue] = [:]
    var calendarProviders: [String: any CalendarProvider] = [:]
    /// The assistant's calendars, for the accounts it reaches through a server of its own (`connectGoogleCalendar`).
    var assistantCalendars: [String: AssistantCalendar] = [:]
    /// The assistant's client ID at Google. Without one the assistant uses every account's own calendar and mail.
    /// A variable only so that a test can set it.
    nonisolated var assistantClientId: String {
        get { assistantClientIdValue.withLock { $0 } }
        set { assistantClientIdValue.withLock { $0 = newValue } }
    }
    private nonisolated let assistantClientIdValue = Mutex(OAuthConfig.googleAssistantClientId)

    /// PORT adaptation of v2final AccountManagerQueue's concrete registered-
    /// provider switch. Persisted Account.provider is never mutation authority.
    nonisolated static func draftRuntimeIdentityKind(
        for provider: any EmailProvider
    ) -> DraftRuntimeIdentityKind {
        switch provider {
        case is GmailProvider: .gmail
        case is ExchangeProvider: .outlook
        case is IMAPProvider: .imap
        case is DemoProvider: .demo
        default: .unknown
        }
    }

    func draftRuntimeIdentityKind(accountId: String) -> DraftRuntimeIdentityKind? {
        providers[accountId].map(Self.draftRuntimeIdentityKind(for:))
    }
    /// Per-op outcome awaiters used by `calendar_event_create` to surface drain
    /// results back to the LLM in the same turn (so it can correct args on
    /// permanent failure). Key = `PendingCalendarOperation.id`. Resumed exactly
    /// once by the drain at every terminal branch (success/notFound/scope/
    /// auth/badRequest) and on transient retry-back-to-queued.
    var calendarOpAwaiters: [String: CheckedContinuation<CalendarOpOutcome, Never>] = [:]
    /// The calendar changes just confirmed and not sent yet, by row, and how each is sent. In memory only, so a
    /// change the app was closed on is never sent later (ADR-IOS-133), and an answer to Google is never written down.
    var calendarOpsToSend: [String: CalendarSend] = [:]
    /// A sync trigger that finds an account busy asks the scheduler for the
    /// account's one follow-up stage 2 (the sync design block in
    /// SyncEngineOneSyncAtATime.swift).
    let syncEngine = SyncEngine(syncFollowUp: { accountId in
        Task { @MainActor in await SyncScheduler.shared.runSyncFollowUp(accountId: accountId) }
    })
    /// The differing addresses `storeOwnAddress` has asked about since the app started.
    var ownAddressQuestions: Set<OwnAddressQuestion> = []
    private var _oauthService: OAuthService?
    /// OAuthService is @MainActor (uses ASWebAuthenticationSession).
    /// Created lazily on first use from MainActor context. All callers
    /// are async and hop to MainActor for the OAuth UI flow anyway.
    var oauthService: OAuthService {
        get async {
            if let existing = _oauthService { return existing }
            let service = await MainActor.run { OAuthService() }
            _oauthService = service
            return service
        }
    }
    #if DEBUG
    func setOAuthServiceForTesting(_ service: OAuthService?) { _oauthService = service }
    #endif
    let backendClient = BackendClient()

    /// Per-account OAuth refresh coordinators — shared between mail + calendar providers
    /// to prevent concurrent refresh token rotation races.
    private var oauthCoordinators: [String: OAuthRefreshCoordinator] = [:]
    /// Process-local terminal fence for rows that committed absent. It is
    /// synchronous because OAuth accessors captured by providers outlive their
    /// AccountManager dictionary entry and must consult it without an actor hop.
    private nonisolated let removedAccountRuntimeFence = Mutex<Set<String>>([])

    nonisolated func isRuntimeRemoved(_ accountId: String) -> Bool {
        removedAccountRuntimeFence.withLock { $0.contains(accountId) }
    }

    /// The accounts whose warning stands because the Keychain held no sign-in (`noteSignInMissing`). In memory like the
    /// warning itself, and behind a lock for the same reason as the fence above.
    private nonisolated let missingSignIns = Mutex<Set<String>>([])
    /// New accounts whose row is stored while their first sign-in is still being saved.
    private nonisolated let firstSignInsBeingSaved = Mutex<Set<String>>([])

    /// Around storing a new account's row and its sign-in: a request in between asks nobody to sign in again.
    nonisolated func setFirstSignInBeingSaved(_ isBeingSaved: Bool, accountId: String) {
        firstSignInsBeingSaved.withLock {
            if isBeingSaved { $0.insert(accountId) } else { $0.remove(accountId) }
        }
    }

    private func oauthCoordinator(for accountId: String) -> OAuthRefreshCoordinator {
        guard !isRuntimeRemoved(accountId) else {
            return OAuthRefreshCoordinator(invalidated: true)
        }
        if let existing = oauthCoordinators[accountId] {
            return existing
        }
        let coordinator = OAuthRefreshCoordinator()
        oauthCoordinators[accountId] = coordinator
        return coordinator
    }

    /// Account IDs that failed authentication (shown in settings)
    var authFailedAccounts: Set<String> = [] {
        didSet {
            let copy = authFailedAccounts
            Task { @MainActor in AccountManagerState.shared.authFailedAccounts = copy }
            // The warning's end, whoever took it down: the account's emails that waited for the sign-in go out.
            for accountId in oldValue.subtracting(authFailedAccounts) {
                _ = missingSignIns.withLock { $0.remove(accountId) }
                Task { await sendWhatWaitedForSignIn(accountId) }
            }
        }
    }

    /// Check if an error is a genuine authentication failure (not a timeout or network error).
    ///
    /// Typed only. A refused IMAP login is classified by its response code where
    /// it happens (`IMAPProvider.createServer`), which reports through the
    /// injected `SignInOutcomeReporter`; matching the error's text here would let a
    /// temporary refusal whose prose says "login failed" ask the user to sign in.
    nonisolated func isAuthError(_ error: Error) -> Bool {
        if case ProviderError.authenticationFailed = error { return true }
        return false
    }

    // processingAccounts and aiProcessingTasks removed — AI processing now handled by
    // ActiveBodyQueue + ActiveAIQueue actors (event-driven, decoupled from sync).

    var dbPool: PrioritizedDatabase { AppDatabase.dbPool }

    // MARK: - UIDVALIDITY reset reaction — trigger channel + single-flight (T4.S6)

    /// The purge-and-resync reaction is wired into this closure. `Mutex`-backed
    /// nonisolated seam (Resilience Rule 5): several detection sites are SYNCHRONOUS
    /// GRDB write closures, which cannot `await`, so firing must not require one.
    /// Test-injectable via `setUidValidityChangeHandlerForTesting`.
    ///
    /// PORTED from `v2final:TabMail/Services/Account/AccountManager.swift`
    /// (`uidValidityChangeHandlerBox`). Its companion there,
    /// `uidValidityLedgerBox` / `recordObservedUidValidity`, does NOT transfer:
    /// that mirror exists so a SELECT-time compare can read the stored epoch
    /// without awaiting a DB read, and every v3 detection site already holds a
    /// `Database` (or a freshly-read `Folder`) and reads `lastKnownUidValidity`
    /// directly. A second, eventually-consistent copy of a value we already have
    /// in hand would only add a way to disagree with it.
    private nonisolated let uidValidityChangeHandlerBox = Mutex<
        @Sendable (_ accountId: String, _ folderPath: String, _ storedValue: UInt32, _ observedValue: UInt32) -> Void
    >(AccountManager.defaultUidValidityChangeHandler)

    /// The real entry point: spawns `runUidValidityResetReaction` on an unstructured
    /// Task (this closure is `nonisolated`/synchronous — it can be invoked from
    /// inside a GRDB write closure, which cannot `await`).
    private static func defaultUidValidityChangeHandler(
        accountId: String, folderPath: String, storedValue: UInt32, observedValue: UInt32
    ) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[UIDValidity] CHANGED accountId=\(accountId.prefix(8)) folder=\(folderPath) stored=\(storedValue) observed=\(observedValue) — triggering reset reaction")
        }
        Task {
            await AccountManager.shared.runUidValidityResetReaction(accountId: accountId, folderPath: folderPath)
        }
    }

    /// Test seam: override the change-reaction closure. Callers restore in `defer`
    /// via `resetUidValidityChangeHandlerForTesting()`.
    nonisolated func setUidValidityChangeHandlerForTesting(
        _ handler: @escaping @Sendable (
            _ accountId: String, _ folderPath: String, _ storedValue: UInt32, _ observedValue: UInt32
        ) -> Void
    ) {
        uidValidityChangeHandlerBox.withLock { $0 = handler }
    }

    /// Restore the production handler (keeps the default `private`).
    nonisolated func resetUidValidityChangeHandlerForTesting() {
        uidValidityChangeHandlerBox.withLock { $0 = AccountManager.defaultUidValidityChangeHandler }
    }

    /// Fire the change-reaction closure. Callable from a synchronous context (a GRDB
    /// write closure) without `await`.
    nonisolated func fireUidValidityChangeHandler(
        accountId: String, folderPath: String, storedValue: UInt32, observedValue: UInt32
    ) {
        uidValidityChangeHandlerBox.withLock { $0 }(accountId, folderPath, storedValue, observedValue)
    }

    /// In-flight set for `runUidValidityResetReaction`, keyed by
    /// `MessageIdentity.folderId(accountId:folderPath:)`. A plain actor-isolated
    /// `Set` (not `Mutex`-boxed) is correct and load-bearing: the membership check
    /// and the insert happen synchronously inside this actor's isolation with no
    /// `await` between them, so reentrancy cannot race the check-and-insert. The
    /// durable `Folder.uidValidityResetPendingAt` flag is RE-DRIVE state, not
    /// admission arbitration — THIS set is the admission gate.
    var uidValidityReactionInFlight: Set<String> = []

    /// A trigger that arrived WHILE its folder's reaction was already running is
    /// recorded here instead of dropped, and consumed at release (which re-spawns a
    /// fresh attempt whose own trigger validation decides whether anything is still
    /// warranted).
    var uidValidityReactionRecheckRequested: Set<String> = []

    /// Test seam: simulate "a reaction for this folder is already running".
    func seedUidValidityReactionInFlightForTesting(folderId: String) {
        uidValidityReactionInFlight.insert(folderId)
    }

    /// Test seam: read side of `uidValidityReactionInFlight`.
    func isUidValidityReactionInFlightForTesting(folderId: String) -> Bool {
        uidValidityReactionInFlight.contains(folderId)
    }

    /// Test seam: clear a single-flight entry (teardown).
    func clearUidValidityReactionInFlightForTesting(folderId: String) {
        uidValidityReactionInFlight.remove(folderId)
    }

    /// Test seam: read side of `uidValidityReactionRecheckRequested`.
    func isUidValidityReactionRecheckRequestedForTesting(folderId: String) -> Bool {
        uidValidityReactionRecheckRequested.contains(folderId)
    }

    /// Test seam: clear a recheck-requested entry (teardown).
    func clearUidValidityReactionRecheckRequestedForTesting(folderId: String) {
        uidValidityReactionRecheckRequested.remove(folderId)
    }

    // MARK: - Demo Mode provider injection

    /// Plug a demo email + calendar provider into the active provider lookup.
    /// `DemoModeService.completeSetup()` calls this after seeding GRDB.
    /// Existing provider entries for the same accountId are replaced.
    /// The work queue is what the outbox and action drains run through; without
    /// it a demo send stayed queued forever and never reached Sent.
    func registerDemoProviders(email: any EmailProvider, calendar: any CalendarProvider, accountId: String) {
        providers[accountId] = email
        calendarProviders[accountId] = calendar
        workQueues[accountId] = ProviderWorkQueue(provider: email, maxConcurrency: SyncConfig.imapMaxConnectionCeiling)
        BackgroundSyncLogger.logDebug("[AccountManager] Registered demo providers for accountId=\(accountId)")
    }

    /// Remove the demo providers. Called by `DemoModeService.exit()`.
    func unregisterDemoProviders(accountId: String) {
        providers.removeValue(forKey: accountId)
        calendarProviders.removeValue(forKey: accountId)
        workQueues.removeValue(forKey: accountId)
        BackgroundSyncLogger.logDebug("[AccountManager] Unregistered demo providers for accountId=\(accountId)")
    }

    // MARK: - Test-only provider injection

    /// Test seam: populate `providers`/`workQueues` for `accountId` exactly as
    /// `connectAccount` does (same `ProviderWorkQueue` construction), without
    /// the network `provider.connect()` call or `syncEngine.register` —
    /// neither is needed to exercise `drainPendingQueue()`/`executeSingleOp`
    /// against a `MockEmailProvider`. Overwrites any existing provider/queue
    /// for `accountId` (mirrors `registerDemoProviders`'s replace-on-call
    /// semantics). Mirrors the `…ForTesting()` naming convention
    /// (`overlayOpRefCountForTesting`).
    func registerProviderForTesting(accountId: String, provider: any EmailProvider) {
        providers[accountId] = provider
        workQueues[accountId] = ProviderWorkQueue(provider: provider, maxConcurrency: SyncConfig.imapMaxConnectionCeiling)
    }

    /// Test seam: undo `registerProviderForTesting`. Tests should call this in
    /// their teardown so a registered mock provider/queue doesn't leak into a
    /// later test that reuses the same accountId (the primary defenses are
    /// `.serialized` suites + unique accountIds per test — this closes the
    /// gap for tests that want an explicit unregister).
    func unregisterProviderForTesting(accountId: String) {
        providers.removeValue(forKey: accountId)
        workQueues.removeValue(forKey: accountId)
    }

    #if DEBUG
    /// Test seam: register `provider` for `account` exactly as `connectAccount`
    /// does: one `ProviderWorkQueue`, sized by provider, shared by the outbox and
    /// action drains (`workQueues`) and the sync engine. Without the network
    /// connect or the initial sync. Undo with `disconnectProviderForTesting`.
    func connectProviderForTesting(account: Account, provider: any EmailProvider) async {
        providers[account.id] = provider
        let concurrency: Int
        switch account.provider {
        case .gmail: concurrency = SyncConfig.gmailWorkQueueConcurrency
        case .outlook: concurrency = SyncConfig.exchangeWorkQueueConcurrency
        default: concurrency = SyncConfig.imapMaxConnectionCeiling
        }
        let queue = ProviderWorkQueue(provider: provider, maxConcurrency: concurrency)
        workQueues[account.id] = queue
        await syncEngine.register(accountId: account.id, provider: provider, workQueue: queue)
    }

    /// Test seam: the post-drain phase (`AccountOperationExecutor.finishDrain`)
    /// of a drain that recorded `folderKeys` (`"accountId|path"`) as folders to
    /// sync, without executing any operation.
    func finishDrainForTesting(foldersToSync folderKeys: [String]) async {
        operationExecutor.beginDrain(using: self)
        operationExecutor.recordFoldersToSyncForTesting(folderKeys, using: self)
        await operationExecutor.finishDrain(using: self)
    }

    /// Test seam: undo `connectProviderForTesting`.
    func disconnectProviderForTesting(accountId: String) async {
        providers.removeValue(forKey: accountId)
        workQueues.removeValue(forKey: accountId)
        await syncEngine.remove(accountId: accountId)
    }
    #endif

    /// Test seam: the calendar sibling of `registerProviderForTesting`, so the
    /// calendar tools and `drainCalendarQueue` can be exercised against a
    /// `MockCalendarProvider` without a network account. Same replace-on-call
    /// semantics as `registerDemoProviders`. Deliberately an EXPLICIT
    /// registration rather than a nil-defaulted injection point: a seam that
    /// silently falls back to the real provider lookup fails DANGEROUS.
    func registerCalendarProviderForTesting(accountId: String, provider: any CalendarProvider) {
        calendarProviders[accountId] = provider
    }

    /// Test seam: the assistant's calendar of `accountId`, as `connectGoogleCalendar` sets it; nil removes it.
    func setAssistantCalendarForTesting(accountId: String, _ calendar: AssistantCalendar?) {
        assistantCalendars[accountId] = calendar
    }

    /// Test seam: undo `registerCalendarProviderForTesting`.
    func unregisterCalendarProviderForTesting(accountId: String) {
        calendarProviders.removeValue(forKey: accountId)
    }

    /// Guard for pending queue drain (used by AccountManagerQueue).
    var isDraining = false
    /// Set when drainPendingQueue() is called while isDraining — triggers re-drain on completion.
    var needsRedrain = false

    /// An in-flight IMAP MOVE cannot name its opposite until COPYUID returns
    /// the destination UID. Keep that short-lived opposite in memory; if the
    /// process dies, sync simply exposes the completed forward move.
    struct DeferredMoveSuccessor: Sendable, Equatable {
        let predecessorOperationId: String
        let predecessorDestinationPath: String
        let oldHeaderId: String
        var desiredDestinationPath: String
        /// An Undo recorded it, and no later move sent the email elsewhere: if it
        /// cannot run, the user is told that the Undo did not take (#521).
        var isUndo = false
        /// The email this successor moves: the Message-ID of its row when the
        /// successor was recorded, nil when that row has no usable Message-ID.
        /// An Undo cancels a successor only for the same email; another email
        /// that later took this address owns its successor (C3). A content
        /// witness that can only refuse, never an address (ADR-IOS-068/D4).
        let messageIdentity: ExpectedMessageIdentity?
    }

    /// Old source-address header id -> latest successor.
    var deferredMoveSuccessors: [String: DeferredMoveSuccessor] = [:]

    /// A read or flag the user set on an email an IMAP move has put in its new folder before the
    /// server proved its address there (#939). The row is already shown as the user set it; the
    /// change is sent once the move's COPYUID proves the new address
    /// (`sendHeldFlagChanges(after:result:)`); a move that leaves the queue with no result sends it
    /// wherever the email is now (back in its folder after a refused move). Held in memory, like
    /// `deferredMoveSuccessors`: if the process dies, or the move's copy landed but the server
    /// named no new address, the change is not sent and the folder shows the server's state at its
    /// next listing.
    struct HeldFlagChange: Sendable, Equatable {
        /// The email the change was made on. A row at that id that is not this email (a stuck
        /// row replaced by a listing, an id reset) never receives it.
        let identity: ExpectedMessageIdentity
        var read: Bool?
        var flagged: Bool?
    }

    /// The moved row's header id (its id until the move re-keys it) -> the latest read and flag
    /// the user set on it.
    var heldFlagChanges: [String: HeldFlagChange] = [:]

    /// One execution/settlement owner for this manager's queue lifetime.
    let operationExecutor = AccountOperationExecutor()


    /// THIS PROCESS STILL OWNS EVERY ROW IT CLAIMED AND COULD NOT RETURN TO
    /// `queued`.
    ///
    /// `PendingOperation.id` -> the `incrementRetryCount` choice the site that
    /// tried to requeue it made. Written by `requeueOrRetain` when its
    /// `retryWrite` throws, consumed by `recoverPendingRequeues` at the top of
    /// the next drain.
    ///
    /// 🚨 WHY IT EXISTS. Eight drain sites return a claimed-but-unexecuted
    /// operation to `queued`, and every one of them ran best-effort with the
    /// write's error DISCARDED (`try? await retryWrite`). The producers of those
    /// failures are database-wide — GRDB suspends writes when the app is
    /// backgrounded mid-drain while WAL reads keep working (ADR-IOS-041); a full
    /// disk or an I/O error at COMMIT does the same — so the requeue fails in the
    /// same breath as whatever forced it. The row is then left `inFlight`, a
    /// state only the claim transaction writes and one `claimFrontierOperation`
    /// refuses, so
    /// NO later pass in this process can pick it up. Startup recovery requeues
    /// it after a restart, but live-process ownership must make progress without
    /// requiring the user to restart.
    ///
    /// The value is the retry-count choice rather than `Void` so the recovery
    /// charges exactly what the original site would have charged: the
    /// evidence-unavailable and transient-error sites pass `true`, the other six
    /// pass the default, and a recovery that flattened them would either hide the
    /// runaway-retry case or invent a provider failure that never happened.
    ///
    /// 🚨 IT IS NOW THE ONLY IN-MEMORY OWNERSHIP MAP OF ITS KIND, because the
    /// GLOBAL SINGLE-OPERATION EXECUTOR removed the thing the retired sibling
    /// map (`pendingRetirementSuffixes`) existed for. That map returned the ops
    /// this process had CLAIMED behind a halted lane's retirement, and a claimed
    /// suffix is only possible when several rows are `inFlight` at once. The
    /// executor claims exactly ONE row, executes it, and commits its result
    /// before claiming again, so behind a retained retirement there is nothing
    /// claimed — the followers are still `queued` and the next iteration reaches
    /// them normally. Do not reintroduce a suffix map without first
    /// reintroducing concurrent claims, which is the divergence this whole
    /// change removes.
    ///
    /// BOUNDED and SHORT-LIVED exactly like the executor’s retained settlement above — the one
    /// map left beside it: an entry exists
    /// only between a refused requeue and the next drain, and leaves on recovery
    /// (including the zero-row case — the row was cancelled, wiped or already
    /// requeued, so ownership is resolved either way) or with the process.
    ///
    /// THE RESIDUAL, stated where the next editor will read it: a PROCESS DEATH
    /// while an id is owned only in memory leaves the row `inFlight`, and launch
    /// applies its existing disposition to it — the behaviour registered as
    /// [#116](https://github.com/TabMail/tabmail-ios/issues/116), inside the
    /// process-death window this design already accepts. Nothing here widens it.
    var pendingRequeues: [String: Bool] = [:]

    // MARK: - FIFO Local Write Queue

    /// Serial queue for ALL local DB writes from user actions.
    /// Ensures writes commit in the same order the user performed them,
    /// eliminating races between concurrent Tasks (e.g., markRead + move).
    /// Each closure carries the `FolderResetGeneration` stamp taken when it was
    /// enqueued; the drain runs it under that stamp, so an admission inside it
    /// refuses a folder whose id reset finished after the gesture.
    private var writeQueue: [(stamp: UInt64, work: @Sendable () async -> Void)] = []
    private var isDrainingLocalWrites = false

    /// Synchronous admission ledger for callers that cannot `await` the actor
    /// hop into `enqueueWrite`. The token exists before their unstructured
    /// `Task` is spawned and is retired only after that task has appended its
    /// closure to the actor-owned FIFO. `awaitWriteQueueDrain` snapshots this
    /// ledger so its barrier cannot overtake a pre-existing enqueue hop.
    private struct WriteAdmissions: Sendable {
        var nextToken: UInt64 = 0
        var notYetEnqueued: Set<UInt64> = []
        #if DEBUG
        var waitersForTesting = 0
        #endif
    }
    private let writeAdmissions = Mutex(WriteAdmissions())

    #if DEBUG
    /// Test seam: publish a synchronous admission that has not reached the
    /// FIFO yet, as an in-flight `enqueueWriteFromSynchronousContext` hop
    /// does, until `releaseWriteAdmissionForTesting`.
    nonisolated func holdWriteAdmissionForTesting() -> UInt64 {
        writeAdmissions.withLock { admissions -> UInt64 in
            admissions.nextToken &+= 1
            admissions.notYetEnqueued.insert(admissions.nextToken)
            return admissions.nextToken
        }
    }

    nonisolated func releaseWriteAdmissionForTesting(_ token: UInt64) {
        _ = writeAdmissions.withLock { $0.notYetEnqueued.remove(token) }
    }

    /// Test seam: awaited by every synchronous enqueue's actor hop before it
    /// appends, so a test can hold the hop open.
    nonisolated let enqueueHopHoldForTesting = Mutex<(@Sendable () async -> Void)?>(nil)

    /// Test seam: calls of `enqueueWriteAfterPriorAdmissions` currently
    /// waiting for earlier admissions.
    nonisolated func writeAdmissionWaitersForTesting() -> Int {
        writeAdmissions.withLock { $0.waitersForTesting }
    }
    #endif

    /// Enqueue a local DB write. Executes FIFO. Never blocks caller.
    func enqueueWrite(_ work: @escaping @Sendable () async -> Void) {
        enqueueWrite(work, stamp: FolderResetGeneration.stampForNewWork())
    }

    private func enqueueWrite(_ work: @escaping @Sendable () async -> Void, stamp: UInt64) {
        writeQueue.append((stamp, work))
        if !isDrainingLocalWrites {
            isDrainingLocalWrites = true
            Task { await drainLocalWrites() }
        }
    }

    /// Admit a FIFO write from a synchronous caller. Unlike an open-coded
    /// `Task { await enqueueWrite(...) }`, this publishes a token before the
    /// actor hop, allowing the production durability barrier and deterministic
    /// tests to wait for work that was requested but not appended yet.
    nonisolated func enqueueWriteFromSynchronousContext(
        _ work: @escaping @Sendable () async -> Void
    ) {
        // Stamped here, synchronously at gesture time, not after the actor hop.
        let stamp = FolderResetGeneration.stampForNewWork()
        let token = writeAdmissions.withLock { admissions -> UInt64 in
            admissions.nextToken &+= 1
            let token = admissions.nextToken
            admissions.notYetEnqueued.insert(token)
            return token
        }
        Task {
            #if DEBUG
            if let hold = enqueueHopHoldForTesting.withLock({ $0 }) { await hold() }
            #endif
            await self.enqueueWrite(work, stamp: stamp)
            _ = writeAdmissions.withLock { admissions in
                admissions.notYetEnqueued.remove(token)
            }
        }
    }

    private func drainLocalWrites() async {
        while !writeQueue.isEmpty {
            let next = writeQueue.removeFirst()
            await FolderResetGeneration.$gestureStamp.withValue(next.stamp) {
                await next.work()
            }
        }
        isDrainingLocalWrites = false
    }

    /// User-action quiescence barrier — returns once every closure enqueued
    /// before this call has run, including a gesture intent registered before
    /// the call whose unstructured enqueue hop has not reached this actor yet.
    ///
    /// Each pass appends a continuation-resuming closure to the back of
    /// `writeQueue`; because the queue is strictly FIFO, every write already
    /// enqueued is guaranteed to have drained when that continuation resumes.
    /// Synchronous callers use `enqueueWriteFromSynchronousContext`, which
    /// publishes an admission token before its unstructured actor hop. This
    /// method snapshots the highest token that existed at entry, waits until
    /// every such token has reached the FIFO, then appends one final barrier
    /// behind those closures. Later admissions are outside this call's
    /// contract. This is a condition wait, not a timing retry: no sleep or
    /// widened deadline is involved.
    /// `AccountManager` is an actor and `enqueueWrite` is a same-actor call,
    /// so no `Task` hop is needed here (contrast the test-only mirror of this
    /// pattern, which hops via `Task` because it's called from `@MainActor`
    /// test code). Used by `AppDelegate`'s background durability checkpoint
    /// to flush queued writes (including ADR-IOS-057 intent-cycle executors)
    /// before the WAL fsync.
    func awaitWriteQueueDrain() async {
        let admissionCeiling = writeAdmissions.withLock { $0.nextToken }
        while writeAdmissions.withLock({ admissions in
            admissions.notYetEnqueued.contains { $0 <= admissionCeiling }
        }) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                enqueueWrite { cont.resume() }
            }
        }
        // A targeted admission may have reached the FIFO immediately after
        // the preceding barrier and immediately before the ledger check. This
        // final pass is therefore mandatory even when the loop ran.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueWrite { cont.resume() }
        }
    }

    /// Append work after every synchronous admission that already existed at
    /// entry, but do not wait for any queued closure to execute. Undo uses this
    /// to preserve gesture order while returning immediately behind a gated or
    /// slow forward move.
    func enqueueWriteAfterPriorAdmissions(
        _ work: @escaping @Sendable () async -> Void
    ) async {
        // Stamped at entry, before the wait for earlier admissions.
        let stamp = FolderResetGeneration.stampForNewWork()
        let admissionCeiling = writeAdmissions.withLock { $0.nextToken }
        #if DEBUG
        writeAdmissions.withLock { $0.waitersForTesting += 1 }
        defer { writeAdmissions.withLock { $0.waitersForTesting -= 1 } }
        #endif
        while writeAdmissions.withLock({ admissions in
            admissions.notYetEnqueued.contains { $0 <= admissionCeiling }
        }) {
            await Task.yield()
        }
        enqueueWrite(work, stamp: stamp)
    }

    /// Races `awaitWriteQueueDrain()` against a deadline: returns as soon as
    /// EITHER the drain barrier resumes OR `timeoutSeconds` elapses, whichever
    /// is first — never blocks past the deadline. On timeout the barrier's
    /// continuation isn't lost, just abandoned by this call: it still resumes
    /// later once the queue actually drains (per `awaitWriteQueueDrain`'s own
    /// contract) — its result is simply discarded because nobody is waiting
    /// on it anymore. Extracted as a standalone static func (rather than
    /// inlined at the call site) so both production (`AppDelegate`'s
    /// background durability checkpoint) and tests exercise the exact same
    /// race code.
    ///
    /// Deliberately NOT a `withTaskGroup` race of two child tasks. Verified
    /// empirically: `withTaskGroup` implicitly awaits every child task before
    /// its closure scope returns — even after `cancelAll()` — and cancellation
    /// is cooperative, so a child parked on `awaitWriteQueueDrain()`'s bare
    /// `CheckedContinuation` (which never observes cancellation) is NOT
    /// forcibly finished; the outer call blocks until it actually resumes,
    /// i.e. until the queue genuinely drains. That reintroduces the exact
    /// "pathological queue holds the background budget hostage" failure this
    /// method exists to prevent. Instead, race two UNSTRUCTURED `Task`s (which
    /// are allowed to outlive this function) against a single shared
    /// continuation, guarded so it resumes exactly once: whichever finishes
    /// first — the drain or the timer — resumes the caller; the loser keeps
    /// running harmlessly to completion (a no-op second `finishOnce()` call)
    /// once the queue actually drains later.
    static func awaitWriteQueueDrainOrTimeout(timeoutSeconds: Double) async {
        await withCheckedContinuation { (outer: CheckedContinuation<Void, Never>) in
            let resumed = Mutex(false)
            let finishOnce: @Sendable () -> Void = {
                guard !resumed.withLock({ let was = $0; $0 = true; return was }) else { return }
                outer.resume()
            }
            Task {
                await AccountManager.shared.awaitWriteQueueDrain()
                finishOnce()
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                finishOnce()
            }
        }
    }

    // MARK: - Recently Completed Protection (per-entry expiry)

    /// Message IDs recently protected from sync stale-deletion/overwrite, keyed to
    /// their EXPIRY date (not insertion date — each entry carries its own TTL).
    /// Two distinct callers use different TTLs:
    /// - PendingOperation completion (`AccountManagerQueue`) bridges the gap between
    ///   PendingOp deletion and server-side state propagation — default TTL
    ///   `SyncConfig.recentlyCompletedTTLSeconds` (30s).
    /// - NSE push-merge arrival (`NSEDataBridge`) protects a message that just became
    ///   durable via push-merge from a transient server-fetch miss — longer TTL
    ///   `SyncConfig.pushMergeStaleProtectionTTLSeconds` (120s), because push-merged
    ///   rows are upserted ONLY by the merge (sync deliberately skips their upsert
    ///   while protected), so a miss needs more margin to self-correct than an
    ///   action-completion propagation gap.
    /// Sync writes check this to avoid overwriting/deleting just-arrived rows with
    /// stale server data.
    ///
    /// 🚨 THE STORE IS A `Mutex`, NOT ACTOR STATE, so a sync WRITE TRANSACTION can
    /// read it synchronously (`liveRecentlyCompleted()`) at the moment it decides
    /// what to insert or delete. Every consumer used to take an actor snapshot
    /// BEFORE its network listing fetch and consult that snapshot in the write
    /// afterwards. A move that completed during the fetch — no longer pending,
    /// protection entry postdating the snapshot — was invisible to both guards,
    /// and the source folder's pass re-inserted the just-moved message as a
    /// header-only, snippet-less ghost (issue #106; still reproduced after the
    /// per-folder read landed, because the residual window was the fetch itself,
    /// which a weak connection stretches to seconds). `recordRecentlyCompleted`
    /// runs BEFORE the op's retirement transaction commits, and every sync write
    /// is serialised behind that transaction on the same writer, so a read taken
    /// inside the sync transaction sees either the pending op or the protection
    /// entry — never neither.
    nonisolated private let recentlyCompletedStore = Mutex<[String: Date]>([:])

    var recentlyCompleted: [String: Date] { recentlyCompletedStore.withLock { $0 } }

    /// The unexpired protection set, readable from ANY isolation — call this
    /// inside the sync write transaction, not before the fetch that precedes it.
    nonisolated func liveRecentlyCompleted(now: Date = Date()) -> [String: Date] {
        recentlyCompletedStore.withLock { $0.filter { $0.value > now } }
    }

    func recordRecentlyCompleted(messageIds: [String], ttl: TimeInterval = SyncConfig.recentlyCompletedTTLSeconds) {
        let expiresAt = Date().addingTimeInterval(ttl)
        recentlyCompletedStore.withLock { store in
            for id in messageIds { store[id] = expiresAt }
        }
    }

    /// Withdraw protection keys whose protected local row no longer exists.
    ///
    /// Used for the rfc822 key of a move remnant `MessageHeaderRekey.finishMove`
    /// deleted (`IOS-MOVE-002`): that key exists to keep a sync from
    /// overwriting the optimistically moved row in its destination, and with
    /// the row gone it would instead stop the destination sync from inserting
    /// the message at its real address for the whole TTL. The bare source-UID
    /// key is not passed here; it keeps guarding the source folder (#106).
    func releaseRecentlyCompleted(messageIds: [String]) {
        guard !messageIds.isEmpty else { return }
        recentlyCompletedStore.withLock { store in
            for id in messageIds { store.removeValue(forKey: id) }
        }
    }

    func pruneRecentlyCompleted() {
        let now = Date()
        recentlyCompletedStore.withLock { $0 = $0.filter { $0.value > now } }
    }

    func isRecentlyCompleted(_ msgId: String) -> Bool {
        guard let expiresAt = recentlyCompletedStore.withLock({ $0[msgId] }) else { return false }
        return Date() < expiresAt
    }

    /// Test seam: drop every protection entry, expired or not.
    ///
    /// `recentlyCompleted` is process-global and keyed by a BARE message id,
    /// which on IMAP is a per-folder UID — so a "1"/"2"/"3" recorded by one test
    /// protects the "1"/"2"/"3" of an unrelated test's folder for the whole
    /// 30 s TTL, and a stale sweep that must delete them silently keeps them
    /// (`IOS-TEST-006`). Production keeps the unscoped key deliberately: the
    /// map's OTHER leg is the RFC 822 Message-ID, which is folder-agnostic by
    /// construction and is what protects an optimistically-moved row at its
    /// destination, and every consumer uses the map only to SKIP a delete, an
    /// overwrite or an insert — so an over-broad match delays one message by at
    /// most the TTL and never removes protection (a same-UID message landing in
    /// the destination of a no-`COPYUID` move waits out that TTL, IOS-MOVE-002). Scoping the key would narrow it, which is the
    /// dangerous direction. The leak is therefore closed in the test harness:
    /// `ProcessGlobalTestState.withLock` calls this on entry to every scoped
    /// test, which is the only boundary that composes across suites
    /// (`.serialized` does not).
    ///
    /// Mirrors the `…ForTesting()` convention
    /// (`clearUidValidityReactionInFlightForTesting`).
    func clearRecentlyCompletedForTesting() {
        recentlyCompletedStore.withLock { $0.removeAll() }
    }

    /// When each completed action completed, by account and message key
    /// (`actionCompletionKey`), on the catch-up's wall clock (`CatchUpWallClock`).
    /// The catch-up apply (`SyncEngine.applyCatchUpTransaction`) skips a read or
    /// flag update, and its direct load's insert (`insertBackfillBatch`) skips a
    /// load, for a message whose action completed at or after the moment the
    /// catch-up read began (`SyncEngine.catchUpReadPredatesAction`): that read is
    /// older than the user's change, and the shared `recentlyCompleted`
    /// protection (30 s) can run out before a slow read is applied. Entries older
    /// than `SyncConfig.catchUpCompletionLogRetentionSeconds` are dropped; a read
    /// older than that applies no read or flag update and inserts no load at all.
    /// Ids and times only, in
    /// memory only (a relaunch also ends every read in flight); never message
    /// content (ADR-004).
    nonisolated private let actionCompletedAtStore = Mutex<[String: Date]>([:])

    /// The log's key: the message key (provider message id, RFC Message-ID or
    /// numeric id, the keys `recentlyCompleted` uses) within its account.
    nonisolated static func actionCompletionKey(accountId: String, messageKey: String) -> String {
        "\(accountId)\u{1F}\(messageKey)"
    }

    /// Records that an action on `messageKeys` of `accountId` completed now, and
    /// drops entries past the retention.
    nonisolated func recordActionCompleted(accountId: String, messageKeys: [String]) {
        let now = CatchUpWallClock.now()
        let oldest = now.addingTimeInterval(-SyncConfig.catchUpCompletionLogRetentionSeconds)
        actionCompletedAtStore.withLock { log in
            log = log.filter { $0.value >= oldest }
            for key in messageKeys {
                log[Self.actionCompletionKey(accountId: accountId, messageKey: key)] = now
            }
        }
    }

    /// When the last action on `messageKey` of `accountId` completed, if the log
    /// still holds it.
    nonisolated func actionCompletedAt(accountId: String, messageKey: String) -> Date? {
        actionCompletedAtStore.withLock { $0[Self.actionCompletionKey(accountId: accountId, messageKey: messageKey)] }
    }

    /// Test seam: drop every entry of the completion log.
    nonisolated func clearActionCompletionsForTesting() {
        actionCompletedAtStore.withLock { $0.removeAll() }
    }

    // MARK: - Optimistic Overlay

    /// Pending mutations registered by user actions before their DB writes commit.
    /// Readable synchronously from MainActor (Mutex, no await needed).
    /// `reloadMessages()` snapshots this BEFORE its DB read and applies on top.
    struct PendingMutation: Sendable {
        var isRead: Bool?
        var folderId: String?
        var folderPath: String?
        var isInInbox: Bool?
        var isFlagged: Bool?
        var actionTag: ActionTag??  // nil = no change, .some(nil) = clear tag
    }

    let optimisticOverlay = Mutex<[String: PendingMutation]>([:])

    /// Raised on every overlay change (register and remove), under the overlay's
    /// lock, so a display reader that took it before its database read can tell
    /// an overlay entry appeared or retired (its write landed) while it read,
    /// and read again instead of publishing a snapshot older than the screen (#992).
    private let overlayGenerationCounter = Mutex<Int>(0)
    nonisolated var overlayGeneration: Int { overlayGenerationCounter.withLock { $0 } }

    /// Register an optimistic mutation. Callable synchronously from any isolation domain.
    nonisolated func registerMutation(id: String, mutation: PendingMutation) {
        let locationTrace = optimisticOverlay.withLock { overlay -> String? in
            let before = overlay[id]
            var existing = overlay[id] ?? PendingMutation()
            if let v = mutation.isRead { existing.isRead = v }
            if let v = mutation.folderId { existing.folderId = v }
            if let v = mutation.folderPath { existing.folderPath = v }
            if let v = mutation.isInInbox { existing.isInInbox = v }
            if let v = mutation.isFlagged { existing.isFlagged = v }
            if let v = mutation.actionTag { existing.actionTag = v }
            overlay[id] = existing
            overlayGenerationCounter.withLock { $0 += 1 }

            guard mutation.folderId != nil || mutation.folderPath != nil
                    || mutation.isInInbox != nil
            else { return nil }
            return "before={\(Self.locationDescription(before))} "
                + "incoming={\(Self.locationDescription(mutation))} "
                + "after={\(Self.locationDescription(existing))}"
        }
        if let locationTrace {
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] overlay.register id=\(id) \(locationTrace) "
                    + "retainCount=\(overlayRetainCount(id: id))")
        }
    }

    /// Remove overlay entries after their DB writes commit.
    nonisolated func removeOverlayEntries(ids: [String]) {
        optimisticOverlay.withLock { overlay in
            for id in ids { overlay.removeValue(forKey: id) }
            overlayGenerationCounter.withLock { $0 += 1 }
        }
    }

    /// Snapshot the overlay for use in reloadMessages (snapshot BEFORE DB read).
    nonisolated func snapshotOverlay() -> [String: PendingMutation] {
        optimisticOverlay.withLock { $0 }
    }

    /// Find optimistic state under the durable row's current key, or under a
    /// provider-proven predecessor key while the in-memory mirrors are still
    /// catching up to a committed MOVE re-key. Exact current-key state wins.
    nonisolated func snapshotOverlayMutation(
        forCurrentHeaderId id: String
    ) -> (id: String, mutation: PendingMutation)? {
        snapshotOverlayMutation(forCurrentHeaderId: id, in: snapshotOverlay())
    }

    /// The same lookup in an overlay snapshot the caller took earlier.
    nonisolated func snapshotOverlayMutation(
        forCurrentHeaderId id: String, in snapshot: [String: PendingMutation]
    ) -> (id: String, mutation: PendingMutation)? {
        if let mutation = snapshot[id] { return (id, mutation) }
        for predecessorId in MessageHeaderRekey.predecessorHeaderIds(leadingTo: id) {
            if let mutation = snapshot[predecessorId] {
                return (predecessorId, mutation)
            }
        }
        return nil
    }

    /// Undo snapshots must capture the VISUALIZED state (act-on-visualized-state
    /// rule): a queued intent cycle's isRead/isFlagged/actionTag exist only in the
    /// overlay until the FIFO drains, and a DB-fresh row predates them — an undo
    /// restoring that row would silently revert the user's most recent gesture.
    /// Folder fields are deliberately NOT taken from the overlay (a pending move's
    /// dest must not leak into a snapshot that records the pre-move location).
    ///
    /// MUST be called BEFORE the call site's own `retainOverlayEntry`/
    /// `registerMutation` — those calls write THIS action's own overlay mutation
    /// (e.g. the F6 tag-clear on inbox exit), and `registerMutation` merges into
    /// the SAME coalesced entry this reads. Calling it after would capture this
    /// action's own not-yet-committed mutation as if it were pre-existing state.
    nonisolated func overlayAdjustedSnapshot(_ header: MessageHeader) -> MessageHeader {
        overlayAdjustedSnapshot(header, in: snapshotOverlay())
    }

    /// The same adjustment from an overlay snapshot the caller took earlier.
    /// A caller that reads the stored row itself takes the snapshot BEFORE that
    /// read: a pending tag whose write commits and whose overlay entry retires
    /// between the two is then in one of them, never in neither
    /// (`MessageDetailViewModel.recordChatMove`).
    nonisolated func overlayAdjustedSnapshot(
        _ header: MessageHeader, in snapshot: [String: PendingMutation]
    ) -> MessageHeader {
        guard let m = snapshotOverlayMutation(
            forCurrentHeaderId: header.id, in: snapshot)?.mutation
        else { return header }
        var h = header
        if let isRead = m.isRead { h.isRead = isRead }
        if let isFlagged = m.isFlagged { h.isFlagged = isFlagged }
        // 🚨 `tagSortOrder` IS MIRRORED, NOT DERIVED LATER (R13-U13). The two
        // fields are ONE fact stored twice, and `UndoMember.init(header:)` reads
        // BOTH off this snapshot and restores BOTH durably. Setting the tag
        // without its sort order wrote e.g. `(actionTag: .reply,
        // tagSortOrder: 99)` to the row on undo: the chip says reply, triage
        // files it at the bottom. This is the exact corruption migration `v58`
        // was written to heal once, and a one-time heal does not re-run.
        //
        // Expression is `MessageHeader.setActionTag`'s, verbatim — that is the
        // pairing's source of truth. It is inlined rather than called because
        // `setActionTag` also stamps `actionTagSetAt`, which the overlay does
        // not carry and `UndoMember` does not record; stamping it here would
        // invent a fact rather than mirror one.
        //
        // ⚠️ THIS FUNCTION IS NOT THE ONLY FEEDER OF `UndoMember`, and reading
        // it as one is what left the sibling half open for a day. It covers the
        // six `InboxViewModel` pushes (via `overlayAdjustedForUndo`) and
        // `SettingsView`'s, and the tag pair of `MessageDetailViewModel`'s
        // whole-chat actions (`recordChatMove`, on the stored or staged row,
        // with an overlay snapshot taken before that read). That view
        // model's single-email pushes — `archiveMessage` / `deleteMessage` /
        // `moveMessage` — do NOT take the tag pair from it (archive and delete
        // take the read state only): they hand the `MessageHeader`s held in
        // `message` / `threadMessages` straight to `UndoableAction(messages:)`,
        // so the pairing there is enforced at ITS four writers instead
        // (`applyOverlay` ×2, `updateThreadMessageFolder`, `applyManualTag`). Fixing one place
        // does not close the class; the class is "every `actionTag` write on a
        // value that can reach `UndoMember.init(header:)`".
        if let actionTag = m.actionTag {
            h.actionTag = actionTag
            h.tagSortOrder = actionTag?.sortOrder ?? 99
        }
        return h
    }

    /// Refcounts in-flight gesture ops per message id, so overlay removal can
    /// be tied to the LAST op still touching an id rather than to ANY single
    /// op's completion. `optimisticOverlay` is COALESCED — one `PendingMutation`
    /// per id holding the latest registered intent — so when N ops for the
    /// same id are queued FIFO (e.g. alternating `toggleRead` calls queued
    /// faster than the write lane drains), the FIRST op to complete calling
    /// `removeOverlayEntries` strips the overlay while ops #2..N are still in
    /// flight, exposing intermediate DB truth to `reloadMessages` until the
    /// LAST op lands (log-confirmed 2026-07-10, logmain.log line 1743: a
    /// 10-op drain of alternating markUnread/markRead produced visible
    /// flip-backs mid-drain). Same bug class as
    /// `MessageDetailViewModel.localMovePins` (ADR-IOS-049 amendment, round
    /// 8): "overlay-presence is the wrong proxy for in-flight-ness — a
    /// sibling op's drain ends the window early." That precedent also
    /// motivates the refcount (round 10) over a Set: overlapping ops on the
    /// same id (e.g. toggleRead + toggleFlag queued together) must each
    /// retain/release independently.
    ///
    /// Gesture paths (`InboxViewModel.toggleRead`/`markRead`/`toggleFlag`,
    /// `registerGestureIntent` below) call `retainOverlayEntry` at gesture
    /// time (same call site as `registerMutation`) and `releaseOverlayEntry`
    /// at the end of their queued closure, on every exit path, in place of a
    /// direct `removeOverlayEntries` call. The audit promised above ("pending
    /// their own audit") is DONE: every remaining production call site — the
    /// move family (archive/delete/move, single + thread, both
    /// `InboxViewModel` and `MessageDetailViewModel`), `UndoService.undo()`,
    /// and the inbox/detail `applyManualTag` gesture paths (now routed
    /// through `registerGestureIntent`'s single-retain-per-cycle protocol) —
    /// is converted to retain/release. `removeOverlayEntries` itself is now
    /// called from exactly one production call site: `releaseOverlayEntry`'s
    /// zero-refcount branch below. (Moves also keep an independent
    /// refcounted pin lifecycle via `MessageDetailViewModel.localMovePins`
    /// for the detail view's bubble-snapback window — a separate concern
    /// from this overlay refcount.)
    private let overlayOpRefCount = Mutex<[String: Int]>([:])

    private nonisolated static func locationDescription(
        _ mutation: PendingMutation?
    ) -> String {
        guard let mutation else { return "absent" }
        let folderId = mutation.folderId ?? "<nil>"
        let folderPath = mutation.folderPath ?? "<nil>"
        let isInInbox = mutation.isInInbox.map { String($0) } ?? "<nil>"
        return "folderId=\(folderId) folderPath=\(folderPath) "
            + "isInInbox=\(isInInbox)"
    }

    /// DEBUG diagnostics for the folder-location overlay and its independent
    /// retain lifecycle. This is deliberately a synchronous snapshot so tap,
    /// guard, Undo, and queued-action logs can compare the same two stores.
    nonisolated func roleActionOverlayDiagnostic(id: String) -> String {
        let mutation = optimisticOverlay.withLock { $0[id] }
        return "overlay={\(Self.locationDescription(mutation))} "
            + "retainCount=\(overlayRetainCount(id: id))"
    }

    private nonisolated func overlayRetainCount(id: String) -> Int {
        overlayOpRefCount.withLock { $0[id] ?? 0 }
    }

    /// Mark one more in-flight gesture op for `id`. Call synchronously at
    /// gesture time, alongside `registerMutation`.
    nonisolated func retainOverlayEntry(id: String) {
        let transition = overlayOpRefCount.withLock { counts -> (Int, Int) in
            let before = counts[id] ?? 0
            counts[id, default: 0] += 1
            return (before, counts[id] ?? 0)
        }
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] overlay.retain id=\(id) "
                + "count=\(transition.0)->\(transition.1) "
                + roleActionOverlayDiagnostic(id: id))
    }

    /// Release one in-flight gesture op for `id`. When the refcount reaches
    /// zero — or `id` was never retained (defensive; the count never goes
    /// negative) — removes `id` from the refcount map AND from the overlay
    /// itself. Call exactly once per `retainOverlayEntry` call, on every exit
    /// path of the owning queued closure.
    nonisolated func releaseOverlayEntry(id: String) {
        let transition = overlayOpRefCount.withLock { counts -> (Int, Int, Bool) in
            guard let count = counts[id] else {
                // Defensive: unmatched release (no retain on record). Treat as
                // the terminal release so the overlay never strands, but this
                // indicates a retain/release imbalance at a call site.
                BackgroundSyncLogger.logInbox("[AccountManager] releaseOverlayEntry — unmatched release for \(id), no retain on record")
                return (0, 0, true)
            }
            if count <= 1 {
                counts.removeValue(forKey: id)
                return (count, 0, true)
            }
            counts[id] = count - 1
            return (count, count - 1, false)
        }
        let beforeRemoval = roleActionOverlayDiagnostic(id: id)
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] overlay.release id=\(id) "
                + "count=\(transition.0)->\(transition.1) "
                + "remove=\(transition.2) \(beforeRemoval)")
        guard transition.2 else { return }
        removeOverlayEntries(ids: [id])
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] overlay.removed id=\(id) "
                + roleActionOverlayDiagnostic(id: id))
    }

    /// Test seam: snapshot the retain/release refcount map (hygiene checks —
    /// asserting it drains back to empty). Mirrors `NSEDataBridge`'s
    /// `…ForTesting()` convention.
    nonisolated func overlayOpRefCountForTesting() -> [String: Int] {
        overlayOpRefCount.withLock { $0 }
    }

    // MARK: - Latest-Intent Coalescing (ADR-IOS-057)

    /// One in-flight coalesced gesture cycle per message id. Folds repeated
    /// gesture intents registered for the same id (rapid `toggleRead`/
    /// `toggleFlag`/`applyManualTag` taps queued faster than the FIFO write
    /// queue drains) into a SINGLE queued write that executes the NET,
    /// per-field intent — see `registerGestureIntent`/`executeIntentCycle`.
    /// `isReadBaseline`/`isFlaggedBaseline`/`actionTagBaseline` capture the
    /// visualized state the FIRST touch of that field saw this cycle. The
    /// executor's skip decision compares each net target against the
    /// RESOLVED HEADER's current truth, not these baselines (round-3 audit —
    /// see `executeIntentCycle`): for an undisturbed cycle the two are
    /// identical, so a perfect cancel-out still performs zero writes, zero
    /// `PendingOperation`s, zero unread/badge churn. The stored baselines
    /// remain the gesture-time record: `actionTagBaseline` feeds
    /// `applyManualTag`'s previousTag/auto-teach signal, and all three are
    /// groundwork for phase-2 move coalescing
    /// (the overlay call-site audit).
    struct IntentCycle: Sendable {
        var isReadTarget: Bool?      // latest registered target
        var isReadBaseline: Bool?    // visualized state when the field FIRST joined this cycle
        var isFlaggedTarget: Bool?
        var isFlaggedBaseline: Bool?
        var actionTagTarget: ActionTag??    // .some(x) = touched; latest target (x may be nil = clear)
        var actionTagBaseline: ActionTag??  // .some(x) = touched; baseline at first touch
        /// Bumped on EVERY `registerGestureIntent` touch (create or join).
        /// Lets the executor detect intents that joined during a nil header
        /// resolve and grant them the fresh resolve attempt they would have
        /// gotten as their own cycle pre-coalescing — see `executeIntentCycle`'s
        /// retry loop (round-2 audit).
        var generation: Int = 0
        /// The OLDEST `FolderResetGeneration` stamp among the intents that
        /// joined this cycle; the executor's writes run under it, so an intent
        /// taken before a folder's id reset cannot ride a newer cycle past the
        /// refusal. Distinct from `generation`, which only counts joins.
        var resetStamp: UInt64 = .max
    }
    private let pendingIntentCycles = Mutex<[String: IntentCycle]>([:])

    /// A single-field gesture intent registered against an id's open
    /// `IntentCycle`. See `registerGestureIntent`.
    enum GestureIntent: Sendable {
        case isRead(target: Bool, baseline: Bool)
        case isFlagged(target: Bool, baseline: Bool)
        case actionTag(target: ActionTag?, baseline: ActionTag?)
    }

    /// Register a gesture intent for `id` (ADR-IOS-057). Updates the display
    /// overlay (`registerMutation`) synchronously — on-screen state always
    /// reflects the latest intent immediately, unchanged display semantics —
    /// then folds the intent into `id`'s open `IntentCycle` (creating one if
    /// none is in flight). Only when a NEW cycle is created does this take
    /// ONE overlay retain and enqueue ONE executor closure on the FIFO write
    /// queue; later gestures on the same id while a cycle is still queued
    /// only update the register + overlay — no new closure, no new write, no
    /// new `PendingOperation`. Callable synchronously from the MainActor
    /// gesture paths that used to call `retainOverlayEntry` + `registerMutation`
    /// + `enqueueWrite` directly.
    nonisolated func registerGestureIntent(id: String, _ intent: GestureIntent) {
        var mutation = PendingMutation()
        let stamp = FolderResetGeneration.stampForNewWork()
        let isNewCycle = pendingIntentCycles.withLock { cycles -> Bool in
            let isNew = cycles[id] == nil
            var cycle = cycles[id] ?? IntentCycle()
            cycle.resetStamp = min(cycle.resetStamp, stamp)
            switch intent {
            case .isRead(let target, let baseline):
                if cycle.isReadBaseline == nil { cycle.isReadBaseline = baseline }
                cycle.isReadTarget = target
                mutation.isRead = target
                if target { UserUnread.forget(id) } else { UserUnread.note(id) }
            case .isFlagged(let target, let baseline):
                if cycle.isFlaggedBaseline == nil { cycle.isFlaggedBaseline = baseline }
                cycle.isFlaggedTarget = target
                mutation.isFlagged = target
            case .actionTag(let target, let baseline):
                if cycle.actionTagBaseline == nil { cycle.actionTagBaseline = .some(baseline) }
                cycle.actionTagTarget = .some(target)
                mutation.actionTag = .some(target)
            }
            cycle.generation += 1
            cycles[id] = cycle
            return isNew
        }
        // Retain BEFORE registering (new cycle only — an existing cycle
        // already holds its retain): the overlay entry must not be removable
        // by a sibling op's final release in the instant between
        // `registerMutation` landing the intent and this cycle's retain
        // taking effect. Same invariant the pre-register gesture paths
        // documented at their retain call sites.
        if isNewCycle { retainOverlayEntry(id: id) }
        registerMutation(id: id, mutation: mutation)
        guard isNewCycle else { return }
        enqueueWriteFromSynchronousContext { await self.executeIntentCycle(id: id) }
    }

    /// Executes the NET per-field intent accumulated in `id`'s coalesced
    /// gesture cycle and releases the cycle's single overlay retain.
    ///
    /// Resolves the header BEFORE consuming the cycle (ADR-IOS-057 round-1
    /// audit): `resolveHeaderForAction` is a `dbPool.read` that can take
    /// seconds under writer starvation. A gesture landing during that read
    /// still finds the cycle open and JOINS it (folded into this executor's
    /// net write) instead of finding no cycle and opening a second one — the
    /// split-cycle window that would otherwise let a possible cancel-out slip
    /// through as two writes. The cycle is consumed (`removeValue`) only
    /// after the read, on EVERY exit path — a gesture registered after that
    /// point starts a fresh cycle with its own retain + closure, executing
    /// strictly later, behind this one. The residual split window is now
    /// only the write section below: a tap landing there genuinely postdates
    /// this in-flight write and its own write is semantically necessary (see
    /// ADR-IOS-057 Consequences — accepted residual).
    ///
    /// Nil-resolve retry (round-2 audit): when the header resolves to nil,
    /// intents that JOINED the cycle during the resolve must not be consumed
    /// and dropped on the strength of a read that predates them — as their
    /// own cycle (pre-coalescing) they would have gotten a fresh
    /// `resolveHeaderForAction` call of their own, and the row can become
    /// resolvable in the interim (e.g. an NSE merge lands). The loop grants
    /// exactly that: re-resolve while the cycle's `generation` moved during
    /// the failed resolve. Each retry requires a NEW gesture to have landed
    /// mid-resolve, so the loop is bounded by the user's actual tap stream —
    /// identical to the pre-coalescing cost of one resolve per gesture.
    func executeIntentCycle(id: String) async {
        var header: MessageHeader?
        var cycle: IntentCycle?
        while true {
            let generationBeforeResolve = pendingIntentCycles.withLock { $0[id]?.generation }
            header = await resolveHeaderForAction(id: id)
            if header != nil {
                // Successful resolve: consume unconditionally. Intents that
                // joined at any point up to this consume are folded into this
                // executor's net write (their baselines are first-touch, so
                // the math stays exact).
                cycle = pendingIntentCycles.withLock { $0.removeValue(forKey: id) }
                break
            }
            // Nil resolve: the generation-stability check and the consume
            // MUST be one atomic lock section (round-3 audit) — with two
            // separate acquisitions, a gesture joining in the instant
            // between "generation unchanged" and `removeValue` would be
            // consumed by a verdict that predates it and silently dropped.
            let (done, consumed) = pendingIntentCycles.withLock { cycles -> (Bool, IntentCycle?) in
                guard let current = cycles[id] else { return (true, nil) }
                guard current.generation == generationBeforeResolve else { return (false, nil) }
                return (true, cycles.removeValue(forKey: id))
            }
            if done {
                cycle = consumed
                break
            }
            BackgroundSyncLogger.logInbox("[AccountManager] executeIntentCycle — nil resolve for \(id) but the cycle changed mid-resolve, retrying resolution")
        }
        guard let cycle else {
            // Defensive: executor ran with no cycle on record (should not
            // happen — registerGestureIntent always creates a cycle before
            // enqueueing). Release so the overlay never strands.
            BackgroundSyncLogger.logInbox("[AccountManager] executeIntentCycle — no cycle on record for \(id)")
            releaseOverlayEntry(id: id)
            return
        }
        guard let header else {
            // Row vanished between gesture and drain (e.g. deleted by an
            // earlier queued op) — no-op, but release THIS cycle's retain so
            // the overlay doesn't strand (mirrors toggleRead's vanished-row
            // branch).
            BackgroundSyncLogger.logInbox("[AccountManager] executeIntentCycle — header resolution failed for \(id), releasing overlay retain")
            releaseOverlayEntry(id: id)
            return
        }
        // Skip condition (round-3 audit): each field compares its net target
        // against the RESOLVED HEADER's current truth, not the cycle's
        // gesture-time baseline. For an undisturbed cycle the two are
        // identical (a pure cancel-out stays a zero-write no-op). They
        // diverge when an out-of-band writer touched the row mid-cycle —
        // `markAllAsRead` (a LOCAL user action that bypasses the register,
        // FIFO-ordered before this executor) or a remote sync flip. In both
        // cases the cycle's net intent is the user's LATEST visualized
        // state, so it must be asserted ("the user's next action always
        // takes priority over stale server state" — core philosophy §4), and
        // skipping instead would flip the row back the moment the overlay
        // releases — the exact symptom class this register exists to kill.
        // Bonus: a write the DB already reflects is skipped as redundant
        // (no PendingOperation, no remote round-trip).
        // The write section runs under the cycle's oldest stamp, not the stamp
        // of the queue item (the first joiner's), so every joined intent is
        // checked against the folder's id resets.
        let wroteAnything = await FolderResetGeneration.$gestureStamp.withValue(cycle.resetStamp) { () async -> Bool in
            var wroteAnything = false
            if let target = cycle.isReadTarget, target != header.isRead {
                if target { await markRead([header]) } else { await markUnread([header]) }
                wroteAnything = true
            }
            if let target = cycle.isFlaggedTarget, target != header.isFlagged {
                await markFlagged([header], flagged: target)
                wroteAnything = true
            }
            if case let .some(target) = cycle.actionTagTarget {
                if !header.isInInbox {
                    // Tags are inbox-scoped (ADR-IOS-036) and F6 clears actionTag
                    // the moment a row leaves the inbox — both tag-gesture UI
                    // entry points are gated on isInInbox, so a legitimate tag
                    // intent whose RESOLVED header has already left the inbox
                    // means a move (e.g. archive/delete) ran after this gesture:
                    // closure-reorder race, since both enqueue via unstructured
                    // Tasks with no FIFO ordering guarantee between them. The
                    // move is the LATER user action, and its tag-clear wins —
                    // this matches serial-replay ordering. Skip reinstating a
                    // stale tag on a row that already left the inbox.
                    BackgroundSyncLogger.logInbox("[AccountManager] executeIntentCycle — skipping tag write for \(id), header left inbox (isInInbox=false)")
                } else if target != header.actionTag {
                    // previousTag semantics: `applyManualTag` reads
                    // `message.actionTag` as the "before" value for the LLM
                    // auto-teach signal (originalAction). Feed it the
                    // gesture-time visualized baseline, not drain-time DB
                    // truth — a concurrent AI auto-tag landing in the
                    // gesture→drain gap must not masquerade as the tag the user
                    // overrode.
                    var tagHeader = header
                    tagHeader.actionTag = cycle.actionTagBaseline ?? nil  // outer .some guaranteed when touched
                    await applyManualTag(tagHeader, tag: target)
                    wroteAnything = true
                }
            }
            return wroteAnything
        }
        // Cancel-out (every touched field's target already matches the row):
        // nothing ran above — no local write, no unreadCount churn, no badge
        // recount, no PendingOperation, no remote flip.
        if !wroteAnything {
            BackgroundSyncLogger.logInbox("[AccountManager] executeIntentCycle — cancel-out no-op for \(id)")
        }
        releaseOverlayEntry(id: id)
        // A write above can be refused and leave the row as it was: admission
        // withholds a row with no server address (a `sent-…`/`draft-…`
        // placeholder on a provider that talks to a server). An open message
        // view set its own copy when the gesture was made and re-reads the row
        // only on this per-message notification, so post it; the re-read keeps
        // any newer gesture's overlay on top (`MessageDetailViewModel.applyRefresh`).
        if wroteAnything {
            Task { @MainActor in
                NotificationCenter.default.post(name: .messageDataDidChange, object: id)
            }
        }
    }

    /// Test seam: snapshot the intent-cycle register (hygiene checks —
    /// asserting it drains back to empty once every cycle has executed).
    /// Mirrors `overlayOpRefCountForTesting()`.
    nonisolated func pendingIntentCyclesForTesting() -> [String: IntentCycle] {
        pendingIntentCycles.withLock { $0 }
    }

    /// Guard for outbox drain (used by AccountManagerOutbox).
    var isDrainingOutbox = false

    /// The Outbox messages this app run is sending right now, from the claim until the Sent copy is filed. A
    /// send can outlast the round that started it (`sendWithinRound`), so only this tells a message on the wire
    /// from one an ended app left at `sending`: a round and `reconcileOutbox` never touch these.
    var liveOutboxSends: Set<String> = []
    /// The timer for the earliest waiting Outbox message (`drainOutbox`).
    var outboxWakeUp: Task<Void, Never>?
    /// The accounts whose Outbox messages are being looked for in Sent right now (`startLooksForLostAnswers`). True once
    /// a round asked again meanwhile: a look may have begun before its message's wait was over.
    var lostAnswerLooks: [String: Bool] = [:]

    /// When a round was last asked for from outside the Outbox: a new send or a Retry, a sync, a return to the app, the
    /// network. Not a round the Outbox starts itself for a lost answer, an email that waits or a send that failed after the
    /// network had come back. See `lookForLostAnswer`.
    var outboxAskedAt = Date.distantPast

    /// The app started or came back while a round held the Outbox, so `reconcileOutbox` had to skip: it runs when
    /// that round ends. A send that a freeze ended can't write its result (the database refuses writes by then),
    /// and only `reconcileOutbox` makes its message sendable again. Also when a sign-in queued emails during a round
    /// (`sendWhatWaitedForSignIn`): the round after it sends them.
    var outboxReconcileIsDue = false

    /// A round was asked for while another one, or `reconcileOutbox`, held the Outbox. Cleared before each look for the
    /// next message, since that look serves the asks before it; what is asked later gets a round of its own when the
    /// Outbox is let go (#2438). A look takes a message its round has already tried only when its new wait is
    /// over or the network came back since (`OutboxTry`). Any other tried message waits for the next round, and Retry gets
    /// it one (`sendInARoundOfTheirOwn`).
    var outboxRoundIsDue = false

    /// How long a round waits for one send before it goes on (`SyncConfig.outboxSendWaitSeconds`).
    private(set) var outboxSendWaitSeconds = SyncConfig.outboxSendWaitSeconds
    /// How long a round of the action queue waits for one action (`SyncConfig.pendingOperationTimeoutSeconds`).
    private(set) var queueOperationWaitSeconds = SyncConfig.pendingOperationTimeoutSeconds

    #if DEBUG
    func setOutboxSendWaitForTesting(_ seconds: TimeInterval) { outboxSendWaitSeconds = seconds }
    func setQueueOperationWaitForTesting(_ seconds: TimeInterval) { queueOperationWaitSeconds = seconds }
    var outboxIsIdleForTesting: Bool { !isDrainingOutbox && lostAnswerLooks.isEmpty && liveOutboxSends.isEmpty }
    #endif

    /// Guard for calendar operation queue drain (used by AccountManagerCalendarQueue).
    var isDrainingCalendar = false
    /// A drain was asked for while one was running (`drainCalendarQueue`).
    var needsCalendarRedrain = false

    // MARK: - Backfill Progress

    /// Per-account backfill progress, keyed by accountId. Empty when no backfill is active.
    /// UI reads this; writes are throttled to avoid excessive SwiftUI re-renders.
    var backfillProgressByAccount: [String: BackfillProgress] = [:] {
        didSet {
            let copy = backfillProgressByAccount
            Task { @MainActor in AccountManagerState.shared.backfillProgressByAccount = copy }
        }
    }

    /// Non-observable backing store — written on every backfill iteration without triggering SwiftUI.
    var _backfillBacking: [String: BackfillProgress] = [:]
    /// Timestamp of last publish to the observable dict.
    private var _lastProgressPublish = Date.distantPast
    /// Minimum interval between observable mutations (seconds).
    private let _progressThrottleInterval: TimeInterval = 1.0

    /// User-requested fast sync mode. Overrides BackfillProfile to .aggressive,
    /// bypasses battery gate, idle-wait, and cellular gate. Not persisted — resets on app restart.
    var fastSyncModeActive = false {
        didSet {
            let val = fastSyncModeActive
            Task { @MainActor in AccountManagerState.shared.fastSyncModeActive = val }
        }
    }

    /// True when ActiveBodyQueue has pending items. Drives sidebar indexing indicator.
    /// Only toggles on empty↔non-empty transitions — no render pings for count changes.
    var isBodyFetchActive = false {
        didSet {
            let val = isBodyFetchActive
            Task { @MainActor in AccountManagerState.shared.isBodyFetchActive = val }
        }
    }

    /// Called by SyncEngine workers to report current backfill state.
    /// Writes to a non-observable backing store on every call; only publishes to the
    /// observable dict every 2 seconds to avoid janking gesture animations.
    func updateBackfillProgress(accountId: String, email: String, headersDone: Bool,
                                isPaused: Bool, totalEmails: Int = 0, ftsIndexed: Int = 0,
                                uidTotal: Int = 0, uidWalked: Int = 0,
                                pendingBodyCount: Int = 0, olderMailRepeatOwed: Bool = false) {
        if var existing = _backfillBacking[accountId] {
            existing.headersDone = headersDone
            existing.isPaused = isPaused
            existing.totalEmails = totalEmails
            existing.ftsIndexed = ftsIndexed
            existing.uidTotal = uidTotal
            existing.uidWalked = uidWalked
            existing.pendingBodyCount = pendingBodyCount
            existing.olderMailRepeatOwed = olderMailRepeatOwed
            existing.updateRate()
            _backfillBacking[accountId] = existing
        } else {
            var progress = BackfillProgress(
                accountId: accountId, email: email,
                startedAt: Date(), isPaused: isPaused, headersDone: headersDone,
                totalEmails: totalEmails, ftsIndexed: ftsIndexed
            )
            progress.uidTotal = uidTotal
            progress.uidWalked = uidWalked
            progress.pendingBodyCount = pendingBodyCount
            progress.olderMailRepeatOwed = olderMailRepeatOwed
            progress.lastIndexedCount = ftsIndexed
            progress.lastRateUpdate = Date()
            _backfillBacking[accountId] = progress
        }
        // Bypass throttle on completion so UI updates immediately
        let isComplete = _backfillBacking[accountId]?.isFullyComplete == true
        let now = Date()
        guard isComplete || now.timeIntervalSince(_lastProgressPublish) >= _progressThrottleInterval else { return }
        _lastProgressPublish = now
        backfillProgressByAccount = _backfillBacking
    }

    /// Called when backfill fully completes for an account (folders + FTS + snippets all done).
    func clearBackfillProgress(accountId: String) {
        _backfillBacking.removeValue(forKey: accountId)
        backfillProgressByAccount = _backfillBacking // publish immediately on completion
    }

    // MARK: - State Mutation Helpers (for cross-actor callers)

    func markAuthFailed(_ accountId: String) {
        authFailedAccounts.insert(accountId)
    }

    /// Raise "sign in again" for a token refresh of sign-in `generation` that the
    /// token endpoint refused, unless the account was removed or another sign-in was
    /// installed after that refresh began. The check and the insert run in one turn
    /// of this actor, which is also where a new sign-in is installed
    /// and the warning cleared (`installOAuthCredentials`), so a sign-in installed in
    /// between is always seen.
    func markAuthFailed(_ accountId: String, refusedSignIn generation: String, store: ProviderCredentialStore) {
        guard !isRuntimeRemoved(accountId),
              store.activation(accountId: accountId)?.generation == generation else { return }
        authFailedAccounts.insert(accountId)
    }

    /// Raise "sign in again" for an account the Keychain holds no sign-in for, as after moving to another iPhone. The
    /// caller has just read that in this actor's turn, which is also where a new sign-in is installed.
    private func noteSignInMissing(_ accountId: String) {
        guard !isRuntimeRemoved(accountId), !ScreenshotMode.isActive,
              !firstSignInsBeingSaved.withLock({ $0.contains(accountId) }) else { return }
        _ = missingSignIns.withLock { $0.insert(accountId) }
        authFailedAccounts.insert(accountId)
    }

    private func noteSignInMissing(_ accountId: String, store: ProviderCredentialStore) {
        if store.hasNoSignIn(accountId: accountId) { noteSignInMissing(accountId) }
    }

    /// The sign-in is there after all, so nobody has to sign in again for it. Another warning of the account stays.
    private func noteSignInFound(_ accountId: String) {
        guard missingSignIns.withLock({ $0.contains(accountId) }) else { return }
        recordSignInOutcome(.accepted, accountId: accountId)
    }

    func clearAuthFailed(_ accountId: String) {
        authFailedAccounts.remove(accountId)
    }

    /// Apply what a provider learned from a login the server answered: a refusal of
    /// the credentials raises "sign in again", an accepted login clears it. An
    /// account being removed is not marked. Clearing an unmarked account publishes
    /// nothing, since every pooled connection reports its own login.
    func recordSignInOutcome(_ outcome: SignInOutcome, accountId: String) {
        switch outcome {
        case .credentialsRefused:
            guard !isRuntimeRemoved(accountId) else { return }
            authFailedAccounts.insert(accountId)
        case .accepted:
            guard authFailedAccounts.contains(accountId) else { return }
            authFailedAccounts.remove(accountId)
            // The refusal stopped the account's IDLE, or a return to the app skipped
            // it; while the app is open it starts again now. Not awaited, as in
            // `liveProviderConnected`. An account whose removal took its provider gets none.
            Task { @MainActor in await SyncScheduler.shared.accountConnected(accountId) }
        }
    }

    #if DEBUG
    /// Test seam: `IMAPProvider`'s TLS override for providers this factory and
    /// `addIMAPAccount` build, so the factory, `updatePassword` and the IMAP add
    /// can be driven against the plain-TCP `FakeIMAPServer`. `nil` (production):
    /// the transport comes from `MailTransportPolicy`.
    private nonisolated let imapUseTLSOverrideBox = Mutex<Bool?>(nil)
    nonisolated func setIMAPUseTLSOverrideForTesting(_ useTLS: Bool?) {
        imapUseTLSOverrideBox.withLock { $0 = useTLS }
    }
    nonisolated var imapUseTLSOverride: Bool? { imapUseTLSOverrideBox.withLock { $0 } }
    #else
    nonisolated var imapUseTLSOverride: Bool? { nil }
    #endif

    #if DEBUG
    /// Test seam: the URL session for CalDAV clients `makeCalDAVClient` builds, so
    /// a password update's calendar check can be driven against a `URLProtocol`
    /// fake. `nil` (production) uses the client's own session.
    private nonisolated let calDAVSessionOverrideBox = Mutex<URLSession?>(nil)
    nonisolated func setCalDAVSessionOverrideForTesting(_ session: URLSession?) {
        calDAVSessionOverrideBox.withLock { $0 = session }
    }
    #endif

    /// A CalDAV client for `username` signing in with `password`.
    nonisolated func makeCalDAVClient(username: String, password: String) -> CalDAVClient {
        #if DEBUG
        if let session = calDAVSessionOverrideBox.withLock({ $0 }) {
            return CalDAVClient(username: username, password: password, session: session)
        }
        #endif
        return CalDAVClient(username: username, password: password)
    }

    /// Make an accepted, saved password probe the account's live provider. Attaches
    /// the account's real sign-in reporter and stores the provider in ONE actor
    /// turn (no `await` between), so the live provider always reports. Returns the
    /// provider it replaced, whose IDLE the caller stops.
    func installAcceptedPasswordProbeAsLive(_ provider: IMAPProvider, accountId: String) -> IMAPProvider? {
        // The replaced provider still holds the old password; a refusal it reports
        // late must not mark the account the user just fixed. Detach it in the
        // same actor turn as the swap (no await between).
        let replaced = providers[accountId] as? IMAPProvider
        replaced?.attachSignInOutcomeReporter(nil)
        // An address edited while the password was checked is only on the replaced one.
        if let replaced { provider.setSenderAddress(replaced.senderEmail) }
        provider.attachSignInOutcomeReporter(makeSignInOutcomeReporter(accountId: accountId))
        providers[accountId] = provider
        return replaced
    }

    /// The reporter the provider factory injects for `accountId`.
    nonisolated func makeSignInOutcomeReporter(accountId: String) -> SignInOutcomeReporter {
        return { @Sendable outcome in
            await self.recordSignInOutcome(outcome, accountId: accountId)
        }
    }

    func setFastSyncMode(_ active: Bool) {
        fastSyncModeActive = active
    }



    private init() {}

    // MARK: - Provider Management

    func provider(for account: Account) -> (any EmailProvider)? {
        providers[account.id]
    }

    /// An edited address was stored: what the account's live connection sends from here on carries it.
    func senderAddressEdited(_ address: String, accountId: String) {
        providers[accountId]?.setSenderAddress(address)
    }

    /// The registered provider for `accountId`, if connected.
    func provider(accountId: String) -> (any EmailProvider)? {
        providers[accountId]
    }

    /// Every account's mail provider, by account id. An account whose password cannot be read, one just
    /// removed and one not connected yet are not in it: the body queues pass over their emails (#1174).
    var connectedMailProviders: [String: any EmailProvider] {
        workQueues.mapValues(\.provider)
    }

    /// IDLE follows the provider (#1331): every place that makes a connected mail
    /// provider the account's live one calls this (`connectAccount`, the IMAP and
    /// iCloud adds, a password update), and `connectAccount` also after a connect
    /// that failed for a reason other than a refused sign-in, as its provider stays
    /// installed. While foreground polling is on, the
    /// scheduler starts that provider's IDLE now, so a provider that goes live
    /// after the foreground start does not wait for the next return. Not
    /// awaited: installing a provider never waits for the main actor.
    ///
    /// Both body queues look once for the same reason (#1174): a queue that looked before the account had
    /// its provider passed over the account's emails, and nothing else makes it look again.
    func liveProviderConnected(_ account: Account) {
        Task { @MainActor in await SyncScheduler.shared.accountConnected(account.id) }
        Task {
            await ActiveBodyQueue.shared.accountConnected()
            await BackfillBodyQueue.shared.accountConnected()
        }
    }

    func connectAccount(_ account: Account) async throws {
        guard !isRuntimeRemoved(account.id) else {
            throw ProviderError.notConnected
        }
        if account.provider == .gmail || account.provider == .outlook {
            try ProviderCredentialStore.shared.migrateLegacy(accountId: account.id)
        }
        // Calendar-only accounts skip email provider creation
        if account.calendarOnly {
            switch account.provider {
            case .gmail:
                let calendar = await createGoogleCalendarProvider(for: account)
                let service = await oauthService
                guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                connectGoogleCalendar(calendar, for: account, service: service)
            case .outlook:
                let calendar = await createExchangeCalendarProvider(for: account)
                guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                calendarProviders[account.id] = calendar
            case .caldav:
                if let caldavProvider = try await createCalDAVProvider(for: account) {
                    guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                    calendarProviders[account.id] = caldavProvider
                }
            default:
                break
            }
            return
        }

        let provider: any EmailProvider

        switch account.provider {
        case .gmail:
            provider = await createGmailProvider(for: account)
            let calendar = await createGoogleCalendarProvider(for: account)
            let service = await oauthService
            guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
            connectGoogleCalendar(calendar, for: account, service: service)
        case .outlook:
            provider = await createExchangeProvider(for: account)
            let calendar = await createExchangeCalendarProvider(for: account)
            guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
            calendarProviders[account.id] = calendar
        case .imap:
            provider = try createIMAPProvider(for: account)
            // Check for linked CalDAV config
            if let caldavProvider = try await createCalDAVProvider(for: account) {
                guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                calendarProviders[account.id] = caldavProvider
            }
        case .icloud:
            provider = try createIMAPProvider(for: account)
            // iCloud accounts always check for linked CalDAV
            if let caldavProvider = try await createCalDAVProvider(for: account) {
                guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                calendarProviders[account.id] = caldavProvider
            }
        case .caldav:
            // Pure calendar-only — should have been handled above
            if let caldavProvider = try await createCalDAVProvider(for: account) {
                guard !isRuntimeRemoved(account.id) else { throw ProviderError.notConnected }
                calendarProviders[account.id] = caldavProvider
            }
            return
        }

        guard !isRuntimeRemoved(account.id) else {
            calendarProviders.removeValue(forKey: account.id)
            assistantCalendars.removeValue(forKey: account.id)
            throw ProviderError.notConnected
        }

        // Boot-timeline tag — provider type + short account-id prefix (NOT the
        // email address: keeps the downloadable boot log free of the full address
        // while still distinguishing parallel per-account connects).
        let acctTag = "\(account.provider):\(account.id.prefix(6))"
        BootProfiler.mark("connectAccount[\(acctTag)]: provider created (token/keychain resolved)")

        // Store provider + work queue BEFORE connecting. This ensures the queue's
        // cooldown logic applies even if the first connection fails (e.g., max_userip_connections).
        // Without this, accounts that can't connect never get a queue, so cooldown never kicks in.
        providers[account.id] = provider
        let concurrency: Int
        switch account.provider {
        case .gmail: concurrency = SyncConfig.gmailWorkQueueConcurrency
        case .outlook: concurrency = SyncConfig.exchangeWorkQueueConcurrency
        case .imap, .icloud: concurrency = SyncConfig.imapMaxConnectionCeiling
        case .caldav: concurrency = SyncConfig.imapMaxConnectionCeiling
        }
        // Create queue if not already present. Queue is removed by disconnectAccount,
        // so this only runs on first connect or after explicit disconnect.
        // Each provider instance has its own pool — queue + pool are 1:1.
        if workQueues[account.id] == nil {
            // All providers use fixed concurrency. For IMAP, the pool's checkout is the
            // real gate — if no connections available, callers wait in the pool's waiter queue.
            // The work queue provides priority scheduling on top.
            let queue = ProviderWorkQueue(provider: provider, maxConcurrency: concurrency)
            workQueues[account.id] = queue
            await syncEngine.register(accountId: account.id, provider: provider, workQueue: queue)
            if isRuntimeRemoved(account.id) {
                providers.removeValue(forKey: account.id)
                workQueues.removeValue(forKey: account.id)
                calendarProviders.removeValue(forKey: account.id)
                assistantCalendars.removeValue(forKey: account.id)
                await queue.invalidate()
                await syncEngine.remove(accountId: account.id)
                throw ProviderError.notConnected
            }
        }

        let connectT0 = CFAbsoluteTimeGetCurrent()
        BootProfiler.mark("connectAccount[\(acctTag)]: provider.connect() START (network — timeout \(Int(SyncConfig.connectTimeoutSeconds))s)")
        do {
            try await withTimeout(seconds: SyncConfig.connectTimeoutSeconds) {
                try await provider.connect()
            }
            guard !isRuntimeRemoved(account.id) else {
                try? await provider.disconnect()
                throw ProviderError.notConnected
            }
            authFailedAccounts.remove(account.id)
            BootProfiler.mark("connectAccount[\(acctTag)]: provider.connect() DONE in \(Int((CFAbsoluteTimeGetCurrent() - connectT0) * 1000))ms")
            liveProviderConnected(account)
            // Not awaited: neither this connect nor a sync waits for it.
            Task { await storeOwnAddress(of: account, connected: provider) }
        } catch {
            BootProfiler.mark("connectAccount[\(acctTag)]: provider.connect() FAILED in \(Int((CFAbsoluteTimeGetCurrent() - connectT0) * 1000))ms (auth=\(isAuthError(error)))")
            if isAuthError(error) {
                BackgroundSyncLogger.logDebug("[AccountManager] Auth failed for \(account.emailAddress): \(error)")
                authFailedAccounts.insert(account.id)
            } else {
                BackgroundSyncLogger.logDebug("[AccountManager] Connect failed for \(account.emailAddress) (non-auth): \(error)")
            }
            // The provider stays installed (stored above), so IDLE follows it here
            // too: a connect that failed for now (no network at a cold launch, a
            // timeout, a temporary refusal) gets IDLE, whose own launch retry brings
            // it up once the server answers. This is the provider's only hand-off:
            // `ensureConnected` later reconnects it without one. A refused sign-in
            // hands nothing off:
            // `authFailedAccounts` holds both the typed refusal above and an IMAP
            // password refusal, which the provider's sign-in reporter records before
            // it throws. After a refusal the server made wrongly, the next accepted
            // sign-in starts IDLE (`recordSignInOutcome`).
            if !authFailedAccounts.contains(account.id), !isRuntimeRemoved(account.id) {
                liveProviderConnected(account)
            }
            throw error
        }
    }

    /// Create a CalDAVProvider from stored CalDAVConfig for an account. Returns nil if no config exists.
    func createCalDAVProvider(for account: Account) async throws -> CalDAVProvider? {
        guard let config = try await dbPool.read({ db in
            try CalDAVConfig.filter(Column("accountId") == account.id).fetchOne(db)
        }) else {
            return nil
        }

        // 🚨 `config.needsReauth` IS DELIBERATELY NOT READ HERE (round 18, item B).
        // This used to be `if config.needsReauth { return nil }`, and that gate was
        // a durable wedge rather than a signal. The column had exactly one writer
        // (`AccountManager.retireCalendarOperation`'s
        // `UPDATE caldavConfig SET needsReauth = 1`), exactly one reader (this
        // guard), and NOTHING that ever cleared it — the only other write is
        // `CalDAVConfig.init`'s `false`, reached only when the CalDAV setup path
        // creates a NEW config row. So one auth failure removed the account from
        // `calendarProviders` permanently, and from there:
        //   * `drainCalendarQueue`'s `guard let calProvider = calendarProviders[…]
        //     else { continue }` skipped every op queued on that account on every
        //     subsequent drain, forever — no execution, no retirement, no user
        //     signal. That is the never-drop WEDGE COROLLARY, which sits in the
        //     non-recoverable set and is therefore NOT eligible for
        //     fail-closed-and-register.
        //   * `CalendarPickerModel.loadData` enumerates
        //     `CalendarProviderDispatch.resolveAll()`, which iterates
        //     `AccountManager.calendarProviders` — so the account also vanished
        //     from the calendar picker, and the ONE working re-auth signal
        //     (`CalendarPickerModel`'s live `listCalendars()` probe → its OWN,
        //     unrelated `AccountEntry.needsReauth` field → the "Calendar Access
        //     Required" section) could never render for it. The durable column
        //     defeated the live probe. Two different `needsReauth`s with the same
        //     spelling is why this read as covered.
        // Removing the gate lets the provider be created, so the live probe
        // surfaces the prompt and queued ops keep reaching the drain. It does not
        // create a hammering loop: `drainCalendarQueue`'s LOCAL
        // `var failedAccounts = Set<String>()` is tested before the provider
        // lookup, and the CalDAV auth arm inserts into it, so an account with dead
        // credentials makes at most ONE wire attempt per drain pass.
        // The COLUMN stays in the schema (migrations are immutable) — it is simply
        // no longer written and no longer read.

        guard let password = KeychainHelper.loadString(key: "caldav_password_\(config.id)") else {
            BackgroundSyncLogger.logDebug("[AccountManager] No CalDAV password in Keychain for config \(config.id)")
            return nil
        }

        let client = CalDAVClient(username: config.username, password: password)

        // Use cached discovery URLs if available, otherwise run discovery
        let calendarHomeURL: URL
        if let cachedHome = config.calendarHomeURL, let url = URL(string: cachedHome) {
            calendarHomeURL = url
        } else {
            guard let serverURL = URL(string: config.serverURL) else { return nil }
            let discovery = try await CalDAVDiscovery.discover(serverURL: serverURL, client: client)
            // Cache discovery results
            try await dbPool.write { db in
                var updated = config
                updated.principalURL = discovery.principalURL.absoluteString
                updated.calendarHomeURL = discovery.calendarHomeURL.absoluteString
                try updated.save(db)
            }
            calendarHomeURL = discovery.calendarHomeURL
        }

        guard let serverURL = URL(string: config.serverURL) else { return nil }
        return CalDAVProvider(client: client, calendarHomeURL: calendarHomeURL, serverBaseURL: serverURL)
    }

    /// Await completion of all in-flight AI processing (both body fetch and AI queues).
    func awaitAIProcessing() async {
        await ActiveBodyQueue.shared.awaitDrain()
        await ActiveAIQueue.shared.awaitDrain()
    }

    /// Cancel all in-flight AI processing. Called on sign-out / account deletion.
    func cancelAllAIProcessing() {
        // ActiveBodyQueue and ActiveAIQueue are singletons that self-manage —
        // items for deleted accounts will be skipped when provider lookup fails.
    }

    func disconnectAccount(
        _ account: Account,
        deletingCredentials caldavConfigIds: [String]? = nil
    ) async {
        // Detach every actor-owned route in one synchronous AccountManager turn
        // BEFORE the first await. Once this method suspends, a reentrant
        // foreground/sync call can no longer discover this account's provider,
        // queue, calendar provider, or refresh coordinator.
        if caldavConfigIds != nil {
            _ = removedAccountRuntimeFence.withLock { $0.insert(account.id) }
            // An agent compose card still waiting for its screen can no longer open right for
            // this account. The fence now refuses new requests and takes; this ends the waiting
            // ones (their tools report the removal). Not awaited, so nothing here suspends
            // before the routes below are detached.
            Task { @MainActor in AgentToolRouter.shared.endComposeRequestsOfRemovedAccounts() }
        }
        let coordinator = oauthCoordinators.removeValue(forKey: account.id)
        let provider = providers.removeValue(forKey: account.id)
        let queue = workQueues.removeValue(forKey: account.id)
        calendarProviders.removeValue(forKey: account.id)
        assistantCalendars.removeValue(forKey: account.id)
        // Synchronous, nonisolated admission close for committed removal: a
        // stale queue reference cannot start work while the actor-level waiter
        // drain is pending. Re-authentication keeps the old queue alive long
        // enough for its captured drain closures to fail/requeue normally.
        if caldavConfigIds != nil { queue?.markInvalidated() }

        // Account removal deletes credentials before the first actor/network
        // await. The synchronous runtime fence above also makes every captured
        // OAuth accessor refuse cached-token and refresh paths immediately.
        if let caldavConfigIds {
            // The cleanup ledger retries any durable storage failure.
            try? ProviderCredentialStore.shared.remove(accountId: account.id)
            KeychainHelper.delete(key: KeychainHelper.passwordKey(accountId: account.id))
            KeychainHelper.delete(key: KeychainHelper.accessTokenKey(accountId: account.id))
            KeychainHelper.delete(key: KeychainHelper.refreshTokenKey(accountId: account.id))
            for configId in caldavConfigIds {
                KeychainHelper.delete(key: "caldav_password_\(configId)")
            }
        }

        // Refuse queued work and discard any refresh result that was already in
        // flight. Delete OAuth keys again after invalidation closes the narrow
        // race where the network result returned just before invalidate ran.
        if let coordinator { await coordinator.invalidate() }
        if caldavConfigIds != nil {
            KeychainHelper.delete(key: KeychainHelper.accessTokenKey(accountId: account.id))
            KeychainHelper.delete(key: KeychainHelper.refreshTokenKey(accountId: account.id))
        }
        if caldavConfigIds != nil, let queue { await queue.invalidate() }

        // Tear down the provider socket before waiting for sync tasks. Their
        // cancellation is cooperative, so a read parked in SwiftMail may not
        // return until disconnect closes the underlying connection.
        // Removal retires the provider: a caller still holding it (a listing
        // waiting for the sync turn) opens no new session with its credentials.
        if let provider {
            if caldavConfigIds != nil {
                await provider.disconnectForAccountRemoval()
            } else {
                try? await provider.disconnect()
            }
        }
        await syncEngine.remove(accountId: account.id)
        // AI processing is now handled by ActiveBodyQueue + ActiveAIQueue actors
        // Clean up stale backfill progress
        clearBackfillProgress(accountId: account.id)
    }

    /// Reset backfill state for a single account so it re-crawls from scratch.
    func resetBackfill(accountId: String) async {
        await syncEngine.resetBackfill(accountId: accountId)
    }

    /// Mark all providers as dirty. Called on session start (foreground return, BGAppRefresh,
    /// push wakeup, BGProcessingTask). IMAP providers will drain and reseed their connection pool
    /// on the next checkout. HTTP providers (Gmail/Exchange) are no-ops (ephemeral sessions).
    /// `reason` is for the log.
    func markAllProvidersDirty(reason: String) async {
        let snapshot = providers
        for (_, provider) in snapshot {
            await provider.markDirty()
        }
        // DeviceSync WebSocket — same lifecycle as providers.
        // Force reconnect clears stale TCP, creates fresh session.
        await MainActor.run { DeviceSyncService.shared.markDirty(reason: reason) }
        BackgroundSyncLogger.log("[AccountManager] marked \(snapshot.count) providers + DeviceSync dirty (\(reason))")
    }

    // MARK: - Token Access

    /// Return a fresh OAuth access token for the given account, refreshing if needed.
    /// Uses the shared OAuthRefreshCoordinator to deduplicate concurrent refreshes.
    /// Callers outside provider factory (e.g. PushNotificationService) should use this
    /// instead of reading raw Keychain tokens that may be expired.
    func freshAccessToken(for account: Account) async throws -> String {
        guard !isRuntimeRemoved(account.id) else {
            throw ProviderError.authenticationFailed
        }
        let coordinator = oauthCoordinator(for: account.id)
        let oauthService = await self.oauthService

        let refresher: @Sendable (_ refreshToken: String) async throws -> OAuthTokens
        switch account.provider {
        case .gmail:
            refresher = { refreshToken in
                try await oauthService.refreshGoogleToken(refreshToken: refreshToken)
            }
        case .outlook:
            refresher = { refreshToken in
                try await oauthService.refreshMicrosoftToken(refreshToken: refreshToken)
            }
        default:
            throw ProviderError.authenticationFailed
        }

        return try await coordinator.refresh(accountId: account.id, email: account.emailAddress, using: refresher)
    }

    // MARK: - Provider Factory

    /// Build a `@Sendable` access token closure that uses the shared OAuthRefreshCoordinator
    /// for this account. Mail + calendar providers for the same account share one coordinator,
    /// preventing concurrent refresh token rotation races. Resolve the current
    /// activation per invocation so a temporary read failure cannot poison a
    /// provider retained for later foreground reconnects.
    func makeOAuthAccessor(
        accountId: String,
        email: String,
        store: ProviderCredentialStore = .shared,
        refreshCoordinator: OAuthRefreshCoordinator? = nil,
        refresher: @escaping @Sendable (_ refreshToken: String) async throws -> OAuthTokens
    ) -> @Sendable (_ forceRefresh: Bool) async throws -> String {
        let coordinator = refreshCoordinator ?? oauthCoordinator(for: accountId)
        return { @Sendable forceRefresh in
            guard !self.isRuntimeRemoved(accountId) else {
                throw ProviderError.authenticationFailed
            }
            guard let generation = store.activation(accountId: accountId)?.generation else {
                await self.noteSignInMissing(accountId, store: store)
                throw ProviderError.authenticationFailed
            }
            if self.missingSignIns.withLock({ $0.contains(accountId) }) { await self.noteSignInFound(accountId) }
            if !forceRefresh, let tokens = store.current(accountId: accountId, generation: generation),
               !tokens.accessToken.isEmpty, tokens.expiresAt.map({ $0 > Date().addingTimeInterval(60) }) ?? true {
                return tokens.accessToken
            }
            let token: String
            do {
                token = try await coordinator.refresh(accountId: accountId, email: email, using: refresher)
            } catch {
                // Every Gmail API and Graph request (sync, queued actions, sends,
                // connect, calendar) gets its token here, so this is where a
                // revoked sign-in tells the user to sign in again (#534). Only
                // the top-level `error` code of the token endpoint's answer is
                // read, whatever the HTTP status, and only the codes for a refused
                // grant, or for another sign-in step, consent or an admin
                // restriction (#659), count (`isSignInAgainOAuthFailure`); an
                // offline device, an answer without an `error` code,
                // `temporarily_unavailable` or `server_error` says nothing about
                // the sign-in.
                // A refusal of a sign-in the user has already replaced, or of a
                // removed account, is not reported; that check runs on the actor,
                // in the same turn as the insert. This is the only place a token
                // refusal raises the warning (the calendar drain does not). The
                // error is rethrown unchanged, so each caller keeps its own
                // disposition: queued actions and sends are kept.
                if case OAuthError.tokenExchangeFailed(let reason) = error,
                   Self.isSignInAgainOAuthFailure(reason) {
                    await self.markAuthFailed(accountId, refusedSignIn: generation, store: store)
                }
                throw error
            }
            guard !self.isRuntimeRemoved(accountId) else {
                throw ProviderError.authenticationFailed
            }
            return token
        }
    }

    private func createGmailProvider(for account: Account) async -> GmailProvider {
        let oauthService = await self.oauthService
        let accessor = makeOAuthAccessor(accountId: account.id, email: account.emailAddress) { refreshToken in
            try await oauthService.refreshGoogleToken(refreshToken: refreshToken)
        }
        return GmailProvider(userEmail: account.emailAddress, accessToken: accessor)
    }

    private func createGoogleCalendarProvider(for account: Account) async -> GoogleCalendarProvider {
        let oauthService = await self.oauthService
        let accessor = makeOAuthAccessor(accountId: account.id, email: account.emailAddress) { refreshToken in
            try await oauthService.refreshGoogleToken(refreshToken: refreshToken)
        }
        return GoogleCalendarProvider(accessToken: accessor)
    }

    private func createExchangeProvider(for account: Account) async -> ExchangeProvider {
        let oauthService = await self.oauthService
        let accessor = makeOAuthAccessor(accountId: account.id, email: account.emailAddress) { refreshToken in
            try await oauthService.refreshMicrosoftToken(refreshToken: refreshToken)
        }
        return ExchangeProvider(userEmail: account.emailAddress, accessToken: accessor)
    }

    private func createExchangeCalendarProvider(for account: Account) async -> ExchangeCalendarProvider {
        let oauthService = await self.oauthService
        let accessor = makeOAuthAccessor(accountId: account.id, email: account.emailAddress) { refreshToken in
            try await oauthService.refreshMicrosoftToken(refreshToken: refreshToken)
        }
        return ExchangeCalendarProvider(mailbox: account.emailAddress, accessToken: accessor)
    }

    func createIMAPProvider(for account: Account, passwordOverride: String? = nil) throws -> IMAPProvider {
        guard let host = account.imapHost else {
            throw ProviderError.authenticationFailed
        }
        let passwordKey = KeychainHelper.passwordKey(accountId: account.id)
        guard let password = passwordOverride ?? KeychainHelper.loadString(key: passwordKey) else {
            if KeychainHelper.isMissing(key: passwordKey) { noteSignInMissing(account.id) }
            throw ProviderError.authenticationFailed
        }

        return IMAPProvider(
            host: host,
            port: account.imapPort ?? 993,
            username: account.imapUsername ?? account.emailAddress,
            password: password,
            senderEmail: account.emailAddress,
            smtpHost: account.smtpHost ?? host.replacingOccurrences(of: "imap", with: "smtp"),
            smtpPort: account.smtpPort ?? 587,
            useTLS: imapUseTLSOverride,
            // Only the account's live provider reports sign-in outcomes. A probe of
            // a new password (`passwordOverride`) must never mark the account; it
            // gets the real reporter only when it becomes live
            // (`installAcceptedPasswordProbeAsLive`).
            signInOutcome: passwordOverride == nil ? makeSignInOutcomeReporter(accountId: account.id) : nil
        )
    }
}
