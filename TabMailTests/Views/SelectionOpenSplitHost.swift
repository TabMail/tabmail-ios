/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
@testable import TabMail

/// What a `SelectionOpenSplitHost` shows: the email selected in its list, which opens it.
@MainActor @Observable
final class SelectionOpenModel {
    var selected: String?
    /// A screen pushed over the open, as the account page is (`pushedShowsAccount`).
    var showsAccount = false
    /// How often the open got `onAppear` and `onDisappear`: a case reads that the split view sent
    /// its disappear while the open stayed selected, which is the case's premise.
    var appeared = 0
    var disappeared = 0
}

/// An email opened as the iPhone's list opens it (ADR-IOS-054): a three-column
/// `NavigationSplitView`, collapsed in a phone-sized window, whose content column's
/// `List(selection:)` is the open's only write, and whose detail column shows `MessageOpenView`
/// with the navigation's slot narrowed to that open, as `MailNavigationView` builds them. The collapsed split view sends
/// a screen opened this way a disappear right after it appears and nothing after, while it stays
/// on screen.
struct SelectionOpenSplitHost: View {
    @Bindable var model: SelectionOpenModel
    /// The list's rows, by email id.
    let rows: [String]
    @State private var folder: String? = SelectionOpenSplitHost.inbox
    @State private var pushedMessageId: String?

    static let inbox = "inbox"
    /// What the screen pushed over the open shows.
    static let accountPage = "Account page"

    var body: some View {
        NavigationSplitView {
            List(selection: $folder) { Text("Inbox").tag(Self.inbox) }
        } content: {
            List(selection: $model.selected) {
                ForEach(rows, id: \.self) { Text($0).tag($0) }
            }
            .navigationDestination(isPresented: $model.showsAccount) { Text(Self.accountPage) }
        } detail: {
            if let messageId = model.selected {
                MessageOpenView(messageId: messageId)
                    .environment(\.chatNavigationSlot, ChatNavigationSlot(
                        kind: .detail, selectedMessageId: $model.selected, pushedMessageId: $pushedMessageId,
                        pushedShowsAccount: $model.showsAccount).opening([messageId]))
                    .onAppear { model.appeared += 1 }
                    .onDisappear { model.disappeared += 1 }
            } else {
                Text("Select a Message")
            }
        }
    }
}
