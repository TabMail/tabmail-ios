# IOS-CHAT-002

- Register classification: `accepted`
- New post-freeze record (2026-12-22) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-22, #1781).** On a large iPhone in landscape, a contact or
`mailto:` link tapped while a new email covers an open email's chat opens its own new email only
after Back. A rare, harmless display glitch, not fixed (the standing rule for harmless display
glitches).

## Subsystem and search terms

Large iPhone landscape; expanded split view; detail column; `ChatNewThreadView`;
`navigationDestination(item: $newEmail)`; `InboxView.newEmail`; `ChatNavigationSlot`;
`isOnScreen`; `contactPillComposeTapped`; `ListPresentationState.isUp`; `ChatNewEmailCover`;
second new email after Back; ADR-IOS-053; ADR-IOS-054; #1781

## The behaviour

With the split view expanded, an opened email's chat shows in the detail column beside the inbox.
The new email the inbox's compose button opens does not show over the inbox: SwiftUI puts it in the
detail column, in place of that chat, and the inbox stays beside it. The selection still names the
email, so the covered chat counts itself on screen (`ChatNavigationSlot.shows`).

- **A contact or `mailto:` link tapped then:** the covered chat takes it. Nothing shows at the tap.
  Back from the new email brings the chat back, and the tapped link's new email opens over it at
  once.
- **A compose card the covered chat's own turn asks for:** correct. It waits in the queue and opens
  when the chat is back (ADR-IOS-053).

On an iPhone in portrait, and any iPhone whose split view is collapsed, this does not arise: with an
email open the inbox and its compose button are not on screen.

## Why accepted, not fixed

It needs a large iPhone in landscape, an email open, a new email started beside it, and a contact or
link tapped before leaving that new email. The new email being written is not covered or changed.
What opens after Back is what the user tapped, unsent, and closing it unchanged saves nothing.

If it ever matters: the list would also report its new email to the detail column
(`listPresentationWriter`), only while emails open beside it (`emailsOpenBeside`). In the collapsed
split view an email opened over a new email must still take its own links.

## How it was measured

In the test host on the pool simulator: a 956 by 440 point window with a regular horizontal size
class, the real `InboxView` and `MessageOpenView` in a three-column `NavigationSplitView` wired as
`MailNavigationView` wires them. Not tried on a phone. No test pins it: nothing was changed.
