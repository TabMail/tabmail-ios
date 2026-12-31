/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// One-way gate for the late-layout scroll correction used while a threaded
/// detail view first opens. Once the user scrolls or expands in-message chrome,
/// subsequent row-height changes belong to the user and must not call scrollTo.
struct MessageDetailOpenAnchorGate: Equatable {
    private(set) var isArmed = true

    mutating func userTookControl() {
        isArmed = false
    }

    func shouldReanchor(hasLaterMessages: Bool) -> Bool {
        isArmed && hasLaterMessages
    }
}

struct MessageDetailView: View {
    @State var viewModel: MessageDetailViewModel
    @State var chatExpanded = false
    @State var chatInputFocused = false
    @State var chatWorking = false
    @State var replyMessage: MessageHeader?
    @State var replyAllMessage: MessageHeader?
    @State var forwardMessage: MessageHeader?
    @State var moveMessage: MessageHeader?
    @State var sideButtonsReady = true
    @State var agentCompose: AgentToolRouter.ComposeRequest?
    /// A new email asked for here, by the compose button, a contact pill or a `mailto:` link:
    /// today's compose or the new email's chat, decided as it is asked for (`ChatNewEmailCover`).
    @State private var newEmailCover: ChatNewEmailCover?
    @State private var labelMenuMessage: MessageHeader?
    /// The message whose card is most visible in the viewport — used as chat context and action target.
    /// nil until the cards report their places: every use then takes the opened email. Never set as
    /// this screen appears: it appears again on Back, when the email in view is still the right one.
    @State var chatContextMessage: MessageHeader?
    /// ID of a card that should flash to indicate a move/state change.
    @State var flashedCardId: String?
    @State private var listHeight: CGFloat = 900
    @State private var focusedCardHeight: CGFloat = 0
    /// The chat's card only: whether its email's subject has scrolled away, so the card shows its
    /// collapsed header (`ChatCardCollapsedHeader`).
    @State private var cardSubjectScrolledAway = false
    /// The email list's visible band in the window (`ListBand`). The chat's card compares its
    /// subject's bottom with its top (`FocusedCardSubjectBottomKey`), and the current card is the
    /// expanded card with the most of its frame inside it (`CardVisibilityKey`); both keys report
    /// window coordinates, as a `List` row reads them.
    @State private var listBand = ListBand(top: 0, bottom: 900)

    /// The email list's visible band in the window: the list's own frame, which already starts
    /// below the navigation bar and ends above the bottom safe area while its rows scroll under the
    /// bar.
    struct ListBand: Equatable {
        let top: CGFloat
        let bottom: CGFloat
    }
    @State private var agentToast: AgentToastPayload?
    @State private var agentToastDismiss: Task<Void, Never>?
    @State private var openAnchorGate = MessageDetailOpenAnchorGate()
    /// Pushed-pill opens only (`opensWithSkeletonDwell`): the header resolves
    /// ~10-20ms after construction — before the push transition's first
    /// visible frame — so the natural skeleton branch never gets a visible
    /// frame. Draw the skeleton as an OVERLAY on top of the (immediately
    /// mounted, fully live) content for long enough to outlast the push
    /// transition, then dissolve. OVERLAY, never a content gate: gating
    /// content creation on a cosmetic timer slowed normal opens and broke the
    /// laterMessages.count anchor (68ded8e, reverted).
    @State private var skeletonOverlayVisible = false
    /// Must exceed the navigationDestination push transition (~0.5s spring)
    /// so the dissolve tail lands after the view settles.
    private static let pushedSkeletonDwell: Duration = .milliseconds(650)
    /// Whether this instance was opened via the programmatic pushed-pill
    /// destination (`PushedMessageDestination`) rather than an inbox row tap
    /// or notification deep link. Only the pill path dwells the skeleton
    /// overlay — see `skeletonOverlayVisible` doc comment above.
    let opensWithSkeletonDwell: Bool
    /// The chat's card of one email (ADR-IOS-114 decision 9): it shows that email alone, with no
    /// row swipe actions, and a sideways swipe either way closes it (`ChatCardSwipeToClose`). The
    /// inbox detail keeps the default: the thread's emails around it, each with its swipe actions.
    let isChatCard: Bool
    /// The chat's card: its Reply tag hands the reply to the chat, which closes the card and then
    /// does what a tap on its AI Suggestion does (`ChatReplyStart`). Nil: the tag opens today's
    /// Reply All compose.
    let onChatReplyTag: (() -> Void)?
#if DEBUG
    /// Test-only sensitivity seam. Production callers keep the default and
    /// disarm the opening anchor before applying disclosure-driven heights.
    let testBypassesDisclosureOpenAnchorDisarm: Bool
#endif
    var showSideButtons: Bool { !chatExpanded && sideButtonsReady }
    @AppStorage(AIService.optOutAllAIKey, store: AIService.optOutStore) var optOutAllAI = false
    /// The chat view is on as this email opens: its detail slides up from a chat and has no compose
    /// button. In the classic view the detail has it (`ComposeToolbarButton`).
    @State private var opensInChat = ChatViewConfig.opensInChat
    @Environment(\.dismiss) var dismiss
    @Environment(\.hasTabMailSession) var hasTabMailSession
    /// In the detail column: whether the list beside it has a sheet or cover up (`ListPresentationState`).
    @Environment(\.listPresentationBesideDetail) private var listPresentationBesideDetail
    @Environment(\.namedEmailIsUp) private var namedEmailIsUp
    /// The app's accounts: a new email's card opens from its bound account, looked up here.
    @Environment(NavigationStore.self) var navigationStore

    var anyAISourceEnabled: Bool {
        (!optOutAllAI || DeviceSyncService.shared.isAutoEnabled) && AISubscriptionGate.shared.isActive
    }

    /// The app navigation's slot this screen fills (`ChatNavigationSlot`), nil for any other host
    /// (search, reminders, the chat's card): whether it is on screen follows it, read live. Cleared
    /// for what it presents, which decides by its own appearance.
    @Environment(\.chatNavigationSlot) private var navigationSlot
    /// Its own `onAppear` to `onDisappear`, which decides whether it is on screen only with no
    /// navigation slot, where those calls are exact.
    @State private var appeared = false
    /// Whether this screen is on screen: as the app's navigation shows it, else from its own
    /// appearance. Never from its own appearance in the app's navigation: on iPhone the collapsed
    /// split view sends a screen opened by the selection a disappear right after it appears, and
    /// nothing after (ADR-IOS-054). The pill's compose cards, the view model's visibility and the
    /// open panel follow it.
    private var isOnScreen: Bool { navigationSlot?.shows ?? appeared }
    /// The email of this conversation the assistant named last: its card opens at the list's top and
    /// is the current one, until the user scrolls or opens another card.
    @State private var namedEmail: NamedEmail?
    @State private var namedCardHeight: CGFloat = 0

    private struct NamedEmail: Equatable {
        let id = UUID()
        let emailId: String
        /// Kept at the list's top while its text comes in, until the user opens or closes a quote in a text.
        var isHeldAtTop = true
    }

    /// The card that shows `namedEmail`: a copy of it may be the row the conversation lists.
    private var namedCard: MessageHeader? {
        guard let namedEmail, let row = viewModel.chatRows.first(where: { $0.id == namedEmail.emailId }) else { return nil }
        return (shownLaterMessages + (viewModel.message.map { [$0] } ?? []) + shownEarlierMessages)
            .first { ChatThread.copyKey($0) == ChatThread.copyKey(row) }
    }

    /// True while ANY of this view's sheets/fullScreenCovers is presented, or a named email over it.
    /// Combines ALL of these presentation states in one computed value so a
    /// single `.onChange` (see body) keeps `viewModel.hasActivePresentation`
    /// current — covers do NOT fire the presenting view's
    /// `onAppear`/`onDisappear`, and the VM must not post the unresolved-tap
    /// pop while a cover (worst case: an open compose draft) sits on top.
    /// One computed + ONE onChange, not one each — the body's modifier chain is
    /// type-checker-budget-sensitive.
    private var isAnyCoverPresented: Bool {
        newEmailCover != nil
            || replyMessage != nil
            || replyAllMessage != nil
            || forwardMessage != nil
            || agentCompose != nil
            || moveMessage != nil
            || labelMenuMessage != nil
            || namedEmailIsUp
    }

    /// The screen's disappear. One the navigation does not confirm is not the user leaving: the
    /// screen stays on screen (ADR-IOS-054). Leaving, the slot already reads that it no longer
    /// shows (its bindings are live).
    private func disappeared() {
        appeared = false
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] disappear slot=\(navigationSlot.map { "\($0.kind)" } ?? "none") onScreen=\(isOnScreen)")
        }
        if !isOnScreen { leftScreen() }
        // Never leave the gate stuck frozen if the view goes away
        // mid-scroll — it would freeze height application for every
        // HTMLWebView process-wide.
        ScrollFreezeGate.shared.end()
    }

    /// This screen left the screen (`isOnScreen` turned false, or it went while off screen): a
    /// hidden VM must not pop a newer same-sentinel view when its abandoned ladder exhausts late
    /// (see `isViewVisible`'s doc). Safe to run twice.
    private func leftScreen() {
        viewModel.isViewVisible = false
        chatExpanded = false
        ICSCalendarImporter.dismiss()
    }

    /// A new email from this screen: the compose button (`request` nil) or a contact pill or
    /// `mailto:` link. With the chat view on and signed in, the new email's chat from the primary
    /// account; otherwise today's compose, as before. Read once, now.
    private func askForNewEmail(_ request: MailtoRequest?) {
        newEmailCover = .make(
            request: request, opensInChat: ChatViewConfig.opensInChat, signedIn: hasTabMailSession,
            chatAccount: Account.primary(), composeAccount: nil)
    }

    /// `expectedRfc822MessageId` — the content witness of the message the OPENER
    /// proved it was opening, forwarded to the view model so its own re-resolve
    /// cannot durably mark a different message read. See
    /// `MessageDetailViewModel.openIdentity`. `expectedObservedUidValidity` is the
    /// address-epoch witness for a message with no usable Message-ID. Both are
    /// defaulted `nil` (fail open) so every
    /// opener that has no witness keeps today's behaviour unchanged.
#if DEBUG
    init(
        messageId: String,
        opensWithSkeletonDwell: Bool = false,
        expectedRfc822MessageId: String? = nil,
        expectedObservedUidValidity: Int? = nil,
        asChatCard: Bool = false,
        onChatReplyTag: (() -> Void)? = nil,
        testBypassesDisclosureOpenAnchorDisarm: Bool = false
    ) {
        self._viewModel = State(initialValue: MessageDetailViewModel(
            messageId: messageId, expectedRfc822MessageId: expectedRfc822MessageId,
            expectedObservedUidValidity: expectedObservedUidValidity))
        self.opensWithSkeletonDwell = opensWithSkeletonDwell
        self.isChatCard = asChatCard
        self.onChatReplyTag = onChatReplyTag
        self.testBypassesDisclosureOpenAnchorDisarm = testBypassesDisclosureOpenAnchorDisarm
        self._skeletonOverlayVisible = State(initialValue: opensWithSkeletonDwell)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] MessageDetailView.init msgId=\(messageId.prefix(40))")
        }
    }
#else
    init(
        messageId: String,
        opensWithSkeletonDwell: Bool = false,
        expectedRfc822MessageId: String? = nil,
        expectedObservedUidValidity: Int? = nil,
        asChatCard: Bool = false,
        onChatReplyTag: (() -> Void)? = nil
    ) {
        self._viewModel = State(initialValue: MessageDetailViewModel(
            messageId: messageId, expectedRfc822MessageId: expectedRfc822MessageId,
            expectedObservedUidValidity: expectedObservedUidValidity))
        self.opensWithSkeletonDwell = opensWithSkeletonDwell
        self.isChatCard = asChatCard
        self.onChatReplyTag = onChatReplyTag
        self._skeletonOverlayVisible = State(initialValue: opensWithSkeletonDwell)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailRender] MessageDetailView.init msgId=\(messageId.prefix(40))")
        }
    }
#endif

    var body: some View {
        bodyContent
            .modifier(TutorialMessageHost(message: viewModel.message))
            .overlay {
                if skeletonOverlayVisible && !viewModel.messageNotFound {
                    MessageDetailSkeleton()
                        .transition(.opacity)
                }
            }
            .task {
                guard skeletonOverlayVisible else { return }
                try? await Task.sleep(for: Self.pushedSkeletonDwell)
                withAnimation(Theme.detailContentDissolve) {
                    skeletonOverlayVisible = false
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // The chat's card has no navigation bar: once its subject scrolls away, the card's own
            // one-line subject bar shows instead (ADR-IOS-114 decision 9).
            .toolbarVisibility(isChatCard || (chatExpanded && chatInputFocused) ? .hidden : .automatic, for: .navigationBar)
            .toolbar {
                if !isChatCard {
                    ToolbarItem(placement: .principal) {
                        Text(activeSubject)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if chatExpanded {
                                    withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                        chatExpanded = false
                                    }
                                }
                            }
                    }
                }
                if !opensInChat {
                    ToolbarItem(placement: .topBarTrailing) {
                        ComposeToolbarButton(onNewCompose: {
                            if chatExpanded {
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                    chatExpanded = false
                                }
                            }
                            askForNewEmail(nil)
                        })
                        .tutorialLockedNavigation()
                    }
                }
            }
            .fullScreenCover(item: $newEmailCover) { ChatNewEmailCoverView(cover: $0) }
            .dismissKeyboardOnTap()
            .onSignal(.openMessageWithChat) { notification in
                guard let msgId = notification.userInfo?["messageId"] as? String,
                      msgId == viewModel.messageId else { return }
                // Reload body (may be stale if view was cached) and expand chat
                Task {
                    await viewModel.loadBody()
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                        chatExpanded = true
                    }
                }
            }
            .onSignal(.emailPillTapped) { _ in
                guard !NamedEmailInFront.shared.takesEmail else { return }
                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                    chatExpanded = false
                }
            }
            .onSignal(.contactPillComposeTapped) { notification in
                // Only while it shows: under a screen pushed over it (an email pill's email) it
                // takes none, that screen does. With a sheet or cover of its own up (a new email's
                // included), it takes none: what is up is not replaced. In the detail column it
                // takes none while the list beside it has a sheet or cover up (iPad). Nor while a
                // compose, a draft or a preview is up anywhere (`composeOrPreviewIsUp`).
                guard viewModel.isViewVisible, !isAnyCoverPresented, listPresentationBesideDetail?.isUp != true,
                      !ChatNewEmailCover.composeOrPreviewIsUp else { return }
                guard let request = ChatNewEmailCover.request(from: notification) else { return }
                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                    chatExpanded = false
                }
                askForNewEmail(request)
                // Without the request's recipients: the log is kept on the device and can be shared.
                BackgroundSyncLogger.logDebug("[DynamicIslandChat] Contact pill compose")
            }
            .task {
                // Mark-read runs on its own unstructured Task so that
                // cancellation of this `.task` (common during notification
                // deep-link navigation) does not skip the read-flip. See
                // `MessageDetailViewModel.markReadOnOpenIfNeeded()`.
                Task { await viewModel.markReadOnOpenIfNeeded() }
                await viewModel.loadBody()
            }
            // The open reads the opened email's copies as the thread loads them (ios#1772).
            .onChange(of: viewModel.threadCopies.map(\.id), initial: true) { _, _ in viewModel.noteOpenedCopies() }
            .onSignal(.agentSessionDidFinish) { notification in
                guard let sessionKey = notification.userInfo?["sessionKey"] as? String else { return }
                if let myKey = messageSessionKey, sessionKey == myKey {
                    if let response = ActiveAgentTracker.shared.consumePendingResponse(sessionKey) {
                        showAgentToast(response)
                    }
                }
            }
            .onAppear {
                // Visibility flag for the VM's unresolved-tap pop suppression:
                // a disappeared VM's late ladder exhaustion must not pop a
                // newer same-sentinel view (see isViewVisible's doc).
                appeared = true
                viewModel.isViewVisible = navigationSlot?.shows ?? true
                // Redundant loadBody trigger — covers edge cases where SwiftUI's .task
                // doesn't fire for programmatically pushed NavigationSplitView detail views
                // (e.g., notification deep links on iPhone). Safe to call unconditionally —
                // loadBody() is guarded by loadBodyCalled to prevent duplicate execution.
                Task { await viewModel.loadBody() }
                // Same redundancy for mark-read. Both idempotency latches mean the
                // first caller wins; if `.task`'s inner Task already fired, this is
                // a no-op. Guarantees read-flip even when `.task` never fires.
                Task { await viewModel.markReadOnOpenIfNeeded() }
                // Check for agent responses that arrived while this view was offscreen.
                if let key = messageSessionKey,
                   let response = ActiveAgentTracker.shared.consumePendingResponse(key) {
                    showAgentToast(response)
                }
            }
            .onDisappear { disappeared() }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .chatScreenSpuriousDisappear)) { _ in disappeared() }
            #endif
            .onChange(of: isOnScreen) { _, shown in
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[DetailRender] onScreen=\(shown) slot=\(navigationSlot.map { "\($0.kind)" } ?? "none")")
                }
                if shown { viewModel.isViewVisible = true } else { leftScreen() }
            }
            .onChange(of: isAnyCoverPresented) { _, active in
                // Sheets/covers do NOT fire onDisappear on this view — this
                // is how the VM learns a presentation is up, so its
                // unresolved-tap pop can't tear down a view (and force-dismiss
                // an open compose draft) beneath a live cover. One combined
                // onChange for all of the presentation states — see
                // isAnyCoverPresented.
                viewModel.hasActivePresentation = active
            }
            .modifier(NamedEmailInDetail(viewModel: viewModel, slot: navigationSlot, isOnScreen: isOnScreen, isChatCard: isChatCard) { id in
                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) { chatExpanded = false }
                openAnchorGate.userTookControl()
                namedEmail = .init(emailId: id)
            })
            .environment(\.chatNavigationSlot, nil)
    }

    @ViewBuilder
    private var bodyContent: some View {
        Group {
            let _ = {
                if DebugModeManager.isLoggingEnabled() {
                    let branch = viewModel.message != nil ? "content"
                        : (viewModel.messageNotFound ? "notFound" : "skeleton")
                    BackgroundSyncLogger.logDebug("[DetailRender] bodyContent eval branch=\(branch) vm=\(ObjectIdentifier(viewModel)) vmMsgId=\(viewModel.messageId.prefix(40)) header=\(viewModel.message == nil ? "nil" : "set") body=\(viewModel.messageBody == nil ? "nil" : "set")")
                }
            }()
            if let message = viewModel.message {
                messageContent(message)
            } else if viewModel.messageNotFound {
                ContentUnavailableView {
                    Label("Message Not Found", systemImage: "envelope.badge.shield.half.filled")
                } description: {
                    Text("This message may have been moved or deleted.")
                } actions: {
                    Button("Retry") {
                        // retryLoad (NOT loadBody): resets the loadBodyCalled
                        // latch + the memoized failed tap-resolve task — a bare
                        // loadBody() after a failed run is a permanent no-op.
                        Task { await viewModel.retryLoad() }
                    }
                }
            } else {
                // Zero-I/O init: `message` resolves asynchronously (loadBody),
                // typically within the push animation — skeleton, not a spinner,
                // so the swap to content doesn't jump.
                MessageDetailSkeleton()
            }
        }
        .fullScreenCover(item: $replyMessage) { msg in
            ComposeView(replyTo: msg)
        }
        .fullScreenCover(item: $replyAllMessage) { msg in
            replyAllComposeView(for: msg)
        }
        .fullScreenCover(item: $forwardMessage) { msg in
            ComposeView(replyTo: msg, isForward: true)
        }
        // The email screen chat's own compose cards, taken by its pill (ADR-IOS-053 Phase 2).
        .fullScreenCover(item: $agentCompose) { req in
            req.composeView(account: req.openingAccount, onOutcome: req.onOutcome)
        }
        .sheet(item: $moveMessage) { msg in
            MoveFolderPicker(accountId: msg.accountId, currentFolderPath: msg.folderPath) { destinationPath in
                handleMove(msg, toFolderPath: destinationPath)
            }
        }
        .sheet(item: $labelMenuMessage) { msg in
            UserLabelMenuView(messageSnapshot: MessageSnapshot(from: msg), resetStamp: viewModel.openStamp)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Main Content (Threaded Conversation)

    /// Build a MessageCardView with all standard callbacks wired up.
    @ViewBuilder
    private func cardView(for msg: MessageHeader, isFocused: Bool) -> some View {
        MessageCardView(
            message: msg,
            viewModel: viewModel,
            isFocused: isFocused,
            isSelected: chatContextMessage?.id == msg.id || (isFocused && chatContextMessage == nil),
            shouldFlash: flashedCardId == msg.id,
            namedId: namedCard?.id == msg.id ? namedEmail?.id : nil,
            onTagAction: { executeTaggedAction($0) },
            onSelected: {
                if $0.id != namedCard?.id { namedEmail = nil }
                chatContextMessage = $0
            },
            onFlashComplete: { flashedCardId = nil },
            onManageLabels: { labelMenuMessage = $0 },
            onBodyDisclosureInteraction: {
                namedEmail?.isHeldAtTop = false
                // The quote/invite tap happens inside WKWebView, so List's
                // scroll-phase callback never sees it. The height bridge carries
                // an atomic userDisclosure bit and invokes this immediately
                // before native considers that tagged measurement; otherwise an
                // ensuing resize can be mistaken for late initial layout.
#if DEBUG
                if !testBypassesDisclosureOpenAnchorDisarm {
                    openAnchorGate.userTookControl()
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[DetailAnchor] user disclosure disarmed opening anchor card=\(msg.stableId)")
                    }
                }
#else
                openAnchorGate.userTookControl()
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[DetailAnchor] user disclosure disarmed opening anchor card=\(msg.stableId)")
                }
#endif
            }
        )
    }

    /// Apply List row styling and, outside the chat's card, native swipe actions to a card. The
    /// chat's card offers none: a sideways swipe there closes it (`isChatCard`).
    @ViewBuilder
    private func cardRow(for msg: MessageHeader, isFocused: Bool) -> some View {
        if isChatCard {
            styledCardRow(for: msg, isFocused: isFocused)
        } else {
            swipeableCardRow(for: msg, isFocused: isFocused)
        }
    }

    /// A card with List row styling only.
    private func styledCardRow(for msg: MessageHeader, isFocused: Bool) -> some View {
        cardView(for: msg, isFocused: isFocused)
            // Behind the card, never on the row itself: the list forgets the state of a row that is measured, and an
            // opened email is closed again once it has left the screen.
            .background {
                if namedCard?.id == msg.id {
                    Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { namedCardHeight = $0 }
                }
            }
            .id(msg.stableId)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
    }

    /// A card with List row styling and the inbox detail's swipe actions.
    private func swipeableCardRow(for msg: MessageHeader, isFocused: Bool) -> some View {
        styledCardRow(for: msg, isFocused: isFocused)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                RestrictedMailActionButton(
                    isRestricted: viewModel.folderMoveIsForbidden(msg),
                    action: { handleArchive(msg) }
                ) {
                    Label("Archive", systemImage: "archivebox")
                }
                .tint(Theme.archive)
                Button(role: .destructive) { handleDelete(msg) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { handleToggleRead(msg) } label: {
                    Label(msg.isRead ? "Unread" : "Read", systemImage: msg.isRead ? "envelope.badge" : "envelope.open")
                }
                .tint(Theme.accent)
                RestrictedMailActionButton(
                    isRestricted: viewModel.folderMoveIsForbidden(msg),
                    action: { moveMessage = msg }
                ) {
                    Label("Move", systemImage: "folder")
                }
                .tint(Palette.untagged)
            }
    }

    /// Pin the focused card to the viewport top without animation (disabled
    /// to avoid a visible snap/flash of the reply bubble).
    private func reanchorFocusedCard(
        _ proxy: ScrollViewProxy,
        to stableId: String,
        hasLaterMessages: Bool
    ) {
        // Revalidate at execution time. The user can take control between a
        // first pass and its queued retry, or while thread rows merge in.
        guard openAnchorGate.shouldReanchor(hasLaterMessages: hasLaterMessages) else {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[DetailAnchor] skip card=\(stableId) armed=\(openAnchorGate.isArmed) later=\(hasLaterMessages)")
            }
            return
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(stableId, anchor: .top)
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[DetailAnchor] scrollTo card=\(stableId) later=\(hasLaterMessages)")
        }
    }

    /// The one place that scrolls to the named email's card: asked again at that moment, as the user may
    /// have taken the list meanwhile.
    private func scrollToNamedCard(_ proxy: ScrollViewProxy) {
        guard namedEmail?.isHeldAtTop == true, let card = namedCard else { return }
        proxy.scrollTo(card.stableId, anchor: .top)
    }

    /// The page behind the email's card. In the chat's card it is the card's own colour, so the
    /// card fills its sheet up to the grabber with no darker band above it (ios#1787).
    private var pageBackground: Color {
        isChatCard ? Theme.cardBackground : Palette.previewPaneBg
    }

    @ViewBuilder
    private func messageContent(_ message: MessageHeader) -> some View {
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                List {
                    // Later/newer messages at top (newest first)
                    ForEach(shownLaterMessages.reversed()) { msg in
                        cardRow(for: msg, isFocused: false)
                    }

                    // Focused message (always expanded)
                    cardRow(for: message, isFocused: true)
                        .background(GeometryReader { geo in
                            Color.clear.onAppear { focusedCardHeight = geo.size.height }
                                .onChange(of: geo.size.height) { _, h in focusedCardHeight = h }
                        })

                    // Earlier/older messages below (newest first)
                    ForEach(shownEarlierMessages.reversed()) { msg in
                        cardRow(for: msg, isFocused: false)
                    }

                    // Bottom padding — just tall enough so scrollTo(.top) can pin the
                    // focused message at the viewport top, but no taller. This prevents
                    // short messages from having excessive empty space below.
                    Color.clear.frame(height: max(88, listHeight - focusedCardHeight))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                // Pull to refresh in the inbox detail only: in the chat's card a pull-down at the
                // email's top pulls the sheet down and closes it (ios#1797).
                .modifier(RefreshOutsideChatCard(isChatCard: isChatCard) {
                    await viewModel.refetchBody()
                })
                // Drive ScrollFreezeGate: while the user pans/decelerates,
                // AutoSizingHTMLView defers APPLYING changed WKWebView height
                // measurements (a row resizing mid-gesture makes List
                // self-sizing reposition rows under the finger → overlapping
                // cards). Deferred heights flush on return to .idle.
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .idle {
                        ScrollFreezeGate.shared.end()
                    } else {
                        ScrollFreezeGate.shared.begin()
                    }
                    // .interacting is the user-touch phase — programmatic
                    // scrolls (our own scrollTo calls) don't produce it. Once
                    // the user has taken the wheel, the opening re-anchor
                    // must never fight them again.
                    if newPhase == .interacting {
                        namedEmail = nil
                        openAnchorGate.userTookControl()
                    }
                }
                .background(GeometryReader { geo in Color.clear.onAppear { listHeight = geo.size.height }.onChange(of: geo.size.height) { _, h in listHeight = h } })
                .onPreferenceChange(CardVisibilityKey.self) { cards in
                    // A short email below a longer one never has the most room.
                    guard namedCard == nil else { return }
                    // Pick the card with the most visible area in the list's visible band.
                    let band = listBand
                    guard let best = cards.max(by: {
                        let i1 = max(0, min($0.maxY, band.bottom) - max($0.minY, band.top))
                        let i2 = max(0, min($1.maxY, band.bottom) - max($1.minY, band.top))
                        return i1 < i2
                    }) else { return }
                    guard best.id != chatContextMessage?.id else { return }
                    let allMessages = shownLaterMessages + (viewModel.message.map { [$0] } ?? []) + shownEarlierMessages
                    if let msg = allMessages.first(where: { $0.id == best.id }) {
                        chatContextMessage = msg
                    }
                }
                .onChange(of: namedEmail?.id) { _, _ in
                    guard let card = namedCard else { return }
                    chatContextMessage = card
                    withAnimation { scrollToNamedCard(proxy) }
                }
                .onChange(of: namedCardHeight) { _, _ in
                    // Its text comes in after it opened: a long one last in the list would grow below the
                    // screen. In the next turn, once the list has laid the row out at its new height.
                    Task { @MainActor in scrollToNamedCard(proxy) }
                }
                .onChange(of: shownLaterMessages.count) { _, _ in
                    // Re-anchor when the initial later-message scan inserts rows
                    // above, but only while the opening gate still owns scroll.
                    // If the user pans or opens body disclosure before the scan
                    // lands, we deliberately accept the insertion's natural
                    // layout instead of snapping the focused card to the top.
                    // TWO-PASS: the immediate pass runs in the same transaction as the
                    // bulk insertion, when the List still has ESTIMATED heights for the
                    // inserted rows — a long thread (chat pill opening an old mid-thread
                    // message inserts 30+ collapsed cards above the focused one) lands
                    // the anchor pages off (logmain.log 2026-07-07). The second pass
                    // re-fires on the next run-loop tick, after UIKit laid the inserted
                    // rows out with real heights; one tick is imperceptible, so it
                    // cannot fight a user-initiated scroll.
                    reanchorFocusedCard(
                        proxy,
                        to: message.stableId,
                        hasLaterMessages: !shownLaterMessages.isEmpty
                    )
                    Task { @MainActor in
                        reanchorFocusedCard(
                            proxy,
                            to: message.stableId,
                            hasLaterMessages: !shownLaterMessages.isEmpty
                        )
                    }
                }
                .onChange(of: focusedCardHeight) { _, _ in
                    // Late-layout re-anchor: on-device the focused row
                    // materializes AFTER the laterMessages insertion (List row
                    // creation + webview sizing land later), so the two-pass
                    // anchor above fires against not-yet-final layout and the
                    // view rests on the thread cards above (logmain.log
                    // 2026-07-07). Every focused-card height change while the
                    // open-anchor is still armed re-pins — armed ends on the
                    // user's first scroll OR in-message disclosure tap (never
                    // fights user-owned layout) or when the view goes away.
                    reanchorFocusedCard(
                        proxy,
                        to: message.stableId,
                        hasLaterMessages: !shownLaterMessages.isEmpty
                    )
                }
                // The chat's card only: a sideways swipe either way closes it.
                .modifier(ChatCardSwipeToClose(isOn: isChatCard, stableId: message.stableId))
                // The chat's card only: once its email's subject has scrolled up out of the list,
                // the header collapses to one line, its subject, above the scrolling body.
                // The frame alone: its `safeAreaInsets` repeat the heights the frame already
                // leaves out, so adding them counted the bar twice (measured hosted, #1793).
                .onGeometryChange(for: ListBand.self) { proxy in
                    let frame = proxy.frame(in: .global)
                    return ListBand(top: frame.minY, bottom: frame.maxY)
                } action: { listBand = $0 }
                .onPreferenceChange(FocusedCardSubjectBottomKey.self) { bottom in
                    let away = isChatCard && (bottom.map { $0 <= listBand.top } ?? false)
                    if away != cardSubjectScrolledAway { cardSubjectScrolledAway = away }
                }
                .overlay(alignment: .top) {
                    if cardSubjectScrolledAway {
                        ChatCardCollapsedHeader(subject: message.subject)
                    }
                }
            }
            .background(pageBackground)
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

            // Bottom bar: reply + chat + archive/delete/move
            // All actions target the currently active (most-visible) message
            HStack(spacing: chatExpanded ? 0 : 12) {
                Menu {
                    Button { replyMessage = activeMessage } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    Button { replyAllMessage = activeMessage } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                    Button { forwardMessage = activeMessage } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                } label: {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.title3)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .frame(width: 56, height: 56)
                        .contentShape(Circle())
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .tint(.primary)
                .menuStyle(.button)
                .tutorialLockedNavigation()
                .accessibilityIdentifier("replyMenu")
                .frame(width: showSideButtons ? nil : 0, height: showSideButtons ? nil : 0)
                .opacity(showSideButtons ? 1 : 0)
                .offset(y: showSideButtons ? 0 : 30)
                .allowsHitTesting(showSideButtons)

                // The chat is about the highlighted email (else the screen's), and a new email it
                // asks for is sent from that email's account.
                DynamicIslandChat(message: chatContextMessage ?? message, isExpanded: $chatExpanded, isInputFocused: $chatInputFocused, isWorking: $chatWorking, onAgentReply: { text in
                    showAgentToast(text)
                }, onAgentCompose: openAgentCompose,
                composeFromAccountId: (chatContextMessage ?? message).accountId, composeHostCovered: isAnyCoverPresented,
                composeHostShown: isOnScreen)

                Menu {
                    RestrictedMailActionButton(
                        isRestricted: activeMessage.map(viewModel.folderMoveIsForbidden) ?? true,
                        action: archiveActiveMessage
                    ) { Label("Archive", systemImage: "archivebox") }
                    Button(role: .destructive) { deleteActiveMessage() } label: { Label("Delete", systemImage: "trash") }
                    RestrictedMailActionButton(
                        isRestricted: activeMessage.map(viewModel.folderMoveIsForbidden) ?? true,
                        action: { moveMessage = activeMessage }
                    ) { Label("Move", systemImage: "folder") }
                } label: {
                    Image(systemName: "archivebox")
                        .font(.title3)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .frame(width: 56, height: 56)
                        .contentShape(Circle())
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .tint(.primary)
                .tutorialLockedNavigation()
                .frame(width: showSideButtons ? nil : 0, height: showSideButtons ? nil : 0)
                .opacity(showSideButtons ? 1 : 0)
                .offset(y: showSideButtons ? 0 : 30)
                .allowsHitTesting(showSideButtons)
            }
            .padding(.bottom, chatExpanded ? 8 : 34)
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: chatExpanded)

            // Agent reply toast — shown when agent finishes while pill is collapsed
            if let toast = agentToast {
                Button {
                    dismissAgentToast()
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                        chatExpanded = true
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                        Text(toast.text)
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
                .buttonStyle(.plain)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, ToastPlacementConfig.bottomPadding)
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        .background(pageBackground)
    }

    // MARK: - Agent Toast

    /// Session key of the chat the pill shows: the thread's, about the open email (ADR-IOS-114).
    private var messageSessionKey: String? {
        (chatContextMessage ?? viewModel.message).map(ChatThreadKey.key(for:))
    }

    private func showAgentToast(_ text: String) {
        agentToastDismiss?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            agentToast = AgentToastPayload(text: text, sessionKey: messageSessionKey)
        }
        agentToastDismiss = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            dismissAgentToast()
        }
    }

    private func dismissAgentToast() {
        agentToastDismiss?.cancel()
        agentToastDismiss = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            agentToast = nil
        }
    }

    // MARK: - Active Message (most-visible message for bottom bar actions)

    /// The most-visible message — bottom bar actions target this message.
    var activeMessage: MessageHeader? {
        ActiveMessageResolver.resolve(
            context: chatContextMessage,
            focused: viewModel.message,
            later: shownLaterMessages,
            earlier: shownEarlierMessages
        )
    }

    /// The thread's newer emails this screen shows: none in the chat's card, which shows its email
    /// alone (`isChatCard`).
    var shownLaterMessages: [MessageHeader] {
        isChatCard ? [] : viewModel.laterMessages
    }

    /// The thread's older emails this screen shows: none in the chat's card.
    var shownEarlierMessages: [MessageHeader] {
        isChatCard ? [] : viewModel.earlierMessages
    }

    /// Subject line of the currently selected (most-visible) message, for the nav bar title.
    var activeSubject: String {
        activeMessage?.subject ?? viewModel.message?.subject ?? ""
    }

    /// Archive the active (most-visible) message. Dismisses if it's the focused message.
    func archiveActiveMessage() {
        guard let msg = activeMessage else { return }
        handleArchive(msg)
    }

    /// Delete the active (most-visible) message. Dismisses if it's the focused message.
    func deleteActiveMessage() {
        guard let msg = activeMessage else { return }
        handleDelete(msg)
    }

    // MARK: - Action Handlers

    private func handleArchive(_ msg: MessageHeader) {
        // archive()/archiveMessage() return false for a no-op (e.g. the message
        // is already in the archive folder) — don't dismiss or flash then.
        if msg.id == viewModel.message?.id {
            if viewModel.archive() {
                // Fixed archive-role destination — never a rendered inbox.
                dismissMessage(destinationFolderId: nil)
            }
        } else if viewModel.archiveMessage(msg) {
            flashedCardId = msg.id
        }
    }

    private func handleDelete(_ msg: MessageHeader) {
        // delete()/deleteMessage() return false for a no-op (e.g. the message
        // is already in the trash folder) — don't dismiss or flash then.
        if msg.id == viewModel.message?.id {
            if viewModel.delete() {
                // Fixed trash-role destination — never a rendered inbox.
                dismissMessage(destinationFolderId: nil)
            }
        } else if viewModel.deleteMessage(msg) {
            flashedCardId = msg.id
        }
    }

    private func handleMove(_ msg: MessageHeader, toFolderPath: String) {
        // move()/moveMessage() return false when nothing was recorded — don't
        // dismiss or flash then, or the message is hidden from the list with
        // no undo entry (same contract as handleArchive/handleDelete).
        if msg.id == viewModel.message?.id {
            if viewModel.move(toFolderPath: toFolderPath) {
                // USER-CHOSEN destination: it can be a folder the list behind us is
                // rendering (Archive → Inbox from a search-opened detail view). Name it
                // so that list can decline to hide a row that is still one of its own.
                dismissMessage(
                    destinationFolderId: MessageIdentity.folderId(
                        accountId: msg.accountId, folderPath: toFolderPath))
            }
        } else if viewModel.moveMessage(msg, toFolderPath: toFolderPath) {
            flashedCardId = msg.id
        }
    }

    private func handleToggleRead(_ msg: MessageHeader) {
        if msg.id == viewModel.message?.id {
            viewModel.toggleRead()
        } else {
            viewModel.toggleReadForThread(msg)
        }
    }
}

/// The detail's pull to refresh, left off in the chat's card (`isChatCard`), where the same
/// pull-down at the email's top belongs to the sheet and closes it (ios#1797).
private struct RefreshOutsideChatCard: ViewModifier {
    let isChatCard: Bool
    let refresh: @Sendable () async -> Void

    func body(content: Content) -> some View {
        if isChatCard {
            content
        } else {
            content.refreshable { await refresh() }
        }
    }
}

/// The chat's card shows one email, not the conversation: an email named there opens over it.
private struct NamedEmailInDetail: ViewModifier {
    let viewModel: MessageDetailViewModel
    let slot: ChatNavigationSlot?
    let isOnScreen: Bool
    let isChatCard: Bool
    let show: (String) -> Void

    func body(content: Content) -> some View {
        if isChatCard {
            content
        } else {
            content.showsNamedEmails(of: viewModel, slot: slot, isOnScreen: isOnScreen, show: show)
        }
    }
}
