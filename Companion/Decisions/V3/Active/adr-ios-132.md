## ADR-IOS-132: The Assistant Reaches a Google Account Only Through Its Own Connection

**Status:** Active (2026-12-23).

**Context:** The assistant has its own Google sign-in, connection and calendar object (ADR-IOS-129, ADR-IOS-131). This
puts them to use in the chat. What the user does without the assistant doesn't change.

**Decision:**
1. **The choice is about the account.** `AccountManager.assistantUsesOwnServer(_:)`: a Google account, in a build with the
   assistant's client ID. It never asks what is connected right now, so a missing sign-in can't lead back to the account's
   own calendar. Without a client ID nothing changes.
2. **Two objects, made and removed together.** `connectGoogleCalendar` sets the account's own calendar and the assistant's
   (`assistantCalendars`) in one step. What the assistant's one remembers from Google ends with the sign-in, and when the
   demo starts (`forgetWhatGoogleSaid`).
3. **One door for the tools.** The tools get calendars only from the `CalendarProviderDispatch` functions that take the
   `ToolInvocation`. Settings, the import of calendar files and the details of an event the user taps keep the account's own.
   A test reads the tools' source for any way past it.
4. **The queue chooses by row.** A change made at once (`neverWaits`) goes to the assistant's calendar and is read back there;
   one an older version queued goes to the account's own (`calendar(ofChangeTo:neverWaits:send:)`).
5. **A new or changed event: the app's card first** (`ConfirmedCalendarChange`), then Google's question where Google asks, one
   change at a time. The app can't know before it sends whether Google asks: "Always allow" is kept at Google, a company can
   switch the question off, and Google says not to assume either. From the tap on, the app's
   card says "Asking Google…", never that the change was made, until the tool knows how it ended (`underWay`). Then the first
   line of each card says it ("Created this event", "Not created", "Failed to create this event"); where it can't be known,
   it stays the question. A card for several dates of which none is known to be deleted and only some are open says "Delete
   not confirmed". The queue ends a change
   Google asks about with nothing changed (`CalendarOpOutcome.asks`). With the user's tap the change is a new row, and the
   answer stays in memory (`CalendarSend.answer`), so an app that was closed never sends it. Before it is sent, the request
   must still run and the sign-in must be the one from before the question. The answer goes out in a task of its own:
   Stop ends what comes after it, not the change halfway. "Don't allow" goes to Google directly and is the end, whatever
   Google says.
6. **A delete: Google's question is the only card, so one tap deletes** (`ConfirmedCalendarChange.delete`). Google asks about
   every delete and offers no "Always allow" there. The first request goes out before any tap; nothing but Google's question
   stands in between, so this holds only for the user's own meeting in their main calendar (`isOwnMeeting`), in a chat that is
   open on the screen (`AgentUISink.isOpen`). Everywhere else the app's card comes first.
   - The app's words on the card come from the call that waits (`OpenQuestion.eventId`, `emailsGuests`) and the event as just
     read, never from what the assistant says.
   - If Google deletes without asking, the chat says so, and on this account the app's card comes first from then on
     (`AssistantAsksFirst`, one flag for each account, set before the change's row goes). Several deletes go one after the other, so at
     most one can slip through. The row is marked (`PendingCalendarOperation.unaskedKey`), so this also holds after a lost
     answer or a closed app, once the calendar shows that the event is gone.
   - The request goes out once. After a lost answer or a restart only the calendar is read.
   - "Stop", the closed chat (`ChatPillState.chatShows`) or a failure ends the request; the other events aren't tried.
7. **A missing sign-in is asked for in the chat** (`AssistantSignInRequest`), with a tap before Google's page opens. A change
   always asks, before anything is read or shown; for reading, "Not now" counts until the app is closed, and the result
   names the account as not read. Nothing is asked where no chat is open.
8. **Every list says how often an event repeats, in every calendar.** Google and Outlook list single dates without the
   rule. With the mark alone the assistant can take a monthly event for one every two weeks, so `calendar_read` and
   `calendar_search` both read each series once (`CalendarToolHelpers.resolveMasterRecurrence`), and an opened date reads its
   own (`seriesOfOpened`). iCloud's rows carry the rule already.
   - At most four series of an account are read at once (`seriesReadsAtOnce`). Outlook allows "four concurrent requests" for
     one app and mailbox, calendars included (learn.microsoft.com/en-us/graph/throttling-limits, "Outlook service limits",
     read 2026-12-24; ADR-IOS-103).
   - A series that can't be read leaves the mark alone, after that one read.
   - A question of Google's never comes up for a rule (`withoutQuestions`): a list could bring one for each series. Where a
     company makes Google ask before every read, the rule therefore stays unknown.
   - No rule is kept: a change made elsewhere would show the old one. Each list costs one call for each series, and the
     limits have room for that. The list of calendars is kept, and read again when the user opens the calendar settings.
9. **The card says what a new time of a whole series resets.** Google's question doesn't. `resetNote` counts the dates of the
   coming year that the calendar doesn't show as the series has them, in one listing (at most four pages). Where they can't
   be counted from one repeat rule, the line stands without a number.
10. **A change that can't be read back for good ends as `unclear`** at the second reading. It would otherwise hold back every
   later change of the account.
11. **For a new or changed event the app's own card comes first because it shows all that changes.** Google's text names the
   event, but may leave out new notes or guests, and the app's line on Google's card goes while that text names the event.
   So `make` runs only after a yes on the app's own card, and hands Google's card the same event that card showed.
12. **An event's own text has a field of its own** (`CalendarToolHelpers.eventAnswer`). Others may have written a title, and
   the answers of the tools that change an event repeat it. It stands only in `event_text`, one line for each event, and no
   sentence of the app's repeats it. The backend puts the source line on that field alone (`readableEventAnswer`), so the
   rest of the answer can still tell the assistant what to do next. The JSON has plain slashes: the backend looks for web
   addresses in it. `ChatIdTranslator` turns the event IDs of these answers into numbers as in a listing. The privacy filter can take
   such a number of four digits or more beside a word like "code" for a one-time code. It then travels under a placeholder,
   which a tool call and the shown answer get back.
   The name of an event's time zone and the values of its dates and rule can be somebody else's text too. A refusal quotes a
   zone's name only if the assistant gave it (`CalendarProviderError.unrecognizedTimeZone(given:)`), and of a value that can't
   be read or moved only the name of its property or part, at most with a number or date the app has read from it. It never
   quotes a calendar server's own message, which can repeat parts of the event: only the status and Google's or Microsoft's
   one-word reason (`AccountManager.badRequestReason`). Nor does it name a file somebody attached
   (`ExchangeCalendarProvider.putBackTooLarge`). `RecurrenceTail`'s refusals for a series split in two still quote its
   rule; the assistant can't reach them, as it can't change a series from one date on.

**Consequences:** Removing the sign-in under Settings deletes it on this device only (ADR-IOS-129). The text there says so,
and that removing TabMail's access at Google ends the mail too. `AssistantCalendarSwitchTests` runs every tool with and without the
sign-in and expects no request to the account's own calendar.
