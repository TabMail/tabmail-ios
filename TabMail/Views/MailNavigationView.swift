/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import GRDB
import TipKit

// MARK: - Mailbox Selection

enum MailboxSelection: Hashable {
    case unified(FolderRole)
    case folder(Folder)
    case outbox
    case outboxForAccount(String) // accountId
    case account
    case planPicker
    case prompts
    case settings
    case reminders
    case calendar
    case contacts
    case debug
}

/// Identifiable wrapper so `.sheet(item:)` can drive `TemplateDetailView`
/// presentation off `MailNavigationView`'s state.
private struct TemplateSheetItem: Identifiable {
    let id: String
}

struct MailNavigationView: View {
    @Environment(NavigationStore.self) private var navigationStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.hasTabMailSession) private var hasTabMailSession
    @Environment(\.scenePhase) private var scenePhase
    var initialSelection: MailboxSelection? = .unified(.inbox)
    @State private var showSignInSheet = false
    @State private var showsTutorialReplay = false
    /// Mirror of `AISubscriptionGate.shared.isActive`. `@Observable` tracking is
    /// unreliable inside `NavigationSplitView` sidebar content, so we observe the
    /// gate at the body root via `.onChange` below and drive the banner from this
    /// local `@State`. Initial value reads the gate at view-init; `.onChange` and
    /// `.task` keep it in sync as the gate opens/closes.
    @State private var hasActiveSubscription = AISubscriptionGate.shared.isActive
    /// Mirror of `AISubscriptionGate.shared.hasCheckedOnce` (same observation
    /// caveat as `hasActiveSubscription`). Gates the "Start Your Free Trial"
    /// banner: until whoami has authoritatively reported subscription state
    /// at least once (ever, persisted across launches), the banner stays
    /// hidden for signed-in users. Prevents the boot-time flash caused by the
    /// default-closed gate being read before the backend responds.
    @State private var hasCheckedSubscription = AISubscriptionGate.shared.hasCheckedOnce
    /// Mirror of `AISubscriptionGate.shared.trialHasEnded` (same observation
    /// caveat as above). Selects the subscribe banner's wording only — a fresh
    /// account now starts on a server-granted trial and so is *active* and sees
    /// no banner, which means a signed-in user who reaches this banner either
    /// never had a trial or has just run out of one.
    @State private var trialHasEnded = AISubscriptionGate.shared.trialHasEnded
    /// Hides the subscribe banner's Feedback button once an answer was sent.
    @AppStorage(TrialFeedback.sentKey) private var trialFeedbackSent = false
    /// Emails whose server-side push consent is in `error`/`missing` state per
    /// the most recent foreground scan (or a consent-error notification tap).
    /// Populated by `.pushConsentErrorsDetected`. Empty → banner hidden.
    /// Scan covers Gmail + Outlook.
    @State private var pushConsentErrorEmails: [String] = []
    /// True once the initial consent-status scan for this view has produced
    /// at least one authoritative per-account result (or a cold-start consent-
    /// error notification tap has been consumed). Gates the NSE consent banner
    /// so it doesn't flash on boot when the first scan times out before the
    /// network is warm. See `PushNotificationService.checkPushConsentStatusForForeground`
    /// for the matching first-scan-safety logic on the service side.
    @State private var hasCompletedFirstConsentScan = false
    /// True when the in-app push toggle is ON but iOS has no visual surface
    /// enabled (Banners / Lock Screen / Notification Center all off), so
    /// notifications can't present and the NSE can't run. Drives the "Turn On
    /// Alerts" hint. Local check (reads `UNUserNotificationCenter`), independent
    /// of the network-gated consent scan.
    @State private var visualAlertsHintVisible = false
    /// Gates the hint until `visualAlertsEnabled()` has returned at least once,
    /// so it doesn't flash before the async settings read resolves. Mirrors the
    /// `hasCompletedFirstConsentScan` boot-flash guard above.
    @State private var hasCheckedVisualAlerts = false
    /// Serializes the re-consent sheet. Prevents double-taps from stacking
    /// multiple `ASWebAuthenticationSession` presentations.
    @State private var isFixingPushConsent = false
    /// Address of a newly-added Gmail account awaiting metadata-consent
    /// confirmation. Set by `.pushConsentExplainerNeeded` with
    /// `provider == "gmail"`. Drives the Gmail modal alert below; on
    /// Continue calls `ensurePushConsentAfterAccountAdd`.
    @State private var pendingConsentExplainerEmail: String?
    /// Outlook analogue — set by `.pushConsentExplainerNeeded` with
    /// `provider == "outlook"`. Separate state because the explainer copy +
    /// brand differ per provider; the underlying consent call is unified.
    @State private var pendingOutlookConsentExplainerEmail: String?
    @State private var selection: MailboxSelection?
    @State private var selectedMessageId: String?
    /// Drives a REAL navigation-stack push (`.navigationDestination(item:)`) for
    /// PROGRAMMATIC message opens (chat email-pill taps), completely decoupled
    /// from `selectedMessageId` / the inbox `List(selection:)` binding.
    ///
    /// Why this exists: `selectedMessageId` is also the inbox List's selection
    /// binding (via `listSelectionBinding` in InboxView). A pill open can target
    /// a Sent/Archive/All-Mail message id that is NOT any row in the currently
    /// rendered inbox List. If that happens while the List is mid re-render
    /// (e.g. the concurrent chat-collapse spring animation), SwiftUI reconciles
    /// the foreign selection value away — silently revoking the push within
    /// ~10ms-1s (on-device 2026-07-07, logmain.log lines 918-960 / 1012-1098:
    /// VM created fine, but the row view never evaluates and the VM is
    /// deinit'd). `navigationDestination(item:)` is a genuine stack push the
    /// List has no way to touch, so it survives the concurrent re-render.
    ///
    /// Popping the pushed view (back button / swipe-back) writes `nil` into
    /// this binding automatically — no manual reset needed.
    ///
    /// Only for an open with no email selected. From the content column a push takes the place of
    /// the email column's page, so over an open email it would replace that email, and the way back
    /// left the inbox opening nothing (#2341): such an open goes on `pagesOverEmail`.
    @State private var pushedMessageId: String?
    /// What the selected email opened over itself, oldest first: a linked email, the account page.
    /// The email column's own navigation stack, so Back leads to the page it was opened from.
    @State private var pagesOverEmail: [PageOverEmail] = []
    /// The detail a notification tap opened, so its chat can highlight that email.
    @State private var notificationOpenedId: String?
    /// The Message-ID of the email that open is looking for (`MessageDetailViewModel.openIdentity`).
    @State private var notificationRfc822MessageId: String?
    /// The email the inbox's Reply tag opened, while that open is the selection and its chat has not
    /// yet opened the AI Suggestion's card (`ChatReplyStart`).
    @State private var replyStartId: String?
    /// #309: a saved draft a chat pill opened. Nothing is pushed: its compose
    /// cover opens at once and prepares the draft behind a spinner (#326).
    @State private var pillDraftOpen: DraftOpenRequest?
    /// Same ADR-IOS-054 pattern for the PROGRAMMATIC "TabMail Account" open
    /// (chat WarningBubble's "Active subscription required" button →
    /// `.navigateToAccount`). The old handler wrote `selection = .account`
    /// directly into the sidebar `List(selection:)` binding, which SwiftUI
    /// can reconcile away during a concurrent re-render (e.g. the chat-
    /// collapse spring) — cancelling AccountDashboardView's `.task` mid-
    /// fetch and stranding its full-screen spinner. A real push cannot be
    /// revoked by the List. Popping writes `false` back automatically.
    @State private var pushedShowsAccount = false

    /// Where this navigation shows an opened email's screen, read live from the state above
    /// (`ChatNavigationSlot`, ADR-IOS-054): the screen's on-screen state follows the selection and
    /// the pushes, never its own appearance callbacks.
    private func navigationSlot(_ kind: ChatNavigationSlot.Kind) -> ChatNavigationSlot {
        ChatNavigationSlot(kind: kind, selectedMessageId: $selectedMessageId, pushedMessageId: $pushedMessageId,
                           pushedShowsAccount: $pushedShowsAccount, pagesOverEmail: $pagesOverEmail)
    }

    /// Opens a linked email or the account page: over the selected email on the email column's stack,
    /// and over the content column when no email is selected. The page already on top stays as it is.
    private func push(_ content: PageOverEmail.Content) {
        guard selectedMessageId != nil else {
            switch content {
            case .email(let id): pushedMessageId = id
            case .account: pushedShowsAccount = true
            }
            return
        }
        guard pagesOverEmail.last?.content != content else { return }
        pagesOverEmail.append(PageOverEmail(content: content, depth: pagesOverEmail.count))
        // A page opened over the chat ends the Reply tag's request, as the pushes below do.
        replyStartId = nil
    }

    /// The content column's push, for the inbox: an email it opens or shows again has nothing over it,
    /// so its nil also empties the email column's stack.
    private var inboxPush: Binding<String?> {
        Binding(get: { pushedMessageId }, set: { id in
            pushedMessageId = id
            if id == nil { pagesOverEmail = [] }
        })
    }

    /// One-shot guard for `onChange(of: selection)` to suppress the default
    /// "clear detail pane" behavior during programmatic notification-tap
    /// navigation. The handler sets selection + selectedMessageId together
    /// once the async merge+lookup resolves; without this flag the onChange
    /// nils selectedMessageId one render before the assignment lands,
    /// causing a visible inbox-then-detail flash on every tap.
    @State private var isHandlingNotificationDeepLink = false
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @State private var expandedAccounts: Set<String> = []
    @State private var templateSheetItem: TemplateSheetItem?
    /// Whether the list has a sheet or cover up, written by the list and read by the detail
    /// column's screens as a new-email request arrives (`ListPresentationState`).
    @State private var listPresentation = ListPresentationState()
    private var manager: AccountManager { AccountManager.shared }
    private var state: AccountManagerState { AccountManagerState.shared }

    init(initialSelection: MailboxSelection? = .unified(.inbox)) {
        self.initialSelection = initialSelection
        // If a plan navigation is pending (e.g. from "Start Free Trial" banner),
        // start with nil selection to avoid flashing inbox before navigating to
        // plan. If the latch is then consumed WITHOUT navigating (active
        // entitlement), `consumePendingPlanNavigation` restores
        // `initialSelection`.
        if PendingPlanNavigationLatch.isSet() {
            _selection = State(initialValue: nil)
        } else {
            _selection = State(initialValue: initialSelection)
        }
    }

    /// Roles shown in the unified section, in display order
    private let unifiedRoles: [FolderRole] = [.inbox, .archive, .sent, .drafts, .trash, .spam]

    /// True when the banner should speak to a user whose free trial has run out
    /// rather than to someone who has not started one. Signed-out users always
    /// get the generic invitation — the persisted flag describes the last
    /// signed-in account, which is not who is looking at the sidebar.
    private var showsTrialEndedCopy: Bool { hasTabMailSession && trialHasEnded }

    /// Subscribe-banner headline. Computed outside `body` to keep the sidebar's
    /// type-checking budget intact (ADR-IOS-044 consequence).
    private var subscribeBannerTitle: String {
        showsTrialEndedCopy ? "Your Free Trial Has Ended" : "Start Your Free Trial"
    }

    /// Subscribe-banner supporting line, paired with `subscribeBannerTitle`.
    private var subscribeBannerSubtitle: String {
        showsTrialEndedCopy
            ? "Subscribe to continue using AI-powered features"
            : "Subscribe to unlock AI-powered features"
    }

    /// The subscribe banner's icon.
    private var subscribeBannerIcon: some View {
        Image(systemName: "sparkles")
            .font(.title3)
            .foregroundStyle(Palette.accentColor)
    }

    /// The subscribe banner's title and subtitle.
    private var subscribeBannerTexts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(subscribeBannerTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.textColor)
            Text(subscribeBannerSubtitle)
                .font(.caption)
                .foregroundStyle(Palette.textMuted)
        }
    }

    /// The subscribe banner's content: icon, title and subtitle, chevron.
    private var subscribeBannerLabel: some View {
        HStack(spacing: 12) {
            subscribeBannerIcon
            subscribeBannerTexts
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.textMuted)
        }
    }

    /// The banner once the trial has ended (owner 2026-11-03): the text is not
    /// a tap target and has no chevron; a filled See Plans button does what
    /// the banner tap does, and a text button under it opens the feedback
    /// sheet until an answer was sent. Two non-default-styled buttons in one
    /// List row take only their own taps.
    private var trialEndedBanner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                subscribeBannerIcon
                subscribeBannerTexts
                Spacer()
            }
            Button(action: subscribeBannerTapped) {
                Text("See Plans")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            if TrialFeedback.offersFeedback(sent: trialFeedbackSent) {
                Button(TrialFeedback.folderListFeedbackLabel) { TrialFeedbackPresentation.shared.open() }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }

    /// The subscribe banner's tap: Plans when signed in, else sign-in.
    private func subscribeBannerTapped() {
        if hasTabMailSession {
            selection = .planPicker
        } else {
            // Signed out — entitlement unknowable here.
            // Arm the latch; the entitlement-aware
            // consumer (`consumePendingPlanNavigation`)
            // decides after sign-in's authoritative
            // /whoami lands.
            PendingPlanNavigationLatch.set()
            showSignInSheet = true
        }
    }

    /// Entitlement-aware consumption of the `pending_plan_navigation` latch.
    /// Invoked from the `.onChange(of: lastAuthoritativeApplyAt, initial:
    /// true)` observer in `body`, so it runs at mount and after every
    /// authoritative `/whoami` — never on a timer. The decision itself lives
    /// in `PendingPlanNavigationLatch.consume`; this method only performs
    /// the navigation side effects.
    private func consumePendingPlanNavigation() {
        let gate = AISubscriptionGate.shared
        let aiOptedOut = AIService.isAIOff
        switch PendingPlanNavigationLatch.consume(
            gateHasAuthoritativeState: gate.lastAuthoritativeApplyAt != nil,
            gateIsActive: gate.isActive,
            aiOptedOut: aiOptedOut
        ) {
        case .navigateToPlanPicker:
            selection = .planPicker
        case .clearedWithoutNavigation:
            // The latch had suppressed `initialSelection` in `init` to avoid
            // an inbox flash before plan navigation; no navigation is
            // happening, so restore it — unless the user has already
            // navigated somewhere themselves.
            if selection == nil { selection = initialSelection }
        case .waitForAuthoritativeGate:
            // Signed in: keep waiting — the post-sign-in / foreground
            // revalidation is in flight and will re-fire this observer.
            // Signed OUT, no authoritative /whoami can ever arrive
            // (`fetchAccountInfo` throws unauthorized without a session), so
            // waiting would suppress the inbox for the whole session, every
            // session, e.g. after tapping the subscribe banner and then
            // cancelling sign-in. Show the inbox; the latch stays armed and
            // is consumed by the entitlement-aware path after a sign-in.
            if !hasTabMailSession, selection == nil { selection = initialSelection }
        case .noLatch:
            break
        }
    }

    // Sync status values come from RootView via @Environment so they survive
    // sidebar collapse/unmount. See SyncStatusObservationModifier.
    @Environment(\.syncPhase) private var statusPhase
    @Environment(\.lastSync) private var statusLast
    @Environment(\.syncFailed) private var statusFailed
    @Environment(\.syncNow) private var statusNow

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $selection) {
                Group {
                    // Subscribe prompt (wording via `subscribeBannerTitle`).
                    // - Signed-out users: always show (the tap routes to sign-in).
                    // - Signed-in users: show only after whoami has authoritatively
                    //   reported subscription state at least once (persisted across
                    //   launches). Before that, `hasActiveSubscription` defaults to
                    //   the last-known value from UserDefaults — on first-ever launch
                    //   that's `false`, which would flash the banner. Gating on
                    //   `hasCheckedSubscription` hides the banner until we know.
                    if !hasTabMailSession || (hasCheckedSubscription && !hasActiveSubscription) {
                        Section {
                            if showsTrialEndedCopy {
                                trialEndedBanner
                            } else {
                                Button(action: subscribeBannerTapped) {
                                    subscribeBannerLabel.padding(.vertical, 4)
                                }
                            }
                        }
                    }

                    // Fix Smart Notifications banner — shown only when the
                    // server-side Gmail push classifier has flagged at least
                    // one account in error state (refresh revoked / Gmail 401/
                    // 404/5xx / etc.). Mirrors the Free Trial banner layout
                    // above. Tap runs the metadata-scope OAuth flow again.
                    // Hidden while offline: the tap launches an OAuth flow
                    // that cannot complete without network, and a consent
                    // banner shown to a user with no internet is a misleading
                    // call-to-action — the real fix is "reconnect to WiFi"
                    // not "re-consent". `NetworkMonitor` is `@Observable`, so
                    // the view re-renders when connectivity flips.
                    if hasCompletedFirstConsentScan
                        && !pushConsentErrorEmails.isEmpty
                        && NetworkMonitor.shared.isConnected {
                        Section {
                            Button {
                                Task { @MainActor in
                                    guard !isFixingPushConsent else { return }
                                    isFixingPushConsent = true
                                    defer { isFixingPushConsent = false }
                                    // Provider-agnostic consent sweep —
                                    // iterates every push-capable account
                                    // (Gmail + Outlook today) and dispatches
                                    // to the correct per-provider OAuth
                                    // flow for any account in error/missing.
                                    _ = await PushNotificationService.shared
                                        .ensurePushConsentForAllAccounts(auth: OAuthService())
                                    // Let the scan's `.onReceive` handler be
                                    // authoritative for banner state — it
                                    // posts the current error-email list,
                                    // which correctly stays populated when
                                    // any account failed to consent (transient
                                    // errors, server misconfiguration, etc).
                                    // Previously we force-cleared to empty
                                    // here, which raced the onReceive and
                                    // hid the banner after failed re-consent
                                    // attempts.
                                    await PushNotificationService.shared
                                        .checkPushConsentStatusForForeground()
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "exclamationmark.bubble.fill")
                                        .font(.title3)
                                        .foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Fix Smart Notifications")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Palette.textColor)
                                        Text(pushConsentErrorEmails.count == 1
                                             ? "Reconnect \(pushConsentErrorEmails[0])"
                                             : "\(pushConsentErrorEmails.count) accounts need to reconnect")
                                            .font(.caption)
                                            .foregroundStyle(Palette.textMuted)
                                    }
                                    Spacer()
                                    if isFixingPushConsent {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Palette.textMuted)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .disabled(isFixingPushConsent)
                        }
                    }

                    // Unified mailboxes
                    if !navigationStore.accounts.isEmpty {
                        Section {
                            ForEach(unifiedRoles, id: \.self) { role in
                                NavigationLink(value: MailboxSelection.unified(role)) {
                                    UnifiedFolderRow(role: role, unreadCount: unreadCount(for: role))
                                }
                            }
                            if !navigationStore.outboxMessages.isEmpty {
                                NavigationLink(value: MailboxSelection.outbox) {
                                    OutboxSidebarRow(count: navigationStore.outboxMessages.count,
                                                     hasFailures: navigationStore.outboxMessages.contains { $0.outboxStatus == .failed })
                                }
                            }
                        }
                    }

                    // Favorite folders
                    if !favoriteFolders.isEmpty {
                        Section("Favorites") {
                            ForEach(favoriteFolders) { folder in
                                NavigationLink(value: MailboxSelection.folder(folder)) {
                                    FolderRow(folder: folder)
                                }
                                .contextMenu {
                                    Button {
                                        Task { await navigationStore.setFavorite(folder, isFavorite: false) }
                                    } label: {
                                        Label("Remove from Favorites", systemImage: "star.slash")
                                    }
                                }
                            }
                        }
                    }

                    // App sections
                    Section {
                        if let tutorialRowState {
                            TutorialSidebarRow(state: tutorialRowState) {
                                showsTutorialReplay = true
                            }
                        }

                        if hasTabMailSession {
                            NavigationLink(value: MailboxSelection.account) {
                                Label("TabMail Account", systemImage: "person.crop.circle")
                            }

                            NavigationLink(value: MailboxSelection.prompts) {
                                Label("TabMail Settings", systemImage: "brain")
                            }
                        } else {
                            Button {
                                showSignInSheet = true
                            } label: {
                                Label("Sign in to TabMail", systemImage: "sparkles")
                            }
                        }

                        NavigationLink(value: MailboxSelection.settings) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Label("Email Accounts", systemImage: "at")
                                    Spacer()
                                    // Visual-alerts warning — push is ON but iOS
                                    // has no visual surface enabled, so the NSE
                                    // can't run. Trailing marker (before the
                                    // chevron); the full warning + fix lives in
                                    // Email Accounts settings.
                                    if hasCheckedVisualAlerts && visualAlertsHintVisible {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.orange)
                                            .font(.caption)
                                    }
                                    if UserDefaults.standard.bool(forKey: "isLargeInbox") {
                                        Image(systemName: "exclamationmark.circle.fill")
                                            .foregroundStyle(.orange)
                                            .font(.caption)
                                    }
                                }
                                if isBackfillInProgress {
                                    ProgressView(value: aggregateBackfillFraction)
                                        .tint(Theme.accent)
                                        .padding(.top, 2)
                                        .padding(.leading, 8)
                                    Text(backfillStatusText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 8)
                                }
                            }
                        }

                        if hasTabMailSession {
                            NavigationLink(value: MailboxSelection.reminders) {
                                Label("Reminders", systemImage: "bell")
                            }
                            .popoverTip(RemindersMenuTip(), arrowEdge: .bottom)
                        }

                        NavigationLink(value: MailboxSelection.calendar) {
                            Label("Calendar", systemImage: "calendar")
                        }

                        NavigationLink(value: MailboxSelection.contacts) {
                            Label("Contacts", systemImage: "person.crop.circle")
                        }

                        // Every part done: the progress row above is gone, so replay
                        // is here, last before Debug (owner 2026-10-26).
                        if tutorialRowState == nil && !TutorialCoordinator.shared.isRunning {
                            Button {
                                showsTutorialReplay = true
                            } label: {
                                Label {
                                    Text("Replay Tutorial")
                                } icon: {
                                    Image(systemName: "graduationcap")
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .foregroundStyle(Theme.textPrimary)
                            .accessibilityIdentifier("tutorial-replay-row")
                        }

                        if DebugModeManager.shared.isUnlocked {
                            NavigationLink(value: MailboxSelection.debug) {
                                Label("Debug", systemImage: "ladybug")
                            }
                        }
                    }

                    // Per-account folders (collapsible)
                    ForEach(navigationStore.accounts) { account in
                        Section(isExpanded: Binding(
                            get: { expandedAccounts.contains(account.id) },
                            set: { isExpanded in
                                if isExpanded {
                                    expandedAccounts.insert(account.id)
                                } else {
                                    expandedAccounts.remove(account.id)
                                }
                            }
                        )) {
                            ForEach(foldersFor(account)) { folder in
                                NavigationLink(value: MailboxSelection.folder(folder)) {
                                    FolderRow(folder: folder)
                                }
                                .contextMenu {
                                    Button {
                                        Task { await navigationStore.toggleFavorite(folder) }
                                    } label: {
                                        if folder.isFavorite {
                                            Label("Remove from Favorites", systemImage: "star.slash")
                                        } else {
                                            Label("Add to Favorites", systemImage: "star")
                                        }
                                    }
                                }
                            }
                            let accountOutbox = navigationStore.outboxMessages.filter { $0.accountId == account.id }
                            if !accountOutbox.isEmpty {
                                NavigationLink(value: MailboxSelection.outboxForAccount(account.id)) {
                                    OutboxSidebarRow(count: accountOutbox.count,
                                                     hasFailures: accountOutbox.contains { $0.outboxStatus == .failed })
                                }
                            }
                        } header: {
                            Text(account.emailAddress)
                        }
                    }
                }
                .listRowBackground(Palette.boxBg)
            }
            .navigationTitle("Mailboxes")
            .navigationSubtitle(Text(SyncStatusFormatter.statusText(
                syncPhase: statusPhase,
                lastSyncCompletedAt: statusLast,
                lastSyncFailed: statusFailed,
                now: statusNow
            )).font(.subheadline))
            .scrollContentBackground(.hidden)
            .background(Palette.previewPaneBg)
        } content: {
            // Extracted into separate structs so NavigationStore refreshes in
            // MailNavigationView don't cascade into the content pane.
            // Without this, GRDB ValueObservation updates destroy the
            // NavigationStack in TabMailSettingsView, wiping pushed views.
            //
            // `.navigationDestination(item:)` is attached here — on the content
            // column's root view, outside the `MailContentColumn` selection
            // switch — so it's registered for every content-column selection
            // (inbox, folder, settings, etc), not just the inbox case. See
            // `pushedMessageId` doc comment above for why pill opens use this
            // instead of `selectedMessageId`.
            MailContentColumn(selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: inboxPush,
                              replyStartId: $replyStartId, emailsOpenBeside: sizeClass == .regular, accountPushed: pushedShowsAccount,
                              emailCovered: !pagesOverEmail.isEmpty)
                .environment(\.listPresentationWriter, listPresentation)
                .navigationDestination(item: $pushedMessageId) { id in
                    PushedMessageDestination(messageId: id)
                        .environment(\.listPresentationBesideDetail, listPresentation)
                        .environment(\.chatNavigationSlot, navigationSlot(.pushed))
                        // A linked email opens over it: pushed, it would take this email's place.
                        .showsNamedEmails(inNavigation: true)
                }
                .navigationDestination(isPresented: $pushedShowsAccount) { AccountPage() }
        } detail: {
            // Extracted into a separate struct so NavigationStore refreshes in
            // MailNavigationView don't cascade into the detail pane.
            // SwiftUI skips MessageDetailContainer.body when selectedMessageId
            // hasn't changed, even if the parent re-renders.
            NavigationStack(path: $pagesOverEmail) {
                MessageDetailContainer(selectedMessageId: selectedMessageId, notificationOpenedId: notificationOpenedId,
                                       notificationRfc822MessageId: notificationRfc822MessageId,
                                       replyStartId: $replyStartId)
                    .environment(\.listPresentationBesideDetail, listPresentation)
                    .environment(\.chatNavigationSlot, navigationSlot(.detail))
                    .navigationDestination(for: PageOverEmail.self) { page in
                        switch page.content {
                        case .email(let id):
                            PushedMessageDestination(messageId: id)
                                .environment(\.listPresentationBesideDetail, listPresentation)
                                .environment(\.chatNavigationSlot, navigationSlot(.overEmail(page)))
                        case .account:
                            AccountPage()
                        }
                    }
            }
        }
        .background(Palette.previewPaneBg)
        .onChange(of: selection) { oldValue, newValue in
            // Clear the detail pane when the user navigates between folders
            // / mailboxes. EXCEPT: when a notification-tap handler programm-
            // atically sets `selection = .unified(.inbox)` alongside a
            // `selectedMessageId` in the same tick, we must not clobber
            // the assignment. `isHandlingNotificationDeepLink` is raised
            // by the handler right before the selection change and lowered
            // right after — gives us a tight window of "this selection
            // change is mine, leave it alone."
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[NavAccount] selection changed \(String(describing: oldValue)) → \(String(describing: newValue))")
            }
            if isHandlingNotificationDeepLink {
                isHandlingNotificationDeepLink = false
            } else {
                selectedMessageId = nil
            }
        }
        .onChange(of: selectedMessageId) { _, newId in
            // The email went, and what it opened with it.
            if newId == nil { pagesOverEmail = [] }
            notificationOpenedId = MessageDetailViewModel.keptAfterSelecting(newId, held: notificationOpenedId)
            replyStartId = MessageDetailViewModel.keptAfterSelecting(newId, held: replyStartId)
            // The read an inbox open made before its chat slid in is held only while that open is the
            // selection (ios#1757).
            ChatOpenPreparation.shared.selectionChanged(to: newId)
        }
        // A screen pushed over the chat (an email pill's email, the account page) ends the Reply
        // tag's request too: the user left the chat. The open, not the chat's disappear, says so
        // (ADR-IOS-054: the collapsed split view sends the chat a disappear it then builds again).
        .onChange(of: pushedMessageId) { _, pushed in
            if pushed != nil { replyStartId = nil }
        }
        .onChange(of: pushedShowsAccount) { _, shown in
            if shown { replyStartId = nil }
        }
        .modifier(NavigationNotificationHandlers(selection: $selection, pushAccount: { push(.account) }))
        .fullScreenCover(isPresented: $showsTutorialReplay) {
            TutorialWelcomeView(onStart: {
                await TutorialCoordinator.shared.start(.actOnEmail, hasTabMailSession: TabMailAuthService.hasSession())
                showsTutorialReplay = false
            }, onSkip: {
                showsTutorialReplay = false
            }, isReplay: true)
        }
        .trialFeedbackSheetHost()
        .sheet(isPresented: $showSignInSheet) {
            TabMailLoginView {
                showSignInSheet = false
                NotificationCenter.default.post(name: .tabMailDidSignIn, object: nil)
            }
        }
        .onChange(of: AISubscriptionGate.shared.isActive, initial: true) { _, newValue in
            hasActiveSubscription = newValue
        }
        .onChange(of: AISubscriptionGate.shared.hasCheckedOnce, initial: true) { _, newValue in
            hasCheckedSubscription = newValue
        }
        .onChange(of: AISubscriptionGate.shared.trialHasEnded, initial: true) { _, newValue in
            trialHasEnded = newValue
        }
        .onChange(of: AISubscriptionGate.shared.lastAuthoritativeApplyAt, initial: true) { _, _ in
            // Consume the plan-picker latch (set by the signed-out subscribe
            // banner or the AI-consent screen) — entitlement-aware, and
            // event-driven off the gate's authoritative-apply marker instead
            // of the old mount-time `.task` + 100 ms sleep, which navigated
            // on the hydrated default and sent active subscribers to the
            // paywall (issue #56). `initial: true` covers a /whoami applied
            // before this view mounted; later applies re-fire the change.
            consumePendingPlanNavigation()
        }
        .onSignal(.emailPillTapped) { notification in
            // The one handler that opens it, mounted on every screen. A real push, NOT
            // `selectedMessageId` — see doc comment on `pushedMessageId` above.
            guard let realId = notification.userInfo?["realId"] as? String else { return }
            // #309: a saved draft opens in its compose cover, not as a pushed message.
            // Search, an email's card and an email opened by `pushedMessageId` show it over themselves (ios#2406, ios#2432).
            if let header = DraftOpenPreparation.draftsHeader(messageId: realId) {
                guard !NamedEmailInFront.shared.open(.draft(header)) else { return }
                pillDraftOpen = DraftOpenRequest(source: .header(header))
                return
            }
            // An open conversation shows its own email: never a second page of it (ios#2409).
            let inPopover = notification.userInfo?[NamedEmailInFront.inPopoverKey] != nil
            guard !NamedEmailInFront.shared.showInOpenConversation(realId, tappedInPopover: inPopover),
                  !NamedEmailInFront.shared.open(.email(realId)) else { return }
            push(.email(realId))
        }
        .fullScreenCover(item: $pillDraftOpen) { open in
            DraftComposePresenter(source: open.source)
        }
        .onSignal(.templatePillOpenTapped) { notification in
            // InboxView's matching listener collapses the chat surface; this one presents the
            // detail sheet. Search, an email's card and an email opened by `pushedMessageId` show it over themselves (ios#2434).
            guard let templateId = notification.userInfo?["templateId"] as? String,
                  !NamedEmailInFront.shared.open(.template(templateId)) else { return }
            templateSheetItem = TemplateSheetItem(id: templateId)
            BackgroundSyncLogger.logDebug("[MailNavigationView] Template pill Open Template: \(templateId.prefix(30))")
        }
        .sheet(isPresented: Binding(
            get: { TutorialCoordinator.shared.showsActionRule },
            set: { TutorialCoordinator.shared.showsActionRule = $0 })) {
            // Guided tutorial "See rule": where action rules live, with the sample rule.
            NavigationStack {
                ActionRulesView(tutorialRule: TutorialCoordinator.sampleDeleteRule)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            TutorialSheetDoneButton { TutorialCoordinator.shared.showsActionRule = false }
                        }
                    }
            }
        }
        .sheet(isPresented: Binding(
            get: { TutorialCoordinator.shared.highlightsChatViewSwitch },
            set: { _ in })) {
            // Guided tutorial, chat view: the Chat View switch as a short last step. The step
            // closes it (Finish or Skip tutorial), never a swipe.
            TutorialChatViewSwitchSheet()
        }
        .sheet(item: $templateSheetItem) { item in
            TemplateSheet(templateId: item.id) { templateSheetItem = nil }
        }
        .onSignal(.proactiveNotificationTapped) { notification in
            handleNotificationDeepLink(notification.userInfo)
        }
        .onSignal(.notificationTapUnresolved) { notification in
            // MessageDetailViewModel's resolve ladder exhausted for a
            // notification-tap open (NSE never staged it, sync hasn't landed
            // it yet). Only pop when the unresolved id still matches the
            // currently-pushed message — guards against popping an unrelated
            // open (e.g. the user already navigated elsewhere and a stale VM
            // fires late). Decision extracted to the testable
            // `shouldPopForUnresolvedTap` helper. Land on the inbox; the
            // message appears at the top once sync catches up.
            // Over an open Search the email is in Search's cover: Search closes, and the inbox shows here too.
            let postedId = notification.userInfo?["messageId"] as? String
            guard NamedEmailInFront.shared.leaveSearch(forUnresolved: postedId) || MessageDetailViewModel.shouldPopForUnresolvedTap(
                postedId: postedId,
                selectedId: selectedMessageId
            ) else { return }
            BootProfiler.mark("notifTap: unresolved → falling back to inbox")
            selectedMessageId = nil
            selection = .unified(.inbox)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pushConsentErrorsDetected).receive(on: DispatchQueue.main)) { notification in
            if let emails = notification.userInfo?["emails"] as? [String] {
                pushConsentErrorEmails = emails
            }
            // Any post on this notification = authoritative server data
            // (either a consent_error notification tap or a successful scan).
            // The service suppresses posts when no probe was authoritative, so
            // reaching this handler means it's safe to unhide the banner.
            hasCompletedFirstConsentScan = true
            // Drain the cold-start store here too — if the app was ALREADY
            // running when the tap fired (warm path), `.onReceive` handles
            // it immediately, but `AppDelegate.didReceive` still stashed a
            // copy for cold-start safety. Consume so it doesn't leak into
            // a future cold-launch and replay stale state.
            _ = PendingConsentErrorStore.consume()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pushConsentExplainerNeeded).receive(on: DispatchQueue.main)) { notification in
            guard let email = notification.userInfo?["email"] as? String,
                  let providerRaw = notification.userInfo?["provider"] as? String else { return }
            // Two alert modifiers because the explainer copy + OAuth
            // provider differ per provider; the notification itself is
            // provider-agnostic.
            switch providerRaw {
            case "gmail":   pendingConsentExplainerEmail = email
            case "outlook": pendingOutlookConsentExplainerEmail = email
            default: break
            }
        }
        .modifier(GmailPushConsentExplainerAlert(email: $pendingConsentExplainerEmail))
        .modifier(OutlookPushConsentExplainerAlert(email: $pendingOutlookConsentExplainerEmail))
        .task {
            // Drain any cold-start consent-error emails stashed by the
            // AppDelegate tap handler (see PendingConsentErrorStore). If
            // the app was launched by tapping a consent_error push, the
            // NotificationCenter event fired before this view mounted, so
            // the live `.onReceive` above missed it.
            let pending = PendingConsentErrorStore.consume()
            if !pending.isEmpty {
                pushConsentErrorEmails = pending
                // Cold-start tap is authoritative (server pushed consent_error
                // to the device). Unhide the banner immediately without waiting
                // for the initial scan below.
                hasCompletedFirstConsentScan = true
            }
            // Initial, non-interactive scan on first appear. Posts
            // `.pushConsentErrorsDetected` when any account is in error;
            // the onReceive above populates the banner state.
            await PushNotificationService.shared.checkPushConsentStatusForForeground()
        }
        // Separate task so the (local, fast) hint check is NOT blocked behind
        // the network-gated consent scan above. See the notification-service enhancement
        .task { await refreshVisualAlertsHint() }
        .onChange(of: scenePhase) { _, newPhase in
            // Returning from iOS Settings (where the user may have just toggled
            // Banners / Lock Screen / Notification Center) comes back through
            // scenePhase `.active`. Re-check so the Email Accounts warning icon
            // reflects the current settings. Local + non-blocking. (The
            // silent↔nse re-registration rides the foreground resub in
            // SyncScheduler.startForegroundPolling — see the notification-service enhancement)
            if newPhase == .active {
                Task { await refreshVisualAlertsHint() }
            }
        }
        .onChange(of: navigationStore.accounts.isEmpty) { _, isEmpty in
            // Sign-out (or last-account-removed) path: clear banner state.
            // Without this, a pending consent-error from before sign-out
            // would remain visible even though no accounts exist to re-
            // consent. The banner's button would no-op on tap (ensure*
            // iterates an empty account list).
            if isEmpty {
                pushConsentErrorEmails = []
            } else {
                // Sign-back-in or first-account-add path. `.task` above
                // only fires on view mount — when the account list
                // transitions from empty → non-empty while the view is
                // already on screen (e.g., Settings sheet dismissed with a
                // fresh sign-in), re-run the scan so the banner reflects
                // fresh server state.
                Task {
                    await PushNotificationService.shared.checkPushConsentStatusForForeground()
                }
            }
        }
        .onAppear {
            // Consume any deep link stored during cold start (notification tap
            // before MailNavigationView was mounted). Not in the tutorial's
            // demo: a tap there ends the tutorial (RootView) and the restored
            // inbox opens the email.
            guard !TutorialCoordinator.shared.isRunning else { return }
            if let pending = PendingDeepLinkStore.consume() {
                switch pending {
                case .message(let id, let accountId, let rfc822MessageId):
                    // Route cold-start message taps through the SAME handler as the
                    // warm path (`.proactiveNotificationTapped`) so they get the
                    // provider-id resolve ladder + account scoping. The old naive
                    // `fetchOne(key: id)` used the PROVIDER id as a composite PK
                    // (never matched) and silently fell back to inbox.
                    var info: [AnyHashable: Any] = ["messageId": id]
                    if let accountId { info["accountId"] = accountId }
                    info[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] = rfc822MessageId
                    handleNotificationDeepLink(info)
                case .inbox:
                    selection = .unified(.inbox)
                    BackgroundSyncLogger.logDebug("[MailNav] Cold-start deep link: navigating to inbox")
                }
            }
        }
        // Last, so the covers above are inside it too.
        .modifier(ChatNewEmailReturnHost())
    }

    // MARK: - Tutorial

    /// The sidebar tutorial row, hidden while the tutorial itself runs.
    private var tutorialRowState: TutorialRowState? {
        let tutorial = TutorialCoordinator.shared
        guard !tutorial.isRunning else { return nil }
        return tutorial.rowState
    }


    // MARK: - Notification visibility hint

    /// Refresh the visual-alerts warning state from the live iOS notification
    /// settings. `visualAlertsHintVisible` is true when the in-app push toggle
    /// is ON but no visual surface is enabled (so notifications can't present /
    /// the NSE can't run) — it drives the warning icon on the Email Accounts
    /// row. Local + cheap — safe to call on appear and on every foreground.
    @MainActor
    private func refreshVisualAlertsHint() async {
        let toggleOn = UserDefaults.standard.object(forKey: PushConfig.pushNotificationsEnabledKey) as? Bool ?? false
        guard toggleOn else {
            visualAlertsHintVisible = false
            hasCheckedVisualAlerts = true
            return
        }
        let visualOn = await PushNotificationService.shared.visualAlertsEnabled()
        visualAlertsHintVisible = !visualOn
        hasCheckedVisualAlerts = true
    }

    // MARK: - Deep Link

    private func handleNotificationDeepLink(_ userInfo: [AnyHashable: Any]?) {
        // A notification tap during the guided tutorial ends it (owner V5;
        // RootView does, as it is mounted through the tutorial's splash and
        // finish screens too). The pending link stays stored: the restored
        // inbox's MailNavigationView consumes it on appear and opens the email.
        guard !TutorialCoordinator.shared.isRunning else { return }
        // Consume the pending store so onAppear doesn't double-navigate
        _ = PendingDeepLinkStore.consume()

        guard let messageId = userInfo?["messageId"] as? String, !messageId.isEmpty else {
            // No messageId → just land in inbox (no detail to open). An open Search closes for it, or stays with what is
            // over it (ios#2458).
            guard !NamedEmailInFront.shared.open(.reminder(tap: userInfo ?? [:])) else { return }
            selection = .unified(.inbox)
            BackgroundSyncLogger.logDebug("[MailNav] Notification deep link: navigating to inbox")
            return
        }

        // Push the detail view IMMEDIATELY — no resolve gates navigation
        // (2026-07-04, boot_logs 7: the old resolve-then-push held the user on
        // the inbox for the whole ladder — 586ms stagedWait, 1.5s+ merge
        // fallback — with nothing on screen). The push payload's `messageId`
        // is the PROVIDER id (Gmail id / Graph AQMk… / IMAP UID), NOT the
        // composite MessageHeader.id the detail view expects:
        // - In-memory staged snapshot hit, from a notification without a
        //   Message-ID → push the composite id directly.
        // - Otherwise → push the sentinel-prefixed provider id. A staged hit (fresh
        //   push, the common case) is still in the first frame; else the detail view
        //   shows the loading skeleton while MessageDetailViewModel runs the
        //   resolve ladder (`resolveProviderTap` — durable indexed read →
        //   bounded staged/durable poll → merge fallback) and dissolves to
        //   content. If the ladder exhausts (NSE never staged it AND sync
        //   hasn't landed it yet), the VM posts `.notificationTapUnresolved`
        //   and the `.onReceive` below pops the detail view back to the inbox
        //   — the message appears there once sync lands. Message-Not-Found
        //   (with Retry) is a backstop for non-tap opens / that observer not
        //   being mounted, not the primary outcome for a tap anymore.
        BootProfiler.mark("notifTap: deep link received \(messageId.prefix(24))")
        // `accountId` disambiguates the provider id: an IMAP UID is a per-mailbox
        // small integer that COLLIDES across accounts, so without it a tap on
        // account A's push could open account B's message. Present in the push
        // payload (proven by MARK_READ, `AppDelegate.swift:124`). A `nil`
        // accountId (legacy tray, bare watchdog fallback, a reminder from an old
        // build) now FAILS CLOSED — no messageId-only global match; the tap
        // falls through to the sentinel, whose ladder also fails closed, so it
        // lands on the inbox instead of risking a cross-account open (UID sweep).
        // The routing decision itself is the pure, testable `notificationOpenId`.
        let accountId = userInfo?["accountId"] as? String
        let rfc822MessageId = userInfo?[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] as? String
        let openId = MessageDetailViewModel.notificationOpenId(
            messageId: messageId,
            accountId: accountId,
            rfc822MessageId: rfc822MessageId,
            stagedRows: NSEDataBridge.latestStagedRows.withLock { $0 }
        )
        // An open Search stays over whatever the navigation opens: the email opens over Search (ios#2458).
        guard !NamedEmailInFront.shared.open(.tapped(id: openId, rfc822MessageId: rfc822MessageId, tap: userInfo ?? [:])) else { return }
        let isSentinel = openId.hasPrefix(MessageDetailViewModel.notificationTapIdPrefix)
        // Commit both state changes in the same tick. Raise the flag first so
        // `.onChange(of: selection)` skips its `selectedMessageId = nil` wipe —
        // otherwise the wipe fires between the two assignments and the detail
        // view momentarily goes blank. ONLY raise it when `selection` actually
        // changes: if it's already `.inbox` (cold-start default, or a tap while
        // already on the inbox), the assignment is a no-op → `.onChange` never
        // fires to lower the flag → it stays stuck `true` and suppresses the NEXT
        // genuine folder-nav wipe, stranding the detail pane on a stale message
        // (multi-column layouts).
        if selection != .unified(.inbox) {
            isHandlingNotificationDeepLink = true
            selection = .unified(.inbox)
        }
        BootProfiler.mark(isSentinel
            ? "notifTap: pushed instantly (staged first frame, or skeleton) \(messageId.prefix(24))"
            : "notifTap: pushed instantly (staged) \(messageId.prefix(24))")
        // Also when this email is the selection already and a page it opened covers it.
        pagesOverEmail = []
        notificationOpenedId = openId
        notificationRfc822MessageId = rfc822MessageId
        selectedMessageId = openId
        BackgroundSyncLogger.logDebug("[MailNav] Notification deep link: navigating to message \(messageId.prefix(30))")
    }

    // MARK: - Helpers

    /// True when ActiveBodyQueue has pending items. Drives sidebar indexing indicator.
    private var isBackfillInProgress: Bool {
        state.isBodyFetchActive
    }

    /// Aggregate backfill fraction across all accounts (folder scan fraction × FTS fraction).
    private var aggregateBackfillFraction: Double {
        let values = Array(state.backfillProgressByAccount.values)
        guard !values.isEmpty else { return 1.0 }
        let totalEmails = values.reduce(0) { $0 + $1.totalEmails }
        let totalIndexed = values.reduce(0) { $0 + $1.ftsIndexed }
        guard totalEmails > 0 else { return 0.0 }
        return min(1.0, Double(totalIndexed) / Double(totalEmails))
    }

    private var backfillStatusText: String {
        let values = Array(state.backfillProgressByAccount.values)
        let totalEmails = values.reduce(0) { $0 + $1.totalEmails }
        let totalIndexed = values.reduce(0) { $0 + $1.ftsIndexed }
        if totalEmails > 0 {
            let pct = Int(Double(totalIndexed) / Double(totalEmails) * 100)
            return "\(totalIndexed.formatted())/\(totalEmails.formatted()) indexed (\(pct)%)"
        }
        return "Email indexing in progress"
    }

    private var favoriteFolders: [Folder] {
        navigationStore.folders.filter { $0.isFavorite }
    }

    private func unreadCount(for role: FolderRole) -> Int {
        navigationStore.folders.filter { $0.role == role }.reduce(0) { $0 + $1.unreadCount }
    }

    private func foldersFor(_ account: Account) -> [Folder] {
        let filtered = navigationStore.folders
            .filter { $0.accountId == account.id }
        let roleOrder: [FolderRole] = [.inbox, .sent, .drafts, .archive, .trash, .spam, .custom]
        return filtered.sorted { a, b in
            let ai = roleOrder.firstIndex(of: a.role) ?? roleOrder.count
            let bi = roleOrder.firstIndex(of: b.role) ?? roleOrder.count
            return ai < bi
        }
    }

}

// MARK: - Navigation Notification Handlers

/// Bundles the sidebar navigation notifications into one modifier. Extracted
/// from `MailNavigationView.body` so the four `.onReceive` handlers don't bloat
/// the already-large body modifier chain past the Swift type-checker's limit.
private struct NavigationNotificationHandlers: ViewModifier {
    @Binding var selection: MailboxSelection?
    let pushAccount: () -> Void

    func body(content: Content) -> some View {
        content
            .onSignal(.navigateToSettings) { _ in
                selection = .settings
            }
            .onSignal(.navigateToAccount) { _ in
                // ADR-IOS-054: a real push, not a `selection = .account` write —
                // the List(selection:) binding can reconcile a programmatic
                // selection away mid re-render, cancelling the dashboard's
                // `.task`. Skip the push when the sidebar already shows Account.
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[NavAccount] navigateToAccount → push (selection=\(String(describing: selection)))")
                }
                guard selection != .account else { return }
                pushAccount()
            }
            .onSignal(.navigateToPlanPicker) { _ in
                selection = .planPicker
            }
            .onSignal(.navigateToAIProvider) { _ in
                // BYOK setup needs BOTH provider selection and keys, which live
                // together in TabMail Settings' "AI Provider" section. Land on
                // that page and flag it to scroll to the section.
                UserDefaults.standard.set(true, forKey: TabMailSettingsView.pendingScrollAIProviderKey)
                selection = .prompts
            }
    }
}

// MARK: - Content Column Container

/// Isolated from MailNavigationView's NavigationStore observation so that GRDB
/// writes don't cascade into the content pane's NavigationStack (which would
/// destroy pushed views like PromptHistoryView).
private struct MailContentColumn: View {
    let selection: MailboxSelection?
    @Binding var selectedMessageId: String?
    @Binding var pushedMessageId: String?
    @Binding var replyStartId: String?
    /// The split view is expanded: an opened email shows beside the content column, not over it.
    let emailsOpenBeside: Bool
    /// The account page is pushed on this navigation (`pushedShowsAccount`).
    let accountPushed: Bool
    /// A page the selected email opened covers it (`pagesOverEmail`).
    let emailCovered: Bool

    var body: some View {
        switch selection {
        case .unified, .folder:
            if let selection {
                InboxColumnResolver(selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: $pushedMessageId,
                                    replyStartId: $replyStartId, emailsOpenBeside: emailsOpenBeside, accountPushed: accountPushed, emailCovered: emailCovered)
                    .id(selection)
            }
        case .outbox:
            OutboxView(accountId: nil)
        case .outboxForAccount(let accountId):
            OutboxView(accountId: accountId)
        default:
            SettingsContentColumn(selection: selection)
        }
    }
}

/// Handles non-inbox content selections. Has no NavigationStore dependency,
/// so its body is skipped entirely when selection hasn't changed.
/// No NavigationStack here — the NavigationSplitView provides its own
/// navigation for each column. Adding one causes invisible navigation
/// (no animation, no back button) in compact mode.
private struct SettingsContentColumn: View {
    let selection: MailboxSelection?

    var body: some View {
        switch selection {
        case .account:
            AccountPage()
        case .planPicker:
            PlanPickerView()
        case .prompts:
            TabMailSettingsView()
        case .settings:
            SettingsView()
        case .reminders:
            RemindersSettingsView()
        case .calendar:
            CalendarPickerView()
        case .contacts:
            ContactContainerPickerView()
        case .debug:
            DebugMenuView()
        default:
            ContentUnavailableView("Select a Mailbox", systemImage: "tray", description: Text("Choose a folder from the sidebar"))
        }
    }
}

/// The TabMail Account page, from the sidebar and from a push.
private struct AccountPage: View {
    var body: some View {
        // Show the demo-specific dashboard
        // (calls remaining, exit demo, AI status) when demo is active.
        if DemoModeStore.shared.isActive {
            DemoAccountDashboardView()
        } else {
            AccountDashboardView()
        }
    }
}

/// Resolves inbox/folder selection to title + matching folders via NavigationStore.
/// Isolated so only inbox views observe NavigationStore, not settings views.
private struct InboxColumnResolver: View {
    let selection: MailboxSelection
    @Binding var selectedMessageId: String?
    @Binding var pushedMessageId: String?
    @Binding var replyStartId: String?
    let emailsOpenBeside: Bool
    let accountPushed: Bool
    let emailCovered: Bool
    @Environment(NavigationStore.self) private var navigationStore

    var body: some View {
        let (title, matchingFolders) = resolve(selection)
        InboxView(title: title, folders: matchingFolders, selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: $pushedMessageId,
                  replyStartId: $replyStartId, emailsOpenBeside: emailsOpenBeside, accountPushed: accountPushed, emailCovered: emailCovered)
    }

    private func resolve(_ selection: MailboxSelection) -> (String, [Folder]) {
        switch selection {
        case .unified(let role):
            let matching = navigationStore.folders.filter { $0.role == role }
            return (unifiedTitle(for: role), matching)
        case .folder(let folder):
            let fresh = navigationStore.folders.first { $0.id == folder.id } ?? folder
            return (fresh.name, [fresh])
        case .account, .planPicker, .prompts, .settings, .reminders, .calendar, .contacts, .debug, .outbox, .outboxForAccount:
            return ("", [])
        }
    }

    private func unifiedTitle(for role: FolderRole) -> String {
        switch role {
        case .inbox: return "All Inboxes"
        case .archive: return "All Archive"
        case .sent: return "All Sent"
        case .drafts: return "All Drafts"
        case .trash: return "All Trash"
        case .spam: return "All Spam"
        case .custom: return "All Folders"
        }
    }
}

// MARK: - Unified Folder Row

private struct UnifiedFolderRow: View {
    let role: FolderRole
    let unreadCount: Int

    var body: some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            if unreadCount > 0 {
                Text("\(unreadCount)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.accent)
                    .clipShape(Capsule())
            }
        }
    }

    private var title: String {
        switch role {
        case .inbox: return "All Inboxes"
        case .archive: return "All Archive"
        case .sent: return "All Sent"
        case .drafts: return "All Drafts"
        case .trash: return "All Trash"
        case .spam: return "All Spam"
        case .custom: return "All Folders"
        }
    }

    private var icon: String {
        switch role {
        case .inbox: return "tray.2"
        case .sent: return "paperplane"
        case .drafts: return "doc"
        case .trash: return "trash"
        case .archive: return "archivebox"
        case .spam: return "xmark.bin"
        case .custom: return "folder"
        }
    }
}

// MARK: - Folder Row (per-account)

private struct FolderRow: View {
    let folder: Folder

    var body: some View {
        HStack {
            Image(systemName: iconFor(folder.role))
            Text(folder.name)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if folder.unreadCount > 0 {
                Text("\(folder.unreadCount)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.accent)
                    .clipShape(Capsule())
            }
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

// MARK: - Outbox Sidebar Row

private struct OutboxSidebarRow: View {
    let count: Int
    let hasFailures: Bool

    var body: some View {
        HStack {
            Label("Outbox", systemImage: "paperplane.circle")
            Spacer()
            Text("\(count)")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(hasFailures ? Color.red : Theme.accent)
                .clipShape(Capsule())
        }
    }
}

// MARK: - Detail Pane Container

/// Isolated from MailNavigationView's observation so that GRDB writes
/// don't cascade into the detail pane. SwiftUI compares its stored inputs (the selection, the
/// notification's open and the Reply tag's request) and skips body re-evaluation when none changed.
private struct MessageDetailContainer: View {
    let selectedMessageId: String?
    /// The id a notification tap opened, while it is the selection.
    var notificationOpenedId: String?
    /// The Message-ID of the email that open is looking for.
    var notificationRfc822MessageId: String?
    /// The id the inbox's Reply tag opened, until its chat's request ends (`ChatReplyStart`).
    @Binding var replyStartId: String?

    var body: some View {
        if let messageId = selectedMessageId {
            MessageDetailResolvedContent(
                messageId: messageId, opensWithSkeletonDwell: false,
                expectedRfc822MessageId: messageId == notificationOpenedId ? notificationRfc822MessageId : nil,
                highlightsMessage: messageId == notificationOpenedId,
                startsReply: messageId == replyStartId,
                replyStartEnded: { if replyStartId == messageId { replyStartId = nil } })
        } else {
            ContentUnavailableView("Select a Message", systemImage: "envelope", description: Text("Choose a message to read"))
        }
    }
}

/// Resolves a concrete (non-nil) message id to its content through
/// `MessageOpenView`, which opens a Drafts message in the draft editor and
/// anything else as a chat or in today's detail, for every open path.
///
/// Shared by two call sites:
/// - `MessageDetailContainer` — the detail column's selection-driven content
///   (`selectedMessageId`, i.e. inbox row taps / notification deep links).
/// - `PushedMessageDestination` — a programmatic push, i.e. chat email-pill opens
///   (`pagesOverEmail` over an open email, else `pushedMessageId`). See
///   `pushedMessageId` doc comment on `MailNavigationView` for why pill opens
///   use a real navigation push instead of riding `selectedMessageId`.
///
/// The content keeps the identity it was opened with when its email moves
/// (`OpenedMessage`), so the open detail, its compose cover and its chat are
/// never rebuilt by a move.
private struct MessageDetailResolvedContent: View {
    let messageId: String
    let opensWithSkeletonDwell: Bool
    var expectedRfc822MessageId: String? = nil
    /// Opened from a notification or an email reference: the chat scrolls to it and highlights
    /// it.
    var highlightsMessage = false
    /// Opened by the inbox's Reply tag (`ChatReplyStart`).
    var startsReply = false
    var replyStartEnded: (() -> Void)? = nil
    @State private var openedMessage = OpenedMessage()
    @Environment(\.chatNavigationSlot) private var navigationSlot

    var body: some View {
        MessageOpenView(
            messageId: openedMessage.currentId(for: messageId),
            expectedRfc822MessageId: expectedRfc822MessageId,
            opensWithSkeletonDwell: opensWithSkeletonDwell,
            highlightsMessage: highlightsMessage,
            startsReply: startsReply, replyStartEnded: replyStartEnded)
            .id(openedMessage.identity(for: messageId))
            // The navigation's slot shows this open alone, by the id it opened on or the one its
            // email moved to (`ChatNavigationSlot.opens`).
            .environment(\.chatNavigationSlot, navigationSlot?.opening(openedMessage.ids(for: messageId)))
            .onReceive(NotificationCenter.default.publisher(for: .mailPointersMoved)) { notification in
                guard let moves = MailPointerMoves.posted(in: notification) else { return }
                openedMessage.follow(moves, input: messageId)
            }
            .onChange(of: messageId) { _, newInput in
                openedMessage.open(newInput)
            }
    }
}

/// The email an open detail shows, across moves of its row.
///
/// The detail's SwiftUI identity is the id it was OPENED with, not the id its
/// row has now. A move (`.mailPointersMoved`: a provider move's finish, a UID
/// repair, the server's copy replacing a sent or saved email's placeholder)
/// can change the row's id while the user reads, replies or chats, and a
/// changed identity would rebuild the view and drop that work. The input may
/// follow the move (the selection, `HeaderRekeyReceiver`) or keep the id it
/// was opened with (a pushed open, a selection a page covers); both map to the
/// same identity and the same current row. A different input is a different open.
struct OpenedMessage: Equatable {
    /// The id the detail was opened with, once a move named it.
    private(set) var opened: String?
    /// The id its row has after the moves followed since.
    private(set) var current: String?
    /// The input at the last move. An input that keeps its id while a page covers its email
    /// (`HeaderRekeyReceiver.emailCovered`) can be neither of the two after a second move.
    private(set) var input: String?

    private func names(_ input: String) -> Bool {
        input == opened || input == current || input == self.input
    }

    /// The SwiftUI identity of the detail for `input`.
    func identity(for input: String) -> String {
        names(input) ? (opened ?? input) : input
    }

    /// The row to read and show for `input`.
    func currentId(for input: String) -> String {
        names(input) ? (current ?? input) : input
    }

    /// Every id the open shown for `input` goes by: `input`, and, for the same open, the id it opened
    /// on, the one its email moved to and the one the navigation named it by at that move.
    func ids(for input: String) -> Set<String> {
        names(input) ? Set([input, opened, current, self.input].compactMap { $0 }) : [input]
    }

    /// Follows the moves of one post, for the detail open on `input`.
    mutating func follow(_ moves: MailPointerMoves, input: String) {
        let shown = currentId(for: input)
        let next = moves.following(header: shown)
        guard next != shown else { return }
        if !names(input) { opened = input }
        current = next
        self.input = input
    }

    /// The detail now shows `input`. An input this state does not name is a
    /// new open, so the moves followed for the earlier one are forgotten: a
    /// later open of an id that moved away and came back reads that id.
    mutating func open(_ input: String) {
        if !names(input) { self = OpenedMessage() }
    }
}

/// Destination for programmatic (chat email-pill) message opens, pushed on the
/// email column's stack (`pagesOverEmail`) or, with no email selected, via
/// `.navigationDestination(item: $pushedMessageId)` on the content column's
/// root view. A genuine navigation-stack push — the inbox `List(selection:)`
/// has no way to revoke it. See `pushedMessageId` doc comment on
/// `MailNavigationView` for the full rationale.
struct PushedMessageDestination: View {
    let messageId: String
    /// A tapped notification's email, over Search (`NamedEmailInFront`): the Message-ID it is looking for.
    var expectedRfc822MessageId: String? = nil

    var body: some View {
        // An email reference opens the chat at that email, which glows briefly (as from
        // search); today's detail ignores it.
        MessageDetailResolvedContent(
            messageId: messageId, opensWithSkeletonDwell: true, expectedRfc822MessageId: expectedRfc822MessageId, highlightsMessage: true)
    }
}

/// Resolves a Drafts header to the local, editable `Draft` that owns it, for
/// `DraftOpenPreparation`. A draft this device owns reopens through its generation
/// placeholder or exact provider-native address; a draft written by another mail
/// app is first adopted (`ExternalDraftAdoption`, #217) and then resolves the same
/// way.
enum ServerDraftComposeLoader {
    /// The outcomes resolving a header can reach. `DraftOpenPreparation.Failure`
    /// keeps the same distinction one layer up rather than inventing a parallel
    /// vocabulary.
    ///
    /// 🚨 **`.noLocalCopy` AND `.resolveFailed` ARE NOT THE SAME ANSWER.** Until this
    /// split, `resolveLocallyAuthoredDraft` ended `} catch { openAuthority = nil }`,
    /// so a THROWN `dbPool.read` — a busy or suspended database, a provider error —
    /// rendered the very same authoritative "no editable copy of this draft was
    /// found" card as a genuine, fully-determined absence. That is never-drop
    /// clause 2's *"we could not determine the answer" treated as authoritative*,
    /// the single most repeated defect class in this codebase's history, and the
    /// neighbouring draft load already modelled the distinction with
    /// `DraftOpenPreparation.Failure.loadFailed`.
    enum Resolution: Equatable {
        /// A local, editable `Draft` was resolved AND re-authorized for this header.
        case authorized(LocallyAuthoredDraftOpenAuthority)
        /// AUTHORITATIVE ABSENCE. Every read completed and there is no local owner
        /// and nothing exact to adopt (the header changed or has no exact address).
        /// Fail closed honestly — no retry prompt.
        case noLocalCopy
        /// ⚑ NO REFERENCE — INVENTED, same rationale as
        /// `DraftOpenPreparation.Failure.loadFailed`. A read or a provider call
        /// THREW, so whether a local copy exists is UNKNOWN. Retryable, never
        /// authoritative.
        case resolveFailed
        /// The draft holds an attachment TabMail cannot carry (#241). Final, never
        /// retryable: the draft is edited in another app.
        case unsupportedAttachment
    }

    /// The decision the third state exists for, isolated from SwiftUI so the
    /// INVARIANT — *a throw is retryable, a completed read that found nothing is
    /// authoritative* — is pinned by tests in BOTH directions instead of only
    /// asserted in a comment.
    static func classify(
        _ outcome: Result<LocallyAuthoredDraftOpenAuthority?, any Error>
    ) -> Resolution {
        switch outcome {
        case .success(let authority?): .authorized(authority)
        case .success(nil): .noLocalCopy
        case .failure(let error) where error is DraftCopyUnsupportedAttachment: .unsupportedAttachment
        case .failure: .resolveFailed
        }
    }

    /// Returns the authority when this device provably holds an editable copy, `nil`
    /// when it provably does not, and THROWS when the answer could not be determined.
    /// Static, so the tests run this production sequence itself.
    ///
    /// The `nil` returns below are all fully-determined refusals — a provider that is
    /// not registered for this account, a runtime kind we do not open, a candidate
    /// whose runtime kind changed under us. None of them is a thrown read, and none
    /// changes behaviour here; only the `catch` in the caller does.
    static func resolveOpenAuthority(header: MessageHeader) async throws -> LocallyAuthoredDraftOpenAuthority? {
        guard let runtimeKind = await AccountManager.shared
            .draftRuntimeIdentityKind(accountId: header.accountId),
              runtimeKind != .unknown else {
            return nil
        }

        // A placeholder id names a local save the server has not received (a
        // draft never uploaded, or a newer edit not yet uploaded), so only its
        // local owner can open it, on every provider: Gmail's draft lookup
        // refuses a placeholder id before any request.
        if runtimeKind == .gmail, !isSyntheticPlaceholderId(header.messageId) {
            return try await resolveGmailDraft(header: header)
        }

        if let owner = try await resolveLocalOwner(header: header, runtimeKind: runtimeKind) {
            return owner
        }
        // #217: no local owner, so this draft was written by another mail app (or
        // this device has no row for it any more). Take it over, then resolve again.
        guard let address = try await AppDatabase.dbPool.read({ db in
            try ExternalDraftAdoption.adoptableAddress(
                db: db, header: header, runtimeKind: runtimeKind)
        }) else {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[DraftAdoption] No exact address for header=\(DebugModeManager.escapedForLogLine(String(header.id.prefix(60)))) kind=\(runtimeKind) — not adoptable")
            }
            return nil
        }
        try await ExternalDraftAdoption.adopt(
            header: header, address: address, runtimeKind: runtimeKind)
        return try await resolveLocalOwner(header: header, runtimeKind: runtimeKind)
    }

    private static func resolveLocalOwner(
        header: MessageHeader,
        runtimeKind: DraftRuntimeIdentityKind
    ) async throws -> LocallyAuthoredDraftOpenAuthority? {
        let candidate = try await AppDatabase.dbPool.read { db in
            try LocallyAuthoredDraftOpenAuthority.resolve(
                db: db, header: header, runtimeKind: runtimeKind)
        }
        guard let candidate,
              await AccountManager.shared.draftRuntimeIdentityKind(
                  accountId: candidate.accountId) == candidate.runtimeKind else {
            return nil
        }
        return candidate
    }

    /// PORT — narrow v2final Gmail contained-MESSAGE → RESOURCE lookup. The
    /// provider await is followed by a fresh header/folder/account/local-owner
    /// census; nothing captured before the await authorizes the handoff.
    private static func resolveGmailDraft(header: MessageHeader) async throws -> LocallyAuthoredDraftOpenAuthority? {
        let preflight = try await AppDatabase.dbPool.read { db -> (Account, String)? in
            guard let current = try MessageHeader.fetchOne(db, key: header.id),
                  current.accountId == header.accountId,
                  current.folderId == header.folderId,
                  current.folderPath == header.folderPath,
                  current.messageId == header.messageId,
                  current.rfc822MessageId == header.rfc822MessageId,
                  let folder = try Folder.fetchOne(db, key: current.folderId),
                  folder.accountId == current.accountId,
                  folder.path == current.folderPath,
                  folder.role == .drafts,
                  let account = try Account.fetchOne(db, key: current.accountId) else {
                return nil
            }
            return (account, folder.path)
        }
        guard let (account, folderPath) = preflight,
              let provider = await AccountManager.shared.provider(for: account),
              AccountManager.draftRuntimeIdentityKind(for: provider) == .gmail,
              case .gmail(let resourceId, let returnedContainedId)? = try await provider
                  .resolveDraftResource(
                      containedMessageId: header.messageId,
                      draftsFolderPath: folderPath),
              returnedContainedId == header.messageId else {
            return nil
        }

        if let owner = try await gmailOwner(
            header: header, account: account, folderPath: folderPath, resourceId: resourceId) {
            return owner
        }
        // #217: no local owner — take over the server draft, then resolve again.
        try await ExternalDraftAdoption.adopt(
            header: header,
            address: .gmail(resourceId: resourceId, containedMessageId: header.messageId),
            runtimeKind: .gmail)
        return try await gmailOwner(
            header: header, account: account, folderPath: folderPath, resourceId: resourceId)
    }

    private static func gmailOwner(
        header: MessageHeader,
        account: Account,
        folderPath: String,
        resourceId: String
    ) async throws -> LocallyAuthoredDraftOpenAuthority? {
        let candidate = try await AppDatabase.dbPool.read { db -> LocallyAuthoredDraftOpenAuthority? in
            guard let current = try MessageHeader.fetchOne(db, key: header.id),
                  current.accountId == account.id,
                  current.folderId == header.folderId,
                  current.folderPath == folderPath,
                  current.messageId == header.messageId,
                  current.rfc822MessageId == header.rfc822MessageId,
                  let folder = try Folder.fetchOne(db, key: current.folderId),
                  folder.accountId == account.id,
                  folder.path == folderPath,
                  folder.role == .drafts else {
                return nil
            }
            let matches = try Draft
                .filter(Column("accountId") == account.id)
                .filter(Column("serverDraftId") == resourceId)
                .filter(["pushed", "dirty", "pushing"].contains(Column("serverPushStatus")))
                .limit(2)
                .fetchAll(db)
            guard matches.count == 1,
                  let draft = matches.first,
                  let instanceEpoch = draft.instanceEpoch,
                  !instanceEpoch.isEmpty else {
                return nil
            }
            return LocallyAuthoredDraftOpenAuthority(
                draftId: draft.id,
                accountId: draft.accountId,
                instanceEpoch: instanceEpoch,
                serverPushStatus: draft.serverPushStatus,
                runtimeKind: .gmail,
                address: .gmail(
                    resourceId: resourceId,
                    containedMessageId: header.messageId))
        }
        guard let candidate,
              await AccountManager.shared.draftRuntimeIdentityKind(
                  accountId: candidate.accountId) == .gmail else {
            return nil
        }
        return candidate
    }
}

/// Modal alert presented when a newly-added Gmail account needs metadata
/// consent (NSE toggle is ON). Continue → runs the OAuth + upload flow via
/// `ensurePushConsentAfterAccountAdd`. Cancel → no-op (account stays in
/// `missing` consent state; foreground banner will re-prompt later).
private struct GmailPushConsentExplainerAlert: ViewModifier {
    @Binding var email: String?

    func body(content: Content) -> some View {
        content
            .alert(
                "Enable smart push notifications?",
                isPresented: Binding(
                    get: { email != nil },
                    set: { if !$0 { email = nil } }
                ),
                presenting: email
            ) { presented in
                Button("Cancel", role: .cancel) {
                    email = nil
                }
                Button("Continue") {
                    let target = presented
                    email = nil
                    Task { @MainActor in
                        await runMetadataConsent(forEmail: target)
                    }
                }
            } message: { _ in
                Text("To enable smart push notifications, you need to grant access to email metadata (not bodies) to our servers. The token is stored encrypted.")
            }
    }

    @MainActor
    private func runMetadataConsent(forEmail target: String) async {
        await PushNotificationService.shared.ensurePushConsentAfterAccountAdd(emailAddress: target, auth: OAuthService())
    }
}

/// Outlook analogue of `GmailPushConsentExplainerAlert`.
/// Continue → runs the unified `ensurePushConsentAfterAccountAdd` (which
/// dispatches to the Microsoft OAuth flow for Outlook accounts). Cancel →
/// no-op.
private struct OutlookPushConsentExplainerAlert: ViewModifier {
    @Binding var email: String?

    func body(content: Content) -> some View {
        content
            .alert(
                "Enable smart push notifications?",
                isPresented: Binding(
                    get: { email != nil },
                    set: { if !$0 { email = nil } }
                ),
                presenting: email
            ) { presented in
                Button("Cancel", role: .cancel) {
                    email = nil
                }
                Button("Continue") {
                    let target = presented
                    email = nil
                    Task { @MainActor in
                        await runOutlookMetadataConsent(forEmail: target)
                    }
                }
            } message: { _ in
                Text("To enable smart push notifications, you need to grant access to email metadata (not bodies) to our servers. The token is stored encrypted.")
            }
    }

    @MainActor
    private func runOutlookMetadataConsent(forEmail target: String) async {
        await PushNotificationService.shared.ensurePushConsentAfterAccountAdd(emailAddress: target, auth: OAuthService())
    }
}
