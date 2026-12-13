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

                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 44))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)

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

                Text(ChatViewNewLookChoice.footnote)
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
