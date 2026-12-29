/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import TabMail

/// What compose asks when an attachment takes long to load, or never lands (#2125): its words, what is
/// left out by the answer, and the real card with a photo whose loading the test holds.
@Suite("Compose asks about attachments that are still loading", .serialized, .processGlobalState)
@MainActor
struct ComposeLoadingAttachmentsTests {
    // MARK: - The words

    @Test("Photos: the question says they are loading, in the singular for one")
    func photoWords() {
        let save = ComposeLoadingQuestion(purpose: .save, loading: [.photo, .photo])
        #expect(save.title == "Photos are still loading")
        #expect(save.message == "If you save now, your draft is saved without them.")
        #expect(save.leaveOutLabel == "Save without them")
        #expect(save.stayLabel == "Stay")
        let send = ComposeLoadingQuestion(purpose: .send, loading: [.photo, .photo])
        #expect(send.title == "Photos are still loading")
        #expect(send.message == "You can keep waiting, or remove them from this email.")
        #expect(send.leaveOutLabel == "Remove them")
        #expect(send.stayLabel == "Keep waiting")

        let one = ComposeLoadingQuestion(purpose: .save, loading: [.photo])
        #expect(one.title == "A photo is still loading")
        #expect(one.message == "If you save now, your draft is saved without it.")
        #expect(one.leaveOutLabel == "Save without it")
        let sendOne = ComposeLoadingQuestion(purpose: .send, loading: [.photo])
        #expect(sendOne.message == "You can keep waiting, or remove it from this email.")
        #expect(sendOne.leaveOutLabel == "Remove it")
    }

    @Test("Leaving a new email's chat: the question asks about one photo, or about several")
    func leaveWords() {
        let one = ComposeLoadingQuestion(purpose: .leave, loading: [.photo])
        #expect([one.title, one.message, one.leaveOutLabel, one.stayLabel]
            == ["A photo is still loading", "If you leave now, your draft is saved without it.", "Leave without it", "Stay"])
        let two = ComposeLoadingQuestion(purpose: .leave, loading: [.photo, .photo])
        #expect([two.title, two.message, two.leaveOutLabel, two.stayLabel]
            == ["Photos are still loading", "If you leave now, your draft is saved without them.", "Leave without them", "Stay"])
    }

    @Test("A forwarded email's attachments are named, three at most")
    func fileWords() {
        let two: [ComposeLoadingAttachment] = [.file("report.pdf"), .file("plan.jpg")]
        let save = ComposeLoadingQuestion(purpose: .save, loading: two)
        #expect(save.title == "Attachments are still loading")
        #expect(save.message == "If you save now, your draft is saved without: report.pdf, plan.jpg.")
        let send = ComposeLoadingQuestion(purpose: .send, loading: two)
        #expect(send.message == "You can keep waiting, or remove these from this email: report.pdf, plan.jpg.")

        let one = ComposeLoadingQuestion(purpose: .send, loading: [.file("report.pdf")])
        #expect(one.title == "An attachment is still loading")
        #expect(one.message == "You can keep waiting, or remove this from this email: report.pdf.")

        func message(_ files: Int, photos: Int) -> String {
            ComposeLoadingQuestion(purpose: .save, loading: (1...files).map { .file("\($0).pdf") }
                + Array(repeating: .photo, count: photos)).message
        }
        #expect(message(3, photos: 0) == "If you save now, your draft is saved without: 1.pdf, 2.pdf, 3.pdf.")
        #expect(message(7, photos: 0) == "If you save now, your draft is saved without: 1.pdf, 2.pdf, 3.pdf and 4 more.")
        #expect(message(2, photos: 2) == "If you save now, your draft is saved without: 1.pdf, 2.pdf and 2 photos.")
        #expect(message(1, photos: 1) == "If you save now, your draft is saved without: 1.pdf and 1 photo.")
        #expect(message(5, photos: 1) == "If you save now, your draft is saved without: 1.pdf, 2.pdf, 3.pdf and 2 more, and 1 photo.")
        let unsafe = ComposeLoadingQuestion(purpose: .save, loading: [.file("../notes.txt")])
        #expect(unsafe.message == "If you save now, your draft is saved without: \(AttachmentFilename.displayLabel("../notes.txt")).")
    }

    @Test("A forwarded email that is still loading is what the question is about, alone or beside photos (#2334)")
    func originalWords() {
        func words(_ purpose: ComposeLoadingQuestion.Purpose, _ loading: [ComposeLoadingAttachment]) -> [String] {
            let question = ComposeLoadingQuestion(purpose: purpose, loading: loading)
            return [question.title, question.message, question.leaveOutLabel]
        }
        let title = "The original email is still loading"
        #expect(words(.send, [.original]) == [title, "You can keep waiting, or remove it from this email.", "Remove it"])
        #expect(words(.save, [.original]) == [title, "If you save now, your draft is saved without it.", "Save without it"])
        #expect(words(.send, [.photo, .original])
            == [title, "You can keep waiting, or remove these from this email: the original email and 1 photo.", "Remove them"])
        #expect(words(.save, [.original, .photo, .photo])
            == [title, "If you save now, your draft is saved without: the original email and 2 photos.", "Save without them"])
    }

    // MARK: - The gate

    @Test("What is left out settles at once, holds nothing up, and is no longer loading when it lands")
    func leavingOut() async {
        let gate = ComposeAttachmentCarryGate()
        let ids = gate.begin([.file("report.pdf"), .photo])
        #expect(gate.loading == [.file("report.pdf"), .photo])
        gate.complete(ids[0], succeeded: true)
        #expect(gate.loading == [.photo], "the one that landed is not named")
        let waiter = Task { await gate.waitUntilSettled() }
        await Task.yield()
        gate.leaveOutLoading()
        await waiter.value
        #expect(gate.outstanding == 0)
        #expect(!gate.isLoading(ids[1]))
        let next = gate.begin(1)
        gate.complete(ids[1], succeeded: false)
        #expect(gate.outstanding == 1 && gate.isLoading(next[0]), "a late one settles nothing else")
        #expect(!gate.hasUnacknowledgedFailure, "nor does it count as a failure")
    }

    @Test("Waiting ends when everything has settled, or after the time given")
    func settling() async {
        let gate = ComposeAttachmentCarryGate()
        #expect(await gate.settles(within: 60), "nothing is loading")
        let ids = gate.begin(1)
        #expect(await gate.settles(within: 0.1) == false)
        let waiting = Task { await gate.settles(within: 60) }
        await Task.yield()
        gate.complete(ids[0], succeeded: true)
        #expect(await waiting.value)
    }

    // MARK: - The real card

    /// A photo the test lets land, or fail, when it says so.
    private final class HeldPhoto: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((Data?, (any Error)?) -> Void)?
        private var isReleased = false
        private(set) lazy var provider: NSItemProvider = {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
                let released = self.lock.withLock {
                    if !self.isReleased { self.completion = completion }
                    return self.isReleased
                }
                if released { completion(nil, CocoaError(.fileReadUnknown)) }
                return nil
            }
            return provider
        }()
        var isAsked: Bool { lock.withLock { completion != nil } }

        func finish(_ data: Data?) {
            let completion = lock.withLock { defer { self.completion = nil }; return self.completion }
            completion?(data, data == nil ? CocoaError(.fileReadUnknown) : nil)
        }

        /// Fails it now, or as soon as it is asked for: nothing waits once the test is over.
        func release() {
            lock.withLock { isReleased = true }
            finish(nil)
        }
    }

    @MainActor @Observable
    fileprivate final class Stage {
        var isOpen = true
        var phase = ScenePhase.active
        var card: ComposeView
        init(card: ComposeView) { self.card = card }
    }

    /// The card over a plain screen, so its closing can be seen.
    private struct Host: View {
        @Bindable var stage: Stage

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $stage.isOpen) { stage.card.environment(\.scenePhase, stage.phase) }
        }
    }

    @MainActor
    private struct Card {
        let controller: UIViewController
        let stage: Stage
        let account: Account
        let pool: DatabasePool
        let photos: [HeldPhoto]
        var photo: HeldPhoto { photos[0] }

        /// The question or report over the card.
        var alert: UIAlertController? {
            var top = controller.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top as? UIAlertController
        }
        var view: UIView? { controller.presentedViewController?.view }
        func element(_ id: String) -> NSObject? {
            view.flatMap { HostedAccessibility.elements(under: $0).first { HostedAccessibility.identifier(of: $0) == id } }
        }
        var showsPhoto: Bool {
            view.map { HostedAccessibility.labels(in: $0).contains { $0.contains("photo_1") } } ?? false
        }
        func draft() async throws -> Draft? { try await pool.read { try Draft.fetchOne($0, key: ComposeLoadingAttachmentsTests.draftId) } }
        /// Types at the end of the email's text, once compose has recorded what it opened with.
        func type(_ words: String) async throws {
            try await Task.sleep(for: .milliseconds(1000))
            func find(_ view: UIView) -> UITextView? {
                (view as? UITextView).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
            }
            let field = try #require(view.flatMap(find), "control: compose's text field")
            field.becomeFirstResponder()
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
            field.insertText(words)
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    nonisolated private static let draftId = "compose-loading-attachments"

    private static func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while try await !condition(), Date() < deadline {
            let start = Date()
            try await Task.sleep(for: .milliseconds(50))
            longestTurn = max(longestTurn, Date().timeIntervalSince(start))
        }
    }

    /// What the last press met, for the text of a failure after it (ios#2307).
    private static var lastPress = (title: "", wasComingIn: false, actionRan: false)
    /// The longest a wait's 50 ms took since that press: the main thread was held up for the rest.
    private static var longestTurn: TimeInterval = 0
    private static var pressNote: String {
        "after \(lastPress.title): its action \(lastPress.actionRan ? "ran" : "did not run"), the alert was \(lastPress.wasComingIn ? "still coming in" : "up"), "
            + "a wait of 50 ms took up to \(Int(longestTurn * 1000)) ms"
    }

    /// Presses an alert's button as the user does (`ChatNewThreadScreenTests`): UIKit dismisses the
    /// alert, then runs the button's handler.
    private static func press(_ title: String, on alert: UIAlertController) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try #require(alert.actions.first { $0.title == title }, "the alert has \(title): \(alert.actions.map(\.title))")
        try #require(action.responds(to: NSSelectorFromString("handler")), "UIAlertAction exposes its handler")
        let block = try #require(action.value(forKey: "handler") as AnyObject?, "\(title) has a handler")
        let handler = unsafeBitCast(block, to: Handler.self)
        lastPress = (title, alert.isBeingPresented, false)
        longestTurn = 0
        alert.dismiss(animated: false) {
            lastPress.actionRan = true
            handler(action)
        }
    }

    /// Opens a new email's card with picked photos that are still loading; they load one after another.
    private func withCard(photos count: Int = 1, _ body: @MainActor (Card) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
            let account = try FolderEpochTestFixture.makeAccount(id: "loading-attachments", provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "Drafts", role: .drafts, pool: pool)
            let store = NavigationStore()
            store.accounts = [account]
            let photos = (0..<count).map { _ in HeldPhoto() }
            let stage = Stage(card: ComposeView(
                account: account, prefillTo: ["kim@example.com"], prefillSubject: "Photos", prefillBody: "Here they are.",
                attachmentPick: .photos(photos.map(\.provider)), prefillDraftId: Self.draftId))
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(
                rootView: Host(stage: stage).environment(store).environment(\.hasTabMailSession, true))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            @MainActor func takeDown() async {
                photos.forEach { $0.release() }
                controller.dismiss(animated: false)
                stage.isOpen = false
                try? await Task.sleep(for: .milliseconds(300))
                window.isHidden = true
                window.rootViewController = nil
                let dirs = (try? await pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
                for dir in dirs { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
                InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
            }
            let opened = Card(controller: controller, stage: stage, account: account, pool: pool, photos: photos)
            do {
                try await Self.waitUntil { opened.photo.isAsked && opened.element(ComposePreparingAttachments.id) != nil }
                #expect(opened.photo.isAsked, "control: the card asked for the photo")
                try await body(opened)
            } catch {
                await takeDown()
                throw error
            }
            await takeDown()
        }
    }

    /// Taps "Preparing attachments…" once it has become a button, and returns what it asks.
    private func askToSend(_ card: Card) async throws -> UIAlertController {
        @MainActor func isButton() -> Bool { card.element(ComposePreparingAttachments.id)?.accessibilityTraits.contains(.button) == true }
        #expect(!isButton(), "at first it only says what it is doing")
        try await Self.waitUntil { isButton() }
        #expect(isButton(), "VoiceOver reads a button")
        #expect(card.element(ComposePreparingAttachments.id)?.accessibilityLabel == "Preparing attachments…")
        #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
        try await Self.waitUntil { card.alert != nil }
        return try #require(card.alert, "it asks")
    }

    /// Close, then Save.
    private func tapSave(_ card: Card) async throws {
        let view = try #require(card.view)
        let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
        #expect(close.accessibilityActivate())
        try await Self.waitUntil { card.alert?.title == "Save Draft?" }
        try Self.press("Save", on: try #require(card.alert, "Close asks whether to save"))
    }

    /// Close, then Save, and returns what Save asks once it has waited.
    private func askToSave(_ card: Card) async throws -> UIAlertController {
        try await tapSave(card)
        try await Self.waitUntil { card.alert?.title == "A photo is still loading" }
        return try #require(card.alert, "Save asks")
    }

    @Test("Sending: Remove it brings Send back and sends nothing, and the photo doesn't join later")
    func removeBringsSendBack() async throws {
        try await withCard { card in
            let first = try await askToSend(card)
            #expect(first.title == "A photo is still loading")
            #expect(first.message == "You can keep waiting, or remove it from this email.")
            try Self.press("Keep waiting", on: first)
            try await Self.waitUntil { card.alert == nil }
            #expect(card.element(ComposePreparingAttachments.id) != nil, "it goes on loading")
            try await Task.sleep(for: .milliseconds(300))
            #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
            try await Self.waitUntil { card.alert != nil }
            try Self.press("Remove it", on: try #require(card.alert, "it asks again, \(Self.pressNote)"))
            try await Self.waitUntil { card.element(ComposeView.sendButtonId) != nil }
            #expect(card.element(ComposeView.sendButtonId) != nil, "Send is back, \(Self.pressNote)")
            card.photo.finish(Data([7]))
            try await Task.sleep(for: .milliseconds(500))
            #expect(!card.showsPhoto && card.stage.isOpen, "the photo stays out and nothing was sent")
            let queued = try await card.pool.read { try OutboxMessage.fetchCount($0) }
            #expect(queued == 0)
        }
    }

    @Test("Sending: the photo landing while the question is open closes it, and Send is back with the photo")
    func landingClosesTheSendQuestion() async throws {
        try await withCard { card in
            _ = try await askToSend(card)
            card.photo.finish(Data([7]))
            try await Self.waitUntil { card.alert == nil && card.element(ComposeView.sendButtonId) != nil && card.showsPhoto }
            #expect(card.alert == nil && card.showsPhoto)
            #expect(card.element(ComposeView.sendButtonId) != nil)
            // Only a Save goes on by itself: the email the user wants to send stays open.
            try await Task.sleep(for: .milliseconds(1000))
            let saved = try await card.draft()
            #expect(card.stage.isOpen && saved == nil, "nothing is saved and the card stays")
        }
    }

    @Test("Leaving the app while a photo loads saves the words at once and the photo once it has landed; Close still asks")
    func leavingSavesTheWordsThenThePhoto() async throws {
        try await withCard { card in
            try await card.type(" Bye.")
            card.stage.phase = .background
            try await Self.waitUntil { try await card.draft() != nil }
            let words = try #require(try await card.draft(), "the words are saved before the photo is there")
            #expect(words.body == "Here they are. Bye." && words.attachmentsDirName == nil)

            card.photo.finish(Data([7]))
            try await Self.waitUntil { try await card.draft()?.attachmentsDirName != nil }
            let dir = try #require(try await card.draft()?.attachmentsDirName, "the photo joins the draft")
            #expect(try DraftAttachmentStorage.loadAttachments(dirName: dir).count == 1)

            card.stage.phase = .active
            let view = try #require(card.view)
            let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
            #expect(close.accessibilityActivate())
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try Self.press("Discard", on: try #require(card.alert, "Close still asks"))
            try await Self.waitUntil { !card.stage.isOpen }
            let left = try await card.draft()
            #expect(!card.stage.isOpen && left == nil, "Discard removes what leaving saved")
        }
    }

    @Test("Compose taken away while a photo loads saves the words at once and the photo once it has landed")
    func takenAwaySavesTheWordsThenThePhoto() async throws {
        try await withCard { card in
            try await card.type(" Bye.")
            card.stage.isOpen = false
            try await Self.waitUntil { try await card.draft() != nil }
            let words = try #require(try await card.draft(), "the words are saved before the photo is there")
            #expect(words.body == "Here they are. Bye." && words.attachmentsDirName == nil)
            try await Self.waitUntil { card.view == nil }
            #expect(card.view == nil, "control: compose is gone")

            card.photo.finish(Data([7]))
            try await Self.waitUntil { try await card.draft()?.attachmentsDirName != nil }
            let dir = try #require(try await card.draft()?.attachmentsDirName, "the photo joins the draft")
            #expect(try DraftAttachmentStorage.loadAttachments(dirName: dir).count == 1)
        }
    }

    /// Compose goes while its photo loads, `leftFirst` after the app was left and opened again, as from a notification
    /// tapped outside the app. Then its draft is opened again.
    private func openAgain(_ card: Card, leftFirst: Bool) async throws {
        try await card.type(" Bye.")
        if leftFirst {
            card.stage.phase = .background
            try await Self.waitUntil { try await card.draft() != nil }
            card.stage.phase = .active
            try await Task.sleep(for: .milliseconds(300))
        }
        card.stage.isOpen = false
        try await Self.waitUntil { try await card.draft() != nil && card.view == nil }
        #expect(try await card.draft()?.body == "Here they are. Bye.", "control: the words are saved")
        try #require(card.view == nil, "control: compose is gone")
        card.stage.card = ComposeView(account: card.account, prefillDraftId: Self.draftId)
        card.stage.isOpen = true
        try await Self.waitUntil { card.view != nil }
    }

    /// The files saved with drafts; none before the first one, on a new phone.
    private static func fileFolders() throws -> Set<String> {
        let path = DraftAttachmentStorage.baseDir.path
        return FileManager.default.fileExists(atPath: path) ? Set(try FileManager.default.contentsOfDirectory(atPath: path)) : []
    }

    /// The photo may take minutes, and the user may have opened the draft again and written on by then.
    @Test("Compose taken away while a photo loads, its draft opened again and saved: the photo landing or failing then leaves the newer words",
          arguments: [true, false], [true, false])
    func lateFileLeavesNewerWords(lands: Bool, leftFirst: Bool) async throws {
        try await withCard { card in
            try await openAgain(card, leftFirst: leftFirst)
            try await card.type(" See you.")
            try await tapSave(card)
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(try await card.draft()?.body == "Here they are. Bye. See you.", "control: the newer words are saved")
            let folders = try Self.fileFolders()

            card.photo.finish(lands ? Data([7]) : nil)
            try await Task.sleep(for: .milliseconds(1500))
            let draft = try #require(try await card.draft())
            #expect(draft.body == "Here they are. Bye. See you.")
            #expect(draft.attachmentsDirName == nil, "the photo was never in that email")
            #expect(try Self.fileFolders() == folders, "and its bytes don't stay behind")
            let count = try await card.pool.read { try Draft.fetchCount($0) }
            #expect(count == 1)
        }
    }

    fileprivate enum End: CaseIterable { case save, discard, takenAway }

    /// Nothing was typed yet, so nothing is saved when compose goes. The email is then written in a compose opened anew,
    /// which found no draft: the photo of the first one must neither lock it out nor bring back what it ended.
    @Test("Compose taken away with nothing saved while a photo loads, and opened again: the photo landing changes nothing there",
          arguments: End.allCases, [true, false])
    fileprivate func lateFileAfterNothingWasSaved(end: End, landsFirst: Bool) async throws {
        try await withCard { card in
            card.stage.isOpen = false
            try await Self.waitUntil { card.view == nil }
            try #require(card.view == nil, "control: compose is gone")
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await card.draft() == nil, "control: nothing was saved")
            card.stage.card = ComposeView(
                account: card.account, prefillTo: ["kim@example.com"], prefillSubject: "Photos",
                prefillBody: "Here they are.", prefillDraftId: Self.draftId)
            card.stage.isOpen = true
            try await Self.waitUntil { card.view != nil }
            try await Task.sleep(for: .milliseconds(1000))
            let folders = try Self.fileFolders()
            if landsFirst {
                card.photo.finish(Data([7]))
                try await Task.sleep(for: .milliseconds(1000))
            }

            try await card.type(" Bye.")
            switch end {
            case .save:
                try await tapSave(card)
            case .discard:
                let view = try #require(card.view)
                let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
                #expect(close.accessibilityActivate())
                try await Self.waitUntil { card.alert?.title == "Save Draft?" }
                try Self.press("Discard", on: try #require(card.alert, "Close asks"))
            case .takenAway:
                card.stage.isOpen = false
            }
            try await Self.waitUntil { card.view == nil }
            #expect(card.view == nil, "it ends as the user chose")
            if end != .discard { try await Self.waitUntil { try await card.draft()?.body == "Here they are. Bye." } }
            if !landsFirst {
                card.photo.finish(Data([7]))
                try await Task.sleep(for: .milliseconds(1500))
            }

            let drafts = try await card.pool.read { try Draft.fetchAll($0) }
            #expect(drafts.map(\.body) == (end == .discard ? [] : ["Here they are. Bye."]))
            #expect(drafts.allSatisfy { $0.attachmentsDirName == nil }, "the photo was never in that email")
            #expect(try Self.fileFolders() == folders, "and its bytes don't stay behind")
        }
    }

    /// The open compose doesn't show the photo, so it must not be in the draft unseen.
    @Test("Compose taken away while a photo loads, its draft opened again and nothing written: the photo stays out")
    func lateFileStaysOutOfADraftOpenedAgain() async throws {
        try await withCard { card in
            try await openAgain(card, leftFirst: false)
            try await Task.sleep(for: .milliseconds(1000))
            let folders = try Self.fileFolders()
            card.photo.finish(Data([7]))
            try await Task.sleep(for: .milliseconds(1500))

            let view = try #require(card.view)
            let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
            #expect(close.accessibilityActivate())
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "nothing was changed here, so Close doesn't ask")
            let draft = try #require(try await card.draft())
            #expect(draft.body == "Here they are. Bye.")
            #expect(draft.attachmentsDirName == nil)
            #expect(try Self.fileFolders() == folders, "and its bytes don't stay behind")
            let count = try await card.pool.read { try Draft.fetchCount($0) }
            #expect(count == 1)
        }
    }

    /// Save gives up after a few seconds and asks, which nobody sees at home, and iOS may end the app then.
    @Test("Leaving the app while Save waits for a photo saves the words at once, whether or not the photo lands",
          arguments: [true, false])
    func leavingDuringSave(lands: Bool) async throws {
        try await withCard { card in
            try await card.type(" Bye.")
            try await tapSave(card)
            @MainActor func isSaving() throws -> Bool {
                HostedAccessibility.labels(in: try #require(card.view)).contains("Saving draft...")
            }
            try await Self.waitUntil { try isSaving() }
            #expect(try isSaving(), "control: Save is under way")
            card.stage.phase = .background
            try await Task.sleep(for: .milliseconds(1000))
            let early = try await card.draft()
            #expect(early?.body == "Here they are. Bye." && early?.attachmentsDirName == nil, "the words are in Drafts")
            #expect(card.stage.isOpen)
            let queued = try await card.pool.read { try PendingOperation.fetchAll($0).map(\.type) }
            #expect(queued == [.saveDraft], "and were iOS to end the app now, the next launch uploads them")
            if lands {
                card.stage.phase = .active
                card.photo.finish(Data([7]))
                try await Self.waitUntil { !card.stage.isOpen }
                let saved = try #require(try await card.draft(), "Save saved it")
                #expect(saved.body == "Here they are. Bye." && saved.attachmentsDirName != nil)
                let count = try await card.pool.read { try Draft.fetchCount($0) }
                #expect(count == 1, "one draft, not two")
            } else {
                try await Self.waitUntil { card.alert?.title == "A photo is still loading" }
                let asked = try #require(card.alert, "Save asks")
                let kept = try await card.draft()
                #expect(kept?.body == "Here they are. Bye.", "and the words are still there")
                card.stage.phase = .active
                try Self.press("Stay", on: asked)
                try await Self.waitUntil { card.alert == nil }
                card.photo.finish(nil)
            }
        }
    }

    @Test("Leaving the app while Save asks about the photo saves the words; the answer then saves the same draft")
    func leavingAtTheQuestion() async throws {
        try await withCard { card in
            try await card.type(" Bye.")
            let asked = try await askToSave(card)
            card.stage.phase = .background
            try await Self.waitUntil { try await card.draft() != nil }
            let kept = try #require(try await card.draft(), "the words are in Drafts while the question is open")
            #expect(kept.body == "Here they are. Bye." && kept.attachmentsDirName == nil && card.alert === asked)
            card.stage.phase = .active
            try Self.press("Save without it", on: asked)
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "the card closes")
            let saved = try await card.pool.read { try Draft.fetchAll($0) }
            #expect(saved.map(\.body) == ["Here they are. Bye."], "one draft, not two")
        }
    }

    @Test("A photo that lands after Discard brings back nothing of what leaving saved")
    func landingAfterDiscard() async throws {
        try await withCard { card in
            try await card.type(" Bye.")
            card.stage.phase = .background
            try await Self.waitUntil { try await card.draft() != nil }
            #expect(try await card.draft() != nil, "control: leaving saved the words")
            card.stage.phase = .active
            let view = try #require(card.view)
            let close = try #require(HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Close" })
            #expect(close.accessibilityActivate())
            try await Self.waitUntil { card.alert?.title == "Save Draft?" }
            try Self.press("Discard", on: try #require(card.alert, "Close asks"))
            try await Self.waitUntil { !card.stage.isOpen }
            card.photo.finish(Data([7]))
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await card.draft() == nil && !card.stage.isOpen)
        }
    }

    @Test("Saving: Stay keeps the email open and unsaved, and Save without it saves the draft without the photo")
    func saveWithoutIt() async throws {
        try await withCard { card in
            let first = try await askToSave(card)
            #expect(first.message == "If you save now, your draft is saved without it.")
            try Self.press("Stay", on: first)
            try await Self.waitUntil { card.alert == nil }
            let unsaved = try await card.draft()
            #expect(unsaved == nil && card.stage.isOpen)
            #expect(card.element(ComposePreparingAttachments.id) != nil, "it goes on loading")

            try Self.press("Save without it", on: try await askToSave(card))
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "the card closes")
            card.photo.finish(Data([7]))
            try await Task.sleep(for: .milliseconds(500))
            let saved = try #require(try await card.draft(), "the draft is saved")
            #expect(saved.body == "Here they are." && saved.attachmentsDirName == nil)
        }
    }

    @Test("Saving: the photo landing while the question is open closes it, and the draft is saved with the photo")
    func landingSavesWithEverything() async throws {
        try await withCard { card in
            _ = try await askToSave(card)
            card.photo.finish(Data([7]))
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "the save goes on by itself")
            let saved = try #require(try await card.draft(), "the draft is saved")
            #expect(saved.attachmentsDirName != nil)
        }
    }

    @Test("Saving: a photo that lands within the wait is saved with the draft, and nothing is asked")
    func landingWithinTheWaitSaves() async throws {
        try await withCard { card in
            try await tapSave(card)
            try await Task.sleep(for: .milliseconds(500))
            #expect(card.alert == nil && card.stage.isOpen, "Save waits")
            card.photo.finish(Data([7]))
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "the card closes")
            let saved = try #require(try await card.draft(), "the draft is saved")
            #expect(saved.attachmentsDirName != nil)
        }
    }

    /// The Save that goes on by itself, or after "Save without it", can fail while the question is still closing.
    @Test("Saving: when the save after the question fails, the card stays open and says so", arguments: [true, false])
    func failingSaveAfterTheQuestion(landing: Bool) async throws {
        try await withCard { card in
            let asked = try await askToSave(card)
            try await card.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER test_draft_save_fails BEFORE INSERT ON \(Draft.databaseTableName)
                    BEGIN SELECT RAISE(ABORT, 'test: draft save fails'); END
                    """)
            }
            if landing { card.photo.finish(Data([7])) } else { try Self.press("Save without it", on: asked) }
            try await Self.waitUntil { card.alert?.title == "Can't save the draft" }
            #expect(card.alert?.title == "Can't save the draft")
            try await Task.sleep(for: .seconds(1))
            #expect(card.stage.isOpen, "the email is still there")
            #expect(card.alert?.title == "Can't save the draft", "and it still says so")
            let saved = try await card.draft()
            #expect(saved == nil)
        }
    }

    @Test("A photo that failed is reported once the one still loading is left out", arguments: [true, false])
    func failedThenLeftOut(_ saving: Bool) async throws {
        try await withCard(photos: 2) { card in
            card.photos[0].finish(nil)
            try await Self.waitUntil { card.photos[1].isAsked }
            #expect(card.photos[1].isAsked, "control: the second photo loads after the first failed")
            let asked = saving ? try await askToSave(card) : try await askToSend(card)
            try Self.press(saving ? "Save without it" : "Remove it", on: asked)
            try await Self.waitUntil { card.alert?.title == "Attachments Not Added" }
            #expect(card.alert?.title == "Attachments Not Added")
            #expect(card.stage.isOpen)
            let saved = try await card.draft()
            #expect(saved == nil)
        }
    }

    /// The report waits for the answer: an alert that replaced the open question closed the whole card,
    /// and the email with it. (Save without it: `failedThenSavedWithoutIt`.)
    @Test("A photo that fails while the question is open is reported once it is answered; the card stays and nothing is saved",
          arguments: ["Stay", "Remove it", "Keep waiting"])
    func failingWhileAsked(_ answer: String) async throws {
        try await withCard { card in
            let asked = answer == "Stay" ? try await askToSave(card) : try await askToSend(card)
            card.photo.finish(nil)
            try await Task.sleep(for: .milliseconds(500))
            #expect(card.alert === asked, "the question stays")
            try Self.press(answer, on: asked)
            try await Self.waitUntil { card.alert?.title == "Attachments Not Added" }
            #expect(card.alert?.title == "Attachments Not Added")
            try await Task.sleep(for: .milliseconds(500))
            #expect(card.stage.isOpen)
            let saved = try await card.draft()
            #expect(saved == nil)
        }
    }

    /// The answer starts Save again and brings up the report, and the two can meet either way (#2298). A report nobody has
    /// read yet stops the Save: the email stays open, and the next Save saves it. A report that SwiftUI closed by itself
    /// before that counts as read, and the Save goes on. Both end in the one draft that was asked for.
    @Test("A photo that fails while Save asks: Save without it ends in one draft, with every word and without the photo")
    func failedThenSavedWithoutIt() async throws {
        try await withCard { card in
            // Without words of the user's own, Close has nothing to save once the report is read.
            try await card.type(" Bye.")
            let asked = try await askToSave(card)
            card.photo.finish(nil)
            try await Task.sleep(for: .milliseconds(500))
            #expect(card.alert === asked, "the question stays")
            try Self.press("Save without it", on: asked)
            try await Self.waitUntil { !card.stage.isOpen || (card.alert != nil && card.alert !== asked) }
            // Until it is clear whether the report stays or SwiftUI closes it.
            try await Task.sleep(for: .milliseconds(500))
            if card.stage.isOpen {
                let early = try await card.draft()
                #expect(early == nil, "the Save was stopped")
                let report = try #require(card.alert, "and the email says why")
                #expect(report.title == "Attachments Not Added")
                try Self.press("OK", on: report)
                try await Self.waitUntil { card.alert == nil }
                try await tapSave(card)
            }
            try await Self.waitUntil { !card.stage.isOpen }
            #expect(!card.stage.isOpen, "the card closes")
            let saved = try await card.pool.read { try Draft.fetchAll($0) }
            #expect(saved.map(\.body) == ["Here they are. Bye."] && saved.allSatisfy { $0.attachmentsDirName == nil })
        }
    }
}
