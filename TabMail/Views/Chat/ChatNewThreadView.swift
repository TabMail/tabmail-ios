/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import PhotosUI
import SwiftUI

/// A new email as an empty chat (ADR-IOS-114): with the chat view on, every new email opens it (a
/// compose button, a contact pill, a `mailto:` link, with what the request brought), and a saved
/// draft of one reopens it. The header is where every chat's header is, with one empty
/// avatar and "Add recipient" until people are picked; the chat area says what to do; the field is
/// the chat's reply field with "Write your message" and a paperclip at the text's end;
/// attachments wait above the field, each with an x. Nothing is asked when leaving: Back and the
/// app going to the background save the draft when there is something to keep
/// (`ChatNewDraft.needsSave`), and Back leaves once that save is durable. The screen going away
/// any other way (the mailbox list it sits on replaced) saves it too.
///
/// After the compose card's Send the chat stays: its saved draft is discarded, and it goes on as a
/// new email to the same people with only newer words in its field (`ChatNewThreadModel.init(after:)`), showing
/// the send as its "Sending" bubble (`ChatNewEmailSend`) with the bubble's Undo, Retry and Delete.
/// Once the sent email's copy is in the Sent folder, the chat becomes that email's thread
/// (`ChatThreadView`) for good; Back closes it. Undo reopens the compose over the chat
/// (`undoOutcomesPresented`); closed unsent, it leaves the chat as it was before the Undo.
struct ChatNewThreadView: View {
    /// The new email the chat writes: the one it opened with, then the next one after each send.
    @State private var model: ChatNewThreadModel

    @State private var chatExpanded = false
    /// The open panel was opened by the user's drag up on the field, or its VoiceOver equivalent
    /// (`ChatReplyField.listensOnOpen`), as in a thread's chat; false once it closes.
    @State private var panelOpenedByUser = false
    @State private var chatInputFocused = false
    @State private var chatWorking = false
    /// A drag up on the collapsed field, which opens the TabMail panel as a thread's field does
    /// (`ChatFieldDrag`, `ChatFieldPan`); read only in modifiers, never in this body.
    @State private var fieldDrag = ChatFieldDrag.Model()
    /// Cuts off a drag on the field the panel opened under (`ChatFieldPan.Cut`).
    @State private var fieldPanCut = ChatFieldPan.Cut()
    @State private var showsAddRecipient = false
    @State private var asksForRecipient = false
    /// A save that did not happen, Back's or the background's: shown until the user chooses.
    @State private var saveRefusal: String?
    @State private var isLeaving = false
    /// Back waited for photos that are still loading: asks whether to leave without them.
    @State private var asksToLeavePhotos = false
    /// The compose card waited for photos that are still loading: asks whether to take them off the
    /// email, with compose's own question (#2181).
    @State private var loadingQuestion: ComposeLoadingQuestion?
    /// That question is on the screen, or still leaving it: a card presented then would not open.
    @State private var loadingQuestionShows = false
    /// What Back asks, about the photos loading when it gave up waiting.
    @State private var photosQuestion = ComposeLoadingQuestion(purpose: .leave, loading: [])
    /// "Leave without saving" was chosen: the screen closes with no further save.
    @State private var leavesWithoutSaving = false
    /// Between the screen's opening and its closing; the camera's cover does not close it.
    @State private var isOpen = false
    /// This screen is the one its email came back on (`ChatNewEmailReturnHost`).
    @State private var isReturned = false
    /// A reopened draft's attachments could not be read: said once, as the chat opens.
    @State private var showsAttachmentLoadFailure = false
    @State private var showsPhotoPicker = false
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var showsFilePicker = false
    @State private var showsCamera = false
    /// "Add recipient"'s From lists the accounts compose's From lists (`NavigationStore.accounts`:
    /// active mail accounts, no calendar-only one), not every account row (ios#1890), and a card
    /// opens only from one of them still listed as the card is taken (`AgentToolRouter.opening`).
    @Environment(NavigationStore.self) private var navigationStore
    /// Where this email comes back when the save is refused as its screen closes.
    @Environment(\.chatNewEmailReturns) private var returns
    /// The compose card the agent wrote from the field's words (`email_compose`), taken by this
    /// chat's pill for this chat's own session only.
    @State private var agentCompose: AgentCard?
    /// Taps on the line that names TabMail Account: this chat's own, and those its compose card closed for.
    @State private var accountLineTaps = 0
    @State private var cardAccountLineTaps = 0
    /// What Back is leaving for: such a tap (the page opens once the chat has closed) or not. Set anew by all that starts it or asks.
    @State private var leavingOpensAccount = false
    @Environment(\.accountLineTaps) private var accountLineTapsBelow
    /// A panel turn's compose card opened (its `email_compose`): that turn's closing words then open
    /// nothing. The field's own card leaves it as it is: the field's Send asks the agent nothing, so
    /// no answer follows that card. Cleared by the next field Send and by every new turn
    /// (`onTurnStart`), never by a resume of the card's own turn (ios#1253).
    @State private var cardOpened = false
    /// The user's own message the field's Send put up at the bottom of the chat (`ChatFieldMessage`):
    /// from Send until its card is taken or the send ends.
    @State private var fieldMessage: ChatFieldMessage?
    /// That message held while its card is up, and after the card's Send until the send shows
    /// (`ChatHeldGhost`).
    @State private var heldMessage: ChatHeldGhost?
    /// The held message turning into the card's Sending bubble (`ChatOutgoingRows`).
    @Namespace private var sentMorph
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The card's Send has a durable outbox row: once the card has gone, the chat goes on as the
    /// next new email (`cardClosed`).
    @State private var cardSent = false
    /// The card's Discard, or its Save as a draft: once the card has gone, the chat goes on as the
    /// next new email too, with nothing of that one left to save here (`cardClosed`).
    @State private var cardDiscarded = false
    /// The card's send the chat shows (`ChatNewEmailSend`): the card's draft, and the email its row
    /// named once seen.
    @State private var sendKey: ChatNewEmailSend.Key?
    /// That send, as last read.
    @State private var cardSend: ChatNewEmailSend?
    /// Its bubble (`ChatSendBubbles`): its row while it is in the outbox, kept, "Sent", from its
    /// filing until the chat is the sent email's thread, though the row goes first.
    @State private var sends = ChatSendBubbles()
    /// The sent email's thread, read whole (`ChatThreadOpened`): the chat is that thread from then
    /// on, never back.
    @State private var thread: ChatThreadOpened?
    /// The thread read again on the row that replaced the copy the chat became (`followSend`),
    /// which the thread takes in place (`ChatThreadView.adoptReopened`).
    @State private var reopened: ChatThreadOpened?
    /// The field shows a dictation (`ChatReplyField.dictationChanged`): the swap would throw its words away.
    @State private var fieldDictating = false
    /// The Sent copy whose thread is being read, for the swap or for its replacement (`readThread`).
    @State private var readingCopy: String?
    /// This screen's own id among the chat modals (`undoOutcomesPresented`).
    @State private var modalId = UUID()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// The chat is the whole of a cover and brings the navigation stack for it; else it is a page of the stack it is in.
    private let inOwnStack: Bool

    init(model: ChatNewThreadModel, inOwnStack: Bool = false) {
        self.inOwnStack = inOwnStack
        _model = State(initialValue: model.shown)
    }

    /// A compose card the agent asked for, with a draft of its own for a new email
    /// (`ChatNewThreadModel.card`).
    struct AgentCard: Identifiable {
        let request: AgentToolRouter.ComposeRequest
        let draftId = ChatNewThreadModel.newCardDraftId()
        var id: UUID { request.id }
    }

    /// The field, as tests find it.
    static let fieldId = "chatNewEmailField"
    /// The chat area's line, as tests find it.
    static let hintId = "chatNewEmailHint"
    static let savedLineId = "chatNewEmailSaved"
    static let backId = "chatNewEmailBack"
    static let ccLineId = "chatNewEmailCc"
    static let bccLineId = "chatNewEmailBcc"

    /// A "Cc: ..." or "Bcc: ..." line in the chat area, when it has someone in it.
    @ViewBuilder
    private func copyLine(_ text: String?, id: String) -> some View {
        if let text {
            Text(text)
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier(id)
        }
    }

    var body: some View {
        container
        // What Back can answer with, on the container: Back stays when the chat becomes the sent
        // email's thread, and the next email may still have a photo loading or failed then (#1202).
        .alert("This draft couldn't be saved", isPresented: refusalShown) {
            Button("Leave without saving", role: .destructive) { leaveWithoutSaving() }
            Button("Stay", role: .cancel) {}
        } message: {
            Text(saveRefusal ?? "")
        }
        .alert(photosQuestion.title, isPresented: $asksToLeavePhotos) {
            Button(photosQuestion.leaveOutLabel, role: .destructive) { leaveWithoutPhotos() }
            Button(photosQuestion.stayLabel, role: .cancel) {}
        } message: {
            Text(photosQuestion.message)
        }
        .modifier(ComposeLoadingQuestionAlert(
            question: $loadingQuestion, outstanding: model.carryGate.outstanding,
            leaveOut: { _ in model.carryGate.leaveOutLoading() },
            // As in compose: under a failure the question stays until it is answered, then "Couldn't add" shows.
            settled: { if model.failedImports.isEmpty { loadingQuestion = nil } },
            closed: {
                Task {
                    await ComposeLoadingQuestionAlert.waitUntilOffScreen()
                    loadingQuestionShows = false
                }
            }))
        .task(id: cardWaitsForPhotos) { await askAboutLoadingPhotos() }
        .alert("Couldn't add", isPresented: importFailureShown) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.failedImports.joined(separator: ", "))
        }
        .undoOutcomesPresented(by: modalId)
        // The page would open behind this chat.
        .environment(\.accountLineTaps, $accountLineTaps)
        .onChange(of: accountLineTaps) { leaveForAccount() }
        #if DEBUG
        // Test seam: a hosted test cannot drive the photo picker, and the next email's model is this
        // screen's own, so the test is handed the model here. Production never posts it.
        .onReceive(NotificationCenter.default.publisher(for: .chatNewEmailModelForTesting)) { note in
            (note.object as? NSMutableArray)?.add(model)
        }
        #endif
        // Followed only until the chat is the sent email's thread on a row no sync replaces
        // (`followsSend`): then its read of the Sent folder's headers ends (memory 021).
        .task(id: followsSend ? sendKey : nil) { await followSend() }
        // The send's bubble follows its email to the Sent copy (`ChatSendBubbles.follow`).
        .onReceive(NotificationCenter.default.publisher(for: .mailPointersMoved)) { notification in
            guard let moves = MailPointerMoves.posted(in: notification) else { return }
            sends.follow(moves)
        }
        .task(id: readingCopy) { await readThread() }
        .onChange(of: newEmailCovered) { _, covered in if !covered { swapToThread() } }
        // A held message whose card sent waits for the send to show, then goes.
        .onChange(of: cardSendShows) { _, _ in endHeldMessageIfDone() }
        // The field's Send ended with no card up (nothing written, or Stop): the user's bubble
        // goes, and its words are back in the field.
        // A swap to the last sent email's thread that waited for this one's card can happen.
        .onChange(of: chatWorking) { _, working in
            if !working {
                fieldMessage = nil
                swapToThread()
            }
        }
        // So can one that waited for a dictation: its words are in the field by now.
        .onChange(of: fieldDictating) { _, dictating in if !dictating { swapToThread() } }
        // The TabMail panel closing lets a waiting swap to the sent email's thread happen, and
        // takes its opening's mark with it (`ChatReplyField.listensOnOpen`).
        .onChange(of: chatExpanded) { _, open in
            if !open {
                panelOpenedByUser = false
                swapToThread()
            }
        }
        .onAppear { opened() }
        // The camera's cover hides this screen without closing it.
        .onDisappear { if !showsCamera { closed() } }
    }

    /// One container for both, never a Group: a Group gives its modifiers to each child, so the
    /// swap would run this screen's close and open, and take down a cover presented over it
    /// (a reopened compose included). The container keeps one host for the whole presentation.
    ///
    /// In a cover it is the navigation stack itself, with nothing between it and the two: under a stack of views in there,
    /// iOS made a card over the chat anew at each change of the app's appearance, and closed its photo or file picker.
    /// Seen, not explained.
    @ViewBuilder
    private var container: some View {
        if inOwnStack {
            NavigationStack { bar(over: emailOrThread) }
        } else {
            bar(over: ZStack { emailOrThread })
        }
    }

    @ViewBuilder
    private var emailOrThread: some View {
        if let thread {
            // The sent email's thread, with its own header, Forward and reply field.
            ChatThreadView(opened: thread, reopened: reopened)
        } else {
            newEmail
        }
    }

    private func bar(over content: some View) -> some View {
        content
        // Back saves first, so the system's Back is replaced by this chat's own, on the sent email's
        // thread too: Back closes the chat. The system's back swipes go back too, but only with
        // nothing to save (after a send, the next email is empty unless words were typed since): a swipe cannot wait for a save
        // or show a refused one (ios#1891).
        .navigationBarBackButtonHidden(true)
        .background(ChatBackSwipeGate { [model] in !model.savesBeforeLeaving })
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    leavingOpensAccount = false
                    leave()
                } label: {
                    Image(systemName: "chevron.backward")
                }
                .disabled(isLeaving)
                .accessibilityLabel("Back")
                .accessibilityIdentifier(Self.backId)
            }
            // Who the email goes to, then, once the chat is the sent email's thread, who its reply
            // goes to: as a page one item for the screen's whole life, so the bar keeps a header
            // through the swap. Each branch bringing its own item, the new email's left with it and the
            // thread's came into the bar some commits after the thread's content. In a stack of its own
            // the bar is made with each branch, so that still happens there (IOS-UI-015).
            ToolbarItem(placement: .principal) {
                if let thread {
                    if thread.viewModel.message != nil {
                        ChatHeaderView(people: thread.header.people) { thread.header.asksReplyTo = true }
                    }
                } else {
                    ChatHeaderView(people: model.people, emptyTitle: ChatReplyToSheet.addRecipientTitle,
                                   hint: ChatHeaderView.newEmailHint) { showsAddRecipient = true }
                        // The email is being written to these people from this account: they change on
                        // its card, never under it (#1520).
                        .disabled(fieldMessage != nil)
                }
            }
        }
    }

    /// The new email being written: the chat area, its header and the field.
    private var newEmail: some View {
        ScrollView {
            VStack(spacing: ChatViewLayout.bubbleSpacing) {
                VStack(spacing: ChatViewLayout.bubbleSpacing) {
                    Text(ChatNewDraft.recipientsLine(model.people) ?? ChatNewDraft.emptyHint)
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier(Self.hintId)
                    // Cc and Bcc a link brought or a reopened draft holds: shown, changed on the compose card.
                    copyLine(ChatNewDraft.copyLine("Cc", model.carried.cc), id: Self.ccLineId)
                    copyLine(ChatNewDraft.copyLine("Bcc", model.carried.bcc), id: Self.bccLineId)
                    if let savedAt = model.savedAt {
                        Text(ChatNewDraft.savedLine(savedAt))
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .accessibilityIdentifier(Self.savedLineId)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity)
                // The user's side, as a thread's chat shows it (`ChatOutgoingRows`): the field's
                // Send puts the user's own message up at once, pulsing while its email is written,
                // then holds it while its card is up; the card's send turns it into the email's
                // Sending bubble; then the gap above the field.
                ChatOutgoingRows(unsentReplies: sends.replies(showing: []), heldGhost: heldMessage,
                                 fieldMessage: fieldMessage, morph: sentMorph, undoScreen: .newEmailChat) {
                    EmptyView()
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.previewPaneBg)
        .dismissKeyboardOnTap()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaBar(edge: .top, spacing: 0) { ChatNewEmailSubjectLine(subject: model.carried.shownSubject) }
        .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
        // The accounts are captured as the body runs, so the body depends on them: read only inside
        // the sheet's closure, they would be the ones from the last body run.
        .sheet(isPresented: $showsAddRecipient) { [fromAccounts = navigationStore.accounts] in
            ChatReplyToSheet(replyPeople: model.people, target: .replyAll,
                             sender: model.account, accounts: fromAccounts,
                             recentPeople: { await ChatRecentPeople.load(pool: AppDatabase.rawPool,
                                                                           demoActive: DemoModeStore.isDemoActive) }) { done, sender in
                model.setPeople(ChatNewDraft.people(after: done, current: model.people))
                model.setAccount(sender)
            }
        }
        .alert(ChatNewThreadView.askTitle, isPresented: $asksForRecipient) {
            Button(ChatReplyToSheet.addRecipientTitle) { showsAddRecipient = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ChatNewThreadView.askMessage)
        }
        .alert(Self.attachmentLoadTitle, isPresented: $showsAttachmentLoadFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(ChatNewThreadModel.attachmentLoadMessage)
        }
        .photosPicker(isPresented: $showsPhotoPicker, selection: $photoPickerItems, matching: .any(of: [.images, .videos]))
        .onChange(of: photoPickerItems) { _, items in addPicked(items) }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            addFiles(result)
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraPickerView { image in model.addCameraPhoto(image) }
        }
        .fullScreenCover(item: $agentCompose, onDismiss: {
            cardClosed()
            guard cardAccountLineTaps > 0 else { return }
            cardAccountLineTaps = 0
            leaveForAccount()
        }) {
            // Its own count, read once the card has gone: `cardClosed` first settles what of the email is left to save.
            cardView(for: $0).environment(\.accountLineTaps, $cardAccountLineTaps)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { Task { await saveInBackground() } }
        }
    }

    static let askTitle = "Who is this to?"
    static let askMessage = "Add at least one recipient to send this email."
    static let attachmentLoadTitle = "Attachments couldn't be loaded"

    private var refusalShown: Binding<Bool> {
        Binding(get: { saveRefusal != nil }, set: { if !$0 { saveRefusal = nil } })
    }

    /// Once nothing is open over the new email: an alert raised under its sheet closes the sheet and
    /// never shows, and a waiting card would wait for it for good (#2181).
    private var importFailureShown: Binding<Bool> {
        Binding(get: { !model.failedImports.isEmpty && !newEmailCovered }, set: { if !$0 { model.failedImports = [] } })
    }

    /// The attachments waiting, then the field: the chat's bottom bar.
    private var bottomBar: some View {
        // The field's Send writes the email itself; asking TabMail is the drag up, as in a thread.
        let opensPanel = !chatExpanded
        return VStack(spacing: ChatViewLayout.traySpacing) {
            if !model.attachments.isEmpty {
                ChatAttachmentTray(attachments: model.attachments) { model.removeAttachment(at: $0) }
            }
            DynamicIslandChat(
                isExpanded: $chatExpanded,
                isInputFocused: $chatInputFocused,
                isWorking: $chatWorking,
                onAgentReply: { _ in agentAnswered() },
                // A card keeps only its own turn's answer down (ios#1253).
                onTurnStart: { cardOpened = false },
                replyField: ChatReplyField(
                    dictationChanged: { fieldDictating = $0 },
                    drag: fieldDrag,
                    // The drag's VoiceOver equivalent, as in a thread's chat; not over the panel.
                    showChat: opensPanel ? {
                        withAnimation(.spring(ChatThreadView.pillSpringModel)) {
                            panelOpenedByUser = !TutorialCoordinator.shared.isRunning
                            chatExpanded = true
                        }
                    } : nil,
                    listensOnOpen: panelOpenedByUser,
                    newEmail: ChatNewEmailField(
                        startWords: model.startWords,
                        sessionKey: model.sessionKey,
                        wordsChanged: { model.words = $0 },
                        send: { _ in send() },
                        attach: attach)),
                onFieldSend: { fieldSent($0) },
                onFieldWritten: { await fieldMessageWritten() },
                onAgentCompose: openAgentCompose,
                // The account picked in "Add recipient"'s From, else the one the chat opened with.
                composeFromAccountId: model.account?.id,
                composeHostCovered: newEmailCovered,
                // A card, the field's or the agent's, waits until every photo picked is in it or the
                // user took it off (`askAboutLoadingPhotos`). Stop ends the wait, and no card opens.
                // The photo picker closes and hands over its selection in one update, before `addPicked`
                // counts it (measured): the selection holds the card for that update.
                composeHostHoldsCard: model.holdsCard || !photoPickerItems.isEmpty || backComesFirst || loadingQuestionShows)
            // Drag the field up: it swells under the finger and opens the TabMail panel, as a
            // thread's field does (`ChatThreadView`). The swell grows the field's glass upward and
            // is taken back out of the layout here, so nothing moves under the drag.
            .modifier(ChatFieldDrag.Swell(model: fieldDrag, sign: -1))
            .gesture(ChatFieldPan(isEnabled: opensPanel,
                                  cut: fieldPanCut, moved: fieldDragMoved, ended: fieldDragEnded))
            .modifier(ChatFieldDrag.Watch(model: fieldDrag) { fieldDragChanged($0) })
            // The panel opening under a held drag (the agent answering) cuts that drag off.
            .onChange(of: chatExpanded) { _, expanded in if expanded { fieldPanCut() } }
            // The field gone mid-drag (the swap to the sent email's thread, the screen closing):
            // its drag's freeze ends with it.
            .onDisappear { ChatSwipeHold.shared.releaseNow(ChatThreadView.fieldDragHoldId) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(Self.fieldId)
        }
        .padding(.horizontal, ChatViewLayout.fieldSideInset)
        .padding(.bottom, ChatViewLayout.fieldBottomGap)
    }

    /// Send: with nobody to send to, ask, and the words stay. With people picked, the people the
    /// field's words write the email to, under the subject the chat shows: the words are the user's
    /// own message, never a turn for the agent, and the compose card opens with the email written
    /// (`openAgentCompose`), as a reply sent from a chat's field does. The words and attachments stay
    /// until the card's Send.
    private func send() -> ChatNewEmailField.Write? {
        switch model.sendAction {
        case .askForRecipient:
            asksForRecipient = true
            return nil
        case .write:
            return ChatNewEmailField.Write(people: model.people, subject: model.carried.shownSubject ?? "")
        }
    }

    /// The field's Send: the words go up at once, verbatim, as the user's own bubble at the bottom
    /// of the chat (`ChatFieldMessage`), pulsing while the email that says them is written.
    private func fieldSent(_ text: String) {
        cardOpened = false
        fieldMessage = ChatFieldMessage(text: text)
    }

    /// The email the field's Send wrote is ready: the user's bubble stays, still pulsing,
    /// `ChatSuggestionConfig.writtenHold` to be read before the card opens
    /// (`ToolInvocation.fieldWritten`). Stop ends the hold early, and no card opens.
    private func fieldMessageWritten() async {
        // A stopped send that finishes late: the message up now, if any, is a newer send's.
        guard !Task.isCancelled, fieldMessage != nil else { return }
        fieldMessage?.written = true
        try? await Task.sleep(for: .seconds(ChatSuggestionConfig.writtenHold))
    }

    /// Back is saving or asking, a refused save is up, or the chat is closing: no compose card opens
    /// and nothing is asked about its photos meanwhile.
    private var backComesFirst: Bool {
        isLeaving || asksToLeavePhotos || saveRefusal != nil || leavesWithoutSaving
    }

    /// A compose card this chat asked for waits for photos, with nothing else on the screen: one
    /// alert shows at a time, never over a sheet, and Back asks about the photos itself.
    private var cardWaitsForPhotos: Bool {
        model.carryGate.outstanding > 0 && AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey)
            && model.failedImports.isEmpty && !backComesFirst && !newEmailCovered
    }

    /// The card's wait for loading photos: after `ChatViewConfig.newEmailPhotoWaitSeconds`, since one
    /// may never land, it asks as compose's Send does. "Remove them" opens the card without them;
    /// "Keep waiting" opens it once they are in. Looks again after the wait: Stop takes the card out
    /// of the router's queue, which tells no view.
    private func askAboutLoadingPhotos() async {
        guard cardWaitsForPhotos, await !model.photosSettle(), !Task.isCancelled, cardWaitsForPhotos else { return }
        loadingQuestionShows = true
        loadingQuestion = .init(purpose: .send, loading: model.carryGate.loading)
    }

    /// The card's send shows in the chat: its outbox bubble, or its Sent copy.
    private var cardSendShows: Bool {
        cardSend?.reply != nil || cardSend?.sentCopyId != nil
    }

    /// The held message goes once its card has closed: at once when nothing was sent, else once
    /// the send shows, turning into its Sending bubble as a thread's held bubble does.
    private func endHeldMessageIfDone() {
        guard let held = heldMessage, held.ends(replyShows: cardSendShows) else { return }
        withAnimation(ChatOutgoing.endAnimation(held, reduceMotion: reduceMotion)) {
            heldMessage = nil
        }
    }

    /// The drag up on the collapsed field moved (`ChatFieldPan`): the field swells under the finger.
    private func fieldDragMoved(_ drag: ChatHorizontalPan.Sample) {
        fieldDrag.progress = ChatFieldDrag.progress(translation: drag.travel)
    }

    /// The drag up let go, or was cancelled: the swell springs back however it ended, and a
    /// finished drag that reaches the open distance (or a flick's predicted one) opens the panel in
    /// the same transaction, as in a thread's chat (`ChatThreadView.fieldDragEnded`).
    private func fieldDragEnded(_ drag: ChatHorizontalPan.Sample, finished: Bool) {
        let letGo = ChatFieldDrag.opening(drag, finished: finished, tutorialRunning: TutorialCoordinator.shared.isRunning)
        withAnimation(.spring(ChatThreadView.pillSpringModel)) {
            fieldDrag.progress = ChatFieldDrag.Progress()
            if letGo.opens {
                panelOpenedByUser = letGo.listens
                chatExpanded = true
            }
        }
    }

    /// A drag on the field began or ended: it holds the interaction freeze from its start, and
    /// after its let-go while the swell settles and the freeze rule's cooldown, under the thread's
    /// field drag's id, as there (`ChatThreadView.fieldDragChanged`). A drag also ends the drag tip.
    private func fieldDragChanged(_ dragging: Bool) {
        if dragging {
            ChatSwipeHold.shared.begin(ChatThreadView.fieldDragHoldId)
            ChatFieldDragTip.close()
            return
        }
        ChatSwipeHold.shared.release(
            ChatThreadView.fieldDragHoldId, after: ChatThreadView.fieldDragSettle + ChatViewLayout.freezeCooldown)
    }

    /// The compose card this chat's field (or, with the panel open, its agent) asked for, taken by
    /// this chat's pill (ADR-IOS-053 Phase
    /// 2). A new email opens from the account bound when its turn started; when that account is
    /// gone the request ends and nothing opens.
    private func openAgentCompose(_ req: AgentToolRouter.ComposeRequest) {
        guard let req = AgentToolRouter.shared.opening(req, accounts: navigationStore.accounts) else { return }
        // The field's own card: its Send's message is held in its place while the card is up. Any
        // other card is a panel turn's, whose closing answer then opens nothing.
        if let message = fieldMessage {
            heldMessage = ChatHeldGhost(text: message.text, isMessage: true, showsBubble: true)
            fieldMessage = nil
        } else {
            cardOpened = true
        }
        agentCompose = AgentCard(request: req)
    }

    /// The card, as the chat's reply cards open: today's compose. The new email written goes to
    /// this chat's people, with its Cc, Bcc, subject and attachments, in the card's own
    /// draft (`ChatNewThreadModel.card`), and its Send is this chat's send. A card the agent opens
    /// for another email (a reply or a forward) is the agent's presenter's, and its send is not
    /// this chat's.
    private func cardView(for card: AgentCard) -> ComposeView {
        let req = card.request
        let account = req.openingAccount
        guard req.mode == .compose else { return req.composeView(account: account, onOutcome: req.onOutcome) }
        return model.card(for: req, account: account, draftId: card.draftId) { [model] outcome in
            req.onOutcome(outcome)
            switch outcome {
            case .discarded, .savedDraft:
                model.isDone = true
                cardDiscarded = true
            default: break
            }
            guard case .sent = outcome else { return }
            model.isDone = true
            heldMessage?.sent = true
            cardSent = true
            sendKey = ChatNewEmailSend.Key(draftId: card.draftId)
        }
    }

    /// The card has gone. Sent: the email is in the outbox, shown as this chat's bubble
    /// (`sendKey`), and the chat goes on as the next new email to the same people with only
    /// words newer than the sent ones in its field (`ChatNewThreadModel.init(after:)`), in a draft and agent session of its own; the
    /// sent email's saved draft is discarded through compose's Discard, unless its attachments
    /// could not be read, when it is kept (`discardSavedDraft`). Discarded: the user dropped the
    /// email, so the chat goes on as the next new email to the same people in the same way, and
    /// nothing is left to save; a draft this chat saved earlier stays as it was saved, as compose's
    /// Discard leaves a saved draft (`ComposeDraftGuards.discardDisposition`). Saved as a draft: the
    /// same, the card's own draft holding the email, so leaving saves no second copy. Closed unsent
    /// otherwise: the words and attachments are still here.
    private func cardClosed() {
        heldMessage?.cardClosed = true
        endHeldMessageIfDone()
        if cardDiscarded {
            cardDiscarded = false
            let discarded = goOnAsNextEmail()
            DraftSessionRegistry.shared.unregister(discarded.draftId)
            return
        }
        guard cardSent else { return }
        cardSent = false
        let sent = goOnAsNextEmail()
        Task {
            if case .refused(let message) = await sent.discardSavedDraft(), DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatNewEmail] draft discard after send refused for \(sent.draftId): \(message)")
            }
            DraftSessionRegistry.shared.unregister(sent.draftId)
        }
    }

    /// The chat goes on as the next new email to the same people (`ChatNewThreadModel.init(after:)`),
    /// in a draft and agent session of its own. Returns the email it was.
    private func goOnAsNextEmail() -> ChatNewThreadModel {
        let previous = model
        let next = previous.goOn()
        model = next
        DraftSessionRegistry.shared.register(next.draftId)
        ChatPillState.shared.endSession(for: previous.sessionKey)
        return previous
    }

    /// Follows the card's send (`sendKey`): its bubble while its row is in the outbox, then the
    /// sent email's thread once its Sent copy is read (`swapToThread`). The email the row names
    /// goes into the key, so the copy is found after the row has gone, and a send again from the
    /// compose its Undo reopened (a new row, the same draft) is followed too. The copy the chat
    /// first becomes is usually the send's optimistic one, which a sync replaces with the server's
    /// copy of the same email under another id; the follow goes on until the thread is on that copy
    /// (`followsSend`), which the thread then takes in place, so a Send from its field writes to
    /// the row that is there. Then nothing here reads the send again, and the follow ends.
    private func followSend() async {
        guard followsSend, let key = sendKey else { return }
        do {
            for try await found in ChatNewEmailSend.changes(key) {
                cardSend = found
                sends.read(found.reply.map { [$0] } ?? [])
                if let email = found.email, email != key.email {
                    sendKey?.email = email
                    return
                }
                swapToThread()
            }
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatNewEmail] send observation ended: \(error)")
            }
        }
    }

    /// The sent email's copy is in the Sent folder: the chat becomes its thread for good, once
    /// nothing is open over the new email (a card, a picker, "Add recipient" or the TabMail panel,
    /// which the field's drag opens at will), nor a next email being written or its card waiting for
    /// a photo (`chatWorking`: only this chat's pill takes that card), nor a dictation the field
    /// shows, which the change would take down. The panel is kept out of `newEmailCovered`, which also decides whether a compose card may present. The thread
    /// is read first (`readThread`), so it shows whole from its first frame.
    /// Once the chat is the thread, a copy other than the one it shows (the server's, which replaced
    /// the optimistic copy) is read for the thread to take in place: nothing over it is taken down.
    private func swapToThread() {
        guard let copy = cardSend?.sentCopyId else { return }
        if let shown = reopened ?? thread {
            guard followsSend, copy != shown.viewModel.messageId else { return }
        } else {
            guard !newEmailCovered, !chatExpanded, !chatWorking, !fieldDictating else { return }
        }
        readingCopy = copy
    }

    /// The chat still follows its send: until it is the sent email's thread on a row no sync
    /// replaces. The send's optimistic Sent copy (`isSyntheticPlaceholderId`) is replaced by the
    /// server's under another id, and a thread on a copy not yet read is followed too.
    private var followsSend: Bool {
        guard let shown = (reopened ?? thread)?.viewModel.message else { return true }
        return isSyntheticPlaceholderId(shown.messageId)
    }

    /// Reads the sent email's thread (`ChatThreadOpened.read`), then becomes it, unless something
    /// came over the new email while it read: then the next `swapToThread` reads it again. On the
    /// thread already, the read of the copy that replaced the shown one goes to the thread, which
    /// takes it in place (`ChatThreadView.adoptReopened`).
    private func readThread() async {
        guard let copy = readingCopy else { return }
        let read = await ChatThreadOpened.read(messageId: copy)
        guard !Task.isCancelled else { return }
        readingCopy = nil
        if thread != nil {
            guard read.viewModel.message != nil else { return }
            reopened = read
            return
        }
        guard !newEmailCovered, !chatExpanded, !chatWorking, !fieldDictating else { return }
        thread = read
        // The next email's field goes with its screen, and so does its save in the background: words
        // typed since the send are in Drafts from here, not only once Back closes the chat.
        Task { await saveInBackground() }
    }

    /// Something is open over the new email: a picker, "Add recipient" or a compose card. A card sent,
    /// discarded or saved counts until `cardClosed` has gone on to the next email: `agentCompose` is nil
    /// as its closing begins, and a swap then would save the email the card is done with
    /// (`readThread`).
    private var newEmailCovered: Bool {
        showsAddRecipient || showsCamera || showsPhotoPicker || showsFilePicker || agentCompose != nil
            || cardSent || cardDiscarded
    }

    /// The agent answered with the panel collapsed: the chat rises with the request and the
    /// answer. After the turn's own compose card the email was the point, so nothing opens.
    private func agentAnswered() {
        guard !cardOpened else { return }
        withAnimation { chatExpanded = true }
    }

    private func attach(_ source: ChatNewEmailField.AttachSource) {
        switch source {
        case .photos: showsPhotoPicker = true
        case .camera: showsCamera = true
        case .files: showsFilePicker = true
        }
    }

    private func addPicked(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        // Before they load: the picker hands over its whole selection each time, so a pick made
        // meanwhile would bring these again (#2178).
        photoPickerItems = []
        model.addPicked(items) { item in
            (try await item.loadTransferable(type: Data.self), item.supportedContentTypes.first)
        }
    }

    private func addFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            model.addFiles(urls)
        case .failure(let error):
            model.failedImports.append(error.localizedDescription)
        }
    }

    /// Back: the draft is saved when there is something to keep, then the chat leaves. A save
    /// that does not happen keeps the chat open and says why, and so does a picked item that could
    /// not be added while Back waited for it: the user sees which one before leaving (#1202). Back
    /// waits only so long for photos still loading, then asks (`photosSettle`).
    private func leave() {
        guard !isLeaving else { return }
        isLeaving = true
        Task {
            guard await model.photosSettle() else {
                isLeaving = false
                // Another picked item failed meanwhile: that is on screen, and only one alert can be;
                // the next Back asks.
                photosQuestion = ComposeLoadingQuestion(
                    purpose: .leave, loading: Array(repeating: .photo, count: model.carryGate.outstanding))
                asksToLeavePhotos = model.failedImports.isEmpty
                return
            }
            let outcome = await model.saveIfNeeded()
            // A chat that leaves stays `isLeaving`, so no waiting card opens as it closes (#2181).
            switch outcome {
            case .saved: if model.failedImports.isEmpty { dismiss() } else { isLeaving = false }
            // Under an item that could not be added, the next Back saves again and says why.
            case .refused(let message):
                isLeaving = false
                if model.failedImports.isEmpty { saveRefusal = message }
            }
        }
    }

    /// "Leave without them" or "it": the draft is saved with what the email holds now, then the chat leaves;
    /// a photo that lands later is not added to it. Words entered while it was saved are saved as the
    /// chat closes. A refused save keeps the chat open, as Back's does.
    private func leaveWithoutPhotos() {
        guard !isLeaving else { return }
        isLeaving = true
        Task {
            let outcome = await model.saveIfNeeded(waitsForPhotos: false)
            switch outcome {
            case .saved:
                model.leavesOutLoadingPhotos = true
                dismiss()
            case .refused(let message):
                isLeaving = false
                saveRefusal = message
            }
        }
    }

    /// "Leave without saving", after a save was refused: the chat closes and nothing is saved.
    private func leaveWithoutSaving() {
        leavesWithoutSaving = true
        model.letGo()
        dismiss()
    }

    /// The line that names TabMail Account was tapped: this chat's own Back, then the page. While Back already asks, its
    /// answer comes first and the tap is dropped.
    private func leaveForAccount() {
        guard !asksToLeavePhotos, saveRefusal == nil else { return }
        leavingOpensAccount = true
        leave()
    }

    /// The app went to the background, or the chat became the sent email's thread: the draft is saved
    /// (`ChatNewThreadModel.saveInBackground`); the chat stays.
    private func saveInBackground() async {
        if case .refused(let message) = await model.saveInBackground() {
            leavingOpensAccount = false
            saveRefusal = message
        }
    }

    /// The screen opened: the draft is marked open while the user writes it, as one open in compose,
    /// so that maintenance keeps its chat turns, and a reopened draft whose attachments could not be read says so at once.
    private func opened() {
        guard !isOpen else { return }
        guard !model.hasComeBack || isReturned || model.closingRefusal != nil else { return dismiss() }
        isOpen = true
        model.isLeft = false
        if let refusal = model.closingRefusal {
            // Come back: the screen that closed left its draft marked open.
            model.closingRefusal = nil
            isReturned = true
            saveRefusal = refusal
        } else {
            DraftSessionRegistry.shared.register(model.draftId)
            if model.attachmentLoadFailed { showsAttachmentLoadFailure = true }
        }
    }

    /// The screen closed, by Back or any other way: the chat's session ends, the draft is saved
    /// when there is something to keep (after Back's save, nothing is left to keep) unless the user
    /// chose to leave without saving, and only then is it marked closed. The screen is
    /// gone, so a refused email comes back as a cover, its draft still marked open (#1227).
    private func closed() {
        guard isOpen else { return }
        isOpen = false
        let model = model
        model.closed()
        let saves = !leavesWithoutSaving
        // Only now: the inbox can't show the page while it still takes this chat off its stack.
        if leavingOpensAccount, isLeaving || leavesWithoutSaving { AccountLine.tapped(in: accountLineTapsBelow) }
        ChatPillState.shared.endSession(for: model.sessionKey)
        Task { @MainActor [weak returns = self.returns] in
            if saves, case .refused(let message) = await model.saveAsClosed() {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ChatNewEmail] save on close refused for \(model.draftId): \(message)")
                }
                if returns?.take(model, refusal: message) == true { return }
            }
            DraftSessionRegistry.shared.unregister(model.draftId)
        }
    }
}

/// The line under a new email's header, where a chat's subject is, drawn as a thread's
/// (`ChatSubjectText`): the subject a `mailto:` link brought or a reopened draft holds, else
/// "New email". The subject is written on the compose card.
struct ChatNewEmailSubjectLine: View {
    static let text = "New email"
    var subject: String?

    var body: some View {
        ChatSubjectText(subject: subject ?? Self.text)
    }
}

/// The field's paperclip, at the end of its text on Send's row: Photos, Camera or Files. A new
/// email's chat and every thread's chat show it (`ChatReplyField.paperclip`).
///
/// Its choices open in a pop-up over the field, and the field stays as it is. A system menu here
/// grows out of the field's glass and takes the field's place while it is open.
struct ChatPaperclipButton: View {
    let attach: (ChatNewEmailField.AttachSource) -> Void
    @ScaledMetric(relativeTo: .body) private var lineHeight = ChatViewLayout.fieldLineHeight
    /// The choices' pop-up is open.
    @State private var showsChoices = false
    /// The choice made in the pop-up, taken once the pop-up has gone: UIKit refuses a picker
    /// presented while the pop-up is still closing.
    @State private var chosen: ChatNewEmailField.AttachSource?

    var body: some View {
        Button { showsChoices = true } label: {
            Image(systemName: "paperclip")
                .font(.body)
                .foregroundStyle(Theme.textSecondary)
                .frame(width: ChatViewLayout.fieldPaperclipTapWidth, height: ChatViewLayout.fieldTapSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(FieldButtonSlot(
            glyphWidth: ChatViewLayout.fieldPaperclipGlyphWidth, tapWidth: ChatViewLayout.fieldPaperclipTapWidth,
            lineHeight: lineHeight))
        .accessibilityLabel("Attach")
        .accessibilityIdentifier(Self.id)
        .popover(isPresented: $showsChoices, arrowEdge: .bottom) {
            ChatAttachChoices { source in
                chosen = source
                showsChoices = false
            }
            .onDisappear {
                guard let source = chosen else { return }
                chosen = nil
                attach(source)
            }
        }
    }

    static let id = "chatPaperclip"
}

/// The paperclip's pop-up: Photos, Camera (with a camera) and Files, one row each.
struct ChatAttachChoices: View {
    let choose: (ChatNewEmailField.AttachSource) -> Void

    var body: some View {
        let offered = ChatNewEmailField.AttachSource.offered(hasCamera: CameraPickerView.isAvailable)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(offered, id: \.self) { source in
                Button { choose(source) } label: {
                    Label(source.title, systemImage: source.systemImage)
                        .font(.body)
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: ChatViewLayout.fieldTapSize, alignment: .leading)
                        .padding(.horizontal, ChatViewLayout.attachChoicePadding)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(Self.id(source))
                if source != offered.last {
                    Divider()
                }
            }
        }
        .frame(width: ChatViewLayout.attachChoicesWidth)
        .presentationCompactAdaptation(.popover)
    }

    /// Each choice's row, as tests find it.
    static func id(_ source: ChatNewEmailField.AttachSource) -> String {
        "chatAttachChoice.\(source.title)"
    }
}

/// A new email's attachments waiting above the field: photos as thumbnails, files as chips, each
/// with an x that takes it away.
struct ChatAttachmentTray: View {
    let attachments: [DraftAttachment]
    let remove: (Int) -> Void

    static let id = "chatAttachmentTray"
    static let removeId = "chatAttachmentRemove"

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ChatViewLayout.traySpacing) {
                ForEach(Array(attachments.enumerated()), id: \.offset) { index, attachment in
                    item(attachment)
                        .overlay(alignment: .topTrailing) {
                            Button { remove(index) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: ChatViewLayout.trayRemoveSize))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(ChatViewLayout.trayRemoveBackdropOpacity))
                            }
                            .buttonStyle(.plain)
                            .offset(x: ChatViewLayout.trayRemoveOffset, y: -ChatViewLayout.trayRemoveOffset)
                            .accessibilityLabel("Remove \(AttachmentFilename.displayLabel(attachment.filename))")
                            .accessibilityIdentifier(Self.removeId)
                        }
                }
            }
            // Room for the x, which stands out past each item's corner.
            .padding(.top, ChatViewLayout.trayRemoveOffset)
            .padding(.trailing, ChatViewLayout.trayRemoveOffset)
        }
        .accessibilityIdentifier(Self.id)
    }

    @ViewBuilder
    private func item(_ attachment: DraftAttachment) -> some View {
        if attachment.mimeType.lowercased().hasPrefix("image/") {
            ChatTrayThumbnail(attachment: attachment)
        } else {
            HStack(spacing: ChatViewLayout.trayChipIconGap) {
                Image(systemName: "doc")
                    .font(.caption)
                // The label, never the raw name: see `AttachmentFilename.displayLabel`.
                Text(AttachmentFilename.displayLabel(attachment.filename))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, ChatViewLayout.traySpacing)
            .frame(maxWidth: ChatViewLayout.trayChipMaxWidth, minHeight: ChatViewLayout.trayChipHeight)
            .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: ChatViewLayout.trayCornerRadius))
        }
    }
}

/// A photo's thumbnail in the tray, decoded once off the view's body.
private struct ChatTrayThumbnail: View {
    let attachment: DraftAttachment
    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(.systemGray5)
            }
        }
        .frame(width: ChatViewLayout.trayThumbnailSize, height: ChatViewLayout.trayThumbnailSize)
        .clipShape(RoundedRectangle(cornerRadius: ChatViewLayout.trayCornerRadius))
        .accessibilityLabel(AttachmentFilename.displayLabel(attachment.filename))
        // Keyed by the attachment itself, bytes included, as the chat tells a change.
        .task(id: attachment) {
            let side = ChatViewLayout.trayThumbnailSize * displayScale
            image = await UIImage(data: attachment.data)?
                .byPreparingThumbnail(ofSize: CGSize(width: side, height: side))
        }
    }
}
