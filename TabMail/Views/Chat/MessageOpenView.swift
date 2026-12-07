/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import SwiftUI

/// Opens a message from any open path (a folder, search, a notification, a reminder, an email
/// reference): a draft in the draft editor, as from Drafts (the chat leaves drafts out);
/// anything else as a chat when the chat view is on, else in today's detail. The chat view
/// setting is snapshotted once per open, so a Settings change applies to the next open.
struct MessageOpenView: View {
    let messageId: String
    var expectedRfc822MessageId: String?
    /// The address epoch a search result carries: the witness for a row with no usable
    /// Message-ID (`ExpectedMessageIdentity`'s epoch arm).
    var expectedObservedUidValidity: Int? = nil
    var opensWithSkeletonDwell = false
    /// Opened from search or a notification: the chat scrolls to this email and its bubble
    /// glows briefly.
    var highlightsMessage = false
    /// Opened by the inbox's Reply tag: the chat opens the AI Suggestion's card once it is ready
    /// (`ChatReplyStart`); `replyStartEnded` tells the open the request has ended.
    var startsReply = false
    var replyStartEnded: (() -> Void)? = nil
    @State private var opensInChat = ChatViewConfig.opensInChat

    /// Where an open goes.
    enum Route: Equatable {
        /// A message in a Drafts folder: the draft editor (`DraftComposePresenter`).
        case draftEditor(MessageHeader)
        case chat
        case detail
    }

    /// The open's route: a Drafts-folder message goes to the draft editor whatever the chat view
    /// setting; anything else, a message not found included, to the chat or today's detail. One
    /// read transaction, so the header and its folder agree. A search result carries the
    /// Message-ID it found (`expectedRfc822MessageId`), or, for a row without one, the address
    /// epoch it found (`expectedObservedUidValidity`): a header that no longer matches is not the
    /// draft searched for, so it goes to the chat or the detail, which refuse a replaced message.
    /// `opened` is the email the read found (nil when none matched): the chat's header shows who
    /// the chat is with from its first frame, built before the chat is pushed, never after
    /// (ADR-IOS-114 decision 15).
    nonisolated static func resolve(
        messageId: String, expectedRfc822MessageId: String? = nil, expectedObservedUidValidity: Int? = nil,
        opensInChat: Bool, pool: PrioritizedDatabase
    ) -> (route: Route, opened: MessageHeader?) {
        let expected = ExpectedMessageIdentity(
            capturedRfc822MessageId: expectedRfc822MessageId,
            capturedObservedUidValidity: expectedObservedUidValidity)
        let found: (header: MessageHeader, isDraft: Bool)? = try? pool.read { db in
            guard let header = try MessageHeader.fetchOne(db, key: messageId),
                  expected?.matches(header) ?? true else { return nil }
            let isDraft = try Folder.fetchOne(db, key: header.folderId)?.role == .drafts
            return (header, isDraft)
        }
        if let found, found.isDraft { return (.draftEditor(found.header), found.header) }
        return (opensInChat ? .chat : .detail, found?.header)
    }

    /// This open's route and the email it found, the ones its body shows: its address with every
    /// witness it carries, and the Chat View choice it took when it was made.
    func resolve(pool: PrioritizedDatabase) -> (route: Route, opened: MessageHeader?) {
        Self.resolve(messageId: messageId, expectedRfc822MessageId: expectedRfc822MessageId,
                     expectedObservedUidValidity: expectedObservedUidValidity,
                     opensInChat: opensInChat, pool: pool)
    }

    /// This open's route alone (`resolve`).
    func route(pool: PrioritizedDatabase) -> Route {
        resolve(pool: pool).route
    }

    var body: some View {
        let resolved = resolve(pool: AppDatabase.dbPool)
        switch resolved.route {
        case .draftEditor(let header):
            DraftComposePresenter(source: .header(header), presentedAsCover: false)
        case .chat:
            chat(opened: resolved.opened)
        case .detail:
            detail
        }
    }

    /// The chat this open shows, carrying the open's witnesses to its view model, and the email
    /// the open's read found, which its header shows from its first frame. An open read before it
    /// slid in (`ChatOpenPreparation`, a list's tap, which carries no witness) hands its read over.
    func chat(opened: MessageHeader? = nil) -> ChatThreadView {
        let carriesWitness = expectedRfc822MessageId != nil || expectedObservedUidValidity != nil
        return ChatThreadView(
            messageId: messageId,
            expectedRfc822MessageId: expectedRfc822MessageId,
            expectedObservedUidValidity: expectedObservedUidValidity,
            highlightsOpenedMessage: highlightsMessage,
            startsReply: startsReply, replyStartEnded: replyStartEnded, openedHeader: opened,
            prepared: carriesWitness ? nil : ChatOpenPreparation.shared.read(for: messageId))
    }

    /// Today's detail this open shows, carrying the open's witnesses to its view model.
    var detail: MessageDetailView {
        MessageDetailView(
            messageId: messageId,
            opensWithSkeletonDwell: opensWithSkeletonDwell,
            expectedRfc822MessageId: expectedRfc822MessageId,
            expectedObservedUidValidity: expectedObservedUidValidity)
    }
}
