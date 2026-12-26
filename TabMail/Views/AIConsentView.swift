/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// First-launch AI consent dialog (Apple Guideline 5.1.2(i)).
/// Shown once after account setup, before the mail UI appears.
/// If the user declines, sets `privacy_opt_out_all_ai = true` which
/// gates all LLM backend calls while keeping core email functionality.
struct AIConsentView: View {
    /// Called when the user makes a choice. `true` = AI enabled, `false` = AI declined.
    var onComplete: (_ aiEnabled: Bool) -> Void

    var body: some View {
        ScrollView {
            // No space above the logo: on a 393 x 852 point iPhone both answers and the last line show without scrolling.
            VStack(spacing: 20) {
                Image("TabMailLogo")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200)

                Text("AI Features")
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundStyle(Theme.textPrimary)

                Text("TabMail uses AI to summarize emails, classify messages, and suggest replies.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    Label {
                        Text("**Data sent:** email subject, body, sender, recipients, and calendar events. When you ask the AI chat assistant about your contacts: the names and email addresses of the matching contacts from your device. When you dictate: your voice recording, the words in your dictation dictionary, and context about what you're working on, such as the email you're viewing.")
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                    Label {
                        Text("**Sent to:** our server at tabmail.ai, which forwards to third-party AI providers **Groq** and **OpenRouter** for processing.")
                    } icon: {
                        Image(systemName: "arrow.right.circle")
                    }
                    Label {
                        Text("**Zero retention:** your data is processed transiently and never stored at rest on our servers or by AI providers.")
                    } icon: {
                        Image(systemName: "checkmark.shield.fill")
                    }
                    Label {
                        Text("**Not used for training:** your data is never used to train AI models.")
                    } icon: {
                        Image(systemName: "checkmark.shield.fill")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Theme.accent)

                Link("Privacy Policy", destination: URL(string: "https://tabmail.ai/privacy")!)
                    .font(.subheadline)

                Spacer()
                    .frame(height: 16)

                AIChoiceButtons(lastLine: "You can change this anytime in Settings.", onComplete: onComplete)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .background(Palette.previewPaneBg)
        .lockOrientation(.portrait)
    }
}

/// The two answers of the AI screen and of the recipients page. The caller records the choice, always
/// as the device's AI setting (`AIService.recordAIChoice`), in the demo too.
private struct AIChoiceButtons: View {
    let lastLine: String
    var onComplete: (_ aiEnabled: Bool) -> Void

    var body: some View {
        Button {
            onComplete(true)
        } label: {
            Text("Enable AI Features")
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Theme.accent)
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }

        Button {
            onComplete(false)
        } label: {
            Text("No Thanks")
                .fontWeight(.medium)
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.bottom, 4)

        Text(lastLine)
            .font(.caption)
            .foregroundStyle(Theme.textSecondary.opacity(0.6))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shown once at launch to a person with AI on who answered the AI screen before it named an
/// email's recipients (`AIConsentPolicy.asksAboutRecipients`). AI goes on until it is answered.
struct AIRecipientsView: View {
    static let title = "What TabMail sends to the AI"
    static let message = "For more accurate results, TabMail also sends an email's recipients to the AI."
    static let lastLine = "No Thanks turns AI features off. You can change this anytime in Settings."

    /// Called when the user makes a choice. `true` = AI stays on, `false` = AI is turned off.
    var onComplete: (_ aiEnabled: Bool) -> Void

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

                Text(Self.title)
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)

                Text(Self.message)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Link("Privacy Policy", destination: URL(string: "https://tabmail.ai/privacy")!)
                    .font(.subheadline)

                Spacer()
                    .frame(height: 16)

                AIChoiceButtons(lastLine: Self.lastLine, onComplete: onComplete)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .background(Palette.previewPaneBg)
        .lockOrientation(.portrait)
        // The inbox opens a tapped mail address as a new email. It isn't on screen yet, so it finds
        // the address here when it appears.
        .onReceive(NotificationCenter.default.publisher(for: .contactPillComposeTapped).receive(on: DispatchQueue.main)) { notification in
            guard let request = MailtoRequest.from(userInfo: notification.userInfo) else { return }
            PendingMailtoStore.store(request)
        }
    }
}
