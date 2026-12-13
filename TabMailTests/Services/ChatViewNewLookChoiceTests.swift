/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The one-time "new look" choice's record. When it is asked (existing installs only) is pinned
/// with the launch check, in `TabMailSessionStoreTests.newLookChoiceOnlyForAnExistingInstall`.
@Suite("Chat view — the new look choice")
struct ChatViewNewLookChoiceTests {
    private func withIsolatedDefaults(_ body: (UserDefaults) -> Void) {
        let name = "ChatViewNewLookChoiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        body(defaults)
        defaults.removePersistentDomain(forName: name)
    }

    @Test("trying the new look turns the chat view on and settles the choice")
    func tryWritesChatViewOn() {
        withIsolatedDefaults { defaults in
            defaults.set(false, forKey: ChatViewConfig.enabledKey)
            let choice = ChatViewNewLookChoice(defaults: defaults)
            #expect(choice.isDue(aiOn: true))
            choice.choose(chatView: true)
            #expect(defaults.object(forKey: ChatViewConfig.enabledKey) as? Bool == true)
            #expect(choice.isSettled)
            #expect(!choice.isDue(aiOn: true))
        }
    }

    @Test("keeping the classic view turns the chat view off and settles the choice")
    func keepWritesChatViewOff() {
        withIsolatedDefaults { defaults in
            let choice = ChatViewNewLookChoice(defaults: defaults)
            choice.choose(chatView: false)
            #expect(defaults.object(forKey: ChatViewConfig.enabledKey) as? Bool == false)
            #expect(!choice.isDue(aiOn: true))
        }
    }

    @Test("asking records nothing, and the debug reset asks again")
    func readingRecordsNothingAndResetAsksAgain() {
        withIsolatedDefaults { defaults in
            let choice = ChatViewNewLookChoice(defaults: defaults)
            #expect(!choice.isDue(aiOn: false))
            #expect(choice.isDue(aiOn: true))
            #expect(choice.isDue(aiOn: true))
            #expect(defaults.object(forKey: ChatViewConfig.enabledKey) == nil)
            choice.markSettled()
            #expect(!choice.isDue(aiOn: true))
            choice.reset()
            #expect(choice.isDue(aiOn: true))
        }
    }
}
