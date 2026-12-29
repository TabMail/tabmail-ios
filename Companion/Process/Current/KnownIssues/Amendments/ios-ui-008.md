# IOS-UI-008

- Register classification: `accepted`
- New post-freeze record (2026-12-22) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-22, #1587).** A refused Undo closes the database upgrade's screen
if that screen is up when the refusal arrives. A rare, harmless display glitch, not fixed (the
standing rule for harmless display glitches).

## Subsystem and search terms

"Couldn't undo" alert; `UndoFailureNotice`; `UndoFailureAlertHost`; database upgrade notice;
`DatabaseUpgrade.checkAfterLaunch`; `DatabaseUpgrade.isPresented`; `noticeOfferedKey`; full-screen
cover closed by an alert; `UIKitDialogBridge.showNewAlert`; `dismissIfNeeded`; ADR-IOS-121; #1587

## The behaviour

RootView presents both the database upgrade's full-screen cover and the "Couldn't undo" alert. When
the alert is asked for while the cover is up, SwiftUI closes the cover first and then shows the
alert. Measured in the test host with every present and dismiss logged with its caller: the closing
call comes from SwiftUI's own alert presentation, not from the app.

The user cannot tap Undo under the cover, so it needs an Undo tapped just before the cover opens and
refused just after:

- **The notice** (it opens by itself once per install): it closes and the alert shows instead. It
  does not open by itself again, but the inbox banner stays and opens it.
- **The progress screen of a running upgrade:** it would close the same way. Read from the code, not
  tried: the upgrade does not depend on its screen and keeps running, except that one stopped by a
  suspension starts again only while the screen is up (`appBecameActive`); the banner then stays and
  starts it.

## Why accepted, not fixed

It needs a refused Undo within moments of the cover opening. Nothing is lost: the refused Undo is
told to the user, and the upgrade stays available from the banner.

## Tests

In a test that shows `RootView` the notice opens on a clean simulator once an account is kept for a few
seconds. An alert asked for behind it, whose notice is cleared before it shows, then stays on the
window: `UndoProviderIdentitySafetyTests.clearPresentations` clears it before each hosted case
(`alertQueuedBehindACoverIsCleared`). In the app a refused move's notice is cleared only by the
alert's own OK button.
