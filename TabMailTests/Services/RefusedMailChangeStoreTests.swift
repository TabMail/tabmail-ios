/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// ios#946, the owner's ruling on the warning: a change the mail server refused for good shows
/// one inbox banner per account, naming the gesture and the email when there is one change and
/// a count when several failed together, until dismissed; kept in memory only.
@Suite("Refused mail change warning")
@MainActor
struct RefusedMailChangeStoreTests {
    static let email = "someone@example.com"

    @Test("One change names the gesture and the subject")
    func oneChange() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "archive", subjects: ["Lunch plans"], emailCount: 1)
        guard store.accounts.count == 1, let entry = store.accounts.first else {
            Issue.record("one banner expected, got \(store.accounts.count)")
            return
        }
        #expect(entry.bannerText(email: Self.email)
                == "A mail change couldn't be made: archive on \u{201C}Lunch plans\u{201D}. The mail server refused the change.")
    }

    @Test("A change whose email is no longer held names the gesture only")
    func noSubject() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 1)
        #expect(store.accounts.first?.bannerText(email: Self.email)
                == "A mail change couldn't be made: flag. The mail server refused the change.")
    }

    @Test("Several changes of one account, in one operation or one after another, make one banner with a count")
    func severalCombine() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "mark as read", subjects: ["One", "Two"], emailCount: 2)
        store.record(accountId: "a", action: "flag", subjects: ["Three"], emailCount: 1)
        #expect(store.accounts.count == 1)
        #expect(store.accounts.first?.changes.count == 3)
        #expect(store.accounts.first?.bannerText(email: Self.email)
                == "3 mail changes couldn't be made in someone@example.com. The mail server refused them.")
    }

    @Test("Each account has its own banner, and Dismiss clears only its own")
    func perAccountDismiss() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "archive", subjects: ["One"], emailCount: 1)
        store.record(accountId: "b", action: "delete", subjects: ["Two"], emailCount: 1)
        #expect(store.accounts.map(\.id) == ["a", "b"])
        guard let first = store.accounts.first else { return }
        store.dismiss(first)
        #expect(store.accounts.map(\.id) == ["b"])
        store.record(accountId: "a", action: "archive", subjects: ["Three"], emailCount: 1)
        #expect(store.accounts.map(\.id) == ["b", "a"], "a change refused after Dismiss shows again")
        #expect(store.accounts.last?.changes.count == 1, "the dismissed changes do not come back")
    }

    @Test("An email the device no longer holds still counts")
    func unheldEmailsCount() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "archive", subjects: ["Only one held"], emailCount: 3)
        #expect(store.accounts.first?.changes.count == 3)
        store.record(accountId: "b", action: "archive", subjects: [], emailCount: 0)
        #expect(store.accounts.map(\.id) == ["a"], "an operation with no email warns nothing")
    }

    @Test("Every gesture on an email warns; a replied or forwarded mark and a draft do not",
          arguments: [
              (OperationType.archive, "archive"), (.delete, "delete"), (.markRead, "mark as read"),
              (.markUnread, "mark as unread"), (.markFlagged, "flag"), (.markUnflagged, "unflag"),
              (.setTag, "tag"), (.removeTag, "remove tag"), (.addUserLabel, "add label"),
              (.removeUserLabel, "remove label"),
          ])
    func gestureWords(type: OperationType, words: String) {
        #expect(RefusedMailChangeStore.action(for: type, destinationPath: nil) == words)
    }

    @Test("A move names its destination; no warning for a mark that follows a send, or a draft")
    func moveAndSilentKinds() {
        #expect(RefusedMailChangeStore.action(for: .move, destinationPath: "Receipts") == "move to Receipts")
        for type in [OperationType.markReplied, .markForwarded, .saveDraft, .deleteDraft] {
            #expect(RefusedMailChangeStore.action(for: type, destinationPath: nil) == nil, "\(type)")
        }
    }
}
