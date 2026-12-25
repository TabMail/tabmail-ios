## ADR-IOS-129: The Assistant Has Its Own Google Sign-In, and It Never Mixes With the Account's

**Status:** Active (2026-12-23).

**Context:** Google runs servers for assistants (Model Context Protocol) for Calendar and Gmail beside its normal APIs. They
are meant for an OAuth client of their own kind. So a Gmail account can hold two sign-ins: its own (mail, calendar, identity)
and the assistant's.

**Decision:**
1. **A second client, the same sign-in code.** `GoogleOAuthClient.app` and `.assistant` go through
   `OAuthService.runGoogleAuth`. The assistant asks for the calendar and for reading and changing mail, never for sending,
   so for nothing the mail sign-in doesn't have. The build's `GOOGLE_ASSISTANT_CLIENT_ID` may be empty; the assistant then
   can't sign in and the rest of the app is not affected.
2. **The same Google account, checked by its number** (`AccountManager.signInAssistant`). One account can have several
   addresses, so the address is not compared. Another account, no number, no refresh token or no permission: nothing is kept,
   and an earlier assistant sign-in stays.
3. **Kept in `ProviderCredentialStore` under `assistant:<account id>`.** The difference stands in front because the store's
   clean-up deletes every grant whose name begins with the account's own and isn't the active one. Removing an account
   removes both.
4. **Neither sign-in ever stands in for the other.** `GoogleAssistantConnection` is built with the assistant's token only, and
   an assistant call that has none fails with `signInNeeded`. It doesn't fall back to the normal API. The assistant's
   token goes to Google's two servers for assistants and, to sign in, to renew it and to ask which account it belongs to,
   to Google's sign-in, token and account pages; nowhere else.
5. **A refusal of the assistant's sign-in is the assistant's alone.** It never marks the account "sign in again" and never
   ends a waiting calendar change: `GoogleAssistantError` matches none of the predicates that do.
6. **Never ended at Google.** Google ends a project's access to an account as a whole: ending the assistant's sign-in there
   ended the account's own as well (measured). The app only forgets it on the device. A test reads the shipped sources for
   the address.
7. **The connection** (`GoogleAssistantConnection`) sends to two fixed addresses and knows eight tools; follows no redirect;
   keeps no cache and no cookies; sends a call once, except after a 401, which comes before Google looks at the call. Errors
   carry a kind and a number, never Google's text, which can quote an event or an email.
8. **Google's own question goes to the user, in the app's card.** Google answers some calls with a question
   (`input_required`) and has changed nothing then. `call` takes the function that asks (`Ask`), so no caller can leave it
   out: a company can have Google ask before a read too. A caller that can't wait for the user uses
   `call`'s parts, `start` and then `answer` or `decline` (ADR-IOS-131). The card (`ActionConfirmation.askGoogle`) starts with
   "Google Calendar asks for permission" or "Gmail asks for permission" as its headline, then what it is about ("Edit this
   event?") and the app's warnings. Below a line come Google's text, which can quote a stranger (VoiceOver says
   "From Google Calendar:" before it), its title above the buttons, and exactly its choices. The app's own line about the event or email is left out while Google's text names it, and comes back after the
   tap. "Allow once" stands out beside "Don't allow". With an "Always allow" every choice is a visible button of its own, below
   each other in Google's order; if "Allow once" or "Don't allow" is missing or a choice isn't known, none stands out. Google's text opens no link and loads no picture. The same call then goes out once more, as a request of its
   own (another `id`), with the choice; the state Google wants
   back lives only in that running call.
   - Only a tap is an answer. A stopped request, no chat, or a form the app doesn't understand completely sends nothing more,
     and nothing was changed. "Don't allow" is a no whatever comes back.
   - A second question to the same call is not shown.
   - The card says which choice was tapped, never on its own that something changed. That comes from the tool
     (`ResponseState.outcome`, `isMade`). Then the first line says how it ended ("Deleted this event", "Not deleted"); while
     that isn't known, it stays the question.

**Consequences:** ADR-IOS-132 puts the connection to use for the calendar and offers the sign-in. The settings text says:
TabMail deletes its sign-in on the device, Google goes on listing the access, and removing it at Google also ends TabMail's
mail and calendar for that account.
