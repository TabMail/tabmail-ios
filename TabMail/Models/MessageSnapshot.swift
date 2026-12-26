/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Value-type snapshot of a MessageHeader for safe SwiftUI rendering.
/// With GRDB, MessageHeader is already a value type, but snapshots are still
/// useful for the inbox list: they hold only the fields the list row needs
/// and support in-place mutation (optimistic UI) without touching the database.
struct MessageSnapshot: Identifiable, Hashable, Sendable {
    var id: String
    let accountId: String
    var messageId: String
    var observedUidValidity: Int?
    let threadId: String?
    // var (not let): reloadMessages' Pass-1 retains an existing NON-EMPTY
    // computedThreadId when a same-identity fresh row arrives with an EMPTY
    // one (G1 audit fix — mirrors the `tagSortOrder` var doc comment below).
    // A staged-only row's group key can regress to empty when the reader's
    // in-memory thread adoption misses on a given reload (its adopted
    // parent evicted from the D∪P window, or re-keyed by a UID remap) even
    // though the on-screen row already carries the real, previously-adopted
    // value — see InboxViewModel.reloadMessages.
    var computedThreadId: String
    let rfc822MessageId: String?
    let inReplyTo: String?
    let references: [String]
    let subject: String
    let from: String
    let fromAddress: String
    let to: String
    let date: Date
    var snippet: String
    var isRead: Bool
    var isFlagged: Bool
    let hasAttachments: Bool
    let isReplied: Bool
    let isForwarded: Bool
    var actionTag: ActionTag?
    // var (not let): reloadMessages' Pass-1 carries over a staged row's
    // tagSortOrder alongside its actionTag when a fresh (phase-1/sync) row
    // arrives with actionTag == nil — see ADR-IOS-049 AI-field carry-over.
    var tagSortOrder: Int
    var summaryBlurb: String?
    /// The summary's text message: the inbox preview while the chat view is on.
    var summaryTextMessage: String?
    var isInInbox: Bool
    var hasReplyReady: Bool
    var isReplyProcessed: Bool // no reply is still to come (`ActiveAIQueue.replyDone`, or given up)
    let isTagGivenUp: Bool // untagged, no tag is still to come (`ActiveAIQueue.givenUp`)
    var userLabels: [UserLabel]

    init(from header: MessageHeader, userLabels: [UserLabel] = []) {
        self.id = header.id
        self.accountId = header.accountId
        self.messageId = header.messageId
        self.observedUidValidity = header.observedUidValidity
        self.threadId = header.threadId
        self.computedThreadId = header.computedThreadId
        self.rfc822MessageId = header.rfc822MessageId
        self.inReplyTo = header.inReplyTo
        self.references = header.references
        self.subject = header.subject
        self.from = header.from
        self.fromAddress = header.fromAddress
        self.to = header.to
        self.date = header.date
        self.snippet = header.snippet
        self.isRead = header.isRead
        self.isFlagged = header.isFlagged
        self.hasAttachments = header.hasAttachments
        self.isReplied = header.isReplied
        self.isForwarded = header.isForwarded
        self.actionTag = header.actionTag
        self.tagSortOrder = header.tagSortOrder
        self.summaryBlurb = header.summaryBlurb
        // The row's preview line shows it, so it is kept decoded from the row's entries.
        self.summaryTextMessage = header.shown(header.summaryTextMessage)
        self.isInInbox = header.isInInbox
        self.hasReplyReady = header.suggestion.map { !$0.body.isEmpty } ?? false
        let givenUp = ActiveAIQueue.shared.givenUp
        self.isReplyProcessed = ActiveAIQueue.replyDone(header, forChat: false) || givenUp.replies.contains(header.id)
        self.isTagGivenUp = givenUp.tags.contains(header.id)
        self.userLabels = userLabels
    }

    /// The row's two gray lines: the text message while the chat view is on and one exists, else
    /// the snippet (same look, only the content changes).
    func preview(chatViewActive: Bool) -> String {
        if chatViewActive, let text = summaryTextMessage, !text.isEmpty { return text }
        return snippet
    }

    /// Stable identifier that survives IMAP MOVE (uses rfc822MessageId when available).
    /// Mirrors MessageHeader.stableId logic.
    var stableId: String {
        if UInt32(messageId) != nil, let rfc822 = rfc822MessageId, !rfc822.isEmpty {
            return rfc822
        }
        return messageId
    }
}
