/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The email changes of one account the mail server refused for good (`RefusedMailChangeStore`),
/// laid out like the late calendar failure banner. Dismiss is its only button.
struct RefusedMailChangeBanner: View {
    let entry: RefusedMailChanges
    let email: String
    let onDismiss: () -> Void

    /// One banner to show: an account's refused changes and its address.
    struct Shown: Identifiable {
        let entry: RefusedMailChanges
        let email: String
        var id: String { entry.id }
    }

    /// The banners the inbox shows: those of the accounts it has, in the store's order. A removed
    /// account's changes show nothing.
    static func shown(_ entries: [RefusedMailChanges], accounts: [Account]) -> [Shown] {
        entries.compactMap { entry in
            accounts.first { $0.id == entry.id }.map { Shown(entry: entry, email: $0.emailAddress) }
        }
    }

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(entry.bannerText(email: email))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        // Tint the row only, not the bars above it (`InboxTrialReminder`).
        .background(Theme.errorBg, ignoresSafeAreaEdges: [])
        .foregroundStyle(Theme.errorFg)
    }
}
