/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// ios#946, the ruling on the warning: a change the mail server refused for good shows in one
/// inbox banner per account, one line per change naming the gesture and the email (or how many
/// emails), until dismissed; kept in memory only.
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

    /// The second of two waiting changes names a row the device never held (ios#2089).
    @Test("A later change of an email already named names it too, until its account's banner is dismissed")
    func laterChangeKeepsTheSubject() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "move", subjects: ["Lunch plans"], emailCount: 1, emailId: "m1")
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 1, emailId: "m1")
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 1, emailId: "m2")
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 1)
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 2, emailId: "m1")
        store.record(accountId: "b", action: "flag", subjects: [], emailCount: 1, emailId: "m1")
        #expect(store.accounts.map { $0.changes.map(\.line) } == [
            ["move on \u{201C}Lunch plans\u{201D}", "flag on \u{201C}Lunch plans\u{201D}", "flag", "flag", "flag on 2 emails"],
            ["flag"],
        ], "only the same email of the same account takes the subject")
        guard let first = store.accounts.first else { return }
        store.dismiss(first)
        store.record(accountId: "a", action: "flag", subjects: [], emailCount: 1, emailId: "m1")
        #expect(store.accounts.last?.changes.map(\.line) == ["flag"], "Dismiss forgets the subjects")
    }

    @Test("A change on several emails says how many, held or not")
    func severalEmailsOneChange() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "archive", subjects: ["Only one held"], emailCount: 3)
        #expect(store.accounts.first?.changes == [RefusedMailChange(action: "archive", subject: "", emailCount: 3)])
        #expect(store.accounts.first?.bannerText(email: Self.email)
                == "A mail change couldn't be made: archive on 3 emails. The mail server refused the change.")
        store.record(accountId: "b", action: "archive", subjects: [], emailCount: 0)
        #expect(store.accounts.map(\.id) == ["a"], "an operation with no email warns nothing")
    }

    @Test("Two changes of one account show both")
    func twoChangesOneBanner() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "flag", subjects: ["Lunch plans"], emailCount: 1)
        store.record(accountId: "a", action: "archive", subjects: ["Invoice"], emailCount: 1)
        #expect(store.accounts.first?.bannerText(email: Self.email) == """
            Mail changes couldn't be made in someone@example.com. The mail server refused them:
            \u{2022} flag on \u{201C}Lunch plans\u{201D}
            \u{2022} archive on \u{201C}Invoice\u{201D}
            """)
    }

    @Test("Several changes of one account make one banner with a line for each, naming its email")
    func severalChangesOneBanner() {
        let store = RefusedMailChangeStore()
        store.record(accountId: "a", action: "flag", subjects: ["Lunch plans"], emailCount: 1)
        store.record(accountId: "a", action: "mark as read", subjects: ["Garden", "Trip"], emailCount: 2)
        store.record(accountId: "a", action: "archive", subjects: ["Invoice"], emailCount: 1)
        #expect(store.accounts.count == 1)
        #expect(store.accounts.first?.bannerText(email: Self.email) == """
            Mail changes couldn't be made in someone@example.com. The mail server refused them:
            \u{2022} flag on \u{201C}Lunch plans\u{201D}
            \u{2022} mark as read on 2 emails
            \u{2022} archive on \u{201C}Invoice\u{201D}
            """)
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

    @Test("The inbox shows the banners of the accounts it has, in order, with their addresses")
    func inboxShowsItsAccounts() {
        let store = RefusedMailChangeStore()
        var kept = Account(emailAddress: "kept@example.com", displayName: "Kept", provider: .imap)
        kept.id = "kept"
        var other = Account(emailAddress: "other@example.com", displayName: "Other", provider: .gmail)
        other.id = "other"
        store.record(accountId: "other", action: "flag", subjects: ["One"], emailCount: 1)
        store.record(accountId: "removed", action: "archive", subjects: ["Two"], emailCount: 1)
        store.record(accountId: "kept", action: "delete", subjects: ["Three"], emailCount: 1)
        let shown = RefusedMailChangeBanner.shown(store.accounts, accounts: [kept, other])
        #expect(shown.map(\.id) == ["other", "kept"], "a removed account's changes show nothing")
        #expect(shown.map(\.email) == ["other@example.com", "kept@example.com"])
        guard let first = shown.first else { return }
        store.dismiss(first.entry)
        #expect(RefusedMailChangeBanner.shown(store.accounts, accounts: [kept, other]).map(\.id) == ["kept"])
    }

    @Test("Every gesture on an email warns; a replied or forwarded mark and a draft do not",
          arguments: [
              (OperationType.archive, "archive"), (.delete, "delete"), (.move, "move"), (.markRead, "mark as read"),
              (.markUnread, "mark as unread"), (.markFlagged, "flag"), (.markUnflagged, "unflag"),
              (.setTag, "tag"), (.removeTag, "remove tag"), (.addUserLabel, "add label"),
              (.removeUserLabel, "remove label"),
          ])
    func gestureWords(type: OperationType, words: String) {
        #expect(RefusedMailChangeStore.action(for: type) == words)
    }

    @Test("No warning for a mark that follows a send, or a draft")
    func silentKinds() {
        for type in [OperationType.markReplied, .markForwarded, .saveDraft, .deleteDraft] {
            #expect(RefusedMailChangeStore.action(for: type) == nil, "\(type)")
        }
    }
}
