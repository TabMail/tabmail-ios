/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The one-time "TabMail has a new look" choice: an install that had the classic email view is
/// asked once whether to try the chat view (`ChatViewNewLookChoiceView`). A fresh install starts in
/// the chat view and is never asked: the launch check settles the choice on a fresh install
/// (`TabMailApp.prepareSessionStorageForLaunch`), so only an install that existed before is asked.
/// Until it answers, an existing install stays in the classic view (`keepClassicUntilAsked`), so AI
/// coming on mid-session, or a launch that is not asked yet, never opens the chat view unasked.
///
/// It is asked only while the chat view can be on (`ChatViewConfig.isAIOn`); an install with AI off
/// is asked at the first launch after AI comes on. The choice is read once per launch (`RootView`),
/// so it never replaces a screen the user is on. Demo mode, the tutorial and every onboarding gate
/// come before it in `RootView`; screenshot mode settles it (`ScreenshotMode.seedIfNeeded`).
struct ChatViewNewLookChoice {
    /// Set once the choice is made, or on a fresh install. Local, never synced.
    static let settledKey = "chatView.newLookChoice.settled"

    static let title = "TabMail has a new look"
    static let message = "Every email now opens as a chat of its thread."
    static let tryTitle = "Try the new look"
    static let keepTitle = "Keep the classic view"
    static let footnote = "You can switch any time in TabMail Settings > Enable Chat View."
    static let tryButtonId = "newLookChoice.try"
    static let keepButtonId = "newLookChoice.keep"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isSettled: Bool { defaults.bool(forKey: Self.settledKey) }

    /// The screen should show at this launch: the choice is not settled and the chat view can be
    /// on. Reading this records nothing.
    func isDue(aiOn: Bool) -> Bool {
        aiOn && !isSettled
    }

    /// An existing install, at each launch: until the choice is made, the Enable Chat View setting
    /// is off, so nothing shows or works in the chat view before the user has said yes.
    func keepClassicUntilAsked() {
        guard !isSettled else { return }
        defaults.set(false, forKey: ChatViewConfig.enabledKey)
    }

    /// A fresh install: never asked.
    func markSettled() {
        defaults.set(true, forKey: Self.settledKey)
    }

    /// The user's answer: writes the Enable Chat View setting (`ChatViewConfig.enabledKey`) and
    /// settles the choice.
    func choose(chatView: Bool) {
        defaults.set(chatView, forKey: ChatViewConfig.enabledKey)
        markSettled()
    }

    /// Debug menu: the choice is asked again at the next launch.
    func reset() {
        defaults.removeObject(forKey: Self.settledKey)
    }
}
