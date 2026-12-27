/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import UserNotifications

/// Single source of truth for user-facing email notification content. Used by
/// both the main-app silent-push / BGAppRefresh path (`AccountManager.post-
/// ReplyNotificationIfNeeded`) and the NSE (`NotificationService`).
///
/// Rule:
///   - Messages where `isImportant(_:)` returns true → **active** banner +
///     sound, "New email" title. Body is "`<dueLabel> — <reminderContent>`"
///     when the AI extracted a reminder, otherwise the summary blurb.
///   - Everything else → **passive** (no banner, no sound) with sender +
///     summary so Notification Center still surfaces the mail.
///
/// Due-date-based reminder pings (`ProactiveNotifyService`'s scheduled +
/// overdue paths) have their own scheduling logic and are intentionally
/// NOT governed by this function.
///
/// Both paths use the same threadIdentifier. The `identifier(accountId:messageId:)`
/// scheme names only the notifications the main app posts itself: a banner the
/// NSE delivers keeps the push's system-assigned identifier (the push sets no
/// collapse id, and the NSE cannot change it), so the two paths' notifications for
/// one email do not share an identifier.
enum EmailNotificationBuilder {

    /// Bundle of facts about a newly-arrived email that feed the importance
    /// gate AND the notification layout. Kept as one struct so future signals
    /// (reminder + action combined, sender allow-lists, subject keywords,
    /// thread participation, etc.) can be added without churning every call
    /// site.
    ///
    /// All fields other than `senderName` and `subject` are optional to keep
    /// construction cheap from partial sources (peer cache hits, silent-push
    /// merges with incomplete headers, reminder-driven nudges, etc.).
    struct Signal {
        let senderName: String
        let senderEmail: String?
        let subject: String
        let summaryBlurb: String?
        let actionTag: String?
        let reminderContent: String?
        let dueDate: String?
        let dueTime: String?

        init(
            senderName: String,
            senderEmail: String? = nil,
            subject: String,
            summaryBlurb: String? = nil,
            actionTag: String? = nil,
            reminderContent: String? = nil,
            dueDate: String? = nil,
            dueTime: String? = nil
        ) {
            self.senderName = senderName
            self.senderEmail = senderEmail
            self.subject = subject
            self.summaryBlurb = summaryBlurb
            self.actionTag = actionTag
            self.reminderContent = reminderContent
            self.dueDate = dueDate
            self.dueTime = dueTime
        }
    }

    /// Whether this email is important enough to interrupt the user
    /// (active + sound) vs land silently in Notification Center (passive).
    /// Single source of truth for every new-email ping path: NSE, main-app
    /// silent push, BGAppRefresh merge.
    ///
    /// Today: only reply-tagged messages ping. The full `Signal` is passed
    /// so future rules can combine fields (e.g. reply + reminder, VIP
    /// sender, subject keywords) without reshaping callers.
    static func isImportant(_ s: Signal) -> Bool {
        s.actionTag == "reply"
    }

    /// Stable notification identifier — same scheme in both main app + NSE.
    static func identifier(accountId: String, messageId: String) -> String {
        "email-\(accountId)-\(messageId)"
    }

    /// Format the due label from raw AI summary strings (`YYYY-MM-DD` date +
    /// optional `HH:mm` time). Mirrors `ReminderBuilder.formatDueLabelForCard`
    /// — both targets compile this function, so NSE and main app produce
    /// byte-identical notification bodies.
    ///
    /// Returns nil if the date is malformed or missing — caller should then
    /// use the raw reminder content without a due prefix.
    static func formatDueLabel(dueDate: String?, dueTime: String?) -> String? {
        guard let dueDateStr = dueDate else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        guard let dueDateObj = FixedDateFormat.gregorianDay(dueDateStr, timeZone: calendar.timeZone) else { return nil }
        let dueMidnight = calendar.startOfDay(for: dueDateObj)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { return nil }

        let timeSuffix = dueTime.map { " at \($0)" } ?? ""

        if dueMidnight == today { return "Today\(timeSuffix)" }
        if dueMidnight == tomorrow { return "Tomorrow\(timeSuffix)" }
        if dueMidnight < today {
            let daysOverdue = calendar.dateComponents([.day], from: dueMidnight, to: today).day ?? 0
            let dayWord = daysOverdue == 1 ? "day" : "days"
            return "Overdue (\(daysOverdue) \(dayWord))"
        }

        let formatter = FixedDateFormat.formatter("EEE, MMM d", timeZone: .current)
        return "Due \(formatter.string(from: dueMidnight))\(timeSuffix)"
    }

    /// Notification category per AI action tag: the category picks which
    /// long-press action buttons iOS attaches, so a tagged notification
    /// surfaces the SUGGESTED action first (registered in
    /// `AppDelegate.registerNotificationCategories` with identical action
    /// ids — `NotificationActionRouter` handles all categories unchanged).
    /// Only `archive`/`delete` get suggestion categories; `reply` has no
    /// notification-actionable equivalent yet and `none`/nil mean no
    /// suggestion — both keep the generic `EMAIL` category. Tag strings are
    /// the canonical lowercase set validated by
    /// `AIResponseParser.parseActionTag` (delete/archive/reply/none).
    static func categoryIdentifier(forActionTag tag: String?) -> String {
        switch tag {
        case "archive": return "EMAIL_TAG_ARCHIVE"
        case "delete": return "EMAIL_TAG_DELETE"
        default: return "EMAIL"
        }
    }

    /// Every category `categoryIdentifier(forActionTag:)` returns, so every
    /// notification `fill` built carries one of them.
    static let categoryIdentifiers: Set<String> = ["EMAIL", "EMAIL_TAG_ARCHIVE", "EMAIL_TAG_DELETE"]

    /// The push payload's `provider` values of a new-mail push (the push
    /// worker's `sendVisiblePush`): Gmail, Outlook, and IMAP/iCloud as
    /// `imap_new_mail`. The other visible pushes are `consent_error` and
    /// `imap_reconnect`.
    static let newMailPushProviders: Set<String> = ["gmail", "outlook", "imap_new_mail"]

    /// Fill an email notification with unified layout used by every
    /// new-email ping path (NSE, main-app silent push, BGAppRefresh merge).
    ///
    ///   title    = "New email - <sender>"
    ///   subtitle = <email subject>
    ///   body     = "<dueLabel> — <reminderContent>"   when reminder extracted
    ///            = <summaryBlurb>                     when only summary exists
    ///            = ""                                 when AI produced neither
    ///
    /// Interruption level is `.active` with default sound **only** when
    /// `isImportant(_:)` returns true. Everything else is `.passive` so
    /// it lands in Notification Center without ringing.
    ///
    /// Returns `true` if the notification was delivered at active level
    /// (caller uses this to decide whether to persist `notified=true`).
    /// userInfo key carrying the observed UIDVALIDITY of the notified message.
    static let observedUidValidityUserInfoKey = "observedUidValidity"

    /// Read `observedUidValidityUserInfoKey` back; nil unless a positive Int.
    static func observedUidValidity(from userInfo: [AnyHashable: Any]) -> Int? {
        guard let value = userInfo[observedUidValidityUserInfoKey] as? Int, value > 0 else { return nil }
        return value
    }

    /// userInfo key carrying the notified email's Message-ID, put in on the phone and never logged: after a move its
    /// provider id can name another email or none, and a tap finds it by this (`MessageDetailViewModel.resolveProviderTap`).
    static let rfc822MessageIdUserInfoKey = "rfc822MessageId"

    /// `info` naming the email by `rfc822MessageId`, or by none when it has no usable one.
    static func setRfc822MessageId(_ rfc822MessageId: String?, in info: inout [AnyHashable: Any]) {
        info[rfc822MessageIdUserInfoKey] = MessageIdentity.comparableRfc822Identity(rfc822MessageId)
    }

    @discardableResult
    static func fill(
        _ c: UNMutableNotificationContent,
        signal s: Signal,
        accountId: String,
        messageId: String,
        rfc822MessageId: String?,
        observedUidValidity: Int?
    ) -> Bool {
        c.title = s.senderName.isEmpty ? "New email" : "New email - \(s.senderName)"
        c.subtitle = s.subject
        c.categoryIdentifier = categoryIdentifier(forActionTag: s.actionTag)
        c.threadIdentifier = accountId
        var info = c.userInfo
        info["messageId"] = messageId
        info["accountId"] = accountId
        setRfc822MessageId(rfc822MessageId, in: &info)
        // The UIDVALIDITY under which `messageId` (an IMAP UID) was observed, so
        // a tap days later can refuse whatever a turnover re-seated at that UID
        // (`NotificationActionRouter`, tabmail-ios #538). Absent when unproven
        // or for a provider with stable ids.
        if let observedUidValidity, observedUidValidity > 0 {
            info[observedUidValidityUserInfoKey] = observedUidValidity
        } else {
            info.removeValue(forKey: observedUidValidityUserInfoKey)
        }
        c.userInfo = info

        if let rc = s.reminderContent, !rc.isEmpty {
            if let dueLabel = formatDueLabel(dueDate: s.dueDate, dueTime: s.dueTime) {
                c.body = "\(dueLabel) \u{2014} \(rc)"
            } else {
                c.body = rc
            }
        } else {
            c.body = s.summaryBlurb ?? ""
        }

        if isImportant(s) {
            c.interruptionLevel = .active
            c.sound = .default
            return true
        }
        c.interruptionLevel = .passive
        c.sound = nil
        return false
    }
}
