/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

// MARK: - ComposeOutcome

/// Outcome of a compose window opened by an agent tool. Used by
/// `enqueueComposeAndAwaitOutcome` to resume the tool's continuation so the
/// LLM sees what actually happened (send / cancel / setup failure), instead
/// of the old fire-and-forget "Opening…" placeholder.
enum ComposeOutcome: Sendable {
    case sent
    case cancelled
    /// The user chose the compose's Discard: the email is not wanted, unlike a plain close.
    case discarded
    /// The user chose the compose's Save (its "Save Draft?" prompt): the email is kept as a saved
    /// draft, so a chat that handed it words is done with them, as after a Discard.
    case savedDraft
    case failed(String)
}

extension ComposeOutcome {
    /// LLM-facing string representation. Shared by `email_compose`,
    /// `email_reply`, and `email_forward` so the three tools return a uniform
    /// shape whether the outcome came from the user or a pre-window error.
    var describeForLLM: String {
        switch self {
        case .sent:               return "Email sent successfully."
        case .cancelled:          return "User closed the compose window without sending."
        case .discarded:          return "User discarded the email."
        case .savedDraft:         return "User saved the email as a draft."
        case .failed(let reason): return "Failed: \(reason)"
        }
    }
}

/// Shared reference-type state attached to each `AgentToolRouter.ComposeRequest`.
/// Gives the helper's outcome closure a stable identity to guard against
/// double-resume (ComposeView's `send()` + `.onDisappear` both firing) and
/// also lets `takeCompose(for:)` drop requests whose Task was cancelled
/// before the window ever appeared.
///
/// Thread-safe: `tryResolve(_:)` is invoked from MainActor ComposeView callbacks
/// AND from `withTaskCancellationHandler`'s onCancel handler (arbitrary thread).
/// NSLock matches the style of the existing `ContinuationGuard` in this file.
final class ComposeOutcomeState: @unchecked Sendable {
    private let lock = NSLock()
    private var _resolved = false
    private var _outcome: ComposeOutcome = .cancelled

    var resolved: Bool { lock.withLock { _resolved } }
    var outcome: ComposeOutcome { lock.withLock { _outcome } }

    /// The chat whose field asked for the card: the card's Send takes the field's kept words out
    /// as its email is queued (`AccountManager.queueSend`). Nil when no field asked.
    let fieldWordsKey: String?

    init(fieldWordsKey: String? = nil) {
        self.fieldWordsKey = fieldWordsKey
    }

    /// Atomically transition to resolved. Returns `true` only on the first
    /// call; every subsequent call returns `false` without mutating state.
    /// Callers use the return value to gate a one-shot continuation resume.
    func tryResolve(_ outcome: ComposeOutcome) -> Bool {
        lock.withLock {
            guard !_resolved else { return false }
            _resolved = true
            _outcome = outcome
            return true
        }
    }
}

/// Router for FSM-style agent tools that trigger UI actions (compose/reply/forward).
/// Matching TB's FSM pattern: tool fires → UI opens → tool returns status message.
/// On iOS, a compose tool queues a `ComposeRequest` stamped with the chat that asked
/// (`ComposeOrigin`); that chat's pill takes it (`takeCompose(for:)`) and its screen
/// presents ComposeView (ADR-IOS-053 Phase 2).
@MainActor @Observable
final class AgentToolRouter {
    static let shared = AgentToolRouter()

    /// Bumped whenever a queued compose request may have become takeable: a request
    /// was queued, the last compose window closed, a taken card was refused because
    /// it has no account to open from (`opening`), or what was presented over a screen has gone
    /// (`offerQueuedCompose`). The only observable compose
    /// state: every host pill watches it and asks `takeCompose(for:)` for its own
    /// requests, so no view ever takes another screen's request (ADR-IOS-053 Phase 2,
    /// replacing the global `pendingCompose` slot that the first observer took).
    private(set) var composeOffer = 0

    // MARK: - Compose FIFO Queue (ADR-IOS-030)

    /// FIFO queue of agent compose requests waiting for the compose UI to be free
    /// and for the screen that asked to take them. In-memory only; lost on app kill
    /// (acceptable — agent compose tool calls are transient session intent, not
    /// durable user actions). See ADR-IOS-030.
    /// Marked `@ObservationIgnored` because no view should observe queue contents —
    /// only `composeOffer` is observable.
    @ObservationIgnored private var composeQueue: [ComposeRequest] = []

    /// Number of currently-presented `ComposeView` instances, tracked via the
    /// `composePresentationDidBegin/End` hooks called from `ComposeView.onAppear/onDisappear`.
    /// While > 0 the queue holds — both manually-opened and agent-opened compose windows
    /// increment the count, so a manual compose blocks queued agent compose requests. A draft's
    /// chat (`DraftComposePresenter`) and a new email's chat cover (`ChatNewEmailCoverView`)
    /// count the same way, each as a hold of its own (`presenterHolds`).
    @ObservationIgnored private var presentationCount: Int = 0

    /// The part of `presentationCount` begun by a presenter of a chat (a new email's chat cover, a
    /// draft's presenter), by that presenter's id. Such a hold keeps every other screen's request
    /// waiting, but not a request of the chat it presents: a host inside it names it
    /// (`ComposeHost.presenters`) and `takeCompose(for:)` leaves it out of the count, so that chat
    /// can open its own card (ADR-IOS-030 amendment 2026-12-09, ios#1861). Every other hold still
    /// refuses, the card that chat opens included.
    @ObservationIgnored private var presenterHolds: [UUID: Int] = [:]

    /// True between the moment a host takes a request (`takeCompose(for:)`) and the
    /// moment its `ComposeView` actually appears on screen (`composePresentationDidBegin`).
    /// Closes a race window: the host's cover is still presenting, so
    /// `presentationCount == 0` even though a request is mid-dispatch. Without this
    /// flag, another host could take a second request in that window and present a
    /// second compose window over the first.
    @ObservationIgnored private var awaitingAppear: Bool = false

    /// Whether an account's removal has committed: `AccountManager`'s runtime fence
    /// (`isRuntimeRemoved`), set synchronously by `disconnectAccount` before it first suspends.
    /// A request that depends on such an account ends instead of queueing or being taken.
    @ObservationIgnored private let isAccountRemoved: @Sendable (String) -> Bool

    /// What a compose tool tells the model when an account its request depends on was removed
    /// while the request waited for its screen.
    static let removedAccountReason = "the email account was removed before the compose window opened"

    /// What a compose tool tells the model when the account its new email was bound to send from
    /// is not among the app's accounts as its screen takes the card.
    static let fromAccountMissingReason = "the email account to send from was not found when the compose window opened"

    init(isAccountRemoved: @escaping @Sendable (String) -> Bool = { AccountManager.shared.isRuntimeRemoved($0) }) {
        self.isAccountRemoved = isAccountRemoved
    }

    /// The screen a host pill stands for, asking for its compose requests: its screen
    /// kind and the keys of the chat it shows (own key first, then the thread's).
    struct ComposeHost: Equatable {
        let screen: ComposeOrigin.Screen
        let sessionKeys: [String]
        /// The presenters the host's screen is inside (`\.composeHoldPresenters`): their holds do
        /// not hold this host's requests. Empty for a screen no presenter of a chat shows.
        var presenters: [UUID] = []

        /// Whether `origin` asked this host: the same kind of screen showing the chat that asked.
        func asked(_ origin: ComposeOrigin) -> Bool {
            origin.screen == screen && sessionKeys.contains(origin.sessionKey)
        }
    }

    /// Enqueue a compose request from an agent tool. The request waits in FIFO order
    /// until no compose UI is presented and the screen that asked takes it
    /// (`takeCompose(for:)`); the offer tells every host pill to look. See ADR-IOS-030.
    func enqueueCompose(_ request: ComposeRequest) {
        if dependsOnRemovedAccount(request) {
            request.onOutcome(.failed(Self.removedAccountReason))
            return
        }
        composeQueue.append(request)
        composeOffer += 1
    }

    /// Ends every queued request that depends on an account whose removal has committed
    /// (`ComposeRequest.accountIds`, read against the fence): its card would open with a gone
    /// email or a From address it can no longer send from, or wait under a chat key the screens
    /// no longer read. Each request's tool returns
    /// `.failed(removedAccountReason)` and nothing opens. Scheduled by `disconnectAccount` right
    /// after it sets the fence, which refuses every later request (`enqueueCompose`) and every
    /// take (`takeCompose(for:)`) in between.
    ///
    /// Each request is read against the fence once: another removal can set the fence while this
    /// runs (the fence is set on the AccountManager actor), and a request it catches is removed
    /// only together with its outcome, here or in the next drain, never without one.
    func endComposeRequestsOfRemovedAccounts() {
        var ended: [ComposeRequest] = []
        var kept: [ComposeRequest] = []
        for request in composeQueue {
            if dependsOnRemovedAccount(request) { ended.append(request) } else { kept.append(request) }
        }
        guard !ended.isEmpty else { return }
        composeQueue = kept
        for request in ended {
            request.onOutcome(.failed(Self.removedAccountReason))
        }
    }

    private func dependsOnRemovedAccount(_ request: ComposeRequest) -> Bool {
        request.accountIds.contains(where: isAccountRemoved)
    }

    /// The oldest queued request `host` asked for, removed from the queue, or nil.
    /// Nil while a compose UI is presented (`presentationCount > 0`, leaving out the holds of the
    /// presenters `host` is inside, `presenterHolds`) or a taken
    /// request's window has not appeared yet (`awaitingAppear`): one compose window at
    /// a time (ADR-IOS-030). Requests other screens asked for are left in place and
    /// never block this one; a request whose screen is not showing waits until it is,
    /// or until its tool is cancelled.
    ///
    /// First drops every queued request whose Task was cancelled before it was taken
    /// (`outcomeState.resolved`, flipped by `enqueueComposeAndAwaitOutcome`'s
    /// `onCancel` handler): presenting a compose window for a tool that already
    /// returned would leave the user confused and the follow-on `onOutcome` calls
    /// dangling. Then ends every request whose account was removed
    /// (`endComposeRequestsOfRemovedAccounts`), so none is handed out between the fence and
    /// its scheduled drain.
    ///
    /// `screenIsClear` is asked last, only when a request would be handed out: while anything is
    /// presented over the host's screen (`PresentedOverScreen`) the request stays in its place.
    func takeCompose(for host: ComposeHost, screenIsClear: () -> Bool = { true }) -> ComposeRequest? {
        let heldByOwnPresenters = Set(host.presenters).reduce(0) { $0 + (presenterHolds[$1] ?? 0) }
        guard !awaitingAppear, presentationCount - heldByOwnPresenters == 0 else {
            if !composeQueue.isEmpty {
                BackgroundSyncLogger.logDebug("[AgentCompose] take refused screen=\(host.screen) awaitingAppear=\(awaitingAppear) presented=\(presentationCount) ownPresenters=\(heldByOwnPresenters) queued=\(composeQueue.count)")
            }
            return nil
        }
        composeQueue.removeAll { $0.outcomeState.resolved }
        endComposeRequestsOfRemovedAccounts()
        guard let index = composeQueue.firstIndex(where: { host.asked($0.origin) }) else {
            if !composeQueue.isEmpty {
                BackgroundSyncLogger.logDebug("[AgentCompose] take found no request this screen asked for screen=\(host.screen) queued=\(composeQueue.count)")
            }
            return nil
        }
        guard screenIsClear() else {
            BackgroundSyncLogger.logDebug("[AgentCompose] take waits: something is over the screen, screen=\(host.screen) queued=\(composeQueue.count)")
            return nil
        }
        awaitingAppear = true
        return composeQueue.remove(at: index)
    }

    /// Offers the waiting requests again: what was presented over a screen has gone, or the screen
    /// has come into its window (`PresentedOverScreen`). Nothing waiting: nothing to offer.
    func offerQueuedCompose() {
        if !composeQueue.isEmpty { composeOffer += 1 }
    }

    /// A request its screen just took, with the account its card opens from
    /// (`ComposeRequest.openingAccount`), or nil when it cannot open. The account is found in
    /// `accounts`, the app's accounts as the screen takes the card: a request bound to an account
    /// (a new email's, or a reply's or forward's From pick: `ComposeRequest.fromAccountId`) opens
    /// from that one, a reply or forward with no pick from its email's account. A new email bound to
    /// none, or an account not in `accounts`, ends the request with `.failed(fromAccountMissingReason)`,
    /// which the model reports; the take's hold is released and the queue is offered again; nothing
    /// opens. The card never falls back to another account.
    func opening(_ request: ComposeRequest, accounts: [Account]) -> ComposeRequest? {
        let accountId = request.fromAccountId ?? (request.mode == .compose ? nil : request.replyTo?.accountId)
        if let account = accounts.first(where: { $0.id == accountId }) {
            var opened = request
            opened.openingAccount = account
            return opened
        }
        BackgroundSyncLogger.logDebug("[AgentCompose] cannot open: no account to open from mode=\(request.mode) bound=\(accountId != nil)")
        awaitingAppear = false
        composeOffer += 1
        request.onOutcome(.failed(Self.fromAccountMissingReason))
        return nil
    }

    /// Called by `ComposeView.onAppear`. Marks the compose UI as busy so the queue holds
    /// any pending requests until this window dismisses, and clears the `awaitingAppear`
    /// guard so the next dispatch can proceed once this cover dismisses.
    ///
    /// `presenter`: the id of a presenter of a chat (a new email's chat cover, a draft's presenter),
    /// which also puts it in its content's `\.composeHoldPresenters`; that chat's own requests are not
    /// held by it (`presenterHolds`). Nil for a compose window, which holds every request.
    func composePresentationDidBegin(presenter: UUID? = nil) {
        presentationCount += 1
        if let presenter { presenterHolds[presenter, default: 0] += 1 }
        awaitingAppear = false
    }

    /// Called by `ComposeView.onDisappear`. When all compose UI is gone, offers the
    /// queue again so the next request presents right after the previous window's
    /// dismissal, on the screen that asked for it. Also when only presenters' holds are
    /// left (`presenterHolds`): a card a presented chat opened has closed, and that chat may
    /// take its next request.
    func composePresentationDidEnd(presenter: UUID? = nil) {
        presentationCount = max(0, presentationCount - 1)
        if let presenter, let held = presenterHolds[presenter] {
            presenterHolds[presenter] = held > 1 ? held - 1 : nil
        }
        if presentationCount == presenterHolds.values.reduce(0, +) {
            composeOffer += 1
        }
    }

    /// Whether a compose UI is presented anywhere: a `ComposeView`, a `DraftComposePresenter`, or
    /// a new email's chat cover (`ChatNewEmailCoverView`). Read as a new-email request arrives.
    var isComposeUp: Bool { presentationCount > 0 }
    /// Whether any compose request waits to be taken (read for diagnostics only).
    var hasQueuedCompose: Bool { !composeQueue.isEmpty }
    /// Whether a request the chat `sessionKey` asked for waits to be taken. A view that reads it is
    /// told of each new request by the offer it reads here (the queue itself is not observed).
    func holdsCompose(askedBy sessionKey: String) -> Bool {
        composeOffer > 0 && composeQueue.contains { $0.origin.sessionKey == sessionKey && !$0.outcomeState.resolved }
    }

    /// Test-only: number of requests currently waiting in the FIFO queue.
    var composeQueueDepth: Int { composeQueue.count }

    /// Test-only: current presentation count (number of `ComposeView`s on screen).
    var composePresentationCount: Int { presentationCount }

    /// Test-only: whether a request is mid-dispatch (taken, but cover not yet appeared).
    var composeAwaitingAppear: Bool { awaitingAppear }

    /// Test-only: is the head-of-queue request already resolved (cancelled before
    /// it was taken)? Returns `nil` when the queue is empty. Exposes what tests need
    /// to verify the stale-drop behavior in `takeCompose(for:)` without leaking
    /// the full `ComposeRequest` type across the test boundary.
    var firstQueuedRequestResolvedForTesting: Bool? {
        composeQueue.first?.outcomeState.resolved
    }

    /// Test-only: the request at the head of the queue, as the compose that takes it will read it.
    var firstQueuedRequestForTesting: ComposeRequest? { composeQueue.first }

    /// Test-only: reset queue + counters between tests.
    func resetComposeQueueForTesting() {
        composeQueue.removeAll()
        presentationCount = 0
        presenterHolds = [:]
        awaitingAppear = false
    }

    /// A request to open the compose UI, produced by email_compose/reply/forward tools.
    ///
    /// Carries an outcome callback + shared state so agent-initiated compose
    /// windows can report their resolution back to the tool's continuation.
    /// Both `onOutcome` and `outcomeState` default to no-op values so that
    /// non-agent callers (manual compose, legacy tests) don't have to supply
    /// them. Every agent-initiated request goes through
    /// `enqueueComposeAndAwaitOutcome`, which replaces the defaults with a
    /// real callback wired to a `withCheckedContinuation`.
    struct ComposeRequest: Identifiable {
        let id = UUID()
        let mode: Mode
        let replyTo: MessageHeader?
        let to: [String]
        let cc: [String]
        let bcc: [String]
        let subject: String?
        let body: String?
        /// The chat that asked (ADR-IOS-053 Phase 2): only a pill of that screen kind
        /// showing that chat takes the request (`takeCompose(for:)`), so the card opens
        /// on the screen that asked, built by that screen.
        let origin: ComposeOrigin
        /// The written email as one value: a `.reply`'s stored AI Suggestion it opened on (the whole
        /// stored value, so an edit in the card compares against exactly what is stored), or the
        /// email the chat view's closed field had written, with the user's words as its text version
        /// and the alternative its request returned (`ChatFieldCompose`). Nil when the card opens
        /// on `body` alone.
        let suggestion: ReplyResult?
        /// A `.reply` built from the reply-all recipient set (the AI reply
        /// tool). Carried into ComposeView so the send records reply-all on
        /// the original, like the Reply All button (#915).
        let isReplyAll: Bool
        /// The reply the chat view's closed field wrote (`ChatFieldCompose.reply`): who the user chose
        /// in Reply to when the Send started (ADR-IOS-114 decision 11). Nil for every other request.
        let fieldReply: ChatFieldReply?
        /// The card is the reply the chat view's closed field wrote (`ChatFieldCompose.reply`): the
        /// field's words (`AgentToolRouter.enqueueComposeAndAwaitOutcome`) and the chat that opens
        /// the card (its held bubble) both read it.
        let isFieldsOwnReply: Bool
        /// The draft the card saves to; nil for a new email. Every reply and forward opens on a draft of
        /// its own (`Draft.separateReplyKey`, `Draft.draftKey(fresh: true)`), as the ghost's card does: it
        /// never opens on, saves over or deletes the draft the user saved for that email (#2282).
        let draftId: String?
        /// Who the agent added to the draft and the user's words that led to it (`AddedRecipients`); nil
        /// for a request whose recipients are the user's own (the closed field's).
        let added: AddedRecipients.Opening?
        /// The account the card opens from, set only by `AgentToolRouter.opening(_:accounts:)` as its
        /// screen takes the card, from the accounts it checked: the card never looks it up again, so an
        /// account removed or turned off after the check cannot leave it with none.
        fileprivate(set) var openingAccount: Account?

        /// Fires once when the user's compose session reaches a terminal state
        /// (send / cancel / persist-failure). Invoked on MainActor from
        /// ComposeView. Repeat invocations are silently dropped via
        /// `outcomeState.tryResolve`.
        let onOutcome: @MainActor (ComposeOutcome) -> Void

        /// Shared idempotence + staleness flag. Threaded into the request by
        /// `enqueueComposeAndAwaitOutcome` so `takeCompose(for:)` can drop
        /// requests whose Task was cancelled before they were taken.
        let outcomeState: ComposeOutcomeState

        init(
            mode: Mode,
            replyTo: MessageHeader?,
            to: [String],
            cc: [String],
            bcc: [String],
            subject: String?,
            body: String?,
            origin: ComposeOrigin,
            suggestion: ReplyResult? = nil,
            isReplyAll: Bool = false,
            fieldReply: ChatFieldReply? = nil,
            isFieldsOwnReply: Bool = false,
            draftId: String? = nil,
            added: AddedRecipients.Opening? = nil,
            onOutcome: @escaping @MainActor (ComposeOutcome) -> Void = { _ in },
            outcomeState: ComposeOutcomeState = ComposeOutcomeState()
        ) {
            self.mode = mode
            self.replyTo = replyTo
            self.to = to
            self.cc = cc
            self.bcc = bcc
            self.subject = subject
            self.body = body
            self.origin = origin
            self.suggestion = suggestion
            self.isReplyAll = isReplyAll
            self.fieldReply = fieldReply
            self.isFieldsOwnReply = isFieldsOwnReply
            self.draftId = draftId
            self.added = added
            self.onOutcome = onOutcome
            self.outcomeState = outcomeState
        }

        enum Mode {
            case compose
            case reply
            case forward
        }

        /// The account the card is sent from, the one its body was signed as. A new email: the
        /// account `email_compose` signed it as (`ComposeOrigin.fromAccountId`, the one bound when
        /// the turn started, else the primary, else the oldest); nil with no account to send from
        /// (demo without the demo account). A reply or forward: the chat's From pick when its email
        /// is one of the pick's thread (`ComposeOrigin.pickedAccountId(for:)`), else nil, sent
        /// from its email's account.
        var fromAccountId: String? {
            mode == .compose ? origin.fromAccountId : replyTo.flatMap(origin.pickedAccountId(for:))
        }

        /// The accounts the request depends on: the account of the email it replies to or
        /// forwards, the account its new email is sent from, and the account whose thread key
        /// the asking turn ran under (the chat view or the email screen; the inbox's key names
        /// none). Removing one of them ends the request: its email or its From address is gone,
        /// and the removed account's key is not among the keys a screen reads once that
        /// account's emails are gone, even where the merged thread's chat still shows through a
        /// surviving account's emails (ADR-IOS-114 decision 14). A new email asked in the inbox
        /// depends on the account it is sent from.
        var accountIds: [String] {
            [replyTo?.accountId, fromAccountId, ChatThreadKey.parse(origin.sessionKey)?.accountId].compactMap { $0 }
        }
    }

    /// A destructive action awaiting user confirmation (ADR-IOS-024).
    /// The tool suspends via `withCheckedContinuation` until the user responds.
    struct ActionConfirmation: Identifiable {
        let id = UUID()
        let action: ActionType
        let emails: [EmailDetail]
        let contacts: [ContactDetail]
        let calendarEvents: [CalendarEventDetail]
        let templates: [TemplateDetail]
        /// What a card about neither shows: the knowledge base entry, or the setting.
        let text: TextDetail?
        let files: [FileDetail]
        /// Resume the tool's continuation. `true` = accept, `false` = decline.
        /// Safe to call multiple times — only the first call takes effect.
        let onRespond: @MainActor (Bool) -> Void
        /// Shared reference-type state so response persists across view re-creation
        /// (e.g., when chat pill is collapsed and re-expanded). Created BEFORE
        /// the continuation is set up so `awaitConfirmation` callers can hold a
        /// reference and mutate `failureReason` after the queued op fails.
        let responseState: ResponseState
        /// Google's own question about this action. The card shows its text and its choices in place of the
        /// app's two buttons.
        let question: GoogleQuestion?
        /// What Google's question is about, as the card's first line names it after the verb ("the whole series").
        /// Nil: "this event", "this email".
        let what: String?
        /// What the app adds above Google's question because Google doesn't say it, one line each.
        let warnings: [String]
        /// Set when the request asks about several items, one card at a time.
        let step: Step?

        /// The card's place in its request.
        struct Step: Sendable, Equatable {
            let number: Int
            let count: Int
        }
        /// The sign-in the card offers, for `.assistantSignIn`.
        let signIn: SignInDetail?

        init(
            action: ActionType,
            emails: [EmailDetail],
            contacts: [ContactDetail],
            calendarEvents: [CalendarEventDetail],
            templates: [TemplateDetail],
            text: TextDetail? = nil,
            files: [FileDetail] = [],
            onRespond: @escaping @MainActor (Bool) -> Void,
            responseState: ResponseState = ResponseState(),
            question: GoogleQuestion? = nil,
            what: String? = nil,
            warnings: [String] = [],
            step: Step? = nil,
            signIn: SignInDetail? = nil
        ) {
            self.action = action
            self.emails = emails
            self.contacts = contacts
            self.calendarEvents = calendarEvents
            self.templates = templates
            self.text = text
            self.files = files
            self.onRespond = onRespond
            self.responseState = responseState
            self.question = question
            self.what = what
            self.warnings = warnings
            self.step = step
            self.signIn = signIn
        }

        @Observable @MainActor
        final class ResponseState {
            var responded = false
            var accepted = false
            /// Set by the tool when an accepted action's queued execution
            /// permanently fails (provider 4xx, validation, etc.). Drives the
            /// card's red/⚠ failure state. Nil until set; nil-on-accept means
            /// the action succeeded (or is still in flight under optimistic UI).
            var failureReason: String? = nil
            /// The choice the user tapped under Google's question.
            var choice: GoogleQuestion.Choice? = nil
            /// What the card says instead of its own words: that a change is under way where Google may still ask
            /// (a tap is not yet a change), what came of Google's question, or that it isn't known whether the
            /// action was done. A `failureReason` goes before it.
            var outcome: String? = nil
            /// The heading that goes with `outcome` where neither done nor not done is true of the whole card.
            var heading: String? = nil
            /// Whether the change was made, set with `outcome`. Nil while that isn't known, and where the card says it in
            /// its own words.
            var isMade: Bool? = nil

            func end(_ outcome: String, isMade: Bool?) {
                self.outcome = outcome
                self.isMade = isMade
            }

            /// The user ended the whole request on this card, not only this card's action.
            var stopped = false
            /// Takes the change back, on the notice about one nobody was asked about. Nil: no Undo button.
            var undo: (@MainActor () async -> Void)? = nil
            /// Created from any isolation domain — the SwiftUI card observes
            /// it on MainActor, the tool mutates it via `await MainActor.run`.
            nonisolated init() {}
        }

        enum ActionType {
            case archive
            case delete
            case contactCreate
            case contactEdit
            case contactDelete
            case calendarEventCreate
            case calendarEventEdit
            case calendarEventDelete
            case templateCreate
            case templateEdit
            case templateDelete
            case templateShare
            case templateDownload
            case attachmentOpen
            case knowledgeAdd
            case knowledgeRemove
            case settingTurnOn
            /// Google's question before it shows the assistant a calendar.
            case calendarRead
            /// The assistant's own sign-in to a Google account (`AssistantSignInRequest`).
            case assistantSignIn
        }

        struct TextDetail: Sendable {
            var title: String?
            /// Shown whole: the user confirms what the card shows.
            let text: String
        }

        struct EmailDetail: Sendable {
            let numericId: Int
            let subject: String
            let from: String
            let date: Date?
        }

        struct ContactDetail: Sendable {
            let contactId: String
            let name: String
            let email: String
            /// Human-readable change descriptions for edit confirmations (e.g., "name: John → Jane"), and a new
            /// contact's other fields (e.g., "nickname: Jo").
            var changes: [String] = []
        }

        struct CalendarEventDetail: Sendable {
            let eventId: String
            let calendarId: String
            let title: String
            let startDate: Date
            let endDate: Date
            let isAllDay: Bool
            /// Human-readable change descriptions for edit confirmations (e.g., "title: Meeting → Standup").
            var changes: [String] = []
            /// The guests, each named with the address (`cardGuest`), for display in confirmation card (invitations will be sent).
            var attendees: [String] = []
            /// IANA timezone identifier for display (e.g., "Asia/Tokyo"). Nil = device timezone.
            var timeZoneId: String?
            /// Event notes/description body. Surfaced verbatim in the card so the
            /// user can verify meeting links, dial-ins, agenda text, etc. before
            /// accepting. Nil = no description argument provided (event keeps
            /// existing notes on edit; empty on create).
            var notes: String?
            /// The repeating event the card is about (`CalendarSeriesQuestion.series`). Nil for one
            /// that does not repeat.
            var series: String?
        }

        struct TemplateDetail: Sendable {
            let templateId: String
            let name: String
            let instructionCount: Int
            let exampleReplyPreview: String
            /// Human-readable change descriptions for edit confirmations.
            var changes: [String] = []
        }

        /// An attachment the user is asked to open (ADR-IOS-127).
        struct FileDetail: Sendable, Equatable {
            let name: String
            let details: [String]
        }

        /// The assistant's own Google sign-in the user is asked for.
        struct SignInDetail: Sendable, Equatable {
            let service: String
            let address: String
        }

        /// Suspends the calling tool until the user accepts or declines (email actions).
        /// Handles task cancellation (Stop button) and double-resume safely.
        /// Uses `withTaskCancellationHandler` per ADR-IOS-020 pattern.
        ///
        /// Returns the user's response AND a reference to the card's
        /// `ResponseState`. After the call returns the tool may mutate
        /// `state.failureReason` to flip the card to its red/⚠ failure
        /// rendering when the queued execution fails downstream (e.g. provider
        /// 4xx). Mutate on the MainActor — the state is `@Observable` and
        /// drives the SwiftUI card immediately.
        static func awaitConfirmation(
            action: ActionType,
            emails: [EmailDetail],
            step: Step? = nil,
            underWay: String? = nil,
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(
                action: action, emails: emails, contacts: [], calendarEvents: [], templates: [], step: step, underWay: underWay, via: sink)
        }

        /// Suspends the calling tool until the user accepts or declines (contact actions).
        static func awaitConfirmation(
            action: ActionType,
            contacts: [ContactDetail],
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(action: action, emails: [], contacts: contacts, calendarEvents: [], templates: [], via: sink)
        }

        /// Suspends the calling tool until the user accepts or declines (calendar event actions).
        /// - `underWay`: what the card says from the tap until the tool knows how it ended
        ///   (`ConfirmedCalendarChange.underWay`). Nil: the card's own words.
        static func awaitConfirmation(
            action: ActionType,
            calendarEvents: [CalendarEventDetail],
            underWay: String? = nil,
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(
                action: action, emails: [], contacts: [], calendarEvents: calendarEvents, templates: [], underWay: underWay, via: sink)
        }

        /// Suspends the calling tool until the user accepts or declines (template actions).
        static func awaitConfirmation(
            action: ActionType,
            templates: [TemplateDetail],
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(action: action, emails: [], contacts: [], calendarEvents: [], templates: templates, via: sink)
        }

        /// Suspends the calling tool until the user accepts or declines (a knowledge base entry, a setting).
        static func awaitConfirmation(
            action: ActionType,
            text: TextDetail,
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(action: action, emails: [], contacts: [], calendarEvents: [], templates: [], text: text, via: sink)
        }

        /// Suspends the calling tool until the user opens the files or declines.
        static func awaitConfirmation(
            action: ActionType,
            files: [FileDetail],
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(action: action, emails: [], contacts: [], calendarEvents: [], templates: [], files: files, via: sink)
        }

        /// Suspends the calling tool until the user taps "Sign in" or "Not now".
        static func awaitConfirmation(
            signIn: SignInDetail,
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            await awaitConfirmationInternal(
                action: .assistantSignIn, emails: [], contacts: [], calendarEvents: [], templates: [], signIn: signIn, via: sink)
        }

        /// The user's tap on one of Google's choices. Only the first counts, and none on a closed card.
        @MainActor
        func choose(_ choice: GoogleQuestion.Choice) {
            guard !responseState.responded else { return }
            responseState.choice = choice
            responseState.responded = true
            onRespond(true)
        }

        /// "Stop" on the card: no answer to this one, and nothing is asked after it.
        @MainActor
        func stop() {
            guard !responseState.responded else { return }
            responseState.responded = true
            responseState.stopped = true
            onRespond(false)
        }

        /// Suspends the calling tool until the user answers Google's question about `action`. The choice is nil
        /// when there was no answer (no chat, or the request was stopped); the card then closes.
        /// - `what`, `warnings`: the card's words above the question (`ActionConfirmation`). They describe the
        ///   call that is sent, never what the assistant says about it.
        static func askGoogle(
            _ question: GoogleQuestion,
            action: ActionType,
            emails: [EmailDetail] = [],
            calendarEvents: [CalendarEventDetail] = [],
            what: String? = nil,
            warnings: [String] = [],
            step: Step? = nil,
            via sink: (any AgentUISink)?
        ) async -> (choice: GoogleQuestion.Choice?, state: ResponseState) {
            let (answered, state) = await awaitConfirmationInternal(
                action: action, emails: emails, contacts: [], calendarEvents: calendarEvents, templates: [],
                question: question, what: what, warnings: warnings, step: step, via: sink)
            return await MainActor.run {
                guard answered else {
                    state.responded = true
                    state.choice = nil
                    state.outcome = "Nothing was changed."
                    state.isMade = false
                    return (nil, state)
                }
                return (state.choice, state)
            }
        }

        private static func awaitConfirmationInternal(
            action: ActionType,
            emails: [EmailDetail],
            contacts: [ContactDetail],
            calendarEvents: [CalendarEventDetail],
            templates: [TemplateDetail],
            text: TextDetail? = nil,
            files: [FileDetail] = [],
            question: GoogleQuestion? = nil,
            what: String? = nil,
            warnings: [String] = [],
            step: Step? = nil,
            signIn: SignInDetail? = nil,
            underWay: String? = nil,
            via sink: (any AgentUISink)?
        ) async -> (accepted: Bool, state: ResponseState) {
            // Build the state up front so the caller's tuple carries the same
            // instance the card observes — letting the tool flip `failureReason`
            // after the user accepts and the queued execution later fails.
            let state = ResponseState()

            // Nil sink → no interactive chat session to confirm in (reply
            // precompute, inline edit, task eval, BYOK smoke). Fast-fail as
            // declined WITHOUT suspending — the tool's decline branch returns
            // `ok:false`. A preset `failureReason` lets a tool surface a
            // distinct message if it chooses to read it. See ADR-IOS-053.
            guard let sink else {
                await MainActor.run { state.failureReason = "no interactive chat session to confirm in" }
                return (false, state)
            }

            let guard_ = ContinuationGuard()
            let accepted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    guard_.store(continuation)
                    // If already cancelled before setup, resume immediately
                    if Task.isCancelled {
                        guard_.resume(returning: false)
                        return
                    }
                    let confirmation = ActionConfirmation(
                        action: action,
                        emails: emails,
                        contacts: contacts,
                        calendarEvents: calendarEvents,
                        templates: templates,
                        text: text,
                        files: files,
                        onRespond: { accepted in
                            let isHeard = guard_.resume(returning: accepted)
                            // No tool is left to say more when the request was stopped before the tap.
                            guard accepted, let underWay else { return }
                            if isHeard { state.outcome = underWay } else { state.end(ConfirmedCalendarChange.nothingChanged, isMade: false) }
                        },
                        responseState: state,
                        question: question,
                        what: what,
                        warnings: warnings,
                        step: step,
                        signIn: signIn
                    )
                    // Deliver to the invoking session's owned channel (ADR-IOS-053).
                    // Replaces the old global `AgentToolRouter.shared.pendingAction`
                    // slot: no cross-view race, rendered level-triggered by the pill
                    // bound to that session.
                    Task { @MainActor in
                        sink.deliverConfirmation(confirmation)
                    }
                }
            } onCancel: {
                guard_.resume(returning: false)
            }
            // A card whose wait ended without a yes is answered, also when the turn was stopped: it takes no tap after.
            if !accepted {
                await MainActor.run {
                    state.responded = true
                    state.accepted = false
                }
            }
            return (accepted, state)
        }
    }

    /// Thread-safe single-resume guard for CheckedContinuation.
    /// Prevents double-resume crashes when both onRespond and onCancel fire.
    /// Uses NSLock per ADR-IOS-020 pattern (@unchecked Sendable + lock).
    private final class ContinuationGuard: @unchecked Sendable {
        private var continuation: CheckedContinuation<Bool, Never>?
        private let lock = NSLock()

        func store(_ c: CheckedContinuation<Bool, Never>) {
            lock.withLock { continuation = c }
        }

        /// Whether somebody was still waiting for `value`.
        @discardableResult
        func resume(returning value: Bool) -> Bool {
            let c: CheckedContinuation<Bool, Never>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            c?.resume(returning: value)
            return c != nil
        }
    }

    /// Thread-safe single-resume guard for `CheckedContinuation<ComposeOutcome, Never>`.
    /// Sibling of `ContinuationGuard` (Bool-only) above. Kept as a separate
    /// typed class rather than generifying the Bool variant — the two are
    /// used in unrelated flows and the duplication is three lines.
    fileprivate final class ComposeContinuationGuard: @unchecked Sendable {
        private var continuation: CheckedContinuation<ComposeOutcome, Never>?
        private let lock = NSLock()

        func store(_ c: CheckedContinuation<ComposeOutcome, Never>) {
            lock.withLock { continuation = c }
        }

        func resume(returning value: ComposeOutcome) {
            let c: CheckedContinuation<ComposeOutcome, Never>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            c?.resume(returning: value)
        }
    }
}

// MARK: - Compose Outcome Helper

extension AgentToolRouter {
    /// Enqueue a compose request from an agent tool and suspend the caller
    /// until the user sends, dismisses, or the owning Task is cancelled
    /// (chat pill's Stop button). The returned `ComposeOutcome` is what the
    /// LLM-facing tool string should reflect — see `ComposeOutcome.describeForLLM`.
    ///
    /// The `make` closure receives both a one-shot `onOutcome` callback and
    /// the shared `ComposeOutcomeState` instance; threading both into the
    /// returned `ComposeRequest` keeps the idempotence machinery intact and
    /// lets `takeCompose(for:)` drop requests whose Task was cancelled
    /// before they were taken.
    ///
    /// Exactly-once resume is guaranteed by:
    ///   - `ComposeOutcomeState.tryResolve` — atomic first-wins flag
    ///   - `ComposeContinuationGuard.resume` — NSLock-serialized resume
    ///
    /// When the wait ends the request leaves the queue if it is still there: a request
    /// stopped while it waits for a screen that does not come back would otherwise keep its
    /// recipients and body in memory until some later take.
    ///
    /// `fieldWordsKey`: the request was sent from the chat's reply field under this chat key
    /// (`ToolInvocation.fieldWordsKey`). The field's own reply card (`ComposeRequest.isFieldsOwnReply`)
    /// marks the field composing there, and a sent or discarded card completes the field's send there, in `ChatFieldWords`,
    /// whether or not a chat view still shows it (ADR-IOS-117).
    func enqueueComposeAndAwaitOutcome(
        fieldWordsKey: String? = nil,
        make: (@escaping @MainActor (ComposeOutcome) -> Void, ComposeOutcomeState) -> ComposeRequest
    ) async -> ComposeOutcome {
        let state = ComposeOutcomeState(fieldWordsKey: fieldWordsKey)
        let outcome = await awaitComposeOutcome(state: state, fieldWordsKey: fieldWordsKey, make: make)
        composeQueue.removeAll { $0.outcomeState === state }
        return outcome
    }

    private func awaitComposeOutcome(
        state: ComposeOutcomeState,
        fieldWordsKey: String?,
        make: (@escaping @MainActor (ComposeOutcome) -> Void, ComposeOutcomeState) -> ComposeRequest
    ) async -> ComposeOutcome {
        let guard_ = ComposeContinuationGuard()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ComposeOutcome, Never>) in
                guard_.store(continuation)
                // Task may have been cancelled before we got here. Per Swift's
                // `withTaskCancellationHandler` contract, if the task is
                // already cancelled when the helper enters, `onCancel` fires
                // *before* this operation closure runs — at which point
                // `state.tryResolve(.cancelled)` has already flipped the flag
                // but `guard_.resume` was a no-op (continuation not yet
                // stored). So we must ALWAYS resume the guard here when
                // cancelled, regardless of `tryResolve`'s return value.
                // `ComposeContinuationGuard.resume` is lock-protected and
                // idempotent, so a second call after `onCancel`'s first is
                // harmless.
                if Task.isCancelled {
                    _ = state.tryResolve(.cancelled)
                    guard_.resume(returning: .cancelled)
                    return
                }
                let request = make({ outcome in
                    // Called from ComposeView send()/discard/save/onDisappear
                    // (MainActor). `tryResolve` is atomic so we don't depend
                    // on that isolation for correctness.
                    guard state.tryResolve(outcome) else { return }
                    if case .sent = outcome, let fieldWordsKey {
                        ChatFieldWords.shared.apply(.completed, to: fieldWordsKey)
                    }
                    // The card's Discard or Save drops the field's sent words as its send does: the
                    // reply was dropped or kept as a draft, so they are never handed back to the field.
                    if case .discarded = outcome, let fieldWordsKey {
                        ChatFieldWords.shared.apply(.completed, to: fieldWordsKey)
                    }
                    if case .savedDraft = outcome, let fieldWordsKey {
                        ChatFieldWords.shared.apply(.completed, to: fieldWordsKey)
                    }
                    guard_.resume(returning: outcome)
                }, state)
                if let fieldWordsKey, request.isFieldsOwnReply {
                    ChatFieldWords.shared.apply(.composeOpened, to: fieldWordsKey)
                }
                enqueueCompose(request)
            }
        } onCancel: {
            // Invoked on an arbitrary thread by the cooperative cancellation
            // machinery, potentially *before* the operation closure runs (see
            // cancellation-before-entry case above). `tryResolve` flips
            // `resolved` atomically so the stale-drop in
            // `takeCompose(for:)` sees a consistent value, and
            // `ComposeContinuationGuard.resume` is idempotent — so we always
            // call resume rather than gating on tryResolve (which the
            // in-operation path may have already flipped).
            _ = state.tryResolve(.cancelled)
            guard_.resume(returning: .cancelled)
        }
    }
}
