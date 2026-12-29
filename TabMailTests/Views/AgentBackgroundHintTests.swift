/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// #2304: "Agent working in background" is for somebody who has left the screen the work belongs to. In the app's own
/// root view, with its inbox, compose and compose's chat; only the backend is the test's, and it answers when told to.
@Suite("The hint about background work waits until its screen is left", .serialized, .processGlobalState)
@MainActor
struct AgentBackgroundHintTests {
    enum Work: String, CaseIterable, Sendable {
        /// An edit asked for in the open compose's own chat. Close waits for its answer, so it never goes on behind.
        case ofThisEmail
        /// The work of another chat, only marked as running.
        case ofAnotherChat
    }

    @Test("Work brings no hint while compose is open; work that goes on after compose is closed does", arguments: Work.allCases)
    func waitsUntilComposeIsLeft(_ work: Work) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted screens")
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let used = UsedAppForTesting()
        let due = AgentBackgroundTip.hasNavigatedAwayDuringWork
        let other = ChatThreadKey.key(accountId: "background-hint", threadId: "another-thread")
        let answer = DispatchSemaphore(value: 0)
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST", response: .parked { answer.wait(); return .status(500) })
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = AIService(
            backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
        AgentBackgroundTip.hasNavigatedAwayDuringWork = false
        defer {
            answer.signal()
            http.close()
            ChatPillState.shared.aiService = .shared
            ActiveAgentTracker.shared.clearWorking(other)
            AgentBackgroundTip.hasNavigatedAwayDuringWork = due
            used.restore()
            saved.restore()
            ChatPillState.shared.removeAllSessions()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: false)
        let account = try FolderEpochTestFixture.makeAccount(id: "background-hint", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "Drafts", role: .drafts, pool: pool)

        try await SignedInUserForTesting.withNobody {
            try ComposeAccountLinkTests.storeARunOutSignIn()
            let store = NavigationStore()
            store.loadInitialData()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: RootView().environment(store).environment(StoreKitManager()))
            window.makeKeyAndVisible()
            defer {
                window.rootViewController?.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }
            try await HostedAccessibility.withAutomation {
                let root = try #require(window.rootViewController)
                try await Self.wait { HostedAccessibility.identifiers(in: root.view).contains("chatPill") }
                #expect(HostedAccessibility.identifiers(in: root.view).contains("chatPill"), "control: the inbox has its chat button")
                try await Self.wait { HostedAccessibility.activate(labelled: "Compose", in: root.view) }
                try await Self.wait { root.presentedViewController != nil }
                let compose = try #require(root.presentedViewController, "control: compose opens")
                try await Task.sleep(for: .seconds(1.5))

                switch work {
                case .ofThisEmail: try await ComposeAccountLinkTests.askTheAI(in: compose)
                case .ofAnotherChat: ActiveAgentTracker.shared.setWorking(other)
                }
                try await Self.wait { ActiveAgentTracker.shared.anyWorking }
                try await Task.sleep(for: .seconds(1.5))
                #expect(ActiveAgentTracker.shared.anyWorking, "control: the work goes on")
                #expect(root.presentedViewController === compose, "control: compose is still open")
                #expect(!AgentBackgroundTip.hasNavigatedAwayDuringWork, "the user is still in the email being written")

                if work == .ofThisEmail {
                    answer.signal()
                    try await Self.wait { !ActiveAgentTracker.shared.anyWorking }
                    #expect(!ActiveAgentTracker.shared.anyWorking, "control: the work ends with its answer")
                }
                try await Self.wait { HostedAccessibility.activate(labelled: "Close", in: compose.view) }
                try await Self.wait { root.presentedViewController == nil }
                #expect(root.presentedViewController == nil, "control: the empty email closes unasked")
                if work == .ofAnotherChat { try await Self.wait { AgentBackgroundTip.hasNavigatedAwayDuringWork } }
                #expect(AgentBackgroundTip.hasNavigatedAwayDuringWork == (work == .ofAnotherChat),
                        "the hint is due only for work that goes on")
            }
        }
    }

    private static func wait(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) }
    }
}
