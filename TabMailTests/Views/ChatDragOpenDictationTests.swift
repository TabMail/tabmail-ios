/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Observation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ios#1746: dragging the chat's reply field open into the TabMail panel starts dictation when
/// Auto-Enable Dictation is on, as opening the inbox's pill does, and an answer in the open panel
/// starts it again, as in the inbox's pill.
///
/// THE SYSTEM PROPERTIES pinned here, with Auto-Enable Dictation on (off: nothing ever starts):
///  1. In the chat view, dictation starts on open only when the user opens the panel, by dragging
///     the field up far enough or with the drag's VoiceOver equivalent, outside the tutorial. A
///     drag that springs back opens nothing and starts nothing; any other opening of the panel (an
///     answer raising it, a notification) starts nothing, also after an earlier drag-open closed.
///     A card or sheet coming up during the start's wait cancels it.
///  2. After an answer in the open panel, dictation starts again; after an answer that came with
///     the panel closed and raised it, nothing starts; with a card or sheet over the chat, at the
///     turn's end or during the start's wait, nothing starts.
/// (The gate's truth table: `ChatReplyFieldTests.autoListens`.)
@Suite("Drag-open starts dictation: the let-go rule and the wiring")
struct ChatDragOpenDictationRuleTests {
    @Test("A drag that springs back or is cut off opens nothing and starts nothing; an open listens outside the tutorial only")
    func letGo() {
        let distance = ChatViewLayout.fieldDragOpenDistance
        let springsBack = ChatHorizontalPan.Sample(travel: CGSize(width: 0, height: -distance / 2), velocity: .zero)
        let opensIt = ChatHorizontalPan.Sample(travel: CGSize(width: 0, height: -distance), velocity: .zero)
        #expect(!ChatFieldDrag.opens(letGo: springsBack) && ChatFieldDrag.opens(letGo: opensIt),
                "control: half the open distance springs back, the open distance opens")
        let short = ChatFieldDrag.opening(springsBack, finished: true, tutorialRunning: false)
        #expect(!short.opens && !short.listens, "a drag short of the open distance springs back: no open, no dictation")
        let cut = ChatFieldDrag.opening(opensIt, finished: false, tutorialRunning: false)
        #expect(!cut.opens && !cut.listens, "a drag cut off (not finished) opens nothing")
        let open = ChatFieldDrag.opening(opensIt, finished: true, tutorialRunning: false)
        #expect(open.opens && open.listens, "a drag let go at the open distance opens the panel and listens")
        let tutorial = ChatFieldDrag.opening(opensIt, finished: true, tutorialRunning: true)
        #expect(tutorial.opens && !tutorial.listens, "in the tutorial the drag-up step opens the panel without dictation")
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("Both chat views mark only the drag-open and its VoiceOver equivalent, and clear the mark however the panel closes")
    func wiring() throws {
        let clears = [
            "TabMail/Views/Chat/ChatThreadView.swift": ".onChange(of: chatExpanded) { _, open in if !open { panelOpenedByUser = false } }",
            "TabMail/Views/Chat/ChatNewThreadView.swift": ".onChange(of: chatExpanded) { _, open in if !open { panelOpenedByUser = false swapToThread() } }",
        ]
        for (path, clear) in clears {
            let text = try Self.source(path)
            let marks = Self.count("panelOpenedByUser = ", in: text)
            #expect(marks == 4, "\(path): its declaration, the drag's let-go, the VoiceOver action and the close set the mark, nothing else (\(marks))")
            let drag = Self.count("if letGo.opens { panelOpenedByUser = letGo.listens chatExpanded = true }", in: text)
            #expect(drag == 1, "\(path): the drag's let-go marks its own open")
            let voiceOver = Self.count("panelOpenedByUser = !TutorialCoordinator.shared.isRunning chatExpanded = true", in: text)
            #expect(voiceOver == 1, "\(path): the VoiceOver action marks its open, outside the tutorial")
            let cleared = Self.count(clear, in: text)
            #expect(cleared == 1, "\(path): the mark goes when the panel closes, on the screen's own chain")
            let passed = Self.count("listensOnOpen: panelOpenedByUser,", in: text)
            #expect(passed == 1, "\(path): the field is told")
            let rule = Self.count("ChatFieldDrag.opening(", in: text)
            #expect(rule == 1, "\(path): the let-go goes through the one rule")
        }
        let pill = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        let onOpen = Self.count("if Self.autoListens(autoDictation: autoDictation, inChat: replyField != nil, chatListens: replyField?.listensOnOpen == true) {", in: pill)
        #expect(onOpen == 1, "the start on open asks the one rule with the field's mark")
        let afterTurn = Self.count("let startsNothing = turnEndStartsNothing turnEndStartsNothing = false", in: pill)
        #expect(afterTurn == 1, "the turn's end reads and clears its flag")
        let gate = Self.count("guard Self.autoListens(autoDictation: autoDictation, inChat: replyField != nil, chatListens: !startsNothing), isExpanded, !isTextFieldFocused else {", in: pill)
        #expect(gate == 1, "the start after the agent's turn asks the one rule, never over the keyboard (the cover checks are #1747's)")
        let raised = Self.count("if replyField != nil { turnEndStartsNothing = true } if let onAgentReply {", in: pill)
        #expect(raised == 2, "both answer paths mark an answer that comes with the chat's panel closed")
        let fieldCompose = Self.count("turnEndStartsNothing = true fieldSendCount += 1 let thisSend = fieldSendCount isWorking = true", in: pill)
        #expect(fieldCompose == 1, "the closed field's compose marks its turn")
        let unmarkedSend = Self.count("turnEndStartsNothing = false onTurnStart?() isWorking = true", in: pill)
        let unmarkedResume = Self.count("turnEndStartsNothing = false isWorking = true", in: pill)
        #expect(unmarkedSend == 1 && unmarkedResume == 1, "a turn in the panel (a send, a resume) starts unmarked, so no earlier turn's mark silences its answer")
        let cancel = Self.count("guard covered else { return } autoStartTask?.cancel() autoStartTask = nil finishDictation(by: \"cover\") speech.stop() }", in: pill)
        #expect(cancel == 1, "in every pill, a card or sheet coming up cancels a waiting start and ends a live dictation")
    }
}

/// Properties 1 and 2 through a real chat (`ChatThreadView`) and a fake backend
/// (`ThreadChatTests.Backend`): the panel opened with the drag's VoiceOver equivalent
/// (`ChatViewConfig.showChatActionName`, which runs the same open as the drag), by an opening that
/// is not the user's (`.openMessageWithChat`, the inbox agent toast's tap), and by an answer. A
/// start is seen through the pill's DEBUG seam (`DynamicIslandChat._autoStartHook`), so no
/// microphone opens; each test waits out the start's whole wait, so a second start shows.
@Suite("Drag-open starts dictation through a real chat", .serialized, .processGlobalState)
@MainActor
struct ChatDragOpenDictationHostedTests {
    private static let account = "acc-drag-dictate"

    @MainActor
    final class Starts { var count = 0 }

    private static func insertEmail(pool: DatabasePool) throws -> MessageHeader {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "dictate1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: "\(account)@example.com", date: Date().addingTimeInterval(-600), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<dictate-1@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        let row = header
        try pool.write { db in
            try row.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Noon?</p>").insert(db)
        }
        return header
    }

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// Longer than an automatic start's wait (800 ms after the open or the turn's end) with room
    /// for a second start to show.
    private static func waitOutAStart() async throws { try await Task.sleep(for: .milliseconds(2000)) }

    private static func panelOpen(_ view: UIView) -> Bool {
        HostedAccessibility.identifiers(in: view).contains("chatClose")
    }

    /// Mounts a chat on one email, with Auto-Enable Dictation `autoDictation` and `backend`
    /// answering, and runs `body` once its field shows, nothing started yet.
    private func withChat(
        autoDictation: Bool, backend: ThreadChatTests.Backend = ThreadChatTests.Backend(),
        _ body: @MainActor (UIView, MessageHeader, Starts) async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: ChatPillState.autoDictationKey)
        let savedPrompt = defaults.object(forKey: ChatPillState.dictationPromptShownKey)
        let savedTips = OnboardingTipGate.onboardingComplete
        let gate = AISubscriptionGate.shared
        let gateWasActive = gate.isActive
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let starts = Starts()
        DynamicIslandChat._autoStartHook = { starts.count += 1 }
        defer {
            DynamicIslandChat._autoStartHook = nil
            defaults.set(savedAuto, forKey: ChatPillState.autoDictationKey)
            defaults.set(savedPrompt, forKey: ChatPillState.dictationPromptShownKey)
            OnboardingTipGate.onboardingComplete = savedTips
            if gateWasActive { gate.openGate() } else { gate.closeGate() }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        defaults.set(autoDictation, forKey: ChatPillState.autoDictationKey)
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()
        let header = try Self.insertEmail(pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        try await ThreadChatTests.withBackend(backend, chatView: true) {
            let store = NavigationStore()
            store.accounts = accounts
            let root = NavigationStack { ChatThreadView(messageId: header.id) }
                .environment(store)
                .environment(\.hasTabMailSession, true)
            try await ThreadChatTests.mount(root) { view in
                let name = ChatViewConfig.showChatActionName
                let fieldShown = await Self.waitUntil {
                    HostedAccessibility.elements(under: view).contains { $0.accessibilityCustomActions?.contains { $0.name == name } ?? false }
                }
                try #require(fieldShown, "control: the chat's field offers \"\(name)\": \(HostedAccessibility.labels(in: view).prefix(20))")
                #expect(starts.count == 0, "control: nothing started before the panel opens")
                try await body(view, header, starts)
            }
        }
    }

    /// The panel opened by an opening that is not the user's: the inbox agent toast's tap.
    private static func openByNotification(_ header: MessageHeader, in view: UIView) async {
        NotificationCenter.default.post(name: .openMessageWithChat, object: nil, userInfo: ["messageId": header.id])
        let opened = await waitUntil { panelOpen(view) }
        #expect(opened, "control: the panel opened: \(HostedAccessibility.identifiers(in: view).prefix(20))")
    }

    private static func close(_ view: UIView) async {
        #expect(HostedAccessibility.activate("chatClose", in: view), "control: the panel's close takes a tap")
        let closed = await waitUntil { !panelOpen(view) }
        #expect(closed, "control: the panel closed")
    }

    @Test("With Auto-Enable Dictation on, opening the panel the way the drag does starts dictation once")
    func dragOpenStarts() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can run the hosted VoiceOver action")
        try await HostedAccessibility.withAutomation {
            try await withChat(autoDictation: true) { view, _, starts in
                try await ThreadChatTests.openPanel(in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "the user's drag-open starts dictation, once (\(starts.count) starts)")
            }
        }
    }

    @Test("With Auto-Enable Dictation off, the drag-open starts nothing")
    func preferenceOffStartsNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can run the hosted VoiceOver action")
        try await HostedAccessibility.withAutomation {
            try await withChat(autoDictation: false) { view, _, starts in
                try await ThreadChatTests.openPanel(in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 0, "the preference off: no dictation (\(starts.count) starts)")
            }
        }
    }

    @Test("An opening that is not the user's drag (the agent toast's tap) starts nothing, the preference on")
    func otherOpeningStartsNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted panel")
        try await HostedAccessibility.withAutomation {
            try await withChat(autoDictation: true) { view, header, starts in
                await Self.openByNotification(header, in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 0, "only the user's drag-open listens in the chat (\(starts.count) starts)")
            }
        }
    }

    @Test("After a drag-open closes, a later opening that is not the user's starts nothing")
    func closingClearsTheMark() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can run the hosted VoiceOver action")
        try await HostedAccessibility.withAutomation {
            try await withChat(autoDictation: true) { view, header, starts in
                try await ThreadChatTests.openPanel(in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "control: the drag-open started dictation (\(starts.count))")
                await Self.close(view)
                await Self.openByNotification(header, in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "the drag-open's mark went with its close: the toast's opening starts nothing (\(starts.count))")
            }
        }
    }

    @Test("With Auto-Enable Dictation on, an answer in the open panel starts dictation again")
    func answerInTheOpenPanelStartsAgain() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted Send")
        try await HostedAccessibility.withAutomation {
            let backend = ThreadChatTests.Backend()
            try await withChat(autoDictation: true, backend: backend) { view, _, starts in
                try await ThreadChatTests.openPanel(in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "control: the drag-open started dictation (\(starts.count))")
                try await ThreadChatTests.ask("Is it confirmed", in: view, backend: backend)
                try await Self.waitOutAStart()
                #expect(starts.count == 2, "the answer in the open panel starts dictation again (\(starts.count))")
            }
        }
    }

    @Test("An answer that comes with the panel closed raises it and starts nothing, the preference on")
    func answerRaisingThePanelStartsNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted Send")
        try await HostedAccessibility.withAutomation {
            let backend = ThreadChatTests.Backend(holdAnswers: true)
            defer { backend.proceed.signal() }
            try await withChat(autoDictation: true, backend: backend) { view, _, starts in
                try await ThreadChatTests.openPanel(in: view)
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "control: the drag-open started dictation (\(starts.count))")
                try await ThreadChatTests.ask("Is it confirmed", in: view, backend: backend, answered: false)
                let asked = await Task.detached { ThreadChatTests.waited(for: backend.asked) }.value
                #expect(asked, "control: the question reached the backend")
                // The user closes the panel while the agent works; the answer then raises it.
                await Self.close(view)
                backend.proceed.signal()
                let answered = await Self.waitUntil(seconds: 10) { !ActiveAgentTracker.shared.anyWorking && Self.panelOpen(view) }
                #expect(answered, "control: the answer came and raised the panel")
                try await Self.waitOutAStart()
                #expect(starts.count == 1, "an answer that raised the panel starts no dictation (\(starts.count))")
            }
        }
    }
}

/// Properties 1 and 2 at the pill (owner ruling 2026-12-05, ios#1746): the chat's pill, hosted with the
/// chat's field on an email, its open, working and covered states driven as the chat drives them,
/// for a card or sheet over the chat, which the real chat test cannot raise on cue.
@Suite("Dictation again after an answer in the chat's panel", .serialized, .processGlobalState)
@MainActor
struct ChatAnswerDictationHostedTests {
    private static let account = "acc-answer-dictate"

    @MainActor @Observable
    final class Model {
        var expanded = false
        var working = false
        var covered = false
        /// The field's mark of the user's drag-open, as the chat screen passes it.
        var listensOnOpen = false
    }

    struct Host: View {
        @Bindable var model: Model
        let message: MessageHeader

        private var field: ChatReplyField {
            var field = ChatReplyField()
            field.listensOnOpen = model.listensOnOpen
            return field
        }

        var body: some View {
            VStack {
                Spacer()
                DynamicIslandChat(
                    message: message, isExpanded: $model.expanded, isWorking: $model.working,
                    replyField: field, composeHostCovered: model.covered)
            }
            .environment(\.hasTabMailSession, true)
        }
    }

    @MainActor
    final class Starts { var count = 0 }

    /// When, if at all, a card or sheet comes up over the chat: during the wait of the start on
    /// the opening, already up as the turn ends, or during the after-answer start's wait.
    enum Cover { case none, duringTheOpenWait, atTurnEnd, duringTheWait }

    private static func insertEmail(pool: DatabasePool) throws -> MessageHeader {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        let message = MessageHeader(
            messageId: "answer1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: "\(account)@example.com", date: Date().addingTimeInterval(-600), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        try pool.write { db in try message.insert(db) }
        return message
    }

    /// Opens the panel (by the user's drag when `dragOpen`, otherwise not), runs one agent turn in
    /// it, and returns how many automatic starts fired: (on the open, after the turn).
    private func starts(autoDictation: Bool, cover: Cover, dragOpen: Bool = false) async throws -> (onOpen: Int, afterTurn: Int) {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: ChatPillState.autoDictationKey)
        let savedPrompt = defaults.object(forKey: ChatPillState.dictationPromptShownKey)
        let savedTips = OnboardingTipGate.onboardingComplete
        let gate = AISubscriptionGate.shared
        let gateWasActive = gate.isActive
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let starts = Starts()
        DynamicIslandChat._autoStartHook = { starts.count += 1 }
        defer {
            DynamicIslandChat._autoStartHook = nil
            defaults.set(savedAuto, forKey: ChatPillState.autoDictationKey)
            defaults.set(savedPrompt, forKey: ChatPillState.dictationPromptShownKey)
            OnboardingTipGate.onboardingComplete = savedTips
            if gateWasActive { gate.openGate() } else { gate.closeGate() }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        defaults.set(autoDictation, forKey: ChatPillState.autoDictationKey)
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()
        let message = try Self.insertEmail(pool: pool)

        let model = Model()
        model.listensOnOpen = dragOpen
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: Host(model: model, message: message))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(300))

        // The panel opens, by the user's drag or without it (as a notification raises it).
        model.expanded = true
        if cover == .duringTheOpenWait {
            try await Task.sleep(for: .milliseconds(300))
            model.covered = true
        }
        try await Task.sleep(for: .milliseconds(1500))
        let onOpen = starts.count

        // One agent turn in the open panel.
        model.working = true
        try await Task.sleep(for: .milliseconds(300))
        if cover == .atTurnEnd {
            // Up before the turn ends, so the cancel as it comes up plays no part (#1747's checks
            // at the turn's end and when the start fires keep it from firing).
            model.covered = true
            try await Task.sleep(for: .milliseconds(300))
        }
        model.working = false
        if cover == .duringTheWait {
            try await Task.sleep(for: .milliseconds(300))
            model.covered = true
        }
        // Past the start's 800 ms wait, with room for a second start to show.
        try await Task.sleep(for: .milliseconds(2000))
        return (onOpen, starts.count - onOpen)
    }

    @Test("With Auto-Enable Dictation on, an answer in the chat's open panel starts dictation again; the opening itself did not")
    func answerStartsAgain() async throws {
        let result = try await starts(autoDictation: true, cover: .none)
        #expect(result.onOpen == 0, "an opening that is not the user's drag starts nothing (\(result.onOpen))")
        #expect(result.afterTurn == 1, "after the answer, dictation starts again, once (\(result.afterTurn))")
    }

    @Test("Control: in this host, the user's drag-open starts dictation once on the opening")
    func dragOpenStartsInThisHost() async throws {
        let result = try await starts(autoDictation: true, cover: .none, dragOpen: true)
        #expect(result.onOpen == 1, "the drag-open starts dictation, once (\(result.onOpen))")
    }

    @Test("A card or sheet coming up over the chat during the drag-open's wait cancels its start")
    func cardDuringTheOpenWait() async throws {
        let result = try await starts(autoDictation: true, cover: .duringTheOpenWait, dragOpen: true)
        #expect(result.onOpen == 0, "the waiting start never fires under the card (\(result.onOpen))")
        #expect(result.afterTurn == 0, "nor after the answer, the card still up (\(result.afterTurn))")
    }

    @Test("With Auto-Enable Dictation off, an answer starts nothing")
    func answerPreferenceOff() async throws {
        let result = try await starts(autoDictation: false, cover: .none)
        #expect(result.onOpen == 0 && result.afterTurn == 0, "the preference off: no dictation (\(result))")
    }

    @Test("With a card or sheet over the chat when the turn ends, an answer starts nothing")
    func answerUnderACard() async throws {
        let result = try await starts(autoDictation: true, cover: .atTurnEnd)
        #expect(result.afterTurn == 0, "never under the reply's card or a sheet (\(result.afterTurn))")
    }

    @Test("A card or sheet coming up over the chat during the after-answer start's wait stops it")
    func cardDuringTheWait() async throws {
        let result = try await starts(autoDictation: true, cover: .duringTheWait)
        #expect(result.afterTurn == 0, "the waiting start never fires under the card (\(result.afterTurn))")
    }
}
