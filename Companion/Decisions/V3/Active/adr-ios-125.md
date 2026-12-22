## ADR-IOS-125: Calendar Servers and Web Pages Are Reached Over https Only

**Status:** Active (2026-12-22).

**Context:** Every CalDAV request carries the account's password in its Authorization header. The app accepted an
http:// server address, and a server on https could answer or redirect with an http:// one. App Transport Security
already refuses http to public host names and, since iOS 17, to IP addresses, but not to unqualified names or `.local`
hosts, which is where home and office calendar servers live. `web_read` accepted http:// pages the same way.

**Decision:**
1. `CalDAVClient.perform` is the one place a calendar request leaves, and it refuses an address that is not https
   (`CalDAVError.unencryptedServer`) before sending. This covers a typed address, one saved by an earlier version, and
   one taken from a server's answer. Setup also refuses a typed http:// address and a calendar home that is not https.
2. Calendar requests and `web_read` carry `EncryptedRedirectPolicy`: a redirect to an address that is not https is not
   followed, and the redirect itself is the answer. For a calendar that is an ordinary server error, since a redirect can
   be temporary: a queued change stays queued and is retried. Other redirects keep `OwnServerRedirectPolicy`'s handling, so iCloud's move to another https host works.
3. An account saved with an http:// address is kept with its password and settings. Settings > Calendar shows under it
   that the calendar must be added again with its https:// address and the old account removed; a sync shows nothing. A
   queued change for such an account is final (`isCalendarUnsupportedError`), so it does not hold back later changes. On
   an https account, an organizer lookup that is answered with an http:// address counts as "none advertised"
   (ADR-IOS-109), so the change itself still goes to the saved https calendar.
4. `web_read` accepts only https:// URLs and says so to the model, also when a page redirects to http://.

**Consequences:**
- A calendar server that offers no https cannot be used.
- The `web_read` rule is iOS only; the other clients' `web_read` is unchanged.
- There is no screen that edits a saved calendar's address, so moving to https is a new account.
- The one-time local server that hands a calendar invite to iOS (`ICSCalendarImporter`, http on 127.0.0.1) is not a
  calendar account and is unchanged.
