# 180. A size measured on a lazy list's row loses the row's state (ios#2409)

`.onGeometryChange` put on a row of a SwiftUI `List` can make the list forget the row's own `@State` once the row has left
the screen: the row is built again from its first value. Apple documents neither that a list keeps this state nor that
it loses it, so another iOS version may differ. In the email screen an opened email is `MessageCardView`'s own
`expanded`, so it came back closed, without a tap.

**Measured (2026-12-31, iOS 27.2 simulator, four emails opened by hand beside the one the
conversation was opened at, the list to its end and back):**

| Where the height is measured | Opened emails closed again |
|---|---|
| on the row (`styledCardRow`) | hosted 12 of 14 tries, 16 of 18 trips in a second trial; by touch on the first trip, all four |
| nowhere | hosted 0 of 14 |
| behind the card, in its `.background` | hosted 0 of 12 trips, behind every card or behind the named one only |

**What the app does:** the named email's height is measured in the card's `.background`, for that card only. The card's
own `GeometryReader` (`CardVisibilityKey`) sits in a `.background` too and never showed this.

- **Pinned by** `MessageDetailCurrentCardHostedTests.openedEmailsStayOpen`. That a card closed by hand stays closed was tried by
  touch only: a hosted test can't tap the line that closes it.
- A chat's bubbles are measured on the row, but they stand in a plain `ScrollView` and not in a lazy container. If that
  container ever becomes lazy, move the measurement behind the bubble.
- Before a new modifier goes on a `List` row, scroll the row off the screen and back in a test: a state lost this way
  looks like the list's own behaviour.
