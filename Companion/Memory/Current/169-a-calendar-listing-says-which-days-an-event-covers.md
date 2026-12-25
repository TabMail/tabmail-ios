# 169 — A calendar listing says which days an event covers (#2196, #2200)

**Status:** Current. Applies to `CalendarToolHelpers.formatGroupedSummary` (`calendar_read`, `calendar_search`) and
`fetchEventsFromAllCalendars` (those two and `calendar_event_read` by start). The words are the Thunderbird add-on's (`chat/tools/calendar_search.js`).

- An event that began before the first requested day stands on that first day (`from rangeStart`), not under the
  day it began. Once only, not on every day it covers.
- The row of an event over several days names its days: `All day, 2099-12-20 to 2099-12-27: Trip` (the last day
  included, from the calendar's own digits) or `2099-12-20 10:00 (10 a.m.) - 2099-12-27 17:00 (5 p.m.): Trip`. A
  one-day event keeps `All day: ` or its two clock times.
- The last day of a timed event is the day of its last second, so one that ends at midnight does not reach into the
  next day (`lastDay`).
- **One filter decides what is in the asked range** (`isInRange`, in the shared fetch, before anything is counted or
  paged): an event with a time by its instants, one without a length at its start; an all-day event by its own dates
  against the days of the zone the range was given in.
- CalDAV can give an all-day event a length (`DURATION:P3D`, `P1W`) instead of an end. `ICSParser` turns it into the date
  after its last day (`durationDays`), so the filter, the row, an imported invitation and a split all see its real days; it
  used to give the start again, and the filter would then list the event on its first day only.
- **Each calendar is asked once, for two days more on either side** (`allDayMargin`). A calendar places all-day dates
  in a zone of its own (Google: the calendar's; Outlook and CalDAV: UTC), so "17:00 to 23:00" in Vancouver and "8:00 to
  10:00" in Auckland did not get that day's day off back (#2200; Radicale 3.9.4 measured). CalDAV can hold one whose end
  is its start, found only at that one midnight, hence two days and not one.
- A `to_date` without a time, or none after a `from_date` that begins a day, ends the range at the next midnight, not
  24 hours on (a `from_date` at a time with no end covers a day from that time): on the day the clocks go
  forward that took in the next day's all-day events (`resolveDateRange`). The next midnight is that day's first moment
  (`startOfDay`), not one day after 01:00, where a day begins when the clocks go forward at midnight (Santiago, Cairo).
  `parseNaiveISO` reads such a day's date, and its missing 00:00, as 01:00: `FixedDateFormat` sets the formatter's
  calendar. A `DateFormatter` without one, or set strict by hand, gives nil there.
- `calendar_event_read` by `start_iso` compares an all-day event's own date in that same zone, not on the device.
- The limit on the number of events (`maxResults`) counts the wider range, so opening by start asks for 2,500 too.
- A repeating event whose occurrences the calendar could not work out (`occurrencesNotListed`) keeps its own first
  date: its row stands for the series, not for that day.
- All-day rows lead the day; the others follow by the time they began.
- `ChatIdTranslator` takes a title from the first `": "` of a row, so no time prefix may hold one
  (`ChatIdTranslatorTests`).

Pinned by `CalendarEventUnderWayTests`, `CalendarToolHelpersDateRangeTests` and, over the three real providers, `CalendarAllDayInHoursTests`.
