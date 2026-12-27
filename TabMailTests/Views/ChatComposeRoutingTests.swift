/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-053 Phase 2: where the agent's compose card opens, and to whom, with the chat open over
/// another screen.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. With the chat pushed over the inbox, or over the email screen of the same email, a reply
///     asked for in the chat's reply field with only David chosen opens a card to David alone, with
///     no Cc and no Bcc; with nobody chosen, a Reply All to everyone. The screen under the chat,
///     whose own cards are Reply All, never takes the chat's request.
///  2. A request whose chat is not showing opens nothing on the screen under it, and opens as asked
///     when the chat shows again, once: closing the chat and showing it again opens no second card.
///  3. With the TabMail panel closed, the field's words are the user's own message, written into
///     the reply's email, never a turn for the agent (ADR-IOS-114 decision 10, amended 2026-11-26):
///     no chat request, no agent bubble, the card carries the email written with the words as its
///     text version, and the sheet stays closed after it.
///     A compose that fails opens nothing and leaves the words in the field.
///  4. A screen's pill takes its requests only while the screen is on screen: the inbox's request
///     waits while the chat is pushed over the inbox (whose pill stays mounted under it), and opens
///     when the inbox shows again.
///  5. The inbox's and the email screen's own pills stamp their requests with their own screen, and
///     the card opens there.
///  6. A chat whose own sheet is up takes no card until the sheet closes, then opens it once; a chat
///     shown again takes a request asked under its thread's other account's key.
///  7. (Deleted 2026-11-25: a field reply recovered from the email screen's pill. The closed
///     field's Send is no agent turn, so there is nothing to recover; a failed compose keeps the
///     words in the field, case 3.)
///  8. A field reply narrowed in Reply to opens to the people chosen even when a Reply All draft is
///     saved for that email, and leaves that draft as it was; the open card holds a draft of its own.
///  9. The inbox takes its cards as its navigation says it shows (no email pushed over it), not as
///     its pill's appearance says, takes none while one of its own sheets is up, and takes a card
///     already waiting when it is entered again.
/// 10. A new email asked in the chat view or on the email screen opens from the account bound when
///     its turn started (in the chat, the account of the email it was opened on); one whose bound
///     account is gone ends plainly and holds no card.
/// 11. A turn cut off on one screen and resumed from another keeps the screen that asked, and its
///     bound account, also when the resume is cut off again.
/// 12. A chat opened by the iPhone list's selection alone (the collapsed split view, which sends it
///     a disappear right after it appears) is on screen: its field's card opens, and it takes a
///     contact pill's new email (ADR-IOS-054). So does the email screen with the chat view off, and
///     a chat under a screen pushed over it takes nothing until the push pops.
///
/// Each case mounts the real screens in a window: a NavigationStack with the inbox (or the email
/// screen) at its root and the chat pushed over it, both mounted as in the app (case 5 mounts the
/// root screen alone). The requests go to a fake backend that answers the field's compose with
/// a written email, and asks a chat turn for `email_reply` on the email the request names, answering
/// "Done" once the tool has returned. The user picks who gets the
/// reply in Reply to and taps the field's Send (or the open pill's Send) for real; the reply's
/// request is held behind a compose already on screen, checked, then let through, and the
/// recipients of the card that opens are read from its fields.
///
/// Cases 1 to 3 use only the router's test hooks (`composePresentationDidBegin/End`,
/// `composeQueueDepth`, `firstQueuedRequestForTesting`), never its handoff, so apart from case 1's
/// origin check they also ran on the code before the fix. There, case 2 failed every time: the screen under the chat was the only one
/// left to take the request, and opened a Reply All card. Cases 1 and 3 failed whenever the screen
/// under the chat took the request before the chat did, which SwiftUI's update order decided.
/// Cases 4 to 11 read the request's `ComposeOrigin` and the router's queue, which that code did not
/// have. Over the inbox, the inbox's pushed-email binding follows the pushed chat, as the app's
/// navigation does. A case that must show nothing opened for a request asks the screen in question for a card
/// of its own and waits for that card: once it opens, that screen has looked at the queue with the
/// request in it and passed it over.
@Suite("Where the agent's compose card opens", .serialized, .processGlobalState)
@MainActor
struct ChatComposeRoutingTests {
    private static let account = "acc-compose-routing"
    private static let otherAccount = "acc-compose-routing-other"
    private static let me = "me@example.com"
    private static let other = "other@example.com"
    /// Who a screen's own card goes to (`openOwnCard`).
    private static let ownCardAddress = "pat@example.com"

    /// The chat's email: from Alex to the user and David, Cc Sam. One per case, so no case meets
    /// another's chat.
    private static func groupEmail(_ tag: String, inReplyTo: String? = nil) -> MessageHeader {
        var header = MessageHeader(
            messageId: "routing-\(tag)", subject: "Plans", from: "Alex Doe <alex@example.com>",
            fromAddress: "alex@example.com", to: "\(me), david@example.com",
            date: Date().addingTimeInterval(-600), snippet: "Tuesday works.",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.cc = "sam@example.com"
        header.rfc822MessageId = "<routing-\(tag)@example.com>"
        header.inReplyTo = inReplyTo
        header.headerComplete = true
        header.isRead = true
        return header
    }

    /// An earlier email of the same thread in the user's other account, which the chat's email
    /// answers: the thread's chat then reads two keys (ADR-IOS-114).
    private static func earlierEmail(_ tag: String) -> MessageHeader {
        var header = MessageHeader(
            messageId: "routing-earlier-\(tag)", subject: "Plans", from: "Alex Doe <alex@example.com>",
            fromAddress: "alex@example.com", to: other,
            date: Date().addingTimeInterval(-7200), snippet: "Shall we meet?",
            folderId: MessageIdentity.folderId(accountId: otherAccount, folderPath: "INBOX"),
            accountId: otherAccount, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = earlierMessageId(tag)
        header.computedThreadId = "routing-earlier-thread-\(tag)"
        header.headerComplete = true
        header.isRead = true
        return header
    }

    private static func earlierMessageId(_ tag: String) -> String { "routing-earlier-\(tag)@example.com" }

    /// The screen the chat is pushed over.
    enum Root: String, CaseIterable, Sendable {
        case inbox
        case email
    }

    /// The fake backend: the compose a closed field's Send runs (`system_prompt_compose_text`)
    /// is answered with `composed`; a chat request with no saved state asks for `email_reply` on the
    /// email it names (unless `asksForReply` is false), or on the email set with `reply(to:)` for a
    /// request that names none (the inbox's chat), or for `email_compose` of a new email with
    /// `asksForNewEmail`; one carrying the tool's result is answered "Done". With `failsFirst`, the
    /// first `failures` requests fail that way. The field's compose writes `composedSubject` as the
    /// subject, as a new email's does (a reply's keeps its own).
    final class Backend: @unchecked Sendable {
        let http = FakeHTTP.Scenario()
        final class Record: Sendable {
            let bodies = Mutex<[String]>([])
            let emailNumber = Mutex<Int?>(nil)
            let newEmailAsks = Mutex(0)
        }
        private let record = Record()

        static let newEmailTo = "sam@example.com"
        /// The email the field's compose writes, with its text version and alternative.
        static let composed = ReplyResult(
            body: "Hi,\n\nFriday works for us.\n\nMe", textMessage: "Friday works for us.", changeCommand: "suggest Monday")
        static let fieldComposePrompt = "system_prompt_compose_text"

        /// `holdsChatTurns`: each turn for the agent (not the field's compose) is answered only once
        /// the test signals it, so the test can act while the agent works.
        /// With `replyRequest`, the agent's `email_reply` carries that compose request instead of a
        /// body, so the reply tool asks the model for the draft (`edit_reply`), answered with
        /// `composed`.
        init(asksForReply: Bool = true, asksForNewEmail: Bool = false,
             failsFirst: ChatReplyRecoveryTests.Failure? = nil, failures: Int = 1, firstFailure: Int = 1,
             composedSubject: String = "", newEmailAsks: Int = .max, holdsChatTurns: DispatchSemaphore? = nil,
             replyRequest: String? = nil) {
            http.register(path: "/completions/chat", method: "POST") { [record] request in
                let body = String(decoding: request.body ?? Data(), as: UTF8.self)
                let count = record.bodies.withLock { bodies in
                    bodies.append(body)
                    return bodies.count
                }
                // Requests `firstFailure` up to `firstFailure + failures - 1`, counted from 1, fail.
                if count >= firstFailure, count < firstFailure + failures, let failsFirst {
                    switch failsFirst {
                    case .connectionLost: return .transportError(.networkConnectionLost)
                    case .serverError: return .status(500)
                    }
                }
                let final: [String: Any]
                if body.contains(Backend.fieldComposePrompt) || Backend.vars(of: body)?["mode"] as? String == "edit_reply" {
                    final = ["assistant": ComposeEditJSON.make(
                        response: "Done.", subject: composedSubject, body: Backend.composed.body,
                        textMessage: Backend.composed.textMessage ?? "", changeCommand: Backend.composed.changeCommand ?? "")]
                } else if body.contains("conversation_state") || !asksForReply {
                    final = ["assistant": "Done"]
                } else if asksForNewEmail, record.newEmailAsks.withLock({ asked in asked += 1; return asked > newEmailAsks }) {
                    // The question asked for a new email `newEmailAsks` times already; later ones are answered.
                    final = ["assistant": "Done"]
                } else if asksForNewEmail {
                    let arguments: [String: Any] = ["to": [Backend.newEmailTo], "subject": "Lunch", "body": "Lunch on Friday?"]
                    let argumentsText = String(decoding: try! JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
                    final = [
                        "assistant": "",
                        "tool_calls": [["id": "tc-compose", "function": ["name": "email_compose", "arguments": argumentsText]]],
                        "conversation_state": ["harmony_messages": [], "current_round": 1],
                    ]
                } else {
                    let number = ChatReplyRecoveryTests.Backend.emailNumber(in: body)
                        ?? record.emailNumber.withLock { $0 } ?? 0
                    let arguments: [String: Any] = replyRequest.map { ["unique_id": number, "request": $0] }
                        ?? ["unique_id": number, "body": "Friday works"]
                    let argumentsText = String(decoding: try! JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
                    final = [
                        "assistant": "",
                        "tool_calls": [["id": "tc-reply", "function": ["name": "email_reply", "arguments": argumentsText]]],
                        "conversation_state": ["harmony_messages": [], "current_round": 1],
                    ]
                }
                let text = String(decoding: try! JSONSerialization.data(withJSONObject: final), as: UTF8.self)
                let answer = FakeHTTP.CannedResponse.bytes(Data("event: final\ndata: \(text)\n\n".utf8), contentType: "text/event-stream")
                if let holdsChatTurns, !body.contains(Backend.fieldComposePrompt) {
                    return .parked { holdsChatTurns.wait(); return answer }
                }
                return answer
            }
        }

        var service: AIService {
            AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        }

        var bodies: [String] { record.bodies.withLock { $0 } }
        /// The prompt variables of a request, as the backend reads them (its first message).
        static func vars(of body: String) -> [String: Any]? {
            let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            return (json?["messages"] as? [[String: Any]])?.first
        }
        /// The reply tool's compose edits (`edit_reply`), by their prompt variables.
        var replyEdits: [[String: Any]] { bodies.compactMap { Backend.vars(of: $0) }.filter { $0["mode"] as? String == "edit_reply" } }
        /// The requests that were chat turns for the agent, not the field's compose.
        var chatTurns: [String] { bodies.filter { !$0.contains(Backend.fieldComposePrompt) } }

        /// The email, by its number in the chat, a request that names none asks to reply to.
        func reply(to number: Int) {
            record.emailNumber.withLock { $0 = number }
        }
    }

    /// Whether the chat is pushed over the root screen, and what the inbox's navigation says.
    @MainActor @Observable
    final class Route {
        var chatShown = false
        /// What the inbox's navigation (its pushed-email binding) says: an email pushed over it
        /// or not. Nil: whatever `chatShown` shows, as in the app. A case sets it to make the
        /// inbox's navigation and its pill's appearance disagree, as the collapsed split view's
        /// appearance callbacks do (ADR-IOS-054).
        var inboxNavigationSaysPushed: Bool?
        var inboxSaysPushed: Bool { inboxNavigationSaysPushed ?? chatShown }
        /// The email selected in the inbox's list (`selectedMessageId`): in the collapsed split view
        /// it shows over the inbox, in the expanded one beside it.
        var inboxSelected: String?
        /// The split view is expanded, so an opened email shows beside the inbox
        /// (`InboxView.emailsOpenBeside`); the phone turning flips it.
        var inboxEmailsOpenBeside = false
        /// The account page is pushed on the inbox's navigation (`InboxView.accountPushed`).
        var inboxAccountPushed = false
        /// The email the pushed chat is opened on; nil: the root's email. The chat shows its
        /// thread's newest email either way, and binds a new email's From to the email it opened on.
        var chatOpenedOn: String?
    }

    /// The root screen with the chat pushed over it while `route.chatShown`.
    private struct Stack<Content: View>: View {
        @Bindable var route: Route
        let chatId: String
        let root: Content

        var body: some View {
            let _ = route.chatShown
            NavigationStack {
                root.navigationDestination(isPresented: $route.chatShown) {
                    ChatThreadView(messageId: route.chatOpenedOn ?? chatId)
                }
            }
        }
    }

    /// The inbox as `MailNavigationView` builds it: its layout read from `route` on every update.
    private struct InboxRoot: View {
        @Bindable var route: Route
        let folder: Folder
        let selected: Binding<String?>
        let pushed: Binding<String?>

        var body: some View {
            InboxView(title: "Inbox", folders: [folder], selection: .unified(.inbox),
                      selectedMessageId: selected, pushedMessageId: pushed, emailsOpenBeside: route.inboxEmailsOpenBeside,
                      accountPushed: route.inboxAccountPushed)
        }
    }

    /// The mounted screens.
    @MainActor
    struct Screens {
        let controller: UIHostingController<AnyView>
        let route: Route
        let email: MessageHeader
        /// The key of the email's thread, as stored: the chat of the email screen and the chat view.
        let threadKey: String
        /// The thread's earlier email in the other account (`withScreens(earlier: true)`).
        let earlier: MessageHeader?
        /// The store the screens and their cards read the app's accounts from.
        let navigationStore: NavigationStore
        /// The collapsed split view's state, for screens mounted `bySelection`.
        let selectionOpen: SelectionOpenModel
        var view: UIView { controller.view }

        /// Every view controller presented over the screens, bottom first.
        var presented: [UIViewController] {
            var chain: [UIViewController] = []
            var next = controller.presentedViewController
            while let current = next {
                chain.append(current)
                next = current.presentedViewController
            }
            return chain
        }
    }

    /// Mounts `root` with the chat on `groupEmail(tag)` pushed over it (unless `chat` is false), its
    /// requests going to `backend`, and runs `body`. With `earlier`, the thread also has
    /// `earlierEmail(tag)` in the user's other account. `waiting` is queued before the screens
    /// mount, as a request whose screen is entered again; the root's pill is then not awaited,
    /// since the card can cover it at once. `emailsOpenBeside` mounts the inbox as the expanded
    /// split view does, where an opened email shows beside it. `inboxOpened` mounts the inbox with
    /// the email already selected and pushed, so no take the inbox's pill works out, the one as it
    /// first appears included, ever sees the inbox shown while that holds. `bySelection` mounts
    /// the collapsed split view instead (`SelectionOpenSplitHost`, `root` unused) and opens the
    /// chat by its list's selection alone, as the iPhone's inbox does; with `chatView` false the
    /// selection opens the email screen instead.
    private func withScreens(
        _ root: Root, _ backend: Backend, tag: String, chat: Bool = true, earlier: Bool = false,
        waiting: AgentToolRouter.ComposeRequest? = nil, emailsOpenBeside: Bool = false, inboxOpened: Bool = false,
        bySelection: Bool = false, chatView: Bool = true,
        _ body: @MainActor (Screens) async throws -> Void
    ) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        let router = AgentToolRouter.shared
        router.resetComposeQueueForTesting()
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            ChatPillState.shared.removeAllSessions()
            backend.http.close()
            router.resetComposeQueueForTesting()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: chatView)
        var account = Account(emailAddress: Self.me, displayName: "Me", provider: .gmail)
        account.id = Self.account
        let accountRow = account
        let earlierEmail: MessageHeader? = earlier ? Self.earlierEmail(tag) : nil
        let otherRow: Account? = earlier ? {
            var other = Account(emailAddress: Self.other, displayName: "Other", provider: .gmail)
            other.id = Self.otherAccount
            return other
        }() : nil
        let otherInbox: Folder? = earlier ? Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.otherAccount) : nil
        let email = Self.groupEmail(tag, inReplyTo: earlier ? Self.earlierMessageId(tag) : nil)
        let inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.account)
        try await pool.write { db in
            try accountRow.insert(db)
            try inbox.insert(db)
            if let otherRow, let otherInbox {
                try otherRow.insert(db)
                try otherInbox.insert(db)
            }
            if let earlierEmail { try earlierEmail.insert(db) }
            try email.insert(db)
        }
        let accountId = Self.account
        let storedFolder = try await pool.read { db in
            try Folder.filter(Column("accountId") == accountId && Column("role") == FolderRole.inbox.rawValue).fetchOne(db)
        }
        let folder = try #require(storedFolder, "control: the inbox folder is stored")
        let storedEmail = try await pool.read { db in try MessageHeader.fetchOne(db, key: email.id) }
        let stored = try #require(storedEmail, "control: the email is stored")
        let threadKey = ChatThreadKey.key(for: stored)

        if let waiting { router.enqueueCompose(waiting) }
        let route = Route()
        let chatId = email.id
        let selectionOpen = SelectionOpenModel()
        let rootView: AnyView
        switch root {
        case _ where bySelection:
            rootView = AnyView(SelectionOpenSplitHost(model: selectionOpen, rows: [chatId]))
        case .inbox:
            // The inbox's pushed-email binding says the chat is pushed over it, as the app's
            // navigation does when it pushes an email's chat (`pushedMessageId`).
            let pushed = Binding<String?>(
                get: { route.inboxSaysPushed ? chatId : nil },
                set: { route.chatShown = $0 != nil })
            let selected = Binding<String?>(get: { route.inboxSelected }, set: { route.inboxSelected = $0 })
            route.inboxEmailsOpenBeside = emailsOpenBeside
            if inboxOpened {
                route.inboxSelected = chatId
                route.inboxNavigationSaysPushed = true
            }
            rootView = AnyView(Stack(route: route, chatId: chatId, root: InboxRoot(
                route: route, folder: folder, selected: selected, pushed: pushed)))
        case .email:
            rootView = AnyView(Stack(route: route, chatId: chatId, root: MessageDetailView(messageId: chatId)))
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let navigationStore = NavigationStore()
        navigationStore.accounts = [accountRow] + (otherRow.map { [$0] } ?? [])
        let controller = UIHostingController(rootView: AnyView(
            rootView
                .environment(navigationStore)
                .environment(\.hasTabMailSession, true)))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        // The registry's tools keep the database they were made with, which is an earlier test's
        // once one has run; the agent's email_reply reads this database, and its email_compose picks
        // the new email's account from this database's accounts (`EmailComposeTool.sendingAccount`).
        let registry = ToolRegistry.shared
        await registry.ensureDefaultToolsRegistered()
        let registeredReply = await registry.tool(named: "email_reply")
        let registeredCompose = await registry.tool(named: "email_compose")
        await registry.register(EmailReplyTool(context: ToolContext(db: pool, translator: ChatIdTranslator.shared)))
        await registry.register(EmailComposeTool(context: ToolContext(db: pool, translator: ChatIdTranslator.shared)))
        // A card left open keeps its turn going: closing cancels it, and clears the working mark a
        // cancelled turn leaves.
        func close() async throws {
            ChatPillState.shared.removeAllSessions()
            ActiveAgentTracker.shared.clearWorking(ChatThreadKey.key(for: email))
            ActiveAgentTracker.shared.clearWorking(threadKey)
            ActiveAgentTracker.shared.clearWorking("inbox")
            window.isHidden = true
            window.rootViewController = nil
            try await Self.waitUntil { router.composePresentationCount == 0 }
            try await Task.sleep(for: .milliseconds(300))
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            if let registeredReply { await registry.register(registeredReply) }
            if let registeredCompose { await registry.register(registeredCompose) }
        }
        let screens = Screens(controller: controller, route: route, email: email, threadKey: threadKey, earlier: earlierEmail,
                              navigationStore: navigationStore, selectionOpen: selectionOpen)
        do {
            // The root screen shows first, with its pill, then the chat is pushed over it.
            if bySelection {
                try await Task.sleep(for: .milliseconds(300))
                selectionOpen.selected = chatId
                if chatView {
                    try await Self.waitForChat(in: screens)
                } else {
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatPill") }
                    try await Task.sleep(for: .milliseconds(300))
                }
                // The phone's collapsed split view sends the open a disappear right after it appears,
                // and nothing after; hosted, it sends none by itself, so the screen's own handler runs it here.
                SelectionOpenSplitHost.sendSpuriousDisappear()
                try await Task.sleep(for: .milliseconds(300))
                // The case's premise: the open stays selected after its disappear.
                #expect(selectionOpen.selected == chatId, "control: the open is still the selected one")
            } else if waiting == nil {
                try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatPill") }
                // The pill's take as it first appears can run after the pill is in the accessibility
                // tree, with the root as it first showed. Settled here, so a case's first change and
                // request come after it, as a request over the network does.
                try await Task.sleep(for: .milliseconds(300))
            }
            if chat, !bySelection {
                route.chatShown = true
                try await Self.waitForChat(in: screens)
            }
            try await body(screens)
        } catch {
            try? await close()
            throw error
        }
        try await close()
    }

    /// Waits for the pushed chat's header and reply field, and for the slide's end: until then the
    /// screen under the chat is still on screen, and takes the request it asked for.
    private static func waitForChat(in screens: Screens) async throws {
        try await waitUntil { namesButton(in: screens.view) != nil }
        #expect(namesButton(in: screens.view) != nil, "control: the chat shows its header: \(HostedAccessibility.labels(in: screens.view).prefix(12))")
        try await waitUntil { type("", in: screens.view) }
        #expect(type("", in: screens.view), "control: the chat shows its reply field")
        try await waitUntil { coveredScreensAreGone(in: screens) }
        #expect(coveredScreensAreGone(in: screens), "control: the chat has slid in, over a screen that is gone")
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Whether every screen under the pushed one has left the window, as at the end of the slide.
    private static func coveredScreensAreGone(in screens: Screens) -> Bool {
        guard let stack = navigation(in: screens.controller), stack.viewControllers.count > 1 else { return false }
        return stack.viewControllers.dropLast().allSatisfy { $0.viewIfLoaded?.window == nil }
    }

    private static func navigation(in controller: UIViewController) -> UINavigationController? {
        (controller as? UINavigationController) ?? controller.children.lazy.compactMap { navigation(in: $0) }.first
    }

    /// The header's names, which open Reply to.
    private static func namesButton(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first { $0.accessibilityHint == "Changes who gets your reply" }
    }

    /// Toggles `addresses` in the Reply to sheet, as the user does, then Done.
    private static func toggle(_ addresses: [String], in screens: Screens) async throws {
        let names = try #require(namesButton(in: screens.view))
        #expect(names.accessibilityActivate(), "control: the header's names open Reply to")
        try await waitUntil { !screens.presented.isEmpty }
        let sheet = try #require(screens.presented.last?.view, "control: Reply to is open")
        try await waitUntil { row(addresses[0], in: sheet) != nil }
        for address in addresses {
            let person = try #require(row(address, in: sheet), "control: Reply to lists \(address): \(HostedAccessibility.labels(in: sheet))")
            #expect(person.accessibilityActivate(), "control: \(address) is toggled")
            try await Task.sleep(for: .milliseconds(200))
        }
        let done = try #require(HostedAccessibility.elements(under: sheet).first { $0.accessibilityLabel == "Done" },
                                "control: Reply to has Done: \(HostedAccessibility.labels(in: sheet))")
        #expect(done.accessibilityActivate(), "control: Done")
        try await waitUntil { screens.presented.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
    }

    private static func row(_ address: String, in sheet: UIView) -> NSObject? {
        HostedAccessibility.elements(under: sheet).first { ($0.accessibilityLabel ?? "").contains(address) }
    }

    /// The "Replying only to" line above the field, if shown.
    private static func replyingOnlyTo(in view: UIView) -> String? {
        HostedAccessibility.labels(in: view).first { $0.hasPrefix("Replying only to") }
    }

    /// Types `words` into the field, as UIKit reports an edit.
    private static func type(_ words: String, in view: UIView) -> Bool {
        ThreadChatTests.type(words, in: view)
    }

    /// Asks for a reply in the field (its compose) or in the open pill's input (the agent), its
    /// card held behind a compose already on screen, and returns the request as it was queued.
    private static func askHeld(in screens: Screens, backend: Backend) async throws -> AgentToolRouter.ComposeRequest {
        let router = AgentToolRouter.shared
        // A compose on screen holds the agent's request in the queue (ADR-IOS-030).
        router.composePresentationDidBegin()
        // After an earlier Send in the same test the field's input is back only at the next redraw.
        try await waitUntil { type("Tell them Friday works", in: screens.view) }
        #expect(type("Tell them Friday works", in: screens.view), "control: the field takes words")
        try await Task.sleep(for: .milliseconds(300))
        #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                "control: the field's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
        try await waitUntil { router.composeQueueDepth == 1 }
        #expect(router.composeQueueDepth == 1, "control: a reply was asked for: \(backend.bodies.map { $0.suffix(400) })")
        return try #require(router.firstQueuedRequestForTesting, "control: the reply request waits behind the compose on screen")
    }

    /// Runs `body` with nothing presented over a pill as it opens: no one-time dictation prompt, no
    /// dictation starting by itself, no tip; and with AI available, so the open pill has its input.
    /// Puts every setting back.
    private static func withOpenablePill(_ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let savedPrompt = defaults.object(forKey: ChatPillState.dictationPromptShownKey)
        let savedAuto = defaults.object(forKey: ChatPillState.autoDictationKey)
        let savedTips = OnboardingTipGate.onboardingComplete
        let gate = AISubscriptionGate.shared
        let gateWasActive = gate.isActive
        defer {
            defaults.set(savedPrompt, forKey: ChatPillState.dictationPromptShownKey)
            defaults.set(savedAuto, forKey: ChatPillState.autoDictationKey)
            OnboardingTipGate.onboardingComplete = savedTips
            if gateWasActive { gate.openGate() } else { gate.closeGate() }
        }
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        defaults.set(false, forKey: ChatPillState.autoDictationKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()
        try await body()
    }

    /// Opens the root screen's own pill, as the user taps it.
    private static func openPill(in screens: Screens) async throws {
        #expect(HostedAccessibility.activate("chatPill", in: screens.view),
                "control: the screen shows its pill: \(HostedAccessibility.identifiers(in: screens.view))")
        try await waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
        #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                "control: the pill opened: \(HostedAccessibility.identifiers(in: screens.view))")
        try await Task.sleep(for: .milliseconds(600))
    }

    /// The recipients by field ("to", "cc", "bcc") of the compose card open over the screens, empty
    /// when none is open.
    private static func card(in screens: Screens) -> [String: String] {
        for presented in screens.presented {
            let found = composeRecipients(presented.view)
            if !found.isEmpty { return found }
        }
        return [:]
    }

    /// Waits for a compose card whose `fields` all show addresses, and returns its recipients. A
    /// check that reads a field passes it here: the card's rows join the accessibility tree one by
    /// one, so a Cc row can still be missing once To has its addresses (#1498).
    private static func openedCard(in screens: Screens, showing fields: [String] = ["to"]) async throws -> [String: String] {
        var found: [String: String] = [:]
        try await waitUntil {
            found = card(in: screens)
            return fields.allSatisfy { found[$0]?.isEmpty == false }
        }
        return found
    }

    /// The compose's addresses by field ("to", "cc", "bcc"), as its recipient fields name them.
    private static func composeRecipients(_ view: UIView?) -> [String: String] {
        guard let view else { return [:] }
        var found: [String: String] = [:]
        for element in HostedAccessibility.elements(under: view) {
            guard let identifier = HostedAccessibility.identifier(of: element),
                  identifier.hasPrefix("recipientInput-") else { continue }
            found[String(identifier.dropFirst("recipientInput-".count))] = element.accessibilityLabel ?? ""
        }
        return found
    }

    private static func addresses(_ field: String?) -> Set<String> {
        Set((field ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// The origin of a turn sent from the root screen's own pill.
    private static func rootOrigin(_ root: Root, _ screens: Screens) -> ComposeOrigin {
        switch root {
        case .inbox: ComposeOrigin(sessionKey: "inbox", screen: .inbox)
        case .email: ComposeOrigin(sessionKey: screens.threadKey, screen: .email, fromAccountId: account)
        }
    }

    /// The origin of a new email the root screen's pill asks for. A new email always carries the
    /// account it is sent from: the tool binds it as it signs the body.
    private static func rootNewEmailOrigin(_ root: Root, _ screens: Screens) -> ComposeOrigin {
        switch root {
        case .inbox: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: account)
        case .email: rootOrigin(.email, screens)
        }
    }

    /// Asks `origin`'s screen for a new email to `ownCardAddress` and returns the recipients of the
    /// first card that opens. When it is that email, the screen's pill has looked at the queue with
    /// every earlier request in it and taken none of them.
    private static func openOwnCard(_ origin: ComposeOrigin, in screens: Screens) async throws -> [String: String] {
        AgentToolRouter.shared.enqueueCompose(AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [ownCardAddress], cc: [], bcc: [],
            subject: "Lunch", body: "Lunch on Friday?", origin: origin))
        return try await openedCard(in: screens)
    }

    /// Closes the card on screen, as the user does, and waits until no compose is presented.
    private static func closeCard(in screens: Screens) async throws {
        screens.controller.dismiss(animated: false)
        try await waitUntil { screens.presented.isEmpty && AgentToolRouter.shared.composePresentationCount == 0 }
        let closed = screens.presented.isEmpty && AgentToolRouter.shared.composePresentationCount == 0
        #expect(closed, "control: the card closed")
    }

    /// Polls `condition` for up to ten seconds, and records an issue where it was awaited when it
    /// never holds, so a wait that times out fails there instead of letting the case go on.
    private static func waitUntil(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: @MainActor () async throws -> Bool
    ) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the awaited condition never held within ten seconds", sourceLocation: sourceLocation)
    }

    /// The outcome a request's tool received.
    @MainActor
    final class OutcomeBox {
        var outcome: ComposeOutcome?
    }

    /// Every accessibility label of the compose card open over the screens.
    private static func cardLabels(in screens: Screens) -> [String] {
        screens.presented.flatMap { HostedAccessibility.labels(in: $0.view) }
    }

    /// The open card's labels once its From row (one of the two accounts) can be read.
    private static func cardFromLabels(in screens: Screens) async throws -> [String] {
        var labels: [String] = []
        for _ in 0..<20 {
            labels = cardLabels(in: screens)
            if labels.contains(where: { $0.contains(me) || $0.contains(other) }) { return labels }
            try await Task.sleep(for: .milliseconds(100))
        }
        let accountCount = screens.navigationStore.accounts.count
        Issue.record("the card's From row cannot be read (the screens hold \(accountCount) accounts): \(labels)")
        return labels
    }

    // MARK: - 1. The chat over another screen opens its own card, addressed as asked

    @Test("A field reply for only David, asked in a chat over another screen, opens a card to David alone",
          arguments: Root.allCases)
    func chatOverAScreenRepliesOnlyToTheChosen(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(root, backend, tag: "only-\(root.rawValue)") { screens in
                let router = AgentToolRouter.shared
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                #expect(Self.replyingOnlyTo(in: screens.view) != nil, "control: the chat replies only to David: \(HostedAccessibility.labels(in: screens.view).prefix(16))")
                let request = try await Self.askHeld(in: screens, backend: backend)
                #expect(request.fieldReply.map { ChatThread.copyKey($0.email) } == ChatThread.copyKey(screens.email)
                            && request.fieldReply?.onlyTo == ["david@example.com"],
                        "control: the request carries the choice made when it was sent: \(String(describing: request.fieldReply))")
                let asked = ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account)
                #expect(request.origin == asked,
                        "the field's request names the chat view that asked, and the account its new emails are sent from: \(request.origin)")
                // The panel is closed, so the words are written into the reply and never a turn
                // for the agent: no chat request, no agent bubble of them in the chat.
                #expect(backend.chatTurns.isEmpty, "the closed field asks the agent nothing: \(backend.chatTurns.map { $0.suffix(300) })")
                #expect(backend.bodies.count == 1 && backend.bodies[0].contains("Tell them Friday works"),
                        "one compose, its request the field's words: \(backend.bodies.map { $0.suffix(300) })")
                let bubbles = ChatPillState.shared.session(for: screens.threadKey).chatMessages.filter { $0.role == .user }
                #expect(bubbles.isEmpty, "no chat bubble of the words: \(bubbles.map(\.content))")
                // The card carries the email the compose wrote, the user's words as its text
                // version, and the alternative the compose offered.
                let written = ReplyResult(body: Backend.composed.body, textMessage: "Tell them Friday works",
                                          changeCommand: Backend.composed.changeCommand)
                #expect(request.suggestion == written,
                        "the card is the email written, the words its text version: \(String(describing: request.suggestion))")

                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "only David, never the \(root.rawValue) screen's Reply All: \(card)")
                #expect(Self.addresses(card["cc"]).isEmpty && Self.addresses(card["bcc"]).isEmpty, "nobody else, seen or hidden: \(card)")
            }
        }
    }

    @Test("A field reply with nobody chosen, asked in a chat over another screen, opens a Reply All to everyone",
          arguments: Root.allCases)
    func chatOverAScreenRepliesToEveryone(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(root, backend, tag: "all-\(root.rawValue)") { screens in
                let router = AgentToolRouter.shared
                #expect(Self.replyingOnlyTo(in: screens.view) == nil, "control: nobody is chosen: \(HostedAccessibility.labels(in: screens.view).prefix(16))")
                let request = try await Self.askHeld(in: screens, backend: backend)
                #expect(request.fieldReply.map { ChatThread.copyKey($0.email) } == ChatThread.copyKey(screens.email)
                            && request.fieldReply?.onlyTo == nil,
                        "control: the request names nobody: \(String(describing: request.fieldReply))")

                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the sender and the other To: \(card)")
                #expect(Self.addresses(card["cc"]) == ["sam@example.com"], "the Cc stays: \(card)")
                #expect(Self.addresses(card["bcc"]).isEmpty, "\(card)")
            }
        }
    }

    // MARK: - 2. A request whose chat is closed waits for it

    @Test("A field reply whose chat closed before its card opens nothing on the screen under it, and opens as asked, once, when the chat shows again",
          arguments: Root.allCases)
    func requestWaitsForItsChat(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(root, backend, tag: "closed-\(root.rawValue)") { screens in
                let router = AgentToolRouter.shared
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)

                // The chat closes; then the compose on screen goes, letting the request through.
                screens.route.chatShown = false
                try await Self.waitUntil { Self.namesButton(in: screens.view) == nil }
                #expect(Self.namesButton(in: screens.view) == nil, "control: the chat is closed")
                try await Task.sleep(for: .milliseconds(500))
                router.composePresentationDidEnd()
                // The screen under the closed chat opens a card of its own: the chat's request was
                // in the queue before it, and that screen passed it over.
                let own = try await Self.openOwnCard(Self.rootNewEmailOrigin(root, screens), in: screens)
                #expect(Self.addresses(own["to"]) == [Self.ownCardAddress],
                        "the \(root.rawValue) screen under the closed chat opens only its own card: \(own)")
                let waiting = router.composeQueueDepth
                #expect(waiting == 1, "the chat's request waits for its chat")
                try await Self.closeCard(in: screens)

                // The chat shows again and opens the card it asked for, over the chat, as it
                // appears: the card is read, not the chat it covers.
                screens.route.chatShown = true
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "only David, as the chat built it: \(card)")
                #expect(Self.addresses(card["cc"]).isEmpty && Self.addresses(card["bcc"]).isEmpty, "nobody else: \(card)")
                #expect(router.composeQueueDepth == 0, "the request left the queue as its card opened")
                #expect(router.composePresentationCount == 1, "one card for the one request")

                // The card closes and the field's send ends, with nothing asked of the agent.
                try await Self.closeCard(in: screens)
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                #expect(backend.bodies.count == 1, "control: the field's compose was the only request: \(backend.bodies.count)")

                // The chat closes and shows again, then opens a card of its own: the first card it
                // opens is that one, so the reply it already opened was not waiting to open again.
                screens.route.chatShown = false
                try await Self.waitUntil { Self.namesButton(in: screens.view) == nil }
                try await Task.sleep(for: .milliseconds(500))
                screens.route.chatShown = true
                try await Self.waitForChat(in: screens)
                let next = try await Self.openOwnCard(
                    ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account), in: screens)
                #expect(Self.addresses(next["to"]) == [Self.ownCardAddress],
                        "the reply's card opens once, never again when its chat shows again: \(next)")
                #expect(router.composeQueueDepth == 0)
                #expect(backend.bodies.count == 1, "the send is over: nothing asked again")
            }
        }
    }

    // MARK: - 3. The chat knows its field opened a card

    @Test("After a field reply's card closes, the chat's sheet stays closed and the agent is asked nothing")
    func fieldReplyCardClosesWithNoSheet() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "after-card") { screens in
                let router = AgentToolRouter.shared
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "control: the chat opened the card: \(card)")

                // The card closes; the field's send ends there.
                screens.controller.dismiss(animated: false)
                try await Self.waitUntil { screens.presented.isEmpty }
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                try await Task.sleep(for: .milliseconds(800))
                #expect(backend.chatTurns.isEmpty, "the agent is asked nothing: \(backend.chatTurns.count)")
                #expect(!HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "the reply was the point: no sheet opens: \(HostedAccessibility.identifiers(in: screens.view))")
            }
        }
    }

    @Test("After a field reply's card, a question asked in the panel that answers with the panel collapsed raises the sheet")
    func laterAnswerRisesAfterAFieldCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let hold = DispatchSemaphore(value: 0)
        // Never leave the parked answer waiting, whatever the test does.
        defer { for _ in 0..<4 { hold.signal() } }
        let backend = Backend(asksForReply: false, holdsChatTurns: hold)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "card-then-ask") { screens in
                let router = AgentToolRouter.shared
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "control: the field's reply card opened: \(card)")
                screens.controller.dismiss(animated: false)
                try await Self.waitUntil { screens.presented.isEmpty }
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                #expect(!HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "control: the field card's own turn opened no sheet")

                // A plain question in the panel; the panel collapses while the agent works.
                try await ThreadChatTests.openPanel(in: screens.view)
                #expect(ThreadChatTests.type("When is the meeting?", in: screens.view), "control: the panel takes words")
                try await Task.sleep(for: .milliseconds(300))
                #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                        "control: the panel's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                try await Self.waitUntil { backend.chatTurns.count == 1 }
                #expect(HostedAccessibility.activate("chatClose", in: screens.view), "control: the panel's close takes a tap")
                try await Self.waitUntil { !HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
                #expect(ActiveAgentTracker.shared.anyWorking, "control: the answer is still held")

                hold.signal()
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
                #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "the answer raises the sheet, as any answer with the panel collapsed: \(HostedAccessibility.identifiers(in: screens.view))")
                #expect(backend.chatTurns.count == 1, "one question, one turn: \(backend.chatTurns.count)")
            }
        }
    }

    @Test("A panel question cut off in transit, then a field reply's card, then Retry with the panel collapsed: the resumed answer raises the sheet")
    func resumedAnswerRisesAfterAFieldCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let hold = DispatchSemaphore(value: 0)
        // Never leave the parked answer waiting, whatever the test does.
        defer { for _ in 0..<4 { hold.signal() } }
        // The first request (the panel's question) is cut off; the field's compose is answered at
        // once; the resumed question waits for the test.
        let backend = Backend(asksForReply: false, failsFirst: .connectionLost, holdsChatTurns: hold)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "cut-card-retry") { screens in
                let router = AgentToolRouter.shared
                try await ThreadChatTests.openPanel(in: screens.view)
                #expect(ThreadChatTests.type("When is the meeting?", in: screens.view), "control: the panel takes words")
                try await Task.sleep(for: .milliseconds(300))
                #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                        "control: the panel's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
                #expect(backend.chatTurns.count == 1, "control: the question went out once and was cut off")
                #expect(HostedAccessibility.activate("chatClose", in: screens.view), "control: the panel's close takes a tap")
                try await Self.waitUntil { !HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }

                // A reply from the closed field; its card opens and closes.
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "control: the field's reply card opened: \(card)")
                screens.controller.dismiss(animated: false)
                try await Self.waitUntil { screens.presented.isEmpty }
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }

                // The card closed unsent leaves its words in the field; the user clears them, and the
                // empty field offers Retry, which resumes the cut-off question. The field shows only its
                // hint while the email is written, so its input is back a redraw after the work ends.
                try await Self.waitUntil { Self.type("", in: screens.view) }
                #expect(Self.type("", in: screens.view), "control: the field takes the clear")
                try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatRetry") }
                #expect(HostedAccessibility.activate("chatRetry", in: screens.view),
                        "control: the field offers the cut-off turn: \(HostedAccessibility.identifiers(in: screens.view))")
                try await Self.waitUntil { backend.chatTurns.count == 2 }
                #expect(backend.chatTurns.count == 2, "control: the question was asked again")
                #expect(!HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "control: the panel stays collapsed while the agent works")

                hold.signal()
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
                #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "the resumed answer raises the sheet: the field's card before it held nothing down: \(HostedAccessibility.identifiers(in: screens.view))")
            }
        }
    }

    @Test("A field Send whose compose fails opens nothing and asks the agent nothing; the words stay in the field")
    func failedFieldComposeKeepsTheWords() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend(failsFirst: .serverError)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "compose-fails") { screens in
                let router = AgentToolRouter.shared
                let words = "Tell them Friday works"
                #expect(Self.type(words, in: screens.view), "control: the field takes words")
                try await Task.sleep(for: .milliseconds(300))
                #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                        "control: the field's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
                try await Task.sleep(for: .milliseconds(500))
                #expect(backend.bodies.count == 1 && backend.chatTurns.isEmpty,
                        "one compose, which failed, and no turn for the agent: \(backend.bodies.map { $0.suffix(200) })")
                #expect(router.composeQueueDepth == 0 && screens.presented.isEmpty, "no card opens without the words written")
                let fill = ChatFieldWords.shared.fill(for: ChatFieldWords.key(for: screens.email))
                #expect(fill.words == words && !fill.holdsSentWords, "the words are the user's again: \(fill)")
                let texts = ChatFieldWordsRuntimeTests.fieldTexts(screens.view)
                #expect(texts.contains(words), "they stay in the field: \(texts)")
                #expect(!HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                        "no sheet opens: \(HostedAccessibility.identifiers(in: screens.view))")
            }
        }
    }

    /// Whenever the app ends, exactly one of the two is there: the kept words, or the email in the
    /// Outbox. A trigger reads the words inside the transaction that queues the email; when that
    /// transaction is refused, the words are kept without a second write, so it alone deletes them.
    @Test("The card's email enters the Outbox in the write that deletes the kept words; a Send that could not be queued leaves them, and sending again takes them for good",
          arguments: [false, true])
    func keptWordsAreGoneBeforeTheEmailIsQueued(firstSendFails: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "kept-until-queued-\(firstSendFails)") { screens in
                let router = AgentToolRouter.shared
                let words = "Tell them Friday works"
                let key = ChatFieldWords.key(for: screens.email)
                func kept() async throws -> [String] {
                    try await AppDatabase.rawPool.read { try String.fetchAll($0, sql: "SELECT words FROM chatFieldWords WHERE sessionId = ?", arguments: [key]) }
                }
                try await AppDatabase.rawPool.write { db in
                    try db.execute(sql: """
                        CREATE TABLE keptAtQueue (words INTEGER NOT NULL);
                        CREATE TRIGGER noteKeptWords AFTER INSERT ON outboxMessage BEGIN
                            INSERT INTO keptAtQueue SELECT COUNT(*) FROM chatFieldWords;
                        END;
                        """)
                    if firstSendFails {
                        try db.execute(sql: """
                            CREATE TRIGGER refuseQueue BEFORE INSERT ON outboxMessage BEGIN
                                SELECT RAISE(ABORT, 'no room');
                            END;
                            """)
                    }
                }
                _ = try await Self.askHeld(in: screens, backend: backend)
                router.composePresentationDidEnd()
                _ = try await Self.openedCard(in: screens)
                await ChatFieldWords.shared.written()
                #expect(try await kept() == [words], "control: the words are kept while the card is open")
                try await AppDatabase.rawPool.write { db in
                    try db.execute(sql: """
                        CREATE TABLE wordsWritten (words TEXT NOT NULL);
                        CREATE TRIGGER noteWordsInsert AFTER INSERT ON chatFieldWords BEGIN
                            INSERT INTO wordsWritten VALUES (NEW.words);
                        END;
                        CREATE TRIGGER noteWordsUpdate AFTER UPDATE ON chatFieldWords BEGIN
                            INSERT INTO wordsWritten VALUES (NEW.words);
                        END;
                        """)
                }

                if firstSendFails {
                    try await Self.tapCardSend(in: screens)
                    try await Self.waitUntil { screens.presented.last is UIAlertController }
                    let alert = try #require(screens.presented.last as? UIAlertController, "control: the card says the Send failed")
                    #expect(alert.title == "Send Failed")
                    #expect(alert.message?.contains("Failed to save message to outbox") == true, "control: \(String(describing: alert.message))")
                    #expect(try await kept() == [words], "nothing went out: the words are kept")
                    let written = try await AppDatabase.rawPool.read { try String.fetchAll($0, sql: "SELECT words FROM wordsWritten") }
                    #expect(written.isEmpty, "they were never gone: nothing wrote them again: \(written)")
                    let fill = ChatFieldWords.shared.fill(for: key)
                    #expect(fill.words == words && fill.composing, "the card is still the send's: \(fill)")
                    #expect(ActiveAgentTracker.shared.anyWorking, "and the field's send is still open")
                    try await Self.pressOK(on: alert)
                    try await Self.waitUntil { !(screens.presented.last is UIAlertController) }
                    try await AppDatabase.rawPool.write { try $0.execute(sql: "DROP TRIGGER refuseQueue") }
                }

                #expect(try await Self.sendCard(in: screens) != nil, "control: the email is queued")
                let atQueue = try await AppDatabase.rawPool.read { try Int.fetchAll($0, sql: "SELECT words FROM keptAtQueue") }
                #expect(atQueue == [0], "no words were kept as the email was queued: \(atQueue)")
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                await ChatFieldWords.shared.written()
                #expect(ChatFieldWords.shared.fill(for: key).words.isEmpty, "the field is empty")
                #expect(try await kept().isEmpty, "and nothing is kept for the next launch")
            }
        }
    }

    /// The card's Send deletes only the words of its own send. Words written since then are the
    /// user's, and their kept row must be there if the app ends right after the email is queued.
    @Test("Words written after the field's Send stay kept when its card is sent")
    func newerWordsStayKeptWhenTheCardIsSent() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "newer-words-kept") { screens in
                let newerWords = "And ask about the invoice"
                let key = ChatFieldWords.key(for: screens.email)
                func kept() async throws -> [String] {
                    try await AppDatabase.rawPool.read { try String.fetchAll($0, sql: "SELECT words FROM chatFieldWords WHERE sessionId = ?", arguments: [key]) }
                }
                _ = try await Self.askHeld(in: screens, backend: backend)
                AgentToolRouter.shared.composePresentationDidEnd()
                _ = try await Self.openedCard(in: screens)
                ChatFieldWords.shared.apply(.put(newerWords), to: key)
                await ChatFieldWords.shared.written()
                #expect(try await kept() == [newerWords], "control: the newer words are kept while the card is open")
                let fill = ChatFieldWords.shared.fill(for: key)
                #expect(fill.composing && !fill.holdsSentWords, "control: the card is still the send's, and the words are newer: \(fill)")

                #expect(try await Self.sendCard(in: screens) != nil, "control: the email is queued")
                #expect(try await kept() == [newerWords], "the queue write leaves the newer words")
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                await ChatFieldWords.shared.written()
                #expect(ChatFieldWords.shared.fill(for: key).words == newerWords, "they stay in the field")
                #expect(try await kept() == [newerWords], "and are kept for the next launch")
            }
        }
    }

    /// The field's own refusal, not a failed compose: the email's body cannot be read, so the reply
    /// is refused before the AI is asked (`ChatFieldCompose`, `relatedBodyText` with `.refuse`), and
    /// that refusal reaches the field, which keeps the user's words as after any failed Send.
    @Test("A field Send whose email's body cannot be read asks nothing and opens nothing; the words stay in the field")
    func unreadableBodyKeepsTheWords() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "body-unreadable") { screens in
                let router = AgentToolRouter.shared
                let words = "Tell them Friday works"
                #expect(Self.type(words, in: screens.view), "control: the field takes words")
                try await Task.sleep(for: .milliseconds(300))
                // Every read of a body from here on fails.
                try await AppDatabase.rawPool.write { db in try db.execute(sql: "DROP TABLE messageBody") }
                #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                        "control: the field's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                let key = ChatFieldWords.key(for: screens.email)
                try await Self.waitUntil {
                    let fill = ChatFieldWords.shared.fill(for: key)
                    return !ActiveAgentTracker.shared.anyWorking && fill.words == words && !fill.holdsSentWords
                }
                // Bounded: anything the refusal should have stopped has half a second more to show.
                try await Task.sleep(for: .milliseconds(500))
                #expect(backend.bodies.isEmpty && backend.chatTurns.isEmpty,
                        "no compose and no turn for the agent: \(backend.bodies.map { $0.suffix(200) })")
                #expect(router.composeQueueDepth == 0 && screens.presented.isEmpty, "no card opens")
                let fill = ChatFieldWords.shared.fill(for: key)
                #expect(fill.words == words && !fill.holdsSentWords, "the words are the user's again: \(fill)")
                let texts = ChatFieldWordsRuntimeTests.fieldTexts(screens.view)
                #expect(texts.contains(words), "they stay in the field: \(texts)")
            }
        }
    }

    @Test("A field Send right after a reply to the same email went out opens its card again: every Send is a new ask")
    func fieldSendAgainAfterASentReplyOpensItsCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "send-twice") { screens in
                let router = AgentToolRouter.shared
                let first = try await Self.askHeld(in: screens, backend: backend)
                #expect(first.isFieldsOwnReply, "control: the field's own reply")
                // The first reply goes out.
                first.onOutcome(.sent)
                try await Self.waitUntil { router.composeQueueDepth == 0 && !ActiveAgentTracker.shared.anyWorking }

                // At once, the user sends from the field again: a new compose, and its card.
                let second = try await Self.askHeld(in: screens, backend: backend)
                #expect(second.isFieldsOwnReply && second.replyTo?.id == screens.email.id, "the second Send asks for its own card")
                #expect(backend.bodies.count == 2 && backend.chatTurns.isEmpty,
                        "two composes, no turn for the agent: \(backend.bodies.map { $0.suffix(200) })")
                router.composePresentationDidEnd()
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(card["to"]?.isEmpty == false, "the second card opens: \(card)")
                try await Self.closeCard(in: screens)
            }
        }
    }

    // MARK: - 4. A screen's pill takes requests only while the screen is on screen

    @Test("The inbox's request waits while the chat is pushed over the inbox, and opens when the inbox shows again")
    func offScreenPillTakesNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "off-screen") { screens in
                let router = AgentToolRouter.shared
                // The inbox's chat asks for a Reply All while the chat is pushed over the inbox, whose
                // pill stays mounted under it and sees the offer move.
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: screens.email,
                    to: ["alex@example.com", "david@example.com"], cc: ["sam@example.com"], bcc: [],
                    subject: nil, body: "Friday works",
                    origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox), isReplyAll: true))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let underTheChat = Self.card(in: screens)
                #expect(underTheChat.isEmpty, "nothing opens while the inbox is under the chat: \(underTheChat)")
                #expect(router.composeQueueDepth == 1, "the inbox's pill, off screen, never takes its request")
                #expect(!router.composeAwaitingAppear, "and holds no take for a window that cannot show")

                // The chat closes: the inbox is on screen again and opens the card.
                screens.route.chatShown = false
                try await Self.waitUntil { Self.namesButton(in: screens.view) == nil }
                #expect(Self.namesButton(in: screens.view) == nil, "control: the chat is closed")
                let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the inbox's Reply All: \(card)")
                #expect(Self.addresses(card["cc"]) == ["sam@example.com"], "\(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    // MARK: - 5. The inbox's and the email screen's own pills

    @Test("A reply asked in the inbox's or the email screen's own pill names that screen, and its card opens there",
          arguments: Root.allCases)
    func screensOwnPillOpensItsCard(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted pill")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(root, backend, tag: "own-\(root.rawValue)", chat: false) { screens in
                    let router = AgentToolRouter.shared
                    // The inbox's chat names no email: the agent replies to this one.
                    let number = await ChatIdTranslator.shared.toNumericId(screens.email.id)
                    backend.reply(to: number)
                    try await Self.openPill(in: screens)
                    if root == .email {
                        #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatEmailCard"),
                                "control: the email screen's pill is about its email: \(HostedAccessibility.identifiers(in: screens.view))")
                    }
                    let request = try await Self.askHeld(in: screens, backend: backend)
                    let asked = Self.rootOrigin(root, screens)
                    #expect(request.origin == asked, "the request names the screen that asked: \(request.origin)")
                    #expect(request.fieldReply == nil, "control: no reply field asked")

                    router.composePresentationDidEnd()
                    let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                    #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the \(root.rawValue) screen's Reply All: \(card)")
                    #expect(Self.addresses(card["cc"]) == ["sam@example.com"], "\(card)")
                    #expect(router.composeQueueDepth == 0)
                }
            }
        }
    }

    /// The classic screens with the chat view off (#1663): the inbox's and the email screen's own
    /// pills are the agent's way to a reply there. The request names the screen, the model writing
    /// the draft is told the account the card sends from, and the card opens there with that From.
    @Test("With the chat view off, a reply the agent writes from the inbox's or the email screen's pill tells the model the account's name and opens there from that account",
          arguments: Root.allCases)
    func classicPillReplyWithTheChatViewOff(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted pill")
        let backend = Backend(replyRequest: "Say Friday works")
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(root, backend, tag: "classic-\(root.rawValue)", chat: false, chatView: false) { screens in
                    #expect(!ChatViewConfig.isActive, "control: the chat view is off")
                    let router = AgentToolRouter.shared
                    let number = await ChatIdTranslator.shared.toNumericId(screens.email.id)
                    backend.reply(to: number)
                    try await Self.openPill(in: screens)
                    let request = try await Self.askHeld(in: screens, backend: backend)
                    #expect(request.origin == Self.rootOrigin(root, screens), "the request names the screen that asked: \(request.origin)")
                    #expect(request.replyTo?.id == screens.email.id, "the reply answers the screen's email")

                    let edits = backend.replyEdits
                    #expect(edits.count == 1, "one draft written by the model: \(edits.count)")
                    #expect(edits.first?["user_name"] as? String == "Me", "the model signs as the account the card sends from: \(String(describing: edits.first?["user_name"]))")
                    #expect(request.body == Backend.composed.body, "the card holds the model's draft")

                    router.composePresentationDidEnd()
                    let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                    #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the \(root.rawValue) screen's Reply All: \(card)")
                    // The card's actual From is what its Send queues.
                    let sent = try await Self.sendCard(in: screens)
                    #expect(sent?.accountId == Self.account, "the card sends from the account the model was told: \(String(describing: sent?.accountId))")
                    let parentId = ThreadUtils.outgoingInReplyTo(parentRfc822MessageId: screens.email.rfc822MessageId)
                    #expect(parentId != nil && sent?.inReplyTo == parentId, "it answers the screen's email: \(String(describing: sent?.inReplyTo))")
                    #expect(sent?.body.contains("Friday works for us") == true, "it sends the model's draft")
                    #expect(router.composeQueueDepth == 0)
                }
            }
        }
    }

    /// Taps Send on the open card once Send is enabled, and returns the email its send queued, or nil
    /// when none is queued within ten seconds.
    private static func sendCard(in screens: Screens) async throws -> OutboxMessage? {
        let before = try await AppDatabase.rawPool.read { try OutboxMessage.fetchAll($0).map(\.id) }
        try await tapCardSend(in: screens)
        for _ in 0..<100 {
            let queued = try await AppDatabase.rawPool.read { db in
                try OutboxMessage.order(Column("createdAt")).fetchAll(db).last { !before.contains($0.id) }
            }
            if let queued { return queued }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the card's Send queued no email")
        return nil
    }

    /// Taps Send on the open card once Send is enabled.
    private static func tapCardSend(in screens: Screens) async throws {
        func sendEnabled() -> Bool {
            screens.presented.contains { controller in
                HostedAccessibility.elements(under: controller.view).contains {
                    HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId
                        && !$0.accessibilityTraits.contains(.notEnabled)
                }
            }
        }
        for _ in 0..<80 where !sendEnabled() { try await Task.sleep(for: .milliseconds(100)) }
        let card = try #require(screens.presented.last, "control: the card is open")
        #expect(HostedAccessibility.activate(ComposeView.sendButtonId, in: card.view), "control: Send was tapped")
    }

    /// Presses the alert's OK, as a tap on it does: it closes, and its action runs.
    private static func pressOK(on alert: UIAlertController) async throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try #require(alert.actions.first { $0.title == "OK" }, "the alert has OK")
        try #require(action.responds(to: NSSelectorFromString("handler")), "UIAlertAction exposes its handler")
        let block = try #require(action.value(forKey: "handler") as AnyObject?, "OK has a handler")
        let handler = unsafeBitCast(block, to: Handler.self)
        await withCheckedContinuation { (pressed: CheckedContinuation<Void, Never>) in
            alert.dismiss(animated: false) {
                handler(action)
                pressed.resume()
            }
        }
    }

    @Test("A reply asked in the chat's open sheet over the inbox names the chat view, and its card opens there")
    func chatSheetRequestOpensInTheChat() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(.inbox, backend, tag: "sheet") { screens in
                    let router = AgentToolRouter.shared
                    // The chat's sheet opens over its field, as from an agent toast.
                    NotificationCenter.default.post(name: .openMessageWithChat, object: nil, userInfo: ["messageId": screens.email.id])
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
                    #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                            "control: the chat's sheet is open: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Task.sleep(for: .milliseconds(600))
                    let request = try await Self.askHeld(in: screens, backend: backend)
                    let asked = ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account)
                    #expect(request.origin == asked, "the sheet's request names the chat view: \(request.origin)")
                    #expect(request.fieldReply == nil, "control: asked in the sheet, not the field")

                    router.composePresentationDidEnd()
                    let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                    #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the agent's recipients: \(card)")
                    #expect(Self.addresses(card["cc"]) == ["sam@example.com"], "\(card)")
                    #expect(router.composeQueueDepth == 0, "the chat view took it, not the inbox under it")
                }
            }
        }
    }

    // MARK: - 6. A covered chat, and the merged chat's other key

    @Test("A field reply whose chat has its own sheet up waits under it, and opens once, when the sheet closes")
    func coveredChatWaitsForItsSheet() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "covered") { screens in
                let router = AgentToolRouter.shared
                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)

                // Reply to opens over the chat and stays up; then the compose on screen goes.
                let names = try #require(Self.namesButton(in: screens.view))
                #expect(names.accessibilityActivate(), "control: the header's names open Reply to")
                try await Self.waitUntil { !screens.presented.isEmpty }
                let sheet = try #require(screens.presented.last?.view, "control: Reply to is open")
                try await Task.sleep(for: .milliseconds(300))
                router.composePresentationDidEnd()
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct chat.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let holding = router.composeAwaitingAppear
                let underSheet = Self.card(in: screens)
                #expect(depth == 1, "the chat takes nothing while its own sheet is up")
                #expect(!holding, "and holds no take for a card that cannot show")
                #expect(underSheet.isEmpty, "no card opens with the sheet up: \(underSheet)")

                // Done closes Reply to: the chat is uncovered and opens the card, once.
                let done = try #require(HostedAccessibility.elements(under: sheet).first { $0.accessibilityLabel == "Done" },
                                        "control: Reply to has Done: \(HostedAccessibility.labels(in: sheet))")
                #expect(done.accessibilityActivate(), "control: Done")
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "only David: \(card)")
                #expect(Self.addresses(card["cc"]).isEmpty && Self.addresses(card["bcc"]).isEmpty, "nobody else: \(card)")
                #expect(router.composeQueueDepth == 0)
                #expect(router.composePresentationCount == 1, "one card for the one request")
            }
        }
    }

    @Test("A request asked under the merged chat's other account's key opens in the chat when the chat shows again")
    func mergedChatTakesItsOtherKeysRequest() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "merged", chat: false, earlier: true) { screens in
                let router = AgentToolRouter.shared
                let earlier = try #require(screens.earlier, "control: the thread has an email in the other account")
                let otherKey = ChatThreadKey.key(for: earlier)
                let keys = await ThreadChatReader.keys(about: screens.email)
                #expect(keys.first == screens.threadKey && keys.contains(otherKey), "control: the chat reads both accounts' keys: \(keys)")

                // The chat asked for a reply to the earlier email under the other account's key,
                // then was closed; the chat is opened again.
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: earlier, to: ["alex@example.com"], cc: [], bcc: [],
                    subject: nil, body: "Friday works",
                    origin: ComposeOrigin(sessionKey: otherKey, screen: .chat, fromAccountId: Self.otherAccount)))
                // The card opens as the chat appears: the card is read, not the chat it covers.
                screens.route.chatShown = true
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["alex@example.com"], "the chat opens its other key's request: \(card)")
                #expect(router.composeQueueDepth == 0)
                #expect(router.composePresentationCount == 1, "one card for the one request")
            }
        }
    }

    // MARK: - 8. A narrowed field reply and a saved Reply All draft

    @Test("A field reply for only David opens to David alone with a Reply All draft saved for the email, and leaves that draft as it was")
    func narrowedReplyOverASavedDraft() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "saved-draft") { screens in
                let router = AgentToolRouter.shared
                // A Reply All draft to everyone, saved for the email an hour ago.
                let parent = "\(screens.email.accountId):\(screens.email.stableId)"
                let savedKey = Draft.draftKey(replyTo: parent, isForward: false, newId: nil)
                let savedAt = Date().addingTimeInterval(-3600).timeIntervalSince1970
                let saved = ComposeDraftGuards.draftToSave(
                    existing: nil, id: savedKey, accountId: Self.account,
                    recipients: (["alex@example.com", "david@example.com"], ["sam@example.com"], []),
                    subject: "Re: Plans", body: "Saved words", replyTo: screens.email, isForward: false,
                    isReplyAll: true, attachmentsDirName: nil, now: savedAt)
                try await AppDatabase.rawPool.write { try saved.insert($0) }

                try await Self.toggle(["alex@example.com", "sam@example.com"], in: screens)
                _ = try await Self.askHeld(in: screens, backend: backend)
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == ["david@example.com"], "only David, never the saved draft's people: \(card)")
                #expect(Self.addresses(card["cc"]).isEmpty && Self.addresses(card["bcc"]).isEmpty, "nobody else: \(card)")
                // The open card's draft, which its Save writes (a compose keeps the draft it opened
                // with): one of its own for this email, never the saved Reply All draft.
                let open = DraftSessionRegistry.shared.snapshot()
                let ownDrafts = open.filter {
                    $0.hasPrefix(Draft.separateReplyPrefix)
                        && Draft.replyKeyTail(draftKey: $0, isForward: false).map(String.init) == parent
                }
                #expect(ownDrafts.count == 1, "the card holds one draft of its own for this email: \(open)")
                #expect(!open.contains(savedKey), "never the saved Reply All draft: \(open)")
                try await Self.closeCard(in: screens)

                let drafts = try await AppDatabase.rawPool.read { try Draft.fetchAll($0) }
                let kept = try #require(drafts.first { $0.id == savedKey }, "the saved Reply All draft is still there: \(drafts.map(\.id))")
                #expect(kept.body == "Saved words", "never saved over")
                #expect(kept.updatedAt == savedAt, "never touched")
                #expect(kept.toArray == ["alex@example.com", "david@example.com"] && kept.ccArray == ["sam@example.com"],
                        "its people are its own")
                let others = drafts.filter { $0.id != savedKey }.map(\.id)
                #expect(others.allSatisfy { $0.hasPrefix(Draft.separateReplyPrefix) }, "nothing else saved under the email's usual draft: \(others)")
            }
        }
    }

    @Test("The field's reply card is a draft of its own naming its email, a plain reply when narrowed; a reply the agent writes has one of its own too")
    func fieldReplyHasADraftOfItsOwn() async throws {
        // Both build the card into their request (`ComposeRequest.composeView`, the one presenter),
        // so the request queued is what every screen opens.
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let email = try TestDatabase.insertMessageHeader(
            db, messageId: "draft-key", subject: "Plans", to: "test@example.com, david@example.com")
        await translator.seed(email.id, as: 1)
        let asked = ComposeOrigin(sessionKey: ChatThreadKey.key(for: email), screen: .chat)
        let host = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [asked.sessionKey])
        func taken(_ router: AgentToolRouter) async -> AgentToolRouter.ComposeRequest? {
            var request: AgentToolRouter.ComposeRequest?
            let deadline = Date().addingTimeInterval(5)
            while request == nil, Date() < deadline {
                request = router.takeCompose(for: host)
                if request == nil { await Task.yield() }
            }
            request?.onOutcome(.cancelled)
            return request
        }
        // The field's Send: its words written into the reply, the request changing no recipients.
        func fieldCard(onlyTo: [String]?) async -> AgentToolRouter.ComposeRequest? {
            let router = AgentToolRouter()
            let compose = ChatFieldCompose(
                context: ToolContext(db: db, translator: translator, router: router),
                composeText: { _, _, _, _ in
                    guard let written = AIService.parseComposeTextResponse(ComposeTextJSON.make(
                        subject: "Re: Plans", body: "Hi,\n\nFriday works.\n\nMe",
                        textMessage: "Friday works", changeCommand: "")) else {
                        throw InlineEditFailure(message: "control: the stand-in answer parses")
                    }
                    return written
                })
            let invocation = ToolInvocation(fieldReply: ChatFieldReply(email: email, onlyTo: onlyTo), composeOrigin: asked)
            let task = Task { @MainActor in await compose.reply("Friday works", invocation: invocation) }
            let request = await taken(router)
            if request == nil { task.cancel() }
            _ = await task.value
            return request
        }
        // A reply the agent writes, asked in the chat's sheet.
        func agentCard() async -> AgentToolRouter.ComposeRequest? {
            let router = AgentToolRouter()
            let tool = EmailReplyTool(context: ToolContext(db: db, translator: translator, router: router))
            let invocation = ToolInvocation(composeOrigin: asked)
            let task = Task { @MainActor in
                try await tool.execute(arguments: ["unique_id": .int(1), "body": .string("Friday works")], invocation: invocation)
            }
            let request = await taken(router)
            if request == nil { task.cancel() }
            _ = try? await task.value
            return request
        }

        let narrowed = try #require(await fieldCard(onlyTo: ["david@example.com"]), "control: the narrowed reply's card opened")
        #expect(narrowed.isFieldsOwnReply, "control: the field's own card")
        #expect(!narrowed.isReplyAll && narrowed.to == ["david@example.com"] && narrowed.cc.isEmpty && narrowed.bcc.isEmpty,
                "a plain reply to David alone: \(narrowed.to) \(narrowed.cc) \(narrowed.bcc)")
        let draftId = narrowed.draftId ?? ""
        #expect(draftId.hasPrefix(Draft.separateReplyPrefix), "a draft of its own: \(draftId)")
        let named = Draft.replyKeyTail(draftKey: draftId, isForward: false).map(String.init)
        #expect(named == "\(email.accountId):\(email.stableId)", "naming the email it answers")
        let again = await fieldCard(onlyTo: ["david@example.com"])
        #expect(again != nil && again?.draftId != narrowed.draftId, "each card its own draft")

        // To everyone too: a draft of its own, so a reply draft already saved for the email stays.
        let everyone = try #require(await fieldCard(onlyTo: nil), "control: the reply to everyone opened")
        #expect(everyone.isReplyAll && everyone.isFieldsOwnReply, "control: the field's Reply All")
        #expect(everyone.draftId?.hasPrefix(Draft.separateReplyPrefix) == true,
                "the field's reply to everyone holds a draft of its own: \(String(describing: everyone.draftId))")
        let sheet = try #require(await agentCard(), "control: the sheet's reply opened")
        #expect(sheet.draftId?.hasPrefix(Draft.separateReplyPrefix) == true && sheet.draftId != everyone.draftId,
                "a reply the agent writes holds a draft of its own too (#2282)")
    }

    // MARK: - 9. The inbox says from its navigation whether it shows

    @Test("The inbox takes its card when its navigation says it shows, though its pill's appearance says it left")
    func inboxShowsAsItsNavigationSays() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "nav-shows") { screens in
                let router = AgentToolRouter.shared
                // The chat is pushed, so the inbox's pill has had its disappear; the inbox's
                // navigation says nothing is pushed over it. That is the inbox after the collapsed
                // split view's disappear right after it appears, while it stays visible.
                screens.route.inboxNavigationSaysPushed = false
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                try await Self.waitUntil { router.composeQueueDepth == 0 }
                let depth = router.composeQueueDepth
                #expect(depth == 0, "the inbox takes its card: its navigation, not its pill's appearance, says it shows")
            }
        }
    }

    @Test("The inbox takes nothing while its navigation says an email is pushed over it, though its pill appeared, and opens the card when it shows again")
    func inboxUnderAPushedEmailTakesNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "nav-pushed", chat: false) { screens in
                let router = AgentToolRouter.shared
                // The inbox's pill appeared and had no disappear; its navigation says an email is
                // pushed over it, as when the collapsed split view sends no disappear for that push.
                screens.route.inboxNavigationSaysPushed = true
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let holding = router.composeAwaitingAppear
                let underTheEmail = Self.card(in: screens)
                #expect(screens.route.inboxSaysPushed, "control: the inbox's navigation still says an email is pushed")
                #expect(depth == 1, "the inbox under a pushed email takes nothing")
                #expect(!holding, "and holds no take for a card that cannot show")
                #expect(underTheEmail.isEmpty, "nothing opens: \(underTheEmail)")

                // The email is popped: the inbox shows again and opens its card.
                screens.route.inboxNavigationSaysPushed = false
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card: \(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    @Test("The inbox takes nothing while a selected email shows over it, and opens the card when it shows again")
    func inboxUnderASelectedEmailTakesNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "nav-selected", chat: false) { screens in
                let router = AgentToolRouter.shared
                // A row is selected: in the collapsed split view its email shows over the inbox.
                screens.route.inboxSelected = screens.email.id
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let holding = router.composeAwaitingAppear
                let underTheEmail = Self.card(in: screens)
                let selectedNow = screens.route.inboxSelected
                #expect(selectedNow == screens.email.id, "control: the email is still selected, not cleared by the list")
                #expect(depth == 1, "the inbox under a selected email takes nothing")
                #expect(!holding, "and holds no take for a card that cannot show")
                #expect(underTheEmail.isEmpty, "nothing opens: \(underTheEmail)")

                // Back to the list: the inbox shows again and opens its card.
                screens.route.inboxSelected = nil
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card: \(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    @Test("The inbox takes nothing while a new email's chat or the account page is pushed on it, and opens the card when it shows again (#1187, #1332)",
          arguments: ["new email", "account page"])
    func inboxUnderItsOtherPushesTakesNothing(over page: String) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "nav-other-push", chat: false) { screens in
                let router = AgentToolRouter.shared
                @MainActor func newEmailShows() -> Bool {
                    HostedAccessibility.identifiers(in: screens.view).contains(ChatNewThreadView.backId)
                }
                if page == "new email" {
                    let compose = HostedAccessibility.elements(under: screens.view).first { $0.accessibilityLabel == "Compose" }
                    let button = try #require(compose, "control: the inbox has its compose button")
                    #expect(button.accessibilityActivate(), "control: the compose button takes a tap")
                    try await Self.waitUntil { newEmailShows() }
                    #expect(newEmailShows(), "control: the new email's chat is pushed on the inbox")
                } else {
                    screens.route.inboxAccountPushed = true
                }
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let holding = router.composeAwaitingAppear
                let underThePage = Self.card(in: screens)
                #expect(depth == 1, "the inbox under the \(page) takes nothing")
                #expect(!holding, "and holds no take for a card that cannot show")
                #expect(underThePage.isEmpty, "nothing opens: \(underThePage)")

                // Back: the inbox shows again and opens its card.
                if page == "new email" {
                    #expect(newEmailShows(), "control: the new email's chat is still up")
                    let back = HostedAccessibility.elements(under: screens.view)
                        .first { HostedAccessibility.identifier(of: $0) == ChatNewThreadView.backId }
                    let button = try #require(back, "control: the new email's chat has its Back")
                    #expect(button.accessibilityActivate(), "control: Back takes a tap")
                } else {
                    screens.route.inboxAccountPushed = false
                }
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card: \(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    @Test("In the expanded split view the inbox takes its card while an email is open beside it")
    func inboxBesideAnOpenEmailTakesItsCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "nav-beside", chat: false, emailsOpenBeside: true) { screens in
                let router = AgentToolRouter.shared
                // A row is selected and an email pushed: in the expanded split view both show in the
                // detail column beside the inbox, which stays on screen.
                screens.route.inboxSelected = screens.email.id
                screens.route.inboxNavigationSaysPushed = true
                screens.route.inboxAccountPushed = true
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card, with the email beside it: \(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    @Test("A card held under an email opens once the phone turns and the email shows beside the inbox")
    func heldInboxCardOpensWhenTheEmailMovesBeside() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            // Collapsed, mounted with a selected and a pushed email over the inbox, so its card
            // waits. Opened at mount rather than in the test's turn: a take the pill worked out as
            // it first appeared, with the inbox shown, could otherwise run after the request is
            // queued in that same turn.
            try await withScreens(.inbox, backend, tag: "nav-turns", chat: false, inboxOpened: true) { screens in
                let router = AgentToolRouter.shared
                // The pushed email alone keeps the inbox hidden, whatever the list does with the
                // selection while its rows load.
                #expect(screens.route.inboxSaysPushed, "control: the email is pushed over the inbox")
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let underTheEmail = Self.card(in: screens)
                #expect(depth == 1, "control: the collapsed inbox under an email takes nothing")
                #expect(underTheEmail.isEmpty, "control: nothing opens: \(underTheEmail)")

                // The phone turns: the split view expands and the email shows beside the inbox.
                screens.route.inboxEmailsOpenBeside = true
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card opens beside the email: \(card)")
                #expect(router.composeQueueDepth == 0)
            }
        }
    }

    @Test("The inbox takes no card while its own Search sheet is up, and opens it once the sheet closes")
    func inboxSheetHoldsTheCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted inbox")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "inbox-sheet", chat: false) { screens in
                let router = AgentToolRouter.shared
                let search = try #require(HostedAccessibility.elements(under: screens.view).first { $0.accessibilityLabel == "Search" },
                                          "control: the inbox shows Search: \(HostedAccessibility.labels(in: screens.view).prefix(20))")
                #expect(search.accessibilityActivate(), "control: Search opens its sheet")
                try await Self.waitUntil { !screens.presented.isEmpty }
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account)))
                // A window for a take that must not happen: it can only miss a late take (and
                // pass), never fail a correct inbox.
                try await Task.sleep(for: .seconds(2))
                let depth = router.composeQueueDepth
                let holding = router.composeAwaitingAppear
                let underTheSheet = Self.card(in: screens)
                #expect(depth == 1, "the inbox takes nothing while its own sheet is up")
                #expect(!holding, "and holds no take for a card that cannot show")
                #expect(underTheSheet.isEmpty, "no card opens with the sheet up: \(underTheSheet)")

                // The sheet closes: the inbox is uncovered and opens the card, once.
                screens.controller.dismiss(animated: false)
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox's card: \(card)")
                #expect(router.composeQueueDepth == 0)
                #expect(router.composePresentationCount == 1, "one card for the one request")
            }
        }
    }

    @Test("A card waiting when the inbox is entered again opens once, though nothing changes after the inbox shows")
    func enteredInboxTakesItsWaitingCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        // The inbox's request was queued while another sidebar page replaced the inbox, so its
        // offer has moved already; the inbox is entered again and says from its first frame that it
        // shows.
        let waiting = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
            subject: "Lunch", body: "Lunch on Friday?", origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.account))
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "inbox-entered", chat: false, waiting: waiting) { screens in
                let router = AgentToolRouter.shared
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the inbox opens its waiting card: \(card)")
                #expect(router.composeQueueDepth == 0)
                #expect(router.composePresentationCount == 1, "one card for the one request")
            }
        }
    }

    // MARK: - 10. A new email opens from the account bound when its turn started

    @Test("A new email bound to the user's other account opens from that account, in the chat view and on the email screen",
          arguments: Root.allCases)
    func boundAccountIsTheCardsFrom(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            // Over the inbox, the pushed chat takes the request; at the email screen's root, that
            // screen does. The other account is the app's second, so it is never a default.
            try await withScreens(root, backend, tag: "from-\(root.rawValue)", chat: root == .inbox, earlier: true) { screens in
                let screen: ComposeOrigin.Screen = root == .inbox ? .chat : .email
                let card = try await Self.openOwnCard(
                    ComposeOrigin(sessionKey: screens.threadKey, screen: screen, fromAccountId: Self.otherAccount), in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "control: the new email's card: \(card)")
                let labels = try await Self.cardFromLabels(in: screens)
                let fromBound = labels.contains { $0.contains(Self.other) }
                let fromFirst = labels.contains { $0.contains(Self.me) }
                #expect(fromBound, "the card sends from the account bound when the turn started: \(labels)")
                #expect(!fromFirst, "never from the app's first account: \(labels)")
            }
        }
    }

    /// ios#1890 (ADR-IOS-114 decision 25): with no pick, a new email asked in a thread's chat goes from
    /// the account From shows, the newest email's, not the account of the email the chat opened on.
    @Test("A new email asked in a chat opened on the other account's email opens from the account From shows, the newest email's, not the opener's")
    func chatNewEmailBindsWhatFromShows() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend(asksForNewEmail: true)
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(.inbox, backend, tag: "from-opener", chat: false, earlier: true) { screens in
                    let router = AgentToolRouter.shared
                    let earlier = try #require(screens.earlier, "control: the thread has an email in the other account")
                    // The chat is opened on the thread's email in the other account; its newest email,
                    // whose key the chat's turns use, is in the user's first account.
                    screens.route.chatOpenedOn = earlier.id
                    screens.route.chatShown = true
                    try await Self.waitForChat(in: screens)
                    NotificationCenter.default.post(name: .openMessageWithChat, object: nil, userInfo: ["messageId": earlier.id])
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatClose") }
                    #expect(HostedAccessibility.identifiers(in: screens.view).contains("chatClose"),
                            "control: the chat's sheet is open: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Task.sleep(for: .milliseconds(600))
                    let request = try await Self.askHeld(in: screens, backend: backend)
                    let asked = ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account)
                    #expect(request.origin == asked, "the new email binds the account From shows, the newest email's: \(request.origin)")

                    router.composePresentationDidEnd()
                    let card = try await Self.openedCard(in: screens)
                    #expect(Self.addresses(card["to"]) == [Backend.newEmailTo], "the chat's new email: \(card)")
                    let labels = try await Self.cardFromLabels(in: screens)
                    let fromOpener = labels.contains { $0.contains(Self.other) }
                    let fromNewest = labels.contains { $0.contains(Self.me) }
                    #expect(fromNewest, "the card sends from the newest email's account, what From shows: \(labels)")
                    #expect(!fromOpener, "never from the opener's account: \(labels)")
                }
            }
        }
    }

    /// INVARIANT (#1660): the inbox's new email never opens from the app's first account. One bound
    /// to no account ends as the inbox takes it and opens nothing; one bound to an account (as the
    /// tool always binds it) opens from that account.
    @Test("A new email asked in the inbox with no account refuses; one bound to an account opens from it, not the app's first")
    func inboxNewEmailPicksItsAccount() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "from-inbox", chat: false, earlier: true) { screens in
                let router = AgentToolRouter.shared
                let ended = OutcomeBox()
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "From no account", body: "Hello",
                    origin: ComposeOrigin(sessionKey: "inbox", screen: .inbox),
                    onOutcome: { ended.outcome = $0 }))
                try await Self.waitUntil { ended.outcome != nil }
                var reason: String?
                if case .failed(let text)? = ended.outcome { reason = text }
                #expect(reason == AgentToolRouter.fromAccountMissingReason,
                        "an unbound new email is refused: \(String(describing: ended.outcome))")
                #expect(router.composePresentationCount == 0, "nothing opened from the app's first account")

                // Control: an eligible sender's card opens, from that sender.
                let bound = ComposeOrigin(sessionKey: "inbox", screen: .inbox, fromAccountId: Self.otherAccount)
                let card = try await Self.openOwnCard(bound, in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "control: the new email's card: \(card)")
                let labels = try await Self.cardFromLabels(in: screens)
                let fromBound = labels.contains { $0.contains(Self.other) }
                let fromFirst = labels.contains { $0.contains(Self.me) }
                #expect(fromBound, "the inbox's new email opens from its bound account: \(labels)")
                #expect(!fromFirst, "never the app's first account: \(labels)")
            }
        }
    }

    @Test("A new email whose bound account is not among the app's accounts ends as its screen takes it, opens nothing, and the next card opens",
          arguments: Root.allCases)
    func missingBoundAccountOpensNothing(root: Root) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screens")
        let backend = Backend(asksForReply: false)
        try await HostedAccessibility.withAutomation {
            try await withScreens(root, backend, tag: "missing-\(root.rawValue)", chat: root == .inbox) { screens in
                let router = AgentToolRouter.shared
                let screen: ComposeOrigin.Screen = root == .inbox ? .chat : .email
                let ended = OutcomeBox()
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: ["sam@example.com"], cc: [], bcc: [],
                    subject: "From nowhere", body: "Hello",
                    origin: ComposeOrigin(sessionKey: screens.threadKey, screen: screen, fromAccountId: "acc-compose-routing-missing"),
                    onOutcome: { ended.outcome = $0 }))
                try await Self.waitUntil { ended.outcome != nil }
                var reason: String?
                if case .failed(let text)? = ended.outcome { reason = text }
                #expect(reason == AgentToolRouter.fromAccountMissingReason,
                        "the tool hears the account to send from is gone: \(String(describing: ended.outcome))")
                #expect(router.composeQueueDepth == 0)

                // The screen's next card opens, and is the only one: the ended request held nothing.
                let next = try await Self.openOwnCard(
                    ComposeOrigin(sessionKey: screens.threadKey, screen: screen, fromAccountId: Self.account), in: screens)
                #expect(Self.addresses(next["to"]) == [Self.ownCardAddress], "the next card opens: \(next)")
                #expect(router.composePresentationCount == 1, "only that card opened")
            }
        }
    }

    // MARK: - 11. A resumed turn keeps the screen that asked

    @Test("A turn cut off on the email screen and resumed from the chat view keeps the email screen's origin, and its card opens there")
    func resumeKeepsTheOriginItStartedWith() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted pill")
        let backend = Backend(failsFirst: .connectionLost)
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(.email, backend, tag: "resume", chat: false) { screens in
                    let router = AgentToolRouter.shared
                    let number = await ChatIdTranslator.shared.toNumericId(screens.email.id)
                    backend.reply(to: number)
                    // The email screen's own pill asks; the request is cut off in transit.
                    try await Self.openPill(in: screens)
                    #expect(Self.type("Tell them Friday works", in: screens.view), "control: the pill takes words")
                    try await Task.sleep(for: .milliseconds(300))
                    #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                            "control: the pill's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
                    #expect(backend.bodies.count == 1, "control: the request went out once and was cut off")

                    // The chat view of the same email shows the same chat, and resumes the turn.
                    screens.route.chatShown = true
                    try await Self.waitForChat(in: screens)
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatRetry") }
                    #expect(HostedAccessibility.activate("chatRetry", in: screens.view),
                            "control: the chat offers the cut-off turn: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Self.waitUntil { router.composeQueueDepth == 1 }
                    let request = try #require(router.firstQueuedRequestForTesting, "control: the resumed turn asked for a reply")
                    let asked = Self.rootOrigin(.email, screens)
                    #expect(request.origin == asked,
                            "the resumed turn keeps the email screen that asked, and its account: \(request.origin)")

                    // The chat opens a card of its own: it passed the email screen's reply over.
                    let own = try await Self.openOwnCard(
                        ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account), in: screens)
                    #expect(Self.addresses(own["to"]) == [Self.ownCardAddress], "the chat opens only its own card: \(own)")
                    let waiting = router.composeQueueDepth
                    #expect(waiting == 1, "the reply waits for the email screen")
                    try await Self.closeCard(in: screens)

                    // The email screen shows again and opens the reply.
                    screens.route.chatShown = false
                    let card = try await Self.openedCard(in: screens, showing: ["to", "cc"])
                    #expect(Self.addresses(card["to"]) == ["alex@example.com", "david@example.com"], "the email screen's Reply All: \(card)")
                    #expect(Self.addresses(card["cc"]) == ["sam@example.com"], "\(card)")
                    #expect(router.composeQueueDepth == 0)
                }
            }
        }
    }

    @Test("A new email cut off twice, resumed from a chat bound to the other account, keeps the email screen's origin and opens there from its account")
    func secondInterruptionKeepsTheOrigin() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted pill")
        let backend = Backend(asksForNewEmail: true, failsFirst: .connectionLost, failures: 2)
        try await HostedAccessibility.withAutomation {
            try await Self.withOpenablePill {
                try await withScreens(.email, backend, tag: "resume-twice", chat: false, earlier: true) { screens in
                    let router = AgentToolRouter.shared
                    let earlier = try #require(screens.earlier, "control: the thread has an email in the other account")
                    // The email screen's own pill asks, bound to the email's account; the request
                    // is cut off in transit.
                    try await Self.openPill(in: screens)
                    #expect(Self.type("Ask Sam to lunch", in: screens.view), "control: the pill takes words")
                    try await Task.sleep(for: .milliseconds(300))
                    #expect(HostedAccessibility.activate("chatSend", in: screens.view),
                            "control: the pill's Send takes a tap: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
                    #expect(backend.bodies.count == 1, "control: the request went out once and was cut off")

                    // The chat opened on the thread's email in the other account shows the same chat,
                    // and binds a new email to that account. It resumes, and is cut off again.
                    screens.route.chatOpenedOn = earlier.id
                    screens.route.chatShown = true
                    try await Self.waitForChat(in: screens)
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatRetry") }
                    #expect(HostedAccessibility.activate("chatRetry", in: screens.view),
                            "control: the chat offers the cut-off turn: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Self.waitUntil { backend.bodies.count == 2 && !ActiveAgentTracker.shared.anyWorking }
                    #expect(backend.bodies.count == 2, "control: the resume went out and was cut off")

                    // The second resume asks for the new email: it keeps the screen and account the
                    // turn started with, so it waits for the email screen under the chat.
                    try await Self.waitUntil { HostedAccessibility.identifiers(in: screens.view).contains("chatRetry") }
                    #expect(HostedAccessibility.activate("chatRetry", in: screens.view),
                            "control: the chat offers the turn again: \(HostedAccessibility.identifiers(in: screens.view))")
                    try await Self.waitUntil { router.composeQueueDepth == 1 }
                    let request = try #require(router.firstQueuedRequestForTesting, "control: the resumed turn asked for a new email")
                    #expect(request.origin == Self.rootOrigin(.email, screens),
                            "the twice-resumed turn keeps the email screen that asked, and its account: \(request.origin)")
                    #expect(Self.card(in: screens).isEmpty, "the chat opens no card for the email screen")

                    // The email screen shows again and opens the new email, from the email's account.
                    screens.route.chatShown = false
                    let card = try await Self.openedCard(in: screens)
                    #expect(Self.addresses(card["to"]) == [Backend.newEmailTo], "the email screen's new email: \(card)")
                    let labels = try await Self.cardFromLabels(in: screens)
                    let fromBound = labels.contains { $0.contains(Self.me) }
                    let fromChat = labels.contains { $0.contains(Self.other) }
                    #expect(fromBound, "the card sends from the account bound when the turn started: \(labels)")
                    #expect(!fromChat, "never from the account of the chat that resumed it: \(labels)")
                    #expect(router.composeQueueDepth == 0)
                }
            }
        }
    }

    // MARK: - 12. A chat opened by the list's selection alone is on screen

    /// The new email a contact pill asks for (case 12).
    private static let contactLink = MailtoRequest(to: ["pat@example.com"], cc: [], bcc: [], subject: "Lunch", body: "Free on Friday?")

    @Test("A chat opened by the iPhone list's selection alone opens its field's card, and takes a contact pill's new email: it is on screen")
    func selectionOpenedChatIsOnScreen() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "selection-open", bySelection: true) { screens in
                let router = AgentToolRouter.shared
                let asked = try await Self.askHeld(in: screens, backend: backend)
                #expect(asked.isFieldsOwnReply, "control: the field's own reply was asked for")
                router.composePresentationDidEnd()
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]).isEmpty == false, "the field's card opens: \(card)")
                try await Self.closeCard(in: screens)

                NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: Self.contactLink.toUserInfo())
                try await Self.waitUntil { !screens.presented.isEmpty }
                #expect(!screens.presented.isEmpty, "the chat is on screen: it takes a contact pill's new email")
                screens.controller.dismiss(animated: false)
                try await Self.waitUntil { screens.presented.isEmpty }
            }
        }
    }

    @Test("An email screen opened by the iPhone list's selection alone, with the chat view off, opens its own card: it is on screen")
    func selectionOpenedEmailScreenIsOnScreen() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted screen")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.email, backend, tag: "selection-open-email", bySelection: true, chatView: false) { screens in
                let card = try await Self.openOwnCard(Self.rootOrigin(.email, screens), in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "the email screen's card opens: \(card)")
                try await Self.closeCard(in: screens)
            }
        }
    }

    @Test("A chat opened by the list's selection takes no card while a screen is pushed over it, and opens it once the push pops")
    func selectionOpenedChatWaitsUnderAPush() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        let backend = Backend()
        try await HostedAccessibility.withAutomation {
            try await withScreens(.inbox, backend, tag: "selection-open-pushed", bySelection: true) { screens in
                let router = AgentToolRouter.shared
                screens.selectionOpen.showsAccount = true
                try await Self.waitUntil { HostedAccessibility.labels(in: screens.view).contains(SelectionOpenSplitHost.accountPage) }
                #expect(HostedAccessibility.labels(in: screens.view).contains(SelectionOpenSplitHost.accountPage),
                        "control: a screen is pushed over the chat")
                router.enqueueCompose(AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil, to: [Self.ownCardAddress], cc: [], bcc: [],
                    subject: "Lunch", body: "Lunch on Friday?",
                    origin: ComposeOrigin(sessionKey: screens.threadKey, screen: .chat, fromAccountId: Self.account)))
                try await Task.sleep(for: .seconds(1))
                #expect(router.composeQueueDepth == 1 && screens.presented.isEmpty && !router.composeAwaitingAppear,
                        "the covered chat takes nothing")

                screens.selectionOpen.showsAccount = false
                let card = try await Self.openedCard(in: screens)
                #expect(Self.addresses(card["to"]) == [Self.ownCardAddress], "back on the chat, its card opens: \(card)")
                try await Self.closeCard(in: screens)
            }
        }
    }
}
