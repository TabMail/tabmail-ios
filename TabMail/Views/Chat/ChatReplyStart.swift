/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The inbox's Reply tag in the chat view (ADR-IOS-114): the chat opens, and once the AI Suggestion
/// it shows is ready, its compose card opens, as a tap on that suggestion opens it. The card opens
/// through the tap's own path (`ChatThreadView.openSuggestion`); this only decides when.
///
/// One request per Reply tap, bound to that open: taken at most once, and dropped unfired when the
/// open ends it (the user goes back, chooses another email, or opens a screen over the chat), when
/// something else comes up over the chat, when its newest email changes or when the user answers
/// in the field's own words, before the suggestion is ready. The open, not the chat's appearance,
/// says when the user left: on iPhone the collapsed split view sends a disappear to a chat it then
/// builds again for the same open (ADR-IOS-054), and the chat built again takes the request. A chat
/// off screen never fires it (`landed`). Whether something is up is read each time the request is
/// read, so a sheet still up when the chat lands drops it too. With no suggestion (the user's own
/// email, signed out, the AI failed) it never fires and the chat stays as it is.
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

    /// The open ended the request (the user went back, chose another email or opened a screen over
    /// the chat), or the user answered in the field, before the card opened.
    mutating func drop() {
        isPending = false
    }
}
