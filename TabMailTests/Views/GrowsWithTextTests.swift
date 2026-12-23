/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// An editor that does not scroll is as tall as its text after every change of it, typed or made by the app, in a
/// scroll view (compose) and in a form (the settings screens) (ios#2103).
///
/// Without `growsWithText` these fail on iOS 26.0 only; later systems measure such an editor by themselves.
@Suite("An editor that does not scroll is as tall as its text", .serialized, .processGlobalState)
@MainActor
struct GrowsWithTextTests {
    private static let minHeight: CGFloat = 40

    enum Container: CaseIterable { case scrollView, form }

    @Observable @MainActor
    final class Model {
        var text = "one line"
    }

    private struct Screen: View {
        @Bindable var model: Model
        let container: Container

        var body: some View {
            switch container {
            case .scrollView: ScrollView { editor }
            case .form: Form { Section("Signature") { editor } }
            }
        }

        private var editor: some View {
            TextEditor(text: $model.text).growsWithText(model.text).frame(minHeight: GrowsWithTextTests.minHeight)
        }
    }

    @Test("Typing lines and deleting them", arguments: Container.allCases)
    func typing(in container: Container) async throws {
        try await withEditor(in: container) { _, editor in
            let view = try #require(editor())
            await Self.focus(view)
            view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
            for line in 2...9 { view.insertText("\nline \(line)") }
            await Self.expectFits(editor, "nine lines typed")
            for _ in 0..<("\nline 9".count * 6) { view.deleteBackward() }
            await Self.expectFits(editor, "six of them deleted")
            #expect(editor() === view, "typing keeps the same text view")
            #expect(view.isFirstResponder, "typing keeps the keyboard")
        }
    }

    @Test("Text the app puts in: longer, shorter, and the typed text put back", arguments: Container.allCases)
    func replacing(in container: Container) async throws {
        try await withEditor(in: container) { model, editor in
            let view = try #require(editor())
            await Self.focus(view)
            view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
            for line in 2...9 { view.insertText("\nline \(line)") }
            await Self.expectFits(editor, "nine lines typed")
            let typed = model.text
            #expect(typed.hasSuffix("line 9"), "control: the typed text reached the model")

            for (name, text) in [
                ("longer", (1...20).map { "app line \($0)" }.joined(separator: "\n")), ("shorter", "app line"), ("the typed text", typed),
            ] {
                model.text = text
                let shown = await Self.waitUntil { editor()?.text == text }
                #expect(shown, "control: \(name) is shown")
                await Self.expectFits(editor, name)
            }
        }
    }

    @Test("Composed characters (Korean, then a Japanese run that wraps) stay composed while the editor grows")
    func composing() async throws {
        try await withEditor(in: .scrollView) { model, editor in
            let view = try #require(editor())
            await Self.focus(view)
            view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
            view.insertText("\n")
            let run = String(repeating: "\u{306B}\u{307B}", count: 40)
            for composed in ["\u{314E}", "\u{D558}", "\u{D55C}", run] {
                view.setMarkedText(composed, selectedRange: NSRange(location: (composed as NSString).length, length: 0))
                await Self.expectFits(editor, "composing \(composed.prefix(3))")
                let marked = view.markedTextRange.flatMap { view.text(in: $0) }
                #expect(marked == composed, "the characters are still being composed")
            }
            view.insertText("\u{65E5}\u{672C}")
            await Self.expectFits(editor, "the word chosen")
            #expect(model.text == "one line\n\u{65E5}\u{672C}")
            #expect(editor() === view, "composing keeps the same text view")
        }
    }

    // MARK: - Harness

    private func withEditor(
        in container: Container, _ check: (Model, @escaping @MainActor () -> UITextView?) async throws -> Void
    ) async throws {
        let model = Model()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(model: model, container: container))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
        }
        let editor: @MainActor () -> UITextView? = { Self.textView(in: window) }
        _ = await Self.waitUntil { (editor()?.frame.height ?? 0) > 0 }
        try await check(model, editor)
    }

    /// SwiftUI learns of the focus a moment after the text view takes it, as when a user taps.
    private static func focus(_ view: UITextView) async {
        let focused = view.becomeFirstResponder()
        #expect(focused, "control: the editor takes the keyboard")
        try? await Task.sleep(for: .milliseconds(500))
    }

    private static func expectFits(_ editor: @escaping @MainActor () -> UITextView?, _ step: String) async {
        let needed = { () -> CGFloat in
            guard let view = editor() else { return .nan }
            return max(minHeight, view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude)).height)
        }
        let fits = await waitUntil { abs((editor()?.frame.height ?? 0) - needed()) <= 1 }
        #expect(fits, "\(step): the editor is \(editor()?.frame.height ?? 0) high and its text needs \(needed())")
    }

    private static func textView(in view: UIView) -> UITextView? {
        if let found = view as? UITextView { return found }
        for subview in view.subviews {
            if let found = textView(in: subview) { return found }
        }
        return nil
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
