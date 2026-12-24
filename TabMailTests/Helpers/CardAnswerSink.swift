/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

@testable import TabMail

/// A chat that answers every card the way the user would, and keeps what it was shown. `beforeAnswer` runs while the
/// card is up. With `accept` nil nobody taps.
@MainActor
final class CardAnswerSink: AgentUISink {
    private let accept: Bool?
    private let beforeAnswer: @MainActor () async -> Void
    private(set) var cards: [AgentToolRouter.ActionConfirmation] = []
    private(set) var notices: [String] = []
    /// Told of each card as it comes up.
    var onCard: ((AgentToolRouter.ActionConfirmation) -> Void)?

    nonisolated init(accept: Bool?, beforeAnswer: @escaping @MainActor () async -> Void = {}) {
        self.accept = accept
        self.beforeAnswer = beforeAnswer
    }

    func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
        cards.append(confirmation)
        onCard?(confirmation)
        Task {
            await beforeAnswer()
            // As the card's buttons do, which are gone once it is answered.
            guard let accept, !confirmation.responseState.responded else { return }
            confirmation.responseState.responded = true
            confirmation.responseState.accepted = accept
            confirmation.onRespond(accept)
        }
    }

    func deliverNotice(_ text: String) { notices.append(text) }

    nonisolated var invocation: ToolInvocation { ToolInvocation(uiSink: self) }
}

extension AgentUISink {
    /// For the sinks of tests about cards only. The app's own sinks have no default: they must show it.
    func deliverNotice(_ text: String) {}
}
