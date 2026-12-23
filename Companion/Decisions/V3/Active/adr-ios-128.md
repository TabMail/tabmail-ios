## ADR-IOS-128: The Assistant Doesn't Change a Series From One Date On, nor How It Repeats, and Asks Before It Changes a Whole Series

**Status:** Active (2026-12-23). Protocol 2.0.2 (`calendar_event_edit-v2.0.2`, `calendar_event_delete-v2.0.2`,
`system_prompt_agent-v2.0.2`, iOS only).

**Context:** The assistant could change or delete a repeating event from one date on, give an event a repeat rule, change
one, and move a whole series to another day, on Google, Outlook and CalDAV. Each of these is written as several requests
that together end one series and start another, with a rollback when a later one fails. What can go wrong differs per calendar.
They are now refused on every calendar alike.

**Decision:**
1. **What is refused** (`CalendarSeriesRefusal`):
   - `fromOneDateOn`: a change or delete of a repeating event with `which_ones` `from_a_date_on`;
   - `repeatPattern`: any `recurrence` on an edit, and a new start of every occurrence that is on another date than the
     occurrence it names (`CalendarSeriesScope.movesSeriesToAnotherDate`).
2. **Before the card and the queue.** The rule is checked from the arguments alone, before anything is read; which
   occurrences, and the date, once the event is read, as an event that does not repeat has none to choose from. Nothing
   is written or queued.
3. **The app says so itself.** It writes "Nothing was changed." into the chat (`AgentUISink.deliverNote`), whatever the
   assistant goes on to say. The tool's answer gives the assistant the sentence for the user, with the calendar's name
   (`CalendarProvider.calendarAppName`), and says not to do it another way.
4. **The assistant says which ones the user means, in one field, required for a repeating event** (`which_ones`, `CalendarWhichOnes`): `one`,
   `from_a_date_on`, `every_one` or `not_said`. It sorts the user's words, and the app decides what follows. The field has
   a value for each thing that can't be done, so the assistant never has to take the nearest one that can: "every one"
   also changes the meetings that already took place. Texts for the model alone were not enough: in a bench of 46 requests
   that must be refused, five runs each, 17 of 230 runs still changed the whole series.
5. **Not said, missing or unknown is asked, never guessed.** For a repeating event nothing is written, and the assistant
   is told to ask "Just this one, or all of them, past ones too?" (`CalendarSeriesQuestion.ask`). An event that does not
   repeat needs no answer. The confirmation card of a whole series says past ones too (`CalendarToolHelpers.everyOccurrenceNote`,
   `seriesDeleteNote`). The field is turned into the scope the queue and the calendars use in one place
   (`CalendarWhichOnes.scoping`); below it nothing changed.
6. **A whole series is changed or deleted only after the user answered that question, also when they already said all of
   them** (`CalendarSeriesQuestion`). The app holds the call back, writes "Nothing was changed yet." into the chat and has
   the assistant ask. It counts as answered when the chat holds, in this order, that line for this series, a message of
   the assistant with a question mark, and a message of the user, and no card for the series since. The card still comes
   after it. The rows themselves are read, never a stored marker: a rewind, a new chat or a restart asks again, and one
   answer is good for one card. Asked last, so an edit that is refused anyway asks nothing. In a bench of 90 requests that
   must be refused, one still came as "every one", so the last step can't rest on the model.
   The app checks that the question was asked and answered, not what the answer says: "only the upcoming ones" taken for
   "every one" is stopped by the card alone, which says past ones too.
   Greek writes its question mark as a semicolon, so a semicolon counts only in a message with Greek letters.
   A new time for every occurrence that can't be worked out from the one named, an end that can't be read for one, is refused
   with nothing queued: the tool never takes the split `CalendarSeriesScope.route` falls back to.
7. **What still works:** a new time of day, title, place, guests and so on for every occurrence; any change of one
   occurrence, another date included; deleting one occurrence or the series; removing single dates (`exdates_add`); any
   change of an event that does not repeat, except making it repeat; creating a repeating event.
8. **The queue still finishes such a change queued by an earlier version.** The split, the cap and their rollback stay in
   the providers for that; the branches of the two tools that led to them can no longer be reached and are removed in a
   change of their own.

**Consequences:**
- "From next week on, the standup is at 10" is answered with what can be done instead: that one meeting, or the whole
  series.
- A change whose words don't say which ones, a rename or a new guest too, gets the question first. It used to go to the
  whole series.
- iOS differs here from the Thunderbird add-on, which still offers "this and following" (an exception to ADR-IOS-008).
- The app must be at protocol 2.0.2 to be sent the texts that say this. An app that sends 2.0.2 must have this refusal.

**Supersedes** for the two tools: ADR-IOS-112's `this_and_following` delete and its question, and the
`this_and_following` route of an edit in ADR-IOS-108 and ADR-IOS-113. Their rules for the write still hold for a change
that is already queued.

**Pinned by** `CalendarSeriesRefusalTests` (each refused request on each of the three calendars: no card, nothing queued,
nothing sent, the chat line, the calendar's name; the question before a whole series on each calendar, for an edit and a
delete; and controls that still work) and `CalendarSeriesQuestionTests` (what counts as answered).
