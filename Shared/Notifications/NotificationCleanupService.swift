/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import UserNotifications

enum NotificationCleanupConfig {
    static let activeTTLSeconds: TimeInterval = 24 * 60 * 60
    static let passiveTTLSeconds: TimeInterval = 24 * 60 * 60
}

/// Test-friendly snapshot of the bits of `UNNotification` the policy reads.
/// Lets `identifiersToRemove` be a pure function with no system-API dependency.
struct DeliveredNotificationSnapshot: Equatable {
    let identifier: String
    let date: Date
    let interruptionLevel: UNNotificationInterruptionLevel
    let providerTag: String?
    let accountEmail: String?
    let reconnectState: String?
    /// `UNNotificationContent.categoryIdentifier` (empty when none was set).
    var categoryIdentifier: String = ""
    /// Whether `userInfo` carries the `hash` key `ProactiveNotifyService` puts on
    /// its reminder and nudge notifications.
    var hasReminderHash: Bool = false
    /// The email `userInfo` names (`EmailNotificationBuilder.fill`), nil when it names none.
    var email: NotifiedEmail? = nil
    /// The UIDVALIDITY the named email's id was observed under (`EmailNotificationBuilder.observedUidValidity`).
    var observedUidValidity: Int? = nil
}

/// An email a notification names: the `accountId` and `messageId` `EmailNotificationBuilder.fill` puts in `userInfo`,
/// the same pair `EmailNotificationBuilder.identifier` is built from.
struct NotifiedEmail: Hashable, Sendable {
    let accountId: String
    let messageId: String
}

enum NotificationCleanupService {

    /// Time-based sweep. Removes:
    ///   - active   notifications older than activeTTLSeconds
    ///   - passive  notifications older than passiveTTLSeconds
    ///   - imap_reconnect failure variants proven stale by PushHealthStore
    /// Idempotent. Safe to call from NSE, silent push, BGAppRefresh.
    static func sweepExpired() async {
        await sweep(passiveAllAges: false)
    }

    /// Foreground sweep. Removes:
    ///   - ALL passive notifications (regardless of age)
    ///   - active notifications older than activeTTLSeconds
    ///   - imap_reconnect failure variants proven stale by PushHealthStore
    static func sweepOnForeground() async {
        await sweep(passiveAllAges: true)
    }

    /// Removes every delivered email banner (`isEmailBanner`), whatever its age.
    /// Run when the user opens the app (`EmailBannerOpenClear`). The badge is not
    /// touched.
    static func removeEmailBanners() async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let toRemove = emailBannerIdentifiers(delivered.map(snapshot(from:)))
        guard !toRemove.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    /// Removes the delivered email banners (`isEmailBanner`) that name one of `emails`, found by content: a banner the
    /// notification extension delivered keeps the push's system identifier, so its identifier never names the email.
    /// `kept` is the identifier of a banner to leave: the one just posted for the same email.
    static func removeEmailBanners(naming emails: Set<NotifiedEmail>, keeping kept: String? = nil) async {
        guard !emails.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let toRemove = emailBannerIdentifiers(delivered.map(snapshot(from:)), naming: emails).filter { $0 != kept }
        guard !toRemove.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    /// Removes the delivered email banners whose email was observed in `accountId`'s inbox under the UIDVALIDITY
    /// `epoch`, which the server has replaced. By epoch, not by id: the new numbering reuses the ids, so an id could
    /// name a new email's banner (#1996).
    static func removeEmailBanners(accountId: String, observedUnder epoch: Int) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let toRemove = emailBannerIdentifiers(
            delivered.map(snapshot(from:)), accountId: accountId, observedUnder: epoch)
        guard !toRemove.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    private static func sweep(passiveAllAges: Bool) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let snaps = delivered.map(snapshot(from:))
        let toRemove = identifiersToRemove(
            snaps,
            now: Date(),
            passiveAllAges: passiveAllAges,
            lastNonReconnectPushAt: PushHealthStore.snapshotAll()
        )
        guard !toRemove.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    // MARK: - Pure logic (unit-tested)

    static func identifiersToRemove(
        _ snaps: [DeliveredNotificationSnapshot],
        now: Date,
        passiveAllAges: Bool,
        lastNonReconnectPushAt: [String: Date]
    ) -> [String] {
        var out: [String] = []
        for s in snaps {
            guard !shouldExclude(s, lastNonReconnectPushAt: lastNonReconnectPushAt) else { continue }
            let age = now.timeIntervalSince(s.date)
            let isPassive = s.interruptionLevel == .passive
            let expired: Bool = isPassive
                ? (passiveAllAges || age >= NotificationCleanupConfig.passiveTTLSeconds)
                : (age >= NotificationCleanupConfig.activeTTLSeconds)
            if expired { out.append(s.identifier) }
        }
        return out
    }

    /// Exclusion rules:
    ///   - consent_error: ALWAYS excluded — re-auth prompt, must persist until
    ///     user taps or dismisses manually.
    ///   - imap_reconnect with reconnect_state == "ok" (success-ack): NOT
    ///     excluded — informational, ages out as a normal active.
    ///   - imap_reconnect (failure / in-progress variants): excluded UNLESS a
    ///     non-reconnect push for the same account has arrived AFTER this
    ///     notification's delivery date (push proven restored, per-account).
    static func shouldExclude(
        _ s: DeliveredNotificationSnapshot,
        lastNonReconnectPushAt: [String: Date]
    ) -> Bool {
        switch s.providerTag {
        case "consent_error":
            return true
        case "imap_reconnect":
            if s.reconnectState == "ok" { return false }
            guard let acct = s.accountEmail,
                  let lastOK = lastNonReconnectPushAt[acct] else {
                return true
            }
            return lastOK <= s.date
        default:
            return false
        }
    }

    /// The identifiers of the email banners among `snaps`, in order.
    static func emailBannerIdentifiers(_ snaps: [DeliveredNotificationSnapshot]) -> [String] {
        snaps.filter(isEmailBanner).map(\.identifier)
    }

    /// The identifiers of the email banners among `snaps` that name one of `emails`, in order.
    static func emailBannerIdentifiers(_ snaps: [DeliveredNotificationSnapshot], naming emails: Set<NotifiedEmail>) -> [String] {
        snaps.filter { isEmailBanner($0) && $0.email.map(emails.contains) == true }.map(\.identifier)
    }

    /// The identifiers of `accountId`'s email banners among `snaps` that were observed under `epoch`, in order.
    static func emailBannerIdentifiers(
        _ snaps: [DeliveredNotificationSnapshot], accountId: String, observedUnder epoch: Int
    ) -> [String] {
        snaps.filter { isEmailBanner($0) && $0.email?.accountId == accountId && $0.observedUidValidity == epoch }
            .map(\.identifier)
    }

    /// An email banner is a new-email notification, by its content rather than its
    /// identifier: a banner the notification extension delivers keeps the push's
    /// system-assigned identifier (the push sets no collapse id), so only the
    /// banners the app posts itself use `EmailNotificationBuilder.identifier`.
    ///   - Kept: anything with `ProactiveNotifyService`'s `hash` (its reminders and
    ///     nudges, even a nudge built by `EmailNotificationBuilder.fill`).
    ///   - Email: a category `EmailNotificationBuilder.fill` sets (every new-email
    ///     path fills: the extension, its timeout partial, the app's reply banner,
    ///     the background merge).
    ///   - Email: a new-mail push the extension delivered bare, with no fill (its
    ///     `provider` is a new-mail push provider, so not `consent_error` or
    ///     `imap_reconnect`).
    ///   - Everything else is kept.
    static func isEmailBanner(_ s: DeliveredNotificationSnapshot) -> Bool {
        if s.hasReminderHash { return false }
        if EmailNotificationBuilder.categoryIdentifiers.contains(s.categoryIdentifier) { return true }
        guard let provider = s.providerTag else { return false }
        return EmailNotificationBuilder.newMailPushProviders.contains(provider)
    }

    // MARK: - Bridging

    private static func snapshot(from n: UNNotification) -> DeliveredNotificationSnapshot {
        snapshot(identifier: n.request.identifier, date: n.date, content: n.request.content)
    }

    /// The snapshot of a delivered notification from its request's identifier, its
    /// delivery date and its content. Split from `snapshot(from:)` because a test
    /// cannot build a `UNNotification`, but can build the content with the app's
    /// own builders.
    static func snapshot(
        identifier: String, date: Date, content: UNNotificationContent
    ) -> DeliveredNotificationSnapshot {
        DeliveredNotificationSnapshot(
            identifier: identifier,
            date: date,
            interruptionLevel: content.interruptionLevel,
            providerTag: content.userInfo["provider"] as? String,
            accountEmail: content.userInfo["accountEmail"] as? String,
            reconnectState: content.userInfo["reconnect_state"] as? String,
            categoryIdentifier: content.categoryIdentifier,
            hasReminderHash: content.userInfo["hash"] != nil,
            email: (content.userInfo["accountId"] as? String).flatMap { accountId in
                (content.userInfo["messageId"] as? String).map { NotifiedEmail(accountId: accountId, messageId: $0) }
            },
            observedUidValidity: EmailNotificationBuilder.observedUidValidity(from: content.userInfo)
        )
    }
}
