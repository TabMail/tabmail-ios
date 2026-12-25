# A queued calendar write keeps the zone its card showed

**Keywords:** `ToolContext.deviceZone`, `deviceZoneOverride`, `resolveWriteTimeZone(deviceZone:)`,
`CalendarToolHelpers.stampingZone`, queued `timezone`, `pendingCalendarOperation` arguments, offline
queue, zone change between confirm and drain, travel, card zone, `timeZoneId`,
`ActionConfirmationCard.eventTimezoneLabel`, `eventZone`, zone row only when not the device's, Google
Calendar behaviour, CalDAV floating write, `formatDTLine` `.floating`, `floatingWriteNeedsZoneMessage`,
`mergePatchKeepingLength`, `CalendarWriteZoneSnapshotTests`, `CalendarCardZoneLabelTests`, snapshot
settings at operation start, floating occurrence match, `CalDAVOccurrences.scopedEdit`, `Frame.floating`,
`placed`, `CalDAVFloatingOccurrenceMatchTests`, `CalendarEventEditExdates.check(deviceZone:)`, HOURLY
wrong occurrence, #753, #761, moved event keeps its own time zone, `stampingOwnZone`, `keepsOwnZone`,
`keeps_own_timezone`, `inOwnZone`, "Time zone: … → …" card line, #2195.

## The rule

**A confirmed `calendar_event_create` or `calendar_event_edit` writes the time its card showed, in
whatever zone the device is in when the queue drains (#753).** The tools read the device's zone ONCE,
as their first step (`ctx.deviceZone`, the snapshot rule), and use that one value for the card, the
routing, the queued arguments and the reply. When the assistant names no `timezone`, the tool stamps
`timezone = <that zone's id>` into the queued arguments (`CalendarToolHelpers.stampingZone`); a zone
the assistant named (IANA or Windows) is queued as given. Before #753 the drain resolved a missing
`timezone` to the device's zone AT THE DRAIN, so "15:00" confirmed in New York and drained in London
was written 15:00 London.

- No column, no migration: the zone rides in `argumentsJSON`. A row queued before #753 has no
  `timezone` and drains in the device's zone at the drain, as it always did (standing order: old rows
  run as today).
- The card names a zone only when it is not the device's zone as the card is shown
  (`ActionConfirmationCard.eventTimezoneLabel`), as Google Calendar does.
- CalDAV floating times (no TZID): `formatDTLine` writes the wall clock of the patch's time in the zone
  the patch is labelled with (every timed value from `buildGCalEventInput` carries one), never in the
  device's zone at the write. An unlabelled floating patch is refused (`floatingWriteNeedsZoneMessage`),
  nothing written. `mergePatchKeepingLength` keeps the patch's labels on a floating copy and names a
  derived end in the start's zone; a zoned copy still drops them.
- History: the first #753 commit left finding ONE occurrence of a floating CalDAV series after a zone
  change to #761 (the lookup read floating frames in the device's zone, ADR-IOS-108). Review round 1
  showed the drain then missed the occurrence (or, on an HOURLY series a whole number of hours away,
  changed another one), so #761 was folded into #753 (master-agent ruling 2026-11-12).
- Floating occurrences are matched by wall clock in the operation's zone: `CalDAVOccurrences.scopedEdit`
  (the one matcher behind `updateOccurrence`, `splitSeries`, `occurrence` and `occurrenceStartDay`)
  reads a floating series in the zone its `recurrence_id` is in (`Frame.floating(TimeZone)`, through
  `shape(floatingZone:)`, `occurrenceRows` and `standaloneRows`), and a changed copy's floating start
  and end there too (`placed`). A listing and `occurrence(key:)` still read floating times in the
  device's zone, so what the user sees is unchanged. Deletes go by occurrence key (wall digits for a
  floating series), already zone-free. `CalendarEventEditExdates.check` reads its dates in the tool's
  snapshot zone (`deviceZone:`), not the host's.
- An occurrence id given WITHOUT a `recurrence_id` (`CalendarSeriesScope.read`; at the drain, an edit of
  every occurrence that moves no time, which `route` queues as given) is named by the start
  the provider read it at, shown and looked up in the device's zone (`namedZone`), the zone a CalDAV
  floating time is read in. Named in the edit's zone instead, a queued edit drained after a zone change
  gave a floating occurrence another wall clock, the lookup found none, and the drain retired the
  confirmed edit as "event not found" (found in the post-review confirmation run). A time with a zone
  names the same instant in either zone.
- CalDAV expands no rule finer than DAILY (`shape`: HOURLY is unexpandable), so a one-occurrence edit
  of an HOURLY series is refused, never matched to a neighbour. A neighbour could only be hit where two
  zones' offsets differ by a day or more (Kiritimati vs Pago Pago); the DAILY far-zone test pins that.
- Limitation (accepted): for a floating series with a zoned or UTC DTEND the occurrence length is still
  measured in the device's zone (rare, non-standard).

## The event's own time zone (#2195)

**A moved event stays in the time zone it is stored in, unless the user named another.** The queued
`timezone` says how to read the edit's times; it is not where the event belongs. Until #2195 it was stored
too, so moving a Vancouver meeting from a phone in Toronto put it in Toronto time, and the later meetings
of a series shifted for everybody else when clocks changed.

- The tool stamps `keeps_own_timezone` into the queued arguments (`stampingOwnZone`): true when no zone was
  named for a new start, or when the calendar would not store it (`CalendarProvider.keepsOwnZone`: an
  Outlook series, #719; one occurrence of a CalDAV series). `CalendarSeriesScope.writeInput` then writes the
  same moments in the event's own zones (`inOwnZone`; an end stored in a zone of its own keeps that). A side the
  edit does not give gets its zone alone, and `mergeExistingEventWithPatch` writes that side in it: Outlook's read
  labels both sides with the phone's zone.
- False: the zone named is stored, and the card says "Time zone: America/Vancouver → America/Toronto" when
  it differs from the event's.
- As before #2195: an all-day event, one whose zone is missing or unreadable, and a row queued without the
  stamp (`keepsOwnZone` nil).
- Outlook's own zone of one event or one occurrence is `originalStartTimeZone` / `originalEndTimeZone`, "the time zone
  that was set when the event was created" (Graph's event resource, no exception given for an occurrence; not measured
  on one, and neither is whether it follows a later change of the zone). Missing, or `tzone://Microsoft/Custom`:
  written as before.
- Google's assistant connection takes one time zone for an edit, so an end stored in a zone of its own takes the start's.
- A whole series: the time asked stands on the date of the meeting named. `movedToFirst` counts the calendar
  days back in the zone the series will be stored in, so the first meeting's moment can differ from the asked
  time by an hour when clocks changed in between.
- A series is never put in a zone where it is on another date, whatever its rule: `dayMove` refuses it before the
  card (`otherDateInNamedZone`; also a time near midnight that a clock change puts on another date in the series'
  own zone). Turning the weekdays with the zone was tried and dropped: "the first Monday" and "the 30th" are other
  days there, a rule ending at its last meeting's start (`UNTIL`) lost that meeting, and Google's assistant connection
  can't write a rule. The answer says to leave `timezone` out, which gives the same time in the series' own zone, and
  to tell the user that the series stays in that zone, so its time in the other one shifts when only one of them
  changes its clocks.
- The card's note about resetting changed meetings is judged on the edit as written (`writeInput`), never on the
  times in the phone's zone: on Google another zone is a new start.

## Tests

`TabMailTests/Tools/CalendarWriteZoneSnapshotTests.swift` drives the real tools with
`ToolContext(deviceZone:)` set to a zone that is not the host's, drains in the host's zone, and
compares the write on the Google, Graph and CalDAV fakes with the card. The stamp-removal inversion
turns every non-control case red; the floating case is red with the formatter reverted. Its
floating-series cases (this_only, this_and_following, HOURLY) and `CalDAVFloatingOccurrenceMatchTests`
(#761: series, moved copy, copy without its series, plus a listing control) pin the wall-clock match;
`CalDAVWholeSeriesEditTests.floatingWholeEventNeedsTheEditsZone` pins the unlabelled-floating refusal
of `mergePatchIntoICS`. `MovedEventKeepsItsZoneTests` (same file) pins #2195 on the three calendars. `CalDAVOccurrenceWireTests.splitIsRefusedExactlyAtMovedOccurrencesInEveryFrame`
names a floating occurrence by its wall clock from every zone (it used to convert the device-zone
instant, the reading #761 replaced). Mutations are recorded in the plan's mutation ledger.
