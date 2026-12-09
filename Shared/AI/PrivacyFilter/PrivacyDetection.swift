/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One value detection found in a sent text: what a placeholder replaces, and why.
struct PrivacyDetection: Equatable {
    /// A kind from the config (`LINK`, ...).
    let kind: String
    /// The UTF-16 range in the sent text that a placeholder replaces.
    let span: Range<Int>
    /// The span plus what made it a detection (a link's replaced label words, a cue). A cut never lands inside it.
    let evidence: Range<Int>
    /// The sent text at `span`, exactly as written.
    let original: String
    /// For a link, the site its placeholder shows; nil for no site.
    let site: String?
    /// The value also hidden wherever else it appears in the request, as read (without read-through characters,
    /// Markdown escapes and `&` entities), or nil when the original stays local. Set for a code, a password and a link;
    /// for a word of a hidden link's label only when the word is an identifier holding no email address, so a label's numbers,
    /// symbols and addresses stay local to that label. `original` keeps the written spelling for restore.
    let spread: String?
}
