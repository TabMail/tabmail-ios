/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// A page opened over the email the selection shows: the email of a link in it, or the account page.
/// It goes on the email column's own navigation stack (`MailNavigationView.pagesOverEmail`).
struct PageOverEmail: Hashable {
    enum Content: Hashable { case email(String), account }
    let content: Content
    /// Its place on the stack, so an email opened twice is two pages and only the top one shows.
    let depth: Int
}

/// Where the app's navigation shows an opened email's screen, read live from the navigation's
/// own state (ADR-IOS-054): the selection that fills the detail column, the push of an email pill's
/// email, or a page opened over the selected email (`MailNavigationView`). Whether that screen is on
/// screen comes from here, never from its own appear and disappear: on iPhone the collapsed split
/// view sends a screen opened by the selection a disappear right after it appears, and nothing
/// after, while it stays on screen.
///
/// The bindings are the navigation's own `@State`, so a read returns the value at that moment,
/// in a body and in an `onDisappear` alike: a screen leaving reads that it no longer shows. A slot
/// shows only the open it was made for (`opens`): a screen replaced by another email's (a new
/// selection, a notification) reads that it no longer shows, though the slot is still filled.
struct ChatNavigationSlot {
    enum Kind {
        /// The detail column's selection (a row tap, a notification).
        case detail
        /// The push of an email pill's email over the content column.
        case pushed
        /// An email opened over the selected one, on the email column's stack.
        case overEmail(PageOverEmail)
    }

    let kind: Kind
    let selectedMessageId: Binding<String?>
    let pushedMessageId: Binding<String?>
    let pushedShowsAccount: Binding<Bool>
    let pagesOverEmail: Binding<[PageOverEmail]>
    /// The ids the open this slot was made for goes by in the navigation: the one it opened on and
    /// the one its email moved to (`OpenedMessage`). Empty until the open sets them (`opening`).
    private(set) var opens: Set<String> = []

    init(kind: Kind, selectedMessageId: Binding<String?>, pushedMessageId: Binding<String?>,
         pushedShowsAccount: Binding<Bool>, pagesOverEmail: Binding<[PageOverEmail]>) {
        self.kind = kind
        self.selectedMessageId = selectedMessageId
        self.pushedMessageId = pushedMessageId
        self.pushedShowsAccount = pushedShowsAccount
        self.pagesOverEmail = pagesOverEmail
    }

    /// This slot for the open that goes by `ids` in the navigation.
    func opening(_ ids: Set<String>) -> ChatNavigationSlot {
        var slot = self
        slot.opens = ids
        return slot
    }

    /// Whether the navigation shows this slot's open now: the selection is the open's, with
    /// nothing pushed over it, or the pushed email is, with the account page not pushed over it, or
    /// the page is the top one of the email column's stack.
    var shows: Bool {
        switch kind {
        case .detail:
            selectedMessageId.wrappedValue.map { opens.contains($0) } == true
                && pushedMessageId.wrappedValue == nil && !pushedShowsAccount.wrappedValue
                && pagesOverEmail.wrappedValue.isEmpty
        case .pushed:
            pushedMessageId.wrappedValue.map { opens.contains($0) } == true && !pushedShowsAccount.wrappedValue
        case .overEmail(let page):
            pagesOverEmail.wrappedValue.last == page
        }
    }

    /// Closes what the navigation opened over this slot's page, as Back does step by step. False: the
    /// page is no longer open.
    func comeBack() -> Bool {
        switch kind {
        case .detail:
            guard selectedMessageId.wrappedValue.map({ opens.contains($0) }) == true,
                  pushedMessageId.wrappedValue == nil, !pushedShowsAccount.wrappedValue else { return false }
            pagesOverEmail.wrappedValue = []
        case .pushed:
            // Only the account page is pushed over it, and takes its place: no page to come back to.
            return false
        case .overEmail(let page):
            guard let index = pagesOverEmail.wrappedValue.firstIndex(of: page) else { return false }
            pagesOverEmail.wrappedValue = Array(pagesOverEmail.wrappedValue[...index])
        }
        return true
    }
}

private struct ChatNavigationSlotKey: EnvironmentKey {
    static let defaultValue: ChatNavigationSlot? = nil
}

extension EnvironmentValues {
    /// The navigation slot an opened email's screen fills (`ChatNavigationSlot`), set by the app's
    /// navigation on the detail column and on an email pill's push, and narrowed to its open by
    /// the open's content (`opening`). The screen (`ChatThreadView`, `MessageDetailView`) reads it
    /// and clears it for what it presents, so a chat in a cover over it decides by its own
    /// appearance. Nil for every other host (search, reminders, a plain stack).
    var chatNavigationSlot: ChatNavigationSlot? {
        get { self[ChatNavigationSlotKey.self] }
        set { self[ChatNavigationSlotKey.self] = newValue }
    }
}

#if DEBUG
extension Notification.Name {
    /// Test seam, debug builds only: every `ChatThreadView` and `MessageDetailView` in the window,
    /// a covered one included, runs its own disappear handler, as for the disappear the iPhone's collapsed split view sends a
    /// screen opened by the selection right after it appears (ADR-IOS-054). A hosted split view
    /// does not send that disappear, and no UIKit appearance transition a test can run delivers it
    /// to SwiftUI, so the tests send it here.
    static let chatScreenSpuriousDisappear = Notification.Name("chatScreenSpuriousDisappear")
}
#endif
