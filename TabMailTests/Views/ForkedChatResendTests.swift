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

/// A forked chat starts from the older chat's questions and answers. Whatever is done in it, the older chat stays as it is,
/// and a new chat never offers the retry of another one.
@MainActor
@Suite("A forked chat leaves the older chat as it is", .serialized, .processGlobalState)
struct ForkedChatResendTests {
    nonisolated static let things = ["apples", "pears", "plums", "grapes", "figs"]
    nonisolated static func question(_ thing: String) -> String { "Tell me about \(thing)." }
    nonisolated static func answer(_ thing: String) -> String { "Here is the news on \(thing)." }
    nonisolated static func pairs(_ things: String...) -> [String] { things.flatMap { ["asks \($0)", "answers \($0)"] } }

    private nonisolated static func line(_ text: String) -> String? {
        for thing in things {
            if text.contains(question(thing)) { return "asks \(thing)" }
            if text.contains(answer(thing)) { return "answers \(thing)" }
        }
        return nil
    }

    /// How the first request about one of the things goes wrong.
    enum Trouble: CaseIterable { case cutOff, failed }

    /// Answers each question, or edits the draft as asked; the first request about `thing` of `trouble` loses its connection
    /// in the middle of the answer, or is refused.
    private final class Model: Sendable {
        let http = FakeHTTP.Scenario()
        private let all = Mutex<[String]>([])
        private let lost = Mutex(false)
        var bodies: [String] { all.withLock { $0 } }

        init(_ trouble: (kind: Trouble, thing: String)?) {
            http.register(path: "/completions/chat", method: "POST") { [self] request in
                let body = String(decoding: request.body ?? Data(), as: UTF8.self)
                all.withLock { $0.append(body) }
                let edit = (try? PrivacyToolLoopTests.messages(request.body))?.first { $0["current_body"] != nil }
                let asking = edit?["user_request"] as? String ?? body
                let asked = ForkedChatResendTests.things.compactMap { thing in
                    asking.range(of: ForkedChatResendTests.question(thing), options: .backwards).map { (thing, $0.lowerBound) }
                }.max { $0.1 < $1.1 }?.0 ?? "nothing"
                let first = lost.withLock { was in defer { if asked == trouble?.thing { was = true } }; return !was }
                if let trouble, asked == trouble.thing, first {
                    return trouble.kind == .failed ? .status(400)
                        : .bytes(Data("event: final\ndata: {\"assistant\":\"this got cut o".utf8), contentType: "text/event-stream")
                }
                func json(_ object: [String: Any]) -> String {
                    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                }
                var answer = ForkedChatResendTests.answer(asked)
                if edit != nil {
                    answer = json([
                        "response": answer, "add_to": [], "remove_to": [], "add_cc": [], "remove_cc": [], "add_bcc": [], "remove_bcc": [],
                        "subject": "", "body": "See you at noon.", "text_message": "At noon.", "change_command": ""
                    ])
                }
                let text = json(["assistant": answer])
                return .bytes(Data("event: final\ndata: \(text)\n\n".utf8), contentType: "text/event-stream")
            }
        }
    }

    @MainActor
    private struct Chat {
        let host: ThreadChatTests.Host
        let view: UIView
        let model: Model
        let session: ChatPillState.Session

        var shown: [String] { session.chatMessages.compactMap { ForkedChatResendTests.line($0.content) } }

        func send() async throws {
            let before = model.bodies.count
            let sent = HostedAccessibility.activate("chatSend", in: view)
            try #require(sent, "control: Send takes a tap")
            try await ThreadChatTests.wait { model.bodies.count > before }
            try await finish()
        }

        /// The questions and answers the last request sent.
        func lastRequest() throws -> [String] {
            try ThreadChatTests.messages(#require(model.bodies.last)).compactMap { ForkedChatResendTests.line(ThreadChatTests.text($0)) }
        }

        var warnings: [String] { session.chatMessages.filter { $0.role == .warning }.map(\.content) }

        func finish() async throws {
            try await ThreadChatTests.wait { !ActiveAgentTracker.shared.anyWorking }
            try await ThreadChatTests.settle()
        }

        func ask(_ things: String...) async throws {
            for thing in things {
                let typed = ThreadChatTests.type(ForkedChatResendTests.question(thing), in: view)
                try #require(typed, "control: the chat has a field")
                try await ThreadChatTests.settle()
                try await send()
            }
        }

        /// The chat ends: it is opened again more than 30 s later.
        func end() async throws {
            host.expanded = false
            try await ThreadChatTests.settle()
            session.lastChatActivity = Date().addingTimeInterval(-31)
            host.expanded = true
            try await Task.sleep(for: .milliseconds(1500))
            try #require(session.chatMessages.isEmpty, "control: the chat has ended")
        }

        /// Turns to page `index` of the chats, as a swipe does.
        func turn(to index: Int) async throws {
            let pages = HostedAccessibility.elements(under: view).compactMap { $0 as? UIScrollView }.first { $0.isPagingEnabled }
            let pager = try #require(pages, "control: the chats are pages")
            pager.setContentOffset(CGPoint(x: pager.bounds.width * CGFloat(index), y: 0), animated: false)
            pager.delegate?.scrollViewDidEndDecelerating?(pager)
            try await Task.sleep(for: .milliseconds(800))
            try #require(session.activeSessionIndex == index, "control: page \(index) is in front")
        }

        /// Touches and holds the question about `thing` on the page in front and takes `title` from its menu, as the menu itself does it.
        func choose(_ title: String, of thing: String) async throws {
            let window = try #require(view.window)
            let words = ForkedChatResendTests.question(thing)
            let bubbles = HostedAccessibility.elements(under: view).filter {
                $0.isAccessibilityElement && ($0.accessibilityLabel ?? "").contains(words)
                    && window.bounds.contains(CGPoint(x: $0.accessibilityFrame.midX, y: $0.accessibilityFrame.midY))
            }
            try #require(!bubbles.isEmpty, "control: the question about \(thing) is on the page")
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
            func actions(_ menu: UIMenu) -> [UIAction] {
                menu.children.flatMap { child in (child as? UIAction).map { [$0] } ?? (child as? UIMenu).map(actions) ?? [] }
            }
            var offered: [String] = []
            for bubble in bubbles {
                let center = CGPoint(x: bubble.accessibilityFrame.midX, y: bubble.accessibilityFrame.midY)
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
                            try await ThreadChatTests.settle()
                            return
                        }
                    }
                }
            }
            Issue.record("control: the menu offers \(title); offered: \(offered)")
            throw CancellationError()
        }

        /// "Re-send message" on `thing`, and its new answer.
        func resend(_ thing: String) async throws {
            let before = model.bodies.count
            try await choose("Re-send message", of: thing)
            try await ThreadChatTests.wait { model.bodies.count > before }
            try await finish()
            // The delete runs beside the new request.
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// The chat `id` in each place it is kept.
    private struct Kept: Equatable, CustomStringConvertible {
        var chat: [String], history: [String], memory: Int
        var description: String { "chat=\(chat) history=\(history) memory=\(memory)" }
    }

    private static func kept(_ id: String, ids: [String]) async throws -> Kept {
        let (turns, history) = try await AppDatabase.dbPool.read { db in
            (try ChatTurn.filter(Column("sessionId") == id).order(Column("timestamp")).fetchAll(db),
             try ChatHistoryTurn.filter(Column("sessionId") == id).order(Column("timestamp")).fetchAll(db))
        }
        let known = await MemoryIndex.shared.knownChatHistoryIds()
        return Kept(
            chat: turns.compactMap { line($0.userMessage ?? $0.content) },
            history: history.compactMap { line($0.userMessage ?? $0.content) }, memory: ids.filter(known.contains).count)
    }

    private static func ids(_ id: String) async throws -> [String] {
        try await AppDatabase.dbPool.read { db in try ChatTurn.filter(Column("sessionId") == id).fetchAll(db).map(\.id) }
    }

    /// What each chat's page shows once the app was started again.
    private static func afterRestart(_ ids: String...) async throws -> [[String]] {
        ChatPillState.shared.removeAllSessions()
        var lines: [[String]] = []
        try await ThreadChatTests.withPill(nil) { host, _ in
            host.expanded = true
            try await Task.sleep(for: .milliseconds(1200))
            let pages = ChatPillState.shared.session(for: "inbox").cachedSessionMessages
            lines = ids.map { (pages[$0] ?? []).compactMap { line($0.content) } }
        }
        return lines
    }

    private func withChat(
        _ trouble: (kind: Trouble, thing: String)? = nil, about email: MessageHeader? = nil, _ body: @escaping @MainActor (Chat) async throws -> Void
    ) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        let (pool, directory, previous) = try ThreadChatTests.install()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        if let email { try ThreadChatTests.insert(email, pool: pool) }
        await MemoryIndex.shared._testReset()
        let memoryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            if let connection = db.sqliteConnection { _ = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(connection)) }
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }
        let memory = try DatabasePool(path: memoryDirectory.appendingPathComponent("memory.db").path, configuration: configuration)
        try await MemoryIndex.shared._testInstallPool(memory)
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: false)
        let settings = ChatSummaryQueueTests.SavedChatViewState()
        defer { settings.restore() }
        settings.setChatView(on: true)
        let model = Model(trouble)
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = AIService(backendClient: BackendClient(llmSession: model.http.session), peerProbe: { _ in nil })
        defer {
            ChatPillState.shared.aiService = .shared
            ChatPillState.shared.removeAllSessions()
            model.http.close()
        }
        var failure: (any Error)?
        do {
            try await HostedAccessibility.withAutomation {
                try await ThreadChatTests.withPill(email) { host, view in
                    host.expanded = true
                    try await Task.sleep(for: .milliseconds(600))
                    let key = email.map { ChatThreadKey.key(for: $0) } ?? "inbox"
                    try await body(Chat(host: host, view: view, model: model, session: ChatPillState.shared.session(for: key)))
                }
            }
        } catch { failure = error }
        await MemoryIndex.shared._testReset()
        TestDatabaseTeardown.retire(pool: memory, directory: memoryDirectory)
        if let failure { throw failure }
    }

    /// The same chat after the app was started again, read back from storage.
    private func reopened(_ chat: Chat, about email: MessageHeader, _ body: @MainActor (Chat) async throws -> Void) async throws {
        chat.host.expanded = false
        try await ThreadChatTests.settle()
        ChatPillState.shared.removeAllSessions()
        try await ThreadChatTests.withPill(email) { host, view in
            host.expanded = true
            try await Task.sleep(for: .milliseconds(1200))
            try await body(Chat(host: host, view: view, model: chat.model, session: ChatPillState.shared.session(for: ChatThreadKey.key(for: email))))
        }
    }

    // MARK: - Re-send in a fork

    enum Source: CaseIterable { case openChat, olderChat }

    @Test("Re-send message on the last question a fork took along", arguments: Source.allCases)
    func resendInAFork(of source: Source) async throws {
        try await withChat { chat in
            // The open chat offers a fork only above its last question.
            try await chat.ask("apples", "pears", "plums", "grapes")
            let older = try #require(chat.session.currentSessionId)
            let ids = try await Self.ids(older)
            let all = Kept(chat: Self.pairs("apples", "pears", "plums", "grapes"), history: Self.pairs("apples", "pears", "plums", "grapes"), memory: 8)
            let before = try await Self.kept(older, ids: ids)
            try #require(before == all, "control: the older chat is stored: \(before)")
            if source == .olderChat {
                try await chat.end()
                try await chat.turn(to: 0)
            }
            try await chat.choose("Fork and re-send", of: "plums")
            try await Task.sleep(for: .milliseconds(800))
            let carried = chat.shown
            try #require(carried == Self.pairs("apples", "pears"), "control: the fork shows what stood above")
            let forked = try await Self.kept(older, ids: ids)
            try #require(forked == all, "control: the fork alone changes nothing: \(forked)")
            try await chat.resend("pears")
            let fork = try #require(chat.session.currentSessionId)
            try #require(fork != older, "control: the fork is a chat of its own")
            let after = try await Self.kept(older, ids: ids)
            #expect(after == all, "the older chat keeps every question and answer")
            let sent = try chat.lastRequest()
            #expect(sent == Self.pairs("apples") + ["asks pears"], "the fork's request holds what the fork shows")
            #expect(chat.shown == Self.pairs("apples", "pears"))
            #expect(chat.warnings.isEmpty, "a question that stays in the older chat is no failure")
            let again = try await Self.afterRestart(older, fork)
            #expect(again == [all.chat, Self.pairs("pears")], "after a restart the older chat is whole, and the fork has its question once")
        }
    }

    enum SecondFork: CaseIterable { case aboveTheFirstForksQuestion, belowIt }

    @Test("Re-send message in a fork of a fork: neither older chat loses anything", arguments: SecondFork.allCases)
    func resendInAForkOfAFork(_ second: SecondFork) async throws {
        try await withChat { chat in
            try await chat.ask("apples", "pears", "plums", "grapes")
            let first = try #require(chat.session.currentSessionId)
            try await chat.choose("Fork and re-send", of: "plums")
            try await Task.sleep(for: .milliseconds(800))
            try await chat.send()
            try await chat.ask("figs", "grapes")
            let fork = try #require(chat.session.currentSessionId)
            try #require(fork != first, "control: the fork is a chat of its own")
            let firstIds = try await Self.ids(first), forkIds = try await Self.ids(fork)
            let firstBefore = try await Self.kept(first, ids: firstIds), forkBefore = try await Self.kept(fork, ids: forkIds)
            try #require(firstBefore.chat == Self.pairs("apples", "pears", "plums", "grapes") && firstBefore.memory == 8, "control: \(firstBefore)")
            try #require(forkBefore.chat == Self.pairs("plums", "figs", "grapes") && forkBefore.memory == 6, "control: \(forkBefore)")
            try await chat.choose("Fork and re-send", of: second == .belowIt ? "figs" : "plums")
            try await Task.sleep(for: .milliseconds(800))
            try await chat.resend(second == .belowIt ? "plums" : "pears")
            let firstAfter = try await Self.kept(first, ids: firstIds), forkAfter = try await Self.kept(fork, ids: forkIds)
            #expect(firstAfter == firstBefore, "the first chat keeps every question and answer")
            #expect(forkAfter == forkBefore, "and so does its fork")
        }
    }

    // MARK: - A chat's own turns

    @Test("Re-send message in the chat itself takes its question and answer back everywhere")
    func resendTakesItsOwnBack() async throws {
        try await withChat { chat in
            try await chat.ask("apples", "pears")
            let id = try #require(chat.session.currentSessionId)
            let ids = try await Self.ids(id)
            let before = try await Self.kept(id, ids: ids)
            try #require(before.memory == 4, "control: \(before)")
            try await chat.resend("pears")
            let after = try await Self.kept(id, ids: ids)
            #expect(after == Kept(chat: Self.pairs("apples", "pears"), history: Self.pairs("apples", "pears"), memory: 2))
            let sent = try chat.lastRequest()
            #expect(sent == Self.pairs("apples") + ["asks pears"])
        }
    }

    enum When: CaseIterable { case sameRun, afterARestart }

    @Test("Rewind and re-send in an email's chat takes its own later turns back everywhere, and nothing from another chat",
          arguments: When.allCases)
    func rewindTakesOnlyItsOwnBack(_ when: When) async throws {
        let tag = UUID().uuidString.prefix(8)
        let email = ThreadChatTests.header(
            "701", from: "Ann Example", rfc: "rewind-\(tag)@example.com", thread: "rewind-\(tag)", minutesAgo: 5)
        try await withChat(about: email) { chat in
            for (index, line) in [Self.question("grapes"), Self.answer("grapes")].enumerated() {
                let turn = ThreadChatTests.turn("other-\(index)", session: "other-chat", minutesAgo: 60 - index, words: line)
                _ = try await ChatStore.shared.appendTurn(turn, admission: nil)
            }
            let otherBefore = try await Self.kept("other-chat", ids: ["other-0", "other-1"])
            try #require(otherBefore.chat == Self.pairs("grapes") && otherBefore.memory == 2, "control: \(otherBefore)")
            try await chat.ask("apples", "pears", "plums")
            let id = try #require(chat.session.currentSessionId)
            let ids = try await Self.ids(id)
            @MainActor func rewind(_ chat: Chat) async throws {
                let requests = chat.model.bodies.count
                try await chat.choose("Rewind and re-send", of: "pears")
                try await ThreadChatTests.wait { chat.model.bodies.count > requests }
                try await chat.finish()
                try await Task.sleep(for: .seconds(1))
            }
            switch when {
            case .sameRun: try await rewind(chat)
            case .afterARestart: try await reopened(chat, about: email, rewind)
            }
            let own = try await Self.kept(id, ids: ids), other = try await Self.kept("other-chat", ids: ["other-0", "other-1"])
            #expect(own == Kept(chat: Self.pairs("apples", "pears"), history: Self.pairs("apples", "pears"), memory: 2))
            #expect(other == otherBefore)
        }
    }

    private struct ComposePill: View {
        @Bindable var host: ThreadChatTests.Host
        var body: some View {
            DynamicIslandChat(
                draftSubject: "Lunch", draftBody: "See you Thursday.", composeContext: ComposeEditMarkerTests.context, draftId: "fork-resend-draft",
                composeGenerationCursor: ComposeGenerationCursor(newEpoch: "fork-resend", initialExpectedPredecessor: nil), isExpanded: $host.expanded)
            .environment(\.hasTabMailSession, true)
        }
    }

    @Test("Re-send message in a draft's chat takes its question and answer back everywhere", arguments: When.allCases)
    func resendInADraftTakesItsOwnBack(_ when: When) async throws {
        try await withChat { inbox in
            inbox.host.expanded = false
            let id = "compose:fork-resend-draft"
            @MainActor func inDraft(_ body: @MainActor (Chat) async throws -> Void) async throws {
                let host = ThreadChatTests.Host(nil)
                try await ThreadChatTests.mount(ComposePill(host: host)) { view in
                    host.expanded = true
                    try await Task.sleep(for: .milliseconds(1200))
                    let session = ChatPillState.shared.session(
                        for: ActiveAgentTracker.composeSessionKey(draftId: "fork-resend-draft", epoch: "fork-resend"))
                    try await body(Chat(host: host, view: view, model: inbox.model, session: session))
                }
            }
            @MainActor func resend(_ chat: Chat) async throws {
                let ids = try await Self.ids(id)
                let before = try await Self.kept(id, ids: ids)
                let both = Self.pairs("apples", "pears"), shown = chat.shown
                try #require(before == Kept(chat: both, history: both, memory: 4), "control: \(before)")
                try #require(shown == both, "control: the draft's chat shows them: \(shown)")
                try await chat.resend("pears")
                let after = try await Self.kept(id, ids: ids)
                #expect(after == Kept(chat: both, history: both, memory: 2))
            }
            try await inDraft { chat in
                try await chat.ask("apples", "pears")
                if when == .sameRun { try await resend(chat) }
                chat.host.expanded = false
            }
            if when == .afterARestart {
                ChatPillState.shared.removeAllSessions()
                try await inDraft(resend)
            }
        }
    }

    // MARK: - A cut-off answer

    private static let lostLine = "Connection lost. Tap to retry."

    enum NewChat: CaseIterable { case fork, startedAfterTheOldEnded }

    @Test("A cut-off answer's retry stays with its own chat", arguments: NewChat.allCases)
    func retryStaysWithItsChat(_ new: NewChat) async throws {
        try await withChat((.cutOff, "plums")) { chat in
            try await chat.ask("apples", "pears", "plums")
            let older = try #require(chat.session.currentSessionId)
            let offered = HostedAccessibility.labels(in: chat.view).contains { $0.contains(Self.lostLine) }
            try #require(offered, "control: the chat offers to retry")
            switch new {
            case .fork: try await chat.choose("Fork and re-send", of: "pears")
            case .startedAfterTheOldEnded: try await chat.end()
            }
            try await Task.sleep(for: .milliseconds(800))
            let line = HostedAccessibility.labels(in: chat.view).contains { $0.contains(Self.lostLine) }
            let button = HostedAccessibility.identifiers(in: chat.view).contains("chatRetry")
            #expect(!line && !button, "the new chat offers no retry of the older chat's question")
            #expect(chat.session.pendingResume == nil, "nothing of the older request is kept")
            // The fork's field holds the question it was made from.
            if new == .fork { try await chat.send() } else { try await chat.ask("figs") }
            let sent = try chat.lastRequest()
            #expect(sent == (new == .fork ? Self.pairs("apples") + ["asks pears"] : ["asks figs"]))
            let stored = try await Self.kept(older, ids: [])
            #expect(stored.chat == Self.pairs("apples", "pears") + ["asks plums"], "the older chat stays as it was")
        }
    }

    @Test("The page for a new chat offers no retry; the chat it belongs to still does", arguments: Trouble.allCases)
    func newPageOffersNoRetry(_ trouble: Trouble) async throws {
        try await withChat((trouble, "plums")) { chat in
            try await chat.ask("apples")
            try await chat.end()
            try await chat.ask("pears", "plums")
            let older = try #require(chat.session.currentSessionId)
            let ids = try await Self.ids(older)
            let before = try await Self.kept(older, ids: ids)
            try #require(before.chat == Self.pairs("pears") + ["asks plums"], "control: \(before)")
            @MainActor func offersRetry() -> Bool { HostedAccessibility.identifiers(in: chat.view).contains("chatRetry") }
            try #require(offersRetry(), "control: the chat offers to retry")
            let pages = chat.session.loadedSessions.map(\.id)
            try #require(pages.count == 3 && pages[1] == older, "control: an older chat, this one and the page for a new one")
            try await chat.turn(to: 2)
            let offered = offersRetry()
            #expect(!offered, "the new chat offers no retry of another chat")
            if offered {
                // What the tap does.
                let sent = chat.model.bodies.count
                _ = HostedAccessibility.activate("chatRetry", in: chat.view)
                try await ThreadChatTests.wait { chat.model.bodies.count > sent }
                try await chat.finish()
                try await Task.sleep(for: .seconds(1))
                let after = try await Self.kept(older, ids: ids)
                #expect(after == before, "the older chat stays as it was")
                return
            }
            try await chat.turn(to: 1)
            let retried = HostedAccessibility.activate("chatRetry", in: chat.view)
            try #require(retried, "its own page still offers it")
            try await ThreadChatTests.wait { chat.shown == Self.pairs("pears", "plums") }
            try await chat.finish()
            let after = try await Self.kept(older, ids: ids)
            #expect(after.chat == Self.pairs("pears", "plums"))
        }
    }

    @Test("A new chat's first question that goes wrong offers its retry, beside older chats and as the only one",
          arguments: Trouble.allCases, [true, false])
    func firstQuestionOffersItsRetry(_ trouble: Trouble, _ besideOlder: Bool) async throws {
        try await withChat((trouble, "plums")) { chat in
            if besideOlder {
                try await chat.ask("apples")
                try await chat.end()
                let page = chat.session.loadedSessions.map(\.id).last
                try #require(chat.session.activeSessionIndex == 1 && page == "__new__", "control: the page for a new chat is in front")
            }
            try await chat.ask("plums")
            let pages = chat.session.loadedSessions.count
            try #require(pages == (besideOlder ? 3 : 1), "control: \(pages) pages")
            let id = try #require(chat.session.currentSessionId)
            let retried = HostedAccessibility.activate("chatRetry", in: chat.view)
            try #require(retried, "the chat offers to retry its own question")
            try await ThreadChatTests.wait { chat.shown == Self.pairs("plums") }
            try await chat.finish()
            try await Task.sleep(for: .seconds(1))
            let after = try await Self.kept(id, ids: [])
            #expect(after.chat == Self.pairs("plums"), "the question stands there once, with its answer")
        }
    }
}
