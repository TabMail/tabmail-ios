# 181. A container inside a cover's navigation stack makes the cards over it anew (ios#2472)

A new email from a mail link, a tapped address or the Drafts list is a full-screen cover with a `NavigationStack` of its
own (`ChatNewThreadView`). A card presented over it (the assistant's card, or Forward in the sent email's thread) was made
anew while it was open: `ComposeView` got a new identity, its Photos or Files picker closed by itself, what was typed was
saved as a draft nobody had asked for, and the assistant was told "User closed the compose window without sending.".

**When:** a picker opens over the card, the app comes back from another app, or the phone changes between light and dark.
The last one alone is enough, so a hosted test can do it (`window.overrideUserInterfaceStyle`).

**Measured (2027-01-01, hosted on iOS 27.2; by touch the fault and the cure are the same on iOS 26.5), by where the card's `.fullScreenCover` hangs:**

| In the cover's `NavigationStack` | The card |
|---|---|
| on a view inside a `ZStack`, `VStack`, `ForEach` or `overlay` | made anew, each time |
| on the `ZStack` itself, or anywhere outside it | stays |
| on a view with no container above it in the stack | stays |

Also needed: the cover is presented from inside the mail app's own navigation (the inbox, an open email, an email in
Search). Presented by the mail root (`ChatNewEmailReturnHost`), or with the new email as a page, the card stays. What
did not help: `.id` on the views, `.equatable()` on the cover's view, `NavigationStack(path:)`, the cover in a `.background`.

**Why iOS does it isn't known.** No code of the app runs just before; Apple documents nothing about it. Another iOS
version may differ.

**What the app does:** in a cover the navigation stack itself is the one container that the new email and its thread share
(ADR-IOS-114). Pinned by `CardOverNewEmailStaysTests`.

**The price, and the forms tried (hosted, 2027-01-01):** when the new email becomes its thread in a cover, the bar is made with
the thread and its header comes 1 to 5 frames after the rest (IOS-UI-015). No form had both. `ZStack`, `GeometryReader`,
`ScrollViewReader`, `ViewThatFits` and `_UnaryViewAdaptor` around the two kept the header and made the card anew; nothing,
`AnyView`, and the bar on a view behind the two kept the card and had the gap. As a page there is no gap.

- A card that stays also keeps compose's own faults: turned to landscape and back with the keyboard up, it is cut off like any
  other compose (ios#2475). Before, being made anew hid that here.
- Before a container goes between a cover's `NavigationStack` and a view that presents something, run that suite.
