/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import UIKit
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
/// with the navigation's slot narrowed to that open, as `MailNavigationView` builds them. On the
/// phone the collapsed split view sends a screen opened this way a disappear right after it
/// appears and nothing after, while it stays on screen (ADR-IOS-054). Hosted here it does not send
/// it by itself, so a case drives it (`sendSpuriousDisappear`).
struct SelectionOpenSplitHost: View {
    @Bindable var model: SelectionOpenModel
    /// The list's rows, by email id.
    let rows: [String]
    @State private var folder: String? = SelectionOpenSplitHost.inbox
    @State private var pushedMessageId: String?

    static let inbox = "inbox"
    /// What the screen pushed over the open shows.
    static let accountPage = "Account page"
    /// What a shown email screen holds: the chat's field Send, the email screen's pill.
    static let screenMarkers: Set<String> = ["chatSend", "chatPill"]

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

extension SelectionOpenSplitHost {
    /// Sends the open a disappear while it stays selected and on screen, as the phone's collapsed
    /// split view does right after the open (ADR-IOS-054): UIKit's appearance transition, with no
    /// transition back, on the view controllers whose view holds one of `markers` (accessibility
    /// identifiers), deepest first, until `fired` reads that the open got its disappear. Returns
    /// the view controller that sent it, or nil with every one tried.
    @MainActor
    static func sendSpuriousDisappear(
        under root: UIViewController, showing markers: Set<String>, fired: @MainActor () -> Bool
    ) async throws -> (sentBy: String?, tried: [String]) {
        var holding: [(depth: Int, controller: UIViewController)] = []
        var pending: [(depth: Int, controller: UIViewController)] = [(0, root)]
        while let next = pending.popLast() {
            let controller = next.controller
            if controller.isViewLoaded, !markers.isDisjoint(with: HostedAccessibility.identifiers(in: controller.view)) {
                holding.append(next)
            }
            pending.append(contentsOf: controller.children.map { (next.depth + 1, $0) })
            if let presented = controller.presentedViewController { pending.append((next.depth + 1, presented)) }
        }
        var tried: [String] = []
        for candidate in holding.sorted(by: { $0.depth > $1.depth }) {
            let name = "\(type(of: candidate.controller))@\(candidate.depth)"
            tried.append(name)
            candidate.controller.beginAppearanceTransition(false, animated: false)
            candidate.controller.endAppearanceTransition()
            for _ in 0..<5 {
                if fired() { return (name, tried) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        return (nil, tried)
    }
}
