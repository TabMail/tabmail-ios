/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// Whether a let-go sideways swipe on the chat's card of one email closes it (ADR-IOS-114
/// decision 9): either way, once the user finished it past `cardSwipeCloseDistance` or faster than
/// `swipeFlickVelocity` (a finger held still before it lifted has no speed, `ChatHorizontalPan.letGo`).
/// A swipe the system cancelled never closes it.
enum ChatCardSwipe {
    static func closes(travel: CGFloat, velocity: CGFloat, finished: Bool) -> Bool {
        guard finished else { return false }
        return abs(travel) >= ChatViewLayout.cardSwipeCloseDistance
            || abs(velocity) >= ChatViewLayout.swipeFlickVelocity
    }

    /// What the card's swipe holds the interaction freeze under (`ChatSwipeHold`), apart from the
    /// ids the chat's bubble swipes hold it under.
    static func holdId(_ stableId: String) -> String {
        "chat-card:\(stableId)"
    }
}

/// The chat's card of one email follows a sideways drag and closes when it is let go
/// (`ChatCardSwipe.closes`); otherwise it springs back. It uses the chat's own sideways pan
/// (`ChatHorizontalPan`), so a vertical drag still scrolls the email and pulls the sheet down.
/// Off (`isOn` false, the inbox detail), it leaves its content as it is.
struct ChatCardSwipeToClose: ViewModifier {
    let isOn: Bool
    /// The card's email (`MessageHeader.stableId`).
    let stableId: String
    @State private var travel: CGFloat = 0
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        if isOn {
            content
                .offset(x: travel)
                .gesture(ChatHorizontalPan(
                    holdId: ChatCardSwipe.holdId(stableId),
                    shouldBegin: { _, _ in true },
                    changed: { travel = $0 },
                    ended: { velocity, finished in
                        if ChatCardSwipe.closes(travel: travel, velocity: velocity, finished: finished) {
                            dismiss()
                        } else {
                            withAnimation(.spring(response: ChatViewLayout.swipeSpringResponse)) { travel = 0 }
                        }
                    }))
                // A card closed mid-swipe or while its swipe settles lets the data it held through.
                .onDisappear { ChatSwipeHold.shared.releaseNow(ChatCardSwipe.holdId(stableId)) }
        } else {
            content
        }
    }
}
