/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Per-tool-call context carrying the invoking chat session's UI delivery
/// channel. Invocation-scoped — distinct from the construction-scoped
/// `ToolContext` (which holds global deps captured once when tools are built as
/// registry singletons). Threaded from the chat surface down to
/// `AgentTool.execute(arguments:invocation:)` so a confirmation tool delivers
/// its card to the exact session that launched it, not a global slot. See
/// ADR-IOS-053.
struct ToolInvocation: Sendable {
    /// Delivery channel bound to the invoking chat session. `nil` for
    /// non-interactive callers (reply precompute, inline edit, task eval, BYOK
    /// smoke). A confirmation tool invoked with a nil sink fast-fails
    /// (`ok:false`) instead of suspending — see
    /// `AgentToolRouter.ActionConfirmation.awaitConfirmation(..., via:)`.
    let uiSink: (any AgentUISink)?
    /// Invoking session key, for logging/correlation only.
    let sessionKey: String?
    /// Set when the chat view's closed field sent the request: the email the field replies to and
    /// who the user chose in Reply to, as they were when it was sent (ADR-IOS-114 decision 11).
    /// The field's reply carries it (`ChatFieldCompose.reply`, `ComposeRequest.fieldReply`); nil
    /// for every other request, the agent's included.
    let fieldReply: ChatFieldReply?
    /// The chat that sent the request, where a compose card the turn asks for opens (ADR-IOS-053
    /// Phase 2): only a screen of that kind showing that chat takes the request. Nil when no screen
    /// can open one; the compose tools then fail fast instead of waiting for a card.
    let composeOrigin: ComposeOrigin?
    /// Set when the request was sent from the chat's reply field: the chat key its words were sent
    /// under (`ChatFieldWords.key(for:)`), captured as it was sent. The request's own transitions of
    /// the field (a compose card opening, its reply going out) land on this key in
    /// `ChatFieldWords`, never on whichever chat a pill shows by then (ADR-IOS-117).
    let fieldWordsKey: String?
    /// Set when the chat view's closed field sent the request: its email is written; the user's
    /// own bubble, still pulsing, stays up, and the call returns once it has been up long enough to read
    /// (`ChatThreadView.fieldMessageWritten`). The field's compose calls it just before it opens the
    /// compose card (ADR-IOS-114 decision 10, amended 2026-11-26).
    let fieldWritten: (@MainActor @Sendable () async -> Void)?
    /// The user's own words in the chat that asked, for the recipients a draft names (`AddedRecipients`).
    /// Nil when no chat asked.
    let ownWords: ChatOwnWords?
    /// Set by the tool loop for each round (`PrivacyToolLoop.roundScope`): the round's recorder, where a tool that
    /// cuts or excerpts records the text, and what a request the tool makes filters with (the agent's compose edit).
    /// Nil outside a round.
    private(set) var privacyRound: PrivacyRoundScope?
    /// Set for a call of a flagged chain: the arguments it forwards to a third party, as the model wrote them
    /// (`PrivacyToolCall.Prepared.forwarded`), while its other arguments are restored. Nil for a call outside one,
    /// whose arguments are as the model wrote them.
    private(set) var forwardedArguments: [String: JSONValue]?
    /// Set with `forwardedArguments`: those of them that are text as the tool stores them, each with its entries
    /// (`PrivacyToolCall.Prepared.stored`). Read through `storedArgument`.
    private(set) var storedArguments: [String: PrivacyEncodedText]?

    init(
        uiSink: (any AgentUISink)? = nil, sessionKey: String? = nil, fieldReply: ChatFieldReply? = nil,
        composeOrigin: ComposeOrigin? = nil, fieldWordsKey: String? = nil,
        fieldWritten: (@MainActor @Sendable () async -> Void)? = nil, ownWords: ChatOwnWords? = nil
    ) {
        self.uiSink = uiSink
        self.sessionKey = sessionKey
        self.fieldReply = fieldReply
        self.composeOrigin = composeOrigin
        self.fieldWordsKey = fieldWordsKey
        self.fieldWritten = fieldWritten
        self.ownWords = ownWords
    }

    /// This invocation for a round of a tool loop.
    func with(privacyRound: PrivacyRoundScope) -> ToolInvocation {
        var copy = self
        copy.privacyRound = privacyRound
        return copy
    }

    /// This invocation for one call, with the arguments it forwards in model form and their stored forms (nil when its
    /// chain is unflagged).
    func with(forwardedArguments: [String: JSONValue]?, stored: [String: PrivacyEncodedText]?) -> ToolInvocation {
        var copy = self
        copy.forwardedArguments = forwardedArguments
        copy.storedArguments = stored
        return copy
    }

    /// The text argument `name` as a tool stores it (stored AI text): on a call of a flagged chain, the model's own
    /// form, its ids in place, with their entries; on any other call `restored`, the argument as the call gave it (its
    /// chain hid nothing), with none. A flagged call that did not give it in the model's form throws `noModelForm`.
    func storedArgument(_ name: String, restored: String) throws -> PrivacyEncodedText {
        guard let storedArguments else { return PrivacyEncodedText(text: restored, values: .empty) }
        guard let stored = storedArguments[name] else { throw PrivacyFilterError.noModelForm }
        return stored
    }

    /// The no-UI invocation used by every non-interactive completion caller and
    /// as the `AgentTool` protocol/default fallback.
    static let noninteractive = ToolInvocation(uiSink: nil, sessionKey: nil)
}

/// Where an agent's compose card opens: the chat session that asked, and the kind of screen it was
/// asked on (ADR-IOS-053 Phase 2). Captured as the send starts; the compose tools stamp it on their
/// `AgentToolRouter.ComposeRequest`, and only a pill of that screen kind whose chat holds the session
/// key takes the request (`AgentToolRouter.takeCompose(for:)`). So the card opens on the screen that
/// asked, built by that screen, whichever other screens are mounted.
struct ComposeOrigin: Hashable, Sendable {
    enum Screen: Hashable, Sendable {
        /// The inbox's own chat.
        case inbox
        /// The email screen (`MessageDetailView`).
        case email
        /// The chat view (`ChatThreadView`), whose reply field's choice the card applies.
        case chat
    }

    let sessionKey: String
    let screen: Screen
    /// The account a new email the turn asks for is sent from, bound as the turn starts: the
    /// account the chat view's From shows (the pick, else the thread's newest email's), or of the
    /// email the email screen's chat is about. Nil in the inbox. `email_compose` puts the account it signs the body as here
    /// (`EmailComposeTool.sendingAccount`: this one, else the primary, else the oldest), so the
    /// card opens from it on every screen. Replies and forwards never read it: they go from `pick`
    /// for an email of its thread, else from their email's account (`sendingAccountId(for:)`).
    let fromAccountId: String?
    /// The account picked in the chat view's From, with its thread's emails, bound as the turn
    /// starts (ios#1890). Nil with no pick, and on every other screen.
    let pick: Pick?

    /// A From pick and the thread it was made in: the normalized Message-IDs of the chat's emails
    /// (`ChatThreadView.messageIds`).
    struct Pick: Hashable, Sendable {
        let accountId: String
        let threadMessageIds: Set<String>
    }

    init(sessionKey: String, screen: Screen, fromAccountId: String? = nil, pick: Pick? = nil) {
        self.sessionKey = sessionKey
        self.screen = screen
        self.fromAccountId = fromAccountId
        self.pick = pick
    }

    /// The picked account, when `email` is one of the pick's thread: a reply to or forward of it is
    /// sent from that account. Nil for an email outside the thread (an email the agent found
    /// elsewhere, or one without a Message-ID) and with no pick: it goes from its own account.
    func pickedAccountId(for email: MessageHeader) -> String? {
        guard let pick, let id = email.rfc822MessageId.map(EmailFilter.normalizeMessageId),
              pick.threadMessageIds.contains(id) else { return nil }
        return pick.accountId
    }

    /// The account a reply to or forward of `email` is sent from, and so signed as: one rule for the
    /// writer and the card (`AgentToolRouter.ComposeRequest.fromAccountId`).
    func sendingAccountId(for email: MessageHeader) -> String {
        pickedAccountId(for: email) ?? email.accountId
    }

    /// Why a compose tool invoked with no origin fails fast: no screen could ever take its card,
    /// so it never waits for one (as a confirmation tool with no sink, ADR-IOS-053).
    static let noScreenReason = "no chat screen to open the compose window on"
}

/// MainActor delivery channel owned by exactly one chat session. Replaces the
/// global `AgentToolRouter.pendingAction` slot (ADR-IOS-024): the confirmation
/// flow hands an `ActionConfirmation` to the invoking session's sink, which
/// appends it to that session's message list. Rendered level-triggered by the
/// pill bound to that session — no cross-view race, no edge-triggered
/// `.onChange`. See ADR-IOS-053.
protocol AgentUISink: Sendable {
    @MainActor func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation)
    /// Shows a line of the app's own in the session's chat: what a tool saved or removed without a card,
    /// exactly as written (`deliverNote` is for the app's fixed words).
    @MainActor func deliverNotice(_ text: String)
    /// A line the app itself writes into the chat, not the assistant. Default: none.
    @MainActor func deliverNote(_ text: String)
    /// The app's line above the assistant's question about `series` (`CalendarSeriesQuestion`).
    /// Default: none.
    @MainActor func deliverSeriesQuestion(_ series: String)
    /// Whether the chat holds the user's answer to that question. Default: no.
    @MainActor func seriesQuestionAnswered(_ series: String) -> Bool
    /// Whether this chat is open on the screen. Default: no.
    @MainActor var isOpen: Bool { get }
}

extension AgentUISink {
    @MainActor func deliverNote(_ text: String) {}
    @MainActor func deliverSeriesQuestion(_ series: String) {}
    @MainActor func seriesQuestionAnswered(_ series: String) -> Bool { false }
    @MainActor var isOpen: Bool { false }
}

/// Production `AgentUISink` bound to a `ChatPillState.Session`. Holds the session
/// reference captured at send time (not a key — a key re-lookup could resolve a
/// freshly-created empty session if the original was idle-evicted mid-turn,
/// silently dropping the card). `Session` is `@MainActor @Observable`, hence
/// implicitly `Sendable`, so this value type is `Sendable`.
struct SessionUISink: AgentUISink {
    let session: ChatPillState.Session
    /// The request was sent from the reply field: the chat key its words were sent under
    /// (`ToolInvocation.fieldWordsKey`). Its card's transition of the field lands there.
    var fieldWordsKey: String? = nil

    @MainActor func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
        // The request's own chat: a card empties the words it sent there (unless newer words were
        // typed), whichever chat the pill shows when the card arrives.
        if let fieldWordsKey { ChatFieldWords.shared.apply(.confirmationCard, to: fieldWordsKey) }
        // Appending is SwiftUI-mutation-safe (new rows don't invalidate existing
        // layout) and drives the pill's `ChatBubble` → `ActionConfirmationCard`
        // renderer declaratively. Content is empty; the card IS the row.
        session.chatMessages.append(
            ChatMessage(role: .agent, content: "", timestamp: Date(), actionConfirmation: confirmation)
        )
    }

    @MainActor func deliverNotice(_ text: String) {
        session.chatMessages.append(ChatMessage(role: .notice, content: text, timestamp: Date()))
    }

    @MainActor func deliverNote(_ text: String) {
        session.chatMessages.append(ChatMessage(role: .agent, content: text, timestamp: Date()))
    }

    @MainActor func deliverSeriesQuestion(_ series: String) {
        // Held twice in a row, for one series or for several, it is one line.
        if let last = session.chatMessages.indices.last, !session.chatMessages[last].asksAboutSeries.isEmpty {
            session.chatMessages[last].asksAboutSeries.insert(series)
            return
        }
        session.chatMessages.append(ChatMessage(
            role: .agent, content: CalendarSeriesQuestion.chatLine, timestamp: Date(), asksAboutSeries: [series]))
    }

    @MainActor func seriesQuestionAnswered(_ series: String) -> Bool {
        CalendarSeriesQuestion.isAnswered(series, in: session.chatMessages)
    }

    @MainActor var isOpen: Bool { !session.openPlaces.isEmpty }
}
