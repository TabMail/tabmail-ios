# IOS-PERF-017

- Register classification: `accepted`
- New post-freeze record (2026-12-21) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED (2026-12-21, ios#1817)**: an open's route read stays a synchronous read in the open's
body. `MessageOpenView.body` (`resolve(pool:)`) reads the opened `MessageHeader` and its `Folder` on
the main thread to choose the draft editor, the chat or the email screen, and hands the header it
found to the chat's first frame. Measured: one keyed header read and one keyed folder read per open,
about 0.3 ms uncontended on the simulator. Classification: **accepted**.

## Subsystem and search terms

open path; `MessageOpenView.resolve`; `MessageDetailResolvedContent`; main thread; view body; draft
editor route; ADR-IOS-114 decision 9; ios#1817

## Full detail

ios#1817 found three views reading the database synchronously in their SwiftUI `body`. A hosted
measurement (a three-email thread, every statement run on the main thread over the first 3 s of an
open, timed begin to commit) gave, on main `899082df2`:

- the email screen (`MessageDetailView`): 34 `Folder` reads from `folderMoveIsForbidden` (its swipe
  and menu controls, on every body evaluation), 5.0 ms in total, median 125 us, max 452 us;
- the open view with that screen inside: 47 reads, 9.6 ms, of which the open's own route read was
  one header read and one folder read;
- a thread card's `bodyFor`: one `MessageBody` read of 72 us (50 KB body) to 189 us (500 KB), two
  per body evaluation of an expanded card.

The production pool has 64 readers (`AppDatabase.makeConfiguration`), so a wait for a free reader
is unlikely. The email screen and the card were fixed with ios#1817: they read stored values that
their view model reads off the main thread.

The open's route read stays. It decides the route on each evaluation of the open view's body (a
few per open; the counts above) and gives the chat's header its first frame from the email it found (ADR-IOS-114 decision 9 and its 2026-12-05 amendment, decision
15). Moving it off the main thread would change what an open shows on its first frames, for about
0.3 ms per open. Revisit only if a measured stall points at it.
