/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The assistant's own Google sign-in, in the settings of a Google account (ADR-IOS-132).
struct AssistantSignInSection: View {
    let account: Account

    @State private var signIn: AccountManager.AssistantSignIn?
    @State private var isSigningIn = false
    @State private var problem: String?
    @State private var asksToRemove = false

    static let removalNote = """
        TabMail deletes the assistant's sign-in on this iPhone. Google still lists TabMail's access under \
        "Third-party apps & services" in your Google Account. If you remove it there, TabMail can't get your mail either.
        """

    var body: some View {
        Section {
            LabeledContent("Google Calendar", value: status(.calendar))
            LabeledContent("Gmail", value: status(.mail))
            if signIn?.permissions.count != GoogleAssistantPermission.allCases.count {
                Button("Sign In for the Assistant") { Task { await start() } }
                    .disabled(isSigningIn)
            }
            if signIn != nil {
                Button("Remove the Assistant's Sign-In", role: .destructive) { asksToRemove = true }
                    .disabled(isSigningIn)
            }
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Assistant")
        } footer: {
            Text("Google wants a separate sign-in for the assistant. Your mail and calendar work without it.")
        }
        .onAppear(perform: refresh)
        .confirmationDialog("Remove the assistant's sign-in?", isPresented: $asksToRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await remove() } }
        } message: {
            Text(Self.removalNote)
        }
    }

    private func status(_ permission: GoogleAssistantPermission) -> String {
        signIn?.permissions.contains(permission) == true ? "Connected" : "Not connected"
    }

    private func refresh() {
        signIn = AccountManager.shared.assistantSignIn(accountId: account.id)
    }

    private func start() async {
        isSigningIn = true
        defer {
            isSigningIn = false
            refresh()
        }
        do {
            try await AccountManager.shared.signInAssistant(for: account)
            problem = nil
            AssistantSignInRequest.shared.forgetNotNow(accountId: account.id)
        } catch {
            BackgroundSyncLogger.logDebug("[AssistantSignIn] not signed in: \(type(of: error))")
            problem = AssistantSignInRequest.reason(error)
        }
    }

    private func remove() async {
        do {
            try await AccountManager.shared.removeAssistantSignIn(accountId: account.id)
            problem = nil
        } catch {
            problem = "The sign-in couldn't be removed. Please try again."
        }
        refresh()
    }
}
