# IOS-EPOCH-003

- Register classification: `accepted`
- New post-freeze record (2026-12-11) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-11, ios#1285, closed as a decision).** The verified epoch door
re-downloads one folder's local copy once when none of its sampled messages could be compared.
Nothing on the server is touched and no user intention is dropped.

## Subsystem and search terms

IMAP; UIDVALIDITY; epoch bootstrap; `SyncEngine.verifyAndBootstrapPrePopulatedFolderEpoch`;
`SyncEngine.classifyEpochVerificationSample`; `SyncEngine.epochVerificationStampAllowed`;
`SyncConfig.uidValidityVerifyMinAgreements`; `uidValidityResetArmFlag`;
`AccountManager.runUidValidityResetReaction`; purge-and-resync; zero agreements; no comparable row;
`[EpochVerify] ... agreements=0 mismatches=0`; `EpochVerifiedBootstrapTests.zeroAgreementsFailsClosed`;
`IMAPProvider.mapMessageInfo`; IOS-EPOCH-001; ADR-IOS-051; C3; misattribution; #1285.

## Full detail

**What happens.** A folder that holds rows but has no stored epoch (`lastKnownUidValidity` nil, not
quarantined) gets one only through `verifyAndBootstrapPrePopulatedFolderEpoch`. It fetches up to four
of the highest and four of the lowest local UIDs that carry an RFC-822 Message-ID and compares them.
It stamps only on at least one agreement and no mismatch. With zero agreements and zero mismatches
(no sampled UID came back with a Message-ID) it arms the purge-and-resync reaction, which wipes and
re-downloads the folder's local copy and then stamps the epoch it observed.

That outcome is the shape of a real renumber whose new UIDs all lie below every sampled local UID.
It is also what an intact mailbox gives when another client removed every sampled message (a small
folder emptied elsewhere), when `IMAPProvider.mapMessageInfo` dropped every returned row (both
INTERNALDATE and the envelope `Date:` unparsable), or when the server returned envelopes without a
Message-ID. In those intact cases the re-download is not needed.

**Why it stays (the decision).** Leaving the epoch unknown on this outcome would keep syncing new mail
into a folder whose numbering nobody checked. After a real renumber the new UIDs climb toward the old
rows' UIDs, and a row would then be merged as a different message (C3 misattribution, the hazard
ADR-IOS-051's door exists for). A further sample only trims rare false re-downloads of intact
folders: a real renumber still lands on this outcome. A UIDNEXT comparison would need a provider
change. Per THE MANTRA the fail-closed outcome is recoverable, so it stays.

**Accepted cost.** One extra purge and re-download of one folder's local copy, once: the reaction
stamps the observed epoch, so the folder does not arm again. The door runs only for a populated
folder with no stored epoch, which is uncommon. A zero-agreement outcome with one or more mismatches
is positive evidence of a renumber and is not part of this record.

**Recoverability.** The reaction's resync downloads the folder again. Gestures on the folder are
refused while its epoch is unknown (IOS-EPOCH-001), so no queued action addresses its old rows. No
permanent state was found.
