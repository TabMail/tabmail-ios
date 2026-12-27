/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// What a tapped notification's payload becomes. That the tap is then heard, on the main thread
/// whatever thread told it, is `SignalNotLostTests`.
@Suite("Notification deep link payload")
struct NotificationDeepLinkThreadingTests {

    // MARK: - Producer forwards accountId (regression for the dropped-accountId bug)

    @Test("nseMessageDeepLink forwards accountId into BOTH the repost and the cold-start link")
    func nseDeepLinkForwardsAccountId() {
        // The delivered notification carries the local Account.id (EmailNotificationBuilder).
        // The tap path MUST forward it or the wrong-account resolve + staging-direct tier
        // are dead (they gate on accountId). Regression: the old inline path reposted only
        // messageId.
        guard let (link, messageId, accountId, _) = NotificationDelegate.nseMessageDeepLink(
            from: ["messageId": "100", "provider": "imap", "accountId": "acc-uuid-1"]
        ) else {
            Issue.record("expected an NSE message deep link")
            return
        }
        #expect(messageId == "100")
        #expect(accountId == "acc-uuid-1",
                "accountId must be forwarded so the tap resolve can disambiguate accounts")
        guard case .message(let linkId, let linkAccountId, _) = link else {
            Issue.record("expected .message")
            return
        }
        #expect(linkId == "100")
        #expect(linkAccountId == "acc-uuid-1", "cold-start link must also carry accountId")
    }

    @Test("nseMessageDeepLink tolerates a legacy payload with no accountId")
    func nseDeepLinkLegacyNoAccountId() {
        guard let (link, messageId, accountId, _) = NotificationDelegate.nseMessageDeepLink(
            from: ["messageId": "100", "provider": "imap"]
        ) else {
            Issue.record("expected a deep link")
            return
        }
        #expect(messageId == "100")
        #expect(accountId == nil, "no accountId when the payload omits it")
        guard case .message(_, let linkAccountId, let linkRfc822MessageId) = link else {
            Issue.record("expected .message")
            return
        }
        #expect(linkAccountId == nil)
        #expect(linkRfc822MessageId == nil, "an older notification carries no Message-ID")
    }

    @Test("nseMessageDeepLink returns nil for a non-NSE-message notification")
    func nseDeepLinkRejectsNonMessage() {
        #expect(NotificationDelegate.nseMessageDeepLink(from: ["messageId": "100"]) == nil,
                "no provider marker → not an NSE new-mail tap")
        #expect(NotificationDelegate.nseMessageDeepLink(from: ["provider": "imap"]) == nil,
                "no messageId → not a message deep link")
        #expect(NotificationDelegate.nseMessageDeepLink(
            from: ["messageId": "100", "accountId": "acc-uuid-1", "hash": "h"]) == nil,
                "a reminder goes to the reminder branch, which records the tap")
        #expect(NotificationDelegate.nseMessageDeepLink(from: ["messageId": "", "accountId": ""]) == nil,
                "a reply notification that names no email opens no email")
    }
}
