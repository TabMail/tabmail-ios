/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// Every Exchange request whose decoded payload reaches `parseGraphMessage`.
///
/// The currently registered parser-route census. Each registered production
/// function carries one member's selection into URL construction and response
/// parsing. The enum and integration tests pin those current cases and their
/// convention; they cannot detect a new call site that bypasses the registry.
enum ExchangeGraphMessageRequest: CaseIterable, Hashable, Sendable {
    case fetchMessages
    case fetchMessage
    case fetchSingleBackfill
    case search
    case fetchMessageHeaders
    case fetchOlderMessages
    case fetchMessageDetails
    /// The Inbox's message delta (`ExchangeProviderChanges.swift`): its pages
    /// carry the header fields. Other folders' deltas select
    /// `GraphAPI.stateSelection` and never reach the parser.
    case readChanges

    /// The listings, the older-mail and catch-up reads (`fetchSingleBackfill`,
    /// which store the messages they read) and the change reader's message
    /// reads also expand Outlook's last verb, so a message replied to or
    /// forwarded on another device shows it (#890), and the threading ids, so
    /// a reply threads under the message it answers (#1559). The message delta
    /// (`readChanges`) cannot.
    var selection: GraphMessageSelection {
        switch self {
        case .search, .readChanges:
            GraphAPI.headerOnlySelection
        case .fetchMessages, .fetchMessageHeaders, .fetchOlderMessages:
            GraphAPI.headerOnlySelection.withExtendedProperties
        case .fetchSingleBackfill:
            GraphAPI.backfillSelection.withExtendedProperties
        case .fetchMessage:
            GraphAPI.fullSelection
        case .fetchMessageDetails:
            GraphAPI.metadataSelection.withExtendedProperties
        }
    }
}

/// Microsoft Graph API-based provider for Exchange/Outlook accounts.
/// Mirrors `GmailProvider` actor pattern — same `accessToken` closure, same retry logic.
/// Uses Microsoft Graph Mail REST API for all operations.
actor ExchangeProvider: EmailProvider {

    private let accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
    private let userEmail: String
    private let baseURL = "https://graph.microsoft.com/v1.0/me"

    /// Well-known folder IDs resolved during fetchFolders (used for archive/delete).
    /// The change reader also sets them from the stored folders' roles on every
    /// read (`ExchangeProviderChanges.swift`), so a process whose full sync skipped
    /// discovery still has them.
    var archiveFolderId: String?
    var deletedItemsFolderId: String?
    var inboxFolderId: String?

    /// Test-only session override. Production call sites omit; tests register
    /// `FakeHTTP` URLProtocol on this session to intercept Graph API calls.
    private let testSession: URLSession?

    /// Graph allows four concurrent requests per app and mailbox (#426). Every
    /// request this provider sends holds a slot of this mailbox's gate while on the
    /// wire; the mailbox's `ExchangeCalendarProvider` looks up the same one.
    private let mailboxGate: HTTPConcurrencyGate

    init(
        userEmail: String,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String,
        session: URLSession? = nil
    ) {
        self.userEmail = userEmail
        self.accessToken = accessToken
        self.testSession = session
        self.mailboxGate = GraphMailboxGates.gate(for: userEmail)
    }

    func connect() async throws {
        // Validate token by fetching profile
        let data = try await request(path: "")
        profileAddresses = (try? JSONDecoder().decode(MicrosoftUserInfo.self, from: data))?.addresses ?? []
    }

    private var profileAddresses: [String] = []
    func ownAddresses() -> [String] { profileAddresses }

    func disconnect() async throws {
        // No persistent connection — each request uses an ephemeral session.
    }

    // MARK: - Folders

    /// The sum of `totalItemCount` over the last complete folder list the full
    /// sync listed (`fetchFullSyncFolders`), held in memory only (no
    /// request of its own): the backfill progress denominator
    /// (`progressTotal`). Nil until a full sync adopted one.
    var lastFolderListMessageTotal: Int?

    func progressTotal(crawling: Bool) async -> ProgressTotal {
        lastFolderListMessageTotal.map(ProgressTotal.messages) ?? .notKnownYet
    }

    /// The complete tree, with its total stored before it is returned. The
    /// change read lists the tree through `fetchFolders`, which stores nothing.
    func fetchFullSyncFolders() async throws -> [FolderInfo] {
        let folders = try await fetchFolders()
        lastFolderListMessageTotal = folders.reduce(0) { $0 + $1.totalCount }
        return folders
    }

    func fetchFolders() async throws -> [FolderInfo] {
        // v1.0 mailFolder resource does NOT include wellKnownName property.
        // Resolve well-known folder IDs by addressing them by name (e.g., GET /mailFolders/inbox).
        let knownFolderSpecs: [(name: String, role: FolderRole)] = [
            ("inbox", .inbox),
            ("sentitems", .sent),
            ("drafts", .drafts),
            ("deleteditems", .trash),
            ("junkemail", .spam),
            ("archive", .archive),
        ]
        var knownFolderIds: [String: FolderRole] = [:]
        for (name, role) in knownFolderSpecs {
            do {
                let d = try await request(path: "/mailFolders/\(name)?$select=id,displayName")
                let f = try JSONDecoder().decode(GraphFolder.self, from: d)
                knownFolderIds[f.id] = role
                // Cache well-known folder IDs for actions
                switch name {
                case "archive": archiveFolderId = f.id
                case "deleteditems": deletedItemsFolderId = f.id
                case "inbox": inboxFolderId = f.id
                default: break
                }
            } catch {
                // Folder may not exist (e.g., some accounts lack an archive folder)
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] well-known folder '\(name)' not found: \(error)") }
            }
        }

        // `/mailFolders` lists only the root's children; every child is traversed
        // separately and every listing is read to its last `@odata.nextLink`.
        var seen = FolderTreeWalk()
        let folders = try await listFolderTree(
            firstPage: "/mailFolders?\(selectFolderFields)&\(topParam(100))&includeHiddenFolders=true",
            knownFolderIds: knownFolderIds,
            seen: &seen)

        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] fetchFolders returning \(folders.count) folders: \(folders.map { "\($0.name)(\($0.role))" })") }
        return folders
    }

    /// Every folder under one listing, at every depth, in listing order with each
    /// folder followed by its subtree. Graph's List mailFolders: "to return all
    /// mail folders in a mailbox, each child folder must be traversed
    /// separately", and a listing longer than its page carries `@odata.nextLink`
    /// until the last page. A mail search folder (`#microsoft.graph.mailSearchFolder`)
    /// is a saved query over messages filed in real folders, so it and anything
    /// under it are left out: listing it would show those messages twice. Hidden
    /// folders are real folders, so every listing asks for them
    /// (`includeHiddenFolders=true`, on child listings too).
    ///
    /// A folder listed twice, or a next-page link already followed, means the
    /// server's answer has a cycle: the whole listing throws
    /// `GraphFolderTreeCycle` rather than loop, and the stored folders stay as
    /// they were until a later sync lists the tree again.
    private func listFolderTree(
        firstPage: String, knownFolderIds: [String: FolderRole], seen: inout FolderTreeWalk
    ) async throws -> [FolderInfo] {
        var folders: [FolderInfo] = []
        var data = try await request(path: firstPage)
        while true {
            let response = try JSONDecoder().decode(GraphFolderListResponse.self, from: data)
            for folder in response.value where folder.odataType != Self.mailSearchFolderType {
                guard seen.folderIds.insert(folder.id).inserted else { throw GraphFolderTreeCycle() }
                let role = knownFolderIds[folder.id]
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] folder: \(folder.displayName) role=\(String(describing: role)) id=\(folder.id)") }
                folders.append(FolderInfo(
                    name: folder.displayName,
                    path: folder.id,
                    role: role ?? .custom,
                    unreadCount: folder.unreadItemCount ?? 0,
                    totalCount: folder.totalItemCount ?? 0
                ))
                if (folder.childFolderCount ?? 0) > 0 {
                    let encodedId = try Self.encodedGraphPathSegment(folder.id, context: "Graph parent folder id")
                    folders += try await listFolderTree(
                        firstPage: "/mailFolders/\(encodedId)/childFolders?\(selectFolderFields)&\(topParam(50))&includeHiddenFolders=true",
                        knownFolderIds: knownFolderIds,
                        seen: &seen)
                }
            }
            guard let next = response.nextLink else { return folders }
            guard seen.nextLinks.insert(next).inserted else { throw GraphFolderTreeCycle() }
            data = try await requestAbsolute(url: next)
        }
    }

    /// What one folder-tree listing has already read: every folder and every
    /// next-page link, across all depths.
    private struct FolderTreeWalk {
        var folderIds: Set<String> = []
        var nextLinks: Set<String> = []
    }

    /// The server listed a folder twice or sent a next-page link already followed.
    struct GraphFolderTreeCycle: Error {}

    static let mailSearchFolderType = "#microsoft.graph.mailSearchFolder"

    // MARK: - Messages

    func fetchMessages(folder: String, limit: Int, offset: Int) async throws -> [MessageHeaderInfo] {
        try await fetchMessagesWithObservedEpoch(folder: folder, limit: limit, offset: offset).messages
    }

    /// Graph has no UIDVALIDITY, so `observedEpoch` is nil forever (matching the
    /// `EmailProvider` default). This override exists for `coverage`: the page
    /// `response.value` is the only honest statement of what the SERVER covered,
    /// and `parseGraphMessage` returns nil for a record without
    /// `receivedDateTime`, so the returned array's count is a survivor count.
    /// See `FetchCoverage`.
    func fetchMessagesWithObservedEpoch(
        folder: String, limit: Int, offset: Int
    ) async throws -> (messages: [MessageHeaderInfo], observedEpoch: UInt32?, coverage: FetchCoverage) {
        let selection = ExchangeGraphMessageRequest.fetchMessages.selection
        let encodedFolder = try Self.encodedGraphPathSegment(folder, context: "Graph folder id")
        var path = "/mailFolders/\(encodedFolder)/messages?"
            + "\(selection.queryParameter)&\(topParam(limit))&\(orderByReceived)"
        if offset > 0 {
            path += "&$skip=\(offset)"
        }
        let data = try await request(path: path)
        let response = try JSONDecoder().decode(GraphMessageListResponse.self, from: data)
        let parsed = parseGraphPage(response.value, selection: selection)
        return (parsed.messages, nil, FetchCoverage(
            serverRecordCount: response.value.count,
            // `@odata.nextLink` is Graph's own "there is more"; a page shorter
            // than `$top` with no next link is the whole folder.
            spansEntireFolder: response.value.count < limit && response.odataNextLink == nil,
            unmaterialisedIds: parsed.unmaterialisedIds))
    }

    /// Split one Graph page into the records that materialised and the ids of the
    /// ones that did not. A record the parser refuses is still a message the
    /// server holds — its id must stay in the PRESENT set or the merge reads it
    /// as gone and deletes the local row. See `FetchCoverage`.
    private func parseGraphPage(
        _ page: [GraphMessage],
        selection: GraphMessageSelection
    ) -> (messages: [MessageHeaderInfo], unmaterialisedIds: Set<String>) {
        var messages: [MessageHeaderInfo] = []
        var unmaterialised = Set<String>()
        for raw in page {
            if let header = parseGraphMessage(raw, selection: selection) {
                messages.append(header)
            } else {
                unmaterialised.insert(raw.id)
            }
        }
        return (messages, unmaterialised)
    }

    func fetchMessage(id: String, folder: String) async throws -> FullMessageInfo {
        try await readMessage(id: id, forDraft: false)
    }

    /// `forDraft`: read the draft itself, not a render of it (#217). The copy
    /// replaces the local draft, so it must be complete and hold only the draft:
    /// - the body comes back as text (`Prefer: outlook.body-content-type`):
    ///   TabMail uploads drafts as text, and for a draft another app wrote in HTML
    ///   Exchange's own conversion keeps its line breaks;
    /// - EVERY attachment, inline images included, is carried as a file under its
    ///   own name, so the next save pairs it with the server's by that name and an
    ///   image whose name TabMail cannot store is refused like any file (#241);
    /// - an attached message stays an attachment: its text is never added to the
    ///   body (that is the render's `tm-eml-section` marker);
    /// - an attachment that is not a file (an item or reference attachment) has no
    ///   bytes to carry, so the read refuses with `DraftCopyUnsupportedAttachment`;
    /// - it also asks when the draft was last changed (`FullMessageInfo.draftSavedAt`): Outlook
    ///   edits a draft in place, and its `receivedDateTime` does not follow.
    private func readMessage(id: String, forDraft: Bool) async throws -> FullMessageInfo {
        let fields = ExchangeGraphMessageRequest.fetchMessage.selection
        let selection = forDraft ? fields.appending("lastModifiedDateTime") : fields
        let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
        let data = try await request(
            path: "/messages/\(encodedId)?\(selection.queryParameter)",
            extraHeaders: forDraft ? ["Prefer": "outlook.body-content-type=\"text\""] : [:])
        let msg = try JSONDecoder().decode(GraphMessage.self, from: data)

        guard let header = parseGraphMessage(
            msg, selection: selection, keepEmptySubject: forDraft, keepRecipientNames: forDraft) else {
            throw ProviderError.messageNotFound
        }

        var htmlBody: String? = msg.body?.contentType == "html" ? msg.body?.content : nil
        let textBody: String? = msg.body?.contentType == "text" ? msg.body?.content : nil

        // Always fetch attachments — Graph API's hasAttachments does NOT include
        // inline attachments (MS docs: "This property doesn't include inline attachments").
        // The /attachments endpoint returns both inline and regular attachments regardless
        // of hasAttachments. One extra HTTP call per message is negligible vs missing
        // inline images (CID refs), ICS calendar invites, or signature images.
        var attachments: [AttachmentInfo] = []
        var inlineImages: [InlineImage] = []
        // Metadata only: the bytes of a file are fetched when the user opens it,
        // and an inline image's once, below (`GraphAPI.attachmentMetadataQuery`).
        let listed = try await listAttachments(
            path: "/messages/\(encodedId)/attachments?\(GraphAPI.attachmentMetadataQuery)")
        let hasCidRefs = htmlBody?.range(of: "cid:", options: .caseInsensitive) != nil
        for att in listed {
            // Only a file attachment has bytes TabMail can carry (#241).
            if forDraft, !Self.isFileAttachment(att) { throw DraftCopyUnsupportedAttachment() }
            if !forDraft, hasCidRefs, inlineImages.count < SyncConfig.maxInlineImages,
               att.isInline == true, let ct = att.contentType, ct.lowercased().hasPrefix("image/") {
                // The body has a cid: reference, so this inline image is fetched:
                // its content id comes with its bytes, in one GET (the list cannot
                // carry the content id). It goes to the render when that GET
                // returns bytes and a content id; the render shows it where the
                // body references it and lists it otherwise (`InlineImage.file`).
                // Otherwise (the GET failed, or returned no bytes or no content
                // id) it is listed below like any file, as is an inline image that
                // is not fetched (no cid: in the body, or past the cap), so it is
                // never lost (#550).
                do {
                    let file = try await fetchFileAttachment(messageId: id, attachmentId: att.id)
                    let cid = (file.contentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cid.isEmpty {
                        // Listed under its name, as any file below is.
                        let listing = (att.name?.isEmpty == false ? att.name : nil).map {
                            AttachmentInfo(filename: $0, contentType: ct, section: att.id, size: att.size ?? 0, encoding: nil)
                        }
                        inlineImages.append(InlineImage(contentId: cid, contentType: ct, data: file.data, file: listing))
                        continue
                    }
                } catch {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to fetch inline image \(att.id), listing it as a file: \(error)") }
                }
            }

            if GraphParse.isAttachedItem(att.odataType) {
                // Nested email (.eml equivalent). Read its envelope and body, without
                // its files, and inline them as a `<div class="tm-eml-section">`
                // marker, so the main message render, search, AI and
                // `EmlAttachmentPreview` see it as on IMAP and Gmail. Its files are
                // listed when the user opens it (`fetchAttachedEmailAttachments`).
                do {
                    let (markerHtml, hasFiles) = try await fetchAttachedEmail(
                        messageId: id, itemAttachmentId: att.id, fallbackName: att.name
                    )
                    htmlBody = (htmlBody ?? "") + markerHtml
                    // Top-level itemAttachment chip still appears in the list
                    // (filtered by parentEmlSection == nil), same as IMAP/Gmail.
                    attachments.append(AttachmentInfo(
                        filename: GraphParse.attachedItemName(att.name),
                        contentType: GraphParse.attachedItemType(att.contentType),
                        section: att.id,
                        size: att.size ?? 0,
                        encoding: nil,
                        filesListedOnOpen: hasFiles
                    ))
                } catch {
                    // Fall back to surfacing the itemAttachment as an unexpandable chip.
                    // User won't be able to preview inline, but at least sees it exists.
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to expand itemAttachment \(att.id): \(error)") }
                    attachments.append(AttachmentInfo(
                        filename: GraphParse.attachedItemName(att.name),
                        contentType: GraphParse.attachedItemType(att.contentType),
                        section: att.id,
                        size: att.size ?? 0,
                        encoding: nil
                    ))
                }
                continue
            }

            // A signed email (`multipart/signed`): Exchange keeps its whole MIME as
            // one file, `smime.p7m` (measured, memory 147). It is read whole here,
            // as a file-uploaded `.eml` is, and its own files are listed in its
            // place at the top level, the signature left out (`EmlParsing.parse`),
            // so the list matches IMAP and Gmail; a tap resolves through the
            // compound section. Graph's body already holds the signed text. When
            // the bytes cannot be read or parsed it stays a plain file below.
            if !forDraft, Self.isSignedMessageFile(att) {
                do {
                    let raw = try await fetchAttachment(messageId: id, attachmentId: att.id)
                    if let parsed = EmlParsing.parse(rawBytes: raw) {
                        for meta in parsed.nested {
                            attachments.append(AttachmentInfo(
                                filename: meta.filename,
                                contentType: meta.contentType,
                                section: EmlParsing.nestedSection(parent: att.id, index: meta.index),
                                size: meta.size,
                                encoding: nil
                            ))
                        }
                        continue
                    }
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to parse signed message \(att.id), listing it as a file") }
                } catch {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to fetch signed message \(att.id), listing it as a file: \(error)") }
                }
            }

            let draftName = forDraft ? DraftReadConfig.unnamedAttachmentFilename : nil
            if let name = (att.name?.isEmpty == false ? att.name : draftName) {
                attachments.append(AttachmentInfo(
                    filename: name,
                    contentType: att.contentType ?? "application/octet-stream",
                    section: att.id,
                    size: att.size ?? 0,
                    encoding: nil
                ))

                // File-uploaded `.eml` (non-itemAttachment): download raw bytes
                // and parse in-process. Outlook Web uploads `.eml` as
                // `#microsoft.graph.fileAttachment` with a generic content-type,
                // so itemAttachment detection above misses it. Nested attachments
                // inside the .eml are surfaced with `parentEmlSection = att.id`;
                // their bytes resolve at tap time through `fetchAttachment`
                // compound-section handling.
                if !forDraft, EmlParsing.isEmlFilename(name) {
                    do {
                        let raw = try await fetchAttachment(messageId: id, attachmentId: att.id)
                        if let parsed = EmlParsing.parse(rawBytes: raw) {
                            let markerHtml = EmlMarker.build(
                                filename: name,
                                partSection: att.id,
                                envelope: parsed.envelope,
                                bodyHtml: parsed.bodyHtml
                            )
                            htmlBody = (htmlBody ?? "") + markerHtml
                            attachments += AttachmentInfo.files(of: parsed, section: att.id, encoding: nil)
                        } else {
                            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to parse \(name) as RFC 822 — rendering as plain attachment") }
                        }
                    } catch {
                        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to fetch bytes for \(name): \(error)") }
                    }
                }
            }
        }

        var info = FullMessageInfo(header: header, htmlBody: htmlBody, textBody: textBody, attachments: attachments, inlineImages: inlineImages)
        info.draftSavedAt = msg.lastModifiedDateTime.flatMap { Date.fromISO8601($0) }
        return info
    }

    /// Read an attached email (`#microsoft.graph.itemAttachment`) for its marker:
    /// its envelope and body, without its files, as `<div class="tm-eml-section">`
    /// marker HTML, and whether it has files (`hasAttachments`).
    ///
    /// The expansion selects the message's properties with a type cast
    /// (`attachedEmailEnvelopeExpand`): measured on a test mailbox, it returns
    /// them with no `attachments` and no bytes. Without the cast it is a 400
    /// (`subject` is not on `outlookItem`), and the plain expansion carries every
    /// file of the attached email with its bytes, so a read does not use it.
    /// `receivedDateTime` can be absent (it was, for a draft's attached email);
    /// the marker then has no date, as for an IMAP or Gmail attached email with
    /// no Date header.
    private func fetchAttachedEmail(
        messageId: String,
        itemAttachmentId: String,
        fallbackName: String?
    ) async throws -> (markerHtml: String, hasFiles: Bool) {
        let expanded = try await expandAttachedEmail(
            messageId: messageId, itemAttachmentId: itemAttachmentId,
            expand: Self.attachedEmailEnvelopeExpand, as: GraphItemAttachmentExpanded.self)
        let filename = GraphParse.attachedItemName(expanded.name ?? fallbackName)

        var envelope = EmlMarker.Envelope()
        var nestedBodyHtml = ""
        if let item = expanded.item {
            envelope.subject = item.subject
            envelope.from = Self.formatRecipient(item.from)
            envelope.date = item.receivedDateTime.flatMap { Date.fromISO8601($0) }
            envelope.to = (item.toRecipients ?? []).compactMap(Self.formatRecipient)
            envelope.cc = (item.ccRecipients ?? []).compactMap(Self.formatRecipient)

            if item.body?.contentType == "html", let content = item.body?.content {
                nestedBodyHtml = content
            } else if item.body?.contentType == "text", let content = item.body?.content {
                nestedBodyHtml = EmailFilter.plainTextToPagePart(content)
            }
        }

        let markerHtml = EmlMarker.build(
            filename: filename,
            partSection: itemAttachmentId,
            envelope: envelope,
            bodyHtml: nestedBodyHtml
        )
        return (markerHtml, expanded.item?.hasAttachments == true)
    }

    /// An attached email opened from its row. The attachment's own answer says which kind it is: a file comes with its
    /// bytes, an attached Outlook item without, and its text is read as `fetchMessage` reads it.
    func fetchAttachedEmail(messageId: String, section: String) async throws -> AttachedEmail? {
        let encodedMessageId = try Self.encodedGraphPathSegment(messageId, context: "Graph message id")
        let encodedAttachmentId = try Self.encodedGraphPathSegment(section, context: "Graph attachment id")
        let path = "/messages/\(encodedMessageId)/attachments/\(encodedAttachmentId)"
        let attachment = try JSONDecoder().decode(GraphAttachmentDetail.self, from: try await request(path: path))
        if let bytes = attachment.contentBytes.flatMap({ Data(base64Encoded: $0) }) { return .bytes(bytes) }
        guard GraphParse.isAttachedItem(attachment.odataType) else { throw ProviderError.messageNotFound }
        let (markerHtml, hasFiles) = try await fetchAttachedEmail(
            messageId: messageId, itemAttachmentId: section, fallbackName: attachment.name)
        return .marker(html: markerHtml, filesListedOnOpen: hasFiles)
    }

    /// The files of the attached email at `section`, listed when the user opens
    /// it. Graph has no other route to them: the attached email's own list
    /// (`.../microsoft.graph.itemattachment/item/attachments`) is a 400, and a
    /// nested `$expand` of its attachments is a 400 uncast and dropped from the
    /// answer cast (all measured). So they come from the plain expansion, which
    /// carries every file's bytes; the bytes are not kept.
    ///
    /// Each file's `section` is `"<outerAttId>\(Self.nestedSeparator)<innerAttId>"`,
    /// which `fetchAttachment` resolves, and its `parentEmlSection` is the
    /// attached email's id, so `EmlAttachmentPreview` lists it. Inline parts and
    /// files without a name are left out, as before. A list that Graph says
    /// continues (`attachments@odata.nextLink`) cannot be followed, the list's
    /// own route being a 400, so it THROWS rather than show part of it.
    func fetchAttachedEmailAttachments(messageId: String, section: String) async throws -> [AttachmentInfo] {
        let expanded = try await expandAttachedEmail(
            messageId: messageId, itemAttachmentId: section,
            expand: Self.attachedEmailPlainExpand, as: GraphAttachedEmailFiles.self)
        guard expanded.item?.attachmentsNextLink == nil else {
            throw ProviderError.invalidURL("Graph attached email attachments continue past one page")
        }
        return (expanded.item?.attachments ?? []).compactMap { file in
            guard file.isInline != true, let name = file.name, !name.isEmpty else { return nil }
            return AttachmentInfo(
                filename: name,
                contentType: file.contentType ?? "application/octet-stream",
                section: "\(section)\(Self.nestedSeparator)\(file.id)",
                size: file.size ?? 0,
                encoding: nil,
                parentEmlSection: section
            )
        }
    }

    /// GET `/messages/{id}/attachments/{itemAttachmentId}?$expand=<expand>`.
    private func expandAttachedEmail<T: Decodable>(
        messageId: String, itemAttachmentId: String, expand: String, as type: T.Type
    ) async throws -> T {
        let encodedMessageId = try Self.encodedGraphPathSegment(messageId, context: "Graph message id")
        let encodedAttachmentId = try Self.encodedGraphPathSegment(itemAttachmentId, context: "Graph attachment id")
        let path = "/messages/\(encodedMessageId)/attachments/\(encodedAttachmentId)?$expand=\(expand)"
        return try JSONDecoder().decode(T.self, from: try await request(path: path))
    }

    /// The plain expansion of an attached email: the item with every file and
    /// its bytes (attachment-get, Example 4; measured).
    static let attachedEmailPlainExpand = "microsoft.graph.itemattachment/item"

    /// The expansion a read uses: the attached email's envelope and body, cast
    /// to `microsoft.graph.message`, with no attachments and no bytes (measured).
    static let attachedEmailEnvelopeExpand = attachedEmailPlainExpand + "($select="
        + ["subject", "from", "toRecipients", "ccRecipients", "receivedDateTime", "body", "hasAttachments"]
            .map { "microsoft.graph.message/\($0)" }.joined(separator: ",")
        + ")"

    /// Separator between outer itemAttachment id and inner file attachment id in
    /// the `section` field, used only for Exchange nested-attachment downloads.
    static let nestedSeparator = "|"

    /// Format a Graph recipient as `"Name" <address>` (escaped, see
    /// `IMAPFetchMapping.mailboxText`) when both fields exist, or just
    /// `address` / `name` when only one is present.
    private static func formatRecipient(_ r: GraphRecipient?) -> String? {
        guard let email = r?.emailAddress else { return nil }
        switch (email.name, email.address) {
        case let (name?, address?) where !name.isEmpty && !address.isEmpty:
            return IMAPFetchMapping.mailboxText(name: name, address: address)
        case let (_, address?) where !address.isEmpty:
            return address
        case let (name?, _) where !name.isEmpty:
            return name
        default:
            return nil
        }
    }

    /// Combined header+body fetch for unified backfill. Adds `body` to existing header $select fields
    /// so one API call returns both header metadata and body content.
    /// Yields results as they complete — caller writes GRDB headers + FTS bodies while more fetches are in flight.
    ///
    /// The caller's `concurrency` is a ceiling: Graph allows four concurrent requests
    /// per mailbox, shared with sync, actions and sends, so the width is at most
    /// `GraphConfig.bodyFetchConcurrency` (ADR-IOS-103).
    func fetchBackfillBatch(ids: [String], concurrency: Int) async -> AsyncStream<BackfillResult> {
        let capturedIds = ids
        let capturedConcurrency = min(concurrency, GraphConfig.bodyFetchConcurrency)
        let provider = self
        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: BackfillResult.self) { group in
                    var active = 0
                    var idIterator = capturedIds.makeIterator()

                    while active < capturedConcurrency, let id = idIterator.next() {
                        group.addTask { await provider.fetchSingleBackfill(id: id) }
                        active += 1
                    }

                    for await result in group {
                        continuation.yield(result)
                        if let id = idIterator.next() {
                            group.addTask { await provider.fetchSingleBackfill(id: id) }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Fetch a single message's header + body in one API call.
    /// Uses header fields + body in a single $select.
    private func fetchSingleBackfill(id: String) async -> BackfillResult {
        do {
            let selection = ExchangeGraphMessageRequest.fetchSingleBackfill.selection
            let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
            let data = try await request(path: "/messages/\(encodedId)?\(selection.queryParameter)")
            let msg = try JSONDecoder().decode(GraphMessage.self, from: data)
            let header = parseGraphMessage(msg, selection: selection)
            let htmlBody = msg.body?.contentType == "html" ? msg.body?.content : nil
            let textBody = msg.body?.contentType == "text" ? msg.body?.content : nil
            return BackfillResult(id: id, header: header, htmlBody: htmlBody, textBody: textBody, error: nil)
        } catch {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Failed to fetch backfill \(id): \(error)") }
            return BackfillResult(id: id, header: nil, htmlBody: nil, textBody: nil, error: error)
        }
    }

    /// Streaming body-only fetch for FTS indexing.
    /// Yields results as they complete — caller can write FTS while more fetches are in flight.
    /// `concurrency` is a ceiling, at most `GraphConfig.bodyFetchConcurrency` (ADR-IOS-103).
    func fetchTextBodiesStream(ids: [String], concurrency: Int) async -> AsyncStream<TextBodyFetchResult> {
        let capturedIds = ids
        let capturedConcurrency = min(concurrency, GraphConfig.bodyFetchConcurrency)
        let provider = self
        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: TextBodyFetchResult.self) { group in
                    var active = 0
                    var idIterator = capturedIds.makeIterator()

                    while active < capturedConcurrency, let id = idIterator.next() {
                        group.addTask { await provider.fetchSingleTextBody(id: id) }
                        active += 1
                    }

                    for await result in group {
                        continuation.yield(result)
                        if let id = idIterator.next() {
                            group.addTask { await provider.fetchSingleTextBody(id: id) }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Fetch a single message's text body only (no header parse, no attachments, no inline images).
    private func fetchSingleTextBody(id: String) async -> TextBodyFetchResult {
        do {
            let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
            let data = try await request(path: "/messages/\(encodedId)?$select=id,body")
            let msg = try JSONDecoder().decode(GraphMessage.self, from: data)
            let htmlBody = msg.body?.contentType == "html" ? msg.body?.content : nil
            let textBody = msg.body?.contentType == "text" ? msg.body?.content : nil
            return TextBodyFetchResult(id: id, htmlBody: htmlBody, textBody: textBody, error: nil)
        } catch {
            return TextBodyFetchResult(id: id, htmlBody: nil, textBody: nil, error: error)
        }
    }

    func fetchTextBodies(ids: [String], folder: String) async throws -> [TextBodyFetchResult] {
        var results: [TextBodyFetchResult] = []
        // Graph's binding limit is four concurrent requests per mailbox (#426);
        // `mailboxGate` enforces it, and this width leaves room under it.
        let stream = await fetchTextBodiesStream(ids: ids, concurrency: GraphConfig.bodyFetchConcurrency)
        for await result in stream {
            results.append(result)
        }
        return results
    }

    func search(query: String, folder: String, after: Date?, before: Date?, from: String? = nil, to: String? = nil) async throws -> [MessageHeaderInfo] {
        let selection = ExchangeGraphMessageRequest.search.selection
        let queryParts = [selection.queryParameter, try Self.searchParameter(query), topParam(20)]

        // Scope to folder via Graph API mailFolders endpoint when folder ID is available
        let basePath: String
        if folder.isEmpty {
            basePath = "/messages"
        } else {
            let encodedFolder = try Self.encodedGraphPathSegment(folder, context: "Graph folder id")
            basePath = "/mailFolders/\(encodedFolder)/messages"
        }
        let data = try await request(path: "\(basePath)?\(queryParts.joined(separator: "&"))")
        let response = try JSONDecoder().decode(GraphMessageListResponse.self, from: data)
        var results = response.value.compactMap { parseGraphMessage($0, selection: selection) }

        // Client-side date filtering since Graph $search doesn't support $filter
        if let after {
            results = results.filter { $0.date >= after }
        }
        if let before {
            results = results.filter { $0.date <= before }
        }

        return results
    }

    // MARK: - Actions

    /// THE PER-MEMBER BOUNDARY for every Graph setter, and it settles EXACTLY ONE
    /// MEMBER PER ATTEMPT.
    ///
    /// Graph's `PATCH /messages/{id}` addresses ONE message per request, so this
    /// is where a not-found answer can be attributed to a member; see the
    /// identical reasoning on `GmailProvider.modifyEachMessage`, including why
    /// only a structural, member-addressed not-found is absorbed, why a time
    /// budget cannot bound the request it is about to start (`MIS-IOS-022`), and
    /// why an N-member operation converging in N attempts is the accepted cost.
    private func patchEachMessage(ids: [String], body: [String: Any]) async throws {
        guard let id = ids.first else { return }
        var absent: [String] = []
        do {
            try await patchMessage(id: id, body: body)
        } catch {
            guard ProviderMemberAbsence.isAuthoritative(error) else { throw error }
            absent.append(id)
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[Exchange] patchMessage \(id): the server reports THIS message gone — the member is dispositioned and the operation narrows to the members still owed")
            }
        }
        if !absent.isEmpty || ids.count != 1 {
            throw ProviderMembersDispositioned(
                dispositionedMemberIds: [id], absentMemberIds: absent)
        }
    }

    func performMessageAction(_ action: ProviderMessageAction, at source: ProviderMessageSource) async throws -> ProviderActionOutcome {
        do {
            switch action {
            case .move(let destination):
                return ProviderActionOutcome(move: try await moveProvingDestinations(ids: source.memberIds, from: source.folderPath, to: destination))
            case .read(let read):
                if read {
                    try await markRead(ids: source.memberIds, folder: source.folderPath)
                } else {
                    try await markUnread(ids: source.memberIds, folder: source.folderPath)
                }
            case .flagged(let flagged):
                try await markFlagged(ids: source.memberIds, flagged: flagged, folder: source.folderPath)
            case .replied(let all, let at):
                try await patchEachMessage(
                    ids: source.memberIds,
                    body: Self.lastVerbPatchBody(
                        verb: all ? GraphAPI.lastVerbReplyToAll : GraphAPI.lastVerbReplyToSender, at: at))
            case .forwarded(let at):
                try await patchEachMessage(
                    ids: source.memberIds,
                    body: Self.lastVerbPatchBody(verb: GraphAPI.lastVerbForward, at: at))
            case .userLabel(let id, let add):
                if let member = source.memberIds.first {
                    try await setUserLabel(messageId: member, category: id, add: add)
                }
                return ProviderActionOutcome(dispositionedMemberIds: Array(source.memberIds.prefix(1)))
            }
            return ProviderActionOutcome(dispositionedMemberIds: source.memberIds)
        } catch let disposition as ProviderMembersDispositioned {
            return ProviderActionOutcome(disposition: disposition)
        }
    }

    /// Writes MS-OXOMSG `PidTagLastVerbExecuted` (`GraphAPI.lastVerbPropertyId`,
    /// codes `GraphAPI.lastVerbReplyToSender` / `ReplyToAll` / `Forward`) and its
    /// time (`GraphAPI.lastVerbTimePropertyId`), plus the list-row icon
    /// `PidTagIconIndex` (`GraphAPI.iconIndexPropertyId`: replied mail for a
    /// reply or reply all, forwarded mail for a forward), on the ORIGINAL. Outlook shows the
    /// reply / reply-all / forward arrow and "You replied on ..." from these, and
    /// Outlook's own clients write them when they reply or forward.
    /// `POST /sendMail` never touches the original (live check, #890 row 4), so
    /// the app writes them itself after the send completed (#915). Both values are
    /// absolute, so re-sending the same PATCH on a retry leaves the server unchanged.
    static func lastVerbPatchBody(verb: Int, at: Date) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        let icon = verb == GraphAPI.lastVerbForward
            ? GraphAPI.iconIndexForwardedMail : GraphAPI.iconIndexRepliedMail
        return ["singleValueExtendedProperties": [
            ["id": GraphAPI.lastVerbPropertyId, "value": String(verb)],
            ["id": GraphAPI.lastVerbTimePropertyId, "value": formatter.string(from: at)],
            ["id": GraphAPI.iconIndexPropertyId, "value": String(icon)],
        ]]
    }

    func markRead(ids: [String], folder: String) async throws {
        try await patchEachMessage(ids: ids, body: ["isRead": true])
    }

    func markUnread(ids: [String], folder: String) async throws {
        try await patchEachMessage(ids: ids, body: ["isRead": false])
    }

    func markFlagged(ids: [String], flagged: Bool, folder: String) async throws {
        let flagBody: [String: Any] = ["flag": ["flagStatus": flagged ? "flagged" : "notFlagged"]]
        try await patchEachMessage(ids: ids, body: flagBody)
    }

    /// `EmailProvider` conformance. The protocol returns `Void`, so it has no
    /// channel for the destination addresses Graph hands back — this wrapper
    /// therefore discards them **because its caller asked for a shape that
    /// cannot carry them**, which is not the same thing as the discard
    /// `IOS-GRAPH-002` was about (a `_ =` on the only path that had them).
    /// `performMessageAction` calls `moveProvingDestinations` directly and
    /// carries its destination proof across the ordinary action boundary.
    ///
    /// 🚨 SILENCE HERE WOULD MEAN "ALL N MOVED", AND ITS DELEGATE SETTLES ONE.
    /// `moveProvingDestinations` addresses `ids.first` and returns a ONE-member
    /// outcome (`MIS-IOS-022` — an attempt may commit to exactly one request, so
    /// nothing a cancellation can destroy is ever larger than one member). A
    /// bare `_ =` on that outcome would hand the `Void` contract's "every member
    /// moved" back to a caller for a batch of which one member moved, retiring
    /// N − 1 user intentions on an absence of evidence. That is unreachable
    /// through the ordinary action API — its move arm calls
    /// `moveProvingDestinations` and returns its complete outcome directly —
    /// but unreachability is a property of the CALLER, not of this contract, and
    /// this is the shape `MIS-IOS-023`'s second instance names. Reporting it
    /// makes the trap impossible instead of merely unsprung.
    ///
    /// The report is `GmailProvider.modifyEachMessage`'s, member for member:
    /// throw whenever the outcome is not "this whole request, all mutated", so a
    /// settled-but-absent single member is reported too rather than passing as
    /// silence. The ordinary action adapter normalizes the same carrier into
    /// an explicit outcome; independent callers of this Void convenience API
    /// must likewise account for the members it leaves unresolved.
    ///
    /// ⚠️ `confirmedGoneIds` IS THE LOAD-BEARING HALF OF THE CONDITION, and a
    /// `provenIds`-only comparison structurally cannot see the case it exists
    /// for. The two lists OVERLAP by design on the gone branch, which returns
    /// `MoveOutcome(provenIds: [id], provenDestinations: [], confirmedGoneIds:
    /// [id])`: `provenIds` answers *"is this member settled — is there anything
    /// left to do?"* and `confirmedGoneIds` answers *"is it still there?"*. So
    /// for a SINGLE-member request whose member Graph reported gone,
    /// `provenIds == ids` holds and `provenIds != ids` alone is false — the
    /// conformance would return silently and the `Void` contract would read the
    /// server's authoritative "gone" as "moved". Do not simplify this back to
    /// one comparison.
    ///
    /// ⚠️ NO DESTINATION EVIDENCE SURVIVES THIS PATH, by construction: the
    /// chokepoint's conversion sets `provenDestinations` empty, which is exactly
    /// why the queue calls `moveProvingDestinations` directly. Nothing is
    /// re-keyed to an address no server named, and the local row keeps the
    /// address it had until a sync corrects it.
    func move(ids: [String], from source: String, to destination: String) async throws {
        let outcome = try await moveProvingDestinations(
            ids: ids, from: source, to: destination)
        if !outcome.confirmedGoneIds.isEmpty || outcome.provenIds != ids {
            throw ProviderMembersDispositioned(
                dispositionedMemberIds: outcome.provenIds,
                absentMemberIds: outcome.confirmedGoneIds)
        }
    }

    /// Move each member and RE-LEARN the address the move gave it.
    ///
    /// 🚨 **THE ADDRESS PROBLEM in the Graph id space** (`IOS-GRAPH-002`,
    /// `MIS-IOS-003` instance 5). Graph ids are not stable across a folder move
    /// — `POST /messages/{id}/move` answers with the moved message carrying its
    /// **new `id`**, and this app sends no `Prefer: IdType="ImmutableId"`
    /// anywhere, so the default mutable scheme is what every Outlook account
    /// runs on. That response was bound to `_`, nothing re-learned the id, and
    /// the user's NEXT gesture on the same message named an address the app
    /// itself had invalidated. Graph answered `404 ErrorItemNotFound` — a
    /// truthful answer to *"is there a message with this id?"*, which is NOT
    /// the question *"is the queued operation already done?"* — and the drain
    /// read it as exit 2 and deleted the `PendingOperation`. Re-learning the id
    /// here is what makes that impossible; it is the same closure
    /// `59423bb7d` applied to IMAP's `COPYUID`, in the second address space
    /// where the identical sentence was true.
    ///
    /// **AUTHORITY.** The id comes from the server's own answer to the mutation
    /// THIS call issued, so it is attempt-correlated by construction — no
    /// rfc822 Message-ID is consulted and no `SEARCH` result is promoted to a
    /// mutation target (ADR-IOS-068 / D4). Pairing needs no guard here at all:
    /// Graph's `/move` is one message per request, so a response cannot be
    /// mis-zipped against a sibling the way a positionally-paired `COPYUID` can
    /// (`copyProvenDestinations`' `isStrictlyAscending` refusal). That IMAP
    /// guard has no Graph analogue because it has no Graph hazard, which is
    /// stated rather than silently omitted.
    ///
    /// **NO EPOCH IS INVENTED.** `destinationUidValidity` is `nil` — Graph has
    /// no UIDVALIDITY space — and `MessageHeaderRekey.finishMove`'s G2 leaves
    /// the row's stamp unread for it. A fabricated stamp would be a *positive*
    /// disagreement with the folder's own `nil`, which
    /// `roleMoveRejectDispositions` treats as `.terminalStale`: the mirror
    /// image of the bug this closes.
    ///
    /// **ONE MEMBER PER ATTEMPT, AND THE PROVEN MEMBER IS RETURNED.** A member
    /// that moved has ALREADY had its id churned, so an attempt that went on to a
    /// second member and was then cancelled by
    /// `withTimeout(SyncConfig.pendingOperationTimeoutSeconds)` would discard the
    /// address the wire had just handed back — `withTimeout` resumes the drain
    /// with `TimeoutError` FIRST and cancels the operation task second — and
    /// leave exactly the state this method exists to prevent, on every retry,
    /// forever. Returning after ONE member routes the outcome through
    /// `AccountManager.retirePartiallyCompletedOp`, which retires and re-keys that
    /// member and leaves the remainder durably queued under the SAME row.
    ///
    /// A margin measured in ELAPSED TIME cannot substitute for this: a
    /// between-member check bounds what has already been spent and says nothing
    /// about the duration of the request it is about to start, so members that
    /// each fit the operation deadline can still straddle it two at a time
    /// (`MIS-IOS-022`). An N-member move therefore converges in N attempts; that
    /// cost is accepted, and batching must not be reintroduced to recover it.
    func moveProvingDestinations(
        ids: [String], from source: String, to destination: String
    ) async throws -> MoveOutcome {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[MoveTrace] ExchangeProvider.move — ids=\(ids) to=\(destination)")
        }
        guard let id = ids.first else {
            return MoveOutcome(provenIds: [], provenDestinations: [], confirmedGoneIds: [])
        }
        // Legacy-label decay (ADR-IOS-036): on inbox-exit, strip residual
        // tm_* Graph categories so pre-ADR pollution fades naturally as
        // the user triages. Best-effort — a strip failure must NOT
        // block the move.
        if source == inboxFolderId {
            do {
                try await stripLegacyCategories(id: id)
            } catch {
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Legacy tm_* strip failed for \(id) (continuing): \(error)") }
            }
        }
        // 🚨 THE PER-MEMBER BOUNDARY, and it is what lets a batch whose
        // FIRST member is gone still move the rest. Before it, an absent
        // member threw with nothing proven, the whole attempt was
        // rethrown, and the drain split the row into one operation per
        // member purely to find out which one it was. Graph addressed
        // THIS id and answered that it is gone, so the member is
        // dispositioned — nothing left to move — and it is recorded
        // separately so its local header can be retired too.
        //
        // ⚠ NO WIDER THAN THE CLASSIFICATION THIS TREE ALREADY RETIRED
        // ON: `ProviderMemberAbsence` matches a structural 404 or
        // `ProviderError.messageNotFound` on this exact addressed request
        // and nothing else — the same set `isMessageNotFoundError` has
        // always required before the drain could retire an op. A bare 410
        // is NOT in it (see that enum's doc comment), so no status becomes
        // retirable that was not already.
        // `IOS-GRAPH-002` records that a Graph 404 can also mean "the id
        // churned on a move we performed" — that world state is closed by
        // ADR-IOS-081's retirement-time re-addressing, and this arm does
        // not reopen it.
        let movedId: String?
        do {
            movedId = try await moveMessage(id: id, destinationId: destination)
        } catch {
            guard ProviderMemberAbsence.isAuthoritative(error) else { throw error }
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[MoveTrace] ExchangeProvider.move — \(id) is gone on the server; the member is dispositioned and the members behind it stay owed")
            }
            return MoveOutcome(
                provenIds: [id], provenDestinations: [], confirmedGoneIds: [id])
        }
        // ⚑ THE ASYMMETRY IS DELIBERATE, AND IT ANSWERS TWO DIFFERENT
        // QUESTIONS. `provenIds` answers *"did the work happen?"*;
        // `provenDestinations` answers *"where did it land?"*. A 2xx
        // settles the first on its own — `moveMessage` throws on any
        // non-2xx, so reaching this line means Graph performed the move
        // — while only a decodable `id` settles the second.
        //
        // So the member is proven UNCONDITIONALLY by decision, not by
        // oversight: the op retires on exit 1 (provider success), which
        // is the truth. WITHHOLDING it would be the mirror image of the
        // bug this method exists to close — the member would stay
        // queued, its retry would re-address the OLD id that Graph has
        // just invalidated, and that retry 404s into the
        // `isMessageNotFoundError` arm which DELETES the
        // `PendingOperation`. Fail-closed here does not preserve the
        // intention; it launders a completed operation into a silent
        // drop (or, if the classification were also changed, into the
        // lane wedge `IOS-GRAPH-002`'s brief names as MIRROR-IMAGE TRAP
        // 1 — the re-key is what makes a retry TERMINATE).
        //
        // The unnamed destination is WITHHELD EVIDENCE, not a fallback
        // (repo rule 4): nothing is substituted or guessed, the row
        // keeps its old address, and sync repairs it — byte-for-byte
        // the shape the IMAP arm takes when a server furnishes no
        // `COPYUID`. Graph's documented contract for `/move` returns the
        // moved resource, so this arm is not reachable through it at
        // all; it exists because a decode is not a promise.
        var provenDestinations: [ProvenDestinationAddress] = []
        if let movedId {
            provenDestinations.append(ProvenDestinationAddress(
                sourceProviderId: id,
                destinationProviderId: movedId,
                destinationUidValidity: nil))
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[MoveTrace] ExchangeProvider.move — completed for \(id)")
        }
        return MoveOutcome(
            provenIds: [id], provenDestinations: provenDestinations, confirmedGoneIds: [])
    }

    /// Remove any residual `tm_*` categories from a message. PATCH replaces
    /// the categories array in Graph, so we read-filter-write to preserve
    /// user-created categories. Skips the PATCH if no tm_* entries exist.
    private func stripLegacyCategories(id: String) async throws {
        try await mutateCategories(id: id) { existing in
            existing.filter { !Self.isLegacyActionTagCategory($0) }
        }
    }

    /// The ONE `tm_*` predicate over Graph categories, with two consumers that
    /// must never disagree: `stripLegacyCategories`, which DELETES these from
    /// the server, and `parseGraphMessage`, which must never surface as a user
    /// label something the other one erases. Action tags are local-only
    /// (ADR-IOS-036); a `tm_*` category on the server is pre-ADR pollution.
    ///
    /// Case-INsensitive, as the strip has always been — `tm_` is a reserved
    /// namespace, not a literal string, and `UserLabelStore.shouldExcludeLabel`
    /// lowercases before testing the same prefix.
    static func isLegacyActionTagCategory(_ category: String) -> Bool {
        category.lowercased().hasPrefix("tm_")
    }

    /// Read-filter-write on one message's `categories` — the ONLY shape a Graph
    /// category mutation may take in this file.
    ///
    /// 🚨 **Graph's PATCH REPLACES the entire `categories` array.** A blind write
    /// would silently clobber every category set by Outlook desktop, Outlook web
    /// or a server-side rule, so `transform` is handed the server's CURRENT
    /// array and its result is written back whole. The PATCH is skipped outright
    /// when the transform changes nothing, so a redundant add/remove costs one
    /// GET and no mutation.
    ///
    /// **ACCEPTED, PRE-EXISTING RACE — do not build a mechanism for it.** This is
    /// a read-modify-write, so a category another client adds between the GET and
    /// the PATCH is lost. `stripLegacyCategories` has had exactly this race since
    /// it shipped; the recovery is one ordinary sync pass, which re-reads the
    /// server's array wholesale. Graph exposes no ETag precondition on the
    /// `categories` property that would close it without a new failure mode.
    private func mutateCategories(
        id: String, transform: ([String]) -> [String]
    ) async throws {
        let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
        let data = try await request(path: "/messages/\(encodedId)?$select=categories")
        let msg = try JSONDecoder().decode(GraphMessage.self, from: data)
        let existing = msg.categories ?? []
        let updated = transform(existing)
        guard updated != existing else { return }
        try await patchMessage(id: id, body: ["categories": updated])
    }

    /// Add or remove a user label on one message. **On Graph a user label IS a
    /// message `category`** — there is no separate label resource to create, so
    /// unlike Gmail this needs no catalog round-trip: PATCHing a name onto a
    /// message is what makes it exist there.
    ///
    /// `category` is the BARE provider value (`UserLabel.providerLabelId`), which
    /// for Outlook is the category's display name VERBATIM — never
    /// `UserLabel.id`, the account-prefixed surrogate, which would write a wrong
    /// category name onto the user's real message.
    ///
    /// Mirrors `IMAPProvider.setUserLabel(messageId:keyword:add:folder:…)`, minus
    /// the folder and the admitted epoch: a Graph id is a provider-stable
    /// resource id that addresses the message directly, not a UID inside a
    /// mailbox's numbering space, so there is no epoch to prove and no folder to
    /// select. That is Gmail's situation, not IMAP's.
    ///
    /// **No master-category registration, and no OAuth scope for one.** Writing
    /// `/me/outlook/masterCategories` needs `MailboxSettings.ReadWrite`, which
    /// the app does not request; adding it would force every existing Outlook
    /// user through re-consent. A category TabMail creates therefore may render
    /// without an assigned colour in Outlook until the user adds it to their
    /// master list — the same "registered nowhere" position an IMAP keyword is
    /// in, fixed by one ordinary user gesture.
    ///
    /// `tm_*` cannot arrive here: `UserLabelStore.isReservedName` refuses that
    /// prefix at the only creation site (`UserLabelMenuView.createAndApply`), and
    /// the read path filters it back out. Refusing at creation is deliberate —
    /// writing one would put a category on the server that
    /// `stripLegacyCategories` later silently deletes.
    func setUserLabel(messageId: String, category: String, add: Bool) async throws {
        try await mutateCategories(id: messageId) { existing in
            if add {
                return existing.contains(category) ? existing : existing + [category]
            }
            return existing.filter { $0 != category }
        }
    }

    // MARK: - Sending

    /// A message without files goes in one `sendMail`. Graph accepts a file inline
    /// there only under 3 MB and wants an upload session for 3-150 MB, choosing
    /// per file (Graph: "Attach large files to Outlook messages"), so a message
    /// with files is created as a draft, given each file the way a draft save adds
    /// it, then sent (`POST /messages/{id}/send`) (#422). Any failure tries once to
    /// remove that draft and rethrows the original error, so the Outbox classifies it
    /// as before and a retry normally leaves no copy in Drafts; a refused cleanup, a
    /// lost create answer or an app kill can leave one (`IOS-DRAFT-026`). If the send
    /// was accepted (Graph submits it asynchronously) and only its answer was lost,
    /// the delete finds nothing (a moved item gets a new id) or moves the leftover to
    /// Deleted Items; `lookInSent` then tells whether the message went out (#2169).
    /// Nothing is deleted after an accepted send.
    /// Both routes ask Graph to give the message the draft's Message-ID, which the
    /// optimistic Sent row is keyed by (`buildGraphSendPayload(draft:sending:)`).
    /// Neither answer names the Sent Items copy (`sendMail` and `send` answer
    /// 202 with no body, and a sent draft gets a new id when it moves), so this
    /// returns `nil` and the copy is matched by that Message-ID.
    @discardableResult
    func send(draft: DraftMessage) async throws -> SentCopyIdentity? {
        try await AuthedHTTP.$sendsEmail.withValue(true) { try await sendRequests(draft) }
        return nil
    }

    private func sendRequests(_ draft: DraftMessage) async throws {
        guard !draft.attachments.isEmpty else {
            let message = buildGraphSendPayload(draft: draft, sending: true)
            let jsonData = try JSONSerialization.data(withJSONObject: ["message": message])
            let _ = try await request(path: "/sendMail", method: "POST", body: jsonData, reportsLostAnswer: true)
            return
        }
        _ = try await createDraftWithAttachments(draft, sending: true)
    }

    /// Searches the whole mailbox: Graph answers a send once the message is saved, and moves it to Sent Items
    /// later. A copy that is still a draft was not sent (a failed `send` moves it to Deleted Items). Reads page after
    /// page, also past an empty one: "missing" sends the email again. A list without an end throws, which sends nothing.
    func lookInSent(messageId: String, sentFolderPath: String, queuedAt: Date) async throws -> SentCopyLook {
        guard let wanted = IMAPProvider.threadingMessageIDs([messageId]).first else { return .missing }
        var components = URLComponents()
        components.setQuery([
            URLQueryItem(name: "$filter", value: "internetMessageId eq '\(wanted.replacingOccurrences(of: "'", with: "''"))'"),
            URLQueryItem(name: "$select", value: "isDraft"),
            URLQueryItem(name: "$top", value: String(GraphAPI.sentLookPageSize)),
        ])
        let query = components.percentEncodedQuery ?? ""
        var page = try JSONDecoder().decode(GraphSentLook.self, from: await request(path: "/messages?\(query)"))
        var pages = 1
        while !page.value.contains(where: { !$0.isDraft }) {
            guard let link = page.odataNextLink else { return .missing }
            guard pages < GraphAPI.maxSentLookPages else { throw GraphSentLookIncomplete() }
            page = try JSONDecoder().decode(GraphSentLook.self, from: await requestAbsolute(url: link))
            pages += 1
        }
        return .found(nil)
    }

    private struct GraphSentLook: Decodable {
        struct Copy: Decodable { let isDraft: Bool }
        let value: [Copy]
        let odataNextLink: String?

        enum CodingKeys: String, CodingKey {
            case value
            case odataNextLink = "@odata.nextLink"
        }
    }

    /// The copies of a sent email did not end within `GraphAPI.maxSentLookPages` pages.
    struct GraphSentLookIncomplete: Error {}

    /// Exchange/Graph API auto-saves sent messages to Sent Items — no explicit append needed.
    func appendToSentFolder(draft: DraftMessage, sentFolderPath: String?, messageId: String) async throws -> Bool {
        return true
    }

    // MARK: - Drafts

    nonisolated var draftUploadOutlivesQueueWait: Bool { true }

    func saveDraft(
        _ draft: DraftMessage,
        existingIdentity: DraftDeleteIdentity?,
        draftsFolderPath: String
    ) async throws -> DraftSaveOutcome {
        let existingDraftId: String?
        switch existingIdentity {
        case .outlook(let graphId): existingDraftId = graphId
        case nil: existingDraftId = nil
        default:
            throw ProviderError.actionIdentityResolutionFailed(
                "ExchangeProvider received a non-Outlook prior draft identity")
        }
        var messageDraft = draft
        messageDraft.attachments = []
        let message = buildGraphSendPayload(draft: messageDraft, sending: false)

        if let existingId = existingDraftId {
            // Update the existing draft. Graph's message PATCH cannot change
            // attachments (they are not an updatable property), so the PATCH goes
            // without them and the attachments are replaced through the message's
            // attachments collection. The server copy then holds exactly this draft,
            // so reopening it, which loads the server copy, never drops a file added
            // here (#217).
            let jsonData = try JSONSerialization.data(withJSONObject: message)
            let encodedExistingId = try Self.encodedGraphPathSegment(
                existingId, context: "Graph draft message id"
            )
            let graphId = try await AuthedHTTP.$sendsEmail.withValue(true) {
                let response = try await request(path: "/messages/\(encodedExistingId)", method: "PATCH", body: jsonData)
                let graphId = (try? JSONSerialization.jsonObject(with: response) as? [String: Any])?["id"] as? String
                    ?? existingId
                try await replaceDraftAttachments(graphId: graphId, with: draft.attachments)
                return graphId
            }
            return .created(.outlook(graphId: graphId))
        } else {
            let graphId = try await AuthedHTTP.$sendsEmail.withValue(true) {
                try await createDraftWithAttachments(draft, sending: false)
            }
            return .created(.outlook(graphId: graphId))
        }
    }

    /// The new copies whose files, or whose send, are still on their way (#2317). Shared by every provider of the
    /// mailbox in this process, like `GraphMailboxGates`: an account can have a second one, and the draft is opened
    /// through either.
    private static let copiesBeingFilled = Mutex<Set<String>>([])

    private func fillingKey(_ graphId: String) -> String { userEmail.lowercased() + "\n" + graphId }

    /// Create a new draft holding `draft` and every one of its files; returns its
    /// Graph id. Used by a first draft save and by a send with files (#422);
    /// `sending` is true only for the send, which also goes out here, so that the
    /// copy counts as being filled until it is sent.
    private func createDraftWithAttachments(_ draft: DraftMessage, sending: Bool) async throws -> String {
        // Create the message first, then add each file through the same
        // size-aware path as an update (#237). Sending them in this POST
        // would reject a large file before an upload session can be made.
        var messageDraft = draft
        messageDraft.attachments = []
        let jsonData = try JSONSerialization.data(
            withJSONObject: buildGraphSendPayload(draft: messageDraft, sending: sending))
        let response = try await request(path: "/mailFolders/drafts/messages", method: "POST", body: jsonData)
        guard let dict = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let msgId = dict["id"] as? String else {
            throw NSError(domain: "ExchangeProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "No message ID in draft response"])
        }
        let filling = fillingKey(msgId)
        Self.copiesBeingFilled.withLock { _ = $0.insert(filling) }
        defer { Self.copiesBeingFilled.withLock { _ = $0.remove(filling) } }
        do {
            if !draft.attachments.isEmpty {
                try await replaceDraftAttachments(graphId: msgId, with: draft.attachments)
            }
            if sending {
                let encodedId = try Self.encodedGraphPathSegment(msgId, context: "Graph draft message id")
                _ = try await request(path: "/messages/\(encodedId)/send", method: "POST", reportsLostAnswer: true)
            }
        } catch {
            // The local draft (or Outbox row) still owns every byte and the
            // throw keeps it queued. Remove only this attempt's incomplete server
            // copy so the retry normally creates one complete draft. If cleanup
            // also fails, sync can surface that copy for ordinary deletion;
            // preserve the original error for the queue's retry classifier.
            try? await deleteDraft(identity: .outlook(graphId: msgId))
            throw error
        }
        return msgId
    }

    /// A sent or deleted draft leaves its id behind: 404 with the code for a missing item. Any other failure, also a
    /// 404 about the whole mailbox, says nothing about the draft, so it throws.
    func draftOnServer(identity: DraftDeleteIdentity) async throws -> DraftOnServer {
        guard case .outlook(let graphId) = identity else {
            throw ProviderError.actionIdentityResolutionFailed("ExchangeProvider received a non-Outlook draft identity")
        }
        let encodedId = try Self.encodedGraphPathSegment(graphId, context: "Graph draft message id")
        let probe = try await authedHTTP.requestAllowing404(url: baseURL + "/messages/\(encodedId)?$select=id")
        if probe.data != nil { return .held(containedMessageId: nil) }
        guard GraphAPI.errorCodes(probe.errorBody).contains(GraphAPI.itemNotFoundErrorCode) else {
            throw ProviderError.actionIdentityResolutionFailed("no answer about the draft: HTTP \(probe.statusCode)")
        }
        return .gone
    }

    /// #217: the draft's current copy, or nil when the mailbox no longer has it (`draftOnServer`). Throws while this
    /// app still fills the copy (#2317): opened without its files, it would become a second draft of the same copy,
    /// whose next save deletes them there.
    func fetchDraftCopy(identity: DraftDeleteIdentity) async throws -> FullMessageInfo? {
        guard case .outlook(let graphId) = identity else {
            throw ProviderError.actionIdentityResolutionFailed("ExchangeProvider received a non-Outlook draft identity")
        }
        let copy = fillingKey(graphId)
        guard !Self.copiesBeingFilled.withLock({ $0.contains(copy) }) else {
            throw ProviderError.actionIdentityResolutionFailed("the draft's files are still being uploaded")
        }
        guard try await draftOnServer(identity: identity) != .gone else { return nil }
        return try await readMessage(id: graphId, forDraft: true)
    }

    /// Make the server draft's attachments match the local ones BY FILE NAME, never
    /// deleting before adding (#217; owner ruling 2026-10-21):
    /// 1. list the server's attachments;
    /// 2. add each local file the server has no same-named copy of (a file of
    ///    `ExchangeDraftConfig.singlePostAttachmentLimitBytes` or more through an
    ///    upload session, as Graph documents for 3-150 MB);
    /// 3. only then delete each server attachment the local draft no longer has.
    /// A same-named file is left alone, so an unchanged file (one too large for a
    /// single POST included) is never sent again. Accepted cost (#236, P4):
    /// replacing a file in TabMail with a different one of the SAME name leaves the
    /// old one on the server. A failure throws before any delete, so the server
    /// never loses a file the draft still has; the retried save lists again and adds
    /// only what is still missing, so a failing add never multiplies copies.
    /// Only a server attachment the draft read could have carried (a file
    /// attachment whose name `AttachmentFilename` accepts) is paired or deleted;
    /// any other one is never touched, since no local draft can name it (#241).
    private func replaceDraftAttachments(graphId: String, with attachments: [DraftAttachment]) async throws {
        let encodedId = try Self.encodedGraphPathSegment(graphId, context: "Graph draft message id")
        let current = try await listAttachments(path: "/messages/\(encodedId)/attachments?$select=id,name")
        let carried = current.compactMap { att -> (id: String, name: String)? in
            let name = att.name?.isEmpty == false ? att.name ?? "" : DraftReadConfig.unnamedAttachmentFilename
            guard Self.isFileAttachment(att), AttachmentFilename.isSafeFileComponent(name) else { return nil }
            return (id: att.id, name: name)
        }
        let plan = Self.draftAttachmentPlan(server: carried, local: attachments)
        for attachment in plan.add {
            try await addDraftAttachment(attachment, encodedMessageId: encodedId)
        }
        for attachmentId in plan.deleteIds {
            let encodedAttachmentId = try Self.encodedGraphPathSegment(attachmentId, context: "Graph attachment id")
            _ = try await request(
                path: "/messages/\(encodedId)/attachments/\(encodedAttachmentId)", method: "DELETE")
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Exchange] draft attachments: added \(plan.add.count), removed \(plan.deleteIds.count) attachment(s)")
        }
    }

    /// Every attachment of a message, following Graph's `@odata.nextLink` (#217):
    /// a draft read keeps exactly the files listed and a draft save deletes the
    /// server files the local draft lacks, so a page read as the whole list would
    /// drop the later files on open and delete them on the next save. More than
    /// `GraphAPI.maxAttachmentListPages` pages throws
    /// `GraphAttachmentListIncomplete` rather than act on part of the list.
    private func listAttachments(path: String) async throws -> [GraphAttachmentMeta] {
        var page = try JSONDecoder().decode(GraphAttachmentListResponse.self, from: try await request(path: path))
        var attachments = page.value
        var pages = 1
        while let link = page.odataNextLink {
            guard pages < GraphAPI.maxAttachmentListPages else { throw GraphAttachmentListIncomplete() }
            page = try JSONDecoder().decode(GraphAttachmentListResponse.self, from: try await requestAbsolute(url: link))
            attachments += page.value
            pages += 1
        }
        return attachments
    }

    /// A message's attachment list did not end within
    /// `GraphAPI.maxAttachmentListPages` pages.
    struct GraphAttachmentListIncomplete: Error {}

    /// Whether a Graph attachment is a `#microsoft.graph.fileAttachment`. A list
    /// entry of a derived type carries its `@odata.type` (OData minimal metadata),
    /// `$select` or not; an entry without one is not treated as a file.
    nonisolated static func isFileAttachment(_ att: GraphAttachmentMeta) -> Bool {
        (att.odataType ?? "").lowercased().contains("fileattachment")
    }

    /// Whether a Graph attachment is the file Exchange keeps a signed email in
    /// (`smime.p7m`, content type `multipart/signed`; memory 147).
    nonisolated static func isSignedMessageFile(_ att: GraphAttachmentMeta) -> Bool {
        isFileAttachment(att) && (att.contentType ?? "").lowercased().hasPrefix("multipart/signed")
    }

    /// Pair local files with server attachments by name, one to one (two local
    /// files of one name need two server ones). Unpaired local files are added;
    /// unpaired server attachments are deleted.
    nonisolated static func draftAttachmentPlan(
        server: [(id: String, name: String)], local: [DraftAttachment]
    ) -> (add: [DraftAttachment], deleteIds: [String]) {
        var unpaired = server
        var add: [DraftAttachment] = []
        for attachment in local {
            if let index = unpaired.firstIndex(where: { $0.name == attachment.filename }) {
                unpaired.remove(at: index)
            } else {
                add.append(attachment)
            }
        }
        return (add, unpaired.map(\.id))
    }

    /// Add one file to a draft (`addFileAttachment` on the message).
    private func addDraftAttachment(_ attachment: DraftAttachment, encodedMessageId: String) async throws {
        try await Self.addFileAttachment(
            attachment, itemPath: "/messages/\(encodedMessageId)",
            post: { path, body in try await self.request(path: path, method: "POST", body: body) },
            rangeRefused: Self.uploadRangeRefusal,
            session: testSession, gate: mailboxGate)
    }

    /// Add one file to the Graph item at `itemPath` (a message, `/messages/{id}`, or an event,
    /// `/events/{id}`, under the mailbox's base URL): a single POST under the documented size,
    /// else an upload session whose byte ranges are PUT in order to its pre-authenticated URL,
    /// with no `Authorization` header (Graph: "Attach large files to Outlook messages"; an
    /// event takes the same two routes: `attachment: createUploadSession` documents "The item
    /// can be a message or event", and `event: post attachments` the single POST). `post`
    /// sends an authenticated POST under the base URL with the caller's own error mapping;
    /// the range PUTs go through `session` (nil: `sessionForRequest`) and the mailbox's `gate`. Any failure throws;
    /// nothing is deleted on this path. One place for the per-file size rule: an Outlook
    /// draft save, an Outlook send and an Outlook split's new part (#563) all add files here.
    ///
    /// `inline` names a picture placed in the item's body (`isInline` and the `contentId` its
    /// `cid:` link names), written on the single POST (`fileAttachment`) and on the upload
    /// session's `attachmentItem`, which both document the two properties; nil (a draft) writes
    /// neither, as before.
    ///
    /// `rangeRefused` turns a range the upload URL refused into the caller's error, given the
    /// refusal's status and body (Graph's error code is in the body), so the caller can tell its
    /// refusals apart as `post` does (#865: a full mailbox).
    nonisolated static func addFileAttachment(
        _ attachment: DraftAttachment,
        itemPath: String,
        inline: GraphInlinePlacement? = nil,
        post: @Sendable (_ path: String, _ body: Data) async throws -> Data,
        rangeRefused: @Sendable (_ status: Int, _ body: Data) -> Error,
        session: URLSession?,
        gate: HTTPConcurrencyGate
    ) async throws {
        let total = attachment.data.count
        if total < ExchangeDraftConfig.singlePostAttachmentLimitBytes {
            let body = try JSONSerialization.data(withJSONObject: Self.graphFileAttachment(attachment, inline: inline))
            _ = try await post("\(itemPath)/attachments", body)
            return
        }
        var item: [String: Any] = [
            "attachmentType": "file",
            "name": attachment.filename,
            "contentType": attachment.mimeType,
            "size": total,
        ]
        inline?.write(into: &item)
        let sessionBody = try JSONSerialization.data(withJSONObject: ["AttachmentItem": item])
        let sessionData = try await post("\(itemPath)/attachments/createUploadSession", sessionBody)
        let uploadURL = try Self.validatedUploadURL(
            (try? JSONSerialization.jsonObject(with: sessionData) as? [String: Any])?["uploadUrl"] as? String)
        var offset = 0
        while offset < total {
            let end = min(offset + ExchangeDraftConfig.uploadChunkBytes, total)
            var put = URLRequest(url: uploadURL)
            put.httpMethod = "PUT"
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            put.setValue("bytes \(offset)-\(end - 1)/\(total)", forHTTPHeaderField: "Content-Range")
            put.httpBody = attachment.data.subdata(in: offset..<end)
            let session = sessionForRequest(&put, given: session)
            let request = put
            let answer: Data
            let response: URLResponse
            do {
                (answer, response) = try await gate.withSlot { try await session.data(for: request) }
            } catch let error as URLError {
                // The session URL carries a pre-authenticated token, and a URLError
                // carries its failing URL into every log line that prints the error
                // (the queue's failure log, which the user can export). Keep only the
                // code, which is all the retry classification reads.
                throw URLError(error.code)
            }
            // Graph answers each range but the last with 200 and the upload's
            // progress, and the last with 201 once the attachment exists. A 200 to
            // the last range means the upload is still incomplete: no attachment,
            // so the deletes that follow every add must not run.
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == (end == total ? 201 : 200) else {
                throw rangeRefused(status, answer)
            }
            offset = end
        }
    }

    /// A refused upload range as a draft save and send take it: a network error carrying the
    /// status, which their retry classification reads. The body is not kept.
    nonisolated static func uploadRangeRefusal(status: Int, body: Data) -> Error {
        ProviderError.networkError(underlying: HTTPError.networkError(statusCode: status))
    }

    /// The upload session's URL, only if it is https on a documented Outlook host:
    /// the file's bytes go to it with no further check.
    nonisolated static func validatedUploadURL(_ raw: String?) throws -> URL {
        guard let raw, let components = URLComponents(string: raw),
              components.scheme == "https",
              let host = components.host?.lowercased(),
              ExchangeDraftConfig.uploadHosts.contains(host),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              let url = components.url else {
            throw ProviderError.invalidURL("Graph attachment upload session")
        }
        return url
    }

    func deleteDraft(identity: DraftDeleteIdentity) async throws {
        guard case .outlook(let draftId) = identity else {
            throw ProviderError.actionIdentityResolutionFailed("ExchangeProvider received a non-Outlook draft identity")
        }
        let encodedDraftId = try Self.encodedGraphPathSegment(
            draftId, context: "Graph draft message id"
        )
        // Exchange may auto-delete drafts after send. A 404 means already gone — treat as success.
        let token = try await accessToken(false)
        let policy = HTTPRetryPolicy.graph
        let result = try await performHTTPRequestWithRetry(
            url: baseURL + "/messages/\(encodedDraftId)", method: "DELETE", body: nil, token: token,
            retryableStatusCodes: policy.retryableStatusCodes, maxAttempts: policy.maxAttempts,
            initialDelay: policy.initialDelay, session: testSession, logLabel: "Exchange", gate: mailboxGate
        )
        if result.statusCode == 404 {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] deleteDraft: draft \(draftId) already deleted (404) — treating as success") }
            return
        }
        if result.data != nil { return }
        if result.statusCode == 401 {
            let freshToken = try await accessToken(true)
            let retry = try await performHTTPRequest(url: baseURL + "/messages/\(encodedDraftId)", method: "DELETE", body: nil, token: freshToken, session: testSession, gate: mailboxGate)
            if retry.statusCode == 404 || retry.data != nil { return }
            throw ProviderError.networkError(underlying: NSError(domain: "Exchange", code: retry.statusCode))
        }
        throw ProviderError.networkError(underlying: NSError(domain: "Exchange", code: result.statusCode))
    }

    // MARK: - Action Tags (Categories)

    /// Action tags are local-only (see ADR-IOS-036). No Graph category write.
    func setActionTag(messageId: String, tag: ActionTag?) async throws {
        _ = messageId
        _ = tag
    }

    // MARK: - Attachments

    /// Fetch a single attachment's raw data.
    ///
    /// Handles two ID forms:
    /// - Plain `<attId>` → top-level attachment at `/messages/{msgId}/attachments/{attId}`.
    /// - Compound `<outerItemAttId>|<innerAttId>` → file attachment nested inside
    ///   an `itemAttachment`. Graph has no route to one file by id: both
    ///   `.../{outerItemAttId}/microsoft.graph.itemattachment/item/attachments/{innerAttId}`
    ///   and its `microsoft.graph.message` cast are a 400 (measured). Its bytes
    ///   come from the plain expansion of the attached email, which carries
    ///   every one of its files with their bytes, so opening one downloads its
    ///   siblings too; only the opened file's bytes are returned.
    func fetchAttachment(messageId: String, attachmentId: String) async throws -> Data {
        // Nested attachment inside a file-uploaded `.eml`: re-fetch parent
        // `.eml` bytes and resolve via EmlParsing. Checked BEFORE the
        // `|` itemAttachment split because `|eml-nested|` contains `|`.
        if let nested = EmlParsing.parseNestedSection(attachmentId) {
            let parentBytes = try await fetchAttachment(messageId: messageId, attachmentId: nested.parent)
            guard let bytes = EmlParsing.nestedBytes(rawBytes: parentBytes, index: nested.index) else {
                throw ProviderError.messageNotFound
            }
            return bytes
        }

        if let sepRange = attachmentId.range(of: Self.nestedSeparator) {
            let outer = String(attachmentId[..<sepRange.lowerBound])
            let inner = String(attachmentId[sepRange.upperBound...])
            let expanded = try await expandAttachedEmail(
                messageId: messageId, itemAttachmentId: outer,
                expand: Self.attachedEmailPlainExpand, as: GraphAttachedEmailFiles.self)
            guard let file = expanded.item?.attachments?.first(where: { $0.id == inner }),
                  let base64Content = file.contentBytes,
                  let decoded = Data(base64Encoded: base64Content) else {
                throw ProviderError.messageNotFound
            }
            return decoded
        }
        return try await fetchFileAttachment(messageId: messageId, attachmentId: attachmentId).data
    }

    /// A top-level file attachment's bytes and content id, in one GET.
    private func fetchFileAttachment(
        messageId: String, attachmentId: String
    ) async throws -> (contentId: String?, data: Data) {
        let encodedMessageId = try Self.encodedGraphPathSegment(messageId, context: "Graph message id")
        let encodedAttachmentId = try Self.encodedGraphPathSegment(attachmentId, context: "Graph attachment id")
        return try await fileAttachment(path: "/messages/\(encodedMessageId)/attachments/\(encodedAttachmentId)")
    }

    private func fileAttachment(path: String) async throws -> (contentId: String?, data: Data) {
        let attachment = try JSONDecoder().decode(GraphAttachmentDetail.self, from: try await request(path: path))
        guard let base64Content = attachment.contentBytes,
              let decoded = Data(base64Encoded: base64Content) else {
            throw ProviderError.messageNotFound
        }
        return (attachment.contentId, decoded)
    }

    // MARK: - Backfill

    /// Fetches message headers for specific IDs.
    func fetchMessageHeaders(ids: [String], batchSize: Int = 50, interBatchDelay: TimeInterval = 0.5) async throws -> [MessageHeaderInfo] {
        let selection = ExchangeGraphMessageRequest.fetchMessageHeaders.selection
        var allHeaders: [MessageHeaderInfo] = []
        for (i, id) in ids.enumerated() {
            try Task.checkCancellation()
            do {
                let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
                let data = try await request(path: "/messages/\(encodedId)?\(selection.queryParameter)")
                let msg = try JSONDecoder().decode(GraphMessage.self, from: data)
                if let header = parseGraphMessage(msg, selection: selection) {
                    allHeaders.append(header)
                }
            } catch {
                // Message may have been deleted between list and fetch — skip
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] fetchMessageHeaders: skipping \(id) — \(error)") }
            }
            if (i + 1) % batchSize == 0, i + 1 < ids.count {
                try await Task.sleep(for: .seconds(interBatchDelay))
            }
        }
        return allHeaders
    }

    /// Single-page listing for cursor-based backfill. Returns one page of message IDs
    /// plus the nextLink for resuming. First call builds OData query with $orderby=receivedDateTime desc.
    /// Subsequent calls use pageToken as the @odata.nextLink URL.
    func listMessageIdsPage(
        folder: String,
        pageToken: String? = nil,
        pageSize: Int = 500
    ) async throws -> (ids: [String], nextPageToken: String?) {
        try Task.checkCancellation()

        let data: Data
        if let token = pageToken, token.hasPrefix("http") {
            // Subsequent call: use absolute @odata.nextLink URL
            data = try await requestAbsolute(url: token)
        } else {
            // First call: build OData query
            let encodedFolder = try Self.encodedGraphPathSegment(folder, context: "Graph folder id")
            let path = "/mailFolders/\(encodedFolder)/messages?$select=id&\(topParam(pageSize))&\(orderByReceived)"
            data = try await request(path: path)
        }

        let response = try JSONDecoder().decode(GraphMessageIdListResponse.self, from: data)
        let ids = response.value.map(\.id)
        return (ids: ids, nextPageToken: response.odataNextLink)
    }

    /// Fetch older messages before a given date for infinite scroll.
    func fetchOlderMessages(folder: String, before: Date, limit: Int) async throws -> [MessageHeaderInfo] {
        try await fetchOlderMessagesWithCoverage(folder: folder, before: before, limit: limit).messages
    }

    /// Infinite-scroll page plus what the SERVER covered for it. The paging
    /// consumer's continuation signal is a coverage question, and
    /// `parseGraphMessage` drops records — see `FetchCoverage`.
    func fetchOlderMessagesWithCoverage(
        folder: String, before: Date, limit: Int
    ) async throws -> (messages: [MessageHeaderInfo], coverage: FetchCoverage) {
        let selection = ExchangeGraphMessageRequest.fetchOlderMessages.selection
        let filter = "receivedDateTime lt \(iso8601DateTime(before))"
        let encodedFolder = try Self.encodedGraphPathSegment(folder, context: "Graph folder id")
        let path = "/mailFolders/\(encodedFolder)/messages?"
            + "\(selection.queryParameter)&$filter=\(filter)&\(topParam(limit))&\(orderByReceived)"
        let data = try await request(path: path)
        let response = try JSONDecoder().decode(GraphMessageListResponse.self, from: data)
        let parsed = parseGraphPage(response.value, selection: selection)
        return (parsed.messages, FetchCoverage(
            serverRecordCount: response.value.count,
            spansEntireFolder: response.value.count < limit && response.odataNextLink == nil,
            unmaterialisedIds: parsed.unmaterialisedIds))
    }

    // MARK: - Change reading support

    /// Whether a failed delta request, on any page, means Graph refused the round,
    /// so the cursor is discarded and the next full sync takes a new one. Graph
    /// answers an expired token with "a 40X-series error with error codes such as
    /// `syncStateNotFound`" and a reset with `410 Gone` (delta-query-overview).
    /// An authorization failure (401, 403), a timeout (408), a throttle (429), a
    /// server error (5xx) or a dropped connection says nothing about the token, so
    /// the error is rethrown and the cursor kept for the next delta pass.
    static func graphRefusedDeltaToken(_ error: Error) -> Bool {
        guard case ProviderError.networkError(let underlying) = error,
              case HTTPError.networkError(let status) = underlying else { return false }
        return (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }

    /// Protocol-required: fetch message headers by ID (non-batched version for delta sync).
    func fetchMessageHeaders(ids: [String]) async throws -> [MessageHeaderInfo] {
        try await fetchMessageHeaders(ids: ids, batchSize: 50, interBatchDelay: 0.5)
    }

    /// Message details (headers and parent folder) for the change reader: the
    /// headers of messages a folder does not hold yet, and the messages it is
    /// asked to read again. Sent as Graph `$batch` requests of at most
    /// `SyncConfig.graphBatchMaxRequests` messages; the caller charges each batch
    /// its width before calling, so it passes at most that many ids to keep one
    /// call one batch.
    ///
    /// Every id gets exactly one answer in the result:
    /// - `details`: the message, with its parent folder;
    /// - `gone`: 404 or 410, the message is deleted or was moved (a move gives it
    ///   a new id);
    /// - `unreadable`: the answer for that ONE message cannot be used (a body that
    ///   does not decode, a record `parseGraphMessage` refuses, a server error for
    ///   that item, or a 4xx that is about the message: anything but 401, 403, 408
    ///   and 429), so the caller reads it again later instead of holding back the
    ///   rest, as Gmail's reader does with a message whose fetch keeps failing
    ///   (ADR-IOS-111 decision 7);
    /// - `unanswered`: no usable answer this time (a throttle, a timeout, an
    ///   authorization failure, or no answer in the batch), with its status (0
    ///   when the batch had none); the caller asks again.
    /// A failure of the batch request itself throws.
    ///
    /// `asDrafts`: the ids are a Drafts folder's, read as the draft-copy read
    /// reads them (`readMessage(id:forDraft:)`): an empty subject stays empty and
    /// recipients keep their names, the form the app writes a draft's own row
    /// in (`admitDraftToDrafts`), so the app's own upload reads back unchanged
    /// (#1069).
    func fetchMessageDetails(ids: [String], asDrafts: Bool = false) async throws -> ExchangeDetailBatch {
        let selection = ExchangeGraphMessageRequest.fetchMessageDetails.selection
        var result = ExchangeDetailBatch()
        var start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + SyncConfig.graphBatchMaxRequests, ids.count)])
            start += chunk.count
            var requests: [[String: Any]] = []
            for (index, id) in chunk.enumerated() {
                let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
                requests.append([
                    "id": String(index), "method": "GET",
                    "url": GraphAPI.batchItemURL(path: "/messages/\(encodedId)", query: selection.queryParameter),
                ])
            }
            let body = try JSONSerialization.data(withJSONObject: ["requests": requests])
            let data: Data
            do {
                data = try await authedHTTP.post(GraphAPI.batchURL, body: body)
            } catch let e as HTTPError {
                throw ProviderError.networkError(underlying: e)
            }
            let responses = try GraphBatchItem.decodeAll(data)
            var byIndex: [String: GraphBatchItem] = [:]
            for item in responses { byIndex[item.id] = item }
            for (index, id) in chunk.enumerated() {
                guard let item = byIndex[String(index)] else {
                    result.unanswered[id] = 0
                    continue
                }
                if !(200..<300).contains(item.status) {
                    Self.logGraphFailure(method: "GET", statusCode: item.status, errorBody: item.body)
                }
                switch item.status {
                case 200..<300:
                    guard let raw = item.body,
                          let msg = try? JSONDecoder().decode(GraphMessage.self, from: raw),
                          let header = parseGraphMessage(
                            msg, selection: selection, keepEmptySubject: asDrafts, keepRecipientNames: asDrafts) else {
                        result.unreadable.append(id)
                        continue
                    }
                    result.details.append(ExchangeMessageDetail(header: header, parentFolderId: msg.parentFolderId ?? ""))
                case 404, 410:
                    result.gone.append(id)
                case 401, 403, 408, 429:
                    result.unanswered[id] = item.status
                default:
                    result.unreadable.append(id)
                    if item.status >= 500 { result.serverErrors.insert(id) }
                }
            }
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[Exchange] fetchMessageDetails: \(ids.count) asked, \(result.details.count) read, \(result.gone.count) gone, \(result.unreadable.count) unreadable, \(result.unanswered.count) unanswered")
        }
        return result
    }

    // MARK: - HTTP

    /// Lazily-built `AuthedHTTP` for Exchange/Graph. Shared 401-retry via
    /// `AccountAuthSource`; rate-limit policy `.graph` (429 and 503, after
    /// `Retry-After`); every request holds a slot of `mailboxGate`.
    private var authedHTTPCached: AuthedHTTP?
    private var authedHTTP: AuthedHTTP {
        if let cached = authedHTTPCached { return cached }
        let built = AuthedHTTP(
            auth: AccountAuthSource(accountId: userEmail, accessToken: accessToken),
            retry: .graph, logLabel: "Exchange", session: testSession,
            onFailure: Self.logGraphFailure, gate: mailboxGate
        )
        authedHTTPCached = built
        return built
    }

    /// Debug log of a failed Graph request, naming Graph's error code (a `400`
    /// otherwise reaches the log as a bare status). Never the request body, the
    /// token or Graph's own message, which can quote a request value (an address,
    /// a search term). A no-op unless debug logging is on.
    static func logGraphFailure(method: String, statusCode: Int, errorBody: Data?) {
        BackgroundSyncLogger.logDebug(
            "[Exchange] Graph \(method) failed: HTTP \(statusCode) \(graphErrorCode(errorBody) ?? "(no Graph error)")")
    }

    /// The `code` of a Graph error body (`{"error": {"code", "message"}}`), or nil
    /// when the body isn't one.
    static func graphErrorCode(_ body: Data?) -> String? {
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let code = error["code"] as? String else { return nil }
        return code
    }

    /// ⚑ THE `default` ARM TRAPS; IT MUST NEVER DOWNGRADE TO `GET`. Until R15-FIX-3
    /// it was `return try await authedHTTP.get(url)`, which is silent and
    /// fail-DANGEROUS: an unhandled verb returns a SUCCESSFUL `GET`, so the caller
    /// records success for a mutation that never reached the server. That exact
    /// absence has already produced a real incident in this repo — a `PUT` silently
    /// became a `GET` and Gmail draft updates "succeeded" in the logs for multiple
    /// sessions (memory `feedback_authedhttp_method_switch`).
    ///
    /// The sibling already carries this guard, byte-for-byte in shape:
    /// `GmailProvider.request` and `GmailProvider.requestPreservingBadRequestBody`
    /// both trap on their `default`. This is the same guard, not a new policy.
    ///
    /// ⚠ NEGATIVE CASE, because `fatalError` is an absolute and an unqualified one
    /// would be `MIS-019`: `fatalError` is correct HERE because the condition is a
    /// PROGRAMMER error unreachable by construction — every call site in this file
    /// passes a string literal (`"POST"`, `"PATCH"`, `"DELETE"`, and the `"GET"` default), there
    /// is no computed verb, and `deleteDraft`'s `DELETE` bypasses this switch
    /// entirely via `performHTTPRequest` with an absolute `url:`. It must NOT be
    /// widened into a runtime trap for conditions that are genuinely reachable —
    /// server-, network- or user-driven — and it must not be copied into any other
    /// switch on that reasoning alone.
    func request(
        path: String, method: String = "GET", body: Data? = nil, extraHeaders: [String: String] = [:],
        reportsLostAnswer: Bool = false
    ) async throws -> Data {
        let url = baseURL + path
        do {
            switch method {
            case "GET": return try await authedHTTP.get(url, extraHeaders: extraHeaders)
            case "POST":
                return try await authedHTTP.post(
                    url, body: body ?? Data(), extraHeaders: extraHeaders, reportsLostAnswer: reportsLostAnswer)
            case "PATCH": return try await authedHTTP.patch(url, body: body ?? Data(), extraHeaders: extraHeaders)
            case "DELETE": return try await authedHTTP.delete(url, extraHeaders: extraHeaders)
            default: fatalError("ExchangeProvider.request: unsupported HTTP method \(method)")
            }
        } catch let e as HTTPError {
            throw ProviderError.networkError(underlying: e)
        }
    }

    /// Used by delta pagination — the next/delta links are absolute URLs.
    func requestAbsolute(url: String, extraHeaders: [String: String] = [:]) async throws -> Data {
        guard GraphAPI.isGraphPageLink(url) else { throw ProviderError.invalidURL("Graph pagination") }

        do {
            return try await authedHTTP.get(url, extraHeaders: extraHeaders)
        } catch let e as HTTPError {
            throw ProviderError.networkError(underlying: e)
        }
    }

    // MARK: - Helpers

    /// Graph resource IDs are opaque. Encode them as one strict RFC 3986 path
    /// segment before composing any resource URL so `/`, `?`, `#`, `+`, and `=`
    /// cannot alter the route selected by the server.
    ///
    /// The allowed set and the encoding itself now live once, in
    /// `GraphAPI.encodedGraphPathSegment` — `Shared` is linked by both the app
    /// and the notification-service extension, so the NSE's own Graph URLs
    /// compose through the identical set. This wrapper survives only to keep
    /// the failure in THIS target's error domain: `ProviderError` is declared in
    /// `TabMail/Providers/EmailProvider.swift` and is not visible from `Shared`,
    /// and every `ExchangeProvider` caller's disposition on an unencodable id is
    /// unchanged by the move.
    static func encodedGraphPathSegment(
        _ value: String,
        context: String
    ) throws -> String {
        guard let encoded = GraphAPI.encodedGraphPathSegment(value) else {
            throw ProviderError.invalidURL(context)
        }
        return encoded
    }

    /// The `$search=` query parameter for the user's search text.
    ///
    /// Graph takes the value as one double-quoted clause, and every reserved
    /// character in a query value must be URL-encoded (Microsoft Learn, "Use the
    /// $search query parameter"). Inside the clause a `"` or `\` is escaped with
    /// a backslash: OData's search syntax, which Microsoft Learn documents for
    /// directory objects; for messages it is inferred, not documented.
    /// The quoted clause is then encoded with the same strict RFC 3986
    /// unreserved set as a Graph id, so `&`, `#`, `+`, `=`, `%` and spaces in
    /// what the user typed stay inside this one value instead of splitting the
    /// query, starting a fragment, or reading as a space.
    private static func searchParameter(_ text: String) throws -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let encoded = StrictPercentEncoding.component("\"\(escaped)\"") else {
            throw ProviderError.invalidURL("Graph search text")
        }
        return "$search=\(encoded)"
    }

    private func patchMessage(id: String, body: [String: Any]) async throws {
        let jsonData = try JSONSerialization.data(withJSONObject: body)
        let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
        let _ = try await request(path: "/messages/\(encodedId)", method: "PATCH", body: jsonData)
    }

    /// - Returns: the `id` Graph assigned to the moved message, or `nil` when
    ///   the response carried no usable one.
    ///
    /// 🚨 THE RESPONSE IS THE POINT. `POST /messages/{id}/move` returns the
    /// moved **message resource**, and on the default mutable-id scheme its
    /// `id` differs from the one addressed — that value used to be discarded
    /// (`IOS-GRAPH-002`). `GraphMessageRef` is reused rather than
    /// `GraphMessage`: only the id is wanted, and a narrower decode cannot fail
    /// on a field this call never needs.
    ///
    /// `nil` is the WITHHELD-EVIDENCE arm, byte-for-byte the shape IMAP already
    /// has when a server furnishes no `COPYUID`: the move itself SUCCEEDED (a
    /// non-2xx would have thrown from `request`), we simply cannot say where it
    /// landed, so no address is invented and the row keeps today's behaviour
    /// until sync repairs it. It is not a fallback — nothing is substituted.
    private func moveMessage(id: String, destinationId: String) async throws -> String? {
        let body = ["destinationId": destinationId]
        let jsonData = try JSONSerialization.data(withJSONObject: body)
        let encodedId = try Self.encodedGraphPathSegment(id, context: "Graph message id")
        let data = try await request(path: "/messages/\(encodedId)/move", method: "POST", body: jsonData)
        guard let moved = try? JSONDecoder().decode(GraphMessageRef.self, from: data),
              !moved.id.isEmpty else {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[MoveTrace] ExchangeProvider.moveMessage — Graph accepted the move of \(id) but its response named no message id, so the destination address is UNKNOWN (no re-key; sync repairs the row)")
            }
            return nil
        }
        return moved.id
    }


    // MARK: - Parsing

    /// Parse a Graph message into main-app `MessageHeaderInfo`.
    ///
    /// Delegates JSON → canonical `MessageMetadata` to `Shared/Parse/GraphParse`.
    /// Main-app-specific resolution (ActionTag via category map, conversationId
    /// as threadId, comma-joined recipient strings) applied at the boundary.
    ///
    /// - Parameter selection: the exact field selection used by the request
    ///   that produced `msg`. There is no default: a parser caller must carry
    ///   its request shape through this boundary, and `GraphParse` derives the
    ///   `parentFolderId` expectation from that shape.
    /// - Parameter keepEmptySubject: a draft copy's subject is the draft's own, so
    ///   an empty one stays empty rather than becoming the "(no subject)" a list
    ///   shows (#217).
    /// - Parameter keepRecipientNames: a draft copy's To, Cc and Bcc keep each
    ///   recipient's name (`draftRecipientText`), so a reopened or adopted draft's
    ///   chips keep them and its next save and Send carry them (#1031). Other reads
    ///   keep addresses only.
    internal func parseGraphMessage(
        _ msg: GraphMessage,
        selection: GraphMessageSelection,
        keepEmptySubject: Bool = false,
        keepRecipientNames: Bool = false
    ) -> MessageHeaderInfo? {
        // Round-trip through JSON so the shared parser is the single source of
        // truth. Cheap — we already decoded once on the way in.
        guard let encoded = try? JSONEncoder().encode(msg),
              let json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              let metadata = GraphParse.parseMessage(json, selection: selection) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Exchange] Missing/invalid receivedDateTime for message \(msg.id) — treating as fetch failure, will retry") }
            return nil
        }

        // Action tags are local-only (ADR-IOS-036). No resolution from
        // Graph categories — MessageAICache + Device Sync probe provide
        // cross-device state. Legacy tm_* categories on server are ignored.

        return MessageHeaderInfo(
            messageId: metadata.providerMessageId,
            rfc822MessageId: metadata.rfc822MessageId,
            inReplyTo: metadata.inReplyTo,
            references: metadata.references,
            threadId: metadata.threadId,
            subject: metadata.subject.isEmpty && !keepEmptySubject ? "(no subject)" : metadata.subject,
            from: metadata.from.name,
            fromAddress: metadata.from.email,
            to: keepRecipientNames
                ? Self.draftRecipientText(msg.toRecipients)
                : metadata.to.map { $0.email }.joined(separator: ", "),
            cc: keepRecipientNames
                ? Self.draftRecipientText(msg.ccRecipients)
                : metadata.cc.map { $0.email }.joined(separator: ", "),
            bcc: keepRecipientNames
                ? Self.draftRecipientText(msg.bccRecipients)
                : metadata.bcc.map { $0.email }.joined(separator: ", "),
            replyTo: metadata.replyTo?.email,
            date: metadata.date,
            snippet: "",
            isRead: metadata.isRead,
            isFlagged: metadata.isFlagged,
            hasAttachments: metadata.hasAttachments,
            isReplied: msg.lastVerbExecuted.map {
                $0 == GraphAPI.lastVerbReplyToSender || $0 == GraphAPI.lastVerbReplyToAll
            } ?? false,
            isForwarded: msg.lastVerbExecuted == GraphAPI.lastVerbForward,
            actionTag: nil,
            // A Graph message `category` IS Outlook's user label. The data was
            // already on the wire and already decoded — the four parser-bound
            // selections exposed by `GraphAPI` name `categories`, and
            // `GraphMessage.categories` has always been parsed. Only this
            // mapping was missing.
            //
            // `tm_*` is filtered through the SAME predicate `stripLegacyCategories`
            // uses to DELETE those categories from the server (ADR-IOS-036 keeps
            // action tags local-only). A category that function erases must never
            // be shown to the user as a label they own.
            //
            // 🚨 VERBATIM — do NOT lowercase. IMAP lowercases because RFC 3501
            // keywords are case-INsensitive; Graph category names are
            // case-SENSITIVE display strings. The write path
            // (`ExchangeProvider.userLabel(named:connected:)`) mints the
            // user's typed name unchanged, so this must map the server's echo
            // unchanged too — otherwise `Receipts` typed here and `Receipts`
            // echoed back derive two different `UserLabel.id`s and the menu grows
            // a duplicate row for one category.
            userLabelIds: (msg.categories ?? [])
                .filter { !Self.isLegacyActionTagCategory($0) },
            // Authority needs BOTH halves of the evidence: the request selected
            // `categories`, and decoding observed the field. `nil` means the
            // response did not carry the selected field and must fail closed;
            // `[]` means Graph carried an authoritative empty set. Keep that
            // distinction even though both display as zero local label ids.
            userLabelIdsAreAuthoritative:
                selection.contains("categories") && msg.categories != nil
        )
    }

    private func iso8601DateTime(_ date: Date) -> String {
        date.iso8601String()
    }

    // MARK: - Sending Helpers

    /// - Parameter sending: true when the payload sends the message (`sendMail`, or
    ///   the draft a send with files creates). Only then does it carry
    ///   `draft.messageId`, as Graph's `internetMessageId` (writable while the
    ///   message is a draft, which both send routes write): the Outbox keys its
    ///   optimistic Sent row by that id, and sync replaces the row with the Sent
    ///   Items copy whose `internetMessageId` matches it. Without it Graph makes up
    ///   an id, the row is never replaced, and a reply to it names an id no
    ///   recipient has. A draft save leaves it out: `DraftStore` gives every save a
    ///   fresh id, and a Message-ID once set should stay constant.
    nonisolated func buildGraphSendPayload(draft: DraftMessage, sending: Bool) -> [String: Any] {
        var message: [String: Any] = [:]

        message["subject"] = draft.subject

        // Body
        message["body"] = [
            "contentType": draft.isHTML ? "html" : "text",
            "content": draft.body,
        ]

        // Recipients, each under its display name (#1031). Every list is sent
        // even when empty: a draft update is a PATCH, which leaves out properties
        // unchanged, so an omitted list would keep recipients the user removed.
        message["toRecipients"] = Self.graphRecipients(draft.to)
        message["ccRecipients"] = Self.graphRecipients(draft.cc)
        message["bccRecipients"] = Self.graphRecipients(draft.bcc)

        // Message-ID (RFC 2822 requires angle brackets around message IDs). Graph
        // exposes it as `internetMessageId`, so it goes there, and only on a send.
        if sending, let messageId = IMAPProvider.threadingMessageIDs(draft.messageId.map { [$0] } ?? []).first {
            message["internetMessageId"] = messageId
        }

        // Threading. Graph exposes no property for In-Reply-To or References, and
        // its `internetMessageHeaders` takes only custom `x-` headers, so they go as
        // the MAPI properties Exchange writes those headers from (confirmed by a live
        // reply on `sendMail`). A send with files carries them on its draft create,
        // then `/messages/{id}/send` (#422); a draft save uploads without them
        // (`DraftStore.uploadThreadHeaders`). Every expanded read reads them back
        // (`GraphParse.parseMessage`).
        var threading: [[String: String]] = []
        if let inReplyTo = IMAPProvider.threadingMessageIDs(draft.inReplyTo.map { [$0] } ?? []).first {
            threading.append(["id": GraphAPI.inReplyToPropertyId, "value": inReplyTo])
        }
        let references = IMAPProvider.threadingMessageIDs(draft.references)
        if !references.isEmpty {
            threading.append(["id": GraphAPI.referencesPropertyId, "value": references.joined(separator: " ")])
        }
        if !threading.isEmpty {
            message["singleValueExtendedProperties"] = threading
        }

        // Attachments
        if !draft.attachments.isEmpty {
            message["attachments"] = draft.attachments.map(Self.graphFileAttachment)
        }

        return message
    }

    /// Graph `recipient` objects for a recipient list: every mailbox each
    /// recipient names, with its display name when it has one, read as IMAP
    /// and Gmail read them (`OutgoingRecipients.draftRecipients`), so
    /// `"Sam Lee" <sam@example.com>` goes as `name` and `address`, never as one
    /// address (#1031). Text that names no mailbox goes as the address, as
    /// before: a draft keeps it, and what a send does with it is Graph's to decide.
    nonisolated static func graphRecipients(_ recipients: [String]) -> [[String: Any]] {
        OutgoingRecipients.draftRecipients(recipients).map { mailbox -> [String: Any] in
            var emailAddress = ["address": mailbox.address]
            if let name = mailbox.name { emailAddress["name"] = name }
            return ["emailAddress": emailAddress]
        }
    }

    /// A draft copy's recipient list as compose reads it back (#1031): each
    /// recipient as `"Name" <address>` (`IMAPFetchMapping.mailboxText`), or its bare
    /// address when it has no name or Graph gives the address itself as the name
    /// (as it does for a recipient saved without one). A recipient with no address
    /// is left out, as the address-only read leaves it empty. It does not reuse
    /// `formatRecipient` (an attached email's envelope), which keeps a recipient
    /// with a name and no address as the name alone: a draft field holds only
    /// mailboxes, as compose reads each entry back as one.
    nonisolated static func draftRecipientText(_ recipients: [GraphRecipient]?) -> String {
        (recipients ?? []).compactMap { recipient -> String? in
            guard let address = recipient.emailAddress?.address, !address.isEmpty else { return nil }
            let name = recipient.emailAddress?.name ?? ""
            guard !name.isEmpty, name.caseInsensitiveCompare(address) != .orderedSame else { return address }
            return IMAPFetchMapping.mailboxText(name: name, address: address)
        }.joined(separator: ", ")
    }

    nonisolated static func graphFileAttachment(_ attachment: DraftAttachment) -> [String: Any] {
        graphFileAttachment(attachment, inline: nil)
    }

    /// `graphFileAttachment` with the inline placement `inline` written when there is one.
    nonisolated static func graphFileAttachment(_ attachment: DraftAttachment, inline: GraphInlinePlacement?) -> [String: Any] {
        var json: [String: Any] = [
            "@odata.type": "#microsoft.graph.fileAttachment",
            "name": attachment.filename,
            "contentType": attachment.mimeType,
            "contentBytes": attachment.data.base64EncodedString(),
        ]
        inline?.write(into: &json)
        return json
    }

    // MARK: - Query Helpers

    private var selectFolderFields: String {
        "$select=id,displayName,unreadItemCount,totalItemCount,childFolderCount"
    }

    func topParam(_ n: Int) -> String { "$top=\(n)" }

    var orderByReceived: String { "$orderby=receivedDateTime desc" }
}

/// Message header with Exchange parent folder ID — used by the change reader to
/// tell whether a message is still in the folder it reads.
struct ExchangeMessageDetail: Sendable {
    let header: MessageHeaderInfo
    let parentFolderId: String
}

/// `ExchangeProvider.fetchMessageDetails`: one answer per id asked for.
struct ExchangeDetailBatch: Sendable {
    var details: [ExchangeMessageDetail] = []
    var gone: [String] = []
    var unreadable: [String] = []
    /// Those of `unreadable` the server answered with an error of its own (5xx).
    var serverErrors: Set<String> = []
    /// Id -> the status Graph answered it with (0: no answer in the batch).
    var unanswered: [String: Int] = [:]
}

// MARK: - Microsoft Graph API Response Models

private struct GraphFolderListResponse: Decodable {
    let value: [GraphFolder]
    let nextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
    }
}

private struct GraphFolder: Decodable {
    let id: String
    let displayName: String
    let unreadItemCount: Int?
    let totalItemCount: Int?
    let childFolderCount: Int?
    /// Present for a derived type only, such as `#microsoft.graph.mailSearchFolder`.
    let odataType: String?

    enum CodingKeys: String, CodingKey {
        case id, displayName, unreadItemCount, totalItemCount, childFolderCount
        case odataType = "@odata.type"
    }
}

private struct GraphMessageListResponse: Decodable {
    let value: [GraphMessage]
    /// Graph's own "there is more beyond this page". Decoded (it was previously
    /// dropped on the floor) because exhaustion is a statement about SERVER
    /// coverage and this is the server making it — see `FetchCoverage`.
    let odataNextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case odataNextLink = "@odata.nextLink"
    }
}

private struct GraphMessageIdListResponse: Decodable {
    let value: [GraphMessageRef]
    let odataNextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case odataNextLink = "@odata.nextLink"
    }
}

private struct GraphMessageRef: Decodable {
    let id: String
}

// Visible to tests via @testable import. Fields match Microsoft Graph API response schema.
// Codable (not just Decodable) so ExchangeProvider.parseGraphMessage can
// re-serialize and hand off to Shared/Parse/GraphParse.parseMessage.
// One JSON round-trip per message — small, and lets the shared parser be
// the single source of truth for main-app ExchangeProvider and the live
// Outlook NSE path through GraphAPI.messageMetadata / messageFull.
struct GraphMessage: Codable {
    let id: String
    let subject: String?
    let from: GraphRecipient?
    let toRecipients: [GraphRecipient]?
    let ccRecipients: [GraphRecipient]?
    let bccRecipients: [GraphRecipient]?
    let replyTo: [GraphRecipient]?
    let receivedDateTime: String?
    let isRead: Bool?
    let flag: GraphFlag?
    let hasAttachments: Bool?
    let internetMessageId: String?
    let conversationId: String?
    let categories: [String]?
    let bodyPreview: String?
    let body: GraphBody?
    let parentFolderId: String?
    /// Present only on a draft's own read (`readMessage(id:forDraft:)`).
    var lastModifiedDateTime: String? = nil
    /// Present only when the request expanded it (`GraphAPI.extendedPropertiesExpandParameter`).
    var singleValueExtendedProperties: [GraphExtendedProperty]? = nil

    /// PidTagLastVerbExecuted, when the request expanded it and Outlook has one.
    var lastVerbExecuted: Int? {
        singleValueExtendedProperties?
            .first { $0.id.caseInsensitiveCompare(GraphAPI.lastVerbPropertyId) == .orderedSame }
            .flatMap { $0.value.flatMap { Int($0) } }
    }
}

/// One single-value extended property of a Graph message (`id`, `value` as a string).
struct GraphExtendedProperty: Codable {
    let id: String
    let value: String?
}

// Visible to tests via @testable import.
struct GraphRecipient: Codable {
    let emailAddress: GraphEmailAddress?
}

// Visible to tests via @testable import.
struct GraphEmailAddress: Codable {
    let name: String?
    let address: String?
}

// Visible to tests via @testable import.
struct GraphFlag: Codable {
    let flagStatus: String?
}

// Visible to tests via @testable import (referenced by GraphMessage).
struct GraphBody: Codable {
    let contentType: String?
    let content: String?
}

struct GraphAttachmentListResponse: Decodable {
    let value: [GraphAttachmentMeta]
    let odataNextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case odataNextLink = "@odata.nextLink"
    }
}

struct GraphAttachmentMeta: Decodable {
    let id: String
    let name: String?
    let contentType: String?
    let size: Int?
    let isInline: Bool?
    /// Discriminator for polymorphic Attachment subtypes:
    /// `#microsoft.graph.fileAttachment`, `#microsoft.graph.itemAttachment`,
    /// `#microsoft.graph.referenceAttachment`. itemAttachment represents a
    /// nested message (the `.eml` equivalent) and needs $expand to get its
    /// envelope and body, or its files (`fetchAttachedEmailAttachments`).
    let odataType: String?

    enum CodingKeys: String, CodingKey {
        case id, name, contentType, size, isInline
        case odataType = "@odata.type"
    }
}

/// How a file sits in its item's body: `isInline` and the `contentId` the body's `cid:` link
/// names (Graph `fileAttachment` and `attachmentItem`, both optional properties). A file that
/// names neither is not given one.
struct GraphInlinePlacement: Sendable, Equatable {
    let isInline: Bool?
    let contentId: String?

    /// Nil when the attachment names neither, so nothing is written for it.
    init?(isInline: Bool?, contentId: String?) {
        let id = contentId?.isEmpty == false ? contentId : nil
        guard isInline != nil || id != nil else { return nil }
        self.isInline = isInline
        self.contentId = id
    }

    func write(into json: inout [String: Any]) {
        if let isInline { json["isInline"] = isInline }
        if let contentId { json["contentId"] = contentId }
    }
}

struct GraphAttachmentDetail: Decodable {
    let contentBytes: String?
    let contentId: String?
    let name: String?
    let odataType: String?

    enum CodingKeys: String, CodingKey {
        case contentBytes, contentId, name
        case odataType = "@odata.type"
    }
}

/// Response to `/messages/{id}/attachments/{attId}?$expand=`
/// `ExchangeProvider.attachedEmailEnvelopeExpand`: the attached email's envelope
/// and body, no attachments (measured). See `ExchangeProvider.fetchAttachedEmail`.
private struct GraphItemAttachmentExpanded: Decodable {
    let id: String
    let name: String?
    let contentType: String?
    let size: Int?
    let item: GraphExpandedMessageItem?
}

private struct GraphExpandedMessageItem: Decodable {
    let subject: String?
    let from: GraphRecipient?
    let toRecipients: [GraphRecipient]?
    let ccRecipients: [GraphRecipient]?
    let receivedDateTime: String?
    let body: GraphBody?
    let hasAttachments: Bool?
}

/// Response to `/messages/{id}/attachments/{attId}?$expand=`
/// `ExchangeProvider.attachedEmailPlainExpand`: the attached email with every
/// one of its attachments, each file with its bytes (measured; no `attachments`
/// key when it has none). Read only when the user opens the attached email or
/// one of its files.
private struct GraphAttachedEmailFiles: Decodable {
    let item: Item?

    struct Item: Decodable {
        let attachments: [File]?
        /// Not measured: if Graph pages the expanded list, the rest has no route.
        let attachmentsNextLink: String?

        enum CodingKeys: String, CodingKey {
            case attachments
            case attachmentsNextLink = "attachments@odata.nextLink"
        }
    }

    struct File: Decodable {
        let id: String
        let name: String?
        let contentType: String?
        let size: Int?
        let isInline: Bool?
        let contentBytes: String?
    }
}

/// One page of a Graph delta round (messages or mail folders).
struct GraphDeltaResponse<Record: Decodable>: Decodable {
    let value: [Record]
    let odataDeltaLink: String?
    let odataNextLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case odataDeltaLink = "@odata.deltaLink"
        case odataNextLink = "@odata.nextLink"
    }
}

/// One record of a message delta page. Only `id` is always present: a new
/// message carries every selected field, an updated one "at least the updated
/// properties", a removed one `@removed`. The selected fields are decoded where
/// the reader needs them (`ExchangeProviderChanges.swift`).
struct GraphDeltaMessage: Decodable {
    let id: String
    let removed: GraphRemoved?
    let receivedDateTime: String?
    let isRead: Bool?
    let flag: GraphFlag?
    let categories: [String]?

    enum CodingKeys: String, CodingKey {
        case id, receivedDateTime, isRead, flag, categories
        case removed = "@removed"
    }
}

/// One record of a mail-folder delta page.
struct GraphDeltaFolder: Decodable {
    let id: String
    let removed: GraphRemoved?
    let displayName: String?
    let unreadItemCount: Int?
    let totalItemCount: Int?
    /// Present for a derived type only, such as `#microsoft.graph.mailSearchFolder`.
    let odataType: String?

    enum CodingKeys: String, CodingKey {
        case id, displayName, unreadItemCount, totalItemCount
        case removed = "@removed"
        case odataType = "@odata.type"
    }
}

struct GraphRemoved: Decodable {
    let reason: String?
}

/// One item of a Graph `$batch` answer (`{"responses": [{"id", "status",
/// "body"}]}`), matched to its request by `id`. The body is kept as JSON bytes
/// for a second decode as the type its request asked for.
struct GraphBatchItem: Sendable {
    let id: String
    let status: Int
    let body: Data?

    /// The items of one `$batch` answer; throws when it is not one.
    static func decodeAll(_ data: Data) throws -> [GraphBatchItem] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responses = root["responses"] as? [[String: Any]] else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Graph $batch answer has no responses"))
        }
        return responses.compactMap { item in
            guard let id = item["id"] as? String, let status = item["status"] as? Int else { return nil }
            let body = item["body"].flatMap { value -> Data? in
                guard JSONSerialization.isValidJSONObject(value) else { return nil }
                return try? JSONSerialization.data(withJSONObject: value)
            }
            return GraphBatchItem(id: id, status: status, body: body)
        }
    }
}

/// #217: Outlook draft attachment upload (Graph "Attach large files to Outlook
/// messages"). A file added to a message has two documented edges, both "3 MB":
/// a single POST takes an attachment "under 3 MB" (message-post-attachments), and
/// `createUploadSession` refuses a file "smaller than 3 MB" with
/// `ErrorAttachmentSizeShouldNotBeLessThanMinimumSize`, for 3-150 MB. Neither page
/// gives the byte count. On a test mailbox on 2026-11-08, Graph accepted a file of
/// 3,100,000 bytes on both routes (HTTP 201 for the single POST and for
/// `createUploadSession`), so the gap #433 suspected between the two readings
/// (3,000,000 to 3,145,727 bytes) was not reproduced on either route. The threshold
/// stays a binary megabyte, the single POST's reading (Practical365 gives the
/// 150 MB maximum as 157,286,400 bytes, which suggests binary megabytes for these
/// limits). A file the service refuses on either path only fails its add, which is
/// retried and never deletes a file the draft holds.
enum ExchangeDraftConfig {
    static let singlePostAttachmentLimitBytes = 3 * 1024 * 1024
    /// Each PUT's byte range; Graph asks for under 4 MB per request.
    static let uploadChunkBytes = 3 * 1024 * 1024
    static let uploadHosts: Set<String> = ["outlook.office.com", "outlook.office365.com"]
}
