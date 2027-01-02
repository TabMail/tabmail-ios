/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Invariant (#2290): an email being written is in Drafts once the user has left the app, since iOS may end the
/// app in the background, and it stays the user's decision: Close still asks, and Discard brings back what was
/// there. The real compose over a real database; only the app's phase is set by the test.
@Suite("Compose keeps an unfinished email when the user leaves the app", .serialized, .processGlobalState)
@MainActor
struct ComposeLeavingTheAppTests {
    nonisolated private static let accountId = "compose-leaving"
    nonisolated private static let otherWords = "An earlier draft"

    @MainActor @Observable
    fileprivate final class Stage {
        var isOpen = true
        var phase = ScenePhase.active
        /// A full-screen cover over compose, as the camera is.
        var isCovered = false
        /// A new one for each opening, as the app's screens make it: one value shown twice keeps its objects.
        var card: ComposeView
        init(card: ComposeView) { self.card = card }
    }

    private struct Host: View {
        @Bindable var stage: Stage

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $stage.isOpen) {
                stage.card.environment(\.scenePhase, stage.phase).fullScreenCover(isPresented: $stage.isCovered) { Color.black }
            }
        }
    }

    @MainActor
    private struct Card {
        let controller: UIViewController
        let stage: Stage
        let pool: DatabasePool

        var view: UIView? { controller.presentedViewController?.view }
        var alert: UIAlertController? {
            var top = controller.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top as? UIAlertController
        }
        var field: UITextView? {
            func find(_ view: UIView) -> UITextView? {
                (view as? UITextView).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
            }
            return view.flatMap(find)
        }

        func account() async throws -> Account {
            let stored = try await pool.read { try Account.fetchOne($0) }
            return try #require(stored)
        }

        func drafts() async throws -> [Draft] { try await pool.read { try Draft.order(Column("createdAt")).fetchAll($0) } }

        func type(_ words: String) async throws {
            try await ComposeLeavingTheAppTests.waitUntil { field != nil }
            let field = try #require(field, "control: compose's text field")
            field.becomeFirstResponder()
            field.insertText(words)
            try await Task.sleep(for: .milliseconds(300))
        }

        /// The user goes home and comes back; `until` says when the save has shown.
        func leave(_ until: @MainActor () async throws -> Bool) async throws {
            stage.phase = .background
            try await ComposeLeavingTheAppTests.waitUntil(until)
            stage.phase = .active
            try await Task.sleep(for: .milliseconds(100))
        }

        /// Leaves without anything to wait for: long enough for a save to have been written.
        func leaveAndSettle() async throws {
            stage.phase = .background
            try await Task.sleep(for: .milliseconds(1500))
            stage.phase = .active
            try await Task.sleep(for: .milliseconds(100))
        }

        func close() throws {
            let view = try #require(view)
            let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
            #expect(close.accessibilityActivate())
        }

        /// Opens another compose of the same email or draft. Waits until the one before has slid away: a cover opened
        /// again earlier gets the old screen's state, its `isDecided` mark included. A person can't do that, since
        /// touches land on the sliding screen until it is gone.
        func open(_ card: ComposeView) async throws {
            try await ComposeLeavingTheAppTests.waitUntil { view == nil }
            try #require(view == nil, "control: the compose before is gone")
            stage.card = card
            stage.isOpen = true
        }

        /// Close, then `answer` to its question.
        func close(_ answer: String) async throws {
            try close()
            try await ComposeLeavingTheAppTests.waitUntil { alert?.title == "Save Draft?" }
            try press(answer, on: try #require(alert, "Close asks whether to save"))
            try await ComposeLeavingTheAppTests.waitUntil { !stage.isOpen }
            #expect(!stage.isOpen, "compose closes")
        }

        func press(_ title: String, on alert: UIAlertController) throws {
            typealias Handler = @convention(block) (UIAlertAction) -> Void
            let action = try #require(alert.actions.first { $0.title == title }, "the alert has \(title)")
            try #require(action.responds(to: NSSelectorFromString("handler")), "UIAlertAction exposes its handler")
            let block = try #require(action.value(forKey: "handler") as AnyObject?, "\(title) has a handler")
            let handler = unsafeBitCast(block, to: Handler.self)
            alert.dismiss(animated: false) { handler(action) }
        }
    }

    private static func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while try await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    private static let earlierFile = DraftAttachment(filename: "plan.txt", mimeType: "text/plain", data: Data([1, 2, 3]))

    /// A draft saved before, with a file, on the mail server; `wordsOnly`: without people, subject and file.
    private static func insertServerDraft(_ pool: DatabasePool, id: String, wordsOnly: Bool = false) async throws -> Draft {
        let dir = wordsOnly ? nil : DraftAttachmentStorage.newStagingDirName()
        if let dir { try DraftAttachmentStorage.saveAttachments([earlierFile], dirName: dir) }
        let saved = Date().addingTimeInterval(-600).timeIntervalSince1970
        var draft = Draft(
            id: id, accountId: accountId, toJSON: Draft.encodeStringArray(wordsOnly ? [] : ["kim@example.com"]),
            ccJSON: Draft.encodeStringArray([]), bccJSON: Draft.encodeStringArray([]), subject: wordsOnly ? "" : "Picnic",
            body: otherWords,
            replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: saved, updatedAt: saved,
            serverDraftId: "42", serverPushStatus: "pushed", rfc822MessageId: nil, attachmentsDirName: dir)
        draft.instanceEpoch = "earlier"
        draft.serverDraftFolderPath = "Drafts"
        draft.serverDraftUidValidity = 7
        let row = draft
        try await pool.write { try row.insert($0) }
        return row
    }

    /// Opens `card` over a plain screen, ready to be typed in.
    private func withCard(
        _ card: (Account, DatabasePool) async throws -> ComposeView, _ body: @MainActor (Card) async throws -> Void
    ) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await HostedAccessibility.withAutomation {
            let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
            let account = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(
                accountId: account.id, path: "Drafts", role: .drafts, pool: pool, lastKnownUidValidity: 7)
            let store = NavigationStore()
            store.accounts = [account]
            let stage = Stage(card: try await card(account, pool))
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(
                rootView: Host(stage: stage).environment(store).environment(\.hasTabMailSession, true))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            @MainActor func takeDown() async {
                controller.dismiss(animated: false)
                stage.isOpen = false
                try? await Task.sleep(for: .milliseconds(300))
                // A preview left over, after a failed test say, would keep the next test's from opening.
                try? await Self.waitUntil { !AttachmentQuickLook.isShowing }
                AttachmentQuickLook.endForTesting()
                window.isHidden = true
                window.rootViewController = nil
                let dirs = (try? await pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
                for dir in dirs { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
                InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
            }
            let opened = Card(controller: controller, stage: stage, pool: pool)
            do {
                try await Self.waitUntil { opened.field != nil }
                // Words typed before compose has recorded what it opened with count as its opening words.
                try await Task.sleep(for: .milliseconds(1000))
                try await body(opened)
            } catch {
                await takeDown()
                throw error
            }
            await takeDown()
        }
    }

    @Test("A new email typed and left is one draft that follows its words, its upload waits, and Discard removes it")
    func newEmailIsKept() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try await card.leave { try await !card.drafts().isEmpty }
            let first = try await card.drafts()
            #expect(first.map(\.body) == ["Saturday works"], "the words are in Drafts")
            let id = try #require(first.first).id
            #expect(DraftSessionRegistry.shared.isUploadHeld(id), "the upload waits until the user saves or closes")
            let listed = try await card.pool.read { db in
                try MessageHeader.filter(Column("folderPath") == "Drafts").fetchCount(db)
            }
            #expect(listed == 1, "it is in the Drafts list")
            let queued = try await card.pool.read { try PendingOperation.fetchAll($0).map(\.type) }
            #expect(queued == [.saveDraft], "one upload is queued")
            #expect(card.stage.isOpen && card.field?.text == "Saturday works", "compose stays as it was")

            try await card.type(" for me")
            try await card.leave { try await card.drafts().first?.body == "Saturday works for me" }
            #expect(try await card.drafts().map(\.body) == ["Saturday works for me"], "one draft, updated")

            try await card.close("Discard")
            #expect(try await card.drafts().isEmpty, "Discard removes it")
        }
    }

    @Test("Opened as a cover, as a new email, a reply and a forward are, compose brings its own navigation (#2491)")
    func aCoverHasItsOwnNavigation() async throws {
        func navigation(_ controller: UIViewController) -> UINavigationController? {
            (controller as? UINavigationController) ?? controller.children.lazy.compactMap { navigation($0) }.first
        }
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            let cover = try #require(card.controller.presentedViewController, "control: compose is up")
            let own = try #require(navigation(cover), "compose has its own navigation")
            #expect(own.viewControllers.count == 1 && own.isNavigationBarHidden, "one page, under compose's own bar")
        }
    }

    @Test("After leaving, Save saves what the email holds then")
    func saveAfterLeaving() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try await card.leave { try await !card.drafts().isEmpty }
            try await card.type(" for me")
            try await card.close("Save")
            #expect(try await card.drafts().map(\.body) == ["Saturday works for me"])
        }
    }

    @Test("Words typed, left and removed again leave no draft, and words typed after that are kept")
    func changedBackLeavesNoDraft() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("a")
            try await card.leave { try await !card.drafts().isEmpty }
            #expect(try await card.drafts().count == 1, "control: leaving saved it")
            let field = try #require(card.field)
            field.deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            try await card.leave { try await card.drafts().isEmpty }
            #expect(try await card.drafts().isEmpty, "an empty email is no draft")

            try await card.type("b")
            try await card.leave { try await !card.drafts().isEmpty }
            #expect(try await card.drafts().map(\.body) == ["b"], "the same compose saves again")
            try await card.close("Save")
            #expect(try await card.drafts().map(\.body) == ["b"], "and so does its Save")
        }
    }

    @Test("A draft on the server that was changed and left has its earlier words and file back after Discard")
    func discardBringsTheServerDraftBack() async throws {
        let id = "compose-leaving-server"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            #expect(card.field?.text == Self.otherWords, "control: the draft is open")
            try await card.type(" changed")
            try await card.leave { try await card.drafts().first?.body.contains("changed") == true }
            let kept = try #require(try await card.drafts().first)
            #expect(kept.body.contains("changed"), "the changed words are in Drafts")
            #expect(kept.serverDraftId == "42")

            try await card.close("Discard")
            let rows = try await card.drafts()
            let back = try #require(rows.first)
            #expect(rows.count == 1 && back.body == Self.otherWords && back.serverDraftId == "42")
            let files = try DraftAttachmentStorage.loadAttachments(dirName: back.attachmentsDirName)
            #expect(files.map(\.filename) == ["plan.txt"] && files.map(\.data) == [Self.earlierFile.data])
        }
    }

    @Test("Left, then a Send that could not be queued: Discard still brings back the earlier words and file")
    func discardAfterAFailedSend() async throws {
        let id = "compose-leaving-send"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await card.type(" changed")
            try await card.leave { try await card.drafts().first?.body.contains("changed") == true }
            let left = try #require(try await card.drafts().first)
            #expect(left.body.contains("changed"), "control: leaving saved it")
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_send BEFORE INSERT ON outboxMessage
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            let view = try #require(card.view)
            let send = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Send" })
            #expect(send.accessibilityActivate())
            try await Self.waitUntil { card.alert != nil }
            let refusal = try #require(card.alert, "Send says that it failed")
            let sent = try #require(try await card.drafts().first)
            #expect(sent.updatedAt > left.updatedAt, "control: Send saved the draft first")
            try card.press("OK", on: refusal)
            try await Self.waitUntil { card.alert == nil }

            try await card.close("Discard")
            let back = try #require(try await card.drafts().first)
            #expect(back.body == Self.otherWords && back.serverPushStatus == "pushed")
            let files = try DraftAttachmentStorage.loadAttachments(dirName: back.attachmentsDirName)
            #expect(files.map(\.data) == [Self.earlierFile.data])
        }
    }

    /// The mail server with the draft of `insertServerDraft` in its Drafts.
    private static func withServer(_ body: @MainActor (FakeIMAPServer) async throws -> Void) async throws {
        let server = FakeIMAPServer(mailboxes: ["Drafts": [FakeIMAPServer.makeMessage(uid: 42, rfc822Text: """
            From: Me <me@example.com>\r
            To: Kim <kim@example.com>\r
            Subject: Picnic\r
            Message-ID: <kept@example.com>\r
            Content-Type: text/plain\r
            \r
            An earlier draft\r

            """)]])
        server.setUidValidity(7, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        try await TestProviderRegistry.withRegisteredProvider(accountId: Self.accountId, provider: provider) {
            try await body(server)
        }
        try? await provider.disconnect()
    }

    /// Close and Save, whose draft is written but refused by the queue; compose says so and stays open.
    private static func saveInVain(_ card: Card) async throws {
        try await card.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_queue BEFORE INSERT ON pendingOperation
                BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                """)
        }
        let before = try #require(try await card.drafts().first)
        try card.close()
        try await waitUntil { card.alert?.title == "Save Draft?" }
        try card.press("Save", on: try #require(card.alert, "Close asks"))
        try await waitUntil { card.alert.map { $0.title != "Save Draft?" } ?? false }
        let refusal = try #require(card.alert, "Save says that it failed")
        let saved = try #require(try await card.drafts().first)
        #expect(saved.updatedAt > before.updatedAt, "control: Save wrote the draft first")
        try card.press("OK", on: refusal)
        try await waitUntil { card.alert == nil }
        try await card.pool.write { try $0.execute(sql: "DROP TRIGGER refuse_queue") }
        #expect(card.stage.isOpen, "control: compose stays open")
    }

    @Test("Left, then a Save that could not be queued: Discard brings back the earlier words and file, and the server keeps its copy")
    func discardAfterAFailedSave() async throws {
        let id = "compose-leaving-save"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await Self.withServer { server in
                try await card.type(" changed")
                try await card.leave { try await card.drafts().first?.body.contains("changed") == true }
                #expect(try await card.drafts().first?.body.contains("changed") == true, "control: leaving saved it")
                try await Self.saveInVain(card)

                try await card.close("Discard")
                await ComposeLeaveSaveServerTests.settle()
                let back = try #require(try await card.drafts().first)
                #expect(back.body == Self.otherWords && back.serverPushStatus == "pushed")
                let files = try DraftAttachmentStorage.loadAttachments(dirName: back.attachmentsDirName)
                #expect(files.map(\.data) == [Self.earlierFile.data])
                #expect(server.messageIDs(in: "Drafts") == ["<kept@example.com>"], "the discarded words don't replace the server's copy")
                #expect(!server.recordedCommands().contains { $0.uppercased().contains("APPEND") })
            }
        }
    }

    @Test("A Save that could not be queued, more words and a Save that works: a later Discard goes back to that Save")
    func saveAfterAFailedSave() async throws {
        let id = "compose-leaving-save-again"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await Self.withServer { server in
                try await card.type(" changed")
                try await card.leave { try await card.drafts().first?.body.contains("changed") == true }
                try await Self.saveInVain(card)
                try await card.type(" again")
                try await card.close("Save")
                await ComposeLeaveSaveServerTests.settle()
                let saved = try #require(try await card.drafts().first)
                #expect(saved.body.contains("changed") && saved.body.contains("again") && saved.serverPushStatus == "pushed")

                // The user opens it again.
                try await card.open(ComposeView(account: try await card.account(), prefillDraftId: id))
                try await Self.waitUntil { card.field != nil }
                try await Task.sleep(for: .milliseconds(1000))
                try await card.type(" later")
                try await card.leave { try await card.drafts().first?.body.contains("later") == true }
                #expect(try await card.drafts().first?.body.contains("later") == true, "control: leaving saved it")
                try await card.close("Discard")
                await ComposeLeaveSaveServerTests.settle()
                #expect(try await card.drafts().map(\.body) == [saved.body])
                let copies = server.messages(in: "Drafts").map { String(decoding: $0.raw, as: UTF8.self) }
                #expect(copies.count == 1 && copies.allSatisfy { $0.contains("again") && !$0.contains("later") })
            }
        }
    }

    @Test("A saved draft changed, left, changed back and left again is as it was before")
    func savedDraftChangedBack() async throws {
        let id = "compose-leaving-back-again"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await card.type("!")
            try await card.leave { try await card.drafts().first?.body.contains("!") == true }
            #expect(try await card.drafts().first?.body.contains("!") == true, "control: leaving saved it")
            try #require(card.field).deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            try await card.leave { try await card.drafts().first?.body == Self.otherWords }
            let back = try #require(try await card.drafts().first)
            #expect(back.body == Self.otherWords && back.serverPushStatus == "pushed")
        }
    }

    @Test("A saved draft that was emptied is not written by leaving: Close asks whether to delete it")
    func emptiedDraftStays() async throws {
        let id = "compose-leaving-emptied"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id, wordsOnly: true)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            let before = try #require(try await card.drafts().first)
            let field = try #require(card.field)
            field.becomeFirstResponder()
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
            field.deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            try await card.leaveAndSettle()
            let after = try #require(try await card.drafts().first)
            #expect(after.body == Self.otherWords && after.updatedAt == before.updatedAt)
            try card.close()
            try await Self.waitUntil { card.alert != nil }
            #expect(card.alert?.title == "Delete Draft?", "control: the draft was emptied")
        }
    }

    @Test("An email left with a file, then emptied and closed, leaves neither a draft nor its file")
    func emptiedEmailLeavesNoFile() async throws {
        try await withCard({ account, _ in ComposeView(account: account, prefillAttachments: [Self.earlierFile]) }) { card in
            try await card.type("a")
            try await card.leave { try await !card.drafts().isEmpty }
            let dir = try #require(try await card.drafts().first?.attachmentsDirName, "control: leaving saved it with its file")
            let folder = DraftAttachmentStorage.dirURL(for: dir).path
            #expect(FileManager.default.fileExists(atPath: folder))

            try #require(card.field).deleteBackward()
            // The file's own button, below compose's Close.
            let view = try #require(card.view)
            let remove = try #require(HostedAccessibility.elements(under: view)
                .filter { $0.accessibilityLabel == "Close" }.max { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY })
            #expect(remove.accessibilityActivate())
            try await Self.waitUntil { !HostedAccessibility.labels(in: view).contains("plan.txt") }
            #expect(!HostedAccessibility.labels(in: view).contains("plan.txt"), "control: the file is removed from the email")
            try card.close()
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen && card.alert == nil, "Close doesn't ask")
            #expect(try await card.drafts().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: folder))
        }
    }

    @Test("Words typed after a Discard that was refused are kept by the next leave")
    func leavingAfterARefusedDiscard() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("one")
            try await card.leave { try await !card.drafts().isEmpty }
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER keep_draft BEFORE DELETE ON draft
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try card.press("Discard", on: try #require(card.alert, "Close asks"))
            try await Self.waitUntil { card.alert.map { $0.title != "Save Draft?" } ?? false }
            let refusal = try #require(card.alert, "Discard says why")
            #expect(refusal.title != "Save Draft?" && card.stage.isOpen, "control: Discard was refused")
            try card.press("OK", on: refusal)
            try await Self.waitUntil { card.alert == nil }

            try await card.type(" two")
            try await card.leave { try await card.drafts().first?.body == "one two" }
            #expect(try await card.drafts().map(\.body) == ["one two"])
            try await card.pool.write { try $0.execute(sql: "DROP TRIGGER keep_draft") }
        }
    }

    @Test("A reply to all and a forward that are left keep their email, people and subject", arguments: [false, true])
    func replyOrForwardIsKept(isForward: Bool) async throws {
        let scratch = try TestDatabase.make()
        try TestDatabase.insertAccount(scratch, id: Self.accountId, email: "me@example.com")
        try TestDatabase.insertFolder(scratch, accountId: Self.accountId)
        let email = try TestDatabase.insertMessageHeader(
            scratch, messageId: "leaving-2", subject: "Picnic", from: "sam@example.com", fromAddress: "sam@example.com",
            to: "me@example.com", folderId: "\(Self.accountId):INBOX", accountId: Self.accountId)
        try await withCard({ account, _ in
            ComposeView(replyTo: email, account: account, isForward: isForward, isReplyAll: !isForward,
                        prefillTo: ["kim@example.com"], prefillCc: ["lee@example.com"])
        }) { card in
            try await card.type("Saturday works")
            try await card.leave { try await !card.drafts().isEmpty }
            let draft = try #require(try await card.drafts().first)
            #expect(draft.body == "Saturday works")
            #expect(draft.replyToId == email.id && draft.replyToProviderMessageId == email.messageId)
            #expect(draft.isForward == isForward && draft.isReplyAll == !isForward)
            #expect(draft.toArray == ["kim@example.com"] && draft.ccArray == ["lee@example.com"])
            #expect(draft.subject == (isForward ? "Fwd: Picnic" : "Re: Picnic"))
        }
    }

    @Test("Changed, left and changed back, Close asks nothing and leaves what was there before",
          arguments: [true, false])
    func closeAfterChangingBack(savedBefore: Bool) async throws {
        let id = "compose-leaving-back"
        try await withCard({ account, pool in
            guard savedBefore else { return ComposeView(account: account) }
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await card.type("!")
            try await card.leave { try await card.drafts().first?.body.contains("!") == true }
            #expect(try await card.drafts().first?.body.contains("!") == true, "control: leaving saved it")
            try #require(card.field).deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            try card.close()
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen && card.alert == nil, "Close doesn't ask")
            #expect(try await card.drafts().map(\.body) == (savedBefore ? [Self.otherWords] : []))
        }
    }

    @Test("Changed, left and changed back, when the earlier draft can't be put back Close says so and the email stays open")
    func refusedTakeBackKeepsComposeOpen() async throws {
        let id = "compose-leaving-refused"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            try await card.type("!")
            try await card.leave { try await card.drafts().first?.body.contains("!") == true }
            #expect(try await card.drafts().first?.body.contains("!") == true, "control: leaving saved it")
            try #require(card.field).deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_words BEFORE UPDATE ON draft WHEN NEW.body = '\(Self.otherWords)'
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            try card.close()
            try await Self.waitUntil { card.alert != nil }
            let alert = try #require(card.alert, "Close says why")
            #expect(alert.message?.contains("could not be put back") == true && card.stage.isOpen)
            try card.press("OK", on: alert)
            try await Self.waitUntil { card.alert == nil }
            #expect(card.stage.isOpen, "the email stays open")
            #expect(try await card.drafts().first?.body.contains("!") == true, "the saved words stay")
        }
    }

    /// The files are only unreadable for a moment, as while the phone is locked: a save would take them away for good.
    @Test("A draft whose files could not be read when it was opened is not written by leaving")
    func unreadFilesStay() async throws {
        let id = "compose-leaving-unread"
        try await withCard({ account, pool in
            let row = try await Self.insertServerDraft(pool, id: id)
            DraftAttachmentStorage.deleteAttachments(dirName: try #require(row.attachmentsDirName))
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            let before = try #require(try await card.drafts().first)
            let dir = try #require(before.attachmentsDirName)
            let alert = try #require(card.alert, "control: compose says that the files couldn't be read")
            try card.press("OK", on: alert)
            try await Self.waitUntil { card.alert == nil }
            try DraftAttachmentStorage.saveAttachments([Self.earlierFile], dirName: dir)
            try await card.type(" changed")
            #expect(card.field?.text.contains("changed") == true, "control: it was typed")
            try await card.leaveAndSettle()
            let after = try #require(try await card.drafts().first)
            #expect(after.isSameVersion(as: before) && after.updatedAt == before.updatedAt)
            #expect(try DraftAttachmentStorage.loadAttachments(dirName: after.attachmentsDirName).map(\.data) == [Self.earlierFile.data])
        }
    }

    /// Holds the database's one writer, so a Send or Save cannot end before the user has left.
    private static func holdWriter(_ pool: DatabasePool) async -> (Task<Void, any Error>, DispatchSemaphore) {
        let isBlocking = OneShotGate()
        let release = DispatchSemaphore(value: 0)
        let writer = Task.detached {
            try pool.write { _ in
                isBlocking.open()
                _ = release.wait(timeout: .now() + 20)
            }
        }
        await isBlocking.wait()
        return (writer, release)
    }

    @Test("Leaving the app while Discard is still under way brings nothing back", arguments: [false, true])
    func leavingWhileDiscarding(savedBefore: Bool) async throws {
        let id = "compose-leaving-discarding"
        try await withCard({ account, pool in
            if savedBefore { _ = try await Self.insertServerDraft(pool, id: id) }
            return ComposeView(account: account, prefillDraftId: savedBefore ? id : nil)
        }) { card in
            let before = try await card.drafts().first
            try await card.type("one")
            try await card.leave { try await card.drafts().first?.body.contains("one") == true }
            #expect(try await card.drafts().first?.body.contains("one") == true, "control: leaving saved it")
            try await card.type(" two")
            let (writer, release) = await Self.holdWriter(card.pool)
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try card.press("Discard", on: try #require(card.alert, "Close asks"))
            // SwiftUI runs the answer once the question has closed.
            try await Self.waitUntil { card.alert == nil }
            try await Task.sleep(for: .milliseconds(300))
            card.stage.phase = .background
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await card.drafts().count == 1 && card.stage.isOpen, "control: the Discard is under way")
            release.signal()
            try await writer.value
            try await Self.waitUntil { !card.stage.isOpen }
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await card.drafts().map(\.body) == (before.map { [$0.body] } ?? []))
        }
    }

    @Test("Leaving the app while Save writes the email saves nothing beside it")
    func leavingWhileSaveWrites() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            let pool = card.pool
            let (writer, release) = await Self.holdWriter(pool)
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try card.press("Save", on: try #require(card.alert, "Close asks"))
            let view = try #require(card.view)
            try await Self.waitUntil { HostedAccessibility.labels(in: view).contains("Saving draft...") }
            #expect(HostedAccessibility.labels(in: view).contains("Saving draft..."), "control: Save has started")
            card.stage.phase = .background
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await card.drafts().isEmpty && card.stage.isOpen, "control: the Save is under way")
            release.signal()
            try await writer.value
            try await Self.waitUntil { !card.stage.isOpen }
            try await Task.sleep(for: .milliseconds(500))
            let saves = try await pool.read { try PendingOperation.fetchAll($0).filter { $0.type == .saveDraft }.count }
            #expect(try await card.drafts().map(\.body) == ["Saturday works"])
            #expect(saves == 1, "one save, one upload")
        }
    }

    @Test("Leaving the app while Send is under way saves nothing beside it")
    func leavingDuringSend() async throws {
        try await withCard({ account, _ in
            ComposeView(account: account, prefillTo: ["kim@example.com"], prefillSubject: "Picnic")
        }) { card in
            try await card.type("Saturday works")
            let pool = card.pool
            let (writer, release) = await Self.holdWriter(pool)
            let view = try #require(card.view)
            let send = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Send" })
            #expect(send.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(300))
            card.stage.phase = .background
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await pool.read { try OutboxMessage.fetchCount($0) } == 0, "control: the Send is under way")
            release.signal()
            try await writer.value
            try await Self.waitUntil { try await pool.read { try OutboxMessage.fetchCount($0) } == 1 }
            try await Task.sleep(for: .milliseconds(500))
            let (outbox, uploads) = try await pool.read { db in
                (try OutboxMessage.fetchCount(db), try PendingOperation.fetchAll(db).filter { $0.type == .saveDraft }.count)
            }
            #expect(outbox == 1 && uploads == 0, "the email is in the Outbox and no draft of it goes to the server")
        }
    }

    @Test("A saved draft opened, left unchanged and closed is not written")
    func unchangedDraftIsNotWritten() async throws {
        let id = "compose-leaving-unchanged"
        try await withCard({ account, pool in
            _ = try await Self.insertServerDraft(pool, id: id)
            return ComposeView(account: account, prefillDraftId: id)
        }) { card in
            let before = try #require(try await card.drafts().first)
            try await card.leaveAndSettle()
            try card.close()
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "Close doesn't ask")
            let after = try #require(try await card.drafts().first)
            #expect(after.updatedAt == before.updatedAt && after.isSameVersion(as: before))
            let queued = try await card.pool.read { try PendingOperation.fetchCount($0) }
            #expect(queued == 0)
        }
    }

    @Test("A reply with only the AI suggestion on offer leaves no draft, though Close asks about it")
    func suggestionAloneIsNotKept() async throws {
        let scratch = try TestDatabase.make()
        try TestDatabase.insertAccount(scratch, id: Self.accountId, email: "me@example.com")
        try TestDatabase.insertFolder(scratch, accountId: Self.accountId)
        let email = try TestDatabase.insertMessageHeader(
            scratch, messageId: "leaving-1", subject: "Picnic", from: "sam@example.com", fromAddress: "sam@example.com",
            to: "me@example.com", folderId: "\(Self.accountId):INBOX", accountId: Self.accountId)
        try await withCard({ account, _ in
            ComposeView(replyTo: email, suggestion: ReplyResult(body: "Yes, Saturday.", textMessage: nil), account: account)
        }) { card in
            try await card.leaveAndSettle()
            #expect(try await card.drafts().isEmpty, "nothing was typed")
            try card.close()
            try await Self.waitUntil { card.alert != nil }
            #expect(card.alert?.title == "Save Draft?", "control: the suggestion is on offer")
        }
    }

    // MARK: - Compose taken away (#2326)

    /// Takes compose away as a tapped notification does, and waits until its screen is gone.
    private static func takeAway(_ card: Card) async throws {
        card.stage.isOpen = false
        try await waitUntil { card.view == nil }
        try #require(card.view == nil, "control: compose is gone")
    }

    private static func uploads(_ card: Card) async throws -> [OperationType] {
        try await card.pool.read { try PendingOperation.fetchAll($0).map(\.type) }
    }

    private static func reply(_ card: Card) async throws -> ComposeView {
        let found = try await card.pool.read { try MessageHeader.filter(Column("messageId") == "901").fetchOne($0) }
        let email: MessageHeader = try #require(found)
        return ComposeView(replyTo: email, account: try await card.account())
    }

    /// An email to answer, in the app's own database.
    private static func insertEmail(_ pool: DatabasePool) async throws -> MessageHeader {
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "901", subject: "Picnic", from: "Sam", fromAddress: "sam@example.com", to: "me@example.com",
            date: Date().addingTimeInterval(-600), snippet: "", folderId: "\(accountId):INBOX", accountId: accountId,
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "taken-away@example.com"
        let row = header
        try await pool.write { try row.insert($0) }
        return row
    }

    @Test("Taken away before the user decided, the email is in Drafts and its upload no longer waits")
    func takenAwayIsKept() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try await Self.takeAway(card)
            try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
            let draft = try #require(try await card.drafts().first, "the words are in Drafts")
            #expect(try await card.drafts().map(\.body) == ["Saturday works"])
            #expect(try await Self.uploads(card) == [.saveDraft])
            let listed = try await card.pool.read { db in
                try MessageHeader.filter(Column("folderPath") == "Drafts").fetchCount(db)
            }
            #expect(listed == 1, "it is in the Drafts list")
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(draft.id) }
            #expect(!DraftSessionRegistry.shared.isActive(draft.id) && !DraftSessionRegistry.shared.isUploadHeld(draft.id))
        }
    }

    @Test("Taken away while Close is asking, the email is kept: nobody answered")
    func takenAwayUnderTheQuestion() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try await Task.sleep(for: .milliseconds(500))
            #expect(card.alert?.title == "Save Draft?", "control: Close asks")
            #expect(try await card.drafts().isEmpty, "a question over compose saves nothing")
            card.stage.isOpen = false
            try await Self.waitUntil { try await !card.drafts().isEmpty }
            #expect(try await card.drafts().map(\.body) == ["Saturday works"])
        }
    }

    @Test("A camera over compose is no closing: nothing is saved and the draft stays open")
    func coveredIsNotTakenAway() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            let compose = try #require(card.controller.presentedViewController)
            card.stage.isCovered = true
            try await Self.waitUntil { compose.presentedViewController != nil }
            try await Task.sleep(for: .milliseconds(1000))
            #expect(compose.presentedViewController != nil, "control: compose is covered")
            let whileCovered = try await card.drafts()
            card.stage.isCovered = false
            try await Self.waitUntil { compose.presentedViewController == nil }
            try await Task.sleep(for: .milliseconds(500))
            #expect(whileCovered.isEmpty)
            #expect(card.field?.text == "Saturday works", "compose stays as it was")
            try await card.close("Discard")
            #expect(try await card.drafts().isEmpty)
        }
    }

    /// Opens the app's own attachment preview over compose, as when its download ends after Reply was tapped, and
    /// waits until SwiftUI has reported compose as gone.
    private static func openPreview(_ card: Card) async throws -> UIViewController {
        let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
        try Data("A file".utf8).write(to: file)
        let compose = try #require(card.controller.presentedViewController)
        #expect(AttachmentQuickLook.present(url: file), "control: the preview opens")
        // UIKit puts the preview over compose only once compose's own sheet has come to rest.
        try await waitUntil { compose.presentedViewController != nil }
        let preview = try #require(compose.presentedViewController, "control: the preview is over compose")
        // Measured: up to four seconds for the first preview, under one for the next.
        try await waitUntil { preview.viewIfLoaded?.window != nil && !preview.isBeingPresented }
        try await Task.sleep(for: .milliseconds(1500))
        return preview
    }

    private static func closePreview(_ preview: UIViewController) async throws {
        preview.dismiss(animated: true)
        try await waitUntil { !AttachmentQuickLook.isShowing }
        #expect(!AttachmentQuickLook.isShowing, "control: the preview is closed")
        try await Task.sleep(for: .milliseconds(500))
    }

    private static func typeAtTheEnd(_ words: String, _ card: Card) async throws {
        let field = try #require(card.field)
        field.becomeFirstResponder()
        field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
        field.insertText(words)
        try await Task.sleep(for: .milliseconds(300))
    }

    /// This email's copies on the server, beside the other draft there.
    private static func copies(_ server: FakeIMAPServer) -> [String] {
        server.messages(in: "Drafts").map { String(decoding: $0.raw, as: UTF8.self) }.filter { !$0.contains("An earlier draft") }
    }

    @Test("Under an attachment's preview the words are saved and wait with their upload; back in compose more words go into the same draft, and Save, Send, Discard or a tapped notification ends with one draft or none",
          arguments: ["Save", "Send", "Discard", "taken away", "taken away with the preview"])
    func coveredByAPreview(ending: String) async throws {
        try await withCard({ account, _ in
            ComposeView(
                account: account, prefillTo: ["kim@example.com"], prefillSubject: "Picnic", prefillAttachments: [Self.earlierFile])
        }) { card in
            /// The person and the file compose shows.
            @MainActor func showsPersonAndFile() throws -> Bool {
                let view = try #require(card.view)
                return ThreadChatTests.shows("kim@example.com", in: view) && ThreadChatTests.shows(Self.earlierFile.filename, in: view)
            }
            try await Self.withServer { server in
                try await card.type("Saturday works")
                let isShown = try showsPersonAndFile()
                #expect(isShown, "control: the person and the file are on screen")
                let preview = try await Self.openPreview(card)
                try await Self.waitUntil { try await !card.drafts().isEmpty }
                let kept = try #require(try await card.drafts().first, "the words are in Drafts")
                #expect(kept.body == "Saturday works")
                await AccountManager.shared.drainPendingQueue()
                try await Task.sleep(for: .milliseconds(500))
                #expect(DraftSessionRegistry.shared.openCount(kept.id) == 1, "compose is still open")
                #expect(Self.copies(server).isEmpty, "so nothing is uploaded yet")

                var words = "Saturday works"
                if ending == "taken away with the preview" {
                    card.stage.isOpen = false
                    try await Self.waitUntil { card.view == nil }
                } else {
                    try await Self.closePreview(preview)
                    let isUntouched = try showsPersonAndFile()
                    #expect(card.field?.text == words && isUntouched, "compose is as it was")
                    #expect(DraftSessionRegistry.shared.openCount(kept.id) == 1)
                    try await Self.typeAtTheEnd(" for me", card)
                    words += " for me"
                    switch ending {
                    case "taken away": try await Self.takeAway(card)
                    case "Send":
                        let view = try #require(card.view)
                        let send = try #require(HostedAccessibility.element(labelled: "Send", in: view))
                        #expect(send.accessibilityActivate())
                        try await Self.waitUntil { !card.stage.isOpen }
                    default: try await card.close(ending)
                    }
                }
                try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(kept.id) }
                #expect(!DraftSessionRegistry.shared.isActive(kept.id), "the mark goes with compose")
                await ComposeLeaveSaveServerTests.settle()
                let drafts = try await card.drafts()
                if ending == "Discard" {
                    #expect(drafts.isEmpty && Self.copies(server).isEmpty)
                } else if ending == "Send" {
                    #expect(try await card.pool.read { try OutboxMessage.fetchCount($0) } == 1)
                    #expect(Self.copies(server).isEmpty, "no draft beside the outgoing email")
                } else {
                    #expect(drafts.map(\.id) == [kept.id] && drafts.map(\.body) == [words], "the same draft, with the newest words")
                    let copies = Self.copies(server)
                    #expect(copies.count == 1 && copies.allSatisfy { $0.contains(words) })
                }
            }
        }
    }

    @Test("A preview noted as showing while compose is gone for good: the draft is on the phone, and it goes up once no mark is left, as after the app's next start")
    func previewNotedWrongly() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await Self.withServer { server in
                try await card.type("Saturday works")
                let (writer, release) = await Self.holdWriter(card.pool)
                try await Self.takeAway(card)
                let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
                try Data("A file".utf8).write(to: file)
                #expect(AttachmentQuickLook.present(url: file), "control: a preview is noted before the words are saved")
                release.signal()
                try await writer.value
                try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
                await AccountManager.shared.drainPendingQueue()
                try await Task.sleep(for: .milliseconds(500))
                let draft = try #require(try await card.drafts().first)
                #expect(draft.body == "Saturday works")
                #expect(DraftSessionRegistry.shared.openCount(draft.id) == 1 && Self.copies(server).isEmpty, "control: the mark was left")

                let preview = try #require(card.controller.presentedViewController)
                try await Self.closePreview(preview)
                // The marks are in memory only, so the app's next start has none.
                DraftSessionRegistry.shared.unregister(draft.id)
                await ComposeLeaveSaveServerTests.settle()
                let copies = Self.copies(server)
                #expect(copies.count == 1 && copies.allSatisfy { $0.contains("Saturday works") })
            }
        }
    }

    @Test("A preview closed again before the words are saved: compose is back, so its draft stays open and isn't uploaded")
    func previewClosedBeforeTheWordsAreSaved() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await Self.withServer { server in
                try await card.type("Saturday works")
                let (writer, release) = await Self.holdWriter(card.pool)
                try await Self.closePreview(Self.openPreview(card))
                #expect(try await card.drafts().isEmpty, "control: the words are still being saved")
                release.signal()
                try await writer.value
                // Nothing else saves here: these words show that compose was reported gone.
                try await Self.waitUntil { try await !card.drafts().isEmpty }
                let draft = try #require(try await card.drafts().first)
                #expect(draft.body == "Saturday works")
                await AccountManager.shared.drainPendingQueue()
                try await Task.sleep(for: .milliseconds(500))
                #expect(DraftSessionRegistry.shared.openCount(draft.id) == 1 && Self.copies(server).isEmpty)

                try await Self.takeAway(card)
                // The upload is held as long as the mark stands, and the queue is quiet then.
                try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(draft.id) }
                await ComposeLeaveSaveServerTests.settle()
                let copies = Self.copies(server)
                #expect(copies.count == 1 && copies.allSatisfy { $0.contains("Saturday works") }, "compose gone, it goes up")
            }
        }
    }

    /// Send saves the draft before it queues the email, so its row is newer than the preview.
    @Test("After a preview compose is back: words written after a Send in vain are saved on leaving")
    func wordsAfterAPreviewAndASendInVain() async throws {
        try await withCard({ account, _ in
            ComposeView(account: account, prefillTo: ["kim@example.com"], prefillSubject: "Picnic")
        }) { card in
            try await card.type("Saturday works")
            try await Self.closePreview(Self.openPreview(card))
            #expect(try await card.drafts().map(\.body) == ["Saturday works"], "control: the preview took compose away")
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_send BEFORE INSERT ON outboxMessage
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            let view = try #require(card.view)
            let send = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Send" })
            #expect(send.accessibilityActivate())
            try await Self.waitUntil { card.alert != nil }
            try card.press("OK", on: try #require(card.alert, "Send says that it failed"))
            try await Self.waitUntil { card.alert == nil }

            try await Self.typeAtTheEnd(" for me", card)
            try await card.leave { try await card.drafts().first?.body == "Saturday works for me" }
            #expect(try await card.drafts().map(\.body) == ["Saturday works for me"])
        }
    }

    @Test("After a preview compose is back: words removed there and compose taken away leave no draft")
    func wordsRemovedAfterAPreview() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("a")
            try await Self.closePreview(Self.openPreview(card))
            #expect(try await card.drafts().map(\.body) == ["a"], "control: the preview took compose away")
            let field = try #require(card.field)
            field.becomeFirstResponder()
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
            field.deleteBackward()
            try await Task.sleep(for: .milliseconds(300))
            #expect(card.field?.text == "", "control: the words are removed")
            try await Self.takeAway(card)
            try await Self.waitUntil { try await card.drafts().isEmpty }
            #expect(try await card.drafts().isEmpty, "an empty email is no draft")
        }
    }

    @Test("Five previews over an unchanged email save it once, and an empty compose never")
    func previewsOverAnUnchangedEmail() async throws {
        for words in ["Saturday works", ""] {
            try await withCard({ account, _ in ComposeView(account: account) }) { card in
                if !words.isEmpty { try await card.type(words) }
                var saves: [Double] = []
                for _ in 0..<5 {
                    let preview = try await Self.openPreview(card)
                    saves += try await card.drafts().map(\.updatedAt)
                    try await Self.closePreview(preview)
                }
                #expect(card.field?.text == words)
                let drafts = try await card.drafts()
                let uploads = try await Self.uploads(card)
                if words.isEmpty {
                    #expect(drafts.isEmpty && uploads.isEmpty && saves.isEmpty)
                } else {
                    #expect(drafts.count == 1 && saves.count == 5 && Set(saves).count == 1, "one save")
                    #expect(uploads == [.saveDraft], "one upload")
                }
            }
        }
    }

    @Test("The app left and compose taken away right after each other, in either order, make one draft and one upload",
          arguments: [true, false])
    func takenAwayAndLeft(leftFirst: Bool) async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            let (writer, release) = await Self.holdWriter(card.pool)
            if leftFirst {
                card.stage.phase = .background
                try await Task.sleep(for: .milliseconds(200))
                card.stage.isOpen = false
            } else {
                card.stage.isOpen = false
                card.stage.phase = .background
            }
            try await Task.sleep(for: .milliseconds(500))
            release.signal()
            try await writer.value
            try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
            try await Task.sleep(for: .milliseconds(700))
            #expect(try await card.drafts().map(\.body) == ["Saturday works"])
            #expect(try await Self.uploads(card) == [.saveDraft])
        }
    }

    @Test("Closed by the user, nothing is saved after that: Save keeps its one save, Discard and an unchanged Close leave none",
          arguments: ["Save", "Discard", "unchanged"])
    func decidedIsNotSavedAgain(answer: String) async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            if answer == "unchanged" {
                try card.close()
                try await Self.waitUntil { !card.stage.isOpen }
            } else {
                try await card.type("Saturday works")
                try await card.close(answer)
            }
            let after = try await card.drafts()
            #expect(after.map(\.body) == (answer == "Save" ? ["Saturday works"] : []))
            try await Task.sleep(for: .milliseconds(1500))
            #expect(card.view == nil, "control: compose is gone")
            let later = try await card.drafts()
            #expect(later.map(\.updatedAt) == after.map(\.updatedAt), "no second save")
            #expect(try await Self.uploads(card) == (answer == "Save" ? [.saveDraft] : []))
        }
    }

    @Test("Taken away while Discard is running, the email stays discarded")
    func takenAwayDuringDiscard() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try await card.leave { try await !card.drafts().isEmpty }
            #expect(try await card.drafts().count == 1, "control: leaving saved it")
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            let (writer, release) = await Self.holdWriter(card.pool)
            try card.press("Discard", on: try #require(card.alert, "Close asks"))
            try await Task.sleep(for: .milliseconds(200))
            card.stage.isOpen = false
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await card.drafts().count == 1, "control: Discard is still waiting")
            release.signal()
            try await writer.value
            try await Self.waitUntil { try await card.drafts().isEmpty }
            try await Task.sleep(for: .milliseconds(700))
            #expect(try await card.drafts().isEmpty)
        }
    }

    @Test("Taken away while Send is running: the sent email leaves no draft beside it, a refused one is in Drafts",
          arguments: [true, false])
    func takenAwayDuringSend(refused: Bool) async throws {
        try await withCard({ account, _ in
            ComposeView(account: account, prefillTo: ["kim@example.com"], prefillSubject: "Picnic")
        }) { card in
            try await card.type("Saturday works")
            if refused {
                try await card.pool.write { db in
                    try db.execute(sql: """
                        CREATE TRIGGER refuse_send BEFORE INSERT ON outboxMessage
                        BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                        """)
                }
            }
            let (writer, release) = await Self.holdWriter(card.pool)
            let view = try #require(card.view)
            let send = try #require(HostedAccessibility.element(labelled: "Send", in: view))
            #expect(send.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(300))
            try await Self.takeAway(card)
            #expect(try await card.drafts().isEmpty, "control: the Send is under way")
            release.signal()
            try await writer.value
            if refused {
                try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
                #expect(try await card.drafts().map(\.body) == ["Saturday works"])
                #expect(try await Self.uploads(card) == [.saveDraft], "the words are in Drafts")
            } else {
                try await Self.waitUntil { try await card.pool.read { try OutboxMessage.fetchCount($0) } == 1 }
                try await Task.sleep(for: .milliseconds(1000))
                #expect(try await card.pool.read { try OutboxMessage.fetchCount($0) } == 1)
                #expect(try await Self.uploads(card).isEmpty, "no draft of it goes to the server")
                let listed = try await card.pool.read { db in
                    try MessageHeader.filter(Column("folderPath") == "Drafts").fetchCount(db)
                }
                #expect(listed == 0, "nor into the Drafts list")
            }
        }
    }

    @Test("Taken away while a Save is running that the queue then refuses, the email is in Drafts all the same")
    func takenAwayDuringARefusedSave() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            // Refuses what was saved up to this time, so Save's own write and not the one after it.
            let limit = Date().addingTimeInterval(2)
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_queue BEFORE INSERT ON pendingOperation
                    WHEN (SELECT MAX(updatedAt) FROM draft) < \(limit.timeIntervalSince1970)
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            let (writer, release) = await Self.holdWriter(card.pool)
            try card.press("Save", on: try #require(card.alert, "Close asks"))
            try await Task.sleep(for: .milliseconds(500))
            #expect(Date() < limit, "control: Save began before the limit")
            try await Self.takeAway(card)
            try await Task.sleep(for: .seconds(max(0, limit.timeIntervalSinceNow) + 0.2))
            release.signal()
            try await writer.value
            try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
            #expect(try await card.drafts().map(\.body) == ["Saturday works"])
            #expect(try await Self.uploads(card) == [.saveDraft])
            let saved = try #require(try await card.drafts().first).updatedAt
            #expect(saved > limit.timeIntervalSince1970, "control: Save's own write was refused")
        }
    }

    @Test("Answered again, also before the words were saved: Reply shows them, and its own Save works",
          arguments: [true, false])
    func answeredAgain(atOnce: Bool) async throws {
        try await withCard({ account, pool in
            ComposeView(replyTo: try await Self.insertEmail(pool), account: account)
        }) { card in
            try await card.type("Saturday works")
            if atOnce {
                let (writer, release) = await Self.holdWriter(card.pool)
                let again = try await Self.reply(card)
                try await Self.takeAway(card)
                try await card.open(again)
                try await Task.sleep(for: .milliseconds(1000))
                #expect(try await card.drafts().isEmpty, "control: the words are not saved yet")
                release.signal()
                try await writer.value
            } else {
                try await Self.takeAway(card)
                try await Self.waitUntil { try await !Self.uploads(card).isEmpty }
                try await card.open(try await Self.reply(card))
            }
            try await Self.waitUntil { card.field?.text == "Saturday works" }
            #expect(card.field?.text == "Saturday works", "Reply brings the words back")
            try await Task.sleep(for: .milliseconds(1000))
            let field = try #require(card.field)
            field.becomeFirstResponder()
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
            field.insertText(" for me")
            try await Task.sleep(for: .milliseconds(300))
            try await card.close("Save")
            #expect(try await card.drafts().map(\.body) == ["Saturday works for me"], "one draft, with the newer words")
        }
    }

    @Test("Answered again twice while the words are still being saved: the last one shows them, and its Save works")
    func answeredAgainTwice() async throws {
        try await withCard({ account, pool in
            ComposeView(replyTo: try await Self.insertEmail(pool), account: account)
        }) { card in
            try await card.type("Saturday works")
            let (writer, release) = await Self.holdWriter(card.pool)
            try await Self.takeAway(card)
            for again in [true, false] {
                try await card.open(try await Self.reply(card))
                try await Self.waitUntil { card.view != nil }
                try await Task.sleep(for: .milliseconds(700))
                if again { try await Self.takeAway(card) }
            }
            #expect(try await card.drafts().isEmpty, "control: the words are not saved yet")
            release.signal()
            try await writer.value
            try await Self.waitUntil { card.field?.text == "Saturday works" }
            #expect(card.field?.text == "Saturday works")
            try await Task.sleep(for: .milliseconds(1000))
            try #require(card.field).insertText("!")
            try await Task.sleep(for: .milliseconds(300))
            try await card.close("Save")
            let drafts = try await card.drafts()
            #expect(drafts.count == 1 && drafts.first?.body.contains("!") == true)
        }
    }

    @Test("When the words could not be saved, Reply opens empty, can be written in, and is saved")
    func answeredAgainAfterAFailedSave() async throws {
        try await withCard({ account, pool in
            ComposeView(replyTo: try await Self.insertEmail(pool), account: account)
        }) { card in
            try await card.type("Saturday works")
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_draft BEFORE INSERT ON draft
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            try await Self.takeAway(card)
            try await card.open(try await Self.reply(card))
            try await Self.waitUntil { card.field != nil }
            #expect(card.field?.text == "", "Reply starts empty")
            #expect(try await card.drafts().isEmpty, "control: the save was refused")
            try await card.pool.write { try $0.execute(sql: "DROP TRIGGER refuse_draft") }
            try await Task.sleep(for: .milliseconds(1000))
            try await card.type("Sunday then")
            try await card.close("Save")
            #expect(try await card.drafts().map(\.body) == ["Sunday then"])
        }
    }

    @Test("An account that is gone keeps nothing: no draft without a mailbox")
    func accountGone() async throws {
        try await withCard({ account, _ in ComposeView(account: account) }) { card in
            try await card.type("Saturday works")
            try await card.pool.write { _ = try Account.deleteAll($0) }
            try await Self.takeAway(card)
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await card.drafts().isEmpty)
        }
    }

    // MARK: - What the assistant is told about its card (#2335)

    /// The assistant's wait for a card, as its tools do it, and the text the tool then gives it.
    @MainActor
    private final class Asked {
        private(set) var told: String?
        private var report: (@MainActor (ComposeOutcome) -> Void)?
        private var request: Task<Void, Never>?

        func start() async throws {
            request = Task { @MainActor in
                let outcome = await AgentToolRouter.shared.enqueueComposeAndAwaitOutcome { onOutcome, state in
                    self.report = onOutcome
                    return AgentToolRouter.ComposeRequest(
                        mode: .compose, replyTo: nil, to: [], cc: [], bcc: [], subject: nil, body: nil,
                        origin: ComposeOrigin(sessionKey: "told-about-its-card", screen: .chat), onOutcome: onOutcome,
                        outcomeState: state)
                }
                self.told = outcome.describeForLLM
            }
            try await ComposeLeavingTheAppTests.waitUntil { self.report != nil }
            try #require(report != nil, "control: the assistant waits")
        }

        func hear(_ outcome: ComposeOutcome) { report?(outcome) }
        func stop() { request?.cancel() }
    }

    fileprivate enum CardEnd: String, CaseIterable {
        case send, save, discard, close, takenAway

        var told: String {
            switch self {
            case .send: "Email sent successfully."
            case .save: "User saved the email as a draft."
            case .discard: "User discarded the email."
            case .close, .takenAway: ComposeLeavingTheAppTests.closed
            }
        }
    }

    nonisolated private static let closed = "User closed the compose window without sending."

    /// A photo that never lands.
    private static func photoThatNeverLands() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "public.png", visibility: .all) { _ in nil }
        return provider
    }

    /// The card the assistant asked for, ready to be sent.
    private func withAskedCard(photo: Bool = false, _ body: @MainActor (Card, Asked) async throws -> Void) async throws {
        let asked = Asked()
        defer { asked.stop() }
        try await withCard({ account, _ in
            try await asked.start()
            return ComposeView(
                account: account, prefillTo: ["kim@example.com"], prefillSubject: "Picnic", prefillBody: "Saturday works",
                attachmentPick: photo ? .photos([Self.photoThatNeverLands()]) : nil, onAgentOutcome: { asked.hear($0) })
        }) { try await body($0, asked) }
    }

    private static func tapSend(_ card: Card) throws {
        let view = try #require(card.view)
        let send = try #require(HostedAccessibility.element(labelled: "Send", in: view))
        #expect(send.accessibilityActivate())
    }

    @Test("The assistant is told how its card really ended, also when a file's preview was over it before",
          arguments: [false, true], CardEnd.allCases)
    fileprivate func toldHowTheCardEnded(preview: Bool, end: CardEnd) async throws {
        try await withAskedCard { card, asked in
            if preview {
                let shown = try await Self.openPreview(card)
                #expect(asked.told == nil, "a cover is no end")
                try await Self.closePreview(shown)
            }
            #expect(asked.told == nil, "the card is still open")
            switch end {
            case .send: try Self.tapSend(card)
            case .save, .discard:
                try await Self.typeAtTheEnd(" for me", card)
                try await card.close(end == .save ? "Save" : "Discard")
            case .close: try card.close()
            case .takenAway: card.stage.isOpen = false
            }
            try await Self.waitUntil { asked.told != nil }
            #expect(asked.told == end.told)
        }
    }

    /// The file still loads, and may do so for minutes: the assistant doesn't wait for it.
    @Test("A card taken away with the preview over it is told as closed at once, also while a file loads", arguments: [false, true])
    func toldWhenTheCardGoesWithItsPreview(photo: Bool) async throws {
        try await withAskedCard(photo: photo) { card, asked in
            _ = try await Self.openPreview(card)
            #expect(asked.told == nil, "a cover is no end")
            try await Self.takeAway(card)
            try await Self.waitUntil { asked.told != nil }
            #expect(asked.told == Self.closed)
        }
    }

    /// A tapped notification can take the card away before the preview is up. UIKit then drops the preview, or shows it
    /// although the card is gone: the user closes it by its own button. The card doesn't appear again.
    @Test("A card taken away as its preview is about to open is told as closed, at the latest when the user closes that preview",
          arguments: [false, true], [0, 50])
    func toldWhenTheCardGoesBeforeItsPreviewIsUp(photo: Bool, wait: Int) async throws {
        try await withAskedCard(photo: photo) { card, asked in
            let window = try #require(card.controller.view.window)
            let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
            try Data("A file".utf8).write(to: file)
            #expect(AttachmentQuickLook.present(url: file), "control: a preview is asked for")
            if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
            card.stage.isOpen = false
            try await Self.waitUntil {
                if asked.told == nil { _ = HostedAccessibility.activate(labelled: "close", in: window) }
                return asked.told != nil
            }
            #expect(asked.told == Self.closed)
            #expect(!AttachmentQuickLook.isShowing || asked.told == nil, "nothing is told while a preview shows")
        }
    }

    /// UIKit refuses to present and lets the preview go, here only when told to.
    private final class Refusing: UIViewController {
        var refused: UIViewController?
        override func present(_ controller: UIViewController, animated: Bool, completion: (() -> Void)? = nil) { refused = controller }
    }

    /// `body` with a screen in front of the card's that refuses every preview asked for.
    private static func whileRefusing(_ card: Card, _ body: @MainActor (Refusing) async throws -> Void) async throws {
        let cardWindow = try #require(card.view?.window)
        let window = UIWindow(windowScene: try #require(cardWindow.windowScene))
        let refusing = Refusing()
        window.rootViewController = refusing
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            cardWindow.makeKey()
        }
        try await body(refusing)
    }

    @Test("What waits for a preview's end runs then, once, and is let go; with no preview it runs at once")
    func waitingRunsOnce() async throws {
        final class Held {}
        try await withAskedCard { card, _ in
            try await Self.whileRefusing(card) { refusing in
                let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
                try Data("A file".utf8).write(to: file)
                var runs = 0
                AttachmentQuickLook.whenNoneShows { runs += 1 }
                #expect(runs == 1, "no preview shows")
                runs = 0
                weak var held: Held?
                for preview in 1...2 {
                    #expect(AttachmentQuickLook.present(url: file), "control: preview \(preview) is asked for")
                    if preview == 1 {
                        let one = Held()
                        held = one
                        AttachmentQuickLook.whenNoneShows {
                            _ = one
                            runs += 1
                        }
                    }
                    #expect(runs == preview - 1)
                    refusing.refused = nil
                    try await Self.waitUntil { !AttachmentQuickLook.isShowing }
                    #expect(!AttachmentQuickLook.isShowing, "control: preview \(preview) has ended")
                    #expect(runs == 1)
                }
                #expect(held == nil, "nothing keeps what has run")
            }
        }
    }

    @Test("A card taken away while a preview is on its way that never comes up is told as closed once that preview is let go")
    func toldWhenThePreviewNeverComesUp() async throws {
        try await withAskedCard(photo: true) { card, asked in
            let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
            try Data("A file".utf8).write(to: file)
            try await Self.whileRefusing(card) { refusing in
                #expect(AttachmentQuickLook.present(url: file))
                #expect(refusing.refused != nil, "control: it is asked for and doesn't come up")
                try await Self.takeAway(card)
                try await Task.sleep(for: .milliseconds(500))
                #expect(asked.told == nil && AttachmentQuickLook.isShowing, "control: it may still come")
                refusing.refused = nil
                try await Self.waitUntil { asked.told != nil }
                #expect(asked.told == Self.closed)
            }
        }
    }

    /// Save waits for the file a few seconds, then ends with a question nobody sees in a card that is gone.
    @Test("A card taken away while its Save waits for a file that never lands is told as closed when that Save ends")
    func toldWhenASaveWaitsForAFileThatNeverLands() async throws {
        try await withAskedCard(photo: true) { card, asked in
            try await Self.typeAtTheEnd(" for me", card)
            try card.close()
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try card.press("Save", on: try #require(card.alert, "Close asks"))
            try await Task.sleep(for: .milliseconds(500))
            try await Self.takeAway(card)
            try await Task.sleep(for: .milliseconds(500))
            #expect(asked.told == nil, "the Save still waits for the file")
            try await Self.waitUntil { asked.told != nil }
            #expect(asked.told == Self.closed)
        }
    }

    fileprivate enum Interrupted: CaseIterable { case send, save, discard }

    @Test("A card taken away while Send, Save or Discard runs: the assistant is told what came of it, and only then",
          arguments: Interrupted.allCases, [false, true])
    fileprivate func toldAfterTheCardWasTakenAway(_ running: Interrupted, refused: Bool) async throws {
        try await withAskedCard { card, asked in
            if running != .send {
                try await Self.typeAtTheEnd(" for me", card)
                try await card.leave { try await !card.drafts().isEmpty }
                #expect(try await card.drafts().count == 1, "control: leaving saved it")
                try await Self.typeAtTheEnd("!", card)
                try card.close()
                try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            }
            if refused {
                let refusal = switch running {
                case .send: "BEFORE INSERT ON outboxMessage"
                case .save: "BEFORE UPDATE ON draft"
                case .discard: "BEFORE DELETE ON draft"
                }
                try await card.pool.write { db in
                    try db.execute(sql: "CREATE TRIGGER refuse \(refusal) BEGIN SELECT RAISE(ABORT, 'refused by the test'); END")
                }
            }
            let (writer, release) = await Self.holdWriter(card.pool)
            switch running {
            case .send: try Self.tapSend(card)
            case .save: try card.press("Save", on: try #require(card.alert, "Close asks"))
            case .discard: try card.press("Discard", on: try #require(card.alert, "Close asks"))
            }
            try await Task.sleep(for: .milliseconds(500))
            try await Self.takeAway(card)
            try await Task.sleep(for: .milliseconds(500))
            let early = asked.told
            release.signal()
            try await writer.value
            #expect(early == nil, "nothing is decided yet")
            try await Self.waitUntil { asked.told != nil }
            let decided: CardEnd = switch running { case .send: .send; case .save: .save; case .discard: .discard }
            #expect(asked.told == (refused ? Self.closed : decided.told))
            #expect(try await card.pool.read { try OutboxMessage.fetchCount($0) } == (running == .send && !refused ? 1 : 0))
        }
    }

    @Test("A Send refused in a card that is gone, with a preview elsewhere by then: told as closed once that one ends")
    func toldUnderAnotherPreview() async throws {
        try await withAskedCard { card, asked in
            try await card.pool.write { db in
                try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON outboxMessage BEGIN SELECT RAISE(ABORT, 'refused by the test'); END")
            }
            let (writer, release) = await Self.holdWriter(card.pool)
            try Self.tapSend(card)
            try await Task.sleep(for: .milliseconds(300))
            try await Self.takeAway(card)
            // SwiftUI reports the card gone only a moment later; before that the preview would cover it.
            try await Task.sleep(for: .milliseconds(500))
            #expect(asked.told == nil && !AttachmentQuickLook.isShowing, "control: gone, with no preview yet")
            let file = URL.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).txt")
            try Data("A file".utf8).write(to: file)
            #expect(AttachmentQuickLook.present(url: file), "control: a preview shows")
            try await Task.sleep(for: .milliseconds(300))
            #expect(asked.told == nil, "the Send still runs")
            release.signal()
            try await writer.value
            try await Self.waitUntil { card.controller.presentedViewController?.viewIfLoaded?.window != nil }
            let preview = try #require(card.controller.presentedViewController)
            // In a card that is gone a refused Send keeps the words, right as it ends.
            try await Self.waitUntil { try await !card.drafts().isEmpty }
            #expect(try await card.drafts().count == 1, "control: the Send has ended")
            try await Task.sleep(for: .milliseconds(300))
            #expect(asked.told == nil && AttachmentQuickLook.isShowing, "it waits for the preview")
            try await Self.closePreview(preview)
            try await Self.waitUntil { asked.told != nil }
            #expect(asked.told == Self.closed)
        }
    }
}
