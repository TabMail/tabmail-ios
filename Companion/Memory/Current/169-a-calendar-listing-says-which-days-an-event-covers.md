# 169 — A calendar listing says which days an event covers (#2196)

**Status:** Current. Applies to `CalendarToolHelpers.formatGroupedSummary` and `withoutEventsOver`, used by
`calendar_read` and `calendar_search`. The words are the Thunderbird add-on's (`chat/tools/calendar_search.js`).

- An event that began before the first requested day stands on that first day (`from rangeStart`), not under the
  day it began. Once only, not on every day it covers.
- The row of an event over several days names its days: `All day, 2099-12-20 to 2099-12-27: Trip` (the last day
  included, from the calendar's own digits) or `2099-12-20 10:00 (10 a.m.) - 2099-12-27 17:00 (5 p.m.): Trip`. A
  one-day event keeps `All day: ` or its two clock times.
- The last day of a timed event is the day of its last second, so one that ends at midnight does not reach into the
  next day (`lastDay`).
- An event that was over when the first day began is dropped before the listing is counted and paged. Calendars do
  return some: an all-day event's days are read in the calendar's zone (Outlook: UTC), not the listing's.
- A repeating event whose occurrences the calendar could not work out (`occurrencesNotListed`) keeps its own first
  date: its row stands for the series, not for that day.
- All-day rows lead the day; the others follow by the time they began.
- `ChatIdTranslator` takes a title from the first `": "` of a row, so no time prefix may hold one
  (`ChatIdTranslatorTests`).

Pinned by `CalendarEventUnderWayTests`.
