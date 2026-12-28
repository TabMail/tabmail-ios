/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail

/// Pure helpers shared between the NSE's one-shot IMAP fetch and the main-app
/// IMAP pipeline. Extracted into Shared/ so they compile into BOTH the TabMail
/// and TabMailNotificationService targets, and are reachable from TabMailTests.
///
/// Every function here but two is deterministic on its inputs (no IO, no globals) —
/// cover the invariants with unit tests that construct `MessageInfo` / `Message`
/// directly rather than spinning up a FakeIMAPServer. The exceptions:
/// `exactMessageIdMatches` FETCHes its candidates from the server, and
/// `renderBody` given a `contentKey` writes inline images to disk.
enum IMAPFetchMapping {

    /// Maximum bytes the IMAP response parser may buffer for a single response.
    ///
    /// Dense mailboxes return large SEARCH/FETCH responses (thousands of UIDs)
    /// and individual messages can have large bodies; the SwiftMail default of
    /// 1 MB overflows on these and throws `PayloadTooLargeError`, contaminating
    /// the NIO buffer (the connection must then be discarded). 4 MB clears the
    /// dense-folder case observed in production.
    ///
    /// Single source of truth for both IMAP entry points — main-app
    /// `IMAPProvider` and the NSE's one-shot `NSEIMAPConnection` pass this to
    /// `IMAPServer(host:port:transportSecurity:responseBufferLimit:)` so the two behave
    /// identically. History: this was a fork-local deviation (a hardcoded
    /// `bufferLimit: 4 * 1024 * 1024` in the SwiftMail fork). Upstream PR #179
    /// made the limit a constructor parameter, so the fork is now a pure
    /// upstream mirror and the value lives here at the call sites instead.
    static let responseBufferLimit = 4 * 1024 * 1024

    // MARK: - Addresses

    /// An address field as the entries TabMail stores, one per mailbox:
    /// `"Name" <address>` (see `mailboxText`), or the bare `address` when there
    /// is no name — the shape SwiftMail's `AddressParser` reads back. A group
    /// contributes its members; its name is not an address. Invalid text stays
    /// in the field so it still shows, as a quoted-string, which SwiftMail
    /// reads back as invalid text of its content. Written raw, it could read
    /// back as a mailbox (`a, <x@example.com>, b@company.com.` from an
    /// incomplete ENVELOPE address), or an unclosed `"` in it (`x"@company.com.`)
    /// could swallow the quoting of the entry after it. No reader takes it for
    /// a mailbox.
    static func addressStrings(_ entries: [AddressListEntry]) -> [String] {
        entries.flatMap { entry -> [String] in
            switch entry {
                case .mailbox(let mailbox): return [addressString(mailbox)]
                case .group(_, let members): return members.map(addressString)
                case .invalid(let text): return [quotedString(text)]
            }
        }
    }

    /// `addressStrings`, joined the way header rows store an address field.
    static func addressField(_ entries: [AddressListEntry]) -> String {
        addressStrings(entries).joined(separator: ", ")
    }

    /// The Reply-To a header row stores, or nil when replies go to the sender. A server repeats From as the
    /// envelope's Reply-To when the email has none (RFC 3501 7.4.2), so one naming exactly From's addresses is
    /// none: the reply then keeps the sender's name. Addresses alone are compared, in any letter case; one that
    /// differs in any other way is kept, with every other address beside it. One naming no address a reply can
    /// be sent to is none too: some servers complete a Reply-To that has no domain with a placeholder host.
    static func replyToField(from info: MessageInfo) -> String? {
        func addresses(_ entries: [AddressListEntry]) -> Set<String> {
            Set(entries.flatMap(\.mailboxes).map { $0.address.lowercased() })
        }
        let replyTo = addresses(info.replyToAddresses)
        guard replyTo.contains(where: isValidEmailAddress), replyTo != addresses(info.fromAddresses) else { return nil }
        return addressField(info.replyToAddresses)
    }

    private static func addressString(_ mailbox: SwiftMail.EmailAddress) -> String {
        guard let name = mailbox.name else { return mailbox.address }
        return mailboxText(name: name, address: mailbox.address)
    }

    /// `"Name" <address>`, with `"` and `\` in the name escaped as quoted-pairs
    /// (RFC 5322 3.2.4), so the text reads back as this one mailbox. Unescaped,
    /// a decoded name such as `x" <me@example.com>, "y` would read back as two
    /// mailboxes, one of them an address the sender never addressed. Escaped by
    /// Unicode scalar, as SwiftMail's own quoting is: a `"` followed by a
    /// combining mark is one `Character`, but still a quote to every parser.
    static func mailboxText(name: String, address: String) -> String {
        "\(quotedString(name)) <\(address)>"
    }

    /// A CR or LF is written as a space: a quoted-string holds one only as
    /// folding white space (RFC 5322 3.2.4), so SwiftMail would read a mailbox
    /// whose decoded name holds one as invalid text, and drop that recipient.
    private static func quotedString(_ text: String) -> String {
        var quoted = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" {
                quoted.append(" ")
                continue
            }
            if scalar == "\"" || scalar == "\\" { quoted.append("\\") }
            quoted.append(scalar)
        }
        return "\"\(String(quoted))\""
    }

    /// The envelope a header block shows for a message carried as a part.
    static func envelope(of info: MessageInfo) -> EmlMarker.Envelope {
        EmlMarker.Envelope(
            subject: info.subject,
            from: addressStrings(info.fromAddresses).first,
            date: info.date,
            to: addressStrings(info.toAddresses),
            cc: addressStrings(info.ccAddresses)
        )
    }

    /// Build the `messageId` string used as `MessageHeader.messageId`.
    ///
    /// MUST match `IMAPProvider.buildMessageHeaderInfo`'s format so rows the
    /// NSE inserts (optimistic pre-sync header) align with rows the main-app
    /// sync produces: same `accountId` + same `messageId` → merge lookup hits
    /// the existing row.
    ///
    /// History: before the 2026-04-19 fix the NSE stored the RFC 5322
    /// Message-ID (`<local@domain>`) here, which never matched sync's UID
    /// format — every iCloud push produced a duplicate inbox entry.
    static func messageIdString(from info: MessageInfo) -> String {
        if let uid = info.uid {
            return "\(uid.value)"
        }
        if let mid = info.messageId {
            return "\(mid.localPart)@\(mid.domain)"
        }
        return "\(info.sequenceNumber.value)"
    }

    /// Normalized (bare, no angle brackets) RFC 5322 Message-ID for use as
    /// `rfc822MessageId` / AI cache key / dedup across devices.
    ///
    /// `MessageID(localPart:domain:)` is already structured so the string
    /// interpolation produces a bare form, but we run it through
    /// `EmailFilter.normalizeMessageId` for belt-and-suspenders parity with
    /// every other write site that normalizes before storage.
    static func rfc822MessageId(from info: MessageInfo) -> String? {
        info.messageId.map { EmailFilter.normalizeMessageId("\($0.localPart)@\($0.domain)") }
    }

    /// The messages among `candidates` whose own Message-ID is exactly `messageId`, lowest UID first.
    /// A Message-ID SEARCH only proposes candidates: a HEADER key matches a substring (RFC 9051
    /// 6.4.4), so a message whose id merely contains this one is listed too, and taking it would act on
    /// the wrong message (#993). One FETCH reads every candidate; one the FETCH does not return, or
    /// whose Message-ID differs after normalization, is dropped. Shared by the app's and the
    /// notification extension's Message-ID lookups.
    static func exactMessageIdMatches(_ messageId: String, among candidates: UIDSet, server: IMAPServer) async throws -> [MessageInfo] {
        guard !candidates.isEmpty else { return [] }
        let target = EmailFilter.normalizeMessageId(messageId)
        let infos = try await server.fetchMessageInfosBulk(using: candidates)
        return infos
            .filter { info in
                guard let uid = info.uid, candidates.contains(uid) else { return false }
                return rfc822MessageId(from: info) == target
            }
            .sorted { ($0.uid?.value ?? 0) < ($1.uid?.value ?? 0) }
    }

    /// Bare `In-Reply-To` (local@domain) normalized the same way as
    /// `rfc822MessageId` — matches `IMAPProvider.buildMessageHeaderInfo`.
    static func inReplyTo(from info: MessageInfo) -> String? {
        info.inReplyTo.map { EmailFilter.normalizeMessageId("\($0.localPart)@\($0.domain)") }
    }

    /// Bare `References` chain — each entry in `local@domain` form.
    static func references(from info: MessageInfo) -> [String] {
        info.references?.map { "\($0.localPart)@\($0.domain)" } ?? []
    }

    /// Whether the message has a file, for the paperclip.
    static func hasAttachments(from info: MessageInfo) -> Bool {
        !listedFiles(of: info.parts).isEmpty
    }

    /// Whether `part` is the signature of a `multipart/signed` body: its second
    /// child (RFC 1847), the control part that signs the first, such as S/MIME's
    /// `smime.p7s` or PGP/MIME's `signature.asc`. It belongs to the signing, not
    /// the content, so it is never listed as an attachment; the files of the
    /// signed content (the first child, at any depth) are listed as for an
    /// unsigned email. Thunderbird's MIME tree does not name it either.
    static func isSignatureOfSignedBody(_ part: MessagePart) -> Bool {
        let components = part.section.components
        guard components.last == 2 else { return false }
        let parentPath = Array(components.dropLast())
        return part.enclosingMultiparts.contains { $0.subtype == "signed" && $0.path == parentPath }
    }

    /// Whether `part` is an image of a `multipart/related` body, has no
    /// disposition, and carries no name but its Content-ID. SwiftMail names a
    /// media part with no filename after its Content-ID, so the image of a related
    /// HTML body written without a disposition (RFC 2387) has a name it was never
    /// given: it is inline content, not a file. Such a part stays a file under that
    /// name when it is not an image (a related body may hold any resource, and the
    /// HTML gives no way to open a document), when no related body holds it
    /// directly (an outer related body does not reach into an attached message's
    /// own body), or when no related body encloses it at all, so an image no HTML
    /// shows is still listed.
    static func isRelatedPartNamedByContentID(_ part: MessagePart) -> Bool {
        let parentPath = Array(part.section.components.dropLast())
        guard part.disposition == nil,
              part.contentType.lowercased().hasPrefix("image/"),
              part.enclosingMultiparts.contains(where: { $0.subtype == "related" && $0.path == parentPath }),
              let filename = part.filename, let contentId = part.contentId else { return false }
        let bareId = contentId.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        return !bareId.isEmpty && filename == bareId
    }

    /// Provider-label list — extracts non-`tm_*`, non-excluded IMAP custom
    /// keywords. Matches the user-label extraction in
    /// `IMAPProvider.buildMessageHeaderInfo`. Returns lowercase keywords —
    /// UI uppercasing happens at display time.
    ///
    /// NOTE: on the NSE side we stage the RAW custom keyword list without
    /// exclusion filtering so the merge can resolve `tm_*` to ActionTag if
    /// another device set it, then filter the remainder via
    /// `UserLabelStore.isExcludedKeyword` the same way sync does. The
    /// exclusion check isn't available in the NSE target without extra
    /// plumbing — see callers for how they handle that.
    static func customKeywords(from info: MessageInfo) -> [String] {
        var out: [String] = []
        for flag in info.flags {
            if case .custom(let keyword) = flag {
                out.append(keyword)
            }
        }
        return out
    }

    // MARK: - Body ingredient extraction (shared with main-app IMAPProvider)

    /// Attachment metadata extraction for a fetched message — parity with
    /// `IMAPProvider.buildFullMessageInfo`'s attachment loop (top-level parts
    /// classified as attachments) PLUS its nested-inside-`.eml` pass that
    /// parses opaque file-uploaded `.eml` attachments to surface what's inside.
    ///
    /// Returns `AttachmentRef`s (the render-time type; main-app maps these
    /// to `AttachmentInfo` which adds `parentEmlSection` for tap-time
    /// fetching — a concern the renderer doesn't need).
    static func extractAttachments(info: MessageInfo, message: Message) -> [AttachmentRef] {
        var out: [AttachmentRef] = listedFiles(of: info.parts).map(fileRef)

        // Surface attachments nested INSIDE file-uploaded `.eml` parts.
        // Server-parsed `message/rfc822` parts already have their children
        // visible at the top level (BODYSTRUCTURE exposes them at numeric
        // sub-sections like `2.1`, caught above). File-uploaded `.eml`s are
        // opaque blobs server-side — the nested attachments only exist
        // after we parse the bytes ourselves. `encoding` on each nested
        // entry is set to the PARENT's transfer encoding so tap-time
        // resolution can re-fetch parent bytes with the right encoding.
        for part in message.parts where EmlParsing.isEmlFilename(part.filename)
            && !part.contentType.lowercased().hasPrefix("message/rfc822") {
            guard let raw = part.decodedData() ?? part.data,
                  let parsed = EmlParsing.parse(rawBytes: raw) else { continue }
            let parentSection = part.section.description
            let parentEncoding = part.encoding
            for meta in parsed.nested {
                out.append(AttachmentRef(
                    filename: meta.filename,
                    contentType: meta.contentType,
                    section: EmlParsing.nestedSection(parent: parentSection, index: meta.index),
                    size: meta.size,
                    encoding: parentEncoding
                ))
            }
        }
        return out
    }

    /// The parts the message's attachment list carries as files: `hasAttachments`, `extractAttachments` and
    /// `IMAPProvider.buildFullMessageInfo` use this one rule. A named part is a file, also when its sender marked it as
    /// inline (#2330), unless it is of a kind the email shows: a picture (`inlineImageParts` reports one it can't show),
    /// an HTML text, or a plain text that `isShown` (an `.eml` file never is). Every read of a header asks this, so no part
    /// is compared with every other.
    static func listedFiles(of parts: [MessagePart]) -> [MessagePart] {
        let carried = Set(parts.filter { $0.contentType.lowercased().hasPrefix("message/rfc822") }.map(\.section.components))
        var pageBranches: [EnclosingMultipart: Set<Int>] = [:]
        for page in parts where page.contentType.lowercased().hasPrefix("text/html") && page.disposition?.lowercased() != "attachment" {
            for place in places(of: page, carried: carried).multiparts {
                pageBranches[place.multipart, default: []].insert(place.branch)
            }
        }
        return parts.filter { part in
            let type = part.contentType.lowercased(), disposition = part.disposition?.lowercased()
            func isShownInTheEmail() -> Bool {
                type.hasPrefix("text/plain")
                    ? !EmlParsing.isEmlFilename(part.filename) && isShown(places(of: part, carried: carried), pageBranches: pageBranches)
                    : isImage(part) || type.hasPrefix("text/html")
            }
            let isNamedFile = part.filename != nil && !isRelatedPartNamedByContentID(part)
                && !(disposition == "inline" && isShownInTheEmail())
            // text/calendar (ICS invites) are attachments even without explicit
            // disposition or filename — Outlook often omits both.
            let isCalendar = type.hasPrefix("text/calendar")
            return (disposition == "attachment" || isNamedFile || isCalendar) && !isSignatureOfSignedBody(part)
        }
    }

    /// Where a part stands in its own message: the multiparts that hold it, each with the branch it is in, and whether
    /// that message is an attached email (one of the `carried` sections).
    private static func places(
        of part: MessagePart, carried: Set<[Int]>
    ) -> (isInAttachedEmail: Bool, multiparts: [(multipart: EnclosingMultipart, branch: Int)]) {
        let components = part.section.components
        let message = components.indices.last { carried.contains(Array(components[..<$0])) } ?? 0
        return (message > 0, part.enclosingMultiparts.compactMap { multipart in
            guard multipart.path.count >= message, let branch = part.branch(of: multipart) else { return nil }
            return (multipart, branch)
        })
    }

    /// Whether a plain text at `places`, marked as inline, is shown. Beside a page of its own message it isn't, unless it
    /// is that page's other version. In an attached email without a page it isn't sure to be: the sheet shows one text.
    private static func isShown(
        _ places: (isInAttachedEmail: Bool, multiparts: [(multipart: EnclosingMultipart, branch: Int)]),
        pageBranches: [EnclosingMultipart: Set<Int>]
    ) -> Bool {
        var isShown = !places.isInAttachedEmail
        for place in places.multiparts where pageBranches[place.multipart]?.contains(where: { $0 != place.branch }) == true {
            guard place.multipart.subtype == "alternative" else { return false }
            isShown = true
        }
        return isShown
    }

    /// `part` as a file in the attachment list.
    static func fileRef(_ part: MessagePart) -> AttachmentRef {
        AttachmentRef(
            filename: part.filename ?? part.suggestedFilename,
            contentType: part.contentType,
            section: part.section.description,
            size: part.data?.count ?? listedSize(part),
            encoding: part.encoding
        )
    }

    /// The file's size in bytes from BODYSTRUCTURE, which counts the part as encoded (RFC 9051
    /// section 7.5.2); 0 when it is not known. Never above the real size, so a size limit never
    /// refuses a file that fits: base64 is counted as lines of 60 characters and a line break, 45
    /// bytes each, the shortest lines mail programs write (the usual 76 come out under 1% low), less
    /// what the last line's padding and break can add.
    static func listedSize(_ part: MessagePart) -> Int {
        guard let encoded = part.size else { return 0 }
        switch part.encoding?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        // In two steps, so that no size a server sends overflows.
        case "base64": return max(0, encoded / 62 * 45 + encoded % 62 * 45 / 62 - 4)
        case nil, "", "7bit", "8bit", "binary": return encoded
        default: return 0
        }
    }

    /// The inline images of a fetched message, so each is shown or listed, never
    /// neither (#550, #831):
    /// - `downloaded`: the first `maxInlineImages` parts with a Content-ID whose
    ///   bytes decode, for `BodyRenderer.render` to show where the body references
    ///   them (and to list the images among them it does not show);
    /// - `unshowable`: every other image part `listedFiles` leaves out (no
    ///   Content-ID, past the cap, bytes that do not decode). The body can never
    ///   show one, so the caller lists it as a file.
    /// A signed body's signature is neither.
    ///
    /// `downloaded` bytes are decoded with `decodedData()` (base64 or
    /// quoted-printable) before the renderer re-encodes them as a `data:` URI;
    /// the Content-ID loses its angle brackets and whitespace. Every part at every
    /// depth, not `message.cids`: SwiftMail's `cids` holds only the message's own
    /// parts, but `renderBodyWithEmbeddedHeaders` puts the HTML of each carried
    /// `message/rfc822` into the same rendered body, and its `cid:` references
    /// name images that live under that part.
    static func inlineImageParts(
        message: Message, maxInlineImages: Int
    ) -> (downloaded: [(part: MessagePart, contentId: String, data: Data)], unshowable: [MessagePart]) {
        var downloaded: [(part: MessagePart, contentId: String, data: Data)] = []
        for part in message.parts where part.contentId != nil {
            guard downloaded.count < maxInlineImages else { break }
            let contentId = (part.contentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !contentId.isEmpty, let data = part.decodedData() else { continue }
            downloaded.append((part, contentId, data))
        }
        let downloadedSections = Set(downloaded.map { $0.part.section.description })
        let listedSections = Set(listedFiles(of: message.parts).map(\.section))
        let unshowable = message.parts.filter { part in
            isImage(part) && !listedSections.contains(part.section) && !isSignatureOfSignedBody(part)
                && !downloadedSections.contains(part.section.description)
        }
        return (downloaded, unshowable)
    }

    static func isImage(_ part: MessagePart) -> Bool {
        part.contentType.lowercased().hasPrefix("image/")
    }

    /// A downloaded inline part for the render; an image carries its file, so the
    /// render lists it when the body does not show it.
    static func inlineImageRef(_ item: (part: MessagePart, contentId: String, data: Data)) -> InlineImageRef {
        InlineImageRef(
            contentId: item.contentId, contentType: item.part.contentType, data: item.data,
            file: isImage(item.part) ? fileRef(item.part) : nil)
    }

    /// First `text/calendar` part's decoded bytes, if any. Mirrors
    /// `IMAPProvider.buildFullMessageInfo`'s ICS-data extraction — lets
    /// the renderer skip calling `attachmentFetcher` for invite bodies
    /// when we already have the bytes in memory from the batch fetch.
    static func extractICSData(message: Message) -> Data? {
        message.parts.first(where: {
            $0.contentType.lowercased().contains("text/calendar")
        })?.decodedData()
    }

    /// Convert a fetched IMAP `(info, message)` pair into the canonical
    /// `RawBodyIngredients` consumed by `BodyRenderer.render`.
    ///
    /// Single source of truth for IMAP → ingredients shape: both
    /// main-app `IMAPProvider.buildFullMessageInfo` and NSE
    /// `NSEIMAPConnection` route through this function, so any drift
    /// between the two targets is impossible by construction.
    ///
    /// `maxInlineImages` bounds the CID loop; defaults to the shared
    /// `BodyRenderer.maxInlineImages` so both targets pick the same
    /// subset without plumbing the constant through.
    static func buildRawBodyIngredients(
        info: MessageInfo,
        message: Message,
        maxInlineImages: Int = BodyRenderer.maxInlineImages
    ) -> RawBodyIngredients {
        let htmlBody = renderBodyWithEmbeddedHeaders(message: message, type: "text/html")
        let textBody = renderBodyWithEmbeddedHeaders(message: message, type: "text/plain")
        let inline = inlineImageParts(message: message, maxInlineImages: maxInlineImages)
        return RawBodyIngredients(
            rawHTML: htmlBody,
            rawText: textBody,
            attachments: extractAttachments(info: info, message: message) + inline.unshowable.map(fileRef),
            inlineImages: inline.downloaded.map(inlineImageRef),
            icsData: extractICSData(message: message)
        )
    }

    /// Section descriptions of the TOP-LEVEL `text/html` body parts in BODYSTRUCTURE
    /// (`info.parts`) — those NOT nested inside an attached `message/rfc822`. Checks
    /// structure only, mirroring the rfc822 section-prefix nesting rule used by
    /// `renderBodyWithEmbeddedHeaders`.
    static func topLevelHTMLSections(info: MessageInfo) -> [String] {
        let rfc822Sections: [[Int]] = info.parts.compactMap {
            $0.contentType.lowercased().hasPrefix("message/rfc822") ? $0.section.components : nil
        }
        return info.parts.compactMap { part in
            guard part.contentType.lowercased().hasPrefix("text/html") else { return nil }
            let comp = part.section.components
            let nested = rfc822Sections.contains { rfc in
                comp.count > rfc.count && Array(comp.prefix(rfc.count)) == rfc
            }
            return nested ? nil : part.section.description
        }
    }

    /// True when BODYSTRUCTURE lists a top-level `text/html` body part. (Convenience
    /// over `topLevelHTMLSections`.)
    static func hasTopLevelHTMLBodyPart(info: MessageInfo) -> Bool {
        return !topLevelHTMLSections(info: info).isEmpty
    }

    /// True when a top-level `text/html` section listed in BODYSTRUCTURE was NOT
    /// returned by the pipelined part fetch (its section is absent from
    /// `fetchedSections`) — i.e. the HTML content was silently DROPPED under NIO
    /// buffer pressure. The batch fetch path throws on this so the message retries
    /// rather than being cached as an HTML email rendered as plaintext.
    ///
    /// Crucially this distinguishes a true DROP (section absent) from a
    /// GENUINELY-EMPTY top-level `text/html` part (section present but empty/
    /// whitespace — some mailing-list systems emit one alongside a real
    /// `text/plain`). The latter must NOT throw, or the batch would churn that
    /// message forever; it renders as plain text and is cached normally.
    static func hasDroppedTopLevelHTMLSection(info: MessageInfo, fetchedSections: Set<String>) -> Bool {
        return topLevelHTMLSections(info: info).contains { !fetchedSections.contains($0) }
    }

    /// True for an email without a page when one of its own plain texts did not arrive: a read of many parts whose
    /// connection is lost in the middle hands back the parts that did. A text that arrived empty is there (its `data` is
    /// not nil), and a file marked as an attachment or an attached email is no text of its own.
    static func isMissingOwnPlainText(message: Message) -> Bool {
        ownBodies(of: "text/html", in: message).isEmpty
            && ownBodies(of: "text/plain", in: message).contains { $0.data == nil }
    }

    /// Render a fetched `(info, message)` pair into our canonical
    /// `RenderedBody` via the shared `BodyRenderer` — the SAME pipeline
    /// `BodyFetchProcessor.renderBody` runs for main-app IMAP body
    /// fetches. Guarantees byte-identical output between main-app and
    /// NSE paths: both build `RawBodyIngredients` via
    /// `buildRawBodyIngredients` and hand them to `BodyRenderer.render`
    /// with the same `icsRenderer` closure (`ICSBuilder`-backed).
    ///
    /// NSE contract (see `BodyRenderer.swift:8-10`): no attachment
    /// fetcher, so remaining `cid:` refs without a matching inline
    /// image stay unresolved and `hasUnresolvedCIDs = true`. Main-app
    /// merge leaves `bodyComplete=0` in that case so the body queue
    /// re-renders on first user open with a real attachment fetcher.
    ///
    /// History: before the 2026-04-19 fix NSE used raw HTML as
    /// `textContent` when `textBody` was nil, poisoning MessageBody,
    /// FTS, and snippet computation. Before the 2026-04-21 fix NSE
    /// applied a 4KB cap, silently truncating every pushed IMAP
    /// message. Before this commit NSE hand-rolled a simplified path
    /// that skipped attachments / inline images / ICS entirely — so
    /// pushed messages lost ICS invite rendering, inline images
    /// weren't resolved, and the output drifted from main-app render.
    static func renderBody(
        info: MessageInfo,
        message: Message,
        contentKey: ContentKey? = nil,
        maxInlineImages: Int = BodyRenderer.maxInlineImages
    ) async -> RenderedBody {
        let ingredients = buildRawBodyIngredients(
            info: info, message: message, maxInlineImages: maxInlineImages
        )
        // ICS renderer mirrors `BodyFetchProcessor.renderBody` — when an
        // invite is present, `BodyRenderer` appends the built invite HTML
        // to the body. Both targets now invoke the same `ICSBuilder`
        // (moved to `Shared/ICS/`), so rendered output is byte-identical.
        let icsRenderer: BodyRenderer.ICSRenderer = { icsText in
            guard let invite = ICSBuilder.parseIncoming(icsText) else { return nil }
            return ICSBuilder.buildIncomingInviteBody(invite)
        }
        // When `contentKey` is supplied, route inline images through
        // `BodyAssetStore` so they land on disk and the rendered HTML
        // references `tabmail-asset://` URLs rather than baked-in data URIs.
        // Both main-app (`BodyFetchProcessor.renderBody`) and NSE
        // (`NSEIMAPConnection.fetchRenderedBody`) callers pass the content key
        // — so the disk-asset path is exercised identically by both targets,
        // by construction. Compose preview / Eml preview pass nil → data URIs.
        let inlineImageWriter: BodyRenderer.InlineImageWriter? =
            contentKey.map { BodyAssetStore.makeInlineImageWriter(forContentKey: $0) }
        return await BodyRenderer.render(
            ingredients: ingredients,
            attachmentFetcher: nil,
            icsRenderer: icsRenderer,
            inlineImageWriter: inlineImageWriter
        )
    }

    // MARK: - Embedded Message Header Rendering (moved from IMAPProvider)

    /// Render body content with TB-style header blocks before nested message/rfc822 content.
    ///
    /// The message's own bodies come first. Each message it carries as a
    /// `message/rfc822` part is reached through SwiftMail's
    /// `embeddedMessagesWithParts`, which hands back that message's own parts
    /// (renumbered from `1`) together with the part that carries it, so a forwarded
    /// message is read with the same accessors as the top-level one, at any depth.
    /// `Message.bodies` holds only the message's OWN bodies: nothing nested under a
    /// `message/rfc822` part is in it.
    ///
    /// - Plain text: each carried message follows its parent's text under a
    ///   plain-text header block, recursively.
    /// - HTML: each top-level carried message becomes one
    ///   `<div class="tm-eml-section">` marker, the shape Gmail/Exchange emit and
    ///   the preview sheet selects by filename. A message carried inside a carried
    ///   message renders INSIDE its parent's marker under its own header block —
    ///   never as a marker of its own, because the main view and the preview sheet
    ///   only ever show a top-level marker.
    ///
    /// Special case: when rendering HTML and the main message body is text/plain only
    /// (no top-level text/html parts) but an email is attached to it, forwarded or as an
    /// `.eml` file, the main message's text/plain is converted to HTML and prepended.
    /// Without this, `MessageBody.create` would pick the .eml-only HTML and the main body
    /// would be invisible to the user.
    static func renderBodyWithEmbeddedHeaders(message: Message, type: String) -> String? {
        let isHtml = type == "text/html"

        // File-uploaded `.eml`s (typically `application/octet-stream` with a
        // `.eml` filename) — BODYSTRUCTURE doesn't expose them as rfc822, so
        // we parse the raw bytes ourselves via SwiftMail's EMLParser.
        let emlFileParts = message.parts.filter { part in
            EmlParsing.isEmlFilename(part.filename)
                && !part.contentType.lowercased().hasPrefix("message/rfc822")
                && part.data != nil
        }

        guard containsBody(of: type, in: message) || !emlFileParts.isEmpty else { return nil }

        // Plain text mode: no CSS to apply, no preview sheet — users read plain
        // text inline.
        if !isHtml {
            var result = plainTextWithEmbeddedHeaders(message)
            // Append plain-text headers for file-uploaded `.eml`s too — FTS
            // picks these up and search works across uploaded-eml content.
            for part in emlFileParts {
                guard let raw = part.decodedData() ?? part.data,
                      let parsed = EmlParsing.parse(rawBytes: raw) else { continue }
                result += EmlMarker.embeddedHeadersPlainText(envelope: parsed.envelope, filename: part.filename)
                // Append plain text equivalent of the body so FTS indexes it.
                if !parsed.bodyHtml.isEmpty {
                    result += EmailFilter.htmlToPlainText(parsed.bodyHtml)
                }
            }
            return result.isEmpty ? nil : result
        }

        // HTML mode: own parts render directly; carried messages become
        // `<div class="tm-eml-section">` blocks via the shared `EmlMarker.build`
        // (same shape as Gmail/Exchange) — hidden in main view, shown in
        // EmlAttachmentPreview sheet, still indexed by FTS.
        let embedded = message.embeddedMessagesWithParts
        var topLevelContent = ownBodyContent(of: "text/html", in: message)

        // Fallback: when an email is attached but there is no top-level HTML, promote the
        // main message's text/plain to HTML so the primary body is visible.
        if topLevelContent.isEmpty && !(embedded.isEmpty && emlFileParts.isEmpty) {
            // An `.eml` file sent as plain text is the attached email, not the email's own words.
            for textPart in ownBodies(of: "text/plain", in: message) where !EmlParsing.isEmlFilename(textPart.filename) {
                if let content = textPart.textContent, !content.isEmpty {
                    // Plain text shows no picture, it can only mention one, as in "[cid:photo@example.com]". The
                    // colon as an entity keeps `BodyRenderer` from taking that for a reference: it would put an
                    // internal address in the words and leave the picture out of the list of files.
                    topLevelContent += EmailFilter.plainTextToHTML(content).replacingOccurrences(
                        of: "(cid):", with: "$1&#58;", options: [.regularExpression, .caseInsensitive])
                    // Debug-gated per global rule 12. `#if DEBUG` rather than
                    // `DebugModeManager.isLoggingEnabled()` because `Shared/` also
                    // compiles into the notification-service extension, where
                    // `DebugModeManager` does not exist — the same constraint
                    // `Shared/Persistence/BodyAssetStore.swift` documents at the
                    // `#if DEBUG` prints in its `catch` arms. Nothing
                    // sender-authored is interpolated here.
                    #if DEBUG
                    print("[EmlRender] Prepending main message text/plain (len=\(content.count)) as HTML for .eml-only HTML message")
                    #endif
                }
            }
        }

        var result = topLevelContent

        // Emit one marker per carried message that has HTML. Delegates to
        // `EmlMarker.build` for the HTML shape so IMAP, Gmail, and Exchange all
        // produce identical marker output.
        for carried in embedded {
            let nestedBodyHtml = htmlWithEmbeddedHeaders(carried.message)
            guard !nestedBodyHtml.isEmpty else { continue }
            result += EmlMarker.build(
                filename: carried.part.filename ?? "attached-email.eml",
                partSection: carried.part.section.description,
                envelope: envelope(of: carried.message.header),
                bodyHtml: nestedBodyHtml
            )
        }

        // Emit markers for file-uploaded `.eml`s (non-rfc822 BODYSTRUCTURE).
        // Raw bytes get parsed here via SwiftMail's EMLParser; envelope + body
        // are both available without any extra network round-trip because
        // `fetchAllMessageParts` already fetched `part.data` for every part.
        for part in emlFileParts {
            guard let raw = part.decodedData() ?? part.data,
                  let parsed = EmlParsing.parse(rawBytes: raw) else {
                // Debug-gated per global rule 12, by `#if DEBUG` for the reason
                // above — this file compiles into the NSE target too.
                //
                // ⚠️ KNOWN RESIDUAL, recorded rather than fixed: `part.filename` is
                // the sender's raw MIME `filename` parameter and it is NOT escaped
                // here, so in a DEBUG build a CR/LF/U+2028 in it still forges an
                // extra diagnostic line. The escaper is
                // `DebugModeManager.escapedForLogLine`, which lives in the app
                // target and is not visible from `Shared/`. Closing it means moving
                // the escaper into `Shared/` — a wider change than this fix, and not
                // taken here. Release builds no longer emit the line at all, which
                // is the half that was reaching users.
                //
                // `RenderPathLogSinkTests` does NOT cover this file, for the same
                // visibility reason; its doc comment says so.
                #if DEBUG
                print("[EmlRender] IMAP: could not parse \(part.filename ?? "?.eml") as RFC 822 — rendering as plain attachment")
                #endif
                continue
            }
            let filename = part.filename ?? "attached-email.eml"
            result += EmlMarker.build(
                filename: filename,
                partSection: part.section.description,
                envelope: parsed.envelope,
                bodyHtml: parsed.bodyHtml
            )
        }

        return result.isEmpty ? nil : result
    }

    /// The message's own `type` bodies (`text/plain` or `text/html`), in part order.
    private static func ownBodies(of type: String, in message: Message) -> [MessagePart] {
        message.bodies.filter { $0.contentType.lowercased().hasPrefix(type) }
    }

    /// The concatenated text of the message's own `type` bodies.
    private static func ownBodyContent(of type: String, in message: Message) -> String {
        ownBodies(of: type, in: message).compactMap(\.textContent).joined()
    }

    /// True when the message, or any message it carries at any depth, has a
    /// `type` body part.
    private static func containsBody(of type: String, in message: Message) -> Bool {
        !ownBodies(of: type, in: message).isEmpty
            || message.embeddedMessagesWithParts.contains { containsBody(of: type, in: $0.message) }
    }

    /// The message's own plain text, then each message it carries under a
    /// plain-text header block, recursively. A carried message with no plain text
    /// at any depth contributes nothing, header included.
    private static func plainTextWithEmbeddedHeaders(_ message: Message) -> String {
        var text = ownBodyContent(of: "text/plain", in: message)
        for carried in message.embeddedMessagesWithParts {
            let nested = plainTextWithEmbeddedHeaders(carried.message)
            guard !nested.isEmpty else { continue }
            text += EmlMarker.embeddedHeadersPlainText(envelope: envelope(of: carried.message.header), filename: carried.part.filename)
            text += nested
        }
        return text
    }

    /// The body of a carried message's marker: its own HTML, then each message
    /// it carries under an HTML header block, recursively. A carried message with
    /// no HTML at any depth contributes nothing, header included; one that only
    /// carries HTML shows its own plain text first.
    private static func htmlWithEmbeddedHeaders(_ message: Message) -> String {
        // Each part can be a whole HTML document. Only their body contents go together: the block is stored by its first
        // `<body>` and last `</body>` (`extractBodyContent`), which would cut through the documents inside it.
        var html = ownBodies(of: "text/html", in: message).compactMap(\.textContent).filter { !$0.allSatisfy(\.isWhitespace) }
            .map(EmlMarker.extractBodyContent).joined()
        for carried in message.embeddedMessagesWithParts {
            let nested = htmlWithEmbeddedHeaders(carried.message)
            guard !nested.isEmpty else { continue }
            if html.isEmpty { html = EmailFilter.plainTextToHTML(ownBodyContent(of: "text/plain", in: message)) }
            html += EmlMarker.nestedEmailHtml(
                envelope: envelope(of: carried.message.header), filename: carried.part.filename, bodyHtml: nested)
        }
        return html
    }

    /// Given a part's section components and the list of all rfc822 section
    /// component paths in the message, return the nearest enclosing rfc822
    /// section as a dot-joined string (e.g. `"2"` or `"1.3"`), or `nil` if
    /// `partComponents` is at top level.
    ///
    /// "Nearest" = longest matching prefix, which matters for `.eml`-within-`.eml`:
    /// a part at `2.3.2` with rfc822s at `2` and `2.3` returns `"2.3"`.
    ///
    /// Prefix matching is component-wise (not string), so `[1, 2]` is NOT a
    /// prefix of `[1, 20]`.
    static func parentEmlSection(for partComponents: [Int], rfc822Sections: [[Int]]) -> String? {
        let enclosing = rfc822Sections
            .filter { rfcComp in
                partComponents.count > rfcComp.count
                    && Array(partComponents.prefix(rfcComp.count)) == rfcComp
            }
            .max(by: { $0.count < $1.count })
        return enclosing.map { $0.map(String.init).joined(separator: ".") }
    }
}
