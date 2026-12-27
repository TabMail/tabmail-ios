# 171 — A tapped notification finds its moved email by Message-ID, or lands on the inbox

**Status:** Current (2026-12-26, tabmail-ios #1570). Applies to `EmailNotificationBuilder`, `MessageDetailViewModel` and
`MailNavigationView`.

A notification names its email by the provider's id. An IMAP number and an Outlook id change when the email moves (into
another folder and back), and an inbox the server numbers anew gives its old numbers to other emails. The tap then
opened nothing, or another email (#1570).

- The app and the extension also put the email's Message-ID into the notification on the phone
  (`EmailNotificationBuilder.setRfc822MessageId`, normalized; none when it isn't usable, and none on a notification
  that names no email). It isn't in the push, in a log or in the page's id, and nothing else keeps it.
- `MessageDetailViewModel.resolveProviderTap` takes a staged or stored email under the notified id only if it has the
  notified Message-ID (`tapAdmits`). If there is none after the wait for a pushed email that
  is still arriving (1.5 s) and the merge, it looks once for the account's inbox email with that Message-ID
  (`inboxEmailId`, a seek on `messageHeader_rfc822MessageId`). Exactly one opens; none or several = the inbox. The lookup
  comes last because one Message-ID can be on two emails (a message delivered twice): before the wait it could open the
  stored one instead of the arriving one. With the email under the notified id there is no lookup.
- The page checks the Message-ID again on what it reads (`openAdmits`), so an email that takes the row's place between
  the lookup and the read is neither shown nor marked read (one with no Message-ID can be shown until the next sync, but
  isn't marked read). A tap that names a Message-ID always gives it to its page,
  also when a staged row has the email: another email can still be stored under that number. For the same reason its
  read mark, which goes by id, waits for the read of the stored row.
- **Only opening uses the lookup.** A Message-ID never picks the target of a change (ADR-IOS-068): Reply, Archive and
  Delete on the notification stay with the notified id and its UIDVALIDITY.
- A notification from an older version has no Message-ID and opens what its id finds, as before.
- Right after a sync gave a stored email its new number, the row has no proven UIDVALIDITY until the next sync, so it
  opens but stays unread, as from the list.
- Known limit: two notifications with one number and different Message-IDs (only after a new numbering), the second
  tapped while the first one's page is still open: the page stays. Back and one more tap opens the right one.

Pinned by `NotificationTapAfterAMoveTests`, `DatabaseIndexTests.tappedNotificationLookupSeeksTheRfcId` and
`AddressEpochWitnessTests` (every notification producer passes the Message-ID).
