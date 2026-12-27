/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import UserNotifications
@testable import TabMail

struct NotificationCleanupServiceTests {

    // MARK: - Helpers

    private func snap(
        id: String,
        secondsAgo: TimeInterval,
        level: UNNotificationInterruptionLevel = .active,
        provider: String? = nil,
        accountEmail: String? = nil,
        reconnectState: String? = nil,
        relativeTo now: Date
    ) -> DeliveredNotificationSnapshot {
        DeliveredNotificationSnapshot(
            identifier: id,
            date: now.addingTimeInterval(-secondsAgo),
            interruptionLevel: level,
            providerTag: provider,
            accountEmail: accountEmail,
            reconnectState: reconnectState
        )
    }

    private let now = Date()
    private let noPushHealth: [String: Date] = [:]

    // MARK: - Active bucket

    @Test func activeUnderTTL_keptInBothModes() {
        let s = snap(id: "a", secondsAgo: 60, level: .active, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }

    @Test func activeOverTTL_removedInBothModes() {
        let s = snap(id: "a", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1, level: .active, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth) == ["a"])
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth) == ["a"])
    }

    @Test func activeAtExactTTLBoundary_removed() {
        let s = snap(id: "edge", secondsAgo: NotificationCleanupConfig.activeTTLSeconds, level: .active, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth) == ["edge"])
    }

    // MARK: - Passive bucket

    @Test func passiveUnderTTL_keptInTimeMode_removedInForegroundMode() {
        let s = snap(id: "p", secondsAgo: 60, level: .passive, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth) == ["p"])
    }

    @Test func passiveOverTTL_removedInBothModes() {
        let s = snap(id: "p", secondsAgo: NotificationCleanupConfig.passiveTTLSeconds + 1, level: .passive, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth) == ["p"])
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth) == ["p"])
    }

    // MARK: - Denylist: consent_error

    @Test func consentErrorActive_neverRemoved_evenWhenAged() {
        let s = snap(id: "c", secondsAgo: 999_999, level: .active, provider: "consent_error", relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }

    @Test func consentErrorPassive_neverRemoved_evenOnForeground() {
        let s = snap(id: "c", secondsAgo: 60, level: .passive, provider: "consent_error", relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }

    @Test func unknownProviderTag_treatedNormally() {
        let s = snap(id: "x", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1, level: .active, provider: "some_future_tag", relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth) == ["x"])
    }

    // MARK: - imap_reconnect: conditional exclusion

    @Test func reconnect_noPushHealth_kept() {
        let s = snap(id: "r", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 999,
                     level: .passive, provider: "imap_reconnect", accountEmail: "a@x.com", relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }

    @Test func reconnect_pushHealthOlderThanNotification_kept() {
        // Real push BEFORE this reconnect — doesn't prove current reconnect succeeded.
        let priorPush = now.addingTimeInterval(-300)
        let s = snap(id: "r", secondsAgo: 60, level: .passive, provider: "imap_reconnect",
                     accountEmail: "a@x.com", relativeTo: now)
        let health = ["a@x.com": priorPush]
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: health).isEmpty)
    }

    @Test func reconnect_pushHealthAfterNotification_swept() {
        // Reconnect 5 min ago, real push 60s ago → push restored AFTER reconnect.
        let s = snap(id: "r", secondsAgo: 300, level: .passive, provider: "imap_reconnect",
                     accountEmail: "a@x.com", relativeTo: now)
        let realPushAt = now.addingTimeInterval(-60)
        let health = ["a@x.com": realPushAt]
        // Time-mode: exclusion released, but reconnect is 5min < 1h TTL → still kept.
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: health).isEmpty)
        // FG-mode: exclusion released + passiveAllAges → swept.
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: health) == ["r"])
    }

    @Test func reconnect_aged_pushHealthFresh_swept() {
        let s = snap(id: "r", secondsAgo: NotificationCleanupConfig.passiveTTLSeconds + 1,
                     level: .passive, provider: "imap_reconnect",
                     accountEmail: "a@x.com", relativeTo: now)
        let realPushAt = now.addingTimeInterval(-60)
        let health = ["a@x.com": realPushAt]
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: health) == ["r"])
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: health) == ["r"])
    }

    @Test func reconnect_perAccountIsolation() {
        let s = snap(id: "rA", secondsAgo: 60, level: .passive, provider: "imap_reconnect",
                     accountEmail: "a@x.com", relativeTo: now)
        let healthB = ["b@x.com": now.addingTimeInterval(-10)]
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: healthB).isEmpty)
    }

    @Test func reconnect_missingAccountEmail_kept() {
        let s = snap(id: "r", secondsAgo: 99_999, level: .passive, provider: "imap_reconnect",
                     accountEmail: nil, relativeTo: now)
        let health = ["a@x.com": now]
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: health).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: health).isEmpty)
    }

    @Test func reconnect_successAck_treatedAsNormalActive() {
        let fresh = snap(id: "ackFresh", secondsAgo: 60, level: .passive,
                         provider: "imap_reconnect", accountEmail: "a@x.com",
                         reconnectState: "ok", relativeTo: now)
        let stale = snap(id: "ackStale", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,
                         level: .passive, provider: "imap_reconnect",
                         accountEmail: "a@x.com", reconnectState: "ok", relativeTo: now)
        // Time-mode: fresh kept, stale swept (no PushHealthStore involvement).
        #expect(NotificationCleanupService.identifiersToRemove([fresh, stale], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth) == ["ackStale"])
        // FG-mode: success-ack delivered as .passive → both swept (passiveAllAges).
        #expect(Set(NotificationCleanupService.identifiersToRemove([fresh, stale], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth)) == Set(["ackFresh", "ackStale"]))
    }

    @Test func reconnect_finalFailureFinal_followsSameRule() {
        let s = snap(id: "rFinal", secondsAgo: 60, level: .passive, provider: "imap_reconnect",
                     accountEmail: "a@x.com", relativeTo: now)
        let healthAfter = ["a@x.com": now.addingTimeInterval(-30)]
        let healthNone: [String: Date] = [:]
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: healthAfter) == ["rFinal"])
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: healthNone).isEmpty)
    }

    // MARK: - Mixed sets / edge cases

    @Test func mixedSet_timeMode_onlyAgedRemoved() {
        let snaps = [
            snap(id: "active-fresh",  secondsAgo: 60,    level: .active,  relativeTo: now),
            snap(id: "active-stale",  secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .active,  relativeTo: now),
            snap(id: "passive-fresh", secondsAgo: 60,    level: .passive, relativeTo: now),
            snap(id: "passive-stale", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .passive, relativeTo: now),
            snap(id: "consent-stale", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .active,  provider: "consent_error", relativeTo: now),
        ]
        let result = Set(NotificationCleanupService.identifiersToRemove(snaps, now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth))
        #expect(result == Set(["active-stale", "passive-stale"]))
    }

    @Test func mixedSet_foregroundMode_addsAllPassives() {
        let snaps = [
            snap(id: "active-fresh",  secondsAgo: 60,    level: .active,  relativeTo: now),
            snap(id: "active-stale",  secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .active,  relativeTo: now),
            snap(id: "passive-fresh", secondsAgo: 60,    level: .passive, relativeTo: now),
            snap(id: "passive-stale", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .passive, relativeTo: now),
            snap(id: "consent-stale", secondsAgo: NotificationCleanupConfig.activeTTLSeconds + 1,  level: .active,  provider: "consent_error", relativeTo: now),
        ]
        let result = Set(NotificationCleanupService.identifiersToRemove(snaps, now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth))
        #expect(result == Set(["active-stale", "passive-fresh", "passive-stale"]))
    }

    @Test func emptySnapshot_returnsEmpty() {
        #expect(NotificationCleanupService.identifiersToRemove([], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }

    // MARK: - Email banners (removed when the app is opened)

    private func banner(
        _ id: String,
        category: String = "",
        provider: String? = nil,
        reminderHash: Bool = false
    ) -> DeliveredNotificationSnapshot {
        DeliveredNotificationSnapshot(
            identifier: id,
            date: now,
            interruptionLevel: .passive,
            providerTag: provider,
            accountEmail: nil,
            reconnectState: nil,
            categoryIdentifier: category,
            hasReminderHash: reminderHash
        )
    }

    /// Opening the app removes every email banner, whoever delivered it, and keeps
    /// reminders, nudges, account warnings and anything else.
    @Test func emailBanners_removedAndEveryOtherNotificationKept() {
        let snaps = [
            // Email banners: filled by EmailNotificationBuilder (the extension keeps the
            // push's system id; the app's own reply banner uses email-<account>-<message>).
            banner("3F2A-system-id-1", category: "EMAIL", provider: "gmail"),
            banner("3F2A-system-id-2", category: "EMAIL_TAG_ARCHIVE", provider: "outlook"),
            banner("3F2A-system-id-3", category: "EMAIL_TAG_DELETE", provider: "imap_new_mail"),
            banner("email-acc1-7", category: "EMAIL"),
            // Email banners the extension delivered bare (no fill, no category).
            banner("3F2A-system-id-4", provider: "imap_new_mail"),
            banner("3F2A-system-id-5", provider: "gmail"),
            banner("3F2A-system-id-6", provider: "outlook"),
            // Kept: ProactiveNotifyService reminders and nudges (they carry `hash`),
            // even a nudge filled as an email notification under an email id.
            banner("due_abc", reminderHash: true),
            banner("overdue_abc", reminderHash: true),
            banner("email-acc1-9", category: "EMAIL", reminderHash: true),
            banner("nudge_abc", category: "EMAIL", reminderHash: true),
            // Kept: account warnings and anything else.
            banner("3F2A-system-id-7", provider: "consent_error"),
            banner("3F2A-system-id-8", provider: "imap_reconnect"),
            banner("test_123"),
            banner("other-category", category: "OTHER"),
        ]
        #expect(Set(NotificationCleanupService.emailBannerIdentifiers(snaps)) == Set([
            "3F2A-system-id-1", "3F2A-system-id-2", "3F2A-system-id-3", "email-acc1-7",
            "3F2A-system-id-4", "3F2A-system-id-5", "3F2A-system-id-6",
        ]))
    }

    @Test func emailBanners_noneDelivered_removesNothing() {
        #expect(NotificationCleanupService.emailBannerIdentifiers([]).isEmpty)
        #expect(NotificationCleanupService.emailBannerIdentifiers([banner("due_abc", reminderHash: true)]).isEmpty)
    }

    /// Every action tag the app knows, no tag, and a tag it does not know.
    private static let everyTag: [String?] = ActionTag.allCases.map { $0.rawValue as String? } + [nil, "unknown"]

    /// Every category the email builder can set counts as an email banner, so a
    /// filled banner is never missed whatever its action tag, and the set holds no
    /// category the builder never sets.
    @Test func emailBanners_everyBuilderCategoryCounts() {
        var produced: Set<String> = []
        for tag in Self.everyTag {
            let category = EmailNotificationBuilder.categoryIdentifier(forActionTag: tag)
            produced.insert(category)
            #expect(NotificationCleanupService.isEmailBanner(banner("x", category: category)), "tag \(tag ?? "nil") -> \(category)")
        }
        #expect(produced == EmailNotificationBuilder.categoryIdentifiers)
    }

    // MARK: - Email banners, from the content the app's own builders make

    private static let pushAccountEmail = "user@example.com"

    /// The `userInfo` a visible push carries before the notification extension
    /// fills it (the push worker's payload).
    private static func pushUserInfo(provider: String) -> [AnyHashable: Any] {
        ["provider": provider, "accountEmail": pushAccountEmail]
    }

    private static func filled(actionTag: String?, userInfo: [AnyHashable: Any] = [:]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.userInfo = userInfo
        EmailNotificationBuilder.fill(
            content,
            signal: EmailNotificationBuilder.Signal(
                senderName: "Sender", senderEmail: "sender@example.com", subject: "Subject",
                summaryBlurb: "Summary", actionTag: actionTag),
            accountId: "acc1", messageId: "42", rfc822MessageId: nil, observedUidValidity: nil)
        return content
    }

    private func snapshot(_ identifier: String, _ content: UNNotificationContent) -> DeliveredNotificationSnapshot {
        NotificationCleanupService.snapshot(identifier: identifier, date: now, content: content)
    }

    /// A new-mail banner the extension filled (on the push's own userInfo, under the
    /// system identifier) and the reply banner the app posts itself (no push
    /// userInfo, under `email-<account>-<message>`) are email banners for every tag,
    /// and the snapshot carries the category `fill` set.
    @Test func emailBanners_builderFilledContent_isEmail() {
        for tag in Self.everyTag {
            let category = EmailNotificationBuilder.categoryIdentifier(forActionTag: tag)
            for provider in EmailNotificationBuilder.newMailPushProviders.sorted() {
                let s = snapshot("3F2A-system-id", Self.filled(actionTag: tag, userInfo: Self.pushUserInfo(provider: provider)))
                #expect(s.categoryIdentifier == category, "tag \(tag ?? "nil"), \(provider)")
                #expect(!s.hasReminderHash)
                #expect(NotificationCleanupService.isEmailBanner(s), "tag \(tag ?? "nil"), \(provider)")
            }
            let appPosted = snapshot(
                EmailNotificationBuilder.identifier(accountId: "acc1", messageId: "42"), Self.filled(actionTag: tag))
            #expect(appPosted.categoryIdentifier == category)
            #expect(NotificationCleanupService.isEmailBanner(appPosted), "app-posted, tag \(tag ?? "nil")")
        }
    }

    /// A new-mail push the extension delivered as it came (no fill, no category) is an
    /// email banner; the account warnings delivered the same way are not.
    @Test func emailBanners_barePush_byProvider() {
        for provider in EmailNotificationBuilder.newMailPushProviders.sorted() {
            let content = UNMutableNotificationContent()
            content.userInfo = Self.pushUserInfo(provider: provider)
            let s = snapshot("3F2A-system-id", content)
            #expect(s.providerTag == provider)
            #expect(s.categoryIdentifier.isEmpty)
            #expect(NotificationCleanupService.isEmailBanner(s), "\(provider)")
        }
        for provider in ["consent_error", "imap_reconnect"] {
            let content = UNMutableNotificationContent()
            content.userInfo = Self.pushUserInfo(provider: provider)
            #expect(!NotificationCleanupService.isEmailBanner(snapshot("3F2A-system-id", content)), "\(provider)")
        }
    }

    /// `ProactiveNotifyService`'s nudge (built by `fill`, then its `hash` and `source`
    /// added, under the email's own identifier) and its due and overdue reminders
    /// (their own content with `hash`) are kept.
    @Test func emailBanners_remindersAndNudges_kept() {
        for tag in Self.everyTag {
            let nudge = Self.filled(actionTag: tag)
            var info = nudge.userInfo
            info["hash"] = "reminder-hash"
            info["source"] = "email"
            nudge.userInfo = info
            let s = snapshot(EmailNotificationBuilder.identifier(accountId: "acc1", messageId: "42"), nudge)
            #expect(s.hasReminderHash)
            #expect(!NotificationCleanupService.isEmailBanner(s), "nudge, tag \(tag ?? "nil")")
        }
        for identifier in ["due_reminder-hash", "overdue_reminder-hash"] {
            let reminder = UNMutableNotificationContent()
            reminder.title = "Reminder"
            reminder.body = "Today: Reply to the invoice"
            reminder.userInfo = ["hash": "reminder-hash", "messageId": "42", "source": "email"]
            let s = snapshot(identifier, reminder)
            #expect(s.hasReminderHash)
            #expect(!NotificationCleanupService.isEmailBanner(s), "\(identifier)")
        }
    }

    /// Clearing an email (read in the app, or gone from the inbox) finds its banner by content: the banner the
    /// extension delivered under the push's system identifier, and the app's own banner, both named by `fill`'s
    /// `accountId` and `messageId`. A banner for another email, a nudge or reminder, and a bare push (which names no
    /// email) are kept.
    @Test func emailBanners_namingAnEmail_foundByContent() {
        let email = NotifiedEmail(accountId: "acc1", messageId: "42")
        func filled(_ accountId: String, _ messageId: String, userInfo: [AnyHashable: Any]) -> UNMutableNotificationContent {
            let content = UNMutableNotificationContent()
            content.userInfo = userInfo
            EmailNotificationBuilder.fill(
                content,
                signal: EmailNotificationBuilder.Signal(
                    senderName: "Sender", senderEmail: "sender@example.com", subject: "Subject",
                    summaryBlurb: "Summary", actionTag: "reply"),
                accountId: accountId, messageId: messageId, rfc822MessageId: nil, observedUidValidity: nil)
            return content
        }
        let push = Self.pushUserInfo(provider: EmailNotificationBuilder.newMailPushProviders.sorted()[0])
        let nudge = Self.filled(actionTag: "reply")
        var nudgeInfo = nudge.userInfo
        nudgeInfo["hash"] = "reminder-hash"
        nudge.userInfo = nudgeInfo
        let bare = UNMutableNotificationContent()
        bare.userInfo = push
        let snaps = [
            snapshot("system-id-1", filled("acc1", "42", userInfo: push)),
            snapshot(EmailNotificationBuilder.identifier(accountId: "acc1", messageId: "42"), filled("acc1", "42", userInfo: [:])),
            snapshot("system-id-2", filled("acc1", "43", userInfo: push)),
            snapshot("system-id-3", filled("acc2", "42", userInfo: push)),
            snapshot("nudge-id", nudge),
            snapshot("system-id-4", bare),
        ]
        #expect(snaps[0].email == email, "the extension's banner names its email")
        #expect(snaps[5].email == nil, "a bare push names no email")
        #expect(NotificationCleanupService.emailBannerIdentifiers(snaps, naming: [email])
                == ["system-id-1", EmailNotificationBuilder.identifier(accountId: "acc1", messageId: "42")])
        #expect(NotificationCleanupService.emailBannerIdentifiers(snaps, naming: []).isEmpty)
    }

    /// After the server renumbered an inbox, the banners of the discarded numbering go and a new email's stays, even
    /// one that reuses an old email's id (#1996).
    @Test func emailBanners_observedUnderADiscardedEpoch_foundByEpoch() {
        func filled(_ accountId: String, epoch: Int?) -> UNMutableNotificationContent {
            let content = UNMutableNotificationContent()
            content.userInfo = Self.pushUserInfo(provider: "imap_new_mail")
            EmailNotificationBuilder.fill(
                content,
                signal: EmailNotificationBuilder.Signal(senderName: "Sender", subject: "Subject", actionTag: "reply"),
                accountId: accountId, messageId: "42", rfc822MessageId: nil, observedUidValidity: epoch)
            return content
        }
        let nudge = filled("acc1", epoch: 90)
        nudge.userInfo["hash"] = "reminder-hash"
        let snaps = [
            snapshot("old-numbering", filled("acc1", epoch: 90)),
            snapshot("new-email-same-id", filled("acc1", epoch: 91)),
            snapshot("no-epoch", filled("acc1", epoch: nil)),
            snapshot("other-account", filled("acc2", epoch: 90)),
            snapshot("nudge", nudge),
        ]
        #expect(NotificationCleanupService.emailBannerIdentifiers(snaps, accountId: "acc1", observedUnder: 90)
                == ["old-numbering"])
    }

    @Test func futureDated_notRemoved() {
        // Defensive: clock skew → notification "in the future" must not sweep.
        let s = snap(id: "future", secondsAgo: -3600, level: .active, relativeTo: now)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: false, lastNonReconnectPushAt: noPushHealth).isEmpty)
        #expect(NotificationCleanupService.identifiersToRemove([s], now: now, passiveAllAges: true, lastNonReconnectPushAt: noPushHealth).isEmpty)
    }
}
