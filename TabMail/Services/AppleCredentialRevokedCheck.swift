/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import AuthenticationServices
import Foundation

/// Signs the person out of TabMail when Apple reports that the Sign in with Apple credential of the signed-in
/// account was revoked (the person chose "Stop using" for TabMail in their Apple Account settings, on this device
/// or another). Apple asks an app to return to its signed-out state then.
///
/// Invariants:
/// - only Apple's `.revoked` state signs the person out, and only while the session is still that user's Sign in
///   with Apple session for the Apple user id Apple was asked about (the same TabMail user, and a token that still
///   gives that Apple id: an email-code session of the same user, installed while Apple answered, is not signed out); `.authorized`, `.notFound`, `.transferred` and an error do nothing. `.notFound` is also
///   what a TabMail Apple account made with a different Apple Account than this device's gets, and that person
///   must stay signed in. Apple sends `.notFound` with an error, so the async call throws and it takes the error
///   branch;
/// - a session whose token gives no Apple user id (an email-code session, another provider) is never checked;
/// - nothing is stored, nothing is read from the database, and nothing is sent to TabMail's servers beyond the
///   ordinary sign-out (`TabMailAuthService.signOut()`); the only new call is Apple's own credential state;
/// - nothing waits on the check: its two triggers (`TabMailApp`'s ready Group) start it and return;
/// - at most one check runs at a time, until the sign-out it causes has returned. A trigger that arrives meanwhile
///   is absorbed: `.revoked` persists, so a revoke the running check missed is read at the next return to the app.
///
/// Its diagnostic lines are debug-gated and never hold the Apple user id or the token.
@MainActor
final class AppleCredentialRevokedCheck {
    typealias CredentialState = ASAuthorizationAppleIDProvider.CredentialState
    /// Apple's credential state for an Apple user id.
    typealias AskApple = @MainActor (_ appleUserID: String) async throws -> CredentialState
    /// The signed-in TabMail user id and access token, or nil when no one is signed in.
    typealias ReadSession = @MainActor () -> (userId: String, accessToken: String)?
    typealias SignOut = @MainActor () async -> Void

    static let shared = AppleCredentialRevokedCheck(
        askApple: { appleUserID in
            try await ASAuthorizationAppleIDProvider().credentialState(forUserID: appleUserID)
        },
        readSession: {
            TabMailAuthService.getSession().map { (userId: $0.userId, accessToken: $0.accessToken) }
        },
        signOut: { await TabMailAuthService.signOut() }
    )

    private let askApple: AskApple
    private let readSession: ReadSession
    private let signOut: SignOut
    private var isRunning = false

    init(askApple: @escaping AskApple, readSession: @escaping ReadSession, signOut: @escaping SignOut) {
        self.askApple = askApple
        self.readSession = readSession
        self.signOut = signOut
    }

    /// Starts one check unless one is running, and returns at once. The task is returned for tests only;
    /// production callers never wait on it.
    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !isRunning else {
            BackgroundSyncLogger.logDebug("[AppleRevokedCheck] A check is already running; this trigger is absorbed")
            return nil
        }
        isRunning = true
        return Task {
            await run()
            isRunning = false
        }
    }

    private func run() async {
        guard let session = readSession() else {
            BackgroundSyncLogger.logDebug("[AppleRevokedCheck] Skipped: no one is signed in")
            return
        }
        guard let appleUserID = AppleIDSignIn.appleUserID(accessToken: session.accessToken) else {
            BackgroundSyncLogger.logDebug("[AppleRevokedCheck] Skipped: the session did not come from Sign in with Apple")
            return
        }
        let state: CredentialState
        do {
            state = try await askApple(appleUserID)
        } catch {
            BackgroundSyncLogger.logDebug("[AppleRevokedCheck] Apple gave no credential state; nothing changes")
            return
        }
        BackgroundSyncLogger.logDebug("[AppleRevokedCheck] Apple credential state: \(Self.name(of: state))")
        guard state == .revoked else { return }
        // The one identity comparison, on the main actor, with no await between it and the sign-out: the session
        // must still be the same user's Sign in with Apple session for this Apple id. One that moved to another
        // user, or was replaced by an email-code session while Apple answered, is not signed out.
        guard let current = readSession(), current.userId == session.userId,
              AppleIDSignIn.appleUserID(accessToken: current.accessToken) == appleUserID else {
            BackgroundSyncLogger.logDebug("[AppleRevokedCheck] The session changed while Apple answered; no sign-out")
            return
        }
        BackgroundSyncLogger.logDebug("[AppleRevokedCheck] Revoked: signing out")
        await signOut()
    }

    private static func name(of state: CredentialState) -> String {
        switch state {
        case .authorized: return "authorized"
        case .revoked: return "revoked"
        case .notFound: return "notFound"
        case .transferred: return "transferred"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }
}
