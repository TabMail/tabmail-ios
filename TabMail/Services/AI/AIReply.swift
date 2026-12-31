/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A reply as the model answered it: `shown` for use now, each hidden value restored and each address exact; `stored`
/// as answered, each hidden value its token, with `values` holding the entries for them. An answer to a request that hid
/// nothing has no entries.
struct AnsweredReply: Sendable {
    let shown: ReplyResult
    let stored: ReplyResult
    let values: PrivacyValues

    /// A reply that held nothing hidden (a peer's, the filtered sentinel).
    init(plain reply: ReplyResult) {
        shown = reply.withExactAddresses; stored = reply; values = .empty
    }

    init(shown: ReplyResult, stored: ReplyResult, values: PrivacyValues) {
        self.shown = shown; self.stored = stored; self.values = values
    }
}

extension AIService {

    // MARK: - Reply Generation

    /// Generate a precomputed reply for an email, matching TB's `cacheReply()` in replyGenerator.js.
    /// Uses `system_prompt_compose` with mode `precache_reply`. V2: tools enabled (contacts, calendar, etc.).
    func generateReply(
        subject: String,
        from: String,
        fromAddress: String,
        to: String,
        cc: String,
        bodyText: String,
        userName: String,
        compositionPrompt: PrivacyEncodedText,
        kbText: PrivacyEncodedText,
        currentTime: String,
        relatedDate: String,
        relatedSubject: String,
        relatedFrom: String,
        relatedTo: String,
        relatedCc: String
    ) async throws -> AnsweredReply? {
        guard !disableLLMCalls else {
            BackgroundSyncLogger.logDebug("[AIService] generateReply: SKIP — LLM calls disabled")
            return nil
        }

        // Format recipients for the reply (who we're sending to), matching TB's recipientsFormatted
        var recipientLines: [String] = []
        if !to.isEmpty { recipientLines.append("To: \(to)") }
        if !cc.isEmpty { recipientLines.append("Cc: \(cc)") }
        let recipientsFormatted = recipientLines.joined(separator: "\n")

        // "Re:" prefix on subject, matching TB's sendReplyRequest
        let replySubject = subject.hasPrefix("Re: ") ? subject : "Re: \(subject)"

        // Client-side split: send message + quotes separately (no backend heuristic needed)
        let splitBody = EmailFilter.splitMessageAndQuotes(bodyText)

        #if DEBUG
        // Log the prompt variables for debugging: lengths only, never their text
        BackgroundSyncLogger.logDebug("[AIService] generateReply: === PROMPT VARS ===")
        BackgroundSyncLogger.logDebug("[AIService]   mode=precache_reply")
        BackgroundSyncLogger.logDebug("[AIService]   user_name len=\(userName.count)")
        BackgroundSyncLogger.logDebug("[AIService]   user_composition_prompt len=\(compositionPrompt.text.count)")
        BackgroundSyncLogger.logDebug("[AIService]   recipients_formatted len=\(recipientsFormatted.count)")
        BackgroundSyncLogger.logDebug("[AIService]   current_subject len=\(replySubject.count)")
        BackgroundSyncLogger.logDebug("[AIService]   current_body=(empty)")
        BackgroundSyncLogger.logDebug("[AIService]   user_request=Write a reply to this email.")
        BackgroundSyncLogger.logDebug("[AIService]   user_kb_content len=\(kbText.text.count)")
        BackgroundSyncLogger.logDebug("[AIService]   current_time=\(currentTime)")
        BackgroundSyncLogger.logDebug("[AIService]   message len=\(splitBody.message.count)")
        BackgroundSyncLogger.logDebug("[AIService]   quotes_section len=\(splitBody.quotes.count)")
        BackgroundSyncLogger.logDebug("[AIService]   related_date=\(relatedDate)")
        BackgroundSyncLogger.logDebug("[AIService]   related_subject len=\(relatedSubject.count)")
        BackgroundSyncLogger.logDebug("[AIService]   related_from len=\(relatedFrom.count)")
        BackgroundSyncLogger.logDebug("[AIService]   related_to len=\(relatedTo.count)")
        BackgroundSyncLogger.logDebug("[AIService]   related_cc len=\(relatedCc.count)")
        BackgroundSyncLogger.logDebug("[AIService] generateReply: === END PROMPT VARS ===")
        #endif

        let vars: [String: JSONValue] = [
            "mode": .string("precache_reply"),
            "user_name": .string(userName),
            "user_composition_prompt": .encoded(compositionPrompt),
            "recipients_formatted": .string(recipientsFormatted),
            "current_subject": .string(replySubject),
            "current_body": .string(""), // Empty — generating from scratch
            "user_request": .string("Write a reply to this email."),
            "user_kb_content": .encoded(kbText),
            "current_time": .string(currentTime),
            "message": .string(splitBody.message),
            "quotes_section": .string(splitBody.quotes),
            "related_date": .string(relatedDate),
            "related_subject": .string(relatedSubject),
            "related_from": .string(relatedFrom),
            "related_to": .string(relatedTo),
            "related_cc": .string(relatedCc),
        ]

        let message = CompletionsMessage(
            role: "system",
            content: "system_prompt_compose",
            vars: vars
        )

        let request = CompletionsRequest(
            messages: [message],
            client_timezone: TimeZone.current.identifier,
            disable_tools: false // V2: tools enabled (contacts, calendar, etc.)
        )

        BackgroundSyncLogger.logDebug("[AIService] generateReply: sending to backend (disable_tools=false, timezone=\(TimeZone.current.identifier))")
        let llmT0 = CFAbsoluteTimeGetCurrent()
        BackgroundSyncLogger.logAIProcessing("Reply LLM START (body.len=\(bodyText.count))")
        let response: CompletionsResponse
        do {
            // The reply job's own context, released with the job; its answer is read as JSON
            // (`AIResponseParser.parseReplyResponse`).
            response = try await backend.sendCompletionsWithTools(
                request, privacy: try PrivacyToolLoop(.json { AIResponseParser.jsonObject($0) }, scope: .job()))
        } catch is AIOffError {
            // AI was turned off before a request of this reply (its first, a retry or a
            // tool round) was sent: end as the check above does.
            BackgroundSyncLogger.logAIProcessing("Reply stopped: AI turned off")
            return nil
        }
        let llmElapsed = Int((CFAbsoluteTimeGetCurrent() - llmT0) * 1000)
        BackgroundSyncLogger.logAIProcessing("Reply LLM END in \(llmElapsed)ms")

        guard let text = response.assistant, !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] Reply: no assistant text in response (errorLen=\(response.error?.count ?? 0))")
            try response.refuseUnreadable()
            return nil
        }

        #if DEBUG
        BackgroundSyncLogger.logDebug("[AIService] generateReply: raw response (len=\(text.count))")
        #endif

        // The reply JSON (body + text message).
        guard let parsed = AIResponseParser.parseReplyResponse(text) else {
            BackgroundSyncLogger.logDebug("[AIService] Reply: response is not the reply JSON (\(text.count) chars)")
            try response.refuseUnreadable()
            return nil
        }
        #if DEBUG
        BackgroundSyncLogger.logDebug("[AIService] generateReply: parsed body len=\(parsed.body.count), text message len=\(parsed.textMessage?.count ?? 0)")
        #endif
        // The stored form, parsed from the encoded answer: the same JSON with each hidden value its token.
        guard let encoded = response.privacyEncoded?.assistant else { return AnsweredReply(plain: parsed) }
        guard let stored = AIResponseParser.parseReplyResponse(encoded.text) else {
            BackgroundSyncLogger.logDebug("[AIService] Reply: stored form is not the reply JSON (\(encoded.text.count) chars)")
            try response.refuseUnreadable()
            return nil
        }
        return AnsweredReply(shown: parsed.withExactAddresses, stored: stored, values: encoded.values)
    }

    // MARK: - Reply Processing (standalone step, called after summary+action)

    /// Generate or retrieve a cached reply for a message.
    /// Returns `ReplyResult.filtered` (an empty body) if quality filters exclude it (no-reply,
    /// self-sent), nil on an error (retried).
    /// `askPeer`: ask a Device Sync peer for its reply before the model. A chat-view job passes false:
    /// a peer (Thunderbird) reply has no text message, which the chat needs (ADR-IOS-114).
    /// Compose's Recompute passes false when its card sends from another account than the email's:
    /// the peer's reply was written for the email's own account.
    /// Per-message dedup is handled by queue dedup (QueueStorage) and GRDB field checks.
    /// Runs in parallel with SA — does NOT depend on summary/action output.
    func processReply(
        messageId: String,
        rfc822MessageId: String?,
        accountEmail: String,
        subject: String,
        from: String,
        fromAddress: String,
        to: String,
        cc: String,
        date: Date,
        bodyText: String,
        htmlContent: String?,
        userName: String,
        kbText: PrivacyEncodedText,
        compositionPrompt: PrivacyEncodedText,
        askPeer: Bool = true
    ) async throws -> AnsweredReply? {
        BackgroundSyncLogger.logDebug("[AIService] processReply START for \(messageId)")
        BackgroundSyncLogger.logDebug("[AIService]   subject length=\(subject.count)")
        BackgroundSyncLogger.logDebug("[AIService]   from length=\(from.count) fromAddress length=\(fromAddress.count)")
        BackgroundSyncLogger.logDebug("[AIService]   to length=\(to.count) cc length=\(cc.count)")
        BackgroundSyncLogger.logDebug("[AIService]   userName length=\(userName.count)")
        BackgroundSyncLogger.logDebug("[AIService]   bodyText length=\(bodyText.count)")
        BackgroundSyncLogger.logDebug("[AIService]   compositionPrompt length=\(compositionPrompt.text.count)")
        BackgroundSyncLogger.logDebug("[AIService]   kbText length=\(kbText.text.count)")

        // Quality filters (matching TB's analyzeEmailForReplyFilter + isInternalSender)
        let isNoReply = EmailFilter.isNoReply(fromAddress)
        // Check ALL user accounts, not just the current one — matches TB's getUserEmailSetCached()
        let isSelfSent = EmailFilter.isSelfSent(fromAddress)
        if isNoReply || isSelfSent {
            BackgroundSyncLogger.logDebug("[AIService] Reply: skipping \(messageId) — noReply=\(isNoReply) self=\(isSelfSent)")
            return AnsweredReply(plain: .filtered) // empty sentinel: filtered, no reply needed (distinct from nil = error/retry)
        }

        // Format date for prompt — match TB's formatTimestampForAgent
        let relatedDate = Self.formatTimestampForAgent(date)

        // Current time for prompt — match TB's formatTimestampForAgent
        let currentTime = Self.formatTimestampForAgent(Date())

        // Build reply details matching TB's sendReplyRequest:
        // TB's lastMessage.author = "Name <email>" format — iOS stores these separately.
        // details.to = lastMessage.author (original sender) — who we're replying TO
        // details.cc = lastMessage.recipients (original To: recipients) — CC on our reply
        // details.related_from = lastMessage.author (original sender for context)
        // details.related_to = lastMessage.recipients (original To: header for context)
        // details.related_cc = lastMessage.ccList (original CC header for context)
        let fromFormatted = fromAddress.isEmpty ? from : "\(from) <\(fromAddress)>"  // "Name <email>" like TB's author
        let replyTo = fromFormatted   // Original sender — matches TB's details.to = lastMessage.author
        let replyCc = to             // Original To: recipients — matches TB's details.cc = recipients

        // Device Sync probe: ask peer for cached reply before running LLM
        if askPeer, let probeKey = rfc822MessageId {
            if let probeResults = await peerProbe([probeKey]),
               let cached = probeResults[probeKey],
               let peerReply = cached.reply, !peerReply.isEmpty {
                BackgroundSyncLogger.logDebug("[AIService] Reply Device Sync HIT for \(messageId)")
                // A peer (Thunderbird) has no text message for its reply. Its stored form comes with its entries.
                let stored = ReplyResult(body: peerReply, textMessage: nil)
                return AnsweredReply(shown: stored.decoded(with: cached.replyValues), stored: stored, values: cached.replyValues)
            }
        }

        let reply = try await generateReply(
            subject: subject,
            from: from,
            fromAddress: fromAddress,
            to: replyTo,
            cc: replyCc,
            bodyText: bodyText,
            userName: userName,
            compositionPrompt: compositionPrompt,
            kbText: kbText,
            currentTime: currentTime,
            relatedDate: relatedDate,
            relatedSubject: subject,
            relatedFrom: fromFormatted,  // "Name <email>" like TB's related_from
            relatedTo: to,
            relatedCc: Self.originalCc(cc)  // like TB's related_cc: the header as stored, whole
        )

        if let reply, !reply.shown.body.isEmpty {
            BackgroundSyncLogger.logDebug("[AIService] Reply generated for \(messageId) (len=\(reply.shown.body.count))")
        } else {
            BackgroundSyncLogger.logDebug("[AIService] Reply: no content generated for \(messageId)")
        }

        return reply
    }
}
