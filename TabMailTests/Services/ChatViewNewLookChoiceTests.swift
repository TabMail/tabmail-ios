/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The one-time "new look" choice. When it is asked (existing installs only, classic until then)
/// is pinned with the launch check, in `TabMailSessionStoreTests.newLookChoiceOnlyForAnExistingInstall`.
///
/// Every key a test reads is seeded in its own suite: a key a suite lacks is read from the test
/// host's standard defaults (memory 006), which the host's own launch check and other suites write.
@Suite("Chat view — the new look choice", .serialized, .processGlobalState)
@MainActor
struct ChatViewNewLookChoiceTests {
    private func withIsolatedDefaults(_ body: (UserDefaults) async throws -> Void) async rethrows {
        let name = "ChatViewNewLookChoiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(false, forKey: ChatViewNewLookChoice.settledKey)
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    @Test("an answer writes the Enable Chat View setting and settles the choice", arguments: [true, false])
    func answerWritesTheSetting(chatView: Bool) async {
        await withIsolatedDefaults { defaults in
            defaults.set(!chatView, forKey: ChatViewConfig.enabledKey)
            let choice = ChatViewNewLookChoice(defaults: defaults)
            #expect(choice.isDue(aiOn: true))
            choice.choose(chatView: chatView)
            #expect(defaults.bool(forKey: ChatViewConfig.enabledKey) == chatView)
            #expect(choice.isSettled)
            #expect(!choice.isDue(aiOn: true))
        }
    }

    @Test("asking records nothing, and the debug reset asks again")
    func readingRecordsNothingAndResetAsksAgain() async {
        await withIsolatedDefaults { defaults in
            defaults.set(true, forKey: ChatViewConfig.enabledKey)
            let choice = ChatViewNewLookChoice(defaults: defaults)
            #expect(!choice.isDue(aiOn: false))
            #expect(choice.isDue(aiOn: true))
            #expect(choice.isDue(aiOn: true))
            #expect(defaults.bool(forKey: ChatViewConfig.enabledKey), "reading leaves the setting alone")
            #expect(!choice.isSettled)
            choice.markSettled()
            #expect(!choice.isDue(aiOn: true))
            choice.reset()
            #expect(choice.isDue(aiOn: true))
        }
    }

    @Test("classic until asked: an unanswered install's chat view is off, an answered one's is left alone")
    func classicUntilAsked() async {
        await withIsolatedDefaults { defaults in
            let choice = ChatViewNewLookChoice(defaults: defaults)
            defaults.set(true, forKey: ChatViewConfig.enabledKey)
            choice.keepClassicUntilAsked()
            #expect(!defaults.bool(forKey: ChatViewConfig.enabledKey))
            choice.choose(chatView: true)
            choice.keepClassicUntilAsked()
            #expect(defaults.bool(forKey: ChatViewConfig.enabledKey))
        }
    }

    @Test("each button records its own answer", arguments: [
        (ChatViewNewLookChoice.tryButtonId, true),
        (ChatViewNewLookChoice.keepButtonId, false),
    ])
    func buttonsRecordTheirAnswer(buttonId: String, chatView: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        try await withIsolatedDefaults { defaults in
            defaults.set(!chatView, forKey: ChatViewConfig.enabledKey)
            var answers: [Bool] = []
            try await HostedAccessibility.withAutomation {
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
                let controller = UIHostingController(rootView: ChatViewNewLookChoiceView(
                    onChoose: { answers.append($0) }, choice: ChatViewNewLookChoice(defaults: defaults)))
                window.rootViewController = controller
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }
                @MainActor func shown() -> Bool {
                    let ids = HostedAccessibility.identifiers(in: controller.view)
                    return ids.contains(ChatViewNewLookChoice.tryButtonId) && ids.contains(ChatViewNewLookChoice.keepButtonId)
                }
                for _ in 0..<80 where !shown() {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let ids = HostedAccessibility.identifiers(in: controller.view)
                try #require(shown(), "control: both buttons are on screen; ids=\(ids)")
                try #require(HostedAccessibility.activate(buttonId, in: controller.view), "the button takes the tap")
            }
            #expect(answers == [chatView], "the button reports its own answer, once")
            #expect(defaults.bool(forKey: ChatViewConfig.enabledKey) == chatView)
            #expect(ChatViewNewLookChoice(defaults: defaults).isSettled)
        }
    }

    @Test("the root view asks at launch while AI is on, after every gate, and the debug menu and screenshot mode are wired")
    func wiring() throws {
        let root = try Self.source("TabMail/Views/RootView.swift")
        #expect(root.contains("_showsNewLookChoice = State(initialValue: ChatViewNewLookChoice().isDue(aiOn: ChatViewConfig.isAIOn))"),
                "read once at launch, only while the chat view can be on")
        #expect(root.contains("} else if !isStartupComplete { SplashView() } else if showsNewLookChoice { ChatViewNewLookChoiceView { _ in withAnimation { showsNewLookChoice = false } } } else { VStack(spacing: 0) {"),
                "after every gate and the splash, before the inbox, and gone once answered")
        let screenshot = try Self.source("TabMail/App/ScreenshotMode.swift")
        #expect(screenshot.contains("ChatViewNewLookChoice().markSettled()"), "screenshot mode is never asked")
        let debug = try Self.source("TabMail/Views/Settings/DebugLogView.swift")
        #expect(debug.contains("Button { showsNewLookChoice = true } label: { Label(\"Show New Look Choice\""))
        #expect(debug.contains("Button { ChatViewNewLookChoice().reset()"))
        #expect(debug.contains(".fullScreenCover(isPresented: $showsNewLookChoice) { ChatViewNewLookChoiceView { _ in showsNewLookChoice = false } }"))
    }

    private static func source(_ path: String) throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
