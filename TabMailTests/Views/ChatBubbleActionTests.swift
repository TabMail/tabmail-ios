/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import QuickLook
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 9: what a bubble's controls open, in the chat opened for real in a window.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A bubble shows at most `ChatViewLayout.attachmentChipCount` attachment chips, then one "+N"
///     chip for the rest, as the header shows its names (`ChatThread.headerTitle`).
///  2. The bubble and its "+N" open that email's card, never another email's; so does the chip of
///     an attached email, whose rendered sheet is on the card (the chat reads no body HTML).
///  2a. Every other chip opens THAT attachment, the file its own section holds, and not the card
///     (ios#1733): the attachment list's own tap, drawn as chips (`AttachmentListView.ChipStyle`).
///  2b. The card the chat opens is that email alone (`MessageDetailView` with `asChatCard`, ios#1742):
///     no row swipe actions and the sideways close, which lets go of its freeze when the card closes
///     mid-swipe (`ChatCardSingleMessageTests` pins the card itself).
///  3. The invite card under a bubble is that email's invite, and its button adds that invite's
///     calendar file.
///  4. A bubble that shows its sender offers VoiceOver "Copy <name>'s Address" (the avatar's menu,
///     which VoiceOver does not reach), and it puts that sender's bare address on the clipboard.
///
/// Each chip is pressed through its accessibility element, as VoiceOver presses it; the card it
/// opens is read from the sheet the chat presents. The bubble's own press is
/// `ChatBubbleWidthTests.activatingTheBubbleOpensTheEmail`; which email it opens, and the calendar
/// import, which leaves the app for Safari, are pinned by their exact source wiring.
@Suite("A chat bubble's controls", .serialized, .processGlobalState)
@MainActor
struct ChatBubbleActionTests {
    private static let account = "acc-chat-bubble"

    private static func rfc(_ index: Int) -> String { "<bubble-\(index)@example.com>" }

    /// The thread: e0 from Alex with seven attachments, e1 from Bo with a file and an attached email,
    /// e2 from Alex with an invite, oldest first; each with its own subject.
    private static let subjects = ["Budget review", "Trip notes", "Planning call"]
    private static let senders = ["Alex Doe", "Bo Lee", "Alex Doe"]

    private static func ics() -> String {
        """
        BEGIN:VCALENDAR
        VERSION:2.0
        METHOD:REQUEST
        BEGIN:VEVENT
        SUMMARY:Planning
        DTSTART:20990105T170000Z
        DTEND:20990105T180000Z
        ORGANIZER;CN=Alex Doe:mailto:alex@example.com
        ATTENDEE;CN=Bo Lee:mailto:bo@example.com
        END:VEVENT
        END:VCALENDAR
        """
    }

    /// e0's first file: a sender name with a right-to-left override, which would read
    /// "budget-1exe.pdf" on screen (`AttachmentFilename.displayLabel` refuses it).
    private static let spoofedName = "budget-1\u{202E}fdp.exe"

    private static func attachments(_ prefix: String, count: Int) throws -> String {
        let list = (1...count).map {
            AttachmentInfo(filename: $0 == 1 && prefix == "budget-" ? spoofedName : "\(prefix)\($0).pdf",
                           contentType: "application/pdf", section: "\($0 + 1)", size: 10, encoding: nil)
        }
        return String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
    }

    private static func insertThread(pool: DatabasePool) throws -> [MessageHeader] {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        let now = Date()
        var headers: [MessageHeader] = []
        for index in 0..<subjects.count {
            let address = senders[index] == "Bo Lee" ? "bo@example.com" : "alex@example.com"
            var header = MessageHeader(
                messageId: "bubble\(index)", subject: subjects[index], from: senders[index],
                fromAddress: address, to: "me@example.com",
                date: now.addingTimeInterval(TimeInterval(index - subjects.count) * 600), snippet: "Note \(index)",
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = rfc(index)
            header.inReplyTo = index == 0 ? nil : rfc(index - 1)
            header.headerComplete = true
            header.bodyComplete = true
            header.isRead = true
            let row = header
            var body = MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Note \(index)</p>")
            switch index {
            case 0: body.attachmentsJSON = try attachments("budget-", count: 7)
            case 1:
                let files = [
                    AttachmentInfo(filename: "trip-1.pdf", contentType: "application/pdf", section: "2", size: 10, encoding: nil),
                    AttachmentInfo(filename: "trip-2.eml", contentType: "message/rfc822", section: "3", size: 10, encoding: nil),
                ]
                body.attachmentsJSON = String(decoding: try JSONEncoder().encode(files), as: UTF8.self)
            default: body.icsText = ics()
            }
            let bodyRow = body
            try pool.write { db in
                try row.insert(db)
                try bodyRow.insert(db)
            }
            headers.append(header)
        }
        return headers
    }

    @MainActor
    struct Chat {
        let controller: UIHostingController<AnyView>
        /// The thread's emails, oldest first.
        let headers: [MessageHeader]
        var view: UIView { controller.view }
    }

    private func withChat(_ body: @MainActor (Chat) async throws -> Void) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let headers = try Self.insertThread(pool: pool)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: AnyView(NavigationStack {
            ChatThreadView(messageId: headers[headers.count - 1].id)
        }.environment(NavigationStore())))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let chat = Chat(controller: controller, headers: headers)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Self.waitUntil { Self.labels(chat.view).contains("Attachment trip-1.pdf") }
        do {
            try await body(chat)
        } catch {
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            throw error
        }
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
    }

    private static func labels(_ view: UIView) -> [String] { HostedAccessibility.labels(in: view) }

    private static func element(_ label: String, in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == label }
    }

    /// The bubble of email `index`: its label names the sender and the subject (no summary yet).
    private static func bubble(_ index: Int, in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first { isBubble(index, $0.accessibilityLabel ?? "") }
    }

    private static func isBubble(_ index: Int, _ label: String) -> Bool {
        label.hasPrefix(senders[index]) && label.contains(" said: \(subjects[index])")
    }

    /// Whether `condition` came true within five seconds.
    @discardableResult
    private static func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        for _ in 0..<50 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Presses `control` and returns the labels of the card the chat opens, then closes it.
    private static func cardLabels(pressing control: NSObject, in chat: Chat) async throws -> [String] {
        #expect(control.accessibilityActivate(), "control: the element takes a press")
        try await waitUntil { chat.controller.presentedViewController != nil }
        let card = try #require(chat.controller.presentedViewController?.view, "a card opened")
        var found: [String] = []
        try await waitUntil {
            found = labels(card)
            return found.contains { $0.contains("Note") || subjects.contains(where: $0.contains) }
        }
        chat.controller.dismiss(animated: false)
        try await waitUntil { chat.controller.presentedViewController == nil }
        return found
    }

    @Test("An email with seven attachments shows two chips and +5; one with two shows both and no + chip")
    func chipsStopAtTheCap() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        #expect(ChatViewLayout.attachmentChipCount == 2)
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                let shown = Self.labels(chat.view)
                let chips = shown.filter { $0.hasPrefix("Attachment ") }
                let unsupported = "Attachment \(AttachmentFilename.unsupportedLabel)"
                #expect(chips == [unsupported, "Attachment budget-2.pdf", "Attachment trip-1.pdf", "Attachment trip-2.eml"],
                        "the first two of seven, then both of two: \(chips)")
                // The refused sender name is never shown or read out, to the eye or to VoiceOver.
                let spoofed = shown.filter { $0.contains("\u{202E}") || $0.contains("fdp.exe") }
                #expect(spoofed.isEmpty, "\(spoofed)")
                let more = shown.filter { $0.hasSuffix("more attachments") }
                #expect(more == ["5 more attachments"], "one + chip, for the five left of seven: \(more)")
                #expect(shown.firstIndex(of: "5 more attachments") == shown.firstIndex(of: "Attachment budget-2.pdf").map { $0 + 1 },
                        "the + chip follows the email's last chip: \(shown)")
            }
        }
    }

    @Test("Pressing +N or an attached email's chip opens that email's card, never another email's")
    func controlsOpenTheirOwnEmail() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                #expect(Self.bubble(0, in: chat.view) != nil && Self.bubble(1, in: chat.view) != nil,
                        "control: the bubbles are on screen: \(Self.labels(chat.view))")
                let presses: [(String, Int, NSObject?)] = [
                    ("Budget review's +5", 0, Self.element("5 more attachments", in: chat.view)),
                    ("Trip notes' attached email", 1, Self.element("Attachment trip-2.eml", in: chat.view)),
                ]
                for (name, index, control) in presses {
                    let control = try #require(control, "control: \(name) is on screen: \(Self.labels(chat.view))")
                    let card = try await Self.cardLabels(pressing: control, in: chat)
                    #expect(card.contains { $0.contains(Self.subjects[index]) }, "\(name) opens its own email: \(card.prefix(20))")
                    for other in Self.subjects.indices where other != index {
                        #expect(!card.contains { $0.contains(Self.subjects[other]) },
                                "\(name) never opens \(Self.subjects[other]): \(card.prefix(20))")
                    }
                }
            }
        }
        // The bubble opens through the same `onOpen` its chips open the card by, and the chat's
        // `onOpen` opens that row's own email, by its address and Message-ID (ChatCardIdentityTests).
        let bubble = try Self.source("TabMail/Views/Chat/ChatBubbleView.swift")
        #expect(bubble.components(separatedBy: "let words = item.textMessage.map(ChatBubbleLinks.init) return Button(action: onOpen) {").count == 2)
        #expect(bubble.components(separatedBy: "Button(action: onOpen)").count == 2, "the bubble alone")
        // A finger's tap on a link goes the way VoiceOver's action does; only the stored email's links take one.
        #expect(bubble.components(separatedBy: ".environment(\\.openURL, OpenURLAction { tapped in if let link = words?.link(for: tapped) { onLink(link) } return .handled })").count == 2)
        #expect(bubble.components(separatedBy: "Text(words.shown(linkColor: item.isOwn ? .white : Theme.accent))").count == 2)
        #expect(bubble.components(separatedBy: "linkColor:").count == 2, "no other bubble has a live link")
        #expect(bubble.components(separatedBy: "openCard: onOpen").count == 2, "+N and an attached email's chip")
        // A chip opens its file by the row's own tap: the row and the chip both call `open(_:)`, and
        // every kind of opening (the calendar import, the downloaded file, the download) is reached
        // only from it. The calendar import leaves the app for Safari, so its leg is pinned here.
        let list = try Self.source("TabMail/Views/Message/AttachmentListView.swift")
        let openStart = try #require(list.range(of: "private func open(_ attachment: AttachmentInfo) {"))
        let openEnd = try #require(list.range(of: "private func chipList(", range: openStart.upperBound..<list.endIndex))
        let openBody = String(list[openStart.upperBound..<openEnd.lowerBound])
        for call in ["downloadAndImportICS(attachment)", "downloadAndPreview(attachment)", "AttachmentQuickLook.present(url: existing)"] {
            #expect(list.components(separatedBy: call).count == 2, "\(call) is called once")
            #expect(openBody.contains(call), "\(call) is reached only through open(_:)")
        }
        #expect(list.components(separatedBy: "Button { open(attachment) } label:").count == 2, "the row's tap")
        #expect(list.components(separatedBy: "chips.openCard() } else { open(attachment) }").count == 2, "the chip's tap")
        // Both taps open the rendered-email sheet (the card's, or the row's own) by one rule, which
        // leaves out an attached email with no sheet to open (ios#1822): it opens as a file.
        #expect(list.components(separatedBy: "if Self.opensRenderedEmail(attachment) && bodyHtml == nil { chips.openCard() } else { open(attachment) }").count == 2,
                "the chip opens the card for an attached email by the rule")
        #expect(list.components(separatedBy: "} else if Self.opensRenderedEmail(attachment), let html = bodyHtml.flatMap(").count == 2,
                "the row opens the sheet for an attached email by the rule")
        #expect(list.components(separatedBy: "Self.opensRenderedEmail(attachment)").count == 4, "the rule at those two taps only, the row's for a stored and a downloaded email")
        let thread = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(thread.components(separatedBy: "onOpen: { bubbleTaps += 1 cardMessage = item.header })").count == 2)
        #expect(thread.components(separatedBy: "MessageDetailView(messageId: msg.id, expectedRfc822MessageId: msg.rfc822MessageId, asChatCard: true, onChatReplyTag: { cardReplyTagTapped() })").count == 2)
    }

    @Test("The card the chat opens is that email alone: no row swipe actions, and the sideways close (ios#1742)")
    func chatOpensTheSingleEmailCard() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                let control = try #require(Self.element("Attachment trip-2.eml", in: chat.view),
                                           "control: Trip notes' attached email is on screen: \(Self.labels(chat.view))")
                #expect(control.accessibilityActivate(), "control: the chip takes a press")
                try await Self.waitUntil { chat.controller.presentedViewController != nil }
                let card = try #require(chat.controller.presentedViewController?.view, "a card opened")
                let opened = try await Self.waitUntil { Self.labels(card).contains { $0.contains(Self.subjects[1]) } }
                #expect(opened, "control: the card shows Trip notes: \(Self.labels(card).prefix(20))")
                let swipes = Set(HostedAccessibility.actionNames(in: card)).intersection(["Archive", "Delete", "Read", "Unread", "Move"])
                #expect(swipes.isEmpty, "and no row swipe actions: \(swipes)")
                // The card has the sideways close (`ChatCardSwipeToClose`): a swipe held on it when it
                // goes away lets go of the freeze. SwiftUI keeps the recognizer outside the view
                // tree, so the swipe is driven through its own handler under the card's hold id.
                let holdId = ChatCardSwipe.holdId(chat.headers[1].stableId)
                defer { ChatSwipeHold.shared.releaseNow(holdId) }
                ChatThreadViewLifecycleTests.swipe(.began, on: holdId)
                #expect(PreviewFreezeGate.shared.isFrozen, "control: the card's swipe holds the freeze")
                chat.controller.dismiss(animated: false)
                try await Self.waitUntil { chat.controller.presentedViewController == nil }
                try await Self.waitUntil { !PreviewFreezeGate.shared.isFrozen }
                #expect(!PreviewFreezeGate.shared.isFrozen, "the chat's card has the sideways close, and closed mid-swipe it lets go")
            }
        }
    }

    /// Presses `chip` and returns the file the QuickLook preview it opens holds (nil when it opened
    /// something else, such as the card), then closes whatever opened and waits until the one
    /// QuickLook slot and the freeze gate are free again, also when this check fails.
    private static func previewedFile(pressing chip: NSObject, in chat: Chat) async throws -> URL? {
        #expect(chip.accessibilityActivate(), "control: the chip takes a press")
        let opened = try await waitUntil { chat.controller.presentedViewController is QLPreviewController }
        let presented = chat.controller.presentedViewController
        let preview = presented as? QLPreviewController
        #expect(opened && preview != nil, "the chip opens a file preview, not the card: \(String(describing: presented))")
        let item = preview.flatMap { $0.dataSource?.previewController($0, previewItemAt: 0) }
        let url = item?.previewItemURL
        chat.controller.dismiss(animated: false)
        let closed = try await waitUntil { chat.controller.presentedViewController == nil }
        // UIKit tells the preview's delegate it was dismissed, which releases the slot (and with
        // it the freeze gate) on the main actor. Calling the delegate here too would leave UIKit's
        // own call to land later and close the next press's preview under it.
        let free = try await waitUntil {
            let free = AttachmentQuickLook.reservePresentation()
            if free { AttachmentQuickLook.cancelReservedPresentation() }
            return free
        }
        #expect(closed && free, "control: the preview closed and let go of the QuickLook slot")
        return url
    }

    @Test("Pressing a named chip opens that attachment's own file, not the card")
    func chipOpensItsOwnAttachment() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        // The asset store in its own folder, so the files below are served without a server.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("chatChipAssets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        BodyAssetStore._setTestEnvironment(containerURL: directory, queue: try BodyAssetStore._makeTestQueue())
        defer {
            BodyAssetStore._resetForTesting()
            try? FileManager.default.removeItem(at: directory)
        }
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                // Budget review's first two files, each cached with its own bytes for that email, so
                // the file the preview shows tells which attachment opened.
                let budget = chat.headers[0]
                let stamp = try #require(AttachmentCacheIdentity.stamp(for: budget))
                for section in ["2", "3"] {
                    let written = BodyAssetStore.writeAttachment(
                        contentKey: ContentKey(rawValue: budget.id), section: section, contentType: "application/pdf",
                        data: Data("bytes of section \(section)".utf8), identityStamp: stamp)
                    #expect(written != nil, "control: section \(section) is cached")
                }
                let chip = try #require(Self.element("Attachment budget-2.pdf", in: chat.view), "\(Self.labels(chat.view))")
                let first = try await Self.previewedFile(pressing: chip, in: chat)
                #expect(first?.lastPathComponent == "budget-2.pdf", "the pressed chip's file: \(String(describing: first))")
                let bytes = try first.map { try Data(contentsOf: $0) }
                #expect(bytes == Data("bytes of section 3".utf8), "budget-2.pdf's own section, not the other file's")
                // A second press opens the same file again, as a row's does, with no new download.
                let again = try await Self.previewedFile(pressing: chip, in: chat)
                #expect(again != nil && again == first, "the file the first press opened: \(String(describing: again))")
            }
        }
    }

    @Test("VoiceOver's Copy Address on a bubble puts that bubble's sender's address on the clipboard")
    func bubbleCopiesItsSendersAddress() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                let copies = Set(HostedAccessibility.actionNames(in: chat.view).filter { $0.hasSuffix("'s Address") })
                #expect(copies == ["Copy Alex Doe's Address", "Copy Bo Lee's Address"], "each sender once: \(copies)")
                // The general clipboard, as the app writes it. What another app left there is not read
                // (that would ask for paste permission); a marker the test writes first shows a no-op.
                let pasteboard = UIPasteboard.general
                pasteboard.string = "marker"
                let performed = HostedAccessibility.perform("Copy Bo Lee's Address", in: chat.view)
                let copied = pasteboard.string
                #expect(performed, "a bubble offers it")
                #expect(copied == "bo@example.com")
            }
        }
    }

    /// `path`'s source with every run of whitespace made one space.
    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("The invite card sits under its own email, and its button adds that card's calendar file")
    func inviteCardAddsItsOwnInvite() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withChat { chat in
                let shown = Self.labels(chat.view)
                let card = try #require(shown.firstIndex(of: "Planning"), "the invite card shows: \(shown)")
                let own = try #require(shown.firstIndex { Self.isBubble(2, $0) }, "\(shown)")
                let trip = try #require(shown.firstIndex { Self.isBubble(1, $0) }, "\(shown)")
                #expect(own < card && trip < own, "the card follows its own email's bubble: \(shown)")
                #expect(shown.filter { $0 == "Add to Calendar" }.count == 1, "one invite, one button: \(shown)")
            }
        }
        // The button hands the calendar file of the card's own email to the import (read from its
        // body, fetched again when a cleanup took it), and the card is the one the bubble's email
        // carries (the hosted harness cannot follow the import into Safari).
        let bubble = try Self.source("TabMail/Views/Chat/ChatBubbleView.swift")
        #expect(bubble.components(separatedBy: "if let invite = extras?.invite { ChatInviteCard(invite: invite, message: item.header) }").count == 2)
        #expect(bubble.components(separatedBy: "ChatInvite.calendarText( for: message,").count == 2)
        #expect(bubble.components(separatedBy: "guard !Task.isCancelled else { return } guard let text else { loadFailed = true return } ICSCalendarImporter.presentCalendarImport(icsText: text)").count == 2)
        #expect(bubble.components(separatedBy: ".onDisappear { addTask?.cancel() }").count == 2, "a late import never opens after the card went away")
        let thread = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(thread.components(separatedBy: "extras: context.extras[item.id],").count == 2, "each bubble gets its own email's extras")
    }
}
