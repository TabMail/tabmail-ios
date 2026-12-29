# 173 — Screens hear app signals as they are posted (`View.onSignal`), never through `.receive(on:)`

**Status:** Current (2026-12-26, tabmail-ios #2294). Applies to every `.onReceive` of a `NotificationCenter` signal in
a view.

`.onReceive(NotificationCenter.default.publisher(for: X).receive(on: DispatchQueue.main))` handles X one main-queue
step after the post. If SwiftUI draws the view again in that step, it can replace the subscription, and the signal is
gone. A tapped notification sometimes opened nothing (2 of 60 taps in a simulator; listeners without the step heard
all 60), and a mail link was lost the same way.

SwiftUI does not replace it on every redraw. Logged at the notification centre: right after a start each redraw
replaced the delayed subscription, later ones kept it, and the undelayed one was never replaced. How long that phase
lasts varies: under a second in one run, over 45 seconds in another. Ten fresh starts with Undo and a tap posted from
the moment the inbox listens, each followed by a redraw: 11 of 800 lost with the step, 0 of 800 without. So a test
that posts, redraws and waits for the effect passes with the step too, once the app has been up for a while; check
the effect right after the post instead.

- **Use `.onSignal(.x) { … }`** (`TabMail/Views/Shared/OnSignal.swift`). Posted on the main thread, the handler runs
  inside the post. Posted on another thread, SwiftUI's own `.onReceive` brings it to the main one a step later, and a
  redraw in between doesn't drop it: 0 of 800 lost on each of iOS 26.0, 26.5 and 27.2. So `onSignal` adds no step of
  its own.
- **The handler runs inside the sender's call.** A sender must not post while SwiftUI works out a view (`body`, a
  computed property, `updateUIView`, `dismantleUIView`): the handler's state change would be made during that update.
  Taps, UIKit callbacks, `.onAppear`, `.onDisappear`, `.onChange` and work after an `await` are fine. Known open one:
  `ChatSwipeCloser.dismantleUIView` can post `.previewFreezeReleased`, whose two listeners therefore still have the step.
- The order in which several screens hear one signal isn't fixed: a view drawn again listens anew. The root and the
  inbox both hear `.proactiveNotificationTapped` and `.emailPillTapped`, the inbox and an open email both
  `.agentSessionDidFinish`, so their handlers must give the same result in either order.
- `.messageDismissedFromDetail` is sent one main-queue step after the open email or chat starts to close
  (`MessageDetailView.hideRowBehind`). Sent before that, the row is already gone when the list appears, instead of
  folding away behind the closing screen.
- `.messagesStaged` (ADR-IOS-049) goes through it too: staged mail is normally in the list before its durable write,
  as before.
- `.tabMailDidSignIn` and `.tabMailDidSignOut` are the only things that change `RootView.hasTabMailSession`, so a missed
  one leaves the old screens up, after a sign-in until the next start. Their handlers run inside the login page's callback and inside
  `TabMailAuthService.completeSession`: what a handler reads (the deletion's receipt, the age check's flag against a second
  message) has to be set before the call. Pinned by `SignInSignalTests`. The app shows an empty screen while unit tests
  run (`TabMailApp`): its own start screen would hear these signals beside the test's, even after leaving the window.
- `AccountDetailView`'s two debounced listeners wait on purpose and stay as they are.

Pinned by `SignalNotLostTests` (the app's own screens, drawn again right after the signal) and
`SignalReceiveOnFenceTests` (no view uses the delayed form, except the ones listed there as still to move, and every
`onSignal` listener is listed by file and signal: a new one gets its line there).
