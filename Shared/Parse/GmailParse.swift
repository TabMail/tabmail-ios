/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail

/// Pure, GRDB-free, main-app-independent JSON parsing for Gmail REST responses.
/// Compiled into both the main app and the NSE via the Shared/ glob.
/// Callers on each side build their own DTO (MessageHeaderInfo / NSEMessageMetadata)
/// by reading fields from the canonical MessageMetadata returned here.
enum GmailParse {
    /// Parse a Gmail `users.messages.get` JSON response into the canonical
    /// `MessageMetadata`. Returns nil if `internalDate` is missing/invalid
    /// (match main-app behavior — treat as a fetch failure so the caller retries).
    static func parseMessage(_ json: [String: Any]) -> MessageMetadata? {
        guard let id = json["id"] as? String else { return nil }
        guard let internalDateStr = json["internalDate"] as? String,
              let internalDateMs = Int64(internalDateStr),
              internalDateMs > 0 else {
            return nil
        }
        let internalDate = Date(timeIntervalSince1970: TimeInterval(internalDateMs) / 1000)

        let payload = json["payload"] as? [String: Any] ?? [:]
        let headers = payload["headers"] as? [[String: Any]] ?? []

        func header(_ name: String) -> String? {
            for h in headers {
                if let n = h["name"] as? String, n.caseInsensitiveCompare(name) == .orderedSame {
                    return h["value"] as? String
                }
            }
            return nil
        }

        // DISPLAY DATE = the top `Received:` header, i.e. the final hop, which on
        // Gmail is Google's own MX stamping the moment it accepted the message.
        // RFC 5322 §3.6.7 has each relay PREPEND its trace line, so the first
        // `Received` in header order IS the last hop; `payload.headers` has been
        // observed in wire order, though Google does not document that ordering.
        // Google documents `internalDate` as that same acceptance time for
        // SMTP-received mail, but it is not: mail Google generates or relays
        // itself (its own DMARC reports, list traffic) carries the sender's
        // `Date:` there, and Gmail's UI sorts by it — a list message can sit
        // eight weeks below the day it arrived. FALLBACK (owner-approved, 2026-09-16):
        // no `Received:` at all, or one whose tail does not parse, keeps
        // `internalDate` — never `Date()`, which would make an old message the
        // newest thing in the Inbox (`IOS-DATE-001`).
        let date = header("Received").flatMap { EmailDateParsing.receivedHeaderDate($0) } ?? internalDate

        // RFC 2047-decode the Subject. The Gmail REST API does not document
        // whether it decodes encoded-words in `payload.headers[].value`, so we
        // decode defensively: this is a no-op when the value is already plain
        // text (no `=?…?=`), and it keeps our own RFC 2047-encoded sent subjects
        // (see RFC2047.encodeHeaderValue) — and any encoded incoming subject —
        // rendering correctly instead of as literal `=?UTF-8?B?…?=`.
        let subject = RFC5322Parse.decodeRFC2047(header("Subject") ?? "")
        let fromRaw = header("From") ?? ""
        let toRaw = header("To") ?? ""
        let ccRaw = header("Cc") ?? ""
        let bccRaw = header("Bcc") ?? ""
        let replyToRaw = header("Reply-To")
        let rfc822 = header("Message-Id").map { EmailFilter.normalizeMessageId($0) }
        let inReplyTo = header("In-Reply-To").flatMap { EmailFilter.extractFirstMessageId($0) }
        let references: [String] = {
            guard let raw = header("References") else { return [] }
            return raw.components(separatedBy: .whitespacesAndNewlines)
                .compactMap { EmailFilter.extractFirstMessageId($0) }
        }()

        // Address fields are read whole by SwiftMail's parser, structure first:
        // a name's quoted or encoded text is never read as an address or split
        // as a list (see `EmailAddress.sender(of:)`).
        let from = EmailAddress.sender(of: AddressParser.parseAddressList(fromRaw))
            ?? EmailAddress(name: "", email: "")
        let to = EmailAddress.mailboxes(of: AddressParser.parseAddressList(toRaw))
        let cc = EmailAddress.mailboxes(of: AddressParser.parseAddressList(ccRaw))
        let bcc = EmailAddress.mailboxes(of: AddressParser.parseAddressList(bccRaw))
        let replyTo = replyToRaw.flatMap { EmailAddress.mailboxes(of: AddressParser.parseAddressList($0)).first }

        let labelIds = json["labelIds"] as? [String] ?? []
        let snippet = json["snippet"] as? String ?? ""
        let threadId = json["threadId"] as? String

        return MessageMetadata(
            providerMessageId: id,
            threadId: threadId,
            rfc822MessageId: rfc822,
            inReplyTo: inReplyTo,
            references: references,
            from: from,
            to: to, cc: cc, bcc: bcc,
            replyTo: replyTo,
            subject: subject,
            date: date,
            snippet: snippet,
            isRead: !labelIds.contains("UNREAD"),
            isFlagged: labelIds.contains("STARRED"),
            hasAttachments: hasAttachments(payload),
            providerLabels: labelIds,
            // Gmail pushes always arrive into the INBOX system label — NSE
            // uses this as folderPath so MessageHeader.id matches what the
            // main-app sync layer produces for the same message. Nil for
            // non-inbox messages (merge layer decides folder).
            folderPath: labelIds.contains("INBOX") ? "INBOX" : nil,
            // Gmail's own order key — what `messages.list`, `after:`/`before:`
            // and the `.date` stale window reason in. ALWAYS set here, even
            // when it equals `date`, so a Gmail row never reaches sync with
            // "same as date" implied by absence.
            providerDate: internalDate
        )
    }

    /// Parse a Gmail `users.history.list` JSON response into the canonical
    /// `HistoryDelta`. Extracts added/removed/label-changed entries plus the
    /// forward cursor.
    static func parseHistory(_ json: [String: Any]) -> HistoryDelta {
        let cursor = json["historyId"] as? String ?? ""
        let history = json["history"] as? [[String: Any]] ?? []

        var added: [DeltaMessageRef] = []
        var removed: [DeltaMessageRef] = []
        var labelsAdded: [DeltaLabelChange] = []
        var labelsRemoved: [DeltaLabelChange] = []

        for record in history {
            if let arr = record["messagesAdded"] as? [[String: Any]] {
                for item in arr {
                    if let msg = item["message"] as? [String: Any],
                       let id = msg["id"] as? String {
                        let labels = msg["labelIds"] as? [String] ?? []
                        added.append(DeltaMessageRef(providerMessageId: id, providerLabels: labels))
                    }
                }
            }
            if let arr = record["messagesDeleted"] as? [[String: Any]] {
                for item in arr {
                    if let msg = item["message"] as? [String: Any],
                       let id = msg["id"] as? String {
                        let labels = msg["labelIds"] as? [String] ?? []
                        removed.append(DeltaMessageRef(providerMessageId: id, providerLabels: labels))
                    }
                }
            }
            if let arr = record["labelsAdded"] as? [[String: Any]] {
                for item in arr {
                    if let msg = item["message"] as? [String: Any],
                       let id = msg["id"] as? String,
                       let addedLabels = item["labelIds"] as? [String] {
                        let current = msg["labelIds"] as? [String] ?? []
                        labelsAdded.append(DeltaLabelChange(
                            providerMessageId: id, labelIds: addedLabels, currentLabels: current
                        ))
                    }
                }
            }
            if let arr = record["labelsRemoved"] as? [[String: Any]] {
                for item in arr {
                    if let msg = item["message"] as? [String: Any],
                       let id = msg["id"] as? String,
                       let removedLabels = item["labelIds"] as? [String] {
                        let current = msg["labelIds"] as? [String] ?? []
                        labelsRemoved.append(DeltaLabelChange(
                            providerMessageId: id, labelIds: removedLabels, currentLabels: current
                        ))
                    }
                }
            }
        }

        return HistoryDelta(
            cursor: cursor, added: added, removed: removed,
            labelsAdded: labelsAdded, labelsRemoved: labelsRemoved
        )
    }

    /// Extract raw HTML body from a Gmail payload JSON (walks multipart).
    static func extractHTML(from json: [String: Any]) -> String? {
        guard let payload = json["payload"] as? [String: Any] else { return nil }
        return findPartBody(payload, wantedMime: "text/html")
    }

    /// Extract raw plain-text body from a Gmail payload JSON (walks multipart).
    static func extractTextPlain(from json: [String: Any]) -> String? {
        guard let payload = json["payload"] as? [String: Any] else { return nil }
        return findPartBody(payload, wantedMime: "text/plain")
    }

    /// Inline-image metadata extracted from a Gmail payload JSON. Parity with
    /// main-app `GmailProvider.extractInlineImageMeta`: a part is considered
    /// inline if it has a non-empty Content-ID header AND its MIME type
    /// starts with `image/`. Either the body data is inline (small images)
    /// or an `attachmentId` is returned so the caller can fetch the bytes
    /// via `users.messages.attachments.get`.
    ///
    /// Matches the canonical MessageDetail view's CID resolution — without
    /// this the NSE-staged Gmail body keeps `hasUnresolvedCIDs = true` for
    /// any HTML email with embedded graphics, and the main app has to
    /// re-fetch the whole body on first open.
    struct InlineImageRefMeta: Sendable {
        let contentId: String
        let contentType: String
        /// Base64url-encoded bytes when Gmail returns them inline on the
        /// part body (typical for very small images).
        let inlineBase64URL: String?
        /// Gmail attachment id — use for `users.messages.attachments.get`
        /// when `inlineBase64URL` is nil.
        let attachmentId: String?
        /// The image as a file (`inlineImageFile`), listed when the body does not
        /// show it.
        let file: AttachmentRef?
    }

    /// An inline image as a file: its filename, else its Content-ID (as SwiftMail
    /// names such a part on IMAP), else "image", fetched by its attachment id.
    /// nil when Gmail returned its bytes in the message itself, with no
    /// attachment id to fetch it by later.
    static func inlineImageFile(part: [String: Any], contentId: String?) -> AttachmentRef? {
        let body = part["body"] as? [String: Any]
        guard let attachmentId = body?["attachmentId"] as? String, !attachmentId.isEmpty else { return nil }
        let filename = part["filename"] as? String ?? ""
        return AttachmentRef(
            filename: !filename.isEmpty ? filename : (contentId ?? "image"),
            contentType: (part["mimeType"] as? String ?? "").lowercased(),
            section: attachmentId, size: body?["size"] as? Int ?? 0, encoding: nil)
    }

    /// Image parts with no Content-ID and no filename: the body can never show
    /// one and `extractAttachmentRefs` does not list it, so the caller lists it
    /// (#831). One with no attachment id cannot be listed.
    static func extractUnnamedImageFiles(from json: [String: Any]) -> [AttachmentRef] {
        guard let payload = json["payload"] as? [String: Any] else { return [] }
        var out: [AttachmentRef] = []
        walkParts(payload) { part in
            let mime = (part["mimeType"] as? String ?? "").lowercased()
            guard mime.hasPrefix("image/"), (part["filename"] as? String ?? "").isEmpty else { return }
            let headers = part["headers"] as? [[String: Any]] ?? []
            let hasContentId = headers.contains {
                ($0["name"] as? String)?.lowercased() == "content-id"
                    && !(($0["value"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n")).isEmpty
            }
            guard !hasContentId, let file = inlineImageFile(part: part, contentId: nil) else { return }
            out.append(file)
        }
        return out
    }

    static func extractInlineImageRefs(from json: [String: Any]) -> [InlineImageRefMeta] {
        guard let payload = json["payload"] as? [String: Any] else { return [] }
        var out: [InlineImageRefMeta] = []
        walkParts(payload) { part in
            let mime = (part["mimeType"] as? String ?? "").lowercased()
            guard mime.hasPrefix("image/") else { return }
            let headers = part["headers"] as? [[String: Any]] ?? []
            guard let cidHeader = headers.first(where: {
                ($0["name"] as? String)?.lowercased() == "content-id"
            }), let rawCid = cidHeader["value"] as? String else { return }
            let contentId = rawCid.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !contentId.isEmpty else { return }
            let body = part["body"] as? [String: Any]
            out.append(InlineImageRefMeta(
                contentId: contentId,
                contentType: mime,
                inlineBase64URL: body?["data"] as? String,
                attachmentId: body?["attachmentId"] as? String,
                file: inlineImageFile(part: part, contentId: contentId)
            ))
        }
        return out
    }

    /// Decode Gmail's URL-safe base64 (no padding) to raw bytes.
    static func decodeBase64URLToData(_ b64url: String) -> Data? {
        var base64 = b64url.replacingOccurrences(of: "-", with: "+")
                           .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        return Data(base64Encoded: base64)
    }

    /// Enumerate attachment references from a Gmail payload JSON.
    /// Section = part's Gmail attachmentId (for later attachment fetch) or partId.
    static func extractAttachmentRefs(from json: [String: Any]) -> [AttachmentRef] {
        guard let payload = json["payload"] as? [String: Any] else { return [] }
        var out: [AttachmentRef] = []
        walkParts(payload) { part in
            let filename = part["filename"] as? String ?? ""
            let mime = (part["mimeType"] as? String ?? "").lowercased()
            let body = part["body"] as? [String: Any]
            let size = body?["size"] as? Int ?? 0
            let attId = body?["attachmentId"] as? String ?? (part["partId"] as? String ?? "")
            // Include if it has a filename OR is text/calendar (ICS, typically no filename).
            guard !filename.isEmpty || mime.contains("text/calendar") else { return }
            out.append(AttachmentRef(
                filename: filename, contentType: mime,
                section: attId, size: size, encoding: nil
            ))
        }
        return out
    }

    // MARK: - Helpers

    /// True if any part `walkParts` visits has a non-empty filename OR has
    /// `text/calendar` mime type; `walkParts` skips the signature of a signed
    /// body (`isSignedBody`), as IMAP does. Gmail attaches `attachmentId` to many
    /// parts (including large bodies), so checking attachmentId is too
    /// aggressive — we keep the original filename-or-calendar rule.
    private static func hasAttachments(_ payload: [String: Any]) -> Bool {
        var found = false
        walkParts(payload) { part in
            if found { return }
            let filename = part["filename"] as? String ?? ""
            let mime = (part["mimeType"] as? String ?? "").lowercased()
            if !filename.isEmpty || mime.hasPrefix("text/calendar") {
                found = true
            }
        }
        return found
    }

    /// Read a header value directly from the Gmail message JSON.
    /// Callers that need the RFC 2822 header text (e.g. GmailProvider storing
    /// `to`/`cc`/`bcc` with their names) use this to bypass the parsed
    /// EmailAddress list. The value is unfolded (`unfolded`), not verbatim:
    /// compose splits recipients at line breaks, so a fold inside one long name
    /// would split it in two (#1031).
    static func rawHeader(_ json: [String: Any], name: String) -> String? {
        let payload = json["payload"] as? [String: Any] ?? [:]
        let headers = payload["headers"] as? [[String: Any]] ?? []
        for h in headers {
            if let n = h["name"] as? String, n.caseInsensitiveCompare(name) == .orderedSame {
                return (h["value"] as? String).map(unfolded)
            }
        }
        return nil
    }

    /// A header value as one line (RFC 5322 §2.2.3): each line break followed
    /// by a space or tab is removed and the space or tab kept. A value with no
    /// fold is returned unchanged.
    static func unfolded(_ value: String) -> String {
        value.replacingOccurrences(of: "\r?\n(?=[ \t])", with: "", options: .regularExpression)
    }

    /// Whether a part holds another email (`message/rfc822`, `message/global`) or the report about one
    /// (`message/delivery-status`, whose child is a text part). An email's own text never stands inside such a part, so
    /// neither Gmail reader looks for it there. An email that is itself such a part, with nothing around it, is still read.
    static func isMessagePart(_ mimeType: String?) -> Bool {
        (mimeType ?? "").lowercased().hasPrefix("message/")
    }

    /// Whether a text part is a file the email carries, and so not its text. Gmail gives a file's name and an attachment id,
    /// and only with both is it in the list of attachments. One sent as an attachment is never the text. One that only has
    /// a name isn't when the email has a text without one: some senders name the only text they send.
    static func isTextFile(filename: String?, attachmentId: String?, disposition: String?, hasUnnamedText: Bool) -> Bool {
        guard !(filename ?? "").isEmpty, !(attachmentId ?? "").isEmpty else { return false }
        return hasUnnamedText || (disposition ?? "").trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment")
    }

    /// Whether the email has text in a part without a file name, outside the emails it carries.
    private static func hasUnnamedText(_ part: [String: Any]) -> Bool {
        if ["text/html", "text/plain"].contains(part["mimeType"] as? String), (part["filename"] as? String ?? "").isEmpty,
           let body = part["body"] as? [String: Any] {
            if let id = body["attachmentId"] as? String, !id.isEmpty { return true }
            if let data = body["data"] as? String, let text = decodeBase64URL(data), !text.allSatisfy(\.isWhitespace) { return true }
        }
        return (part["parts"] as? [[String: Any]] ?? []).contains { !isMessagePart($0["mimeType"] as? String) && hasUnnamedText($0) }
    }

    private static func findPartBody(_ part: [String: Any], wantedMime: String) -> String? {
        if let mime = part["mimeType"] as? String, mime == wantedMime,
           let body = part["body"] as? [String: Any],
           let b64 = body["data"] as? String {
            return decodeBase64URL(b64)
        }
        if let parts = part["parts"] as? [[String: Any]] {
            for p in parts where !isMessagePart(p["mimeType"] as? String) {
                if let found = findPartBody(p, wantedMime: wantedMime) { return found }
            }
        }
        return nil
    }

    /// Gmail attachment id for the FIRST part matching `wantedMime` whose body is
    /// stored as an attachment (`body.attachmentId`, used by Gmail for large parts, and
    /// for files, which are left out: `isTextFile`)
    /// rather than inline `body.data`. Returns nil when the part is inline (data
    /// present), absent, or has no attachment id.
    ///
    /// `extractHTML`/`extractTextPlain` (via `findPartBody`) only read inline
    /// `body.data`, so a large `text/html` body comes back nil. NSE
    /// `GmailAPI.messageFull` uses this to fetch the referenced bytes — matching
    /// main-app `GmailProvider.extractBodyWithFallback` — so a large HTML email
    /// isn't dropped and staged as plaintext on the push route.
    static func bodyAttachmentId(from json: [String: Any], wantedMime: String) -> String? {
        guard let payload = json["payload"] as? [String: Any] else { return nil }
        return findPartAttachmentId(payload, wantedMime: wantedMime, hasUnnamedText: hasUnnamedText(payload))
    }

    private static func findPartAttachmentId(_ part: [String: Any], wantedMime: String, hasUnnamedText: Bool) -> String? {
        let disposition = (part["headers"] as? [[String: Any]])?
            .first { ($0["name"] as? String)?.lowercased() == "content-disposition" }?["value"] as? String
        if let mime = part["mimeType"] as? String, mime == wantedMime,
           let body = part["body"] as? [String: Any],
           (body["data"] as? String) == nil,
           let attId = body["attachmentId"] as? String, !attId.isEmpty,
           !isTextFile(filename: part["filename"] as? String, attachmentId: attId, disposition: disposition,
                       hasUnnamedText: hasUnnamedText) {
            return attId
        }
        if let parts = part["parts"] as? [[String: Any]] {
            for p in parts where !isMessagePart(p["mimeType"] as? String) {
                if let found = findPartAttachmentId(p, wantedMime: wantedMime, hasUnnamedText: hasUnnamedText) { return found }
            }
        }
        return nil
    }

    private static func walkParts(_ part: [String: Any], visit: ([String: Any]) -> Void) {
        visit(part)
        if let parts = part["parts"] as? [[String: Any]] {
            let signed = isSignedBody(part["mimeType"] as? String)
            for (index, p) in parts.enumerated() where !(signed && index == signatureIndex) {
                walkParts(p, visit: visit)
            }
        }
    }

    /// Whether a part is a `multipart/signed` body. Its child at `signatureIndex`
    /// is the signature over the first (RFC 1847), such as S/MIME's `smime.p7s`
    /// or PGP/MIME's `signature.asc`: it belongs to the signing, not the content,
    /// so no walk lists it as an attachment, while the signed content's own files
    /// are listed as for an unsigned email. Thunderbird's MIME tree does not name
    /// it either. `IMAPFetchMapping.isSignatureOfSignedBody` is the IMAP side.
    static func isSignedBody(_ mimeType: String?) -> Bool {
        (mimeType ?? "").lowercased().hasPrefix("multipart/signed")
    }

    /// The zero-based index of a `multipart/signed` body's signature child.
    static let signatureIndex = 1

    /// Decode Gmail's URL-safe base64 (no padding) to a UTF-8 string.
    static func decodeBase64URL(_ b64url: String) -> String? {
        var base64 = b64url.replacingOccurrences(of: "-", with: "+")
                           .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
