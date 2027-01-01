/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import SwiftUI
import TipKit

#if DEBUG
extension Notification.Name {
    /// Test seam only: a scroll phase delivered to the open chat as if its scroll view reported it.
    static let chatScrollPhaseForTesting = Notification.Name("chatScrollPhaseForTesting")
    /// Test fixture only: the jump button was tapped (its animated scroll starts now).
    static let chatJumpTappedForTesting = Notification.Name("chatJumpTappedForTesting")
    /// Test seam only: a pick for the reply field's paperclip (a `ComposeAttachmentPick`), as if a
    /// picker gave it and closed.
    static let chatPaperclipPickForTesting = Notification.Name("chatPaperclipPickForTesting")
    /// Test seam only: a choice in the reply field's paperclip menu (a
    /// `ChatNewEmailField.AttachSource`), which opens its picker as the menu does.
    static let chatPaperclipOpenForTesting = Notification.Name("chatPaperclipOpenForTesting")
    /// Test seam only: a new email's chat adds its current model to the `NSMutableArray` posted.
    static let chatNewEmailModelForTesting = Notification.Name("chatNewEmailModelForTesting")
}
#endif

extension ChatViewConfig {
    /// Whether an open goes to the chat now. Demo mode with AI declined counts as AI off. A
    /// tutorial run always opens in the chat (`followingTutorial`).
    @MainActor static var opensInChat: Bool {
        opensInChat(active: isActive,
                    demoHidesAI: DemoModeStore.shared.hidesAIContent,
                    tutorialRunning: TutorialCoordinator.shared.isRunning)
    }

    static func opensInChat(active: Bool, demoHidesAI: Bool, tutorialRunning: Bool) -> Bool {
        followingTutorial(active && !demoHidesAI, tutorialRunning: tutorialRunning)
    }

    /// The chat view's one tutorial-aware gate: on while a tutorial runs, since the tutorial
    /// teaches in the chat view whatever the setting; otherwise `live`, the app's own value. Opens
    /// (`opensInChat`, and `SentEmailSummary.mayRun` through it), the inbox rows' chat preview and
    /// the Enable Chat View switch all go through it, so a run shows one view everywhere, before
    /// the AI choice too.
    ///
    /// Read in a view's body, it observes the run (`TutorialCoordinator` is `@Observable` and
    /// `isRunning` is read), so the view repaints when a run starts or ends.
    @MainActor static func followingTutorial(_ live: Bool) -> Bool {
        followingTutorial(live, tutorialRunning: TutorialCoordinator.shared.isRunning)
    }

    static func followingTutorial(_ live: Bool, tutorialRunning: Bool) -> Bool {
        tutorialRunning || live
    }
}

/// A thread as a chat: every email as a bubble, oldest at the top, the newest just above the
/// reply field. Tap a bubble for today's detail of that email, as a card from the bottom.
/// Reuses `MessageDetailViewModel` for loading, thread detection, live AI updates and mark-read.
/// The reply field (`ChatReplyField`) is today's Chat pill on the newest email, shown as
/// [mic] [field] [Send].
struct ChatThreadView: View {
    @State var viewModel: MessageDetailViewModel
    let highlightsOpenedMessage: Bool
    /// Opened by the inbox's Reply tag: once the AI Suggestion is ready, its card opens as a tap on
    /// it opens it (`ChatReplyStart`). A later true (the tag tapped again on this open) asks again.
    let startsReply: Bool
    /// Tells the open that asked that its request has ended, taken or dropped.
    let replyStartEnded: (() -> Void)?
    /// The Reply tag's request on this open (`ChatReplyStart`).
    @State private var replyStart: ChatReplyStart
    /// The email card's Reply tag was tapped: its request starts once the card has closed
    /// (`cardClosed`), so the compose card never races the closing sheet.
    @State private var cardReplyAsked = false
    /// The header of a thread another screen hosts (`ChatThreadOpened`): that screen's own toolbar
    /// item shows it, and this view keeps its people and takes its tap. Nil: this view's own item.
    let hostedHeader: ChatThreadHeader?
    /// The hosting screen's read of this thread on the row that replaced its opened email
    /// (`ChatNewThreadView.followSend`): this view takes it in place (`adoptReopened`).
    let reopened: ChatThreadOpened?
    /// The email the open's own read found before this view was pushed (`MessageOpenView.resolve`),
    /// nil when none matched or for a hosted thread: the header's people on the first frames,
    /// before this view's own reads come in.
    let openedHeader: MessageHeader?
    /// The app navigation's slot this chat fills (`ChatNavigationSlot`), nil for any other host:
    /// whether the chat is on screen follows it, read live (`isOnScreen`). Cleared for what the
    /// chat presents (its card, its covers), which decide by their own appearance.
    @Environment(\.chatNavigationSlot) private var navigationSlot

    @State private var context = ChatThreadContext()
    /// Emails that were unread when they first showed here; marked read as they show.
    @State private var unreadAtOpen: Set<String> = []
    @State private var seenIds: Set<String> = []
    @State private var didInitialScroll = false
    /// The app's phase: it has one window (`Info.plist`).
    @Environment(\.scenePhase) private var scenePhase
    /// What is presented over the chat, asked of UIKit (`canBeSeen`).
    @State private var presentedOver = PresentedOverScreen()
    /// The chat's own `onAppear` to `onDisappear`, which decides whether it is on screen only for a
    /// host with no navigation slot (search, reminders, a plain stack), where those calls are
    /// exact.
    @State private var appeared = false
    /// The chat's work while it is on screen (`screenWork`): the summary watch, the outbox replies
    /// and the context read, and the landing the summary watch waits for, written where it changes.
    @State private var screenGate = ScreenGate()
    /// How many context reads have finished (`followContext`): the first scroll waits for one.
    @State private var contextReads = 0
    /// Whether the chat is on screen: as the app's navigation shows it (`ChatNavigationSlot`), a
    /// pushed screen covering it, else from its own appearance. Never from its own appearance in
    /// the app's navigation: on iPhone the collapsed split view sends a chat opened by the
    /// selection a disappear right after it appears, and nothing after, while it stays on screen
    /// (ADR-IOS-054). The on-screen work (`screenGate`, written from it), the pill's compose cards,
    /// the contact pill's opens, the view model's visibility and the open panel all follow this one
    /// value.
    private var isOnScreen: Bool { navigationSlot?.shows ?? appeared }
    /// Emails whose bubble has come on screen during this presentation. With the newest
    /// `ChatViewConfig.summaryWindow`, the emails the chat checks for their summary. Only which rows
    /// are checked: whether a row still needs its summary is read from the database at each check.
    @State private var shownIds: Set<String> = []
    @State private var highlightedId: String?
    @State private var showsJumpButton = false
    @State private var cardMessage: MessageHeader?
    /// Counts the taps on bubbles and their links: a link whose email is still being read opens only while its tap
    /// is the newest (`openLink`).
    @State private var bubbleTaps = 0
    /// The system's opener for a web link; a test puts its own here.
    @Environment(\.openURL) private var openURL
    /// Taps on the line that names TabMail Account in the email card's chat: the card closes, then the page opens.
    @State private var cardAccountLineTaps = 0
    @Environment(\.accountLineTaps) private var accountLineTapsBelow

    // The reply field: today's Chat pill on the newest email.
    @State private var chatExpanded = false
    /// The open panel was opened by the user's drag up on the field, or its VoiceOver equivalent,
    /// outside the tutorial (`ChatReplyField.listensOnOpen`); false once it closes.
    @State private var panelOpenedByUser = false
    /// The collapsed field's height, notices and chips included: the height of the bottom bar,
    /// whose inset keeps the last bubble and the jump button above the field. The field grows to six
    /// lines, so it is measured; the open panel keeps the last resting height, and a drag's swell
    /// never reaches it (`pill(on:)` takes the swell back out of the layout, and a floating-point
    /// remainder of that is the same height, `pillHeightMoved`), so the chat does not move under
    /// either.
    @State private var pillHeight = ChatViewLayout.pillStartHeight
    /// A drag up on the collapsed field (`ChatFieldDrag`, `ChatFieldPan`): reset however the drag
    /// ends, a cancelled one included, with the pill's spring, so the swell always springs back
    /// (`fieldDragEnded`). Its progress is read only in modifiers (`ChatFieldDrag.Model`), never
    /// in this body.
    @State private var fieldDrag = ChatFieldDrag.Model()
    /// Cuts off a drag on the field the panel opened under (`ChatFieldPan.Cut`).
    @State private var fieldPanCut = ChatFieldPan.Cut()
    @State private var chatInputFocused = false
    @State private var chatWorking = false
    /// The ready AI Suggestion's compose card: the email it answers, and how it opens.
    @State private var readyReply: ChatReadyReply?
    /// The ghost tapped open, or the email the field's Send wrote, held in its place while its
    /// card is up (`ChatHeldGhost`).
    @State private var heldGhost: ChatHeldGhost?
    /// The user's own message the closed field's Send put up (`ChatFieldMessage`): from Send until
    /// its card is taken or the send ends.
    @State private var fieldMessage: ChatFieldMessage?
    /// The latest tap on the line under the AI Suggestion (`ChatAlternativeLink`), carried to the
    /// field, which puts its reply there (`ChatReplyField.alternativeTap`).
    @State private var alternativeTap: ChatAlternativeTap?
    /// A dictation into the field is under way (`ChatReplyField.dictationChanged`): no line under
    /// the AI Suggestion until it ends.
    @State private var fieldDictating = false
    /// The held ghost turning into the sent reply's bubble.
    @Namespace private var sentMorph
    @State private var agentCompose: AgentToolRouter.ComposeRequest?
    /// The chat's sends as bubbles (`ChatSendBubbles`): its replies in the outbox, read from the
    /// database, each kept, "Sent", from its filing until the chat shows its email.
    @State private var sends = ChatSendBubbles()
    /// Who the next reply goes to; Reply All until changed in Reply to.
    @State private var replyTarget = ChatReplyTarget.replyAll
    /// The account picked in Reply to's From; nil: none, and each card opens from the account of
    /// the email it answers (the thread's newest), which From shows (`Self.sender`). A new email the
    /// agent writes here starts from the same account.
    @State private var sender: Account?
    @State private var showsReplyTo = false
    @State private var showsOnlyList = false
    @State private var forwardMessage: MessageHeader?
    /// What is open among the chat's swipes (`ChatSwipeOpen`).
    @State private var swipeOpen = ChatSwipeOpen()
    /// Where the header ends and the reply field starts, in the swipes' space (`ChatSwipeOpen.reach`).
    @State private var headerBottom = -CGFloat.infinity
    @State private var pillTop = CGFloat.infinity
    @State private var showsMove = false
    /// A new email asked for by a contact pill or a `mailto:` link while this chat is on top
    /// (`ChatNewEmailCover`).
    @State private var newEmailCover: ChatNewEmailCover?
    @Environment(\.hasTabMailSession) private var hasTabMailSession
    /// The reply field's paperclip (ADR-IOS-114 decision 10): its pickers, and the card a pick
    /// made, held until its picker has closed.
    @State private var showsPhotoPicker = false
    @State private var showsFilePicker = false
    @State private var showsCamera = false
    @State private var pendingAttachCard: ChatReadyReply?
    /// A paperclip picker is open: from the menu's choice until its `onDismiss`. A pick that lands
    /// while it is waits for that `onDismiss`; one a picker reports after it (the Files picker can
    /// close itself first) opens at once, since nothing is closing any more.
    @State private var paperclipPickerOpen = false
    @Environment(\.dismiss) private var dismiss
    /// The app's accounts: a new email's card opens from its bound account, looked up here.
    @Environment(NavigationStore.self) private var navigationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// In the detail column: whether the list beside it has a sheet or cover up (`ListPresentationState`).
    @Environment(\.listPresentationBesideDetail) private var listPresentationBesideDetail
    @Environment(\.namedEmailIsUp) private var namedEmailIsUp
    /// Held only while a grow is pending: set when the AI Suggestion's row becomes Writing, cleared
    /// inside the fill's `withAnimation` (`showSuggestion`), so the working bubble filling in is one
    /// animated transaction with its re-pin. A ready suggestion with nothing held is the ghost, so
    /// opening on one never shows the working bubble.
    @State private var suggestionGrowPending = false
    /// Set by `showSuggestion` on the fill under Reduce Motion: the ghost fades in. Every other
    /// insertion of the ghost, and every removal, follows its transaction (at once).
    @State private var ghostFadesIn = false
    @AppStorage(AIService.optOutAllAIKey, store: AIService.optOutStore) private var optOutAllAI = false

    private static let bottomId = ChatOutgoing.bottomId
    private static let unreadLineId = "chat-unread-line"
    private static let chatSwipeId = "chat-swipe"
    /// What a drag on the reply field holds the interaction freeze under (`ChatSwipeHold`).
    static let fieldDragHoldId = "chat-field-drag"
    /// The pill's spring, as a model so its settling duration can be read.
    static let pillSpringModel = Spring(
        response: ChatViewLayout.pillSpringResponse, dampingRatio: ChatViewLayout.pillSpringDamping)
    private static let pillSpring = Animation.spring(pillSpringModel)
    /// After a drag on the field lets go, how long its swell takes to spring back: the pill's
    /// spring's own settling duration (about 0.6 s for response 0.45 and damping 0.82). The drag's
    /// freeze holds through it plus the freeze rule's cooldown.
    static let fieldDragSettle: Duration = .seconds(pillSpringModel.settlingDuration)

    init(
        messageId: String, expectedRfc822MessageId: String? = nil, expectedObservedUidValidity: Int? = nil,
        highlightsOpenedMessage: Bool = false, startsReply: Bool = false, replyStartEnded: (() -> Void)? = nil,
        openedHeader: MessageHeader? = nil, prepared: ChatThreadOpened? = nil
    ) {
        // `prepared`: the open read this chat before it slid in (`ChatOpenPreparation`), so its
        // first frame has the email, the thread's other emails and their context (ios#1757).
        self._viewModel = State(initialValue: prepared?.viewModel ?? MessageDetailViewModel(
            messageId: messageId, expectedRfc822MessageId: expectedRfc822MessageId,
            expectedObservedUidValidity: expectedObservedUidValidity, loadsBody: false))
        if let prepared { self._context = State(initialValue: prepared.context) }
        self.highlightsOpenedMessage = highlightsOpenedMessage
        self.startsReply = startsReply
        self.replyStartEnded = replyStartEnded
        self._replyStart = State(initialValue: ChatReplyStart(requested: startsReply))
        self.hostedHeader = nil
        self.reopened = nil
        self.openedHeader = openedHeader
    }

    /// A thread read before it shows (`ChatThreadOpened`): its first frame has the email and the
    /// user's own emails on the user's side, and the screen hosting it shows its header from the
    /// same frame. Its own load and context reads go on as for any open. `reopened`: the same
    /// thread read again on the row that replaced the opened email, which this view takes in place.
    init(opened: ChatThreadOpened, reopened: ChatThreadOpened? = nil) {
        self._viewModel = State(initialValue: opened.viewModel)
        self._context = State(initialValue: opened.context)
        self.highlightsOpenedMessage = false
        self.startsReply = false
        self.replyStartEnded = nil
        self._replyStart = State(initialValue: ChatReplyStart(requested: false))
        self.hostedHeader = opened.header
        self.reopened = reopened
        self.openedHeader = nil
    }

    // MARK: - Members

    private var members: [MessageHeader] { Self.members(of: viewModel) }

    /// The opened email and the thread's other emails read so far.
    static func members(of viewModel: MessageDetailViewModel) -> [MessageHeader] {
        (viewModel.message.map { [$0] } ?? []) + viewModel.threadMessages
    }

    private var thread: ChatThread {
        Self.thread(
            members: members, copies: viewModel.threadCopies, context: context, unreadAtOpen: unreadAtOpen,
            preferredId: viewModel.message?.id)
    }

    /// Who the header shows (ADR-IOS-114 decision 15), from the chat's first frame, so it is in the
    /// navigation bar before the chat slides in: once the thread's context is read, who the reply
    /// goes to (`ChatThread.replyPeople`); before that, the same people from what is already in
    /// memory: the emails read so far, else the email the open's read found (`opened`), with the
    /// user's own addresses left out by the accounts the app already holds (`knownAccounts`,
    /// `NavigationStore.accounts`). Nothing to show yet (no email found): nobody.
    static func headerPeople(
        _ thread: ChatThread, members: [MessageHeader], opened: MessageHeader?, context: ChatThreadContext,
        knownAccounts: [Account]
    ) -> [ChatThread.Person] {
        if context.isLoaded, !members.isEmpty { return thread.replyPeople }
        let early = members.isEmpty ? (opened.map { [$0] } ?? []) : members
        guard !early.isEmpty else { return [] }
        return Self.thread(
            members: early, context: ChatThreadContext(accounts: knownAccounts), unreadAtOpen: [],
            preferredId: early.first?.id
        ).replyPeople
    }

    /// This chat's header people (`headerPeople`). A message the view model found gone shows its
    /// Not Found, with nobody in the header.
    private var shownHeaderPeople: [ChatThread.Person] {
        // The app's accounts are read only until the context has its own: a sidebar refresh
        // reassigns them, and the chat need not draw again for it.
        Self.headerPeople(
            thread, members: members, opened: viewModel.messageNotFound ? nil : openedHeader, context: context,
            knownAccounts: context.isLoaded ? context.accounts : navigationStore.accounts)
    }

    /// Who the reply goes to is known: the thread's emails are in and its context read, with every
    /// email's account and its folders in it (`isLoaded` alone is also set before the context is
    /// read again for emails that just came in). Until then the reply's people could list nobody,
    /// the user beside the other person, or only the people of a draft in another account: "Reply
    /// to" (`ChatReplyToSheet`, from `ChatThread.replyPeople`) shows a spinner, while the header
    /// already shows who the chat is with; the AI Suggestion and the paperclip wait, and a pick
    /// that lands then opens no card (#1241).
    static func knowsReplyAudience(hasLoadedThread: Bool, contextLoaded: Bool, accountsRead: Bool) -> Bool {
        hasLoadedThread && contextLoaded && accountsRead
    }

    /// The chat of `members`, with `context` telling the user's own emails and folders apart.
    static func thread(
        members: [MessageHeader], copies: [MessageHeader] = [], context: ChatThreadContext,
        unreadAtOpen: Set<String>, preferredId: String?
    ) -> ChatThread {
        let accounts = context.accounts
        return ChatThread(
            members: members,
            copies: copies,
            replyAddresses: { newest in
                let reply = ChatThread.replyAllAudience(of: newest, accounts: accounts)
                return reply.to + reply.cc
            },
            ownAddresses: context.ownAddresses,
            ownNames: context.ownNames,
            draftFolderIds: context.draftFolderIds,
            sentFolderIds: context.sentFolderIds,
            unreadAtOpen: unreadAtOpen,
            preferredId: preferredId)
    }

    /// Changes whenever a bubble's content can change: a member arrives or leaves, its text
    /// message lands, or its body does (attachments, invite).
    private var memberKey: [String] { Self.memberKey(of: members) }

    static func memberKey(of members: [MessageHeader]) -> [String] {
        members.map { "\($0.id)|\($0.summaryTextMessage != nil)|\($0.bodyComplete)" }
    }

    /// The hosting screen's read of this thread on the row that replaced its opened email, by its
    /// view model: a new read is taken in place (`adoptReopened`).
    private var reopenedKey: ObjectIdentifier? {
        reopened.map { ObjectIdentifier($0.viewModel) }
    }

    /// The rows the chat shows its emails by (`MessageDetailViewModel.chatRows`): its emails and the
    /// copies they stand for. A send's bubble ends once its email is one of them.
    private var chatRowIds: Set<String> {
        Set(viewModel.chatRows.map(\.id))
    }

    /// The chat's sends to show, oldest first (`ChatSendBubbles.replies`).
    private var unsentReplies: [ChatUnsentReply] {
        sends.replies(showing: chatRowIds)
    }

    /// The Message-IDs of the chat's emails, normalized.
    private var messageIds: Set<String> { Self.messageIds(of: members) }

    static func messageIds(of members: [MessageHeader]) -> Set<String> {
        Set(members.compactMap { $0.rfc822MessageId.map(EmailFilter.normalizeMessageId) })
    }

    private var isAnyPresentation: Bool {
        cardMessage != nil || readyReply != nil || agentCompose != nil
            || forwardMessage != nil || showsReplyTo || showsMove || newEmailCover != nil
            || showsPhotoPicker || showsFilePicker || showsCamera || pendingAttachCard != nil
            || namedEmailIsUp
    }

    // MARK: - Body

    var body: some View {
        presentations(on: container)
            .environment(\.chatNavigationSlot, nil)
    }

    /// The chat with its lifecycle modifiers. Its sheets and covers go on after them, in
    /// `presentations(on:)`: one chain was more than the compiler type-checks in reasonable time.
    private var container: some View {
        // Lifecycle modifiers hang on this stable container, never on the branches the load
        // itself flips (ADR-IOS-054).
        ZStack {
            if viewModel.message != nil {
                chatContent(thread)
            } else if viewModel.messageNotFound {
                ContentUnavailableView {
                    Label("Message Not Found", systemImage: "envelope.badge.shield.half.filled")
                } description: {
                    Text("This message may have been moved or deleted.")
                } actions: {
                    Button("Retry") { Task { await viewModel.retryLoad() } }
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.previewPaneBg)
        .dismissKeyboardOnTap()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // The bar stays while the opened pill has focus, unlike the inbox and the email screen: it
        // holds who the chat is with, and Messages never hides it.
        .task {
            noteMembers()
            await viewModel.loadBody()
        }
        // A context read (`followContext`, in the on-screen work) lands the chat once the thread
        // is in too.
        .onChange(of: contextReads) { _, _ in scrollOnceLoaded() }
        // `initial`: a chat read before it shows (`ChatThreadOpened`) has its copies already, and
        // no change follows for them.
        .onChange(of: viewModel.threadCopies.map(\.id), initial: true) { _, _ in noteCopies() }
        .onChange(of: memberKey) { _, _ in noteMembers() }
        // A send's email the chat now shows ends its bubble, also if the email leaves it later.
        .onChange(of: chatRowIds) { _, shown in endSends(shownIn: shown) }
        // The sends follow their emails, from outbox item to Sent copy to the server's copy
        // (`ChatSendBubbles.follow`), as the chat's emails do. A send filed: the chat reads its
        // emails again, after its bubble points at the copy, so the bubble gives way to the copy
        // in the pass that shows it. The name's type is spelled out: the implicit `.mailPointersMoved`
        // took this chain past the type checker's limit (memory 163).
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name.mailPointersMoved)) { followMoves($0) }
        .onChange(of: reopenedKey) { _, _ in adoptReopened() }
        // A new newest email has its own people: the next reply is a Reply All to them.
        .onChange(of: thread.newest.map(ChatThread.copyKey)) { _, _ in replyTarget = .replyAll }
        // A held ghost whose card sent waits for the reply to show, then turns into its bubble.
        .onChange(of: sentReplyShows) { _, _ in endHeldGhostIfDone() }
        // The field's send ended (nothing written, Stop, or its card done): the user's bubble goes
        // (its words are back in the field unless the email went out), and the row is the chat's own
        // AI Suggestion again.
        .onChange(of: chatWorking) { _, working in
            if !working { fieldMessage = nil }
        }
        .toolbar {
            // Who the reply goes to, in the navigation bar as in Messages: the avatars level with
            // Back, the names under them. A hosted thread's header is its host's own item, there
            // for a page's whole life, so the bar never loses its header when the host becomes
            // this thread: a new item comes into the bar some commits after the content, as it does
            // in a cover (IOS-UI-015).
            // One header from the first build, its people updated in place: content the item gains
            // later (after an empty first build) came into the bar only once the push had ended,
            // half a second after the bubbles (ios#1741).
            if hostedHeader == nil {
                ToolbarItem(placement: .principal) {
                    ChatHeaderView(people: shownHeaderPeople) { openReplyTo() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Forward the newest email, in today's forward compose. The tutorial's mail
                // actions are off.
                Button {
                    guard TutorialCoordinator.shared.admits(.other) else { return }
                    forwardMessage = thread.newest
                } label: {
                    Image(systemName: "arrowshape.turn.up.right")
                }
                .disabled(thread.newest == nil)
                .accessibilityLabel("Forward")
                .accessibilityIdentifier(Self.forwardId)
            }
        }
        .onChange(of: viewModel.hasLoadedThread) { _, _ in scrollOnceLoaded() }
        // A hosted header shows this thread's people, and its names open who the reply goes to.
        .onChange(of: thread.replyPeople, initial: true) { _, people in
            if let hostedHeader, hostedHeader.people != people { hostedHeader.people = people }
        }
        .onChange(of: hostedHeader?.asksReplyTo == true) { _, asks in
            guard asks else { return }
            hostedHeader?.asksReplyTo = false
            openReplyTo()
        }
        // Part 3 of the tutorial: the email reference opened this chat at Jordan's email.
        .task(id: viewModel.message?.id) {
            guard let opened = viewModel.message else { return }
            TutorialCoordinator.shared.messageOpened(accountId: opened.accountId, messageId: opened.messageId)
        }
        .onAppear {
            #if DEBUG
            NSLog("[cv9diag] onAppear didInitialScroll=%d", didInitialScroll ? 1 : 0)
            #endif
            appeared = true
            showScreenWork(isOnScreen)
            viewModel.isViewVisible = navigationSlot?.shows ?? true
            Task { await viewModel.loadBody() }
        }
        .onDisappear { disappeared() }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .chatScreenSpuriousDisappear)) { _ in disappeared() }
        #endif
        .onChange(of: isOnScreen) { _, shown in
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatView] onScreen=\(shown) slot=\(navigationSlot.map { "\($0.kind)" } ?? "none")")
            }
            showScreenWork(shown)
            if shown { viewModel.isViewVisible = true } else { leftScreen() }
        }
        .onChange(of: isAnyPresentation) { _, active in viewModel.hasActivePresentation = active }
        .background(ChatSight(isInFront: isInFront, presentedOver: presentedOver) { noteJoined() })
        .showsNamedEmails(of: viewModel, slot: navigationSlot, isOnScreen: isOnScreen) { showNamed($0) }
        // However the panel closes, its opening's mark goes with it (`ChatReplyField.listensOnOpen`),
        // so a later opening that is not the user's never listens.
        .onChange(of: chatExpanded) { _, open in if !open { panelOpenedByUser = false } }
        .onSignal(.openMessageWithChat) { notification in
            guard let msgId = notification.userInfo?["messageId"] as? String, msgId == viewModel.messageId else { return }
            withAnimation(Self.pillSpring) { chatExpanded = true }
        }
        .onSignal(.emailPillTapped) { _ in
            guard !NamedEmailInFront.shared.takesEmail else { return }
            withAnimation(Self.pillSpring) { chatExpanded = false }
        }
        // A contact pill or a `mailto:` link: one screen takes each request, the one on top. This
        // chat takes it while it shows and nothing is presented over it; its email card's screen
        // takes it while that card is up, and a pushed screen (`isOnScreen`) takes it itself. In
        // the detail column it takes none while the list beside it has a sheet or cover up (iPad).
        // Nor while a compose, a draft or a preview is up anywhere (`composeOrPreviewIsUp`).
        .onSignal(.contactPillComposeTapped) { notification in
            guard isOnScreen, !isAnyPresentation, listPresentationBesideDetail?.isUp != true,
                  !ChatNewEmailCover.composeOrPreviewIsUp else { return }
            guard let request = ChatNewEmailCover.request(from: notification) else { return }
            withAnimation(Self.pillSpring) { chatExpanded = false }
            newEmailCover = .make(
                request: request, opensInChat: ChatViewConfig.opensInChat, signedIn: hasTabMailSession,
                chatAccount: Account.primary(), composeAccount: Account.primary())
            // Without the request's recipients: the log is kept on the device and can be shared.
            BackgroundSyncLogger.logDebug("[ChatThread] Contact pill compose")
        }
        // The queue was rebuilt from the database (every sync start, AI re-enable): what it held
        // for this chat may be gone, so the shown chat checks its rows again.
        .onReceive(NotificationCenter.default.publisher(for: .aiQueueRebuilt).receive(on: DispatchQueue.main)) { _ in
            guard didInitialScroll, isOnScreen else { return }
            Self.askForSummaries(thread: thread, shownIds: shownIds)
        }
    }

    /// The chat's sheets and covers, on `content` (the body's `container`) after its lifecycle modifiers.
    private func presentations(on content: some View) -> some View {
        content
        .onChange(of: cardAccountLineTaps) {
            guard cardMessage != nil else { return }
            cardMessage = nil
            AccountLine.tapped(in: accountLineTapsBelow)
        }
        .sheet(item: $cardMessage, onDismiss: cardClosed) { msg in
            // Today's detail rendering of that email alone, from the bottom, with no row swipe
            // actions: a swipe down, or sideways either way, returns (ADR-IOS-114 decision 9). Its
            // Reply tag closes it and then does what a tap on the AI Suggestion does.
            NavigationStack {
                MessageDetailView(messageId: msg.id, expectedRfc822MessageId: msg.rfc822MessageId,
                                  asChatCard: true, onChatReplyTag: { cardReplyTagTapped() })
            }
            .showsNamedEmails()
            // TabMail Account would open behind the card.
            .environment(\.accountLineTaps, $cardAccountLineTaps)
            .presentationDetents([.fraction(ChatViewLayout.cardHeightFraction)])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $readyReply, onDismiss: readyCardClosed) { ready in
            let _ = ChatThreadView.logReadyCard(ready)
            // Today's reply compose: the ghost's, Reply All with the AI Suggestion in its box (the
            // full reply of the row the ghost showed, read with it, so the card holds the reply
            // that was tapped), or the paperclip's, with what was picked. It leaves the field
            // alone: the field's words are not what it sends, and a sent reply retires the
            // suggestion through the outbox.
            ready.composeView(account: sender, openedOn: composeScreen(answering: ready.message)) { outcome in readyCardEnded(outcome) }
        }
        .fullScreenCover(item: $agentCompose, onDismiss: readyCardClosed) { composeView(for: $0) }
        .fullScreenCover(item: $forwardMessage) {
            ComposeView(replyTo: $0, account: sender, isForward: true, openedOn: composeScreen(answering: $0))
        }
        .fullScreenCover(item: $newEmailCover) { ChatNewEmailCoverView(cover: $0) }
        // Captured, so the body runs again when it changes and the open sheet gets it.
        .sheet(isPresented: $showsReplyTo) { [knowsReplyAudience] in
            ChatReplyToLoader(isReady: knowsReplyAudience) {
                let shown = Self.sender(picked: sender, answering: thread.newest, accounts: navigationStore.accounts)
                ChatReplyToSheet(replyPeople: thread.replyPeople, target: replyTarget,
                                 sender: shown, accounts: navigationStore.accounts) { target, picked in
                    replyTarget = target
                    sender = Self.kept(picked: picked, shown: shown, current: sender)
                }
            }
        }
        // The reply field's paperclip: a pick makes the reply's card, which opens once its picker
        // has closed (each picker's `onDismiss`): UIKit refuses the card's cover while the picker
        // is still closing.
        .sheet(isPresented: $showsPhotoPicker, onDismiss: openPendingAttachCard) {
            PhotoLibraryPickerView { providers in attachPicked(.photos(providers)) }
        }
        .sheet(isPresented: $showsFilePicker, onDismiss: openPendingAttachCard) {
            FilePickerView { urls in attachPicked(.files(urls)) }
        }
        .fullScreenCover(isPresented: $showsCamera, onDismiss: openPendingAttachCard) {
            CameraPickerView { image in attachPicked(.camera(image)) }
        }
        #if DEBUG
        // Test seam: a hosted test cannot drive the system pickers, so it hands over a pick here
        // and closes the picker as a picker does: the pick, then its `onDismiss`. Production never
        // posts it.
        .onReceive(NotificationCenter.default.publisher(for: .chatPaperclipPickForTesting)) { note in
            guard let pick = note.object as? ComposeAttachmentPick else { return }
            attachPicked(pick)
            openPendingAttachCard()
        }
        // Test seam: the paperclip's pop-up is a UIKit presentation a hosted test cannot drive, so
        // the test makes the pop-up's choice here and then drives the real picker. Production never
        // posts it.
        .onReceive(NotificationCenter.default.publisher(for: .chatPaperclipOpenForTesting)) { note in
            guard let source = note.object as? ChatNewEmailField.AttachSource else { return }
            attachFromField(source)
        }
        #endif
        .sheet(isPresented: $showsMove) {
            if let opened = viewModel.message {
                MoveFolderPicker(accountId: opened.accountId, currentFolderPath: opened.folderPath) { path in
                    moveChat(toFolderPath: path)
                }
            }
        }
    }

    @ViewBuilder
    private func chatContent(_ thread: ChatThread) -> some View {
        let offersArchive = viewModel.chatHasInboxCopy
        let shown = thread.newest.flatMap { shownSuggestion(on: $0, thread: thread) }
        let suggestion = thread.newest.flatMap { suggestionPhase(on: $0, shown: shown, thread: thread) }
        Group {
            ScrollViewReader { proxy in
                ScrollView {
                    // A plain stack: every row has its real height, so one scroll lands where it
                    // aims. A lazy stack starts rows at guessed heights and moves the target while
                    // they measure (memory 036). Threads are short, and the AI work is bounded by
                    // what the chat asks for, not by what it builds.
                    VStack(spacing: ChatViewLayout.bubbleSpacing) {
                        ForEach(thread.items) { item in
                            // Only the arriving newest email rises (or fades in); no other row,
                            // and nothing of the open's own load.
                            row(item, thread: thread, offersArchive: offersArchive)
                                .transition(ChatArrival.transition(
                                    ChatArrival.style(reduceMotion: reduceMotion),
                                    isArrivalRow: item.id == thread.items.last?.id
                                        && ChatArrival.animates(landed: didInitialScroll, newestIsOwn: item.isOwn)))
                                // Debug UI tests only: where the newest row sits during a field drag.
                                .modifier(ChatFieldDragMarker.Row(isNewest: item.id == thread.items.last?.id))
                        }
                        // The user's side of the chat's bottom, as every chat shows it: replies in
                        // the outbox, the bubble held while its card is up, the field's message,
                        // then the gap above the field (`ChatOutgoingRows`). Last, when none of
                        // those shows, the AI Suggestion where the reply lands once sent: the
                        // working bubble while it is written, then the ghost.
                        ChatOutgoingRows(unsentReplies: unsentReplies, heldGhost: heldGhost, fieldMessage: fieldMessage,
                                         morph: sentMorph, undoScreen: .chat) {
                            if let newest = thread.newest, let suggestion {
                                if !suggestionGrowPending, case .ready(let text) = suggestion {
                                    let move = tutorialMove(thread)
                                    // A tap opens the suggestion this ghost shows (`shown`: `.ready` comes only from it).
                                    ChatSuggestionBubble(text: text, pulses: move == .tapSuggestion,
                                                         alternative: alternativeLink(shown: shown, on: newest)) {
                                        if let shown { openSuggestion(shown, on: newest, tutorialMove: move) }
                                    }
                                    .transition(.asymmetric(
                                        insertion: ghostFadesIn
                                            ? .opacity.animation(.easeInOut(duration: ChatSuggestionConfig.ghostFadeDuration))
                                            : .opacity,
                                        removal: .opacity))
                                } else {
                                    ChatSuggestionWorkingBubble()
                                        .transition(.opacity)
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    // A new email rises from behind the field and the rows above move up with it,
                    // its height growing inside the same animation. Not the open's own landing, and
                    // not the user's own sent reply.
                    .animation(ChatArrival.animates(landed: didInitialScroll, newestIsOwn: thread.items.last?.isOwn ?? false)
                               ? ChatArrival.animation(ChatArrival.style(reduceMotion: reduceMotion)) : nil,
                               value: thread.items.last?.id)
                }
                // Only the user's hand ends the landing. A programmatic scroll that animates (a
                // late height arriving inside an animated transaction) or its settling is not the
                // user: the chat stays pinned while the ghost and the field's height arrive.
                .onScrollPhaseChange { old, phase in
                    #if DEBUG
                    NSLog("[cv9diag] real phase %@ -> %@", String(describing: old), String(describing: phase))
                    #endif
                    endLanding(on: phase)
                }
                #if DEBUG
                // Test seam: tests cannot make a hand scroll or a programmatic animation phase on
                // demand, so they post one here. Production never posts it.
                .onReceive(NotificationCenter.default.publisher(for: .chatScrollPhaseForTesting)) { note in
                    NSLog("[cv9diag] seam received object=%@", String(describing: note.object))
                    if let phase = note.object as? ScrollPhase { endLanding(on: phase) }
                }
                #endif
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let isAbove = Self.distanceBelowVisible(contentHeight: geo.contentSize.height, offsetY: geo.contentOffset.y,
                                                            topInset: geo.contentInsets.top, containerHeight: geo.containerSize.height) > ChatViewLayout.jumpButtonThreshold
                    #if DEBUG
                    if isAbove { NSLog("[cv10diag] jump shows at %@", String(describing: geo)) }
                    #endif
                    return isAbove
                } action: { _, isAbove in
                    withAnimation(.easeInOut(duration: 0.2)) { showsJumpButton = isAbove }
                }
                // While the landing still holds the chat at the bottom, an arrival re-pins it in the
                // same animation as the rise (the landing's re-pin path below), so the new email
                // ends fully above the field and the chat never jumps.
                .onChange(of: thread.items.last?.id) { old, new in
                    guard ChatArrival.isArrival(landed: didInitialScroll, oldNewest: old, newNewest: new,
                                                newestIsOwn: thread.items.last?.isOwn ?? false),
                          let target = scrollTarget else { return }
                    withAnimation(ChatArrival.animation(ChatArrival.style(reduceMotion: reduceMotion))) {
                        proxy.scrollTo(target.id, anchor: target.anchor)
                    }
                }
                .onChange(of: suggestion, initial: true) { old, new in
                    showSuggestion(new, from: old, proxy: proxy)
                }
                // The inbox's Reply tag: the AI Suggestion's card opens once the suggestion shows
                // (`ChatReplyStart`), through the ghost's own tap.
                .onChange(of: replyStartInput(thread, shown: shown, suggestion: suggestion), initial: true) { _, input in
                    takeReplyStart(input, shown: shown, thread: thread)
                }
                .onChange(of: startsReply) { _, starts in
                    // The open ended the request (the user went back, chose another email or
                    // opened a screen over the chat): it ends here too, unfired.
                    guard starts else { return endReplyStart() }
                    replyStart = ChatReplyStart(requested: true)
                    takeReplyStartNow()
                }
                // The user's own message going up in the AI Suggestion's place changes the row's
                // height: the re-pin runs with the fill's animation, so the row stays above the field.
                .onChange(of: fieldMessage?.text) { _, text in
                    guard text != nil, let target = scrollTarget else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: ChatSuggestionConfig.fillDuration)) {
                        proxy.scrollTo(target.id, anchor: target.anchor)
                    }
                }
                .onChange(of: scrollTarget) { _, target in
                    #if DEBUG
                    NSLog("[cv9diag] scrollTarget -> %@", String(describing: target?.id))
                    #endif
                    guard let target else { return }
                    proxy.scrollTo(target.id, anchor: target.anchor)
                }
                // The first scroll can be dropped while the screen is still settling (memory 036),
                // and late content (attachment chips, a summary) changes the heights. The first
                // pass shows the opened email alone, which `defaultScrollAnchor(.bottom)` sits at
                // the bottom with a top inset filling the rest; that fill goes a pass or more after
                // the thread lands, and on that inset change the platform keeps the offset plus the
                // top inset, which moves a bottom landing past the bottom by the fill (memory 036).
                // So the landing is issued again on every size or inset change until the user's
                // scroll (`endLanding`) or a jump-button tap ends it. The field's height and the
                // keyboard arrive as the bottom bar's inset, so the bottom inset counts too.
                .onScrollGeometryChange(for: [CGFloat].self) { geo in
                    [geo.containerSize.height, geo.contentSize.height, geo.contentInsets.top, geo.contentInsets.bottom]
                } action: { old, new in
                    #if DEBUG
                    NSLog("[cv9diag] size %@ -> %@ target=%@", String(describing: old), String(describing: new), String(describing: scrollTarget?.id))
                    #endif
                    guard let target = scrollTarget else { return }
                    proxy.scrollTo(target.id, anchor: target.anchor)
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsJumpButton {
                        jumpButton {
                            // The user's tap ends the landing: its animated scroll is not a hand
                            // scroll, and a held target would pull the chat back on the next height.
                            scrollTarget = nil
                            withAnimation { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
                            #if DEBUG
                            NSLog("[cv9diag] jump tapped")
                            NotificationCenter.default.post(name: .chatJumpTappedForTesting, object: nil)
                            #endif
                        }
                    }
                }
                // Swiping left anywhere between the header and the pill slides the whole chat. With
                // no Inbox copy there is no Archive, and no full swipe: the gesture that archives
                // everywhere else never trashes.
                .modifier(ChatSwipeReveal(
                    id: Self.chatSwipeId, edge: .trailing, buttons: chatSwipeButtons(offersArchive: offersArchive),
                    allowsFullSwipe: offersArchive, open: swipeOpen))
                .accessibilityActions {
                    ForEach(chatSwipeButtons(offersArchive: offersArchive)) { button in
                        Button(button.title, action: button.action)
                    }
                }
            }
            // A bar inset, not a plain one: the navigation bar's scroll edge reaches under the
            // subject and the tutorial card, so the chat scrolls under the whole header, never
            // through it (Messages).
            .safeAreaBar(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    ChatSubjectLine(subject: subject(thread), labels: context.labels, landed: didInitialScroll,
                                    reportContent: { AISummariesNotice.reportContent(items: thread.items, unsent: unsentReplies) })
                    tutorialCard(thread)
                }
                // The open swipe is reachable only below the header.
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ChatSwipeOpen.space)).maxY } action: {
                    headerBottom = $0
                    swipeOpen.reach(top: $0, bottom: pillTop)
                }
            }
            .overlay {
                if chatExpanded {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            ChatFieldDragMarker.dimTapped()
                            withAnimation(Self.pillSpring) { chatExpanded = false }
                        }
                        .transition(.opacity)
                }
            }
            // The reply field is the chat's bottom bar, as in Messages: the chat scrolls under it
            // and the system blurs the strip below it. One field, always here. The bar is a slot
            // of the collapsed field's height, so the inset, and the chat under the opened panel,
            // do not move.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if thread.newest != nil {
                    Color.clear.frame(height: pillHeight)
                }
            }
            // The field itself is drawn over the slot, on the page, not inside the bar: the bar's
            // UIKit container takes touches only inside its own bounds, so a panel opened upward
            // out of it could be seen but not touched above the slot (its history did not scroll,
            // and taps fell through to the dim behind it). Both sit on the same safe-area bottom.
            .overlay(alignment: .bottom) {
                if let newest = thread.newest {
                    pill(on: newest)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if !chatExpanded, Self.pillHeightMoved(from: pillHeight, to: height) { pillHeight = height }
                        }
                        // ...and above the reply field.
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ChatSwipeOpen.space)).minY } action: {
                            pillTop = $0
                            swipeOpen.reach(top: headerBottom, bottom: $0)
                        }
                }
            }
        }
        // While a swipe is open, a drag or tap anywhere else on the screen only closes it. The
        // closer's anchor fills the space every swipe frame is measured in.
        .background(ChatSwipeCloser(open: swipeOpen))
        .coordinateSpace(.named(ChatSwipeOpen.space))
    }

    @ViewBuilder
    private func row(_ item: ChatThread.Item, thread: ChatThread, offersArchive: Bool) -> some View {
        if item.showsUnreadLine {
            ChatUnreadLine().id(Self.unreadLineId)
        }
        if item.showsTimeStamp {
            Text(ChatTimeStamp.text(for: item.header.date))
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        }
        ChatBubbleView(
            item: item,
            isGroup: thread.isGroup,
            extras: context.extras[item.id],
            isHighlighted: highlightedId == item.id,
            isSummarizing: !viewModel.givenUp.texts.contains(item.id),
            actions: bubbleSwipeButtons(item, thread: thread) + chatSwipeButtons(offersArchive: offersArchive).map { button in
                ChatSwipeButton(title: "\(button.title) chat", systemImage: button.systemImage, tint: button.tint, action: button.action)
            },
            onLink: { openLink($0, in: item.header) },
            onOpen: {
                bubbleTaps += 1
                cardMessage = item.header
            })
        // A full right swipe runs the read action at the edge (Unread from here, Read up to here), as
        // a full left swipe archives.
        .modifier(ChatSwipeReveal(
            id: item.id, edge: .leading, buttons: bubbleSwipeButtons(item, thread: thread),
            allowsFullSwipe: true, open: swipeOpen))
        .id(item.id)
        // Shown by one rule for every height (`ChatRowVisibility`), measured against the scroll
        // view, so a row taller than the screen is shown too.
        .onGeometryChange(for: Bool.self) { proxy in
            ChatRowVisibility.isShown(proxy)
        } action: { shown in
            guard shown else { return }
            shownIds.insert(item.id)
            askAsShown(item, in: thread)
        }
    }

    /// A tapped link: the address of the email itself that it stands for opens, a mail address in our compose. With
    /// none, the tap opens the email, as a tap beside the link does. The email is read only now, and nothing opens once
    /// the user has left the chat or tapped another bubble meanwhile.
    private func openLink(_ link: ChatBubbleLinks.Link, in email: MessageHeader) {
        bubbleTaps += 1
        let tap = bubbleTaps
        Task {
            let url = await ChatBubbleLinks.url(for: link, emailId: email.id)
            // Off its window: another screen has taken the chat's place, which `canBeSeen` alone doesn't tell.
            guard tap == bubbleTaps, canBeSeen, presentedOver.anchor?.window != nil, !isAnyPresentation else { return }
            guard let url else {
                BackgroundSyncLogger.logDebug("[ChatThread] Link not in its email, opening the email")
                cardMessage = email
                return
            }
            BackgroundSyncLogger.logDebug("[ChatThread] Link opened: \(LoggableURL.origin(url))")
            if let mail = MailtoRequest.parse(url) {
                NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: mail.toUserInfo())
            } else {
                openURL(url)
            }
        }
    }

    private func subject(_ thread: ChatThread) -> String {
        thread.newest?.subject ?? viewModel.message?.subject ?? ""
    }

    private func jumpButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: ChatViewLayout.jumpButtonSize, height: ChatViewLayout.jumpButtonSize)
                .glassEffect(.regular.interactive(), in: .circle)
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.trailing)
        // Above the bottom bar, whose inset the overlay already keeps clear.
        .padding(.bottom, ChatViewLayout.pillGap)
        .transition(.opacity)
        .accessibilityLabel("Jump to the newest email")
    }

    // MARK: - Opening rules

    private struct ScrollTarget: Equatable {
        let id: String
        let anchor: UnitPoint
    }

    /// Whether a scroll phase is the user's own scroll, the only thing that ends the landing's pin.
    static func userTookOver(_ phase: ScrollPhase) -> Bool {
        phase == .tracking || phase == .interacting
    }

    /// How far the chat's end sits below the part of the screen between the top bar and the
    /// field: 0 at the bottom, d once scrolled up by d, below 0 when a short chat leaves room.
    /// The scroll geometry's container height leaves out both bars, while its offset counts from
    /// under the top bar, so the top bar's inset is added back. Without it a tall top bar (the
    /// tutorial's coach card) reads as chat below the screen and the jump button shows at the bottom.
    static func distanceBelowVisible(contentHeight: CGFloat, offsetY: CGFloat, topInset: CGFloat, containerHeight: CGFloat) -> CGFloat {
        contentHeight - (offsetY + topInset + containerHeight)
    }

    /// A scroll phase began: the user's own scroll ends the landing.
    private func endLanding(on phase: ScrollPhase) {
        #if DEBUG
        NSLog("[cv9diag] endLanding phase=%@ target=%@ ends=%d", String(describing: phase), String(describing: scrollTarget?.id), Self.userTookOver(phase) ? 1 : 0)
        #endif
        if Self.userTookOver(phase) { scrollTarget = nil }
    }

    /// Where the open lands (`scrollOnceLoaded`). Held until the user's scroll (`userTookOver`) or a
    /// jump-button tap, so the landing is issued again while the screen settles; then the user owns it.
    @State private var scrollTarget: ScrollTarget?

    /// Reads every other copy the thread loaded of an email the chat shows, the first time it
    /// loads, as the shown copy is read: in another folder or account, it is the same email. Each
    /// by its own row (ADR-IOS-068 D4). Copies place no Unread line and ask for no summary.
    private func noteCopies() {
        guard mayNote(viewModel.threadCopies) else { return }
        for copy in viewModel.threadCopies where seenIds.insert(copy.id).inserted {
            viewModel.markReadAsShown(copy)
        }
    }

    // The send bubbles' handlers. Each is a method of its own, called in one line from the body:
    // the body's chain is at the type checker's limit (memory 163).

    /// Posted pointer moves (`.mailPointersMoved`): the sends follow their emails (`ChatSendBubbles.follow`),
    /// and so do the emails this chat has read on open and its Unread line, or an email the user set to
    /// Unread is read again under its new id (ios#2042). The old ids stay: `viewModel` shows them until a
    /// preview closes (`applyPointerMoves`).
    private func followMoves(_ notification: Notification) {
        guard let moves = MailPointerMoves.posted(in: notification) else { return }
        seenIds.formUnion(moves.following(headers: seenIds))
        unreadAtOpen.formUnion(moves.following(headers: unreadAtOpen))
        if sends.follow(moves) { viewModel.reloadThread() }
        sends.end(shownIn: chatRowIds)
    }

    /// The chat shows the rows `rowIds`: a send whose email is one of them ends its bubble.
    private func endSends(shownIn rowIds: Set<String>) {
        sends.end(shownIn: rowIds)
    }

    /// The chat's outbox replies, observed by the Message-IDs of `viewModel`'s emails while the
    /// chat is on screen, into `sends`. A change of the Message-IDs starts the observation again.
    private static func followSends(of viewModel: MessageDetailViewModel, sends: Binding<ChatSendBubbles>) async {
        await follow({ messageIds(of: members(of: viewModel)) }) { ids in
            do {
                for try await found in ChatUnsentReply.changes(answering: ids) {
                    guard !Task.isCancelled else { return }
                    // A row left the outbox (Undo, a discard, or the send's cleanup): the chat
                    // reloads its emails. A sent reply's bubble stays, "Sent", until its copy is one
                    // of them (`ChatSendBubbles`).
                    if sends.wrappedValue.read(found) { viewModel.reloadThread() }
                }
            } catch {
                BackgroundSyncLogger.logDebug("[Chat] unsent reply observation ended: \(error)")
            }
        }
    }

    /// The chat's context (`ChatThreadContext`), read for `viewModel`'s emails while the chat is on
    /// screen, into `context`, again whenever a bubble's content can change (`memberKey`). Each
    /// finished read counts in `reads`, which lands the chat (`scrollOnceLoaded`).
    private static func followContext(
        of viewModel: MessageDetailViewModel, context: Binding<ChatThreadContext>, reads: Binding<Int>
    ) async {
        await follow({ memberKey(of: members(of: viewModel)) }) { _ in
            let emails = members(of: viewModel)
            guard !emails.isEmpty else { return }
            let loaded = await ChatThreadContext.load(members: emails, pool: AppDatabase.dbPool)
            // A member change cancels this load and starts the next. A cancelled read comes back
            // empty, maybe after the next load has shown its context: never show it.
            guard !Task.isCancelled else { return }
            // A read that failed changes nothing on screen, the accounts a reply leaves out
            // included (#1241); it still ends the open's wait, so the chat lands.
            if loaded.isLoaded { context.wrappedValue = loaded }
            reads.wrappedValue += 1
            await followSentFiles(of: emails, shown: loaded, context: context)
        }
    }

    /// A file just sent shows chips with nothing to tap until its copy's body is fetched
    /// (`ChatMemberExtras.ownFiles`). The body fetch tells no screen, so while such chips show, the
    /// chat follows those emails' bodies in the database and reads its context again as one lands.
    /// Only the context: the emails' rows on screen stay as they are. Runs inside the context
    /// read's work, so a member change or the chat leaving the screen ends it.
    private static func followSentFiles(
        of emails: [MessageHeader], shown: ChatThreadContext, context: Binding<ChatThreadContext>
    ) async {
        let sent = emails.map(\.id).filter { shown.extras[$0]?.ownFiles != nil }
        guard !sent.isEmpty else { return }
        do {
            for try await states in ChatSummaryState.changes(ids: sent) where states.contains(where: \.bodyComplete) {
                let loaded = await ChatThreadContext.load(members: emails, pool: AppDatabase.dbPool)
                guard !Task.isCancelled else { return }
                if loaded.isLoaded { context.wrappedValue = loaded }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Chat] sent file observation ended: \(error)")
        }
    }

    /// The hosting screen read this thread again on the row that replaced the opened email: the
    /// server's copy of the user's own sent email, which a sync puts in place of the send's
    /// optimistic copy under another id (`ChatNewThreadView.followSend`). Its view model and context
    /// take the place of this view's, in place: whatever is open over the thread stays open, and
    /// the field keeps its words, since the chat's key is the thread's (`ChatThreadKey`). A Send
    /// from the field then writes to the row that is there, not to the one that has gone.
    private func adoptReopened() {
        guard let reopened, reopened.viewModel !== viewModel else { return }
        viewModel.isViewVisible = false
        reopened.viewModel.isViewVisible = isOnScreen
        viewModel = reopened.viewModel
        context = reopened.context
        screenGate.restart(screenWork(of: reopened.viewModel))
    }

    /// Records each email the first time it shows, then marks it read. Its unread state at
    /// that moment places the Unread line. An email that joins the open chat (a Sent copy the
    /// provider filed under a Message-ID of its own has no summary from Send) changes the member
    /// ids, which restarts the summary observation (`followSummaries`): its first value asks for the
    /// newest emails, the joining one first. A draft that joins is not one of the chat's emails and
    /// is never asked for.
    ///
    /// One that joins the chat after its open landed is noted only once the user can see the chat
    /// (`canBeSeen`); until then it is shown as any other, unread. The open itself notes at once.
    private func noteMembers() {
        guard mayNote(members) else { return }
        for member in members where seenIds.insert(member.id).inserted {
            if !member.isRead { unreadAtOpen.insert(member.id) }
            if member.id == viewModel.message?.id {
                // Its own unstructured Task, as in today's detail: a cancelled `.task` must not
                // skip the read flip. Carries the opener's identity check.
                Task { await viewModel.markReadOnOpenIfNeeded() }
            } else {
                viewModel.markReadAsShown(member)
            }
        }
    }

    /// The emails that joined while the chat could not be seen, now that it may be.
    private func noteJoined() {
        noteMembers()
        noteCopies()
    }

    /// Whether `emails` may be noted now. Asks `canBeSeen` only for one that has joined the open chat.
    private func mayNote(_ emails: [MessageHeader]) -> Bool {
        guard didInitialScroll, emails.contains(where: { !seenIds.contains($0.id) }) else { return true }
        return canBeSeen
    }

    /// The chat is on screen, its assistant's panel is closed, and the app is in front.
    private var isInFront: Bool { isOnScreen && !chatExpanded && scenePhase == .active }

    /// The user can see the chat: it is in front, with nothing over it.
    private var canBeSeen: Bool { isInFront && presentedOver.isInSight() }

    /// `knowsReplyAudience(hasLoadedThread:contextLoaded:accountsRead:)` for this chat now.
    private var knowsReplyAudience: Bool {
        Self.knowsReplyAudience(
            hasLoadedThread: viewModel.hasLoadedThread, contextLoaded: context.isLoaded,
            accountsRead: context.accountIdsWithFolders.isSuperset(of: members.map(\.accountId)))
    }

    /// The header's names: who the reply goes to. The tutorial's mail actions are off. The sheet
    /// opens at the tap, and lists the people once the chat knows them (`ChatReplyToLoader`).
    private func openReplyTo() {
        guard TutorialCoordinator.shared.admits(.other) else { return }
        showsReplyTo = true
    }

    /// The first scroll, once the thread and its extras are in: to the opened email when it came
    /// from search or a notification, else to the Unread line, else the bottom.
    private func scrollOnceLoaded() {
        guard !didInitialScroll, viewModel.hasLoadedThread, context.isLoaded || contextReads > 0 else { return }
        // The thread's emails arrive with `hasLoadedThread`, and SwiftUI runs that change and the
        // members change in either order: record their unread state first, or the Unread line can
        // be missing and the chat opens at the bottom.
        noteMembers()
        noteCopies()
        didInitialScroll = true
        screenGate.landed = true
        #if DEBUG
        NSLog("[cv9diag] scrollOnceLoaded landing")
        #endif
        let thread = thread
        if highlightsOpenedMessage, let opened = viewModel.message,
           let item = thread.items.first(where: { ChatThread.copyKey($0.header) == ChatThread.copyKey(opened) }) {
            land(on: item.id)
        } else if thread.items.contains(where: \.showsUnreadLine) {
            scrollTarget = ScrollTarget(id: Self.unreadLineId, anchor: .top)
        } else {
            scrollTarget = ScrollTarget(id: Self.bottomId, anchor: .bottom)
        }
    }

    /// The assistant named an email of this chat: the panel closes and the chat shows it.
    private func showNamed(_ messageId: String) {
        withAnimation(Self.pillSpring) { chatExpanded = false }
        guard let named = viewModel.chatRows.first(where: { $0.id == messageId }),
              let item = thread.items.first(where: { ChatThread.copyKey($0.header) == ChatThread.copyKey(named) }) else { return }
        land(on: item.id)
    }

    /// Scrolls to an email of the chat, which glows briefly.
    private func land(on itemId: String) {
        scrollTarget = ScrollTarget(id: itemId, anchor: .center)
        highlightedId = itemId
        Task {
            try? await Task.sleep(for: ChatViewLayout.highlightDuration)
            highlightedId = nil
        }
    }

    // MARK: - Summaries

    /// What the summary observation follows while the chat is on screen: the chat's emails, once
    /// the open has landed. A change restarts it, and its first value checks every row in scope again.
    private struct SummaryWatch: Equatable {
        let memberIds: [String]
        let landed: Bool
    }

    /// The chat's work while it is on screen (`screenWork`) and the landing the summary watch waits
    /// for. The work runs on tasks of its own while the chat is on screen, so nothing SwiftUI
    /// cancels ends it: on iPhone the collapsed split view sends a chat opened by the selection a
    /// disappear right after it appears and nothing after (ADR-IOS-054), and a disappear cancels
    /// the view's `.task`s for good. A `.task` there left the chat without its outbox replies (a
    /// sent card's held reply never became its bubble, ios#1790) and without its context. The
    /// landing is observable so the summary watch sees every change of it: SwiftUI drops a
    /// `.task(id:)` or `onChange` value that changes more than once in a frame, as the emails and
    /// the landing do when the thread read lands the chat; a watch keyed by them was left on its
    /// value before the landing for good, and the chat never asked for its summaries (ios#1782).
    @MainActor @Observable
    final class ScreenGate {
        var landed = false
        @ObservationIgnored private var running: [Task<Void, Never>] = []

        /// On screen, starts `work`, one task each, unless it runs; off screen, stops it.
        func show(_ shown: Bool, work: [@MainActor () async -> Void]) {
            if !shown {
                stop()
            } else if running.isEmpty {
                start(work)
            }
        }

        /// Replaces running work with `work` (the chat took another view model).
        func restart(_ work: [@MainActor () async -> Void]) {
            guard !running.isEmpty else { return }
            stop()
            start(work)
        }

        private func start(_ work: [@MainActor () async -> Void]) {
            running = work.map { follow in Task { await follow() } }
        }

        private func stop() {
            running.forEach { $0.cancel() }
            running = []
        }

        /// The view went (its state with it): its work ends, wherever it was.
        isolated deinit {
            running.forEach { $0.cancel() }
        }
    }

    /// Runs the chat's on-screen work while it is on screen (`ScreenGate.show`).
    private func showScreenWork(_ shown: Bool) {
        screenGate.show(shown, work: screenWork(of: viewModel))
    }

    /// The chat's on-screen work on `viewModel`'s emails: the summary watch, the outbox replies and
    /// the context read. It reads and writes the chat's state through its bindings, and the
    /// landing through a weak reference to the gate: it holds nothing that holds `screenGate`, so
    /// the gate goes with the view and ends it (`ScreenGate.deinit`).
    private func screenWork(of viewModel: MessageDetailViewModel) -> [@MainActor () async -> Void] {
        let context = $context
        let unreadAtOpen = $unreadAtOpen
        let shownIds = $shownIds
        let sends = $sends
        let contextReads = $contextReads
        let ask: @MainActor (Set<String>?) -> Void = { changed in
            let thread = Self.thread(
                members: Self.members(of: viewModel), context: context.wrappedValue,
                unreadAtOpen: unreadAtOpen.wrappedValue, preferredId: viewModel.message?.id)
            Self.askForSummaries(thread: thread, shownIds: shownIds.wrappedValue, only: changed)
        }
        let landed: @MainActor @Sendable () -> Bool = { [weak gate = screenGate] in gate?.landed ?? false }
        return [
            { await Self.followSummaries(of: viewModel, landed: landed, ask: ask) },
            { await Self.followSends(of: viewModel, sends: sends) },
            { await Self.followContext(of: viewModel, context: context, reads: contextReads) },
        ]
    }

    /// Runs `work` on each new value of `key`, followed by observation so no change is lost
    /// (SwiftUI drops a `.task(id:)` value that changes more than once in a frame). A new value
    /// cancels the work on the one before.
    private static func follow<Key: Equatable & Sendable>(
        _ key: @escaping @MainActor @Sendable () -> Key, work: @escaping @MainActor (Key) async -> Void
    ) async {
        var current: Key?
        var running: Task<Void, Never>?
        defer { running?.cancel() }
        for await next in Observations({ @MainActor in key() }) {
            guard next != current else { continue }
            current = next
            running?.cancel()
            running = Task { await work(next) }
        }
    }

    /// Follows the chat's emails (from `viewModel`) and the landing (`landed`, observable), and
    /// restarts the observation of the emails' summaries (`observeSummaries`) each time they change.
    private static func followSummaries(
        of viewModel: MessageDetailViewModel, landed: @escaping @MainActor @Sendable () -> Bool,
        ask: @escaping @MainActor (Set<String>?) -> Void
    ) async {
        await follow({ SummaryWatch(memberIds: members(of: viewModel).map(\.id), landed: landed()) }) { watch in
            guard watch.landed else { return }
            await observeSummaries(of: watch.memberIds, ask: ask)
        }
    }

    /// While the chat is shown, after the landing, its emails' bodies and summaries are observed in
    /// the database (`ChatSummaryState`). The first value, at the open and each time the chat is
    /// shown again, asks for every row in scope; each later value asks for the rows whose state
    /// changed, so a body that lands by any writer gets its summary asked for at the front. Nothing
    /// is kept for a row that still waits: every ask reads the rows again (`enqueueChatSummaries`).
    private static func observeSummaries(of ids: [String], ask: @MainActor (Set<String>?) -> Void) async {
        var previous: [ChatSummaryState]?
        do {
            for try await states in ChatSummaryState.changes(ids: ids) {
                guard !Task.isCancelled else { return }
                ask(previous.map { ChatSummaryState.changedIds(states, since: $0) })
                previous = states
            }
        } catch {
            BackgroundSyncLogger.logDebug("[Chat] summary observation ended: \(error)")
        }
    }

    /// Asks for the summaries of the rows in scope, newest first: the newest
    /// `ChatViewConfig.summaryWindow` emails and every email shown during this presentation
    /// (`shownIds`). `only`: just these of them. The queue reads each row again and asks only for
    /// what is missing, the newest email's AI Suggestion with its text message included
    /// (`newestId`), unless the newest email is the user's own (`ChatThread.newestForReply`).
    /// The chat view setting is read once per request, here and in `askAsShown`.
    private static func askForSummaries(thread: ChatThread, shownIds: Set<String>, only changed: Set<String>? = nil) {
        guard ChatViewConfig.isActive else { return }
        let items = thread.items
        let newest = Set(items.suffix(ChatViewConfig.summaryWindow).map(\.id))
        let scope = items.reversed()
            .filter { (newest.contains($0.id) || shownIds.contains($0.id)) && changed?.contains($0.id) != false }
            .map(\.header)
        guard !scope.isEmpty else { return }
        let newestId = thread.newestForReply?.id
        Task { await ActiveAIQueue.shared.enqueueChatSummaries(scope, newestId: newestId) }
    }

    /// An email older than the newest `ChatViewConfig.summaryWindow` asks for its own summary when
    /// it comes on screen, so scrolling up summarizes as it goes. That includes an email on screen
    /// as the chat lands: SwiftUI reports a view's visibility only when it changes.
    private func askAsShown(_ item: ChatThread.Item, in thread: ChatThread) {
        let items = thread.items
        guard let index = items.firstIndex(where: { $0.id == item.id }),
              index < items.count - ChatViewConfig.summaryWindow,
              ChatViewConfig.isActive else { return }
        let header = item.header
        Task { await ActiveAIQueue.shared.enqueueChatSummaries([header]) }
    }

    // MARK: - Tutorial (parts 2 and 3)

    /// Whether this chat holds Priya's practice email (part 2) or Jordan's source email (part 3).
    private func holdsTutorialEmail(_ thread: ChatThread) -> (practice: Bool, source: Bool) {
        let ids = Set(thread.items.filter { $0.header.accountId == DemoSeed.demoAccountId }.map(\.header.messageId))
        return (ids.contains(DemoSeed.TutorialFixture.priyaOffsite), ids.contains(DemoSeed.TutorialFixture.jordanFlights))
    }

    /// The step's coach card under the header, in the chat the step is about.
    @ViewBuilder
    private func tutorialCard(_ thread: ChatThread) -> some View {
        let tutorial = TutorialCoordinator.shared
        let holds = holdsTutorialEmail(thread)
        if tutorial.isRunning,
           TutorialCoordinator.chatShowsCard(
            step: tutorial.step, holdsPracticeEmail: holds.practice, holdsSourceEmail: holds.source) {
            TutorialCoachView(host: .chat, onAction: { action in
                // Next goes on in the inbox: part 3 starts there, and so does what else to ask.
                if action == .nextLesson || action == .showMoreToAsk { dismiss() }
            })
            .padding(.vertical, 8)
        }
    }

    // MARK: - Swipes

    /// Left swipe: Trash (the inbox row's word for a move to Trash), then Archive at the edge, so a
    /// full swipe archives; the whole chat. Archive takes the chat's Inbox copies, so a chat with
    /// none (opened from a label, Archive or search) offers Trash only.
    private func chatSwipeButtons(offersArchive: Bool) -> [ChatSwipeButton] {
        var buttons = [ChatSwipeButton(title: "Trash", systemImage: "trash", tint: .red) { deleteChat() }]
        if offersArchive {
            buttons.append(ChatSwipeButton(title: "Archive", systemImage: "archivebox", tint: Theme.archive) { archiveChat() })
        }
        return buttons
    }

    /// Right swipe: Unread from here (or Read up to here) for this email, at the edge so a full swipe
    /// runs it; Move for the whole chat.
    private func bubbleSwipeButtons(_ item: ChatThread.Item, thread: ChatThread) -> [ChatSwipeButton] {
        let action = ChatSwipe.ReadAction(for: item.header)
        return [
            ChatSwipeButton(title: action.title, systemImage: action.systemImage, tint: Theme.accent) {
                setRead(action, at: item, thread: thread)
            },
            ChatSwipeButton(title: "Move", systemImage: "folder", tint: Palette.untagged) {
                guard TutorialCoordinator.shared.admits(.other) else { return }
                showsMove = true
            },
        ]
    }

    private func setRead(_ action: ChatSwipe.ReadAction, at item: ChatThread.Item, thread: ChatThread) {
        guard TutorialCoordinator.shared.admits(.other) else { return }
        let targets = ChatSwipe.readTargets(action, at: item.id, in: thread.items)
        viewModel.setRead(targets, isRead: action.isRead)
        // The Unread line moves to where unread now starts.
        unreadAtOpen = ChatSwipe.unreadIds(after: action, targets: targets, items: thread.items)
    }

    private func archiveChat() {
        guard TutorialCoordinator.shared.admits(.other) else { return }
        let moved = viewModel.archiveChat(viewModel.chatRows)
        if !moved.isEmpty { dismissChat(moved: moved, destinationFolderId: nil) }
    }

    private func deleteChat() {
        guard TutorialCoordinator.shared.admits(.other) else { return }
        let moved = viewModel.deleteChat(viewModel.chatRows)
        if !moved.isEmpty { dismissChat(moved: moved, destinationFolderId: nil) }
    }

    private func moveChat(toFolderPath path: String) {
        guard let opened = viewModel.message else { return }
        let moved = viewModel.moveChat(viewModel.chatRows, toFolderPath: path)
        if !moved.isEmpty {
            // A chosen folder can be one the list behind renders (Archive to Inbox).
            dismissChat(moved: moved, destinationFolderId: MessageIdentity.folderId(accountId: opened.accountId, folderPath: path))
        }
    }

    /// As `MessageDetailView.dismissMessage`: the list behind hides the opened row if it moved, then
    /// the chat closes. A chat opened on a label whose Inbox copies were archived leaves its row in
    /// that label's list, which has no way to show a hidden row again.
    private func dismissChat(moved: Set<String>, destinationFolderId: String?) {
        if moved.contains(viewModel.messageId) {
            MessageDetailView.hideRowBehind(viewModel.messageId, destinationFolderId: destinationFolderId)
        }
        dismiss()
    }

    // MARK: - Reply field

    /// The reply field's container, as tests find it.
    static let replyPillId = "chatReplyPill"

    /// The toolbar's Forward, as tests find it.
    static let forwardId = "chatForward"

    /// The AI Suggestion's row, from `suggestionPhase`. The working bubble filling in grows the row
    /// into the ghost over `ChatSuggestionConfig.fillDuration`, and while the landing holds its
    /// target the re-pin scroll runs in the same transaction, so the growing row stays above the
    /// field. Under Reduce Motion the ghost replaces it at once and fades in (`ghostFadesIn`).
    /// Every other change, opening on a ready suggestion included, shows or removes at once.
    private func showSuggestion(_ new: ChatSuggestionPhase?, from old: ChatSuggestionPhase?, proxy: ScrollViewProxy) {
        guard ChatSuggestionPhase.fills(from: old, to: new) else {
            suggestionGrowPending = new == .writing
            ghostFadesIn = false
            return
        }
        #if DEBUG
        NSLog("[cvwb] working bubble fills, re-pin=%d reduceMotion=%d", scrollTarget != nil ? 1 : 0, reduceMotion ? 1 : 0)
        #endif
        ghostFadesIn = reduceMotion
        // An arriving email in a landed chat is not a fill: the ghost's swap back to the working
        // bubble cross-fades inside the arrival's rise (at once under Reduce Motion), and this function only sets its flags
        // (`suggestionGrowPending`, `ghostFadesIn`) in the guard above. The two re-pins fire on different triggers (the newest email's id
        // for the arrival, Writing to ready here), so they stay separate.
        withAnimation(reduceMotion ? nil : .easeInOut(duration: ChatSuggestionConfig.fillDuration)) {
            suggestionGrowPending = false
            if let target = scrollTarget { proxy.scrollTo(target.id, anchor: target.anchor) }
        }
    }

    /// The ready AI Suggestion on the newest email, as one value (`ChatReplyField.shown`). None on the user's turn (their email is
    /// the newest, or a reply of theirs is still in the outbox below it), and none while the reply
    /// goes only to people chosen in Reply to: the suggestion was written for everyone, and the
    /// field has the agent write one for the people chosen. None until the thread and its accounts
    /// have loaded (the newest email and the Reply All audience, without the user's own address,
    /// are known only then), and none while the agent works on a request from the field (it may
    /// open its own compose card), or while a compose card is open: one that became ready meanwhile
    /// shows when the card closes without sending.
    private func shownSuggestion(on newest: MessageHeader, thread: ChatThread) -> ReplyResult? {
        guard knowsReplyAudience else { return nil }
        let usersTurn = (thread.items.last?.isOwn ?? false) || !unsentReplies.isEmpty
        let cardOpen = readyReply != nil || agentCompose != nil || forwardMessage != nil
        return ChatReplyField.shown(
            newest: newest, usersTurn: usersTurn, onlyTo: replyTarget.only, sendingAccountId: sender?.id,
            writing: chatWorking, cardOpen: cardOpen)
    }

    /// The line under the ghost for the other reply that came with the AI Suggestion it shows
    /// (`ChatReplyField.alternative`, `ChatAlternativeLink`): signed in, outside the tutorial (its
    /// field is read-only), and only when the suggestion has one. A tap carries the reply to the
    /// field (`alternativeTap`), which puts it there; nothing is sent.
    private func alternativeLink(shown: ReplyResult?, on newest: MessageHeader) -> ChatAlternativeLink? {
        guard hasTabMailSession, !TutorialCoordinator.shared.isRunning, !fieldDictating,
              let reply = ChatReplyField.alternative(shown: shown) else { return nil }
        return ChatAlternativeLink(reply: reply, wordsKey: ChatFieldWords.key(for: newest)) {
            alternativeTap = ChatAlternativeTap(reply: reply)
        }
    }

    /// The AI Suggestion's row on the newest email: the ghost of the suggestion the chat shows
    /// (`shown`, from `shownSuggestion`), else the working bubble while the AI writes it
    /// (`ChatReplyField.suggestionPhase`, the inbox row's rule). No working bubble on the user's
    /// turn, while the reply goes only to people chosen in Reply to or From sends from another
    /// account, before the thread and its
    /// accounts have loaded, or while the agent works on a request from the field.
    private func suggestionPhase(on newest: MessageHeader, shown: ReplyResult?, thread: ChatThread) -> ChatSuggestionPhase? {
        if let text = shown?.textMessage { return .ready(text) }
        guard knowsReplyAudience, !chatWorking else { return nil }
        let usersTurn = (thread.items.last?.isOwn ?? false) || !unsentReplies.isEmpty
        let subscribed = AISubscriptionGate.shared.isActive
        let aiSourceEnabled = AIWorkingRule.anyAISourceEnabled(
            demoHidesAI: DemoModeStore.shared.hidesAIContent, optedOutAllAI: optOutAllAI,
            deviceSyncAuto: DeviceSyncService.shared.isAutoEnabled, subscribed: subscribed)
        return ChatReplyField.suggestionPhase(newest: newest, usersTurn: usersTurn, onlyTo: replyTarget.only,
                                              sendingAccountId: sender?.id,
                                              aiSourceEnabled: aiSourceEnabled, subscribed: subscribed,
                                              givenUp: viewModel.givenUp)
    }

    /// The tutorial's move in this chat, if it holds the practice email.
    private func tutorialMove(_ thread: ChatThread) -> TutorialCoordinator.FieldMove? {
        TutorialCoordinator.shared.fieldMove(inPracticeChat: holdsTutorialEmail(thread).practice)
    }

    /// Part 2's panel card, in the chat that holds the practice email while the tutorial runs. Next
    /// closes the panel and goes on in the inbox, where part 3 starts.
    private func tutorialPanelCard(_ thread: ChatThread) -> ((TutorialCoachContent.Action) -> Void)? {
        guard TutorialCoordinator.shared.isRunning, holdsTutorialEmail(thread).practice else { return nil }
        return { action in
            guard action == .nextLesson else { return }
            withAnimation(Self.pillSpring) { chatExpanded = false }
            dismiss()
        }
    }

    /// Debug-gated: each build of the ready card's content, with the draft it names.
    static func logReadyCard(_ ready: ChatReadyReply) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] ready card built draftId=\(ready.draftId) suggestionLen=\(ready.suggestion?.body.count ?? -1) picked=\(ready.pick != nil)")
        }
    }

    /// A tap on the AI Suggestion: the Reply All compose card with it written out (the suggestion
    /// shows only while the reply goes to everyone). In the tutorial only the step that asks for it
    /// opens the card.
    private func openSuggestion(_ shown: ReplyResult, on newest: MessageHeader, tutorialMove: TutorialCoordinator.FieldMove?) {
        if TutorialCoordinator.shared.isRunning, tutorialMove != .tapSuggestion {
            _ = TutorialCoordinator.shared.admits(.other)
            return
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] openSuggestion message=\(newest.id) alreadyOpen=\(readyReply != nil)")
        }
        readyReply = ChatReadyReply(message: newest, suggestion: shown, accounts: context.accounts)
        #if DEBUG
        Self.openedSuggestionForTesting = readyReply.map(OpenedSuggestion.init)
        #endif
        // The ghost stays where it is while its card is up.
        heldGhost = shown.textMessage.map {
            ChatHeldGhost(text: $0, showsBubble: composeScreen(answering: newest) == .chat)
        }
    }

    /// What the Reply tag's request reads (`ChatReplyStart.Input`): ready means the ghost shows, as
    /// the chat draws it, with the suggestion its tap opens.
    private func replyStartInput(_ thread: ChatThread, shown: ReplyResult?, suggestion: ChatSuggestionPhase?) -> ChatReplyStart.Input {
        ChatReplyStart.Input(
            landed: didInitialScroll && isOnScreen, newestId: thread.newest?.id,
            suggestionReady: shown != nil && !suggestionGrowPending && suggestion?.isReady == true,
            presenting: isAnyPresentation || listPresentationBesideDetail?.isUp == true
                || ChatNewEmailCover.composeOrPreviewIsUp)
    }

    /// Opens the AI Suggestion's card for the Reply tag's request when it is taken, as the ghost's
    /// tap does; tells the open once the request has ended.
    private func takeReplyStart(_ input: ChatReplyStart.Input, shown: ReplyResult?, thread: ChatThread) {
        guard replyStart.isPending else { return }
        let taken = replyStart.take(input)
        if !replyStart.isPending { replyStartEnded?() }
        guard taken, let shown, let newest = thread.newest else { return }
        openSuggestion(shown, on: newest, tutorialMove: tutorialMove(thread))
    }

    /// The Reply tag's request read against what the chat shows now.
    private func takeReplyStartNow() {
        let thread = thread
        let shown = thread.newest.flatMap { shownSuggestion(on: $0, thread: thread) }
        let suggestion = thread.newest.flatMap { suggestionPhase(on: $0, shown: shown, thread: thread) }
        takeReplyStart(replyStartInput(thread, shown: shown, suggestion: suggestion), shown: shown, thread: thread)
    }

    /// The email card's Reply tag: the card closes first, and the request starts once it has
    /// (`cardClosed`).
    private func cardReplyTagTapped() {
        cardReplyAsked = true
        cardMessage = nil
    }

    /// The email card has closed: a Reply tag tapped on it starts its request now, as the inbox's
    /// Reply tag does (`ChatReplyStart`), with the same one-shot rules.
    private func cardClosed() {
        guard cardReplyAsked else { return }
        cardReplyAsked = false
        endReplyStart()
        replyStart = ChatReplyStart(requested: true)
        takeReplyStartNow()
    }

    /// The Reply tag's request ends unfired, if one is pending (the open ended it, or the user
    /// answered in the field), and the open that asked is told.
    private func endReplyStart() {
        guard replyStart.isPending else { return }
        replyStart.drop()
        replyStartEnded?()
    }

    #if DEBUG
    /// The AI Suggestion card `openSuggestion` last opened, for tests that compare two ways in:
    /// the email it answers, the suggestion in its box, its envelope and the parent its own draft
    /// names. Two cards are equal when all of those are; each card's draft is its own, so `draftId`
    /// (a fresh key per card, `Draft.separateReplyKey`) is kept apart from the comparison.
    struct OpenedSuggestion: Equatable {
        let messageId: String
        let suggestion: ReplyResult?
        let compose: ChatReplyCompose
        let draftParent: String?
        let draftId: String

        init(_ ready: ChatReadyReply) {
            messageId = ready.message.id
            suggestion = ready.suggestion
            compose = ready.compose
            draftParent = Draft.replyKeyTail(draftKey: ready.draftId, isForward: false).map(String.init)
            draftId = ready.draftId
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.messageId == rhs.messageId && lhs.suggestion == rhs.suggestion
                && lhs.compose == rhs.compose && lhs.draftParent == rhs.draftParent
        }
    }

    /// Test seam: set by `openSuggestion` only; production never reads it.
    static var openedSuggestionForTesting: OpenedSuggestion?
    #endif

    private func pill(on newest: MessageHeader) -> some View {
        let isOwn = thread.items.last?.isOwn ?? false
        let isNoReply = !isOwn && EmailFilter.isNoReply(newest.fromAddress)
        // The paperclip's card goes to the reply's people, so the paperclip shows only once the chat
        // can tell the user's own addresses from theirs.
        let knowsAudience = knowsReplyAudience
        let move = tutorialMove(thread)
        // In the tutorial the field opens the panel only at the step that asks for it.
        let opensPanel = !chatExpanded && (!TutorialCoordinator.shared.isRunning || move == .dragUp)
        return VStack(spacing: 8) {
            if let only = replyTarget.only, !chatExpanded {
                replyingOnlyTo(only)
            }
            if isNoReply && !chatExpanded {
                // The field stays usable: its Send writes a reply all the same, which nobody reads.
                Text("This is a no-reply email. Replies won't be read.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
            }
            DynamicIslandChat(
                message: newest,
                isExpanded: $chatExpanded,
                isInputFocused: $chatInputFocused,
                isWorking: $chatWorking,
                onAgentReply: { _ in agentAnswered() },
                replyField: ChatReplyField(
                    alternativeTap: alternativeTap,
                    dictationChanged: { fieldDictating = $0 },
                    onlyTo: replyTarget.only,
                    tutorialMove: move,
                    tutorialPanelCard: tutorialPanelCard(thread),
                    drag: fieldDrag,
                    // The drag's VoiceOver equivalent (decision 12: every chat swipe has a named
                    // action), on the text field VoiceOver focuses; not over the panel.
                    showChat: opensPanel ? {
                        withAnimation(Self.pillSpring) {
                            panelOpenedByUser = !TutorialCoordinator.shared.isRunning
                            chatExpanded = true
                        }
                    } : nil,
                    listensOnOpen: panelOpenedByUser,
                    // A closure, as `showChat`'s: the method itself is MainActor-isolated.
                    attach: knowsAudience ? { attachFromField($0) } : nil),
                onFieldSend: { fieldSent($0) },
                onFieldWritten: { await fieldMessageWritten() },
                onAgentCompose: openAgentCompose,
                composeFromAccountId: Self.sender(picked: sender, answering: thread.newest,
                                                  accounts: context.isLoaded ? context.accounts : navigationStore.accounts)?.id
                    ?? viewModel.message?.accountId,
                composePick: sender.map { ComposeOrigin.Pick(accountId: $0.id, threadMessageIds: messageIds) },
                composeHostCovered: isAnyPresentation, composeHostShown: isOnScreen)
            // Debug UI tests only: the glass's top, swell included (`ChatFieldDragMarker`).
            .modifier(ChatFieldDragMarker.Glass(model: fieldDrag))
            // The swell is not the field's room: its glass grows upward, and the same swell is taken
            // back out of the layout here, springing back in the same transaction, so the field's
            // measured height, the bar, its inset and the chat never move under a drag.
            .modifier(ChatFieldDrag.Swell(model: fieldDrag, sign: -1))
            // Drag the field up: it swells under the finger and opens the TabMail chat panel. A
            // UIKit pan, so once it starts the field's text view loses the touch and a drag never
            // focuses the field (`ChatFieldPan`). In the tutorial only at its drag-up step.
            .gesture(ChatFieldPan(isEnabled: opensPanel,
                                  cut: fieldPanCut, moved: fieldDragMoved, ended: fieldDragEnded))
            .modifier(ChatFieldDrag.Watch(model: fieldDrag) { fieldDragChanged($0) })
            // Debug UI tests only: what the drag did to the chat (`ChatFieldDragMarker`).
            .modifier(ChatFieldDragMarker.Field(model: fieldDrag))
            // A tap on the field (it takes focus) or the panel opening ends the tip. The panel
            // opening under a held drag (an agent answer, a notification) also cuts that drag off.
            .onChange(of: chatInputFocused) { _, focused in if focused { ChatFieldDragTip.close() } }
            .onChange(of: chatExpanded) { _, expanded in if expanded { ChatFieldDragTip.close(); fieldPanCut() } }
            // One container, so its frame is the field's own (ChatThreadLayoutTests).
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(Self.replyPillId)
        }
        // Once, above the field and its notices: what the drag up shows. An inline tip in an overlay
        // on the whole stack, outside the field's frame and its accessibility container: it pushes
        // no layout and takes no touch from the field, "Replying only to" or the no-reply notice, so
        // the first tap focuses the field and the first drag opens the panel. Not over the tutorial
        // or the panel.
        // It shows only while the whole card fits between the header and the stack
        // (`ChatFieldDragTipPlace`): at the largest text size, in landscape, or over a tall draft it
        // would run off the screen.
        .overlay(alignment: .top) {
            if !chatExpanded && !TutorialCoordinator.shared.isRunning {
                ChatFieldDragTipPlace(roomTop: headerBottom, roomBottom: pillTop)
            }
        }
        .padding(.horizontal, chatExpanded ? 0 : ChatViewLayout.fieldSideInset)
        .padding(.bottom, ChatViewLayout.fieldBottomGap)
        .animation(Self.pillSpring, value: chatExpanded)
    }

    /// Whether the collapsed field's measured height moved from `old` to `new`: by at least
    /// `ChatViewLayout.fieldHeightTolerance`. A drag's swell is added inside the field's glass and
    /// taken back out here, which floating point does not always cancel exactly; that remainder
    /// once set the bar's height under a held drag, ran the chat's body and built the reply field
    /// again, and UIKit then scrolled the field's text to its caret (UI run 2026-11-22). The swell
    /// never moves the field's height (`pill(on:)`), so a remainder that small is the same height.
    static func pillHeightMoved(from old: CGFloat, to new: CGFloat) -> Bool {
        abs(new - old) >= ChatViewLayout.fieldHeightTolerance
    }

    /// The drag up on the collapsed field moved (`ChatFieldPan`): the field swells under the finger.
    private func fieldDragMoved(_ drag: ChatHorizontalPan.Sample) {
        fieldDrag.progress = ChatFieldDrag.progress(translation: drag.travel)
    }

    /// The drag up on the collapsed field let go, or was cancelled (`ChatFieldPan`): the swell
    /// springs back with the pill's spring however it ended, and a finished drag whose swell, or a
    /// flick's predicted swell, reaches the open distance opens the panel in the same transaction.
    private func fieldDragEnded(_ drag: ChatHorizontalPan.Sample, finished: Bool) {
        // Debug UI tests only: a let-go or a cut-off (`ChatFieldDragMarker`).
        ChatFieldDragMarker.dragEnded(finished: finished)
        let letGo = ChatFieldDrag.opening(drag, finished: finished, tutorialRunning: TutorialCoordinator.shared.isRunning)
        withAnimation(Self.pillSpring) {
            fieldDrag.progress = ChatFieldDrag.Progress()
            if letGo.opens {
                panelOpenedByUser = letGo.listens
                chatExpanded = true
            }
        }
    }

    /// A drag on the field began or ended (finished or cancelled). It holds the interaction freeze
    /// under its own id from its start and ends the tip once; after its let-go the freeze holds
    /// while the swell settles (`fieldDragSettle`) and then the freeze rule's cooldown
    /// (`freezeCooldown`). A newer drag's `begin` cancels an older settle; the chat going away
    /// releases it (`onDisappear`).
    private func fieldDragChanged(_ dragging: Bool) {
        if dragging {
            ChatSwipeHold.shared.begin(Self.fieldDragHoldId)
            ChatFieldDragTip.close()
            return
        }
        ChatSwipeHold.shared.release(Self.fieldDragHoldId, after: Self.fieldDragSettle + ChatViewLayout.freezeCooldown)
    }

    /// The gray line above the field when the reply is not a Reply All; tap for everyone.
    private func replyingOnlyTo(_ people: [ChatThread.Person]) -> some View {
        let chips = ChatReplyTarget.chips(people)
        return Button { showsOnlyList = true } label: {
            HStack(spacing: 6) {
                Text("Replying only to")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
                ForEach(Array(chips.names.enumerated()), id: \.offset) { _, name in
                    chip(name)
                }
                if chips.more > 0 { chip("+\(chips.more)") }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Replying only to \(people.map(\.name).joined(separator: ", "))")
        .popover(isPresented: $showsOnlyList) {
            ChatPeopleList(title: "Replying only to", names: people.map(\.name))
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Palette.boxBg))
            .overlay(Capsule().stroke(Palette.separator, lineWidth: 0.5))
    }

    /// A compose card this chat's agent asked for, taken by this chat's pill (ADR-IOS-053 Phase 2),
    /// never one another screen asked for. The reply the closed field's Send wrote
    /// (`ComposeRequest.isFieldsOwnReply`) asks the agent nothing, so no answer follows it. Who the card
    /// goes to travels with the request (`fieldReply`); this chat's own state decides nothing.
    private func openAgentCompose(_ req: AgentToolRouter.ComposeRequest) {
        // A new email opens from the account bound when its turn started, looked up in the app's
        // accounts as the card is taken; when it is not there the request ends and nothing opens.
        guard let req = AgentToolRouter.shared.opening(req, accounts: navigationStore.accounts) else { return }
        // The field's own reply: the user's own message is held in its place while its card is
        // up, as a tapped ghost is, and turns into the reply once sent.
        if req.isFieldsOwnReply, let message = fieldMessage {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[Chat] field card opens written=\(message.written)")
            }
            heldGhost = ChatHeldGhost(
                text: message.text, isMessage: true, showsBubble: composeScreen(answering: req.replyTo) == .chat)
            fieldMessage = nil
        }
        agentCompose = req
    }

    /// The chat's disappear. One the navigation does not confirm is not the user leaving
    /// (ADR-IOS-054): the chat stays on screen. Leaving, the slot already reads that it no longer
    /// shows: the bindings are live, so this reads the navigation as it is now, as the chat goes.
    private func disappeared() {
        appeared = false
        showScreenWork(isOnScreen)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ChatView] disappear slot=\(navigationSlot.map { "\($0.kind)" } ?? "none") onScreen=\(isOnScreen)")
        }
        if !isOnScreen { leftScreen() }
    }

    /// The chat left the screen (`isOnScreen` turned false, or it went while off screen). Off
    /// screen, a Reply tag's request cannot land, so it never fires here. The inbox tag's request
    /// is the open's, which ends it when the user leaves (`startsReply` turns false). The email
    /// card's tag asks from a chat already on screen, so leaving ends its request. Safe to run
    /// twice: a chat leaving with no slot gets its disappear and its change of `isOnScreen`.
    private func leftScreen() {
        viewModel.isViewVisible = false
        if !startsReply { endReplyStart() }
        chatExpanded = false
        ChatSwipeHold.shared.releaseNow(Self.fieldDragHoldId)
        ICSCalendarImporter.dismiss()
    }

    /// The closed field's Send: the words go up at once, verbatim, as the user's own bubble in the
    /// AI Suggestion's place (`ChatFieldMessage`), pulsing while the email that says them is written.
    private func fieldSent(_ text: String) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] field send: message up len=\(text.count)")
        }
        // The user answered in their own words: the Reply tag's request ends unfired.
        endReplyStart()
        fieldMessage = ChatFieldMessage(text: text)
    }

    /// The email the closed field's Send wrote is ready: the user's bubble stays, still pulsing,
    /// `ChatSuggestionConfig.writtenHold` to be read; the field's compose awaits this before its
    /// card opens (`ToolInvocation.fieldWritten`). Stop ends the hold early, and no card opens.
    private func fieldMessageWritten() async {
        // A stopped send that finishes late: the message up now, if any, is a newer send's.
        guard !Task.isCancelled, fieldMessage != nil else { return }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] field email written; the message holds before its card")
        }
        fieldMessage?.written = true
        try? await Task.sleep(for: .seconds(ChatSuggestionConfig.writtenHold))
    }

    /// The agent answered with the panel collapsed: the sheet rises with the answer, whatever
    /// card opened before it. Only the panel talks to the agent: the field's own compose asks it
    /// nothing, so no answer ever follows a field card (ios#1253).
    private func agentAnswered() {
        withAnimation(Self.pillSpring) { chatExpanded = true }
    }

    /// A choice in the reply field's paperclip (ADR-IOS-114 decision 10): the picker it names. The
    /// tutorial's mail actions are off.
    private func attachFromField(_ source: ChatNewEmailField.AttachSource) {
        guard TutorialCoordinator.shared.admits(.other) else { return }
        paperclipPickerOpen = true
        switch source {
        case .photos: showsPhotoPicker = true
        case .camera: showsCamera = true
        case .files: showsFilePicker = true
        }
    }

    /// Something picked with the paperclip: the reply's compose card with it, read as the pick
    /// lands, as a send from the field is: on the newest email, to whom the field's reply goes, with
    /// the suggestion the chat shows (`ChatReadyReply(attaching:)`). It opens once the picker has
    /// closed (`openPendingAttachCard`), at once if it already has. No card while the chat does not
    /// know who the reply goes to (`knowsReplyAudience`), checked again here: an email that came in
    /// while the picker was open can have changed that (#1241).
    private func attachPicked(_ pick: ComposeAttachmentPick) {
        guard knowsReplyAudience, let newest = thread.newest else { return }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] paperclip pick message=\(newest.id) onlyTo=\(replyTarget.only?.count ?? -1)")
        }
        pendingAttachCard = ChatReadyReply(
            attaching: pick, to: newest, onlyTo: replyTarget.only,
            shown: shownSuggestion(on: newest, thread: thread), accounts: context.accounts)
        if !paperclipPickerOpen { openPendingAttachCard() }
    }

    /// The paperclip's picker has closed: the card its pick made, if any, opens now.
    private func openPendingAttachCard() {
        paperclipPickerOpen = false
        guard let card = pendingAttachCard else { return }
        pendingAttachCard = nil
        readyReply = card
    }

    /// The ghost's or the paperclip's card closed. Its words were never the field's, so the field
    /// stays as it is; a reply sent clears "Replying only to", so the next one is a Reply All again.
    private func readyCardEnded(_ outcome: ComposeOutcome) {
        guard case .sent = outcome else { return }
        heldGhost?.sent = true
        replyTarget = .replyAll
    }

    /// A compose card has finished closing (the ghost's, the paperclip's or an agent's): a held
    /// ghost goes now, or once the reply its card sent shows (`ChatHeldGhost.ends`).
    private func readyCardClosed() {
        heldGhost?.cardClosed = true
        endHeldGhostIfDone()
    }

    /// The chat shows a reply of the user's below the newest email: an outbox bubble, or the sent
    /// email itself.
    private var sentReplyShows: Bool {
        !unsentReplies.isEmpty || (thread.items.last?.isOwn ?? false)
    }

    /// Ends the held ghost once its hold is over. After a send its bubble shows: the ghost turns
    /// into it (at once under Reduce Motion). Otherwise the live ghost is back in its place, the
    /// same words, so the swap is at once.
    private func endHeldGhostIfDone() {
        guard let held = heldGhost, held.ends(replyShows: sentReplyShows) else { return }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Chat] held ghost ends sent=\(held.sent) showsBubble=\(held.showsBubble) morphs=\(held.morphs)")
        }
        withAnimation(ChatOutgoing.endAnimation(held, reduceMotion: reduceMotion)) {
            heldGhost = nil
        }
    }

    /// A compose card from the chat closed. Sent: a reply shows as its queued email's bubble, read
    /// from the outbox. The field's words are emptied by the request that opened the card, on its
    /// own chat key (`AgentToolRouter.enqueueComposeAndAwaitOutcome`).
    private func composeEnded(_ outcome: ComposeOutcome, replyTo: MessageHeader?) {
        guard case .sent = outcome else { return }
        // The field's email held while its card was up turns into the reply's bubble.
        heldGhost?.sent = true
        // A reply sent clears "Replying only to"; the next one is a Reply All again.
        if replyTo != nil { replyTarget = .replyAll }
    }

    /// A card opens from the account `openAgentCompose` checked as it took the card
    /// (`ComposeRequest.openingAccount`): the one bound when its turn started, its body was signed as
    /// (a new email's, or a reply's or forward's From pick for an email of this thread), else a reply's
    /// or forward's email's. Never the pick as it is now, nor whichever email this chat shows.
    private func composeView(for req: AgentToolRouter.ComposeRequest) -> some View {
        req.composeView(account: req.openingAccount,
                        openedOn: composeScreen(answering: req.replyTo)) { outcome in
            req.onOutcome(outcome)
            composeEnded(outcome, replyTo: req.mode == .reply ? req.replyTo : nil)
        }
    }

    /// The account Reply to's From shows and the chat's cards send from: the one picked, else the
    /// account of the email the chat's reply answers (the thread's newest), which a reply or forward
    /// card opens from with no pick (ios#1890). The thread can span accounts, so this is not the
    /// account of the email the chat was opened on. The pill reads it with the accounts the header
    /// reads (`shownHeaderPeople`), so a sidebar refresh does not redraw the chat.
    static func sender(picked: Account?, answering newest: MessageHeader?, accounts: [Account]) -> Account? {
        picked ?? accounts.first { $0.id == newest?.accountId }
    }

    /// What Reply to's Done keeps: a pick other than the account From showed. The account shown,
    /// left as it was, keeps what was there, so with no pick From goes on following the newest email.
    static func kept(picked: Account?, shown: Account?, current: Account?) -> Account? {
        picked?.id != shown?.id ? picked : current
    }

    /// The screen this chat records for a compose it opens (`ComposeView.openedOn`).
    private func composeScreen(answering target: MessageHeader?) -> ComposeScreen? {
        Self.composeScreen(answering: target, chatMessageIds: messageIds)
    }

    /// The screen a chat records for a compose it opens, as the compose opens: the chat
    /// (`ComposeScreen.chat`) only when it shows that compose's send as its bubble, a reply to or a
    /// forward of one of its own emails. It is decided on the parent the send's outbox row will
    /// carry (a reply's In-Reply-To or a forward's last References id, both
    /// `ThreadUtils.outgoingInReplyTo` of the target), by the rule the chat finds its bubbles with
    /// (`ChatUnsentReply.answers`), so an email whose Message-ID the send cannot carry as the chat
    /// matches it (blank, or written with spaces inside its brackets) keeps the toast.
    /// Any other records none, and its send keeps the toast: a new email, and an agent's card for an
    /// email of another thread (its tools can name any email), whose send shows only in that
    /// thread's chat. `chatMessageIds`: the normalized Message-IDs of the chat's emails.
    nonisolated static func composeScreen(answering target: MessageHeader?, chatMessageIds: Set<String>) -> ComposeScreen? {
        let parent = ThreadUtils.outgoingInReplyTo(parentRfc822MessageId: target?.rfc822MessageId)
        return ChatUnsentReply.answers(parent, in: chatMessageIds) ? .chat : nil
    }
}

/// When a chat row counts as shown: its visible part is at least `ChatViewLayout.shownShareOfRow`
/// of the row, or at least `ChatViewLayout.shownShareOfViewport` of the chat's visible height. One
/// rule for every row height: a short row needs half of itself, and a row taller than twice the
/// screen, which can never show half of itself, counts once it fills half the screen.
enum ChatRowVisibility {
    static func isShown(visibleHeight: CGFloat, rowHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        guard visibleHeight > 0 else { return false }
        return visibleHeight >= rowHeight * ChatViewLayout.shownShareOfRow
            || visibleHeight >= viewportHeight * ChatViewLayout.shownShareOfViewport
    }

    /// The row's visible part, read against the enclosing scroll view's bounds.
    static func isShown(_ proxy: GeometryProxy) -> Bool {
        guard let viewport = proxy.bounds(of: .scrollView) else { return false }
        let visible = viewport.intersection(CGRect(origin: .zero, size: proxy.size))
        return isShown(visibleHeight: visible.isNull ? 0 : visible.height,
                       rowHeight: proxy.size.height, viewportHeight: viewport.height)
    }
}

/// Behind the chat, draws nothing: says when the user may see the chat again, for the emails that joined meanwhile.
private struct ChatSight: View {
    let isInFront: Bool
    let presentedOver: PresentedOverScreen
    let mayBeSeen: () -> Void

    var body: some View {
        PresentedOverScreenAnchor(presentedOver: presentedOver)
            .onChange(of: isInFront) { _, now in if now { mayBeSeen() } }
            .onChange(of: presentedOver.goneCount) { _, _ in mayBeSeen() }
    }
}
