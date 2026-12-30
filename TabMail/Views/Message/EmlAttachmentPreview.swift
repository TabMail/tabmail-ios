/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import QuickLook

/// Sheet that previews an embedded `.eml` attachment as a proper message card.
///
/// The envelope (subject, from, date, to/cc) is rendered natively in SwiftUI from
/// `data-*` attributes on the `.tm-eml-section` marker — no HTML duplicate. The
/// body is the attached email's own section, cut out of the stored `MessageBody.htmlContent`
/// or built from what the tap downloaded, re-rendered by the same
/// `AutoSizingHTMLView` used for the main message (quote-collapse, dark-mode,
/// cleanup-JS, and table-block CSS all apply identically).
///
/// Nested attachments (files inside the `.eml`, e.g. a PDF attached to a forwarded
/// email) are surfaced HERE — not in the parent message's attachment list — so the
/// user sees each attachment in the context of the message that actually carries
/// it. Tapping a nested attachment uses the same fetchAttachment + QuickLook flow
/// that `AttachmentListView` uses for regular attachments.
///
/// When the attached email's files are not in the message's list
/// (`AttachmentInfo.filesListedOnOpen`), `listFiles` lists them once each time
/// the sheet opens; a failure is shown in the strip, and opening the email
/// again lists them again.
struct EmlAttachmentPreview: View {
    let html: String
    let filename: String
    let nestedAttachments: [AttachmentInfo]
    /// Lists the attached email's files when they are listed on open; `nil`
    /// when they are `nestedAttachments`.
    let listFiles: (() async throws -> [AttachmentInfo])?
    let parentMessage: MessageHeader
    /// The files of `parentMessage`: the attached email is one of them.
    let emailFiles: [AttachmentInfo]
    let onDismiss: () -> Void

    /// What listing the files on open produced.
    enum FilesOnOpen {
        case listed([AttachmentInfo])
        /// The message shown to the user.
        case failed(String)
    }

    static let filesFailedMessage = "Couldn't load this email's attachments. Open it again to retry."
    static let filesFailedOfflineMessage = "Couldn't load this email's attachments. Check your connection, then open it again."

    /// Parsed once on init — envelope metadata carried on the marker div.
    private let metadata: EmailFilter.EmlSectionMetadata?

    @State private var downloadingSection: String?
    @State private var downloadedFiles: [String: URL] = [:]
    @State private var previewURL: URL?
    @State private var error: String?
    @State private var listedFiles: [AttachmentInfo] = []
    @State private var listingFiles = false
    @State private var filesError: String?

    private let manager = AccountManager.shared

    init(
        html: String,
        filename: String,
        nestedAttachments: [AttachmentInfo] = [],
        listFiles: (() async throws -> [AttachmentInfo])? = nil,
        parentMessage: MessageHeader,
        emailFiles: [AttachmentInfo],
        onDismiss: @escaping () -> Void
    ) {
        self.html = html
        self.filename = filename
        self.nestedAttachments = nestedAttachments
        self.listFiles = listFiles
        self.parentMessage = parentMessage
        self.emailFiles = emailFiles
        self.onDismiss = onDismiss
        self.metadata = EmailFilter.parseEmlSectionMetadata(html: html, filename: filename)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    Divider()
                        .padding(.horizontal)
                        .padding(.vertical, 10)
                    // P1d / plan §10.1 C5 — THE EXPLICIT CHOICE for this call site is
                    // "local assets are unavailable": `bodyContentKey` is deliberately
                    // nil, so no `BodyAssetSchemeHandler` is registered.
                    //
                    // ⚠️ MEASURED 2026-08-12, and it CONTRADICTS the plan's grading. §10.1
                    // C5 graded this path "LIKELY-provenance-free — the attachment's own
                    // bytes, not the persisted parent body — confirm during
                    // implementation". Confirmed FALSE: `AttachmentListView` cuts the
                    // attached email's section out of its own `bodyHtml`, and both
                    // `AttachmentListView(...)` call sites in `MessageCardView` pass
                    // `bodyHtml: body.htmlContent` — the persisted parent
                    // `MessageBody.htmlContent`. Only an attached email without a stored
                    // section is built from downloaded bytes (#1827). So this sheet is
                    // provenance-BEARING and can carry `tabmail-asset://` refs.
                    //
                    // That is not a P1d regression either: this call site has never passed
                    // a headerId, so no handler was registered here on shipped code and
                    // those refs already fail closed — the same pre-existing shape as the
                    // compose quote (§11.1). Carrying the parent's `MessageBody.id` here
                    // would CHANGE behaviour (broken images would start loading), which
                    // the standing "no behaviour changes, just security" directive puts
                    // out of scope for this commit.
                    AutoSizingHTMLView(html: html, previewFilename: filename)
                    if !shownFiles.isEmpty || listingFiles || filesError != nil {
                        nestedAttachmentStrip
                            .padding(.horizontal)
                            .padding(.top, 12)
                    }
                }
                .padding(.top, 12)
            }
            .background(Theme.cardBackground)
            // The LABEL. `filename` itself must stay RAW everywhere else on
            // this view — `AutoSizingHTMLView(previewFilename:)` and
            // `parseEmlSectionMetadata` MATCH it against the `data-filename`
            // attribute the renderer wrote from the same MIME parameter, so
            // labelling it there would stop the section from being found. Only
            // the human-readable title is checked.
            .navigationTitle(AttachmentFilename.displayLabel(filename))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { onDismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .quickLookPreview($previewURL)
        .task { await listFilesOnOpen() }
    }

    private var shownFiles: [AttachmentInfo] { nestedAttachments + listedFiles }

    private func listFilesOnOpen() async {
        guard let listFiles else { return }
        listingFiles = true
        switch await Self.filesOnOpen(listFiles) {
        case .listed(let files): listedFiles = files
        case .failed(let message): filesError = message
        }
        listingFiles = false
    }

    /// Lists the attached email's files with `list`; a failure becomes the
    /// message the strip shows, never an empty list.
    static func filesOnOpen(_ list: () async throws -> [AttachmentInfo]) async -> FilesOnOpen {
        do {
            return .listed(try await list())
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[EmlNestedAttachment] Listing failed: \(DebugModeManager.escapedForLogLine(String(describing: error)))")
            }
            return .failed(SyncEngine.isConnectionError(error) ? filesFailedOfflineMessage : filesFailedMessage)
        }
    }

    // MARK: - Native header (mirrors MessageCardView.expandedHeaderDetails)

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let from = metadata?.from {
                Text(MessageViewHelpers.extractNames(from))
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.textPrimary)
            }
            if let date = metadata?.date {
                Text(MessageViewHelpers.formatExpandedDate(date))
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let to = metadata?.toList, !to.isEmpty {
                Text("To: \(MessageViewHelpers.extractNames(to))")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let cc = metadata?.ccList, !cc.isEmpty {
                Text("Cc: \(MessageViewHelpers.extractNames(cc))")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let subject = metadata?.subject {
                Text(subject)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
    }

    // MARK: - Nested attachment strip

    @ViewBuilder
    private var nestedAttachmentStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Attachments")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(Theme.textSecondary)
            if listingFiles {
                ProgressView().controlSize(.small)
            }
            if let filesError {
                Text(filesError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            ForEach(shownFiles, id: \.section) { attachment in
                HStack(spacing: 10) {
                    Image(systemName: iconName(for: attachment.contentType))
                        .font(.body)
                        .foregroundStyle(Theme.accent)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        // The LABEL — same reason as the top-level attachment
                        // row in `AttachmentListView`: the raw value is a
                        // sender-authored MIME parameter, and a bidi override or
                        // mark in it makes this label claim a type the bytes do
                        // not have. See `AttachmentFilename.displayLabel`.
                        Text(AttachmentFilename.displayLabel(attachment.filename))
                            .font(.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if attachment.size > 0 {
                            Text(formatSize(attachment.size))
                                .font(.caption2)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Spacer()
                    if downloadingSection == attachment.section {
                        ProgressView().controlSize(.small)
                    } else if downloadedFiles[attachment.section] != nil {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(.green)
                    } else {
                        Image(systemName: "arrow.down.circle")
                            .font(.body)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
                .background(Theme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture {
                    if let existing = downloadedFiles[attachment.section] {
                        previewURL = existing
                    } else {
                        downloadAndPreview(attachment)
                    }
                }
                .disabled(downloadingSection != nil)
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func downloadAndPreview(_ attachment: AttachmentInfo) {
        downloadingSection = attachment.section
        error = nil
        Task {
            await downloadAndPreview(attachment, fetch: fetchFile)
            downloadingSection = nil
        }
    }

    func fetchFile(_ file: AttachmentInfo) async throws -> Data {
        try await manager.fetchAttachment(for: parentMessage, section: file.section, among: emailFiles, encoding: file.encoding)
    }

    /// Fetch → disk → preview, with the fetch supplied by the caller.
    ///
    /// `fetch` is required rather than defaulted: this is the only place a nested
    /// `.eml` attachment reaches the filesystem, and a seam that could be omitted
    /// would let a test silently exercise the live account instead of the write
    /// path it means to pin.
    func downloadAndPreview(
        _ attachment: AttachmentInfo,
        fetch: (AttachmentInfo) async throws -> Data
    ) async {
        // Refused BEFORE the fetch, for the same reason as the top-level row in
        // `AttachmentListView.downloadAndPreview`: the staged file's last path
        // component is this name, the stager will not create an attempt for a name
        // `AttachmentFilename` refuses, and fetching bytes nothing can open costs
        // the user data for nothing. The strip already reads
        // `AttachmentFilename.unsupportedLabel` for this attachment.
        guard AttachmentFilename.isSafeFileComponent(attachment.filename) else {
            error = AttachmentFilename.unsupportedMessage
            return
        }
        do {
            let data = try await fetch(attachment)
            // `attachment.filename` is a raw MIME parameter authored by whoever
            // sent the `.eml`, so it may carry path separators — joining it onto
            // a directory lets it escape (`../Library/Application Support/TabMail/
            // tabmail.sqlite` overwrites the live GRDB store). The stager reduces
            // it to a single path component under a fresh per-attempt directory,
            // the same guard `AttachmentListView` already applies to top-level
            // attachments, and the per-attempt UUID also keeps repeated downloads
            // of one attachment from overwriting the bytes a live preview reads.
            //
            // `messageId:` is `parentMessage.id` because that is the identity
            // these bytes were fetched under — `fetchAttachment(for: parentMessage,
            // section:)` — so the staging namespace is the same content key the
            // sibling call site uses. The nested part is distinguished by
            // `section`, which the stager deliberately keeps out of the namespace.
            let fileURL = try AttachmentPreviewStager.stage(
                data: data,
                messageId: parentMessage.id,
                originalFilename: attachment.filename
            )
            downloadedFiles[attachment.section] = fileURL
            previewURL = fileURL
        } catch {
            self.error = AttachmentListView.downloadFailure(error)
            if DebugModeManager.isLoggingEnabled() {
                // `error` can carry a server- or sender-supplied path, and `print`
                // is a line-oriented sink: see `DebugModeManager.escapedForLogLine`.
                BackgroundSyncLogger.logDebug("[EmlNestedAttachment] Download failed: \(DebugModeManager.escapedForLogLine(String(describing: error)))")
            }
        }
    }

    private func iconName(for contentType: String) -> String {
        let lower = contentType.lowercased()
        if lower.hasPrefix("message/rfc822") { return "envelope" }
        if lower.hasPrefix("image/") { return "photo" }
        if lower.hasPrefix("video/") { return "film" }
        if lower.hasPrefix("audio/") { return "waveform" }
        if lower.contains("pdf") { return "doc.richtext" }
        if lower.contains("zip") || lower.contains("compressed") { return "doc.zipper" }
        if lower.contains("spreadsheet") || lower.contains("excel") { return "tablecells" }
        if lower.contains("presentation") || lower.contains("powerpoint") { return "rectangle.on.rectangle" }
        if lower.contains("word") || lower.contains("document") { return "doc.text" }
        if lower.contains("calendar") { return "calendar" }
        return "doc"
    }

    private func formatSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }
}
