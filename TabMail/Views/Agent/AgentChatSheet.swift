/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

struct ChatMessage: Identifiable {
    let id = UUID()
    let role: Role
    var content: String
    let timestamp: Date
    var animate: Bool = false
    /// Non-nil when this message is a confirmation card (archive/delete).
    var actionConfirmation: AgentToolRouter.ActionConfirmation?
    /// The repeating events the app wrote this line for (`CalendarSeriesQuestion`): nothing was
    /// changed, and the assistant asks which occurrences the user means. Empty for any other row.
    var asksAboutSeries: Set<String> = []

    enum Role {
        case user
        case agent
        case warning
        /// The app's own line, never the assistant's words: what a tool saved or removed without a card.
        case notice
        /// Why the provider of the user's own API key refused a request, in its own words (`OwnKeyRefusal`). They can
        /// repeat part of the key, so they stay on this screen: no dictation sends them along and no report offers to.
        case providerError
    }
}

struct ChatBubble: View {
    let message: ChatMessage
    var onLineRevealed: (() -> Void)?

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 60) }

            if let confirmation = message.actionConfirmation {
                // Confirmation card (archive/delete) — full width, left-aligned
                ActionConfirmationCard(confirmation: confirmation)
            } else if message.role == .warning {
                // Warning messages: orange-styled banner (e.g. subscription required)
                WarningBubble(content: message.content)
            } else if message.role == .notice {
                // As written: no markdown, so nothing in the saved text is hidden or becomes a link.
                Label {
                    Text(verbatim: message.content)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "bell")
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 20)
            } else if message.role == .providerError {
                // As an agent's line, but plain text: the words are the provider's, so no Markdown link of theirs is one.
                Text(message.content)
                    .font(.subheadline)
                Spacer(minLength: 20)
            } else if message.role == .agent {
                // Agent messages: flat/transparent, left-aligned, wide
                // NOTE: Do NOT apply .foregroundStyle here — it overrides link/pill colors.
                // MarkdownChatText handles its own text color internally.
                MarkdownChatText(content: message.content, animate: message.animate, onLineRevealed: onLineRevealed)
                    .tint(Theme.accent)
                    .reportConcern(contentType: .chatMessage, content: message.content)
                Spacer(minLength: 20)
            } else {
                // User messages: right-aligned bubble with accent background
                Text(message.content)
                    .font(.subheadline)
                    .fontWeight(.regular)
                    .padding(10)
                    .background(Theme.accent)
                    .foregroundStyle(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
        }
    }
}

// MARK: - Warning Bubble

/// Warning banner with orange styling for subscription/quota errors and an ended sign-in.
/// "TabMail Account" is rendered as a tappable link that deep-links to the account dashboard.
/// Tapping the banner navigates to the TabMail Account screen.
struct WarningBubble: View {
    let content: String
    @Environment(\.accountLineTaps) private var accountLineTaps

    var body: some View {
        Button {
            AccountLine.tapped(in: accountLineTaps)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Palette.archive)
                linkedText
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.archive.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var linkedText: some View {
        let linkTarget = "TabMail Account"
        if let range = content.range(of: linkTarget) {
            let before = String(content[content.startIndex..<range.lowerBound])
            let after = String(content[range.upperBound..<content.endIndex])
            return Text("\(Text(before).foregroundStyle(Palette.textColor))\(Text(linkTarget).foregroundStyle(Palette.link).underline())\(Text(after).foregroundStyle(Palette.textColor))")
                .font(.subheadline)
        } else {
            return Text(content)
                .font(.subheadline)
                .foregroundStyle(Palette.textColor)
        }
    }
}

extension EnvironmentValues {
    /// Counts the taps on the line that names TabMail Account, for the screen it stands in when that screen is over
    /// the mail screens (a compose, a new email's chat, one email's card, Search): it closes first, as its own Close or Back does, and
    /// then passes the tap on (`AccountLine.tapped`). Nil on the mail screens: the page opens.
    @Entry var accountLineTaps: Binding<Int>?
}

enum AccountLine {
    /// A tap on the line, or one passed on by a screen that closed for it: `screen` takes it, and with none the page opens.
    @MainActor static func tapped(in screen: Binding<Int>?) {
        if let screen {
            screen.wrappedValue += 1
        } else {
            NotificationCenter.default.post(name: .navigateToAccount, object: nil)
        }
    }
}

// MARK: - Google's Question

/// Google's own question about a change, inside the app's card: its text, its title right above the buttons, and
/// exactly its choices in its words. The card's headline says that Google asks.
struct GoogleQuestionView: View {
    let question: GoogleQuestion
    /// Google's product that asks. VoiceOver names it before Google's text, which can quote a stranger's title or
    /// email and must not sound like the app's own words; on the screen a line divides the two.
    let product: String
    let tint: Color
    let onChoose: (GoogleQuestion.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let text = Self.formatted(question.message)
            Text(text)
                .font(.footnote)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("From \(product): \(String(text.characters))")
            Text(question.title)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let allow = question.mainChoice, question.choices.count == 2,
               let decline = question.choices.first(where: { $0 != allow }) {
                // Side by side as on the app's other cards; below each other where the names don't fit.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        Spacer(minLength: 0)
                        button(decline, .plain)
                        button(allow, .main)
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        button(allow, .main)
                        button(decline, .plain)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                // Every choice is a button of its own, in Google's order, with room between them: an "Always allow"
                // lasts for months.
                VStack(spacing: 12) {
                    ForEach(question.choices, id: \.id) { choice in
                        button(choice, Self.look(of: choice, in: question), isWide: true)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    enum Look { case main, outlined, plain }

    /// An "Always allow" is never the main button, and nothing is when a choice isn't known.
    static func look(of choice: GoogleQuestion.Choice, in question: GoogleQuestion) -> Look {
        guard let main = question.mainChoice else { return .outlined }
        return choice == main ? .main : choice.id == GoogleQuestion.declineId ? .plain : .outlined
    }

    private func button(_ choice: GoogleQuestion.Choice, _ look: Look, isWide: Bool = false) -> some View {
        Button {
            onChoose(choice)
        } label: {
            Text(choice.name)
                .font(.footnote)
                .fontWeight(look == .main ? .semibold : .regular)
                .foregroundStyle(look == .main ? .white : look == .plain ? Theme.textSecondary : Theme.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: isWide ? .infinity : nil)
                .padding(.horizontal, look == .plain && !isWide ? 0 : 12)
                .padding(.vertical, isWide ? 10 : 8)
                .background(look == .main ? tint : .clear, in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if look == .outlined {
                        RoundedRectangle(cornerRadius: 6).stroke(Theme.textSecondary.opacity(0.4), lineWidth: 1)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    /// Whether a line of Google's text is `name`, alone or after a label ("Subject: …"). A name Google shortened or
    /// wrote in another way isn't found, and the app's own line then stays.
    static func shows(_ name: String, in question: GoogleQuestion) -> Bool {
        let name = comparable(name)
        guard !name.isEmpty else { return false }
        return String(formatted(question.message).characters).split(whereSeparator: \.isNewline).contains {
            let line = comparable(String($0))
            return line == name || line.hasSuffix(": \(name)")
        }
    }

    /// Without the invisible marks and the wide "@" Google puts into addresses, and with single spaces.
    private static func comparable(_ text: String) -> String {
        let visible = text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }
        return String(String.UnicodeScalarView(visible)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Bold and line breaks only. The text can quote an event or an email of someone else's, so it opens no
    /// link and loads no picture; HTML stays text.
    static func formatted(_ message: String) -> AttributedString {
        guard var text = try? AttributedString(
            markdown: message, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return AttributedString(message) }
        text.link = nil
        text.imageURL = nil
        return text
    }
}

// MARK: - Action Confirmation Card

/// Inline confirmation card for actions requiring user approval (ADR-IOS-024).
/// Supports email actions (archive/delete), contact actions (create/edit/delete),
/// calendar event actions (create/edit/delete), templates, a knowledge base entry
/// (save/remove) and a setting (turn on).
/// Matches ComposeView's `suggestionBubble` styling with detail rows.
struct ActionConfirmationCard: View {
    let confirmation: AgentToolRouter.ActionConfirmation
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var responded: Bool { confirmation.responseState.responded }
    private var accepted: Bool { confirmation.responseState.accepted }
    /// The card flips to a red/⚠ failed state when the tool sets
    /// `failureReason` after a permanent provider/queue failure. Only
    /// meaningful when accepted is true — declined cards stay "Cancelled".
    private var failureReason: String? { confirmation.responseState.failureReason }
    private var failed: Bool { accepted && failureReason != nil }

    private var isContactAction: Bool {
        confirmation.action == .contactCreate || confirmation.action == .contactEdit || confirmation.action == .contactDelete
    }

    private var isCalendarAction: Bool {
        confirmation.action == .calendarEventCreate || confirmation.action == .calendarEventEdit || confirmation.action == .calendarEventDelete
    }

    private var isTemplateAction: Bool {
        confirmation.action == .templateCreate || confirmation.action == .templateEdit || confirmation.action == .templateDelete || confirmation.action == .templateShare || confirmation.action == .templateDownload
    }

    private var accentColor: Color {
        // Failure trumps the action's normal tint — the user needs to see the
        // card didn't go through.
        if failed { return .orange }
        switch confirmation.action {
        case .archive, .contactCreate, .contactEdit, .calendarEventCreate, .calendarEventEdit, .templateCreate, .templateEdit, .templateShare, .templateDownload,
             .knowledgeAdd, .settingTurnOn, .attachmentOpen, .calendarRead, .assistantSignIn: return Theme.accent
        case .delete, .contactDelete, .calendarEventDelete, .templateDelete, .knowledgeRemove: return .red
        }
    }

    var actionVerb: String {
        switch confirmation.action {
        case .archive: return "Archive"
        case .delete, .contactDelete, .calendarEventDelete: return "Delete"
        case .contactEdit, .calendarEventEdit: return "Edit"
        case .contactCreate, .calendarEventCreate, .templateCreate: return "Create"
        case .templateEdit: return "Edit"
        case .templateDelete: return "Delete"
        case .templateShare: return "Share"
        case .templateDownload: return "Download"
        case .knowledgeAdd: return "Save"
        case .knowledgeRemove: return "Remove"
        case .settingTurnOn: return "Turn on"
        case .attachmentOpen: return "Open"
        case .calendarRead: return "Read"
        case .assistantSignIn: return "Sign in"
        }
    }

    private var pastTenseVerb: String {
        switch confirmation.action {
        case .archive: return "Archived"
        case .delete, .contactDelete, .calendarEventDelete, .templateDelete: return "Deleted"
        case .contactEdit, .calendarEventEdit, .templateEdit: return "Edited"
        case .contactCreate, .calendarEventCreate, .templateCreate: return "Created"
        case .templateShare: return "Shared"
        case .templateDownload: return "Downloaded"
        case .knowledgeAdd: return "Saved"
        case .knowledgeRemove: return "Removed"
        case .settingTurnOn: return "Turned on"
        case .attachmentOpen: return "Opened"
        case .calendarRead: return "Read"
        case .assistantSignIn: return "Signed in"
        }
    }

    private var actionIcon: String {
        switch confirmation.action {
        case .archive: return "archivebox"
        case .delete: return "trash"
        case .contactCreate: return "person.badge.plus"
        case .contactEdit: return "pencil"
        case .contactDelete: return "person.badge.minus"
        case .calendarEventCreate: return "calendar.badge.plus"
        case .calendarEventEdit: return "calendar.badge.clock"
        case .calendarEventDelete: return "calendar.badge.minus"
        case .templateCreate: return "doc.badge.plus"
        case .templateEdit: return "doc.badge.gearshape"
        case .templateDelete: return "doc.badge.minus"
        case .templateShare: return "square.and.arrow.up"
        case .templateDownload: return "arrow.down.circle"
        case .knowledgeAdd: return "brain"
        case .knowledgeRemove: return "minus.circle"
        case .settingTurnOn: return "globe"
        case .attachmentOpen: return "doc.richtext"
        case .calendarRead: return "calendar"
        case .assistantSignIn: return "person.badge.key"
        }
    }

    private var itemNoun: String {
        if confirmation.action == .settingTurnOn { return "setting" }
        if confirmation.text != nil { return "knowledge base entry" }
        if confirmation.action == .attachmentOpen { return "file" }
        if isTemplateAction { return "template" }
        if isCalendarAction { return "event" }
        if isContactAction { return "contact" }
        return "email"
    }

    private var googleProduct: String { isCalendarAction || confirmation.action == .calendarRead ? "Google Calendar" : "Gmail" }

    /// Google's question while it waits for the tap.
    private var openQuestion: GoogleQuestion? { responded ? nil : confirmation.question }

    /// Whether the card names the event or email itself. While Google's text does, it would stand there twice; after
    /// the tap that text is gone. That text may leave out what changes: for a new or changed event the line may go only
    /// because the app's own card, with the same values, has always just shown it.
    var showsItems: Bool {
        guard let question = openQuestion else { return true }
        let names = isCalendarAction ? confirmation.calendarEvents.map(\.title) : confirmation.emails.map(\.subject)
        return !names.allSatisfy { GoogleQuestionView.shows($0, in: question) }
    }

    private var itemCount: Int {
        if confirmation.text != nil { return 1 }
        if confirmation.action == .attachmentOpen { return confirmation.files.count }
        if isTemplateAction { return confirmation.templates.count }
        if isCalendarAction { return confirmation.calendarEvents.count }
        if isContactAction { return confirmation.contacts.count }
        return confirmation.emails.count
    }

    /// Which of several items this card is about, and the way to end them all.
    @ViewBuilder
    private func place(_ step: AgentToolRouter.ActionConfirmation.Step) -> some View {
        Text("\(step.number) of \(step.count)")
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
        if !responded {
            Button(action: confirmation.stop) {
                Text("Stop")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.accent)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop, ask about no more")
        }
    }

    var body: some View {
        let step = confirmation.step.flatMap { $0.count > 1 ? $0 : nil }
        VStack(alignment: .leading, spacing: 8) {
            // Header. While Google asks, that comes first and largest, then what it is about.
            if openQuestion != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: actionIcon)
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)
                    Text("\(googleProduct) asks for permission")
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                .font(.headline)
            }
            HStack(spacing: 6) {
                if openQuestion == nil {
                    Image(systemName: actionIcon)
                        .font(.caption)
                        .foregroundStyle(responded ? Theme.textSecondary : accentColor)
                }
                Text(headerText)
                    .font(openQuestion == nil ? .caption : .subheadline)
                    .fontWeight(openQuestion == nil ? .medium : .semibold)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let step, !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 8)
                    place(step)
                }
            }
            // The largest letters leave no room for it beside that line.
            if let step, dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 16) { place(step) }
            }

            if openQuestion != nil {
                ForEach(Array(confirmation.warnings.enumerated()), id: \.offset) { _, warning in
                    Text(warning)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Detail rows
            if !showsItems {
                EmptyView()
            } else if let text = confirmation.text {
                textRow(text)
            } else if isCalendarAction {
                VStack(spacing: 0) {
                    ForEach(Array(confirmation.calendarEvents.enumerated()), id: \.offset) { index, event in
                        if index > 0 { Divider() }
                        calendarEventRow(event)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if isTemplateAction {
                VStack(spacing: 0) {
                    ForEach(Array(confirmation.templates.enumerated()), id: \.element.templateId) { index, template in
                        if index > 0 { Divider() }
                        templateRow(template)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if isContactAction {
                VStack(spacing: 0) {
                    ForEach(Array(confirmation.contacts.enumerated()), id: \.element.contactId) { index, contact in
                        if index > 0 { Divider() }
                        contactRow(contact)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if confirmation.action == .attachmentOpen {
                VStack(spacing: 0) {
                    ForEach(Array(confirmation.files.enumerated()), id: \.offset) { index, file in
                        if index > 0 { Divider() }
                        fileRow(file)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if let signIn = confirmation.signIn {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Google wants a separate sign-in for the assistant to use \(signIn.service).")
                        .font(.caption)
                        .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(signIn.address)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(confirmation.emails.enumerated()), id: \.element.numericId) { index, email in
                        if index > 0 { Divider() }
                        emailRow(email)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if let question = openQuestion {
                Divider()
                GoogleQuestionView(question: question, product: googleProduct, tint: accentColor, onChoose: confirmation.choose)
            } else if responded {
                // Result, or else the action buttons
                if failed, let reason = failureReason {
                    // Failure detail — inline ⚠ + reason. The reason comes
                    // straight from the provider/queue failure (e.g. "Event …
                    // is not recurring; can't split.").
                    Label {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else {
                    Text(resultText)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let undo = confirmation.responseState.undo {
                    Button {
                        Task { await undo() }
                    } label: {
                        Text("Undo")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 12) {
                    Spacer()
                    Button {
                        confirmation.responseState.responded = true
                        confirmation.responseState.accepted = false
                        confirmation.onRespond(false)
                    } label: {
                        Text(confirmation.signIn == nil ? "Decline" : "Not now")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        confirmation.responseState.responded = true
                        confirmation.responseState.accepted = true
                        confirmation.onRespond(true)
                    } label: {
                        Text(actionVerb)
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(accentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .overlay {
                        // Guided tutorial: the template proposal's Create is the next tap.
                        if confirmation.action == .templateCreate && TutorialCoordinator.shared.highlightsTemplateCreate {
                            TutorialPulseRing(shape: RoundedRectangle(cornerRadius: 8), lineWidth: 2, outset: 3)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(accentColor.opacity(responded ? 0.04 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(accentColor.opacity(responded ? 0.1 : openQuestion == nil ? 0.2 : 0.5), lineWidth: 1)
        )
    }

    var headerText: String {
        switch confirmation.action {
        case .calendarRead: return "Read your calendar?"
        case .assistantSignIn: return "Sign in to Google?"
        default: break
        }
        if let heading = confirmation.responseState.heading { return heading }
        if responded, confirmation.question == nil, failed || confirmation.responseState.outcome == nil {
            if failed {
                return itemCount == 1
                    ? "Failed to \(actionVerb.lowercased()) this \(itemNoun)"
                    : "Failed to \(actionVerb.lowercased()) \(itemCount) \(itemNoun)s"
            }
            if accepted {
                return itemCount == 1
                    ? "\(pastTenseVerb) this \(itemNoun)"
                    : "\(pastTenseVerb) \(itemCount) \(itemNoun)s"
            } else {
                return "Cancelled"
            }
        }
        let what = confirmation.what ?? (itemCount == 1 ? "this \(itemNoun)" : "\(itemCount) \(itemNoun)s")
        // Where Google may ask, the tap alone says nothing about how it ended.
        return switch confirmation.responseState.isMade {
        case true?: "\(pastTenseVerb) \(what)"
        case false?: "Not \(pastTenseVerb.lowercased())"
        case nil: "\(actionVerb) \(what)?"
        }
    }

    var resultText: String {
        if let outcome = confirmation.responseState.outcome { return outcome }
        if confirmation.question != nil {
            return confirmation.responseState.choice.map { "You chose \"\($0.name)\"." } ?? ""
        }
        if accepted, confirmation.signIn != nil { return "Signing in…" }
        if accepted {
            return itemCount == 1
                ? "\(pastTenseVerb) 1 \(itemNoun)."
                : "\(pastTenseVerb) \(itemCount) \(itemNoun)s."
        }
        return "Action cancelled by user."
    }

    @ViewBuilder
    private func emailRow(_ email: AgentToolRouter.ActionConfirmation.EmailDetail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope")
                .font(.caption2)
                .foregroundStyle(accentColor.opacity(0.6))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(email.subject)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                HStack(spacing: 4) {
                    Text(email.from)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    if let date = email.date {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                        Text(date, style: .date)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func textRow(_ detail: AgentToolRouter.ActionConfirmation.TextDetail) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = detail.title {
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
            }
            // Whole, however many lines it takes, and as written.
            Text(verbatim: detail.text)
                .font(.caption)
                .foregroundStyle(responded || detail.title != nil ? Theme.textSecondary : Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func contactRow(_ contact: AgentToolRouter.ActionConfirmation.ContactDetail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.fill")
                .font(.caption2)
                .foregroundStyle(accentColor.opacity(0.6))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                // Every field whole: the user confirms what the card shows.
                Text(CalendarToolHelpers.cardLine(contact.name))
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                if !contact.email.isEmpty {
                    Text(CalendarToolHelpers.cardLine(contact.email))
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                if !contact.changes.isEmpty {
                    ForEach(Array(contact.changes.enumerated()), id: \.offset) { _, change in
                        Text(CalendarToolHelpers.cardLine(change))
                            .font(.caption2)
                            .foregroundStyle(accentColor.opacity(0.8))
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func calendarEventRow(_ event: AgentToolRouter.ActionConfirmation.CalendarEventDetail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar")
                .font(.caption2)
                .foregroundStyle(accentColor.opacity(0.6))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                // The title and each change are one paragraph of their own, whole, whatever they hold.
                Text(CalendarToolHelpers.cardLine(event.title))
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                Text(formatEventTime(event))
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                // The zone row appears only when the times above are in a zone other than
                // the device's, as Google Calendar shows it (#753).
                if let zoneLabel = Self.eventTimezoneLabel(event, deviceZone: .current) {
                    Label {
                        Text(zoneLabel)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    } icon: {
                        Image(systemName: "globe")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary.opacity(0.6))
                    }
                }
                if !event.attendees.isEmpty {
                    Label {
                        Text("\(event.attendees.count) attendee\(event.attendees.count == 1 ? "" : "s") will be invited")
                            .font(.caption2)
                            .foregroundStyle(accentColor)
                    } icon: {
                        Image(systemName: "person.2")
                            .font(.caption2)
                            .foregroundStyle(accentColor.opacity(0.6))
                    }
                    // Every guest, and below every change and the notes to be written, however many
                    // lines they take: the user confirms what the card shows.
                    ForEach(Array(event.attendees.enumerated()), id: \.offset) { _, attendee in
                        Text(attendee)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.leading, 18)
                    }
                }
                if !event.changes.isEmpty {
                    ForEach(Array(event.changes.enumerated()), id: \.offset) { _, change in
                        Text(CalendarToolHelpers.cardLine(change))
                            .font(.caption2)
                            .foregroundStyle(accentColor.opacity(0.8))
                    }
                }
                if let notes = event.notes, !notes.isEmpty {
                    Label {
                        // A delete writes no notes: the event's own stay short, so they never push
                        // what is deleted off the screen.
                        Text(notes)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(confirmation.action == .calendarEventDelete ? 6 : nil)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "note.text")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary.opacity(0.6))
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    /// The whole name: the user opens what the card names.
    private func fileRow(_ file: AgentToolRouter.ActionConfirmation.FileDetail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "paperclip")
                .font(.caption2)
                .foregroundStyle(accentColor.opacity(0.6))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                ForEach(Array(file.details.enumerated()), id: \.offset) { _, detail in
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    private func templateRow(_ template: AgentToolRouter.ActionConfirmation.TemplateDetail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.caption2)
                .foregroundStyle(accentColor.opacity(0.6))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(template.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .foregroundStyle(responded ? Theme.textSecondary : Theme.textPrimary)
                if template.instructionCount > 0 {
                    Text("\(template.instructionCount) instruction\(template.instructionCount == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                if !template.exampleReplyPreview.isEmpty {
                    Text(template.exampleReplyPreview)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                if !template.changes.isEmpty {
                    ForEach(template.changes, id: \.self) { change in
                        Text(change)
                            .font(.caption2)
                            .foregroundStyle(accentColor.opacity(0.8))
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    /// The zone the event row's times are shown in: the one the tool wrote them in
    /// (`timeZoneId`, the zone it queues), or the device's when it names none.
    nonisolated static func eventZone(_ event: AgentToolRouter.ActionConfirmation.CalendarEventDetail) -> TimeZone {
        CalendarEventFormat.timeZone(id: event.timeZoneId)
    }

    /// The event row's zone label, with its IANA id, or nil when the times are in `deviceZone`
    /// (the device's zone as the card is shown): like Google Calendar, the card names a zone
    /// only when it is not the user's own (#753).
    nonisolated static func eventTimezoneLabel(_ event: AgentToolRouter.ActionConfirmation.CalendarEventDetail, deviceZone: TimeZone) -> String? {
        CalendarEventFormat.timeZoneLabel(eventZone(event), deviceZone: deviceZone, at: event.startDate)
    }

    private func formatEventTime(_ event: AgentToolRouter.ActionConfirmation.CalendarEventDetail) -> String {
        // The dedicated 🌐 row beneath this label carries the timezone — keep
        // the time string itself clean so we don't render the zone twice.
        CalendarEventFormat.time(
            start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
            timeZone: Self.eventZone(event))
    }
}
