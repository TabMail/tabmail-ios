/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The first step on every text the filter sends: delete the characters the backend deletes before the model (the
/// configured code-point ranges). A value split by one of them would otherwise pass detection and reach the model
/// joined.
enum PrivacyTextDeletion {
    /// No surrogate handling is needed here: a Swift String holds no lone surrogate (one arrives as U+FFFD, which the
    /// backend keeps too), and every configured range is below 0xD800, so a valid pair is never touched.
    static func delete(from text: String, config: PrivacyFilterConfig.Deletion) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            !config.codePointRanges.contains { scalar.value >= $0[0] && scalar.value <= $0[1] }
        }
        return String(String.UnicodeScalarView(kept))
    }
}
