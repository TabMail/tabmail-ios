/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The inbox's Reply tag in the chat view (ADR-IOS-114): the chat opens, and once the AI Suggestion
/// it shows is ready, its compose card opens, as a tap on that suggestion opens it. The card opens
/// through the tap's own path (`ChatThreadView.openSuggestion`); this only decides when.
///
/// One request per Reply tap, bound to that open: taken at most once, and dropped unfired when the
/// chat leaves the screen, when something else comes up over it, or when its newest email changes
/// before the suggestion is ready. With no suggestion (the user's own email, signed out, the AI
/// failed) it never fires and the chat stays as it is.
struct ChatReplyStart: Equatable {
    /// What the chat shows now, read at each change.
    struct Input: Equatable {
        /// The open has landed (`didInitialScroll`) and the chat is on screen.
        let landed: Bool
        /// The chat's newest email.
        let newestId: String?
        /// The AI Suggestion shows as the ghost, with the suggestion its tap opens.
        let suggestionReady: Bool
        /// A card, sheet or picker is up over the chat.
        let presenting: Bool
    }

    /// The request still waits to be taken.
    private(set) var isPending: Bool
    /// The newest email the chat landed on: the request is for its AI Suggestion only.
    private var landedNewestId: String?

    init(requested: Bool) {
        isPending = requested
    }

    /// Whether the suggestion's card opens now. True at most once: taking the request ends it.
    mutating func take(_ input: Input) -> Bool {
        guard isPending, input.landed else { return false }
        if let landedNewestId, landedNewestId != input.newestId {
            isPending = false
            return false
        }
        landedNewestId = input.newestId
        if input.presenting {
            isPending = false
            return false
        }
        guard input.suggestionReady else { return false }
        isPending = false
        return true
    }

    /// The chat left the screen (closed, or a screen pushed over it) before the card opened.
    mutating func drop() {
        isPending = false
    }

    /// The Reply tag's request after a selection change: it stays only while its own open is the
    /// selection, so any other selection ends it and a later open of the same email is an ordinary one.
    static func requestedId(afterSelecting selectedId: String?, requested: String?) -> String? {
        selectedId == requested ? requested : nil
    }
}
