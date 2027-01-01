/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// "Re-send message" on an edit of the draft, in the real compose view with the model faked: each answer adds one sentence
/// to the text it is given. An edit that was stopped or failed changed nothing, so nothing is put back before it goes out
/// again; an edit that worked still starts from the draft it was asked about (#2476).
@MainActor
@Suite("Compose re-send keeps the draft", .serialized, .processGlobalState)
struct ComposeResendTests {
    enum End: String, Sendable, CaseIterable {
        case answered, stopped, failed
        /// Fails when the test lets it.
        case failedLater
    }

    nonisolated static let start = "Hi Kim."
    nonisolated static let typed = " Bring a laptop."
    nonisolated static func request(_ thing: String) -> String { "Mention the \(thing)." }
    nonisolated static func sentence(_ thing: String) -> String { " The \(thing) is ready." }
    nonisolated static let things = ["agenda", "venue"]

    private final class Model: Sendable {
        let http = FakeHTTP.Scenario()
        let held = DispatchSemaphore(value: 0)
        /// How the next request for each thing ends.
        private let ends = Mutex<[String: End]>([:])
        private let all = Mutex<[String]>([])
        /// The earlier edits each request tells the model about.
        private let told = Mutex<[String]>([])
        var given: [String] { all.withLock { $0 } }
        var history: [String] { told.withLock { $0 } }
        func next(_ thing: String, _ end: End) { ends.withLock { $0[thing] = end } }
        /// The subject an edit about a thing also writes; "" leaves the email's as it is.
        private let subjects = Mutex<[String: String]>([:])
        func write(subject: String, with thing: String) { subjects.withLock { $0[thing] = subject } }

        init() {
            http.register(path: "/completions/chat", method: "POST") { [self] request in
                let vars = (try? PrivacyToolLoopTests.messages(request.body))?.first { $0["current_body"] != nil }
                let body = vars?["current_body"] as? String ?? "NO BODY"
                let asked = vars?["user_request"] as? String
                let thing = ComposeResendTests.things.compactMap { thing in
                    (asked ?? "").range(of: ComposeResendTests.request(thing), options: .backwards).map { (thing, $0.lowerBound) }
                }.max { $0.1 < $1.1 }?.0 ?? "nothing"
                all.withLock { $0.append("\(thing) on [\(body)]") }
                told.withLock { $0.append(vars?["edit_conversation_history"] as? String ?? "NO HISTORY") }
                let edit: [String: Any] = [
                    "response": "Added the \(thing).", "add_to": [], "remove_to": [], "add_cc": [], "remove_cc": [],
                    "add_bcc": [], "remove_bcc": [], "subject": subjects.withLock { $0[thing] ?? "" },
                    "body": body + ComposeResendTests.sentence(thing),
                    "text_message": "Short \(thing).", "change_command": ""
                ]
                let raw = String(decoding: try! JSONSerialization.data(withJSONObject: edit), as: UTF8.self)
                let reply = PrivacyToolLoopTests.stream(["assistant": raw])
                switch ends.withLock({ $0[thing] ?? .answered }) {
                case .answered: return reply
                case .failed: return .status(400)
                case .failedLater: return .parked { [held] in _ = held.wait(timeout: .now() + 90); return .status(400) }
                case .stopped: return .parked { [held] in _ = held.wait(timeout: .now() + 90); return reply }
                }
            }
        }
    }

    private struct Host: View {
        let card: ComposeView
        @State var isOpen = true
        var body: some View { Color.clear.fullScreenCover(isPresented: $isOpen) { card } }
    }

    @MainActor
    private struct Card {
        let controller: UIViewController
        let model: Model
        let pool: DatabasePool
        let draftId: String
        let text: UITextView

        var view: UIView { controller.presentedViewController?.view ?? controller.view }
        func saved() async throws -> String {
            try await pool.read { [draftId] in try Draft.fetchOne($0, key: draftId)?.body } ?? "(no saved draft)"
        }
        func savedSubject() async throws -> String {
            try await pool.read { [draftId] in try Draft.fetchOne($0, key: draftId)?.subject } ?? "(no saved draft)"
        }
        /// The earlier edits saved with the draft.
        func savedEdits() async throws -> [String] {
            try await pool.read { [draftId] in try Draft.fetchOne($0, key: draftId)?.editHistory.map(\.userRequest) } ?? []
        }
        private func textViews(_ view: UIView) -> [UITextView] {
            ((view as? UITextView).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(textViews)
        }
        func press(_ id: String) async throws {
            try await ThreadChatTests.wait { HostedAccessibility.identifiers(in: view).contains(id) }
            let pressed = HostedAccessibility.activate(id, in: view)
            try #require(pressed, "control: \(id) takes a tap")
            try await Task.sleep(for: .milliseconds(700))
        }
        func openChat() async throws { try await press("chatPill") }
        func closeChat() async throws { try await press("chatClose") }

        /// Types at the end of the email's text, as the keyboard does.
        func typeInTheEmail(_ words: String) async throws {
            text.becomeFirstResponder()
            text.selectedTextRange = text.textRange(from: text.endOfDocument, to: text.endOfDocument)
            text.insertText(words)
            try await Task.sleep(for: .milliseconds(400))
        }

        /// The request about `thing` is out: it ends as `end`. A stopped one's answer still comes, after Stop.
        func finish(_ thing: String, _ end: End) async throws {
            if end == .stopped {
                try await ThreadChatTests.settle()
                try await press("chatStop")
                model.held.signal()
            }
            try await ThreadChatTests.wait { !ActiveAgentTracker.shared.anyWorking }
            try await ThreadChatTests.settle()
        }

        func ask(_ thing: String, _ end: End) async throws {
            try await send(thing, end)
            try await finish(thing, end)
        }

        func send(_ thing: String, _ end: End) async throws {
            model.next(thing, end)
            let field = try #require(textViews(view).first { $0 !== text }, "control: the chat's field")
            field.text = ComposeResendTests.request(thing)
            field.delegate?.textViewDidChange?(field)
            try await ThreadChatTests.settle()
            let before = model.given.count
            try await press("chatSend")
            try await ThreadChatTests.wait { model.given.count > before }
            try #require(model.given.count > before, "control: the edit went out")
        }

        /// "Re-send message", or `title`, on the question about `thing`; the new request ends as `end`.
        func resend(_ thing: String, _ end: End = .answered, title: String = "Re-send message") async throws {
            try await sendAgain(thing, end, title: title)
            try await finish(thing, end)
        }

        /// Chosen again while the draft is still held by the request that was stopped.
        func sendAgain(_ thing: String, _ end: End, title: String = "Re-send message") async throws {
            model.next(thing, end)
            let before = model.given.count
            for _ in 0..<10 where model.given.count == before {
                try await choose(title, on: thing)
                for _ in 0..<20 where model.given.count == before { try await Task.sleep(for: .milliseconds(100)) }
            }
            try #require(model.given.count == before + 1, "control: the edit went out again, once")
        }

        /// Touches and holds the last question about `thing` and takes `title` from its menu.
        func choose(_ title: String, on thing: String) async throws {
            let words = ComposeResendTests.request(thing)
            let bubble = try #require(
                HostedAccessibility.elements(under: view).last { $0.isAccessibilityElement && ($0.accessibilityLabel ?? "").contains(words) },
                "control: the question is on the page")
            let window = try #require(view.window)
            let center = CGPoint(x: bubble.accessibilityFrame.midX, y: bubble.accessibilityFrame.midY)
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
            func actions(_ menu: UIMenu) -> [UIAction] {
                menu.children.flatMap { child in (child as? UIAction).map { [$0] } ?? (child as? UIMenu).map(actions) ?? [] }
            }
            var offered: [String] = []
            for holder in views(window) {
                for case let interaction as UIContextMenuInteraction in holder.interactions {
                    let point = holder.convert(center, from: window)
                    guard holder.bounds.contains(point), let delegate = interaction.delegate,
                          let configuration = delegate.contextMenuInteraction(interaction, configurationForMenuAtLocation: point),
                          let block = configuration.value(forKey: "actionProvider") as AnyObject? else { continue }
                    typealias Provider = @convention(block) (NSArray) -> UIMenu?
                    let items = unsafeBitCast(block, to: Provider.self)([]).map(actions) ?? []
                    offered += items.map(\.title)
                    if let item = items.first(where: { $0.title == title }) {
                        item.performWithSender(nil, target: nil)
                        return
                    }
                }
            }
            Issue.record("control: the menu offers \(title); offered: \(offered)")
            throw CancellationError()
        }
    }

    /// Opens a new email's compose view and runs `body` on it; `reopened` runs on the same draft opened again, its chat
    /// read back from the device.
    private func withCard(
        suggestion: Bool = false,
        _ body: @escaping @MainActor (Card) async throws -> Void,
        reopened: (@MainActor (Card) async throws -> Void)? = nil
    ) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let model = Model()
        defer { for _ in 0..<8 { model.held.signal() }; model.http.close() }
        try await ChatPrivacyRuntimeTests().withPillRequests(to: model.http) {
            let pool = try #require(AppDatabase.shared.withLock { $0?.dbPool })
            let account = try FolderEpochTestFixture.makeAccount(id: "resend", provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "Drafts", role: .drafts, pool: pool)
            let store = NavigationStore()
            store.accounts = [account]
            let draftId = "resend-\(UUID().uuidString)"
            for step in [body, reopened].compactMap({ $0 }) {
                let card = ComposeView(
                    suggestedBody: suggestion ? Self.start : nil, account: account, prefillTo: ["kim@example.com"],
                    prefillSubject: "Offsite", prefillBody: suggestion ? nil : Self.start,
                    prefillDraftId: draftId)
                let host = Host(card: card).environment(store).environment(\.hasTabMailSession, true)
                try await ThreadChatTests.mount(host) { root in
                    let controller = try #require(root.window?.rootViewController)
                    @MainActor func find(_ view: UIView) -> UITextView? {
                        (view as? UITextView).flatMap { $0.isEditable && $0.text.hasPrefix(Self.start) ? $0 : nil }
                            ?? view.subviews.lazy.compactMap(find).first
                    }
                    try await ThreadChatTests.wait { controller.presentedViewController.flatMap { find($0.view) } != nil || suggestion }
                    try await Task.sleep(for: .milliseconds(1500))
                    // A shown suggestion is no text field yet.
                    let text = try #require(
                        controller.presentedViewController.flatMap { find($0.view) } ?? (suggestion ? UITextView() : nil),
                        "control: the email's text field")
                    let opened = Card(controller: controller, model: model, pool: pool, draftId: draftId, text: text)
                    do { try await step(opened) } catch { await close(controller); throw error }
                    await close(controller)
                }
                ChatPillState.shared.removeAllSessions()
            }
        }
    }

    private func close(_ controller: UIViewController) async {
        controller.dismiss(animated: false)
        try? await Task.sleep(for: .milliseconds(500))
    }

    nonisolated static let afterAgenda = start + sentence("agenda")

    /// An edit that worked, a sentence typed before or after the one that did not finish, then Re-send on that one.
    @Test("Re-send of an edit that did not finish keeps the earlier edit and the typed text", arguments: [
        (End.stopped, true), (.stopped, false), (.failed, true), (.failed, false)
    ])
    func unfinished(end: End, typedBefore: Bool) async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            if !typedBefore { try await card.ask("venue", end) }
            try await card.closeChat()
            try await card.typeInTheEmail(Self.typed)
            try await card.openChat()
            if typedBefore { try await card.ask("venue", end) }
            try await card.resend("venue")
            let right = Self.afterAgenda + Self.typed + Self.sentence("venue")
            let shown = card.text.text
            let saved = try await card.saved()
            #expect(shown == right)
            #expect(saved == right)
            let history = card.model.history
            try #require(history.count == 3)
            #expect(history[2] == history[1], "the model is told the same earlier edits as the first time")
        }
    }

    /// The re-sent edit does not finish either, and goes out once more.
    @Test("Re-send that does not finish keeps the text, and the next one too", arguments: [End.stopped, .failed])
    func unfinishedAgain(end: End) async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.closeChat()
            try await card.typeInTheEmail(Self.typed)
            try await card.openChat()
            try await card.ask("venue", end)
            try await card.resend("venue", end)
            let kept = card.text.text
            #expect(kept == Self.afterAgenda + Self.typed)
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.typed + Self.sentence("venue"))
        }
    }

    /// The model answers a stopped edit after Stop: the draft stays, shown and saved, and Re-send starts from it.
    @Test("An answer that comes after Stop changes nothing, and Re-send is right then too")
    func answerAfterStop() async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .stopped)
            // Long enough for the answer to be read: it was let go at Stop.
            try await Task.sleep(for: .seconds(2))
            let shown = card.text.text
            let saved = try await card.saved()
            #expect(shown == Self.afterAgenda)
            #expect(saved == Self.afterAgenda)
            try await card.resend("venue")
            let after = card.text.text
            #expect(after == Self.afterAgenda + Self.sentence("venue"))
        }
    }

    /// Stop between the draft's change and the answer's storing, with the database held so that the moment lasts: the
    /// edit worked. Re-send waits for that request to end and makes it again on the draft it was asked about.
    @Test("Stop after the draft has changed counts as an edit that worked")
    func stopAfterTheChange() async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.send("venue", .stopped)
            try await ThreadChatTests.settle()
            let holding = DispatchSemaphore(value: 0), letGo = DispatchSemaphore(value: 0)
            defer { letGo.signal() }
            DispatchQueue.global().async { [pool = card.pool] in
                try? pool.write { _ in holding.signal(); _ = letGo.wait(timeout: .now() + 20) }
            }
            try await ThreadChatTests.wait { holding.wait(timeout: .now()) == .success }
            card.model.held.signal()
            let edited = Self.afterAgenda + Self.sentence("venue")
            try await ThreadChatTests.wait { card.text.text == edited }
            let changed = card.text.text
            try #require(changed == edited, "control: the draft has changed before Stop")
            try await card.press("chatStop")
            letGo.signal()
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == edited, "the edit is in the email once")
        }
    }

    @Test("Re-send of the email's first edit, not finished, keeps the typed text", arguments: [End.stopped, .failed])
    func firstEdit(end: End) async throws {
        try await withCard { card in
            try await card.typeInTheEmail(Self.typed)
            try await card.openChat()
            try await card.ask("venue", end)
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.start + Self.typed + Self.sentence("venue"))
        }
    }

    /// An edit that worked is made again on the draft it was asked about, also after one that did not finish was re-sent.
    @Test("Re-send of an edit that worked starts from the draft it was asked about", arguments: [false, true])
    func finished(afterAnUnfinishedOne: Bool) async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", afterAnUnfinishedOne ? .failed : .answered)
            if afterAnUnfinishedOne { try await card.resend("venue") }
            try await card.resend("venue")
            let shown = card.text.text
            let saved = try await card.saved()
            #expect(shown == Self.afterAgenda + Self.sentence("venue"))
            #expect(saved == shown, "the new result is saved, once")
        }
    }

    /// An edit that worked is re-sent and does not finish: the draft is back to what it was before that edit, and so is
    /// what the model is told. The next Re-send makes the edit once.
    @Test("Re-send of an edit that worked, not finished, then Re-send again", arguments: [End.stopped, .failed])
    func finishedThenUnfinished(end: End) async throws {
        try await withCard { card in
            card.model.write(subject: "New venue", with: "venue")
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            let changed = try await card.savedSubject()
            try #require(changed == "New venue", "control: the edit changed the subject too")
            try await card.resend("venue", end)
            let back = card.text.text
            let saved = try await card.saved()
            let subject = try await card.savedSubject()
            #expect(back == Self.afterAgenda)
            #expect(saved == Self.afterAgenda, "the saved draft is the one on the screen")
            #expect(subject == "Offsite", "its subject too")
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.sentence("venue"))
            let history = card.model.history
            try #require(history.count == 4)
            #expect(history[3] == history[1], "the model is told the same earlier edits as the first time")
        }
    }

    /// The same, with the draft closed in between and its chat and edits read back from the device.
    @Test("Re-send of an edit that worked, not finished, in a draft opened again", arguments: [End.stopped, .failed])
    func finishedThenUnfinishedOpenedAgain(end: End) async throws {
        try await withCard({ card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            try await card.resend("venue", end)
        }, reopened: { card in
            let opened = card.text.text
            #expect(opened == Self.afterAgenda)
            try await card.openChat()
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.sentence("venue"), "the edit is in the email once")
            let history = card.model.history
            try #require(history.count == 4)
            #expect(history[3] == history[1], "the model is told the same earlier edits as the first time")
        })
    }

    /// The draft's only edit worked, is re-sent and does not finish: the email is as it was opened, so leaving it saves nothing.
    @Test("Re-send of the email's only edit, which worked, not finished, in a draft opened again", arguments: [End.stopped, .failed])
    func onlyEditThenUnfinishedOpenedAgain(end: End) async throws {
        try await withCard({ card in
            try await card.openChat()
            try await card.ask("venue", .answered)
            try await card.resend("venue", end)
            let back = card.text.text
            #expect(back == Self.start)
        }, reopened: { card in
            let opened = card.text.text
            #expect(opened == Self.start, "the draft opens as the person left it")
            try await card.openChat()
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.start + Self.sentence("venue"), "the edit is in the email once")
        })
    }

    /// "Rewind and re-send" puts an earlier draft back in the same way.
    @Test("Rewind to an edit that worked, not finished, in a draft opened again", arguments: [End.stopped, .failed])
    func rewoundThenUnfinishedOpenedAgain(end: End) async throws {
        try await withCard({ card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            try await card.resend("agenda", end, title: "Rewind and re-send")
            let edits = try await card.savedEdits()
            #expect(edits.isEmpty, "the edits below go with the draft they made")
        }, reopened: { card in
            let opened = card.text.text
            #expect(opened == Self.start)
            try await card.openChat()
            try await card.resend("agenda")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda, "the edit is in the email once")
        })
    }

    /// Stop while the draft that was put back is being saved, with the database held so that the moment lasts.
    @Test("Stop during the save of the draft put back leaves screen, saved draft and edits alike")
    func stopDuringTheSave() async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            let holding = DispatchSemaphore(value: 0), letGo = DispatchSemaphore(value: 0)
            defer { letGo.signal() }
            DispatchQueue.global().async { [pool = card.pool] in
                try? pool.write { _ in holding.signal(); _ = letGo.wait(timeout: .now() + 20) }
            }
            try await ThreadChatTests.wait { holding.wait(timeout: .now()) == .success }
            card.model.next("venue", .stopped)
            try await card.choose("Re-send message", on: "venue")
            try await ThreadChatTests.wait { card.text.text == Self.afterAgenda }
            try await ThreadChatTests.settle()
            try await card.press("chatStop")
            let before = try await card.saved()
            try #require(before == Self.afterAgenda + Self.sentence("venue"), "control: Stop comes before the save")
            letGo.signal()
            card.model.held.signal()
            for _ in 0..<50 where try await card.saved() != Self.afterAgenda { try await Task.sleep(for: .milliseconds(100)) }
            let shown = card.text.text
            let saved = try await card.saved()
            let edits = try await card.savedEdits()
            #expect(shown == Self.afterAgenda)
            #expect(saved == Self.afterAgenda)
            #expect(edits == [Self.request("agenda")])
            try await card.resend("venue")
            let after = card.text.text
            #expect(after == Self.afterAgenda + Self.sentence("venue"))
        }
    }

    /// The draft put back can't be saved: the person is told as for every save of the chat, and the edit goes on.
    @Test("A failed save of the draft put back warns, and the edit goes on")
    func saveFails() async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER putBackFails BEFORE UPDATE ON draft WHEN NEW.body = '\(Self.afterAgenda)'
                    BEGIN SELECT RAISE(ABORT, 'made up'); END
                    """)
            }
            let warning = DynamicIslandChat.autoSaveWarning(.updateSaveFailed)
            #expect(!ThreadChatTests.shows(warning, in: card.view), "control: no warning before")
            try await card.resend("venue")
            let shown = card.text.text
            let saved = try await card.saved()
            #expect(ThreadChatTests.shows(warning, in: card.view))
            #expect(shown == Self.afterAgenda + Self.sentence("venue"))
            #expect(saved == shown)
        }
    }

    /// The chat is closed while the re-sent edit runs, which then fails: nothing says that the draft was updated, and the
    /// chat opened again tells the model the edits the draft holds.
    @Test("A re-sent edit that fails behind a closed chat announces no draft, and the next one is right")
    func failsBehindAClosedChat() async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", .answered)
            try await card.sendAgain("venue", .failedLater)
            let key = try #require(ActiveAgentTracker.shared.workingSessions.first, "control: the edit runs")
            try await card.closeChat()
            card.model.held.signal()
            try await card.finish("venue", .failedLater)
            let announced = ActiveAgentTracker.shared.consumePendingResponse(key)
            #expect(announced == nil)
            try await card.openChat()
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.sentence("venue"))
            let history = card.model.history
            try #require(history.count == 4)
            #expect(history[3] == history[1], "the model is told the same earlier edits as the first time")
        }
    }

    /// While a suggestion is shown, no edit of it is saved as a draft, and neither is what Re-send puts back.
    @Test("Re-send of an edit of a shown suggestion saves no draft", arguments: [End.answered, .failed])
    func suggestionIsNotSaved(end: End) async throws {
        try await withCard(suggestion: true) { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.resend("agenda", end)
            let given = card.model.given
            #expect(given == Array(repeating: "agenda on [\(Self.start)]", count: 2), "control: put back, and sent")
            let saved = try await card.saved()
            #expect(saved == "(no saved draft)")
        }
    }

    /// The same words asked twice: the second time does not finish, and the first one stays in the draft.
    @Test("Re-send of an unfinished edit with the words of one that worked", arguments: [End.stopped, .failed])
    func sameWords(end: End) async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("agenda", end)
            try await card.resend("agenda")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.sentence("agenda"))
        }
    }

    /// An earlier edit that did not finish does not make a later one that worked count as unfinished.
    @Test("Re-send of an edit that worked after one that did not finish", arguments: [End.stopped, .failed])
    func finishedAfterAnUnfinishedOne(end: End) async throws {
        try await withCard { card in
            try await card.openChat()
            try await card.ask("agenda", end)
            try await card.ask("venue", .answered)
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.start + Self.sentence("venue"))
        }
    }

    /// The draft is closed after the unfinished edit and opened again: the chat is read back from the device.
    @Test("Re-send of an unfinished edit in a draft opened again keeps the earlier edit", arguments: [End.stopped, .failed])
    func openedAgain(end: End) async throws {
        try await withCard({ card in
            try await card.openChat()
            try await card.ask("agenda", .answered)
            try await card.ask("venue", end)
        }, reopened: { card in
            let opened = card.text.text
            try #require(opened == Self.afterAgenda, "control: the saved draft is open")
            try await card.openChat()
            try await card.resend("venue")
            let shown = card.text.text
            #expect(shown == Self.afterAgenda + Self.sentence("venue"))
        })
    }
}
