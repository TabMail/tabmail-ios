# IOS-UI-013

- Register classification: `accepted`
- New post-freeze record (2026-12-31) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-31, #2432).** The TabMail Account page, opened from an email that
the assistant's answer opened, does not lead back to that email. Rare, nothing is lost, not fixed.

## Subsystem and search terms

`MailNavigationView`; `pushedMessageId`; `navigationDestination(item:)`; `PushedMessageDestination`;
`AccountPage`; `pagesOverEmail`; `pushedShowsAccount`; TabMail Account link; signed out; Back leads
to the inbox; no Back button in landscape; ADR-IOS-054; #2432

## The behaviour

It takes three steps: an email opened from an answer of the inbox's assistant, then that email's own
assistant, then its TabMail Account link (shown when signed out).

- **iPhone upright, or any one-column view:** Back on the account page leads to the inbox, not to the
  email.
- **Large iPhone in landscape, the list beside the email:** the account page has no Back button.

The way out: tap an email in the list. Words typed in the email's reply field are kept and are in the
field again when that email is opened from the list.

The same page opened from an email that was itself opened from the list goes back to that email.

## Why accepted, not fixed

An email opened from an answer is a push of its own (ADR-IOS-054), and a further page takes that
push's place. Showing the account page in front instead would add a third kind to the screen for named
emails, a question before it opens and a close at sign-out: too much for a rare case in which nothing
is lost and a way out exists.

Tried and dropped: a navigation stack of its own for the pushed email (SwiftUI does not support a
stack inside a column's stack; rows then opened nothing), and each page as a destination of the one
below it (beside the list the page never appeared).

## How it was measured

By touch in the demo mailbox on simulators: an iPhone 18 Pro upright, and an iPhone 18 Pro Max in
landscape. No test pins it: nothing was changed.
