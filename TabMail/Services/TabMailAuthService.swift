/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import AuthenticationServices
import Foundation
import Synchronization

enum TabMailProvider: String {
    case apple
    case google
    case microsoft = "azure"
}

@MainActor
final class TabMailAuthService {
    // The sign-in project and the billing host follow "Use Dev Servers" (`BackendConfig`). Each operation reads
    // them once, at its start, and uses that reading for every request it makes.

    #if DEBUG
    /// Test-only override for the transport behind the sign-out logout request.
    /// When nil, the shared ephemeral session is used. Lets tests observe the
    /// request and fault or stall the response without touching the network.
    private static var signOutLogoutTransportOverride: TabMailTokenCoordinator.DataForRequest?
    static func _setSignOutLogoutTransportForTesting(_ transport: TabMailTokenCoordinator.DataForRequest?) {
        signOutLogoutTransportOverride = transport
    }
    #endif

    private static var signOutLogoutTransport: TabMailTokenCoordinator.DataForRequest {
        #if DEBUG
        if let signOutLogoutTransportOverride { return signOutLogoutTransportOverride }
        #endif
        return { request in try await sharedEphemeralSession.data(for: request) }
    }

    #if DEBUG
    /// Test-only override for the transport behind a sign-in's requests: the `grant_type=id_token`
    /// exchange, the email code's send and verify, the user metadata update, and the billing sync after a
    /// session is written. When nil, the shared ephemeral session is used. Lets tests answer them and observe
    /// them without touching the network.
    private static var signInTransportOverride: TabMailTokenCoordinator.DataForRequest?
    static func _setSignInTransportForTesting(_ transport: TabMailTokenCoordinator.DataForRequest?) {
        signInTransportOverride = transport
    }
    #endif

    private static var signInTransport: TabMailTokenCoordinator.DataForRequest {
        #if DEBUG
        if let signInTransportOverride { return signInTransportOverride }
        #endif
        return { request in try await sharedEphemeralSession.data(for: request) }
    }

    nonisolated static func hasSession(sessionStore: TabMailSessionStore = .shared) -> Bool {
        getSession(sessionStore: sessionStore) != nil
    }

    nonisolated static func getSession(sessionStore: TabMailSessionStore = .shared) -> TabMailSession? {
        guard let record = sessionStore.loadActiveSession() else { return nil }
        return try? JSONDecoder().decode(TabMailSession.self, from: record.data)
    }

    enum SignedInUser: Equatable, Sendable {
        case user(String)
        case nobody
        /// The Keychain could not be read, which says nothing about the sign-in.
        case unknown
    }

    #if DEBUG
    /// Test-only answer for `signedInUser` on the shared store, for tests that reach it through `BackfillAIQueue.shared`.
    nonisolated static let signedInUserOverrideForTesting = Mutex<SignedInUser?>(nil)
    #endif

    /// Who is signed in to TabMail now, telling a sign-out from a session that can't be read for a moment.
    nonisolated static func signedInUser(sessionStore: TabMailSessionStore = .shared) -> SignedInUser {
        #if DEBUG
        if sessionStore === TabMailSessionStore.shared, let user = signedInUserOverrideForTesting.withLock({ $0 }) { return user }
        #endif
        if let session = getSession(sessionStore: sessionStore) { return .user(session.userId) }
        return sessionStore.isSignedOut ? .nobody : .unknown
    }

    enum SessionCompletionMode {
        case deactivate
        case deleteAll
    }

    /// The sole app-side completion point for local session removal and the
    /// sole production emitter of `.tabMailDidSignOut`.
    @discardableResult
    static func completeSession(
        mode: SessionCompletionMode,
        notify: Bool = true,
        sessionStore: TabMailSessionStore = .shared
    ) -> Bool {
        do {
            switch mode {
            case .deactivate:
                try sessionStore.deactivate()
            case .deleteAll:
                try sessionStore.deleteAllSessionStorage()
            }
            DebugModeManager.invalidateLoggingCache()
            // The socket was authenticated as the account that just signed out; `connect()`
            // reuses a live socket, so leaving it open keeps the next account in this one's room.
            DeviceSyncService.shared.disconnect()
            if notify {
                NotificationCenter.default.post(name: .tabMailDidSignOut, object: nil)
            }
            return true
        } catch {
            AuthDiagnostics.log("Local session cleanup failed; sign-out remains retryable (\(error))")
            return false
        }
    }

    static func requireSignInStorageReady(
        sessionStore: TabMailSessionStore = .shared
    ) throws {
        guard !sessionStore.isCleanupPending else {
            throw TabMailAuthError.localSessionCleanupPending
        }
    }

    /// Ordinary user-initiated sign-out: hand off any remote push-cleanup debt
    /// this session still owns, release this device's push registration and
    /// end the session server-side, then clear the local session and tell the UI.
    ///
    /// IOS-PUSH-001. Worker cleanup authenticates with `tabmail_session`, and
    /// `drainPendingRemovedAccountCleanupsOnce` re-reads that subject on every
    /// pass, so clearing the Keychain first *strands* the debt: the record
    /// survives, but no later pass can advance it until the same user signs in
    /// again. The removal flow's own drain is a detached `Task` that suspends on
    /// an account census before it reads the subject, so an ordinary "remove the
    /// account, then sign out" loses that race today and leaves the worker
    /// holding device routes and an IMAP IDLE subscription that have no TTL.
    ///
    /// The flush is bounded and best-effort. The debt is durable and every
    /// action is idempotent, so a failed or timed-out flush costs nothing that
    /// the same user's next sign-in cannot recover — which is why sign-out
    /// itself is UNCONDITIONAL: it never fails, never waits past the bound, and
    /// never depends on the flush's outcome.
    ///
    /// The release handshake (`releasePushRegistrationAndEndAuthSession`) is
    /// bounded and best-effort in the same way and runs after the flush, because
    /// a flush may re-register the device for the surviving accounts.
    ///
    /// Two rules govern the handshake:
    ///
    /// 1. **Identity follows the work.** The subject read here — before any
    ///    await — is passed to the handshake, which re-checks it once after it
    ///    has a bearer. A sign-in that lands during the flush or inside the
    ///    handshake window therefore makes the handshake REFUSE: no release, no
    ///    logout. The local session is still cleared, exactly as on every other
    ///    path. This mirrors the pinned-identity rule the removed-account drain
    ///    already follows; acting for whoever happens to own the session slot at
    ///    that instant would release the wrong device row and end the wrong
    ///    session.
    /// 2. **Both legs always run, worker first.** The release goes first because
    ///    the worker's own check needs a live session for the subject; the
    ///    logout follows whether or not the release threw. Coupling the auth leg
    ///    to the worker's status code protected nothing while leaving this
    ///    device's session alive after every worker outage, so the legs are
    ///    independent — and they stay independent regardless of how much the
    ///    server can tidy up on its own. Today that server-side cleanup is
    ///    narrow: a registration whose session ended before the release landed
    ///    is retired only when the next account claims the same APNs token
    ///    (which displaces the older registration), or by APNs feedback once the
    ///    app is uninstalled. A general staleness sweep lands with the push
    ///    worker's half of this work; once deployed it is the standing backstop,
    ///    and this rule is the same either way.
    ///
    /// The handshake runs BEFORE `completeSession(mode: .deactivate)`, so a local
    /// deactivate that FAILS leaves this install holding a local session whose
    /// server-side auth session the logout leg has already ended and whose worker
    /// registration has already been released — token validation therefore starts
    /// failing once the access token expires. Recovery is one ordinary gesture:
    /// the dashboard shows its retry message and a second tap re-runs
    /// `completeSession`, with the handshake repeating idempotently.
    ///
    /// Scope: this is the ordinary sign-out, for a subject the server still
    /// holds. Its callers are the dashboard's Sign Out button,
    /// `RootView.signOutAfterFailedAgeCheck`, and `AppleCredentialRevokedCheck`
    /// (Apple reported the Sign in with Apple credential revoked).
    /// RootView's `.tabMailSessionEnded` receiver does NOT reach `signOut()`:
    /// it calls `completeSession(mode: .deactivate)` directly, because it acts on
    /// a session the sign-in service has already ended. The account-deletion flow
    /// does not come here either, but it runs the same handshake
    /// (`endServerSession`) before it clears the local session with its own
    /// receipt. `AppDataWiper.wipeAll` has its own reset variant.
    @discardableResult
    static func signOut() async -> Bool {
        // The subject about to be destroyed is exactly the one allowed to
        // discharge the debt, so the gate asks about that subject specifically.
        let subject = getSession()?.userId
        // The session's project, read once: the logout goes where the session came from.
        let project = BackendConfig.authProject
        if await PushNotificationService.shared.hasRemovedAccountCleanupDebt(forCurrentUser: subject) {
            let flush = Task { await PushNotificationService.shared.retryPendingRemovedAccountCleanups() }
            _ = try? await withTimeout(seconds: PushConfig.signOutCleanupFlushTimeoutSeconds) {
                await flush.value
            }
            // Cancel before the Keychain delete rather than after. An in-flight
            // cleanup request can drive `TabMailTokenCoordinator.performRefresh`,
            // which writes a refreshed session BACK to the Keychain and would
            // resurrect the session this method is about to clear. Cancelling
            // the flush task itself (not merely the `withTimeout` waiter) closes
            // the window that a timed-out flush would otherwise leave open. The
            // release handshake below follows the same rule for the same reason.
            flush.cancel()
        }
        if let subject {
            await endServerSession(subject: subject, project: project)
        }
        return completeSession(mode: .deactivate)
    }

    /// The server side of a sign-out: runs the release handshake inside its one
    /// bounded window and cancels what is left of it. The caller clears the local
    /// session next, however this went.
    ///
    /// `signOut()` runs it, and so does the account-deletion flow once a deletion
    /// is scheduled: the account and its session stay valid on the server until
    /// the deletion date. Signing in again to keep the account starts a new
    /// session and registers this device again
    /// (`restorePushRegistrationAfterSignIn`).
    ///
    /// `subject` is the one signed in when the sign-out or the deletion began.
    static func endServerSession(subject: String, project: TabMailAuthProject = BackendConfig.authProject) async {
        let transport = signOutLogoutTransport
        let handshake = Task {
            await releasePushRegistrationAndEndAuthSession(subject: subject, project: project, transport: transport)
        }
        _ = try? await withTimeout(seconds: PushConfig.signOutHandshakeTimeoutSeconds) {
            await handshake.value
        }
        // Cancel before the local session is cleared: the handshake resolves its
        // bearer through the coordinator, which can refresh and write to the
        // Keychain, and its logout request must not still be in flight when the
        // local session is destroyed.
        handshake.cancel()
    }

    /// The sign-out release handshake: release this device's worker registration,
    /// then end the auth session server-side — in that order, and BOTH legs run.
    ///
    /// The worker's release check needs a live session, so the registration goes
    /// first. The logout follows regardless of how the release went: making the
    /// auth leg depend on the worker's status code protected nothing while
    /// leaving this device's session alive after any worker outage.
    ///
    /// A registration the release failed to give up is, on the currently deployed
    /// worker, retired only when the next account claims the same APNs token —
    /// which displaces the older registration — or when APNs feedback reports the
    /// app uninstalled. The server-side staleness sweep that would catch it
    /// directly ships with the push worker's half of this work; once deployed it
    /// widens that net without changing this ordering rule.
    ///
    /// - Parameter subject: the subject that was signed in when sign-out began.
    ///   The single comparison below is the handshake's chokepoint: identity
    ///   follows the WORK, so if a sign-in switched the session slot while the
    ///   cleanup flush ran or while the bearer was being resolved, this refuses
    ///   outright rather than releasing the new user's device row and ending the
    ///   new user's session. `signOut()` clears the local session either way.
    ///
    /// Every outcome — including a 401 from a subject the server has already
    /// invalidated — is tolerated silently: this never throws, and the caller
    /// bounds its duration and cancels it.
    private static func releasePushRegistrationAndEndAuthSession(
        subject: String,
        project: TabMailAuthProject,
        transport: TabMailTokenCoordinator.DataForRequest
    ) async {
        guard case .success(let accessToken) = await TabMailTokenCoordinator.shared.validToken() else {
            AuthDiagnostics.log("Sign-out handshake skipped: no valid bearer")
            return
        }
        guard getSession()?.userId == subject else {
            AuthDiagnostics.log("Sign-out handshake skipped: the session slot changed owner before the handshake could act")
            return
        }
        do {
            try await PushCleanupIdentity.$pinnedAuthToken.withValue(accessToken) {
                try await PushNotificationService.shared.unregisterDeviceForSignOut()
            }
        } catch {
            // `\(error)` and not `localizedDescription`: the worker's failures
            // are `PushError.workerRequestFailed(statusCode:errorCode:)`, whose
            // localized description drops both values.
            AuthDiagnostics.log("Sign-out handshake: device release failed (\(error))")
        }
        guard !Task.isCancelled else { return }
        do {
            let (_, response) = try await transport(logoutRequest(accessToken: accessToken, project: project))
            let status = (response as? HTTPURLResponse).map { String($0.statusCode) } ?? "non-HTTP"
            AuthDiagnostics.log("Sign-out handshake: logout returned \(status)")
        } catch {
            AuthDiagnostics.log("Sign-out handshake: logout failed (\(error.localizedDescription))")
        }
    }

    /// GoTrue logout for THIS session only. `scope=local` is load-bearing: only
    /// this install's session should end here, and the default scope is `global`,
    /// which would end the user's sessions on every other device too. Ending a
    /// session deletes NO device registration on the worker, so what `global`
    /// would actually cost those devices is an app-level sign-out there, plus
    /// failures on their next register/unregister call until they
    /// re-authenticate.
    static func logoutRequest(accessToken: String, project: TabMailAuthProject) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(project.baseURL)/auth/v1/logout?scope=local")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(project.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The counterpart of `signOut()`'s release handshake: re-establish this
    /// install's push registration once a new TabMail sign-in is live.
    ///
    /// Sign-out releases this device's worker registration, so without this a
    /// sign-out followed by a sign-in IN THE SAME PROCESS would leave the
    /// install with nothing registered until the next foreground pass reached
    /// `SyncScheduler.startForegroundPolling` — which never happens if the user
    /// simply stays in the app. This is the existing foreground primitive, not a
    /// new one, and the worker upserts idempotently, so a redundant call costs a
    /// round trip and nothing else.
    ///
    /// Called from RootView's `canStartAccountServices` handler, which runs once
    /// a signed-in account has also passed the age and terms screen (every
    /// sign-in completion posts `.tabMailDidSignIn`, which restores that state).
    /// Best-effort and unawaited by the UI: `subscribeAllAccounts()` already
    /// swallows its own failures, and the next foreground pass repeats it.
    ///
    /// The consent scan runs AFTER the subscribe, and that order is the point.
    /// Sign-out erases this device's classifier consents on the worker along
    /// with its installation, so the scan is what surfaces the "Fix Smart
    /// Notifications" banner on the way back in. The scan that RootView and
    /// MailNavigationView fire on the sign-in transition itself races the
    /// re-registration: it reaches the worker before `/subscribe` has
    /// recreated the installation, every probe answers 409, and the scan
    /// suppresses the banner as "unknown". Nothing else re-ran it until the
    /// next scene-phase foreground pass (observed 2026-09-14: a sign-out →
    /// sign-in at 04:19 first showed the banner after the 04:30 foreground
    /// return). Running it here, once the installation is back, makes the
    /// banner appear within seconds of sign-in instead.
    ///
    /// `service` is a test seam: the suite drives the same two calls through a
    /// service wired to a fake worker so the order is observable.
    static func restorePushRegistrationAfterSignIn(service: PushNotificationService = .shared) async {
        await service.subscribeAllAccounts()
        await service.checkPushConsentStatusForForeground()
    }

    // MARK: - Sign in with Apple

    /// Runs Apple's request on its sheet and returns the ID token data of the result. The login view passes
    /// SwiftUI's `AuthorizationController`; tests pass a stand-in.
    typealias AppleAuthorization = @MainActor (ASAuthorizationAppleIDRequest) async throws -> Data?

    /// Sign in with Apple through Apple's own sheet, then exchange its ID token with the raw nonce whose
    /// hash the sheet's request carried.
    func signInWithApple(authorize: AppleAuthorization) async throws -> TabMailSession {
        let rawNonce = AppleIDSignIn.makeRawNonce()
        let tokenData: Data?
        do {
            tokenData = try await authorize(AppleIDSignIn.makeRequest(rawNonce: rawNonce))
        } catch {
            throw AppleIDSignIn.signInError(error)
        }
        let idToken = try AppleIDSignIn.idToken(from: tokenData)
        return try await signInWithIdToken(provider: .apple, idToken: idToken, nonce: rawNonce)
    }

    // MARK: - ID Token Sign-In (merged OAuth flow)

    /// Sign in with an ID token obtained from the provider's own sign-in (Apple's sheet, Google, Microsoft).
    /// This calls Supabase's `grant_type=id_token` endpoint instead of opening a browser popup.
    /// `nonce` is the RAW nonce whose SHA-256 the provider's request carried (Apple); Supabase hashes it
    /// and compares it with the token's `nonce` claim.
    func signInWithIdToken(provider: TabMailProvider, idToken: String, nonce: String? = nil) async throws -> TabMailSession {
        let project = BackendConfig.authProject
        let billingBaseURL = BackendConfig.billingBaseURL
        let request = try Self.idTokenGrantRequest(provider: provider, idToken: idToken, nonce: nonce, project: project)

        BackgroundSyncLogger.logDebug("[TabMailAuth] Signing in with \(provider.rawValue) id_token")

        let (data, response) = try await Self.signInTransport(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TabMailAuthError.invalidResponse
        }

        if httpResponse.statusCode != 200 {
            if let errorInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let msg = errorInfo["msg"] as? String
                    ?? errorInfo["error_description"] as? String
                    ?? errorInfo["error"] as? String
                    ?? "Unknown error"
                BackgroundSyncLogger.logDebug("[TabMailAuth] id_token sign-in failed: \(msg)")
                throw TabMailAuthError.otpFailed(msg)
            }
            throw TabMailAuthError.otpFailed("Sign in failed (HTTP \(httpResponse.statusCode))")
        }

        let session = try JSONDecoder().decode(TabMailSession.self, from: data)

        // Persist in Keychain
        // Read the outgoing subject BEFORE overwriting it: the entitlement
        // epoch must advance here, at the identity change, not on the later
        // `.tabMailDidSignIn` notification (that is posted by UI callers only
        // after `syncStripeCustomer` below and further plumbing, and a prior
        // account's `/whoami` landing in that gap would still pass the
        // un-bumped epoch and vouch for the new account).
        let previousUserId = Self.getSession()?.userId
        let encoded = try JSONEncoder().encode(session)
        await Self.clearAIChoiceIfNoMailAccount()
        _ = try TabMailSessionStore.shared.installNewSession(encoded)
        AISubscriptionGate.shared.noteSignedIn(userId: session.userId, previousUserId: previousUserId)
        // Session identity changed — re-evaluate the debug-logging gate.
        DebugModeManager.invalidateLoggingCache()

        // Sync Stripe customer (non-fatal)
        await syncStripeCustomer(accessToken: session.accessToken, billingBaseURL: billingBaseURL)

        BackgroundSyncLogger.logDebug("[TabMailAuth] ID token sign-in successful, signed in as: \(session.userEmail)")
        return session
    }

    /// The `grant_type=id_token` exchange: the provider's wire name (its raw value), the ID token, and the
    /// raw nonce only when one is given (Google and Microsoft send none).
    static func idTokenGrantRequest(provider: TabMailProvider, idToken: String, nonce: String?,
                                    project: TabMailAuthProject) throws -> URLRequest {
        let url = URL(string: "\(project.baseURL)/auth/v1/token?grant_type=id_token")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(project.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(project.publishableKey)", forHTTPHeaderField: "Authorization")

        var body: [String: Any] = ["provider": provider.rawValue, "id_token": idToken]
        if let nonce { body["nonce"] = nonce }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: - Email OTP (native)

    /// Send a one-time code to the given email address
    func sendEmailOTP(email: String) async throws {
        try Self.requireSignInStorageReady()
        let project = BackendConfig.authProject
        let url = URL(string: "\(project.baseURL)/auth/v1/otp")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(project.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(project.publishableKey)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = ["email": email, "create_user": false]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        BackgroundSyncLogger.logDebug("[TabMailAuth] Sending OTP to: \(email)")

        let (data, response) = try await Self.signInTransport(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TabMailAuthError.invalidResponse
        }

        BackgroundSyncLogger.logDebug("[TabMailAuth] OTP response: HTTP \(httpResponse.statusCode)")
        BackgroundSyncLogger.logDebug("[TabMailAuth] OTP response body: \(data.count) bytes")

        if httpResponse.statusCode == 200 {
            BackgroundSyncLogger.logDebug("[TabMailAuth] OTP sent successfully")
            return
        }

        // Parse Supabase error
        if let errorInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let msg = errorInfo["msg"] as? String
                ?? errorInfo["error_description"] as? String
                ?? errorInfo["error"] as? String
                ?? "Unknown error"

            if msg.contains("not found") || msg.contains("not allowed") || msg.contains("Signups") {
                throw TabMailAuthError.emailNotRegistered
            }
            throw TabMailAuthError.otpFailed(msg)
        }

        throw TabMailAuthError.otpFailed("Failed to send code (HTTP \(httpResponse.statusCode))")
    }

    /// Verify the OTP code and return a session
    func verifyEmailOTP(email: String, code: String) async throws -> TabMailSession {
        try Self.requireSignInStorageReady()
        let project = BackendConfig.authProject
        let billingBaseURL = BackendConfig.billingBaseURL
        let url = URL(string: "\(project.baseURL)/auth/v1/verify")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(project.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(project.publishableKey)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = ["email": email, "token": code, "type": "email"]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        BackgroundSyncLogger.logDebug("[TabMailAuth] Verifying OTP for: \(email)")

        let (data, response) = try await Self.signInTransport(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TabMailAuthError.invalidResponse
        }

        if httpResponse.statusCode != 200 {
            if let errorInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let msg = errorInfo["msg"] as? String
                    ?? errorInfo["error_description"] as? String
                    ?? errorInfo["error"] as? String
                    ?? "Unknown error"

                if msg.contains("Invalid") || msg.contains("expired") {
                    throw TabMailAuthError.invalidOTP
                }
                throw TabMailAuthError.otpFailed(msg)
            }
            throw TabMailAuthError.otpFailed("Verification failed (HTTP \(httpResponse.statusCode))")
        }

        let session = try JSONDecoder().decode(TabMailSession.self, from: data)

        // Persist in Keychain
        // Epoch advances at the identity change — see `signInWithIdToken`.
        let previousUserId = Self.getSession()?.userId
        let encoded = try JSONEncoder().encode(session)
        await Self.clearAIChoiceIfNoMailAccount()
        _ = try TabMailSessionStore.shared.installNewSession(encoded)
        AISubscriptionGate.shared.noteSignedIn(userId: session.userId, previousUserId: previousUserId)
        // Session identity changed — re-evaluate the debug-logging gate.
        DebugModeManager.invalidateLoggingCache()

        // Sync Stripe customer (non-fatal)
        await syncStripeCustomer(accessToken: session.accessToken, billingBaseURL: billingBaseURL)

        BackgroundSyncLogger.logDebug("[TabMailAuth] Email OTP verified, signed in as: \(session.userEmail)")
        return session
    }

    // MARK: - User Metadata (Consent)

    /// Update user metadata on the Supabase user record (GoTrue REST API).
    /// Used to persist consent flags (age, terms, privacy) matching the web consent flow.
    static func updateUserMetadata(
        _ metadata: [String: Any],
        validToken: (() async -> TabMailTokenCoordinator.RefreshResult)? = nil
    ) async throws {
        let project = BackendConfig.authProject
        guard let url = URL(string: "\(project.baseURL)/auth/v1/user") else {
            throw TabMailAuthError.invalidResponse
        }

        let tokenResult = if let validToken { await validToken() } else { await TabMailTokenCoordinator.shared.validToken() }
        let accessToken: String
        switch tokenResult {
        case .success(let token):
            accessToken = token
        case .permanentFailure, .noSession:
            throw TabMailAuthError.invalidSession
        case .transientFailure:
            throw TabMailAuthError.otpFailed("Unable to get valid token")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(project.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = ["data": metadata]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        BackgroundSyncLogger.logDebug("[TabMailAuth] Updating user metadata")

        let (data, response) = try await Self.signInTransport(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TabMailAuthError.invalidResponse
        }

        if httpResponse.statusCode != 200 {
            if let errorInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let msg = errorInfo["msg"] as? String
                    ?? errorInfo["error_description"] as? String
                    ?? errorInfo["error"] as? String
                    ?? "Unknown error"
                BackgroundSyncLogger.logDebug("[TabMailAuth] User metadata update failed: \(msg)")
                throw TabMailAuthError.otpFailed(msg)
            }
            throw TabMailAuthError.otpFailed("Metadata update failed (HTTP \(httpResponse.statusCode))")
        }

        BackgroundSyncLogger.logDebug("[TabMailAuth] User metadata updated successfully")
    }

    // MARK: - Private

    private func syncStripeCustomer(accessToken: String, billingBaseURL: URL) async {
        do {
            let url = billingBaseURL.appendingPathComponent("billing/sync-customer")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

            let (_, response) = try await Self.signInTransport(request)
            if let httpResponse = response as? HTTPURLResponse {
                BackgroundSyncLogger.logDebug("[TabMailAuth] Stripe sync: HTTP \(httpResponse.statusCode)")
            }
        } catch {
            BackgroundSyncLogger.logDebug("[TabMailAuth] Stripe sync failed (non-fatal): \(error)")
        }
    }
}

enum TabMailAuthError: LocalizedError {
    case noSession
    case invalidSession
    case invalidResponse
    case emailNotRegistered
    case invalidOTP
    case localSessionCleanupPending
    case otpFailed(String)

    var errorDescription: String? {
        switch self {
        case .noSession: return "No session received."
        case .invalidSession: return "Invalid session data."
        case .invalidResponse: return "Invalid response from server."
        case .emailNotRegistered: return "This email is not registered. Sign-up is currently invite-only."
        case .invalidOTP: return "Invalid or expired code. Please try again."
        case .localSessionCleanupPending: return "TabMail is still finishing secure local cleanup. Please try again."
        case .otpFailed(let msg): return msg
        }
    }
}
