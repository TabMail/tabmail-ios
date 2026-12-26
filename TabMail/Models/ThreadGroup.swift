/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Thread display info passed to MessageRowView for thread-aware rendering.
struct ThreadDisplayInfo {
    /// The row's sender line: the thread's senders, or in Drafts and Sent its recipients.
    let senderList: String
    let memberCount: Int
    let threadTag: ActionTag?
    let hasUnread: Bool
    /// True when every inbox member of this thread has an actionTag, or gets none any more (`isTagGivenUp`).
    /// When false, the spinner should still show even if threadTag is non-nil
    /// (one member got tagged but others are still processing).
    let allMembersTagged: Bool
    /// True when any member with an actionTag still has no cached reply (AI reply not yet generated).
    /// Used to show shimmer on the thread-level tag badge.
    let anyMemberStillProcessingReply: Bool
    /// Union of user labels across all thread members (deduped by ID, sorted alphabetically).
    let unionLabels: [UserLabel]
}

/// A group of messages sharing the same thread (by normalized subject or provider threadId).
/// Single messages are represented as groups with memberCount == 1.
struct ThreadGroup: Identifiable, Equatable {
    let id: String
    var isThread: Bool { memberCount > 1 }
    var representative: MessageSnapshot
    var memberCount: Int
    var allSenders: [String]
    var threadTag: ActionTag?
    var hasUnread: Bool
    var members: [MessageSnapshot]

    /// Build a ThreadDisplayInfo for passing to MessageRowView. `showsRecipients`: in Drafts and Sent the
    /// row names everyone the thread's emails go to, newest email first and each address once, since
    /// their sender is always the user. A list holds only the emails of the folders it shows
    /// (`InboxListReader`), so a reply the user received is never a member there.
    func displayInfo(showsRecipients: Bool) -> ThreadDisplayInfo? {
        guard isThread else { return nil }
        let inboxMembers = members.filter({ $0.isInInbox })
        let allTagged = inboxMembers.allSatisfy { $0.actionTag != nil || $0.isTagGivenUp }
        let anyStillProcessing = inboxMembers.contains { $0.actionTag != nil && !$0.isReplyProcessed }
        let union = UserLabel.union(members.map(\.userLabels))
        return ThreadDisplayInfo(
            senderList: showsRecipients
                ? MessageRowView.senderDisplay(
                    from: "", to: RecipientEntry(members.map(\.to)).draftEntries.joined(separator: ", "), showsRecipient: true)
                : allSenders.joined(separator: ", "),
            memberCount: memberCount,
            threadTag: threadTag,
            hasUnread: hasUnread,
            allMembersTagged: allTagged,
            anyMemberStillProcessingReply: anyStillProcessing,
            unionLabels: union
        )
    }
}
