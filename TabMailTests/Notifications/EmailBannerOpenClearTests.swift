/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import UIKit
@testable import TabMail

/// Email banners are removed when the user opens the app: the first activation of
/// the process. A background launch (no activation) removes nothing, and later
/// activations of the same process remove nothing. Each test drives the app
/// lifecycle notifications on its own `NotificationCenter`.
@MainActor
@Suite("Email banners removed when the app is opened")
struct EmailBannerOpenClearTests {

    private final class RemoveCounter {
        var count = 0
    }

    private func makeStarted() -> (clear: EmailBannerOpenClear, counter: RemoveCounter, center: NotificationCenter) {
        let counter = RemoveCounter()
        let clear = EmailBannerOpenClear(remove: { counter.count += 1 })
        let center = NotificationCenter()
        clear.start(notificationCenter: center)
        return (clear, counter, center)
    }

    @Test("A cold launch in the foreground removes the email banners")
    func coldForegroundLaunch_removes() {
        let (clear, counter, center) = makeStarted()
        withExtendedLifetime(clear) {
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(counter.count == 1)
        }
    }

    @Test("A background launch removes nothing")
    func backgroundLaunch_removesNothing() {
        let (clear, counter, center) = makeStarted()
        withExtendedLifetime(clear) {
            // A silent push, a background refresh or a notification action: the app
            // runs and goes back to the background without ever becoming active.
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            #expect(counter.count == 0)
        }
    }

    @Test("The first open of a background-launched process removes them; later activations do not")
    func firstOpenAfterBackgroundLaunch_removesOnce() {
        let (clear, counter, center) = makeStarted()
        withExtendedLifetime(clear) {
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            #expect(counter.count == 0)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            #expect(counter.count == 0)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(counter.count == 1)
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(counter.count == 1)
        }
    }

    @Test("Starting again installs no second observer")
    func startIsIdempotent() {
        let (clear, counter, first) = makeStarted()
        let second = NotificationCenter()
        withExtendedLifetime(clear) {
            clear.start(notificationCenter: second)
            second.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(counter.count == 0)
            first.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(counter.count == 1)
        }
    }
}

/// The app's own wiring, which a unit test cannot drive: the launch installs the
/// shared instance, the shared instance removes the email banners, and that removal
/// removes only what `emailBannerIdentifiers` picks. Each check reads the source with
/// every run of whitespace made one space.
@Suite("Email banner removal wiring")
struct EmailBannerOpenClearWiringTests {

    private static let projectRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        let raw = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The text of `text` from `start` up to the next `end` after it.
    private static func body(of text: String, from start: String, to end: String) throws -> Substring {
        let open = try #require(text.range(of: start), "\(start)")
        let close = try #require(text[open.upperBound...].range(of: end), "\(end) after \(start)")
        return text[open.upperBound..<close.lowerBound]
    }

    private static func count(_ needle: String, in text: some StringProtocol) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("The launch installs the shared instance, once")
    func launchInstallsSharedInstance() throws {
        let appDelegate = try Self.source("TabMail/App/AppDelegate.swift")
        let launch = try Self.body(
            of: appDelegate,
            from: "didFinishLaunchingWithOptions launchOptions:",
            to: " func ")
        #expect(Self.count("EmailBannerOpenClear.shared.start()", in: launch) == 1)
        #expect(Self.count("EmailBannerOpenClear", in: appDelegate) == 1)
    }

    @Test("The shared instance removes the email banners")
    func sharedInstanceRemovesEmailBanners() throws {
        let text = try Self.source("TabMail/Services/Notifications/EmailBannerOpenClear.swift")
        #expect(text.contains("static let shared = EmailBannerOpenClear(remove: removeEmailBanners)"))
        #expect(text.contains(
            "private static func removeEmailBanners() { Task { await NotificationCleanupService.removeEmailBanners() } }"))
    }

    @Test("The removal removes only the identifiers emailBannerIdentifiers picks")
    func removalRemovesOnlyEmailBanners() throws {
        let text = try Self.source("Shared/Notifications/NotificationCleanupService.swift")
        let removal = try Self.body(of: text, from: "static func removeEmailBanners() async {", to: " static func ")
        #expect(removal.contains("let toRemove = emailBannerIdentifiers(delivered.map(snapshot(from:)))"))
        #expect(Self.count("removeDeliveredNotifications(withIdentifiers: toRemove)", in: removal) == 1)
        #expect(Self.count("removeDeliveredNotifications", in: removal) == 1)
        #expect(Self.count("removeAllDeliveredNotifications", in: removal) == 0)
    }

    /// A read clears an email's banners two ways (#1453): the app's own by identifier at once, then every email banner
    /// that names the email by content (the extension's keep the push's system identifier).
    @Test("Clearing a read email's banners removes by identifier, then by content")
    func clearRemovesByIdentifierThenByContent() throws {
        let text = try Self.source("TabMail/Services/NSEDataBridge.swift")
        let clear = try Self.body(of: text, from: "static func clearNotifications(_ emails: [NotifiedEmail]) {", to: " // MARK: ")
        #expect(Self.count("UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: emails.map {", in: clear) == 1)
        #expect(Self.count("EmailNotificationBuilder.identifier(accountId: $0.accountId, messageId: $0.messageId)", in: clear) == 1)
        #expect(Self.count("Task { await NotificationCleanupService.removeEmailBanners(naming: named) }", in: clear) == 1)
        #expect(Self.count("guard !emails.isEmpty else { return }", in: clear) == 1)
        #expect(Self.count("let named = Set(emails)", in: clear) == 1)
        #expect(Self.count("removeAllDeliveredNotifications", in: clear) == 0)
    }

    @Test("The content clear removes only the email banners naming one of the emails")
    func contentClearRemovesOnlyNamedEmailBanners() throws {
        let text = try Self.source("Shared/Notifications/NotificationCleanupService.swift")
        let removal = try Self.body(of: text, from: "static func removeEmailBanners(naming emails: Set<NotifiedEmail>, keeping kept: String? = nil) async {", to: " static func ")
        #expect(removal.contains("let toRemove = emailBannerIdentifiers(delivered.map(snapshot(from:)), naming: emails).filter { $0 != kept }"))
        #expect(Self.count("guard !emails.isEmpty else { return }", in: removal) == 1)
        #expect(Self.count("guard !toRemove.isEmpty else { return }", in: removal) == 1)
        #expect(Self.count("removeDeliveredNotifications(withIdentifiers: toRemove)", in: removal) == 1)
        #expect(Self.count("removeDeliveredNotifications", in: removal) == 1)
        #expect(Self.count("removeAllDeliveredNotifications", in: removal) == 0)
    }

    @Test("The inbox observer and a read both clear through clearNotifications")
    func observerAndReadClearThroughClearNotifications() throws {
        let database = try Self.source("TabMail/Services/AppDatabase.swift")
        #expect(Self.count("InboxNotificationObserver(clear: NSEDataBridge.clearNotifications)", in: database) == 1)
        let actions = try Self.source("TabMail/Services/Account/AccountManagerActions.swift")
        let markRead = try Self.body(of: actions, from: "func markRead(", to: " func ")
        #expect(Self.count("NSEDataBridge.clearNotifications(Self.notifiedInboxEmails(messages))", in: markRead) == 1)
    }

    @Test("The epoch clear removes only the email banners of the discarded numbering")
    func epochClearRemovesOnlyTheDiscardedNumbering() throws {
        let text = try Self.source("Shared/Notifications/NotificationCleanupService.swift")
        let removal = try Self.body(
            of: text, from: "static func removeEmailBanners(accountId: String, observedUnder epoch: Int) async {", to: " static func ")
        #expect(removal.contains(
            "let toRemove = emailBannerIdentifiers( delivered.map(snapshot(from:)), accountId: accountId, observedUnder: epoch)"))
        #expect(Self.count("removeDeliveredNotifications(withIdentifiers: toRemove)", in: removal) == 1)
        #expect(Self.count("removeDeliveredNotifications", in: removal) == 1)
        #expect(Self.count("removeAllDeliveredNotifications", in: removal) == 0)
    }

    /// Only inbox emails have banners, and another folder's ids can equal unrelated inbox emails' (#1996).
    @Test("A renumbered mailbox clears banners only when it is the inbox, by the numbering it had")
    func resetClearsOnlyTheInboxesBanners() throws {
        let text = try Self.source("TabMail/Services/Account/AccountManagerUidValidityReset.swift")
        #expect(text.contains(
            "if isInboxRole { clearDeliveredNotificationsForPurgedInbox( accountId: accountId, messageIds: purgeResult.purgedMessageIds, discardedEpoch: folder.lastKnownUidValidity) }"))
        #expect(Self.count("clearDeliveredNotificationsForPurgedInbox(", in: text) == 2, "one call and its declaration")
        #expect(Self.count(
            "Task { await NotificationCleanupService.removeEmailBanners(accountId: accountId, observedUnder: discardedEpoch) }",
            in: text) == 1)
        #expect(text.contains(
            "inboxObserver: isInboxRole ? AppDatabase.shared.withLock { $0?.inboxNotificationObserver } : nil"),
            "the inbox's own deletes clear no banner by a reused id")
    }

    /// The extension's banner keeps the push's system identifier, so the app's own identifier never finds it (#1997).
    @Test("The app's reply notification replaces the email's older banner, found by content, and keeps itself")
    func replyNotificationReplacesTheExtensionsBanner() throws {
        let text = try Self.source("TabMail/Services/Account/AccountManagerAI.swift")
        let body = try Self.body(of: text, from: "private func postReplyNotificationIfNeeded(", to: "if outcome == .dropped")
        #expect(body.contains("post: { try await UNUserNotificationCenter.current().add(request) },"))
        let record = try #require(body.range(of: "record: {"))
        let withdraw = try #require(body.range(of: "withdraw: {"))
        let older = try #require(body.range(of: "removeOlder: {"))
        try #require(record.upperBound < withdraw.lowerBound && withdraw.upperBound < older.lowerBound)
        #expect(body[record.upperBound..<withdraw.lowerBound].contains("msg.notified = true"))
        let withdrawn = body[withdraw.upperBound..<older.lowerBound]
        #expect(withdrawn.contains("removeDeliveredNotifications(withIdentifiers: [notificationId])"))
        #expect(withdrawn.contains("removePendingNotificationRequests(withIdentifiers: [notificationId])"))
        #expect(body[older.upperBound...].contains(
            "await NotificationCleanupService.removeEmailBanners(naming: [email], keeping: notificationId)"))
        #expect(Self.count("removeEmailBanners", in: body) == 1)
    }

    private struct Refused: Error {}

    /// The steps `postReplacingOlderBanner` took, with the outcome each step is given.
    @MainActor
    private static func steps(postFails: Bool = false, record: Result<AIWriteOutcome, Refused>) async -> [String] {
        var steps: [String] = []
        _ = try? await AccountManager.postReplacingOlderBanner(
            post: {
                if postFails { throw Refused() }
                steps.append("posted")
            },
            record: {
                let outcome = try record.get()
                steps.append("recorded")
                return outcome
            },
            withdraw: { steps.append("withdrawn") },
            removeOlder: { steps.append("older removed") })
        return steps
    }

    /// A new-mail notice is never lost: whatever fails on the way, the older banner stays (#1997).
    @MainActor
    @Test("The older banner goes only after the new one is posted and recorded")
    func olderBannerGoesLast() async {
        let done = await Self.steps(record: .success(.written))
        #expect(done == ["posted", "recorded", "older removed"])
        let postFailed = await Self.steps(postFails: true, record: .success(.written))
        #expect(postFailed.isEmpty)
        let recordFailed = await Self.steps(record: .failure(Refused()))
        #expect(recordFailed == ["posted"])
        let emailMoved = await Self.steps(record: .success(.dropped))
        #expect(emailMoved == ["posted", "recorded", "withdrawn"])
    }

    @Test("An email removed on another device clears its banners through clearNotifications")
    func mergedInboxRemovalsClearThroughClearNotifications() throws {
        let text = try Self.source("TabMail/Services/NSEDataBridge.swift")
        let merge = try Self.body(of: text, from: "private static func mergeInboxRemovals(", to: " func ")
        #expect(merge.contains("clearNotifications(removals.filter { consumedSet.contains($0.id) }.map {"))
        #expect(Self.count("removeDeliveredNotifications", in: merge) == 0)
    }

    /// A read clears the banners of its inbox rows only (#1453): an IMAP message id is a per-folder UID, so a row read
    /// in another folder can carry the same id as an unread inbox email whose banner must stay.
    @Test("A read names only its inbox rows for the banner clear")
    func readNamesOnlyInboxRows() {
        func header(_ uid: String, folder: String) -> MessageHeader {
            MessageHeader(messageId: uid, subject: "s", from: "a", fromAddress: "a@example.com", to: "b@example.com",
                          date: Date(), snippet: "", folderId: "acc1:\(folder)", accountId: "acc1", folderPath: folder,
                          isInInbox: folder == "INBOX")
        }
        let named = AccountManager.notifiedInboxEmails([header("1500", folder: "Archive"), header("7", folder: "INBOX")])
        #expect(named == [NotifiedEmail(accountId: "acc1", messageId: "7")])
        #expect(AccountManager.notifiedInboxEmails([header("1500", folder: "Archive")]).isEmpty)
    }

    /// The classifier reads `hash`; `ProactiveNotifyService` must write that key on
    /// every reminder and nudge it posts, or opening the app would remove them.
    @Test("Every reminder and nudge ProactiveNotifyService posts carries the hash key")
    func remindersCarryTheHashKey() throws {
        let text = try Self.source("TabMail/Services/AI/ProactiveNotifyService.swift")
        #expect(Self.count("\"hash\": reminder.hash,", in: text) == 1, "dueContent")
        #expect(Self.count("info[\"hash\"] = r.hash", in: text) == 1, "nudgeRequest")
        #expect(Self.count("let content = Self.dueContent(for: reminder, ", in: text) == 1, "due")
        #expect(Self.count("let content = Self.dueContent(for: r, ", in: text) == 1, "overdue")
        #expect(Self.count("let request = Self.nudgeRequest(for: r, header: header)", in: text) == 1, "nudge")
        #expect(Self.count("UNNotificationRequest(identifier:", in: text) == 3)
        #expect(Self.count("UNMutableNotificationContent()", in: text) == 2, "both builders, nothing built elsewhere")
    }

    /// Each email category is registered with the system, so its action buttons show.
    @Test("Every email category is registered at launch")
    func everyEmailCategoryIsRegistered() throws {
        let appDelegate = try Self.source("TabMail/App/AppDelegate.swift")
        for category in EmailNotificationBuilder.categoryIdentifiers {
            #expect(Self.count("identifier: \"\(category)\",", in: appDelegate) == 1, "\(category)")
        }
    }
}
