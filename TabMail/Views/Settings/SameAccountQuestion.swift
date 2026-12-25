/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// "Is this the same account?": asked while an account is signed in again and the provider gives another
/// address than the one stored for it. The stored one can be an alias the user once typed in, or the address
/// can have been changed at the provider; only the user knows whether both are the same mailbox.
///
/// Only a tap on "Same Mailbox" is a yes. A question nobody can see or answer is a no.
@MainActor
@Observable
final class SameAccountQuestion {
    static let title = "Is this the same account?"

    static func text(account: String, signedInAs: String) -> String {
        account.isEmpty
            ? "You signed in as \(signedInAs). Continue only if that is this account's mailbox."
            : "This account is \(account), but you signed in as \(signedInAs). Continue only if both are the same mailbox."
    }

    /// The question on the screen, or nil. It holds both addresses, so it is shown and never logged.
    private(set) var shown: String?
    @ObservationIgnored private var waiting: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var hasScreen = false

    /// The user started a sign-in on this screen, so the screen can show the question. The tap says so,
    /// not `onAppear`: a settings page can get one `onDisappear` while it stays visible
    /// (`CalendarPickerModel.startLoad`).
    func signInStarted() { hasScreen = true }

    /// The screen is gone.
    func screenClosed() {
        hasScreen = false
        answer(false)
    }

    func ask(account: String, signedInAs: String) async -> Bool {
        guard hasScreen else { return false }
        answer(false)
        shown = Self.text(account: account, signedInAs: signedInAs)
        return await withCheckedContinuation { waiting = $0 }
    }

    func answer(_ isSame: Bool) {
        shown = nil
        waiting?.resume(returning: isSame)
        waiting = nil
    }
}

extension View {
    /// Shows `question` on this screen; leaving the screen answers it with no.
    func asks(_ question: SameAccountQuestion) -> some View {
        // The buttons answer, not the binding: SwiftUI may write `false` before it runs a button's action.
        alert(SameAccountQuestion.title, isPresented: Binding(get: { question.shown != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { question.answer(false) }
                .keyboardShortcut(.defaultAction)
            Button("Same Mailbox") { question.answer(true) }
        } message: {
            Text(question.shown ?? "")
        }
        .onDisappear { question.screenClosed() }
    }
}
