/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// Single source of truth for "which action tag does this row DISPLAY".
///
/// ADR-IOS-036: action tags are LOCAL-ONLY and are RETAINED across folders, so
/// every renderer that paints a tag (stripe, chip, row tint) must gate on
/// `isInInbox` — otherwise a retained tag leaks a stale color onto a row that
/// has since left the inbox: a Sent/Archived reply rendered as a thread child,
/// or a row still on screen mid-drain of an optimistic move. Retention is
/// deliberate (the tag must survive a round trip back to the inbox); only the
/// DISPLAY is gated, and no server round-trip is involved.
///
/// `nonisolated static` so unit tests can pin the rule directly instead of
/// asserting on SwiftUI view internals.
enum ActionTagDisplay {
    nonisolated static func displayedTag(for message: MessageSnapshot) -> ActionTag? {
        guard message.isInInbox else { return nil }
        return message.actionTag
    }
}

/// Compact triage row: sender, date, subject — tinted with tag color.
/// No preview, no attachment icon — only reply/forward indicators.
struct TriageRowView: View {
    let message: MessageSnapshot
    let isSelected: Bool
    /// In Drafts, a subjectless draft reads as `MessageRowView.subjectLine` says, as in the list.
    var isDraftsFolder: Bool = false
    /// Drafts and Sent: the sender line shows the recipients, as the list rows do (`MessageRowView.senderDisplay`).
    var showsRecipientInsteadOfSender: Bool = false
    var fadeTop: Bool = false
    var fadeBottom: Bool = false
    var prevTag: ActionTag?
    var nextTag: ActionTag?
    var onStripeAction: (() -> Void)?
    var onRetag: ((ActionTag) -> Void)?
    @AppStorage(AIService.optOutAllAIKey, store: AIService.optOutStore) private var optOutAllAI = false
    @State private var tagTapTick = 0
    private var anyAISourceEnabled: Bool {
        (!optOutAllAI || DeviceSyncService.shared.isAutoEnabled) && AISubscriptionGate.shared.isActive
    }

    var body: some View {
        HStack(spacing: 0) {
            // Tag color stripe on far left — inbox only (ADR-IOS-036); see
            // ActionTagDisplay.displayedTag for why display is gated.
            if let tag = ActionTagDisplay.displayedTag(for: message) {
                tagStripe(tag: tag)
            } else if message.isInInbox && !message.isTagGivenUp && anyAISourceEnabled {
                Theme.textSecondary.opacity(0.2)
                    .frame(width: 4)
            } else {
                Color.clear
                    .frame(width: 4)
            }

            HStack(alignment: .center, spacing: 10) {
                // Left indicators: fixed slots — unread dot, reply, forward
                VStack(spacing: 3) {
                    Circle()
                        .fill(message.isRead ? Color.clear : Theme.unreadDot)
                        .frame(width: 8, height: 8)
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textSecondary)
                        .opacity(message.isReplied ? 1 : 0)
                    Image(systemName: "arrowshape.turn.up.right.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textSecondary)
                        .opacity(message.isForwarded ? 1 : 0)
                }
                .frame(width: 12)

                VStack(alignment: .leading, spacing: 2) {
                    // Top row: sender + date
                    HStack {
                        Text(MessageRowView.senderDisplay(from: message.from, to: message.to,
                                                          showsRecipient: showsRecipientInsteadOfSender))
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundStyle(Theme.textUnread)
                            .lineLimit(1)
                        Spacer()
                        Text(message.date.formattedForInbox())
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                        if message.isFlagged {
                            Image(systemName: "flag.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.flagged)
                        }
                    }

                    // Subject + tag action button
                    HStack(alignment: .bottom) {
                        Text(MessageRowView.subjectLine(message.subject, isDraftsFolder: isDraftsFolder))
                            .font(.subheadline)
                            .fontWeight(.regular)
                            .foregroundStyle(Theme.textUnread)
                            .lineLimit(1)
                        if let tag = ActionTagDisplay.displayedTag(for: message) {
                            Spacer(minLength: 4)
                            Text(tag.displayName)
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .actionTagButtonStyle(color: Theme.tagColor(tag))
                                .aiWorkingShimmer(active: showShimmer)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                                .sensoryFeedback(.impact(weight: .light), trigger: tagTapTick)
                                .onTapGesture {
                                    tagTapTick &+= 1
                                    onStripeAction?()
                                }
                                .contextMenu { retagMenu }
                        } else if message.isInInbox && !message.isTagGivenUp && anyAISourceEnabled {
                            Spacer(minLength: 4)
                            ProgressView()
                                .controlSize(.mini)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Tag stripe with boundary cross-fade

    @ViewBuilder
    private func tagStripe(tag: ActionTag) -> some View {
        let barColor = Theme.tagColor(tag)

        if !fadeTop && !fadeBottom {
            barColor.frame(width: 4)
        } else {
            ZStack {
                // Own color — T/2 to transparent at list edges, T/4 to half at inter-group
                LinearGradient(stops: {
                    var stops: [Gradient.Stop] = []
                    if fadeTop {
                        let len: Double = prevTag != nil ? 0.0625 : 0.125
                        let edge: Double = prevTag != nil ? 0.5 : 0
                        stops.append(.init(color: barColor.opacity(edge), location: 0))
                        stops.append(.init(color: barColor, location: len))
                    } else {
                        stops.append(.init(color: barColor, location: 0))
                    }
                    if fadeBottom {
                        let len: Double = nextTag != nil ? 0.0625 : 0.125
                        let edge: Double = nextTag != nil ? 0.5 : 0
                        stops.append(.init(color: barColor, location: 1 - len))
                        stops.append(.init(color: barColor.opacity(edge), location: 1))
                    } else {
                        stops.append(.init(color: barColor, location: 1))
                    }
                    return stops
                }(), startPoint: .top, endPoint: .bottom)

                // Previous tag bleeding in at half intensity over T/4
                if fadeTop, let pt = prevTag {
                    LinearGradient(stops: [
                        .init(color: Theme.tagColor(pt).opacity(0.5), location: 0),
                        .init(color: Theme.tagColor(pt).opacity(0), location: 0.0625),
                    ], startPoint: .top, endPoint: .bottom)
                }

                // Next tag bleeding in at half intensity over T/4
                if fadeBottom, let nt = nextTag {
                    LinearGradient(stops: [
                        .init(color: Theme.tagColor(nt).opacity(0), location: 0.9375),
                        .init(color: Theme.tagColor(nt).opacity(0.5), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
            }
            .frame(width: 4)
        }
    }

    @ViewBuilder
    private var retagMenu: some View {
        if let onRetag {
            Button { onRetag(.reply) } label: {
                Label("Tag as Reply", systemImage: "arrowshape.turn.up.left")
            }
            Button { onRetag(ActionTag.none) } label: {
                Label("Tag as None", systemImage: "tag.slash")
            }
            Button { onRetag(.archive) } label: {
                Label("Tag as Archive", systemImage: "archivebox")
            }
            Button { onRetag(.delete) } label: {
                Label("Tag as Delete", systemImage: "trash")
            }
        }
    }

    private var showShimmer: Bool {
        message.actionTag != nil && !message.isReplyProcessed && AISubscriptionGate.shared.isActive
    }

}
