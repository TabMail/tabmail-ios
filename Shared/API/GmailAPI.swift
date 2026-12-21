/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Pure Gmail REST API calls. Consumed by both the main-app `GmailProvider`
/// (via `AccountAuthSource`) and `GmailNSEClient` (via `NSEAuthSource`).
///
/// No actor isolation, no caching, no GRDB. State only in the caller-supplied
/// `AuthedHTTP` (which holds an `AuthSource`). 401-retry is handled by
/// `AuthedHTTP`; rate-limit retry via `HTTPRetryPolicy.gmail`.
enum GmailAPI {
    private static let baseURL = "https://gmail.googleapis.com/gmail/v1/users/me"

    /// Max concurrent in-flight HTTP requests per Gmail account. Gmail enforces a
    /// per-USER concurrency cap (HTTP 429 "Too many concurrent requests for user",
    /// reason `rateLimitExceeded`, status `RESOURCE_EXHAUSTED`); fanning out a whole
    /// `messages.list` page (~50) of `messages.get?format=metadata` calls at once
    /// blew past it. 6 keeps strong parallelism (~6× over sequential — a 50-message
    /// folder still lands in ~3-4s) while staying well under the cap. Tunable.
    static let maxConcurrentRequests = 6

    /// How long the label menu waits for Gmail to create a label (and, when Gmail
    /// already has one by that name, to find it) before the gesture fails with
    /// `UserLabelCreationTimeoutError`. The user is waiting on the sheet.
    static let labelCreateTimeout: Duration = .seconds(10)

    /// `?format=metadata&metadataHeaders=...` query for `users.messages.get`.
    /// Single source of truth: both `GmailAPI.messageMetadata` (NSE-owned
    /// fetch path) and every `GmailProvider` call site that assembles the
    /// same URL inline must reference this string. Adding a header here
    /// propagates to every caller — prevents the "NSE has header X but
    /// main-app doesn't (or vice versa)" drift class that produced the
    /// 2026-04-19 duplicate-row bug's cousin risk.
    static let metadataQuery =
        "?format=metadata"
        + "&metadataHeaders=From&metadataHeaders=To&metadataHeaders=Cc&metadataHeaders=Bcc"
        + "&metadataHeaders=Subject&metadataHeaders=Date&metadataHeaders=Reply-To"
        + "&metadataHeaders=Message-Id&metadataHeaders=In-Reply-To&metadataHeaders=References"
        // `Received` is the display-date source on Gmail: `internalDate` is
        // the authored `Date:` for mail Google generates or relays itself
        // (its own DMARC reports, list traffic), which sorts new arrivals
        // weeks deep. See `GmailParse.parseMessage`.
        + "&metadataHeaders=Received"

    /// `?format=full` query (no metadataHeaders filter — format=full returns
    /// the complete MIME tree). Stored as a constant for symmetry with
    /// `metadataQuery`.
    static let fullQuery = "?format=full"

    /// `?format=minimal` query: id, thread and label ids only, no headers or body.
    static let minimalQuery = "?format=minimal"

    /// Records per `users.history.list` page: Gmail's documented maximum (the
    /// default is 100), to keep the number of round trips low.
    static let historyPageSize = 500

    /// Most `users.history.list` pages read in one call or one change pass.
    /// The app's change reader stops there and resumes after the last record
    /// it read on its next pass (`GmailProvider.readHistory`); a pass that took
    /// no record by then is refused like an expired history. The notification
    /// extension's `historyList` answers a longer history like an expired
    /// history id (nil): its cursor must never move past pages that were not
    /// read, and a cap that threw instead would fail the same way on every retry.
    static let historyMaxPages = 40

    /// Most history records, and most distinct changed messages, the
    /// notification extension's `historyList` takes on; a longer history is
    /// answered like an expired history id (nil), and reading stops at the page
    /// that crosses either bound. One record can name many messages (a
    /// conversation-wide archive or label change names each message in it), so
    /// the messages are counted, not only the records. The value is Gmail's
    /// default page size. The app's change reader has no such count: it reads
    /// record by record within its pass's time budget and resumes where it
    /// stopped on the next pass (`GmailProvider.readHistory`, #491).
    static let historyMaxChanges = 100

    /// `users.history.list` — incremental changes since `startHistoryId`, read
    /// whole. The notification extension's read; the app's change reader reads
    /// page by page (`historyPage`).
    /// `historyTypes` filters which events are returned (Gmail default = all four).
    /// `labelId` restricts to a single label (e.g. "INBOX"); pass nil for mailbox-wide.
    ///
    /// Follows `nextPageToken` until Gmail sends none ("If you receive no
    /// `nextPageToken` in the response, there are no updates to retrieve"), so
    /// the delta holds every record after `startHistoryId`. Its cursor is the
    /// FIRST page's `historyId`: a record newer than that is read again next
    /// time rather than skipped.
    ///
    /// Returns nil when Gmail responds 404 — the historyId has expired, callers
    /// must fall back to a full sync — and when the history holds more than
    /// `historyMaxChanges` records or names more than `historyMaxChanges`
    /// messages to fetch, or runs past `historyMaxPages` pages. Any
    /// other error throws.
    static func historyList(
        http: AuthedHTTP,
        startHistoryId: String,
        historyTypes: [String] = ["messageAdded", "messageDeleted", "labelAdded", "labelRemoved"],
        labelId: String? = nil
    ) async throws -> HistoryDelta? {
        var q: [String] = ["startHistoryId=\(startHistoryId)", "maxResults=\(historyPageSize)"]
        for t in historyTypes { q.append("historyTypes=\(t)") }
        if let labelId { q.append("labelId=\(labelId)") }
        var records: [[String: Any]] = []
        var changedMessageIds = Set<String>()
        var cursor: String?
        var pageToken: String?
        for _ in 0..<historyMaxPages {
            var pageQuery = q
            if let pageToken {
                guard let encoded = StrictPercentEncoding.component(pageToken) else {
                    throw HTTPError.invalidURL("history.list pageToken")
                }
                pageQuery.append("pageToken=\(encoded)")
            }
            let url = "\(baseURL)/history?" + pageQuery.joined(separator: "&")
            let res = try await http.requestAllowing404(url: url)
            if res.statusCode == 404 { return nil }
            guard let data = res.data,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HTTPError.networkError(statusCode: res.statusCode)
            }
            let pageRecords = json["history"] as? [[String: Any]] ?? []
            records.append(contentsOf: pageRecords)
            // The messages the delta fetches: added or relabelled ones.
            let page = GmailParse.parseHistory(["history": pageRecords])
            changedMessageIds.formUnion(page.added.map(\.providerMessageId))
            changedMessageIds.formUnion(page.labelsAdded.map(\.providerMessageId))
            changedMessageIds.formUnion(page.labelsRemoved.map(\.providerMessageId))
            if records.count > historyMaxChanges || changedMessageIds.count > historyMaxChanges { return nil }
            if cursor == nil { cursor = json["historyId"] as? String ?? "" }
            guard let next = json["nextPageToken"] as? String, !next.isEmpty else {
                return GmailParse.parseHistory(["historyId": cursor ?? "", "history": records])
            }
            pageToken = next
        }
        return nil
    }

    /// One `users.history.list` page after `startHistoryId` (`pageToken` nil =
    /// the first page), `historyPageSize` records at most, record by record.
    /// The app's change reader reads the history page by page with this and may
    /// stop after any record (`GmailProvider.readHistory`); the notification
    /// extension reads it whole through `historyList`. Nil when Gmail responds 404
    /// (the history id has expired; the caller runs a full sync). Any other
    /// error throws.
    static func historyPage(
        http: AuthedHTTP,
        startHistoryId: String,
        pageToken: String?,
        historyTypes: [String] = ["messageAdded", "messageDeleted", "labelAdded", "labelRemoved"]
    ) async throws -> HistoryPage? {
        var query: [String] = ["startHistoryId=\(startHistoryId)", "maxResults=\(historyPageSize)"]
        for t in historyTypes { query.append("historyTypes=\(t)") }
        if let pageToken {
            guard let encoded = StrictPercentEncoding.component(pageToken) else {
                throw HTTPError.invalidURL("history.list pageToken")
            }
            query.append("pageToken=\(encoded)")
        }
        let res = try await http.requestAllowing404(url: "\(baseURL)/history?" + query.joined(separator: "&"))
        if res.statusCode == 404 { return nil }
        guard let data = res.data,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HTTPError.networkError(statusCode: res.statusCode)
        }
        let records = (json["history"] as? [[String: Any]] ?? []).map { record in
            HistoryRecord(id: record["id"] as? String ?? "", changes: GmailParse.parseHistory(["history": [record]]))
        }
        let next = json["nextPageToken"] as? String
        return HistoryPage(
            historyId: json["historyId"] as? String ?? "", records: records,
            nextPageToken: next?.isEmpty == false ? next : nil)
    }

    /// `users.messages.get` with `format=metadata` — headers only, no body.
    /// Fast path for notification scaffolding before body fetch.
    ///
    /// Returns the parsed `MessageMetadata` plus the raw JSON dict so callers
    /// can read headers in their original form. The NSE staging path needs
    /// the raw RFC 2822 recipient strings (`"Name" <addr>, …`) to match the
    /// byte-identical format main-app `GmailProvider.parseGmailMessage`
    /// writes to GRDB — otherwise sync's UPDATE pass over the same row
    /// produces a write delta every push.
    static func messageMetadata(http: AuthedHTTP, id: String) async throws -> (MessageMetadata, [String: Any]) {
        let url = "\(baseURL)/messages/\(id)\(metadataQuery)"
        let data = try await http.get(url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = GmailParse.parseMessage(json) else {
            throw HTTPError.networkError(statusCode: 0)
        }
        return (metadata, json)
    }

    /// `users.messages.get` with `format=full` — both metadata and body.
    /// Uses shared `BodyRenderer` for canonical `RenderedBody`. Caller may supply
    /// an attachment fetcher (main app) or omit it (NSE — CIDs stay unresolved).
    static func messageFull(
        http: AuthedHTTP,
        id: String,
        contentKey: ContentKey? = nil,
        attachmentFetcher: BodyRenderer.AttachmentFetcher? = nil,
        icsRenderer: BodyRenderer.ICSRenderer? = nil
    ) async throws -> (MessageMetadata, RenderedBody) {
        let url = "\(baseURL)/messages/\(id)\(fullQuery)"
        let data = try await http.get(url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = GmailParse.parseMessage(json) else {
            throw HTTPError.networkError(statusCode: 0)
        }

        // Fetch CID inline images referenced in the HTML body. Gmail's
        // `messages.get?format=full` returns inline image metadata on the
        // part tree, but the actual bytes live
        // behind a separate `users.messages.attachments.get` call (unless
        // the part is small enough that Gmail inlines the base64url data
        // on `body.data`). Pre-fetching here gives the NSE-staged body
        // `hasUnresolvedCIDs = false` so `MessageBody` persists and the main
        // app doesn't re-fetch the body on first open. Capped at the shared
        // `BodyRenderer.maxInlineImages`.
        let inline = await fetchInlineImagesIfAny(http: http, messageId: id, json: json)

        // Body parts. `extractHTML`/`extractTextPlain` read only inline `body.data`;
        // Gmail returns LARGE parts as `body.attachmentId` instead. Fetch those —
        // matching main-app `GmailProvider.extractBodyWithFallback` — so a large
        // text/html body isn't dropped and the email staged as plaintext on the push
        // route (the rare "HTML rendered as plaintext" divergence).
        var rawHTML = GmailParse.extractHTML(from: json)
        var rawText = GmailParse.extractTextPlain(from: json)
        if rawHTML == nil, let attId = GmailParse.bodyAttachmentId(from: json, wantedMime: "text/html") {
            // HTML is the display body — propagate on failure (caller returns nil →
            // no degraded body staged → main app refetches). Never fall back to text.
            let bytes = try await attachment(http: http, messageId: id, attachmentId: attId)
            rawHTML = String(data: bytes, encoding: .utf8)
        }
        if rawText == nil, let attId = GmailParse.bodyAttachmentId(from: json, wantedMime: "text/plain") {
            // Plain text is secondary (snippet/FTS) and BodyRenderer can derive it
            // from the HTML, so a miss here is best-effort — don't fail the fetch.
            if let bytes = try? await attachment(http: http, messageId: id, attachmentId: attId) {
                rawText = String(data: bytes, encoding: .utf8)
            }
        }

        let ingredients = RawBodyIngredients(
            rawHTML: rawHTML,
            rawText: rawText,
            attachments: Self.listing(GmailParse.extractAttachmentRefs(from: json), adding: inline.unshowable),
            inlineImages: inline.images,
            icsData: nil
        )
        // Bind the inline-image writer once per render — same factory that
        // IMAP and Graph paths use, so behavior is identical across providers
        // *and* across targets (main app + NSE). `contentKey == nil` (compose
        // preview, tooltip, etc.) → no writer → data URIs.
        let inlineImageWriter: BodyRenderer.InlineImageWriter? =
            contentKey.map { BodyAssetStore.makeInlineImageWriter(forContentKey: $0) }
        let rendered = await BodyRenderer.render(
            ingredients: ingredients,
            attachmentFetcher: attachmentFetcher,
            icsRenderer: icsRenderer,
            inlineImageWriter: inlineImageWriter
        )
        return (metadata, rendered)
    }

    /// Fetch raw attachment bytes for a Gmail message. Used during inline
    /// image resolution in `messageFull` — Gmail returns inline image parts
    /// as separate attachments (not inline on the payload JSON).
    static func attachment(http: AuthedHTTP, messageId: String, attachmentId: String) async throws -> Data {
        let url = "\(baseURL)/messages/\(messageId)/attachments/\(attachmentId)"
        let data = try await http.get(url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let b64url = json["data"] as? String,
              let bytes = GmailParse.decodeBase64URLToData(b64url) else {
            throw HTTPError.networkError(statusCode: 0)
        }
        return bytes
    }

    /// Resolve CID inline images for a parsed Gmail `messages.get?format=full`
    /// response. Mirror of `GmailProvider.fetchInlineImages` — prefers the
    /// inline base64url body when Gmail returned it (small images), else
    /// fetches the attachment bytes. Errors on any single image are logged
    /// and skipped; the renderer will simply leave that `cid:` ref unresolved.
    ///
    /// ⚠️ `4dafe4a32`'s message attributes the sentence above to
    /// `GmailProvider.fetchInlineImages`'s doc ("whose own doc calls this function
    /// the mirror"). That doc is one line and says nothing of the kind — the
    /// sentence is this one. Correcting it here because the commit cannot be
    /// amended and this is where a reader checking the attribution lands.
    private static func fetchInlineImagesIfAny(
        http: AuthedHTTP,
        messageId: String,
        json: [String: Any]
    ) async -> (images: [InlineImageRef], unshowable: [AttachmentRef]) {
        let meta = GmailParse.extractInlineImageRefs(from: json)
        // An image the body can never show (no Content-ID, past the cap, a failed
        // download) is listed, so every inline image is shown or listed (#831).
        var unshowable = GmailParse.extractUnnamedImageFiles(from: json)
            + meta.dropFirst(BodyRenderer.maxInlineImages).compactMap(\.file)
        var out: [InlineImageRef] = []
        for item in meta.prefix(BodyRenderer.maxInlineImages) {
            if let b64 = item.inlineBase64URL, let data = GmailParse.decodeBase64URLToData(b64) {
                out.append(InlineImageRef(contentId: item.contentId, contentType: item.contentType, data: data, file: item.file))
                continue
            }
            guard let attId = item.attachmentId else { continue }
            do {
                let bytes = try await attachment(http: http, messageId: messageId, attachmentId: attId)
                out.append(InlineImageRef(contentId: item.contentId, contentType: item.contentType, data: bytes, file: item.file))
            } catch {
                if let file = item.file { unshowable.append(file) }
                // `item.contentId` is the sender's raw `Content-ID` header value.
                // `GmailParse.extractInlineImageRefs` only trims at the ENDS
                // (whitespace/newlines, then `<>`, then whitespace/newlines again),
                // so an INTERIOR CR/LF/U+2028 survives into this line-oriented sink
                // and forges a plausible extra diagnostic line. Twin of the
                // `GmailProvider.fetchInlineImages` sink this function mirrors.
                //
                // Debug-gated per global rule 12 by `#if DEBUG` rather than
                // `DebugModeManager.isLoggingEnabled()`, because `Shared/` also
                // compiles into the notification-service extension, where
                // `DebugModeManager` does not exist — the same constraint
                // `Shared/Parse/IMAPFetchMapping.swift` and
                // `Shared/Persistence/BodyAssetStore.swift` document at their
                // `#if DEBUG` prints.
                //
                // ⚠️ KNOWN RESIDUAL, recorded rather than fixed: `item.contentId`
                // is still UNESCAPED here, so in a DEBUG build the forged line is
                // still possible. The escaper — `DebugModeManager.escapedForLogLine`
                // — lives in the app target and is not visible from `Shared/`;
                // closing this means moving the escaper into `Shared/`, a wider
                // change than this fix. Release builds no longer emit the line at
                // all, which is the half that was reaching users — in BOTH targets,
                // since `project.yml` puts `Shared/` in `TabMail` and
                // `TabMailNotificationService`.
                #if DEBUG
                print("[GmailAPI] Inline image fetch failed for \(item.contentId): \(error)")
                #endif
            }
        }
        return (out, unshowable)
    }

    /// `listed` plus each file of `adding` whose attachment id it does not list
    /// already (a named inline image is in both).
    static func listing(_ listed: [AttachmentRef], adding: [AttachmentRef]) -> [AttachmentRef] {
        var out = listed
        for file in adding where !out.contains(where: { $0.section == file.section }) {
            out.append(file)
        }
        return out
    }
}
