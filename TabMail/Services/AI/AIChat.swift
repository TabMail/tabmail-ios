/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Result from `sendChatMessage` — carries both assistant text and optional thinking.
struct ChatResponse: Sendable {
    let text: String
    /// The answer's reasoning in its stored form: never shown, kept to be sent back whole with later requests.
    let thinking: PrivacyEncodedText?
    /// The answer's stored form, cleaned as `text` is: each hidden value its token, with the entries for them.
    /// Nil when the request hid nothing; `text` is then stored as it is.
    var stored: PrivacyEncodedText? = nil
}

extension AIService {
    /// `response` as the chat takes it: `text` its cleaned answer, the answer and the reasoning in their stored forms.
    static func chatResponse(_ response: CompletionsResponse, text: String) -> ChatResponse {
        ChatResponse(
            text: text,
            thinking: response.privacyEncoded?.thinking ?? response.thinking.map { PrivacyEncodedText(text: $0, values: .empty) },
            stored: storedChatAnswer(response))
    }

    /// The stored form of a chat answer, cleaned as the shown text is (`normalizeUnicode` + trim).
    static func storedChatAnswer(_ response: CompletionsResponse) -> PrivacyEncodedText? {
        response.privacyEncoded?.assistant.map {
            PrivacyEncodedText(text: normalizeUnicode($0.text.trimmingCharacters(in: .whitespacesAndNewlines)), values: $0.values)
        }
    }
}

/// The provider of the user's own API key answered a chat request with an error (`error_code`, and its own words in
/// `error_detail`): trying again rarely helps, and only its words say why, so `line` shows them to the user.
/// They are for the user alone, never for a log or a request: a provider can repeat part of the key in them. The chat
/// shows them in a line of its own kind (`ChatMessage.Role.providerError`), and everything an error is logged by
/// (`errorDescription`, `description`) holds the code alone.
struct OwnKeyRefusal: LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    let code: String
    let line: String

    /// Nil for an answer with text, or one that carries no code.
    init?(_ response: CompletionsResponse) {
        guard response.assistant?.isEmpty ?? true, let code = response.error_code else { return nil }
        self.code = code
        let provider = response.byok_provider.map(BYOKProviderInfo.displayName) ?? "Your AI provider"
        let said = response.error_detail.flatMap(Self.message)
        let next = switch code {
        case "byok_key_rejected": " Check your key in TabMail Settings > Manage API Keys."
        case "byok_provider_down": " Please try again later."
        // An account out of credit has this code too, but only a limit that passes comes with a time to wait.
        case "byok_rate_limited" where response.retry_after_seconds != nil: " Please try again later."
        default: ""
        }
        line = "\(provider) didn't accept the request.\(said.map { " It said: \"\($0)\"." } ?? "")\(next)"
    }

    var errorDescription: String? { "The provider refused the request: \(code)" }
    var description: String { "OwnKeyRefusal(\(code))" }
    var debugDescription: String { description }

    /// The `message` in a provider's JSON error, read as text and not as a whole document: the backend cuts a long
    /// one short, at times inside the message itself, and marks the cut. Nil when there is none.
    private static func message(in detail: String) -> String? {
        guard let match = detail.replacing("… [truncated]", with: "…").firstMatch(of: #/"message"\s*:\s*("(?:[^"\\]|\\.)*)/#),
              let text = try? JSONDecoder().decode(String.self, from: Data("\(match.1)\"".utf8)) else { return nil }
        let words = text.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        return words.isEmpty ? nil : words
    }
}

extension AIService {

    // MARK: - Agent Chat

    /// Send a chat message through the completions API, matching TB's agentConverse flow.
    /// Uses `system_prompt_agent` + `chat_converse` prompt templates.
    /// Server-side tools (search_web, date_to_day) auto-execute in the backend.
    ///
    /// - Parameters:
    ///   - userText: The user's message
    ///   - history: Current session turns for multi-turn context (not expired/archived history)
    ///   - privacy: The session's filter context (`PrivacyLoopScope.session`)
    ///   - onSSEEvent: Optional callback for server-side tool progress (UI activity bubbles)
    /// - Returns: A ChatResponse with assistant text and optional thinking, or nil if empty/error
    func sendChatMessage(
        userText: String,
        history: [ChatTurn],
        privacy: PrivacyLoopScope,
        onSSEEvent: BackendClient.SSEEventHandler? = nil,
        invocation: ToolInvocation = .noninteractive
    ) async throws -> ChatResponse? {
        // Per-user-turn pagination cache reset — matches TB resetPaginationSessions()
        // (memory_search.js:11-16). Each user message starts a fresh turn; within that
        // turn, repeated memory_search calls with identical args advance pages via the
        // in-memory cache.
        await MemorySearchCache.shared.reset()

        guard !disableLLMCalls else {
            BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: SKIP — LLM calls disabled")
            return nil
        }

        // Demo Mode budget. One sendChatMessage call = one count,
        // regardless of how many tool rounds the backend runs internally.
        // Refund on transient failures.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        if inDemo {
            let exhausted = await MainActor.run { DemoModeStore.shared.isCallBudgetExhausted }
            guard !exhausted else {
                throw DemoError.callBudgetExhausted
            }
            await MainActor.run { DemoModeStore.shared.consumeCall() }
        }
        var didRefund = false
        defer {
            if inDemo && !didRefund { /* successful path — keep counter */ }
        }

        // Build system message matching TB's _buildSystemMessage in init.js
        let userName = Self.chatUserName()
        let kbText = PromptStore.kbTextSnapshot()

        // Build reminders JSON from message summaries + KB entries (matching TB's reminderBuilder)
        let reminders = await ReminderBuilder.buildReminderList()
        let remindersTree: JSONValue = reminders.isEmpty ? .string("") : await ReminderBuilder.remindersTree(reminders)
        BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: \(reminders.count) reminders")

        let systemMessage = CompletionsMessage(
            role: "system",
            content: "system_prompt_agent",
            vars: [
                "user_name": .string(userName),
                "user_kb_content": .encoded(kbText),
                "user_reminders_json": remindersTree,
                "recent_chat_history": .string(""), // Empty — multi-turn context passed as conversation messages, not in system prompt
            ]
        )

        // Convert persisted history to CompletionsMessages
        let chatStore = ChatStore.shared
        let historyMessages = await chatStore.turnsToMessages(history)

        // Build new user message matching TB's chat_converse format
        let timeStamp = Self.formatTimestampForAgent(Date())
        let userMessage = CompletionsMessage(
            role: "user",
            content: "chat_converse",
            vars: [
                "user_message": .string(userText),
                "time_stamp": .string(timeStamp),
            ]
        )

        // Assemble full messages array: system + history + new user message
        var messages = [systemMessage]
        messages.append(contentsOf: historyMessages)
        messages.append(userMessage)

        BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: \(messages.count) messages (system + \(historyMessages.count) session turns + user)")
        BackgroundSyncLogger.logDebug("[AIService]   userNameLen=\(userName.count), kbLen=\(kbText.text.count), userTextLen=\(userText.count)")

        // Send via completions — server-side tools (search_web, date_to_day) auto-execute in backend
        // Uses Direct variant: agent chat is user-initiated and should not wait behind background AI.
        let response: CompletionsResponse
        do {
            response = try await sendWithToolsDirect(
                messages: messages,
                privacy: try PrivacyToolLoop(.text, scope: privacy),
                onSSEEvent: onSSEEvent,
                invocation: invocation
            )
        } catch is AIOffError {
            // AI was turned off during the turn: end as the check above does, with no
            // answer and no Demo Mode call used. The user's message stays as the caller saved it.
            if inDemo {
                await MainActor.run { DemoModeStore.shared.refundCall() }
                didRefund = true
            }
            BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: stopped — AI turned off")
            return nil
        } catch {
            // Demo refund on transient errors.
            if inDemo, DemoModeStore.shouldRefund(for: error) {
                await MainActor.run { DemoModeStore.shared.refundCall() }
                didRefund = true
            }
            throw error
        }

        // First: the backend sends its own general `error` beside a refusal's code.
        if let refusal = OwnKeyRefusal(response) { throw refusal }

        if let error = response.error {
            BackgroundSyncLogger.logDebug("[AIService] sendChatMessage error: \(error)")
            BackgroundSyncLogger.logChatError("Server error: \(error)", userMessage: userText)
            // Refund only when error string indicates transient failure (5xx, demo throttle).
            if inDemo {
                let dummy = NSError(domain: "AIChat", code: 0, userInfo: [NSLocalizedDescriptionKey: error])
                if DemoModeStore.shouldRefund(for: dummy) {
                    await MainActor.run { DemoModeStore.shared.refundCall() }
                    didRefund = true
                }
            }
            throw ChatError.serverError(error)
        }

        guard let text = response.assistant, !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: empty response")
            BackgroundSyncLogger.logChatError("Empty assistant response from server", userMessage: userText)
            return nil
        }

        // Match TB: normalizeUnicode + trim
        let cleaned = Self.normalizeUnicode(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] sendChatMessage: empty response after normalization")
            BackgroundSyncLogger.logChatError("Response empty after normalizeUnicode+trim (raw len=\(text.count))", userMessage: userText)
            return nil
        }
        BackgroundSyncLogger.logDebug("[AIChatDebug] sendChatMessage raw response (\(cleaned.count) chars)")
        return Self.chatResponse(response, text: cleaned)
    }

    /// Resume an agent-chat turn that was cut off in transit (the caller caught a
    /// `ChatConnectionLostError` and kept its `resumeRequest`). Re-enters the tool
    /// loop from the preserved `conversation_state` carried in `request`, so every
    /// already-completed tool call and prior round's thinking is reused — nothing is
    /// re-executed and nothing the user typed is re-sent. This is the continuation
    /// counterpart to `sendChatMessage`; it is intentionally separate from the
    /// fork/resend pathways.
    ///
    /// `privacy` is the cut-off turn's chain (`ChatConnectionLostError.privacy`): the request is resent as it was
    /// filtered.
    ///
    /// Does NOT consume a Demo Mode budget call: the original `sendChatMessage`
    /// already accounted for this turn.
    func resumeChatMessage(
        request: CompletionsRequest,
        privacy: PrivacyToolLoop,
        onSSEEvent: BackendClient.SSEEventHandler? = nil,
        invocation: ToolInvocation = .noninteractive
    ) async throws -> ChatResponse? {
        // Fresh per-turn pagination cache, matching sendChatMessage.
        await MemorySearchCache.shared.reset()

        guard !disableLLMCalls else {
            BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage: SKIP — LLM calls disabled")
            return nil
        }
        // Demo Mode budget: a resume re-runs the failed round, so it consumes one
        // call like a fresh turn. The original send refunded on connection-lost
        // (DemoModeStore.shouldRefund), so a resumed turn still nets exactly one
        // call. Refund here too if THIS resume attempt fails transiently.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        if inDemo {
            let exhausted = await MainActor.run { DemoModeStore.shared.isCallBudgetExhausted }
            guard !exhausted else { throw DemoError.callBudgetExhausted }
            await MainActor.run { DemoModeStore.shared.consumeCall() }
        }

        BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage: resuming from saved conversation_state")
        // Refresh client_timestamp_ms: the saved request froze it at the failed
        // round's time, but a delayed retry should let the backend reason about
        // "now" (e.g. "what's on my calendar today"). Reconstructing via init
        // re-stamps the timestamp while preserving messages + conversation_state.
        // Matches TB, whose resume rebuilds the payload with a fresh Date.now().
        let refreshed = CompletionsRequest(
            messages: request.messages,
            client_timezone: request.client_timezone,
            disable_tools: request.disable_tools,
            web_search_enabled: request.web_search_enabled,
            conversation_state: request.conversation_state,
            byok: request.byok
        )
        let response: CompletionsResponse
        do {
            response = try await sendWithToolsDirect(request: refreshed, privacy: privacy, onSSEEvent: onSSEEvent, invocation: invocation)
        } catch is AIOffError {
            // AI was turned off during the resumed turn: end as the check above does.
            if inDemo {
                await MainActor.run { DemoModeStore.shared.refundCall() }
            }
            BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage: stopped — AI turned off")
            return nil
        } catch {
            if inDemo, DemoModeStore.shouldRefund(for: error) {
                await MainActor.run { DemoModeStore.shared.refundCall() }
            }
            throw error
        }

        // Same post-processing as sendChatMessage (kept inline so the demo-budget
        // accounting there stays untouched).
        if let refusal = OwnKeyRefusal(response) { throw refusal }
        if let error = response.error {
            BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage error: \(error)")
            BackgroundSyncLogger.logChatError("Server error (resume): \(error)")
            throw ChatError.serverError(error)
        }
        guard let text = response.assistant, !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage: empty response")
            BackgroundSyncLogger.logChatError("Empty assistant response from server (resume)")
            return nil
        }
        let cleaned = Self.normalizeUnicode(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] resumeChatMessage: empty response after normalization")
            return nil
        }
        return Self.chatResponse(response, text: cleaned)
    }

    /// Get the user's display name for chat system prompt.
    /// Uses the primary account's display name (matching TB's getUserName).
    /// Queries GRDB directly — safe from any isolation context.
    static func chatUserName() -> String {
        let name: String? = try? AppDatabase.dbPool.read { db in
            if let primary = try Account.filter(Column("isActive") == true && Column("isPrimary") == true).fetchOne(db) {
                return primary.displayName
            }
            return try Account.filter(Column("isActive") == true).fetchOne(db)?.displayName
        }
        return name ?? "User"
    }

    enum ChatError: Error, LocalizedError {
        case serverError(String)

        var errorDescription: String? {
            switch self {
            case .serverError(let msg): return msg
            }
        }
    }
}
