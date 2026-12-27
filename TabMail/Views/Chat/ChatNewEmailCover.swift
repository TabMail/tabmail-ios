/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import TipKit

/// A new email a screen presents as a full-screen cover: asked for by the email screen's compose
/// button, a contact pill or a `mailto:` link (in an email or from outside the app). Where it opens
/// is decided once, as the request arrives (`ChatNewThreadRoute.newEmail`): today's compose, filled
/// with what the request brought, or the new email's chat. The cover shows only what was captured
/// then, never a later read.
struct ChatNewEmailCover: Identifiable {
    enum Content {
        /// Today's compose: the request's To, Cc, Bcc, subject and body, from `account` (nil:
        /// compose picks its own).
        case compose(MailtoRequest?, account: Account?)
        /// The new email's chat, in its own navigation stack; its Back closes the cover.
        case chat(ChatNewThreadModel)
    }

    let id = UUID()
    let content: Content

    /// The cover for a new email asked for now. `chatAccount` is the account the chat starts from
    /// (`Account.primary`); `composeAccount` is what that screen's compose was given before the chat
    /// view, unchanged.
    @MainActor
    static func make(
        request: MailtoRequest?,
        opensInChat: Bool,
        signedIn: Bool,
        chatAccount: @autoclosure () -> Account?,
        composeAccount: @autoclosure () -> Account?
    ) -> ChatNewEmailCover {
        switch ChatNewThreadRoute.newEmail(opensInChat: opensInChat, signedIn: signedIn) {
        case .newThread:
            ChatNewEmailCover(content: .chat(ChatNewThreadModel(account: chatAccount(), request: request)))
        case .compose:
            ChatNewEmailCover(content: .compose(request, account: composeAccount()))
        }
    }

    /// Whether a compose, a draft or an attachment preview is up anywhere. Some are presented out
    /// of the taking screen's sight (a compose button's draft, an email pill's draft at the
    /// navigation's root, a preview), so no screen takes a request while one is: what is up is not
    /// replaced.
    @MainActor
    static var composeOrPreviewIsUp: Bool {
        AgentToolRouter.shared.isComposeUp || PreviewFreezeGate.shared.isFrozen
    }

    /// The request a `.contactPillComposeTapped` asks for, for the screen that opens it. A tap in the
    /// app carries its own. A link from outside is announced without one and taken from
    /// `PendingMailtoStore`, so one screen gets it, and none while it must wait.
    @MainActor
    static func request(from notification: Notification) -> MailtoRequest? {
        if let userInfo = notification.userInfo { return MailtoRequest.from(userInfo: userInfo) }
        return linkMustWait ? nil : PendingMailtoStore.consume()
    }

    /// Whether a link from outside waits: while a sheet, cover, alert, tip, compose or preview is up
    /// the new email's cover would be refused, and the tutorial's mail is made up.
    @MainActor
    static var linkMustWait: Bool {
        linkMustNotShowYet || TrialFeedbackAutoOpen.keyWindowIsPresenting()
    }

    @MainActor
    private static var linkMustNotShowYet: Bool { composeOrPreviewIsUp || TutorialCoordinator.shared.isRunning }

    /// Closes the tip a link waits for: nobody would know that touching the tip away opens it.
    @MainActor
    static func closeTipOverLink() {
        guard !linkMustNotShowYet, let tip = TrialFeedbackAutoOpen.keyWindowPresented() as? TipUIPopoverViewController else { return }
        tip.dismiss(animated: true)
    }
}

/// New emails whose screen closed any way but Back with the save refused (another email opened, a
/// notification tapped, the disk full): each comes back as a cover over what the user opened, on
/// the same model, with the alert Back shows (`ChatNewThreadView.opened`, #1227). In memory only.
@MainActor
@Observable
final class ChatNewEmailReturns {
    fileprivate(set) var waiting: [(model: ChatNewThreadModel, refusal: String)] = []
    fileprivate var cover: ChatNewEmailCover?

    /// Whether `model` is taken; false when it already waits.
    func take(_ model: ChatNewThreadModel, refusal: String) -> Bool {
        guard !waiting.contains(where: { $0.model === model }) else { return false }
        waiting.append((model, refusal))
        return true
    }
}

/// Presents `ChatNewEmailReturns` at the mail root, which outlives the screens under it, one at a
/// time and only once no other sheet, cover or alert is up. So too a `mailto:` link from outside that
/// no mail screen took (`PendingMailtoStore`): over the screen the user is on, which stays as it is.
struct ChatNewEmailReturnHost: ViewModifier {
    var isSomethingPresented: @MainActor () -> Bool = TrialFeedbackAutoOpen.keyWindowIsPresenting
    @State private var returns = ChatNewEmailReturns()
    @State private var linksAnnounced = 0
    @Environment(\.hasTabMailSession) private var hasTabMailSession

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: $returns.cover) { ChatNewEmailCoverView(cover: $0) }
            // The mail screens hear the same signal, before or after this. The task runs after all of
            // them, and once as the root appears, for a link that started the app.
            .onSignal(.contactPillComposeTapped) { if $0.userInfo == nil { linksAnnounced += 1 } }
            .task(id: [returns.waiting.count, linksAnnounced]) { await presentWaiting() }
            .environment(\.chatNewEmailReturns, returns)
    }

    private func presentWaiting() async {
        while !Task.isCancelled, !returns.waiting.isEmpty || PendingMailtoStore.isWaiting {
            guard returns.cover == nil,
                  returns.waiting.isEmpty ? !ChatNewEmailCover.linkMustWait : !isSomethingPresented() else {
                if returns.waiting.isEmpty { ChatNewEmailCover.closeTipOverLink() }
                try? await Task.sleep(for: .milliseconds(ChatViewConfig.refusedEmailReturnCheckMilliseconds))
                continue
            }
            guard let next = returns.waiting.first else {
                guard let request = PendingMailtoStore.consume() else { return }
                returns.cover = .make(
                    request: request, opensInChat: ChatViewConfig.opensInChat, signedIn: hasTabMailSession,
                    chatAccount: Account.primary(), composeAccount: Account.primary())
                continue
            }
            returns.waiting.removeFirst()
            // Shown again meanwhile where it was, perhaps closed again and saved, or its card sent it.
            guard next.model.isLeft, !next.model.isDone, next.model.savesBeforeLeaving else {
                DraftSessionRegistry.shared.unregister(next.model.draftId)
                continue
            }
            next.model.comeBack(saying: next.refusal)
            returns.cover = ChatNewEmailCover(content: .chat(next.model))
        }
    }
}

private struct ChatNewEmailReturnsKey: EnvironmentKey {
    static let defaultValue: ChatNewEmailReturns? = nil
}

/// Whether the list has a sheet or cover of its own up (Search, a reply, compose, a move or label
/// sheet, a new email). On iPad the detail column beside the list is then behind it, so the screen
/// there takes no new-email request. The list writes it (`listPresentationWriter`); only the detail
/// column reads it (`listPresentationBesideDetail`), so an email opened inside the list's Search
/// sheet, which carries the list's environment, still takes one. Not observed: it is read only as
/// a request arrives, so it never redraws a screen.
@MainActor
final class ListPresentationState {
    var isUp = false
}

private struct ListPresentationWriterKey: EnvironmentKey {
    static let defaultValue: ListPresentationState? = nil
}

private struct ListPresentationBesideDetailKey: EnvironmentKey {
    static let defaultValue: ListPresentationState? = nil
}

extension EnvironmentValues {
    /// Where a new email's chat comes back when its closing save is refused; nil outside the mail root.
    var chatNewEmailReturns: ChatNewEmailReturns? {
        get { self[ChatNewEmailReturnsKey.self] }
        set { self[ChatNewEmailReturnsKey.self] = newValue }
    }

    /// The list's presentation state, given to the list column, which keeps it current.
    var listPresentationWriter: ListPresentationState? {
        get { self[ListPresentationWriterKey.self] }
        set { self[ListPresentationWriterKey.self] = newValue }
    }

    /// The same state, given to the detail column only, whose screens read it.
    var listPresentationBesideDetail: ListPresentationState? {
        get { self[ListPresentationBesideDetailKey.self] }
        set { self[ListPresentationBesideDetailKey.self] = newValue }
    }
}

/// What a `ChatNewEmailCover` shows.
struct ChatNewEmailCoverView: View {
    let cover: ChatNewEmailCover

    var body: some View {
        switch cover.content {
        case .compose(let request, let account):
            ComposeView(
                account: account,
                prefillTo: request?.to,
                prefillCc: request.flatMap { $0.cc.isEmpty ? nil : $0.cc },
                prefillBcc: request.flatMap { $0.bcc.isEmpty ? nil : $0.bcc },
                prefillSubject: request?.subject,
                prefillBody: request?.body
            )
        case .chat(let model):
            NavigationStack { ChatNewThreadView(model: model) }
                // ADR-IOS-030: held as compose holds it (`DraftComposePresenter` does the same for
                // a draft's chat), so another screen's agent compose waits until this cover closes;
                // the chat inside opens its own card (amendment 2026-12-09, ios#1861).
                .modifier(ChatPresenterComposeHold(id: cover.id))
        }
    }
}

private struct ComposeHoldPresentersKey: EnvironmentKey {
    static let defaultValue: [UUID] = []
}

extension EnvironmentValues {
    /// The presenters of a chat this view is inside, outermost first (`ChatPresenterComposeHold`):
    /// a pill here names them as it takes its compose requests (`AgentToolRouter.ComposeHost.presenters`),
    /// so their holds do not hold its own chat's card.
    var composeHoldPresenters: [UUID] {
        get { self[ComposeHoldPresentersKey.self] }
        set { self[ComposeHoldPresentersKey.self] = newValue }
    }
}

/// The ADR-IOS-030 hold of a presenter of a chat (a new email's chat cover, a draft's presenter):
/// while it is up, every other screen's agent compose waits, as behind any compose window. The chat
/// it presents is the screen on top and asks for its own card, so that chat's requests are not held
/// by it: its id goes into the content's `composeHoldPresenters`, which the chat's pill names as it
/// takes (amendment 2026-12-09, ios#1861). The card that chat opens is a compose window and holds
/// everything, that chat's next request included.
struct ChatPresenterComposeHold: ViewModifier {
    let id: UUID
    @Environment(\.composeHoldPresenters) private var outer

    func body(content: Content) -> some View {
        content
            .environment(\.composeHoldPresenters, outer + [id])
            .onAppear { AgentToolRouter.shared.composePresentationDidBegin(presenter: id) }
            .onDisappear { AgentToolRouter.shared.composePresentationDidEnd(presenter: id) }
    }
}
