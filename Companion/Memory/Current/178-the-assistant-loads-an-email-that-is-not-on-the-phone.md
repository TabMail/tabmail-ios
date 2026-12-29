# 178. The assistant loads an email that isn't on the phone (ios#2387)

An older email's stored page expires (`SyncEngine.runEvictStaleBodies`), and some emails were never read on this phone.
The assistant then answered from less than the email, and nothing said so.

- **The load** is the one an opened email uses, `AccountManager.fetchBodyWithRetry`, through `ToolContext.loadBody` (in
  tests no account answers unless they give a loader). It has no limit of its own as a whole, only those of its steps.
  Several emails read in one answer are loaded one after another (`BackendClient`'s tool loop).
- **Reading (`EmailReadTool`):** the page, then the text in the search index, and only with neither the load. The row is
  checked again after it: one that moved, or that can't be shown to be the same email, lends no text. A text that can't
  be loaded is said so, with the preview on a line of its own, never as "message not found": the email exists. An email whose load ended well without words, or whose stored
  page has none, reads as its preview, as before.
- **Only for a chat on the screen** (`ToolInvocation.uiSink`): the reply written for new mail by itself may read emails too
  (`AIReply.generateReply`, tools on). Were it to load them, each one in the inbox would start another such reply, outside
  the window of recent mail. It is told that the text could not be loaded.
- **Writing (`ComposeEditContext.loadPage`, before `relatedBodyText`):** the reply and forward tools, the chat field's
  reply and the compose card's edit load the page, and don't use the search index's text: it also holds the text of
  emails attached to that email, which `relatedBodyText` leaves out. Without the page the context carries the preview.
- **Ending the answer** ends a running load, and the tool stops there: no email is written and no card opens. A load that
  waits in line for a mail server's action connection ends only when the job before it is done.

Tests: `AssistantReadsAnEmailWithoutItsTextTests`, `AssistantAnswersAnOlderEmailTests`, `EmailReadToolTests`.
