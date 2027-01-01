# IOS-UI-014

- Register classification: `accepted`
- New post-freeze record (2026-12-31) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-31).** On a large iPhone, with an email open, the list no longer
sits beside the email after the phone is turned to landscape, upright and landscape again. Nothing is
lost, one tap brings it back, not fixed.

## Subsystem and search terms

`MailNavigationView`; `NavigationSplitView`; `columnVisibility`; landscape; rotation; turning the
phone; list beside the email; list missing; Show Sidebar; iPhone Pro Max; ADR-IOS-054

## The behaviour

- **First turn to landscape:** the list sits beside the open email.
- **Back upright, then landscape again:** the email fills the screen. The list is not there.

The way out: one tap on the "Show Sidebar" button at the top left brings the list back beside the email.
Turning the phone upright also works: Back then leads to the list.

## Why accepted, not fixed

Nothing is lost or wrongly shown, and one tap brings the list back. The likely cause is SwiftUI keeping
the columns as they were while upright; that was not traced further.

## How it was measured

By touch in the demo mailbox on an iPhone 18 Pro Max simulator, with an email opened from an answer of
the inbox's assistant, the button included. An email opened from the list was not tried. No test pins it: nothing was changed.
