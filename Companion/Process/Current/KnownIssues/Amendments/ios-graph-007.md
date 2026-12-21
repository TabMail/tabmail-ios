# IOS-GRAPH-007

- Register classification: `accepted`
- New post-freeze record (2026-12-21) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-21, #920).** A rare, harmless display gap on mail stored before
an update; no one-time re-read is written for it (the standing rules for harmless display glitches
and harmless leftovers).

## Subsystem and search terms

Outlook; Microsoft Graph; reply arrow; forward arrow; `isReplied`; `isForwarded`; `Integer 0x1081`
(PidTagLastVerbExecuted); `GraphAPI.extendedPropertiesExpandParameter`; `GraphMessageSelection.withExtendedProperties`;
`readLastVerbs`; #890; #906; v1.11.5

## The behaviour

Since v1.11.5 (#906), every Outlook read that downloads a message expands Outlook's last verb (the
first listing, the older-mail walk, single fetches and detail reads), so mail downloaded from that
version on shows the reply or forward arrow for a reply or forward made on another device. A
tracking change read also reads the verb of every message whose record a delta page carries
(`readLastVerbs`).

Mail an install stored before v1.11.5 was downloaded without the verb. Such an email, replied to or
forwarded on another device, shows no arrow until it changes again on the server (read, flagged,
moved, categorised), when the change read reads its verb.

## Why accepted, not fixed

The only fix is a one-time read of the verb for every Outlook message an older install stored: new
per-folder state and one Graph request per 20 stored messages, for installs that predate the update.
The gap is cosmetic: nothing is lost, nothing wrong is written to the server, and each email gets
its arrow the next time it changes.

## Recoverability

Self-healing per message: its next server-side change brings the arrow.
