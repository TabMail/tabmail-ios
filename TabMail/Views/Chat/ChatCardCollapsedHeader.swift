/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The chat's card of one email, scrolled: its header collapsed to one line, the sender and the
/// time, above the body scrolling under it (ADR-IOS-114 decision 9). At rest the card shows the
/// email's full header (sender, To, tag, subject) and no bar.
struct ChatCardCollapsedHeader: View {
    let sender: String
    let date: Date

    static let accessibilityIdentifier = "chatCard.collapsedHeader"

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(sender)
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Spacer()
            Text(MessageViewHelpers.formatShortDate(date))
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal)
        .padding(.top, ChatViewLayout.cardCollapsedHeaderTopPadding)
        .padding(.bottom, ChatViewLayout.cardCollapsedHeaderBottomPadding)
        .frame(maxWidth: .infinity)
        .background(Theme.cardBackground)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(Self.accessibilityIdentifier)
    }
}
