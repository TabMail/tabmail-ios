/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Client-side `email_compose` FSM tool matching TB addon's `email_compose.js`.
/// When a `request` (compose instruction) is present, calls `performInlineEdit()` with
/// mode `"edit_new"` to have the backend LLM generate subject + body — matching TB's
/// `runComposeEdit()` → `buildComposeEditChat()` → `system_prompt_compose_interactive` flow exactly.
/// Then opens ComposeView with the AI-generated content.
struct EmailComposeTool: AgentTool, Sendable {
    static let registeredName = "email_compose"
    let name = Self.registeredName
    private let ctx: ToolContext
    /// The compose edit a request runs (`EmailReplyTool.ComposeEdit`); tests answer it as the
    /// backend would.
    private let composeEdit: EmailReplyTool.ComposeEdit

    init(context: ToolContext? = nil, composeEdit: EmailReplyTool.ComposeEdit? = nil) {
        self.ctx = context ?? ToolContext()
        self.composeEdit = composeEdit ?? EmailReplyTool.chatComposeEdit
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    /// `invocation.composeOrigin`: the chat that asked, where the compose card opens
    /// (ADR-IOS-053 Phase 2). Without one no screen can open it, so the tool fails fast.
    /// `invocation.fieldWordsKey`: the request was sent from the chat's reply field; a sent card
    /// completes that send in `ChatFieldWords` (ADR-IOS-117).
    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // Parse recipients
        let to = Self.parseStringArray(arguments["to"]) ?? Self.parseStringArray(arguments["recipients"]) ?? []
        let cc = Self.parseStringArray(arguments["cc"]) ?? []
        let bcc = Self.parseStringArray(arguments["bcc"]) ?? []

        // Parse subject and body
        let subject: String?
        if case .string(let s) = arguments["subject"], !s.isEmpty {
            subject = s
        } else {
            subject = nil
        }

        let body: String?
        if case .string(let s) = arguments["body"], !s.isEmpty {
            body = s
        } else {
            body = nil
        }

        // Parse compose instruction (TB's "request" field).
        // When present, this triggers the full compose edit flow via performInlineEdit().
        let composeRequest: String?
        if case .string(let s) = arguments["request"], !s.isEmpty {
            composeRequest = s
        } else {
            composeRequest = nil
        }

        if to.isEmpty {
            return ComposeOutcome.failed("recipients parameter is required and must contain at least one recipient").describeForLLM
        }
        guard let origin = invocation.composeOrigin else {
            return ComposeOutcome.failed(ComposeOrigin.noScreenReason).describeForLLM
        }

        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[EmailComposeTool] Opening compose: to=\(to.count) cc=\(cc.count) subjectLen=\(subject?.count ?? 0) bodyLen=\(body?.count ?? 0) requestLen=\(composeRequest?.count ?? 0)") }

        // The account the new email is sent from, read once: the AI signs the body as this
        // account, and the card opens from it on every screen (`ComposeOrigin.fromAccountId`), so
        // the two cannot differ. Without one, nothing is written and no card opens.
        let account: Account
        do {
            guard let found = try await Self.sendingAccount(openEmailAccountId: origin.fromAccountId, db: ctx.db) else {
                return ComposeOutcome.failed(Self.noSendingAccountReason).describeForLLM
            }
            account = found
        } catch {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[EmailComposeTool] sending account read failed: \(error)") }
            return ComposeOutcome.failed(Self.accountsUnreadableReason).describeForLLM
        }

        // When a compose instruction is present, run it through the backend LLM
        // to generate the actual email content — matching TB's runComposeEdit() flow.
        var generatedSubject = subject
        var generatedBody = body
        if let composeRequest {
            do {
                let result = try await Self.runComposeEdit(
                    to: to,
                    cc: cc,
                    subject: subject,
                    body: body,
                    request: composeRequest,
                    mode: "edit_new",
                    sender: account,
                    privacyRound: invocation.privacyRound,
                    composeEdit: composeEdit
                )
                generatedSubject = result.subject ?? generatedSubject
                generatedBody = result.body ?? generatedBody
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[EmailComposeTool] AI generated: subjectLen=\(generatedSubject?.count ?? 0) bodyLen=\(generatedBody?.count ?? 0)") }
            } catch {
                BackgroundSyncLogger.logDebug("[EmailComposeTool] performInlineEdit failed: \(error) — opening compose with original content")
            }
        }

        let added = await AddedRecipients.opening(
            ComposeDraftGuards.Recipients().filling(
                to: RecipientEntry(to), cc: RecipientEntry(cc), bcc: RecipientEntry(bcc)),
            since: .nobody, invocation: invocation, contacts: ctx.contacts)
        // Suspend until the user sends, dismisses, or Stop cancels the task.
        let outcome = await ctx.router.enqueueComposeAndAwaitOutcome(fieldWordsKey: invocation.fieldWordsKey) { onOutcome, state in
            AgentToolRouter.ComposeRequest(
                mode: .compose,
                replyTo: nil,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: generatedSubject,
                body: generatedBody,
                origin: ComposeOrigin(sessionKey: origin.sessionKey, screen: origin.screen, fromAccountId: account.id),
                added: added,
                onOutcome: onOutcome,
                outcomeState: state
            )
        }
        return outcome.describeForLLM
    }

    // MARK: - Compose Edit (TB Parity)

    /// What the model hears when no mail account can send the new email (none is set up, or in demo
    /// the demo account is gone): nothing is written and no card opens.
    static let noSendingAccountReason = "there is no email account to send from, so no email was written"

    /// What the model hears when the accounts could not be read to pick the sender: nothing is
    /// written and no card opens.
    static let accountsUnreadableReason = "the email accounts could not be read, so no email was written; try again"

    /// The account a new email the assistant writes is sent from: the account of the email open
    /// where the user asked (`openEmailAccountId`: the chat's `ComposeOrigin.fromAccountId`, bound
    /// as the turn started on the chat view or the email screen), else the primary account, else
    /// the oldest account. It is picked from the accounts the sidebar lists
    /// (`Account.sidebarRequest`), so it is always a mail account: never a calendar-only one,
    /// which has no mail to send with.
    /// Demo boundary (ADR-IOS-038): in demo, compose MUST use the demo account — during
    /// debug-menu coexistence the real primary is ALSO isPrimary, so an unscoped lookup could
    /// pick (and send via) the real account. The sidebar's list is the demo account alone in
    /// demo and never has it otherwise.
    /// Nil when that list has no account; a failed read throws, so it is never taken for "no account".
    static func sendingAccount(openEmailAccountId: String?, db: any DatabaseReader & Sendable) async throws -> Account? {
        let demoActive = DemoModeStore.isDemoActive
        let accounts = try await db.read { db in
            try Account.sidebarRequest(demoActive: demoActive).fetchAll(db)
        }.filter(\.isActive)
        return accounts.first { $0.id == openEmailAccountId }
            ?? accounts.first { $0.isPrimary }
            ?? accounts.first
    }

    /// Shared compose edit flow matching TB's `runComposeEdit()`.
    /// Resolves prompts, builds `ComposeEditContext`, and calls `performInlineEdit()`.
    /// Used by the email_compose (mode "edit_new") and email_forward (mode "edit_forward") tools
    /// for full TB parity. email_reply (mode "edit_reply") builds the same context with
    /// `ComposeEditContext.make`, as the compose card does.
    /// `sender` is the account the email is sent from (a forward: the email's own account; a new
    /// email: `sendingAccount`); the AI signs the body with its display name, which the edit
    /// request sends as `user_name`.
    static func runComposeEdit(
        to: [String],
        cc: [String],
        subject: String?,
        body: String?,
        request: String,
        mode: String,
        relatedHeader: MessageHeader? = nil,
        relatedBodyText: String? = nil,
        sender account: Account?,
        privacyRound: PrivacyRoundScope?,
        composeEdit: EmailReplyTool.ComposeEdit
    ) async throws -> InlineEditResult {
        // Get composition prompt and KB text (MainActor-isolated)
        let (kbText, compositionPrompt) = await MainActor.run {
            (PromptStore.shared.kbText(), PromptStore.shared.compositionMarkdown())
        }

        // Build related email metadata for reply/forward modes
        let relatedDate: String
        let relatedSubject: String
        let relatedFrom: String
        let relatedTo: String
        let relatedCc: String
        let bodyText: String

        if let header = relatedHeader {
            relatedDate = AIService.formatTimestampForAgent(header.date)
            relatedSubject = header.subject
            let fromFormatted = header.fromAddress.isEmpty ? header.from : "\(header.from) <\(header.fromAddress)>"
            relatedFrom = fromFormatted
            relatedTo = header.to
            relatedCc = ""  // iOS MessageHeader doesn't store CC
            bodyText = relatedBodyText ?? header.snippet
        } else {
            relatedDate = ""
            relatedSubject = ""
            relatedFrom = ""
            relatedTo = ""
            relatedCc = ""
            bodyText = ""
        }

        // Each recipient keeps its role: `recipients` (recipients_json) is the To list, as in
        // TB's buildComposeEditChat, and Cc goes to ccRecipients (original_cc), so the AI
        // does not address a copied recipient as a primary one.
        // Recipients may be mailbox text (`Name <email>`); give the AI the addresses and
        // their names separately, as ComposeView's own edit context does.
        let toEntry = RecipientEntry(to)
        let ccEntry = RecipientEntry(cc)
        let context = ComposeEditContext(
            recipients: toEntry.addresses,
            toRecipients: toEntry.addresses,
            ccRecipients: ccEntry.addresses,
            bccRecipients: [],
            toDisplayNames: Self.displayNames(toEntry),
            ccDisplayNames: Self.displayNames(ccEntry),
            bccDisplayNames: [:],
            senderName: account?.displayName ?? "",
            senderEmail: account?.emailAddress ?? "",
            mode: mode,
            compositionPrompt: compositionPrompt,
            kbText: kbText,
            relatedDate: relatedDate,
            relatedSubject: relatedSubject,
            relatedFrom: relatedFrom,
            relatedTo: relatedTo,
            relatedCc: relatedCc,
            bodyText: bodyText,
            privacyRound: privacyRound
        )

        if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[EmailComposeTool] runComposeEdit: mode=\(mode) to=\(to.count) cc=\(cc.count) requestLen=\(request.count)") }

        return try await composeEdit(context, subject ?? "", body ?? "", request)
    }

    // MARK: - Helpers

    /// Display names by address, for the entry's recipients that carry one.
    static func displayNames(_ entry: RecipientEntry) -> [String: String] {
        var names: [String: String] = [:]
        for recipient in entry.recipients {
            if let name = recipient.name, !name.isEmpty { names[recipient.address] = name }
        }
        return names
    }

    /// Parse a JSON value as a string array.
    /// Handles: array of strings, array of `{"name": "...", "email": "..."}` objects (tool
    /// schema format), or a single string. An object item becomes `Name <email>` when it
    /// carries a name, else the bare `email`.
    static func parseStringArray(_ value: JSONValue?) -> [String]? {
        guard let value else { return nil }
        switch value {
        case .array(let arr):
            let strings = arr.compactMap { item -> String? in
                if case .string(let s) = item { return s }
                if case .dictionary(let dict) = item,
                   case .string(let email) = dict["email"], !email.isEmpty {
                    // Keep the display name the model gave, as TB's compose draft does
                    // (`name <email>`), rendered as a mailbox `RecipientEntry` reads back.
                    var name: String?
                    if case .string(let n) = dict["name"] {
                        let trimmed = n.trimmingCharacters(in: .whitespacesAndNewlines)
                        name = trimmed.isEmpty ? nil : trimmed
                    }
                    return RecipientEntry.text(name: name, address: email)
                }
                return nil
            }
            return strings.isEmpty ? nil : strings
        case .string(let s):
            return s.isEmpty ? nil : [s]
        default:
            return nil
        }
    }
}
