/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Combine
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The start screen learns about a sign-in and a sign-out only from their signals. A redraw of that screen right
/// after one must not drop it: the screens would stay as they were until the next start of the app.
///
/// The app's own root view, session store and sign-out. Only the stored session is made here: its token has run out
/// and it has no refresh token, which counts as ended without a request.
@Suite("A sign-in and a sign-out are heard although the start screen is drawn again right after", .serialized, .processGlobalState)
@MainActor
struct SignInSignalTests {
    private static let signInRow = "Sign in to TabMail"

    @Test("A sign-out is handled once, inside the call that signs out, and told once")
    func signOutIsHeard() async throws {
        try await shown { screen in
            try #require(Self.passedTerms, "control: the signed-in user has passed the terms")
            let before = AISubscriptionGate.shared.signInGeneration
            var sessionAtSignal: [Bool] = []
            let observer = NotificationCenter.default.publisher(for: .tabMailDidSignOut).sink { _ in
                sessionAtSignal.append(TabMailAuthService.hasSession())
            }
            defer { observer.cancel() }

            #expect(TabMailAuthService.completeSession(mode: .deactivate))
            // No wait: the start screen has taken the signal before this redraw, which can drop it only while it waits.
            #expect(!Self.passedTerms, "the screen has reset what belongs to the user before the caller goes on")
            #expect(AISubscriptionGate.shared.signInGeneration == before + screen.once, "it did so once")
            #expect(sessionAtSignal == [false], "one signal, sent when the session is gone")
            screen.drawAgain()
            try await ThreadChatTests.wait { screen.alert != nil }
            let alert = try #require(screen.alert, "the user is told: \(screen.labels)")
            #expect(alert.title == "Signed Out")
            try SameAccountSignInTests.press("OK", on: alert)
            try await ThreadChatTests.wait { screen.alert == nil }
            let quiet = try await Self.keeps { screen.root.presentedViewController == nil }
            #expect(quiet, "and not a second time")
            #expect(AISubscriptionGate.shared.signInGeneration == before + screen.once, "nothing handled it later")
        }
    }

    @Test("A scheduled account deletion that signs out shows only its own confirmation")
    func deletionShowsItsConfirmation() async throws {
        let receipt = AccountDeletionReceipt.Receipt(scheduledDateText: nil, showsAppleManualStop: false)
        var observer: AnyCancellable?
        defer { observer?.cancel() }
        try await shown(beforeTheScreen: {
            // The host's start screen hears the sign-out first and takes the receipt: hand it on to the test's own.
            observer = NotificationCenter.default.publisher(for: .tabMailDidSignOut).sink { _ in
                _ = AccountDeletionReceipt.signOut(handing: receipt) { true }
            }
        }) { screen in
            let signedOut = AccountDeletionReceipt.signOut(handing: receipt) { TabMailAuthService.completeSession(mode: .deactivate) }
            let left = AccountDeletionReceipt.take()
            #expect(signedOut)
            #expect(left == nil, "the start screen has taken the receipt before the caller goes on")
            screen.drawAgain()
            try await ThreadChatTests.wait { screen.presentedShows("Deletion Scheduled") }
            #expect(screen.presentedShows("Deletion Scheduled"), "\(screen.labels)")
            let alone = try await Self.keeps { screen.alert == nil && screen.presentedShows("Deletion Scheduled") }
            #expect(alone, "no \"Signed Out\" beside it")
            try await Self.press("Done", in: { screen.presentedView }, until: { screen.root.presentedViewController == nil })
            let quiet = try await Self.keeps { screen.root.presentedViewController == nil }
            #expect(quiet, "nor after it")
        }
    }

    @Test("The sign-out after a failed age check brings no second message, and the next sign-out is told again")
    func failedAgeCheckIsQuiet() async throws {
        let blocked = UserDefaults.standard.object(forKey: AgeAndTermsConsent.ineligibleUntilKey)
        defer { UserDefaults.standard.set(blocked, forKey: AgeAndTermsConsent.ineligibleUntilKey) }
        AgeAndTermsConsent.blockDevice()
        try await shown { screen in
            // Not before the screens are up: the app would first ask the server for an earlier yes, and end this session.
            UserDefaults.standard.set(false, forKey: AgeAndTermsConsent.completedKey)
            let refusal = "We can\u{2019}t create a TabMail account for you"
            try await ThreadChatTests.wait { ThreadChatTests.shows(refusal, in: screen.view) }
            try #require(ThreadChatTests.shows(refusal, in: screen.view), "control: the refusal is up: \(screen.labels)")
            let before = AISubscriptionGate.shared.signInGeneration
            try await Self.press("OK", in: { screen.view }, until: { !TabMailAuthService.hasSession() })
            try #require(!TabMailAuthService.hasSession(), "OK signs out")
            let quiet = try await Self.keeps { screen.alert == nil }
            #expect(quiet, "the user has just read why")
            #expect(AISubscriptionGate.shared.signInGeneration == before + screen.once, "the sign-out was handled, once")

            try Self.storeSession("user-a")
            NotificationCenter.default.post(name: .tabMailDidSignIn, object: nil)
            #expect(TabMailAuthService.completeSession(mode: .deactivate))
            try await ThreadChatTests.wait { screen.alert != nil }
            #expect(screen.alert?.title == "Signed Out", "\(screen.labels)")
        }
    }

    /// The whole way through the app's own sheet; only the server's answers are made up.
    @Test("A sign-in in the sheet closes it, and the terms count as passed only if this user passed them",
          arguments: [true, false])
    func sheetSignIn(newUserPassedTerms: Bool) async throws {
        try await shown(signedInAs: nil, passed: false) { screen in
            UserDefaults.standard.set(newUserPassedTerms ? true : nil, forKey: Self.consentKey("user-b"))
            let session = try Self.session("user-b")
            TabMailAuthService._setSignInTransportForTesting { request in
                let url = request.url!
                let answer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (url.path.hasSuffix("/verify") ? session : Data("{}".utf8), answer)
            }
            defer { TabMailAuthService._setSignInTransportForTesting(nil) }

            var signedIn: [String?] = []
            let observer = NotificationCenter.default.publisher(for: .tabMailDidSignIn).sink { _ in
                signedIn.append(TabMailAuthService.getSession()?.userId)
            }
            defer { observer.cancel() }

            try await Self.press(Self.signInRow, in: { screen.view }, until: { screen.presentedShows("Sign in with Email") })
            try await Self.press("Sign in with Email", in: { screen.presentedView }, until: { screen.presentedShows("Enter your email") })
            try await Self.type("session@example.com", in: screen)
            try await Self.press("Send verification code", in: { screen.presentedView }, until: { screen.presentedShows("Check your email") })
            try await Self.type("123456", in: screen)
            try await Self.press("Verify code", in: { screen.presentedView }, until: { !signedIn.isEmpty })

            #expect(signedIn == ["user-b"], "one signal, sent when the session is stored")
            #expect(Self.passedTerms == newUserPassedTerms, "the earlier user's yes is not the new one's")
            guard newUserPassedTerms else {
                // The app then asks the server for an earlier yes and ends this session, which has run out.
                try await ThreadChatTests.settle()
                #expect(!screen.presentedShows("Check your email"), "the sheet is closed: \(screen.labels)")
                #expect(!Self.passedTerms)
                return
            }
            try await ThreadChatTests.wait { screen.root.presentedViewController == nil && ThreadChatTests.shows("Compose", in: screen.view) }
            #expect(screen.root.presentedViewController == nil, "the sheet is closed: \(screen.labels)")
            #expect(ThreadChatTests.shows("Compose", in: screen.view), "the inbox is there: \(screen.labels)")
            #expect(TabMailAuthService.getSession()?.userId == "user-b", "still signed in")
        }
    }

    @Test("A sign-in leaves the signed-out screens")
    func signInIsHeard() async throws {
        try await shown(signedInAs: nil, passed: false) { screen in
            try await ThreadChatTests.wait { ThreadChatTests.shows(Self.signInRow, in: screen.view) }
            try #require(ThreadChatTests.shows(Self.signInRow, in: screen.view), "control: signed out: \(screen.labels)")
            try #require(!Self.passedTerms, "control: nobody is signed in")

            try Self.storeSession("user-a")
            NotificationCenter.default.post(name: .tabMailDidSignIn, object: nil)
            #expect(Self.passedTerms, "the screen has taken over the user's earlier yes to the terms")
            screen.drawAgain()
            try await ThreadChatTests.wait { !ThreadChatTests.shows(Self.signInRow, in: screen.view) }
            #expect(!ThreadChatTests.shows(Self.signInRow, in: screen.view), "the signed-out screens are gone: \(screen.labels)")
        }
    }

    // MARK: - The app around it

    private static var passedTerms: Bool { UserDefaults.standard.bool(forKey: AgeAndTermsConsent.completedKey) }

    private static func consentKey(_ user: String) -> String { "consent_gate_\(user)" }

    private static func session(_ user: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "access_token": "run-out", "refresh_token": "", "expires_at": Int(Date().timeIntervalSince1970) - 3600,
            "user": ["id": user, "email": "session@example.com"],
        ] as [String: Any])
    }

    private static func storeSession(_ user: String) throws {
        _ = try TabMailSessionStore.shared.installNewSession(session(user))
    }

    /// Whether `condition` holds for a second and a half.
    private static func keeps(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<15 {
            guard condition() else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// Types into the sheet's field once it is the only one there and empty: the page before it takes a moment to leave.
    private static func type(_ words: String, in screen: Screen) async throws {
        func texts(_ view: UIView) -> [String] {
            ((view as? UITextField).map { [$0.text ?? ""] } ?? []) + view.subviews.flatMap(texts)
        }
        try await ThreadChatTests.wait { screen.presentedView.map(texts) == [""] }
        let typed = screen.presentedView.map { ThreadChatTests.type(words, in: $0) }
        try #require(typed == true, "control: typed: \(screen.labels)")
        try await ThreadChatTests.settle()
        #expect(screen.presentedView.map(texts) == [words], "control: the page has the words")
    }

    /// Presses the button `label` until `done`: the press of a button that goes away with it reports that it failed.
    private static func press(_ label: String, in view: () -> UIView?, until done: () -> Bool) async throws {
        try await ThreadChatTests.wait {
            if !done() { _ = view().map { HostedAccessibility.activate(labelled: label, in: $0) } }
            return done()
        }
        let there = view().map { HostedAccessibility.labels(in: $0).joined(separator: " | ") } ?? "no screen"
        try #require(done(), "\(label): \(there)")
    }

    /// How many start screens beside the test's own handle a sign-out: the host's goes on listening while it is set aside.
    private static func otherListeners() -> Int {
        let before = AISubscriptionGate.shared.signInGeneration
        NotificationCenter.default.post(name: .tabMailDidSignOut, object: nil)
        return AISubscriptionGate.shared.signInGeneration - before
    }

    @MainActor
    private struct Screen {
        let window: UIWindow
        let store: NavigationStore
        /// The handlings one sign-out gets when each start screen takes it once.
        let once: Int

        var root: UIViewController { window.rootViewController! }
        var view: UIView { root.view }
        var presentedView: UIView? { root.presentedViewController?.view }
        var labels: String {
            (HostedAccessibility.labels(in: view) + ["over it:"] + (presentedView.map { HostedAccessibility.labels(in: $0) } ?? []))
                .prefix(40).joined(separator: " | ")
        }
        func presentedShows(_ words: String) -> Bool { presentedView.map { ThreadChatTests.shows(words, in: $0) } ?? false }
        var alert: UIAlertController? {
            var next = root.presentedViewController
            while let controller = next {
                if let alert = controller as? UIAlertController { return alert }
                next = controller.presentedViewController
            }
            return nil
        }

        /// The account list the start screen reads changes, and the screen is drawn at once.
        func drawAgain() {
            store.accounts[0].displayName += "."
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    /// Runs `body` with the app's root view up and one mail account added. `user` is signed in, nil for nobody;
    /// `passed` is what the app has stored about the terms. "user-a" has passed them once.
    /// `beforeTheScreen` runs when the host's start screen already listens and the test's own does not yet.
    private func shown(signedInAs user: String? = "user-a", passed: Bool = true, beforeTheScreen: @MainActor @escaping () -> Void = {}, body: @MainActor @escaping (Screen) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let used = UsedAppForTesting()
        let consentKeys = ["user-a", "user-b"].map(Self.consentKey)
        let consents = consentKeys.map { UserDefaults.standard.object(forKey: $0) }
        ChatPillState.shared.removeAllSessions()
        defer {
            for (key, value) in zip(consentKeys, consents) { UserDefaults.standard.set(value, forKey: key) }
            used.restore()
            saved.restore()
            ChatPillState.shared.removeAllSessions()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: false)
        UserDefaults.standard.set(true, forKey: Self.consentKey("user-a"))
        let account = try FolderEpochTestFixture.makeAccount(id: "sign-in-signal", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "INBOX", role: .inbox, pool: pool)

        // The host's own root view hears the same signals and resets the same marks.
        try await TestHostRoot.setAside {
            try await SignedInUserForTesting.withNobody {
                let others = Self.otherListeners()
                UserDefaults.standard.set(passed, forKey: AgeAndTermsConsent.completedKey)
                if let user { try Self.storeSession(user) }
                beforeTheScreen()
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
                    let screen = Screen(window: window, store: store, once: others + 1)
                    try await ThreadChatTests.wait { store.isInitialLoadComplete && !store.accounts.isEmpty }
                    try #require(!store.accounts.isEmpty, "control: the mail account is there")
                    try await ThreadChatTests.settle()
                    try await body(screen)
                }
            }
        }
    }
}
