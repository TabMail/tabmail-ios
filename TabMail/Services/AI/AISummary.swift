/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Main app's SummaryResult — wraps the shared AIResponseParser.SummaryResult.
/// Conforms to Sendable for async processing in the main app.
/// Its texts are the stored form: each value the request hid stays its token, and `values` holds the entries for
/// them. They are stored as they are, and a request that sends them again sends them as `.encoded`.
struct SummaryResult: Sendable {
    let blurb: String?
    let todos: String?
    let reminderDate: String?
    let reminderTime: String?
    let reminderContent: String?
    /// The email as a short text message (`MessageHeader.summaryTextMessage`).
    let textMessage: String?
    /// The entries for the tokens the texts above hold; empty for an answer to a request that hid nothing.
    let values: PrivacyValues

    /// `values` has no default: a summary read back from a stored row passes the row's entries, and fresh text passes
    /// `.empty`, so no request sends a stored summary's tokens as literals.
    init(blurb: String?, todos: String?, reminderDate: String?, reminderTime: String?, reminderContent: String?, textMessage: String?,
         values: PrivacyValues) {
        self.blurb = blurb; self.todos = todos
        self.reminderDate = reminderDate; self.reminderTime = reminderTime; self.reminderContent = reminderContent
        self.textMessage = textMessage
        self.values = values
    }

    init(from shared: AIResponseParser.SummaryResult, values: PrivacyValues) {
        self.blurb = shared.blurb; self.todos = shared.todos
        self.reminderDate = shared.reminderDate; self.reminderTime = shared.reminderTime; self.reminderContent = shared.reminderContent
        self.textMessage = shared.textMessage
        self.values = values
    }

    static let empty = SummaryResult(blurb: nil, todos: nil, reminderDate: nil, reminderTime: nil, reminderContent: nil, textMessage: nil, values: .empty)
}

extension AIService {

    // MARK: - Summary Generation

    func generateSummary(
        subject: String,
        from: String,
        fromAddress: String,
        date: Date,
        bodyText: String,
        htmlContent: String?,
        userName: String,
        kbText: PrivacyEncodedText,
        recipientStatus: String = "",
        isSentByUser: Bool = false
    ) async throws -> SummaryResult {
        guard !disableLLMCalls else {
            return .empty
        }

        // Shared prompt variable assembly (single source of truth — also used by NSE).
        let metadata = MessageMetadata(
            providerMessageId: "", threadId: nil, rfc822MessageId: nil,
            inReplyTo: nil, references: [],
            from: EmailAddress(name: from, email: fromAddress),
            to: [], cc: [], bcc: [], replyTo: nil,
            subject: subject, date: date, snippet: "",
            isRead: false, isFlagged: false, hasAttachments: false,
            providerLabels: [],
            folderPath: nil
        )
        let body = RenderedBody(
            htmlContent: htmlContent, textContent: bodyText,
            attachments: [], icsText: nil, hasUnresolvedCIDs: false, hasUnresolvedICS: false
        )
        let account = AccountContext(userName: userName, kbText: kbText, actionPrompt: PrivacyEncodedText(text: "", values: .empty))
        let rawVars = PromptVariables.summaryVariables(
            metadata: metadata, body: body, account: account, recipientStatus: recipientStatus,
            isSentByUser: isSentByUser
        )
        let vars: [String: JSONValue] = rawVars.mapValues { JSONValue.fromAny($0) }

        let message = CompletionsMessage(
            role: "system",
            content: "system_prompt_summary",
            vars: vars
        )

        let timezone = TimeZone.current.identifier
        let request = CompletionsRequest(
            messages: [message],
            client_timezone: timezone,
            disable_tools: false  // TB sends disableTools: false for summary (tools enabled)
        )

        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[AIService] Summary payload: subjectLen=\(subject.count), fromLen=\(from.count), date=\(rawVars["email_date"] ?? "?"), body.len=\(bodyText.count), noReply=\(rawVars["is_noreply_address"] ?? "?"), unsub=\(rawVars["has_unsubscribe_link"] ?? "?"), recipient_status=\(recipientStatus.isEmpty ? "omitted" : "\"\(recipientStatus)\" (SENT)")") }

        // Single attempt — failed messages stay unprocessed and get re-queued
        // on the next sync cycle (natural retry via queue loop).
        let llmT0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Summary LLM START (body.len=\(bodyText.count))")
        let response: CompletionsResponse
        do {
            response = try await backend.sendCompletions(
                request, privacy: try PrivacyExchange.fresh(.json { AIResponseParser.jsonObject($0) }))
        } catch is AIOffError {
            // AI was turned off while this waited to be sent: end as the check above does.
            BackgroundSyncLogger.logAIProcessing("Summary not sent: AI turned off")
            return .empty
        }
        let llmElapsed = Int((CFAbsoluteTimeGetCurrent() - llmT0) * 1000)
        BackgroundSyncLogger.logAIProcessing("Summary LLM END in \(llmElapsed)ms")

        guard let rawText = response.assistant else {
            BackgroundSyncLogger.logDebug("[AIService] Summary: no assistant text in response")
            return .empty
        }

        // Decoded as sent: the reply is JSON (protocol 2.0.0), so rewriting characters first, as
        // the labelled text once was, can break it (curly quotes become bare ASCII quotes inside
        // a JSON string). The NSE parses the same text the same way.
        // Parsed from the stored form: an answer to a flagged request keeps each hidden value as its token, with
        // its entries; one to a request that hid nothing is stored as it came.
        let encoded = response.privacyEncoded?.assistant
        let summary = parseSummaryResponse(encoded?.text ?? rawText, values: encoded?.values ?? .empty)
        if summary.blurb?.isEmpty ?? true { try response.refuseUnreadable() }
        return summary
    }

    // MARK: - Response Parsing

    /// Delegates to shared AIResponseParser — single source of truth for both main app and NSE.
    func parseSummaryResponse(_ text: String, values: PrivacyValues = .empty) -> SummaryResult {
        SummaryResult(from: AIResponseParser.parseSummaryResponse(text), values: values)
    }
}
