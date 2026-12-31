/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// Where an email the assistant names (`.emailPillTapped`) shows when the app's navigation doesn't push
/// it: over the screen in front, when that is Search, an email's card, an email the inbox's own chat
/// opened (ios#2432) or an email opened this way (ios#2406), and in the open conversation that lists it
/// already (ios#2409). A template the assistant names (`.templatePillOpenTapped`) opens over that screen too (ios#2434).
///
/// `MailNavigationView` asks it before it pushes, and the open panels ask it whether to stay open. All
/// of them hear the same signal in no fixed order, so opening changes no answer within that turn: the
/// new screen joins only as it appears.
@MainActor
final class NamedEmailInFront {
    static let shared = NamedEmailInFront()
    static let backId = "namedEmailBack"
    /// In `.emailPillTapped`: tapped in the pill's own popover, which closes with the tap.
    static let inPopoverKey = "inPopover"

    enum Named {
        case email(String)
        /// A saved draft, by its row in Drafts: it opens in its compose.
        case draft(MessageHeader)
        /// A template: its sheet, as over the inbox.
        case template(String)

        fileprivate var isTemplate: Bool { if case .template = self { true } else { false } }

        /// Says it again, as the tap did.
        fileprivate func post() {
            switch self {
            case .email(let id): NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": id])
            case .draft(let header): NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": header.id])
            case .template(let id): NotificationCenter.default.post(name: .templatePillOpenTapped, object: nil, userInfo: ["templateId": id])
            }
        }
    }

    /// The last one is in front: a page of the navigation first, then the sheets and covers, oldest first.
    private var screens: [(id: UUID, open: (Named) -> Void)] = []
    /// Oldest first.
    private var conversations: [OpenConversation.Listed] = []

    /// Whether a named email or template opens over the screen in front. Not while a compose or a new email
    /// is up or on its way up: it then opens behind it, as before.
    var takesEmail: Bool {
        !screens.isEmpty && !ChatNewEmailCover.composeOrPreviewIsUp && !AgentToolRouter.shared.composeAwaitingAppear
    }

    /// Opens it over the screen in front. False: the navigation opens it.
    func open(_ named: Named) -> Bool {
        guard takesEmail, let front = screens.last else { return false }
        front.open(named)
        return true
    }

    /// Shows the email in an open conversation that lists it: the one in front, else one further down
    /// the navigation, and the pages opened over that one close as with Back. False: none, or
    /// something is presented over them, other than the popover the tap came from.
    func showInOpenConversation(_ messageId: String, tappedInPopover: Bool) -> Bool {
        conversations.removeAll { $0.conversation == nil }
        let listing = conversations.compactMap(\.conversation).filter { $0.lists(messageId) && $0.presentedOver.isInSight(underPopover: tappedInPopover) }
        guard let found = listing.last(where: \.isOnScreen) ?? listing.last(where: { $0.slot?.comeBack() == true }) else { return false }
        found.asked = .init(emailId: messageId)
        return true
    }

    fileprivate func opened(_ conversation: OpenConversation) {
        guard !conversations.contains(where: { $0.conversation === conversation }) else { return }
        conversations.append(.init(conversation: conversation))
    }

    /// `inNavigation`: a page of the navigation. It is under every sheet and cover, also when it appears after them.
    fileprivate func appeared(_ id: UUID, inNavigation: Bool, open: @escaping (Named) -> Void) {
        guard !screens.contains(where: { $0.id == id }) else { return }
        screens.insert((id, open), at: inNavigation ? 0 : screens.endIndex)
    }

    fileprivate func disappeared(_ id: UUID) {
        screens.removeAll { $0.id == id }
    }

    #if DEBUG
    /// Test-only: the screen in front is told that it disappeared, while it stays (ADR-IOS-054).
    func frontScreenDisappearedForTesting() {
        if let front = screens.last { disappeared(front.id) }
    }
    #endif
}

/// An open conversation, for as long as its screen lives.
@MainActor @Observable
private final class OpenConversation {
    struct Listed { weak var conversation: OpenConversation? }
    /// The email to show. Named twice, it is asked twice.
    struct Asked: Equatable {
        let id = UUID()
        let emailId: String
    }

    fileprivate(set) var asked: Asked?
    @ObservationIgnored let presentedOver = PresentedOverScreen()
    @ObservationIgnored weak var viewModel: MessageDetailViewModel?
    @ObservationIgnored var slot: ChatNavigationSlot?
    @ObservationIgnored var appeared = false

    var isOnScreen: Bool { slot?.shows ?? appeared }

    func lists(_ messageId: String) -> Bool { viewModel?.chatRows.contains { $0.id == messageId } == true }
}

extension EnvironmentValues {
    /// A named email or template is up over this screen (`NamedEmailHost`). Each email screen counts it with the
    /// sheets and covers it presents itself.
    @Entry var namedEmailIsUp = false
}

extension View {
    /// Shows an email or a template the assistant names over this screen while it is in front (`NamedEmailInFront`).
    /// A cover, for a template a sheet, never a page of the screen's own: the screen under it neither closes nor saves.
    /// `inNavigation`: the screen is a page of the navigation, not a sheet or a cover.
    func showsNamedEmails(inNavigation: Bool = false) -> some View {
        modifier(NamedEmailHost(inNavigation: inNavigation))
    }

    /// This screen shows the conversation of `viewModel`: `show` leads to one of its emails when the
    /// assistant names it (`NamedEmailInFront.showInOpenConversation`).
    func showsNamedEmails(of viewModel: MessageDetailViewModel, slot: ChatNavigationSlot?, isOnScreen: Bool,
                          show: @escaping (String) -> Void) -> some View {
        modifier(NamedEmailConversation(viewModel: viewModel, slot: slot, isOnScreen: isOnScreen, show: show))
    }
}

private struct NamedEmailConversation: ViewModifier {
    let viewModel: MessageDetailViewModel
    let slot: ChatNavigationSlot?
    let isOnScreen: Bool
    let show: (String) -> Void
    @State private var conversation = OpenConversation()

    private struct Key: Equatable {
        let viewModel: ObjectIdentifier
        let opens: Set<String>?
        let isOnScreen: Bool
    }

    func body(content: Content) -> some View {
        content
            .background(PresentedOverScreenAnchor(presentedOver: conversation.presentedOver))
            .onChange(of: Key(viewModel: ObjectIdentifier(viewModel), opens: slot?.opens, isOnScreen: isOnScreen), initial: true) {
                conversation.viewModel = viewModel
                conversation.slot = slot
                conversation.appeared = isOnScreen
                NamedEmailInFront.shared.opened(conversation)
            }
            .onChange(of: conversation.asked) { _, asked in
                if let asked { show(asked.emailId) }
            }
    }
}

private struct NamedEmailHost: ViewModifier {
    let inNavigation: Bool

    private struct Shown: Identifiable {
        let id = UUID()
        let named: NamedEmailInFront.Named
    }

    @State private var id = UUID()
    @State private var shown: Shown?
    @State private var presentedOver = PresentedOverScreen()
    /// Named while something else was up over this screen (a question, a picker): named again once that has gone.
    @State private var waiting: NamedEmailInFront.Named?
    @State private var accountLineTaps = 0
    @Environment(\.accountLineTaps) private var accountLineTapsBelow

    func body(content: Content) -> some View {
        content
            .background(PresentedOverScreenAnchor(presentedOver: presentedOver))
            // Before the cover: the named email itself is told by its own host.
            .environment(\.namedEmailIsUp, shown != nil)
            .fullScreenCover(item: shown(asSheet: false)) { shown in
                Group {
                    switch shown.named {
                    case .email(let id): NamedEmailScreen(messageId: id)
                    case .draft(let header): DraftComposePresenter(source: .header(header))
                    case .template: EmptyView()
                    }
                }
                .environment(\.accountLineTaps, $accountLineTaps)
            }
            .sheet(item: shown(asSheet: true)) { shown in
                if case .template(let id) = shown.named { TemplateSheet(templateId: id) { self.shown = nil } }
            }
            // TabMail Account would open behind the cover. A draft has closed itself by then.
            .onChange(of: accountLineTaps) {
                shown = nil
                AccountLine.tapped(in: accountLineTapsBelow)
            }
            .onChange(of: presentedOver.goneCount) { _, _ in
                guard let named = waiting else { return }
                waiting = nil
                // A compose card may have waited for the same screen: it is taken in this turn, and UIKit
                // refuses a second one beside it.
                Task { @MainActor in named.post() }
            }
            .onAppear { NamedEmailInFront.shared.appeared(id, inNavigation: inNavigation) { open($0) } }
            .onDisappear { NamedEmailInFront.shared.disappeared(id) }
    }

    private func open(_ named: NamedEmailInFront.Named) {
        guard presentedOver.isClearOrTells() else { return waiting = named }
        waiting = nil
        shown = Shown(named: named)
    }

    /// `shown` where it is of this kind. One state for both, so an email and a template named together never
    /// come up side by side.
    private func shown(asSheet: Bool) -> Binding<Shown?> {
        Binding(
            get: { shown?.named.isTemplate == asSheet ? shown : nil },
            set: { if $0 == nil, shown?.named.isTemplate == asSheet { shown = nil } })
    }
}

/// An email the assistant named, over the screen it was named on. Back leads there.
private struct NamedEmailScreen: View {
    let messageId: String
    /// This screen's own id among the chat modals: its chat can hold a bubble's Undo.
    @State private var modalId = UUID()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PushedMessageDestination(messageId: messageId)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        // As a new email's own Back (`ChatNewThreadView`).
                        Button { dismiss() } label: { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("Back")
                            .accessibilityIdentifier(NamedEmailInFront.backId)
                    }
                }
        }
        // The navigation's slot says nothing about a cover: the email goes by its own appearance.
        .environment(\.chatNavigationSlot, nil)
        .undoOutcomesPresented(by: modalId)
        .showsNamedEmails()
    }
}

/// A template the assistant named, as its own sheet. Done leads back to the screen under it.
struct TemplateSheet: View {
    let templateId: String
    let done: () -> Void

    var body: some View {
        NavigationStack {
            TemplateDetailView(templateId: templateId)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        TutorialSheetDoneButton(action: done)
                    }
                }
        }
    }
}
