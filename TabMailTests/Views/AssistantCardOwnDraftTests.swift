/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// INVARIANT (#2282): the card of a reply or forward the assistant writes shows what the assistant wrote, and
/// never opens on, saves over or deletes a draft the user has saved for that email, which stays behind the
/// Reply and Forward buttons.
///
/// The tool, its router, the card and the draft store are the real ones; the mail server is a stand-in.
///
/// `.processGlobalState`: the card reads the app's installed database, which each test installs and puts back.
@Suite("The assistant's reply or forward has a draft of its own", .serialized, .processGlobalState)
@MainActor
struct AssistantCardOwnDraftTests {
    nonisolated private static let accountId = "acc-assistant-draft"
    nonisolated private static let savedWords = "Words the user saved"
    nonisolated private static let writtenWords = "Words the assistant wrote"
    nonisolated private static let askedPerson = "asked@example.com"
    nonisolated private static let file = "report.pdf"

    enum Kind: String, CaseIterable, Sendable {
        case reply, forward
        var isForward: Bool { self == .forward }
    }

    /// Where the user's saved draft of the email is kept: nowhere, under the email's present key, or under the key it
    /// had before the email moved (#1569).
    enum Saved: CaseIterable, Sendable { case nothing, atTheUsualKey, beforeTheMove }

    enum Ending: CaseIterable, Sendable { case saved, sent }

    init() {
        PendingSendService.shared.resetUndoOwnersForTesting()
        // The card reports its opening and closing to the app's one router, so the tools use it too.
        AgentToolRouter.shared.resetComposeQueueForTesting()
    }

    // MARK: - The tests

    @Test("The card shows the assistant's words, and a draft the user saved for that email stays as it was",
          arguments: Kind.allCases, Saved.allCases)
    func cardShowsWhatTheAssistantWrote(kind: Kind, saved: Saved) async throws {
        try await withFixture(kind, saved: saved) { f in
            try await withCard(of: kind, in: f) { card in
                try await waitUntil { card.shows(Self.writtenWords) }
                let (written, person, saved) = (card.shows(Self.writtenWords), card.shows(Self.askedPerson), card.shows(Self.savedWords))
                #expect(written, "\(card.texts.prefix(24))")
                #expect(person, "the people the assistant was asked to write to")
                #expect(!saved)
                try await card.save()
            }
            let rows = try await f.drafts()
            #expect(rows.count == (saved == .nothing ? 1 : 2))
            let own = try #require(rows.first { $0.body == Self.writtenWords && $0.id != f.saved?.id }, "saved as a draft of its own")
            // What finds the email again once its id has changed (`DraftOpenPreparation`).
            let named = Draft.replyKeyTail(draftKey: own.id, isForward: kind.isForward).map(String.init)
            #expect(named == "\(f.email.accountId):\(f.email.stableId)", "its key names the email, as a \(kind)")
            try await f.expectSavedDraftUntouched()
        }
    }

    @Test("Asked twice about the same email, each card shows its own words and keeps a draft of its own", arguments: Kind.allCases)
    func secondRequestHasItsOwnDraft(kind: Kind) async throws {
        try await withFixture(kind, saved: .nothing) { f in
            for words in ["First words", "Second words"] {
                try await withCard(of: kind, words: words, in: f) { card in
                    try await waitUntil { card.shows(words) }
                    let shown = card.shows(words)
                    #expect(shown, "\(card.texts.prefix(24))")
                    try await card.save()
                }
            }
            #expect(try await f.drafts().map(\.body).sorted() == ["First words", "Second words"])
        }
    }

    @Test("Once the assistant's card is saved or sent, the button still opens the draft the user saved",
          arguments: Kind.allCases, Ending.allCases)
    func theUsersDraftStaysBehindTheButton(kind: Kind, ending: Ending) async throws {
        try await withFixture(kind, saved: .atTheUsualKey) { f in
            try await withCard(of: kind, in: f) { card in
                try await waitUntil { card.shows(Self.writtenWords) }
                switch ending {
                case .saved:
                    try await card.save()
                case .sent:
                    let row = try await card.send()
                    #expect(row.draftId != f.saved?.id)
                    try await f.completeSend(row)
                }
            }
            if ending == .sent {
                #expect(try await f.drafts().map(\.id) == [try #require(f.saved).id], "the sent one leaves no draft")
            }
            try await f.expectSavedDraftUntouched()
            // What the Reply and Forward buttons open.
            let button = ComposeView(replyTo: f.email, account: f.account, isForward: kind.isForward)
            try await Self.withOpen(button, in: f) { card in
                try await waitUntil { card.shows(Self.savedWords) }
                let (saved, written) = (card.shows(Self.savedWords), card.shows(Self.writtenWords))
                #expect(saved, "\(card.texts.prefix(24))")
                #expect(!written)
            }
        }
    }

    @Test("The assistant's forward brings the email's files, also with a saved forward", arguments: [Saved.nothing, .atTheUsualKey])
    func forwardBringsTheFiles(saved: Saved) async throws {
        try await withFixture(.forward, saved: saved) { f in
            try await withCard(of: .forward, in: f) { card in
                try await waitUntil { card.shows(Self.file) }
                let shown = card.shows(Self.file)
                #expect(shown, "\(card.texts.prefix(24))")
                try await card.save()
            }
            let draft = try #require(try await f.drafts().first { $0.body == Self.writtenWords })
            let files = try DraftAttachmentStorage.loadAttachments(dirName: draft.attachmentsDirName)
            #expect(files.map(\.filename) == [Self.file])
        }
    }

    // MARK: - The email and its saved draft

    @MainActor
    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let email: MessageHeader
        /// The user's own draft of the email, as it was stored.
        let saved: Draft?
        let context: ToolContext

        func drafts() async throws -> [Draft] { try await pool.read { try Draft.fetchAll($0) } }

        func expectSavedDraftUntouched() async throws {
            guard let saved else { return }
            let now = try await pool.read { try Draft.fetchOne($0, key: saved.id) }
            #expect(now?.body == saved.body && now?.subject == saved.subject && now?.toJSON == saved.toJSON)
            #expect(now?.updatedAt == saved.updatedAt)
        }

        /// The email has gone out: the end of every send.
        func completeSend(_ row: OutboxMessage) async throws {
            try await pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = 'sending', sentAt = ?, appendedToSent = 1 WHERE id = ?",
                    arguments: [Date(), row.id])
                _ = try AccountManager.deleteCompletedSendAtomic(outboxId: row.id, db: db)
            }
        }
    }

    private func withFixture(_ kind: Kind, saved: Saved, _ body: @MainActor (Fixture) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let http = FakeHTTP.Scenario()
        let bytes = Data("file".utf8).base64EncodedString()
        http.register(path: "/messages/graph-new/attachments/a1", method: "GET", response: .json(raw: "{\"contentBytes\":\"\(bytes)\"}"))
        await AccountManager.shared.registerProviderForTesting(
            accountId: Self.accountId,
            provider: ExchangeProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session))
        let result: Result<Void, any Error>
        do {
            let fixture = try await Self.fixture(kind, saved: saved, pool: pool)
            try await HostedAccessibility.withAutomation { try await body(fixture) }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: Self.accountId)
        http.close()
        let directories = (try? await pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
        for name in directories { DraftAttachmentStorage.deleteAttachments(dirName: name) }
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        try result.get()
    }

    private static func fixture(_ kind: Kind, saved: Saved, pool: DatabasePool) async throws -> Fixture {
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Sent", .sent), ("Drafts", .drafts)] {
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: role, pool: pool)
        }
        var header = MessageHeader(
            messageId: "graph-new", subject: "Offsite", from: "Sam", fromAddress: "sam@example.com",
            to: account.emailAddress, date: Date().addingTimeInterval(-600), snippet: "Are you in?",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: "INBOX"),
            accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "offsite@example.com"
        header.headerComplete = true
        header.bodyComplete = true
        let email = header
        var content = MessageBody(contentKey: ContentKey(rawValue: email.id), htmlContent: "<p>Are you in for the offsite?</p>")
        let files = [AttachmentInfo(filename: file, contentType: "application/pdf", section: "a1", size: 4, encoding: nil, parentEmlSection: nil)]
        content.attachmentsJSON = String(bytes: try JSONEncoder().encode(files), encoding: .utf8)
        let stored = content
        try await pool.write { db in
            try email.insert(db)
            try stored.insert(db)
        }
        let draft = saved == .nothing ? nil : Self.savedDraft(kind, of: email, at: saved == .beforeTheMove ? "graph-old" : email.stableId)
        if let draft { try await pool.write { db in try draft.insert(db) } }
        let translator = MockChatIdTranslator()
        await translator.seed(email.id, as: 1)
        return Fixture(
            pool: pool, account: account, email: email, saved: draft,
            context: ToolContext(db: pool, translator: translator, router: .shared))
    }

    private static func savedDraft(_ kind: Kind, of email: MessageHeader, at stableId: String) -> Draft {
        let time = (Date().timeIntervalSince1970 - 60).rounded()
        var draft = Draft(
            id: Draft.draftKey(replyTo: "\(accountId):\(stableId)", isForward: kind.isForward, newId: nil), accountId: accountId,
            toJSON: "[\"kim@example.com\"]", ccJSON: "[]", bccJSON: "[]", subject: "The user's subject", body: savedWords,
            replyToId: email.id, isForward: kind.isForward, editHistoryJSON: nil, createdAt: time, updatedAt: time)
        draft.replyToProviderMessageId = email.messageId
        return draft
    }

    // MARK: - The card

    @MainActor @Observable
    fileprivate final class Stage { var isOpen = true }

    /// The card over a plain screen, so its closing can be seen.
    private struct Host: View {
        @Bindable var stage: Stage
        let card: ComposeView

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $stage.isOpen) { card }
        }
    }

    @MainActor
    private struct Card {
        let controller: UIViewController
        let pool: DatabasePool

        var view: UIView? { controller.presentedViewController?.view }
        /// What the card shows: what VoiceOver reads, and the words in its text editor.
        var texts: [String] {
            func edited(_ view: UIView) -> [String] {
                ((view as? UITextView).map { [$0.text ?? ""] } ?? []) + view.subviews.flatMap(edited)
            }
            return view.map { HostedAccessibility.labels(in: $0) + edited($0) } ?? []
        }
        func shows(_ text: String) -> Bool { texts.contains { $0.contains(text) } }
        var alert: UIAlertController? {
            var top = controller.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top as? UIAlertController
        }

        /// Close, then Save.
        func save() async throws {
            let open = view
            let compose = try #require(open, "control: the card is open")
            try #require(HostedAccessibility.activate(labelled: "Close", in: compose), "control: Close was tapped")
            try await waitUntil { alert != nil }
            let asked = alert
            let ask = try #require(asked, "Close asks whether to save")
            #expect(ask.title == "Save Draft?")
            try SameAccountSignInTests.press("Save", on: ask)
            try await waitUntil { controller.presentedViewController == nil }
            let isClosed = controller.presentedViewController == nil
            #expect(isClosed, "control: saved, the card closes")
        }

        /// Send, and the Outbox row it queues.
        func send() async throws -> OutboxMessage {
            func isEnabled() -> Bool {
                view.map { HostedAccessibility.elements(under: $0).contains {
                    HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
                } } ?? false
            }
            try await waitUntil { isEnabled() }
            let open = view
            let compose = try #require(open, "control: the card is open")
            try #require(HostedAccessibility.activate(ComposeView.sendButtonId, in: compose), "control: Send was tapped")
            try await waitUntil { try await pool.read { try OutboxMessage.fetchCount($0) } > 0 }
            return try #require(try await pool.read { try OutboxMessage.fetchOne($0) }, "the send queued its email")
        }
    }

    /// Asks the real tool for a reply or forward of the email, and opens the card it hands to the screen.
    private func withCard(
        of kind: Kind, words: String = Self.writtenWords, in f: Fixture, _ body: @MainActor (Card) async throws -> Void
    ) async throws {
        let tool: any AgentTool = kind.isForward ? EmailForwardTool(context: f.context) : EmailReplyTool(context: f.context)
        let arguments: [String: JSONValue] = [
            "unique_id": .int(1), "body": .string(words),
            kind.isForward ? "to" : "add_recipients": .array([.string(Self.askedPerson)]),
        ]
        let run = Task { try await tool.execute(arguments: arguments, invocation: ComposeTestOrigin.invocation) }
        defer { run.cancel() }
        var asked: AgentToolRouter.ComposeRequest?
        try await waitUntil {
            asked = AgentToolRouter.shared.takeCompose(for: ComposeTestOrigin.inboxHost)
            return asked != nil
        }
        let request = try #require(asked, "control: the tool asks for a card")
        try await Self.withOpen(request.composeView(account: f.account) { request.onOutcome($0) }, in: f, body)
        let end = await BoundedWait.result(of: run, within: .seconds(5))
        #expect(end != nil, "the tool hears how the card ended")
    }

    private static func withOpen(_ card: ComposeView, in f: Fixture, _ body: @MainActor (Card) async throws -> Void) async throws {
        let store = NavigationStore()
        store.accounts = [f.account]
        let stage = Stage()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(
            rootView: Host(stage: stage, card: card).environment(store).environment(\.hasTabMailSession, true))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let result: Result<Void, any Error>
        do {
            try await waitUntil { controller.presentedViewController != nil }
            try await body(Card(controller: controller, pool: f.pool))
            result = .success(())
        } catch {
            result = .failure(error)
        }
        controller.dismiss(animated: false)
        stage.isOpen = false
        try? await Task.sleep(for: .milliseconds(300))
        window.isHidden = true
        window.rootViewController = nil
        try result.get()
    }
}

/// Bounded: a card that never gets there fails its test rather than hanging it.
@MainActor
private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(10)
    while try await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
}
