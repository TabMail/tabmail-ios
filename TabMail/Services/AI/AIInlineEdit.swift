/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail

/// Context needed to build a compose edit request, gathered from ComposeView.
struct ComposeEditContext: Sendable {
    let recipients: [String]
    /// Current draft To/Cc/Bcc at the moment of the edit request. Passed to the LLM as
    /// `original_to`/`original_cc`/`original_bcc` so it can copy them back verbatim (the
    /// default) or modify on explicit user request. `recipients` above is kept for
    /// backwards compatibility with older prompts; new prompts use these three fields.
    let toRecipients: [String]
    let ccRecipients: [String]
    let bccRecipients: [String]
    /// Display-name lookups keyed by the address as written (the formatter also reads the
    /// lowercased key). Used when formatting
    /// `Name <email>` lines so the LLM preserves the name on copy-through.
    let toDisplayNames: [String: String]
    let ccDisplayNames: [String: String]
    let bccDisplayNames: [String: String]
    let senderName: String
    let senderEmail: String
    let mode: String  // "edit_new", "edit_reply", "edit_forward"
    let compositionPrompt: PrivacyEncodedText
    let kbText: PrivacyEncodedText
    // For reply/forward mode (original email metadata):
    let relatedDate: String
    let relatedSubject: String
    let relatedFrom: String
    let relatedTo: String
    let relatedCc: String
    let bodyText: String  // original email body for reply/forward context
    /// Set by an agent compose tool from its invocation (`ToolInvocation.privacyRound`): the edit filters with the
    /// calling round's context and what its chain sent (`PrivacyLoopScope.nested`). Nil for an edit no tool round
    /// starts; it then runs on a job's own context.
    var privacyRound: PrivacyRoundScope? = nil
}

extension ComposeEditContext {
    /// THE context of a compose edit, built the same for the compose card and for the chat field's
    /// edit of the AI Suggestion, so the backend reads the same draft from either: the draft's
    /// To, Cc and Bcc by role with their names, the sending account, and the email replied to or
    /// forwarded (`related`) with its body text (`relatedBodyText`; nil: its snippet).
    static func make(
        recipients: ComposeDraftGuards.Recipients, account: Account?, mode: String, related: MessageHeader?,
        relatedBodyText: String?, compositionPrompt: PrivacyEncodedText, kbText: PrivacyEncodedText
    ) -> ComposeEditContext {
        ComposeEditContext(
            recipients: recipients.to.tokens,
            toRecipients: recipients.to.tokens,
            ccRecipients: recipients.cc.tokens,
            bccRecipients: recipients.bcc.tokens,
            toDisplayNames: recipients.to.displayNames,
            ccDisplayNames: recipients.cc.displayNames,
            bccDisplayNames: recipients.bcc.displayNames,
            senderName: account?.displayName ?? "",
            senderEmail: account?.emailAddress ?? "",
            mode: mode,
            compositionPrompt: compositionPrompt,
            kbText: kbText,
            relatedDate: related.map { AIService.formatTimestampForAgent($0.date) } ?? "",
            relatedSubject: related?.subject ?? "",
            relatedFrom: related.map { $0.fromAddress.isEmpty ? $0.from : "\($0.from) <\($0.fromAddress)>" } ?? "",
            relatedTo: related?.to ?? "",
            relatedCc: related?.cc ?? "",
            bodyText: related.map { relatedBodyText ?? $0.snippet } ?? "")
    }

    /// A compose edit request's context. Everything but the related email's body is given as the
    /// request starts, so a setting changed while the body is read reaches the next request, never
    /// this one (snapshot at the operation's start). The body is read after (`readBody`, the
    /// identity-checked `relatedBodyText`); its nil refuses the request (the row no longer holds that
    /// email, or the read failed), its `.some(nil)` sends the snippet. With no related email nothing
    /// is read.
    @MainActor
    static func requestContext(
        recipients: ComposeDraftGuards.Recipients, account: Account?, mode: String, related: MessageHeader?,
        compositionPrompt: PrivacyEncodedText, kbText: PrivacyEncodedText,
        readBody: (MessageHeader) async -> String??
    ) async -> ComposeEditContext? {
        var bodyText: String?
        if let related {
            guard case .some(let read) = await readBody(related) else { return nil }
            bodyText = read
        }
        return make(
            recipients: recipients, account: account, mode: mode, related: related,
            relatedBodyText: bodyText, compositionPrompt: compositionPrompt, kbText: kbText)
    }

    /// What a failed body read means to a caller of `relatedBodyText`.
    enum BodyReadFailure: Sendable {
        /// The read's error is thrown, so the request takes its caller's failure path (the compose
        /// card's editor refuses the edit; the chat field's reply restores the user's words).
        case refuse
        /// The email is read as having no body: the context carries its snippet and the request
        /// goes ahead (the agent's reply and forward tools, as on main).
        case readsAsMissing
    }

    /// Loads `header`'s page when it is not on the phone, as opening the email does, for `relatedBodyText` to read next:
    /// the page of an older email expires. The search index still has its text, but with that of the emails attached to it,
    /// which are other people's. When the page doesn't come, the context carries the snippet. Throws only when the request
    /// was ended, which ends the load too.
    static func loadPage(of header: MessageHeader, _ load: ToolContext.BodyLoader) async throws {
        do {
            try await load(header)
        } catch {
            try Task.checkCancellation()
            BackgroundSyncLogger.logDebug("[ComposeEdit] Page not loaded for \(header.id.prefix(30)): \(DebugModeManager.escapedForLogLine(String(describing: error)))")
        }
    }

    /// THE body read of every compose edit's context: the text of `header`'s body, the primary
    /// message only (embedded .eml sections stripped, they are other people's emails), read in the
    /// same snapshot as the check that the row at its address is still that email
    /// (`AIWriteTarget.stillHolds`). The outer nil refuses: another email is seated at the address
    /// (a UIDVALIDITY reset), so its body is never sent with this email's context. The inner nil:
    /// no body is stored (the context then carries the snippet). A failed body read is thrown,
    /// unless the caller reads it as a missing body (`onBodyReadFailure`).
    static func relatedBodyText(
        of header: MessageHeader, onBodyReadFailure: BodyReadFailure = .refuse, db: Database
    ) throws -> String?? {
        guard try AIWriteTarget.stillHolds(header, db: db) else { return nil }
        let body: MessageBody?
        do {
            body = try MessageBody.fetchOne(db, key: header.id)
        } catch {
            guard onBodyReadFailure == .readsAsMissing else { throw error }
            body = nil
        }
        guard let html = body?.htmlContent, !html.isEmpty else { return .some(nil) }
        return .some(EmailFilter.htmlToPlainText(EmailFilter.stripEmbeddedEmlSections(html)))
    }
}

/// A compose edit that came back with no edit: no answer, or one that is not the compose edit
/// JSON. Thrown, so every caller takes its failure path (the chat's error, the suggestion left as
/// it was) and never its success path: no draft update, no edit turn, no save.
struct InlineEditFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A single turn in the inline edit conversation history.
/// Stores the draft state at the time of the request so the LLM can see the full evolution.
struct InlineEditTurn: Sendable {
    let userRequest: String
    let bodyAtRequest: String
    let subjectAtRequest: String
    let assistantResponse: String
    /// The text version stored with `bodyAtRequest` when it was the AI Suggestion shown,
    /// so a resend or rewind that puts that body back keeps its chat-view ghost. Nil when
    /// the body was not the stored suggestion, or for history saved before this was kept.
    var textMessageAtRequest: String? = nil
    /// The change command stored with `bodyAtRequest`, kept like `textMessageAtRequest`.
    var changeCommandAtRequest: String? = nil
    /// The entries for the tokens `assistantResponse` holds: it is the edit answer's stored form. Empty for an
    /// answer to a request that hid nothing, and for history saved before entries were kept.
    var assistantValues: PrivacyValues = .empty
}

/// Delta for one recipient field (To / Cc / Bcc) extracted from the LLM response.
/// Applied on top of the current draft's tokens: removals first, then adds.
struct RecipientDelta: Sendable {
    /// The add items, read as recipient text like typed text (ADR-IOS-092): their mailboxes, with
    /// any names the LLM gave. The field's items are one mailbox each (`AIService.recipientDelta`
    /// refuses any other); the reply tool's (`EmailReplyTool.delta`) can also be entries that name
    /// no sendable address, kept as written.
    let adds: RecipientEntry
    /// Lowercased emails to remove. Contains `"*"` (literal) when the LLM asked to clear
    /// the entire field (`"remove_cc": ["*"]`).
    let removes: [String]

    var clearsField: Bool { removes.contains("*") }
    var isEmpty: Bool { adds.recipients.isEmpty && adds.leftovers.isEmpty && removes.isEmpty }
}

/// Result of an inline edit operation.
struct InlineEditResult: Sendable {
    let response: String?  // Conversational description of edits (`response`)
    let subject: String?   // Updated subject (`subject`)
    var body: String?      // Updated body (`body`)
    /// Delta for the To field. `nil` when `add_to` and `remove_to` are both empty, meaning the
    /// field is left untouched. Non-nil = the LLM intentionally expressed a change.
    let toDelta: RecipientDelta?
    let ccDelta: RecipientDelta?
    let bccDelta: RecipientDelta?
    /// The email as a short text message (`text_message`): what the chat's AI Suggestion shows.
    var textMessage: String?
    /// A one-line alternative message in the user's voice (`change_command`), shown in the chat
    /// view as the line under the AI Suggestion (`ChatAlternativeLink`).
    let changeCommand: String?
    let raw: String        // Raw LLM response for storing in chat history
    /// The answer's stored form: `raw` with each hidden value its token, and the entries for them. Nil when the
    /// request hid nothing; `raw` is then stored as it is.
    var stored: PrivacyEncodedText? = nil
}

extension AIService {

    /// What an inline edit returns with AI turned off, at its start or while it runs.
    static let inlineEditWithAIOff = InlineEditResult(
        response: "AI calls are disabled.", subject: nil, body: nil, toDelta: nil, ccDelta: nil, bccDelta: nil,
        textMessage: nil, changeCommand: nil, raw: ""
    )

    /// Perform an inline edit of the compose draft, matching TB's `runComposeEdit()` in edit.js.
    /// Sends the current draft state + user instruction (+ optional chat history for continuous editing)
    /// to the backend via `system_prompt_compose_interactive` with the appropriate edit mode.
    ///
    /// Returns an `InlineEditResult` with the conversational response, updated subject/body, and raw text.
    /// `privacy` is where the edit's filter context comes from: the compose pill's session, the calling tool round
    /// (`PrivacyLoopScope.nested`), or the edit's own.
    func performInlineEdit(
        currentSubject: String,
        currentBody: String,
        context: ComposeEditContext,
        instruction: String,
        chatHistory: [InlineEditTurn],
        privacy: PrivacyLoopScope,
        onSSEEvent: BackendClient.SSEEventHandler? = nil,
        invocation: ToolInvocation = .noninteractive
    ) async throws -> InlineEditResult {
        guard !disableLLMCalls else {
            BackgroundSyncLogger.logDebug("[AIService] performInlineEdit: SKIP — LLM calls disabled")
            return Self.inlineEditWithAIOff
        }

        // Format recipients as JSON array, matching TB's buildComposeEditChat
        struct Recipient: Encodable {
            let name: String
            let email: String
        }
        let recipientsArray = context.recipients.map { Recipient(name: "", email: $0) }
        let recipientsJSON: String
        if let data = try? JSONEncoder().encode(recipientsArray),
           let str = String(data: data, encoding: .utf8) {
            recipientsJSON = str
        } else {
            recipientsJSON = "[]"
        }

        // Current time for new email mode
        let currentTime = Self.formatTimestampForAgent(Date())

        // Format current To/Cc/Bcc as one-recipient-per-line blocks for the prompt.
        // These feed the v1.5.16+ edit prompt which instructs the LLM to copy the
        // recipient fields through unchanged by default.
        let originalTo = Self.recipientBlock(context.toRecipients, names: context.toDisplayNames)
        let originalCc = Self.recipientBlock(context.ccRecipients, names: context.ccDisplayNames)
        let originalBcc = Self.recipientBlock(context.bccRecipients, names: context.bccDisplayNames)

        // Build vars matching TB's buildComposeEditChat structure
        var vars: [String: JSONValue] = [
            "mode": .string(context.mode),
            "user_name": .string(context.senderName),
            "user_composition_prompt": .encoded(context.compositionPrompt),
            "recipients_json": .string(recipientsJSON),
            "current_subject": .string(currentSubject),
            "current_body": .string(currentBody),
            "user_request": .string(instruction),
            "user_kb_content": .encoded(context.kbText),
            "current_time": .string(currentTime),
            "original_to": .string(originalTo),
            "original_cc": .string(originalCc),
            "original_bcc": .string(originalBcc),
        ]

        // Add related email info for reply/forward modes — client-side split
        if context.mode == "edit_reply" || context.mode == "edit_forward" {
            let splitBody = EmailFilter.splitMessageAndQuotes(context.bodyText)
            vars["message"] = .string(splitBody.message)
            vars["quotes_section"] = .string(splitBody.quotes)
            vars["related_date"] = .string(context.relatedDate)
            vars["related_subject"] = .string(context.relatedSubject)
            vars["related_from"] = .string(context.relatedFrom)
            vars["related_to"] = .string(context.relatedTo)
            vars["related_cc"] = .string(context.relatedCc)
        }

        BackgroundSyncLogger.logDebug("[AIService] performInlineEdit: mode=\(context.mode) instructionLen=\(instruction.count)")
        BackgroundSyncLogger.logDebug("[AIService]   subjectLen=\(currentSubject.count) bodyLen=\(currentBody.count)")
        BackgroundSyncLogger.logDebug("[AIService]   chatHistory turns=\(chatHistory.count)")
        BackgroundSyncLogger.logDebug("[AIService]   vars keys=\(vars.keys.sorted().joined(separator: ","))")

        // Each call is atomic — no real chat turns. Past edits are embedded as
        // formatted text context in the system message. Each history entry stores
        // the body/subject state at the time of the request so the LLM can see
        // the full evolution (including any manual user edits between turns).
        vars["edit_conversation_history"] = Self.editConversationHistory(chatHistory)

        let systemMsg = CompletionsMessage(
            role: "system",
            content: "system_prompt_compose_interactive",
            vars: vars
        )

        let messages: [CompletionsMessage] = [systemMsg]
        BackgroundSyncLogger.logDebug("[AIService]   messages[0] = system (system_prompt_compose_interactive) varsCount=\(vars.count)")
        BackgroundSyncLogger.logDebug("[AIService]   total messages count=\(messages.count)")

        let request = CompletionsRequest(
            messages: messages,
            client_timezone: TimeZone.current.identifier,
            disable_tools: false  // Allow tools for compose (contacts, calendar, etc.)
        )

        return try await runComposeEditRequest(
            request, label: "performInlineEdit", privacy: privacy, onSSEEvent: onSSEEvent, invocation: invocation)
    }

    /// A draft's To, Cc or Bcc as the compose prompts read it (`original_to` and its kin): one
    /// recipient per line, `Name <email>` or `<email>`, the name looked up by the address as
    /// written or lowercased.
    /// The earlier edit turns as `edit_conversation_history`: each answer in its stored form, an encoded part carrying
    /// its own entries; the draft and the user's words around it are fresh, so only an answer's region vouches for its
    /// ids. Empty with no turns.
    static func editConversationHistory(_ chatHistory: [InlineEditTurn]) -> JSONValue {
        guard !chatHistory.isEmpty else { return .string("") }
        var parts: [PrivacyRequestText] = []
        for (idx, turn) in chatHistory.enumerated() {
            var lines: [String] = []
            lines.append("--- Edit Turn \(idx + 1) ---")
            lines.append("Draft at time of request:")
            lines.append("Subject: \(turn.subjectAtRequest)")
            lines.append("Body:\n\(turn.bodyAtRequest)")
            lines.append("")
            lines.append("User request: \(turn.userRequest)")
            lines.append("")
            lines.append("Assistant response:")
            parts.append(.fresh((idx == 0 ? "" : "\n") + lines.joined(separator: "\n") + "\n"))
            parts.append(.encoded(PrivacyEncodedText(text: turn.assistantResponse, values: turn.assistantValues)))
            parts.append(.fresh("\n"))
        }
        return .request(PrivacyEncodedText.joined(parts))
    }

    static func recipientBlock(_ emails: [String], names: [String: String]) -> String {
        emails.map { email in
            let key = email.lowercased()
            let name = (names[key] ?? names[email] ?? "").trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? "<\(email)>" : "\(name) <\(email)>"
        }.joined(separator: "\n")
    }

    /// The run of a compose edit request (`performInlineEdit`): the answer text of the request
    /// (`runComposeRequest`) read as the compose edit JSON (`parseInlineEditResponse`). AI turned
    /// off ends it as with AI off at the start (`inlineEditWithAIOff`); an answer that is not the
    /// compose edit JSON throws `InlineEditFailure`. `label` names the request in debug logs.
    func runComposeEditRequest(
        _ request: CompletionsRequest, label: String, privacy: PrivacyLoopScope,
        onSSEEvent: BackendClient.SSEEventHandler? = nil, invocation: ToolInvocation = .noninteractive
    ) async throws -> InlineEditResult {
        // The answer is read as the compose edit JSON, so it is restored through that object.
        let loop = try PrivacyToolLoop(.json { AIResponseParser.jsonObject($0) }, scope: privacy)
        guard let (text, stored) = try await runComposeRequest(request, label: label, privacy: loop, onSSEEvent: onSSEEvent, invocation: invocation) else {
            return Self.inlineEditWithAIOff
        }
        guard var result = Self.parseInlineEditResponse(text) else {
            // Not the compose edit JSON: the edit failed, and the draft stays as it was.
            BackgroundSyncLogger.logDebug("[AIService] \(label): response is not the compose edit JSON (\(text.count) chars)")
            throw InlineEditFailure(message: "The edit could not be read. Please try again.")
        }
        // `stored` stays as answered: its reader makes the addresses exact.
        result.body = result.body.map { EmailFilter.exactAddresses($0, inMarkdownLinks: true) }
        result.textMessage = result.textMessage.map { EmailFilter.exactAddresses($0, inMarkdownLinks: false) }
        result.stored = stored
        if DebugModeManager.isLoggingEnabled() {
            let toDesc = result.toDelta.map { "+\($0.adds.recipients.count)/-\($0.removes.count)\($0.clearsField ? "*" : "")" } ?? "nil"
            let ccDesc = result.ccDelta.map { "+\($0.adds.recipients.count)/-\($0.removes.count)\($0.clearsField ? "*" : "")" } ?? "nil"
            let bccDesc = result.bccDelta.map { "+\($0.adds.recipients.count)/-\($0.removes.count)\($0.clearsField ? "*" : "")" } ?? "nil"
            BackgroundSyncLogger.logDebug("[AIService] \(label) PARSED: responseLen=\(result.response?.count ?? 0) subjectLen=\(result.subject?.count ?? 0) bodyLen=\(result.body?.count ?? 0) to=\(toDesc) cc=\(ccDesc) bcc=\(bccDesc)")
        }
        return result
    }

    /// THE run of a compose request, for the compose edit (`runComposeEditRequest`) and the chat
    /// view field's compose-text request (`performComposeText`) alike: one Demo Mode call, the
    /// request, and the answer's text. AI turned off while it runs gives nil, with no Demo Mode
    /// call used; no answer throws `InlineEditFailure`, or `OwnKeyRefusal`. `label` names the request in debug logs.
    func runComposeRequest(
        _ request: CompletionsRequest, label: String, privacy: PrivacyToolLoop,
        onSSEEvent: BackendClient.SSEEventHandler? = nil, invocation: ToolInvocation = .noninteractive
    ) async throws -> (text: String, stored: PrivacyEncodedText?)? {
        // Demo Mode budget. One request = one count.
        let inDemo = await MainActor.run { DemoModeStore.shared.isActive }
        if inDemo {
            let exhausted = await MainActor.run { DemoModeStore.shared.isCallBudgetExhausted }
            guard !exhausted else { throw DemoError.callBudgetExhausted }
            await MainActor.run { DemoModeStore.shared.consumeCall() }
        }

        // Log raw JSON for debugging
        if DebugModeManager.isLoggingEnabled() {
            if let jsonData = try? JSONEncoder().encode(request),
               let jsonStr = String(data: jsonData, encoding: .utf8) {
                BackgroundSyncLogger.logDebug("[AIService] \(label) REQUEST JSON (\(jsonData.count) bytes, \(jsonStr.count) chars)")
            }
        }

        BackgroundSyncLogger.logDebug("[AIService] \(label): calling sendCompletionsWithToolsDirect...")
        let response: CompletionsResponse
        do {
            response = try await backend.sendCompletionsWithToolsDirect(request, privacy: privacy, onSSEEvent: onSSEEvent, invocation: invocation)
        } catch is AIOffError {
            // AI was turned off during the edit: end as the check above does, with no
            // Demo Mode call used.
            if inDemo {
                await MainActor.run { DemoModeStore.shared.refundCall() }
            }
            BackgroundSyncLogger.logDebug("[AIService] \(label): stopped — AI turned off")
            return nil
        } catch {
            if inDemo, DemoModeStore.shouldRefund(for: error) {
                await MainActor.run { DemoModeStore.shared.refundCall() }
            }
            throw error
        }
        BackgroundSyncLogger.logDebug("[AIService] \(label): sendCompletionsWithToolsDirect returned — assistant=\(response.assistant != nil) errorLen=\(response.error?.count ?? 0)")

        guard let text = response.assistant, !text.isEmpty else {
            BackgroundSyncLogger.logDebug("[AIService] \(label): no assistant text (errorLen=\(response.error?.count ?? 0))")
            BackgroundSyncLogger.logChatError("Edit without an answer: \(response.error ?? response.error_code ?? "no error given")")
            if let refusal = OwnKeyRefusal(response) { throw refusal }
            throw InlineEditFailure(message: "The edit couldn't be made. Please try again.")
        }

        BackgroundSyncLogger.logDebug("[AIService] \(label): raw response length=\(text.count)")
        return (text, response.privacyEncoded?.assistant)
    }

    /// Read a compose edit as the backend sends it to a client at the JSON protocol
    /// (`TabMailProtocolVersion` 2.0.0, ADR-IOS-114): one JSON object with `response`, the six
    /// recipient changes, `subject`, `body`, `text_message` and `change_command`. This app sends
    /// that marker, so this is the only reader of a compose edit; labelled text is not one.
    ///
    /// Keys this reader does not know are ignored, so a later protocol can add fields. A missing
    /// or malformed known field is an error (nil): a body or text message that is missing or
    /// blank, a wrong type,
    /// an add item without a non-blank email, a blank removal, or `"*"` beside other removals.
    /// An add item's name may be "" (the field then shows the email).
    ///
    /// Each recipient field is a delta: `[]` in both its add and its remove list leaves it
    /// unchanged (nil delta); `["*"]` in a remove list clears it. Each add item is one
    /// recipient and goes through `RecipientEntry` as its own entry, as typed text does
    /// (ADR-IOS-092).
    static func parseInlineEditResponse(_ rawText: String) -> InlineEditResult? {
        struct Added: Decodable {
            let name: String
            let email: String
        }
        struct Edit: Decodable {
            let response: String
            let add_to: [Added]
            let remove_to: [String]
            let add_cc: [Added]
            let remove_cc: [String]
            let add_bcc: [Added]
            let remove_bcc: [String]
            let subject: String
            let body: String
            let text_message: String
            let change_command: String
        }
        guard let data = rawText.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let edit = try? JSONDecoder().decode(Edit.self, from: data),
              !edit.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let textMessage = nonBlank(edit.text_message),
              case .some(let toDelta) = recipientDelta(adds: edit.add_to.map { ($0.name, $0.email) }, removes: edit.remove_to),
              case .some(let ccDelta) = recipientDelta(adds: edit.add_cc.map { ($0.name, $0.email) }, removes: edit.remove_cc),
              case .some(let bccDelta) = recipientDelta(adds: edit.add_bcc.map { ($0.name, $0.email) }, removes: edit.remove_bcc)
        else { return nil }

        return InlineEditResult(
            response: nonBlank(edit.response),
            // A blank subject is no subject from the model (the backend sends '' for one): the draft
            // keeps the subject the edit started from. Only a written subject replaces it.
            subject: edit.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : edit.subject,
            // The body as the backend sends it: the draft outside the edit stays verbatim.
            body: edit.body,
            toDelta: toDelta,
            ccDelta: ccDelta,
            bccDelta: bccDelta,
            textMessage: textMessage,
            changeCommand: nonBlank(edit.change_command),
            raw: rawText
        )
    }

    private static func nonBlank(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// One recipient field's change from its add items (name, email) and removals. Each item
    /// names exactly one mailbox, read with the address parser every send uses (`RecipientEntry`,
    /// ADR-IOS-092), and an add is written back with that parser's formatter
    /// (`RecipientEntry.text`). The outer nil is a malformed field: an item that names no mailbox or
    /// several, or `"*"` beside other removals, so the edit fails visibly and changes nothing; an
    /// inner nil is an unchanged field (both lists empty).
    static func recipientDelta(adds: [(name: String, email: String)], removes: [String]) -> RecipientDelta?? {
        var addTexts: [String] = []
        for item in adds {
            guard let address = singleMailbox(item.email) else { return .none }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            addTexts.append(RecipientEntry.text(name: name.isEmpty ? nil : name, address: address))
        }
        var removals: [String] = []
        for item in removes {
            if item.trimmingCharacters(in: .whitespacesAndNewlines) == "*" {
                removals.append("*")
                continue
            }
            guard let address = singleMailbox(item) else { return .none }
            removals.append(address.lowercased())
        }
        if removals.contains("*") && removals.count != 1 { return .none }
        if addTexts.isEmpty && removals.isEmpty { return .some(nil) }
        // Each item is an entry of its own, so nothing joins two items.
        return .some(RecipientDelta(adds: RecipientEntry(addTexts), removes: removals))
    }

    /// The one sendable mailbox `text` names; nil when it names none or several. Read with
    /// SwiftMail's one-element parser (`AddressListEntry`), so an item holding two elements, a group
    /// or the same mailbox twice is malformed, never deduplicated into one.
    private static func singleMailbox(_ text: String) -> String? {
        guard case .mailbox(let mailbox)? = AddressListEntry(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              isValidEmailAddress(mailbox.address) else { return nil }
        return mailbox.address
    }
}
