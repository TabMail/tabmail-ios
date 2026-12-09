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
    /// Whether the original is also hidden wherever else it appears in the request. True for a link; for a word of a
    /// hidden link's label only when the word is an identifier or a link with a private part of its own, so a label's
    /// numbers and symbols stay local to that label.
    let spreads: Bool
}
