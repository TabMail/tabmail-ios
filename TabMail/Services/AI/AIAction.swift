/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension AIService {

    // MARK: - Action Classification

    func classifyAction(
        subject: String,
        from: String,
        fromAddress: String,
        bodyText: String,
        htmlContent: String?,
        summary: SummaryResult,
        userName: String,
        actionPrompt: PrivacyEncodedText,
        recipientStatus: String
    ) async throws -> ActionTag? {
        guard !disableLLMCalls else { return nil }

        // Shared prompt variable assembly (single source of truth — also used by NSE).
        let metadata = MessageMetadata(
            providerMessageId: "", threadId: nil, rfc822MessageId: nil,
            inReplyTo: nil, references: [],
            from: EmailAddress(name: from, email: fromAddress),
            to: [], cc: [], bcc: [], replyTo: nil,
            subject: subject, date: Date(), snippet: "",
            isRead: false, isFlagged: false, hasAttachments: false,
            providerLabels: [],
            folderPath: nil
        )
        let body = RenderedBody(
            htmlContent: htmlContent, textContent: bodyText,
            attachments: [], icsText: nil, hasUnresolvedCIDs: false, hasUnresolvedICS: false
        )
        let account = AccountContext(userName: userName, kbText: PrivacyEncodedText(text: "", values: .empty), actionPrompt: actionPrompt)
        let summaryCtx = SummaryContext(blurb: summary.blurb, todos: summary.todos)
        var rawVars = PromptVariables.actionVariables(
            metadata: metadata, body: body, summary: summaryCtx, account: account,
            recipientStatus: recipientStatus
        )
        // The summary goes out in its stored form: its tokens carried with their entries, so the filter sends them
        // as they are and a value repeated in the email is hidden under the same id. Read as plain text, a token would
        // go out as a literal.
        for (key, text) in [("summary", summary.blurb), ("todo", summary.todos)] {
            if let text { rawVars[key] = PrivacyEncodedText(text: text, values: summary.values) }
        }
        let vars: [String: JSONValue] = rawVars.mapValues { JSONValue.fromAny($0) }

        let message = CompletionsMessage(
            role: "system",
            content: "system_prompt_action",
            vars: vars
        )

        let request = CompletionsRequest(
            messages: [message],
            client_timezone: nil,
            disable_tools: true
        )

        if DebugModeManager.isLoggingEnabled() {
            let isNoReply = EmailFilter.isNoReply(fromAddress)
            let hasUnsubscribe = EmailFilter.hasUnsubscribeLink(htmlContent)
            BackgroundSyncLogger.logDebug("[AIService] Action payload: subjectLen=\(subject.count), fromLen=\(from.count), body.len=\(bodyText.count), noReply=\(isNoReply), unsub=\(hasUnsubscribe), todoLen=\(summary.todos?.count ?? 0), summaryLen=\(summary.blurb?.count ?? 0), recipient_status=\(recipientStatus.isEmpty ? "omitted" : "\"\(recipientStatus)\" (SENT)")")
        }

        // Single attempt — natural retry via queue loop on next sync cycle.
        let llmT0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Action LLM START")
        let response: CompletionsResponse
        do {
            response = try await backend.sendCompletions(request, privacy: try PrivacyExchange.fresh(.text))
        } catch is AIOffError {
            // AI was turned off while this waited to be sent: end as the check above does.
            BackgroundSyncLogger.logAIProcessing("Action not sent: AI turned off")
            return nil
        }
        let llmElapsed = Int((CFAbsoluteTimeGetCurrent() - llmT0) * 1000)
        BackgroundSyncLogger.logAIProcessing("Action LLM END in \(llmElapsed)ms")
        guard let text = response.assistant, let tag = Self.parseActionResponse(text) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[AIService] Action: no valid action from LLM response (len=\(response.assistant?.count ?? 0))") }
            try response.refuseUnreadable()
            return nil
        }
        return tag
    }

    // MARK: - Response Parsing

    /// Delegates to shared AIResponseParser — single source of truth for both main app and NSE.
    static func parseActionResponse(_ text: String) -> ActionTag? {
        guard let raw = AIResponseParser.parseActionTag(from: text) else {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[AIService] No action field found in response (len=\(text.count))") }
            return nil
        }
        return ActionTag(rawValue: raw)
    }
}
