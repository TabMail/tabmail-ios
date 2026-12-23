# 161. Email banners are cleared when the app is opened; the inbox observer reads nothing at launch

**Rule (2026-11-24, #1385).** The first `UIApplication.didBecomeActiveNotification` of a process (a cold
launch in the foreground, or the first time the user brings up a process iOS launched in the background)
removes every delivered EMAIL banner (`EmailBannerOpenClear`, installed from
`AppDelegate.application(_:didFinishLaunchingWithOptions:)`, calling
`NotificationCleanupService.removeEmailBanners`). A background launch (silent push, background refresh, a
notification's action button) never activates the app and removes nothing. Later activations of the same
process remove nothing. Reminders and every other notification stay; the badge is not touched.

**Which notifications are email banners** (`NotificationCleanupService.isEmailBanner`, unit-tested on
`DeliveredNotificationSnapshot`):

- kept: anything whose `userInfo` has `ProactiveNotifyService`'s `hash` key (its `due_` / `overdue_`
  reminders and its nudges, even a nudge built with `EmailNotificationBuilder.fill`);
- email: a category `EmailNotificationBuilder.fill` sets (`EmailNotificationBuilder.categoryIdentifiers`:
  `EMAIL`, `EMAIL_TAG_ARCHIVE`, `EMAIL_TAG_DELETE`);
- email: a new-mail push the notification extension delivered bare, with no fill: `userInfo["provider"]` in
  `EmailNotificationBuilder.newMailPushProviders` (`gmail`, `outlook`, `imap_new_mail`; not
  `consent_error` or `imap_reconnect`);
- everything else is kept.

**Why by content, not by identifier.** The push worker sets no `apns-collapse-id`, so a banner the
notification extension delivers keeps the push's system-assigned identifier (the extension cannot change a
request's identifier and posts no local notifications). Only the banners the main app posts itself (the
reply banner in `AccountManagerAI`, `ProactiveNotifyService` nudges) use
`EmailNotificationBuilder.identifier` (`email-<accountId>-<messageId>`). So a clear by that identifier alone
misses extension-delivered banners.

**Read and leave-the-inbox clears match by content too (#1453).** `NSEDataBridge.clearNotifications`, which
both `InboxNotificationObserver` (once per commit, with every row that left the inbox) and
`AccountManager.markRead` call, removes by the app identifier at once (the app's own banners), then runs
`NotificationCleanupService.removeEmailBanners(naming:)`: every delivered email banner whose `userInfo`
names one of the emails (`accountId` and `messageId`, `DeliveredNotificationSnapshot.email`). A read names
its inbox rows only (`AccountManager.notifiedInboxEmails`): an IMAP message id is a per-folder UID, so a row
read in another folder could name an unrelated inbox email's banner. Reply nudges carry `hash`, so the content
match never removes them. The clear after the extension's
inbox removals are merged (`NSEDataBridge.mergeInboxRemovals`) goes through `clearNotifications` too, and the app's
reply notification removes the email's older banner by content (#1997), only after its own is posted and recorded
(`AccountManager.postReplacingOlderBanner`), so a failure or a suspension on the way never leaves the email with none.

**A renumbered inbox clears by epoch (#1996).** After a UIDVALIDITY reset of the inbox,
`AccountManager.clearDeliveredNotificationsForPurgedInbox` removes the app's own banners by the purged ids, then every
email banner of the account whose `userInfo` carries the discarded UIDVALIDITY
(`removeEmailBanners(accountId:observedUnder:)`). Not by the purged ids: the new numbering reuses them, and the push of
a new email can be what reveals the reset, so an id match could remove that new email's banner. For the same reason
the purge's own write makes `InboxNotificationObserver` forget the account's rows (`forgetInboxRows(accountId:)`), so
the deletes clear nothing by id (`UidValidityResetBodyPurgeTests.purgedInboxRowsClearNoBannerByID`). A reset of another
folder clears nothing: its ids can equal unrelated inbox emails'.

**A reminder notification names its email by account and provider id (#2085).** `Reminder.email` (a
`NotifiedEmail`, set by `ReminderBuilder` from the inbox row) is what `ProactiveNotifyService.nudgeRequest` and
`dueContent` put in `userInfo` and in the nudge's identifier. `Reminder.messageId` is the row's own key
(`MessageHeader.id`), for screens inside the app only: in a notification it matches nothing, so the tap falls back to
the inbox, the action buttons queue an operation no server accepts, and the clear by identifier misses the nudge. A
nudge shares its email banner's identifier, so it replaces the app's own banner for that email. Due and overdue
reminders carry the same pair for the tap, have no action buttons, and are not cleared with the email. `Reminder.email` is nil while the email's move into the inbox is pending (a row that is
not folder-native, ADR-IOS-061): its id is still the old folder's, which on IMAP can be another inbox email's UID, so
such a reminder opens the inbox and its buttons do nothing. Tests: `ReminderNotificationTargetTests`.

**The app's reply notification follows the same rule (#2086).** `AccountManager.replyRequest` names the email by
`MessageHeader.notifiedEmail`, the one place that decides it (`ReminderBuilder` and `notifiedInboxEmails` use it too).
While the move into the inbox is pending it names none: a tap only opens the app and the buttons do nothing. It carries
no `provider`, so `NotificationDelegate.nseMessageDeepLink` also accepts an `accountId` with no reminder `hash`; before
that, a tap on it opened the app but never the email.

**The observer starts empty.** `InboxNotificationObserver` no longer seeds its rowid map with a whole-inbox
read inside the launch write (the removed `seed(_:)`, `SELECT rowid, accountId, messageId FROM messageHeader
WHERE isInInbox = 1`, which held the writer for one index entry plus one table row per inbox message on
every database open). `AppDatabase.makeInboxNotificationObserver` only registers it
(`pool.add(transactionObserver:)`). It learns a row from any insert or update after registration, so an
email that arrives or is touched after launch and then leaves the inbox still has its app-posted banner
(`email-<accountId>-<messageId>`) cleared. Memory 078's "Startup populate via `WHERE isInInbox = 1` once
during `AppDatabase.init`" describes the earlier design.

**Accepted edges.** No email is lost or changed in any of them.

- A banner shown before a background launch, for an email that leaves the inbox while the app stays in the
  background, stays until the app is opened or the 24-hour `NotificationCleanupService` sweep removes it.
- A reply nudge (`ProactiveNotifyService`, identifier `email-<accountId>-<messageId>`, with `hash`) is kept
  on open. When its email later leaves the inbox in a process started after the nudge was posted, the
  observer has not seen that row (its map starts empty), so the nudge stays until the 24-hour sweep. The
  removed launch seed used to clear it.
- The one-time `VACUUM` that switches the email database to `auto_vacuum = INCREMENTAL` (the upgrade the
  user starts, ADR-IOS-121, #1450) empties the map once it commits (`InboxNotificationObserver.forgetInboxRows`,
  called from `SyncEngine.switchEmailDatabaseToIncremental` inside the same write), because the map is keyed
  by rowid and SQLite documents that a `VACUUM` may renumber the rowids of a table without an INTEGER PRIMARY
  KEY (it keeps them on `messageHeader`, measured). The map is then as at a fresh launch: a row learned before
  the switch that leaves the inbox after it keeps its banner until the app is opened or the 24-hour sweep. A
  switch that fails, or is interrupted while it builds its copy, rolls back and leaves the map as it was (a
  copy-back is not interrupted, memory 162: it commits, and the map is emptied then). The nightly `incremental_vacuum`
  steps move pages, not rows, and leave it. Pinned by `IncrementalVacuumTests.theSwitchEmptiesTheInboxObserversMap`
  and `aSuspensionRollsTheUpgradeBack`.

- When an IMAP move into the inbox lands, the row's old key is deleted and the observer clears by the source folder's
  id. An unrelated inbox email with the same id loses its banner if it is still shown (display only).

**Supersedes in memory 078** (left unchanged there, its text is hash-pinned): the observer's "Startup
populate via `WHERE isInInbox = 1` once during `AppDatabase.init`", and "Survives FG" for active
notifications, which no longer holds for email banners at the first activation of a process.

**Tests.** `NotificationCleanupServiceTests` (the predicate: email banners removed, reminders, nudges,
`consent_error`, `imap_reconnect` and unknown notifications kept; the same through
`NotificationCleanupService.snapshot(identifier:date:content:)` on content the real
`EmailNotificationBuilder.fill` built, on a bare push, and on the nudge and due/overdue reminder shapes),
`EmailBannerOpenClearTests` (first activation removes once, a background launch removes nothing, a later
activation removes nothing, a second `start` installs no second observer; source fences for the launch
install, the shared instance's removal, `removeEmailBanners` removing only `emailBannerIdentifiers`, the
`hash` key on every `ProactiveNotifyService` notification, and every email category registered),
`InboxNotificationObserverTests` (post-launch arrive-then-leave clears; a row present before registration
and never touched is not tracked; opening the database reads no inbox rows; one clear call per commit).
For #1453: `NotificationCleanupServiceTests.emailBanners_namingAnEmail_foundByContent` (the content match) and
`EmailBannerOpenClearTests` (source fences for `clearNotifications`, `removeEmailBanners(naming:)` and both
callers; `readNamesOnlyInboxRows`).
