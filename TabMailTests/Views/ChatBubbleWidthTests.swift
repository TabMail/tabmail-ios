/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// How wide an email's bubble is in the chat (ADR-IOS-114).
///
/// THE SYSTEM PROPERTY pinned here: an email's bubble is as wide as the wider of its words and
/// its Details pin, and no wider. A short email's bubble hugs its words as the user's own message
/// and Sending bubbles do, so the user's bubble keeps its width when the sent email takes its
/// place; long words wrap at the bubble column as they do there. The pin sits under the words at
/// the bubble's trailing edge. Every bubble of the user's email carries the pin, inactive while
/// there is nothing to open (the user's message, the Sending bubble), so the same words keep one
/// bubble, width and height, through the send. Hosted for real in a `UIWindow`, read back from the
/// accessibility frames.
@Suite("Chat bubble width", .serialized)
@MainActor
struct ChatBubbleWidthTests {
    private static let screenWidth: CGFloat = 390
    private static var column: CGFloat { screenWidth * ChatViewLayout.bubbleMaxWidthFraction }
    nonisolated private static let shortWords = "Lunch on Friday?"
    nonisolated private static let longWords = "Lunch on Friday works for me, and I can bring the slides for the planning meeting afterwards if that helps."
    /// Narrower than the Details pin.
    nonisolated private static let pinWiderWords = "Ok"
    /// As long as an address is; each bubble shows its site only (`ChatBubbleLinks`).
    nonisolated private static let linkWords = "Here's the plan: https://trips.example.com/share/8f14e45fceea167a5a36dedd4bea2543?invite=c9f0f895fb98ab91"

    @Test("A sent email's bubble is as wide as the user's own bubble of the same words: hugging short words, wrapping long ones at the column",
          arguments: [shortWords, longWords])
    func sentBubbleKeepsTheWordsWidth(words: String) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let view = VStack(spacing: 20) {
            ChatFieldMessageBubble(text: words)
            ChatBubbleView(item: Self.item(words), isGroup: false, extras: nil, isHighlighted: false, onOpen: {})
        }
        try await Self.withHosted(view) { root in
            let message = try #require(Self.frame(of: ChatFieldMessageBubble.bubbleId, in: root), "control: the user's bubble shows")
            let sent = try #require(Self.frame(of: ChatBubbleView.bubbleId, in: root), "control: the sent email's bubble shows")
            #expect(abs(sent.width - message.width) <= 1,
                    "the sent email's bubble is \(sent.width) wide; the user's bubble of the same words \(message.width)")
            #expect(abs(sent.maxX - message.maxX) <= 1, "both at the trailing edge: \(sent) \(message)")
            #expect(sent.width <= Self.column + 0.5, "never past the column \(Self.column): \(sent.width)")
            if words == Self.shortWords {
                #expect(sent.width + 1 < Self.column, "a short email's bubble hugs its words, short of the column: \(sent.width) of \(Self.column)")
            } else {
                #expect(sent.width > Self.column / 2, "control: long words fill the column before they wrap: \(sent.width)")
            }
        }
    }

    @Test("Activating an email's bubble as VoiceOver's double tap does opens the email, once, as a tap does; glowing or not (#1572)",
          arguments: [false, true])
    func activatingTheBubbleOpensTheEmail(glows: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        var opens = 0
        let view = VStack {
            ChatBubbleView(item: Self.item(Self.shortWords), isGroup: false, extras: nil, isHighlighted: glows, onOpen: { opens += 1 })
        }
        try await Self.withHosted(view) { root in
            let id = glows ? ChatBubbleView.highlightedBubbleId : ChatBubbleView.bubbleId
            #expect(HostedAccessibility.identifiers(in: root).contains(id), "control: the bubble shows")
            #expect(HostedAccessibility.activate(id, in: root), "the bubble takes the activation")
            #expect(opens == 1, "and opens the email: \(opens)")
        }
    }

    @Test("The same words keep one bubble from the user's message through its Sending bubble to the sent email's: one width and one height, as each carries the Details pin; only the sent email's is a button",
          arguments: [pinWiderWords, shortWords, longWords, linkWords])
    func sameBubbleThroughTheSend(words: String) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let reply = ChatUnsentReply(outboxId: "o-pin", status: .queued, sentAt: nil, holdUntil: nil,
                                    draftId: "d", instanceEpoch: "E1", textMessage: words)
        let view = VStack(spacing: 20) {
            ChatFieldMessageBubble(text: words)
            ChatUnsentReplyBubble(reply: reply, retry: {}, delete: {}, undo: {})
            ChatBubbleView(item: Self.item(words), isGroup: false, extras: nil, isHighlighted: false, onOpen: {})
        }
        try await Self.withHosted(view) { root in
            let message = try #require(Self.frame(of: ChatFieldMessageBubble.bubbleId, in: root), "control: the user's bubble shows")
            let sending = try #require(Self.frame(of: ChatUnsentReplyBubble.bubbleId, in: root), "control: the Sending bubble shows")
            let sent = try #require(Self.frame(of: ChatBubbleView.bubbleId, in: root), "control: the sent email's bubble shows")
            #expect(abs(sending.width - message.width) <= 1 && abs(sent.width - sending.width) <= 1,
                    "one width: message \(message.width), Sending \(sending.width), sent \(sent.width)")
            #expect(abs(sending.height - message.height) <= 1 && abs(sent.height - sending.height) <= 1,
                    "one height, the pin under the words in each: message \(message.height), Sending \(sending.height), sent \(sent.height)")
            if words == Self.pinWiderWords {
                #expect(sent.width < Self.column / 2, "words narrower than the pin: the bubble hugs the pin, \(sent.width) of \(Self.column)")
            }
            // Nothing to open before the email is stored: VoiceOver reads no pin, and the only
            // button is the sent email's bubble. The pin adds no tap of its own to any bubble.
            let labels = HostedAccessibility.labels(in: root)
            #expect(!labels.contains { $0.contains("Details") }, "no pin is read: \(labels)")
            let said = labels.filter { $0.hasPrefix("You said: ") }
            let expected = "You said: \(words == Self.linkWords ? "Here's the plan: trips.example.com" : words)"
            #expect(said.count >= 3 && said.allSatisfy { $0 == expected }, "each bubble reads the same words: \(labels)")
            let buttons = Set(HostedAccessibility.elements(under: root)
                .filter { $0.accessibilityTraits.contains(.button) }
                .map { HostedAccessibility.identifier(of: $0) ?? "<no identifier>" })
            #expect(buttons == [ChatBubbleView.bubbleId], "only the sent email's bubble is a button: \(buttons)")
        }
    }

    @Test("The user's message reads the site of an address while its email is written, too")
    func writingBubbleReadsTheSite() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await Self.withHosted(ChatFieldMessageBubble(text: Self.linkWords, pulses: true)) { root in
            let said = HostedAccessibility.labels(in: root).filter { $0.hasPrefix("You said: ") }
            #expect(!said.isEmpty && said.allSatisfy { $0 == "You said: Here's the plan: trips.example.com, writing your email" }, "\(said)")
        }
    }

    @Test("An AI suggestion shows and reads the site of an address, not the whole of it")
    func suggestionShowsTheSite() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        // The long address, its short name, and the address as plain words: one under the other.
        let texts = [Self.linkWords, "Here's the plan: trips.example.com/\u{2026}", Self.linkWords.replacingOccurrences(of: "https://", with: "")]
        let view = VStack(spacing: 20) { ForEach(texts, id: \.self) { ChatSuggestionBubble(text: $0, onTap: {}) } }
        try await Self.withHosted(view) { root in
            let shown = HostedAccessibility.elements(under: root)
                .filter { HostedAccessibility.identifier(of: $0) == ChatSuggestionBubble.bubbleId }
                .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
            try #require(shown.count == 3, "control: the three show")
            #expect(shown[0].accessibilityLabel == "\(ChatSuggestionConfig.label): Here's the plan: trips.example.com")
            let sizes = shown.map(\.accessibilityFrame.size)
            #expect(abs(sizes[0].width - sizes[1].width) <= 1 && abs(sizes[0].height - sizes[1].height) <= 1, "as large as its short name: \(sizes)")
            #expect(sizes[2].height > sizes[0].height + 1, "control: the whole address is taller: \(sizes)")
        }
    }

    /// #1704: the Sending bubble shows its email's attachments as the sent email's bubble will, in
    /// the same chips, with nothing to tap until the sent email's bubble takes over.
    @Test("The Sending bubble shows its email's attachment chips as the sent email's bubble does, none of them a button; the sent email's open their files")
    func sendingBubbleShowsTheSentChips() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let files = [
            AttachmentInfo(filename: "Agenda.pdf", contentType: "application/pdf", section: "2", size: 10, encoding: nil),
            AttachmentInfo(filename: "Map.png", contentType: "image/png", section: "3", size: 10, encoding: nil),
            AttachmentInfo(filename: "Menu.txt", contentType: "text/plain", section: "4", size: 10, encoding: nil),
        ]
        let extras = ChatExtras.make(attachments: files, icsText: nil)
        var reply = ChatUnsentReply(outboxId: "o-chips", status: .queued, sentAt: nil, holdUntil: nil,
                                    draftId: "d", instanceEpoch: "E1", textMessage: Self.shortWords)
        reply.attachmentChips = extras
        let sending = VStack { ChatUnsentReplyBubble(reply: reply, retry: {}, delete: {}, undo: {}) }
        let sent = VStack { ChatBubbleView(item: Self.item(Self.shortWords), isGroup: false, extras: ChatMemberExtras(extras), isHighlighted: false, onOpen: {}) }
        func chipLabels(_ root: UIView) -> [String] {
            HostedAccessibility.labels(in: root).filter { $0.hasPrefix("Attachment ") || $0.hasSuffix("more attachments") }
        }
        /// The first chip's place against its bubble: the gap below it and from its trailing edge.
        func firstChipOffset(_ root: UIView, bubbleId: String) throws -> (top: CGFloat, trailing: CGFloat) {
            let bubble = try #require(Self.frame(of: bubbleId, in: root), "control: the bubble shows")
            let chip = try #require(HostedAccessibility.elements(under: root)
                .first { $0.accessibilityLabel == "Attachment Agenda.pdf" }?.accessibilityFrame, "control: the first chip shows")
            return (chip.minY - bubble.maxY, bubble.maxX - chip.maxX)
        }
        var sentLabels: [String] = []
        var sentOffset: (top: CGFloat, trailing: CGFloat) = (0, 0)
        try await Self.withHosted(sent) { root in
            sentLabels = chipLabels(root)
            sentOffset = try firstChipOffset(root, bubbleId: ChatBubbleView.bubbleId)
            let buttons = HostedAccessibility.elements(under: root)
                .filter { $0.accessibilityTraits.contains(.button) }
                .compactMap { $0.accessibilityLabel }
            #expect(sentLabels.allSatisfy(buttons.contains), "control: the sent email's chips open their files: \(buttons)")
        }
        #expect(sentLabels == ["Attachment Agenda.pdf", "Attachment Map.png", "1 more attachments"], "control: the sent email's chips: \(sentLabels)")
        try await Self.withHosted(sending) { root in
            #expect(chipLabels(root) == sentLabels, "the Sending bubble shows the same chips: \(chipLabels(root))")
            let buttons = HostedAccessibility.elements(under: root)
                .filter { $0.accessibilityTraits.contains(.button) }
                .compactMap { $0.accessibilityLabel }
            #expect(!buttons.contains { $0.hasPrefix("Attachment ") || $0.hasSuffix("more attachments") },
                    "no chip of the Sending bubble is a button: \(buttons)")
            // Where they sit: under the bubble, above the "Sending" line, at the bubble's trailing
            // edge, as the sent email's chips sit under its bubble.
            let bubble = try #require(Self.frame(of: ChatUnsentReplyBubble.bubbleId, in: root), "control: the Sending bubble shows")
            let chips = try #require(Self.frame(of: AttachmentChipLabels.id, in: root), "the chips show")
            let status = try #require(HostedAccessibility.elements(under: root)
                .first { $0.accessibilityLabel == "Sending" }?.accessibilityFrame, "control: the Sending line shows")
            #expect(chips.minY >= bubble.maxY - 0.5, "the chips under the bubble: \(chips) \(bubble)")
            #expect(chips.maxY <= status.minY + 0.5, "the chips above the Sending line: \(chips) \(status)")
            #expect(abs(chips.maxX - bubble.maxX) <= 1, "the chips at the bubble's trailing edge: \(chips) \(bubble)")
            let offset = try firstChipOffset(root, bubbleId: ChatUnsentReplyBubble.bubbleId)
            #expect(abs(offset.top - sentOffset.top) <= 1 && abs(offset.trailing - sentOffset.trailing) <= 1,
                    "the first chip where the sent email's sits: \(offset), sent \(sentOffset)")
            // A chip still loading draws a spinner; a Sending chip has nothing to load.
            #expect(Self.spinners(in: root) == 0, "no spinner on a Sending chip: \(Self.spinners(in: root))")
        }
        // Control: the spinner count sees a spinner, the one of a bubble still being summarized.
        var summarizing = ChatUnsentReply(outboxId: "o-chips", status: .queued, sentAt: nil, holdUntil: nil,
                                          draftId: "d", instanceEpoch: "E1", textMessage: nil)
        summarizing.attachmentChips = extras
        try await Self.withHosted(VStack { ChatUnsentReplyBubble(reply: summarizing, retry: {}, delete: {}, undo: {}) }) { root in
            #expect(Self.spinners(in: root) == 1, "control: the Summarizing spinner is counted: \(Self.spinners(in: root))")
        }
    }

    @Test("A bubble whose summary is no longer coming shows its subject alone, without the spinner; one still to come shows both",
          arguments: [true, false])
    func onlyASummaryToComeShowsWork(isSummarizing: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let view = VStack {
            ChatBubbleView(item: Self.item(""), isGroup: false, extras: nil, isHighlighted: false, isSummarizing: isSummarizing, onOpen: {})
        }
        try await Self.withHosted(view) { root in
            #expect(Self.spinners(in: root) == (isSummarizing ? 1 : 0))
            let label = HostedAccessibility.labels(in: root).first { $0.hasPrefix("You said: ") }
            #expect(label == (isSummarizing ? "You said: Plans, summarizing" : "You said: Plans"))
        }
    }

    /// #2049: a sent email whose server copy has not been read shows the user's own files as the
    /// Sending bubble did, with nothing to tap: no section names a part to download yet.
    @Test("A just-sent email's bubble shows the user's own files as chips, none of them a button")
    func justSentBubbleShowsItsOwnFiles() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let files = ["Agenda.pdf", "Map.png", "Menu.txt"].enumerated().map { index, name in
            AttachmentInfo(filename: name, contentType: "application/octet-stream",
                           section: "\(ChatExtras.ownFileSectionPrefix)\(index)", size: 10, encoding: nil)
        }
        let extras = ChatMemberExtras(ChatExtras.make(attachments: files, icsText: nil))
        let view = VStack { ChatBubbleView(item: Self.item(Self.shortWords), isGroup: false, extras: extras, isHighlighted: false, onOpen: {}) }
        try await Self.withHosted(view) { root in
            let isChip = { (label: String) in label.hasPrefix("Attachment ") || label.hasSuffix("more attachments") }
            let chips = HostedAccessibility.labels(in: root).filter(isChip)
            #expect(chips == ["Attachment Agenda.pdf", "Attachment Map.png", "1 more attachments"], "the chips show: \(chips)")
            let buttons = HostedAccessibility.elements(under: root)
                .filter { $0.accessibilityTraits.contains(.button) }
                .compactMap { $0.accessibilityLabel }
            #expect(!buttons.contains(where: isChip), "no chip is a button: \(buttons)")
        }
    }

    /// The spinners drawn under `view`.
    private static func spinners(in view: UIView) -> Int {
        (view is UIActivityIndicatorView && !view.isHidden && view.alpha > 0 ? 1 : 0)
            + view.subviews.reduce(0) { $0 + spinners(in: $1) }
    }

    @Test("The Details pin takes the same size active or inactive; inactive, it is dimmed")
    func pinKeepsItsSize() {
        let fit = CGSize(width: Self.screenWidth, height: .greatestFiniteMagnitude)
        for color in [ChatDetailsPin.ownColor(on: Color.white), Theme.textSecondary] {
            let active = UIHostingController(rootView: ChatDetailsPin(isActive: true, color: color)).sizeThatFits(in: fit)
            let inactive = UIHostingController(rootView: ChatDetailsPin(isActive: false, color: color)).sizeThatFits(in: fit)
            #expect(active.width > 0 && active.height > 0, "control: the pin has a size: \(active)")
            #expect(active == inactive, "same size: active \(active), inactive \(inactive)")
        }
        let activeOpacity = ChatDetailsPin.opacity(isActive: true)
        let inactiveOpacity = ChatDetailsPin.opacity(isActive: false)
        #expect(activeOpacity == 1, "active: full")
        #expect(inactiveOpacity > 0 && inactiveOpacity < activeOpacity, "inactive: dimmed, still seen: \(inactiveOpacity)")
    }

    @Test("The stack is as wide as the wider of its words and its pin; the words at the leading edge, the pin under them at the trailing edge",
          arguments: [true, false])
    func stackPlacesThePin(wordsWider: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let spacing: CGFloat = 6
        let view = ChatBubbleStack(spacing: spacing) {
            Text(wordsWider ? Self.shortWords : "Ok").accessibilityIdentifier("words")
            Text("Details").font(.caption2).accessibilityIdentifier("pin")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("stack")
        try await Self.withHosted(view) { root in
            let words = try #require(Self.frame(of: "words", in: root), "control: the words show")
            let pin = try #require(Self.frame(of: "pin", in: root), "control: the pin shows")
            let stack = try #require(Self.frame(of: "stack", in: root), "control: the stack shows")
            #expect(abs(stack.width - max(words.width, pin.width)) <= 0.5, "as wide as the wider: \(stack.width), \(words.width), \(pin.width)")
            #expect(abs(words.minX - stack.minX) <= 0.5, "the words at the leading edge: \(words) in \(stack)")
            #expect(abs(pin.maxX - stack.maxX) <= 0.5, "the pin at the trailing edge: \(pin) in \(stack)")
            #expect(abs(pin.minY - words.maxY - spacing) <= 0.5, "the pin under the words: \(pin) \(words)")
            #expect(abs(stack.height - (words.height + spacing + pin.height)) <= 0.5, "as tall as both: \(stack.height)")
        }
    }

    // MARK: - Fixtures

    /// The user's own sent email, its summary `words`.
    private static func item(_ words: String) -> ChatThread.Item {
        var header = MessageHeader(
            messageId: "1", subject: "Plans", from: "Me", fromAddress: "me@example.com",
            to: "alex@example.com", date: Date(), snippet: "snippet",
            folderId: "acc1:Sent", accountId: "acc1", folderPath: "Sent", isInInbox: false)
        header.summaryTextMessage = words
        return ChatThread.Item(
            header: header, isOwn: true, sender: ChatThread.Person(address: "me@example.com", name: "Me"),
            repliedOnlyTo: nil, showsTimeStamp: false, showsUnreadLine: false)
    }

    // MARK: - Hosting

    /// Shows `view` in a window as wide as a phone and runs `body` once its elements are read.
    private static func withHosted(_ view: some View, _ body: @MainActor (UIView) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: screenWidth, height: 900)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await HostedAccessibility.withAutomation {
            for _ in 0..<50 where HostedAccessibility.identifiers(in: controller.view).isEmpty {
                try await Task.sleep(for: .milliseconds(100))
            }
            try await Task.sleep(for: .milliseconds(300))
            try await body(controller.view)
        }
    }

    /// The window frame of the element named `id`.
    private static func frame(of id: String, in view: UIView) -> CGRect? {
        HostedAccessibility.elements(under: view).first { HostedAccessibility.identifier(of: $0) == id }?.accessibilityFrame
    }
}
