<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "- The keyboard reappears naturally when the user taps a text field — no special ":

- The dismiss tap runs alongside every other recognizer (`shouldRecognizeSimultaneouslyWith` returns true), so a tap on a button, chip or bubble also drops the keyboard; only a touch inside a text field or text view (the view itself or any of its subviews, such as the field editor) is excluded (2026-11-19), so a tap that moves the caret in a field being edited keeps the keyboard.
- Controls inside a text field's own box (clear button, token remove) count as taps on the field, and a recipient field's suggestion list counts as the field too (so does each contact result in the chat's "Reply to" / "Add recipient" sheet, 2026-12-12: closing the keyboard first moved the list under the finger and lost the pick): the box is marked with `textInputBox()` (sized to what is drawn, so a hidden list claims no space; UIKit hit testing decides, so a view drawn over a box or a part of it clipped out of a scroll view does not count) and a touch inside a marked box is excluded from the dismiss tap; controls outside every box (an attachment's remove, Send, the toolbar) close the keyboard; `KeyboardFocusRaceUITests` pins the inside-box cases, empty space, the attachment remove, and chat's Send and mic (2026-11-20).
- A control whose action deliberately focuses an input (a template's plus, a bullet list's Add, a rejected recipient chip, "Fork and re-send", opening search) keeps or moves the keyboard focus to that input: UIKit documents no order between the dismiss tap's `endEditing` and a Button action setting `@FocusState`; as observed, `endEditing` runs first in the same tap and the action's focus wins, and that outcome (not the order) is pinned by `KeyboardFocusRaceUITests` (2026-11-19).
- In a `List` or `Form` scrolled to its end, closing the keyboard moves the rows down under the finger, and a row's button loses that tap. So a bullet list's Add row and Action Rules' "Reset to Defaults" are marked with `textInputBoxRow()`, the same mark for the whole row, the space around its content included: a tap there keeps the keyboard. A `ScrollView` page's last button keeps its tap (the sign-in page, large text). Pinned by `KeyboardFocusRaceUITests`, the "FirstTap" tests at a page's end (2026-12-25).
<!-- COMPANION-CURRENT-NOTE-END -->
## Keyboard Dismiss Rule

**Tapping anywhere outside the keyboard MUST dismiss the keyboard. This is a fundamental UX design rule — no exceptions.**

- Every screen with text input MUST apply `.dismissKeyboardOnTap()` (defined in `KeyboardDismiss.swift`) on its root container.
- ScrollViews with text input should also use `.scrollDismissesKeyboard(.interactively)`.
- The keyboard reappears naturally when the user taps a text field — no special handling needed.
- Do NOT add manual keyboard dismiss buttons (toolbar chevrons, floating buttons, etc.). The tap-outside gesture handles everything.

---
