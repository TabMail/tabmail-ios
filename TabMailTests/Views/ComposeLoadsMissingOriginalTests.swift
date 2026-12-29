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
import WebKit
@testable import TabMail

/// INVARIANT (#2334): a reply or forward of an email whose text isn't on the phone gets that text, and a forward its
/// files, without touching what the user writes meanwhile; and when it doesn't, the screen says so, and only the screen.
///
/// Compose, its reading, the provider and the database are the app's own; the mail server is a stand-in whose answer
/// the test holds back.
@Suite("A reply or forward loads an original that isn't on the phone", .serialized, .processGlobalState, .timeLimit(.minutes(10)))
@MainActor
struct ComposeLoadsMissingOriginalTests {
    nonisolated private static let accountId = "acc-missing-original"
    nonisolated private static let originalLines = [
        "The signed contract is attached.", "Please pass it on before Friday.", "Thanks, Sam",
    ]
    nonisolated private static let originalWords = originalLines[0]
    nonisolated private static let originalPage = originalLines.map { "<p>\($0)</p>" }.joined()
    nonisolated private static let missingLine = "The original email couldn't be included."
    nonisolated private static let stillLoading = "The original email is still loading"
    nonisolated private static let files = ["contract.pdf", "plan.pdf"]

    enum Kind: String, CaseIterable, Sendable {
        case reply, forward
        var isForward: Bool { self == .forward }
        /// The line above the original.
        var mark: String { isForward ? "Forwarded message" : "wrote:" }
    }

    init() {
        PendingSendService.shared.resetUndoOwnersForTesting()
        AgentToolRouter.shared.resetComposeQueueForTesting()
    }

    // MARK: - It arrives

    @Test("The original appears below the words, which stay as typed with the cursor where it was", arguments: Kind.allCases)
    func arrivesBelowTheWords(kind: Kind) async throws {
        try await withFixture { f in
            try await f.withCompose(kind) { card in
                try await card.type("As discussed on Monday.")
                try await waitUntil { f.server.asked("text") == 1 }
                #expect(f.server.asked("text") == 1, "control: its text was asked for")
                let field = try #require(card.field)
                field.selectedRange = NSRange(location: 3, length: 0)
                #expect(!card.shows(kind.mark) && !card.shows(Self.missingLine), "nothing is said while it loads")
                f.server.release("text")
                try await waitUntil { card.shows(kind.mark) }
                #expect(card.shows(kind.mark), "\(card.texts)")
                #expect(try await card.originalOnScreen() == Self.originalLines, "its text stands there, not only the line above it")
                #expect(!card.shows(Self.missingLine))
                #expect(card.field?.text == "As discussed on Monday." && card.field?.selectedRange == NSRange(location: 3, length: 0))
                f.server.release("file")
                let sent = try await card.send()
                Self.expectOnceBelow("As discussed on Monday.", in: sent.body)
            }
        }
    }

    @Test("A forward carries the files that become known only with the text, and can't be sent before it has them")
    func forwardCarriesTheFiles() async throws {
        try await withFixture { f in
            try await f.withCompose(.forward) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                #expect(!card.canSend && card.element(ComposePreparingAttachments.id) != nil, "Send waits for the original")
                f.server.release("text")
                // Whenever Send is free, the files are in: looked at often, across both waits.
                var freeTooEarly = false
                try await waitUntil {
                    if card.canSend { freeTooEarly = true }
                    return f.server.asked("file") == Self.files.count
                }
                #expect(f.server.asked("file") == Self.files.count, "control: both files were asked for")
                try await Task.sleep(for: .milliseconds(300))
                #expect(!freeTooEarly && !card.canSend, "Send waits for the files too")
                f.server.release("file")
                try await waitUntil { card.canSend }
                #expect(Self.files.allSatisfy(card.shows), "\(card.texts)")
                let sent = try await card.send()
                let carried = try sent.loadAttachments()
                #expect(carried.map(\.filename).sorted() == Self.files)
                #expect(carried.allSatisfy { $0.data == Data("file".utf8) })
                Self.expectOnceBelow("", in: sent.body)
            }
        }
    }

    @Test("A reply can be sent at once; the original stays out of what has gone, and nothing changes afterwards")
    func replyDoesNotWait() async throws {
        try await withFixture { f in
            try await f.withCompose(.reply) { card in
                try await card.type("Thanks!")
                #expect(card.canSend, "a reply doesn't wait")
                let sent = try await card.send()
                #expect(!sent.body.contains(Self.originalWords) && !sent.body.contains(Self.missingLine))
                f.server.release("text")
                try await waitUntil { try await f.originalIsStored() }
                try await Task.sleep(for: .milliseconds(500))
                let rows = try await f.pool.read { try OutboxMessage.fetchAll($0) }
                #expect(rows.map(\.body) == [sent.body], "one email, as it was sent")
            }
        }
    }

    @Test("The assistant's reply taken over while the original loads: the original stands below it, once")
    func assistantsWords() async throws {
        try await withFixture { f in
            let written = ReplyResult(body: "The assistant's reply.", textMessage: nil)
            try await f.withCompose(.reply, suggestion: written) { card in
                try await waitUntil { f.server.asked("text") == 1 && card.shows("Use Suggestion") }
                #expect(HostedAccessibility.activate(labelled: "Use Suggestion", in: try #require(card.view)), "control: taken over")
                try await waitUntil { card.field?.text == written.body }
                #expect(card.field?.text == written.body, "control: the assistant's words are the email")
                f.server.release("text")
                try await waitUntil { card.shows(Kind.reply.mark) }
                #expect(card.field?.text == written.body)
                #expect(try await card.originalOnScreen() == Self.originalLines)
                Self.expectOnceBelow(written.body, in: try await card.send().body)
            }
        }
    }

    @Test("A saved reply or forward opened again gets the original's text; the files stay as they were saved", arguments: Kind.allCases)
    func savedDraft(kind: Kind) async throws {
        try await withFixture { f in
            let draft = try await f.insertDraft(kind, body: "Written yesterday.")
            f.server.release("text")
            f.server.release("file")
            try await f.withCompose(kind, savedDraft: draft.id) { card in
                try await waitUntil { card.shows(kind.mark) }
                #expect(card.shows(kind.mark) && card.field?.text == "Written yesterday.", "\(card.texts)")
                #expect(try await card.originalOnScreen() == Self.originalLines)
                try await Task.sleep(for: .milliseconds(300))
                #expect(f.server.asked("file") == 0 && !Self.files.contains(where: card.shows))
                Self.expectOnceBelow("Written yesterday.", in: try await card.send().body)
            }
        }
    }

    @Test("A saved forward opened again can't be sent before its text is there")
    func savedForwardWaits() async throws {
        try await withFixture { f in
            let draft = try await f.insertDraft(.forward, body: "Written yesterday.")
            try await f.withCompose(.forward, savedDraft: draft.id) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                try await Task.sleep(for: .milliseconds(300))
                #expect(!card.canSend && card.element(ComposePreparingAttachments.id) != nil, "Send waits for the original")
                f.server.release("text")
                Self.expectOnceBelow("Written yesterday.", in: try await card.send().body)
            }
        }
    }

    /// A forward that is closed while its original loads.
    enum Closed: String, CaseIterable, Sendable { case savedAndUntouched, savedAndChanged, new }

    @Test("Close while the original loads: a saved forward nobody changed closes and stays; a change or a new one asks",
          arguments: Closed.allCases)
    func closedWhileItLoads(it: Closed) async throws {
        try await withFixture { f in
            // Not uploaded yet: Discard would delete it.
            let saved = it == .new ? nil : try await f.insertDraft(.forward, body: "Written yesterday.")
            try await f.withCompose(.forward, savedDraft: saved?.id) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                #expect(f.server.asked("text") == 1 && !card.canSend, "control: the original is loading")
                if it == .savedAndChanged { try await card.type("And today.") }
                try card.tapClose()
                try await waitUntil { card.isClosed || card.alert != nil }
                #expect(card.alert?.title == (it == .savedAndUntouched ? nil : "Save Draft?"))
                #expect(card.isClosed == (it == .savedAndUntouched))
                #expect(try await f.drafts().map(\.body) == (saved.map { [$0.body] } ?? []))
                // A compose that is left without an answer saves itself, into the next case's drafts.
                if let ask = card.alert {
                    try SameAccountSignInTests.press("Discard", on: ask)
                    try await waitUntil { card.isClosed }
                }
            }
        }
    }

    @Test("An original that has only files: a forward carries them, and nothing is called missing")
    func onlyFiles() async throws {
        try await withFixture(page: "") { f in
            f.server.release("text")
            f.server.release("file")
            try await f.withCompose(.forward) { card in
                try await card.type("For you.")
                try await waitUntil { card.canSend && Self.files.allSatisfy(card.shows) }
                #expect(Self.files.allSatisfy(card.shows) && !card.shows(Self.missingLine), "\(card.texts)")
                let carried = try (try await card.send()).loadAttachments()
                #expect(carried.map(\.filename).sorted() == Self.files)
            }
        }
    }

    @Test("An original on the phone that has only files: each is carried once, those inside an attached email with that email")
    func onlyFilesOnThePhone() async throws {
        try await withFixture { f in
            var stored = MessageBody(contentKey: ContentKey(rawValue: f.email.id), htmlContent: nil)
            stored.attachmentsJSON = String(bytes: try JSONEncoder().encode([
                AttachmentInfo(filename: "contract.pdf", contentType: "application/pdf", section: "a0", size: 4, encoding: nil),
                AttachmentInfo(filename: "older.eml", contentType: "message/rfc822", section: "a1", size: 4, encoding: nil),
                AttachmentInfo(
                    filename: "inside.pdf", contentType: "application/pdf", section: "a0", size: 4, encoding: nil, parentEmlSection: "a1"),
            ]), encoding: .utf8)
            let body = stored
            try await f.pool.write { try body.insert($0) }
            f.server.release("file")
            try await f.withCompose(.forward) { card in
                try await card.type("For you.")
                try await waitUntil { card.canSend && card.shows("older.eml") }
                #expect(!card.shows(Self.missingLine) && f.server.asked("text") == 0)
                let carried = try (try await card.send()).loadAttachments()
                #expect(carried.map(\.filename).sorted() == ["contract.pdf", "older.eml"])
            }
        }
    }

    @Test("A load that fails while the text is stored another way: the original stands there, not the line")
    func storedMeanwhile() async throws {
        try await withFixture { f in
            f.server.answers(false)
            try await f.withCompose(.reply) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                try await f.storeText()
                f.server.release("text")
                try await waitUntil { card.shows(Kind.reply.mark) || card.shows(Self.missingLine) }
                #expect(card.shows(Kind.reply.mark) && !card.shows(Self.missingLine), "\(card.texts)")
            }
        }
    }

    // MARK: - Leaving while it loads

    @Test("The app left, or compose taken away, while the original loads: the words are saved at once, its files once they are in",
          arguments: ["left", "taken away"])
    func leavingWhileItLoads(how: String) async throws {
        try await withFixture { f in
            try await f.withCompose(.forward) { card in
                try await card.type("For you.")
                try await waitUntil { f.server.asked("text") == 1 }
                if how == "left" { card.stage.phase = .background } else { card.stage.isOpen = false }
                try await waitUntil { try await !f.drafts().isEmpty }
                let words = try #require(try await f.drafts().first, "the words are saved before the original is there")
                #expect(words.body == "For you." && words.attachmentsDirName == nil)
                f.server.release("text")
                try await waitUntil { f.server.asked("file") == Self.files.count }
                #expect(f.server.asked("file") == Self.files.count, "control: both files were asked for")
                f.server.release("file")
                try await waitUntil { try await f.drafts().first?.attachmentsDirName != nil }
                let saved = try await f.drafts()
                #expect(saved.map(\.body) == ["For you."])
                let folder = try #require(saved.first?.attachmentsDirName, "the files join the draft")
                #expect(try DraftAttachmentStorage.loadAttachments(dirName: folder).map(\.filename).sorted() == Self.files)
            }
        }
    }

    // MARK: - It doesn't

    @Test("An account that can't be connected is tried three times, as for an opened email, and then the screen says so")
    func unreachableAccount() async throws {
        let tries = Tries()
        // An id of its own: an account that was removed stays so while the app runs.
        try await withFixture(account: "acc-missing-original-removed", tries: tries) { f in
            await AccountManager.shared.disconnectAccount(f.account, deletingCredentials: [])
            try await f.withCompose(.reply) { card in
                try await waitUntil { card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine), "\(card.texts)")
                #expect(tries.count == 3)
            }
        }
    }

    @Test("A file that can't be added while the original loads is reported once the load has ended, and then Send is free")
    func failedPickIsReported() async throws {
        try await withFixture { f in
            f.server.answers(false)
            let gone = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
            try await f.withCompose(.forward, pick: .files([gone])) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                try await Task.sleep(for: .milliseconds(500))
                #expect(card.alert == nil && !card.canSend, "nothing is reported while the original loads")
                f.server.release("text")
                try await waitUntil { card.alert != nil }
                let report = try #require(card.alert, "the file that failed is reported")
                #expect(report.title == "Attachments Not Added")
                try SameAccountSignInTests.press("OK", on: report)
                try await waitUntil { card.canSend }
                #expect(card.canSend && card.shows(Self.missingLine), "\(card.texts)")
            }
        }
    }

    @Test("A text that doesn't come: the screen says so, once the load has ended, and only the screen", arguments: Kind.allCases)
    func doesNotCome(kind: Kind) async throws {
        try await withFixture { f in
            f.server.answers(false)
            try await f.withCompose(kind) { card in
                try await card.type("As discussed.")
                try await waitUntil { f.server.asked("text") == 1 }
                try await Task.sleep(for: .milliseconds(500))
                #expect(!card.shows(Self.missingLine), "nothing is said while it loads")
                f.server.release("text")
                try await waitUntil { card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine), "\(card.texts)")
                #expect(!card.shows(kind.mark) && card.alert == nil && card.field?.text == "As discussed.")
                #expect(f.server.asked("text") == 1, "the account answered: it is asked once")
                try await waitUntil { card.canSend }
                #expect(card.canSend, "the email can be sent without it")
                let sent = try await card.send()
                #expect(sent.body.contains("As discussed.") && !sent.body.contains("couldn't be included"))
            }
        }
    }

    @Test("A text that doesn't come leaves nothing in a saved draft either", arguments: Kind.allCases)
    func draftWithoutTheLine(kind: Kind) async throws {
        try await withFixture { f in
            f.server.answers(false)
            f.server.release("text")
            try await f.withCompose(kind) { card in
                try await card.type("As discussed.")
                try await waitUntil { card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine), "control: the line is there")
                try await card.close("Save")
            }
            #expect(try await f.drafts().map(\.body) == ["As discussed."])
        }
    }

    @Test("An original that can't be told from another copy is said to be missing at once, and nothing is asked for", arguments: Kind.allCases)
    func severalCopies(kind: Kind) async throws {
        // With a number for its id, the email is looked up by its Message-ID once its row is gone.
        try await withFixture(id: "101", onServer: "102") { f in
            try await f.move(to: [("102", "INBOX"), ("103", "Archive")])
            f.server.release("text")
            try await f.withCompose(kind) { card in
                try await waitUntil { card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine), "\(card.texts)")
                #expect(!card.shows(kind.mark) && card.canSend)
                #expect(f.server.requests == 0)
            }
        }
    }

    @Test("Moved since it was opened, with one copy left: that copy is loaded", arguments: Kind.allCases)
    func oneCopyElsewhere(kind: Kind) async throws {
        try await withFixture(id: "101", onServer: "102") { f in
            try await f.move(to: [("102", "Archive")])
            f.server.release("text")
            f.server.release("file")
            try await f.withCompose(kind) { card in
                try await waitUntil { card.shows(kind.mark) || card.shows(Self.missingLine) }
                #expect(card.shows(kind.mark) && !card.shows(Self.missingLine), "\(card.texts)")
                #expect(f.server.asked("text") == 1, "the copy's own address was asked")
            }
        }
    }

    @Test("Another email in its place when the load ends: its text and files stay out", arguments: Kind.allCases)
    func anotherEmailInItsPlace(kind: Kind) async throws {
        try await withFixture { f in
            try await f.withCompose(kind) { card in
                try await waitUntil { f.server.asked("text") == 1 }
                var other = Self.header("other", folder: "INBOX")
                other.rfc822MessageId = "other@example.com"
                let replacement = other
                let info = [AttachmentInfo(filename: Self.files[0], contentType: "application/pdf", section: "a0", size: 4, encoding: nil)]
                let list = String(bytes: try JSONEncoder().encode(info), encoding: .utf8)
                try await f.pool.write { db in
                    try db.execute(
                        sql: "UPDATE messageHeader SET messageId = ?, rfc822MessageId = ?, subject = 'Other' WHERE id = ?",
                        arguments: [replacement.messageId, replacement.rfc822MessageId, f.email.id])
                    var body = MessageBody(contentKey: ContentKey(rawValue: f.email.id), htmlContent: "<p>Somebody else's words</p>")
                    body.attachmentsJSON = list
                    try body.insert(db)
                }
                f.server.release("text")
                f.server.release("file")
                try await waitUntil { card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine), "\(card.texts)")
                try await waitUntil { card.canSend }
                let sent = try await card.send()
                #expect(!sent.body.contains("Somebody else's words") && sent.attachmentsDirName == nil)
                #expect(f.server.asked("file") == 0)
            }
        }
    }

    // MARK: - The user decides first

    @Test("Left out of a forward: Send is back, the line says it, and the answer changes nothing")
    func leftOut() async throws {
        try await withFixture { f in
            try await f.withCompose(.forward) { card in
                try await waitUntil { card.element(ComposePreparingAttachments.id)?.accessibilityTraits.contains(.button) == true }
                #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
                try await waitUntil { card.alert != nil }
                let ask = try #require(card.alert, "it asks")
                #expect(ask.title == Self.stillLoading)
                #expect(ask.message == "You can keep waiting, or remove it from this email.")
                try SameAccountSignInTests.press("Remove it", on: ask)
                try await waitUntil { card.canSend && card.shows(Self.missingLine) }
                #expect(card.canSend && card.shows(Self.missingLine), "\(card.texts)")
                f.server.release("text")
                f.server.release("file")
                try await waitUntil { try await f.originalIsStored() }
                try await Task.sleep(for: .milliseconds(500))
                #expect(card.shows(Self.missingLine) && !card.shows(Kind.forward.mark), "it no longer joins")
                #expect(f.server.asked("file") == 0)
            }
        }
    }

    @Test("Left out after its text has landed behind the question: nothing of the original goes out, and the line says it")
    func leftOutOnceItsTextIsThere() async throws {
        try await withFixture { f in
            try await f.withCompose(.forward) { card in
                try await card.type("For you.")
                try await waitUntil { card.element(ComposePreparingAttachments.id)?.accessibilityTraits.contains(.button) == true }
                #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
                try await waitUntil { card.alert != nil }
                let ask = try #require(card.alert, "it asks")
                #expect(ask.title == Self.stillLoading)
                f.server.release("text")
                try await waitUntil { f.server.asked("file") == Self.files.count }
                #expect(f.server.asked("file") == Self.files.count, "control: the text has landed, its files load")
                #expect(card.alert === ask, "control: the question is still open")
                try SameAccountSignInTests.press("Remove it", on: ask)
                try await waitUntil { card.canSend && card.shows(Self.missingLine) }
                #expect(card.shows(Self.missingLine) && !card.shows(Kind.forward.mark), "\(card.texts)")
                f.server.release("file")
                let sent = try await card.send()
                #expect(sent.body.contains("For you.") && !sent.body.contains(Self.originalWords))
                #expect(sent.attachmentsDirName == nil)
            }
        }
    }

    @Test("Only its files left out of a forward: the text stays, and nothing is called missing")
    func filesLeftOut() async throws {
        try await withFixture { f in
            f.server.release("text")
            try await f.withCompose(.forward) { card in
                try await waitUntil { f.server.asked("file") == Self.files.count }
                try await waitUntil { card.element(ComposePreparingAttachments.id)?.accessibilityTraits.contains(.button) == true }
                #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
                try await waitUntil { card.alert != nil }
                let ask = try #require(card.alert, "it asks")
                #expect(ask.title == "Attachments are still loading")
                try SameAccountSignInTests.press("Remove them", on: ask)
                try await waitUntil { card.canSend }
                #expect(card.shows(Kind.forward.mark) && !card.shows(Self.missingLine), "\(card.texts)")
                f.server.release("file")
                let sent = try await card.send()
                Self.expectOnceBelow("", in: sent.body)
                #expect(sent.attachmentsDirName == nil)
            }
        }
    }

    @Test("A photo left out of a reply doesn't stop the original, and nothing is called missing")
    func photoLeftOut() async throws {
        try await withFixture { f in
            let photo = NSItemProvider()
            photo.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { _ in nil }   // never lands
            try await f.withCompose(.reply, pick: .photos([photo])) { card in
                try await waitUntil { card.element(ComposePreparingAttachments.id)?.accessibilityTraits.contains(.button) == true }
                #expect(HostedAccessibility.activate(ComposePreparingAttachments.id, in: try #require(card.view)))
                try await waitUntil { card.alert != nil }
                let ask = try #require(card.alert, "it asks")
                #expect(ask.title == "A photo is still loading")
                try SameAccountSignInTests.press("Remove it", on: ask)
                try await waitUntil { card.canSend }
                #expect(card.canSend && !card.shows(Self.missingLine), "\(card.texts)")
                f.server.release("text")
                try await waitUntil { card.shows(Kind.reply.mark) }
                #expect(card.shows(Kind.reply.mark) && !card.shows(Self.missingLine), "\(card.texts)")
            }
        }
    }

    @Test("Saved without it: the draft holds the words, and the answer changes nothing")
    func savedWithoutIt() async throws {
        try await withFixture { f in
            try await f.withCompose(.forward) { card in
                try await card.type("For you.")
                try await card.askToClose("Save")
                try await waitUntil { card.alert?.title == Self.stillLoading }
                let ask = try #require(card.alert, "Save asks")
                #expect(ask.title == Self.stillLoading)
                #expect(ask.message == "If you save now, your draft is saved without it.")
                try SameAccountSignInTests.press("Save without it", on: ask)
                try await waitUntil { card.isClosed }
                #expect(card.isClosed)
                let saved = try await f.drafts()
                #expect(saved.map(\.body) == ["For you."] && saved.first?.attachmentsDirName == nil)
                f.server.release("text")
                f.server.release("file")
                try await waitUntil { try await f.originalIsStored() }
                try await Task.sleep(for: .milliseconds(500))
                let after = try await f.drafts()
                #expect(after.map(\.updatedAt) == saved.map(\.updatedAt) && after.first?.attachmentsDirName == nil)
                #expect(f.server.asked("file") == 0)
            }
        }
    }

    @Test("Discarded while the original loads: no draft comes back, and no file is asked for", arguments: Kind.allCases)
    func discarded(kind: Kind) async throws {
        try await withFixture { f in
            try await f.withCompose(kind) { card in
                try await card.type("Never mind.")
                try await card.close("Discard")
                f.server.release("text")
                f.server.release("file")
                try await waitUntil { try await f.originalIsStored() }
                try await Task.sleep(for: .milliseconds(500))
                let drafts = try await f.drafts()
                #expect(drafts.isEmpty && f.server.asked("file") == 0)
            }
        }
    }

    // MARK: - Nothing to load

    @Test("An original on the phone stands there from the start, and nothing is asked for", arguments: Kind.allCases)
    func onThePhone(kind: Kind) async throws {
        try await withFixture { f in
            try await f.storeText()
            try await f.withCompose(kind) { card in
                try await waitUntil { card.shows(kind.mark) }
                #expect(card.shows(kind.mark) && !card.shows(Self.missingLine) && card.canSend)
                #expect(try await card.originalOnScreen() == Self.originalLines)
                #expect(f.server.requests == 0)
            }
        }
    }

    @Test("The words of an email the original carries don't go out with it: nobody saw them there", arguments: Kind.allCases)
    func carriedEmailStaysOut(kind: Kind) async throws {
        try await withFixture { f in
            try await f.storeText(attached: "Words of the attached email.")
            try await f.withCompose(kind) { card in
                try await card.type("For you.")
                try await waitUntil { card.shows(kind.mark) }
                let sent = try await card.send()
                Self.expectOnceBelow("For you.", in: sent.body)
                #expect(!sent.body.contains("Words of the attached email."))
            }
        }
    }

    /// The email sent has `words`, then all of the original, once.
    private static func expectOnceBelow(_ words: String, in body: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let parts = body.components(separatedBy: originalWords)
        #expect(parts.count == 2, "the original is in the email once", sourceLocation: sourceLocation)
        #expect(originalLines.allSatisfy { parts.count == 2 && (originalWords + parts[1]).contains($0) }, "all its lines", sourceLocation: sourceLocation)
        #expect(words.isEmpty || parts.first?.contains(words) == true, "below the words", sourceLocation: sourceLocation)
        #expect(!body.contains(missingLine), sourceLocation: sourceLocation)
    }

    // MARK: - The mail server

    /// Answers for the email's text and its files only once the test releases them.
    private final class Server: Sendable {
        private struct State {
            var released: Set<String> = [], asked: [String: Int] = [:], answered = 0, answers = true
        }
        private let state = Mutex(State())
        let http = FakeHTTP.Scenario()

        init(files: [String], page: String, id: String) {
            let listed = files.enumerated().map { index, name in
                "{\"@odata.type\":\"#microsoft.graph.fileAttachment\",\"id\":\"a\(index)\",\"name\":\"\(name)\","
                    + "\"contentType\":\"application/pdf\",\"size\":4,\"isInline\":false}"
            }.joined(separator: ",")
            let email = "{\"id\":\"\(id)\",\"subject\":\"Contract\",\"from\":{\"emailAddress\":{\"name\":\"Sam\",\"address\":\"sam@example.com\"}},"
                + "\"toRecipients\":[{\"emailAddress\":{\"address\":\"user@example.com\"}}],\"receivedDateTime\":\"2020-10-02T01:50:00Z\","
                + "\"isRead\":true,\"hasAttachments\":true,\"parentFolderId\":\"inbox-id\","
                + "\"body\":{\"contentType\":\"html\",\"content\":\"\(page)\"}}"
            let bytes = Data("file".utf8).base64EncodedString()
            for index in files.indices {
                http.register(path: "/messages/\(id)/attachments/a\(index)", method: "GET") { [self] _ in
                    held("file") { .json(raw: "{\"id\":\"a\(index)\",\"contentBytes\":\"\(bytes)\"}") }
                }
            }
            http.register(path: "/messages/\(id)/attachments?", response: .json(raw: "{\"value\":[\(listed)]}"))
            http.register(path: "/messages/\(id)?", method: "GET") { [self] _ in
                held("text") { [self] in
                    state.withLock { $0.answers } ? .json(raw: email)
                        : .json(raw: "{\"error\":{\"code\":\"ErrorInternalServerError\",\"message\":\"x\"}}", statusCode: 400)
                }
            }
        }

        private func held(_ what: String, _ answer: @escaping @Sendable () -> FakeHTTP.CannedResponse) -> FakeHTTP.CannedResponse {
            state.withLock { $0.asked[what, default: 0] += 1 }
            return .parked { [self] in
                let deadline = Date().addingTimeInterval(60)
                while !state.withLock({ $0.released.contains(what) }), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                state.withLock { $0.answered += 1 }
                return answer()
            }
        }

        func release(_ what: String) { state.withLock { _ = $0.released.insert(what) } }
        func answers(_ it: Bool) { state.withLock { $0.answers = it } }
        func asked(_ what: String) -> Int { state.withLock { $0.asked[what] ?? 0 } }
        var requests: Int { http.recordedCalls().count }

        /// Answers all that is asked, until nothing more is, and closes: a load that goes on after that ends the test process.
        func finish() async {
            release("text")
            release("file")
            var before = -1
            for _ in 0..<100 {
                let now = requests
                if now == before, state.withLock({ $0.answered == $0.asked.values.reduce(0, +) }) { break }
                before = now
                try? await Task.sleep(for: .milliseconds(100))
            }
            http.close()
        }
    }

    // MARK: - The email

    /// How often a load looked for the stored text: once per try.
    private final class Tries: Sendable {
        private let seen = Mutex(0)
        var count: Int { seen.withLock { $0 } }
        func see(_ sql: String) {
            if sql.contains("htmlCachedAt IS NOT NULL FROM messageHeader") { seen.withLock { $0 += 1 } }
        }
    }

    nonisolated private static func header(_ messageId: String, folder: String, accountId: String = Self.accountId) -> MessageHeader {
        var header = MessageHeader(
            messageId: messageId, subject: "Contract", from: "Sam", fromAddress: "sam@example.com", to: "user@example.com",
            date: Date().addingTimeInterval(-3600), snippet: "Please pass this on",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: folder),
            accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = "contract@example.com"
        header.headerComplete = true
        header.hasAttachments = true
        return header
    }

    @MainActor
    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let email: MessageHeader
        let server: Server

        func drafts() async throws -> [Draft] { try await pool.read { try Draft.fetchAll($0) } }
        func originalIsStored() async throws -> Bool {
            let id = email.id
            return try await pool.read { try MessageBody.fetchOne($0, key: id) != nil }
        }

        /// `attached`: the words of an email the original carries. They are stored with its page, for that email's own row.
        func storeText(attached: String? = nil) async throws {
            let marker = attached.map {
                EmlMarker.build(filename: "older.eml", partSection: "a1", envelope: EmlMarker.Envelope(), bodyHtml: "<p>\($0)</p>")
            }
            let body = MessageBody(
                contentKey: ContentKey(rawValue: email.id), htmlContent: ComposeLoadsMissingOriginalTests.originalPage + (marker ?? ""))
            try await pool.write { try body.insert($0) }
        }

        func insertDraft(_ kind: Kind, body: String) async throws -> Draft {
            let time = (Date().timeIntervalSince1970 - 60).rounded()
            var draft = Draft(
                id: Draft.draftKey(replyTo: "\(accountId):\(email.stableId)", isForward: kind.isForward, newId: nil), accountId: accountId,
                toJSON: "[\"kim@example.com\"]", ccJSON: "[]", bccJSON: "[]", subject: "Contract", body: body,
                replyToId: email.id, isForward: kind.isForward, editHistoryJSON: nil, createdAt: time, updatedAt: time)
            draft.replyToProviderMessageId = email.messageId
            let row = draft
            try await pool.write { try row.insert($0) }
            return row
        }

        /// The email's row gives way to these, as after a move.
        func move(to copies: [(id: String, folder: String)]) async throws {
            try await pool.write { [email] db in
                _ = try MessageHeader.deleteOne(db, key: email.id)
                for copy in copies {
                    try ComposeLoadsMissingOriginalTests.header(copy.id, folder: copy.folder).insert(db)
                }
            }
        }

        /// The real compose over a plain screen, so its closing can be seen.
        func withCompose(
            _ kind: Kind, suggestion: ReplyResult? = nil, savedDraft: String? = nil, pick: ComposeAttachmentPick? = nil,
            _ body: @MainActor (Card) async throws -> Void
        ) async throws {
            let compose = savedDraft.map { ComposeView(account: account, prefillDraftId: $0) }
                ?? ComposeView(
                    replyTo: email, suggestion: suggestion, account: account, isForward: kind.isForward,
                    prefillTo: ["kim@example.com"], attachmentPick: pick)
            let store = NavigationStore()
            store.accounts = [account]
            let stage = Stage()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(
                rootView: Host(stage: stage, card: compose).environment(store).environment(\.hasTabMailSession, true))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            let result: Result<Void, any Error>
            do {
                let card = Card(controller: controller, stage: stage, pool: pool)
                try await waitUntil { card.field != nil || card.shows("Use Suggestion") }
                try await Task.sleep(for: .milliseconds(500))   // compose has recorded what it opened with
                try await body(card)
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

        private var accountId: String { account.id }
    }

    private func withFixture(
        page: String = Self.originalPage, account accountId: String = Self.accountId, tries: Tries? = nil,
        id: String = "o1", onServer serverId: String? = nil, _ body: @MainActor (Fixture) async throws -> Void
    ) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        var trace: (@Sendable (String) -> Void)?
        if let tries { trace = { tries.see($0) } }
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(trace: trace)
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Archive", .archive), ("Sent", .sent), ("Drafts", .drafts)] {
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: role, pool: pool)
        }
        let email = Self.header(id, folder: "INBOX", accountId: accountId)
        try await pool.write { try email.insert($0) }
        let server = Server(files: Self.files, page: page, id: serverId ?? id)
        await AccountManager.shared.registerProviderForTesting(
            accountId: accountId,
            provider: ExchangeProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: server.http.session))
        let result: Result<Void, any Error>
        do {
            let fixture = Fixture(pool: pool, account: account, email: email, server: server)
            try await HostedAccessibility.withAutomation { try await body(fixture) }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await server.finish()
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        let drafts = (try? await pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
        for name in drafts { DraftAttachmentStorage.deleteAttachments(dirName: name) }
        let sent = (try? await pool.read { try OutboxMessage.fetchAll($0).compactMap(\.attachmentsDir) }) ?? []
        for folder in sent { try? FileManager.default.removeItem(at: folder) }
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        try result.get()
    }

    // MARK: - The card

    @MainActor @Observable
    fileprivate final class Stage {
        var isOpen = true
        var phase = ScenePhase.active
    }

    private struct Host: View {
        @Bindable var stage: Stage
        let card: ComposeView
        var body: some View { Color.clear.fullScreenCover(isPresented: $stage.isOpen) { card.environment(\.scenePhase, stage.phase) } }
    }

    @MainActor
    private struct Card {
        let controller: UIViewController
        let stage: Stage
        let pool: DatabasePool

        var view: UIView? { controller.presentedViewController?.view }
        var isClosed: Bool { controller.presentedViewController == nil }
        var alert: UIAlertController? {
            var top = controller.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top as? UIAlertController
        }
        /// The email's words.
        var field: UITextView? {
            func find(_ view: UIView) -> UITextView? {
                (view as? UITextView).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
            }
            return view.flatMap(find)
        }
        var texts: [String] { view.map(HostedAccessibility.labels(in:)) ?? [] }
        func shows(_ text: String) -> Bool { texts.contains { $0.contains(text) } }
        func element(_ id: String) -> NSObject? {
            view.flatMap { HostedAccessibility.elements(under: $0).first { HostedAccessibility.identifier(of: $0) == id } }
        }
        var canSend: Bool { element(ComposeView.sendButtonId).map { !$0.accessibilityTraits.contains(.notEnabled) } ?? false }

        /// The lines of the original a person can read: its page is visible, and high enough for all of them.
        func originalOnScreen() async throws -> [String] {
            func find(_ view: UIView) -> WKWebView? { (view as? WKWebView) ?? view.subviews.lazy.compactMap(find).first }
            var text = ""
            try await waitUntil(seconds: 20) {
                guard let page = view.flatMap(find) else { return false }
                text = await CanaryKit.eval(page, """
                    (function () {
                        var lines = Array.from(document.querySelectorAll('p'));
                        var end = Math.max.apply(null, lines.map(function (p) { return p.getBoundingClientRect().bottom; }));
                        var seen = lines.length > 0 && getComputedStyle(document.documentElement).opacity === '1' && end <= innerHeight + 1;
                        return seen ? lines.map(function (p) { return p.innerText; }).join('\\n') : '';
                    })()
                    """)
                return !text.isEmpty
            }
            return text.components(separatedBy: "\n")
        }

        func type(_ words: String) async throws {
            let field = try #require(field, "control: compose's text field")
            field.becomeFirstResponder()
            field.insertText(words)
            try await Task.sleep(for: .milliseconds(300))
        }

        func tapClose() throws {
            let compose = try #require(view, "control: the card is open")
            try #require(HostedAccessibility.activate(labelled: "Close", in: compose), "control: Close was tapped")
        }

        func askToClose(_ answer: String) async throws {
            try tapClose()
            try await waitUntil { alert != nil }
            let ask = try #require(alert, "Close asks")
            #expect(ask.title == "Save Draft?")
            try SameAccountSignInTests.press(answer, on: ask)
        }

        func close(_ answer: String) async throws {
            try await askToClose(answer)
            try await waitUntil { isClosed }
            #expect(isClosed, "control: the card closes")
        }

        /// Send, and the row it queues.
        func send() async throws -> OutboxMessage {
            try await waitUntil { canSend }
            let compose = try #require(view, "control: the card is open")
            try #require(HostedAccessibility.activate(ComposeView.sendButtonId, in: compose), "control: Send was tapped")
            try await waitUntil {
                if alert?.title == "Empty Body", let ask = alert { try SameAccountSignInTests.press("Send Anyway", on: ask) }
                return try await pool.read { try OutboxMessage.fetchCount($0) } > 0
            }
            return try #require(try await pool.read { try OutboxMessage.fetchOne($0) }, "the send queued its email")
        }
    }
}

/// Bounded: a card that never gets there fails its test rather than hanging it.
@MainActor
private func waitUntil(seconds: Double = 10, _ condition: @MainActor () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try await !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
}
