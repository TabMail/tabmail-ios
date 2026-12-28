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
    /// The email the slot's push names (`pushedMessageId`): another id than the open turns the
    /// open's slot off with no change to the view tree, so no appearance callback runs.
    var pushedMessageId: String?
}

/// An email opened as the iPhone's list opens it (ADR-IOS-054): a three-column
/// `NavigationSplitView`, collapsed in a phone-sized window, whose content column's
/// `List(selection:)` is the open's only write, and whose detail column shows `MessageOpenView`
/// with the navigation's slot narrowed to that open, as `MailNavigationView` builds them. On the
/// phone the collapsed split view sends a screen opened this way a disappear right after it
/// appears and nothing after, while it stays on screen (ADR-IOS-054). Hosted here it does not send
/// it by itself, and no UIKit appearance transition on any of the host's view controllers delivers
/// it to SwiftUI, so a case sends it to the screen's own disappear handler
/// (`sendSpuriousDisappear`).
struct SelectionOpenSplitHost: View {
    @Bindable var model: SelectionOpenModel
    /// The list's rows, by email id.
    let rows: [String]
    @State private var folder: String? = SelectionOpenSplitHost.inbox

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
                        kind: .detail, selectedMessageId: $model.selected, pushedMessageId: $model.pushedMessageId,
                        pushedShowsAccount: $model.showsAccount, pagesOverEmail: .constant([])).opening([messageId]))
            } else {
                Text("Select a Message")
            }
        }
    }
}

extension SelectionOpenSplitHost {
    /// Sends the open the disappear the phone's collapsed split view sends right after the open,
    /// while it stays selected and on screen (ADR-IOS-054): the screen runs its own disappear
    /// handler (`chatScreenSpuriousDisappear`).
    @MainActor
    static func sendSpuriousDisappear() {
        NotificationCenter.default.post(name: .chatScreenSpuriousDisappear, object: nil)
    }
}
