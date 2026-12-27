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
    }

    private struct Host: View {
        @Bindable var stage: Stage
        let card: ComposeView

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $stage.isOpen) { card.environment(\.scenePhase, stage.phase) }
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
            let stage = Stage()
            let compose = try await card(account, pool)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(
                rootView: Host(stage: stage, card: compose).environment(store).environment(\.hasTabMailSession, true))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            @MainActor func takeDown() async {
                controller.dismiss(animated: false)
                stage.isOpen = false
                try? await Task.sleep(for: .milliseconds(300))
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
                card.stage.isOpen = true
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
}
