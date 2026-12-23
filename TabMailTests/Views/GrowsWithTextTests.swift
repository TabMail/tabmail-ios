/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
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

    @Observable @MainActor
    final class TwoModels {
        var first = "one line"
        var second = "one line"
    }

    private struct TwoEditors: View {
        @Bindable var models: TwoModels

        var body: some View {
            ScrollView {
                TextEditor(text: $models.first).growsWithText(models.first).frame(minHeight: GrowsWithTextTests.minHeight)
                TextEditor(text: $models.second).growsWithText(models.second).frame(minHeight: GrowsWithTextTests.minHeight)
            }
        }
    }

    @Test("What is typed in one editor is not taken for the other's: the same text put into that one shows whole")
    func twoEditors() async throws {
        let models = TwoModels()
        try await withWindow(TwoEditors(models: models)) { window in
            _ = await Self.waitUntil { Self.textViews(in: window).count == 2 }
            let editors = Self.textViews(in: window)
            try #require(editors.count == 2)
            let second = try #require(editors.max { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY })
            await Self.focus(second)
            second.selectedRange = NSRange(location: (second.text as NSString).length, length: 0)
            for line in 2...9 { second.insertText("\nline \(line)") }
            await Self.expectFits({ second }, "typed in the second")
            #expect(models.first == "one line", "control: the first was not typed in")

            models.first = models.second
            let first: @MainActor () -> UITextView? = { Self.textViews(in: window).first { $0 !== second } }
            let shown = await Self.waitUntil { first()?.text == models.second }
            #expect(shown, "control: the first shows the text")
            await Self.expectFits(first, "put into the first")
        }
    }

    // MARK: - The settings screens

    private static let stored = (1...6).map { "stored line \($0)" }.joined(separator: "\n")

    @Test("The signature: a stored one shows whole, and it grows while typing")
    func signature() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("grows-with-text-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        var account = Account(emailAddress: "me@example.com", displayName: "Me", provider: .gmail)
        account.id = "acc-grows-with-text"
        account.signature = Self.stored
        let row = account
        try await pool.write { db in try row.insert(db) }
        let navigationStore = NavigationStore()
        navigationStore.accounts = [account]
        try await checkScreen(NavigationStack { AccountDetailView(account: account) }.environment(navigationStore))
    }

    @Test("A template's example reply: a stored one shows whole, and it grows while typing")
    func exampleReply() async throws {
        let store = PromptStore.shared
        let saved = store.templates
        store.applySyncedTemplates([ReplyTemplate(id: "grows-with-text", name: "Example", exampleReply: Self.stored)])
        defer { store.applySyncedTemplates(saved) }
        try await checkScreen(NavigationStack { TemplateDetailView(templateId: "grows-with-text") })
    }

    /// Finds the editor that holds the stored text, types in it, and takes the typed lines out again, so that the
    /// screen has nothing to save when it closes.
    private func checkScreen(_ screen: some View) async throws {
        try await withWindow(screen) { window in
            let editor: @MainActor () -> UITextView? = { Self.textViews(in: window).first { $0.text.hasPrefix(Self.stored) } }
            // A form makes only the rows on screen.
            for _ in 0..<20 where editor() == nil {
                try await Task.sleep(for: .milliseconds(200))
                if editor() == nil, let list = Self.first(UICollectionView.self, in: window) { list.contentOffset.y += 200 }
            }
            // Below iOS 26.5 the editor is built anew just after the screen puts the text in.
            try await Task.sleep(for: .seconds(1))
            let view = try #require(editor(), "control: the screen shows the stored text")
            await Self.expectFits(editor, "stored", minHeight: 0)
            await Self.focus(view)
            view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
            let typed = (1...8).map { "\ntyped \($0)" }.joined()
            let before = view.frame.height
            for character in typed { view.insertText(String(character)) }
            await Self.expectFits(editor, "typed", minHeight: 0)
            #expect((editor()?.frame.height ?? 0) > before + 40, "control: the typed lines need more room than \(before)")
            for _ in typed { view.deleteBackward() }
            #expect(view.text == Self.stored)
        }
    }

    // MARK: - Harness

    private func withEditor(
        in container: Container, _ check: (Model, @escaping @MainActor () -> UITextView?) async throws -> Void
    ) async throws {
        let model = Model()
        try await withWindow(Screen(model: model, container: container)) { window in
            let editor: @MainActor () -> UITextView? = { Self.first(UITextView.self, in: window) }
            _ = await Self.waitUntil { (editor()?.frame.height ?? 0) > 0 }
            try await check(model, editor)
        }
    }

    private func withWindow(_ screen: some View, _ check: (UIWindow) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
        }
        try await check(window)
    }

    /// SwiftUI learns of the focus a moment after the text view takes it, as when a user taps.
    private static func focus(_ view: UITextView) async {
        let focused = view.becomeFirstResponder()
        #expect(focused, "control: the editor takes the keyboard")
        try? await Task.sleep(for: .milliseconds(500))
    }

    private static func expectFits(_ editor: @escaping @MainActor () -> UITextView?, _ step: String, minHeight: CGFloat = minHeight) async {
        let needed = { () -> CGFloat in
            guard let view = editor() else { return .nan }
            return max(minHeight, view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude)).height)
        }
        let fits = await waitUntil { abs((editor()?.frame.height ?? 0) - needed()) <= 1 }
        #expect(fits, "\(step): the editor is \(editor()?.frame.height ?? 0) high and its text needs \(needed())")
    }

    private static func first<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let found = view as? V { return found }
        for subview in view.subviews {
            if let found = first(type, in: subview) { return found }
        }
        return nil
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
