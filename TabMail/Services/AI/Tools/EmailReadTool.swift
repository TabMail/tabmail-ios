/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Client-side `email_read` tool matching TB addon's `email_read.js`.
/// Returns full email content (headers + body) for a given unique_id.
/// Registered in `ToolRegistry` at app startup.
struct EmailReadTool: AgentTool, Sendable {
    let name = "email_read"
    private let ctx: ToolContext

    init(context: ToolContext? = nil) {
        self.ctx = context ?? ToolContext()
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // Parse unique_id (numeric ID from ChatIdTranslator)
        let numericId: Int
        if let n = arguments["unique_id"]?.wholeNumber {
            numericId = n
        } else if case .string(let s) = arguments["unique_id"], let n = Int(s) {
            numericId = n
        } else {
            return #"{"error": "invalid or missing unique_id"}"#
        }

        // Resolve numeric ID to real MessageHeader ID
        let translator = ctx.translator
        guard let realId = await translator.toRealId(numericId) else {
            BackgroundSyncLogger.logDebug("[EmailReadTool] Failed to resolve numeric id \(numericId)")
            return #"{"error": "message not found for the given unique_id"}"#
        }

        // Fetch MessageHeader from GRDB
        guard var header: MessageHeader = try await ctx.db.read({ db in
            try MessageHeader.fetchOne(db, key: realId)
        }) else {
            BackgroundSyncLogger.logDebug("[EmailReadTool] MessageHeader not found for realId=\(realId)")
            return #"{"error": "message not found"}"#
        }

        // Demo boundary (ADR-IOS-038): never read across the demo/real line
        // (stale ChatIdTranslator numeric IDs can reference the other side).
        guard DemoToolGuard.headerAccessible(header) else {
            BackgroundSyncLogger.logDebug("[EmailReadTool] Blocked cross-boundary access to \(realId.prefix(30))")
            return #"{"error": "message not found"}"#
        }

        var (body, text) = try await stored(header)
        // Neither the page nor the text is on the phone: loaded as opening the email does, but only for a chat on the
        // screen. The reply written for new mail by itself reads emails too: it loads none, and so starts no other.
        var isMissing = body == nil && text == nil
        if isMissing, invocation.uiSink != nil {
            do {
                try await ctx.loadBody(header)
                let loaded = try await stored(header)
                // Checked after the read: a row that moved meanwhile, or can't be shown to be the email that was asked for,
                // lends no text.
                if let now = try await ctx.db.read({ [header] db in
                    try AIWriteTarget.stillHolds(header, db: db) ? MessageHeader.fetchOne(db, key: realId) : nil
                }) {
                    header = now
                    (body, text) = loaded
                    isMissing = false
                }
            } catch {
                // The answer was ended, and the load with it.
                try Task.checkCancellation()
                BackgroundSyncLogger.logDebug("[EmailReadTool] Text not loaded for \(realId.prefix(30)): \(DebugModeManager.escapedForLogLine(String(describing: error)))")
            }
        }
        // An email that came without words reads as its preview, one whose text did not come says so.
        let bodyText = text ?? (isMissing ? Self.notLoaded(preview: header.snippet) : header.snippet)

        // Format output matching TB's email_read.js format
        var lines: [String] = []
        lines.append("unique_id: \(numericId)")
        lines.append("date: \(ToolFormatters.formatDate(header.date))")
        lines.append("from: \(ToolFormatters.formatFrom(header))")
        lines.append("to: \(header.to)")
        lines.append("cc: \(header.cc)")
        lines.append("subject: \(header.subject.isEmpty ? "(No subject)" : header.subject)")
        lines.append("has_attachments: \(header.hasAttachments ? "yes" : "no")")
        lines.append("replied: \(header.isReplied ? "yes" : "no")")
        lines.append("body:")
        lines.append(bodyText)

        // Include attachment metadata if available
        if let attachments = body?.attachments, !attachments.isEmpty {
            lines.append("")
            lines.append("attachments:")
            for att in attachments {
                lines.append("  - \(att.filename) (\(att.contentType), \(att.size) bytes)")
            }
        }

        BackgroundSyncLogger.logDebug("[EmailReadTool] Returning content for numericId=\(numericId) realId=\(realId.prefix(30)) bodyLen=\(bodyText.count)")
        return lines.joined(separator: "\n")
    }

    /// What the phone has of the email: its page, and its text for the model. The page is an evictable display cache, for
    /// older messages often absent while the full text is still in the search index, so that one is read next.
    private func stored(_ header: MessageHeader) async throws -> (page: MessageBody?, text: String?) {
        let page = try await ctx.db.read { db in try MessageBody.fetchOne(db, key: header.id) }
        if let html = page?.htmlContent, !html.isEmpty { return (page, EmailFilter.htmlToPlainText(html)) }
        guard let indexed = try? await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: header.id)), !indexed.isEmpty,
              // The row is checked again after the FTS read: one now holding another email refuses the body.
              (try? await ctx.db.read({ db in try AIWriteTarget.stillHolds(header, db: db) })) == true else { return (page, nil) }
        return (page, indexed)
    }

    private static func notLoaded(preview: String) -> String {
        "(this email's text could not be loaded)" + (preview.isEmpty ? "" : "\npreview: \(preview)")
    }
}
