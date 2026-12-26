/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// The draft key a reply or forward compose binds when it opens without an explicit
/// draft (Reply, Reply All or Forward; the assistant's cards bring a key of their own,
/// `AgentToolRouter.ComposeRequest.draftId`).
///
/// The per-email key (`reply:{accountId}:{stableId}` / `forward:…`) reopens a saved,
/// unsent draft of that email. While an Outbox row still holds that row (the undo
/// hold, an offline queue, a send in flight, or a failed send kept for Retry and
/// Move to Drafts), binding it would show the first message's words, and its Send would be
/// taken as a repeat of the first, or overwrite the draft the failed send keeps. So a
/// held row is never bound: the compose takes a key of its own
/// (`Draft.draftKey(fresh: true)`) with the same parent tail, and starts like a first
/// reply.
///
/// This relies on one compose being bound to a given key at a time: one compose is
/// presented at a time (the agent compose queue serialises the assistant's), the app
/// has one scene, and it runs on iPhone only. A change that allows two composes at
/// once must revisit this check.
///
/// #1602: a saved row at the per-email key may also belong to ANOTHER email. An email
/// without a Message-ID is keyed by its UID, and after a UIDVALIDITY reset a different
/// email can take that UID, and with it the old email's key. A row whose stored parent
/// is proven to be another email is not bound either: the compose takes a key of its
/// own and the old draft stays in Drafts.
///
/// #1569: a draft saved before its email's id changed keeps its old key, and is found by
/// the parent it names.
enum ComposeDraftKey {
    /// `{accountId}:{stableId}` of the email a reply or forward answers: the tail of its
    /// draft keys (`Draft.draftKey`).
    nonisolated static func parentKey(of reply: MessageHeader) -> String {
        "\(reply.accountId):\(reply.stableId)"
    }

    /// The key to bind for a reply or forward of `reply`. Throws when the Outbox or a
    /// saved row could not be read; callers fail closed and never guess.
    nonisolated static func resolve(reply: MessageHeader, isForward: Bool, db: Database) throws -> String {
        let parentKey = parentKey(of: reply)
        let perEmail = Draft.draftKey(replyTo: parentKey, isForward: isForward, newId: nil)
        if try AccountManager.draftHeldByOutbox(draftId: perEmail, db: db) {
            return Draft.draftKey(replyTo: parentKey, isForward: isForward, newId: nil, fresh: true)
        }
        // Only a key built from the email's own address (Gmail and Outlook ids, and IMAP
        // mail without a Message-ID) can name another email, or miss this one after a move.
        // A Message-ID key names the same email in any folder, so a different UID there is
        // that email after a move, not another one.
        guard reply.stableId == reply.messageId else { return perEmail }
        guard let saved = try Draft.fetchOne(db, key: perEmail) else {
            return try draftSavedBeforeTheMove(reply: reply, isForward: isForward, db: db) ?? perEmail
        }
        guard !namesAnotherParent(saved, reply: reply) else {
            return Draft.draftKey(replyTo: parentKey, isForward: isForward, newId: nil, fresh: true)
        }
        return perEmail
    }

    /// #1569: the key of the newest per-email draft saved for `reply` while it had another
    /// id, nil when there is none to open. An Outlook move gives the email a new id, and an
    /// IMAP move a new UID; the draft's stored parent follows (`MessageHeaderRekey.finishMove`)
    /// and its key does not. The draft must name this email by the same check a send runs on
    /// it (`Draft.acceptsReplyTargetHit`), because another email can take a UID. One the
    /// Outbox holds, or one open in a compose now, is not opened again.
    ///
    /// The key range holds the drafts of the original's account and kind only (`;` is the
    /// character after `:`), whatever account the reply is sent from.
    nonisolated private static func draftSavedBeforeTheMove(reply: MessageHeader, isForward: Bool, db: Database) throws -> String? {
        let accountPart = Draft.draftKey(replyTo: reply.accountId, isForward: isForward, newId: nil)
        guard let saved = try Draft.fetchOne(
            db,
            sql: "SELECT * FROM draft WHERE id >= ? AND id < ? AND replyToId = ? ORDER BY updatedAt DESC LIMIT 1",
            arguments: ["\(accountPart):", "\(accountPart);", reply.id]) else { return nil }
        guard Draft.acceptsReplyTargetHit(
            expectedRfc: Draft.expectedReplyToRfc(draftKey: saved.id, isForward: isForward),
            expectedProviderMessageId: saved.replyToProviderMessageId,
            expectedUidValidity: saved.replyToUidValidity,
            hit: reply,
            hitIsEpochAddressed: UInt32(reply.messageId) != nil),
            !DraftSessionRegistry.shared.isActive(saved.id),
            try !AccountManager.draftHeldByOutbox(draftId: saved.id, db: db) else { return nil }
        return saved.id
    }

    /// Whether `saved` stored a parent that is provably not `reply`, an email keyed by its
    /// own address. For a numeric UID the folder rule below is checked first and needs no
    /// stamp. Otherwise an unknown stored address or epoch is no proof
    /// (`Draft.replyTargetAddressVerdict`), so such a row keeps the key, as before.
    nonisolated private static func namesAnotherParent(_ saved: Draft, reply: MessageHeader) -> Bool {
        // A UID names a message only within its folder, and two folders can share a
        // UIDVALIDITY; the folder is in the row's `replyToId`, not in its stamp. Gmail and
        // Outlook ids are not numeric, so the rule skips them: one Gmail message can sit
        // under several header rows (one per label), and an Outlook move gives a new id.
        if UInt32(reply.messageId) != nil, let parentId = saved.replyToId, parentId != reply.id { return true }
        // `isEpochAddressed` only splits `.confirmed` from `.unverifiable`; `.mismatch`
        // does not depend on it, so the account row is not read.
        return Draft.replyTargetAddressVerdict(
            expectedProviderMessageId: saved.replyToProviderMessageId,
            expectedUidValidity: saved.replyToUidValidity,
            hitProviderMessageId: reply.messageId,
            hitUidValidity: reply.observedUidValidity,
            isEpochAddressed: true) == .mismatch
    }
}
