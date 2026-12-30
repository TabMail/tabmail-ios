# 179. A file of a moved Outlook email is looked for again (ios#2398)

Outlook gives an email a new id with every move, and a file's id contains its email's id. The app's own move and its undo
keep the stored text and file list under the email's new id (`BodyCarry`), so that list holds file ids that are no longer
there.

**Measured (2026-12-29, Graph Explorer, a consumer Outlook test mailbox, one draft of the test's own):**

| Request after a move | Result |
|---|---|
| the email's new id, a file's old id | 404 `ErrorItemNotFound` |
| the email's new id, the file list | 200; the file followed (the last of four) has a new id, the same name, size and place |
| the email's new id, the file's new id | 200, the right bytes |
| the email's new id, a file id built from it and the old id's ending | 404 after the first move: an id can't be built |

Moving it back gives new ids once more, not the first ones.

**What the app does** (`AccountManager.findingFileAgain`, `section(ofFileAt:in:now:)`): only when the server answers that
the file isn't there (`ProviderMemberAbsence`), it reads the email again and asks once more for the same file: the same
name, type and size, and the same place among several such. When their number changed, the server's answer stands; no file
is guessed. A file inside an uploaded `.eml` or a signed email is found by its own row or through the file that holds it.
A file Outlook names no type for has none in a list from the notification and `application/octet-stream` in the app's own
(Graph's schema allows an empty `contentType`); the two count as the same type.

- **The caller hands over the list the id came from**, so nothing is read from the database for it. Nothing is stored
  either: an open email keeps its list, and a list replaced under it would lose the other files.
- **Cost:** the first opening of a file after a move is the refused request, one reading of the email (with the pictures
  its text shows and any uploaded `.eml`), and the file. Several at once, as in a forward, each read for themselves. A file opened
  from the list is then in the attachment cache.
- **Pictures in the text** don't need it: the stored text names their copy on the phone. When that copy is removed, the
  stored text goes too, and the email is read afresh.
- **Not covered:** an email still open from before the move asks with its own old id (IOS-BODY-005's condition: go back
  and open it again; the error line says so). A signed email that came with its notification lists its plain
  `smime.p7m`, which the app's own reading doesn't list, so that row ends in the error line after a move.
