/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import UserNotifications

/// Proactive notification service — replicates TB's `proactiveCheckin.js`.
/// Fires local notifications for reminders. A reminder is told when it is new, or once overdue, at most once
/// (dedup via ReachedOutStore with 48h TTL), and shortly before it is due, whether it was told before or not.
///
/// Flow: when the AI is done → loop over reminders → check validity → notify
/// unnotified ones. On every reminder list change, the due-approaching ones get a scheduled
/// `UNCalendarNotificationTrigger` so they fire even if the app isn't running (`planDueNotifications`).
///
/// No LLM calls. Content is template-based string interpolation.
/// ADR-IOS-008: AI processing MUST exactly replicate TB addon architecture.
actor ProactiveNotifyService {
    static let shared = ProactiveNotifyService()

    // MARK: - Config

    /// UserDefaults keys for user-facing settings
    static let enabledKey = "proactive.notify.enabled"
    static let windowDaysKey = "proactive.notify.window_days"
    static let advanceMinutesKey = "proactive.notify.advance_minutes"

    /// Defaults matching TB's DEFAULTS
    static let defaultWindowDays = 7
    static let defaultAdvanceMinutes = 30
    private static let minIntervalSeconds: TimeInterval = 60
    private static let debounceSeconds: TimeInterval = 1.0

    // MARK: - State

    /// Hash of the full reminder list — used to detect changes.
    private var reminderListHash: String?
    private var lastReachoutDate: Date?
    private var lastTTLRefreshDate: Date?
    private var debounceTask: Task<Void, Never>?

    /// A due notice as iOS was given it.
    private struct PlannedNotice: Equatable {
        let fireDate: Date
        let body: String
        let info: NSDictionary
    }

    /// The due notices iOS holds, by identifier, as far as this process knows: nil before its first planning, and a nil
    /// notice for one an earlier process planned. Only what iOS accepted is written here, so the next planning tries a
    /// refused one again.
    private var planned: [String: PlannedNotice?]?
    /// Set while a planning waits for iOS, without a limit of its own: should iOS ever not answer, nothing more is planned
    /// until the app starts anew, and what iOS holds by then stays planned.
    private var isPlanning = false
    private var planAgain = false

    /// iOS takes a request here; a test puts a refusal in its place.
    private var addRequest: @Sendable (UNNotificationRequest) async throws -> Void = {
        try await UNUserNotificationCenter.current().add($0)
    }

    private init() {
        if let ts = UserDefaults.standard.object(forKey: "proactive.last_reachout") as? Date {
            lastReachoutDate = ts
        }
    }

    // MARK: - Config Accessors

    private var isEnabled: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil { return true }
        return defaults.bool(forKey: Self.enabledKey)
    }

    private var windowDays: Int {
        let val = UserDefaults.standard.integer(forKey: Self.windowDaysKey)
        return val > 0 ? min(val, 30) : Self.defaultWindowDays
    }

    private var advanceMinutes: Int {
        let val = UserDefaults.standard.integer(forKey: Self.advanceMinutesKey)
        return val > 0 ? min(val, 120) : Self.defaultAdvanceMinutes
    }

    // MARK: - Main Entry Point

    /// Called after AI message processing completes with >= 1 processed message.
    /// Matches TB's `onInboxUpdated()` in `proactiveCheckin.js`.
    func onInboxUpdated() async {
        guard isEnabled else { return }
        // Demo guard: while demo is active the reminder list is demo-scoped
        // (ReminderBuilder) — rescheduling from it would replace the user's
        // pending notification schedule with demo content and pollute
        // ReachedOutStore with demo hashes. The user's schedule rebuilds on
        // the first reminder-list change after exit.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        guard !inDemo else { return }

        // Sync any notifications iOS delivered while we weren't running
        await syncDeliveredToStore()

        guard let reminders = await ReminderBuilder.readReminderList() else { return }
        let newHash = computeListHash(reminders)

        let hashChanged = newHash != reminderListHash
        reminderListHash = newHash

        // Refresh TTL for reminders still in the list — prevents entries from
        // expiring while the reminder is alive. TTL only matters for disappeared reminders.
        let activeHashes = Set(reminders.map(\.hash))
        ReachedOutStore.refreshActive(hashes: activeHashes)
        lastTTLRefreshDate = Date()

        // Prune expired entries (48h TTL) — only removes genuinely disappeared reminders
        ReachedOutStore.prune()

        await planDueNotifications()

        guard hashChanged else { return }

        // Loop over MESSAGE reminders only — KB reminders fire exclusively via
        // planDueNotifications (UNCalendarNotificationTrigger).
        // Pre-fetch notified hashes once (avoids N full JSON decodes from UserDefaults)
        let messageHashes = reminders.filter { $0.source == "message" }.map(\.hash)
        let alreadyNotified = ReachedOutStore.notifiedHashes(from: messageHashes)
        var candidates: [Reminder] = []
        for r in reminders {
            guard r.source == "message" else { continue }
            guard isQualifiedForNotification(r) else { continue }
            guard !alreadyNotified.contains(r.hash) else { continue }

            let stillValid = await isMessageStillInInbox(r)
            guard stillValid else { continue }

            candidates.append(r)
        }

        guard !candidates.isEmpty else { return }

        // Mark as notified BEFORE debounce — if debounce is cancelled by a rapid
        // second onInboxUpdated, the candidates won't re-appear as unnotified.
        for c in candidates {
            ReachedOutStore.markNotified(hash: c.hash)
        }

        // Debounce (matching TB's 1s debounce) — coalesces rapid inbox changes
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(for: .seconds(Self.debounceSeconds))
            guard !Task.isCancelled else { return }
            await deliverNotifications(candidates)
        }
    }

    // MARK: - TTL Refresh (standalone)

    /// Refresh ReachedOutStore TTL for all active reminders. Called from
    /// BGProcessingTask to keep entries alive even when onInboxUpdated doesn't fire.
    /// Skips if onInboxUpdated/onForegroundReturn already refreshed within 60s
    /// to avoid a redundant buildReminderList() GRDB query + MainActor hop.
    func refreshActiveReminders() async {
        // Demo guard — see onInboxUpdated.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        guard !inDemo else { return }
        if let last = lastTTLRefreshDate, Date().timeIntervalSince(last) < 60 {
            return
        }
        guard let reminders = await ReminderBuilder.readReminderList() else { return }
        let activeHashes = Set(reminders.map(\.hash))
        ReachedOutStore.refreshActive(hashes: activeHashes)
        lastTTLRefreshDate = Date()
        ReachedOutStore.prune()
    }

    // MARK: - Due Approaching (scheduled notifications)

    /// iOS caps pending local notifications at 64 (soonest survive, rest dropped).
    /// We manage the budget explicitly: collect all future fire times, sort by date,
    /// and schedule only the first 64.
    static let maxPendingNotifications = 64

    /// Build the sorted, capped list of reminders eligible for scheduled notification triggers.
    /// Pure function (no UNUserNotificationCenter dependency) for testability.
    ///
    /// - Parameters:
    ///   - reminders: full reminder list
    ///   - advanceMinutes: fire this many minutes before due time
    ///   - now: current date (injectable for testing)
    ///   - windowDays: only include reminders within this many days
    /// - Returns: sorted array of (fireDate, reminder), capped at `maxPendingNotifications`
    static func buildDueNotificationCandidates(
        reminders: [Reminder],
        advanceMinutes: Int,
        now: Date,
        windowDays: Int
    ) -> [(fireDate: Date, reminder: Reminder)] {
        var candidates: [(fireDate: Date, reminder: Reminder)] = []

        for reminder in reminders {
            guard let dateTime = parseDueDateTimeStatic(reminder) else { continue }
            guard qualifiesForDueNotification(reminder, now: now, windowDays: windowDays) else { continue }

            let fireDate = dateTime.addingTimeInterval(-Double(advanceMinutes) * 60)
            guard fireDate > now else { continue }

            candidates.append((fireDate: fireDate, reminder: reminder))
        }

        candidates.sort { $0.fireDate < $1.fireDate }
        return Array(candidates.prefix(maxPendingNotifications))
    }

    /// Static version of qualification check for testability.
    private static func qualifiesForDueNotification(_ reminder: Reminder, now: Date, windowDays: Int) -> Bool {
        guard reminder.enabled else { return false }
        if reminder.source == "message" {
            guard reminder.action == "reply" else { return false }
        }
        // Within window check
        if let dueDateStr = reminder.dueDate, let dueDate = parseDateStatic(dueDateStr) {
            let calendar = Calendar(identifier: .gregorian)
            let today = calendar.startOfDay(for: now)
            let dueMidnight = calendar.startOfDay(for: dueDate)
            let daysDiff = calendar.dateComponents([.day], from: today, to: dueMidnight).day ?? 0
            if daysDiff > windowDays { return false }
        }
        // Must not be past due
        if let dateTime = parseDueDateTimeStatic(reminder), dateTime < now {
            return false
        }
        return true
    }

    /// Static version of parseDueDateTime for use in static methods.
    static func parseDueDateTimeStatic(_ reminder: Reminder) -> Date? {
        guard let dueDateStr = reminder.dueDate, let date = parseDateStatic(dueDateStr) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        if let timeStr = reminder.dueTime {
            let timeParts = timeStr.split(separator: ":")
            if timeParts.count == 2, let hour = Int(timeParts[0]), let minute = Int(timeParts[1]) {
                components.hour = hour
                components.minute = minute
            }
        } else {
            components.hour = 9
            components.minute = 0
        }
        return calendar.date(from: components)
    }

    private static func parseDateStatic(_ str: String) -> Date? {
        FixedDateFormat.gregorianDay(str, timeZone: .current)
    }

    /// Brings the planned due notices in line with the kept reminder list and the settings. Called after every rebuild
    /// of the list (`ReminderBuilder.invalidateCache`), after an AI run and after a change of the reminder settings.
    /// One planning at a time: a call during one makes it look once more when it is done, so the newest state wins.
    func planDueNotifications() async {
        planAgain = true
        guard !isPlanning else { return }
        isPlanning = true
        defer { isPlanning = false }
        while planAgain {
            planAgain = false
            await updatePlannedNotices()
        }
    }

    /// One planning, with the settings as it reads them once: a change of theirs is the next planning's. Notices are
    /// changed one by one: iOS replaces a request of the same identifier, and only the ones that are gone are removed, so
    /// ending the app in between never leaves the others unplanned.
    private func updatePlannedNotices() async {
        let center = UNUserNotificationCenter.current()
        if planned == nil {
            let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("due_") }
            planned = Dictionary(pending.map { ($0, nil) }, uniquingKeysWith: { first, _ in first })
        }
        var candidates: [(fireDate: Date, reminder: Reminder)] = []
        if isEnabled {
            // No list is kept: a newer one is being read, or its read failed. The next one that is kept ends in a planning.
            guard let reminders = ReminderBuilder.keptUserReminders() else { return }
            candidates = Self.buildDueNotificationCandidates(
                reminders: reminders, advanceMinutes: advanceMinutes, now: Date(), windowDays: windowDays)
        }
        // Demo guard, see onInboxUpdated: the user's own notices stay as they are.
        guard !DemoModeStore.isDemoActive else { return }

        // Soonest first. Two reminders of the same words share a hash: the sooner one is planned.
        var wanted: Set<String> = []
        candidates.removeAll { !wanted.insert("due_\($0.reminder.hash)").inserted }
        let gone = (planned ?? [:]).keys.filter { !wanted.contains($0) }
        if !gone.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: gone)
            for identifier in gone { planned?.removeValue(forKey: identifier) }
        }
        var added = 0
        defer {
            if added > 0 || !gone.isEmpty {
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Due notices changed: \(added) planned, \(gone.count) removed")
            }
        }

        // The trigger matches these components in the phone's calendar, so they come
        // from the phone's calendar (an instant split, not a stored Gregorian day).
        let calendar = Calendar.current
        for (fireDate, reminder) in candidates {
            let identifier = "due_\(reminder.hash)"
            let content = Self.dueContent(for: reminder, fallbackLabel: "Upcoming")
            let notice = PlannedNotice(fireDate: fireDate, body: content.body, info: content.userInfo as NSDictionary)
            guard planned?[identifier] != notice else { continue }
            // The demo entered since this planning began: it adds nothing more.
            guard !DemoModeStore.isDemoActive else { return }
            let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            do {
                try await addRequest(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                planned?[identifier] = notice
                added += 1
            } catch {
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Failed to schedule due notification: \(error)")
                // Without the person's permission every other one is refused too.
                if (error as? UNError)?.code == .notificationsNotAllowed { return }
            }
        }
    }

    #if DEBUG
    /// Forgets what a new process does not know. `add` stands in for iOS taking a request; nil is iOS itself.
    func startAsNewProcessForTesting(add: (@Sendable (UNNotificationRequest) async throws -> Void)? = nil) {
        reminderListHash = nil
        planned = nil
        addRequest = add ?? { try await UNUserNotificationCenter.current().add($0) }
    }
    #endif

    // MARK: - Foreground Return

    /// On foreground return, sync delivered notifications and fire overdue ones.
    func onForegroundReturn() async {
        guard isEnabled else { return }
        // Demo guard — see onInboxUpdated.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        guard !inDemo else { return }
        guard !isRateLimited() else { return }

        await syncDeliveredToStore()

        guard let reminders = await ReminderBuilder.readReminderList() else { return }

        // Refresh TTL for active reminders (same as onInboxUpdated)
        let activeHashes = Set(reminders.map(\.hash))
        ReachedOutStore.refreshActive(hashes: activeHashes)
        lastTTLRefreshDate = Date()

        let now = Date()
        let center = UNUserNotificationCenter.current()
        var delivered = false

        for r in reminders {
            guard let dateTime = parseDueDateTime(r) else { continue }
            // Overdue check: must have due date in the past, be enabled, and qualify
            // (cannot use isQualifiedForNotification — it rejects past-due reminders)
            guard r.enabled else { continue }
            if r.source == "message" { guard r.action == "reply" else { continue } }
            guard isWithinWindow(r) else { continue }
            guard dateTime < now else { continue }
            guard !ReachedOutStore.hasNotified(hash: r.hash) else { continue }

            let content = Self.dueContent(for: r, fallbackLabel: "Overdue")
            let request = UNNotificationRequest(identifier: "overdue_\(r.hash)", content: content, trigger: nil)

            do {
                try await center.add(request)
                ReachedOutStore.markNotified(hash: r.hash)
                delivered = true
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Delivered overdue notification (len=\(r.content.count))")
            } catch {
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Failed to deliver overdue notification: \(error)")
            }
        }

        if delivered {
            recordReachout()
        }
    }

    // MARK: - Notification Content

    /// The content of a due (scheduled) or overdue reminder. It names the reminder's email the way every email
    /// notification does, so a tap opens it (`MessageDetailViewModel.resolveProviderTap`).
    static func dueContent(for reminder: Reminder, fallbackLabel: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Reminder"
        let dueLabel = ReminderBuilder.formatDueLabelForCard(reminder) ?? fallbackLabel
        content.body = "\(dueLabel): \(reminder.shownContent)"
        content.sound = .default
        var info: [AnyHashable: Any] = [
            "hash": reminder.hash, "messageId": reminder.email?.messageId ?? "", "source": reminder.source,
        ]
        if let email = reminder.email { info["accountId"] = email.accountId }
        EmailNotificationBuilder.setRfc822MessageId(reminder.rfc822MessageId, in: &info)
        content.userInfo = info
        return content
    }

    /// The notification for a new reply reminder. Its `userInfo` and its identifier name the email by the pair the tap,
    /// the action buttons (`NotificationActionRouter`) and the clear on read or on leaving the inbox
    /// (`NSEDataBridge.clearNotifications`) look up: the account and the provider's message id, never `MessageHeader.id`.
    static func nudgeRequest(for r: Reminder, header: MessageHeader?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        EmailNotificationBuilder.fill(
            content,
            signal: EmailNotificationBuilder.Signal(
                senderName: r.from ?? header?.from ?? "",
                senderEmail: header?.fromAddress,
                subject: r.subject ?? header?.subject ?? "",
                summaryBlurb: header.flatMap { $0.shown($0.summaryBlurb) },
                actionTag: r.action,
                reminderContent: r.shownContent,
                dueDate: r.dueDate,
                dueTime: r.dueTime
            ),
            accountId: r.email?.accountId ?? "",
            messageId: r.email?.messageId ?? "",
            rfc822MessageId: r.rfc822MessageId,
            observedUidValidity: header?.observedUidValidity
        )
        var info = content.userInfo
        info["hash"] = r.hash
        info["source"] = r.source
        content.userInfo = info
        let identifier = r.email.map {
            EmailNotificationBuilder.identifier(accountId: $0.accountId, messageId: $0.messageId)
        } ?? "nudge_\(r.hash)"
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    // MARK: - Notification Delivery

    private func deliverNotifications(_ candidates: [Reminder]) async {
        guard !isRateLimited() else {
            BackgroundSyncLogger.logDebug("[ProactiveNotify] Rate limited — skipping notification batch")
            return
        }

        let center = UNUserNotificationCenter.current()

        for r in candidates {
            let header: MessageHeader? = await {
                guard let messageId = r.messageId, !messageId.isEmpty else { return nil }
                return try? await AppDatabase.dbPool.read { db in
                    try MessageHeader.filter(Column("id") == messageId).fetchOne(db)
                }
            }()

            let request = Self.nudgeRequest(for: r, header: header)

            do {
                try await center.add(request)
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Delivered notification (len=\(r.content.count))")
            } catch {
                BackgroundSyncLogger.logDebug("[ProactiveNotify] Failed to deliver notification: \(error)")
            }
        }

        // Record once for the whole batch
        recordReachout()
    }

    // MARK: - Qualification

    /// Check if a reminder qualifies for notification at all.
    /// Source == "message" must be reply-tagged. KB reminders always qualify.
    /// Must be within the configured window and not past due.
    private func isQualifiedForNotification(_ reminder: Reminder) -> Bool {
        // Must be enabled
        guard reminder.enabled else { return false }

        // Message reminders: only reply-tagged
        if reminder.source == "message" {
            guard reminder.action == "reply" else { return false }
        }

        // Must be within window
        guard isWithinWindow(reminder) else { return false }

        // If has due date, must not be past due (overdue handled separately in onForegroundReturn)
        if let dateTime = parseDueDateTime(reminder), dateTime < Date() {
            return false
        }

        return true
    }

    // MARK: - Validity Checks

    /// Check if a message-based reminder's message is still in inbox.
    private func isMessageStillInInbox(_ reminder: Reminder) async -> Bool {
        guard let messageId = reminder.messageId, !messageId.isEmpty else { return false }
        let header = try? await AppDatabase.dbPool.read { db in
            try MessageHeader.filter(Column("id") == messageId).fetchOne(db)
        }
        guard let header else { return false }
        return header.isInInbox
    }

    // MARK: - Delivered Notification Sync

    /// Sync delivered UNNotifications to ReachedOutStore. Covers the case where
    /// UNCalendarNotificationTrigger fired while the app was killed — iOS delivered
    /// the notification but our store doesn't know yet.
    private func syncDeliveredToStore() async {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        for notif in delivered {
            let info = notif.request.content.userInfo
            guard let hash = info["hash"] as? String else { continue }
            if !ReachedOutStore.hasNotified(hash: hash) {
                ReachedOutStore.markNotified(hash: hash)
            }
        }
    }

    // MARK: - Rate Limiting

    private func isRateLimited() -> Bool {
        guard let last = lastReachoutDate else { return false }
        return Date().timeIntervalSince(last) < Self.minIntervalSeconds
    }

    private func recordReachout() {
        lastReachoutDate = Date()
        UserDefaults.standard.set(lastReachoutDate, forKey: "proactive.last_reachout")
    }

    // MARK: - Helpers

    private func computeListHash(_ reminders: [Reminder]) -> String {
        let sorted = reminders.map(\.hash).sorted()
        return sorted.joined(separator: ",")
    }

    /// Check if a reminder's due date is within the configured window.
    private func isWithinWindow(_ reminder: Reminder) -> Bool {
        guard let dueDateStr = reminder.dueDate else { return true }
        guard let dueDate = parseDate(dueDateStr) else { return true }
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: Date())
        let dueMidnight = calendar.startOfDay(for: dueDate)
        let daysDiff = calendar.dateComponents([.day], from: today, to: dueMidnight).day ?? 0
        return daysDiff <= windowDays
    }

    /// Parse "YYYY-MM-DD" + optional "HH:MM" into a Date.
    private func parseDueDateTime(_ reminder: Reminder) -> Date? {
        guard let dueDateStr = reminder.dueDate, let date = parseDate(dueDateStr) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        if let timeStr = reminder.dueTime {
            let timeParts = timeStr.split(separator: ":")
            if timeParts.count == 2, let hour = Int(timeParts[0]), let minute = Int(timeParts[1]) {
                components.hour = hour
                components.minute = minute
            }
        } else {
            components.hour = 9
            components.minute = 0
        }
        return calendar.date(from: components)
    }

    private func parseDate(_ str: String) -> Date? {
        FixedDateFormat.gregorianDay(str, timeZone: .current)
    }
}
