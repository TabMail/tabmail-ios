/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import GRDB
import TipKit

enum InboxMode: String, CaseIterable {
    case normal
    case triage
}

/// A single action-control primitive for operations that must be visibly and
/// behaviorally unavailable in a restricted mail context. Keeping the guard
/// inside the button means every row layout shares the same no-action contract.
struct RestrictedMailActionButton<Label: View>: View {
    let isRestricted: Bool
    /// This is the only action retained by the view. The unrestricted closure
    /// is deliberately not stored, so changing presentation state cannot make
    /// a restricted control execute it.
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    init(
        isRestricted: Bool,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.isRestricted = isRestricted
        self.action = {
            guard !isRestricted else { return }
            action()
        }
        self.label = label
    }

    var body: some View {
        Button(action: action) {
            label()
        }
        .disabled(isRestricted)
    }
}

/// Copy for the non-blocking notice shown when a user-initiated Drafts deletion
/// is refused (#147). The refusal itself is unchanged: `InboxViewModel.delete` /
/// `deleteThread` fail closed and the view un-hides the row. Before this notice
/// the row simply reappeared with no explanation.
///
/// Pure so the decision is testable without constructing `InboxView`: one
/// gesture yields at most ONE notice regardless of how many members were
/// refused, and a refusal outside the Drafts list (no trash folder, lookup
/// miss) yields none — those paths keep their existing silent un-hide.
enum DraftDeleteRefusalNotice {
    /// Plain-language, no identifiers: the draft is still where it was.
    static let message = "Draft wasn't deleted. It's still in Drafts."
    /// A send of it still waits (`InboxViewModel.outboxHeldDrafts`).
    static let inOutboxMessage = "This draft is in the Outbox. Cancel it there to delete it."
    /// Brief and self-dismissing; shorter than the agent toast because there is
    /// nothing to tap through to, but long enough that a retry while the notice
    /// is up (a second refusal replacing the first) is observable in the UI
    /// tests, whose gestures and queries each cost about a second.
    static let displayDuration: Duration = .seconds(6)

    static func text(refused: [String], outboxHeld: Set<String>, isDraftsContext: Bool) -> String? {
        guard isDraftsContext, !refused.isEmpty else { return nil }
        return refused.contains(where: outboxHeld.contains) ? inOutboxMessage : message
    }
}

/// Keeps the already-large InboxView modifier chain below Swift's type-check
/// limit while applying committed pointer moves to view-owned bindings.
/// The model observes the same notification directly for its loaded/pending
/// state so that production notification delivery is unit-testable.
///
/// The pushed message id (`pushedMessageId`, a chat pill's open) is not
/// followed here: the pushed detail follows its own email
/// (`OpenedMessage`), so the push stays as it is when its email moves.
struct HeaderRekeyReceiver: ViewModifier {
    @Binding var dismissedMessages: Set<String>
    @Binding var swipeFadingMessages: Set<String>
    @Binding var selectedMessageId: String?
    /// A page the selected email opened covers it (`MailNavigationView.pagesOverEmail`).
    let emailCovered: Bool

    func body(content: Content) -> some View {
        // Every production publisher posts this notification from MainActor.
        // Keep delivery synchronous so model and view-owned bindings apply one
        // committed transition before the publisher returns.
        content.onReceive(
            NotificationCenter.default.publisher(for: .mailPointersMoved)
        ) { notification in
            handle(notification)
        }
    }

    private func handle(_ notification: Notification) {
        guard let moves = MailPointerMoves.posted(in: notification) else { return }
        var dismissed = dismissedMessages
        var fading = swipeFadingMessages
        var selected = selectedMessageId
        Self.apply(
            moves,
            dismissedMessages: &dismissed,
            swipeFadingMessages: &fading,
            selectedMessageId: &selected)
        dismissedMessages = dismissed
        swipeFadingMessages = fading
        // SwiftUI empties the email column's stack when the selection changes, a new id for the same
        // email included, and would close what the user opened over it (#2341). So a covered email's
        // selection keeps the id it was opened with; its screen follows the move itself
        // (`OpenedMessage`), as a pushed email's does.
        if !emailCovered { selectedMessageId = selected }
    }

    /// Pure transition seam for the authority split between optimistic action
    /// state and presentation/navigation identity.
    static func apply(
        _ moves: MailPointerMoves,
        dismissedMessages: inout Set<String>,
        swipeFadingMessages: inout Set<String>,
        selectedMessageId: inout String?
    ) {
        // Weak sync correlation may keep presentation identity coherent, but
        // it must not carry optimistic action state across keys. Otherwise an
        // already-deferred gesture can leave the new row hidden even though no
        // provider-authorized operation was recorded.
        let actionMoves = moves.withProviderAuthority
        dismissedMessages = actionMoves.following(headers: dismissedMessages)
        swipeFadingMessages = actionMoves.following(headers: swipeFadingMessages)
        selectedMessageId = selectedMessageId.map { moves.following(header: $0) }
    }
}

/// Settles the gesture-time hide of rows whose move `AccountManager.move`
/// reported as not moved (`.messageMovesRefused`). The refusal happens in the
/// queued write, after the gesture already hid the row, so the synchronous
/// skipped-ids return of the view model cannot see it. Delivery mirrors
/// `HeaderRekeyReceiver`, which settles the same sets for a completed move.
struct MoveRefusalReceiver: ViewModifier {
    @Binding var dismissedMessages: Set<String>
    @Binding var swipeFadingMessages: Set<String>

    func body(content: Content) -> some View {
        content.onReceive(
            NotificationCenter.default.publisher(for: .messageMovesRefused)
        ) { notification in
            guard let ids = Self.refusedIds(from: notification) else { return }
            var dismissed = dismissedMessages
            var fading = swipeFadingMessages
            Self.apply(ids, dismissedMessages: &dismissed, swipeFadingMessages: &fading)
            guard dismissed != dismissedMessages || fading != swipeFadingMessages else { return }
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] view phase=unhiddenAfterRefusal ids=[\(ids.sorted().joined(separator: ","))]")
            withAnimation(.easeOut(duration: 0.35)) {
                dismissedMessages = dismissed
                swipeFadingMessages = fading
            }
        }
    }

    nonisolated static func refusedIds(from notification: Notification) -> Set<String>? {
        guard let ids = notification.object as? [String], !ids.isEmpty else { return nil }
        return Set(ids)
    }

    /// Pure transition seam: a row whose move was refused is no longer hidden.
    nonisolated static func apply(
        _ refusedIds: Set<String>,
        dismissedMessages: inout Set<String>,
        swipeFadingMessages: inout Set<String>
    ) {
        dismissedMessages.subtract(refusedIds)
        swipeFadingMessages.subtract(refusedIds)
    }
}

struct InboxView: View {
    let title: String
    let folders: [Folder]
    let selection: MailboxSelection
    /// Holder wrapping the `@Observable InboxViewModel` so we can use
    /// `@StateObject` to get Apple's `@autoclosure @escaping`-based
    /// one-time-only initialization. Plain `@State(initialValue: InboxViewModel(...))`
    /// eagerly builds a new VM on every parent re-render — source of the
    /// phantom-VM / rapid-nav stuck-state bug. See `InboxViewModelHolder`.
    @StateObject private var holder: InboxViewModelHolder
    /// Computed shim so existing `viewModel.X` / `$viewModel.X` syntax keeps
    /// working inside `body`. `$vm.X` bindings are obtained via `@Bindable var
    /// vm = viewModel` at the top of `body`.
    private var viewModel: InboxViewModel { holder.vm }
    @State private var moveMessageId: String?
    /// Set when the user taps Move on a collapsed thread row — moves every member
    /// as one grouped action (single undo entry), mirroring archive/delete-thread.
    @State private var moveThreadGroup: ThreadGroup?
    /// The folder-reset stamp of the row the open Move or label sheet was
    /// opened on (ADR-IOS-115): the stamp the list read with that row. Those
    /// sheets outlive a list reload, so their gestures run under this, never
    /// under the list's later stamp. Set only by `openMoveSheet` and
    /// `openLabelSheet`.
    @State private var sheetStamp: UInt64 = 0
    @State private var chatExpanded = false
    /// The tutorial coach card's height: the list and the expanded chat keep
    /// clear of it.
    @State private var tutorialCardHeight: CGFloat = 0
    @State private var chatInputFocused = false
    @State private var chatWorking = false
    @State private var showSearch = false
    @State private var agentCompose: AgentToolRouter.ComposeRequest?
    @State private var sideButtonsReady = true
    @Binding var selectedMessageId: String?
    /// The email the Reply tag opened in the chat, whose AI Suggestion's card opens once it is ready
    /// (`ChatReplyStart`); held by `MailNavigationView` beside the selection.
    @Binding var replyStartId: String?
    /// Real navigation-stack push target for PROGRAMMATIC opens (chat
    /// email-pill taps only). Decoupled from `selectedMessageId` / this
    /// view's `List(selection:)` binding — a pill-opened message id is often
    /// NOT any row in this list (Sent/Archive/All-Mail), and writing a
    /// foreign value into `selectedMessageId` gets reconciled away by
    /// SwiftUI during a concurrent List re-render (e.g. the chat-collapse
    /// spring animation here), silently revoking the open. See the
    /// `pushedMessageId` doc comment on `MailNavigationView` for full
    /// rationale + on-device evidence. Bound through from `MailNavigationView`
    /// via `MailContentColumn` → `InboxColumnResolver`. This view never opens an email through it
    /// (`MailNavigationView` hears the pill's tap): it writes only nil, with an email it opens itself.
    @Binding var pushedMessageId: String?
    /// An email this inbox opens shows beside it, not over it: the split view is expanded (regular
    /// width, such as a Plus or Pro Max iPhone in landscape). `MailNavigationView` sets it from
    /// its own size class, read outside the split view's columns.
    let emailsOpenBeside: Bool
    /// The account page a warning's link opens is pushed on this navigation.
    let accountPushed: Bool
    /// A page the selected email opened covers that email.
    let emailCovered: Bool
    @Environment(NavigationStore.self) private var navigationStore
    @Environment(\.hasTabMailSession) private var hasTabMailSession
    /// Hides the trial-ended row's Feedback button once an answer was sent.
    @AppStorage(TrialFeedback.sentKey) private var trialFeedbackSent = false
    // Read sync-status env at struct level so InboxView's body re-runs on any
    // change — needed so the `.toolbar { ... }` content closure re-invokes and
    // the UIKit navigation bar picks up the refreshed subtitle. Reading these
    // inside the ToolbarItem-hosted subview doesn't invalidate reliably.
    @Environment(\.syncPhase) private var syncPhaseEnv
    @Environment(\.lastSync) private var lastSyncEnv
    @Environment(\.syncFailed) private var syncFailedEnv
    @Environment(\.syncNow) private var syncNowEnv

    private var isInboxView: Bool { folders.contains { $0.role == .inbox } }
    /// A new email asked for by a contact pill or a `mailto:` link while the list is on top: today's
    /// compose or the new email's chat, decided as it arrives (`ChatNewEmailCover`).
    @State private var newEmailCover: ChatNewEmailCover?
    /// Where the list reports `isAnyListPresentation` for the detail column beside it (iPad).
    @Environment(\.listPresentationWriter) private var listPresentationWriter

    /// A sheet or cover the list itself has up (Search included). The list then takes no new-email
    /// request: what is up is not replaced, and a second presentation from the list would not show.
    private var isAnyListPresentation: Bool {
        newEmailCover != nil
            || showSearch
            || viewModel.showCompose
            || replyMessage != nil
            || draftOpen != nil
            || agentCompose != nil
            || moveMessageId != nil
            || moveThreadGroup != nil
            || labelMenuMessage != nil
            || showLabelFilterPicker
    }
    /// The inbox is on screen as its navigation says: no email, new email's chat or account page is
    /// pushed over it. Its pill takes the inbox chat's compose cards only then (ADR-IOS-053 Phase 2).
    /// Read from the navigation's own state (the pushed-email bindings, `newEmail`, `accountPushed`),
    /// not the page's appearance callbacks, which fire a disappear right after the page appears in the
    /// collapsed split view and none when an email is pushed (ADR-IOS-054). In the expanded split view
    /// each of them shows beside the inbox, so the inbox stays on screen.
    private var composeHostShown: Bool {
        emailsOpenBeside
            || (selectedMessageId == nil && pushedMessageId == nil && newEmail == nil && !accountPushed)
    }
    /// One of the inbox's own sheets, covers or alerts is up: its pill takes no compose card until
    /// it closes, so a card never opens under it.
    private var isAnyPresentation: Bool {
        showSearch || labelMenuMessage != nil || showLabelFilterPicker
            || moveMessageId != nil || moveThreadGroup != nil
            || replyMessage != nil || draftOpen != nil || agentCompose != nil
            || newEmailCover != nil || viewModel.showCompose || showUndoAlert
    }

    init(title: String, folders: [Folder], selection: MailboxSelection, selectedMessageId: Binding<String?>, pushedMessageId: Binding<String?>,
         replyStartId: Binding<String?> = .constant(nil), emailsOpenBeside: Bool = false, accountPushed: Bool = false,
         emailCovered: Bool = false) {
        self.title = title
        self.folders = folders
        self.selection = selection
        self._selectedMessageId = selectedMessageId
        self._pushedMessageId = pushedMessageId
        self._replyStartId = replyStartId
        self.emailsOpenBeside = emailsOpenBeside
        self.accountPushed = accountPushed
        self.emailCovered = emailCovered
        // StateObject(wrappedValue:) is @autoclosure @escaping — the holder
        // (and its inner InboxViewModel) is constructed EXACTLY ONCE per
        // InboxView lifetime, even if the parent re-renders many times.
        self._holder = StateObject(wrappedValue: InboxViewModelHolder(folders: folders, selection: selection))
    }

    /// True when viewing a user-authored folder (Drafts, Sent). Row displays
    /// the recipient instead of the sender — the sender is always the user.
    private var isUserAuthoredFolder: Bool {
        switch selection {
        case .unified(let role):
            return role == .drafts || role == .sent
        case .folder(let f):
            return f.role == .drafts || f.role == .sent
        default:
            return false
        }
    }

    /// True when the current folder is the Drafts folder. Tapping a row here
    /// should open ComposeView as a modal (fullScreenCover from below) instead
    /// of pushing MessageDetailView into the detail pane. Pushing causes the
    /// iPhone-compact NavigationSplitView slide-in-from-right glitch and
    /// inconsistent UX vs. every other compose entry point (Reply, Forward,
    /// new compose — all fullScreenCover).
    private var isDraftsContext: Bool {
        switch selection {
        case .unified(let role):
            return role == .drafts
        case .folder(let f):
            return f.role == .drafts
        default:
            return false
        }
    }

    /// Trash/archive folder contexts: the same-role swipe button stays VISIBLE
    /// but renders grayed out; tapping it no-ops (guards in the handlers) and
    /// just closes the swipe-reveal menu. The Trash button must additionally
    /// drop its `.destructive` role in trash contexts: SwiftUI plays its
    /// automatic row-removal animation for destructive buttons when activated
    /// even if the action body does nothing — in the Trash view this yanked
    /// the row and snapped it back, leaving ghost selection/expansion
    /// artifacts (2026-06-09 report). Archive never showed it because its
    /// button carries no destructive role.
    private var isTrashContext: Bool {
        switch selection {
        case .unified(let role):
            return role == .trash
        case .folder(let f):
            return f.role == .trash
        default:
            return false
        }
    }

    private var isArchiveContext: Bool {
        switch selection {
        case .unified(let role):
            return role == .archive
        case .folder(let f):
            return f.role == .archive
        default:
            return false
        }
    }

    /// Ordinary Archive and Move are invalid while viewing Drafts. A draft's
    /// editable provider identity depends on remaining in its Drafts-role
    /// folder; Delete stays available through the established draft pipeline.
    private var archiveSwipeIsInert: Bool { isArchiveContext || isDraftsContext }
    private var moveSwipeIsInert: Bool { isDraftsContext }

    /// Disabled-look background tint for a same-role no-op swipe button.
    private var disabledSwipeTint: Color { Color(.systemGray3) }

    /// Label for a same-role no-op swipe button. Swipe actions force white
    /// symbol rendering and ignore `foregroundStyle` on the label (verified on
    /// device 2026-06-09), so the disabled gray must be baked into the image
    /// itself via `withTintColor(_:renderingMode: .alwaysOriginal)` — the one
    /// rendering path the system can't re-tint. Force-unwrap: the symbol names
    /// are compile-time constants; a typo should fail loudly.
    private func disabledSwipeLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(uiImage: UIImage(systemName: systemImage)!
                .withTintColor(.systemGray, renderingMode: .alwaysOriginal))
        }
    }

    /// Wraps `$selectedMessageId` so a tap inside the Drafts folder is
    /// redirected to `draftOpen` (which drives a fullScreenCover),
    /// leaving `selectedMessageId` nil so the detail pane does NOT push.
    private var listSelectionBinding: Binding<String?> {
        Binding(
            get: { selectedMessageId },
            set: { newValue in
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[DetailRender] listSelectionBinding.set \(String(describing: selectedMessageId?.prefix(40))) -> \(String(describing: newValue?.prefix(40)))")
                }
                if let newId = newValue, isDraftsContext {
                    // Capture the header VALUE at tap time. The cover content must
                    // NOT re-fetch by header id: pushing a draft rekeys its header
                    // (DraftStore.pushDraftToServer migration) and the next Drafts
                    // sync stale-deletes the old row — an id-keyed re-fetch inside
                    // the cover then returns nil and the presented cover renders
                    // empty (solid black, 2026-07-08 bug).
                    if let header = try? AppDatabase.dbPool.read({ db in
                        try MessageHeader.fetchOne(db, key: newId)
                    }) {
                        draftOpen = DraftOpenRequest(source: .header(header))
                    } else if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[DetailRender] drafts tap: header already gone, not presenting id=\(newId.prefix(40))")
                    }
                } else if let newId = newValue, newId != selectedMessageId, ChatViewConfig.opensInChat {
                    // The chat slides in once it is read (ios#1757): the row keeps its selected
                    // look meanwhile, and a later tap drops this one.
                    ChatOpenPreparation.shared.open(newId) { showEmail(newId) }
                } else if let newId = newValue {
                    showEmail(newId)
                } else {
                    ChatOpenPreparation.shared.cancel()
                    selectedMessageId = nil
                }
            }
        )
    }

    /// Opens an email of this list, or shows it again: nothing stays pushed over it, also when it is
    /// the selection already and a linked email covers it.
    private func showEmail(_ id: String) {
        pushedMessageId = nil
        selectedMessageId = id
    }

    /// The row shows as selected: its email is open, or its chat is being read to open
    /// (`ChatOpenPreparation`).
    private func showsSelected(_ id: String) -> Bool {
        selectedMessageId == id || ChatOpenPreparation.shared.pendingId == id
    }

    /// What is presented over the list, whoever presented it, asked at a shake.
    @State private var presentedOver = PresentedOverScreen()
    @State private var showUndoAlert = false
    @State private var undoAlertActionID: UUID?
    @State private var undoAlertLabel = "Undo last action?"
    @State private var undoAlertStackCount = 0
    /// Reply-all compose target. Holds a VALUE copy of the header captured at
    /// action time (same rule as `draftOpen`): the row can be deleted
    /// or UID-rekeyed by sync while the reply compose is open, so the cover
    /// content must never re-fetch it.
    @State private var replyMessage: MessageHeader?
    @State private var dismissedMessages: Set<String> = []
    @State private var swipeFadingMessages: Set<String> = []
    @State private var labelMenuMessage: MessageSnapshot?
    @State private var showLabelFilterPicker = false
    @State private var showFilterBar = false
    @State private var agentToast: AgentToastPayload?
    @State private var agentToastDismiss: Task<Void, Never>?
    /// Non-blocking "draft wasn't deleted" notice (#147). Own state rather than
    /// `agentToast` because tapping the agent toast deep-links into chat; this one
    /// only dismisses.
    @State private var draftRefusalNotice: String?
    @State private var draftRefusalNoticeDismiss: Task<Void, Never>?
    /// A saved draft to open. Setting this presents its compose as a
    /// fullScreenCover at once (matching every other compose entry point) instead
    /// of pushing MessageDetailView via `selectedMessageId`; the cover prepares
    /// the draft behind a spinner (#326). Its source holds a VALUE copy of the
    /// tapped header: the header row itself may be rekeyed/deleted by draft-push
    /// migration + Drafts sync while compose is open, so the presentation must
    /// never depend on re-fetching it.
    @State private var draftOpen: DraftOpenRequest?
    /// A new email the compose button started as a chat (chat view on): pushed on the inbox's
    /// navigation, with its own Back.
    @State private var newEmail: ChatNewThreadModel?
    private var archiveOldEmailsTip = ArchiveOldEmailsTip()
    private var enableInboxPushTip = EnableInboxPushTip()
    private var undoService: UndoService { UndoService.shared }
    var body: some View {
        // @Bindable creates property-wrapper-style bindings to the inner
        // @Observable's properties. Required so `$vm.filterUnread` etc. work
        // for child views that take `Binding<T>`. Since the inner VM is
        // always non-nil (holder is @StateObject = eager-once init), this
        // is a simple shadow, not an optional unwrap.
        @Bindable var vm = viewModel
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                // Per-account "sign in again" banners, read from the one signal
                // (`authFailedAccounts`) a refused or missing sign-in raises. Inbox only.
                if isInboxView {
                    ForEach(SignInAgainBanner.accounts(
                        failed: AccountManagerState.shared.authFailedAccounts,
                        in: navigationStore.accounts
                    )) { account in
                        SignInAgainBanner(emailAddress: account.emailAddress) {
                            NotificationCenter.default.post(name: .navigateToSettings, object: nil)
                        }
                    }
                }

                // Only fixed lines reach this banner (`InboxErrorBanner`).
                if let bannerText = viewModel.error ?? AccountManagerState.shared.syncErrorBanner {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(bannerText)
                            .font(.caption)
                        Spacer()
                        Button {
                            viewModel.error = nil
                            AccountManagerState.shared.syncErrorBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    // Tint the row only, not the bars above it.
                    .background(Theme.errorBg, ignoresSafeAreaEdges: [])
                    .foregroundStyle(Theme.errorFg)
                }

                // Calendar changes that failed after their chat turn ended, one banner
                // each, until dismissed (`LateCalendarFailureStore`); email changes the
                // mail server refused for good, one banner per account
                // (`RefusedMailChangeStore`, ios#946). Inbox only.
                if isInboxView {
                    ForEach(RefusedMailChangeBanner.shown(RefusedMailChangeStore.shared.accounts,
                                                         accounts: navigationStore.accounts)) { shown in
                        RefusedMailChangeBanner(entry: shown.entry, email: shown.email) {
                            RefusedMailChangeStore.shared.dismiss(shown.entry)
                        }
                    }
                    ForEach(LateCalendarFailureStore.shared.failures) { failure in
                        LateCalendarFailureBanner(
                            failure: failure,
                            onDismiss: { Task { await LateCalendarFailureStore.shared.dismiss(failure) } },
                            onExport: { try LateCalendarFailureStore.shared.exportFiles(of: failure) })
                    }
                    // Calendar changes still queued for a reason the user can act on (a full
                    // mailbox, #865), one banner each, until the change is made.
                    ForEach(LateCalendarFailureStore.shared.waiting) { change in
                        WaitingCalendarChangeBanner(change: change)
                    }
                }

                // Usage-throttle banner — surfaces when background AI
                // processing is being throttled (monthly budget exhausted /
                // BYOK on the shared queue). Subtle, non-dismissible; tapping
                // routes to the relevant upgrade/setup screen. Inbox only.
                // Reading the @Observable store directly re-renders on change
                // (same pattern as DemoModeStore.shared below).
                if isInboxView, let throttleKind = UsageThrottleStore.shared.banner {
                    UsageThrottleBanner(kind: throttleKind) {
                        switch throttleKind {
                        case .upgradeToPro:
                            NotificationCenter.default.post(name: .navigateToPlanPicker, object: nil)
                        case .configureKeys:
                            NotificationCenter.default.post(name: .navigateToAIProvider, object: nil)
                        }
                    }
                }

                if let trialReminder = InboxTrialReminder.text(
                    for: UsageThrottleStore.shared.trialState,
                    isInbox: isInboxView,
                    isSignedIn: hasTabMailSession,
                    isDemo: DemoModeStore.shared.isActive
                ) {
                    InboxTrialReminder(text: trialReminder)
                } else if let trialEnded = InboxTrialReminder.endedText(
                    for: UsageThrottleStore.shared.trialState,
                    isInbox: isInboxView,
                    isSignedIn: hasTabMailSession,
                    isDemo: DemoModeStore.shared.isActive
                ) {
                    InboxTrialReminder(
                        text: trialEnded,
                        onFeedback: TrialFeedback.offersFeedback(sent: trialFeedbackSent)
                            ? { TrialFeedbackPresentation.shared.open() } : nil
                    )
                }

                if isInboxView {
                    TipView(archiveOldEmailsTip)
                        .padding(.horizontal)
                    // Inbox push is a real-account feature with no meaning in
                    // demo mode (no real push registration). Suppress the tip
                    // there — otherwise it shows over the demo inbox AND burns
                    // its single MaxDisplayCount(1) before the user ever has a
                    // real inbox where the tip is actionable.
                    if !DemoModeStore.shared.isActive {
                        TipView(enableInboxPushTip) { action in
                            if action.id == EnableInboxPushTip.openSettingsActionId {
                                enableInboxPushTip.invalidate(reason: .actionPerformed)
                                NotificationCenter.default.post(name: .navigateToSettings, object: nil)
                            }
                        }
                        .padding(.horizontal)
                    }
                    // Room for the tutorial's coach card, which floats over
                    // the top of the inbox (overlay below): the list starts
                    // under it and never hides the row it points at.
                    if TutorialCoordinator.shared.isRunning {
                        Color.clear.frame(height: tutorialCardHeight)
                    }
                }

                Group {
                    switch viewModel.mode {
                    case .normal:
                        ScrollViewReader { proxy in
                            normalListView
                                .modifier(TutorialInboxScroll(proxy: proxy, groups: viewModel.displayGroups))
                                .onScrollGeometryChange(for: Int.self) { Int($0.contentOffset.y) } action: { _, y in
                                    guard TutorialCoordinator.shared.isRunning else { return }
                                    BackgroundSyncLogger.logDebug("[TutScroll] offset=\(y)")
                                }
                        }
                        .transition(.blurReplace)
                    case .triage:
                        triageView
                            .transition(.blurReplace)
                    }
                }
            }
            .overlay {
                // Dimming scrim — blocks all touches behind the expanded chat pill.
                // Tapping the scrim closes the pill. The pill itself is in a higher
                // Z-layer (separate ZStack child) so its elements remain interactive.
                if chatExpanded {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                chatExpanded = false
                            }
                        }
                        .transition(.opacity)
                }
            }

            // Hit shield: absorbs stray taps in the bottom band so they don't
            // fall through to the list. Sits below the bar/toasts in Z, so
            // buttons, filter chips, "mark all as read", and toasts stay tappable.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 130)
                .contentShape(Rectangle())
                .onTapGesture { }
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in })
                .padding(.bottom, -40)
                .ignoresSafeArea()

            // Bottom bar + filter chips + mark all as read
            VStack(spacing: 8) {
                // Mark all as read (when unread filter active)
                if viewModel.filterUnread && !chatExpanded && sideButtonsReady && !viewModel.loadedMessages.isEmpty {
                    Button {
                        viewModel.markAllAsRead()
                    } label: {
                        Label("Mark all as read", systemImage: "envelope.open")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .contentShape(Capsule())
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Filter chip bar (when visible)
                if showFilterBar && !chatExpanded && sideButtonsReady {
                    FilterChipBar(
                        filterUnread: $vm.filterUnread,
                        filterLabelIds: $vm.filterLabelIds,
                        accountId: folders.first?.accountId ?? "",
                        onFilterChanged: {
                            viewModel.expandedThreads.removeAll()
                            viewModel.resetMessages()
                        },
                        onOpenLabelPicker: {
                            showLabelFilterPicker = true
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                HStack(spacing: 12) {
                if !chatExpanded && sideButtonsReady {
                    // Filter icon — tap to toggle filter bar
                    Button {
                        if showFilterBar {
                            // Hide bar and clear all filters
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                showFilterBar = false
                            }
                            viewModel.clearFilters()
                        } else {
                            // Show bar and activate unread filter
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                showFilterBar = true
                                viewModel.filterUnread = true
                            }
                            viewModel.expandedThreads.removeAll()
                            viewModel.resetMessages()
                        }
                    } label: {
                        Image(systemName: showFilterBar ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(.title3)
                            .fontWeight(.medium)
                            .foregroundStyle(showFilterBar ? Theme.accent : .primary)
                            .frame(width: 56, height: 56)
                            .contentShape(Circle())
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .tutorialLockedNavigation()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Chat pill hidden when demo + AI off.
                if !DemoModeStore.shared.hidesAIContent {
                    DynamicIslandChat(isExpanded: $chatExpanded, isInputFocused: $chatInputFocused, isWorking: $chatWorking, onAgentReply: { text in
                        showAgentToast(text, sessionKey: "inbox")
                    }, onAgentCompose: { req in
                        guard let req = AgentToolRouter.shared.opening(req, accounts: navigationStore.accounts) else { return }
                        agentCompose = req
                    },
                    composeHostCovered: isAnyPresentation, composeHostShown: composeHostShown)
                }

                if !chatExpanded && sideButtonsReady {
                    Button {
                        showSearch = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.title3)
                            .fontWeight(.medium)
                            .foregroundStyle(.primary)
                            .frame(width: 56, height: 56)
                            .contentShape(Circle())
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .tutorialLockedNavigation()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, chatExpanded ? 8 : 34)
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: chatExpanded)
            }
            // Compact undo chip (below the bottom bar pills)
            if undoService.showToast, let action = undoService.currentAction {
                HStack(spacing: 8) {
                    Text(undoService.undoStack.count > 1 ? "\(action.label) (\(undoService.undoStack.count))" : action.label)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                    Button("Undo") {
                        let actionID = action.id
                        Task {
                            await undoService.undo(
                                expectedActionID: actionID,
                                source: .compactToast)
                        }
                    }
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(Palette.archive)
                    Button {
                        undoService.dismissToast()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(Color(hex: 0x323232))
                        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                )
                // A new action is a new undo offer, not an update to the old
                // button. Without explicit identity SwiftUI can reuse the
                // transitioning control and retarget an already-recognized
                // touch to the newly pushed action.
                .id(action.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, ToastPlacementConfig.bottomPadding)
                .ignoresSafeArea(.container, edges: .bottom)
            }
            // Agent reply toast — tapping deep-links to the relevant chat
            if let toast = agentToast {
                Button {
                    let payload = toast
                    dismissAgentToast()
                    handleAgentToastTap(payload)
                } label: {
                    InboxNoticeCapsule(icon: "wand.and.stars", text: toast.text)
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, ToastPlacementConfig.bottomPadding)
                .ignoresSafeArea(.container, edges: .bottom)
            }
            // Refused Drafts deletion notice (#147) — same presentation as the
            // agent toast; tapping only dismisses.
            if let notice = draftRefusalNotice {
                Button {
                    dismissDraftRefusalNotice()
                } label: {
                    InboxNoticeCapsule(icon: "exclamationmark.circle", text: notice)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("draft-delete-refused-notice")
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, ToastPlacementConfig.bottomPadding)
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        .background(Color(.systemBackground))
        .overlay(alignment: .top) {
            // Guided tutorial: one coach card pinned to the top of the inbox.
            // The open chat covers it (owner 2026-10-25: the chat needs the
            // height); the chat's own rings show the way meanwhile.
            if TutorialCoordinator.shared.isRunning && !chatExpanded {
                TutorialCoachView(host: .inbox)
                    .padding(.vertical, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        BackgroundSyncLogger.logDebug("[TutScroll] cardHeight=\(Int($0))")
                        tutorialCardHeight = $0
                    }
            }
        }
        .dismissKeyboardOnTap()
        .onSignal(.emailPillTapped) { notification in
            guard let realId = notification.userInfo?["realId"] as? String else { return }
            // Only collapse the chat: MailNavigationView's handler, mounted on every screen, opens it.
            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                chatExpanded = false
            }
            BackgroundSyncLogger.logDebug("[DynamicIslandChat] Email pill Open Email: navigating to \(realId.prefix(30))")
        }
        .modifier(CollapseChatOnNavigateModifier(chatExpanded: $chatExpanded))
        .onSignal(.contactPillComposeTapped) { notification in
            // One screen takes each request, the one on top: an email opened over the list, by a
            // row (`selectedMessageId`) or an email pill (`pushedMessageId`), takes it itself, its
            // chat or its email screen, and so does an email opened in Search. While the new email its
            // compose button pushed is open (`newEmail`), or with a sheet or cover of its own up
            // (`isAnyListPresentation`), the list takes none. A link from another app is then the
            // root's to open (`PendingMailtoStore`): over the pushed new email, which keeps all it has,
            // and after a sheet or cover has closed.
            // Nor while a compose, a draft or a preview is up anywhere (`composeOrPreviewIsUp`).
            guard selectedMessageId == nil, pushedMessageId == nil, newEmail == nil, !isAnyListPresentation,
                  !ChatNewEmailCover.composeOrPreviewIsUp else { return }
            guard let request = ChatNewEmailCover.request(from: notification) else { return }
            openNewEmail(request)
        }
        .fullScreenCover(item: $newEmailCover) { ChatNewEmailCoverView(cover: $0) }
        // The detail column beside the list is behind whatever the list has up. Written only as
        // that changes, never on disappearing: a screen pushed over the list while Search is up
        // (a notification tap, an email pill in Search's email) hides the list, not its Search.
        .onChange(of: isAnyListPresentation, initial: true) { _, up in listPresentationWriter?.isUp = up }
        .toolbarVisibility(chatExpanded && chatInputFocused ? .hidden : .automatic, for: .navigationBar)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // Guided tutorial: no way out to the folders while it runs.
        .navigationBarBackButtonHidden(TutorialCoordinator.shared.isRunning)
        // Toolbar items are wrapped in a .transaction { $0.disablesAnimations
        // = true } inside each ToolbarItem's content view. This is a scoped
        // workaround for a known SwiftUI bug where NavigationSplitView's
        // identity-change-driven view reconstruction fires toolbar-item entry
        // animations on every folder switch. Under rapid nav, those animations
        // get interrupted mid-flight and stick at their first few frames,
        // producing "elongated / half-visible" top-bar buttons. The transaction
        // suppresses the nav-transition-triggered entry animation without
        // affecting the list's `.transition(.blurReplace)` (lives above this
        // scope) or any `withAnimation { }` the buttons themselves invoke
        // (explicit user-triggered animations override the transaction).
        // Refs:
        //   - https://developer.apple.com/forums/thread/728132 (Apple-acknowledged bug)
        //   - https://developer.apple.com/documentation/swiftui/transaction/disablesanimations
        //   - https://www.avanderlee.com/swiftui/disable-animations-transactions/
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(alignment: .leading, spacing: 0) {
                    // DIAGNOSTIC: traces every invocation of the principal
                    // toolbar content closure. If UIKit renders the nav bar
                    // during a stuck state, this log fires each time SwiftUI
                    // hands a toolbar view to UIKit — independent signal from
                    // `normalListView body eval` which sits in the main body
                    // and may be gated/suppressed separately.
                    let _ = BackgroundSyncLogger.logInbox("[\(viewModel.instanceTag)] toolbar.principal eval title=\(title)")
                    Text(title)
                    SyncStatusSubtitle(phase: syncPhaseEnv, last: lastSyncEnv, failed: syncFailedEnv, now: syncNowEnv)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if chatExpanded {
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                            chatExpanded = false
                        }
                    }
                }
                .transaction { $0.disablesAnimations = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    collapseChat()
                    withAnimation(.easeInOut(duration: 0.3)) {
                        viewModel.mode = viewModel.mode == .normal ? .triage : .normal
                    }
                    viewModel.expandedThreads.removeAll()
                    viewModel.resetMessages()
                } label: {
                    Image(systemName: viewModel.mode == .normal ? "rectangle.stack" : "list.bullet")
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(viewModel.mode == .normal ? "Switch to triage" : "Switch to list")
                .tutorialLockedNavigation()
                .popoverTip(TriageModeTip(), arrowEdge: .top)
                .transaction { $0.disablesAnimations = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ComposeToolbarButton(onNewCompose: {
                    collapseChat()
                    startNewEmail()
                })
                .tutorialLockedNavigation()
                .transaction { $0.disablesAnimations = true }
            }
        }
        .fullScreenCover(isPresented: $vm.showCompose) {
            ComposeView(account: viewModel.primaryAccount)
        }
        .navigationDestination(item: $newEmail) { model in
            ChatNewThreadView(model: model)
        }
        .sheet(isPresented: Binding(
            get: { moveMessageId != nil || moveThreadGroup != nil },
            set: { if !$0 { moveMessageId = nil; moveThreadGroup = nil } }
        )) {
            moveSheetContent
        }
        .fullScreenCover(item: $replyMessage) { message in
            replyAllComposeView(for: message)
        }
        .fullScreenCover(item: $draftOpen) { open in
            DraftComposePresenter(source: open.source)
        }
        // The inbox chat's own compose cards, taken by its pill (ADR-IOS-053 Phase 2).
        .fullScreenCover(item: $agentCompose) { req in
            // The card opens from the account `opening` checked as the card was taken
            // (`ComposeRequest.openingAccount`): a new email's, the one the tool signed its body as.
            req.composeView(account: req.openingAccount, onOutcome: req.onOutcome)
        }
        .onSignal(.agentSessionDidFinish) { notification in
            guard let sessionKey = notification.userInfo?["sessionKey"] as? String else { return }
            if let response = ActiveAgentTracker.shared.consumePendingResponse(sessionKey) {
                showAgentToast(response, sessionKey: sessionKey)
            }
        }
        // Search can open a chat, and so a bubble's Undo: its outcome is presented at the top level.
        .chatModalSheet(isPresented: $showSearch) {
            SearchView(folders: folders, scopeTitle: title)
        }
        .sheet(item: $labelMenuMessage) { message in
            UserLabelMenuView(messageSnapshot: message, resetStamp: sheetStamp)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showLabelFilterPicker) {
            LabelFilterPickerView(
                selectedLabelIds: $vm.filterLabelIds,
                accountId: folders.first?.accountId ?? "",
                onChanged: {
                    viewModel.expandedThreads.removeAll()
                    viewModel.resetMessages()
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .trialFeedbackAutoOpen(isInbox: isInboxView)
        // The list's folders follow the database alone: the view model's folder ValueObservation
        // (`startFolderObservation`) and the reload's self-heal, both asynchronous. A SwiftUI
        // `.onChange` of the sidebar's folder set used to call `updateFolders` too, and SwiftUI can
        // run a pending `.onChange` synchronously inside an observed write: inside a reload's diff,
        // that reset replaced the list mid-diff and its removal pass trapped (ios#1935).
        .onSignal(.messageDismissedFromDetail) { notification in
            if let messageId = notification.object as? String {
                // `dismissMessage()`'s MOVE caller (`MessageDetailView.handleMove`) can
                // name a destination THIS list renders — Archive → Inbox from a
                // search-opened detail view — and a dismissal then hides a row that is
                // still a legitimate member of the list. There is no un-dismiss path for
                // a row that simply came back, so it stayed invisible for the life of
                // this `@State`; exit-and-re-enter was the only recovery.
                let destinationFolderId = notification.userInfo?[
                    MessageDetailView.dismissDestinationFolderIdKey] as? String
                if let destinationFolderId, viewModel.displaysFolder(destinationFolderId) {
                    BackgroundSyncLogger.logInbox(
                        "[NoOpGuard] messageDismissedFromDetail suppressed — destination \(destinationFolderId) is a displayed folder: \(messageId)")
                    return
                }
                withAnimation(.easeIn(duration: 0.25)) {
                    _ = dismissedMessages.insert(messageId)
                }
            }
        }
        // ADR-IOS-049: render NSE-staged mail IN-MEMORY before the merge's durable
        // write. Extracted to a ViewModifier so the (already-heavy) body's modifier
        // chain stays under the SwiftUI type-checker's complexity limit.
        .modifier(StagedRowsReceiver(viewModel: viewModel))
        .onSignal(.messagesUndone) { notification in
            if let ids = notification.object as? [String] {
                BackgroundSyncLogger.logDebug("[MoveTrace] InboxView.messagesUndone — ids=\(ids) dismissedMessages=\(dismissedMessages)")
                let missing = ids.filter { id in !viewModel.loadedMessages.contains { $0.id == id } }
                BackgroundSyncLogger.logDebug("[MoveTrace] InboxView.messagesUndone — missing from loadedMessages=\(missing.count) loadedCount=\(viewModel.loadedMessages.count)")
                // Single animation transaction: insert missing messages first,
                // then un-dismiss — SwiftUI sees an incremental list change.
                withAnimation(.easeOut(duration: 0.35)) {
                    if !missing.isEmpty {
                        viewModel.insertUndoneMessages(missing)
                    }
                    for id in ids {
                        dismissedMessages.remove(id)
                        swipeFadingMessages.remove(id)
                    }
                }
            }
        }
        .modifier(HeaderRekeyReceiver(
            dismissedMessages: $dismissedMessages,
            swipeFadingMessages: $swipeFadingMessages,
            selectedMessageId: $selectedMessageId,
            emailCovered: emailCovered))
        .modifier(MoveRefusalReceiver(
            dismissedMessages: $dismissedMessages,
            swipeFadingMessages: $swipeFadingMessages))
        .onDisappear {
            // The list went away while a chat was read to open: that open is dropped (ios#1757).
            ChatOpenPreparation.shared.cancel()
            let detailPushed: Bool = selectedMessageId != nil || pushedMessageId != nil
            BackgroundSyncLogger.logInbox("[\(viewModel.instanceTag)] InboxView.onDisappear sideButtonsReady=\(sideButtonsReady) chatExpanded=\(chatExpanded) selection=\(String(describing: selection)) detailPushed=\(detailPushed)")
            // Only hide the side buttons when a detail view is actually being
            // pushed over this (still-alive) view — identifiable by a non-nil
            // selectedMessageId / pushedMessageId at disappear time. The
            // collapsed-split-view push transition fires one SPURIOUS
            // onDisappear on the freshly-appeared page with no re-appear
            // (ADR-IOS-054 amendment; on-device 2026-07-09: every sidebar →
            // inbox entry logs onAppear → listDidAppear → onDisappear in the
            // same runloop while the view stays visible and keeps evaluating
            // body). An unconditional hide here stranded sideButtonsReady=false
            // until the next real pop-back onAppear. Skipping the hide on the
            // remaining non-detail disappears is harmless: a sidebar return
            // DESTROYS this view (fresh @State on next entry), and a
            // pushedShowsAccount cover hides the buttons by covering them.
            if detailPushed {
                sideButtonsReady = false
                chatExpanded = false
            }
            viewModel.listDidDisappear()
        }
        .onAppear {
            BackgroundSyncLogger.logInbox("[\(viewModel.instanceTag)] InboxView.onAppear sideButtonsReady=\(sideButtonsReady) selection=\(String(describing: selection)) hasLoaded=\(viewModel.hasLoadedInitialPage) loadedCount=\(viewModel.loadedMessages.count) folders=\(viewModel.folders.count)")
            // start() registers observers + folder VO, idempotent. Only the VM
            // SwiftUI actually appearance-hooks reaches this — phantom VMs
            // created by SwiftUI's eager @State(initialValue:) evaluation on
            // parent re-renders never get onAppear and therefore never set up
            // observers/VO. See InboxViewModel.init + start() for context.
            viewModel.start()
            // loadInitialPage already ran in VM init — this call is a no-op
            // guard via hasLoadedInitialPage. Kept defensively in case a future
            // refactor moves loadInitialPage out of init.
            viewModel.loadInitialPage()
            viewModel.startSync()
            if isInboxView {
                Task { await viewModel.checkLargeInbox() }
                // Read the failed calendar changes from the database, so the banners
                // come back after a relaunch.
                Task { await LateCalendarFailureStore.shared.reload() }
                // Refresh push-enabled parameter so the tip's display rule
                // reflects the current UserDefaults value. Written here (not
                // @AppStorage) to keep the tip gate centralized — the Settings
                // toggle's onChange also pushes the new value.
                EnableInboxPushTip.pushEnabled = UserDefaults.standard.bool(forKey: PushConfig.pushNotificationsEnabledKey)
            }
            Task { await SwipeActionsTip.inboxVisitCount.donate() }

            viewModel.listDidAppear()
            if !sideButtonsReady {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8).delay(0.15)) {
                    sideButtonsReady = true
                }
            }
            // Check for agent responses that arrived while this view was offscreen.
            // The `.onReceive(… .agentSessionDidFinish)` subscription above is torn
            // down when this view leaves the hierarchy, so notifications fired while
            // offscreen are missed. Pending responses are stored in
            // `ActiveAgentTracker` and consumed here on reappear.
            // (⚠ This cited `.task { observeAgentFinish() }` until R17-5. No such
            // symbol has ever existed — `rg 'observeAgentFinish'` returned exactly
            // two hits, this comment and the one in `DynamicIslandChatButton` that
            // pointed back at it. `MIS-009` / `MIS-010`.)
            if let response = ActiveAgentTracker.shared.consumePendingResponse("inbox") {
                showAgentToast(response, sessionKey: "inbox")
            }
        }
        .onSignal(.proactiveNotificationTapped) { notification in
            // Task result deep link — expand chat pill and navigate to the task session
            if notification.userInfo?["expandChat"] as? Bool == true {
                let session = ChatPillState.shared.session(for: "inbox")
                // Force session reload from GRDB
                session.hasLoadedHistory = false

                // If a specific session was specified (task result), navigate to it after load
                if let sessionId = notification.userInfo?["cronHash"] as? String ?? notification.userInfo?["taskHash"] as? String {
                    // After sessions load, find and navigate to this session's page
                    session.pendingNavigateToSession = sessionId
                }

                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    chatExpanded = true
                }
            }
        }
        .background(PresentedOverScreenAnchor(presentedOver: presentedOver))
        .onShake {
            // Asked while another screen is in front, the question would close that screen or come up later by itself.
            // iOS's own Undo Typing is up before this runs, so it counts as in front too.
            guard composeHostShown, presentedOver.isInSight() else { return }
            if let action = undoService.currentAction {
                undoAlertActionID = action.id
                undoAlertLabel = action.label
                undoAlertStackCount = undoService.undoStack.count
                showUndoAlert = true
            }
        }
        .alert("Undo", isPresented: $showUndoAlert) {
            Button("Undo") {
                guard let actionID = undoAlertActionID else { return }
                undoAlertActionID = nil
                Task {
                    await undoService.undo(
                        expectedActionID: actionID,
                        source: .shakeAlert)
                }
            }
            Button("Cancel", role: .cancel) {
                undoAlertActionID = nil
            }
        } message: {
            Text(undoAlertStackCount > 1
                 ? "\(undoAlertLabel)\n\(undoAlertStackCount) actions remaining"
                 : undoAlertLabel)
        }
    }

    /// The compose button: with the chat view on and signed in to TabMail, a new email starts as
    /// an empty chat; otherwise today's compose. The setting and the session are read once, at the tap.
    private func startNewEmail() {
        switch ChatNewThreadRoute.newEmail(opensInChat: ChatViewConfig.opensInChat, signedIn: hasTabMailSession) {
        case .newThread:
            newEmail = ChatNewThreadModel(account: viewModel.primaryAccount)
        case .compose:
            viewModel.showCompose = true
        }
    }

    /// A tapped mail address (a contact pill or a `mailto:` link), opened as a new email over the list.
    private func openNewEmail(_ request: MailtoRequest) {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
            chatExpanded = false
        }
        newEmailCover = .make(
            request: request, opensInChat: ChatViewConfig.opensInChat, signedIn: hasTabMailSession,
            chatAccount: viewModel.primaryAccount, composeAccount: viewModel.primaryAccount)
        // Without the request's recipients: the log is kept on the device and can be shared.
        BackgroundSyncLogger.logDebug("[DynamicIslandChat] Contact pill compose")
    }

    private func collapseChat() {
        if chatExpanded {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                chatExpanded = false
            }
        }
    }

    private func showAgentToast(_ text: String, sessionKey: String? = nil) {
        agentToastDismiss?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            agentToast = AgentToastPayload(text: text, sessionKey: sessionKey)
        }
        agentToastDismiss = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            dismissAgentToast()
        }
    }

    private func handleAgentToastTap(_ payload: AgentToastPayload) {
        let sessionKey = payload.sessionKey ?? "inbox"
        switch AgentToastPayload.destination(forSessionKey: sessionKey) {
        case .thread(let threadKey):
            // An email's chat — open the thread's newest email with the chat open.
            Task {
                let messageId: String?
                do {
                    messageId = try await AppDatabase.dbPool.read { db in try ChatThreadKey.newestMessageId(of: threadKey, db: db) }
                } catch {
                    BackgroundSyncLogger.logDebug("[InboxView] Agent toast thread lookup failed: \(error)")
                    return
                }
                guard let messageId else { return }
                // If already viewing this message, just reload + open chat.
                // If different, navigate first (view creation triggers .task { loadBody() }).
                if selectedMessageId != messageId {
                    showEmail(messageId)
                    // Wait for new MessageDetailView to mount
                    try? await Task.sleep(for: .milliseconds(400))
                } else {
                    showEmail(messageId)
                }
                // Tell MessageDetailView to reload body and expand chat
                NotificationCenter.default.post(
                    name: .openMessageWithChat,
                    object: nil,
                    userInfo: ["messageId": messageId]
                )
            }
        case .composeDraft(let draftId):
            // R15-FIX-4b — the draft id now arrives already decoded by the tracker's
            // own parser (see `AgentToastPayload.destination`). This site used to run
            // `String(sessionKey.dropFirst("compose:".count))`, which after PORT
            // 3f2cc4c34 handed `DraftComposePresenter` the whole
            // `<epochByteCount>:<epoch><draftId>` blob: the presenter resolved
            // `.notFound` and dismissed instantly, so the "Draft updated — tap to
            // review" toast opened nothing, for EVERY compose agent session.
            // `v1.6.38` was correct because both ends spelled the same bare format —
            // this is a regression relative to shipped, not a latent edge.
            draftOpen = DraftOpenRequest(source: .draftId(draftId))
        case .chatPill:
            // Inbox session or unknown — open the chat pill
            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                chatExpanded = true
            }
        }
    }

    private func dismissAgentToast() {
        agentToastDismiss?.cancel()
        agentToastDismiss = nil
        withAnimation(.easeOut(duration: 0.25)) {
            agentToast = nil
        }
    }

    /// One call per refused GESTURE — callers pass the whole refused set, and
    /// `DraftDeleteRefusalNotice.text` collapses it to a single notice. Re-showing
    /// on a second refusal restarts the auto-dismiss timer.
    private func showDraftRefusalNoticeIfNeeded(refused: [String]) {
        guard let text = DraftDeleteRefusalNotice.text(
            refused: refused, outboxHeld: viewModel.outboxHeldDrafts, isDraftsContext: isDraftsContext) else { return }
        draftRefusalNoticeDismiss?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            draftRefusalNotice = text
        }
        draftRefusalNoticeDismiss = Task {
            try? await Task.sleep(for: DraftDeleteRefusalNotice.displayDuration)
            guard !Task.isCancelled else { return }
            dismissDraftRefusalNotice()
        }
    }

    private func dismissDraftRefusalNotice() {
        draftRefusalNoticeDismiss?.cancel()
        draftRefusalNoticeDismiss = nil
        withAnimation(.easeOut(duration: 0.25)) {
            draftRefusalNotice = nil
        }
    }

    // MARK: - Normal list (iOS Mail style)

    private var normalListView: some View {
        let visibleGroups = viewModel.displayGroups.filter { !dismissedMessages.contains($0.representative.id) }
        // The stamp of the rows this evaluation renders (ADR-IOS-115). Every gesture
        // on them carries this value through its closures and deferred tasks, never
        // a later read: a deferred gesture that ran after a reload re-seated a row
        // would otherwise act on the new email under the new view's stamp.
        let listStamp = viewModel.displayStamp
        // Unconditional render trace — fires on every body eval of normalListView.
        // Distinguishes four states:
        //   EMPTY    : hasLoaded=true, 0 messages (legit empty inbox)
        //   BLANKBUG : hasLoaded=false, 0 messages (pre-load race, should never fire)
        //   FILTERED : has messages but all hidden (dismissed/filter)
        //   OK       : non-empty list rendering normally
        // Frequent, so keep concise.
        let renderState: String
        if viewModel.loadedMessages.isEmpty {
            renderState = viewModel.hasLoadedInitialPage ? "EMPTY" : "BLANKBUG"
        } else if visibleGroups.isEmpty {
            renderState = "FILTERED"
        } else {
            renderState = "OK"
        }
        BackgroundSyncLogger.logInbox("[\(viewModel.instanceTag)] normalListView body eval — \(renderState) loaded=\(viewModel.loadedMessages.count) groups=\(viewModel.displayGroups.count) visible=\(visibleGroups.count) hasLoaded=\(viewModel.hasLoadedInitialPage) dismissed=\(dismissedMessages.count) filterUnread=\(viewModel.filterUnread) chatExpanded=\(chatExpanded)")
        return List(selection: listSelectionBinding) {
            ForEach(visibleGroups) { group in
                let snapshot = group.representative
                let isExpanded = viewModel.expandedThreads.contains(group.id)

                // Thread header row
                ZStack {
                    // No NavigationLink in the row: the list's selection (the row's tag, through
                    // `listSelectionBinding`) is the row's only open. A hidden link wrote the same
                    // selection a second time on each tap, which restarted the chat's read, and on
                    // iPhone it began the push before the read had ended, so the chat's header came
                    // into the bar only as the push ended (ADR-IOS-114).
                    MessageRowView(
                        message: snapshot, threadInfo: isExpanded ? nil : group.displayInfo(showsRecipients: isUserAuthoredFolder),
                        onTagAction: { executeTaggedAction(snapshot, stamp: listStamp, group: isExpanded ? nil : group, expandedGroup: isExpanded && group.isThread ? group : nil) },
                        onRetag: { tag in viewModel.applyManualTag(snapshot.id, tag: tag, stamp: listStamp) },
                        isThread: group.isThread, isExpanded: isExpanded,
                        onThreadToggle: {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                viewModel.toggleThreadExpansion(group.id)
                            }
                        },
                        showsRecipientInsteadOfSender: isUserAuthoredFolder,
                        isDraftsFolder: isDraftsContext
                    )
                }
                .compositingGroup()
                .tag(snapshot.id)
                .opacity(swipeFadingMessages.contains(snapshot.id) ? 0 : 1)
                .onAppear {
                    viewModel.requestSnippetIfNeeded(for: snapshot)
                    if snapshot.actionTag != nil {
                        Task { await TriageModeTip.tagSeen.donate() }
                    }
                }
                .popoverTip(group.id == visibleGroups.first?.id ? SwipeActionsTip() : nil, arrowEdge: .top)
                .contextMenu {
                    Button {
                        openLabelSheet(snapshot, stamp: listStamp)
                    } label: {
                        SwiftUI.Label("Manage Labels...", systemImage: "tag")
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if TutorialCoordinator.shared.isRunning {
                        TutorialLockedSwipeButton()
                    } else {
                        if isDraftsContext {
                            Button(role: .destructive) {
                                if group.isThread && !isExpanded {
                                    swipeAndDeleteThread(group, stamp: listStamp)
                                } else {
                                    swipeAndDelete(snapshot, stamp: listStamp, expandedGroup: isExpanded && group.isThread ? group : nil)
                                }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        } else {
                            // Same-role no-op buttons stay visible but gray out; the tap
                            // no-ops (handler guards) and just closes the swipe menu.
                            // See isTrashContext for why the destructive role is dropped.
                            RestrictedMailActionButton(isRestricted: isDraftsContext) {
                                if group.isThread && !isExpanded {
                                    swipeAndArchiveThread(group, stamp: listStamp)
                                } else {
                                    swipeAndArchive(snapshot, stamp: listStamp, expandedGroup: isExpanded && group.isThread ? group : nil)
                                }
                            } label: {
                                if archiveSwipeIsInert {
                                    disabledSwipeLabel("Archive", systemImage: "archivebox")
                                } else {
                                    Label("Archive", systemImage: "archivebox")
                                }
                            }
                            .tint(archiveSwipeIsInert ? disabledSwipeTint : Theme.archive)
                            Button(role: isTrashContext ? nil : .destructive) {
                                if group.isThread && !isExpanded {
                                    swipeAndDeleteThread(group, stamp: listStamp)
                                } else {
                                    swipeAndDelete(snapshot, stamp: listStamp, expandedGroup: isExpanded && group.isThread ? group : nil)
                                }
                            } label: {
                                if isTrashContext {
                                    disabledSwipeLabel("Trash", systemImage: "trash")
                                } else {
                                    Label("Trash", systemImage: "trash")
                                }
                            }
                            .tint(isTrashContext ? disabledSwipeTint : .red)
                        }
                    }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if TutorialCoordinator.shared.isRunning {
                        TutorialLockedSwipeButton()
                    } else {
                        Button {
                            // With the chat view on, Read reads the whole collapsed chat,
                            // as opening it does; otherwise the email and its copies toggle.
                            if let ids = ChatSwipe.inboxReadIds(
                                rowIsRead: snapshot.isRead, memberIds: group.members.map(\.id),
                                collapsedThread: group.isThread && !isExpanded,
                                chatActive: ChatViewConfig.isActive) {
                                viewModel.markRead(ids, stamp: listStamp)
                            } else {
                                for id in ChatSwipe.inboxToggleIds(row: snapshot, members: group.members) {
                                    viewModel.toggleRead(id, stamp: listStamp)
                                }
                            }
                        } label: {
                            Label(
                                snapshot.isRead ? "Unread" : "Read",
                                systemImage: snapshot.isRead ? "envelope.badge" : "envelope.open"
                            )
                        }
                        .tint(Theme.accent)
                        RestrictedMailActionButton(isRestricted: moveSwipeIsInert) {
                            if group.isThread && !isExpanded {
                                openMoveSheet(thread: group, stamp: listStamp)
                            } else {
                                openMoveSheet(messageId: snapshot.id, stamp: listStamp)
                            }
                        } label: {
                            if moveSwipeIsInert {
                                disabledSwipeLabel("Move", systemImage: "folder")
                            } else {
                                Label("Move", systemImage: "folder")
                            }
                        }
                        .tint(moveSwipeIsInert ? disabledSwipeTint : Palette.untagged)
                    }
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 16))
                .modifier(MessageRowBackgroundModifier(
                    threadKeys: group.members.map {
                        ChatThreadKey.key(accountId: $0.accountId, id: $0.id, computedThreadId: $0.computedThreadId)
                    },
                    isThreadExpanded: isExpanded
                ))
                .listRowSeparator(isExpanded ? .hidden : .automatic, edges: .bottom)
                .listRowSeparator(isExpanded ? .hidden : .automatic, edges: .top)

                // Expanded thread children (compact rows with grouped background)
                if group.isThread && isExpanded {
                    ForEach(group.members.filter { $0.id != snapshot.id && !dismissedMessages.contains($0.id) }) { child in
                        ZStack {
                            VStack(spacing: 0) {
                                Color(.secondarySystemFill)
                                    .frame(height: 0.5)
                                    .padding(.leading, 40)
                                ThreadChildCardView(message: child, onTagAction: {
                                    executeTaggedAction(child, stamp: listStamp)
                                }, onRetag: { tag in viewModel.applyManualTag(child.id, tag: tag, stamp: listStamp) },
                                showsRecipientInsteadOfSender: isUserAuthoredFolder, isDraftsFolder: isDraftsContext)
                                    .padding(.leading, 24)
                                    .contextMenu {
                                        Button {
                                            openLabelSheet(child, stamp: listStamp)
                                        } label: {
                                            SwiftUI.Label("Manage Labels...", systemImage: "tag")
                                        }
                                    }
                            }
                        }
                        .compositingGroup()
                        .tag(child.id)
                        .onAppear { viewModel.requestSnippetIfNeeded(for: child) }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if TutorialCoordinator.shared.isRunning {
                                TutorialLockedSwipeButton()
                            } else {
                                if isDraftsContext {
                                    Button(role: .destructive) {
                                        swipeAndDelete(child, stamp: listStamp)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .tint(.red)
                                } else {
                                    // Gray no-op buttons — see head-row swipe actions.
                                    RestrictedMailActionButton(isRestricted: isDraftsContext) {
                                        swipeAndArchive(child, stamp: listStamp)
                                    } label: {
                                        if archiveSwipeIsInert {
                                            disabledSwipeLabel("Archive", systemImage: "archivebox")
                                        } else {
                                            Label("Archive", systemImage: "archivebox")
                                        }
                                    }
                                    .tint(archiveSwipeIsInert ? disabledSwipeTint : Theme.archive)
                                    Button(role: isTrashContext ? nil : .destructive) {
                                        swipeAndDelete(child, stamp: listStamp)
                                    } label: {
                                        if isTrashContext {
                                            disabledSwipeLabel("Trash", systemImage: "trash")
                                        } else {
                                            Label("Trash", systemImage: "trash")
                                        }
                                    }
                                    .tint(isTrashContext ? disabledSwipeTint : .red)
                                }
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if TutorialCoordinator.shared.isRunning {
                                TutorialLockedSwipeButton()
                            } else {
                                Button {
                                    for id in ChatSwipe.inboxToggleIds(row: child, members: group.members) {
                                        viewModel.toggleRead(id, stamp: listStamp)
                                    }
                                } label: {
                                    Label(
                                        child.isRead ? "Unread" : "Read",
                                        systemImage: child.isRead ? "envelope.badge" : "envelope.open"
                                    )
                                }
                                .tint(Theme.accent)
                                RestrictedMailActionButton(isRestricted: moveSwipeIsInert) {
                                    viewModel.beginInteraction()
                                    openMoveSheet(messageId: child.id, stamp: listStamp)
                                    viewModel.endInteraction()
                                } label: {
                                    if moveSwipeIsInert {
                                        disabledSwipeLabel("Move", systemImage: "folder")
                                    } else {
                                        Label("Move", systemImage: "folder")
                                    }
                                }
                                .tint(moveSwipeIsInert ? disabledSwipeTint : Palette.untagged)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 16))
                        .listRowBackground(Color(.tertiarySystemFill))
                        .listRowSeparator(.hidden)
                    }
                }
            }

            // Infinite scroll sentinel
            if viewModel.hasMoreMessages {
                Group {
                    if viewModel.isLoadingOlder {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .padding()
                    } else {
                        Color.clear.frame(height: 1)
                            .onAppear { viewModel.loadMoreMessages() }
                    }
                }
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, 106, for: .scrollContent)
        .refreshable { await viewModel.refreshSync() }
        .overlay {
            if viewModel.hasLoadedInitialPage && viewModel.loadedMessages.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "tray")
            }
        }
    }

    // MARK: - Triage view (compact tag-sorted list)

    @ViewBuilder
    private var triageView: some View {
        let filtered = viewModel.loadedMessages.filter { !dismissedMessages.contains($0.id) }
        // The stamp of the rows this evaluation renders; see `normalListView`.
        let listStamp = viewModel.displayStamp
        List(selection: listSelectionBinding) {
            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, snapshot in
                // Tags are retained across folders (ADR-IOS-036) but only
                // DISPLAYED for inbox rows — gate every tag used for this
                // row's visuals (stripe, cross-fade, background tint) through
                // ActionTagDisplay.displayedTag so a row that has transiently
                // left the inbox (e.g. mid-drain of an optimistic move still
                // on-screen) cannot leak its retained tag's color.
                let effectiveTag: ActionTag? = ActionTagDisplay.displayedTag(for: snapshot)
                let prevTag: ActionTag? = index > 0 ? ActionTagDisplay.displayedTag(for: filtered[index - 1]) : nil
                let nextTag: ActionTag? = index < filtered.count - 1 ? ActionTagDisplay.displayedTag(for: filtered[index + 1]) : nil
                let fadeTop = effectiveTag != nil && prevTag != effectiveTag
                let fadeBottom = effectiveTag != nil && nextTag != effectiveTag
                ZStack {
                    TriageRowView(message: snapshot, isSelected: showsSelected(snapshot.id),
                                  isDraftsFolder: isDraftsContext,
                                  showsRecipientInsteadOfSender: isUserAuthoredFolder,
                                  fadeTop: fadeTop, fadeBottom: fadeBottom,
                                  prevTag: prevTag, nextTag: nextTag,
                                  onStripeAction: { executeTaggedAction(snapshot, stamp: listStamp) },
                                  onRetag: { tag in viewModel.applyManualTag(snapshot.id, tag: tag, stamp: listStamp) })
                }
                .compositingGroup()
                .agentWorkingGlow(active: ActiveAgentTracker.shared.isThreadWorking(ChatThreadKey.key(
                    accountId: snapshot.accountId, id: snapshot.id, computedThreadId: snapshot.computedThreadId
                )))
                .opacity(swipeFadingMessages.contains(snapshot.id) ? 0 : 1)
                .listRowInsets(EdgeInsets())
                .listRowBackground(
                    triageRowBackground(tag: effectiveTag, isSelected: showsSelected(snapshot.id),
                                        fadeTop: fadeTop, fadeBottom: fadeBottom,
                                        prevTag: prevTag, nextTag: nextTag)
                )
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if TutorialCoordinator.shared.isRunning {
                        TutorialLockedSwipeButton()
                    } else {
                        if isDraftsContext {
                            Button(role: .destructive) {
                                swipeAndDelete(snapshot, stamp: listStamp)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        } else {
                            // Gray no-op buttons — see head-row swipe actions.
                            RestrictedMailActionButton(isRestricted: isDraftsContext) {
                                swipeAndArchive(snapshot, stamp: listStamp)
                            } label: {
                                if archiveSwipeIsInert {
                                    disabledSwipeLabel("Archive", systemImage: "archivebox")
                                } else {
                                    Label("Archive", systemImage: "archivebox")
                                }
                            }
                            .tint(archiveSwipeIsInert ? disabledSwipeTint : Theme.archive)
                            Button(role: isTrashContext ? nil : .destructive) {
                                swipeAndDelete(snapshot, stamp: listStamp)
                            } label: {
                                if isTrashContext {
                                    disabledSwipeLabel("Trash", systemImage: "trash")
                                } else {
                                    Label("Trash", systemImage: "trash")
                                }
                            }
                            .tint(isTrashContext ? disabledSwipeTint : .red)
                        }
                    }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if TutorialCoordinator.shared.isRunning {
                        TutorialLockedSwipeButton()
                    } else {
                        Button {
                            viewModel.toggleRead(snapshot.id, stamp: listStamp)
                        } label: {
                            Label(
                                snapshot.isRead ? "Unread" : "Read",
                                systemImage: snapshot.isRead ? "envelope.badge" : "envelope.open"
                            )
                        }
                        .tint(Theme.accent)
                        RestrictedMailActionButton(isRestricted: moveSwipeIsInert) {
                            openMoveSheet(messageId: snapshot.id, stamp: listStamp)
                        } label: {
                            if moveSwipeIsInert {
                                disabledSwipeLabel("Move", systemImage: "folder")
                            } else {
                                Label("Move", systemImage: "folder")
                            }
                        }
                        .tint(moveSwipeIsInert ? disabledSwipeTint : Palette.untagged)
                    }
                }
            }

            // Infinite scroll sentinel
            if viewModel.hasMoreMessages {
                Group {
                    if viewModel.isLoadingOlder {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .padding()
                    } else {
                        Color.clear.frame(height: 1)
                            .onAppear { viewModel.loadMoreMessages() }
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, 106, for: .scrollContent)
        .refreshable { await viewModel.refreshSync() }
        .overlay {
            if viewModel.hasLoadedInitialPage && viewModel.loadedMessages.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "tray")
            }
        }
    }

    // MARK: - Triage row background

    @ViewBuilder
    private func triageRowBackground(tag: ActionTag?, isSelected: Bool,
                                     fadeTop: Bool, fadeBottom: Bool,
                                     prevTag: ActionTag?, nextTag: ActionTag?) -> some View {
        if let tag {
            let color = isSelected ? Theme.tagTintSelected(tag) : Theme.tagTint(tag)

            if !fadeTop && !fadeBottom {
                color
            } else {
                ZStack {
                    // Own color — T/2 (0.125) to transparent at list edges, T/4 (0.0625) to half at inter-group
                    LinearGradient(stops: {
                        var stops: [Gradient.Stop] = []
                        if fadeTop {
                            let len: Double = prevTag != nil ? 0.0625 : 0.125
                            let edge: Double = prevTag != nil ? 0.5 : 0
                            stops.append(.init(color: color.opacity(edge), location: 0))
                            stops.append(.init(color: color, location: len))
                        } else {
                            stops.append(.init(color: color, location: 0))
                        }
                        if fadeBottom {
                            let len: Double = nextTag != nil ? 0.0625 : 0.125
                            let edge: Double = nextTag != nil ? 0.5 : 0
                            stops.append(.init(color: color, location: 1 - len))
                            stops.append(.init(color: color.opacity(edge), location: 1))
                        } else {
                            stops.append(.init(color: color, location: 1))
                        }
                        return stops
                    }(), startPoint: .top, endPoint: .bottom)

                    // Previous tag bleeding in at half intensity over T/4
                    if fadeTop, let pt = prevTag {
                        LinearGradient(stops: [
                            .init(color: Theme.tagTint(pt).opacity(0.5), location: 0),
                            .init(color: Theme.tagTint(pt).opacity(0), location: 0.0625),
                        ], startPoint: .top, endPoint: .bottom)
                    }

                    // Next tag bleeding in at half intensity over T/4
                    if fadeBottom, let nt = nextTag {
                        LinearGradient(stops: [
                            .init(color: Theme.tagTint(nt).opacity(0), location: 0.9375),
                            .init(color: Theme.tagTint(nt).opacity(0.5), location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    }
                }
            }
        } else {
            Color.clear
        }
    }

    // MARK: - Execute tagged action

    private func executeTaggedAction(_ snapshot: MessageSnapshot, stamp: UInt64, group: ThreadGroup? = nil, expandedGroup: ThreadGroup? = nil) {
        // The badge shown on a collapsed thread row is the thread's highest-priority
        // tag (`group.threadTag`, computed in ThreadGroupBuilder), which can differ
        // from the representative/head message's own tag. Act on the tag the user
        // actually sees and taps — not the head's. For a single message or an
        // expanded thread's individual row, use the message's own tag.
        let tag: ActionTag?
        if let group, group.isThread {
            tag = group.threadTag
        } else {
            tag = snapshot.actionTag
        }
        guard let tag else { return }
        TutorialCoordinator.shared.discovered(.tagTap)
        switch tag {
        case .reply:
            // In the chat view the Reply tag opens the chat and its AI Suggestion's card, as a
            // tap on the suggestion does, once it is ready (`ChatReplyStart`); the chat marks
            // emails read as they show.
            if ChatViewConfig.opensInChat {
                // Read first, as a row's tap (ios#1757): both are set only by the open that wins,
                // the request first, so a dropped tap leaves no request behind.
                let id = snapshot.id
                guard selectedMessageId != id else {
                    // Its chat is already open: it asks again (`ChatReplyStart`), nothing to read.
                    ChatOpenPreparation.shared.cancel()
                    showEmail(id)
                    replyStartId = id
                    break
                }
                ChatOpenPreparation.shared.open(id) {
                    replyStartId = id
                    showEmail(id)
                }
                break
            }
            // Mark as read — user is actively dismissing (matches TB behavior).
            // Thread reply: set-read on every member so unread siblings don't linger.
            if let group, group.isThread {
                viewModel.markRead(group.members.map(\.id), stamp: stamp)
            } else if !snapshot.isRead {
                viewModel.toggleRead(snapshot.id, stamp: stamp)
            }
            // For threads, reply to the most recent message (representative).
            // Capture the header VALUE now (lookupMessage = fresh GRDB read, or
            // the ADR-IOS-049 staged-row synthesis) — the cover must not
            // re-fetch it later.
            replyMessage = viewModel.lookupMessage(snapshot.id)
        case .archive:
            if let group, group.isThread {
                dismissAndArchiveThread(group, stamp: stamp)
            } else {
                dismissAndArchive(snapshot, stamp: stamp, markRead: !snapshot.isRead, expandedGroup: expandedGroup)
            }
        case .delete:
            if let group, group.isThread {
                dismissAndDeleteThread(group, stamp: stamp)
            } else {
                dismissAndDelete(snapshot, stamp: stamp, markRead: !snapshot.isRead, expandedGroup: expandedGroup)
            }
        case .none:
            // Mark as read — user is actively dismissing (matches TB behavior)
            if !snapshot.isRead { viewModel.toggleRead(snapshot.id, stamp: stamp) }
        }
    }

    // MARK: - Dismiss animation helpers

    private func logDeleteGestureReceived(
        _ snapshot: MessageSnapshot,
        surface: String,
        fadingBefore: Bool? = nil
    ) {
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete surface=\(surface) "
                + "phase=received id=\(snapshot.id)")
        let fading = fadingBefore.map { String($0) } ?? "n/a"
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete phase=receivedState "
                + "id=\(snapshot.id) isInInbox=\(snapshot.isInInbox)")
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete phase=receivedState "
                + "id=\(snapshot.id) "
                + "dismissedBefore=\(dismissedMessages.contains(snapshot.id)) "
                + "fadingBefore=\(fading)")
    }

    private func dismissAndArchive(_ snapshot: MessageSnapshot, stamp: UInt64, markRead: Bool = false, expandedGroup: ThreadGroup? = nil) {
        // Archive-from-Archive is a no-op — never hide the row.
        guard !viewModel.archiveIsNoOp(snapshot.id) else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] dismissAndArchive suppressed — already archived: \(snapshot.id)")
            return
        }
        withAnimation(.easeIn(duration: 0.25)) {
            _ = dismissedMessages.insert(snapshot.id)
        }
        // Defer model mutations to next run-loop tick so the DB write doesn't
        // trigger a non-animated view invalidation that swallows the dismiss
        // animation of a consecutively-tapped message.
        Task { @MainActor in
            viewModel.readThenLeaveThread(
                snapshot.id, markRead: markRead, collapseThread: expandedGroup?.id, stamp: stamp
            ) { evict in withAnimation(.easeInOut(duration: 0.25), evict) }
            // archive() returns false when nothing was recorded (e.g. no
            // archive folder for this account, resolved after the pre-check
            // above raced a concurrent change) — un-hide the row rather than
            // let it vanish forever with no undo entry.
            if !viewModel.archive(snapshot.id, stamp: stamp) {
                withAnimation(.easeOut(duration: 0.35)) {
                    _ = dismissedMessages.remove(snapshot.id)
                }
            }
        }
    }

    private func dismissAndDelete(_ snapshot: MessageSnapshot, stamp: UInt64, markRead: Bool = false, expandedGroup: ThreadGroup? = nil) {
        logDeleteGestureReceived(snapshot, surface: "tap")
        // Delete-from-Trash is a no-op — never hide the row.
        guard !viewModel.deleteIsNoOp(snapshot.id) else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] dismissAndDelete suppressed — already in trash: \(snapshot.id)")
            return
        }
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete surface=tap phase=guardPassed "
                + "id=\(snapshot.id)")
        withAnimation(.easeIn(duration: 0.25)) {
            _ = dismissedMessages.insert(snapshot.id)
        }
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete surface=tap phase=hidden "
                + "id=\(snapshot.id) dismissedNow=\(dismissedMessages.contains(snapshot.id))")
        // Defer model mutations to next run-loop tick so the DB write doesn't
        // trigger a non-animated view invalidation that swallows the dismiss
        // animation of a consecutively-tapped message.
        Task { @MainActor in
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] view action=delete surface=tap phase=taskBegin "
                    + "id=\(snapshot.id)")
            viewModel.readThenLeaveThread(
                snapshot.id, markRead: markRead, collapseThread: expandedGroup?.id, stamp: stamp
            ) { evict in withAnimation(.easeInOut(duration: 0.25), evict) }
            // delete() returns false when nothing was recorded (e.g. no trash
            // folder for this account, or a draft whose provider-addressed
            // cleanup failed closed) — un-hide the row rather than let it
            // vanish forever with no undo entry.
            let recorded = await viewModel.delete(snapshot.id, stamp: stamp)
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] view action=delete surface=tap phase=vmReturned "
                    + "id=\(snapshot.id) recorded=\(recorded)")
            if !recorded {
                withAnimation(.easeOut(duration: 0.35)) {
                    _ = dismissedMessages.remove(snapshot.id)
                }
                BackgroundSyncLogger.logInbox(
                    "[RoleActionTrace] view action=delete surface=tap phase=unhidden "
                        + "id=\(snapshot.id) reason=admissionRefused")
                showDraftRefusalNoticeIfNeeded(refused: [snapshot.id])
            }
        }
    }

    // MARK: - Thread dismiss helpers (archive/delete entire thread)

    /// Content for the Move-to-folder sheet. Presents the thread picker when a
    /// collapsed thread is the target (grouped move), otherwise the single-message
    /// picker. Extracted from `body` to keep the modifier chain type-checkable.
    @ViewBuilder
    private var moveSheetContent: some View {
        if let group = moveThreadGroup, let rep = viewModel.lookupMessage(group.representative.id) {
            MoveFolderPicker(accountId: rep.accountId, currentFolderPath: rep.folderPath) { destinationPath in
                performThreadMove(group, to: destinationPath, accountId: rep.accountId)
            }
        } else if let id = moveMessageId, let message = viewModel.lookupMessage(id) {
            MoveFolderPicker(accountId: message.accountId, currentFolderPath: message.folderPath) { destinationPath in
                performSingleMove(id, to: destinationPath)
            }
        }
    }

    /// Opens the Move sheet on one message under `stamp`, the stamp read with its row.
    private func openMoveSheet(messageId: String, stamp: UInt64) {
        sheetStamp = stamp
        moveMessageId = messageId
    }

    /// Opens the Move sheet on a collapsed thread under `stamp`, the stamp read with its row.
    private func openMoveSheet(thread group: ThreadGroup, stamp: UInt64) {
        sheetStamp = stamp
        moveThreadGroup = group
    }

    /// Opens the label sheet on a row under `stamp`, the stamp read with that row.
    private func openLabelSheet(_ snapshot: MessageSnapshot, stamp: UInt64) {
        sheetStamp = stamp
        labelMenuMessage = snapshot
    }

    /// Move a single message to `destinationPath`. Dismisses just that row.
    private func performSingleMove(_ id: String, to destinationPath: String) {
        BackgroundSyncLogger.logDebug("[MoveTrace] MoveFolderPicker.onMove — id=\(id) dest=\(destinationPath) dismissedMessages.count=\(dismissedMessages.count)")
        viewModel.beginInteraction()
        // Hide the row only when the move takes it OUT of the folders this list
        // renders. `MoveFolderPicker` excludes the message's DURABLE folder, not its
        // overlay-adjusted one, so an ADR-IOS-055 P row (durable elsewhere, pinned into
        // the displayed set) is offered the folder it is already showing in — and a
        // dismissal there is permanent. The move itself is unaffected; only the hide is
        // skipped. See `InboxViewModel.displaysFolder`.
        if !viewModel.moveDestinationIsDisplayed(id, toFolderPath: destinationPath) {
            withAnimation(.easeIn(duration: 0.25)) {
                _ = dismissedMessages.insert(id)
            }
        }
        // move() returns false when nothing was recorded (e.g. the message
        // vanished between the picker opening and this tap) — un-hide the row
        // rather than let it vanish forever with no undo entry.
        if !viewModel.move(id, toFolderPath: destinationPath, stamp: sheetStamp) {
            withAnimation(.easeOut(duration: 0.35)) {
                _ = dismissedMessages.remove(id)
            }
        }
        viewModel.endInteraction()
    }

    /// Move every member of a collapsed thread to `destinationPath` of `accountId`
    /// (the account whose folders the picker listed) as one grouped action (single
    /// undo entry). Dismisses all member rows together; `moveThread` reports a
    /// member of another account as skipped, and it reappears.
    private func performThreadMove(_ group: ThreadGroup, to destinationPath: String, accountId: String) {
        let allIds = group.members.map(\.id)
        viewModel.beginInteraction()
        // Same guard as `performSingleMove`. Asked once for the representative because
        // `moveThread` derives ONE `destFolderId` from the picker's account — the
        // members of a thread move share a destination folder.
        if !viewModel.moveDestinationIsDisplayed(
            group.representative.id, toFolderPath: destinationPath) {
            withAnimation(.easeIn(duration: 0.25)) {
                dismissedMessages.formUnion(allIds)
            }
        }
        // moveThread reports back any ids it did NOT act on — un-hide exactly
        // those; they were never queued, so they'd otherwise vanish forever
        // with no undo entry.
        let skipped = viewModel.moveThread(
            allIds, toFolderPath: destinationPath, accountId: accountId, stamp: sheetStamp)
        if !skipped.isEmpty {
            withAnimation(.easeOut(duration: 0.35)) {
                dismissedMessages.subtract(skipped)
            }
        }
        viewModel.endInteraction()
    }

    private func dismissAndArchiveThread(_ group: ThreadGroup, stamp: UInt64) {
        // FU-1: per-member visibility — a thread can span folders of different
        // roles, so an archive-resident REPRESENTATIVE must NOT short-circuit
        // the whole thread. actionableArchiveIds = the members that are NOT a
        // per-member archive no-op; an archive-resident member is a settled
        // no-op that stays VISIBLE (never hidden — nothing happened to it),
        // while an Inbox member of the same thread is still acted upon.
        let actionable = viewModel.actionableArchiveIds(group.members.map(\.id))
        // Empty = the whole thread is a genuine no-op (matches the old
        // representative guard's pure case — nothing hidden).
        guard !actionable.isEmpty else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] dismissAndArchiveThread suppressed — no actionable members (whole thread settled): \(group.representative.id)")
            return
        }
        withAnimation(.easeIn(duration: 0.25)) {
            dismissedMessages.formUnion(actionable)
        }
        Task { @MainActor in
            viewModel.markRead(actionable, stamp: stamp)
            // archiveThread reports back any ids it did NOT act on — un-hide
            // exactly those so they don't vanish forever with no undo entry.
            let skipped = viewModel.archiveThread(actionable, stamp: stamp)
            if !skipped.isEmpty {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.subtract(skipped)
                }
            }
        }
    }

    private func dismissAndDeleteThread(_ group: ThreadGroup, stamp: UInt64) {
        // FU-1: per-member visibility — a thread can span folders of different
        // roles, so a trash-resident REPRESENTATIVE must NOT short-circuit the
        // whole thread. actionableDeleteIds = the members that are NOT a
        // per-member delete no-op; a trash-resident member is a settled no-op
        // that stays VISIBLE (never hidden — nothing happened to it), while an
        // Inbox member of the same thread is still acted upon.
        let actionable = viewModel.actionableDeleteIds(group.members.map(\.id))
        // Empty = the whole thread is a genuine no-op (matches the old
        // representative guard's pure case — nothing hidden).
        guard !actionable.isEmpty else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] dismissAndDeleteThread suppressed — no actionable members (whole thread settled): \(group.representative.id)")
            return
        }
        withAnimation(.easeIn(duration: 0.25)) {
            dismissedMessages.formUnion(actionable)
        }
        Task { @MainActor in
            viewModel.markRead(actionable, stamp: stamp)
            // deleteThread reports back any ids it did NOT act on — un-hide
            // exactly those so they don't vanish forever with no undo entry.
            let skipped = await viewModel.deleteThread(actionable, stamp: stamp)
            if !skipped.isEmpty {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.subtract(skipped)
                }
                showDraftRefusalNoticeIfNeeded(refused: skipped)
            }
        }
    }

    private func swipeAndArchiveThread(_ group: ThreadGroup, stamp: UInt64) {
        guard !isDraftsContext else { return }
        // FU-1: per-member visibility (see dismissAndArchiveThread) — an
        // archive-resident member stays VISIBLE (excluded from the hide/act
        // set); only the genuinely-actionable members fade and archive.
        let actionable = viewModel.actionableArchiveIds(group.members.map(\.id))
        guard !actionable.isEmpty else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] swipeAndArchiveThread suppressed — no actionable members (whole thread settled): \(group.representative.id)")
            return
        }

        viewModel.beginInteraction()
        swipeFadingMessages.formUnion(actionable)
        Task { @MainActor in

            withAnimation(.easeIn(duration: 0.25)) {
                dismissedMessages.formUnion(actionable)
            }
            // archiveThread reports back any ids it did NOT act on — un-hide
            // exactly those (both dismissedMessages and swipeFadingMessages,
            // see the formUnion above) so they don't vanish forever with no
            // undo entry.
            let skipped = viewModel.archiveThread(actionable, stamp: stamp)
            if !skipped.isEmpty {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.subtract(skipped)
                    swipeFadingMessages.subtract(skipped)
                }
            }
            viewModel.endInteraction()
        }
    }

    private func swipeAndDeleteThread(_ group: ThreadGroup, stamp: UInt64) {
        // FU-1: per-member visibility (see dismissAndDeleteThread) — a
        // trash-resident member stays VISIBLE (excluded from the hide/act
        // set); only the genuinely-actionable members fade and delete.
        let actionable = viewModel.actionableDeleteIds(group.members.map(\.id))
        guard !actionable.isEmpty else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] swipeAndDeleteThread suppressed — no actionable members (whole thread settled): \(group.representative.id)")
            return
        }

        viewModel.beginInteraction()
        swipeFadingMessages.formUnion(actionable)
        Task { @MainActor in
            withAnimation(.easeIn(duration: 0.25)) {
                dismissedMessages.formUnion(actionable)
            }
            // deleteThread reports back any ids it did NOT act on — un-hide
            // exactly those (both dismissedMessages and swipeFadingMessages,
            // see the formUnion above) so they don't vanish forever with no
            // undo entry.
            let skipped = await viewModel.deleteThread(actionable, stamp: stamp)
            if !skipped.isEmpty {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.subtract(skipped)
                    swipeFadingMessages.subtract(skipped)
                }
                showDraftRefusalNoticeIfNeeded(refused: skipped)
            }
            viewModel.endInteraction()
        }
    }

    // Swipe-button-tap variants: immediately hide row content so SwiftUI's
    // built-in swipe-close ("snap-back") animation plays on invisible content,
    // then defer row removal to the next run-loop tick so the collapse
    // animation plays in a clean transaction (not batched with the opacity change).
    private func swipeAndArchive(_ snapshot: MessageSnapshot, stamp: UInt64, expandedGroup: ThreadGroup? = nil) {
        guard !isDraftsContext else { return }
        // Archive-from-Archive is a no-op — never hide the row.
        guard !viewModel.archiveIsNoOp(snapshot.id) else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] swipeAndArchive suppressed — already archived: \(snapshot.id)")
            return
        }

        viewModel.beginInteraction()
        swipeFadingMessages.insert(snapshot.id)
        Task { @MainActor in

            withAnimation(.easeIn(duration: 0.25)) {
                _ = dismissedMessages.insert(snapshot.id)
            }
            if let group = expandedGroup {
                withAnimation(.easeInOut(duration: 0.25)) {
                    viewModel.evictAndRebuild(snapshot.id, collapseThread: group.id)
                }
            }
            // archive() returns false when nothing was recorded — un-hide
            // the row (both dismissedMessages and swipeFadingMessages) rather
            // than let it vanish forever with no undo entry.
            if !viewModel.archive(snapshot.id, stamp: stamp) {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.remove(snapshot.id)
                    swipeFadingMessages.remove(snapshot.id)
                }
            }
            viewModel.endInteraction()
        }
    }

    private func swipeAndDelete(_ snapshot: MessageSnapshot, stamp: UInt64, expandedGroup: ThreadGroup? = nil) {
        logDeleteGestureReceived(
            snapshot, surface: "swipe",
            fadingBefore: swipeFadingMessages.contains(snapshot.id))
        // Delete-from-Trash is a no-op — never hide the row.
        guard !viewModel.deleteIsNoOp(snapshot.id) else {
            BackgroundSyncLogger.logInbox("[NoOpGuard] swipeAndDelete suppressed — already in trash: \(snapshot.id)")
            return
        }
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] view action=delete surface=swipe phase=guardPassed "
                + "id=\(snapshot.id)")

        viewModel.beginInteraction()
        swipeFadingMessages.insert(snapshot.id)
        Task { @MainActor in
            withAnimation(.easeIn(duration: 0.25)) {
                _ = dismissedMessages.insert(snapshot.id)
            }
            if let group = expandedGroup {
                withAnimation(.easeInOut(duration: 0.25)) {
                    viewModel.evictAndRebuild(snapshot.id, collapseThread: group.id)
                }
            }
            // delete() returns false when nothing was recorded — un-hide the
            // row (both dismissedMessages and swipeFadingMessages) rather
            // than let it vanish forever with no undo entry.
            let recorded = await viewModel.delete(snapshot.id, stamp: stamp)
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] view action=delete surface=swipe phase=vmReturned "
                    + "id=\(snapshot.id) recorded=\(recorded)")
            if !recorded {
                withAnimation(.easeOut(duration: 0.35)) {
                    dismissedMessages.remove(snapshot.id)
                    swipeFadingMessages.remove(snapshot.id)
                }
                BackgroundSyncLogger.logInbox(
                    "[RoleActionTrace] view action=delete surface=swipe phase=unhidden "
                        + "id=\(snapshot.id) reason=admissionRefused")
                showDraftRefusalNoticeIfNeeded(refused: [snapshot.id])
            }
            viewModel.endInteraction()
        }
    }

    // MARK: - Tag context menu (long-press to teach tags)

    // MARK: - Reply All Compose

    private func replyAllComposeView(for msg: MessageHeader) -> some View {
        let recipients = buildReplyAllRecipients(for: msg, allAccounts: navigationStore.accounts)
        return ComposeView(
            replyTo: msg,
            isReplyAll: true,
            prefillTo: recipients.to.isEmpty ? nil : recipients.to,
            prefillCc: recipients.cc.isEmpty ? nil : recipients.cc
        )
    }
}

// MARK: - Move Folder Picker

struct MoveFolderPicker: View {
    let accountId: String
    let currentFolderPath: String
    let onMove: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var partitioned: (favorites: [Folder], others: [Folder]) {
        (try? AppDatabase.dbPool.read { db in
            try Self.load(accountId: accountId, currentFolderPath: currentFolderPath, db: db)
        }) ?? (favorites: [], others: [])
    }

    /// The picker's folders for one account, read from the database: the
    /// account's folders, less any its provider refuses as a move destination
    /// (`AccountProvider.refusesMoveDestination`), partitioned by `partition`.
    nonisolated static func load(
        accountId: String, currentFolderPath: String, db: Database
    ) throws -> (favorites: [Folder], others: [Folder]) {
        let provider = try Account.fetchOne(db, key: accountId)?.provider
        let folders = try Folder.filter(Column("accountId") == accountId).order(Column("name")).fetchAll(db)
            .filter { provider?.refusesMoveDestination(path: $0.path) != true }
        return partition(folders: folders, currentFolderPath: currentFolderPath)
    }

    private var favoriteFolders: [Folder] { partitioned.favorites }
    private var otherFolders: [Folder] { partitioned.others }

    /// Pure helper: filter out the current folder, sort by role, then split into
    /// (favorites, others) preserving the role-sorted order within each group.
    /// `nonisolated` so unit tests (running on a cooperative-pool task, not the
    /// main actor) can call it without tripping `_swift_task_checkIsolatedSwift`.
    nonisolated static func partition(
        folders: [Folder], currentFolderPath: String
    ) -> (favorites: [Folder], others: [Folder]) {
        let sorted = folders
            .filter { $0.path != currentFolderPath }
            .sorted { folderOrder($0.role) < folderOrder($1.role) }
        return (
            favorites: sorted.filter { $0.isFavorite },
            others: sorted.filter { !$0.isFavorite }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                if !favoriteFolders.isEmpty {
                    Section("Favorites") {
                        ForEach(favoriteFolders) { folder in
                            folderButton(folder)
                        }
                    }
                    Section("All Folders") {
                        ForEach(otherFolders) { folder in
                            folderButton(folder)
                        }
                    }
                } else {
                    ForEach(otherFolders) { folder in
                        folderButton(folder)
                    }
                }
            }
            .navigationTitle("Move to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    @ViewBuilder
    private func folderButton(_ folder: Folder) -> some View {
        Button {
            onMove(folder.path)
            dismiss()
        } label: {
            HStack {
                Label(folder.name, systemImage: iconFor(folder.role))
                Spacer()
                if folder.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
            }
        }
    }

    nonisolated static func folderOrder(_ role: FolderRole) -> Int {
        switch role {
        case .inbox: return 0
        case .archive: return 1
        case .sent: return 2
        case .drafts: return 3
        case .trash: return 4
        case .spam: return 5
        case .custom: return 6
        }
    }

    private func iconFor(_ role: FolderRole) -> String {
        switch role {
        case .inbox: return "tray"
        case .sent: return "paperplane"
        case .drafts: return "doc"
        case .trash: return "trash"
        case .archive: return "archivebox"
        case .spam: return "xmark.bin"
        case .custom: return "folder"
        }
    }
}

// MARK: - Conditional listRowBackground

private extension View {
    /// Apply `.listRowBackground` only when `condition` is true.
    /// When false, no `.listRowBackground` is called at all, preserving native
    /// tap/selection highlights that get killed by any `.listRowBackground` call.
    @ViewBuilder
    func listRowBackgroundIf<V: View>(_ condition: Bool, @ViewBuilder background: () -> V) -> some View {
        if condition {
            self.listRowBackground(background())
        } else {
            self
        }
    }
}

/// The bottom capsule shared by the agent completion toast and the refused
/// Drafts-deletion notice (#147). Extracted verbatim from the agent toast label
/// so both notices render identically.
struct InboxNoticeCapsule: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            Image(systemName: "xmark")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(Color(hex: 0x323232))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        )
    }
}

/// Payload for agent completion toasts. Carries the session key for deep-linking.
struct AgentToastPayload {
    let text: String
    let sessionKey: String?
}

/// Where a tapped agent completion toast sends the user.
enum AgentToastDestination: Equatable {
    /// An email's chat: the thread's key (`ChatThreadKey`).
    case thread(key: String)
    case composeDraft(draftId: String)
    /// Inbox session, or a key no live decoder recognises.
    case chatPill
}

extension AgentToastPayload {
    /// R15-FIX-4b — the toast's routing decision, as a pure function.
    ///
    /// This lives outside `InboxView.handleAgentToastTap` for exactly one reason:
    /// the compose branch is a DECODER whose encoder lives in another file, and a
    /// decoder no test can call is a decoder that silently rots when the encoder
    /// moves — which is precisely what happened. PORT 3f2cc4c34 re-shaped
    /// `ActiveAgentTracker.composeSessionKey` and ported the tracker's own consumer,
    /// while the view's copy kept decoding the OLD bare format; the round-trip that
    /// would have caught it could not be written because the only consumer was
    /// private to a SwiftUI view. Same extraction rationale as `ComposeDraftGuards`.
    ///
    /// Every branch delegates to the symbol that OWNS the format — never to a
    /// re-spelling of it here. A key neither decoder claims routes to `.chatPill`,
    /// the pre-existing safe landing spot for unknown keys: an undecodable key names
    /// no draft, and opening a presenter that instantly dismisses is worse than
    /// expanding the chat pill.
    @MainActor
    static func destination(forSessionKey sessionKey: String) -> AgentToastDestination {
        if ChatThreadKey.parse(sessionKey) != nil {
            return .thread(key: sessionKey)
        }
        if let parsed = ActiveAgentTracker.parseComposeSession(sessionKey) {
            return .composeDraft(draftId: parsed.draftId)
        }
        return .chatPill
    }
}

/// Combined row background: agent glow (accent tint pulse) + thread expanded fill.
/// Uses `.listRowBackground()` so the glow fills the entire row area including insets.
private struct MessageRowBackgroundModifier: ViewModifier {
    /// The chat keys of the row's emails (ADR-IOS-114).
    let threadKeys: [String]
    let isThreadExpanded: Bool

    func body(content: Content) -> some View {
        let sessions = ActiveAgentTracker.shared.workingSessions
        let isAgentActive = threadKeys.contains { sessions.contains($0) }

        if isAgentActive {
            content.listRowBackground(AgentWorkingRowBackground(active: true))
        } else if isThreadExpanded {
            content.listRowBackground(Color(.tertiarySystemFill))
        } else {
            content
        }
    }
}

/// Collapses the chat pill when navigation is about to replace/cover this view:
/// a template chip's "Open Template" tap, or the WarningBubble's "TabMail
/// Account" tap (`.navigateToAccount` → a REAL push in MailNavigationView,
/// ADR-IOS-054 pattern — the push survives this concurrent collapse animation;
/// the old `selection = .account` write did not). Extracted as a ViewModifier
/// (and kept to a SINGLE `.modifier()` entry) to keep `InboxView.body`'s
/// modifier chain inside Swift's type-check budget — even one more inline
/// `.onReceive` or `.modifier` pushed it over the edge.
private struct CollapseChatOnNavigateModifier: ViewModifier {
    @Binding var chatExpanded: Bool

    func body(content: Content) -> some View {
        content
            .onSignal(.templatePillOpenTapped) { _ in collapse() }
            .onSignal(.navigateToAccount) { _ in collapse() }
    }

    private func collapse() {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
            chatExpanded = false
        }
    }
}

/// ADR-IOS-049: receives `.messagesStaged` (NSE-staged mail) and inserts the rows
/// into the inbox IN-MEMORY, before the merge's durable write. the unified inbox read (ADR-IOS-055)
/// §3: the companion `.stagedRowsInvalidated` eviction path is gone — a staged
/// row later found STALE-BY-MOVE is scrubbed from `NSEDataBridge.latestStagedRows`
/// and suppressed by the reader on the next reload instead (§2.1a). Kept as its
/// own `ViewModifier` (like `CollapseChatOnNavigateModifier`) so this stays a
/// SINGLE entry in `InboxView`'s modifier chain — `InboxView`'s large body
/// stays under the SwiftUI type-checker complexity limit (an inline
/// `.onReceive`, or one more chain entry, tipped it over previously).
private struct StagedRowsReceiver: ViewModifier {
    let viewModel: InboxViewModel
    func body(content: Content) -> some View {
        content.onSignal(.messagesStaged) { notification in
            if let rows = notification.object as? [StagedInboxRow] {
                viewModel.insertStagedRows(rows)
            }
        }
    }
}
