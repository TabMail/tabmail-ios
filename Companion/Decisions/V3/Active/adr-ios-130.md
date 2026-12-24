## ADR-IOS-130: A Draft Names the Recipients the AI Added

**Status:** Active (2026-12-23). Builds on ADR-IOS-053 (the chat's compose cards) and ADR-IOS-092 (recipient fields).

**Context:** The AI can put a recipient in a draft that the user did not ask for. The recipient fields show a name where
there is one, and Cc and Bcc can be folded, so an added address is easy to miss before Send.

**Decision:**
1. While Send can be pressed, the compose card says who was added: "Added to Cc: records@example.net", one line per field,
   in a slim row under the Close/Send bar (`AddedRecipientsRow`). It shows whole addresses, never the name the draft
   gives them, at most `AddedRecipients.addressesShown` per line and then "and 2 more" with "Show all". Characters that
   show nothing or turn the text around are left out. When the lines need more than the row's share of the card, as at the
   largest text sizes, they scroll and the fields keep their place.
2. `AddedRecipients.find` compares each field before and after, by address. An edit and a reply start from the draft
   there was, and the app's own Reply All; a new email and a forward start from nobody.
3. An address counts as asked for when the user's own words for this draft hold it whole, or hold, as whole words, the
   first or last name of exactly one contact and that contact has this address. A contact the assistant saved during
   this app run asks for nothing, but still makes a name fit two people. A name inside an address in the words is not
   the name, and another script's vowel signs are part of a word, so only Latin, Greek and Cyrillic accents are ignored.
4. The user's own words are the messages they typed or said in this chat since the last draft opened (`ChatOwnWords`), and
   the instructions of the card's edits. Text the AI wrote never counts: a tapped suggestion, the words a tool was called
   with, an email, a script; nor do the words a new email starts with, which a link can bring.
5. A new email or a forward with exactly one recipient, in To, has no line. When point 3 does not hold, To shows
   the whole address in place of the name from the start (`shownInFull`), on as many lines as it needs.
   Wherever this record shows an address it is `AddressText`, which draws exactly the address: `Text` hyphenates a word
   too long for its line, and "exam-ple.net" is another domain; its text is marked as having no language ("zxx"),
   the one setting that stops a label hosted in SwiftUI from doing the same. It breaks before a dot, a hyphen or the "@", never after a
   hyphen of the address itself.
6. The line stays through later edits until the draft no longer holds that recipient in that field, or the user closes the row.
7. Nothing is stored or sent, and nothing is refused: the draft and Send work as before. Contacts are read when the draft
   changes, only when an address is not in the words themselves, and only if access was already given.

**Consequences:**
- A saved draft opened again shows no line.
- Words put back after an app restart, and an old message sent again after one, do not count as the user's own, so a line
  can show for someone they did name.
- A name that is also a common word ("Will", "May") is found when the user means the word, so no line shows for that contact.
- A name in a language written without spaces is not found as a whole word, so the line shows; nor is an address with
  such a word right before or after it.
- A message sent again counts alone, so a line can show for someone another message of the same draft named.
- No query and no migration.

**The cases are shared:** `added-recipients-cases.json` is the same bytes in the Thunderbird add-on (ADR-IOS-008), and
each app pins its SHA-256.

**Alternatives rejected:** a question before Send (Send is the user's own act on a draft they can read); a list of people
written to before (a new query, for a rare line that is harmless).

**Related:** ADR-004 (nothing is kept), ADR-IOS-114 (the chat's cards), ADR-IOS-126 (AI edits of an open draft).
