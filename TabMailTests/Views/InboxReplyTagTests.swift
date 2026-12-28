/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The inbox's Reply tag, tapped for real in the real inbox (`InboxView`), through accessibility
/// the way VoiceOver taps it (`HostedAccessibility`).
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. With the chat view on, tapping an email's Reply tag opens that email in the chat:
///     the inbox selects it, and the chat marks it read as it shows. The open asks the chat to
///     start the reply (`replyStartId`, `ChatReplyStart`): `ChatReplyStartTests` pins what the
///     chat does with it.
///  2. With the chat view off, the same tap keeps today's Reply: the email is marked read at once,
///     nothing is selected and nothing is asked of a chat.
///  3. Every Reply tag of the inbox goes through that one tap: an inbox row's tag, an expanded
///     thread's row tag and the triage row's stripe all call `executeTaggedAction`.
///  4. The request rides the open into the chat: the detail column's open of that email starts the
///     reply, is told when the request ends, and any other selection (going back included) or a
///     screen pushed over the chat ends it. Today's detail (no chat) keeps its Reply All compose
///     on the Reply tag.
@Suite("Reply tag in the inbox", .serialized, .processGlobalState)
@MainActor
struct InboxReplyTagTests {
    nonisolated private static let account = "acc-reply-tag"

    /// The inbox's selected email and the Reply tag's request, as `MailNavigationView` holds them.
    private final class Selection {
        var id: String?
        var replyStartId: String?
    }

    @Test("The Reply tag opens the chat with the chat view on, and today's Reply with it off", arguments: [true, false])
    func replyTagRoutes(chatView: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        try await HostedAccessibility.withAutomation { try await replyTagRoutesBody(chatView: chatView) }
    }

    private func replyTagRoutesBody(chatView: Bool) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: chatView)
        #expect(ChatViewConfig.opensInChat == chatView, "control: the chat view is \(chatView ? "on" : "off")")
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "reply-tag", subject: "Lunch on Friday?", from: "Sender", fromAddress: "sender@example.com",
            to: "me@example.com", date: Date(), snippet: "Are you free?",
            folderId: MessageIdentity.folderId(accountId: Self.account, folderPath: "INBOX"),
            accountId: Self.account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<reply-tag@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = false
        header.actionTag = .reply
        let seeded = header
        try await pool.write { db in try seeded.insert(db) }
        let folder = try #require(try await pool.read { db in
            try Folder.filter(Column("accountId") == Self.account && Column("role") == FolderRole.inbox.rawValue).fetchOne(db)
        })

        let selection = Selection()
        let root = NavigationStack {
            InboxView(title: "Inbox", folders: [folder], selection: .unified(.inbox),
                      selectedMessageId: Binding(get: { selection.id }, set: { selection.id = $0 }),
                      pushedMessageId: .constant(nil),
                      replyStartId: Binding(get: { selection.replyStartId }, set: { selection.replyStartId = $0 }))
        }
        .environment(NavigationStore())
        .environment(\.hasTabMailSession, true)
        let controller = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func replyTag() -> NSObject? {
            HostedAccessibility.elements(under: controller.view).first { $0.accessibilityLabel == ActionTag.reply.displayName }
        }
        for _ in 0..<100 where replyTag() == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        let tag = try #require(replyTag(), "control: the row shows its Reply tag: \(HostedAccessibility.labels(in: controller.view).prefix(30))")
        #expect(tag.accessibilityActivate(), "control: the tag took the tap")

        func isRead() async throws -> Bool {
            try await pool.read { db in try MessageHeader.fetchOne(db, key: seeded.id)?.isRead ?? false }
        }
        if chatView {
            for _ in 0..<50 where selection.id == nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(selection.id == seeded.id, "the tap opens the email in the chat")
            #expect(selection.replyStartId == seeded.id, "the open asks the chat to start the reply")
        } else {
            for _ in 0..<50 where try await !isRead() {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(try await isRead(), "today's Reply marks the email read")
            #expect(selection.id == nil, "today's Reply selects nothing")
            #expect(selection.replyStartId == nil, "today's Reply asks no chat")
        }
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("Every Reply tag of the inbox is the one tap: row tag, thread row tag and triage stripe")
    func everyReplyTagIsTheOneTap() throws {
        let inbox = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        let surfaces = [
            "onTagAction: { executeTaggedAction(snapshot, stamp: listStamp, group: isExpanded ? nil : group,",
            "ThreadChildCardView(message: child, onTagAction: { executeTaggedAction(child, stamp: listStamp) }",
            "onStripeAction: { executeTaggedAction(snapshot, stamp: listStamp) }",
        ]
        for surface in surfaces {
            #expect(inbox.contains(surface), "the surface calls the one tap: \(surface)")
        }
        let calls = inbox.components(separatedBy: "executeTaggedAction(").count - 1
        #expect(calls == surfaces.count + 1, "three surfaces and the function itself, no other caller: \(calls)")
        #expect(inbox.contains("ChatOpenPreparation.shared.open(id) { replyStartId = id showEmail(id) } break }"),
                "the chat view's Reply opens the chat once it is read and asks it to start the reply, the request written first and only by the open that wins (ios#1757)")
    }

    @Test("The open carries the request into the chat; today's detail keeps its Reply All")
    func theOpenCarriesTheRequest() throws {
        let navigation = try Self.source("TabMail/Views/MailNavigationView.swift")
        // The list side: the request's binding reaches the app's one inbox (its default is for
        // previews and tests only, so a dropped argument would still compile).
        #expect(navigation.contains("MailContentColumn(selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: inboxPush, replyStartId: $replyStartId, emailsOpenBeside: sizeClass == .regular, accountPushed: pushedShowsAccount, emailCovered: !pagesOverEmail.isEmpty)"),
                "the navigation hands the request's binding to the content column")
        #expect(navigation.contains("InboxColumnResolver(selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: $pushedMessageId, replyStartId: $replyStartId, emailsOpenBeside: emailsOpenBeside, accountPushed: accountPushed, emailCovered: emailCovered)"),
                "the content column hands it to the inbox resolver")
        #expect(navigation.contains("InboxView(title: title, folders: matchingFolders, selection: selection, selectedMessageId: $selectedMessageId, pushedMessageId: $pushedMessageId, replyStartId: $replyStartId, emailsOpenBeside: emailsOpenBeside, accountPushed: accountPushed, emailCovered: emailCovered)"),
                "the resolver hands it to the inbox")
        #expect(navigation.components(separatedBy: "InboxView(").count - 1 == 1, "the navigation's only inbox")
        #expect(navigation.contains("startsReply: messageId == replyStartId, replyStartEnded: { if replyStartId == messageId { replyStartId = nil } })"),
                "the selected email's open starts the reply it was asked for, and clears the request once told it ended")
        #expect(navigation.contains("replyStartId = MessageDetailViewModel.keptAfterSelecting(newId, held: replyStartId)"),
                "any other selection ends the request, going back (nil) included")
        // The chat's disappear does not end the request (ADR-IOS-054: the collapsed split view sends
        // one to a chat it then builds again), so a screen pushed over the chat ends it here.
        // Its depth tells two pages of one email apart, so only the top one shows (`ChatNavigationSlot`).
        #expect(navigation.contains("pagesOverEmail.append(PageOverEmail(content: content, depth: pagesOverEmail.count))"))
        #expect(navigation.contains("// A page opened over the chat ends the Reply tag's request, as the pushes below do. replyStartId = nil }"),
                "a page opened over the chat ends the request")
        #expect(navigation.contains(".onChange(of: pushedMessageId) { _, pushed in if pushed != nil { replyStartId = nil } }"),
                "an email pill's email pushed over the chat ends the request")
        #expect(navigation.contains(".onChange(of: pushedShowsAccount) { _, shown in if shown { replyStartId = nil } }"),
                "the account page pushed over the chat ends the request")
        #expect(navigation.contains("highlightsMessage: highlightsMessage, startsReply: startsReply, replyStartEnded: replyStartEnded)"),
                "the resolved content passes it to MessageOpenView")
        let open = try Self.source("TabMail/Views/Chat/MessageOpenView.swift")
        #expect(open.contains("highlightsOpenedMessage: highlightsMessage, startsReply: startsReply, replyStartEnded: replyStartEnded, openedHeader: opened, prepared: carriesWitness ? nil : ChatOpenPreparation.shared.read(for: messageId))"),
                "MessageOpenView passes it to the chat")
        let actions = try Self.source("TabMail/Views/Message/MessageDetailView+Actions.swift")
        #expect(actions.contains("case .reply: // The chat's card: the chat takes the reply (its AI Suggestion's card, after this // card closes). Elsewhere, today's Reply All compose. if let onChatReplyTag { onChatReplyTag() } else { replyAllMessage = message }"),
                "the chat's card hands the Reply tag to the chat; today's detail opens its Reply All compose")
    }
}
