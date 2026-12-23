/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The card that asks to open a file shows its whole name and every detail (ADR-IOS-127).
/// Measured as laid out, since a cut line keeps its whole text for VoiceOver.
@Suite("File confirmation card shows the whole file")
@MainActor
struct FileConfirmationCardTests {
    private static func height(_ name: String, _ details: [String]) -> CGFloat {
        let confirmation = AgentToolRouter.ActionConfirmation(
            action: .attachmentOpen, emails: [], contacts: [], calendarEvents: [], templates: [],
            files: [.init(name: name, details: details)], onRespond: { _ in })
        return UIHostingController(rootView: ActionConfirmationCard(confirmation: confirmation))
            .sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)).height
    }

    private static let line = UIFont.preferredFont(forTextStyle: .caption2).lineHeight

    @Test("A name or a detail longer than the card is wide wraps, and every detail has its line")
    func everythingShows() {
        let plain = Self.height("a.pdf", ["1 MB"])
        let long = String(repeating: "Quarterly report ", count: 12)
        #expect(Self.height(long + ".pdf", ["1 MB"]) >= plain + 2 * Self.line)
        #expect(Self.height("a.pdf", ["In \"\(long)\""]) >= plain + 2 * Self.line)
        #expect(Self.height("a.pdf", ["1 MB", "From page 21"]) >= plain + Self.line)
    }
}
