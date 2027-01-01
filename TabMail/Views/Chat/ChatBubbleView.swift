/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// One email of the chat: a gray bubble on the left from someone else, a blue one on the right
/// from the user. Text only; tapping it opens the email card, and tapping a link in it that link
/// (`ChatBubbleLinks`). In a group chat the sender's avatar
/// starts the name line above the bubble (`ChatSenderLine`), so the bubble keeps a two-person chat's
/// leading edge (owner smoke 2026-12-04, ios#1726).
struct ChatBubbleView: View {
    let item: ChatThread.Item
    let isGroup: Bool
    let extras: ChatMemberExtras?
    let isHighlighted: Bool
    /// Its summary is still to come (`ActiveAIQueue.givenUp`); without one the bubble shows the subject alone.
    var isSummarizing = true
    /// VoiceOver's actions for this email's swipe and the chat's, on the bubble itself.
    var actions: [ChatSwipeButton] = []
    /// A tap on a link in the text, or VoiceOver's action for it.
    var onLink: (ChatBubbleLinks.Link) -> Void = { _ in }
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: item.isOwn ? .trailing : .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 8) {
                if item.isOwn { Spacer(minLength: 0) }
                VStack(alignment: item.isOwn ? .trailing : .leading, spacing: 4) {
                    if showsSender || item.repliedOnlyTo != nil {
                        nameLine
                    }
                    bubble
                    if let ownFiles = extras?.ownFiles {
                        // Just sent: the chips the Sending bubble showed, until the copy's body is fetched.
                        AttachmentChipLabels(extras: ownFiles, alignment: item.isOwn ? .trailing : .leading)
                    } else if let attachments = extras?.attachments, !attachments.isEmpty {
                        // Each chip opens its own file by the attachment list's tap; "+N" and an
                        // attached email's chip open the card (ios#1733).
                        AttachmentListView(
                            message: item.header,
                            attachments: attachments,
                            chips: .init(
                                limit: ChatViewLayout.attachmentChipCount,
                                alignment: item.isOwn ? .trailing : .leading,
                                openCard: onOpen,
                                notListed: extras?.moreAttachments ?? 0
                            )
                        )
                    }
                    if let invite = extras?.invite {
                        ChatInviteCard(invite: invite, message: item.header)
                    }
                    if item.isOwn {
                        Text("Sent")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .containerRelativeFrame(.horizontal, alignment: item.isOwn ? .trailing : .leading) { width, _ in
                    width * ChatViewLayout.bubbleMaxWidthFraction
                }
                if !item.isOwn { Spacer(minLength: 0) }
            }
        }
        .padding(.horizontal)
    }

    private var showsSender: Bool { isGroup && !item.isOwn }

    /// The sender's name line above the bubble; in a group chat it starts with the sender's avatar.
    private var nameLine: some View { ChatSenderLine(item: item, showsAvatar: showsSender) }

    /// The full list: "You" for the user.
    static func listNames(_ only: ChatThread.OnlyTo) -> [String] {
        (only.includesYou ? ["You"] : []) + only.people.map(\.name)
    }

    private var bubble: some View {
        let words = item.textMessage.map(ChatBubbleLinks.init)
        return Button(action: onOpen) {
            // As wide as the wider of the words and the Details pin (`ChatBubbleStack`); the pin is
            // active, as the bubble opens the email.
            ChatBubbleStack(spacing: ChatViewLayout.detailsPinGap) {
                VStack(alignment: .leading, spacing: 6) {
                    if let words {
                        Text(words.shown(linkColor: item.isOwn ? .white : Theme.accent))
                            .font(.body)
                            .foregroundStyle(item.isOwn ? Color.white : Theme.textPrimary)
                            .multilineTextAlignment(.leading)
                    } else {
                        // No summary yet; already tappable.
                        Text(item.header.subject.isEmpty ? "(No subject)" : item.header.subject)
                            .font(.body)
                            .foregroundStyle(item.isOwn ? Color.white : Theme.textPrimary)
                            .lineLimit(2)
                        if isSummarizing {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                    .tint(item.isOwn ? Color.white : Theme.textSecondary)
                                Text("Summarizing")
                                    .font(.caption)
                                    .foregroundStyle(item.isOwn ? Color.white.opacity(0.8) : Theme.textSecondary)
                            }
                        }
                    }
                }
                ChatDetailsPin(
                    isActive: true,
                    color: item.isOwn ? ChatDetailsPin.ownColor(on: Color.white) : Theme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                    .fill(item.isOwn ? Theme.accent : Palette.chatIncomingBubble)
            )
            .overlay(
                RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                    .stroke(Theme.accent, lineWidth: isHighlighted ? 3 : 0)
                    .shadow(color: Theme.accent.opacity(isHighlighted ? 0.6 : 0), radius: 8)
            )
            .animation(.easeInOut(duration: 0.3), value: isHighlighted)
        }
        .buttonStyle(.plain)
        .environment(\.openURL, OpenURLAction { tapped in
            if let link = words?.link(for: tapped) { onLink(link) }
            return .handled
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(words))
        .accessibilityHint("Opens the email")
        // As the suggestion's bubble (`ChatSuggestionBubble`): the element ignores the Button inside it.
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier(isHighlighted ? Self.highlightedBubbleId : Self.bubbleId)
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            ForEach(actions) { action in
                Button(action.title, action: action.action)
            }
            // The avatar's "Copy Address": VoiceOver does not reach the avatar.
            if showsSender, let copy = AddressCopy.accessibilityAction(AddressCopy.person(item.sender)) {
                Button(copy.title) { AddressCopy.copy(copy.item) }
            }
            ForEach(Array((words?.links ?? []).enumerated()), id: \.offset) { _, link in
                Button(link.target.actionTitle) { onLink(link) }
            }
        }
    }

    /// The bubble's identifier, and the one it has while it glows (an email opened from search or
    /// a notification), so a test can tell which bubble glows. VoiceOver does not read either.
    static let bubbleId = "chat.bubble"
    static let highlightedBubbleId = "chat.bubble.highlighted"

    /// VoiceOver: what is on screen, in order.
    private func accessibilityText(_ words: ChatBubbleLinks?) -> String {
        Self.accessibilityText(item: item, words: words?.spoken ?? (isSummarizing ? "\(item.header.subject), summarizing" : item.header.subject))
    }

    /// "Priya Vasanth replied only to you, said: …"; "You replied only to Priya Vasanth, saying: …";
    /// "Sarah Chen said: …" for an email to everyone.
    static func accessibilityText(item: ChatThread.Item, words: String) -> String {
        let who = item.isOwn ? "You" : item.sender.name
        guard let only = item.repliedOnlyTo else { return "\(who) said: \(words)" }
        let names = only.names.joined(separator: ", ")
        return "\(who) replied only to \(names), \(item.isOwn ? "saying" : "said"): \(words)"
    }
}

/// The ready AI Suggestion: a ghost of the user's next message, where it lands once sent
/// (the newest outgoing place, under the last email). A dashed accent outline on a faded accent
/// fill, dark-blue text (`Palette.chatSuggestion*`), and "AI Suggestion · Tap to use" under it, so it reads plainly as not sent. A tap
/// on the bubble or its caption opens the compose card with the suggestion written out; nothing is sent from here.
/// Under the caption, the other reply that came with it, when there is one (`alternative`). Held in its
/// place while its card is up, and after a send until the reply's own bubble shows (`ChatHeldGhost`),
/// it has nothing to tap (`onTap` nil): no button, no hint, and its caption is "AI Suggestion" alone.
struct ChatSuggestionBubble: View {
    /// The suggestion's text version (`MessageHeader.replyTextMessage`).
    let text: String
    /// The tutorial's move is this tap: a pulse ring marks it.
    var pulses = false
    /// The "or reply:" link under the caption, with its own tap; nil, none.
    var alternative: ChatAlternativeLink? = nil
    /// Opens the suggestion's card; nil while it is held (`ChatHeldGhost`).
    let onTap: (() -> Void)?

    /// The line under the bubble: "Tap to use" only when there is a tap.
    var caption: String { onTap == nil ? ChatSuggestionConfig.label : ChatSuggestionConfig.statusLine }

    var body: some View {
        VStack(alignment: .trailing, spacing: ChatSuggestionConfig.alternativeGap) {
            ghost
            if let alternative { alternative }
        }
        .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in
            width * ChatViewLayout.bubbleMaxWidthFraction
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal)
    }

    @ViewBuilder private var ghost: some View {
        if let onTap {
            // One button, bubble and caption, so the caption's "Tap to use" is a tap target too.
            Button(action: onTap) {
                look
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Opens the email, ready to review and send")
            .accessibilityAddTraits(.isButton)
            // The combined element ignores the Button inside it, so its activation is its own:
            // without this, VoiceOver's double tap opened nothing.
            .accessibilityAction { onTap() }
            .accessibilityIdentifier(Self.bubbleId)
        } else {
            // Held behind its open card: the same look, with nothing to tap.
            look
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
                .accessibilityIdentifier(Self.bubbleId)
        }
    }

    private var accessibilityText: String { "\(ChatSuggestionConfig.label): \(ChatBubbleLinks(text).spoken)" }

    /// The bubble and its caption.
    private var look: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(ChatBubbleLinks(text).shown())
                .font(.body)
                .foregroundStyle(Palette.chatSuggestionText)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                        .fill(Palette.chatSuggestionFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                        .stroke(Palette.chatSuggestionStroke, style: StrokeStyle(
                            lineWidth: ChatViewLayout.suggestionStrokeWidth, dash: ChatViewLayout.suggestionDash))
                )
                .overlay {
                    if pulses {
                        TutorialPulseRing(shape: RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius))
                    }
                }
            Text(caption)
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    /// The ghost, as tests find it.
    static let bubbleId = "chat.aiSuggestion"
}

/// The other reply that came with the AI Suggestion (`ChatReplyField.alternative`), as a light line
/// under the ghost's caption: a gray "or", then the reply in blue (ADR-IOS-114 decision 10; owner
/// 2026-11-26, mock E3; no chevron since the owner's smoke on 2026-12-03). A reply that wraps keeps
/// its lines aligned with its own start, after "or". A tap puts the reply in the field, ready to edit or
/// send (`put`); it never sends, and the ghost keeps its own tap. It shows only while the field is
/// empty, so a tap never replaces the user's own words. It reads them here, in its own view, so a
/// keystroke redraws this line and not the chat. The chat gives none while a dictation is under
/// way (`ChatReplyField.dictationChanged`).
struct ChatAlternativeLink: View {
    let reply: String
    /// The chat's words key (`ChatFieldWords.key(for:)`): whose field it fills.
    let wordsKey: String
    let put: () -> Void

    var body: some View {
        if ChatFieldWords.shared.fill(for: wordsKey).words.isEmpty {
            Button(action: put) {
                // "or" and the reply side by side, so a wrapped line starts under the reply's first
                // word, not under "or" (owner smoke 2026-12-03); the block stays at the row's trailing edge.
                HStack(alignment: .firstTextBaseline, spacing: ChatSuggestionConfig.alternativeLeadGap) {
                    Text(ChatSuggestionConfig.alternativeLead)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize()
                    Text(reply)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.accent)
                        .multilineTextAlignment(.leading)
                        .lineLimit(ChatSuggestionConfig.alternativeLineLimit)
                }
                .font(.footnote)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ChatSuggestionConfig.alternativeLabel(reply))
            .accessibilityHint("Puts it in the field")
            .accessibilityIdentifier(Self.linkId)
        }
    }

    /// The line, as tests find it.
    static let linkId = "chat.aiSuggestionAlternative"
}

/// The user's own message from the closed field (`ChatFieldMessage`): their words, verbatim, in
/// their own blue bubble where the reply lands once sent. While the field's Send runs, the line
/// under it, where "Sent" goes on a sent email, says what is happening ("Writing your email",
/// `status`). It pulses softly from a short wait after Send until its compose card opens
/// (`pulseOpacity`), the written hold included; still while held behind the card. Nothing to tap: its
/// Details pin is there, inactive, so the bubble keeps its look as it turns into the Sending bubble
/// and the email's own (`ChatDetailsPin`).
struct ChatFieldMessageBubble: View {
    let text: String
    var pulses = false
    /// The line under the bubble; nil for none (held behind its card).
    var status: String?
    /// When the bubble went up: the pulse's wait runs from here.
    @State private var shownAt = Date.now

    var body: some View {
        let words = ChatBubbleLinks(text)
        VStack(alignment: .trailing, spacing: 4) {
            // Paused, the timeline draws once and the bubble is at full opacity.
            TimelineView(.animation(minimumInterval: ChatSuggestionConfig.dotFrameInterval, paused: !pulses)) { context in
                ChatBubbleStack(spacing: ChatViewLayout.detailsPinGap) {
                    Text(words.shown())
                        .font(.body)
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.leading)
                    ChatDetailsPin(isActive: false, color: ChatDetailsPin.ownColor(on: Color.white))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                        .fill(Theme.accent)
                )
                .opacity(pulses ? Self.pulseOpacity(sinceShown: context.date.timeIntervalSince(shownAt)) : 1)
            }
            if let status {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pulses ? "You said: \(words.spoken), writing your email" : "You said: \(words.spoken)")
        .accessibilityIdentifier(pulses ? Self.writingId : Self.bubbleId)
        .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in
            width * ChatViewLayout.bubbleMaxWidthFraction
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal)
    }

    /// The bubble's opacity `elapsed` seconds after it went up: full through
    /// `ChatSuggestionConfig.fieldMessagePulseDelay`, then from full, smoothly, down to
    /// `fieldMessageDimOpacity` at half of each `fieldMessagePulsePeriod` and back up.
    static func pulseOpacity(sinceShown elapsed: Double) -> Double {
        let pulsing = elapsed - ChatSuggestionConfig.fieldMessagePulseDelay
        guard pulsing > 0 else { return 1 }
        let depth = (1 - cos(2 * Double.pi * pulsing / ChatSuggestionConfig.fieldMessagePulsePeriod)) / 2
        return 1 - (1 - ChatSuggestionConfig.fieldMessageDimOpacity) * depth
    }

    /// The bubble, as tests find it: pulsing until its card opens, and held behind the card.
    static let writingId = "chat.fieldMessage.writing"
    static let bubbleId = "chat.fieldMessage"
}

/// The AI Suggestion while it is written: the ghost's dashed bubble holding three pulsing dots,
/// with "AI Suggestion · Writing" under it, in the ghost's place (the last chat row, above the
/// field). It grows into `ChatSuggestionBubble` when the suggestion is stored. Nothing to tap.
struct ChatSuggestionWorkingBubble: View {
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            TimelineView(.animation(minimumInterval: ChatSuggestionConfig.dotFrameInterval)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: ChatSuggestionConfig.dotSpacing) {
                    ForEach(0..<3, id: \.self) { index in
                        Circle()
                            .fill(Palette.chatSuggestionStroke)
                            .frame(width: ChatSuggestionConfig.dotSize, height: ChatSuggestionConfig.dotSize)
                            .opacity(Self.dotOpacity(at: time - Double(index) * ChatSuggestionConfig.dotStagger))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                    .fill(Palette.chatSuggestionFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                    .stroke(Palette.chatSuggestionStroke, style: StrokeStyle(
                        lineWidth: ChatViewLayout.suggestionStrokeWidth, dash: ChatViewLayout.suggestionDash))
            )
            Text(ChatSuggestionConfig.writingLine)
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ChatSuggestionConfig.writingLine)
        .accessibilityIdentifier(Self.bubbleId)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal)
    }

    /// A dot's opacity at `time`: dim, full at half the period, dim again.
    static func dotOpacity(at time: Double) -> Double {
        let period = ChatSuggestionConfig.dotPulsePeriod
        let phase = (time.truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period) / period
        let rise = 1 - abs(phase * 2 - 1)
        return ChatSuggestionConfig.dotDimOpacity + (1 - ChatSuggestionConfig.dotDimOpacity) * rise
    }

    /// The working bubble, as tests find it.
    static let bubbleId = "chat.aiSuggestion.writing"
}

/// A reply in the outbox that has not gone out yet (`ChatUnsentReply`): a blue bubble with the
/// email's summary once it is made ("Summarizing" until then) and its Details pin, inactive (there is
/// nothing to open yet, `ChatDetailsPin`), and under it "Sending", as under every email of the user's. A send that has to wait says why, as
/// the Outbox does. A send that failed for good reads "Not sent", with the red mark beside
/// the bubble as in Messages; touch and hold offers Retry, the Outbox's own for the
/// same row, and Delete, which removes the row and the draft it kept. A send the outbox filed reads "Sent", with nothing to undo,
/// until the chat shows its email (`ChatSendBubbles`).
struct ChatUnsentReplyBubble: View {
    let reply: ChatUnsentReply
    let retry: () -> Void
    let delete: () -> Void
    /// Undo send while the row's undo window lasts (`ChatUndoSendStatus`).
    let undo: () -> Void

    private var notSent: Bool { reply.failed }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            bubble
            if notSent {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.destructive)
                    .accessibilityLabel("Not sent")
                    .accessibilityIdentifier(Self.notSentMarkId)
                    .accessibilityAction(named: "Retry", retry)
                    .accessibilityAction(named: "Delete", delete)
            }
        }
        .contextMenu { if notSent { failedSendMenu } }
        .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in
            width * ChatViewLayout.bubbleMaxWidthFraction
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal)
    }

    static let notSentMarkId = "chat.unsentReply.notSent"
    /// The bubble itself, without its status line, as tests find it.
    static let bubbleId = "chat.unsentReply.bubble"

    @ViewBuilder
    private var failedSendMenu: some View {
        Button(action: retry) { Label("Retry", systemImage: "arrow.clockwise") }
        Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
    }

    private var bubble: some View {
        let words = reply.textMessage.map(ChatBubbleLinks.init)
        return ChatUndoSendTimeline(reply: reply) { look, secondsLeft in
            VStack(alignment: .trailing, spacing: 4) {
                ChatUndoSendFill(look: look) { textColor in
                    // The words, then the Details pin, inactive while the email is sending, as the
                    // email's own bubble lays them out, so it keeps the bubble's size when it takes
                    // its place.
                    ChatBubbleStack(spacing: ChatViewLayout.detailsPinGap) {
                        Group {
                            // Each branch says what it shows, so VoiceOver reads what is on screen.
                            if let words {
                                Text(words.shown())
                                    .font(.body)
                                    .foregroundStyle(textColor)
                                    .multilineTextAlignment(.leading)
                                    .accessibilityLabel("You said: \(words.spoken)")
                            } else {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini).tint(textColor)
                                    Text("Summarizing")
                                        .font(.caption)
                                        .foregroundStyle(textColor.opacity(0.8))
                                }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("You said: summarizing")
                            }
                        }
                        ChatDetailsPin(isActive: false, color: ChatDetailsPin.ownColor(on: textColor))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(Self.bubbleId)
                // The email's attachments from the Send on, as its own bubble shows them, with
                // nothing to tap until that bubble takes over (#1704).
                if let chips = reply.attachmentChips {
                    AttachmentChipLabels(extras: chips, alignment: .trailing)
                }
                ChatUndoSendStatus(reply: reply, secondsLeft: secondsLeft, undo: undo)
            }
        }
    }
}

/// The invite's details from its calendar file, laid out like the agent's event card, with
/// today's add-to-calendar screen behind the button. The button reads the calendar file from the
/// email's body, fetching the body again when a cleanup took it (`ChatInvite.calendarText`).
struct ChatInviteCard: View {
    let invite: ChatInvite
    let message: MessageHeader

    @State private var isLoading = false
    @State private var loadFailed = false
    /// The tap's read (and fetch), ended when the card goes away so a late import never opens
    /// over another screen.
    @State private var addTask: Task<Void, Never>?

    var body: some View {
        // One read of the device's zone. The invite's times are shown in it, so the card names no
        // zone, as the agent's card does for times in the device's zone.
        let deviceZone = TimeZone.current
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "calendar")
                    .font(.caption)
                    .foregroundStyle(Theme.accent.opacity(0.7))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(invite.title.isEmpty ? "Invitation" : invite.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    if let times = invite.shownTimes(in: deviceZone) {
                        Text(CalendarEventFormat.time(
                            start: times.start, end: times.end,
                            isAllDay: invite.isAllDay, timeZone: deviceZone))
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if !people.isEmpty {
                        Label {
                            Text(people).lineLimit(2)
                        } icon: {
                            Image(systemName: "person.2")
                        }
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Button {
                addTask?.cancel()
                addTask = Task { await addToCalendar() }
            } label: {
                Group {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Add to Calendar")
                    }
                }
                .font(.subheadline)
                .fontWeight(.medium)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(Theme.accent)
            .disabled(isLoading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.boxBg))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.separator, lineWidth: 0.5))
        .onDisappear { addTask?.cancel() }
        .alert("Couldn't load the invitation", isPresented: $loadFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
    }

    private var people: String { invite.peopleLine }

    private func addToCalendar() async {
        isLoading = true
        defer { isLoading = false }
        let text = try? await ChatInvite.calendarText(
            for: message, pool: AppDatabase.dbPool,
            fetchBody: { try await AccountManager.shared.fetchBody(for: $0) })
        // The card went away while the body was read or fetched: nothing opens.
        guard !Task.isCancelled else { return }
        guard let text else {
            loadFailed = true
            return
        }
        ICSCalendarImporter.presentCalendarImport(icsText: text)
    }
}

/// The "Unread" line where unread starts.
struct ChatUnreadLine: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Theme.accent.opacity(0.4)).frame(height: 1)
            Text("Unread")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(Theme.accent)
            Rectangle().fill(Theme.accent.opacity(0.4)).frame(height: 1)
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// The sender's name above a bubble (`ChatBubbleView`).
struct ChatSenderLine: View {
    let item: ChatThread.Item
    /// Group chats, someone else's email: the sender's avatar starts the name line, so it takes no
    /// column of its own beside the bubble (owner smoke 2026-12-04, ios#1726).
    let showsAvatar: Bool

    @State private var showsOnlyList: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The avatar grows with the name's text size.
    @ScaledMetric(relativeTo: .footnote) private var avatarSize = ChatViewLayout.nameLineAvatarSize

    /// `showsOnlyList`: the full "replied only to" list starts open.
    init(item: ChatThread.Item, showsAvatar: Bool = false, showsOnlyList: Bool = false) {
        self.item = item
        self.showsAvatar = showsAvatar
        _showsOnlyList = State(initialValue: showsOnlyList)
    }

    /// The label's tap: opens the full "replied only to" list.
    func openRecipientList() {
        showsOnlyList = true
    }

    /// The sender's name (group chats), or "You" on the user's own email, with a gray
    /// "(replied only to …)" when the email did not go to everyone. One line; tap the
    /// label for the full list. At accessibility text sizes the name is one line of its own,
    /// truncating, and the label wraps below it, so neither runs off the screen. With
    /// `showsAvatar` the sender's avatar comes first on the name's line, in both layouts.
    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: item.isOwn ? .trailing : .leading, spacing: 4) {
                    withAvatar {
                        senderName
                            .lineLimit(1)
                    }
                    if let only = item.repliedOnlyTo {
                        onlyToLabel(only)
                            .lineLimit(nil)
                            .multilineTextAlignment(item.isOwn ? .trailing : .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                withAvatar {
                    // On one baseline: the name is a step larger than the label after it.
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        senderName
                            .fixedSize()
                        if let only = item.repliedOnlyTo {
                            onlyToLabel(only)
                        }
                    }
                    .lineLimit(1)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// `line` with the sender's avatar before it when `showsAvatar`, centered on it. The avatar keeps
    /// its Copy Address menu; VoiceOver gets the same copy as the bubble's action (`ChatBubbleView`).
    @ViewBuilder
    private func withAvatar<Line: View>(@ViewBuilder _ line: () -> Line) -> some View {
        if showsAvatar {
            HStack(alignment: .center, spacing: ChatViewLayout.nameLineAvatarGap) {
                ChatAvatar(person: item.sender, size: avatarSize)
                    .contentShape(.contextMenuPreview, Circle())
                    .copyAddressMenu(AddressCopy.person(item.sender))
                line()
            }
        } else {
            line()
        }
    }

    /// The sender's name, a step larger than the "(replied only to …)" label after it.
    static let nameFont = Font.footnote

    private var senderName: some View {
        Text(item.isOwn ? "You" : item.sender.name)
            .font(Self.nameFont)
            .fontWeight(.medium)
            .foregroundStyle(item.isOwn ? Theme.textSecondary : ChatAvatar.color(for: item.sender))
    }

    private func onlyToLabel(_ only: ChatThread.OnlyTo) -> some View {
        Button { openRecipientList() } label: {
            Text("(replied only to \(only.label()))")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showsOnlyList) {
            ChatPeopleList(
                title: "\(item.isOwn ? "You" : item.sender.name) replied only to",
                names: ChatBubbleView.listNames(only))
        }
    }
}
