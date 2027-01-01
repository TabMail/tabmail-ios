# IOS-UI-015

- Register classification: `accepted`
- New post-freeze record (2027-01-01) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2027-01-01, #2472).** When a new email that was opened over the app is sent and
turns into the sent email's chat, the names at the top come a few frames after the rest. Display only.

## Subsystem and search terms

`ChatNewThreadView`; `inOwnStack`; `ChatHeaderView`; `ChatNewEmailCover`; header missing; blink; toolbar;
sent email's chat; mail link; tapped address; Drafts; `NavigationStack`; `fullScreenCover`; ADR-IOS-114

## The behaviour

- **New email from a mail link, a tapped address or the Drafts list:** the email's bubble, its "Sent" line and the
  reply field are there at once; the header with the names follows 1 to 5 frames later, once.
- **New email from the inbox's Compose button:** a page of the inbox, no gap.

## Why accepted, not fixed

The chat's navigation stack has no container inside it there, because one made every card over the chat anew and
closed its Photos or Files picker (#2472). Each of eight forms that were tried had either the gap or that fault.

## How it was measured

Hosted, reading the screen after each commit: `ChatNewThreadScreenTests`
(`sentCopyTurnsIntoTheThreadWithNoBlink`) allows a missing header in a cover, and nothing else. The forms are in
memory 181.
