/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The From picker: a tap shows the user's mail accounts, the chosen one ticked, and a pick sets
/// `selection`. Compose's From row and the chat's "Reply to" / "Add recipient" sheet both use it,
/// so the account list and how a choice is made are the same in both. The caller shows it only
/// with more than one account; with one, it shows the sender with no picker, except in a compose card
/// whose email's account is gone, where the user picks also with one account left (#1622).
struct AccountFromPicker<Label: View>: View {
    let accounts: [Account]
    @Binding var selection: Account?
    @ViewBuilder let label: () -> Label

    @State private var isShowing = false

    var body: some View {
        Button {
            isShowing.toggle()
        } label: {
            label()
        }
        .tint(.primary)
        .popover(isPresented: $isShowing, arrowEdge: .top) {
            list.presentationCompactAdaptation(.popover)
        }
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(accounts, id: \.id) { acct in
                    Button {
                        selection = acct
                        isShowing = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .opacity(acct.id == selection?.id ? 1 : 0)
                                .frame(width: 16)
                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(acct.emailAddress)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // The address sits in its own scroll view, which VoiceOver would read apart from the row.
                    .accessibilityLabel(acct.emailAddress)
                    .accessibilityAddTraits(acct.id == selection?.id ? .isSelected : [])
                    .accessibilityIdentifier(AccountFromPickerIds.row)
                }
            }
        }
        .frame(minWidth: 250, maxHeight: 300)
    }
}

/// The picker's accessibility identifiers, as tests find them.
enum AccountFromPickerIds {
    static let row = "accountFromPickerRow"
}
