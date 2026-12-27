/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import TipKit
@testable import TabMail

/// An app that has been used before: what it shows or asks once per install counts as shown and answered, so none of it
/// comes up over the screen a test hosts. A test run alone starts on a wiped simulator, where all of it is still due.
///
/// The marks are in the standard `UserDefaults`, and other suites set some of them to false. A suite that uses this runs
/// under `.processGlobalState`, as those suites do, and calls `restore()` in a `defer`.
@MainActor
struct UsedAppForTesting {
    private static let marks = [
        "hasLaunchedBefore", AgeAndTermsConsent.completedKey, "hasSeenPushConsent", ChatViewNewLookChoice.settledKey,
        AISummariesNotice.shownKey, TrialFeedback.askedKey, DatabaseUpgrade.noticeOfferedKey,
        ChatPillState.dictationPromptShownKey,
    ]

    private let before = Self.marks.map { ($0, UserDefaults.standard.object(forKey: $0)) }

    init() {
        Self.marks.forEach { UserDefaults.standard.set(true, forKey: $0) }
        // Tips stay off for the rest of the run. A touch closes one before it reaches anything else; a test's presses
        // don't touch, and nothing else can be presented while one is up. Closing a tip by name isn't enough: it can
        // still come up right after.
        Tips.hideAllTipsForTesting()
    }

    func restore() {
        for (key, value) in before { UserDefaults.standard.set(value, forKey: key) }
    }
}
