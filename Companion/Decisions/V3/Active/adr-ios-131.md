## ADR-IOS-131: The Assistant's Google Calendar Goes Through Google's Server for Assistants

**Status:** Active (2026-12-23).

**Context:** Google runs a server for assistants for its calendar (ADR-IOS-129). The assistant's calendar tools work on
`CalendarProvider`, so they can use that server without knowing it.

**Decision:**
1. **A calendar object of its own** (`GoogleAssistantCalendarProvider`), which knows only `GoogleAssistantConnection`. It
   never goes to the normal Calendar API, also not when the assistant has no sign-in. What Google's server can't do (a
   repeat rule changed, a series split or ended) is refused before anything is sent.
2. **Google's question ends the first request.** `GoogleAssistantConnection.start` gives the result or an `OpenQuestion`; a
   change then throws `GoogleAsks` with nothing changed, and the caller shows the question. `answering(_:choice:)` gives a
   copy of the calendar for that one change. The question is answered once, only by a choice Google offered; "Don't allow"
   has a function of its own that takes no choice (`decline`). What Google wants back with the answer stays in memory and is
   readable only inside the connection's file.
3. **Few calls, because Google counts them.** The list of calendars is read once and kept in memory; it is read again when
   the caller asks (`forgetCalendars`) and after an event or a calendar wasn't found. A period is one call for a calendar, with more pages
   only above 250 events. An edit reads the event first only where it gives one of start and end, or removes everybody;
   once the user has confirmed it, nothing is read for it again.
4. **The main calendar is the one whose ID is the account's address** (measured). That is the address Google has for the
   account, asked for once and kept in memory: the one the app has stored can be another one (#2203). A list without the main calendar counts as unreadable:
   only the main calendar is visible by default, so the assistant would say that there are no events.
5. **Times go out as the clock shows them, with a named time zone.** Google reads a time without a zone in the calendar's
   zone, not the phone's (measured). New events ask for no video meeting.
6. **Was it made?** (ADR-IOS-133.) Google's server takes no ID of the app's. A new event is known by its title, start and
   end, by its creator (this account), and by when it was made: since the user's tap, counted back from the server's own
   time in the same answer, because the phone's clock may be wrong. Without one of these times it can't be told. A second
   event with the same title and time, made by the same account within a minute before, would be taken for it.
7. **Is it gone?** Google gives one sentence for a deleted event and for one that never was (measured). The connection
   compares it and passes on `eventNotFound`, never the text. Another wording is an ordinary error, never "deleted".

**Consequences:** ADR-IOS-132 says where this calendar is used. `GoogleAssistantCalendarProviderTests` pins every request it
sends.
