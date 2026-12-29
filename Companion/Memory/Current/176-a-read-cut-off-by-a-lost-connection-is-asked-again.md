# 176. A read cut off by a lost connection is asked again

On a mail server account the app reads the parts of many emails in one go. After a connection lost in the middle,
SwiftMail's `fetchPartsPipelined` hands back the parts that did arrive, as a success, and the rest is simply absent. An email with a plain text and a file was then stored with "[attachment]" and without its words,
until a pull on the open email.

- **The rule.** `fetchMessagesBatch` marks an email when one of its own plain texts is absent and it has no page, or
  only one with nothing to see (`IMAPFetchMapping.isMissingOwnPlainText`, `HTMLText.showsNothing`,
  `FullMessageInfo.textMissing`). `BodyFetchProcessor.process` stores nothing for it and has it read again, the way of an
  invitation whose calendar part is missing.
- **What ends the asking.** `emptyFetchCount` counts these reads. The third one is stored as it came.
- **Not missing:** a text that arrived empty, one beside a page that arrived and shows something, a text file marked as an attachment, an attached email.
- Opening or pulling an email reads its parts one after the other and throws when one is missing.

Tests: `CutReadTests`, `IMAPFetchMappingTests`.
