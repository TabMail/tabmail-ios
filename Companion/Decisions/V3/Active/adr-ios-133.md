## ADR-IOS-133: A Calendar Change the Assistant Makes Is Made at Once or Not at All

**Status:** Active (2026-12-23).

**Context:** A calendar change confirmed in the chat was put into a queue that kept it until the calendar took it. Without a
connection, with a full mailbox or behind another change it could be made hours later, when the user no longer expected it,
and the chat said "queued", which reads as done. Sending it again after a lost answer could also tell guests twice.

**Decision:**
1. **Sent once, right after the tap, or never.** Without a connection the tools answer "nothing was changed" before any
   lookup and without a card. Queued rows carry one mark (`PendingCalendarOperation.neverWaitsKey`, in the arguments they
   already store: no column, no migration). Which rows may still be sent is kept in memory only
   (`AccountManager.calendarOpsToSend`), so a row that outlives the app is never sent.
2. **Three ends** (`CalendarOpOutcome`):
   - made;
   - nothing changed: the calendar refused it, also for now (423, 425, 429, a full mailbox, a failed precondition, an Outlook series that kept changing), or no
     connection was made (`AccountManager.nothingChanged`);
   - not known: the request left the phone and no clear answer came (connection lost, timeout, 408, 409, 5xx).
3. **Not known is settled by reading, never by sending again** (`readCalendarChange`). The tool reads once when its wait of
   10 seconds ends. If the calendar doesn't show the change, or can't be read, the row stays, and the next drain reads
   once more and decides: the inbox then says that it was made, or that the calendar doesn't show it. No new timer.
4. **What counts as there:** a delete: the event is gone or cancelled. An edit: every value it asked for
   (`CalendarToolHelpers.shows`). A new event: the id the app sent it with (`CalendarProvider.createdEventId`; the
   assistant's Google calendar: ADR-IOS-131): the event's own id on Google, its file on CalDAV, `transactionId` on Outlook, which Graph can't filter by, so the events that
   start from one day before to eight days after its start are listed and compared.
5. **Behind a change that isn't settled nothing new is sent** on that account. If an earlier change turns out to be there
   and the new one asks for the same (another new event, or the same change to the same event), it isn't sent either: the
   answer says so and names both events (ADR-IOS-132, point 12).
6. **Exceptions, sent later as before:** the rest of a change of which a part is confirmed written
   (`PendingCalendarOperation.hasBegun`), since half a change is worse than a late one, and rows an older version queued.
7. **A new length of an Outlook series** resets the occurrences changed on their own, and only the row's record can put them
   back. If the answer to that write is lost (`seriesWriteIsOpen`), the next drain reads the series: it holds the new length,
   and the put-back follows; or it doesn't, and the change ends as not shown. The write itself is never sent again
   (`SeriesEditRecorder.isSentOnce`). If it landed and another app then changed the series' time before that drain, the
   occurrences stay reset, and the inbox offers their saved files. A sign-in that ends in between doesn't end the change
   either: it goes on after the next sign-in. Refused at its own sending, a change ends with "Nothing was changed".
8. **"Sent once" is the queue's promise.** Below it, Outlook's request layer (`HTTPRetryPolicy.graph`) still repeats a request
   for a few seconds on 429 and 503, which Graph documents as safe to repeat.
9. **A start of the queue is never lost.** One that comes while the queue runs is noted in memory
   (`AccountManager.needsCalendarRedrain`), as the mail queue does. If a new change still waits to be sent when that run
   ends, the queue runs once more; without one, nothing is read again. A change sent now or never would otherwise wait for
   nobody and be withdrawn.

**Consequences:** a change is never made at a time the user doesn't expect, and guests are told once. The user has to ask
again after a refusal that would have passed by itself. A change made in the last moment can be told in two steps: "not known
yet" in the chat, then "was made" in the inbox.

**Tests:** `CalendarNeverWaitsTests`, `SeriesLengthKeepsExceptionsTests`, `CalendarToolMailboxFullTests`, `CalendarEditExdatesTests`.
