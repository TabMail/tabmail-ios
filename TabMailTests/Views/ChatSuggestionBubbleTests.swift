/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114: the AI Suggestion in the chat, opened for real in a window.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. The ready suggestion shows as a ghost of the user's next message, labelled "AI Suggestion",
///     with "AI Suggestion · Tap to use" under it; the field stays empty.
///  2. A tap on it opens the compose card, and sends nothing; the ghost stays in its place while
///     the card is open, with nothing to tap (no button, no hint, no "Tap to use"). The card's body
///     is checked in the running app only (`ChatSwipeUITests`).
///  3. One copy: the ghost reads the email's row, so a new text version there rewrites it in place,
///     and the old text is gone.
///  4. The field's Send: the words go up at once, verbatim, as the user's own bubble in the AI
///     Suggestion's place, pulsing while the email is written, still once written; then its card
///     opens. Closed unsent, the AI Suggestion is back unchanged (nothing stored) and so are the words.
///  5. The chat view says "AI Suggestion", never "AI Reply", in any string a user sees or hears.
///  6. The other reply that came with the suggestion is a line under the ghost, outside the field:
///     a tap puts it in the field and sends nothing; it shows only while the field is empty.
@Suite("The chat's AI Suggestion", .serialized, .processGlobalState)
@MainActor
struct ChatSuggestionBubbleTests {
    private static let account = "acc-chat-ghost"
    private static let ready = "Yes, Tuesday works for me."
    private static let fullReply = "Hello Sam,\n\nYes, Tuesday works for me.\n\nThanks."

    private static func header() -> MessageHeader {
        var header = MessageHeader(
            messageId: "ghost-1", subject: "Lunch plans", from: "Sam Lee <sam@example.com>",
            fromAddress: "sam@example.com", to: "me@example.com", date: Date().addingTimeInterval(-600),
            snippet: "Lunch on Tuesday?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<ghost-1@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        header.summaryTextMessage = "Lunch on Tuesday?"
        header.cachedReply = fullReply
        header.replyTextMessage = ready
        return header
    }

    @MainActor
    struct Chat {
        let controller: UIHostingController<AnyView>
        let pool: DatabasePool
        let email: MessageHeader
        var view: UIView { controller.view }
    }

    private func withChat(_ body: @MainActor (Chat) async throws -> Void) async throws {
        try await HostedAccessibility.withAutomation { try await withChatBody(body) }
    }

    private func withChatBody(_ body: @MainActor (Chat) async throws -> Void) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        ChatPillState.shared.removeAllSessions()
        defer {
            ChatPillState.shared.removeAllSessions()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        // Every exit, setup included, gives the queue back as it was.
        do {
            try await runChat(pool: pool, saved: saved, body)
        } catch {
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            throw error
        }
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
    }

    private func runChat(
        pool: DatabasePool, saved: ChatSummaryQueueTests.SavedChatViewState,
        _ body: @MainActor (Chat) async throws -> Void
    ) async throws {
        saved.setChatView(on: true)
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        let email = Self.header()
        try await pool.write { db in try email.insert(db) }
        // The compose card reads the app's accounts from the navigation store, as in the app.
        let navigationStore = NavigationStore()
        navigationStore.accounts = try await pool.read { try Account.fetchAll($0) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: AnyView(NavigationStack {
            ChatThreadView(messageId: email.id)
        }.environment(navigationStore).environment(\.hasTabMailSession, true)))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let chat = Chat(controller: controller, pool: pool, email: email)
        try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
        try await body(chat)
    }

    private static func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<50 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Waits for the compose card the chat presented: the chat's own presented view controller,
    /// never the top of the presentation chain, which can be something the card itself presents.
    private static func openCard(_ chat: Chat) async throws {
        let tapped = ContinuousClock.now
        try await waitUntil { chat.controller.presentedViewController != nil }
        try #require(chat.controller.presentedViewController != nil, "the compose card opened")
        BackgroundSyncLogger.logDebug("[ChatTest] card seen msSinceTap=\((tapped.duration(to: .now) / .milliseconds(1)).rounded()) isBeingPresented=\(chat.controller.presentedViewController?.isBeingPresented ?? false)")
    }

    private static func ghost(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            HostedAccessibility.identifier(of: $0) == ChatSuggestionBubble.bubbleId
        }
    }

    private static func fieldTexts(_ view: UIView) -> [String] {
        let own = (view as? UITextView).map { [$0.text ?? ""] } ?? (view as? UITextField).map { [$0.text ?? ""] } ?? []
        return own + view.subviews.flatMap { fieldTexts($0) }
    }

    /// The line under the ghost that offers the other reply (`ChatAlternativeLink`).
    private static func link(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            HostedAccessibility.identifier(of: $0) == ChatAlternativeLink.linkId
        }
    }

    /// Types `words` into the chat's field the way UIKit reports an edit.
    private static func type(_ words: String, in view: UIView) -> Bool {
        if let text = view as? UITextView, text.isEditable {
            text.text = words
            text.delegate?.textViewDidChange?(text)
            return true
        }
        if let text = view as? UITextField {
            text.text = words
            text.sendActions(for: .editingChanged)
            return true
        }
        return view.subviews.contains { type(words, in: $0) }
    }

    // MARK: - 1. The ghost

    @Test("The ready suggestion is a ghost labelled AI Suggestion, with its status line; the field stays empty")
    func ghostShowsTheSuggestion() async throws {
        try await withChat { chat in
            let ghost = try #require(Self.ghost(in: chat.view), "the chat shows the AI Suggestion")
            #expect(ghost.accessibilityLabel == "AI Suggestion: \(Self.ready)")
            let labels = HostedAccessibility.labels(in: chat.view)
            let texts = Self.fieldTexts(chat.view)
            #expect(!texts.isEmpty && texts.allSatisfy { $0.isEmpty }, "the field holds no AI text: \(texts)")
            #expect(!labels.contains { $0.hasPrefix("e.g. ") }, "no configured example: \(labels)")
            // No alternative stored with this suggestion: no line under it.
            #expect(!HostedAccessibility.identifiers(in: chat.view).contains(ChatAlternativeLink.linkId),
                    "no alternative, no line")
        }
    }

    @Test("The other reply is a line under the ghost: a tap puts it in the field and sends nothing; it hides while the field has words")
    func alternativeLineFillsTheField() async throws {
        let alternative = "Could we find another time?"
        try await withChat { chat in
            #expect(Self.link(in: chat.view) == nil, "control: no alternative stored yet, no line")
            await ComposeView.writeOverCurrent(
                ReplyResult(body: "Hello Sam,\n\nTuesday works.\n\nThanks.", textMessage: "Tuesday works.", changeCommand: alternative),
                replyTo: chat.email, db: chat.pool)
            try await Self.waitUntil { Self.link(in: chat.view) != nil }
            let link = try #require(Self.link(in: chat.view), "the line shows under the AI Suggestion")
            #expect(link.accessibilityLabel == ChatSuggestionConfig.alternativeLabel(alternative))
            #expect(Self.fieldTexts(chat.view).allSatisfy { $0.isEmpty }, "control: the field is empty")
            #expect(HostedAccessibility.activate(ChatAlternativeLink.linkId, in: chat.view), "the line takes a tap")
            try await Self.waitUntil { Self.fieldTexts(chat.view).contains(alternative) }
            #expect(Self.fieldTexts(chat.view).contains(alternative), "the reply is in the field: \(Self.fieldTexts(chat.view))")
            #expect(chat.controller.presentedViewController == nil, "no card opened: the ghost keeps its own tap")
            let queued = try await chat.pool.read { try OutboxMessage.fetchCount($0) }
            #expect(queued == 0, "nothing was sent")
            try await Self.waitUntil { Self.link(in: chat.view) == nil }
            #expect(Self.link(in: chat.view) == nil, "with words in the field the line goes, so a tap never replaces them")
            #expect(Self.ghost(in: chat.view) != nil, "the AI Suggestion stays")
            #expect(Self.type("", in: chat.view), "control: the field takes an edit")
            try await Self.waitUntil { Self.link(in: chat.view) != nil }
            #expect(Self.link(in: chat.view) != nil, "emptied, the line is back")
        }
    }

    // MARK: - 2. A tap opens the compose card

    @Test("A tap on the AI Suggestion opens the compose card, and sends nothing; held behind the card, it is no button")
    func tapOpensTheComposeCard() async throws {
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        defer { DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil } }
        try await withChat { chat in
            let ghost = try #require(Self.ghost(in: chat.view))
            #expect(chat.controller.presentedViewController == nil, "control: nothing open yet")
            #expect(ghost.accessibilityLabel == "\(ChatSuggestionConfig.label): Yes, Tuesday works for me.",
                    "the ghost still reads as one element: \(String(describing: ghost.accessibilityLabel))")
            #expect(ghost.accessibilityTraits.contains(.button) && !(ghost.accessibilityHint ?? "").isEmpty,
                    "control: the ready ghost is a button with its hint")
            #expect(ghost.accessibilityActivate(), "the ghost takes a tap")
            // The card's body is checked in the running app only
            // (`ChatSwipeUITests.testSavedDraftGhostCardShowsTheSuggestionAndUseSuggestionFillsTheBody`):
            // this hosted harness at times leaves the card's bubble and editor out of its tree.
            try await Self.openCard(chat)
            let queued = try await chat.pool.read { try OutboxMessage.fetchCount($0) }
            #expect(queued == 0, "nothing was sent")
            let held = try #require(Self.ghost(in: chat.view), "the ghost stays in its place while its own card is open")
            #expect(held.accessibilityLabel == "\(ChatSuggestionConfig.label): Yes, Tuesday works for me.", "it reads the same")
            // Its card is already open: VoiceOver must not offer a tap that opens nothing.
            #expect(!held.accessibilityTraits.contains(.button), "held, it is no button")
            #expect((held.accessibilityHint ?? "").isEmpty, "held, it has no hint: \(String(describing: held.accessibilityHint))")
            chat.controller.dismiss(animated: false)
            try await Self.waitUntil { chat.controller.presentedViewController == nil }
            try await Self.waitUntil { Self.ghost(in: chat.view)?.accessibilityTraits.contains(.button) == true }
            #expect(Self.ghost(in: chat.view)?.accessibilityTraits.contains(.button) == true,
                    "Close goes back with the ghost still there, a button again")
        }
    }

    @Test("A separate reply key names the same parent as the reply's usual key, and never collides with it")
    func separateReplyKeyNamesTheParent() {
        let parent = "acc-1:<a@example.com>"
        let usual = Draft.draftKey(replyTo: parent, isForward: false, newId: nil)
        let own = Draft.separateReplyKey(replyTo: parent)
        #expect(own != usual && own != Draft.separateReplyKey(replyTo: parent), "a key of its own, every time")
        #expect(Draft.replyKeyTail(draftKey: own, isForward: false).map(String.init) == parent)
        #expect(Draft.replyKeyParent(draftKey: own, isForward: false)?.stableId == "<a@example.com>")
        #expect(Draft.replyKeyTail(draftKey: own, isForward: true) == nil, "never a forward")
    }

    // MARK: - 3. One copy, rewritten in place

    @Test("A new text version on the email's row rewrites the ghost in place; the old text is gone")
    func ghostFollowsTheRow() async throws {
        try await withChat { chat in
            let id = chat.email.id
            try await chat.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                               arguments: ["Hello Sam,\n\nI can't make Tuesday.\n\nThanks.", "Sorry, I can't make Tuesday.", id])
            }
            // The row-change event the AI's reply writers post after they store a reply.
            NotificationCenter.default.post(name: .messageDataDidChange, object: id)
            try await Self.waitUntil { Self.ghost(in: chat.view)?.accessibilityLabel == "AI Suggestion: Sorry, I can't make Tuesday." }
            let ghosts = HostedAccessibility.elements(under: chat.view).filter {
                HostedAccessibility.identifier(of: $0) == ChatSuggestionBubble.bubbleId
            }
            #expect(ghosts.count == 1, "one ghost")
            #expect(ghosts.first?.accessibilityLabel == "AI Suggestion: Sorry, I can't make Tuesday.")
            #expect(!HostedAccessibility.labels(in: chat.view).contains { $0.contains(Self.ready) }, "the old text is gone")
        }
    }

    @Test("An edit of the suggestion stored from compose shows its text version in the ghost")
    func composeEditUpdatesTheGhost() async throws {
        try await withChat { chat in
            #expect(Self.ghost(in: chat.view) != nil, "control: the ghost shows")
            // Compose's own writer, as when the user edits the suggestion in the card.
            await ComposeView.writeOverCurrent(ReplyResult(body: "Hello Sam,\n\nMaybe Wednesday?", textMessage: "Maybe Wednesday?", changeCommand: nil), replyTo: chat.email, db: chat.pool)
            try await Self.waitUntil { Self.ghost(in: chat.view)?.accessibilityLabel == "AI Suggestion: Maybe Wednesday?" }
            #expect(Self.ghost(in: chat.view)?.accessibilityLabel == "AI Suggestion: Maybe Wednesday?",
                    "the edit's text version replaces the ghost without leaving the chat")
            #expect(!HostedAccessibility.labels(in: chat.view).contains { $0.contains(Self.ready) }, "the old text is gone")
        }
    }

    @Test("An edit stored without a text version takes the ghost away: no text describes its body")
    func composeEditWithoutTextRetiresTheGhost() async throws {
        try await withChat { chat in
            #expect(Self.ghost(in: chat.view) != nil, "control: the ghost shows")
            await ComposeView.writeOverCurrent(ReplyResult(body: "Hello Sam,\n\nMaybe Wednesday?", textMessage: nil, changeCommand: nil), replyTo: chat.email, db: chat.pool)
            try await Self.waitUntil { Self.ghost(in: chat.view) == nil }
            #expect(Self.ghost(in: chat.view) == nil)
            let stored = try await chat.pool.read { try MessageHeader.fetchOne($0, key: chat.email.id) }
            #expect(stored?.cachedReply == "Hello Sam,\n\nMaybe Wednesday?", "control: the edit was stored")
        }
    }

    // MARK: - 4. The field's Send: the user's own message replaces the AI Suggestion

    /// The compose text request a closed field's Send runs, answered only once the test lets it go,
    /// so the bubble can be seen while the email is written. Bounded: never held past ten seconds.
    final class HeldComposeText: @unchecked Sendable {
        let http = FakeHTTP.Scenario()
        let release = DispatchSemaphore(value: 0)
        static let written = ReplyResult(
            body: "Hi Sam,\n\nTuesday is fine, see you then.\n\nMe", textMessage: "Tuesday is fine, see you then.",
            changeCommand: "Could we do Wednesday instead?")

        init() {
            http.register(path: "/completions/chat", method: "POST") { [release] _ in
                _ = release.wait(timeout: .now() + 10)
                let final: [String: Any] = ["assistant": ComposeTextJSON.make(
                    subject: "", body: HeldComposeText.written.body,
                    textMessage: HeldComposeText.written.textMessage ?? "", changeCommand: HeldComposeText.written.changeCommand ?? "")]
                let text = String(decoding: try! JSONSerialization.data(withJSONObject: final), as: UTF8.self)
                return .bytes(Data("event: final\ndata: \(text)\n\n".utf8), contentType: "text/event-stream")
            }
        }

        var service: AIService {
            AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        }

        /// The system message of every request received, in order.
        var messages: [[String: Any]] {
            http.recordedCalls().compactMap { call in
                let object = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return (object?["messages"] as? [[String: Any]])?.first
            }
        }
    }

    /// The AI Suggestion's bubble, ready or being written.
    private static func suggestionBubble(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            let id = HostedAccessibility.identifier(of: $0)
            return id == ChatSuggestionBubble.bubbleId || id == ChatSuggestionWorkingBubble.bubbleId
        }
    }

    /// The user's own message from the field, being written or written.
    private static func messageBubble(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            let id = HostedAccessibility.identifier(of: $0)
            return id == ChatFieldMessageBubble.writingId || id == ChatFieldMessageBubble.bubbleId
        }
    }

    /// ADR-IOS-114 decision 10, amended 2026-11-26: the closed field's words are the user's own
    /// message. Before, Send was an edit request about the AI Suggestion, which stayed in its place
    /// while the edit was written and was then replaced in the database by the edit.
    @Test("A field Send: the words go up at once, verbatim, as the user's bubble in the AI Suggestion's place, pulsing while the email is written and until its card opens, with the bubble held behind it, still; closed unsent, the AI Suggestion is back unchanged and so are the words")
    func fieldSendShowsTheUsersMessage() async throws {
        let backend = HeldComposeText()
        ChatPillState.shared.aiService = backend.service
        defer {
            backend.release.signal()
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        try await withChat { chat in
            let words = "tuesday is fine see you then"
            let writing = "You said: \(words), writing your email"
            let written = "You said: \(words)"
            #expect(ThreadChatTests.type(words, in: chat.view), "control: the field takes words")
            try await Task.sleep(for: .milliseconds(300))
            #expect(HostedAccessibility.activate("chatSend", in: chat.view), "control: Send takes a tap")

            // At once: the words as typed, in the user's own bubble, pulsing, where the AI
            // Suggestion was; the suggestion is gone and the field shows only its hint.
            try await Self.waitUntil { Self.messageBubble(in: chat.view)?.accessibilityLabel == writing }
            let bubble = Self.messageBubble(in: chat.view)
            #expect(bubble?.accessibilityLabel == writing, "the user's words, pulsing: \(String(describing: bubble?.accessibilityLabel))")
            #expect(bubble.flatMap { HostedAccessibility.identifier(of: $0) } == ChatFieldMessageBubble.writingId)
            #expect(Self.ghost(in: chat.view) == nil && Self.suggestionBubble(in: chat.view) == nil,
                    "the user's bubble replaces the AI Suggestion")
            #expect(!Self.fieldTexts(chat.view).contains(words), "the words left the field: \(Self.fieldTexts(chat.view))")
            // "Writing your email" is the bubble's own line, under it (2026-11-26), never a line of
            // its own above the field.
            let labels = HostedAccessibility.labels(in: chat.view)
            #expect(!labels.contains(ChatReplyField.writingStatus), "no status line above the field: \(labels)")
            let writingFrame = bubble?.accessibilityFrame ?? .null

            // Written: the same words stay to be read before the card opens, still pulsing until
            // the card opens (2026-12-06; before, the pulse stopped as the email was written).
            // The first still bubble is the one held behind the card, with no line under it; the
            // written hold (`ChatSuggestionConfig.writtenHold`, the line still under the bubble) is
            // long enough for the wait's reads to see it.
            backend.release.signal()
            try await Self.waitUntil { Self.messageBubble(in: chat.view)?.accessibilityLabel == written }
            let firstStill = Self.messageBubble(in: chat.view)?.accessibilityFrame ?? .null
            #expect(!writingFrame.isNull && !firstStill.isNull, "control: both frames read")
            #expect(writingFrame.height > firstStill.height + 8,
                    "pulsing until the card opens, never still with its line under it: \(writingFrame) vs \(firstStill)")
            try await Self.openCard(chat)
            #expect(Self.messageBubble(in: chat.view)?.accessibilityLabel == written, "the message stays in its place behind its card")
            // Held behind its card the bubble has no line: while written it was the same bubble with
            // the line under it, at the same right edge.
            let heldFrame = Self.messageBubble(in: chat.view)?.accessibilityFrame ?? .null
            #expect(!writingFrame.isNull && !heldFrame.isNull, "control: both frames read")
            #expect(writingFrame.height > heldFrame.height + 8, "the line under the bubble while written: \(writingFrame) vs \(heldFrame)")
            #expect(abs(writingFrame.maxX - heldFrame.maxX) < 1, "right-aligned with the bubble: \(writingFrame) vs \(heldFrame)")

            // The request: the words verbatim, as the compose text's user text.
            let sent = backend.messages
            #expect(sent.count == 1, "one request: \(sent.count)")
            #expect(sent.first?["content"] as? String == "system_prompt_compose_text")
            #expect(sent.first?["user_text"] as? String == words, "the words as typed")

            // Closed unsent: the user's bubble goes, the AI Suggestion is back as it was, nothing
            // was stored or sent, and the words are the user's again.
            chat.controller.dismiss(animated: false)
            try await Self.waitUntil { chat.controller.presentedViewController == nil && !ActiveAgentTracker.shared.anyWorking }
            try await Self.waitUntil { Self.ghost(in: chat.view)?.accessibilityLabel == "AI Suggestion: \(Self.ready)" }
            #expect(Self.ghost(in: chat.view)?.accessibilityLabel == "AI Suggestion: \(Self.ready)", "the AI Suggestion, unchanged")
            #expect(Self.messageBubble(in: chat.view) == nil, "the user's bubble is gone")
            let stored = try await chat.pool.read { try MessageHeader.fetchOne($0, key: chat.email.id) }
            #expect(stored?.replyTextMessage == Self.ready && stored?.cachedReply == Self.fullReply, "nothing stored over the suggestion")
            let queued = try await chat.pool.read { try OutboxMessage.fetchCount($0) }
            #expect(queued == 0, "nothing was sent")
            try await Self.waitUntil { Self.fieldTexts(chat.view).contains(words) }
            #expect(Self.fieldTexts(chat.view).contains(words), "the words are back in the field: \(Self.fieldTexts(chat.view))")
        }
    }

    // MARK: - 5. The name

    @Test("No string in the chat view says AI Reply")
    func noAIReplyString() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "TabMail/Views/Chat", "TabMail/Views/Tutorial",
        ].flatMap { dir -> [URL] in
            let url = root.appendingPathComponent(dir)
            return ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "swift" }
        } + [
            root.appendingPathComponent("TabMail/Views/Inbox/DynamicIslandChat+ReplyField.swift"),
            root.appendingPathComponent("TabMail/Views/Inbox/DynamicIslandChatButton.swift"),
            root.appendingPathComponent("TabMail/Services/Tutorial/TutorialCoachContent.swift"),
            root.appendingPathComponent("TabMail/Services/ChatViewConfig.swift"),
        ]
        #expect(files.count > 8, "control: the chat view's sources were found")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("AI Reply") {
                let code = line.trimmingCharacters(in: .whitespaces)
                #expect(code.hasPrefix("//"), "\(file.lastPathComponent): \(code)")
            }
        }
    }
}
