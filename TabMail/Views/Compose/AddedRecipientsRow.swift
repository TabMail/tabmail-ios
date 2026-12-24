/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The compose card's line for recipients the AI added (`AddedRecipients`, ADR-IOS-130): under the
/// Close/Send bar and outside the fields' scroll view, so it is in sight whenever Send is. It stays
/// until the user closes it or removes the address. The addresses are plain text, never a link. When
/// its lines need more than the row's share of the card, as at the largest text sizes, they scroll.
struct AddedRecipientsRow: View {
    @Binding var added: [AddedRecipients.Entry]
    @State private var showsAll = false

    private var fields: [(role: AddedRecipients.Role, addresses: [String])] {
        AddedRecipients.Role.allCases.compactMap { role in
            let addresses = added.filter { $0.role == role }.map(\.address)
            return addresses.isEmpty ? nil : (role, addresses)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "person.badge.plus")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                lines
                ScrollView { lines }
                    .scrollIndicatorsFlash(onAppear: true)
            }
            Button {
                added = []
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("addedRecipientsClose")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Theme.accent.opacity(0.06))
        // The card's width, also when a recipient field below is wider than it at a large text size.
        .containerRelativeFrame(.horizontal)
        .accessibilityElement(children: .contain)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(fields, id: \.role) { field in
                AddressText(
                    text: AddedRecipients.line(field.role, field.addresses, showsAll: showsAll), style: .caption1)
            }
            if !showsAll, fields.contains(where: { $0.addresses.count > AddedRecipients.addressesShown }) {
                Button("Show all") { showsAll = true }
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
