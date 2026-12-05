/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ios#1746: dragging the chat's reply field open into the TabMail panel starts dictation when
/// Auto-Enable Dictation is on, as opening the inbox's pill does.
///
/// THE SYSTEM PROPERTY pinned here: in the chat view, dictation starts by itself only when the user
/// opens the panel, by dragging the field up far enough or with the drag's VoiceOver equivalent,
/// outside the tutorial, with the preference on. A drag that springs back opens nothing and starts
/// nothing; with the preference off nothing starts; any other opening of the panel (an answer
/// raising it, a notification) starts nothing (ios#933's rule for those stays).
@Suite("Drag-open starts dictation: the rule and its wiring")
struct ChatDragOpenDictationRuleTests {
    @Test("Dictation starts by itself with the preference on: outside the chat on any open, in the chat only where the chat listens",
          arguments: [false, true], [false, true])
    func gate(autoDictation: Bool, inChat: Bool) {
        for chatListens in [false, true] {
            let listens = DynamicIslandChat.autoListens(autoDictation: autoDictation, inChat: inChat, chatListens: chatListens)
            let expected = autoDictation && (!inChat || chatListens)
            #expect(listens == expected, "preference \(autoDictation), in chat \(inChat), chat listens \(chatListens)")
        }
    }

    @Test("A drag that springs back or is cut off opens nothing and starts nothing; an open listens outside the tutorial only")
    func letGo() {
        let springsBack = ChatHorizontalPan.Sample(travel: CGSize(width: 0, height: -30), velocity: CGSize(width: 0, height: -90))
        let opensIt = ChatHorizontalPan.Sample(travel: CGSize(width: 0, height: -60), velocity: .zero)
        let short = ChatThreadView.fieldDragLetGo(springsBack, finished: true, tutorialRunning: false)
        #expect(!short.opens && !short.listens, "a drag short of the open distance springs back: no open, no dictation")
        let cut = ChatThreadView.fieldDragLetGo(opensIt, finished: false, tutorialRunning: false)
        #expect(!cut.opens && !cut.listens, "a drag cut off (not finished) opens nothing")
        let open = ChatThreadView.fieldDragLetGo(opensIt, finished: true, tutorialRunning: false)
        #expect(open.opens && open.listens, "a drag let go at the open distance opens the panel and listens")
        let tutorial = ChatThreadView.fieldDragLetGo(opensIt, finished: true, tutorialRunning: true)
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

    @Test("Both chat views mark only the drag-open and its VoiceOver equivalent, and clear the mark when the panel closes")
    func wiring() throws {
        for path in ["TabMail/Views/Chat/ChatThreadView.swift", "TabMail/Views/Chat/ChatNewThreadView.swift"] {
            let text = try Self.source(path)
            let marks = Self.count("panelOpenedByUser = ", in: text)
            #expect(marks == 4, "\(path): its declaration, the drag's let-go, the VoiceOver action and the close set the mark, nothing else (\(marks))")
            let drag = Self.count("if letGo.opens { panelOpenedByUser = letGo.listens chatExpanded = true }", in: text)
            #expect(drag == 1, "\(path): the drag's let-go marks its own open")
            let voiceOver = Self.count("panelOpenedByUser = !TutorialCoordinator.shared.isRunning chatExpanded = true", in: text)
            #expect(voiceOver == 1, "\(path): the VoiceOver action marks its open, outside the tutorial")
            let cleared = Self.count("else { panelOpenedByUser = false }", in: text)
            #expect(cleared == 1, "\(path): the mark goes when the panel closes")
            let passed = Self.count("listensOnOpen: panelOpenedByUser,", in: text)
            #expect(passed == 1, "\(path): the field is told")
            let rule = Self.count("fieldDragLetGo(", in: text)
            #expect(rule >= 1, "\(path): the let-go goes through the one rule")
        }
        let pill = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        let onOpen = Self.count("if Self.autoListens(autoDictation: autoDictation, inChat: replyField != nil, chatListens: replyField?.listensOnOpen == true) {", in: pill)
        #expect(onOpen == 1, "the start on open asks the one rule with the field's mark")
        let afterTurn = Self.count("guard Self.autoListens(autoDictation: autoDictation, inChat: replyField != nil, chatListens: true), isExpanded, !isTextFieldFocused, !(replyField != nil && composeHostCovered) else {", in: pill)
        #expect(afterTurn == 1, "the start after the agent's turn listens in the chat too, never under a card or sheet, nor over the keyboard")
    }
}

/// The same property through a real chat: the panel opened with the drag's VoiceOver equivalent
/// (`ChatViewConfig.showChatActionName`, which runs the same open as the drag), and by an opening
/// that is not the user's (`.openMessageWithChat`, the inbox agent toast's tap). The start is seen
/// through the pill's DEBUG seam (`DynamicIslandChat._autoStartHook`), so no microphone opens.
@Suite("Drag-open starts dictation through a real chat", .serialized, .processGlobalState)
@MainActor
struct ChatDragOpenDictationHostedTests {
    private static let account = "acc-drag-dictate"

    @MainActor
    final class Starts { var count = 0 }

    private enum Opening { case voiceOverDrag, notification }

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

    /// Opens the chat's panel one way, with Auto-Enable Dictation `autoDictation`, and returns how
    /// many times the start on open fired.
    private func starts(autoDictation: Bool, opening: Opening) async throws -> Int {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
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
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        defaults.set(autoDictation, forKey: ChatPillState.autoDictationKey)
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()
        let header = try Self.insertEmail(pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        let store = NavigationStore()
        store.accounts = accounts
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let root = NavigationStack { ChatThreadView(messageId: header.id) }
            .environment(store)
            .environment(\.hasTabMailSession, true)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let name = ChatViewConfig.showChatActionName
        func carrier() -> NSObject? {
            HostedAccessibility.elements(under: window).first {
                $0.isAccessibilityElement && ($0.accessibilityCustomActions?.contains { $0.name == name } ?? false)
            }
        }
        let fieldShown = await Self.waitUntil { carrier() != nil }
        try #require(fieldShown, "control: the chat's field offers \"\(name)\": \(HostedAccessibility.labels(in: window).prefix(20))")
        #expect(starts.count == 0, "control: nothing started before the panel opens")

        switch opening {
        case .voiceOverDrag:
            let element = try #require(carrier())
            let action = try #require(element.accessibilityCustomActions?.first { $0.name == name })
            let handler = try #require(action.actionHandler, "control: a SwiftUI action has a handler")
            let ran = handler(action)
            #expect(ran, "control: the action runs")
        case .notification:
            NotificationCenter.default.post(name: .openMessageWithChat, object: nil, userInfo: ["messageId": header.id])
        }
        let opened = await Self.waitUntil { HostedAccessibility.identifiers(in: window).contains("chatClose") }
        #expect(opened, "control: the panel opened: \(HostedAccessibility.identifiers(in: window).prefix(20))")
        // The start on open waits for the open's spring to settle (800 ms) before it fires.
        _ = await Self.waitUntil(seconds: 2.5) { starts.count > 0 }
        return starts.count
    }

    @Test("With Auto-Enable Dictation on, opening the panel the way the drag does starts dictation once")
    func dragOpenStarts() async throws {
        let count = try await HostedAccessibility.withAutomation { try await starts(autoDictation: true, opening: .voiceOverDrag) }
        #expect(count == 1, "the user's drag-open starts dictation (\(count) starts)")
    }

    @Test("With Auto-Enable Dictation off, the drag-open starts nothing")
    func preferenceOffStartsNothing() async throws {
        let count = try await HostedAccessibility.withAutomation { try await starts(autoDictation: false, opening: .voiceOverDrag) }
        #expect(count == 0, "the preference off: no dictation (\(count) starts)")
    }

    @Test("An opening that is not the user's drag (the agent toast's tap) starts nothing, the preference on")
    func otherOpeningStartsNothing() async throws {
        let count = try await HostedAccessibility.withAutomation { try await starts(autoDictation: true, opening: .notification) }
        #expect(count == 0, "only the user's drag-open listens in the chat (\(count) starts)")
    }
}

/// The start after the agent's turn in the chat's reply field (owner ruling 2026-12-05, ios#1746):
/// with Auto-Enable Dictation on, an answer in the open panel starts dictation again, as in the
/// inbox's pill; with it off, or with a card or sheet over the chat, nothing starts. The pill is
/// hosted alone with the chat's field, its open and working states driven as the chat drives them.
@Suite("Dictation again after an answer in the chat's panel", .serialized, .processGlobalState)
@MainActor
struct ChatAnswerDictationHostedTests {
    @MainActor @Observable
    final class Model {
        var expanded = false
        var working = false
    }

    struct Host: View {
        @Bindable var model: Model
        let covered: Bool

        var body: some View {
            VStack {
                Spacer()
                DynamicIslandChat(
                    isExpanded: $model.expanded, isWorking: $model.working,
                    replyField: ChatReplyField(), composeHostCovered: covered)
            }
            .environment(\.hasTabMailSession, true)
        }
    }

    @MainActor
    final class Starts { var count = 0 }

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// Opens the panel (not by the user's drag), runs one agent turn in it, and returns how many
    /// automatic starts fired: (on the open, after the turn).
    private func starts(autoDictation: Bool, covered: Bool) async throws -> (onOpen: Int, afterTurn: Int) {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: ChatPillState.autoDictationKey)
        let savedPrompt = defaults.object(forKey: ChatPillState.dictationPromptShownKey)
        let savedTips = OnboardingTipGate.onboardingComplete
        let gate = AISubscriptionGate.shared
        let gateWasActive = gate.isActive
        let starts = Starts()
        DynamicIslandChat._autoStartHook = { starts.count += 1 }
        defer {
            DynamicIslandChat._autoStartHook = nil
            defaults.set(savedAuto, forKey: ChatPillState.autoDictationKey)
            defaults.set(savedPrompt, forKey: ChatPillState.dictationPromptShownKey)
            OnboardingTipGate.onboardingComplete = savedTips
            if gateWasActive { gate.openGate() } else { gate.closeGate() }
        }
        defaults.set(autoDictation, forKey: ChatPillState.autoDictationKey)
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()

        let model = Model()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: Host(model: model, covered: covered))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(300))

        // The panel opens without the user's drag (as an answer or a notification raises it).
        model.expanded = true
        try await Task.sleep(for: .milliseconds(1500))
        let onOpen = starts.count

        // One agent turn in the open panel.
        model.working = true
        try await Task.sleep(for: .milliseconds(300))
        model.working = false
        _ = await Self.waitUntil(seconds: 2.5) { starts.count > onOpen }
        return (onOpen, starts.count - onOpen)
    }

    @Test("With Auto-Enable Dictation on, an answer in the chat's open panel starts dictation again; the opening itself did not")
    func answerStartsAgain() async throws {
        let result = try await starts(autoDictation: true, covered: false)
        #expect(result.onOpen == 0, "an opening that is not the user's drag starts nothing (\(result.onOpen))")
        #expect(result.afterTurn == 1, "after the answer, dictation starts again (\(result.afterTurn))")
    }

    @Test("With Auto-Enable Dictation off, an answer starts nothing")
    func answerPreferenceOff() async throws {
        let result = try await starts(autoDictation: false, covered: false)
        #expect(result.onOpen == 0 && result.afterTurn == 0, "the preference off: no dictation (\(result))")
    }

    @Test("With a card or sheet over the chat, an answer starts nothing")
    func answerUnderACard() async throws {
        let result = try await starts(autoDictation: true, covered: true)
        #expect(result.afterTurn == 0, "never under the reply's card or a sheet (\(result.afterTurn))")
    }
}
