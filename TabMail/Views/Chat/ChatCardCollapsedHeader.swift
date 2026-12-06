/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The chat's card of one email, scrolled: its header collapsed to one line, the email's subject,
/// above the body scrolling under it (ADR-IOS-114 decision 9). At rest the card shows the email's
/// full header (sender, To, tag, subject) and no bar.
struct ChatCardCollapsedHeader: View {
    let subject: String

    static let accessibilityIdentifier = "chatCard.collapsedHeader"

    var body: some View {
        Text(subject)
            .font(.subheadline)
            .fontWeight(.semibold)
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, ChatViewLayout.cardCollapsedHeaderTopPadding)
            .padding(.bottom, ChatViewLayout.cardCollapsedHeaderBottomPadding)
            .background(Theme.cardBackground)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(Self.accessibilityIdentifier)
    }
}
