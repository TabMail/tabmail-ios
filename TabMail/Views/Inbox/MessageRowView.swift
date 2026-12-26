/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

struct MessageRowView: View {
    let message: MessageSnapshot
    var threadInfo: ThreadDisplayInfo?
    var onTagAction: (() -> Void)?
    var onRetag: ((ActionTag) -> Void)?
    /// Thread chevron: isThread=true shows tinted circle, false shows plain chevron.
    var isThread: Bool = false
    var isExpanded: Bool = false
    var onThreadToggle: (() -> Void)?
    /// For user-authored folders (Drafts, Sent) the row shows the recipient
    /// instead of the sender — the sender is always the user, so showing it
    /// adds no information.
    var showsRecipientInsteadOfSender: Bool = false
    /// In Drafts, a draft kept before it has a subject (a new email left from the chat view's
    /// new thread, or compose left with the subject empty) reads `draftWithoutSubject` instead
    /// of a blank line. Display only: the stored and uploaded subject stays empty.
    var isDraftsFolder: Bool = false
    @AppStorage(AIService.optOutAllAIKey, store: AIService.optOutStore) private var optOutAllAI = false
    /// The AI choice, observed with the opt-out for the row's own chat-style decision (`chatViewActive`, as `AIService.isAIOff` reads them).
    @AppStorage(AIService.aiChoiceMadeKey, store: AIService.optOutStore) private var aiChoiceMade = false
    @AppStorage(ChatViewConfig.enabledKey) private var chatViewEnabled = true
    @State private var tagTapTick = 0
    @State private var tagMenuOpenTick = 0
    /// Whether at least one AI source is enabled (LLM or Device Sync).
    /// When in demo with AI declined, treat all AI
    /// surfaces as off regardless of pre-baked content.
    private var anyAISourceEnabled: Bool {
        AIWorkingRule.anyAISourceEnabled(
            demoHidesAI: DemoModeStore.shared.hidesAIContent, optedOutAllAI: optOutAllAI,
            deviceSyncAuto: DeviceSyncService.shared.isAutoEnabled, subscribed: AISubscriptionGate.shared.isActive)
    }

    /// The chat view's switch, as the row can observe it: the Settings toggle, the AI choice and the
    /// opt-out are observed, so the row repaints when any of them changes. AI is off as
    /// `AIService.isAIOff` reads it: no AI choice yet, or opted out. A tutorial run shows the chat
    /// view, as its opens do (`ChatViewConfig.followingTutorial`, which observes the run).
    private var chatViewActive: Bool {
        ChatViewConfig.followingTutorial(ChatViewConfig.isActive(
            enabledByUser: chatViewEnabled,
            aiOn: !DemoModeStore.shared.hidesAIContent
                && ChatViewConfig.isAIOn(aiOff: AIConsentPolicy.isDisabled(choiceMade: aiChoiceMade, optedOut: optOutAllAI),
                                         subscribed: AISubscriptionGate.shared.isActive)))
    }

    /// Effective sender (or recipient) display:
    /// - Thread view: senderList from threadInfo (aggregated sender names, or recipients in Drafts and Sent).
    /// - Drafts/Sent folders: recipient list (`To: …`) prefixed with "To:".
    /// - Everywhere else: the message's `from` field.
    private var senderDisplay: String {
        if let list = threadInfo?.senderList { return list }
        return Self.senderDisplay(from: message.from, to: message.to, showsRecipient: showsRecipientInsteadOfSender)
    }

    /// A row's sender line, for the list and the Triage rows alike: in a user-authored folder (Drafts, Sent) the
    /// recipients, `To: …` (or `(No recipient)`), since the sender is always the user; elsewhere the sender.
    nonisolated static func senderDisplay(from: String, to: String, showsRecipient: Bool) -> String {
        guard showsRecipient else { return from }
        let to = to.trimmingCharacters(in: .whitespaces)
        return to.isEmpty ? "(No recipient)" : "To: \(to)"
    }

    static let draftWithoutSubject = "Draft (no subject yet)"

    /// The subject line: a subjectless draft in Drafts reads `draftWithoutSubject`; everything
    /// else shows its subject as stored. A synced draft's empty subject is stored as the text a list
    /// shows for it, "(no subject)", so that reads the same.
    static func subjectLine(_ subject: String, isDraftsFolder: Bool) -> String {
        let written = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isDraftsFolder, written.isEmpty || ThreadUtils.noSubjectSentinels.contains(written.lowercased()) else { return subject }
        return draftWithoutSubject
    }

    /// Effective tag: thread aggregate tag overrides individual message tag.
    /// Hide action chip when demo + AI off.
    private var effectiveTag: ActionTag? {
        let demoStore = DemoModeStore.shared
        if demoStore.hidesAIContent { return nil }
        if let threadInfo { return threadInfo.threadTag }
        return message.actionTag
    }

    /// Effective unread: thread-level unread overrides individual.
    private var isUnread: Bool {
        if let threadInfo { return threadInfo.hasUnread }
        return !message.isRead
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Left indicators: unread, reply/forward (merged), attachment
            VStack(spacing: 3) {
                Circle()
                    .fill(isUnread ? Theme.unreadDot : Color.clear)
                    .frame(width: 9, height: 9)
                MessageIndicators.replyForwardIcon(isReplied: message.isReplied, isForwarded: message.isForwarded, size: 11)
                Image(systemName: "paperclip")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .opacity(message.hasAttachments ? 1 : 0)
            }
            .frame(width: 14)
            .padding(.top, 4)

            VStack(alignment: .leading, spacing: 4) {
                // Top row: sender + date + flag + chevron
                // Long-press on non-tag areas opens label management
                HStack {
                    Text(senderDisplay)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textUnread)
                        .lineLimit(1)
                    if let count = threadInfo?.memberCount, count > 1 {
                        Text("\(count)")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Theme.textSecondary.opacity(0.15))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    Spacer()
                    Text(message.date.formattedForInbox())
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                    if message.isFlagged {
                        Image(systemName: "flag.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.flagged)
                    }
                    // Thread chevron indicator (inline with date)
                    if isThread, let onToggle = onThreadToggle {
                        Button {
                            onToggle()
                        } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(Theme.accent)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(Theme.textSecondary.opacity(0.5))
                    }
                }

                // Subject
                Text(Self.subjectLine(message.subject, isDraftsFolder: isDraftsFolder))
                    .font(.subheadline)
                    .fontWeight(.regular)
                    .foregroundStyle(Theme.textUnread)
                    .lineLimit(1)
    
                // Preview + tag
                HStack(alignment: .bottom) {
                    // Reserve 2 lines of height even when snippet is empty,
                    // so row height is consistent and scroll length stays stable.
                    let preview = message.preview(chatViewActive: chatViewActive)
                    Text(preview.isEmpty ? " \n " : preview)
                        .font(.subheadline)
                        .fontWeight(.light)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                            if let tag = effectiveTag, message.isInInbox {
                        Spacer(minLength: 4)
                        HStack(spacing: 4) {
                            // Menu pattern (same as MessageCardView.actionTagBadge):
                            // Tap → execute tag action, Long-press → retag menu
                            Menu {
                                retagMenu
                            } label: {
                                Text(tag.displayName)
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .actionTagButtonStyle(color: Theme.tagColor(tag))
                                    .aiWorkingShimmer(active: showShimmer)
                                    .overlay {
                                        // Guided tutorial: the tag this step asks for.
                                        if TutorialCoordinator.shared.highlightsTag(
                                            accountId: message.accountId, messageId: message.messageId) {
                                            TutorialPulseRing(shape: RoundedRectangle(cornerRadius: 6), lineWidth: 2, outset: 3)
                                                .accessibilityIdentifier("tutorial-tag-highlight")
                                        }
                                    }
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                    .sensoryFeedback(.impact(weight: .light), trigger: tagTapTick)
                                    .sensoryFeedback(.impact(weight: .medium), trigger: tagMenuOpenTick)
                            } primaryAction: {
                                tagTapTick &+= 1
                                guard TutorialCoordinator.shared.admits(
                                    .tagTap, accountId: message.accountId, messageId: message.messageId) else { return }
                                onTagAction?()
                            }
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.35)
                                    .onEnded { _ in tagMenuOpenTick &+= 1 }
                            )
                            .popoverTip(InboxTagTeachingTip(), arrowEdge: .top)
                            // Thread: show spinner next to tag while other members still processing
                            if threadMembersStillProcessing {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }
                    } else if AIWorkingRule.classifies(tagged: effectiveTag != nil || (threadInfo?.allMembersTagged ?? message.isTagGivenUp), inInbox: message.isInInbox,
                                                       aiSourceEnabled: anyAISourceEnabled) {
                        Spacer(minLength: 4)
                        ProgressView()
                            .controlSize(.mini)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    }
                }

                // User label chips — for collapsed threads, show union of all members' labels.
                // For single messages/expanded threads, show this message's labels.
                let effectiveLabels = threadInfo?.unionLabels ?? message.userLabels
                if !effectiveLabels.isEmpty {
                    let segments = UserLabelDisplaySegment.expand(effectiveLabels)
                    HStack(spacing: 4) {
                        ForEach(segments) { segment in
                            UserLabelChip(name: segment.displayName)
                        }
                    }
                    .clipped()
                    .padding(.top, 2)
                    .popoverTip(UserLabelRowManageTip(), arrowEdge: .bottom)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var retagMenu: some View {
        if onRetag != nil {
            Button { retag(.reply) } label: {
                Label("Tag as Reply", systemImage: "arrowshape.turn.up.left")
            }
            Button { retag(ActionTag.none) } label: {
                Label("Tag as None", systemImage: "tag.slash")
            }
            Button { retag(.archive) } label: {
                Label("Tag as Archive", systemImage: "archivebox")
            }
            Button { retag(.delete) } label: {
                Label("Tag as Delete", systemImage: "trash")
            }
        }
    }

    private func retag(_ tag: ActionTag) {
        guard TutorialCoordinator.shared.admits(
            .retag, accountId: message.accountId, messageId: message.messageId) else { return }
        onRetag?(tag)
    }

    private var showShimmer: Bool {
        // For threads: shimmer if ANY member with a tag is still awaiting reply processing
        let replyProcessed = threadInfo.map { !$0.anyMemberStillProcessingReply } ?? message.isReplyProcessed
        return AIWorkingRule.writesReply(tagged: effectiveTag != nil, replyProcessed: replyProcessed,
                                         subscribed: AISubscriptionGate.shared.isActive)
    }

    /// For thread rows: true when the thread has a tag but not all inbox members are tagged yet.
    private var threadMembersStillProcessing: Bool {
        guard let threadInfo else { return false }
        return AIWorkingRule.classifies(tagged: threadInfo.allMembersTagged, inInbox: message.isInInbox,
                                        aiSourceEnabled: anyAISourceEnabled)
    }

}

/// "AI is working" on an email (or a thread, through its aggregates), the inbox row's rule. The
/// inbox row draws case 1 as the tag chip's shimmer and case 2 as its spinner; the chat's AI
/// Suggestion row shows "Writing" only when the newest email meets either (`AIWorkingRule`'s `isWorking`).
/// One rule, so the two never disagree on whether the AI still works on an email.
enum AIWorkingRule {
    /// Any AI source on: AI not hidden by demo, AI not opted out (or Device Sync adopts the
    /// desktop's results automatically), and subscribed.
    static func anyAISourceEnabled(demoHidesAI: Bool, optedOutAllAI: Bool, deviceSyncAuto: Bool, subscribed: Bool) -> Bool {
        !demoHidesAI && (!optedOutAllAI || deviceSyncAuto) && subscribed
    }

    /// Case 1: tagged, and its reply not processed yet. A filtered email's empty-reply sentinel
    /// and an email confirmed to have no content count as processed. Thread form: any tagged member still awaits its reply.
    static func writesReply(tagged: Bool, replyProcessed: Bool, subscribed: Bool) -> Bool {
        tagged && !replyProcessed && subscribed
    }

    /// Case 2: not tagged yet, in the Inbox, with an AI source on. Thread form: not every Inbox
    /// member is tagged.
    static func classifies(tagged: Bool, inInbox: Bool, aiSourceEnabled: Bool) -> Bool {
        !tagged && inInbox && aiSourceEnabled
    }

    /// Case 1 or case 2.
    static func isWorking(tagged: Bool, replyProcessed: Bool, inInbox: Bool, aiSourceEnabled: Bool, subscribed: Bool) -> Bool {
        writesReply(tagged: tagged, replyProcessed: replyProcessed, subscribed: subscribed)
            || classifies(tagged: tagged, inInbox: inInbox, aiSourceEnabled: aiSourceEnabled)
    }
}
