/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// What must hold in compose's scroll view, on the real `ComposeView` (ios#1124):
/// - everything drawn in it can be reached with VoiceOver, also what appears after it opened (the
///   AI Suggestion box and its buttons);
/// - typing in a body taller than the screen keeps the cursor visible above the keyboard, wherever
///   in the body it is, with a few lines around it when it had to scroll there.
///
/// `.processGlobalState`: the compose reads the app's installed database, which each test installs
/// and puts back.
@Suite("Compose's scroll view: VoiceOver reaches its rows, and typing keeps the cursor visible", .serialized, .processGlobalState)
@MainActor
struct ComposeScrollContentTests {
    private static let suggested = "Yes, Tuesday works for me."
    /// The room compose keeps around the cursor when it scrolls to it (80 pt, less a point of rounding).
    private static let room: CGFloat = 79

    @Test("VoiceOver reaches compose's rows and the AI Suggestion box, and Use Suggestion puts it in the body")
    func voiceOverReachesTheSuggestion() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await withCompose(suggestedBody: Self.suggested) { window in
                let labels = { HostedAccessibility.labels(in: window) }
                let wanted = ["To:", "Cc/Bcc", "Subject:", "AI Suggestion", Self.suggested, "Dismiss", "Use Suggestion"]
                // The first read comes once the card has settled: a read before compose changes its
                // scroll view keeps the rows it found, so it would pass on a card that loses them.
                try await Task.sleep(for: .seconds(2))
                _ = await Self.waitUntil { Set(wanted).isSubset(of: Set(labels())) }
                let settled = labels()
                let missing = wanted.filter { !settled.contains($0) }
                #expect(missing.isEmpty, "missing for VoiceOver: \(missing), read: \(settled)")

                let button = try #require(
                    HostedAccessibility.spokenElements(under: window).first { $0.accessibilityLabel == "Use Suggestion" },
                    "Use Suggestion can be focused")
                let pressed = button.accessibilityActivate()
                #expect(pressed, "Use Suggestion takes a VoiceOver double tap")
                let filled = await Self.waitUntil { Self.textViews(in: window).contains { $0.text == Self.suggested } }
                #expect(filled, "the body holds the suggestion")
                let gone = await Self.waitUntil { !labels().contains("Use Suggestion") }
                #expect(gone, "the box is gone")
            }
        }
    }

    @Test("Typing at the end, the middle and the start of a long body keeps the cursor visible above the keyboard, with a few lines of room")
    func typingKeepsTheCursorVisible() async throws {
        let body = (0..<120).map { "Line \($0) of a long body" }.joined(separator: "\n")
        let keyboard = KeyboardFrame()
        try await withCompose(prefillBody: body) { window in
            let editor = try await Self.settledBody(in: window, containing: "Line 119")
            var ancestor = editor.superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            let scroll = try #require(ancestor as? UIScrollView, "control: the body sits in compose's scroll view")
            #expect(editor.frame.height > scroll.bounds.height, "control: the body is taller than the screen")
            let focused = editor.becomeFirstResponder()
            #expect(focused, "control: the body takes the keyboard")
            _ = await Self.waitUntil { keyboard.frame.height > 100 }
            #expect(keyboard.frame.height > 100, "control: the keyboard is on screen: \(keyboard.frame)")

            // The middle is reached from below and from above; both scroll, and neither end of the body
            // limits the room around the cursor there.
            for (place, fraction) in [("end", 1.0), ("middle", 0.5), ("start", 0.0), ("middle again", 0.5), ("end again", 1.0)] {
                editor.selectedRange = NSRange(location: Int(Double((editor.text as NSString).length) * fraction), length: 0)
                editor.insertText("x")
                let caret = { () -> CGRect in
                    guard let position = editor.selectedTextRange?.start else { return .null }
                    return editor.convert(editor.caretRect(for: position), to: nil)
                }
                let visible = { () -> Bool in
                    let top = scroll.convert(scroll.bounds, to: nil).minY
                    return caret().minY >= top - 1 && caret().maxY <= keyboard.frame.minY + 1
                }
                _ = await Self.waitUntil { visible() }
                try await Task.sleep(for: .milliseconds(500))
                let stays = visible()
                let above = caret().minY - scroll.convert(scroll.bounds, to: nil).minY
                let below = keyboard.frame.minY - caret().maxY
                #expect(stays, "\(place): the cursor \(caret()) is above the keyboard \(keyboard.frame)")
                if fraction == 0.5 {
                    #expect(min(above, below) >= Self.room, "\(place): \(above) above the cursor and \(below) below it")
                }
            }
            editor.resignFirstResponder()
        }
    }

    @Test("Compose's body grows with every line typed in it")
    func theBodyGrowsWhileTyping() async throws {
        try await withCompose(prefillBody: "First line") { window in
            let editor = try await Self.settledBody(in: window, containing: "First line")
            let focused = editor.becomeFirstResponder()
            #expect(focused, "control: the body takes the keyboard")
            // SwiftUI learns of the focus a moment later, as when a user taps.
            try await Task.sleep(for: .milliseconds(500))
            let start = editor.frame.height
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            for line in 2...12 { editor.insertText("\nLine \(line)") }
            let needed = editor.sizeThatFits(CGSize(width: editor.bounds.width, height: .greatestFiniteMagnitude)).height
            #expect(needed > start, "control: twelve lines need more than \(start)")
            let grew = await Self.waitUntil { editor.frame.height >= needed - 1 }
            #expect(grew, "the body is \(editor.frame.height) high and its text needs \(needed)")
            editor.resignFirstResponder()
        }
    }

    @Test("New lines at the end of the body keep the cursor above the keyboard, also once they pass it")
    func newLinesKeepTheCursorVisible() async throws {
        let keyboard = KeyboardFrame()
        try await withCompose(prefillBody: "First line") { window in
            let editor = try await Self.settledBody(in: window, containing: "First line")
            let focused = editor.becomeFirstResponder()
            #expect(focused, "control: the body takes the keyboard")
            _ = await Self.waitUntil { keyboard.frame.height > 100 }
            #expect(keyboard.frame.height > 100, "control: the keyboard is on screen: \(keyboard.frame)")
            try await Task.sleep(for: .milliseconds(500))
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            let top = editor.convert(editor.bounds, to: nil).minY
            var lost: [String] = []
            for line in 2...40 {
                editor.insertText("\nLine \(line)")
                // Long enough for the scroll to end; a cursor that is lost for good is still lost then.
                try await Task.sleep(for: .milliseconds(400))
                guard let position = editor.selectedTextRange?.start else { lost.append("line \(line): no cursor"); continue }
                let caret = editor.convert(editor.caretRect(for: position), to: nil)
                if caret.maxY > keyboard.frame.minY + 1 || caret.minY < 0 { lost.append("line \(line): \(caret)") }
            }
            #expect(lost.isEmpty, "the cursor was out of view (keyboard \(keyboard.frame)): \(lost)")
            #expect(top + editor.frame.height > keyboard.frame.minY, "control: the lines pass the keyboard")
            editor.resignFirstResponder()
        }
    }

    /// By the page's place in the window: an email cut off after the turn has its page beside the screen (ios#2475).
    @Test("Turned to landscape and back with the keyboard up, the email stands as it did before", arguments: [12, 40], [false, true])
    func standsRightAfterTurning(lines: Int, inCover: Bool) async throws {
        let keyboard = KeyboardFrame()
        let body = (1...lines).map { "Line \($0) typed by hand." }.joined(separator: "\n")
        try await withCompose(prefillBody: body, inCover: inCover) { window in
            let scene = try #require(window.windowScene)
            @MainActor func turn(_ way: UIInterfaceOrientationMask, wide: Bool) async throws {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: way))
                let turned = await Self.waitUntil { (window.bounds.width > window.bounds.height) == wide }
                try #require(turned, "control: the screen turned: \(window.bounds)")
                // The keyboard and the scroll to the cursor follow the turn.
                try await Task.sleep(for: .seconds(2))
            }
            let editor = try await Self.settledBody(in: window, containing: "Line \(lines) typed")
            let scroll = try #require(editor.enclosingUIScrollView(), "control: the body sits in compose's scroll view")
            let focused = editor.becomeFirstResponder()
            #expect(focused, "control: the body takes the keyboard")
            _ = await Self.waitUntil { keyboard.frame.height > 100 }
            #expect(keyboard.frame.height > 100, "control: the keyboard is on screen: \(keyboard.frame)")
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            editor.insertText("x")
            try await Task.sleep(for: .seconds(1))
            let before = scroll.convert(scroll.bounds, to: nil)

            do {
                try await turn(.landscapeRight, wide: true)
                let aside = scroll.convert(scroll.bounds, to: nil)
                #expect(aside.minX == 0 && aside.width == window.bounds.width, "in landscape the page fills the width: \(aside)")
                try await turn(.portrait, wide: false)
            } catch {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
                throw error
            }
            let after = scroll.convert(scroll.bounds, to: nil)
            #expect(after == before, "the page is \(after), before \(before)")
            let position = try #require(editor.selectedTextRange?.start, "control: the body has its cursor")
            let caret = editor.convert(editor.caretRect(for: position), to: nil)
            #expect(caret.minY >= before.minY && caret.maxY <= keyboard.frame.minY, "the cursor is above the keyboard: \(caret), \(keyboard.frame)")
            editor.resignFirstResponder()
        }
    }

    /// What a turn of the phone does to the page: its size changes in an animation, and the cursor is scrolled to twice meanwhile.
    @Test("Scrolled to twice while its size changes, the page ends with its new size and place", arguments: [50, 100, 150])
    func twoScrollsDuringATurn(gap: Int) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        scroll.contentSize = CGSize(width: 300, height: 3000)
        window.rootViewController?.view.addSubview(scroll)
        CaretAwareScroll.install(on: scroll)
        let upright = CGRect(x: 0, y: 0, width: 300, height: 500)
        UIView.animate(withDuration: 0.4) { scroll.frame = upright }
        scroll.scrollRectToVisible(CGRect(x: 0, y: 900, width: 2, height: 20), animated: true)
        try await Task.sleep(for: .milliseconds(gap))
        let last = CGRect(x: 0, y: 1200, width: 2, height: 20)
        scroll.scrollRectToVisible(last, animated: true)
        try await Task.sleep(for: .seconds(1))
        #expect(scroll.frame == upright, "the page is \(scroll.frame)")
        #expect(scroll.bounds.contains(last), "the second scroll's place shows: \(scroll.bounds)")
    }

    // MARK: - Harness

    /// The keyboard's frame as the system announces it, apart from anything the app computes.
    @MainActor
    private final class KeyboardFrame {
        private(set) var frame: CGRect = .zero
        private var observer: NSObjectProtocol?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
            ) { [weak self] note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated { if let end { self?.frame = end } }
            }
        }

        isolated deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }

    private func withCompose(
        suggestedBody: String? = nil, prefillBody: String? = nil, inCover: Bool = false, _ check: (UIWindow) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("compose-scroll-content-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        var account = Account(emailAddress: "me@example.com", displayName: "Me", provider: .gmail)
        account.id = "acc-compose-scroll"
        let row = account
        try await pool.write { db in try row.insert(db) }

        let navigationStore = NavigationStore()
        navigationStore.accounts = [account]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let compose = UIHostingController(rootView: ComposeView(
            suggestedBody: suggestedBody, offersStoredSuggestion: false, account: account, prefillBody: prefillBody).environment(navigationStore))
        window.rootViewController = inCover ? UIViewController() : compose
        window.makeKeyAndVisible()
        if inCover {
            compose.modalPresentationStyle = .fullScreen
            window.rootViewController?.present(compose, animated: false)
        }
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await check(window)
    }

    /// The body's editor once the card has settled. Below iOS 26.5 the editor is built anew just after compose puts the
    /// text in, so one found earlier can be on its way out.
    private static func settledBody(in window: UIWindow, containing text: String) async throws -> UITextView {
        _ = await waitUntil { textViews(in: window).contains { $0.text.contains(text) } }
        try await Task.sleep(for: .seconds(1))
        return try #require(textViews(in: window).first { $0.text.contains(text) }, "control: the body editor holds the text")
    }

    private static func textViews(in view: UIView) -> [UITextView] {
        ((view as? UITextView).map { [$0] } ?? []) + view.subviews.flatMap { textViews(in: $0) }
    }

    /// Bounded: a view that never gets there fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
