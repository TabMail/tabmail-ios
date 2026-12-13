/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The one-time "TabMail has a new look" screen (`ChatViewNewLookChoice`), in the style of the
/// onboarding consent screens (`PushConsentView`): try the chat view, or keep the classic view.
struct ChatViewNewLookChoiceView: View {
    /// Called with the user's answer once it is recorded: `true` = the chat view.
    var onChoose: (_ chatView: Bool) -> Void
    var choice = ChatViewNewLookChoice()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer()
                    .frame(height: 40)

                Image("TabMailLogo")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200)

                ChatViewNewLookPreview()

                Text(ChatViewNewLookChoice.title)
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)

                Text(ChatViewNewLookChoice.message)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()
                    .frame(height: 16)

                Button {
                    answer(chatView: true)
                } label: {
                    Text(ChatViewNewLookChoice.tryTitle)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.accent)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityIdentifier(ChatViewNewLookChoice.tryButtonId)

                Button {
                    answer(chatView: false)
                } label: {
                    Text(ChatViewNewLookChoice.keepTitle)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityIdentifier(ChatViewNewLookChoice.keepButtonId)
                .padding(.bottom, 4)

                VStack(spacing: 2) {
                    Text(ChatViewNewLookChoice.footnoteLead)
                    // One line at the standard sizes, shrinking a little rather than splitting
                    // the path; it may wrap at the accessibility sizes.
                    Text(ChatViewNewLookChoice.footnotePath)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : ChatViewNewLookChoice.footnotePathMinScale)
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary.opacity(0.6))
                .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .background(Palette.previewPaneBg)
        .lockOrientation(.portrait)
    }

    private func answer(chatView: Bool) {
        choice.choose(chatView: chatView)
        onChoose(chatView)
    }
}

/// A small, static picture of the chat view: two people's gray bubbles with their initials and
/// names, then the user's blue reply, drawn with the chat's bubble colors and corner
/// (`ChatBubbleView`). Sample words only (`ChatViewNewLookChoice.previewMessages`).
struct ChatViewNewLookPreview: View {
    var body: some View {
        VStack(spacing: ChatViewLayout.bubbleSpacing) {
            ForEach(Array(ChatViewNewLookChoice.previewMessages.enumerated()), id: \.offset) { _, message in
                if let sender = message.sender {
                    incoming(sender: sender, initial: message.initial, colorIndex: message.colorIndex, text: message.text)
                } else {
                    own(text: message.text)
                }
            }
        }
        .padding(ChatViewNewLookChoice.previewPadding)
        .frame(maxWidth: ChatViewNewLookChoice.previewMaxWidth)
        .background(
            RoundedRectangle(cornerRadius: ChatViewNewLookChoice.previewCornerRadius)
                .fill(Palette.previewPaneBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ChatViewNewLookChoice.previewCornerRadius)
                .stroke(Palette.separator, lineWidth: 1)
        )
        .dynamicTypeSize(...ChatViewNewLookChoice.previewMaxTypeSize)
        .accessibilityHidden(true)
    }

    private func incoming(sender: String, initial: String, colorIndex: Int, text: String) -> some View {
        HStack(alignment: .bottom, spacing: ChatViewLayout.nameLineAvatarGap) {
            Text(initial)
                .font(.system(size: ChatViewLayout.nameLineAvatarSize * 0.45, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: ChatViewLayout.nameLineAvatarSize, height: ChatViewLayout.nameLineAvatarSize)
                .background(Circle().fill(Palette.chatPersonColors[colorIndex]))
            VStack(alignment: .leading, spacing: 2) {
                Text(sender)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                bubble(text, own: false)
            }
            Spacer(minLength: ChatViewNewLookChoice.previewBubbleInset)
        }
    }

    private func own(text: String) -> some View {
        HStack {
            Spacer(minLength: ChatViewNewLookChoice.previewBubbleInset)
            bubble(text, own: true)
        }
    }

    private func bubble(_ text: String, own: Bool) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(own ? Color.white : Theme.textPrimary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: ChatViewLayout.bubbleCornerRadius)
                    .fill(own ? Theme.accent : Palette.chatIncomingBubble)
            )
    }
}
