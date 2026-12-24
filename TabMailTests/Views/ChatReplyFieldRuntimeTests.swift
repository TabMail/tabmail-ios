/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114: the chat's reply field, run for real.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. The mounted field holds only the user's words: the AI Suggestion never enters it (it waits
///     as a ghost bubble in the chat), not on open, not when it arrives late, not in the open
///     sheet, not after a completion. A tap on the line under the AI Suggestion, in the chat,
///     reaches the field (`ChatReplyField.alternativeTap`): its reply goes in the field and nothing
///     is sent; each tap puts it again. The field draws no line of its own. The two completions
///     are private to `ChatThreadView`, so which ones empty the field is read from the source
///     (`clearWiring`).
///  2. A send names the pill's email as the send starts: after the newest email changes, the next
///     request names the new email, never the number found for the earlier one.
///  3. A failed chat request's persistent log keeps the error and never the user's words while
///     debug logging is off, in every failure branch: the words can quote the email, and a resend
///     or rewind replays them. The gate is in
///     `BackgroundSyncLogger.logChatError`, so it covers every caller.
///  4. The pill wires 2 into every send. The field's Send is pressed for real, through
///     accessibility (`HostedAccessibility`), where it asks the agent nothing (an empty field).
///     The agent route sends to the live backend client, which has no test seam,
///     so a press there would reach the backend: its wiring is read from the source.
///  5. A completion empties only what was sent: a draft typed in the sheet after the send stays.
@Suite("Chat reply field at run time", .serialized, .processGlobalState)
@MainActor
struct ChatReplyFieldRuntimeTests {

    private static func header(_ uid: String, ready: String? = nil) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Plans", from: "Sender", fromAddress: "sender@example.com",
            to: "me@example.com", date: Date(), snippet: "", folderId: "field:INBOX",
            accountId: "field", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<\(uid)@example.com>"
        if let ready {
            header.cachedReply = "Full reply for \(uid)"
            header.replyTextMessage = ready
        }
        return header
    }

    @Observable final class Host {
        var message: MessageHeader
        /// The chat sheet is open.
        var expanded = false
        /// The agent is answering the user's words.
        var working = false
        /// Signed in: the open sheet shows its input bar, not the sign-in bar.
        var signedIn = false
        /// The latest tap on the line under the AI Suggestion, as the chat passes it on.
        var alternativeTap: ChatAlternativeTap?
        /// Words the field sent to the agent (`onFieldSend`).
        var fieldSends: [String] = []
        init(_ message: MessageHeader) { self.message = message }
    }

    struct HostView: View {
        @Bindable var host: Host
        var body: some View {
            DynamicIslandChat(
                message: host.message, isExpanded: $host.expanded, isWorking: $host.working,
                replyField: ChatReplyField(alternativeTap: host.alternativeTap),
                onFieldSend: { host.fieldSends.append($0) })
            .environment(\.hasTabMailSession, host.signedIn)
        }
    }

    /// The text of every native editable field under `view`.
    private static func fieldTexts(_ view: UIView) -> [String] {
        let own = (view as? UITextView).map { [$0.text ?? ""] } ?? (view as? UITextField).map { [$0.text ?? ""] } ?? []
        return own + view.subviews.flatMap { fieldTexts($0) }
    }

    private static func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    // MARK: - 1. The field holds only the user's words

    @Test("The AI Suggestion never enters the mounted field, on open or when it arrives later")
    func suggestionNeverEntersTheField() async throws {
        try await withMountedField(Self.header("field-A", ready: "A ready reply to the first email")) { host, controller in
            var texts = Self.fieldTexts(controller.view)
            #expect(!texts.isEmpty, "the mounted pill has a native editable field")
            #expect(texts.allSatisfy { $0.isEmpty }, "the field is empty: \(texts)")
            host.message = Self.header("field-B", ready: "A ready reply to the newer email")
            try await Self.settle()
            host.message.replyTextMessage = "A late suggestion"
            try await Self.settle()
            texts = Self.fieldTexts(controller.view)
            #expect(texts.allSatisfy { $0.isEmpty }, "still empty for a newer email and a late suggestion: \(texts)")
        }
    }

    /// Mounts the pill on `message` and hands the host and controller to `body`.
    private func withMountedField(
        _ message: MessageHeader,
        _ body: @MainActor (Host, UIHostingController<HostView>) async throws -> Void
    ) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        // The open sheet's input bar needs a plan: set it here, never from an earlier suite.
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        saved.setChatView(on: true)
        defer { saved.restore() }
        ChatPillState.shared.removeAllSessions()
        let host = Host(message)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: HostView(host: host))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ChatPillState.shared.removeAllSessions()
        }
        try await Self.settle()
        try await body(host, controller)
    }

    /// Types `words` into the mounted field the way UIKit reports an edit.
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

    @Test("A tap on the line under the AI Suggestion puts its reply in the field and never sends it; each tap puts it again; the field draws no line")
    func alternativeTapPutsTheReply() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read and press the hosted field")
        try await HostedAccessibility.withAutomation { try await alternativeTapPutsTheReplyBody() }
    }

    private func alternativeTapPutsTheReplyBody() async throws {
        let alternative = "No rush, reply whenever you can"
        try await withMountedField(Self.header("field-alt", ready: "A ready reply")) { host, controller in
            host.signedIn = true
            try await Self.settle()
            let labels = HostedAccessibility.labels(in: controller.view)
            // VoiceOver reads the empty field's hint as the field's value (its hint label inside is no element).
            #expect(HostedAccessibility.spokenElements(under: controller.view).contains { $0.accessibilityValue == ChatReplyField.writePlaceholder },
                    "control: the signed-in field shows its hint: \(labels.prefix(20))")
            #expect(!labels.contains { $0.hasPrefix("alt: ") || $0.hasPrefix("Or reply: ") }, "the field draws no line of its own: \(labels.prefix(20))")
            #expect(Self.fieldTexts(controller.view).allSatisfy { $0.isEmpty }, "control: the field starts empty")
            host.alternativeTap = ChatAlternativeTap(reply: alternative)
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).contains(alternative), "the reply is in the field: \(Self.fieldTexts(controller.view))")
            #expect(host.fieldSends.isEmpty, "nothing was sent")
            #expect(!host.working && !host.expanded, "the agent was not asked, and no sheet opened")
            // Emptied by the user, then the same reply tapped again: a new tap, so it is put again.
            #expect(Self.type("", in: controller.view), "control: the field takes an edit")
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).allSatisfy { $0.isEmpty }, "control: the user emptied the field")
            host.alternativeTap = ChatAlternativeTap(reply: alternative)
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).contains(alternative), "a second tap puts it again: \(Self.fieldTexts(controller.view))")
            #expect(host.fieldSends.isEmpty, "still nothing sent")
        }
    }

    @Test("A send or an answer from the field empties it, and no AI Suggestion fills it")
    func completionEmptiesTheField() async throws {
        try await withMountedField(Self.header("field-C", ready: "A ready reply")) { host, controller in
            let start = Self.fieldTexts(controller.view)
            #expect(!start.isEmpty && start.allSatisfy { $0.isEmpty }, "control: the field starts empty, the suggestion is not in it: \(start)")
            #expect(Self.type("My question", in: controller.view), "the mounted pill has a native editable field")
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).contains("My question"), "control: the edit reached the field")
            let key = ChatFieldWords.key(for: host.message)
            // Control: with no field send open, a completion leaves the user's words.
            ChatFieldWords.shared.apply(.completed, to: key)
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).contains("My question"), "no send open: the words stay: \(Self.fieldTexts(controller.view))")
            // The words sent from the field: the send's completion lands on the chat key the send
            // was made under (ADR-IOS-117) and empties them.
            ChatFieldWords.shared.apply(.sentFromField, to: key)
            ChatFieldWords.shared.apply(.completed, to: key)
            try await Self.settle()
            let texts = Self.fieldTexts(controller.view)
            #expect(!texts.contains("My question"), "the completion emptied the field: \(texts)")
            #expect(texts.allSatisfy { $0.isEmpty }, "the field stays empty: \(texts)")
        }
    }

    @Test("A confirmation card that arrives while the field is collapsed opens the sheet; an answer without a card does not")
    func confirmationCardOpensTheSheet() async throws {
        try await withMountedField(Self.header("field-card", ready: "A ready reply")) { host, _ in
            host.signedIn = true
            try await Self.settle()
            #expect(!host.expanded, "control: the field starts collapsed")
            // The pill's own session, as the agent's tool delivers its card to it.
            let session = ChatPillState.shared.session(for: ChatThreadKey.key(for: host.message))
            session.chatMessages.append(ChatMessage(role: .agent, content: "Done.", timestamp: Date()))
            try await Self.settle()
            #expect(!host.expanded, "control: an answer without a card leaves the field collapsed")
            SessionUISink(session: session).deliverConfirmation(AgentToolRouter.ActionConfirmation(
                action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [], onRespond: { _ in }))
            try await Self.settle()
            #expect(host.expanded, "the card opens the sheet, where it can be answered")
        }
    }

    @Test("A late AI Suggestion never replaces words the user typed in the field")
    func lateReplyKeepsTheUsersWords() async throws {
        try await withMountedField(Self.header("field-D", ready: "A ready reply")) { host, controller in
            let words = "My own words"
            #expect(Self.type(words, in: controller.view), "the mounted pill has a native editable field")
            try await Self.settle()
            #expect(Self.fieldTexts(controller.view).contains(words), "control: the edit reached the field")
            host.message.replyTextMessage = "A late suggestion"
            try await Self.settle()
            let texts = Self.fieldTexts(controller.view)
            #expect(texts.contains(words), "the user's words stay: \(texts)")
            #expect(!texts.contains("A late suggestion"))
        }
    }

    /// The field's words once a reply arrives while the sheet is open, then once the sheet closes;
    /// `typed`: words the user typed in the sheet first.
    private func afterTheSheet(typed: String?, uid: String) async throws -> (open: [String], closed: [String]) {
        var open: [String] = []
        var words: [String] = []
        try await withMountedField(Self.header(uid)) { host, controller in
            #expect(Self.fieldTexts(controller.view).contains(""), "control: the field starts empty")
            host.signedIn = true
            host.expanded = true
            try await Task.sleep(for: .milliseconds(600))
            if let typed {
                #expect(Self.type(typed, in: controller.view), "the open sheet has a native editable field")
                try await Self.settle()
                #expect(Self.fieldTexts(controller.view).contains(typed), "control: the edit reached the field")
            }
            host.message.cachedReply = "Full reply"
            host.message.replyTextMessage = "Yes, Tuesday works for me."
            try await Self.settle()
            open = Self.fieldTexts(controller.view)
            host.expanded = false
            try await Task.sleep(for: .milliseconds(600))
            words = Self.fieldTexts(controller.view)
        }
        return (open, words)
    }

    @Test("A suggestion that arrives while the sheet is open never enters the field there; words typed there stay")
    func suggestionStaysOutOfTheSheet() async throws {
        let untouched = try await afterTheSheet(typed: nil, uid: "field-sheet-A")
        #expect(!untouched.open.contains("Yes, Tuesday works for me."), "not in the open sheet: \(untouched.open)")
        #expect(!untouched.closed.contains("Yes, Tuesday works for me."), "nor after it closed: \(untouched.closed)")
        let typed = try await afterTheSheet(typed: "My own question", uid: "field-sheet-B")
        #expect(typed.open.contains("My own question"), "the user's words stay: \(typed.open)")
        #expect(!typed.open.contains("Yes, Tuesday works for me."))
        #expect(typed.closed.contains("My own question"), "after the sheet closed too: \(typed.closed)")
        #expect(!typed.closed.contains("Yes, Tuesday works for me."))
    }

    // MARK: - 2. A send names the email it is about

    @Test("A send names the pill's email as it starts, never the number found for an earlier email")
    func sendNamesTheCurrentEmail() async {
        let first = Self.header("context-A")
        let newer = Self.header("context-B")
        let firstNumber = await DynamicIslandChat.contextNumber(sendingAbout: first, known: nil)
        let newerNumber = await DynamicIslandChat.contextNumber(sendingAbout: newer, known: firstNumber)
        #expect(firstNumber == (await ChatIdTranslator.shared.toNumericId(first.id)))
        #expect(newerNumber == (await ChatIdTranslator.shared.toNumericId(newer.id)))
        #expect(newerNumber != firstNumber, "the newer email's request names the newer email")
        // Without an email (a resumed session from the inbox), the known number stands.
        #expect(await DynamicIslandChat.contextNumber(sendingAbout: nil, known: 7) == 7)
        #expect(await DynamicIslandChat.contextNumber(sendingAbout: nil, known: nil) == nil)
    }

    // MARK: - 3. Failure logs never quote the reply field

    /// A chat request's failure branches: the server's answer and the line it logs.
    enum Failure: CaseIterable {
        case serverError, emptyAnswer, blankAnswer

        var final: [String: Any] {
            switch self {
            case .serverError: ["error": "upstream failed"]
            case .emptyAnswer: ["assistant": ""]
            case .blankAnswer: ["assistant": " \n\t "]
            }
        }

        var logged: String {
            switch self {
            case .serverError: "Server error: upstream failed"
            case .emptyAnswer: "Empty assistant response from server"
            case .blankAnswer: "Response empty after normalizeUnicode+trim"
            }
        }
    }

    @Test("A failed chat request logs the error, and the length of the user's words only while debug logging is on",
          arguments: Failure.allCases, [false, true])
    func chatRequestFailureLog(failure: Failure, debugLogging: Bool) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let logDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let oldURL = AppLogStore.fileURLOverride.withLock { $0 }
        let oldGate = DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 }
        AppLogStore.fileURLOverride.withLock { $0 = logDirectory.appendingPathComponent("chat.log") }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = debugLogging }
        let restoreAISetting = AITestSetting.save()
        AITestSetting.set(aiOff: false)
        defer {
            restoreAISetting()
            AppLogStore.fileURLOverride.withLock { $0 = oldURL }
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = oldGate }
            try? FileManager.default.removeItem(at: logDirectory)
        }
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let final = String(decoding: try JSONSerialization.data(withJSONObject: failure.final), as: UTF8.self)
        http.register(path: "/completions/chat", method: "POST") { _ in
            return .bytes(Data("event: final\ndata: \(final)\n\n".utf8), contentType: "text/event-stream")
        }
        let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        let marker = "Words written from the email privacy marker"

        // A server error throws; the other two answer nothing.
        let response = (try? await service.sendChatMessage(userText: marker, history: [], privacy: .session(try PrivacySessionContext.bundled()))) ?? nil

        #expect(response == nil)
        #expect(http.recordedCalls().count == 1, "the request really went out")
        let logged = AppLogStore.read(channel: .chatError)
        #expect(logged.contains(failure.logged), "the failure was logged: \(logged)")
        #expect(!AppLogStore.read().contains(marker), "the user's words reached the log: \(logged)")
        #expect(logged.contains("User message: len=\(marker.count)") == debugLogging, "\(logged)")
    }

    // MARK: - 4. Wiring

    private static func source(_ path: String) throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("Every send names the pill's email as it starts")
    func sendWiring() throws {
        let text = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        let start = try #require(text.range(of: "func sendAgentChat("))
        let send = String(text[start.upperBound...])
        // A send, or its retry, names the pill's email as the send starts.
        #expect(send.contains("var contextNumericId = await Self.contextNumber(sendingAbout: message, known: contextEmailNumericId)"))
    }

    /// The text from `start` to the next `private func`.
    private static func function(_ start: String, in text: String) throws -> String {
        let begin = try #require(text.range(of: start))
        let rest = text[begin.upperBound...]
        return String(rest[..<(rest.range(of: "private func ")?.lowerBound ?? rest.endIndex)])
    }

    /// The reply field writes the email (`ChatFieldCompose`); only the open panel talks to the
    /// agent. So no send to the agent, its retry, re-send, rewind and resume included, carries the
    /// field's request or its words: a grep of the send finds no field path into it.
    @Test("No send to the agent carries the reply field: its retry, re-send, rewind and resume name no field request or words")
    func agentSendsCarryNoField() throws {
        let island = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        let compact = island.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(compact.contains("func sendAgentChat( _ text: String, script: TutorialCoordinator.ChatPrompt? = nil, replacing failed: ChatTurn? = nil, isOwnText: Bool = true, rewound: Bool = false ) {"),
                "a send takes its words, a tutorial script, the failed turn it retries and whose words they are only")
        let send = try Self.function("func sendAgentChat(", in: island)
        let resume = try Self.function("private func resumeAgentChat(", in: island)
        for (name, body) in [("send", send), ("resume", resume)] {
            for needle in ["field:", "fieldReply: fieldReply", "fieldReply: resume", "fieldWordsKey", "ChatFieldWords", "ChatFieldSend", "fieldSentText"] {
                #expect(!body.contains(needle), "the \(name) names no field part (\(needle))")
            }
        }
        // Every call of the send, the tutorial's prompt, Retry, Re-send and Rewind included, passes
        // words and at most a script or the failed turn.
        let calls = island.components(separatedBy: "sendAgentChat(").dropFirst().map { $0.prefix(while: { $0 != ")" }) }
        #expect(calls.count == 6, "the declaration and five calls: \(calls)")
        #expect(calls.allSatisfy { !$0.contains("field") }, "no call passes a field: \(calls)")
        let rewind = try Self.function("private func rewindToMessage(", in: island)
        let resend = try Self.function("private func resendLastUserMessage(", in: island)
        #expect(rewind.contains("sendAgentChat(text, rewound: true)") && resend.contains("sendAgentChat(text, rewound: true)"))
    }

    @Test("A sent compose card and an email written from the field complete on the request's own chat key, never the view's")
    func clearWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(!text.contains("fieldClearCount"), "no view counter carries a completion")
        let island = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        // A request with a chat key ends on that key, never through the pill's fill, which by then can
        // be another chat's. A new email's chat has no chat key: its words are the pill's own, and its
        // send's end applies to them through the pill as it was at Send (the closure holds that value).
        let newEmail = try Self.function("private func composeNewEmailFromField(", in: island)
        let completions = island.components(separatedBy: "fieldFill.apply(.completed)").count - 1
        #expect(completions == 1 && newEmail.contains("fieldFill.apply(.completed)"),
                "the pill completes only a new email's chat, which has no chat key, through its own fill")
        #expect(!island.contains("fieldFill.apply(.confirmationCard)"),
                "the pill never applies a request's confirmation card to the chat it shows")
        #expect(island.components(separatedBy: "ChatFieldWords.shared.apply(.answered, to: fieldWordsKey)").count == 2,
                "the closed field's written email completes on the key captured at send")
        let router = try Self.source("TabMail/Services/AI/AgentToolRouter.swift")
        #expect(router.contains("if case .sent = outcome, let fieldWordsKey { ChatFieldWords.shared.apply(.completed, to: fieldWordsKey) }"))
        #expect(router.contains("if case .discarded = outcome, let fieldWordsKey { ChatFieldWords.shared.apply(.completed, to: fieldWordsKey) }"))
        let sink = try Self.source("TabMail/Services/AI/Tools/ToolInvocation.swift")
        #expect(sink.contains("if let fieldWordsKey { ChatFieldWords.shared.apply(.confirmationCard, to: fieldWordsKey) }"))
    }
}
