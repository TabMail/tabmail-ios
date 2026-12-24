/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The compose card keeps to the screen at every text size, whoever the email is to (#2151): Close, Send
/// and the recipient fields can always be reached. The real card, hosted in a window the size of a phone's
/// screen (`AddedRecipientsRowTests.withCard`).
@Suite("The compose card keeps to the screen at every text size", .serialized, .processGlobalState)
@MainActor
struct ComposeCardWidthTests {
    /// What the To, Cc and Bcc fields hold: names of up to 20 characters, one longer, and an entry that
    /// is no address (a red chip).
    private static let recipients: [(to: String, cc: [String], bcc: [String])] = [
        ("Kim Lee <kim@example.com>", ["audit@example.net"], []),
        ("Christopher Andersen <chris@example.com>", [], ["audit@example.net"]),
        ("Christopher Alexander Andersen <chris@example.com>", [], []),
        ("Christopher Andersen", ["Kim Lee"], []),
    ]

    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test("Close, Send and the fields stay on the screen",
          arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility2, .accessibility3, .accessibility5], 0..<4)
    func cardStaysOnTheScreen(_ textSize: DynamicTypeSize, _ index: Int) async throws {
        let who = Self.recipients[index]
        let request = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [who.to], cc: who.cc, bcc: who.bcc, subject: "Agenda", body: "Hi,\n\nHere it is.",
            origin: ComposeTestOrigin.inbox)
        try await HostedAccessibility.withAutomation {
            try await AddedRecipientsRowTests.withCard(request, textSize: textSize) { window in
                @MainActor func frame(_ matches: (NSObject) -> Bool) -> CGRect? {
                    HostedAccessibility.elements(under: window).first(where: matches)?.accessibilityFrame
                }
                @MainActor func parts() -> [String: CGRect] {
                    var found: [String: CGRect] = [:]
                    found["Close"] = frame { $0.accessibilityLabel == "Close" }
                    for id in [ComposeView.sendButtonId, "recipientInput-to"] {
                        found[id] = frame { HostedAccessibility.identifier(of: $0) == id }
                    }
                    found["chip"] = frame { $0.accessibilityLabel?.hasPrefix("Remove ") == true }
                    return found
                }
                try await Self.waitUntil { parts().count == 4 }
                let shown = parts()
                #expect(shown.count == 4, "found only \(shown.keys.sorted())")
                let screen = 0...window.bounds.width
                for (part, frame) in shown {
                    #expect(screen.contains(frame.minX) && screen.contains(frame.maxX), "\(part) \(frame)")
                }
            }
        }
    }

    /// `red`: an entry that is no address, a red chip.
    @Test("At the usual text size a name that fits is shown whole", arguments: ["Kim Lee", "Christopher Andersen"], [false, true])
    func nameIsWhole(_ name: String, red: Bool) async throws {
        let label = red ? "\(name), not an email address" : name
        let request = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [red ? name : "\(name) <chris@example.com>"], cc: [], bcc: [], subject: "Agenda", body: "Hi",
            origin: ComposeTestOrigin.inbox)
        try await HostedAccessibility.withAutomation {
            try await AddedRecipientsRowTests.withCard(request) { window in
                @MainActor func shown() -> CGRect? {
                    HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == label }?.accessibilityFrame
                }
                try await Self.waitUntil { shown() != nil }
                let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
                let width = (name as NSString).size(withAttributes: [.font: font]).width
                let frame = try #require(shown(), "the chip shows the name")
                #expect(frame.width >= width - 1, "\(frame.width) of \(width)")
            }
        }
    }
}
