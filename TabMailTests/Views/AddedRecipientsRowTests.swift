/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The compose card's line for recipients the AI added (ADR-IOS-130), on the real card a chat's request
/// opens, hosted in a window: it is there while Send is, it names whole addresses, and it goes when the
/// user closes it.
@Suite("The compose card names the recipients the AI added", .serialized, .processGlobalState)
@MainActor
struct AddedRecipientsRowTests {
    private static func request(
        to: [String], cc: [String] = [], bcc: [String] = [], named: [AddedRecipients.Entry] = [], shownInFull: String? = nil
    ) -> AgentToolRouter.ComposeRequest {
        AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: to, cc: cc, bcc: bcc, subject: "Agenda", body: "Hi Kim,\n\nHere it is.",
            origin: ComposeTestOrigin.inbox,
            added: .init(added: .init(named: named, shownInFull: shownInFull), ownWords: ["email Kim the agenda"]))
    }

    /// Opens `request`'s card in a window the size of a phone's screen.
    static func withCard(
        _ request: AgentToolRouter.ComposeRequest, textSize: DynamicTypeSize = .large,
        _ body: @MainActor (UIWindow) async throws -> Void
    ) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        var account = Account(emailAddress: "me@example.com", displayName: "Me", provider: .gmail)
        account.id = "added-recipients"
        let row = account
        try await pool.write { try row.insert($0) }
        let store = NavigationStore()
        store.accounts = [row]
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(
            rootView: request.composeView(account: row) { _ in }.environment(store).environment(\.hasTabMailSession, true)
                .dynamicTypeSize(textSize))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        try await body(window)
        window.rootViewController = nil
        try await Task.sleep(for: .milliseconds(300))
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// The labels in the card that draw an address in full, by the text they read as.
    private static func labels(_ view: UIView, _ matches: (String) -> Bool) -> [UILabel] {
        let own = (view as? UILabel).flatMap { label in label.accessibilityLabel.map(matches) == true ? [label] : nil } ?? []
        return own + view.subviews.flatMap { labels($0, matches) }
    }

    private static func scrollView(around view: UIView) -> UIScrollView? {
        sequence(first: view, next: \.superview).lazy.compactMap { $0 as? UIScrollView }.first
    }

    /// Whether `label` is as tall as all its lines.
    private static func showsAllItsLines(_ label: UILabel) -> Bool {
        label.numberOfLines == 0 && label.bounds.width > 0
            && label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude)).height <= label.bounds.height + 1
    }

    @Test("Every added address can be read, and the draft below keeps its place, at the usual and the largest text size",
          arguments: [DynamicTypeSize.large, .accessibility5])
    func everyLineCanBeRead(_ textSize: DynamicTypeSize) async throws {
        let cc = ["records", "accounts", "archive"].map { "\($0).office@mail.example.net" }
        let bcc = ["audit", "reports", "copies"].map { "\($0).office@mail.example.net" }
        try await Self.withCard(
            Self.request(to: ["Kim <kim@example.com>"], cc: cc, bcc: bcc,
                         named: cc.map { .init(role: .cc, address: $0) } + bcc.map { .init(role: .bcc, address: $0) }),
            textSize: textSize
        ) { window in
            @MainActor func lines() -> [UILabel] { Self.labels(window) { $0.hasPrefix("Added to") } }
            try await Self.waitUntil { lines().count == 2 }
            let shown = lines()
            #expect(shown.compactMap(\.accessibilityLabel) == [AddedRecipients.line(.cc, cc), AddedRecipients.line(.bcc, bcc)])
            #expect(shown.allSatisfy(Self.showsAllItsLines))
            let last = try #require(shown.last)
            let height = window.bounds.height
            guard textSize == .accessibility5 else {
                #expect(Self.scrollView(around: last) == nil, "the lines fit")
                #expect(last.convert(last.bounds, to: window).maxY < height / 2)
                return
            }
            let row = try #require(Self.scrollView(around: last), "the lines scroll")
            #expect(row.convert(row.bounds, to: window).maxY < height * 0.7, "the fields keep a share of the card")
            #expect(row.contentSize.height > row.bounds.height, "control: they don't fit")
            #expect(last.convert(last.bounds, to: row).maxY <= row.contentSize.height + 1, "the last line can be scrolled to")
        }
    }

    @Test("The row is as wide as the card, whatever a recipient field below needs", arguments: [DynamicTypeSize.large, .accessibility5])
    func rowKeepsToTheCard(_ textSize: DynamicTypeSize) async throws {
        try await HostedAccessibility.withAutomation {
            try await Self.withCard(Self.request(
                to: ["Kim Lee <kim@example.com>"], cc: ["Records <records@example.net>"], bcc: ["audit@example.net"],
                named: [.init(role: .cc, address: "records@example.net"), .init(role: .bcc, address: "audit@example.net")]),
                textSize: textSize
            ) { window in
                @MainActor func lines() -> [UILabel] { Self.labels(window) { $0.hasPrefix("Added to") } }
                try await Self.waitUntil { lines().count == 2 }
                #expect(lines().count == 2)
                let card = 0...window.bounds.width
                for line in lines() {
                    let frame = line.convert(line.bounds, to: window)
                    #expect(card.contains(frame.minX) && card.contains(frame.maxX), "\(frame)")
                }
                let close = try #require(HostedAccessibility.elements(under: window).first {
                    HostedAccessibility.identifier(of: $0) == "addedRecipientsClose"
                })
                #expect(card.contains(close.accessibilityFrame.minX), "\(close.accessibilityFrame)")
                // Close ends the row's side margin away from the card's edge: a row wider or narrower than the card moves it.
                let margin = card.upperBound - close.accessibilityFrame.maxX
                #expect(abs(margin - 14) <= 1, "\(margin)")
            }
        }
    }

    @Test("The line shows each field's added addresses until it is closed")
    func lineShowsAndCloses() async throws {
        try await HostedAccessibility.withAutomation {
            try await Self.withCard(Self.request(
                to: ["Kim <kim@example.com>"], cc: ["Kim's office <records@example.net>"], bcc: ["audit@example.net"],
                named: [.init(role: .cc, address: "records@example.net"), .init(role: .bcc, address: "audit@example.net")])
            ) { window in
                @MainActor func lines() -> [String] { HostedAccessibility.labels(in: window).filter { $0.hasPrefix("Added to") } }
                try await Self.waitUntil { lines().count == 2 }
                #expect(lines() == ["Added to Cc: records@example.net", "Added to Bcc: audit@example.net"])
                #expect(HostedAccessibility.activate("addedRecipientsClose", in: window))
                try await Self.waitUntil { lines().isEmpty }
                #expect(lines().isEmpty)
            }
        }
    }

    @Test("Show all names every added address of a longer list, and then is gone")
    func showAllNamesEveryone() async throws {
        let cc = (1...5).map { "person\($0)@example.net" }
        try await HostedAccessibility.withAutomation {
            try await Self.withCard(Self.request(
                to: ["Kim <kim@example.com>"], cc: cc, named: cc.map { .init(role: .cc, address: $0) })
            ) { window in
                @MainActor func labels() -> [String] { HostedAccessibility.labels(in: window) }
                @MainActor func lines() -> [String] { labels().filter { $0.hasPrefix("Added to") } }
                try await Self.waitUntil { labels().contains("Show all") }
                #expect(lines() == [AddedRecipients.line(.cc, cc)])
                #expect(lines() != [AddedRecipients.line(.cc, cc, showsAll: true)], "control: some are left out")
                #expect(HostedAccessibility.activate(labelled: "Show all", in: window))
                try await Self.waitUntil { !labels().contains("Show all") }
                #expect(lines() == [AddedRecipients.line(.cc, cc, showsAll: true)])
                #expect(!labels().contains("Show all"))
            }
        }
    }

    @Test("The address in To is drawn whole, on as many lines as it needs", arguments: [DynamicTypeSize.large, .accessibility3])
    func addressInToIsWhole(_ textSize: DynamicTypeSize) async throws {
        let address = "a.rather.long.address.for.the.records.office@accounts.records.example.net"
        try await Self.withCard(Self.request(to: ["Kim <\(address)>"], shownInFull: address), textSize: textSize) { window in
            @MainActor func labels() -> [UILabel] { Self.labels(window) { $0 == address } }
            try await Self.waitUntil { labels().contains { $0.bounds.height > 0 } }
            let label = try #require(labels().first)
            #expect(Self.showsAllItsLines(label))
            #expect(label.bounds.height > label.font.lineHeight * 1.5, "control: it needs more than one line")
            #expect(label.convert(label.bounds, to: window).maxX <= window.bounds.width)
        }
    }

    @Test("The one recipient nobody asked for shows its address in To, and no line")
    func oneRecipientShowsItsAddress() async throws {
        let address = "a.rather.long.address.for.the.records.office@accounts.records.example.net"
        try await HostedAccessibility.withAutomation {
            try await Self.withCard(Self.request(to: ["Kim <\(address)>"], shownInFull: address)) { window in
                @MainActor func labels() -> [String] { HostedAccessibility.labels(in: window) }
                try await Self.waitUntil { labels().contains("Remove \(address)") }
                #expect(labels().contains("Remove \(address)"), "\(labels())")
                #expect(!labels().contains { $0.hasPrefix("Added to") })
            }
            try await Self.withCard(Self.request(to: ["Kim <kim@example.com>"])) { window in
                @MainActor func labels() -> [String] { HostedAccessibility.labels(in: window) }
                try await Self.waitUntil { labels().contains("Remove Kim") }
                #expect(labels().contains("Remove Kim"), "control: a recipient the user asked for shows its name: \(labels())")
            }
        }
    }
}

/// An address the draft shows whole reads as itself on every width: a hyphen added at a line's end, or a
/// character left out, would name another domain (ADR-IOS-130).
@Suite("A whole address shows exactly its characters", .serialized)
@MainActor
struct AddressTextTests {
    private nonisolated static let addresses = [
        "kim.lee.office@mail.records.example.net",
        "kim@administration-headquarters.example.net",
        "representative@internationalcommunicationsadministration.example.net",
        "representative@internationalcommunicationsadministration-headquarters.example.net",
        "Added to Cc: records.office@mail.records.example.net, administration@example.net",
    ]

    /// Where the lines of `text` end at `width`, worked out from the width of each part alone: as many
    /// parts as fit, a part being what stands before the next dot, "@", hyphen or space; a part longer than a
    /// line starts one of its own and fills it. Nil when a line is so close to the edge that rounding
    /// decides.
    private static func lines(of text: String, width: CGFloat, font: UIFont) -> [String]? {
        var close = false
        func fits(_ line: String) -> Bool {
            let shown = line.hasSuffix(" ") ? String(line.dropLast()) : line
            let used = (shown as NSString).size(withAttributes: [.font: font]).width
            if abs(used - width) < 2 { close = true }
            return used <= width
        }
        var parts: [String] = []
        for character in text {
            if parts.isEmpty || ".@-".contains(character) || parts.last?.last == " " {
                parts.append(String(character))
            } else {
                parts[parts.count - 1].append(character)
            }
        }
        var lines = [""]
        for part in parts {
            if fits(lines[lines.count - 1] + part) { lines[lines.count - 1] += part; continue }
            if !lines[lines.count - 1].isEmpty { lines.append("") }
            if fits(part) { lines[lines.count - 1] = part; continue }
            for character in part {
                if !fits(lines[lines.count - 1] + String(character)) { lines.append("") }
                lines[lines.count - 1].append(character)
            }
        }
        return close ? nil : lines
    }

    /// What `text` draws at `width`, in the view the draft shows it in.
    private static func drawn(_ text: String, width: CGFloat) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: 200))
        let controller = UIHostingController(
            rootView: AddressText(text: text, style: .subheadline)
                .frame(width: width, height: 200, alignment: .topLeading).ignoresSafeArea())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 200)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return try #require(renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.pngData())
    }

    /// Drawn in one piece, the text looks as it does with its own characters put on their lines by hand,
    /// so nothing was added, left out or moved.
    @Test("Every line holds only the address's own characters, however narrow it is", arguments: addresses)
    func drawsItsOwnCharacters(_ text: String) throws {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        var wrapped = 0
        for width in stride(from: CGFloat(120), through: 360, by: 24) {
            guard let lines = Self.lines(of: text, width: width, font: font), lines.count > 1 else { continue }
            #expect(lines.joined() == text)
            #expect(!lines.dropLast().contains { $0.hasSuffix("-") }, "no line ends in the address's own hyphen: \(lines)")
            wrapped += 1
            let whole = try Self.drawn(text, width: width)
            let byHand = try Self.drawn(lines.joined(separator: "\n"), width: width)
            #expect(whole == byHand, "at \(width): \(lines)")
        }
        #expect(wrapped >= 4, "control: the text wrapped at \(wrapped) widths")
    }

    @Test("The marks that guide the lines are the two invisible ones")
    func addsOnlyInvisibleMarks() {
        for text in Self.addresses {
            let shown = AddressText.shown(text, font: .preferredFont(forTextStyle: .body)).string
            #expect(String(String.UnicodeScalarView(shown.unicodeScalars.filter { $0 != "\u{200B}" && $0 != "\u{2060}" })) == text)
        }
    }
}
