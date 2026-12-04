/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A group chat's avatar sits in the sender's name line (ios#1726).
///
/// THE SYSTEM PROPERTY pinned here: in a group chat an incoming bubble starts at the same leading edge
/// as in a two-person chat (and the user's own bubble at the same trailing edge), so the avatar takes no
/// column of its own; the avatar sits beside the sender's name, on its line, at the size the config
/// gives scaled with the name's text, at normal and accessibility text sizes; at accessibility sizes
/// the "(replied only to …)" label is still laid out in full below the name's line. The real bubble
/// draws it: a group chat's incoming name line is as tall as the avatar line, not the name alone.
@Suite("Chat group avatar in the name line", .serialized, .processGlobalState)
@MainActor
struct ChatGroupAvatarNameLineTests {
    private static let screenWidth: CGFloat = 390
    private static var column: CGFloat { screenWidth * ChatViewLayout.bubbleMaxWidthFraction }
    nonisolated private static let accessibilitySizes: [DynamicTypeSize] = DynamicTypeSize.allCases.filter(\.isAccessibilitySize)

    @Test("A group chat's bubble keeps a two-person chat's edge: incoming at the leading edge, the user's own at the trailing edge",
          arguments: [false, true], [DynamicTypeSize.large, .accessibility3])
    func bubbleKeepsTheTwoPersonEdge(isOwn: Bool, size: DynamicTypeSize) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        let item = Self.item(name: "Alex", onlyTo: nil, isOwn: isOwn)
        // Top-aligned, so the name line above the group bubble moves the bubble down by its full height.
        let group = try Self.host(
            ChatBubbleView(item: item, isGroup: true, extras: nil, isHighlighted: false, onOpen: {})
                .frame(maxHeight: .infinity, alignment: .top), size: size)
        defer { group.isHidden = true }
        let pair = try Self.host(
            ChatBubbleView(item: item, isGroup: false, extras: nil, isHighlighted: false, onOpen: {})
                .frame(maxHeight: .infinity, alignment: .top), size: size)
        defer { pair.isHidden = true }
        let nameOnly = Self.fittedSize(ChatSenderLine(item: item), size: size).height
        let avatarLine = max(nameOnly, Self.scaledAvatar(size))
        try await HostedAccessibility.withAutomation {
            let inGroup = try await Self.bubbleFrame(in: group)
            let inPair = try await Self.bubbleFrame(in: pair)
            if isOwn {
                #expect(abs(inGroup.maxX - inPair.maxX) <= 0.5, "own bubble moved: group \(inGroup), two-person \(inPair)")
                #expect(abs(inGroup.minY - inPair.minY) <= 0.5, "control: no name line over the user's own bubble")
            } else {
                #expect(inGroup.minY > inPair.minY + 1, "control: the group bubble has its name line: \(inGroup) vs \(inPair)")
                #expect(abs(inGroup.minX - inPair.minX) <= 0.5,
                        "the group bubble is indented: group \(inGroup), two-person \(inPair)")
                // The bubble's own name line carries the avatar: it is as tall as the avatar line,
                // which is taller than the name alone at every size.
                let drop = inGroup.minY - inPair.minY
                #expect(avatarLine - nameOnly > 1, "control: the avatar line is taller than the name alone")
                #expect(abs(drop - (avatarLine + Self.columnSpacing)) <= 1,
                        "no avatar in the bubble's name line: the bubble sits \(drop) lower, expected \(avatarLine + Self.columnSpacing)")
            }
        }
    }

    @Test("The avatar sits beside the name, on its line, at the config's size scaled with the name's text",
          arguments: [DynamicTypeSize.large, .accessibility3])
    func avatarSitsBesideTheName(size: DynamicTypeSize) throws {
        let item = Self.item(name: "Alex", onlyTo: nil)
        let with = Self.fittedSize(ChatSenderLine(item: item, showsAvatar: true), size: size)
        let without = Self.fittedSize(ChatSenderLine(item: item), size: size)
        let avatar = Self.scaledAvatar(size)
        let besideWidth = without.width + ChatViewLayout.nameLineAvatarGap + avatar
        let lineHeight = max(without.height, avatar)
        #expect(abs(with.width - besideWidth) <= 1, "not beside the name: \(with.width) wide, expected \(besideWidth)")
        #expect(abs(with.height - lineHeight) <= 1, "not on the name's line: \(with.height) tall, expected \(lineHeight)")
    }

    @Test("At every accessibility text size, with the avatar, the name keeps one line and the label is laid out in full below it",
          arguments: accessibilitySizes)
    func labelBelowTheAvatarLine(size: DynamicTypeSize) throws {
        let name = "Alexandra Montgomery-Fitzgerald Wellington"
        let only = ChatThread.OnlyTo(includesYou: true, people: [ChatThread.Person(address: "sam@example.com", name: "Sam")])
        let line = Self.fittedSize(ChatSenderLine(item: Self.item(name: name, onlyTo: only), showsAvatar: true), size: size)
        let oneLine = Self.fittedSize(Text("Ag").font(ChatSenderLine.nameFont), size: size).height
        let label = Self.fittedSize(Text("(replied only to \(only.label()))").font(.caption), size: size)
        let firstRow = max(oneLine, Self.scaledAvatar(size))
        let expected = firstRow + Self.stackSpacing + label.height
        #expect(line.width <= Self.column + 0.5, "the line is \(line.width) wide; the column is \(Self.column)")
        #expect(abs(line.height - expected) <= 1.5,
                "the name's line and the label below it: \(line.height) tall, expected \(expected)")
    }

    @Test("Source fence: the name line's avatar takes its size from the config, scaled with the name's text, starts the line, and shows for someone else's email in a group")
    func avatarSizeFromConfig() throws {
        let source = try String(contentsOf: Self.bubbleSource, encoding: .utf8)
        #expect(source.contains("@ScaledMetric(relativeTo: .footnote) private var avatarSize = ChatViewLayout.nameLineAvatarSize"))
        #expect(source.contains("ChatAvatar(person: item.sender, size: avatarSize)"))
        #expect(source.contains("private var nameLine: some View { ChatSenderLine(item: item, showsAvatar: showsSender) }"))
        #expect(source.contains("private var showsSender: Bool { isGroup && !item.isOwn }"))
        // The avatar comes first in the name line: before the name and its label.
        let withAvatar = try #require(source.range(of: "private func withAvatar"))
        let rest = source[withAvatar.upperBound...]
        let avatar = try #require(rest.range(of: "ChatAvatar(person: item.sender"))
        let line = try #require(rest.range(of: "line()"))
        #expect(avatar.lowerBound < line.lowerBound, "the avatar does not start the name line")
    }

    // MARK: - Fixtures

    /// `ChatSenderLine`'s stacked layout's spacing between the name's line and the label.
    private static let stackSpacing: CGFloat = 4
    /// `ChatBubbleView`'s column spacing between the name line and the bubble.
    private static let columnSpacing: CGFloat = 4
    private static let findWait: TimeInterval = 5

    private static var bubbleSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Views
            .deletingLastPathComponent() // TabMailTests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("TabMail/Views/Chat/ChatBubbleView.swift")
    }

    /// The avatar's size at `size`, as `@ScaledMetric(relativeTo: .footnote)` scales it.
    private static func scaledAvatar(_ size: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        return UIFontMetrics(forTextStyle: .footnote).scaledValue(for: ChatViewLayout.nameLineAvatarSize, compatibleWith: traits)
    }

    private static func item(name: String, onlyTo: ChatThread.OnlyTo?, isOwn: Bool = false) -> ChatThread.Item {
        var header = MessageHeader(
            messageId: "1", subject: "Plans", from: name, fromAddress: "alex@example.com",
            to: "me@example.com", date: Date(), snippet: "snippet",
            folderId: "acc1:INBOX", accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        header.summaryTextMessage = "See you there."
        return ChatThread.Item(
            header: header, isOwn: isOwn, sender: ChatThread.Person(address: "alex@example.com", name: name),
            repliedOnlyTo: onlyTo, showsTimeStamp: false, showsUnreadLine: false)
    }

    // MARK: - Hosting

    private static func host(_ view: some View, size: DynamicTypeSize) throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw HostingFailure("no UIWindowScene is available")
        }
        let controller = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: screenWidth, height: 1200)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return window
    }

    /// The bubble's frame on screen, read from its accessibility element (`ChatBubbleView.bubbleId`).
    private static func bubbleFrame(in window: UIWindow) async throws -> CGRect {
        let deadline = Date().addingTimeInterval(findWait)
        while Date() < deadline {
            let bubbles = HostedAccessibility.elements(under: window)
                .filter { HostedAccessibility.identifier(of: $0) == ChatBubbleView.bubbleId }
            if let bubble = bubbles.first, !bubble.accessibilityFrame.isEmpty { return bubble.accessibilityFrame }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw HostingFailure("no bubble found: \(HostedAccessibility.identifiers(in: window))")
    }

    private static func fittedSize(_ view: some View, size: DynamicTypeSize) -> CGSize {
        let controller = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        return controller.sizeThatFits(in: CGSize(width: column, height: .greatestFiniteMagnitude))
    }

    private struct HostingFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
