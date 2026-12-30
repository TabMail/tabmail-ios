<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current note (2026-12-30, #2418, #2419): what iOS holds planned follows the reminders.**
> - **One mark, asked only on arrival and once overdue.** `ReachedOutStore` keeps one mark per reminder for 48 hours; the
>   per-trigger key in decision 3 is not what the code has. The due notice (`due_approaching`) no longer asks it: a reminder
>   told on arrival is told again shortly before it is due.
> - **Planned after every rebuild of the list.** `ReminderBuilder.invalidateCache` rebuilds the list and then calls
>   `ProactiveNotifyService.planDueNotifications`, so a new, changed, archived, answered, deleted or switched-off reminder,
>   or one of a removed account, counts at once, not after the next AI run. The AI run, the settings page and the assistant's settings tool call it too;
>   switched off in Settings means nothing is planned.
> - **How it plans.** It reads only the kept list, never the database: none kept means a newer read is under way or the
>   last one failed, and the next list that is kept ends in a planning of its own. One planning at a time; a call during one makes it look once more. Notices change one by one
>   (the same identifier replaces, only the gone ones are removed), and iOS is asked only for a difference from what this
>   process knows iOS accepted. In the demo nothing changes.
> - **A failed read gives no list** (`ReminderBuilder.readReminderList` is nil): it is not kept, and nothing is planned,
>   removed, switched off or cleaned up from it. A list read before the latest change is not kept either.
> - **Accepted limits:**
>   - after "min before due" is made shorter, a reminder already told can be told a second time;
>   - a due time counts in the phone's time zone; the zone written with a knowledge-base reminder is not used;
>   - a knowledge-base reminder whose due notice was swiped away can still get the overdue one on opening the app;
>   - an email that only the notification extension has seen is planned once the app runs: on opening it, or in a background
>     refresh iOS grants. If neither happens before the notice's time, there is no due notice;
>   - an email marked "reply" by another device's result (Device Sync) is planned only at the next change or sync: that write
>     isn't announced when it comes with an action or a reply job.
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-026: Proactive Local Notifications (Replicating TB's Nudge System)

**Context:** TB's `proactiveCheckin.js` delivers browser notifications for reminders via two deterministic triggers. iOS needs the same functionality using `UNUserNotificationCenter` local notifications, which work even when the app is killed (via `UNCalendarNotificationTrigger`).

**Decision:**
1. **Two triggers matching TB:**
   - `new_reminder` — fired after AI message processing detects new reply-tagged reminders within the configured window. Debounced 1s.
   - `due_approaching` — scheduled via `UNCalendarNotificationTrigger` N minutes before a reminder's due date/time. Reschedules on every reminder list change.
2. **`ProactiveNotifyService` actor** — singleton orchestrator. Called from `AccountManagerAI.processMessagesForAccount()` (after drain) and `RootView` on foreground return.
3. **`ReachedOutStore`** — UserDefaults-backed dedup keyed by `"{reminderHash}:{triggerType}"`. Prune splits on LAST colon (reminder hashes contain colons like `m:msgId`).
4. **Separate `NotificationDelegate`** — `UNUserNotificationCenterDelegate` extracted from `AppDelegate` into its own class because `UIApplicationDelegate` makes `AppDelegate` implicitly `@MainActor`, conflicting with the delegate's arbitrary-thread callbacks in Swift 6.
5. **Foreground return delivered-notification sync** — `onForegroundReturn()` syncs `deliveredNotifications()` to `ReachedOutStore` before checking for overdue reminders. Covers the case where `UNCalendarNotificationTrigger` fired while the app was killed (delegate never ran).
6. **No LLM calls** — notification content is template-based string interpolation, matching TB.
7. **Rate limiting** — 60s minimum between immediate notifications, matching TB's `MIN_INTERVAL`.

**Consequences:**
- Notifications work even when app is killed (calendar triggers are OS-managed)
- Deep link on notification tap posts `.proactiveNotificationTapped` — observer not yet implemented (follow-up)
- Settings: toggle, window days, advance minutes — all in TabMailSettingsView "Notifications" section

---
