/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// The draft key a reply or forward compose binds when it opens without an explicit
/// draft (Reply, Reply All, Forward, or the assistant's reply and forward tools).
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
enum ComposeDraftKey {
    /// The key to bind for a reply or forward of `parentKey` (`{accountId}:{stableId}`
    /// of the email replied to). Throws when the Outbox could not be read; callers fail
    /// closed and never guess.
    nonisolated static func resolve(parentKey: String, isForward: Bool, db: Database) throws -> String {
        let perEmail = Draft.draftKey(replyTo: parentKey, isForward: isForward, newId: nil)
        guard try AccountManager.draftHeldByOutbox(draftId: perEmail, db: db) else { return perEmail }
        return Draft.draftKey(replyTo: parentKey, isForward: isForward, newId: nil, fresh: true)
    }
}
