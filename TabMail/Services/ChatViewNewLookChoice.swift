/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI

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
    /// The footnote, in two lines on purpose: the settings path stays whole on its own line.
    static let footnoteLead = "You can switch any time in"
    static let footnotePath = "TabMail Settings > Enable Chat View."
    /// The path's line shrinks to this scale before it would wrap, at the standard text sizes.
    static let footnotePathMinScale: CGFloat = 0.8
    static let tryButtonId = "newLookChoice.try"
    /// The screen's preview of the chat view: a static mock thread with sample people and words
    /// (`ChatViewNewLookPreview`), never the user's mail.
    static let previewMessages: [(sender: String?, initial: String, colorIndex: Int, text: String)] = [
        ("Maya", "M", 3, "Can we move Friday's review to 3 pm?"),
        ("Sam", "S", 1, "3 pm works for me."),
        (nil, "", 0, "Done, it's moved to 3 pm."),
    ]
    /// The preview card's widest size, its inner padding and corner, and the gap a bubble keeps
    /// from the far side. Its text stops growing at `previewMaxTypeSize`: it is a picture, hidden
    /// from VoiceOver, and the words below it say what it shows.
    static let previewMaxWidth: CGFloat = 320
    static let previewPadding: CGFloat = 14
    static let previewCornerRadius: CGFloat = 20
    static let previewBubbleInset: CGFloat = 40
    static let previewMaxTypeSize: DynamicTypeSize = .xLarge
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
