/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The AI screen names an email's recipients, and a page that names them is shown once to a person
/// with AI on who answered the AI screen before it did (ios#2220).
@Suite("What is sent to the AI: an email's recipients", .serialized, .processGlobalState)
@MainActor
struct AIRecipientsPageTests {
    private static let keys = [
        AIConsentPolicy.completedChoiceKey, AIConsentPolicy.optOutKey, AIConsentPolicy.recipientsTextAnsweredKey,
    ]

    /// A store of its own. A key a suite lacks is read from the test host's standard defaults, so
    /// each value the test means to be absent is checked to be.
    private func withStore(_ body: (UserDefaults) throws -> Void) throws {
        let name = "test.ai-recipients.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        for key in Self.keys { try #require(store.object(forKey: key) == nil, "control: \(key) is absent") }
        try body(store)
    }

    /// A person who answered the AI screen before it named the recipients.
    private static func answeredEarlier(aiEnabled: Bool, in store: UserDefaults) {
        store.set(!aiEnabled, forKey: AIConsentPolicy.optOutKey)
        store.set(true, forKey: AIConsentPolicy.completedChoiceKey)
    }

    // MARK: - When it is asked

    @Test("asked only with the AI choice made, AI on and the new text unanswered; the answer never turns AI on or off")
    func whenItIsAsked() throws {
        for choice in [nil, false, true] as [Bool?] {
            for optedOut in [nil, false, true] as [Bool?] {
                for answered in [nil, false, true] as [Bool?] {
                    try withStore { store in
                        if let choice { store.set(choice, forKey: AIConsentPolicy.completedChoiceKey) }
                        if let optedOut { store.set(optedOut, forKey: AIConsentPolicy.optOutKey) }
                        let aiOff = AIConsentPolicy.isDisabled(in: store)
                        if let answered { store.set(answered, forKey: AIConsentPolicy.recipientsTextAnsweredKey) }
                        let asks = choice == true && optedOut != true && answered != true
                        let given = "choice \(String(describing: choice)), opted out \(String(describing: optedOut)), answered \(String(describing: answered))"
                        #expect(AIConsentPolicy.asksAboutRecipients(in: store) == asks, "\(given)")
                        #expect(AIConsentPolicy.isDisabled(in: store) == aiOff, "\(given)")
                    }
                }
            }
        }
    }

    @Test("closed without an answer it is asked again at the next launch, and AI stays on meanwhile")
    func unansweredIsAskedAgain() throws {
        try withStore { store in
            Self.answeredEarlier(aiEnabled: true, in: store)
            for _ in 0..<3 { #expect(AIConsentPolicy.asksAboutRecipients(in: store)) }
            #expect(store.object(forKey: AIConsentPolicy.recipientsTextAnsweredKey) == nil, "asking records nothing")
            #expect(!AIConsentPolicy.isDisabled(in: store), "AI goes on as agreed")
        }
    }

    @Test("either answer is asked for once; No Thanks turns AI off", arguments: [true, false])
    func anAnswerSettlesIt(aiEnabled: Bool) throws {
        try withStore { store in
            Self.answeredEarlier(aiEnabled: true, in: store)
            AIService.recordAIChoice(aiEnabled: aiEnabled, in: store, resume: {})
            #expect(AIConsentPolicy.isRecipientsTextAnswered(in: store))
            #expect(AIConsentPolicy.isDisabled(in: store) == !aiEnabled)
            // Turned on in Settings, which writes only the opt-out.
            store.set(false, forKey: AIConsentPolicy.optOutKey)
            #expect(!AIConsentPolicy.asksAboutRecipients(in: store), "answered: not asked again")
        }
    }

    @Test("someone who said no earlier isn't asked; once AI is turned on in Settings, they are, at the launch after that")
    func askedAfterAIIsTurnedOnInSettings() throws {
        try withStore { store in
            Self.answeredEarlier(aiEnabled: false, in: store)
            #expect(!AIConsentPolicy.asksAboutRecipients(in: store))
            store.set(false, forKey: AIConsentPolicy.optOutKey)
            #expect(AIConsentPolicy.asksAboutRecipients(in: store))
        }
    }

    @Test("a new person's first answer covers it; a plain off switch doesn't; clearing the choice clears it")
    func whatRecordsAndRemovesIt() throws {
        for aiEnabled in [true, false] {
            try withStore { store in
                AIConsentPolicy.recordChoice(aiEnabled: aiEnabled, in: store)
                #expect(AIConsentPolicy.isRecipientsTextAnswered(in: store))
                #expect(!AIConsentPolicy.asksAboutRecipients(in: store))
                AIConsentPolicy.clearChoice(in: store)
                for key in Self.keys { #expect(store.object(forKey: key) == nil, "\(key)") }
            }
        }
        try withStore { store in
            Self.answeredEarlier(aiEnabled: true, in: store)
            AIService.recordAIChoice(aiEnabled: false, recipientsNamed: false, in: store, resume: {})
            #expect(AIConsentPolicy.isDisabled(in: store))
            #expect(!AIConsentPolicy.isRecipientsTextAnswered(in: store), "the demo's off switch shows no text")
            // An answer already given stays.
            store.set(true, forKey: AIConsentPolicy.recipientsTextAnsweredKey)
            AIService.recordAIChoice(aiEnabled: false, recipientsNamed: false, in: store, resume: {})
            #expect(AIConsentPolicy.isRecipientsTextAnswered(in: store))
        }
    }

    // MARK: - The two screens

    @Test("the AI screen names the recipients among what is sent")
    func aiScreenNamesThem() async throws {
        try await hosted(AIConsentView(onComplete: { _ in }), until: "No Thanks") { view in
            let sent = HostedAccessibility.labels(in: view).filter { $0.contains("Data sent:") }
            #expect(sent.count == 1)
            #expect(sent.first?.contains("email subject, body, sender, recipients, and calendar events.") == true, "\(sent)")
            #expect(HostedAccessibility.labels(in: view).contains("You can change this anytime in Settings."))
        }
    }

    @Test("the AI screen's two buttons each give their own answer, once",
          arguments: [("Enable AI Features", true), ("No Thanks", false)])
    func aiScreenAnswers(button: String, aiEnabled: Bool) async throws {
        var answers: [Bool] = []
        try await hosted(AIConsentView(onComplete: { answers.append($0) }), until: "No Thanks") { view in
            #expect(HostedAccessibility.activate(labelled: button, in: view), "the button takes a tap")
        }
        #expect(answers == [aiEnabled])
    }

    /// An iPhone 15, whose status bar takes 59 points, at the default text size. Measured from the top of the screen's
    /// content, so the simulator's own safe area doesn't matter.
    @Test("on a 393 x 852 point iPhone the AI screen shows its answers and its last line without scrolling")
    func aiScreenFits() async throws {
        let screen = AIConsentView(onComplete: { _ in }).environment(\.dynamicTypeSize, .large)
        try await hosted(screen, until: "No Thanks") { view in
            let scroll = try #require(HostedAccessibility.elements(under: view).compactMap { $0 as? UIScrollView }.first)
            let window = try #require(view.window)
            let last = try #require(HostedAccessibility.elements(under: view)
                .last { $0.accessibilityLabel == "You can change this anytime in Settings." })
            let top = window.convert(scroll.convert(CGPoint.zero, to: nil), to: window.screen.coordinateSpace).y
            let end = last.accessibilityFrame.maxY - top
            #expect(end > 400, "control: the last line was measured")
            #expect(end <= 852 - 59, "it ends at \(end)")
        }
    }

    @Test("the page names the change first, then offers the AI screen's two answers; each button gives its own, once",
          arguments: [("Enable AI Features", true), ("No Thanks", false)])
    func pageAnswers(button: String, aiEnabled: Bool) async throws {
        var answers: [Bool] = []
        try await hosted(AIRecipientsView(onComplete: { answers.append($0) }), until: "No Thanks") { view in
            let labels = HostedAccessibility.labels(in: view)
            let wanted = [
                "What TabMail sends to the AI",
                "For more accurate results, TabMail also sends an email's recipients to the AI.",
                "Enable AI Features", "No Thanks",
                "No Thanks turns AI features off. You can change this anytime in Settings.",
            ]
            #expect(labels.filter(wanted.contains) == wanted, "in this order: \(labels)")
            #expect(HostedAccessibility.activate(labelled: button, in: view), "the button takes a tap")
        }
        #expect(answers == [aiEnabled])
    }

    @Test("a mail address tapped while the page is up is kept for the inbox")
    func mailAddressIsKept() async throws {
        _ = PendingMailtoStore.consume()
        let request = MailtoRequest(to: ["Maria Lee <maria@example.com>"], subject: "Lunch")
        var kept: MailtoRequest?
        try await hosted(AIRecipientsView(onComplete: { _ in }), until: "No Thanks") { _ in
            NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: request.toUserInfo())
            for _ in 0..<200 where kept == nil {
                try await Task.sleep(for: .milliseconds(10))
                kept = PendingMailtoStore.consume()
            }
        }
        #expect(kept == request)
        #expect(PendingMailtoStore.consume() == nil, "opened once")
    }

    // MARK: - Where it is shown

    @Test("the root view reads it once per launch and shows it after every gate and the splash, before the new look and the inbox; the plan picker isn't armed")
    func wiring() throws {
        let root = try Self.source("TabMail/Views/RootView.swift")
        #expect(root.contains("_showsRecipientsPage = State(initialValue: AIConsentPolicy.asksAboutRecipients(in: AIService.optOutStore))"))
        let start = try #require(root.range(of: "} else if !isStartupComplete { SplashView() } else if showsRecipientsPage && AIConsentPolicy.asksAboutRecipients(in: AIService.optOutStore) {"))
        let rest = root[start.upperBound...]
        let end = try #require(rest.range(of: "} else if showsNewLookChoice { ChatViewNewLookChoiceView"))
        let branch = rest[..<end.lowerBound]
        #expect(branch.contains("AIRecipientsView { aiEnabled in"))
        #expect(branch.contains("AIService.recordAIChoice(aiEnabled: aiEnabled, resume: {})"))
        #expect(branch.contains("showsRecipientsPage = false"))
        #expect(branch.contains("if !aiEnabled { showsNewLookChoice = false }"), "the chat view needs AI")
        #expect(!branch.contains("PendingPlanNavigationLatch"))
        // A notification's email waits in its store: only the inbox behind the page takes it.
        #expect(!branch.contains("PendingDeepLinkStore"))
        let screenshot = try Self.source("TabMail/App/ScreenshotMode.swift")
        #expect(screenshot.contains("AIService.optOutStore.set(true, forKey: AIConsentPolicy.recipientsTextAnsweredKey)"), "screenshot mode is never asked")
    }

    // MARK: - Helpers

    private func hosted(_ screen: some View, until last: String, _ body: (UIView) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read and press the hosted screen")
        try await HostedAccessibility.withAutomation {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            var hasAppeared = false
            let controller = UIHostingController(rootView: screen.onAppear { hasAppeared = true })
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            // The labels can be read before the screen appears, and it takes no notification before that.
            for _ in 0..<80 where !hasAppeared || !HostedAccessibility.labels(in: controller.view).contains(last) {
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(hasAppeared, "control: the screen appeared")
            let labels = HostedAccessibility.labels(in: controller.view)
            try #require(labels.contains(last), "control: the screen is up: \(labels)")
            try await body(controller.view)
        }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: DiagnosticPrintGateTests.repositoryRoot().appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
