/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import TabMail

/// A new email's chat on screen, signed in, pushed in a navigation as the mailbox list pushes it,
/// against a real database: what the field shows of a reopened draft and of an empty one (focus,
/// mic, paperclip, the "e.g." line, the row's order and places), the typed words kept when another
/// screen hides the chat and it shows again, the attachments waiting above it and the files that could
/// not be added, Send's ask, its Cancel and
/// the way from it to "Add recipient", Send with someone picked, the header's sheet, the alert a
/// reopened draft with unreadable attachments shows, and what the app going to the background,
/// Back, "Leave without saving" and the screen going away any other way save, end, give back and
/// say. Also the Drafts row of a saved new email and which screen its draft opens in from Drafts
/// (`DraftComposePresenter`), in the list's cover or pushed, and with the setting changed meanwhile.
@Suite("New email as a chat, the whole screen", .serialized, .processGlobalState)
@MainActor
struct ChatNewThreadScreenTests {
    nonisolated private static let accountId = "chat-new-email-screen"
    nonisolated private static let generation = "generation"

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let account: Account
    }

    @MainActor
    private final class QueueRecorder {
        var calls: [String] = []
        /// Whether the draft was still kept from eviction as each save was admitted.
        var keptAtAdmission: [Bool] = []
        var answer = AccountManager.DraftQueueing.queued

        func queue(_ draftId: String, _ accountId: String) -> AccountManager.DraftQueueing {
            calls.append("\(draftId)|\(accountId)")
            keptAtAdmission.append(DraftSessionRegistry.shared.isActive(draftId))
            return answer
        }
    }

    /// The screen's scene phase and whether it is pushed, both moved by the test.
    @MainActor @Observable
    fileprivate final class Stage {
        var phase: ScenePhase = .active
        var pushed: ChatNewThreadModel?
        var shown = true
        /// Another screen pushed over the chat, which hides it until it is popped.
        var covered = false
        /// Pushed once: the root appearing again after Back does not push the chat again.
        var didPush = false
        /// Under the mail root's `ChatNewEmailReturnHost`; set before the screen opens.
        var bringsBack = false
        /// The email the user opens in the chat's place.
        var openedEmail = false
        /// A sheet of the list's own.
        var sheet = false
        /// The chat as the mail root's own cover, as a link that starts the app opens it, not pushed;
        /// set before the screen opens.
        var inCover = false
        var cover: ChatNewEmailCover?
        /// A saved draft the mail root opens in a cover of its own, in the new email's place.
        var draft = false
    }

    /// The mailbox list's navigation, reduced to the push: the chat is pushed once the root
    /// appears, as the compose button's tap pushes it, and Back pops it.
    private struct Navigation: View {
        @Bindable var stage: Stage
        let model: ChatNewThreadModel
        /// The app's navigation store, with the chat's account: the sent email's thread and a
        /// compose an Undo reopens read it, as under RootView.
        let navigationStore: NavigationStore

        var body: some View {
            if stage.shown {
                Group {
                    if stage.inCover {
                        // In the mail root's order: its draft's cover, then the new email's over it.
                        Color.clear
                            .fullScreenCover(isPresented: $stage.draft) { Text(ChatNewThreadScreenTests.openedDraft) }
                            .fullScreenCover(item: $stage.cover) { ChatNewEmailCoverView(cover: $0) }
                            .onAppear {
                                guard !stage.didPush else { return }
                                stage.didPush = true
                                stage.cover = ChatNewEmailCover(content: .chat(model))
                            }
                    } else if stage.bringsBack { stack.modifier(ChatNewEmailReturnHost()) } else { stack }
                }
                .environment(\.scenePhase, stage.phase)
                .environment(\.hasTabMailSession, true)
                .environment(navigationStore)
            } else {
                // The list the chat sat on, replaced (on iPad, another mailbox picked).
                Color.clear
            }
        }

        private var stack: some View {
            NavigationStack {
                Color.clear
                    .navigationDestination(item: $stage.pushed) {
                        ChatNewThreadView(model: $0)
                            .navigationDestination(isPresented: $stage.covered) { Color.black }
                    }
                    .navigationDestination(isPresented: $stage.openedEmail) { Text(ChatNewThreadScreenTests.openedEmail) }
                    .sheet(isPresented: $stage.sheet) { Text("A sheet") }
                    .onAppear {
                        guard !stage.didPush else { return }
                        stage.didPush = true
                        stage.pushed = model
                    }
            }
        }
    }

    fileprivate static let openedEmail = "The email the user opened"
    fileprivate static let openedDraft = "The draft the user opened"

    @MainActor
    private struct Screen {
        let controller: UIHostingController<AnyView>
        let stage: Stage
        /// Where the chat is: the window's root, or its cover.
        var view: UIView { (stage.inCover ? controller.presentedViewController?.view : nil) ?? controller.view }
    }

    // MARK: - The screen's behaviour

    @Test("Reopened, the draft's words are in the field; Send with nobody picked asks who it is to, and the ask's Add recipient opens the sheet")
    func reopenedWordsAndSendAsks() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await reopenedWordsAndSendAsksBody() }
    }

    private func reopenedWordsAndSendAsksBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let draft = try await savedDraft(fixture, body: "Lunch on Friday?", attachments: [Self.menu])
        let model = await ChatNewThreadModel.reopened(draft, account: fixture.account, queueDraftSave: { _, _ in .queued })
        #expect(model.attachments.map(\.data) == [Self.menu.data], "control: the reopened draft has its file")
        try await withScreen(model) { screen in
            try await Self.waitUntil { Self.fieldText(in: screen.view) == "Lunch on Friday?" }
            #expect(Self.fieldText(in: screen.view) == "Lunch on Friday?", "the reopened words are put in the field")
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view),
                    "Send takes a tap: \(HostedAccessibility.identifiers(in: screen.view))")
            try await Self.waitUntil { Self.alert(screen)?.title == ChatNewThreadView.askTitle }
            let ask = try #require(Self.alert(screen), "Send asks: \(String(describing: Self.topPresented(screen)))")
            #expect(ask.title == ChatNewThreadView.askTitle)
            #expect(ask.message == ChatNewThreadView.askMessage)
            try Self.press(ChatReplyToSheet.addRecipientTitle, on: ask)
            try await Self.waitUntil { Self.sheetIsUp(screen) }
            #expect(Self.sheetIsUp(screen), "the ask's Add recipient opens the sheet: \(Self.presentedLabels(screen))")
            #expect(model.words == "Lunch on Friday?", "the words stay")
            #expect(model.attachments.map(\.filename) == [Self.menu.filename], "the attachment stays")
            #expect(model.attachments.map(\.data) == [Self.menu.data], "with its bytes")
        }
    }

    @Test("The header shows New email as its subject, and its Add recipient opens the sheet titled Add recipient")
    func headerOpensTheSheet() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await headerOpensTheSheetBody() }
    }

    private func headerOpensTheSheetBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        try await withScreen(model) { screen in
            let names = try #require(Self.names(in: screen.view))
            #expect(HostedAccessibility.labels(in: screen.view).contains(ChatNewEmailSubjectLine.text),
                    "the subject line reads New email: \(HostedAccessibility.labels(in: screen.view).prefix(12))")
            #expect(Self.topPresented(screen) == nil, "control: nothing is open yet")
            #expect(names.accessibilityActivate())
            try await Self.waitUntil { Self.sheetIsUp(screen) }
            #expect(Self.sheetIsUp(screen), "the sheet opened: \(Self.presentedLabels(screen))")
        }
    }

    @Test("The words typed go to the draft, and the app going to the background saves them; the chat stays")
    func backgroundSaves() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backgroundSavesBody() }
    }

    private func backgroundSavesBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("See you at noon", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "See you at noon" }
            #expect(model.words == "See you at noon", "the field's words go to the draft")
            let before = try await rowCount(fixture)
            #expect(before == 0, "control: nothing is saved before the app leaves")
            screen.stage.phase = .background
            try await Self.waitUntil { recorder.calls.count == 1 }
            let savedRow = try await row(fixture, model.draftId)
            let saved = try #require(savedRow, "the background saved the draft")
            #expect(saved.body == "See you at noon")
            #expect(recorder.calls == ["\(model.draftId)|\(Self.accountId)"])
            #expect(screen.stage.pushed === model, "the chat stays open")
            #expect(DraftSessionRegistry.shared.isActive(model.draftId), "still open, still kept from eviction")
            try await Self.settle()
            #expect(Self.topPresented(screen) == nil, "a save that worked says nothing")
        }
    }

    /// The bug these two guard (#1202): the background's save waited for a loading photo, so an app
    /// ended meanwhile lost the words; and Back left as the photo failed, before the user saw it.
    @Test("The app going to the background while a photo loads saves the words at once, then the photo once it lands")
    func backgroundSavesWhileAPhotoLoads() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backgroundSavesWhileAPhotoLoadsBody() }
    }

    private func backgroundSavesWhileAPhotoLoadsBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("Not lost", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Not lost" }
            let loading = model.addPicked(["photo"]) { _ in
                for await _ in release { break }
                return (data: Data([7]) as Data?, type: UTType.png as UTType?)
            }
            screen.stage.phase = .background
            try await Self.waitUntil { recorder.calls.count == 1 }
            #expect(model.carryGate.outstanding == 1, "control: the photo is still loading")
            let first = try await row(fixture, model.draftId)
            #expect(first?.body == "Not lost", "the words are saved while the photo loads")
            releaseNow.yield(())
            await loading?.value
            try await Self.waitUntil { recorder.calls.count == 2 }
            let second = try await row(fixture, model.draftId)
            let saved = try #require(second)
            let names = try DraftAttachmentStorage.loadAttachments(dirName: saved.attachmentsDirName).map(\.filename)
            #expect(names == ["photo_1.png"], "the photo joins the draft once it lands")
            #expect(saved.body == "Not lost")
        }
    }

    @Test("Back while a photo loads waits for it; a photo that fails is shown before the chat leaves, and the words are saved")
    func backShowsAFailedPhotoBeforeLeaving() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backShowsAFailedPhotoBeforeLeavingBody() }
    }

    private func backShowsAFailedPhotoBeforeLeavingBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("With a photo", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "With a photo" }
            let loading = model.addPicked(["photo"]) { _ in
                for await _ in release { break }
                return (data: nil, type: UTType.png as UTType?)
            }
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
            try await Self.settle()
            #expect(screen.stage.pushed === model, "control: Back waits for the photo")
            releaseNow.yield(())
            await loading?.value
            try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
            let failure = try #require(Self.alert(screen), "the failed photo is shown")
            #expect(failure.message == DraftAttachmentImport.pickedFailureLabel(index: 0))
            try await Self.waitUntil { recorder.calls.count == 1 }
            try await Self.settle()
            #expect(screen.stage.pushed === model, "the chat stays until the user has seen it")
            let savedRow = try await row(fixture, model.draftId)
            #expect(savedRow?.body == "With a photo", "the words are saved")
            try Self.press("OK", on: failure)
            try await Self.waitUntil { Self.alert(screen) == nil }
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap again")
            try await Self.waitUntil { screen.stage.pushed == nil }
            #expect(screen.stage.pushed == nil, "and now leaves")
        }
    }

    /// A photo library that never answers held Back for good: the button stayed dimmed and the only
    /// way out was to end the app.
    @Test("Back does not wait for good for a photo that never lands: it asks, Stay keeps the email, and leaving saves the draft without the photo, which never joins it later")
    func backAsksWhenAPhotoNeverLands() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backAsksWhenAPhotoNeverLandsBody() }
    }

    private func backAsksWhenAPhotoNeverLandsBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("Still loading", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Still loading" }
            let loading = model.addPicked(["photo"]) { _ in
                for await _ in release { break }
                return (data: Data([7]) as Data?, type: UTType.png as UTType?)
            }
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
            try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
            let first = try #require(Self.alert(screen), "Back asks once it has waited")
            #expect(first.message == "If you leave now, your draft is saved without it.")
            try Self.press("Stay", on: first)
            try await Self.waitUntil { Self.alert(screen) == nil }
            try await Self.settle()
            #expect(screen.stage.pushed === model && model.words == "Still loading", "Stay keeps the email as it is")

            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap again")
            try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
            try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks again"))
            try await Self.waitUntil { screen.stage.pushed == nil }
            #expect(screen.stage.pushed == nil, "the chat leaves")
            let left = try await row(fixture, model.draftId)
            #expect(left?.body == "Still loading", "the words are saved")
            releaseNow.yield(())
            await loading?.value
            try await Self.settle()
            let later = try await row(fixture, model.draftId)
            #expect(later != nil && later?.attachmentsDirName == nil, "the photo does not join the draft after the user left it out")
            #expect(recorder.calls.count == 1)
        }
    }

    @Test("A new email closed any other way while a photo never lands still saves its words")
    func closingSavesTheWordsWhileAPhotoLoads() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("Closed over", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Closed over" }
            let loading = model.addPicked(["photo"]) { _ in
                for await _ in release { break }
                return (data: Data([7]) as Data?, type: UTType.png as UTType?)
            }
            screen.stage.pushed = nil
            try await Self.waitUntil { recorder.calls.count == 1 }
            #expect(model.carryGate.outstanding == 1, "control: the photo is still loading")
            let saved = try await row(fixture, model.draftId)
            #expect(saved?.body == "Closed over", "the words are saved")
            releaseNow.yield(())
            await loading?.value
            try await Self.waitUntil { recorder.calls.count == 2 }
            let joinedRow = try await row(fixture, model.draftId)
            let joined = try #require(joinedRow)
            let names = try DraftAttachmentStorage.loadAttachments(dirName: joined.attachmentsDirName).map(\.filename)
            #expect(names == ["photo_1.png"], "the photo joins the draft once it lands")
            #expect(joined.updatedAt == saved?.updatedAt, "dated by the close, not by the photo")
        }
    }

    /// The email each new email's chat holds, as the chats still in memory answer.
    private static func newEmailModels() -> [ChatNewThreadModel] {
        let models = NSMutableArray()
        NotificationCenter.default.post(name: .chatNewEmailModelForTesting, object: models)
        return models.compactMap { $0 as? ChatNewThreadModel }
    }

    /// A pick that loads until the test lets it go, with `data` (nil: it could not be loaded).
    private static func heldPhoto(_ data: Data?, on model: ChatNewThreadModel) -> (loading: Task<Void, Never>?, release: @MainActor () -> Void) {
        let (release, releaseNow) = AsyncStream<Void>.makeStream()
        let loading = model.addPicked(["photo"]) { _ in
            for await _ in release { break }
            return (data: data, type: UTType.png as UTType?)
        }
        return (loading, { releaseNow.yield(()) })
    }

    /// The photo is still wanted by the save the background started, which must not add it to the
    /// draft of a chat the user left without it.
    @Test("A photo the user left out after the app was in the background never joins the draft")
    func leftOutPhotoStaysOutAfterTheBackground() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model) { screen in
                #expect(ThreadChatTests.type("Without it", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Without it" }
                let photo = Self.heldPhoto(Data([7]), on: model)
                screen.stage.phase = .background
                try await Self.waitUntil { recorder.calls.count == 1 }
                screen.stage.phase = .active
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks"))
                try await Self.waitUntil { screen.stage.pushed == nil }
                #expect(screen.stage.pushed == nil, "the chat leaves")
                photo.release()
                await photo.loading?.value
                try await Self.settle()
                try await Self.settle()
                let later = try await row(fixture, model.draftId)
                #expect(later?.body == "Without it", "the words are saved")
                #expect(later != nil && later?.attachmentsDirName == nil, "without the photo")
                #expect(recorder.calls.count == 1, "nothing is saved after the chat left")
            }
        }
    }

    /// The field still takes words while the draft is saved.
    @Test("Words entered while the draft is saved without its photo are saved too, and the photo stays out")
    func wordsEnteredWhileLeavingAreSaved() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let (held, release) = AsyncStream<Void>.makeStream()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { id, account in
                let answer = recorder.queue(id, account)
                if recorder.calls.count == 1 { for await _ in held { break } }
                return answer
            })
            try await withScreen(model) { screen in
                #expect(ThreadChatTests.type("Early words", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Early words" }
                let photo = Self.heldPhoto(Data([7]), on: model)
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks"))
                try await Self.waitUntil { recorder.calls.count == 1 && Self.alert(screen) == nil }
                #expect(ThreadChatTests.type("Later words", in: screen.view), "the field still takes words")
                try await Self.waitUntil { model.words.contains("Later words") }
                let words = model.words
                #expect(words.contains("Later words"), "control: entered while the save runs")
                release.yield(())
                try await Self.waitUntil { screen.stage.pushed == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
                #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is closed without waiting for the photo")
                #expect(try await row(fixture, model.draftId)?.body == words, "the later words are saved")
                photo.release()
                await photo.loading?.value
                try await Self.settle()
                let later = try await row(fixture, model.draftId)
                #expect(later?.body == words && later?.attachmentsDirName == nil, "the photo stays out")
                #expect(recorder.calls.count == 2)
            }
        }
    }

    /// The closed chat's save still waits for its photo while the user goes on in the reopened draft.
    @Test("A photo landing after its chat closed never puts the old words back over a draft reopened and saved since",
          arguments: [false, true])
    func latePhotoKeepsTheNewerWords(wentToBackground: Bool) async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model, bringsBack: true) { screen in
            #expect(ThreadChatTests.type("Old words", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Old words" }
            let photo = Self.heldPhoto(Data([7]), on: model)
            if wentToBackground {
                screen.stage.phase = .background
                try await Self.waitUntil { recorder.calls.count == 1 }
                screen.stage.phase = .active
                try await Self.settle()
            }
            screen.stage.pushed = nil
            // The screen closes only once it has slid away, and the draft is reopened after that.
            try await Self.waitUntil { model.isLeft && recorder.calls.count == 1 }
            #expect(model.isLeft, "control: the chat closed")
            try await Self.settle()
            #expect(model.carryGate.outstanding == 1, "control: the photo is still loading")
            let closedRow = try await row(fixture, model.draftId)
            let closed = try #require(closedRow, "control: the close saved the words")
            #expect(closed.body == "Old words")

            let reopened = await ChatNewThreadModel.reopened(closed, account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            reopened.words = "New words"
            let outcome = await reopened.saveIfNeeded()
            #expect(outcome == .saved, "control: the reopened draft is saved")
            photo.release()
            await photo.loading?.value
            try await Self.settle()
            try await Self.settle()
            let later = try await row(fixture, model.draftId)
            #expect(later?.body == "New words", "the newer words stay")
            #expect(recorder.calls.count == 2, "the late photo queues no push: \(recorder.calls)")
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "and the older email does not come back over them")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "nor stays marked open")
        }
    }

    /// The close's save still waits for the photo when the chat is shown again and goes on.
    @Test("A photo landing after the chat was hidden, shown again and its email sent or discarded changes no draft",
          arguments: [false, true])
    func latePhotoAfterTheChatWentOnChangesNoDraft(sends: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                // Discarded: a draft saved before. Sent: nothing was saved.
                let reopening: @MainActor (Fixture) async throws -> Draft = { fixture in
                    try await self.savedDraft(fixture, body: "Lunch on Friday?")
                }
                try await withCardSend(reopening: sends ? nil : reopening) { fixture, model, screen in
                    let nothingSaved = try await row(fixture, model.draftId) == nil
                    #expect(nothingSaved == sends, "control: only the reopened draft is saved")
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    try await Self.hideAndShow(model, screen)
                    // Read here: hiding the chat saved the reopened draft with its new recipient.
                    let before = try await sends ? nil : row(fixture, model.draftId)
                    if sends {
                        _ = try await Self.sendFromTheCard("Lunch on Friday?", removingPhoto: true, screen: screen, fixture: fixture)
                    } else {
                        try await Self.discardFromTheCard(removingPhoto: true, screen: screen)
                    }
                    try await Self.waitUntil { Self.topPresented(screen) == nil && model.words.isEmpty }
                    try await Self.settle()
                    #expect(model.words.isEmpty, "control: the chat went on to the next email")
                    photo.release()
                    await photo.loading?.value
                    try await Self.settle()
                    try await Self.settle()
                    let after = try await row(fixture, model.draftId)
                    let stillNone = after == nil
                    #expect(stillNone == nothingSaved)
                    #expect(after?.body == before?.body, "the saved draft keeps its words, and a sent email leaves none")
                    #expect(after?.updatedAt == before?.updatedAt)
                    #expect(after?.attachmentsDirName == nil)
                }
            }
        }
    }

    @Test("A photo landing after \"Leave without saving\" is not saved by the close from when the chat was hidden")
    func latePhotoAfterLeavingWithoutSaving() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            // The save fails before anything is written, and would work again by the time the photo
            // lands. (After a save that was written, the hidden chat's older one is skipped anyway.)
            try await fixture.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER test_draft_save_fails BEFORE INSERT ON \(Draft.databaseTableName)
                    BEGIN SELECT RAISE(ABORT, 'test: draft save fails'); END
                    """)
            }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model) { screen in
                let photo = Self.heldPhoto(Data([7]), on: model)
                try await Self.hideAndShow(model, screen)
                #expect(ThreadChatTests.type("Lunch?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch?" }
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks"))
                try await Self.waitUntil { Self.alert(screen).map { $0.title != Self.photoLoadingTitle } ?? false }
                try Self.press("Leave without saving", on: try #require(Self.alert(screen), "the failed save is shown"))
                try await Self.waitUntil { screen.stage.pushed == nil }
                #expect(screen.stage.pushed == nil, "control: the chat closed")
                #expect(model.carryGate.outstanding == 1, "control: the photo is still loading")
                #expect(try await row(fixture, model.draftId) == nil, "control: nothing was saved")
                try await fixture.pool.write { db in try db.execute(sql: "DROP TRIGGER test_draft_save_fails") }
                photo.release()
                await photo.loading?.value
                try await Self.settle()
                try await Self.settle()
                #expect(try await row(fixture, model.draftId) == nil, "neither the words nor the photo are saved")
                #expect(recorder.calls.isEmpty)
            }
        }
    }

    /// The chat closes a moment after the choice; its last save must not take the photo along.
    @Test("A photo landing between \"Leave without it\" and the close stays out of the draft")
    func photoLandingAsTheChatClosesStaysOut() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        model.words = "Lunch?"
        let photo = Self.heldPhoto(Data([7]), on: model)
        #expect(await model.saveIfNeeded(waitsForPhotos: false) == .saved)
        model.leavesOutLoadingPhotos = true
        photo.release()
        await photo.loading?.value
        #expect(await model.saveAsClosed() == .saved)
        let saved = try await row(fixture, model.draftId)
        #expect(saved?.body == "Lunch?", "the words are saved")
        #expect(saved != nil && saved?.attachmentsDirName == nil, "without the photo")
        #expect(recorder.calls.count == 1, "nothing is left to save")
    }

    @Test("A photo picked after the chat was hidden and shown again is saved when it lands in the background")
    func photoPickedAfterTheChatIsShownAgainIsSavedInTheBackground() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            screen.stage.covered = true
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "control: the chat was hidden")
            screen.stage.covered = false
            try await Self.waitUntil { DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(ThreadChatTests.type("Lunch?", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Lunch?" }
            let photo = Self.heldPhoto(Data([7]), on: model)
            screen.stage.phase = .background
            try await Self.waitUntil { recorder.calls.count == 1 }
            #expect(try await row(fixture, model.draftId)?.body == "Lunch?", "control: the words are saved at once")
            photo.release()
            await photo.loading?.value
            try await Self.waitUntil { recorder.calls.count == 2 }
            #expect(try await row(fixture, model.draftId)?.attachmentsDirName != nil, "the photo is saved")
        }
    }

    /// Another screen is opened over the chat and closed again: the chat closes and opens, and the
    /// close's save goes on waiting for a photo still loading.
    private static func hideAndShow(_ model: ChatNewThreadModel, _ screen: Screen) async throws {
        screen.stage.covered = true
        try await waitUntil { model.isLeft }
        #expect(model.isLeft, "control: the chat was hidden")
        try await settle()
        screen.stage.covered = false
        try await waitUntil { !model.isLeft && fieldText(in: screen.view) != nil }
        #expect(!model.isLeft, "control: the chat is shown again")
        #expect(model.carryGate.outstanding == 1, "control: the photo is still loading")
        try await settle()
    }

    /// The background's save still waits for the photo when the card's Send discards the draft.
    @Test("A photo landing after the email was sent says nothing about the draft the send discarded")
    func latePhotoAfterTheSendSaysNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(reopening: { try await savedDraft($0, body: "Lunch?") }) { fixture, model, screen in
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    screen.stage.phase = .background
                    try await Self.waitUntil { try await row(fixture, model.draftId)?.toArray.isEmpty == false }
                    let savedRow = try await row(fixture, model.draftId)
                    #expect(savedRow?.toArray.isEmpty == false, "control: the background saved the draft to Maria")
                    screen.stage.phase = .active
                    _ = try await Self.sendFromTheCard("Lunch on Friday?", removingPhoto: true, screen: screen, fixture: fixture)
                    try await Self.waitUntil { try await row(fixture, model.draftId) == nil }
                    let discarded = try await row(fixture, model.draftId)
                    #expect(discarded == nil, "control: the send discarded the draft")
                    photo.release()
                    await photo.loading?.value
                    try await Self.settle()
                    try await Self.settle()
                    #expect(Self.alert(screen) == nil, "no refused save is shown: \(String(describing: Self.alert(screen)?.message))")
                    let later = try await row(fixture, model.draftId)
                    #expect(later == nil, "and no draft comes back")
                }
            }
        }
    }

    enum PhotoEnd: CaseIterable { case removed, keptWaiting, landsUnderTheQuestion, failsUnderTheQuestion, landsInTime, failsInTime }

    /// The bug (#2181): the card opened without the photo, said nothing, and its Send was ready.
    @Test("Send while a photo loads opens no card without it unless the user removes it", arguments: PhotoEnd.allCases)
    func sendWaitsForALoadingPhoto(_ end: PhotoEnd) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { _, model, screen in
                    let fails = end == .failsUnderTheQuestion || end == .failsInTime
                    let photo = Self.heldPhoto(fails ? nil : Data([7]), on: model)
                    #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == "Lunch on Friday?" }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    try await Self.waitUntil { AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey) }
                    #expect(AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey), "the email is written and its card waits")
                    #expect(Self.topPresented(screen) == nil, "nothing is asked at once")

                    switch end {
                    case .landsInTime:
                        photo.release()
                    case .failsInTime:
                        photo.release()
                        try await Self.pressOKOnTheFailedPhoto(screen)
                    case .removed:
                        try Self.press("Remove it", on: await Self.photoQuestion(screen))
                    case .keptWaiting:
                        try Self.press("Keep waiting", on: await Self.photoQuestion(screen))
                        try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds + 0.5))
                        #expect(Self.topPresented(screen) == nil, "still no card, and it is not asked twice")
                        photo.release()
                    case .landsUnderTheQuestion:
                        _ = try await Self.photoQuestion(screen)
                        photo.release()
                    case .failsUnderTheQuestion:
                        let question = try await Self.photoQuestion(screen)
                        photo.release()
                        await photo.loading?.value
                        try await Self.settle()
                        #expect(Self.alert(screen) === question, "the question stays until it is answered")
                        try Self.press("Keep waiting", on: question)
                        try await Self.pressOKOnTheFailedPhoto(screen)
                    }

                    try await Self.waitUntil { Self.card(screen) != nil }
                    let card = try #require(Self.card(screen), "the card opens")
                    let joins = end != .removed && !fails
                    @MainActor func holdsThePhoto() -> Bool { HostedAccessibility.labels(in: card.view).contains { $0.contains("photo_1") } }
                    try await Self.waitUntil { holdsThePhoto() == joins }
                    #expect(holdsThePhoto() == joins, "the card holds the photo only when it landed")
                    photo.release()
                    await photo.loading?.value
                    #expect(model.attachments.count == (joins ? 1 : 0), "a removed photo never joins the email")
                    #expect(model.words == "Lunch on Friday?", "the words stay")
                    card.presentingViewController?.dismiss(animated: false)
                    try await Self.waitUntil { Self.topPresented(screen) == nil }
                }
            }
        }
    }

    @Test("Stop while the card waits for a photo, before the question or after it, opens no card and asks nothing; the words and the photo stay",
          arguments: [false, true])
    func stopEndsTheWaitForAPhoto(afterTheQuestion: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { _, model, screen in
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == "Lunch on Friday?" }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    if afterTheQuestion {
                        try Self.press("Keep waiting", on: await Self.photoQuestion(screen))
                    } else {
                        try await Self.waitUntil { AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey) }
                        #expect(AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey), "control: the card waits")
                    }
                    try await Self.settle()
                    // An answered question leaves the screen a moment later.
                    try await Self.waitUntil { Self.topPresented(screen) == nil }
                    #expect(Self.topPresented(screen) == nil, "control: nothing is asked as Stop is tapped")
                    #expect(HostedAccessibility.activate("chatStop", in: screen.view), "Stop takes a tap")
                    try await Self.waitUntil { Self.fieldText(in: screen.view) == "Lunch on Friday?" }
                    #expect(Self.fieldText(in: screen.view) == "Lunch on Friday?", "the words are back in the field")
                    try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds + 0.5))
                    #expect(Self.topPresented(screen) == nil, "a stopped send asks nothing about its photo")
                    if afterTheQuestion {
                        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap again")
                        try Self.press("Remove it", on: await Self.photoQuestion(screen))
                        try await Self.waitUntil { Self.card(screen) != nil }
                        let card = try #require(Self.card(screen), "the next Send asks again, and its card opens")
                        card.presentingViewController?.dismiss(animated: false)
                        try await Self.waitUntil { Self.topPresented(screen) == nil }
                        photo.release()
                        await photo.loading?.value
                        return
                    }
                    photo.release()
                    await photo.loading?.value
                    try await Self.settle()
                    try await Self.settle()
                    #expect(Self.topPresented(screen) == nil, "no card and no question")
                    #expect(model.attachments.count == 1, "the photo waits above the field for the next Send")
                }
            }
        }
    }

    @Test("With one photo failed and one still loading, the failure is shown alone first; the question about the other comes after it")
    func failedPhotoIsShownBeforeTheQuestion() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { _, model, screen in
                    let bad = Self.heldPhoto(nil, on: model)
                    let slow = Self.heldPhoto(Data([7]), on: model)
                    try await Self.sendAndWaitForThePhoto(model, screen)
                    bad.release()
                    try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
                    let failure = try #require(Self.alert(screen), "the failed photo is shown")
                    try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds + 0.5))
                    #expect(Self.alert(screen) === failure && failure.title == "Couldn't add", "nothing is asked over it")
                    try Self.press("OK", on: failure)
                    try Self.press("Remove it", on: await Self.photoQuestion(screen))
                    try await Self.waitUntil { Self.card(screen) != nil }
                    let card = try #require(Self.card(screen), "then the card opens")
                    slow.release()
                    await slow.loading?.value
                    #expect(model.attachments.isEmpty)
                    card.presentingViewController?.dismiss(animated: false)
                    try await Self.waitUntil { Self.topPresented(screen) == nil }
                }
            }
        }
    }

    enum BackEnd: CaseIterable { case asksAndStays, asksAndLeaves, leavesInTime, refusedAndStays, refusedAndLeaves }

    /// The photo landing lets the card go; under Back's own alert, or as the chat closes, it must not open.
    @Test("A card waiting for a photo does not open under Back's question or a refused save, nor as the chat closes", arguments: BackEnd.allCases)
    func backComesBeforeTheWaitingCard(_ end: BackEnd) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let router = AgentToolRouter.shared
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let refuses = end == .refusedAndStays || end == .refusedAndLeaves
                try await withCardSend(refusingSaves: refuses) { _, model, screen in
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    try await Self.sendAndWaitForThePhoto(model, screen)
                    if refuses {
                        screen.stage.phase = .background
                        try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
                        screen.stage.phase = .active
                    } else {
                        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                        if end != .leavesInTime {
                            try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                        }
                    }
                    let up = Self.alert(screen)
                    #expect((up != nil) == (end != .leavesInTime), "control: Back's alert is up, or it still waits")
                    photo.release()
                    await photo.loading?.value
                    #expect(await !Self.takesACard(for: .seconds(1)), "no card is taken")
                    #expect(Self.card(screen) == nil && (end == .leavesInTime || Self.alert(screen) === up), "the alert stays alone")

                    switch end {
                    case .asksAndStays, .refusedAndStays:
                        try Self.press("Stay", on: try #require(up))
                        try await Self.waitUntil { Self.card(screen) != nil }
                        let card = try #require(Self.card(screen), "the card opens once the user stays")
                        #expect(model.attachments.count == 1, "with the photo")
                        card.presentingViewController?.dismiss(animated: false)
                        try await Self.waitUntil { Self.topPresented(screen) == nil }
                    case .asksAndLeaves, .refusedAndLeaves:
                        // The photo has landed: only the leaving itself still holds the card.
                        try Self.press(refuses ? "Leave without saving" : "Leave without it", on: try #require(up))
                        #expect(await !Self.takesACard(for: .seconds(1)), "no card opens as the chat closes")
                        fallthrough
                    case .leavesInTime:
                        try await Self.waitUntil { screen.stage.pushed == nil }
                        #expect(screen.stage.pushed == nil, "the chat leaves")
                        #expect(!router.holdsCompose(askedBy: model.sessionKey), "and its request ends with it")
                    }
                }
            }
        }
    }

    /// Back stays on screen when the chat becomes the sent email's thread, with the next email's
    /// photo still loading or failed: its answers must show there too, or Back does nothing.
    @Test("On the sent email's thread, Back still answers for the next email's photo: it asks for one that never lands, and shows one that failed, then leaves",
          arguments: [false, true])
    func backAnswersOnTheSentEmailsThread(photoFails: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    // A chat an earlier test closed can still answer; only this one changes its email.
                    let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    #expect(earlier.contains(ObjectIdentifier(model)), "control: this chat answers")
                    let sent = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    let changed = Self.newEmailModels().filter { !earlier.contains(ObjectIdentifier($0)) }
                    #expect(changed.count == 1, "control: only this chat went on: \(changed.count) of \(earlier.count)")
                    let next = try #require(changed.first, "control: the chat went on to the next email")
                    let photo = Self.heldPhoto(nil, on: next)
                    let messageId = try #require(sent.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-photo-\(photoFails)", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "control: the chat is the sent email's thread")

                    if photoFails {
                        photo.release()
                        await photo.loading?.value
                        try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
                        try Self.press("OK", on: try #require(Self.alert(screen), "the failed photo is shown"))
                        try await Self.waitUntil { Self.alert(screen) == nil }
                        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    } else {
                        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                        try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                        try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks"))
                    }
                    try await Self.waitUntil { screen.stage.pushed == nil }
                    #expect(screen.stage.pushed == nil, "and leaves")
                    photo.release()
                }
            }
        }
    }

    @Test("Leaving without a photo whose draft cannot be saved keeps the chat open and says why")
    func leavingWithoutThePhotoShowsARefusedSave() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            recorder.answer = .refused
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model) { screen in
                #expect(ThreadChatTests.type("Refused", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Refused" }
                let photo = Self.heldPhoto(Data([7]), on: model)
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                try Self.press("Leave without it", on: try #require(Self.alert(screen), "Back asks"))
                try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
                let refusal = try #require(Self.alert(screen), "the refusal is shown")
                #expect(refusal.message == ChatNewDraftSave.notQueuedMessage)
                #expect(screen.stage.pushed === model && model.words == "Refused", "the chat and its words stay")
                try Self.press("Stay", on: refusal)
                try await Self.waitUntil { Self.alert(screen) == nil }
                try await Self.settle()
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap again")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                try Self.press("Leave without it", on: try #require(Self.alert(screen), "and asks again"))
                try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
                try Self.press("Leave without saving", on: try #require(Self.alert(screen), "the refusal is shown again"))
                try await Self.waitUntil { screen.stage.pushed == nil }
                #expect(screen.stage.pushed == nil, "and leaves")
                photo.release()
            }
        }
    }

    // MARK: - A refused save as the chat closes any way but Back (#1227)

    private static let refusalTitle = "This draft couldn't be saved"

    /// Every draft written from here on fails, as on a full disk, until `letDraftsBeSaved`.
    private func refuseDrafts(_ fixture: Fixture) async throws {
        try await fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_draft_save_fails BEFORE INSERT ON \(Draft.databaseTableName)
                BEGIN SELECT RAISE(ABORT, 'test: draft save fails'); END
                """)
        }
    }

    private func letDraftsBeSaved(_ fixture: Fixture) async throws {
        try await fixture.pool.write { db in try db.execute(sql: "DROP TRIGGER test_draft_save_fails") }
    }

    /// A new email to Maria with words and a file, on a disk that takes no draft.
    private func withRefusedEmail(_ body: @MainActor (Fixture, ChatNewThreadModel, Screen) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
            try await withScreen(model, bringsBack: true) { screen in
                #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Friday?" }
                let photo = Self.heldPhoto(Data([7]), on: model)
                photo.release()
                await photo.loading?.value
                #expect(model.attachments.count == 1, "control: the email has a photo")
                try await refuseDrafts(fixture)
                try await body(fixture, model, screen)
            }
        }
    }

    /// Another email is opened in the chat's place.
    private static func openEmail(_ screen: Screen) {
        screen.stage.pushed = nil
        screen.stage.openedEmail = true
    }

    /// The cover the email came back on, with the refusal shown over it.
    private static func returned(_ screen: Screen) async throws -> (cover: UIViewController, refusal: UIAlertController) {
        try await waitUntil { alert(screen)?.title == refusalTitle }
        let refusal = try #require(alert(screen), "the refusal is shown: \(String(describing: topPresented(screen)))")
        #expect(refusal.title == refusalTitle && refusal.message?.contains("test: draft save fails") == true, "it says why")
        return (try #require(screen.controller.presentedViewController, "over a cover"), refusal)
    }

    @Test("A new email closed by opening another one, its save refused, comes back over it with everything in it; Stay keeps it, and Back saves it once the disk takes it")
    func refusedEmailComesBack() async throws {
        try await withRefusedEmail { fixture, model, screen in
            Self.openEmail(screen)
            let (cover, refusal) = try await Self.returned(screen)
            #expect(!(refusal === cover))
            #expect(DraftSessionRegistry.shared.isActive(model.draftId), "the draft is still marked open")
            try Self.press("Stay", on: refusal)
            try await Self.waitUntil { Self.alert(screen) == nil }
            #expect(Self.fieldText(in: cover.view) == "Lunch on Friday?", "the words are in the field")
            #expect(Self.names(in: cover.view) != nil && model.people.map(\.address) == ["maria@example.com"], "to the same person")
            #expect(model.attachments.map(\.data) == [Data([7])], "with its photo")
            #expect(ThreadChatTests.type("Lunch on Monday?", in: cover.view), "the field takes words")
            try await Self.waitUntil { model.words == "Lunch on Monday?" }
            try await letDraftsBeSaved(fixture)
            try await Self.settle()
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: cover.view), "Back takes a tap")
            try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(Self.topPresented(screen) == nil, "Back closes it")
            let saved = try #require(try await row(fixture, model.draftId), "the draft is saved")
            #expect(saved.body == "Lunch on Monday?" && saved.attachmentsDirName != nil)
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "and no longer marked open")
        }
    }

    @Test("\"Leave without saving\" on the email that came back closes it for good, over the email the user opened")
    func refusedEmailLeftWithoutSaving() async throws {
        try await withRefusedEmail { fixture, model, screen in
            Self.openEmail(screen)
            try Self.press("Leave without saving", on: try await Self.returned(screen).refusal)
            try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "it does not come back again")
            #expect(screen.stage.openedEmail && HostedAccessibility.labels(in: screen.view).contains(Self.openedEmail),
                    "the opened email is there: \(HostedAccessibility.labels(in: screen.view).prefix(8))")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is no longer marked open")
            #expect(try await row(fixture, model.draftId) == nil, "nothing is saved")
        }
    }

    /// The words are saved as the chat closes and the photo later: `change` is what happens in between.
    private func withLatePhoto(
        _ change: @MainActor (Fixture, ChatNewThreadModel) async throws -> Void,
        _ body: @MainActor (Fixture, ChatNewThreadModel, Screen) async throws -> Void
    ) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model, bringsBack: true) { screen in
                #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Friday?" }
                let photo = Self.heldPhoto(Data([7]), on: model)
                Self.openEmail(screen)
                try await Self.waitUntil { model.isLeft && recorder.calls.count == 1 }
                #expect(try await row(fixture, model.draftId)?.body == "Lunch on Friday?", "control: the close saved the words")
                try await change(fixture, model)
                photo.release()
                await photo.loading?.value
                try await body(fixture, model, screen)
            }
        }
    }

    @Test("A photo that lands after the closed email's draft was sent or discarded does not bring the email back")
    func latePhotoOfADraftThatIsGoneBringsNothingBack() async throws {
        try await withLatePhoto({ fixture, model in
            let id = model.draftId
            _ = try await fixture.pool.write { db in try Draft.deleteOne(db, key: id) }
        }, { fixture, model, screen in
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil)
            #expect(try await row(fixture, model.draftId) == nil, "nor its draft")
        })
    }

    @Test("A late photo the disk refuses brings the email back with the photo")
    func latePhotoRefusedComesBack() async throws {
        try await withLatePhoto({ fixture, _ in
            try await fixture.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER test_draft_save_fails BEFORE UPDATE ON \(Draft.databaseTableName)
                    BEGIN SELECT RAISE(ABORT, 'test: draft save fails'); END
                    """)
            }
        }, { fixture, model, screen in
            let refusal = try await Self.returned(screen).refusal
            #expect(model.attachments.map(\.data) == [Data([7])], "with the photo")
            try Self.press("Leave without saving", on: refusal)
            try await Self.waitUntil { Self.topPresented(screen) == nil }
            #expect(try await row(fixture, model.draftId)?.body == "Lunch on Friday?", "the saved words stay")
        })
    }

    @Test("A chat only covered by what the user opened closes itself once its email came back: the email is never open twice",
          arguments: [true, false])
    func coveredChatClosesAfterItsEmailCameBack(saves: Bool) async throws {
        try await withRefusedEmail { fixture, model, screen in
            screen.stage.covered = true
            let (cover, refusal) = try await Self.returned(screen)
            if saves {
                try Self.press("Stay", on: refusal)
                try await Self.waitUntil { Self.alert(screen) == nil }
                #expect(ThreadChatTests.type("Lunch on Monday?", in: cover.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Monday?" }
                try await letDraftsBeSaved(fixture)
                try await Self.settle()
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: cover.view), "control: Back takes a tap")
            } else {
                try Self.press("Leave without saving", on: refusal)
            }
            try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(Self.topPresented(screen) == nil && screen.stage.pushed === model, "control: the first chat is still under what the user opened")
            try await Self.settle()
            if !saves {
                try await letDraftsBeSaved(fixture)
                screen.stage.phase = .background
                try await Self.waitPastTheReturn()
                screen.stage.phase = .active
                #expect(try await row(fixture, model.draftId) == nil, "covered, the first chat does not save it in the background")
                #expect(model.savesBeforeLeaving, "control: it holds words nobody saved")
            }
            screen.stage.covered = false
            try await Self.waitUntil { screen.stage.pushed == nil }
            #expect(screen.stage.pushed == nil, "going back, it closes")
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId), "and brings nothing back")
            #expect(try await row(fixture, model.draftId)?.body == (saves ? "Lunch on Monday?" : nil), "the draft is as the user left it")
        }
    }

    @Test("Shown again and closed with a good save while it waited, the email does not come back")
    func refusedEmailSavedMeanwhileDoesNotComeBack() async throws {
        try await withRefusedEmail { fixture, model, screen in
            screen.stage.sheet = true
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            screen.stage.covered = true
            try await Self.waitUntil { model.isLeft }
            try await Self.waitPastTheReturn()
            screen.stage.covered = false
            try await Self.waitUntil { !model.isLeft }
            try await letDraftsBeSaved(fixture)
            screen.stage.covered = true
            try await Self.waitUntil { try await row(fixture, model.draftId) != nil }
            #expect(try await row(fixture, model.draftId) != nil && model.isLeft, "control: saved as it closed again")
            screen.stage.sheet = false
            try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "nothing comes back")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is no longer marked open")
        }
    }

    @Test("The mail root brings the emails back")
    func mailRootBringsBack() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TabMail/Views/MailNavigationView.swift"), encoding: .utf8)
        #expect(source.components(separatedBy: "\n        .modifier(ChatNewEmailReturnHost())\n    }\n").count == 2)
    }

    /// Longer than an email waiting to come back takes to look again.
    private static func waitPastTheReturn() async throws {
        try await Task.sleep(for: .milliseconds(3 * ChatViewConfig.refusedEmailReturnCheckMilliseconds))
    }

    @Test("Under a sheet the email waits for the sheet to close, and closed twice meanwhile it comes back once")
    func refusedEmailWaitsForASheet() async throws {
        try await withRefusedEmail { _, model, screen in
            screen.stage.sheet = true
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            for _ in 1...2 {
                screen.stage.covered = true
                try await Self.waitUntil { model.isLeft }
                #expect(model.isLeft, "control: the chat closed")
                try await Self.waitPastTheReturn()
                #expect(Self.alert(screen) == nil && screen.stage.sheet, "the sheet stays as it is")
                screen.stage.covered = false
                try await Self.waitUntil { !model.isLeft }
            }
            Self.openEmail(screen)
            try await Self.waitUntil { model.isLeft }
            try await Self.waitPastTheReturn()
            #expect(Self.alert(screen) == nil && screen.stage.sheet, "the sheet stays as it is")
            screen.stage.sheet = false
            try Self.press("Leave without saving", on: try await Self.returned(screen).refusal)
            try await Self.waitUntil { Self.topPresented(screen) == nil }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "one cover, not two")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is no longer marked open")
        }
    }

    @Test("A refusal already shown goes with the chat another email covers: the email comes back once, and left there it stays away")
    func refusalUpAsTheChatIsCovered() async throws {
        try await withRefusedEmail { _, model, screen in
            screen.stage.phase = .background
            try await Self.waitUntil { Self.alert(screen)?.title == Self.refusalTitle }
            screen.stage.phase = .active
            let first = try #require(Self.alert(screen), "control: the refusal is shown on the chat")
            screen.stage.covered = true
            try await Self.waitUntil { Self.alert(screen).map { $0 !== first } ?? false }
            let refusal = try await Self.returned(screen).refusal
            #expect(refusal !== first && first.presentingViewController == nil, "the first one is gone")
            try Self.press("Leave without saving", on: refusal)
            try await Self.waitUntil { Self.topPresented(screen) == nil }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "nothing comes back")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is no longer marked open")
        }
    }

    @Test("Two different emails refused under a sheet come back one after the other, neither in the other's place")
    func twoRefusedEmailsComeBackInTurn() async throws {
        try await withRefusedEmail { fixture, first, screen in
            screen.stage.sheet = true
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            Self.openEmail(screen)
            try await Self.waitUntil { first.isLeft }
            let second = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
            screen.stage.openedEmail = false
            screen.stage.pushed = second
            try await Self.waitUntil { DraftSessionRegistry.shared.isActive(second.draftId) && Self.fieldText(in: screen.view) == "" }
            #expect(ThreadChatTests.type("Dinner on Monday?", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { second.words == "Dinner on Monday?" }
            Self.openEmail(screen)
            try await Self.waitUntil { second.isLeft }
            try await Self.waitPastTheReturn()
            #expect(first.isLeft && second.isLeft && Self.alert(screen) == nil, "control: both closed, under the sheet")
            screen.stage.sheet = false
            for (model, words) in [(first, "Lunch on Friday?"), (second, "Dinner on Monday?")] {
                let (cover, refusal) = try await Self.returned(screen)
                try await Self.waitPastTheReturn()
                #expect(Self.alert(screen) === refusal && Self.fieldText(in: cover.view) == words, "it stays until the user decided")
                #expect(DraftSessionRegistry.shared.isActive(second.draftId), "the second one is not lost meanwhile")
                try Self.press("Leave without saving", on: refusal)
                try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) && Self.alert(screen) !== refusal }
                #expect(!DraftSessionRegistry.shared.isActive(model.draftId))
            }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil, "then nothing is left")
        }
    }

    @Test("Shown again where it was before the sheet closed, the email does not come back as a cover")
    func refusedEmailShownAgainStaysWhereItIs() async throws {
        try await withRefusedEmail { fixture, model, screen in
            screen.stage.sheet = true
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            screen.stage.covered = true
            try await Self.waitUntil { model.isLeft }
            try await Self.waitPastTheReturn()
            screen.stage.covered = false
            try await Self.waitUntil { !model.isLeft }
            screen.stage.sheet = false
            try await Self.waitUntil { Self.topPresented(screen) == nil }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil && screen.stage.pushed === model, "the chat is where it was, nothing over it")
            #expect(Self.fieldText(in: screen.view) == "Lunch on Friday?", "with its words")
            #expect(DraftSessionRegistry.shared.isActive(model.draftId))
            try await letDraftsBeSaved(fixture)
            Self.openEmail(screen)
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "closed and saved, its draft is no longer marked open")
        }
    }

    @Test("A new email whose closing save works does not come back")
    func savedEmailDoesNotComeBack() async throws {
        try await withRefusedEmail { fixture, model, screen in
            try await letDraftsBeSaved(fixture)
            Self.openEmail(screen)
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
            try await Self.waitPastTheReturn()
            #expect(Self.topPresented(screen) == nil)
            #expect(try await row(fixture, model.draftId)?.body == "Lunch on Friday?", "control: it was saved")
        }
    }

    // MARK: - Another draft opened in the new email's place (#2414)

    /// The mail root opens a saved draft, which takes the new email's cover away, and the user closes it.
    private static func openAndCloseADraft(_ screen: Screen) async throws {
        #expect(screen.controller.presentedViewController != nil, "control: the new email is up")
        screen.stage.draft = true
        try await waitUntil { topPresented(screen).map { reads(openedDraft, in: $0.view) && fieldText(in: $0.view) == nil } == true }
        let draft = try #require(topPresented(screen), "control: the draft is up")
        #expect(reads(openedDraft, in: draft.view) && fieldText(in: draft.view) == nil, "control: the draft took the new email's place")
        screen.stage.draft = false
        try await waitUntil { !(topPresented(screen).map { reads(openedDraft, in: $0.view) } ?? false) }
        try await settle()
    }

    /// The new email is up again with its field.
    private static func isBack(_ screen: Screen) async throws {
        try await waitUntil { screen.stage.inCover && screen.controller.presentedViewController != nil && fieldText(in: screen.view) != nil }
        try await settle()
        #expect(screen.controller.presentedViewController != nil && fieldText(in: screen.view) != nil, "control: the new email is back")
    }

    @Test("A new email another draft took the place of comes back with the words typed in it: typed on and left with Back, or left for the Home Screen as it is, its one draft holds them all",
          arguments: [true, false])
    func wordsComeBackAfterAnotherDraft(typesOn: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
            try await withScreen(model, inCover: true) { screen in
                #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Friday?" }
                try await Self.openAndCloseADraft(screen)
                try await Self.isBack(screen)
                #expect(Self.fieldText(in: screen.view) == "Lunch on Friday?", "the words are in the field")
                #expect(model.words == "Lunch on Friday?")
                #expect(try await row(fixture, model.draftId)?.body == "Lunch on Friday?", "control: they were saved")
                if typesOn {
                    let typed = (Self.fieldText(in: screen.view) ?? "") + " At noon."
                    #expect(ThreadChatTests.type(typed, in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == typed }
                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
                    #expect(Self.topPresented(screen) == nil, "Back closes it")
                } else {
                    screen.stage.phase = .background
                    try await Self.settle()
                }
                #expect(try await row(fixture, model.draftId)?.body == (typesOn ? "Lunch on Friday? At noon." : "Lunch on Friday?"))
                #expect(try await rowCount(fixture) == 1, "one draft")
            }
        }
    }

    @Test("What was changed since the last save comes back, not what was saved: the words, a person added and a file, in the same one draft")
    func newestStateComesBackAfterAnotherDraft() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let maria = ChatThread.Person(address: "maria@example.com", name: "Maria")
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            model.setPeople([maria])
            try await withScreen(model, inCover: true) { screen in
                #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Friday?" }
                #expect(await model.saveIfNeeded() == .saved)
                #expect(try await row(fixture, model.draftId)?.body == "Lunch on Friday?", "control: saved once")

                #expect(ThreadChatTests.type("Lunch on Monday?", in: screen.view), "control: the field takes words")
                model.setPeople([maria, ChatThread.Person(address: "sam@example.com", name: "Sam")])
                let photo = Self.heldPhoto(Data([7]), on: model)
                photo.release()
                await photo.loading?.value
                try await Self.openAndCloseADraft(screen)
                try await Self.isBack(screen)
                #expect(Self.fieldText(in: screen.view) == "Lunch on Monday?", "the newest words")
                #expect(model.people.map(\.address) == ["maria@example.com", "sam@example.com"])
                #expect(model.attachments.map(\.data) == [Data([7])])
                let saved = try #require(try await row(fixture, model.draftId))
                #expect(saved.body == "Lunch on Monday?" && saved.toArray.count == 2 && saved.attachmentsDirName != nil)
                #expect(try await rowCount(fixture) == 1, "one draft")
            }
        }
    }

    @Test("The same draft opened from Drafts and saved meanwhile: closed as it came back, the new email leaves the newer words; typed in again, its words are the newest and are saved",
          arguments: [true, false])
    func newerSavedWordsStay(typesOn: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model, inCover: true) { screen in
                #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Lunch on Friday?" }
                screen.stage.draft = true
                try await Self.waitUntil { try await row(fixture, model.draftId) != nil }
                let first = try #require(try await row(fixture, model.draftId), "control: the closing email was saved")
                let other = await ChatNewThreadModel.reopened(first, account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
                other.words = "Dinner on Saturday?"
                #expect(await other.saveIfNeeded() == .saved, "control: saved from Drafts")
                screen.stage.draft = false
                try await Self.isBack(screen)
                if typesOn {
                    #expect(ThreadChatTests.type("Lunch on Monday?", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == "Lunch on Monday?" }
                }
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
                #expect(Self.topPresented(screen) == nil, "Back closes it")
                #expect(try await row(fixture, model.draftId)?.body == (typesOn ? "Lunch on Monday?" : "Dinner on Saturday?"))
                #expect(try await rowCount(fixture) == 1, "one draft")
            }
        }
    }

    enum Finished: CaseIterable { case sent, discarded }

    /// The email came from a link that brought text, so it had words of its own to start with.
    @Test("An email sent or discarded never comes back after another draft was opened over the chat: the next email it had gone on to does, to the same people, with the words typed for it",
          arguments: Finished.allCases, [true, false])
    func finishedEmailDoesNotComeBack(_ end: Finished, typesNext: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let link = MailtoRequest(to: ["maria@example.com"], subject: "Lunch", body: "Lunch on Friday?")
                try await withCardSend(inCover: true, asking: link) { fixture, model, screen in
                    let chat = try #require(screen.controller.presentedViewController, "control: the new email is up")
                    try await Self.waitUntil { Self.fieldText(in: screen.view) == "Lunch on Friday?" }
                    try await Self.settle()
                    let hint = Self.labels(of: ChatNewThreadView.hintId, in: screen.view)
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    switch end {
                    case .sent: _ = try await Self.sendTheCard(screen: screen, over: chat, fixture: fixture)
                    case .discarded: try await Self.closeTheCard(answering: "Discard", screen: screen, over: chat)
                    }
                    try await Self.waitUntil { Self.topPresented(screen) === chat && !DraftSessionRegistry.shared.isActive(model.draftId) }
                    try await Self.settle()
                    #expect(model.isDone && Self.topPresented(screen) === chat, "control: the chat went on to the next email")
                    let next = typesNext ? "Dinner on Saturday?" : ""
                    if typesNext {
                        #expect(ThreadChatTests.type(next, in: screen.view), "control: the field takes words")
                        try await Self.waitUntil { model.shown.words == next }
                    }
                    try await Self.openAndCloseADraft(screen)
                    try await Self.isBack(screen)
                    #expect(Self.fieldText(in: screen.view) == next, "the next email's words, never the finished one's")
                    #expect(Self.labels(of: ChatNewThreadView.hintId, in: screen.view) == hint, "to the same people")
                    #expect(DraftSessionRegistry.shared.isActive(model.shown.draftId) && !DraftSessionRegistry.shared.isActive(model.draftId),
                            "the next email is the one open")

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { Self.topPresented(screen) == nil && !DraftSessionRegistry.shared.isActive(model.shown.draftId) }
                    #expect(Self.topPresented(screen) == nil, "Back closes it")
                    #expect(try await fixture.pool.read { try OutboxMessage.fetchCount($0) } == (end == .sent ? 1 : 0), "one email is sent, or none")
                    #expect(try await row(fixture, model.draftId) == nil, "the finished email is no draft again")
                    #expect(try await row(fixture, model.shown.draftId)?.body == (typesNext ? next : nil), "the next email is saved when it has words")
                }
            }
        }
    }

    @Test("A new email sent and then closed under another draft can still be undone: its compose reopens over the next email that came back")
    func undoAfterAnotherDraft() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(inCover: true) { fixture, model, screen in
                    let service = PendingSendService.shared
                    let chat = try #require(screen.controller.presentedViewController, "control: the new email is up")
                    #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == "Lunch on Friday?" }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    let sent = try await Self.sendTheCard(screen: screen, over: chat, fixture: fixture)
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    try await Self.openAndCloseADraft(screen)
                    try await Self.isBack(screen)

                    #expect(service.undoOwner(for: sent.id) == .bubble, "its Undo stays on the email's bubble, as after any chat that closed")
                    // As the bubble's Undo asks (`ChatUnsentReply.undo`): the test holds the row, its notice may have ended.
                    let draftId = try #require(sent.draftId), epoch = try #require(sent.instanceEpoch)
                    service.undoAndReopen(PendingSendService.Pending(
                        id: sent.id, draftId: draftId, instanceEpoch: epoch, toSummary: "",
                        presentedAt: Date(), holdUntil: Date().addingTimeInterval(3600)))
                    try await Self.waitUntil { Self.topPresented(screen) !== screen.controller.presentedViewController }
                    let reopened = try #require(Self.topPresented(screen), "the compose reopens")
                    #expect(HostedAccessibility.identifiers(in: reopened.view).contains(ComposeView.sendButtonId), "a compose")
                    #expect(try await fixture.pool.read { try OutboxMessage.fetchCount($0) } == 0, "the send is cancelled")
                }
            }
        }
    }

    /// The email is in the outbox but its card has not gone yet: the chat still holds the sent words.
    @Test("An email its card is sending does not come back when the chat closes under the card")
    func sentEmailDoesNotComeBack() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(refusingSaves: true, bringsBack: true) { fixture, model, screen in
                    #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { model.words == "Lunch on Friday?" }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    try await Self.waitUntil { Self.card(screen) != nil }
                    let card = try #require(Self.card(screen), "the card opens over the chat")
                    for poll in 0..<1000 where !model.isDone {
                        if poll.isMultiple(of: 200) { _ = HostedAccessibility.activate(ComposeView.sendButtonId, in: card.view) }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(model.isDone && !model.isLeft, "control: sent, and the chat has not gone on to the next email")
                    Self.openEmail(screen)
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    try await Self.waitPastTheReturn()
                    #expect(Self.topPresented(screen) == nil, "nothing comes back: \(Self.presentedLabels(screen))")
                    #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the draft is no longer marked open")
                    #expect(try await fixture.pool.read { try OutboxMessage.fetchCount($0) } == 1, "control: the email is in the outbox")
                }
            }
        }
    }

    /// Only one alert can be up: each thing Back or a pick has to say is shown in its turn, so Back
    /// never waits on an alert that is not there.
    @Test("A photo that fails while Back waits for another, and one that fails under Back's question, are each shown, and Back then leaves")
    func eachPhotoAlertIsShownInItsTurn() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model) { screen in
                #expect(ThreadChatTests.type("Two photos", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Two photos" }
                let first = Self.heldPhoto(nil, on: model)
                let second = Self.heldPhoto(nil, on: model)
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                first.release()
                await first.loading?.value
                try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
                // Past Back's wait for the other photo.
                try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds + 0.5))
                try Self.press("OK", on: try #require(Self.alert(screen), "the failure stays until it is read"))
                try await Self.settle()
                try await Self.settle()
                #expect(Self.alert(screen) == nil && screen.stage.pushed === model, "the chat is as it was")

                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap again")
                try await Self.waitUntil { Self.alert(screen)?.title == Self.photoLoadingTitle }
                let question = try #require(Self.alert(screen), "and asks about the other photo")
                second.release()
                await second.loading?.value
                try await Self.settle()
                try Self.press("Stay", on: question)
                try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
                try Self.press("OK", on: try #require(Self.alert(screen), "the second failure is shown after the question"))
                try await Self.waitUntil { Self.alert(screen) == nil }
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a last tap")
                try await Self.waitUntil { screen.stage.pushed == nil }
                #expect(screen.stage.pushed == nil, "and leaves")
            }
        }
    }

    @Test("A refused save under a failed photo is shown by the next Back")
    func aRefusedSaveWaitsForTheFailedPhoto() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let fixture = try fixture()
            defer { finish(fixture) }
            let recorder = QueueRecorder()
            recorder.answer = .refused
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
            try await withScreen(model) { screen in
                #expect(ThreadChatTests.type("Both", in: screen.view), "control: the field takes words")
                try await Self.waitUntil { model.words == "Both" }
                let photo = Self.heldPhoto(nil, on: model)
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                photo.release()
                await photo.loading?.value
                try await Self.waitUntil { recorder.calls.count == 1 && Self.alert(screen) != nil }
                try await Self.settle()
                let failure = try #require(Self.alert(screen), "the failed photo is shown")
                #expect(failure.title == "Couldn't add")
                try Self.press("OK", on: failure)
                try await Self.settle()
                try await Self.settle()
                #expect(Self.alert(screen) == nil && screen.stage.pushed === model, "nothing else is up, and the chat stays")
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap again")
                try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
                #expect(Self.alert(screen)?.title == "This draft couldn't be saved", "the next Back says why it stays")
                #expect(screen.stage.pushed === model, "the chat stays")
            }
        }
    }

    @Test("A link's chat going to the background saves nothing while it holds just what the link brought; once its words change, the background saves them with the link's To, Cc, Bcc and subject")
    func linkBackgroundSaves() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await linkBackgroundSavesBody() }
    }

    private func linkBackgroundSavesBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let link = MailtoRequest(
            to: ["Maria Lee <maria@example.com>"], cc: ["Sam Park <sam@example.com>"], bcc: ["alex@example.com"],
            subject: "Lunch on Friday", body: "Are you free at noon?\nOr later this week?")
        let model = ChatNewThreadModel(account: fixture.account, request: link, queueDraftSave: { recorder.queue($0, $1) })
        let draftId = model.draftId
        try await withScreen(model) { screen in
            #expect(Self.fieldText(in: screen.view) == "Are you free at noon?\nOr later this week?", "the field starts with the link's whole body")
            screen.stage.phase = .background
            try await Self.settle()
            let untouched = try await rowCount(fixture)
            #expect(untouched == 0, "unchanged since the link, the background saves nothing")
            #expect(recorder.calls.isEmpty, "and queues nothing")
            screen.stage.phase = .active
            #expect(ThreadChatTests.type("Are you free at one?\nOr later this week?", in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == "Are you free at one?\nOr later this week?" }
            screen.stage.phase = .background
            try await Self.waitUntil { recorder.calls.count == 1 }
            let savedRow = try await row(fixture, draftId)
            let saved = try #require(savedRow, "the background saved the change")
            #expect(saved.body == "Are you free at one?\nOr later this week?", "the whole body")
            #expect(saved.toArray.count == 1 && saved.toArray.first?.contains("maria@example.com") == true, "To is the link's person: \(saved.toArray)")
            #expect(saved.ccArray == [RecipientEntry.text(name: "Sam Park", address: "sam@example.com")])
            #expect(saved.bccArray == ["alex@example.com"], "Bcc stays Bcc")
            #expect(saved.subject == "Lunch on Friday")
            #expect(recorder.calls == ["\(draftId)|\(Self.accountId)"])
        }
    }

    @Test("The app going to the background with the save refused says why; the chat and its words stay, and Stay keeps them")
    func backgroundRefusalShown() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backgroundRefusalShownBody() }
    }

    private func backgroundRefusalShownBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        recorder.answer = .refused
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("Kept on screen", in: screen.view))
            try await Self.waitUntil { model.words == "Kept on screen" }
            screen.stage.phase = .background
            try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
            let refusal = try #require(Self.alert(screen), "the refusal is shown: \(String(describing: Self.topPresented(screen)))")
            #expect(refusal.message == ChatNewDraftSave.notQueuedMessage)
            #expect(recorder.calls.count == 1, "control: the background tried once")
            #expect(screen.stage.pushed === model, "the chat stays open")
            #expect(Self.fieldText(in: screen.view) == "Kept on screen", "the words stay in the field")
            try Self.press("Stay", on: refusal)
            try await Self.waitUntil { Self.alert(screen) == nil }
            #expect(Self.alert(screen) == nil, "Stay closes the alert")
            #expect(screen.stage.pushed === model, "and keeps the chat")
            #expect(model.words == "Kept on screen")
        }
    }

    @Test("An empty new email's field takes focus and has its mic and the paperclip, with no line under it")
    func emptyFieldReady() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await emptyFieldReadyBody() }
    }

    private func emptyFieldReadyBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        try await withScreen(model) { screen in
            try await Self.waitUntil { Self.editableField(in: screen.view)?.isFirstResponder == true }
            let focused = Self.editableField(in: screen.view)?.isFirstResponder == true
            #expect(focused, "the field takes focus as the chat opens")
            // A new email has no AI Suggestion, so nothing offers an alternative under the field.
            let lines = Self.labels(of: ChatAlternativeLink.linkId, in: screen.view)
            #expect(lines.isEmpty, "no line offering another reply: \(lines)")
            let labels = HostedAccessibility.labels(in: screen.view)
            let hasMic = labels.contains("Dictate") || labels.contains("Stop dictation")
            #expect(hasMic, "the field has its mic: \(labels.prefix(24))")
            let ids = HostedAccessibility.identifiers(in: screen.view)
            #expect(ids.contains(ChatPaperclipButton.id), "and the paperclip: \(ids.prefix(24))")
            // The row keeps its places: the mic at its start, then the words, the paperclip at
            // their end, and Send at the row's end; the mic and Send keep their widths.
            let rowFrame = Self.elements(ChatNewThreadView.fieldId, in: screen.view).first?.accessibilityFrame
            let micFrame = HostedAccessibility.elements(under: screen.view)
                .first { $0.accessibilityLabel == "Dictate" }?.accessibilityFrame
            let clipFrame = Self.elements(ChatPaperclipButton.id, in: screen.view).first?.accessibilityFrame
            let sendFrame = Self.elements("chatSend", in: screen.view).first?.accessibilityFrame
            let textFrame = Self.editableField(in: screen.view).map { UIAccessibility.convertToScreenCoordinates($0.bounds, in: $0) }
            let row = try #require(rowFrame, "the field's row is on screen")
            let mic = try #require(micFrame, "the mic is on screen")
            let clip = try #require(clipFrame, "the paperclip is on screen")
            let send = try #require(sendFrame, "Send is on screen")
            let text = try #require(textFrame, "the words are on screen")
            let inOrder = mic.midX < text.minX && text.maxX < clip.midX && clip.midX < send.midX
            #expect(inOrder, "mic, words, paperclip, Send, in that order: \(mic) \(text) \(clip) \(send)")
            let sendAtEnd = row.maxX - ChatViewLayout.fieldSendInset - ChatViewLayout.fieldSendSize / 2
            let micAtStart = row.minX + ChatViewLayout.fieldMicInset + ChatViewLayout.fieldMicSize / 2
            #expect(abs(send.midX - sendAtEnd) < 1, "Send keeps its place at the row's end: \(send), row \(row)")
            #expect(abs(mic.midX - micAtStart) < 1, "the mic keeps its place at the row's start: \(mic), row \(row)")
            #expect(abs(send.width - ChatViewLayout.fieldTapSize) < 1, "Send keeps its width: \(send.width)")
            #expect(abs(mic.width - ChatViewLayout.fieldTapSize) < 1, "the mic keeps its width: \(mic.width)")
            // The paperclip stays on Send's line, level with Send and the mic.
            #expect(abs(clip.midY - send.midY) < 1, "the paperclip is level with Send: \(clip) \(send)")
            #expect(abs(clip.midY - mic.midY) < 1, "and with the mic: \(clip) \(mic)")
        }
    }

    @Test("A reopened draft's chat hidden by another screen and shown again keeps the words typed since it opened, and Back saves them")
    func hiddenAndShownKeepsTyping() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hiddenAndShownKeepsTypingBody() }
    }

    /// A screen pushed over the chat hides it and shows it again (the simulator has no camera, and
    /// a full-screen cover over this test's navigation does not make the chat go away): the field
    /// puts the draft's saved words in once, as the chat first opens, never again as it shows.
    private func hiddenAndShownKeepsTypingBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let draft = try await savedDraft(fixture, body: "Lunch on Friday?")
        let model = await ChatNewThreadModel.reopened(draft, account: fixture.account, queueDraftSave: { _, _ in .queued })
        let typed = "Lunch on Friday? Bring the menu"
        try await withScreen(model) { screen in
            try await Self.waitUntil { Self.fieldText(in: screen.view) == "Lunch on Friday?" }
            #expect(Self.fieldText(in: screen.view) == "Lunch on Friday?", "control: the reopened words are in the field")
            #expect(ThreadChatTests.type(typed, in: screen.view))
            try await Self.waitUntil { model.words == typed }
            screen.stage.covered = true
            try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
            let hidden = !DraftSessionRegistry.shared.isActive(model.draftId)
            #expect(hidden, "control: the screen pushed over it hid the chat (it went away and gave its draft back)")
            screen.stage.covered = false
            try await Self.waitUntil { DraftSessionRegistry.shared.isActive(model.draftId) && Self.fieldText(in: screen.view) != nil }
            let shown = DraftSessionRegistry.shared.isActive(model.draftId)
            #expect(shown, "control: the chat is shown again")
            try await Self.settle()
            #expect(Self.fieldText(in: screen.view) == typed, "the field keeps what was typed")
            #expect(model.words == typed, "and so do the draft's words")
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
            try await Self.waitUntil { screen.stage.pushed == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            let savedRow = try await row(fixture, model.draftId)
            let saved = try #require(savedRow, "the draft is saved")
            #expect(saved.body == typed, "Back saved the words typed")
        }
    }

    @Test("A reopened draft's photo and file wait above the field, a thumbnail and a chip; one x takes only its own away, and the other stays through Send's ask and its Cancel")
    func trayOnScreen() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await trayOnScreenBody() }
    }

    private func trayOnScreenBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let photo = try Self.photo()
        let draft = try await savedDraft(fixture, body: "Pictures from Friday", attachments: [photo, Self.menu])
        let recorder = QueueRecorder()
        let model = await ChatNewThreadModel.reopened(draft, account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        #expect(model.attachments.map(\.filename) == [photo.filename, Self.menu.filename], "control: both reopened, in order")
        let photoLabel = AttachmentFilename.displayLabel(photo.filename)
        let menuLabel = AttachmentFilename.displayLabel(Self.menu.filename)
        try await withScreen(model) { screen in
            try await Self.waitUntil { Self.removeLabels(in: screen.view).count == 2 }
            let both = Self.removeLabels(in: screen.view)
            #expect(both == ["Remove \(photoLabel)", "Remove \(menuLabel)"], "an x on each, in order")
            let tray = try #require(Self.elements(ChatAttachmentTray.id, in: screen.view).first, "the tray is on screen")
            let field = try #require(Self.elements(ChatNewThreadView.fieldId, in: screen.view).first, "the field is on screen")
            let trayBottom = tray.accessibilityFrame.maxY
            let fieldTop = field.accessibilityFrame.minY
            #expect(trayBottom <= fieldTop + 1, "the tray waits above the field: \(trayBottom) vs \(fieldTop)")
            let texts = Self.textLabels(in: screen.view)
            #expect(texts.contains(menuLabel), "the file is a chip with its name: \(texts.prefix(20))")
            #expect(!texts.contains(photoLabel), "the photo is a thumbnail, not a chip")
            let removePhoto = try #require(Self.elements(ChatAttachmentTray.removeId, in: screen.view).first)
            #expect(removePhoto.accessibilityActivate(), "the photo's x takes a tap")
            try await Self.waitUntil { model.attachments.count == 1 }
            #expect(model.attachments.map(\.filename) == [Self.menu.filename], "only the photo went")
            try await Self.waitUntil { Self.removeLabels(in: screen.view) == ["Remove \(menuLabel)"] }
            let left = Self.removeLabels(in: screen.view)
            #expect(left == ["Remove \(menuLabel)"], "the file stays on screen")
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "Send takes a tap")
            try await Self.waitUntil { Self.alert(screen)?.title == ChatNewThreadView.askTitle }
            let ask = try #require(Self.alert(screen), "Send asks who it is to")
            try Self.press("Cancel", on: ask)
            try await Self.waitUntil { Self.alert(screen) == nil }
            try await Self.settle()
            #expect(Self.topPresented(screen) == nil, "Cancel closes the ask and opens nothing")
            #expect(screen.stage.pushed === model, "the chat stays")
            #expect(model.words == "Pictures from Friday", "the words stay")
            #expect(model.attachments.map(\.data) == [Self.menu.data], "the file stays, with its bytes")
            let stillWaiting = Self.removeLabels(in: screen.view)
            #expect(stillWaiting == ["Remove \(menuLabel)"], "still waiting above the field")
            #expect(recorder.calls.isEmpty, "Send's ask saves nothing")
        }
    }

    @Test("With someone picked, Send asks nothing and saves nothing; the words are the request of the email's compose edit to the picked people, never a turn for the agent, and the card opens over the chat with the email written; closed unsent, the words are still in the field")
    func sendWithPeoplePicked() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await sendWithPeoplePickedBody() }
        }
    }

    private func sendWithPeoplePickedBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        // A fake backend that writes the email the words ask for (the compose edit), on no real network.
        let backend = ChatComposeRoutingTests.Backend(composedSubject: "Lunch")
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        let words = "Lunch on Friday?"
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type(words, in: screen.view))
            try await Self.waitUntil { model.words == words }
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "Send takes a tap")
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            let card = try #require(Self.topPresented(screen), "the card opens over the chat")
            #expect(HostedAccessibility.identifiers(in: card.view).contains(ComposeView.sendButtonId),
                    "a compose: \(HostedAccessibility.identifiers(in: card.view).prefix(12))")
            #expect(backend.chatTurns.isEmpty, "the agent is asked nothing: \(backend.chatTurns.map { $0.suffix(200) })")
            #expect(backend.bodies.count == 1, "one compose edit wrote the email")
            let asked = backend.bodies.first ?? ""
            #expect(asked.contains(words) && asked.contains("maria@example.com") && asked.contains("Maria"),
                    "the words are its request, to the picked people under their names: \(asked.prefix(400))")
            // The email written is the card's (its suggestion: `ChatNewThreadTests.cardFields`), under the subject it wrote.
            try await Self.waitUntil { ChatFieldWordsRuntimeTests.fieldTexts(card.view).contains("Lunch") }
            let texts = ChatFieldWordsRuntimeTests.fieldTexts(card.view)
            #expect(texts.contains("Lunch"), "the card holds the subject the edit wrote: \(texts)")
            #expect(model.words == words, "the words stay")
            #expect(recorder.calls.isEmpty, "Send saves nothing")
            let rows = try await rowCount(fixture)
            #expect(rows == 0, "and writes no draft")

            // Closed unsent: the words are still in the field, and the agent was never asked.
            card.presentingViewController?.dismiss(animated: false)
            try await Self.waitUntil { Self.topPresented(screen) == nil && !ActiveAgentTracker.shared.anyWorking }
            try await Self.waitUntil { Self.fieldText(in: screen.view) == words }
            #expect(Self.topPresented(screen) == nil, "the card has closed")
            #expect(Self.fieldText(in: screen.view) == words, "the words are in the field")
            #expect(model.words == words, "and still the email's")
            #expect(backend.chatTurns.isEmpty && backend.bodies.count == 1, "nothing more was asked")
        }
    }

    @Test("In a new email's chat, after the field's card, a question asked in the panel that answers with the panel collapsed raises the chat")
    func laterAnswerRisesAfterTheFieldCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await laterAnswerRisesAfterTheFieldCardBody() }
        }
    }

    private func laterAnswerRisesAfterTheFieldCardBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let hold = DispatchSemaphore(value: 0)
        // Never leave the parked answer waiting, whatever the test does.
        defer { for _ in 0..<4 { hold.signal() } }
        let backend = ChatComposeRoutingTests.Backend(asksForReply: false, composedSubject: "Lunch", holdsChatTurns: hold)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        try await withScreen(model) { screen in
            // The field's Send writes the email; its card opens and closes unsent.
            #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view))
            try await Self.waitUntil { model.words == "Lunch on Friday?" }
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: Send takes a tap")
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            let card = try #require(Self.topPresented(screen), "control: the field's card opens")
            card.presentingViewController?.dismiss(animated: false)
            try await Self.waitUntil { Self.topPresented(screen) == nil && !ActiveAgentTracker.shared.anyWorking }
            #expect(backend.chatTurns.isEmpty, "control: the field's Send asked the agent nothing")
            #expect(!Self.panelOpen(screen), "control: the card's close opened nothing")

            // A plain question in the panel; the panel collapses while the agent works.
            try await ThreadChatTests.openPanel(in: screen.view)
            #expect(ThreadChatTests.type("When is lunch?", in: screen.view), "control: the panel takes words")
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
            try await Self.waitUntil { backend.chatTurns.count == 1 }
            #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
            try await Self.waitUntil { !Self.panelOpen(screen) }
            #expect(ActiveAgentTracker.shared.anyWorking, "control: the answer is still held")

            hold.signal()
            try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
            try await Self.waitUntil { Self.panelOpen(screen) }
            #expect(Self.panelOpen(screen), "the answer raises the chat: the field's card held only its own Send down")
            #expect(backend.chatTurns.count == 1, "one question, one turn: \(backend.chatTurns.count)")
        }
    }

    @Test("In a new email's chat, a panel question whose own compose card opened answers with the panel collapsed and opens nothing")
    func ownCardKeepsItsAnswerDown() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await ownCardKeepsItsAnswerDownBody() }
        }
    }

    private func ownCardKeepsItsAnswerDownBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let hold = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { hold.signal() } }
        // The question asks for `email_compose`; the turn's answer after its card is "Done".
        let backend = ChatComposeRoutingTests.Backend(asksForNewEmail: true, holdsChatTurns: hold)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        try await withComposeTool(on: fixture) {
            try await ownCardKeepsItsAnswerDownScreen(fixture: fixture, backend: backend, hold: hold)
        }
    }

    @Test("A card the agent opens from the panel waits for a loading photo as the field's does")
    func agentsCardWaitsForALoadingPhoto() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let fixture = try fixture()
                defer { finish(fixture) }
                let hold = DispatchSemaphore(value: 0)
                defer { for _ in 0..<4 { hold.signal() } }
                let backend = ChatComposeRoutingTests.Backend(asksForNewEmail: true, holdsChatTurns: hold)
                ChatPillState.shared.aiService = backend.service
                defer {
                    ChatPillState.shared.aiService = .shared
                    backend.http.close()
                    AgentToolRouter.shared.resetComposeQueueForTesting()
                }
                try await withComposeTool(on: fixture) {
                    let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
                    try await withScreen(model) { screen in
                        let photo = Self.heldPhoto(Data([7]), on: model)
                        try await ThreadChatTests.openPanel(in: screen.view)
                        #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
                        try await Self.settle()
                        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
                        hold.signal()
                        try Self.press("Remove it", on: await Self.photoQuestion(screen))
                        try await Self.waitUntil { Self.card(screen) != nil }
                        let card = try #require(Self.card(screen), "the card opens once the photo is off the email")
                        photo.release()
                        await photo.loading?.value
                        #expect(model.attachments.isEmpty, "the removed photo never joins")
                        card.presentingViewController?.dismiss(animated: false)
                        try await Self.waitUntil { Self.topPresented(screen) == nil }
                    }
                }
            }
        }
    }

    @Test("With Add recipient open, the agent's waiting card asks nothing about its photo, nor says that it failed, until the sheet closes",
          arguments: [false, true])
    func questionWaitsForTheChatsOwnSheet(photoFails: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let fixture = try fixture()
                defer { finish(fixture) }
                let hold = DispatchSemaphore(value: 0)
                defer { for _ in 0..<4 { hold.signal() } }
                let backend = ChatComposeRoutingTests.Backend(asksForNewEmail: true, holdsChatTurns: hold)
                ChatPillState.shared.aiService = backend.service
                defer {
                    ChatPillState.shared.aiService = .shared
                    backend.http.close()
                    AgentToolRouter.shared.resetComposeQueueForTesting()
                }
                try await withComposeTool(on: fixture) {
                    let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
                    try await withScreen(model) { screen in
                        let photo = Self.heldPhoto(photoFails ? nil : Data([7]), on: model)
                        try await ThreadChatTests.openPanel(in: screen.view)
                        #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
                        try await Self.settle()
                        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
                        try await Self.waitUntil { backend.chatTurns.count == 1 }
                        #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
                        try await Self.waitUntil { !HostedAccessibility.identifiers(in: screen.view).contains("chatClose") }
                        #expect(try #require(Self.names(in: screen.view)).accessibilityActivate())
                        try await Self.waitUntil { Self.sheetIsUp(screen) }
                        let sheet = try #require(Self.topPresented(screen), "control: Add recipient is open")
                        hold.signal()
                        try await Self.waitUntil { AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey) }
                        #expect(AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey), "control: the card waits")
                        if photoFails {
                            photo.release()
                            await photo.loading?.value
                        }
                        try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds + 0.5))
                        #expect(Self.topPresented(screen) === sheet, "nothing is asked over the sheet, and it stays")
                        let cancel = HostedAccessibility.elements(under: sheet.view).first { $0.accessibilityLabel == "Cancel" }
                        #expect(try #require(cancel, "the sheet has Cancel").accessibilityActivate(), "Cancel takes a tap")
                        if photoFails {
                            try await Self.pressOKOnTheFailedPhoto(screen)
                        } else {
                            try Self.press("Remove it", on: await Self.photoQuestion(screen))
                        }
                        try await Self.waitUntil { Self.card(screen) != nil }
                        let card = try #require(Self.card(screen), "the card opens after the answer")
                        photo.release()
                        await photo.loading?.value
                        card.presentingViewController?.dismiss(animated: false)
                        try await Self.waitUntil { Self.topPresented(screen) == nil }
                    }
                }
            }
        }
    }

    /// Runs `body` with the agent's `email_compose` reading this test's database. The registry's
    /// tool keeps the database it was made with, an earlier test's once one has run, and would pick
    /// the new email's account from there; the old tool is put back after.
    private func withComposeTool(on fixture: Fixture, _ body: () async throws -> Void) async throws {
        let registry = ToolRegistry.shared
        await registry.ensureDefaultToolsRegistered()
        let registeredCompose = await registry.tool(named: "email_compose")
        await registry.register(EmailComposeTool(context: ToolContext(db: fixture.pool, translator: ChatIdTranslator.shared)))
        do {
            try await body()
        } catch {
            if let registeredCompose { await registry.register(registeredCompose) }
            throw error
        }
        if let registeredCompose { await registry.register(registeredCompose) }
    }

    private func ownCardKeepsItsAnswerDownScreen(
        fixture: Fixture, backend: ChatComposeRoutingTests.Backend, hold: DispatchSemaphore
    ) async throws {
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        try await withScreen(model) { screen in
            try await ThreadChatTests.openPanel(in: screen.view)
            #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
            try await Self.waitUntil { backend.chatTurns.count == 1 }
            #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
            try await Self.waitUntil { !Self.panelOpen(screen) }

            #expect(backend.chatTurns.count == 1, "control: the panel's question went out: \(backend.chatTurns.count)")

            // The agent asks for a new email: its card opens, and closes unsent.
            hold.signal()
            try await Self.waitUntil { Self.topPresented(screen) != nil || backend.chatTurns.count > 1 }
            let card = try #require(Self.topPresented(screen),
                                    "control: the turn's own card opens; the turn's next request: \(backend.chatTurns.dropFirst().map { $0.suffix(600) })")
            card.presentingViewController?.dismiss(animated: false)
            try await Self.waitUntil { Self.topPresented(screen) == nil }

            // The turn goes on with the card's outcome; its answer comes with the panel collapsed.
            try await Self.waitUntil { backend.chatTurns.count == 2 }
            #expect(backend.chatTurns.count == 2, "control: the turn went on after its card")
            hold.signal()
            try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
            #expect(!ActiveAgentTracker.shared.anyWorking, "control: the turn ended")
            for _ in 0..<10 {
                if Self.panelOpen(screen) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(!Self.panelOpen(screen), "the email was the point: the answer after the turn's own card opens nothing")
        }
    }

    @Test("In a new email's chat, a panel question cut off in transit, then the field's card, then Retry with the panel collapsed: the resumed answer raises the chat")
    func resumedAnswerRisesAfterTheFieldCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await resumedAnswerRisesAfterTheFieldCardBody() }
        }
    }

    private func resumedAnswerRisesAfterTheFieldCardBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let hold = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { hold.signal() } }
        // The first request (the panel's question) is cut off; the field's compose is answered at
        // once; the resumed question waits for the test.
        let backend = ChatComposeRoutingTests.Backend(
            asksForReply: false, failsFirst: .connectionLost, composedSubject: "Lunch", holdsChatTurns: hold)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        try await withScreen(model) { screen in
            try await ThreadChatTests.openPanel(in: screen.view)
            #expect(ThreadChatTests.type("When is lunch?", in: screen.view), "control: the panel takes words")
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
            try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
            #expect(backend.chatTurns.count == 1, "control: the question went out once and was cut off")
            #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
            try await Self.waitUntil { !Self.panelOpen(screen) }

            try await fieldCardOpensAndCloses(in: screen, model: model, backend: backend)
            try await retryAndRelease(in: screen, backend: backend, hold: hold, turns: 2)
            #expect(Self.panelOpen(screen), "the resumed answer raises the chat: the field's card before it held nothing down")
        }
    }

    @Test("In a new email's chat, a panel turn cut off after its own card, then the field's Send, then Retry with the panel collapsed: the field's Send ended the card's hold, so the answer raises the chat")
    func fieldSendEndsTheOwnCardsHold() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await fieldSendEndsTheOwnCardsHoldBody() }
        }
    }

    private func fieldSendEndsTheOwnCardsHoldBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let hold = DispatchSemaphore(value: 0)
        defer { for _ in 0..<6 { hold.signal() } }
        // The question asks for `email_compose`; the request after its card (the second) is cut off.
        let backend = ChatComposeRoutingTests.Backend(
            asksForNewEmail: true, failsFirst: .connectionLost, firstFailure: 2, composedSubject: "Lunch", holdsChatTurns: hold)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        try await withComposeTool(on: fixture) {
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
            model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
            try await withScreen(model) { screen in
                try await ThreadChatTests.openPanel(in: screen.view)
                #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
                try await Self.settle()
                #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
                try await Self.waitUntil { backend.chatTurns.count == 1 }
                #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
                try await Self.waitUntil { !Self.panelOpen(screen) }

                // The turn's own card opens and closes unsent; the turn's next request is cut off.
                hold.signal()
                try await Self.waitUntil { Self.topPresented(screen) != nil || backend.chatTurns.count > 1 }
                let card = try #require(Self.topPresented(screen), "control: the turn's own card opens")
                card.presentingViewController?.dismiss(animated: false)
                try await Self.waitUntil { Self.topPresented(screen) == nil }
                try await Self.waitUntil { backend.chatTurns.count == 2 && !ActiveAgentTracker.shared.anyWorking }
                #expect(backend.chatTurns.count == 2, "control: the request after the card went out and was cut off")
                #expect(!Self.panelOpen(screen), "control: the cut-off opened nothing")

                try await fieldCardOpensAndCloses(in: screen, model: model, backend: backend)
                try await retryAndRelease(in: screen, backend: backend, hold: hold, turns: 3)
                #expect(Self.panelOpen(screen), "the resumed answer raises the chat: the field's Send ended the own card's hold")
            }
        }
    }

    /// The field's Send writes the email; its card opens and closes unsent, asking the agent nothing.
    private func fieldCardOpensAndCloses(
        in screen: Screen, model: ChatNewThreadModel, backend: ChatComposeRoutingTests.Backend
    ) async throws {
        let turns = backend.chatTurns.count
        #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
        try await Self.waitUntil { model.words == "Lunch on Friday?" }
        try await Self.settle()
        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the field's Send takes a tap")
        try await Self.waitUntil { Self.topPresented(screen) != nil }
        let card = try #require(Self.topPresented(screen), "control: the field's card opens")
        card.presentingViewController?.dismiss(animated: false)
        try await Self.waitUntil { Self.topPresented(screen) == nil && !ActiveAgentTracker.shared.anyWorking }
        #expect(backend.chatTurns.count == turns, "control: the field's Send asked the agent nothing")
        #expect(!Self.panelOpen(screen), "control: the card's close opened nothing")
    }

    /// The user clears the field the card closed unsent left its words in; the empty field offers
    /// Retry, which resumes the cut-off question with the panel collapsed. Its answer is released.
    private func retryAndRelease(
        in screen: Screen, backend: ChatComposeRoutingTests.Backend, hold: DispatchSemaphore, turns: Int
    ) async throws {
        // The field shows only its hint while the email is written, so its input is back a redraw
        // after the work ends.
        try await Self.waitUntil { ThreadChatTests.type("", in: screen.view) }
        #expect(ThreadChatTests.type("", in: screen.view), "control: the field takes the clear")
        try await Self.waitUntil { HostedAccessibility.identifiers(in: screen.view).contains("chatRetry") }
        #expect(HostedAccessibility.activate("chatRetry", in: screen.view),
                "control: the field offers the cut-off turn: \(HostedAccessibility.identifiers(in: screen.view))")
        try await Self.waitUntil { backend.chatTurns.count == turns }
        #expect(backend.chatTurns.count == turns, "control: the question was asked again")
        #expect(!Self.panelOpen(screen), "control: the panel stays collapsed while the agent works")
        hold.signal()
        try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
        try await Self.waitUntil { Self.panelOpen(screen) }
    }

    @Test("In a new email's chat, after a panel turn whose own card kept its answer down, the next panel question that answers with the panel collapsed raises the chat")
    func nextTurnEndsTheOwnCardsHold() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await nextTurnEndsTheOwnCardsHoldBody() }
        }
    }

    private func nextTurnEndsTheOwnCardsHoldBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let hold = DispatchSemaphore(value: 0)
        defer { for _ in 0..<6 { hold.signal() } }
        // The first question asks for `email_compose`; every later request is answered "Done".
        let backend = ChatComposeRoutingTests.Backend(asksForNewEmail: true, newEmailAsks: 1, holdsChatTurns: hold)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        try await withComposeTool(on: fixture) {
            let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
            try await withScreen(model) { screen in
                try await ThreadChatTests.openPanel(in: screen.view)
                #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
                try await Self.settle()
                #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
                try await Self.waitUntil { backend.chatTurns.count == 1 }
                #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
                try await Self.waitUntil { !Self.panelOpen(screen) }

                // The turn's own card opens and closes unsent; the turn's answer stays down.
                hold.signal()
                try await Self.waitUntil { Self.topPresented(screen) != nil || backend.chatTurns.count > 1 }
                let card = try #require(Self.topPresented(screen), "control: the turn's own card opens")
                card.presentingViewController?.dismiss(animated: false)
                try await Self.waitUntil { Self.topPresented(screen) == nil }
                try await Self.waitUntil { backend.chatTurns.count == 2 }
                hold.signal()
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                for _ in 0..<10 {
                    if Self.panelOpen(screen) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                #expect(!Self.panelOpen(screen), "control: the own card's answer stayed down")

                // A new question in the panel; the panel collapses while the agent works.
                try await ThreadChatTests.openPanel(in: screen.view)
                #expect(ThreadChatTests.type("When is lunch?", in: screen.view), "control: the panel takes the next words")
                try await Self.settle()
                #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes the next tap")
                try await Self.waitUntil { backend.chatTurns.count == 3 }
                #expect(backend.chatTurns.count == 3, "control: the next question went out: \(backend.chatTurns.count)")
                #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel's close takes a tap")
                try await Self.waitUntil { !Self.panelOpen(screen) }
                #expect(ActiveAgentTracker.shared.anyWorking, "control: the next answer is still held")

                hold.signal()
                try await Self.waitUntil { !ActiveAgentTracker.shared.anyWorking }
                try await Self.waitUntil { Self.panelOpen(screen) }
                #expect(Self.panelOpen(screen), "the next turn ended the own card's hold: its answer raises the chat")
            }
        }
    }

    /// #1520: the email greets the people it was asked for, so they stay until its card is up.
    @Test("While the field's email is being written the header changes nobody; once that ends it opens the sheet again")
    func headerIsHeldWhileTheEmailIsWritten() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await headerIsHeldWhileTheEmailIsWrittenBody() }
        }
    }

    private func headerIsHeldWhileTheEmailIsWrittenBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let backend = ChatSuggestionBubbleTests.HeldComposeText()
        ChatPillState.shared.aiService = backend.service
        defer {
            backend.release.signal()
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        let words = "Lunch on Friday?"
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type(words, in: screen.view), "control: the field takes words")
            try await Self.waitUntil { model.words == words }
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: Send takes a tap")
            let writing = { HostedAccessibility.identifiers(in: screen.view).contains(ChatFieldMessageBubble.writingId) }
            try await Self.waitUntil { writing() }
            #expect(writing(), "control: the email is being written")
            _ = Self.names(in: screen.view)?.accessibilityActivate()
            try await Self.settle()
            #expect(Self.topPresented(screen) == nil, "the header opens nothing meanwhile: \(Self.presentedLabels(screen))")
            #expect(writing(), "control: still being written")

            // Written: its card opens; closed unsent, the header takes a tap again.
            backend.release.signal()
            try await Self.waitUntil { Self.topPresented(screen) != nil }
            let card = try #require(Self.topPresented(screen), "the card opens")
            card.presentingViewController?.dismiss(animated: false)
            try await Self.waitUntil { Self.topPresented(screen) == nil && !ActiveAgentTracker.shared.anyWorking }
            try await Self.settle()
            _ = Self.names(in: screen.view)?.accessibilityActivate()
            try await Self.waitUntil { Self.sheetIsUp(screen) }
            #expect(Self.sheetIsUp(screen), "the sheet opens again: \(Self.presentedLabels(screen))")
        }
    }

    @Test("With someone picked, a Send whose compose edit fails opens no card and asks the agent nothing; the words stay in the field and a note says the email couldn't be written")
    func failedSendKeepsTheWords() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await failedSendKeepsTheWordsBody() }
        }
    }

    private func failedSendKeepsTheWordsBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let backend = ChatComposeRoutingTests.Backend(failsFirst: .serverError)
        ChatPillState.shared.aiService = backend.service
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
        }
        let model = ChatNewThreadModel(account: fixture.account)
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        let words = "Lunch on Friday?"
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type(words, in: screen.view))
            try await Self.waitUntil { model.words == words }
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: screen.view), "Send takes a tap")
            try await Self.waitUntil { backend.bodies.count == 1 && !ActiveAgentTracker.shared.anyWorking }
            @MainActor func noteShown() -> Bool {
                HostedAccessibility.labels(in: screen.view).contains { $0.contains(DynamicIslandChat.newEmailNotWrittenNote) }
            }
            try await Self.waitUntil { noteShown() }
            #expect(noteShown(),
                    "the note says so: \(HostedAccessibility.labels(in: screen.view).suffix(12))")
            #expect(backend.bodies.count == 1 && backend.chatTurns.isEmpty,
                    "one compose edit, which failed, and no turn for the agent: \(backend.bodies.map { $0.suffix(200) })")
            #expect(Self.topPresented(screen) == nil && AgentToolRouter.shared.composeQueueDepth == 0, "no card opens")
            // The field shows them again a moment after the note.
            try await Self.waitUntil { Self.fieldText(in: screen.view) == words }
            #expect(Self.fieldText(in: screen.view) == words, "the words stay in the field")
            #expect(model.words == words, "and are still the email's")
        }
    }

    @Test("The card's Send keeps the chat open as the next new email to the same people with an empty field, the email's Sending bubble in it; the bubble's Undo reopens the compose over the chat, and that compose closed unsent returns to the chat as it was")
    func cardSendShowsTheBubbleAndUndoReturnsToTheChat() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let service = PendingSendService.shared
                    let hint = [ChatNewDraft.recipientsLine(model.people) ?? ""]
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    #expect(row.inReplyTo == nil && row.draftId != model.draftId, "control: a new email, on the card's own draft")
                    #expect(service.undoOwner(for: row.id) == .bubble, "its Undo is on the chat's bubble")
                    #expect(service.visibleToast?.id != row.id, "no toast for it")
                    try await Self.waitUntil { Self.hasUndo(screen) && Self.fieldText(in: screen.view) == "" }
                    #expect(Self.hasUndo(screen), "the chat shows the email's Sending bubble with its Undo: \(HostedAccessibility.identifiers(in: screen.view))")
                    #expect(HostedAccessibility.identifiers(in: screen.view).contains(ChatNewThreadView.backId), "the chat stays open")
                    #expect(Self.fieldText(in: screen.view) == "", "the field is empty for the next email")
                    #expect(Self.labels(of: ChatNewThreadView.hintId, in: screen.view) == hint, "to the same people")
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the sent email's chat draft is let go")

                    // Undo on the bubble: the send is cancelled and its compose reopens over the chat.
                    #expect(HostedAccessibility.activate(ChatUndoSendStatus.undoId, in: screen.view), "the bubble's Undo takes a tap")
                    try await Self.waitUntil { Self.topPresented(screen) != nil }
                    let reopened = try #require(Self.topPresented(screen), "the compose reopens over the chat")
                    #expect(HostedAccessibility.identifiers(in: reopened.view).contains(ComposeView.sendButtonId),
                            "a compose: \(HostedAccessibility.identifiers(in: reopened.view).prefix(12))")
                    #expect(service.reopenSnapshot?.openedOn == .newEmailChat, "it records the new email's chat")
                    #expect(service.topLevelReopen == nil, "the chat presents it, not the screen under it")
                    let left = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: row.id) }
                    #expect(left == nil, "the send is cancelled")

                    // Closed unsent: back on the chat, to the same people, with an empty field.
                    reopened.presentingViewController?.dismiss(animated: false)
                    try await Self.waitUntil { Self.topPresented(screen) == nil && service.reopenSnapshot == nil && !Self.hasUndo(screen) }
                    #expect(Self.topPresented(screen) == nil && service.reopenSnapshot == nil, "the compose has closed")
                    #expect(Self.labels(of: ChatNewThreadView.hintId, in: screen.view) == hint, "the chat, to the same people")
                    #expect(Self.fieldText(in: screen.view) == "", "with an empty field")
                    #expect(!Self.hasUndo(screen), "the cancelled send's bubble has gone")
                }
            }
        }
    }

    /// The new email's chat shows its send as a thread does (`ChatOutgoingRows`). Before, it drew
    /// the send with bubbles of its own: the email's Sending bubble came up while the user's
    /// message was still held for the closing card, a second copy of the words below it, and the
    /// Sending bubble sat on the field with no gap.
    @Test("The card's Send shows the user's words once: the message held while the card closes turns into the email's Sending bubble, never a second copy beside it; the Sending bubble keeps a thread's gap above the field")
    func cardSendShowsTheWordsOnce() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    let frames = OwnWordsFrames(view: screen.view)
                    frames.start()
                    _ = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    try await Self.settle()
                    frames.stop()
                    print("[OwnWordsFrames] \(frames.summary)")
                    let recorded = frames.frames
                    let summary = frames.summary
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    let shown = recorded.filter { $0.count == 1 }.count
                    #expect(shown > 0, "control: the user's words were recorded: \(summary)")
                    let apart = recorded.filter { OwnWordsFrames.showsTwoApart($0) }.count
                    #expect(apart == 0, "the words show once: the held message and the Sending bubble never side by side: \(summary)")
                    let settled = recorded.last?.count ?? 0
                    #expect(settled == 1, "once settled, only the Sending bubble: \(summary)")

                    // The gap above the field: the thread's, under its newest row
                    // (`ChatThreadLayoutTests.chatScrollsBehindTheField`).
                    let field = try #require(Self.elements(ChatNewThreadView.fieldId, in: screen.view).first?.accessibilityFrame,
                                             "control: the field shows")
                    let status = try #require(Self.elements(ChatUndoSendStatus.undoId, in: screen.view).first?.accessibilityFrame,
                                              "control: the Sending bubble's status line shows")
                    let gap = field.minY - status.maxY
                    #expect(abs(gap - (ChatViewLayout.bubbleSpacing + ChatViewLayout.pillGap)) <= 1.5,
                            "the Sending bubble ends \(gap) above the field; a thread's last row ends \(ChatViewLayout.bubbleSpacing + ChatViewLayout.pillGap) above it")
                }
            }
        }
    }

    @Test("The card's Discard on a reopened draft with words and a file keeps the chat open as the next new email to the same people with an empty field and nothing to save: the discarded words never show in the field again, Back saves nothing, and the saved draft stays as it was")
    func cardDiscardGoesOnWithNothingToSave() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let reopening: @MainActor (Fixture) async throws -> Draft = { fixture in
                    try await self.savedDraft(fixture, body: "Lunch on Friday?", attachments: [Self.menu])
                }
                try await withCardSend(reopening: reopening) { fixture, model, screen in
                    let nav = try #require(Self.navigation(in: screen.controller), "control: the chat is in a navigation stack")
                    let edge = try #require(nav.interactivePopGestureRecognizer)
                    try await Self.waitUntil { edge.delegate is ChatBackSwipeGate.Gate }
                    #expect(edge.delegate is ChatBackSwipeGate.Gate, "control: the chat gates the swipe")
                    @MainActor func nothingToSave() -> Bool { edge.delegate?.gestureRecognizerShouldBegin?(edge) == true }
                    #expect(model.attachments.map(\.filename) == [Self.menu.filename], "control: the draft's file is in the chat")
                    let hint = [ChatNewDraft.recipientsLine(model.people) ?? ""]
                    let reopenedId = model.draftId
                    @MainActor func reopened() async throws -> String? {
                        try await fixture.pool.read { db in
                            try Draft.fetchOne(db, key: reopenedId).map { "\($0.body)|\($0.updatedAt)|\($0.attachmentsDirName ?? "-")" }
                        }
                    }
                    @MainActor func draftIds() async throws -> [String] {
                        try await fixture.pool.read { db in try Draft.fetchAll(db).map(\.id).sorted() }
                    }
                    let before = try await reopened()
                    #expect(before?.hasPrefix("Lunch on Friday?|") == true, "control: the reopened draft is saved with its words")

                    let words = "Lunch on Friday?"
                    try await Self.waitUntil { Self.fieldText(in: screen.view) == words }
                    #expect(Self.fieldText(in: screen.view) == words, "control: the draft's words are in the field")
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    try await Self.waitUntil { Self.topPresented(screen) != nil }
                    let card = try #require(Self.topPresented(screen), "the card opens over the chat")
                    @MainActor func written() -> Bool {
                        HostedAccessibility.elements(under: card.view).contains {
                            HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
                        }
                    }
                    try await Self.waitUntil { written() }
                    #expect(written(), "control: the card has the email written")
                    let close = try #require(HostedAccessibility.elements(under: card.view).first { $0.accessibilityLabel == "Close" },
                                             "the card has Close: \(HostedAccessibility.labels(in: card.view).prefix(16))")
                    #expect(close.accessibilityActivate(), "Close takes a tap")
                    try await Self.waitUntil { Self.alert(screen)?.title == "Save Draft?" }
                    let ask = try #require(Self.alert(screen), "Close asks whether to save the draft")

                    // From the Discard until the card has gone and the chat has settled, every
                    // sample of the field is read: the discarded words never come back into it.
                    var samples: [String?] = []
                    try Self.press("Discard", on: ask)
                    for _ in 0..<150 {
                        samples.append(Self.fieldText(in: screen.view))
                        if Self.topPresented(screen) == nil, samples.count > 30 { break }
                        try await Task.sleep(for: .milliseconds(16))
                    }
                    try await Self.settle()
                    samples.append(Self.fieldText(in: screen.view))
                    #expect(Self.topPresented(screen) == nil, "the card has closed")
                    #expect(!samples.contains(words), "the discarded words never show in the field again: \(samples.compactMap { $0 }.prefix(8))")
                    #expect(Self.fieldText(in: screen.view) == "", "the field is empty for the next email")
                    #expect(Self.labels(of: ChatNewThreadView.hintId, in: screen.view) == hint, "to the same people")
                    #expect(!Self.hasUndo(screen), "nothing was sent")
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the discarded email's chat draft is let go")
                    #expect(nothingToSave(), "the next email has nothing to save: no words, no file")
                    let afterDiscard = try await reopened()
                    #expect(afterDiscard == before, "the Discard left the saved draft as it was")
                    let idsAfterDiscard = try await draftIds()

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { screen.stage.pushed == nil }
                    #expect(screen.stage.pushed == nil, "Back closes the chat")
                    try await Self.settle()
                    let afterBack = try await reopened()
                    #expect(afterBack == before, "Back left the saved draft as it was")
                    let idsAfterBack = try await draftIds()
                    #expect(idsAfterBack == idsAfterDiscard, "Back saved no new draft")
                }
            }
        }
    }

    @Test("The card's Save as a draft keeps the chat open as the next new email to the same people with an empty field: the saved words never show in the field again, and Back saves no second draft")
    func cardSaveGoesOnWithNothingToSave() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let hint = [ChatNewDraft.recipientsLine(model.people) ?? ""]
                    @MainActor func draftIds() async throws -> [String] {
                        try await fixture.pool.read { db in try Draft.fetchAll(db).map(\.id).sorted() }
                    }
                    let idsBefore = try await draftIds()
                    #expect(idsBefore.isEmpty, "control: no draft before the card")

                    let words = "Lunch on Friday?"
                    #expect(ThreadChatTests.type(words, in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { Self.fieldText(in: screen.view) == words }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    try await Self.waitUntil { Self.topPresented(screen) != nil }
                    let card = try #require(Self.topPresented(screen), "the card opens over the chat")
                    @MainActor func written() -> Bool {
                        HostedAccessibility.elements(under: card.view).contains {
                            HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
                        }
                    }
                    try await Self.waitUntil { written() }
                    #expect(written(), "control: the card has the email written")
                    let close = try #require(HostedAccessibility.elements(under: card.view).first { $0.accessibilityLabel == "Close" },
                                             "the card has Close: \(HostedAccessibility.labels(in: card.view).prefix(16))")
                    #expect(close.accessibilityActivate(), "Close takes a tap")
                    try await Self.waitUntil { Self.alert(screen)?.title == "Save Draft?" }
                    let ask = try #require(Self.alert(screen), "Close asks whether to save the draft")

                    // From the Save until the card has gone and the chat has settled, every sample of
                    // the field is read: the saved words never come back into it.
                    var samples: [String?] = []
                    try Self.press("Save", on: ask)
                    for _ in 0..<150 {
                        samples.append(Self.fieldText(in: screen.view))
                        if Self.topPresented(screen) == nil, samples.count > 30 { break }
                        try await Task.sleep(for: .milliseconds(16))
                    }
                    try await Self.settle()
                    samples.append(Self.fieldText(in: screen.view))
                    #expect(Self.topPresented(screen) == nil, "the card has closed")
                    #expect(!samples.contains(words), "the saved words never show in the field again: \(samples.compactMap { $0 }.prefix(8))")
                    #expect(Self.fieldText(in: screen.view) == "", "the field is empty for the next email")
                    #expect(Self.labels(of: ChatNewThreadView.hintId, in: screen.view) == hint, "to the same people")
                    #expect(!Self.hasUndo(screen), "nothing was sent")
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "the saved email's chat draft is let go")
                    let idsAfterSave = try await draftIds()
                    #expect(idsAfterSave.count == 1, "control: the card saved its draft: \(idsAfterSave)")

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { screen.stage.pushed == nil }
                    #expect(screen.stage.pushed == nil, "Back closes the chat")
                    try await Self.settle()
                    let idsAfterBack = try await draftIds()
                    #expect(idsAfterBack == idsAfterSave, "Back saved no second draft")
                }
            }
        }
    }

    @Test("Once the sent email's copy is in the account's Sent folder, the chat is that email's thread, and Back closes it")
    func sentCopyTurnsTheChatIntoItsThread() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }

                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "the chat is the sent email's thread: \(HostedAccessibility.identifiers(in: screen.view))")
                    #expect(HostedAccessibility.identifiers(in: screen.view).contains(ChatNewThreadView.backId), "with the chat's own Back")
                    #expect(screen.stage.pushed != nil, "control: still open")

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { screen.stage.pushed == nil }
                    #expect(screen.stage.pushed == nil, "Back closes the chat")
                }
            }
        }
    }

    /// UIKit refuses its back swipes while the system Back is hidden; the chat hides it for a Back
    /// that saves first, so its own gate decides (`ChatBackSwipeGate`). A unit test cannot make a
    /// real touch, so it asks the edge swipe's delegate whether a swipe may start, as UIKit does;
    /// the screen pushed over the chat, with the system Back, is UIKit's own answer as the control.
    @Test("The system's back swipe goes back from the new email's chat once there is nothing to save: while its send shows Sending and on the sent email's thread; with something to save, Back saves first and the swipe waits (ios#1891)")
    func backSwipeGoesBackWithNothingToSave() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let nav = try #require(Self.navigation(in: screen.controller), "control: the chat is in a navigation stack")
                    let edge = try #require(nav.interactivePopGestureRecognizer)
                    @MainActor func swipeBegins() -> Bool { edge.delegate?.gestureRecognizerShouldBegin?(edge) == true }
                    @MainActor func settled(_ depth: Int) -> Bool { nav.viewControllers.count == depth && nav.transitionCoordinator == nil }
                    try await Self.waitUntil { settled(2) }

                    screen.stage.covered = true
                    try await Self.waitUntil { settled(3) }
                    #expect(swipeBegins(), "control: UIKit's own swipe goes back from a screen with the system Back")
                    // Covered, the chat is out of the window: each swipe has its own delegate, which it
                    // gets back once the chat closes.
                    let swipes = [nav.interactivePopGestureRecognizer, nav.interactiveContentPopGestureRecognizer].compactMap { $0 }
                    let own: [AnyObject?] = swipes.map { $0.delegate }
                    #expect(own.allSatisfy { $0 != nil && !($0 is ChatBackSwipeGate.Gate) }, "control: UIKit's own delegates while covered")
                    screen.stage.covered = false
                    try await Self.waitUntil { settled(2) }
                    #expect(swipes.allSatisfy { $0.delegate is ChatBackSwipeGate.Gate }, "shown, the chat gates both swipes")

                    #expect(!model.savesBeforeLeaving, "control: people picked alone are not kept")
                    #expect(swipeBegins(), "with only people picked, the swipe goes back")
                    model.words = "Draft words"
                    #expect(model.savesBeforeLeaving, "control: the words are not saved yet")
                    #expect(!swipeBegins(), "with something to save, the swipe waits: Back saves first")
                    model.words = ""
                    #expect(swipeBegins(), "with the words cleared, nothing is left to save and the swipe goes back")

                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) && settled(2) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    #expect(swipeBegins(), "while the send shows Sending, the swipe goes back")

                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-swipe", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "control: the chat is the sent email's thread")
                    #expect(swipeBegins(), "on the sent email's thread, the swipe goes back")

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { screen.stage.pushed == nil && settled(1) }
                    for (swipe, delegate) in zip(swipes, own) {
                        #expect(swipe.delegate === delegate, "closed, each swipe has its own delegate back")
                    }
                }
            }
        }
    }

    /// The navigation controller a SwiftUI stack hosts the chat in, under `controller`.
    private static func navigation(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = navigation(in: child) { return nav }
        }
        return nil
    }

    @Test("On the sent email's thread, the chat's header is the thread's: its names change who gets the reply and open Reply to")
    func threadHeaderOpensReplyTo() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.namesHint(screen) == ChatHeaderView.newEmailHint, "control: the new email's header")
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-names", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }
                    try await Self.waitUntil { Self.isThread(screen) && Self.namesHint(screen) == ChatHeaderView.replyHint }
                    #expect(Self.isThread(screen), "control: the chat is the sent email's thread")
                    #expect(Self.namesHint(screen) == ChatHeaderView.replyHint, "the header is the thread's")

                    #expect(HostedAccessibility.activate(ChatHeaderView.namesId, in: screen.view), "the names take a tap")
                    try await Self.waitUntil { Self.sheetIsUp(screen) }
                    #expect(Self.sheetIsUp(screen), "the people sheet opens: \(Self.presentedLabels(screen).prefix(12))")
                    let ids = Self.topPresented(screen).map { HostedAccessibility.identifiers(in: $0.view) } ?? []
                    #expect(ids.contains(ChatReplyToSheet.personId), "with the reply's people: \(ids.prefix(12))")
                    #expect(!Self.presentedLabels(screen).contains(ChatReplyToSheet.addRecipientTitle), "the sheet has no title")
                    Self.topPresented(screen)?.dismiss(animated: false)
                    try await Self.waitUntil { Self.topPresented(screen) == nil }
                }
            }
        }
    }

    /// The chat as a page or as a cover of its own (each has its own container), its sent copy with its body stored or not yet.
    enum SentCopySwap: CaseIterable { case pageWithBody, pageWithoutBody, coverWithBody, coverWithoutBody }

    @Test("From the Sending bubble to the sent email's thread, every frame shows the email: the new email with its Sending bubble, then the whole thread with its header, its field and the email on the user's side, never a thread still loading or still reading who the user is",
          arguments: SentCopySwap.allCases, 0..<3)
    func sentCopyTurnsIntoTheThreadWithNoBlink(swap: SentCopySwap, attempt: Int) async throws {
        let copyHasItsBody = swap == .pageWithBody || swap == .coverWithBody
        let inCover = swap == .coverWithBody || swap == .coverWithoutBody
        // Each copy swaps three times: where the swap falls between two frames varies from one
        // swap to the next.
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(inCover: inCover) { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let frames = SwapFrames(view: screen.view)
                    frames.start()
                    let before = frames.frames.first
                    #expect(before?.isNewEmail == true, "control: recording starts on the new email with its Sending bubble: \(String(describing: before))")

                    // Two copies: one with its body, as the send's optimistic Sent copy is
                    // written (`AccountManagerOutbox.insertOptimisticSentHeader`), and one whose
                    // body is not stored yet, as a copy synced from the server is until its
                    // body is fetched. The second one's open takes longer to read.
                    let copy = Self.sentFolderHeader("screen-sent-copy-frames", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    let copyBody = MessageBody(contentKey: ContentKey(rawValue: copy.id), htmlContent: "<p>Lunch on Friday?</p>")
                    try await fixture.pool.write { db in
                        try copy.insert(db)
                        if copyHasItsBody { try copyBody.save(db) }
                    }
                    try await Self.waitUntil { frames.frames.last?.isThread == true }
                    try await Self.settle()
                    frames.stop()
                    print("[SwapFrames] \(swap) attempt=\(attempt) \(frames.summary)")

                    let last = frames.frames.last
                    #expect(last?.isThread == true, "control: the chat ends as the whole thread: \(String(describing: last))")
                    // In a cover the bar is made with the thread, so its header may come a moment after it
                    // (IOS-UI-015): only the header, with all the rest of the thread there.
                    let between = frames.frames.filter { !$0.isNewEmail && !$0.isThread && !(inCover && $0.isThreadBeforeItsHeader) }
                    #expect(between.isEmpty, "no frame between the new email and the whole thread: \(frames.summary)")
                    let firstThread = frames.frames.firstIndex { $0.isThread } ?? frames.frames.endIndex
                    let newEmailAfter = frames.frames[firstThread...].contains { $0.isNewEmail }
                    #expect(!newEmailAfter, "once the thread shows, the new email never comes back: \(frames.summary)")
                    guard inCover else { return }
                    // 1 to 5 frames were measured; a header that stays away is a fault.
                    let withoutHeader = frames.frames.filter(\.isThreadBeforeItsHeader).count
                    #expect(withoutHeader <= 12, "the header comes at once: \(frames.summary)")
                    // The bar is made anew with the thread: its Back must be there and lead out.
                    #expect(screen.controller.presentedViewController != nil, "control: the chat is a cover")
                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "the sent email's Back takes a tap")
                    try await Self.waitUntil { screen.controller.presentedViewController == nil }
                    #expect(screen.controller.presentedViewController == nil, "and closes the chat")
                }
            }
        }
    }

    @Test("Through the real send, from the Sending bubble to the sent email's thread, every frame shows the user's words: the send's bubble stays, Sent once filed, until the thread shows the sent email, even once the send's cleanup has deleted its row",
          arguments: [false, true], 0..<3)
    func realSendKeepsTheWordsOnScreen(inCover: Bool, attempt: Int) async throws {
        // Each attempt sends once: where the row's delete falls between two frames varies.
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(inCover: inCover) { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    let frames = OwnWordsFrames(view: screen.view)
                    frames.start()
                    let before = frames.frames.first ?? []
                    let startsShown = !OwnWordsFrames.showsNone(before)
                    #expect(startsShown, "control: recording starts with the user's words on screen: \(frames.summary)")

                    try await Self.sendThroughTheOutbox(row, fixture: fixture)
                    let rowGone = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: row.id) } == nil
                    #expect(rowGone, "control: the send's cleanup deleted the row")
                    try await Self.waitUntil { Self.isThread(screen) }
                    try await Self.settle()
                    frames.stop()
                    print("[OwnWordsFrames] real send cover=\(inCover) attempt=\(attempt) \(frames.summary)")

                    #expect(Self.isThread(screen), "control: the chat ends as the sent email's thread")
                    let none = frames.frames.filter(OwnWordsFrames.showsNone).count
                    #expect(none == 0, "every frame shows the user's words; \(none) of \(frames.frames.count) show none: \(frames.summary)")
                    let apart = frames.frames.filter(OwnWordsFrames.showsTwoApart).count
                    #expect(apart == 0, "and never twice: \(frames.summary)")
                }
            }
        }
    }

    @Test("A send filed and its row gone before its Sent copy is in the Sent folder: the bubble stays, Sent, in every frame until the chat is the sent email's thread, which shows the words once")
    func filedSendKeepsTheWordsUntilTheThread() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-filed", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    let rowId = row.id
                    @MainActor func bubbleShows() -> Bool {
                        HostedAccessibility.identifiers(in: screen.view).contains(ChatUnsentReplyBubble.bubbleId)
                    }
                    @MainActor func sendingShows() -> Bool {
                        HostedAccessibility.labels(in: screen.view).contains { $0.contains("Sending") }
                    }
                    let frames = OwnWordsFrames(view: screen.view)
                    frames.start()

                    // The send's steps in the test's order: sent, filed as its copy, the row's cleanup,
                    // and only then the copy in the Sent folder.
                    try await fixture.pool.write { db in
                        try db.execute(sql: "UPDATE outboxMessage SET sentAt = ? WHERE id = ?", arguments: [Date(), rowId])
                    }
                    MailPointerMoves.publish(MailPointerMoves([.sent(outboxId: rowId, copyHeaderId: copy.id)]))
                    _ = try await fixture.pool.write { db in try OutboxMessage.deleteOne(db, key: rowId) }
                    try await Self.waitUntil { bubbleShows() && !sendingShows() }
                    // Time for the chat to read the row's going.
                    try await Self.settle()
                    let keptSent = bubbleShows() && !sendingShows() && !Self.isThread(screen)
                    #expect(keptSent, "the row gone, the copy not in yet: the bubble stays, Sent: \(HostedAccessibility.labels(in: screen.view).prefix(20))")

                    try await fixture.pool.write { try copy.insert($0) }
                    try await Self.waitUntil { Self.isThread(screen) }
                    try await Self.settle()
                    frames.stop()
                    print("[OwnWordsFrames] filed before the copy \(frames.summary)")

                    #expect(Self.isThread(screen), "control: the chat ends as the sent email's thread")
                    let bubbleLeft = bubbleShows()
                    #expect(!bubbleLeft, "the thread shows the email, with no bubble beside it")
                    let none = frames.frames.filter(OwnWordsFrames.showsNone).count
                    #expect(none == 0, "every frame shows the user's words; \(none) of \(frames.frames.count) show none: \(frames.summary)")
                    let apart = frames.frames.filter(OwnWordsFrames.showsTwoApart).count
                    #expect(apart == 0, "and never twice: \(frames.summary)")
                }
            }
        }
    }

    @Test("Once the chat is the sent email's thread, new mail in the Sent folder no longer reads the send: its follow has ended")
    func threadEndsTheSendFollow() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        // The send's read of its Sent copy (`ChatNewEmailSend.sentCopy`), and no other statement.
        let reads = StatementCount("INDEXED BY messageHeader_rfc822MessageId WHERE folderId")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(counting: reads) { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    try await Self.settle()
                    let following = reads.count
                    #expect(following > 0, "control: the follow reads the send's Sent copy")
                    let before = Self.sentFolderHeader("screen-sent-before", rfc822MessageId: "before@example.com")
                    try await fixture.pool.write { try before.insert($0) }
                    try await Self.waitUntil { reads.count > following }
                    #expect(reads.count > following, "control: while the chat follows the send, new mail in Sent reads it again")

                    let copy = Self.sentFolderHeader("screen-sent-copy", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "control: the chat is the sent email's thread")
                    try await Self.settle()
                    let atThread = reads.count
                    let after = Self.sentFolderHeader("screen-sent-after", rfc822MessageId: "after@example.com")
                    try await fixture.pool.write { try after.insert($0) }
                    for _ in 0..<3 { try await Self.settle() }
                    #expect(reads.count == atThread, "the thread's chat reads the send no more: \(reads.count - atThread) reads after it")
                    #expect(Self.isThread(screen), "control: still the thread")
                }
            }
        }
    }

    @Test("Once a sync has replaced the send's optimistic Sent copy with the server's copy of the same email, a follow-up from the sent email's thread is written: its field's Send opens the card, and then the follow has ended")
    func followUpAfterTheCopyIsReplaced() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        // The send's read of its Sent copy (`ChatNewEmailSend.sentCopy`), and no other statement.
        let reads = StatementCount("INDEXED BY messageHeader_rfc822MessageId WHERE folderId")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(counting: reads) { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let rfc822 = EmailFilter.normalizeMessageId(messageId)
                    // The send's optimistic copy, under its placeholder id and with its body, as the
                    // send writes it (`AccountManagerOutbox.insertOptimisticSentHeader`).
                    let optimistic = Self.sentFolderHeader("sent-\(row.id)", rfc822MessageId: rfc822)
                    let isPlaceholder = isSyntheticPlaceholderId(optimistic.messageId)
                    #expect(isPlaceholder, "control: the optimistic copy's id")
                    let body = MessageBody(contentKey: ContentKey(rawValue: optimistic.id), htmlContent: "<p>Lunch on Friday?</p>")
                    try await fixture.pool.write { db in
                        try optimistic.insert(db)
                        try body.save(db)
                    }
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "control: the chat is the sent email's thread")

                    // The Sent folder's sync replaces it, in one write, with the server's copy of the
                    // same email under the server's id, the body carried over (the optimistic dedup in
                    // `SyncEngineChangesApply`).
                    let server = Self.sentFolderHeader("4242", rfc822MessageId: rfc822)
                    let carried = MessageBody(contentKey: ContentKey(rawValue: server.id), htmlContent: body.htmlContent)
                    try await fixture.pool.write { db in
                        _ = try MessageBody.deleteOne(db, key: ContentKey(rawValue: optimistic.id))
                        _ = try MessageHeader.deleteOne(db, key: optimistic.id)
                        try server.insert(db)
                        try carried.insert(db)
                    }
                    for _ in 0..<3 { try await Self.settle() }
                    #expect(Self.isThread(screen), "control: still the thread")

                    let words = "Also bring the slides"
                    #expect(ThreadChatTests.type(words, in: screen.view), "control: the thread's field takes words")
                    try await Self.waitUntil { Self.fieldText(in: screen.view) == words }
                    try await Self.settle()
                    #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
                    @MainActor func notWritten() -> Bool {
                        HostedAccessibility.labels(in: screen.view).contains { $0.contains(DynamicIslandChat.notWrittenNote) }
                    }
                    try await Self.waitUntil { Self.topPresented(screen) != nil || notWritten() }
                    let noteShown = notWritten()
                    #expect(!noteShown, "the follow-up is written: no note that it couldn't be: \(HostedAccessibility.labels(in: screen.view).suffix(12))")
                    let card = try #require(Self.topPresented(screen), "the follow-up's card opens over the thread")
                    let cardIds = HostedAccessibility.identifiers(in: card.view)
                    #expect(cardIds.contains(ComposeView.sendButtonId), "a compose: \(cardIds.prefix(12))")

                    // On the server's copy, which no sync replaces, the follow has ended: new mail in
                    // Sent no longer reads the send.
                    let atServer = reads.count
                    let after = Self.sentFolderHeader("screen-sent-after-server", rfc822MessageId: "after@example.com")
                    try await fixture.pool.write { try after.insert($0) }
                    for _ in 0..<3 { try await Self.settle() }
                    #expect(reads.count == atServer, "the thread on the server's copy reads the send no more: \(reads.count - atServer) reads after it")

                    card.presentingViewController?.dismiss(animated: false)
                    try await Self.waitUntil { Self.topPresented(screen) == nil && !ActiveAgentTracker.shared.anyWorking }
                }
            }
        }
    }

    @Test("A reopened draft whose attachments could not be read is kept when the card sends its email: those files were not in it")
    func unreadableAttachmentsDraftKeptBySend() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let reopening: @MainActor (Fixture) async throws -> Draft = { fixture in
                    try await self.savedDraft(fixture, body: "", unreadableAttachment: true)
                }
                try await withCardSend(reopening: reopening) { fixture, model, screen in
                    #expect(model.attachmentLoadFailed, "control: the attachments could not be read")
                    let savedRow = try await row(fixture, model.draftId)
                    let saved = try #require(savedRow, "control: the draft is saved")
                    #expect(saved.attachmentsDirName != nil, "control: the draft names its attachments")
                    try await Self.waitUntil { Self.alert(screen)?.title == ChatNewThreadView.attachmentLoadTitle }
                    let alert = try #require(Self.alert(screen), "control: the chat says so as it opens")
                    try Self.press("OK", on: alert)
                    try await Self.waitUntil { Self.alert(screen) == nil }

                    let sent = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    #expect(sent.draftId != model.draftId, "control: the card sent from its own draft")
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
                    #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "control: the chat is done with the sent email's draft")
                    let kept = try await row(fixture, model.draftId)
                    #expect(kept != nil, "the saved draft is kept")
                    #expect(kept?.attachmentsDirName == saved.attachmentsDirName, "with its attachments named as before")
                }
            }
        }
    }

    /// The new email's chat, to Maria, with a fake backend that writes the email the field's words
    /// ask for (the field's compose edit) on no real network, the account's Sent and Drafts folders, and the
    /// consent held off so no send reaches a real summary call (`SentEmailSummary.mayRun`). With
    /// `counting`, the database counts the statements it names; with `reopening`, the chat is that
    /// saved draft's, reopened.
    private func withCardSend(
        counting statements: StatementCount? = nil,
        reopening makeDraft: (@MainActor (Fixture) async throws -> Draft)? = nil,
        refusingSaves: Bool = false, bringsBack: Bool = false, inCover: Bool = false, asking request: MailtoRequest? = nil,
        _ body: @MainActor (Fixture, ChatNewThreadModel, Screen) async throws -> Void
    ) async throws {
        let fixture = try statements.map { try self.fixture(counting: $0) } ?? self.fixture()
        defer { finish(fixture) }
        try FolderEpochTestFixture.insertFolder(accountId: Self.accountId, path: "Sent", role: .sent, pool: fixture.pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.accountId, path: "Drafts", role: .drafts, pool: fixture.pool)
        let standard = UserDefaults.standard
        let consentBefore = standard.object(forKey: AgeAndTermsConsent.completedKey)
        standard.set(false, forKey: AgeAndTermsConsent.completedKey)
        let backend = ChatComposeRoutingTests.Backend(composedSubject: "Lunch")
        ChatPillState.shared.aiService = backend.service
        let service = PendingSendService.shared
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            AgentToolRouter.shared.resetComposeQueueForTesting()
            service.dismiss()
            service.resetUndoOwnersForTesting()
            while service.reopenSnapshot != nil { service.finishReopen() }
            if let consentBefore { standard.set(consentBefore, forKey: AgeAndTermsConsent.completedKey) } else {
                standard.removeObject(forKey: AgeAndTermsConsent.completedKey)
            }
        }
        service.dismiss()
        while service.reopenSnapshot != nil { service.finishReopen() }
        let model: ChatNewThreadModel
        if let draft = try await makeDraft?(fixture) {
            model = await ChatNewThreadModel.reopened(draft, account: fixture.account, queueDraftSave: { _, _ in .queued })
        } else if refusingSaves {
            model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .refused })
        } else {
            model = ChatNewThreadModel(account: fixture.account, request: request)
        }
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        try await withScreen(model, bringsBack: bringsBack, inCover: inCover) { screen in try await body(fixture, model, screen) }
    }

    /// Types `words` and sends them; the card with the email written opens over the chat, and its Send is tapped
    /// until it has queued the email (a compose still binding its draft ignores a tap). Returns the
    /// send's outbox row once the card has gone, its hold moved an hour on, so the test, not the
    /// clock, ends its Undo window.
    /// `removingPhoto`: a photo is still loading, and the question is answered with "Remove it".
    private static func sendFromTheCard(
        _ words: String, removingPhoto: Bool = false, screen: Screen, fixture: Fixture
    ) async throws -> OutboxMessage {
        #expect(ThreadChatTests.type(words, in: screen.view), "control: the field takes words")
        try await waitUntil { fieldText(in: screen.view) == words }
        try await settle()
        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
        if removingPhoto { try press("Remove it", on: await photoQuestion(screen)) }
        // In a cover the chat is itself presented: its card is the next one.
        return try await sendTheCard(screen: screen, over: screen.stage.inCover ? screen.controller.presentedViewController : nil, fixture: fixture)
    }

    /// The card's own Send, as `sendFromTheCard` taps it, once the card is over the chat.
    /// `chat`: the chat is itself presented, and stays up.
    private static func sendTheCard(screen: Screen, over chat: UIViewController? = nil, fixture: Fixture) async throws -> OutboxMessage {
        try await waitUntil { card(screen) != nil && card(screen) !== chat }
        let card = try #require(card(screen), "the card opens over the chat")
        func sendEnabled() -> Bool {
            HostedAccessibility.elements(under: card.view).contains {
                HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
            }
        }
        try await waitUntil { sendEnabled() }
        let before = try await fixture.pool.read { try OutboxMessage.fetchAll($0).map(\.id) }
        var queued: OutboxMessage?
        for poll in 0..<100 where queued == nil {
            if poll.isMultiple(of: 20), sendEnabled() {
                _ = HostedAccessibility.activate(ComposeView.sendButtonId, in: card.view)
            }
            try await Task.sleep(for: .milliseconds(100))
            queued = try await fixture.pool.read { db in try OutboxMessage.fetchAll(db).first { !before.contains($0.id) } }
        }
        let row = try #require(queued, "the card's Send queued the email")
        let id = row.id
        let hold = Date().addingTimeInterval(3600)
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE outboxMessage SET holdUntil = ? WHERE id = ?", arguments: [hold, id])
        }
        try await waitUntil { topPresented(screen) === chat }
        return row
    }

    /// Opens the card on the field's words, closes it and answers Discard.
    private static func discardFromTheCard(removingPhoto: Bool = false, screen: Screen) async throws {
        try await waitUntil { fieldText(in: screen.view)?.isEmpty == false }
        try await settle()
        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
        if removingPhoto { try press("Remove it", on: await photoQuestion(screen)) }
        try await closeTheCard(answering: "Discard", screen: screen)
    }

    /// Closes the card once its email is written, and answers "Save Draft?" with `answer`.
    /// `chat`: the chat is itself presented, and stays up.
    private static func closeTheCard(answering answer: String, screen: Screen, over chat: UIViewController? = nil) async throws {
        try await waitUntil { card(screen) != nil && card(screen) !== chat }
        let card = try #require(card(screen), "the card opens over the chat")
        func written() -> Bool {
            HostedAccessibility.elements(under: card.view).contains {
                HostedAccessibility.identifier(of: $0) == ComposeView.sendButtonId && !$0.accessibilityTraits.contains(.notEnabled)
            }
        }
        try await waitUntil { written() }
        let close = try #require(HostedAccessibility.elements(under: card.view).first { $0.accessibilityLabel == "Close" })
        #expect(close.accessibilityActivate(), "Close takes a tap")
        try await waitUntil { alert(screen)?.title == "Save Draft?" }
        let ask = try #require(alert(screen), "Close asks whether to save the draft")
        try press(answer, on: ask)
    }

    /// Sends the card's queued email through the real outbox with a mock provider: its hold is
    /// ended, the row is claimed and sent, so the send stamps `sentAt`, writes the optimistic Sent
    /// copy and deletes the row in its own writes, as on a device. The provider's Sent folder lists
    /// the email under a server id, as after the append, for the send's own Sent folder sync.
    private static func sendThroughTheOutbox(_ row: OutboxMessage, fixture: Fixture) async throws {
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE outboxMessage SET holdUntil = ? WHERE id = ?",
                           arguments: [Date().addingTimeInterval(-1), row.id])
        }
        let queued = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: row.id) }
        let current = try #require(queued, "control: the row is queued")
        let claimedNow = await AccountManager.shared.atomicClaimForTesting(current)
        #expect(claimedNow, "control: the row is claimed")
        let claimedRow = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: row.id) }
        let claimed = try #require(claimedRow)
        let messageId = try #require(claimed.sentMessageId, "control: the claim names the Message-ID")
        let provider = MockEmailProvider()
        let server = sentFolderHeader("4242", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
        await provider.setFetchMessagesResult([MessageHeaderInfo(
            messageId: server.messageId, rfc822MessageId: server.rfc822MessageId,
            inReplyTo: nil, references: [], threadId: nil,
            subject: server.subject, from: server.from, fromAddress: server.fromAddress, to: server.to, cc: "", bcc: "",
            replyTo: nil, date: server.date, snippet: server.snippet, isRead: true,
            isFlagged: false, hasAttachments: false, isReplied: false, isForwarded: false, actionTag: nil)])
        await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            await AccountManager.shared.sendClaimedOutboxMessageForTesting(claimed, messageId: messageId)
        }
    }

    /// The Sending bubble's Undo is on screen.
    private static func hasUndo(_ screen: Screen) -> Bool {
        HostedAccessibility.identifiers(in: screen.view).contains(ChatUndoSendStatus.undoId)
    }

    /// The chat is the sent email's thread: the thread's Forward shows, the new email's hint does not.
    private static func isThread(_ screen: Screen) -> Bool {
        HostedAccessibility.identifiers(in: screen.view).contains(ChatThreadView.forwardId)
            && labels(of: ChatNewThreadView.hintId, in: screen.view).isEmpty
    }

    @Test("With someone picked, the header's sheet lists who is picked, and the user's own addresses (every account's) typed there are added like anyone's")
    func pickedPeople() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await pickedPeopleBody() }
    }

    private func pickedPeopleBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        // The user's second account, whose address is the user's own too. It is stored with
        // capitals, as an address can be set up: the sheet keeps addresses in lower case.
        let otherAccount = try FolderEpochTestFixture.makeAccount(id: "\(Self.accountId)-Other", provider: .imap, pool: fixture.pool)
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        model.setPeople([ChatThread.Person(address: "maria@example.com", name: "Maria")])
        try await withScreen(model) { screen in
            // The user's addresses are every account's: this email's account and the other one.
            // This read is the test's own:
            // it confirms both accounts are in the database the sheet reads, so a sheet that
            // refused the user's addresses would have had them to refuse.
            let ownAddresses = [fixture.account.emailAddress, otherAccount.emailAddress]
            try await Self.waitUntil { try await Set(Self.accountAddresses()).isSuperset(of: ownAddresses) }
            let known = try await Self.accountAddresses()
            #expect(Set(known).isSuperset(of: ownAddresses), "control: the database the screen reads has both accounts: \(known)")
            // Each address typed in turn joins the people picked: the user's own two, then
            // someone else's.
            let own = ownAddresses.map { $0.lowercased() }
            let typed: [(address: String, people: [String])] = [
                (address: ownAddresses[0], people: ["maria@example.com", own[0]]),
                (address: ownAddresses[1], people: ["maria@example.com"] + own),
                (address: "sam@example.com", people: ["maria@example.com"] + own + ["sam@example.com"]),
            ]
            for entry in typed {
                let names = try #require(Self.names(in: screen.view))
                #expect(names.accessibilityActivate())
                try await Self.waitUntil { Self.sheetIsUp(screen) }
                let listed = Self.presentedLabels(screen)
                // A person's row reads as one element: the name, then the address.
                let listsMaria = listed.contains { $0.contains("Maria") && $0.contains("maria@example.com") }
                #expect(listsMaria, "the sheet lists who is picked: \(listed.prefix(20))")
                let sheet = try #require(Self.topPresented(screen)?.view)
                try await Self.waitForField(in: sheet)
                try await Self.settle()
                #expect(ThreadChatTests.type(entry.address, in: sheet), "the sheet takes an address")
                try await Self.settle()
                let doneButton = HostedAccessibility.elements(under: sheet).first { $0.accessibilityLabel == "Done" }
                let done = try #require(doneButton, "the sheet has Done")
                #expect(done.accessibilityActivate(), "Done takes a tap")
                try await Self.waitUntil { Self.topPresented(screen) == nil }
                #expect(Self.topPresented(screen) == nil, "Done closes the sheet")
                #expect(model.people.map(\.address) == entry.people, "\(entry.address) is added")
            }
        }
    }

    @Test("With nobody picked, Cancel after typing the user's own address closes the sheet and picks nobody; Done makes that address the one recipient")
    func firstRecipientIsOwn() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await firstRecipientIsOwnBody() }
    }

    private func firstRecipientIsOwnBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        let own = fixture.account.emailAddress
        try await withScreen(model) { screen in
            #expect(model.people.isEmpty, "control: nobody is picked yet")
            for button in ["Cancel", "Done"] {
                let names = try #require(Self.names(in: screen.view))
                #expect(names.accessibilityActivate())
                try await Self.waitUntil { Self.sheetIsUp(screen) }
                let sheet = try #require(Self.topPresented(screen)?.view)
                try await Self.settle()
                #expect(ThreadChatTests.type(own, in: sheet), "the sheet takes an address")
                try await Self.settle()
                let element = HostedAccessibility.elements(under: sheet).first { $0.accessibilityLabel == button }
                let tapped = try #require(element, "the sheet has \(button)")
                #expect(tapped.accessibilityActivate(), "\(button) takes a tap")
                try await Self.waitUntil { Self.topPresented(screen) == nil }
                let closed = Self.topPresented(screen) == nil
                let people = model.people.map(\.address)
                let expected = button == "Done" ? [own.lowercased()] : []
                #expect(closed, "\(button) closes the sheet")
                #expect(people == expected, "after \(button)")
            }
        }
    }

    @Test("Back saves, then leaves; the chat's session ends and its draft is given back to eviction")
    func backSavesAndCloses() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await backSavesAndClosesBody() }
    }

    private func backSavesAndClosesBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            #expect(DraftSessionRegistry.shared.isActive(model.draftId), "open: kept from eviction")
            let session = Self.markSession(model)
            #expect(ThreadChatTests.type("Back saves this", in: screen.view))
            try await Self.waitUntil { model.words == "Back saves this" }
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
            try await Self.waitUntil { screen.stage.pushed == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(screen.stage.pushed == nil, "Back left the chat")
            let savedRow = try await row(fixture, model.draftId)
            let saved = try #require(savedRow, "Back saved the draft")
            #expect(saved.body == "Back saves this")
            #expect(recorder.calls.count == 1, "saved once: the close has nothing left to keep")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "closed: given back to eviction")
            #expect(ChatPillState.shared.session(for: model.sessionKey) !== session, "the chat's session ended")
            ChatPillState.shared.endSession(for: model.sessionKey)
        }
    }

    @Test("The list the chat sits on replaced (another mailbox picked on iPad): the words are saved, the session ends, the draft is given back")
    func replacedListSaves() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await replacedListSavesBody() }
    }

    private func replacedListSavesBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            let session = Self.markSession(model)
            #expect(ThreadChatTests.type("Not lost", in: screen.view))
            try await Self.waitUntil { model.words == "Not lost" }
            screen.stage.shown = false
            try await Self.waitUntil { recorder.calls.count == 1 && !DraftSessionRegistry.shared.isActive(model.draftId) }
            let savedRow = try await row(fixture, model.draftId)
            let saved = try #require(savedRow, "the screen going away saved the draft")
            #expect(saved.body == "Not lost")
            #expect(recorder.calls == ["\(model.draftId)|\(Self.accountId)"])
            #expect(recorder.keptAtAdmission == [true], "still kept from eviction while the closing save is admitted")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId), "given back once the save was done")
            #expect(ChatPillState.shared.session(for: model.sessionKey) !== session, "the chat's session ended")
            ChatPillState.shared.endSession(for: model.sessionKey)
        }
    }

    @Test("Leave without saving, after a refused save, leaves the chat and the close saves nothing more")
    func leaveWithoutSavingSavesNothing() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await leaveWithoutSavingSavesNothingBody() }
    }

    private func leaveWithoutSavingSavesNothingBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let recorder = QueueRecorder()
        recorder.answer = .refused
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { recorder.queue($0, $1) })
        try await withScreen(model) { screen in
            #expect(ThreadChatTests.type("Refused words", in: screen.view))
            try await Self.waitUntil { model.words == "Refused words" }
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
            try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
            let refusal = try #require(Self.alert(screen), "the refusal is shown")
            #expect(refusal.message == ChatNewDraftSave.notQueuedMessage)
            #expect(recorder.calls.count == 1, "control: Back tried once")
            #expect(screen.stage.pushed === model, "a refused save keeps the chat open")
            try Self.press("Leave without saving", on: refusal)
            try await Self.waitUntil { screen.stage.pushed == nil && !DraftSessionRegistry.shared.isActive(model.draftId) }
            #expect(screen.stage.pushed == nil, "the chat left")
            try await Self.settle()
            #expect(recorder.calls.count == 1, "the close tried no save of its own")
            #expect(!DraftSessionRegistry.shared.isActive(model.draftId))
        }
    }

    @Test("The sent email's copy arriving while the next email's card waits for its photo waits too: the card opens with the photo, and once it has closed, or Stop ended the wait, the chat is that email's thread",
          arguments: [false, true])
    func sentCopyWaitsForTheNextEmailsCard(stops: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    // A chat an earlier test closed can still answer; only this one changes its email.
                    let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    let sent = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    let changed = Self.newEmailModels().filter { !earlier.contains(ObjectIdentifier($0)) }
                    #expect(changed.count == 1, "control: only this chat went on: \(changed.count)")
                    let next = try #require(changed.first, "control: the chat went on to the next email")
                    let photo = Self.heldPhoto(Data([7]), on: next)
                    try await Self.sendAndWaitForThePhoto(next, screen)

                    let messageId = try #require(sent.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-waiting-card-\(stops)", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }
                    let question = try await Self.photoQuestion(screen)
                    #expect(!Self.isThread(screen), "the photo is asked about in the next email's own chat")
                    try Self.press("Keep waiting", on: question)
                    // Longer than the swap takes with nothing waiting (`sentCopyTurnsTheChatIntoItsThread`).
                    for _ in 0..<30 {
                        if Self.isThread(screen) { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(!Self.isThread(screen), "the swap waits while the card does")

                    if stops {
                        #expect(HostedAccessibility.activate("chatStop", in: screen.view), "Stop takes a tap")
                        try await Self.waitUntil { Self.isThread(screen) }
                        #expect(Self.isThread(screen), "with no card to come, the chat is the sent email's thread")
                        #expect(next.words == "Lunch on Friday?", "the next email keeps its words for its draft")
                        photo.release()
                        await photo.loading?.value
                        return
                    }
                    photo.release()
                    await photo.loading?.value
                    try await Self.waitUntil { Self.card(screen) != nil }
                    let card = try #require(Self.card(screen), "the card opens once the photo is in")
                    #expect(next.attachments.count == 1, "with the photo")
                    card.presentingViewController?.dismiss(animated: false)
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "with the card closed, the chat is the sent email's thread")
                }
            }
        }
    }

    /// How the card ends in `newerWordsStayAfterTheCard`.
    enum CardEnd: String, CaseIterable, CustomTestStringConvertible {
        case sent, discarded, savedAsDraft
        var testDescription: String { rawValue }
    }

    /// The thread's chat does the same (`ChatFieldWordsRuntimeTests.completionLandsOnTheSendsChat`, `newerWordsTyped`).
    @Test("Newer words typed in the panel while the card waits for its photo stay in the field, and are the next email's, after the card is sent, discarded or saved as a draft",
          arguments: CardEnd.allCases)
    func newerWordsStayAfterTheCard(_ end: CardEnd) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    try await Self.sendAndTypeNewerWords(model, screen)
                    photo.release()
                    await photo.loading?.value
                    switch end {
                    case .sent: _ = try await Self.sendTheCard(screen: screen, fixture: fixture)
                    case .discarded: try await Self.closeTheCard(answering: "Discard", screen: screen)
                    case .savedAsDraft: try await Self.closeTheCard(answering: "Save", screen: screen)
                    }
                    let next = try await Self.nextEmail(after: earlier)
                    // Past the next email's start, which once emptied the field.
                    try await Task.sleep(for: .seconds(1))
                    #expect(Self.fieldText(in: screen.view) == Self.newerWords, "the newer words stay in the field")
                    #expect(next.words == Self.newerWords, "and are the next email's, for its draft")
                }
            }
        }
    }

    /// Sends the card, has newer words in the next email's field, and lets the sent copy arrive, so the
    /// chat becomes the sent email's thread. Returns the next email.
    private func threadTakesOverNewerWords(
        _ model: ChatNewThreadModel, _ screen: Screen, _ fixture: Fixture, copyId: String
    ) async throws -> ChatNewThreadModel {
        let (sent, next) = try await Self.sendWithNewerWords(model, screen, fixture)
        try await Self.sentCopyArrives(of: sent, id: copyId, screen: screen, fixture: fixture)
        return next
    }

    /// The card is sent with `newerWords` typed meanwhile, and the chat has gone on to the next email.
    private static func sendWithNewerWords(
        _ model: ChatNewThreadModel, _ screen: Screen, _ fixture: Fixture
    ) async throws -> (sent: OutboxMessage, next: ChatNewThreadModel) {
        let earlier = Set(newEmailModels().map { ObjectIdentifier($0) })
        let photo = heldPhoto(Data([7]), on: model)
        try await sendAndTypeNewerWords(model, screen)
        photo.release()
        await photo.loading?.value
        let sent = try await sendTheCard(screen: screen, fixture: fixture)
        let next = try await nextEmail(after: earlier)
        try await waitUntil { next.words == newerWords }
        #expect(next.words == newerWords, "control: the newer words are the next email's")
        return (sent, next)
    }

    /// The sent email's copy lands in the Sent folder, and the chat becomes its thread.
    private static func sentCopyArrives(of sent: OutboxMessage, id: String, screen: Screen, fixture: Fixture) async throws {
        try await insertSentCopy(of: sent, id: id, fixture: fixture)
        try await waitUntil { isThread(screen) }
        #expect(isThread(screen), "control: the chat is the sent email's thread")
    }

    private static func insertSentCopy(of sent: OutboxMessage, id: String, fixture: Fixture) async throws {
        let messageId = try #require(sent.sentMessageId, "control: the row names its Message-ID")
        let copy = sentFolderHeader(id, rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
        try await fixture.pool.write { try copy.insert($0) }
    }

    /// Files the next email sent in the write that queues it, so its Sent copy is there from the
    /// chat's first read of that send.
    private static func fileTheNextSend(copyId: String, fixture: Fixture) async throws {
        let copy = sentFolderHeader(copyId, rfc822MessageId: "not-sent-yet@example.com")
        try await fixture.pool.write { db in
            try copy.insert(db)
            try db.execute(sql: """
                CREATE TRIGGER fileTheNextSend AFTER INSERT ON outboxMessage BEGIN
                    UPDATE messageHeader SET rfc822MessageId = trim(NEW.sentMessageId, '<>') WHERE id = '\(copy.id)';
                END
                """)
        }
    }

    private func draftIds(_ fixture: Fixture, body: String) async throws -> [String] {
        try await fixture.pool.read { db in try Draft.filter(Column("body") == body).fetchAll(db).map(\.id) }
    }

    @Test("Newer words still in the field when the chat becomes the sent email's thread are in Drafts at once, and Back makes no second draft")
    func newerWordsAreSavedWhenTheThreadTakesOver() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let before = try await fixture.pool.read { try Draft.fetchCount($0) }
                    #expect(before == 0, "control: no draft yet")
                    let next = try await threadTakesOverNewerWords(model, screen, fixture, copyId: "screen-sent-copy-newer-words")
                    var saved: Draft?
                    for _ in 0..<100 where saved == nil {
                        saved = try await row(fixture, next.draftId)
                        if saved == nil { try await Task.sleep(for: .milliseconds(100)) }
                    }
                    #expect(saved?.body == Self.newerWords, "the newer words are in Drafts, with the chat still open")
                    #expect(Self.isThread(screen), "and the chat stays")

                    #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "Back takes a tap")
                    try await Self.waitUntil { screen.stage.pushed == nil }
                    #expect(screen.stage.pushed == nil, "Back leaves")
                    try await Self.settle()
                    let holders = try await draftIds(fixture, body: Self.newerWords)
                    #expect(holders == [next.draftId], "one draft holds them, the next email's own")
                }
            }
        }
    }

    @Test("The earlier email's copy is there as the next email's card is sent, discarded or saved: the chat goes on first, then becomes the thread; nothing the card is done with is saved again, and the newer words are in one draft",
          arguments: CardEnd.allCases)
    func cardEndsBeforeTheThreadTakesOver(_ end: CardEnd) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    var earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    let first = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    let second = try await Self.nextEmail(after: earlier)
                    earlier.insert(ObjectIdentifier(second))
                    let photo = Self.heldPhoto(Data([7]), on: second)
                    try await Self.sendAndTypeNewerWords(second, screen, savedFirst: true)
                    let early = try #require(try await row(fixture, second.draftId), "control: the second email's early draft")
                    photo.release()
                    await photo.loading?.value
                    try await Self.waitUntil { Self.card(screen) != nil }
                    #expect(Self.card(screen) != nil, "control: the second email's card is up")
                    try await Self.insertSentCopy(of: first, id: "screen-sent-copy-card-end-\(end)", fixture: fixture)

                    var sentSecond: OutboxMessage?
                    switch end {
                    case .sent:
                        // Whichever send the chat has read as this card begins to close, its Sent copy is there.
                        try await Self.fileTheNextSend(copyId: "screen-sent-copy-card-end-second", fixture: fixture)
                        sentSecond = try await Self.sendTheCard(screen: screen, fixture: fixture)
                    case .discarded: try await Self.closeTheCard(answering: "Discard", screen: screen)
                    case .savedAsDraft: try await Self.closeTheCard(answering: "Save", screen: screen)
                    }
                    let third = try await Self.nextEmail(after: earlier)
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "then the chat is the sent email's thread")
                    var holders: [String] = []
                    for _ in 0..<100 where holders.isEmpty {
                        holders = try await draftIds(fixture, body: Self.newerWords)
                        if holders.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                    }
                    try await Self.settle()
                    holders = try await draftIds(fixture, body: Self.newerWords)
                    #expect(holders == [third.draftId], "one draft holds the newer words, the third email's own")

                    let secondRow = try await row(fixture, second.draftId)
                    if end == .sent {
                        #expect(secondRow == nil, "the sent email's early draft is discarded")
                    } else {
                        #expect(secondRow?.body == early.body, "the email the card is done with keeps the words it was saved with")
                        #expect(secondRow?.updatedAt == early.updatedAt, "it is not written again")
                        #expect(secondRow?.attachmentsDirName == early.attachmentsDirName, "nor gets the photo back")
                    }
                    // A sent card's own draft stays until its send leaves the outbox (`OutboxMessage.draftId`).
                    let sentDrafts = [first.draftId, sentSecond?.draftId].compactMap { $0 }
                    #expect(sentDrafts.count == (end == .sent ? 2 : 1), "control: every send names its card's draft")
                    let others = try await fixture.pool.read { try Draft.fetchAll($0) }
                        .filter { $0.id != third.draftId && $0.id != second.draftId && !sentDrafts.contains($0.id) }
                    #expect(others.count == (end == .savedAsDraft ? 1 : 0), "only the card's Save leaves a draft of its own")
                }
            }
        }
    }

    @Test("When the save of newer words is refused as the chat becomes the sent email's thread, the thread says so and stays")
    func refusedSaveShowsOnTheThread() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(refusingSaves: true) { fixture, model, screen in
                    let next = try await threadTakesOverNewerWords(model, screen, fixture, copyId: "screen-sent-copy-refused-save")
                    try await Self.waitUntil { Self.alert(screen)?.title == "This draft couldn't be saved" }
                    let refusal = try #require(Self.alert(screen), "the refusal is shown")
                    #expect(refusal.message == ChatNewDraftSave.notQueuedMessage)
                    try Self.press("Stay", on: refusal)
                    try await Self.waitUntil { Self.alert(screen) == nil }
                    #expect(Self.isThread(screen), "the chat stays the sent email's thread")
                    #expect(next.words == Self.newerWords, "and the words are kept")
                }
            }
        }
    }

    @Test("A chat that becomes the sent email's thread with nothing typed since leaves nothing in Drafts")
    func anEmptyNextEmailLeavesNoDraft() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    let sent = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    let next = try await Self.nextEmail(after: earlier)
                    try await Self.sentCopyArrives(of: sent, id: "screen-sent-copy-empty-next", screen: screen, fixture: fixture)
                    try await Self.settle()
                    let saved = try await row(fixture, next.draftId)
                    #expect(saved == nil, "an empty email is not saved")
                    #expect(Self.alert(screen) == nil, "and nothing is said")
                }
            }
        }
    }

    @Test("When the send fails, the chat stays the new email and newer words stay in its field")
    func failedSendLeavesNewerWordsInTheField() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let (sent, next) = try await Self.sendWithNewerWords(model, screen, fixture)
                    let id = sent.id
                    try await fixture.pool.write { db in
                        try db.execute(sql: "UPDATE outboxMessage SET status = ? WHERE id = ?",
                                       arguments: [OutboxStatus.failed.rawValue, id])
                    }
                    @MainActor func saysNotSent() -> Bool {
                        HostedAccessibility.labels(in: screen.view).contains { $0.contains("Not sent") }
                    }
                    try await Self.waitUntil { saysNotSent() }
                    #expect(saysNotSent(), "control: the bubble says that the email was not sent")
                    try await Self.settle()
                    #expect(!Self.isThread(screen), "the chat stays the new email")
                    #expect(Self.fieldText(in: screen.view) == Self.newerWords, "with the newer words in its field")
                    #expect(next.words == Self.newerWords, "as the next email's")
                }
            }
        }
    }

    /// Every dictation the chat starts, with no microphone and no network: once stopped, its transcript
    /// waits for `release`, then is `text`; nil, the transcription fails. The caller puts
    /// `DynamicIslandChat._makeDictation` back.
    private static func fakeDictation(
        says text: String?
    ) -> (made: PillCoverStopsDictationTests.Made, release: AsyncStream<Void>.Continuation) {
        let (transcript, release) = AsyncStream<Void>.makeStream()
        let made = PillCoverStopsDictationTests.Made()
        DynamicIslandChat._makeDictation = {
            let dictation = DictationController(
                capture: FakeCapture(),
                requestMicrophoneAccess: { true },
                isOnline: { true },
                isOptedOutOfAI: { false },
                smartDictation: { false },
                wordFrequencies: { _ in [:] },
                dictionary: { .init(words: [], learnsWords: false) },
                emailBody: { _ in nil },
                corrections: nil,
                useWords: { _ in },
                transcribe: { _, _, _ in
                    for await _ in transcript { break }
                    guard let text else { throw DictationError.invalidResponse }
                    return DictationTranscription(text: text, cleanedText: nil)
                },
                warmUp: {},
                transcriptionDeadline: .seconds(60),
                speechDetector: FakeSpeechDetector.hearing())
            made.dictations.append(dictation)
            return dictation
        }
        return (made, release)
    }

    /// A tap on the mic, which reads `label` now.
    private static func tapMic(_ label: String, _ screen: Screen) -> Bool {
        HostedAccessibility.elements(under: screen.view)
            .first { $0.accessibilityLabel == label && !$0.accessibilityTraits.contains(.notEnabled) }?
            .accessibilityActivate() ?? false
    }

    @Test("The sent email's copy arriving during a dictation waits until the dictated text is in the field, or the dictation has failed; then the chat is the thread, and the words are in one draft",
          arguments: [false, true])
    func sentCopyWaitsForTheDictation(fails: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let dictated = "and the menu"
        let (made, release) = Self.fakeDictation(says: fails ? nil : dictated)
        defer { DynamicIslandChat._makeDictation = nil }
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let (sent, next) = try await Self.sendWithNewerWords(model, screen, fixture)
                    try await Self.waitUntil { Self.tapMic("Dictate", screen) || made.anyListening }
                    try await Self.waitUntil { made.anyListening }
                    #expect(made.anyListening, "control: the mic started a dictation")
                    try await Self.insertSentCopy(of: sent, id: "screen-sent-copy-dictation-\(fails)", fixture: fixture)
                    // Longer than the swap takes with nothing waiting (`sentCopyTurnsTheChatIntoItsThread`).
                    for _ in 0..<30 {
                        if Self.isThread(screen) { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(!Self.isThread(screen), "the swap waits while the user dictates")

                    #expect(Self.tapMic("Stop dictation", screen), "the mic stops the dictation")
                    try await Task.sleep(for: .seconds(1))
                    #expect(!Self.isThread(screen), "and until the text is there")
                    release.yield(())
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "then the chat is the sent email's thread")

                    let expected = fails ? Self.newerWords : DictationController.appending(dictated, to: Self.newerWords)
                    // The sent card's own draft stays until its send leaves the outbox (`OutboxMessage.draftId`).
                    let sentDraft = try #require(sent.draftId, "control: the send names its card's draft")
                    var saved: [Draft] = []
                    for _ in 0..<100 where saved.isEmpty {
                        saved = try await fixture.pool.read { try Draft.fetchAll($0) }.filter { $0.id != sentDraft }
                        if saved.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                    }
                    try await Self.settle()
                    saved = try await fixture.pool.read { try Draft.fetchAll($0) }.filter { $0.id != sentDraft }
                    #expect(saved.map(\.id) == [next.draftId], "one draft, the next email's own")
                    #expect(saved.map(\.body) == [expected], "with the words the field held")
                }
            }
        }
    }

    /// The mic is off while the card is written or waits, so a dictation meets the next email's
    /// start only when it begins as the card leaves.
    @Test("A dictation begun as the sent card leaves adds its words once, after the newer ones, across the next email's start")
    func dictationGoesOnAcrossTheNextEmailsStart() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let dictated = "and the menu"
        let (made, release) = Self.fakeDictation(says: dictated)
        defer { DynamicIslandChat._makeDictation = nil }
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, model, screen in
                    let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                    let photo = Self.heldPhoto(Data([7]), on: model)
                    try await Self.sendAndTypeNewerWords(model, screen)
                    photo.release()
                    await photo.loading?.value
                    // The user taps the mic as soon as it takes a tap again.
                    let mic = Task { @MainActor () -> Bool in
                        while !made.anyListening, !Task.isCancelled {
                            _ = Self.tapMic("Dictate", screen)
                            try? await Task.sleep(for: .milliseconds(10))
                        }
                        return Self.newEmailModels().filter { !earlier.contains(ObjectIdentifier($0)) }.isEmpty
                    }
                    defer { mic.cancel() }
                    _ = try await Self.sendTheCard(screen: screen, fixture: fixture)
                    let next = try await Self.nextEmail(after: earlier)
                    try await Self.waitUntil { made.anyListening }
                    #expect(made.anyListening, "control: the mic started a dictation")
                    mic.cancel()
                    let beganBefore = await mic.value
                    #expect(beganBefore, "control: before the next email started")
                    try await Task.sleep(for: .seconds(1))
                    #expect(Self.fieldText(in: screen.view) == Self.newerWords, "control: nothing dictated is in yet")

                    _ = Self.tapMic("Stop dictation", screen)
                    release.yield(())
                    try await Self.waitUntil { !made.anyListening }
                    try await Self.settle()
                    let expected = DictationController.appending(dictated, to: Self.newerWords)
                    #expect(Self.fieldText(in: screen.view) == expected, "the dictated words are added once")
                    #expect(next.words == expected, "and are the next email's")
                }
            }
        }
    }

    @Test("Words typed in the panel while the assistant's own card is on its way stay in the field, and are the next email's, after that card is discarded")
    func wordsStayAfterTheAssistantsCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                let fixture = try fixture()
                defer { finish(fixture) }
                let hold = DispatchSemaphore(value: 0)
                defer { for _ in 0..<4 { hold.signal() } }
                let backend = ChatComposeRoutingTests.Backend(asksForNewEmail: true, holdsChatTurns: hold)
                ChatPillState.shared.aiService = backend.service
                defer {
                    ChatPillState.shared.aiService = .shared
                    backend.http.close()
                    AgentToolRouter.shared.resetComposeQueueForTesting()
                }
                try await withComposeTool(on: fixture) {
                    let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
                    try await withScreen(model) { screen in
                        let earlier = Set(Self.newEmailModels().map { ObjectIdentifier($0) })
                        try await ThreadChatTests.openPanel(in: screen.view)
                        #expect(ThreadChatTests.type("Write to Sam about lunch", in: screen.view), "control: the panel takes words")
                        try await Self.settle()
                        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "control: the panel's Send takes a tap")
                        try await Self.waitUntil { backend.chatTurns.count == 1 }
                        #expect(ThreadChatTests.type(Self.newerWords, in: screen.view), "control: the panel takes words again")
                        try await Self.waitUntil { model.words == Self.newerWords }
                        #expect(model.words == Self.newerWords, "control: the words typed are the field's")
                        #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel closes")
                        try await Self.waitUntil { !Self.panelOpen(screen) }

                        hold.signal()
                        try await Self.closeTheCard(answering: "Discard", screen: screen)
                        let next = try await Self.nextEmail(after: earlier)
                        try await Task.sleep(for: .seconds(1))
                        #expect(Self.fieldText(in: screen.view) == Self.newerWords, "the words stay in the field")
                        #expect(next.words == Self.newerWords, "and are the next email's, for its draft")
                    }
                }
            }
        }
    }

    private static let newerWords = "Also ask about parking"

    /// Sends from the field with a photo loading, keeps the card waiting for it, and types
    /// `newerWords` in the panel meanwhile. `savedFirst`: the email is saved before that, without its
    /// photo, as the app going to the background saves it.
    private static func sendAndTypeNewerWords(
        _ model: ChatNewThreadModel, _ screen: Screen, savedFirst: Bool = false
    ) async throws {
        try await sendAndWaitForThePhoto(model, screen)
        if savedFirst {
            let outcome = await model.saveIfNeeded(waitsForPhotos: false)
            #expect(outcome == .saved, "control: the email is saved without its photo")
        }
        try press("Keep waiting", on: await photoQuestion(screen))
        try await waitUntil { topPresented(screen) == nil }
        try await ThreadChatTests.openPanel(in: screen.view)
        #expect(ThreadChatTests.type(newerWords, in: screen.view), "control: the panel takes words")
        try await waitUntil { model.words == newerWords }
        #expect(model.words == newerWords, "control: the words typed are the field's")
        #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the panel closes")
        try await waitUntil { !panelOpen(screen) }
    }

    /// The email the chat goes on to: the one model not in `earlier`.
    private static func nextEmail(after earlier: Set<ObjectIdentifier>) async throws -> ChatNewThreadModel {
        try await waitUntil { newEmailModels().contains { !earlier.contains(ObjectIdentifier($0)) } }
        return try #require(newEmailModels().first { !earlier.contains(ObjectIdentifier($0)) },
                            "control: the chat went on to the next email")
    }

    @Test("The sent email's copy arriving while the TabMail panel is open waits for the panel to close, then the chat is that email's thread")
    func sentCopyWaitsForTheOpenPanel() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend { fixture, _, screen in
                    let row = try await Self.sendFromTheCard("Lunch on Friday?", screen: screen, fixture: fixture)
                    try await Self.waitUntil { Self.hasUndo(screen) }
                    #expect(Self.hasUndo(screen), "control: the Sending bubble shows")
                    // The user drags the field up to ask TabMail something while the email goes out
                    // (VoiceOver's equivalent of the drag opens the same panel).
                    #expect(HostedAccessibility.perform(ChatViewConfig.showChatActionName, in: screen.view), "the panel opens")
                    try await Self.waitUntil { Self.panelOpen(screen) }
                    #expect(Self.panelOpen(screen), "control: the panel is open")

                    let messageId = try #require(row.sentMessageId, "control: the row names its Message-ID")
                    let copy = Self.sentFolderHeader("screen-sent-copy-panel", rfc822MessageId: EmailFilter.normalizeMessageId(messageId))
                    try await fixture.pool.write { try copy.insert($0) }

                    // Longer than the swap takes with nothing open (`sentCopyTurnsTheChatIntoItsThread`).
                    for _ in 0..<30 {
                        if Self.isThread(screen) || !Self.panelOpen(screen) { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(!Self.isThread(screen), "the swap waits while the panel is open")
                    #expect(Self.panelOpen(screen), "the panel the user opened stays")

                    #expect(HostedAccessibility.activate("chatClose", in: screen.view), "the panel's close takes a tap")
                    try await Self.waitUntil { Self.isThread(screen) }
                    #expect(Self.isThread(screen), "with the panel closed, the chat is the sent email's thread: \(HostedAccessibility.identifiers(in: screen.view))")
                    #expect(screen.stage.pushed != nil, "control: still open")
                }
            }
        }
    }

    /// The drag up itself is pinned in the source (`ChatNewThreadTests.fieldDragWiring`): a hosted test
    /// can neither move the pan nor find it, since SwiftUI keeps a representable's recognizer out of
    /// the views' `gestureRecognizers`. Show TabMail chat is offered on the same condition as the drag.
    @Test("A new email's closed field opens the TabMail panel as a thread's does: VoiceOver's Show TabMail chat, the drag's equivalent, opens the panel and is not offered over it")
    func fieldOpensThePanel() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await fieldOpensThePanelBody() }
    }

    private func fieldOpensThePanelBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        let name = ChatViewConfig.showChatActionName
        try await withScreen(model) { screen in
            #expect(!Self.panelOpen(screen), "control: the panel starts closed")
            let closedActions = HostedAccessibility.actionNames(in: screen.view)
            #expect(closedActions.contains(name), "VoiceOver offers the drag's equivalent: \(closedActions)")

            #expect(HostedAccessibility.perform(name, in: screen.view), "the action runs")
            try await Self.waitUntil { Self.panelOpen(screen) }
            #expect(Self.panelOpen(screen), "the panel opened: \(HostedAccessibility.identifiers(in: screen.view))")
            // The closed field's element may linger through its removal animation.
            try await Self.waitUntil { !HostedAccessibility.actionNames(in: screen.view).contains(name) }
            let openActions = HostedAccessibility.actionNames(in: screen.view)
            #expect(!openActions.contains(name), "not offered over the open panel")
            #expect(screen.stage.pushed === model, "control: the chat stays")
        }
    }

    @Test("A reopened draft whose attachments cannot be read says so as the chat opens")
    func unreadableAttachmentsShownAtOpen() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await unreadableAttachmentsShownAtOpenBody() }
    }

    private func unreadableAttachmentsShownAtOpenBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let draft = try await savedDraft(fixture, body: "Lunch on Friday?", unreadableAttachment: true)
        let model = await ChatNewThreadModel.reopened(draft, account: fixture.account, queueDraftSave: { _, _ in .queued })
        #expect(model.attachmentLoadFailed, "control: the attachments could not be read")
        try await withScreen(model) { screen in
            try await Self.waitUntil { Self.alert(screen)?.title == ChatNewThreadView.attachmentLoadTitle }
            let alert = try #require(Self.alert(screen), "shown at open: \(String(describing: Self.topPresented(screen)))")
            #expect(alert.message == ChatNewThreadModel.attachmentLoadMessage)
            try Self.press("OK", on: alert)
        }
    }

    @Test("Files that cannot be read are named in Couldn't add, the readable one waits above the field, and OK clears the list so the next failure is shown alone")
    func importFailuresShown() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await importFailuresShownBody() }
    }

    private func importFailuresShownBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let model = ChatNewThreadModel(account: fixture.account, queueDraftSave: { _, _ in .queued })
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
        let readable = folder.appendingPathComponent("agenda.txt")
        let first = folder.appendingPathComponent("plan.pdf")
        let second = folder.appendingPathComponent("budget.xlsx")
        let third = folder.appendingPathComponent("photo.heic")
        struct Unreadable: Error {}
        let read: (URL) throws -> Data = { url in
            guard url == readable else { throw Unreadable() }
            return Data([1, 2, 3])
        }
        try await withScreen(model) { screen in
            model.addFiles([first, readable, second], read: read)
            try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
            let alert = try #require(Self.alert(screen), "the failures are shown: \(String(describing: Self.topPresented(screen)))")
            let named = [DraftAttachmentImport.fileFailureLabel(first), DraftAttachmentImport.fileFailureLabel(second)]
            #expect(alert.message == named.joined(separator: ", "), "both unreadable files are named, in order")
            #expect(model.attachments.map(\.data) == [Data([1, 2, 3])], "the readable file is added")
            try Self.press("OK", on: alert)
            // The alert has gone a moment before SwiftUI ends its presentation, which clears the list.
            try await Self.waitUntil { Self.alert(screen) == nil && model.failedImports.isEmpty }
            #expect(model.failedImports.isEmpty, "OK clears the failures")
            let readableLabel = AttachmentFilename.displayLabel(model.attachments.first?.filename ?? "")
            try await Self.waitUntil { Self.removeLabels(in: screen.view) == ["Remove \(readableLabel)"] }
            let waiting = Self.removeLabels(in: screen.view)
            #expect(waiting == ["Remove \(readableLabel)"], "the readable file waits above the field")
            try await Self.settle()
            model.addFiles([third], read: read)
            try await Self.waitUntil { Self.alert(screen)?.title == "Couldn't add" }
            let again = try #require(Self.alert(screen), "the next failure is shown")
            #expect(again.message == DraftAttachmentImport.fileFailureLabel(third), "only the new failure, not the cleared ones")
            try Self.press("OK", on: again)
            try await Self.waitUntil { Self.alert(screen) == nil }
            #expect(screen.stage.pushed === model, "the chat stays")
        }
    }

    // MARK: - The card of a chat inside its presenter (ADR-IOS-030 amendment 2026-12-09, ios#1861)

    @Test("A link's new email in its cover: the field's Send opens the card over the cover; while the card is up the chat's next request waits, and it opens once the card closes")
    func linkCoverChatOpensItsCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) { try await linkCoverChatOpensItsCardBody() }
        }
    }

    private func linkCoverChatOpensItsCardBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let backend = ChatComposeRoutingTests.Backend(composedSubject: "Lunch")
        ChatPillState.shared.aiService = backend.service
        let router = AgentToolRouter.shared
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            router.resetComposeQueueForTesting()
        }
        // What a contact pill or a `mailto:` link brings, opened as the list, a chat and the email
        // screen open it: their `.fullScreenCover(item:)` of `ChatNewEmailCoverView`.
        let model = ChatNewThreadModel(
            account: fixture.account, request: MailtoRequest(to: ["Maria <maria@example.com>"]),
            queueDraftSave: { _, _ in .queued })
        let cover = ChatNewEmailCover(content: .chat(model))
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let shown = Shown()
        let words = "Lunch on Friday?"
        try await withWindow(LinkCoverOpen(shown: shown, cover: cover, store: navigationStore)) { window in
            shown.open = true
            try await Self.waitUntil { Self.presented(in: window).flatMap { Self.fieldText(in: $0.view) } != nil }
            let up = try #require(Self.presented(in: window), "control: the new email's cover is up")
            #expect(router.isComposeUp, "control: the cover holds the agent's compose for every other screen")
            #expect(ThreadChatTests.type(words, in: up.view))
            try await Self.waitUntil { model.words == words }
            try await Self.settle()
            #expect(HostedAccessibility.activate("chatSend", in: up.view), "Send takes a tap")
            try await Self.waitUntil { up.presentedViewController != nil }
            let card = try #require(up.presentedViewController,
                                    "the card opens over the new email's chat: queued \(router.composeQueueDepth), presented \(router.composePresentationCount)")
            #expect(HostedAccessibility.identifiers(in: card.view).contains(ComposeView.sendButtonId),
                    "a compose: \(HostedAccessibility.identifiers(in: card.view).prefix(12))")
            #expect(backend.bodies.count == 1, "one compose edit wrote the email")

            // The card is a compose window: nothing is taken while it is up, the chat's own next
            // request included.
            let next = AgentToolRouter.ComposeRequest(
                mode: .compose, replyTo: nil, to: ["sam@example.com"], cc: [], bcc: [],
                subject: "Next", body: nil,
                origin: ComposeOrigin(sessionKey: model.sessionKey, screen: .chat, fromAccountId: fixture.account.id))
            router.enqueueCompose(next)
            var waited = true
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(100))
                waited = waited && router.composeQueueDepth == 1 && up.presentedViewController === card
            }
            #expect(waited, "the chat's next request waits while its card is up: queued \(router.composeQueueDepth)")

            // The card closed unsent: only the cover's own hold is left, and its chat takes the next.
            card.dismiss(animated: false)
            try await Self.waitUntil { up.presentedViewController != nil && up.presentedViewController !== card }
            let second = try #require(up.presentedViewController, "the chat's next request opens once its card closed: queued \(router.composeQueueDepth)")
            #expect(router.composeQueueDepth == 0, "and leaves the queue")
            second.dismiss(animated: false)
            try await Self.waitUntil { up.presentedViewController == nil }
            shown.open = false
            try await Self.waitUntil { !router.isComposeUp }
            #expect(!router.isComposeUp, "closed, the cover's hold ends")
        }
        try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(model.draftId) }
        ChatPillState.shared.endSession(for: model.sessionKey)
    }

    @Test("A mail link from outside opens its new email over one being written, once the question that one asks is answered; closed or sent, it leaves the first its words, people, account, file and draft",
          arguments: [false, true])
    func linkOverAStartedEmail(sent: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        _ = PendingMailtoStore.consume()
        defer { _ = PendingMailtoStore.consume() }
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(true) {
                try await withCardSend(bringsBack: true) { fixture, first, screen in
                    try await linkOverAStartedEmailBody(sent: sent, fixture, first, screen)
                }
            }
        }
    }

    private func linkOverAStartedEmailBody(
        sent: Bool, _ fixture: Fixture, _ first: ChatNewThreadModel, _ screen: Screen
    ) async throws {
        let people = first.people
        let account = try FolderEpochTestFixture.makeAccount(id: "the-other-account", provider: .imap, pool: fixture.pool)
        first.setAccount(account)
        first.addAttachment(Self.menu)
        #expect(ThreadChatTests.type("First words", in: screen.view), "control: the field takes words")
        try await Self.waitUntil { first.words == "First words" }

        // To nobody, its Send asks: the link waits under the question.
        first.setPeople([])
        try await Self.settle()
        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "Send takes a tap")
        try await Self.waitUntil { Self.alert(screen) != nil }
        let question = try #require(Self.alert(screen), "control: the question is up")
        PendingMailtoStore.open(MailtoRequest(to: ["Sam Park <sam@example.com>"], body: "Second words"))
        try await Self.waitPastTheReturn()
        #expect(Self.alert(screen) === question && PendingMailtoStore.isWaiting, "the link waits under the question")
        try Self.press("Cancel", on: question)
        first.setPeople(people)

        try await Self.waitUntil { Self.card(screen).flatMap { Self.fieldText(in: $0.view) } == "Second words" }
        let over = try #require(Self.card(screen), "the link's new email is up over the first")
        let second = try #require(Self.newEmailModels().first { !$0.isLeft && $0.people.map(\.address) == ["sam@example.com"] })
        #expect(second.draftId != first.draftId && second.sessionKey != first.sessionKey, "each email has its own draft")
        // A sent email's draft stays until it has gone out, and the test holds it back.
        var goingOut: String?
        if sent {
            #expect(HostedAccessibility.activate("chatSend", in: over.view), "its Send takes a tap")
            let row = try await Self.sendTheCard(screen: screen, over: over, fixture: fixture)
            #expect(row.draftId != nil && row.draftId != first.draftId)
            goingOut = row.draftId
        } else {
            #expect(ThreadChatTests.type("Second words, changed", in: over.view))
            try await Self.waitUntil { second.words == "Second words, changed" }
        }
        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: over.view), "its Back takes a tap")
        try await Self.waitUntil { Self.topPresented(screen) == nil }
        #expect(Self.topPresented(screen) == nil, "closed, the link's new email is gone")

        #expect(Self.fieldText(in: screen.view) == "First words" && first.words == "First words")
        #expect(first.people == people && first.account?.id == account.id && first.attachments == [Self.menu])
        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: screen.view), "the first email's Back takes a tap")
        try await Self.waitUntil { screen.stage.pushed == nil }
        let drafts = try await fixture.pool.read { db in try Draft.fetchAll(db) }
        let kept = try #require(drafts.first { $0.id == first.draftId }, "the first email is in Drafts")
        #expect(kept.body == "First words" && kept.accountId == account.id && kept.attachmentsDirName != nil)
        let others = drafts.filter { $0.id != first.draftId && $0.id != goingOut }.map(\.body)
        #expect(others == (sent ? [] : ["Second words, changed"]), "the link's email is a draft of its own, or sent")
    }

    @Test("With a mail link's new email open over one being written, leaving the app saves both, whether the link opened a chat or compose",
          arguments: [true, false])
    func leavingWithALinkOverAStartedEmail(linkOpensAChat: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        _ = PendingMailtoStore.consume()
        defer { _ = PendingMailtoStore.consume() }
        try await HostedAccessibility.withAutomation {
            try await Self.withChatView(linkOpensAChat) {
                try await withCardSend(bringsBack: true) { fixture, first, screen in
                    #expect(ThreadChatTests.type("First words", in: screen.view), "control: the field takes words")
                    try await Self.waitUntil { first.words == "First words" }
                    PendingMailtoStore.open(MailtoRequest(to: ["Sam Park <sam@example.com>"], body: "Second words"))
                    try await Self.waitUntil { Self.card(screen).flatMap { Self.textView(in: $0.view) } != nil }
                    let over = try #require(Self.card(screen), "the link's new email is up over the first")
                    #expect(HostedAccessibility.identifiers(in: over.view).contains(ChatNewThreadView.backId) == linkOpensAChat)
                    // Compose compares with what it opened with, recorded once it has loaded.
                    try await Task.sleep(for: .milliseconds(1000))
                    let field = try #require(Self.textView(in: over.view), "control: its field")
                    #expect(field.text == "Second words", "control: what the link brought")
                    field.becomeFirstResponder()
                    field.selectedRange = NSRange(location: field.text.utf16.count, length: 0)
                    field.insertText(" Changed.")
                    try await Self.settle()
                    let before = try await rowCount(fixture)
                    #expect(before == 0, "control: nothing is saved before the app leaves")

                    screen.stage.phase = .background
                    try await Self.waitUntil { try await rowCount(fixture) == 2 }
                    let drafts = try await fixture.pool.read { db in try Draft.fetchAll(db) }
                    #expect(drafts.first { $0.id == first.draftId }?.body == "First words", "the email below is saved")
                    let others = drafts.filter { $0.id != first.draftId }
                    #expect(others.map(\.body) == ["Second words Changed."], "the link's email is saved as a draft of its own")
                    #expect(others.first?.toArray.first?.contains("sam@example.com") == true)
                    #expect(Self.card(screen) === over && screen.stage.pushed === first, "both stay open")
                }
            }
        }
    }

    private static func textView(in view: UIView) -> UITextView? {
        (view as? UITextView).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
    }

    @Test("A reopened new email's draft, in the Drafts list's cover and pushed in a message screen's navigation: the field's Send opens the card over its chat")
    func reopenedDraftChatOpensItsCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await reopenedDraftChatOpensItsCardBody() }
    }

    private func reopenedDraftChatOpensItsCardBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let words = "Lunch on Friday?"
        let saved = try await savedThroughTheQueue(
            fixture, words: words, people: [ChatThread.Person(address: "maria@example.com", name: "Maria")])
        let backend = ChatComposeRoutingTests.Backend(composedSubject: "Lunch")
        ChatPillState.shared.aiService = backend.service
        let router = AgentToolRouter.shared
        defer {
            ChatPillState.shared.aiService = .shared
            backend.http.close()
            router.resetComposeQueueForTesting()
        }
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let shown = Shown()
        try await withRegisteredIMAP {
            try await Self.withChatView(true) {
                try await withWindow(CoverOpen(shown: shown, header: saved.header, store: navigationStore)) { window in
                    shown.open = true
                    try await Self.sendOpensTheCard(words, in: window, backend: backend, sends: 1)
                    shown.open = false
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(saved.draftId) }
                }
                try await withWindow(PushedOpen(shown: shown, header: saved.header, store: navigationStore)) { window in
                    shown.open = true
                    try await Self.sendOpensTheCard(words, in: window, backend: backend, sends: 2)
                    shown.open = false
                    try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(saved.draftId) }
                }
            }
        }
    }

    /// The reopened draft's chat is up in `window` with `words` in its field: its Send opens the
    /// card, the `sends`-th compose edit, over the chat; the card is closed unsent.
    private static func sendOpensTheCard(
        _ words: String, in window: UIWindow, backend: ChatComposeRoutingTests.Backend, sends: Int
    ) async throws {
        let router = AgentToolRouter.shared
        try await waitUntil { fieldText(in: window) == words }
        #expect(router.isComposeUp, "control: the draft's presenter holds the agent's compose for every other screen")
        try await settle()
        #expect(HostedAccessibility.activate("chatSend", in: window), "Send takes a tap")
        func card() -> UIViewController? {
            var top = window.rootViewController?.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top.flatMap { HostedAccessibility.identifiers(in: $0.view).contains(ComposeView.sendButtonId) ? $0 : nil }
        }
        try await waitUntil { card() != nil }
        let shown = try #require(card(), "the card opens over the draft's chat: queued \(router.composeQueueDepth), presented \(router.composePresentationCount)")
        #expect(backend.bodies.count == sends, "a compose edit wrote the email")
        shown.dismiss(animated: false)
        try await waitUntil { card() == nil && !ActiveAgentTracker.shared.anyWorking }
    }

    @Test("Opened from Drafts, a new email's draft reopens as its chat only with the chat view on and signed in; signed out, with the chat view off, and for a draft compose wrote, compose opens")
    func draftOpenRoutes() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await draftOpenRoutesBody() }
    }

    private func draftOpenRoutesBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let newEmail = try await savedDraft(fixture, body: "Lunch on Friday?")
        let composed = try await savedDraft(fixture, body: "Written in compose", id: "compose-draft-\(UUID().uuidString)")
        try await Self.withChatView(true) {
            let on = ChatViewConfig.opensInChat
            #expect(on, "control: the chat view is on")
            let signedIn = try await opened(newEmail, fixture, signedIn: true)
            let signedOut = try await opened(newEmail, fixture, signedIn: false)
            let other = try await opened(composed, fixture, signedIn: true)
            #expect(signedIn == .chat, "on and signed in: the draft's chat")
            #expect(signedOut == .compose, "signed out: compose, where Send works")
            #expect(other == .compose, "a draft compose wrote: compose")
        }
        try await Self.withChatView(false) {
            let on = ChatViewConfig.opensInChat
            #expect(!on, "control: the chat view is off")
            let off = try await opened(newEmail, fixture, signedIn: true)
            #expect(off == .compose, "the chat view off: compose")
        }
    }

    @Test("In Drafts, a saved new email's row reads Draft (no subject yet); tapped, its row opens the chat in the list's cover, and pushed from a message screen in that navigation; Back closes either")
    func draftsListOpensTheChat() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await draftsListOpensTheChatBody() }
    }

    private func draftsListOpensTheChatBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let saved = try await savedThroughTheQueue(fixture, words: "Lunch on Friday?")
        #expect(saved.header.subject.isEmpty, "control: a new email has no subject")
        let row = MessageRowView(message: MessageSnapshot(from: saved.header), showsRecipientInsteadOfSender: true, isDraftsFolder: true)
        try await withWindow(row) { window in
            try await Self.waitUntil { Self.reads(MessageRowView.draftWithoutSubject, in: window) }
            let reads = Self.reads(MessageRowView.draftWithoutSubject, in: window)
            #expect(reads, "the row reads \(MessageRowView.draftWithoutSubject): \(HostedAccessibility.labels(in: window).prefix(12))")
        }
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let shown = Shown()
        try await withRegisteredIMAP {
            try await Self.withChatView(true) {
                // Tapped in the Drafts list: a cover of its own, resolved from the row.
                try await withWindow(CoverOpen(shown: shown, header: saved.header, store: navigationStore)) { window in
                    shown.open = true
                    try await Self.backCloses(saved.draftId, words: "Lunch on Friday?", in: window, shown: shown)
                }
                // Opened from a message screen (search and the like): pushed in its navigation.
                try await withWindow(PushedOpen(shown: shown, header: saved.header, store: navigationStore)) { window in
                    shown.open = true
                    try await Self.backCloses(saved.draftId, words: "Lunch on Friday?", in: window, shown: shown)
                }
            }
        }
    }

    /// The draft's chat came up in `window` with `words` in its field; Back closes it and gives the
    /// draft back.
    private static func backCloses(_ draftId: String, words: String, in window: UIWindow, shown: Shown) async throws {
        try await waitUntil { fieldText(in: window) == words }
        let screen = screenShown(in: window)
        #expect(screen == .chat, "the chat opens: \(HostedAccessibility.identifiers(in: window).prefix(20))")
        #expect(fieldText(in: window) == words, "with the draft's words in the field")
        #expect(DraftSessionRegistry.shared.isActive(draftId), "open: kept from eviction")
        try await settle()
        #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: window), "Back takes a tap")
        try await waitUntil { !shown.open && !DraftSessionRegistry.shared.isActive(draftId) }
        #expect(!shown.open, "Back closes it")
        #expect(!DraftSessionRegistry.shared.isActive(draftId), "and gives the draft back")
    }

    @Test("A Drafts open still being prepared when the chat view setting changes opens as the setting was at the tap")
    func draftsOpenKeepsItsSetting() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await draftsOpenKeepsItsSettingBody() }
    }

    private func draftsOpenKeepsItsSettingBody() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let saved = try await savedThroughTheQueue(fixture, words: "Lunch on Friday?")
        let header = saved.header
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let started = Shown()
        let (held, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        try await withRegisteredIMAP {
            try await Self.withChatView(true) {
                let presenter = DraftComposePresenter(source: .header(header))
                    .environment(\.hasTabMailSession, true)
                    .environment(navigationStore)
                    .environment(\.draftOpenResolverForTesting, {
                        started.open = true
                        for await _ in held { break }
                        return try await ServerDraftComposeLoader.resolveOpenAuthority(header: header)
                    })
                try await withWindow(presenter) { window in
                    try await Self.waitUntil { started.open }
                    #expect(started.open, "control: the open is being prepared")
                    let before = Self.screenShown(in: window)
                    #expect(before == .neither, "control: nothing is open yet")
                    UserDefaults.standard.set(false, forKey: ChatViewConfig.enabledKey)
                    let off = ChatViewConfig.opensInChat
                    #expect(!off, "control: the chat view is now off")
                    release.finish()
                    var after = Opened.neither
                    try await Self.waitUntil {
                        after = Self.screenShown(in: window)
                        return after != .neither
                    }
                    #expect(after == .chat, "the open keeps the setting it started with")
                }
                try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(saved.draftId) }
            }
        }
    }

    @Test("A draft opening as its chat shows no chat until its files are read; left before that, it stays as it was (#1219)",
          arguments: [true, false])
    func chatWaitsForItsFiles(leaves: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await chatWaitsForItsFilesBody(leaves: leaves) }
    }

    private func chatWaitsForItsFilesBody(leaves: Bool) async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        let draft = try await savedDraft(fixture, body: "Lunch on Friday?", attachments: [Self.menu])
        let held = HeldDraftFileRead(dirName: try #require(draft.attachmentsDirName))
        defer { held.finish() }
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let root = DraftComposePresenter(source: .draftId(draft.id))
            .environment(\.hasTabMailSession, true)
            .environment(navigationStore)
        try await withRegisteredIMAP {
            try await Self.withChatView(true) {
                try await withWindow(root) { window in
                    try await Self.waitUntil { held.hasBegun }
                    #expect(held.hasBegun, "control: the file is being read")
                    #expect(!held.ranOnMain, "the screen waits for the draft's file")
                    try await Self.settle()
                    let during = Self.screenShown(in: window)
                    #expect(during == .neither, "a chat without its file could be sent or saved")
                    if leaves { return }
                    held.release()
                    @MainActor func showsFile() -> Bool {
                        HostedAccessibility.labels(in: window).contains { $0.contains(Self.menu.filename) }
                    }
                    try await Self.waitUntil { showsFile() }
                    #expect(Self.screenShown(in: window) == .chat && showsFile(), "the chat opens with its file")
                }
                held.release()
                try await Self.settle()
                try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(draft.id) }
            }
        }
        let after = try await row(fixture, draft.id)
        #expect(after?.body == draft.body && after?.updatedAt == draft.updatedAt, "the draft was written")
        let kept = try DraftAttachmentStorage.loadAttachments(dirName: after?.attachmentsDirName).map(\.data)
        #expect(kept == [Self.menu.data], "the draft keeps its file")
    }

    private enum Opened: Equatable { case chat, compose, neither }

    /// Whether a cover or push the test opens is up; also, as a flag, whether a held open started.
    @MainActor @Observable
    fileprivate final class Shown {
        var open = false
    }

    /// A link or a contact pill: the screen that takes it presents the new email's cover.
    private struct LinkCoverOpen: View {
        @Bindable var shown: Shown
        let cover: ChatNewEmailCover
        let store: NavigationStore

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $shown.open) {
                ChatNewEmailCoverView(cover: cover)
                    .environment(\.hasTabMailSession, true)
                    .environment(store)
            }
        }
    }

    /// The Drafts list's tap: the row's header opens in a cover of its own.
    private struct CoverOpen: View {
        @Bindable var shown: Shown
        let header: MessageHeader
        let store: NavigationStore

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $shown.open) {
                DraftComposePresenter(source: .header(header))
                    .environment(\.hasTabMailSession, true)
                    .environment(store)
            }
        }
    }

    /// A message screen's open (`MessageOpenView`): the header pushed in the screen's navigation.
    private struct PushedOpen: View {
        @Bindable var shown: Shown
        let header: MessageHeader
        let store: NavigationStore

        var body: some View {
            NavigationStack {
                Color.clear.navigationDestination(isPresented: $shown.open) {
                    DraftComposePresenter(source: .header(header), presentedAsCover: false)
                        .environment(\.hasTabMailSession, true)
                        .environment(store)
                }
            }
        }
    }

    /// Opens `draft` as the Drafts list does (`DraftComposePresenter`, a cover of its own) and tells
    /// which screen came up: the chat by its header, compose by its recipient fields. Then closes
    /// it and checks its draft is given back.
    private func opened(_ draft: Draft, _ fixture: Fixture, signedIn: Bool) async throws -> Opened {
        let navigationStore = NavigationStore()
        navigationStore.accounts = [fixture.account]
        let root = DraftComposePresenter(source: .draftId(draft.id))
            .environment(\.hasTabMailSession, signedIn)
            .environment(navigationStore)
        var result = Opened.neither
        try await withWindow(root) { window in
            try await Self.waitUntil {
                result = Self.screenShown(in: window)
                return result != .neither
            }
            if result == .neither {
                Issue.record("no screen came up for \(draft.id): \(HostedAccessibility.identifiers(in: window).prefix(20))")
            }
        }
        try await Self.waitUntil { !DraftSessionRegistry.shared.isActive(draft.id) }
        let released = !DraftSessionRegistry.shared.isActive(draft.id)
        #expect(released, "closed: \(draft.id) is given back to eviction")
        return result
    }

    /// Which screen is up in `view`: the chat by its header, compose by its recipient fields.
    private static func screenShown(in view: UIView) -> Opened {
        if names(in: view) != nil { return .chat }
        if HostedAccessibility.identifiers(in: view).contains(where: { $0.hasPrefix("recipientInput-") }) { return .compose }
        return .neither
    }

    /// Shows `root` in a window of its own, runs `body`, then takes the window down, also when
    /// `body` throws.
    private func withWindow(_ root: some View, _ body: @MainActor (UIWindow) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: AnyView(root))
        window.makeKeyAndVisible()
        func takeDown() {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        do {
            try await body(window)
        } catch {
            takeDown()
            throw error
        }
        takeDown()
    }

    /// Runs `body` with an IMAP provider for the fixture's account, never connected: the draft open
    /// checks the account's kind, and nothing here reaches a server.
    private func withRegisteredIMAP(_ body: () async throws -> Void) async throws {
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: "nobody", password: "unused",
            smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        await AccountManager.shared.registerProviderForTesting(accountId: Self.accountId, provider: provider)
        do {
            try await body()
        } catch {
            await AccountManager.shared.unregisterProviderForTesting(accountId: Self.accountId)
            throw error
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: Self.accountId)
    }

    /// A new email saved by its chat through the real queue, and the row the Drafts list shows for
    /// it (its placeholder in Drafts).
    private func savedThroughTheQueue(
        _ fixture: Fixture, words: String, people: [ChatThread.Person] = []
    ) async throws -> (draftId: String, header: MessageHeader) {
        try FolderEpochTestFixture.insertFolder(accountId: Self.accountId, path: "Drafts", role: .drafts, pool: fixture.pool)
        let model = ChatNewThreadModel(account: fixture.account)
        model.setPeople(people)
        model.words = words
        let outcome = await model.saveIfNeeded()
        #expect(outcome == .saved, "control: saved through the real queue")
        let savedRow = try await row(fixture, model.draftId)
        let saved = try #require(savedRow, "control: the draft is saved")
        let epoch = try #require(saved.instanceEpoch)
        let headerId = PendingOperation.draftPlaceholderHeaderPK(
            accountId: Self.accountId, draftsFolderPath: "Drafts", draftId: model.draftId, instanceEpoch: epoch)
        let headerRow = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: headerId) }
        let header = try #require(headerRow, "control: the Drafts list has the draft")
        ChatPillState.shared.endSession(for: model.sessionKey)
        return (model.draftId, header)
    }

    /// Runs `body` with the Chat View setting as given and AI on (the AI choice made, not opted
    /// out, the plan's gate open), then puts all of it back as it was.
    private static func withChatView(_ on: Bool, _ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let savedChat = defaults.object(forKey: ChatViewConfig.enabledKey)
        let restoreAI = AITestSetting.save()
        let gate = AIGateTestState()
        defer {
            defaults.set(savedChat, forKey: ChatViewConfig.enabledKey)
            restoreAI()
            gate.restore()
        }
        defaults.set(on, forKey: ChatViewConfig.enabledKey)
        AITestSetting.set(aiOff: false)
        AISubscriptionGate.shared.openGate()
        try await body()
    }

    // MARK: - Fixture

    private func fixture() throws -> Fixture {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let account = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .imap, pool: pool)
        return Fixture(pool: pool, directory: directory, previous: previous, account: account)
    }

    /// The fixture, its database counting the statements `statements` names.
    private func fixture(counting statements: StatementCount) throws -> Fixture {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(trace: { statements.record($0) })
        let account = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .imap, pool: pool)
        return Fixture(pool: pool, directory: directory, previous: previous, account: account)
    }

    /// How many statements the database ran that contain `marker`, on any connection.
    private final class StatementCount: Sendable {
        private let marker: String
        private let seen = Mutex(0)
        init(_ marker: String) { self.marker = marker }
        func record(_ sql: String) {
            guard sql.contains(marker) else { return }
            seen.withLock { $0 += 1 }
        }
        var count: Int { seen.withLock { $0 } }
    }

    /// A header in the account's Sent folder, as a sync or the send's optimistic copy writes it.
    private static func sentFolderHeader(_ id: String, rfc822MessageId: String) -> MessageHeader {
        var copy = MessageHeader(
            messageId: id, subject: "Lunch", from: "me@example.com", fromAddress: "me@example.com",
            to: "maria@example.com", date: Date(), snippet: "Lunch on Friday?",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: "Sent"),
            accountId: accountId, folderPath: "Sent", isInInbox: false)
        copy.rfc822MessageId = rfc822MessageId
        copy.headerComplete = true
        copy.bodyComplete = true
        copy.isRead = true
        return copy
    }

    private func finish(_ fixture: Fixture) {
        let dirs = (try? fixture.pool.read { db in try Draft.fetchAll(db).compactMap(\.attachmentsDirName) }) ?? []
        for dir in dirs { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        AppDatabase.shared.withLock { $0 = fixture.previous }
        TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory)
    }

    /// The accounts' addresses, read the way the screen reads them.
    private static func accountAddresses() async throws -> [String] {
        try await AppDatabase.dbPool.read { db in try Account.fetchAll(db) }.map(\.emailAddress)
    }

    private func row(_ fixture: Fixture, _ id: String) async throws -> Draft? {
        try await fixture.pool.read { db in try Draft.fetchOne(db, key: id) }
    }

    private func rowCount(_ fixture: Fixture) async throws -> Int {
        try await fixture.pool.read { db in try Draft.fetchCount(db) }
    }

    private static let menu = DraftAttachment(filename: "menu.pdf", mimeType: "application/pdf", data: Data([4, 5, 6]))

    /// A photo the tray can draw as a thumbnail.
    private static func photo() throws -> DraftAttachment {
        let side = CGFloat(8)
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        let data = try #require(image.pngData(), "control: the photo encodes")
        return DraftAttachment(filename: "beach.png", mimeType: "image/png", data: data)
    }

    /// A saved new email's draft to nobody yet, as the chat wrote it earlier, with `attachments`
    /// stored in their own directory; with `unreadableAttachment`, its row names an attachments
    /// directory that was never written. `id` gives another key (a draft compose wrote).
    private func savedDraft(
        _ fixture: Fixture, body: String, id: String = Draft.newEmailKey(),
        attachments: [DraftAttachment] = [], unreadableAttachment: Bool = false
    ) async throws -> Draft {
        let updatedAt = Date().addingTimeInterval(-60).timeIntervalSince1970
        var dirName: String?
        if !attachments.isEmpty {
            let name = DraftAttachmentStorage.newStagingDirName()
            try DraftAttachmentStorage.saveAttachments(attachments, dirName: name)
            dirName = name
        } else if unreadableAttachment {
            dirName = DraftAttachmentStorage.newStagingDirName()
        }
        var draft = Draft(
            id: id, accountId: Self.accountId,
            toJSON: Draft.encodeStringArray([]), ccJSON: Draft.encodeStringArray([]),
            bccJSON: Draft.encodeStringArray([]), subject: "", body: body, replyToId: nil,
            isForward: false, editHistoryJSON: nil, createdAt: updatedAt, updatedAt: updatedAt,
            serverDraftId: nil, serverPushStatus: nil, rfc822MessageId: nil,
            attachmentsDirName: dirName)
        draft.instanceEpoch = Self.generation
        let toInsert = draft
        try await fixture.pool.write { db in try toInsert.insert(db) }
        return draft
    }

    /// Shows the chat pushed as the mailbox list pushes it, waits for its header and field, runs
    /// `body`, then takes it down and waits for its close to finish, so nothing it saves reaches
    /// the database after the test's own.
    private func withScreen(
        _ model: ChatNewThreadModel, bringsBack: Bool = false, inCover: Bool = false, _ body: @MainActor (Screen) async throws -> Void
    ) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let stage = Stage()
        stage.bringsBack = bringsBack
        stage.inCover = inCover
        let navigationStore = NavigationStore()
        navigationStore.accounts = model.account.map { [$0] } ?? []
        let controller = UIHostingController(rootView: AnyView(Navigation(stage: stage, model: model, navigationStore: navigationStore)))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let screen = Screen(controller: controller, stage: stage)
        func takeDown() async {
            // The chat may have gone on to a next email, which saves as it closes too: that save must land
            // in this test's database, not in the next test's.
            let open = [model.draftId] + Self.newEmailModels().map(\.draftId)
            controller.dismiss(animated: false)
            stage.shown = false
            try? await Self.waitUntil { !open.contains { DraftSessionRegistry.shared.isActive($0) } }
            window.isHidden = true
            window.rootViewController = nil
            ChatPillState.shared.endSession(for: model.sessionKey)
        }
        do {
            try await Self.waitUntil { Self.names(in: screen.view) != nil && Self.fieldText(in: screen.view) != nil }
            #expect(Self.names(in: screen.view) != nil, "control: the chat shows its header: \(HostedAccessibility.labels(in: screen.view).prefix(12))")
            #expect(Self.fieldText(in: screen.view) != nil, "control: the chat shows its field")
            try await body(screen)
        } catch {
            await takeDown()
            throw error
        }
        await takeDown()
    }

    // MARK: - Reading the screen

    /// The header's button: "Add recipient" or the names.
    private static func names(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first { HostedAccessibility.identifier(of: $0) == ChatHeaderView.namesId }
    }

    /// What the header's names do, as VoiceOver says it: the new email's or a thread's.
    private static func namesHint(_ screen: Screen) -> String? {
        names(in: screen.view)?.accessibilityHint
    }

    /// The field's words, nil while there is no editable field.
    private static func fieldText(in view: UIView) -> String? {
        if let text = view as? UITextView, text.isEditable { return text.text }
        if let text = view as? UITextField { return text.text }
        for subview in view.subviews {
            if let found = fieldText(in: subview) { return found }
        }
        return nil
    }

    /// The sheet's heading was seen up before the field under it.
    private static func waitForField(in view: UIView) async throws {
        try await waitUntil { fieldText(in: view) != nil }
    }

    /// The editable field itself, nil while there is none.
    private static func editableField(in view: UIView) -> UIView? {
        if let text = view as? UITextView, text.isEditable { return text }
        if let text = view as? UITextField { return text }
        for subview in view.subviews {
            if let found = editableField(in: subview) { return found }
        }
        return nil
    }

    /// The elements under `view` with the identifier `id`.
    private static func elements(_ id: String, in view: UIView) -> [NSObject] {
        HostedAccessibility.elements(under: view).filter { HostedAccessibility.identifier(of: $0) == id }
    }

    /// The labels of the elements under `view` with the identifier `id`.
    private static func labels(of id: String, in view: UIView) -> [String] {
        elements(id, in: view).compactMap(\.accessibilityLabel)
    }

    /// The tray's x buttons, by their labels, in order.
    private static func removeLabels(in view: UIView) -> [String] {
        labels(of: ChatAttachmentTray.removeId, in: view)
    }

    /// The labels of the text on screen (a file's chip has its name as text; a photo's thumbnail
    /// has none).
    private static func textLabels(in view: UIView) -> [String] {
        HostedAccessibility.elements(under: view)
            .filter { $0.accessibilityTraits.contains(.staticText) }
            .compactMap(\.accessibilityLabel)
    }

    /// Whether some label under `view` reads `text`.
    private static func reads(_ text: String, in view: UIView) -> Bool {
        HostedAccessibility.labels(in: view).contains { $0.contains(text) }
    }

    /// Puts a marker in the chat's session, so its end shows as a new session after it.
    private static func markSession(_ model: ChatNewThreadModel) -> ChatPillState.Session {
        let session = ChatPillState.shared.session(for: model.sessionKey)
        session.chatMessages.append(ChatMessage(role: .user, content: "marker", timestamp: Date()))
        return session
    }

    /// The TabMail panel is open over the chat: its close button shows.
    private static func panelOpen(_ screen: Screen) -> Bool {
        HostedAccessibility.identifiers(in: screen.view).contains("chatClose")
    }

    /// What the window's root presents, nil while nothing is.
    private static func presented(in window: UIWindow) -> UIViewController? {
        window.rootViewController?.presentedViewController
    }

    private static func topPresented(_ screen: Screen) -> UIViewController? {
        var top = screen.controller.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    /// What Back asks about one photo.
    private static let photoLoadingTitle = "A photo is still loading"

    private static func alert(_ screen: Screen) -> UIAlertController? {
        topPresented(screen) as? UIAlertController
    }

    /// The compose card over the chat, never an alert.
    private static func card(_ screen: Screen) -> UIViewController? {
        let top = topPresented(screen)
        return top is UIAlertController ? nil : top
    }

    /// Types words and taps Send with a photo loading; returns once the written card waits for it.
    private static func sendAndWaitForThePhoto(_ model: ChatNewThreadModel, _ screen: Screen) async throws {
        #expect(ThreadChatTests.type("Lunch on Friday?", in: screen.view), "control: the field takes words")
        try await waitUntil { model.words == "Lunch on Friday?" }
        // Right after an earlier email's card closed, Send is off for a moment.
        try await waitUntil {
            HostedAccessibility.elements(under: screen.view).contains {
                HostedAccessibility.identifier(of: $0) == "chatSend" && !$0.accessibilityTraits.contains(.notEnabled)
            }
        }
        #expect(model.words == "Lunch on Friday?", "control: the field keeps the words")
        #expect(HostedAccessibility.activate("chatSend", in: screen.view), "the field's Send takes a tap")
        try await waitUntil { AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey) }
        #expect(AgentToolRouter.shared.holdsCompose(askedBy: model.sessionKey), "control: the card waits")
    }

    /// Whether any screen takes a compose card within `time`: it is on its way or on screen.
    private static func takesACard(for time: Duration) async -> Bool {
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            if AgentToolRouter.shared.composeAwaitingAppear || AgentToolRouter.shared.isComposeUp { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// "Couldn't add" is up alone, with the card still waiting; its OK is pressed.
    private static func pressOKOnTheFailedPhoto(_ screen: Screen) async throws {
        try await waitUntil { alert(screen)?.title == "Couldn't add" }
        let failure = try #require(alert(screen), "the failure is shown before the card")
        #expect(failure.title == "Couldn't add")
        #expect(await !takesACard(for: .milliseconds(500)), "the card waits until it is seen")
        try press("OK", on: failure)
    }

    /// The question asked before the card opens, about one photo still loading.
    private static func photoQuestion(_ screen: Screen) async throws -> UIAlertController {
        try await waitUntil { alert(screen)?.title == "A photo is still loading" }
        let question = try #require(alert(screen), "the photo is asked about")
        #expect(question.title == "A photo is still loading")
        return question
    }

    private static func presentedLabels(_ screen: Screen) -> [String] {
        guard let view = topPresented(screen)?.view else { return [] }
        return HostedAccessibility.labels(in: view)
    }

    /// The people sheet is up, not the ask: its Add someone section is shown (a grouped list may show
    /// a section heading upper-case, so it is matched ignoring case).
    private static func sheetIsUp(_ screen: Screen) -> Bool {
        alert(screen) == nil
            && presentedLabels(screen).contains { $0.caseInsensitiveCompare(ChatReplyToSheet.addSomeoneTitle) == .orderedSame }
    }

    /// Presses an alert's button as the user does: UIKit dismisses the alert, then runs that
    /// button's own handler. An alert's action views do not answer `accessibilityActivate` in a
    /// hosted test (`ChatAISummariesNoticeHostedTests.pressOK`).
    private static func press(_ title: String, on alert: UIAlertController) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try #require(alert.actions.first { $0.title == title }, "the alert has \(title): \(alert.actions.map(\.title))")
        try #require(action.responds(to: NSSelectorFromString("handler")), "UIAlertAction exposes its handler")
        let block = try #require(action.value(forKey: "handler") as AnyObject?, "\(title) has a handler")
        let handler = unsafeBitCast(block, to: Handler.self)
        alert.dismiss(animated: false) { handler(action) }
    }

    /// Polls `condition` for up to ten seconds; the caller asserts on it afterwards.
    private static func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Lets the screen apply what just changed.
    private static func settle() async throws {
        try await Task.sleep(for: .milliseconds(300))
    }
}

/// What one frame of the new email's chat shows, read from its accessibility elements.
private struct SwapFrame: Equatable, CustomStringConvertible {
    /// The new email's chat area line.
    var hint = false
    /// The new email's Sending bubble, by its Undo.
    var sending = false
    /// The new email's field.
    var newField = false
    /// The header's names.
    var header = false
    /// An email's bubble, as a thread shows it.
    var bubble = false
    /// "Sent" under a bubble: the email is the user's, on the right.
    var own = false
    /// The thread's reply field.
    var replyField = false
    /// The field's paperclip (recorded, not required: a thread shows it once its emails are read).
    var paperclip = false

    var isNewEmail: Bool { hint && sending && newField && header }
    var isThread: Bool { !hint && header && bubble && own && replyField }
    var isThreadBeforeItsHeader: Bool { !hint && !sending && !newField && !header && bubble && own && replyField }

    var description: String {
        let parts = [("hint", hint), ("sending", sending), ("newField", newField), ("header", header),
                     ("bubble", bubble), ("own", own), ("replyField", replyField), ("paperclip", paperclip)]
        return "[" + parts.filter { $0.1 }.map { $0.0 }.joined(separator: " ") + "]"
    }

    @MainActor
    init(view: UIView) {
        let elements = HostedAccessibility.elements(under: view)
        let ids = Set(elements.compactMap { HostedAccessibility.identifier(of: $0) })
        let texts = elements.filter { $0.accessibilityTraits.contains(.staticText) }.compactMap(\.accessibilityLabel)
        hint = ids.contains(ChatNewThreadView.hintId)
        sending = ids.contains(ChatUndoSendStatus.undoId)
        newField = ids.contains(ChatNewThreadView.fieldId)
        header = ids.contains(ChatHeaderView.namesId)
        bubble = ids.contains(ChatBubbleView.bubbleId) || ids.contains(ChatBubbleView.highlightedBubbleId)
        own = texts.contains("Sent")
        replyField = ids.contains(ChatThreadView.replyPillId)
        paperclip = ids.contains(ChatPaperclipButton.id)
    }
}

/// Reads the chat after every Core Animation commit between `start` and `stop`: each frame is the
/// screen as committed, laid out, so as it is drawn. A display-link tick is not: it can come
/// between SwiftUI's update and the commit that lays it out, and read a navigation bar whose new
/// title view has no size yet, while the screen still draws the header before it.
@MainActor
private final class SwapFrames {
    private let view: UIView
    private var observer: CFRunLoopObserver?
    private(set) var frames: [SwapFrame] = []

    init(view: UIView) {
        self.view = view
    }

    func start() {
        record()
        // After Core Animation's own commit observer on the same activities (its order is 2000000).
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
            true, CFIndex.max
        ) { [weak self] _, _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.record() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
        }
        observer = nil
        record()
    }

    private func record() {
        frames.append(SwapFrame(view: view))
    }

    /// The frames in order, each run of equal frames once with its length.
    var summary: String {
        var runs: [(SwapFrame, Int)] = []
        for frame in frames {
            if let last = runs.last, last.0 == frame { runs[runs.count - 1].1 += 1 } else { runs.append((frame, 1)) }
        }
        return runs.map { "\($0.0)x\($0.1)" }.joined(separator: " -> ")
    }
}
