/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// What a chat bubble shows beyond its words: its attachment chips, how many attachments more
/// ("+N"), and its invite card. Kept on the email's header row, `messageHeader.chatExtrasJSON`
/// (v119, ADR-IOS-114 amendment 2026-12-05), so it lives as long as the header: a cleanup of the
/// cached body (`messageBody`: the stale-body evict, the storage prune, the attachment budget,
/// "Delete All Email Attachments") never takes it. Only what the bubble shows is kept, never
/// the raw calendar file or the HTML: a chip downloads its file by its section, and the card's
/// Add to Calendar reads the calendar file from the body, fetching the body again when it was
/// cleaned up (`ChatInvite.calendarText`).
///
/// The column holds NULL until a body write computes it (every body cached before v119): the chat
/// then reads the cached body's attachment list and calendar file as before
/// (`ChatThreadContext.load`). The Sent row of a send with attachments is the exception: it starts
/// with the user's own files (`isFromOwnFiles`). A computed value with nothing to show is `{}`, so the chat never
/// reads the body for it.
///
/// The column is not part of the `MessageHeader` record, as `htmlCachedAt` is not
/// (ADR-IOS-119): a whole-record write (`save`, `update`) of a copy read before the body arrived
/// would write it back to NULL. Written only here, read only by `ChatThreadContext`.
struct ChatExtras: Codable, Equatable, Sendable {
    /// One chip: what it shows and what its tap passes to `fetchAttachment`.
    struct Chip: Codable, Equatable, Sendable {
        let filename: String
        let contentType: String
        let section: String
        let size: Int
        let encoding: String?

        enum CodingKeys: String, CodingKey {
            case filename = "n", contentType = "t", section = "s", size = "z", encoding = "e"
        }

        init(_ attachment: AttachmentInfo) {
            filename = attachment.filename
            contentType = attachment.contentType
            section = attachment.section
            size = attachment.size
            encoding = attachment.encoding
        }

        var attachment: AttachmentInfo {
            AttachmentInfo(filename: filename, contentType: contentType, section: section, size: size, encoding: encoding)
        }
    }

    /// The first `ChatViewLayout.attachmentChipCount` attachments the bubble shows.
    var chips: [Chip]?
    /// How many attachments the bubble shows after the chips, as "+N".
    var moreAttachments: Int?
    var invite: ChatInvite?

    enum CodingKeys: String, CodingKey {
        case chips = "a", moreAttachments = "m", invite = "i"
    }

    /// The section of a chip made from the user's own files (`OutboxMessage.attachmentChips`): no part
    /// of the server's copy is known yet, so there is nothing for a tap to fetch.
    static let ownFileSectionPrefix = "outbox-"

    /// The chips come from the user's own files: shown with nothing to tap until the body fetch of
    /// the server's copy writes its own value.
    var isFromOwnFiles: Bool { (chips ?? []).contains { $0.section.hasPrefix(Self.ownFileSectionPrefix) } }

    /// The column; the statements below spell it out for the query registry.
    static let columnName = "chatExtrasJSON"

    var isEmpty: Bool { (chips ?? []).isEmpty && (moreAttachments ?? 0) == 0 && invite == nil }

    /// What the bubble shows for an email with this attachment list and calendar file: the
    /// top-level attachments (an attached email's own files are its card's), without the
    /// calendar file when its invite is shown as a card.
    static func make(attachments: [AttachmentInfo], icsText: String?) -> ChatExtras {
        let invite = icsText.flatMap(ChatInvite.from(icsText:))
        let shown = attachments
            .filter { $0.parentEmlSection == nil }
            // The invite card stands for its calendar file.
            .filter { invite == nil || !$0.contentType.lowercased().contains("text/calendar") }
        let chips = shown.prefix(ChatViewLayout.attachmentChipCount).map(Chip.init)
        var extras = ChatExtras()
        extras.chips = chips.isEmpty ? nil : Array(chips)
        extras.moreAttachments = shown.count > chips.count ? shown.count - chips.count : nil
        extras.invite = invite
        return extras
    }

    static func make(attachmentsJSON: String?, icsText: String?) -> ChatExtras {
        make(attachments: MessageBody.attachments(fromJSON: attachmentsJSON), icsText: icsText)
    }

    /// The column's value: `{}` when there is nothing to show.
    var encoded: String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// A stored value; nil when it does not decode, which the chat reads as not computed.
    static func decoded(_ json: String) -> ChatExtras? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(ChatExtras.self, from: Data(json.utf8))
    }

    /// Writes a body's value onto its header, in the body write's transaction. Every writer of a
    /// body that came from the server calls it: the body fetch (`BodyFetchProcessor`) and the
    /// notification extension's merge (`NSEDataBridge`). The value always describes the STORED
    /// body, so a writer calls it only when its own body write lands (a replace, or an insert that
    /// changed a row); an insert a kept body ignores writes nothing, and a carry moves body and
    /// value together (`BodyCarry`). The one other writer is the Sent row of a send with attachments,
    /// which holds the chips of the user's own files (`isFromOwnFiles`) until its copy's body is
    /// fetched. One update of one column by primary key,
    /// skipped when the row already holds the value (a re-merge of a kept row writes nothing); no
    /// index or trigger reads the column.
    static func write(_ db: Database, headerId: String, extras: ChatExtras) throws {
        let value = extras.encoded
        try db.execute(
            sql: "UPDATE messageHeader SET chatExtrasJSON = ? WHERE id = ? AND chatExtrasJSON IS NOT ?",
            arguments: [value, headerId, value])
    }

    /// The stored value of one header, as it is (NULL when not computed), for a re-key to carry
    /// (`MessageHeaderRekey.apply`) and for a send to see whether a copy's body fetch wrote it.
    static func storedValue(_ db: Database, headerId: String) throws -> String? {
        try String.fetchOne(
            db, sql: "SELECT chatExtrasJSON FROM messageHeader WHERE id = ?", arguments: [headerId])
    }

    /// Sets a carried value on a header's new id.
    static func setStoredValue(_ db: Database, _ value: String?, headerId: String) throws {
        try db.execute(
            sql: "UPDATE messageHeader SET chatExtrasJSON = ? WHERE id = ?", arguments: [value, headerId])
    }
}
