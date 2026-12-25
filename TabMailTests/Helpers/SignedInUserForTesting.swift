/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Who is signed in to TabMail, as `BackfillAIQueue.shared` and the AI request check read it. Process-wide: use it only
/// in a `.processGlobalState` suite, and put it back to nil (the Keychain's own answer).
enum SignedInUserForTesting {
    static func set(_ user: TabMailAuthService.SignedInUser?) {
        TabMailAuthService.signedInUserOverrideForTesting.withLock { $0 = user }
    }

    /// Runs `body` with no session stored, then puts the stored one back.
    @MainActor
    static func withNobody(_ body: @MainActor @Sendable () async throws -> Void) async throws {
        #expect(!DemoModeStore.shared.isActive && !DemoModeStore.shared.isTutorialPractice)
        let previous = TabMailSessionStore.shared.loadActiveSession()?.data
        _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
        let outcome: Result<Void, any Error>
        do { outcome = .success(try await body()) } catch { outcome = .failure(error) }
        set(nil)
        _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
        if let previous { _ = try TabMailSessionStore.shared.installNewSession(previous) }
        try outcome.get()
    }

    /// Stores a session of `user` that is good for a year. Only inside `withNobody`.
    @MainActor
    static func signIn(_ user: String, token: String) throws {
        let session = try JSONSerialization.data(withJSONObject: [
            "access_token": token, "refresh_token": "needs-sign-in-refresh",
            "expires_at": Int(Date().addingTimeInterval(365 * 24 * 60 * 60).timeIntervalSince1970),
            "user": ["id": user, "email": "session@example.com"],
        ] as [String: Any])
        _ = try TabMailSessionStore.shared.installNewSession(session)
    }
}
