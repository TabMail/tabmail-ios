/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

enum OAuthConfig {
    /// Loaded from Secrets.xcconfig → Info.plist at runtime
    static var googleClientId: String {
        Bundle.main.object(forInfoDictionaryKey: "GOOGLE_CLIENT_ID") as? String ?? ""
    }
    static var googleRedirectScheme: String {
        Bundle.main.object(forInfoDictionaryKey: "GOOGLE_REDIRECT_SCHEME") as? String ?? ""
    }
    /// The assistant's own Google client (`GoogleOAuthClient.assistant`). Empty when the build has none.
    static var googleAssistantClientId: String {
        Bundle.main.object(forInfoDictionaryKey: "GOOGLE_ASSISTANT_CLIENT_ID") as? String ?? ""
    }
    static var microsoftClientId: String {
        Bundle.main.object(forInfoDictionaryKey: "MICROSOFT_CLIENT_ID") as? String ?? ""
    }
    static var microsoftRedirectScheme: String {
        Bundle.main.object(forInfoDictionaryKey: "MICROSOFT_REDIRECT_SCHEME") as? String ?? ""
    }
    static let microsoftScopes = "Mail.ReadWrite Mail.Send Calendars.ReadWrite offline_access User.Read openid profile email"
    // Metadata-scope OAuth for Outlook runs web-hosted (mirror of Gmail) —
    // the worker owns the Entra app registration and its client
    // credentials, and exchanges code → tokens server-side.
    // iOS only opens the worker-provided startUrl in ASWebAuthenticationSession
    // and parses the final `?status=ok|error` redirect. No iOS-side Microsoft
    // client ID needed.
}

/// One of the app's two Google sign-ins: its client ID, and the scheme of the address Google sends the
/// user back to.
struct GoogleOAuthClient: Sendable, Equatable {
    let id: String
    let redirectScheme: String

    /// Mail, calendar and the identity step.
    static var app: GoogleOAuthClient {
        .init(id: OAuthConfig.googleClientId, redirectScheme: OAuthConfig.googleRedirectScheme)
    }

    /// The assistant's calls to Google's servers for assistants (`GoogleAssistantConnection`). Google
    /// derives an iPhone client's return scheme from its ID: the parts between the dots, reversed.
    static var assistant: GoogleOAuthClient { .init(assistantId: OAuthConfig.googleAssistantClientId) }

    init(id: String, redirectScheme: String) {
        self.id = id
        self.redirectScheme = redirectScheme
    }

    init(assistantId: String) {
        self.init(id: assistantId, redirectScheme: assistantId.split(separator: ".").reversed().joined(separator: "."))
    }
}

struct OAuthTokens: Codable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let idToken: String?
    /// The permissions Google says it gave, separated by spaces. Set by a Google code exchange only.
    var scope: String? = nil
}

/// The user signed in to Google for a mail account but left the Gmail permission out. Google gives a
/// sign-in all the same, and without that permission the account never gets mail. Nothing is stored.
struct GmailPermissionMissing: LocalizedError {
    static let line = "TabMail can't get your mail without the Gmail permission. Sign in again with the Gmail box checked."
    var errorDescription: String? { Self.line }

    /// Throws unless `tokens`, a new sign-in for an account with mail, holds the Gmail permission.
    static func check(_ tokens: OAuthTokens) throws {
        guard GoogleAssistantPermission.granted(tokens.scope).contains(.mail) else { throw GmailPermissionMissing() }
    }
}

@MainActor
final class OAuthService: NSObject {

    var currentSession: ASWebAuthenticationSession?

    /// Sends the token-endpoint requests (code exchange and refresh) and the question whose sign-in it is. The app
    /// uses the shared session; a test passes one backed by a fake transport.
    let tokenSession: URLSession

    /// Opens a provider's sign-in page and returns the address it finally
    /// sends the user back to on `callbackScheme`.
    typealias SignInBrowser = @MainActor (_ page: URL, _ callbackScheme: String) async throws -> URL

    /// The app shows the system sign-in sheet (nil); a test passes a fake
    /// browser that answers the page itself.
    let signInBrowser: SignInBrowser?

    /// Fills `count` bytes at `bytes` with random bytes and returns its status,
    /// as `SecRandomCopyBytes` does.
    typealias RandomFill = @MainActor (_ count: Int, _ bytes: UnsafeMutableRawPointer) -> OSStatus

    /// The app uses the system's cryptographically secure generator; a test
    /// passes one that fails or fills fixed bytes.
    let randomFill: RandomFill

    /// The assistant's Google client; a test passes a made-up one.
    let assistantClient: GoogleOAuthClient

    init(
        tokenSession: URLSession = sharedEphemeralSession,
        signInBrowser: SignInBrowser? = nil,
        randomFill: @escaping RandomFill = { SecRandomCopyBytes(kSecRandomDefault, $0, $1) },
        assistantClient: GoogleOAuthClient = .assistant
    ) {
        self.tokenSession = tokenSession
        self.signInBrowser = signInBrowser
        self.randomFill = randomFill
        self.assistantClient = assistantClient
        super.init()
    }

    // MARK: - Google OAuth

    /// Identity-only Google OAuth — `openid email profile` scopes only,
    /// no Gmail/Calendar. Used as the first step of the split sign-in
    /// flow: the user gets a small "TabMail wants to know who you are"
    /// dialog, completes the TabMail account creation, then sees the
    /// `AddAccountGmailOutlookView` consent gate. The full mail scopes
    /// are only requested (via the regular `authenticateGoogle`) if
    /// the user taps **Connect** on that gate.
    func authenticateGoogleIdentityOnly() async throws -> OAuthTokens {
        try await runGoogleAuth(
            scope: "openid email profile",
            loginHint: nil,
            includeGrantedScopes: false,
            accessTypeOffline: false
        )
    }

    /// Full-scope Google OAuth (Gmail + Calendar + identity). Optional
    /// `loginHint` pre-fills the account chooser. We deliberately do
    /// NOT pass `include_granted_scopes=true` here — Google's
    /// incremental-auth path appears to interact badly with rapid
    /// back-to-back OAuth sessions on the same custom URL scheme,
    /// surfacing as a spurious `ASWebAuthenticationSessionError.canceledLogin`
    /// in `ASWebAuthenticationSession`'s callback. Re-asking for the
    /// identity scopes (`openid email profile`) along with the mail
    /// scopes is cheap — Google de-dupes them server-side — and the
    /// resulting consent screen is the same single dialog either way.
    func authenticateGoogle(loginHint: String? = nil) async throws -> OAuthTokens {
        try await runGoogleAuth(
            scope: "\(GoogleAssistantPermission.mail.rawValue) https://www.googleapis.com/auth/gmail.send https://www.googleapis.com/auth/calendar openid email profile",
            loginHint: loginHint,
            includeGrantedScopes: false,
            accessTypeOffline: true
        )
    }

    /// The assistant's own sign-in, for the account the user already has in the app (`loginHint`). It asks
    /// only for permissions the mail sign-in has too, never for sending. The caller checks that it is the
    /// same Google account (`AccountManager.signInAssistant`).
    func authenticateGoogleAssistant(loginHint: String) async throws -> OAuthTokens {
        try await runGoogleAuth(
            client: assistantClient,
            scope: (["openid", "email"] + GoogleAssistantPermission.allCases.map(\.rawValue)).joined(separator: " "),
            loginHint: loginHint,
            includeGrantedScopes: false,
            accessTypeOffline: true
        )
    }

    private func runGoogleAuth(
        client: GoogleOAuthClient = .app,
        scope: String,
        loginHint: String?,
        includeGrantedScopes: Bool,
        accessTypeOffline: Bool
    ) async throws -> OAuthTokens {
        let clientId = client.id
        let redirectScheme = client.redirectScheme
        BackgroundSyncLogger.logDebug("[OAuth] clientId: \(clientId)")
        BackgroundSyncLogger.logDebug("[OAuth] redirectScheme: \(redirectScheme)")
        guard !clientId.isEmpty else {
            throw OAuthError.notConfigured("Google OAuth client ID not set")
        }

        let codeVerifier = try generateCodeVerifier()
        let codeChallenge = generateCodeChallenge(from: codeVerifier)
        let state = try generateState()

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: "\(redirectScheme):/oauthredirect"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            // Without it Google may give no refresh token to someone who has signed in before, and a
            // sign-in the app only forgot on the device could never be made again.
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if accessTypeOffline {
            queryItems.append(URLQueryItem(name: "access_type", value: "offline"))
        }
        if includeGrantedScopes {
            queryItems.append(URLQueryItem(name: "include_granted_scopes", value: "true"))
        }
        if let loginHint, !loginHint.isEmpty {
            queryItems.append(URLQueryItem(name: "login_hint", value: loginHint))
        }
        components.queryItems = queryItems

        let authURL = components.url!
        BackgroundSyncLogger.logDebug("[OAuth] authURL: \(LoggableURL.address(authURL)) (scope=\(scope))")

        let callbackURL = try await openSignInPage(authURL, callbackScheme: redirectScheme, logPrefix: "[OAuth]")
        let code = try Self.authorizationCode(from: callbackURL, state: state)
        return try await exchangeGoogleCode(code, codeVerifier: codeVerifier, client: client)
    }

    /// Shows a provider's sign-in `page` (the system sign-in sheet, or a
    /// test's browser) and returns the address the provider sends the user
    /// back to. The debug log names only which items the reply holds, or the
    /// domain and code of the error that ended the sheet, never a value: the
    /// reply carries this sign-in's code and state.
    func openSignInPage(_ page: URL, callbackScheme: String, logPrefix: String) async throws -> URL {
        let reply: URL
        do {
            if let signInBrowser {
                reply = try await signInBrowser(page, callbackScheme)
            } else {
                reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    let session = ASWebAuthenticationSession(url: page, callback: .customScheme(callbackScheme)) { url, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let url { continuation.resume(returning: url) }
                        else { continuation.resume(throwing: OAuthError.cancelled) }
                    }
                    session.prefersEphemeralWebBrowserSession = false
                    session.presentationContextProvider = self
                    self.currentSession = session
                    let started = session.start()
                    BackgroundSyncLogger.logDebug("\(logPrefix) session.start() returned: \(started)")
                }
            }
        } catch {
            let nsError = error as NSError
            BackgroundSyncLogger.logDebug("\(logPrefix) sign-in ended — domain=\(nsError.domain), code=\(nsError.code)")
            throw error
        }
        BackgroundSyncLogger.logDebug("\(logPrefix) callback received — \(Self.replyItems(reply))")
        return reply
    }

    /// Which of `code`, `state` and `error` a sign-in reply holds, never their
    /// values.
    nonisolated static func replyItems(_ reply: URL) -> String {
        let names = Set((URLComponents(url: reply, resolvingAgainstBaseURL: false)?.queryItems ?? []).map(\.name))
        return ["code", "state", "error"].map { "\($0)=\(names.contains($0))" }.joined(separator: ", ")
    }

    func exchangeGoogleCode(
        _ code: String, codeVerifier: String, client: GoogleOAuthClient = .app
    ) async throws -> OAuthTokens {
        let request = Self.googleCodeExchangeRequest(code: code, codeVerifier: codeVerifier, client: client)
        let (data, _) = try await tokenSession.data(for: request)
        let response = try JSONDecoder().decode(GoogleTokenResponse.self, from: data)

        guard let accessToken = response.access_token else {
            throw OAuthError.tokenExchangeFailed(response.error ?? "unknown")
        }

        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: response.refresh_token,
            expiresAt: response.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) },
            idToken: response.id_token,
            scope: response.scope
        )
    }

    func refreshGoogleAssistantToken(refreshToken: String) async throws -> OAuthTokens {
        try await refreshGoogleToken(refreshToken: refreshToken, client: assistantClient)
    }

    func refreshGoogleToken(refreshToken: String, client: GoogleOAuthClient = .app) async throws -> OAuthTokens {
        let request = Self.googleRefreshRequest(refreshToken: refreshToken, client: client)
        let (data, _) = try await tokenSession.data(for: request)
        let response = try JSONDecoder().decode(GoogleTokenResponse.self, from: data)

        guard let accessToken = response.access_token else {
            throw OAuthError.tokenExchangeFailed(response.error ?? "unknown")
        }

        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: response.refresh_token ?? refreshToken,
            expiresAt: response.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) },
            idToken: response.id_token
        )
    }

    // MARK: - Google Metadata-Scope OAuth (for server-side push classifier)

    /// Run a separate OAuth flow requesting ONLY
    /// `https://www.googleapis.com/auth/gmail.metadata` — no body access, no
    /// write — so the resulting refresh_token can be safely handed to the
    /// push worker for server-side inbox-add classification. The primary
    /// gmail.modify/send token stays on device and is never uploaded.
    ///
    /// `loginHint` pre-fills the Google account chooser so the user isn't
    /// asked to pick the account a second time. Still shows the consent
    /// screen because this is a distinct scope set.
    ///
    /// Run the metadata-scope consent flow entirely server-side: ask the
    /// push worker for a one-shot start URL, open it in
    /// ASWebAuthenticationSession, and wait for the worker-hosted callback
    /// to redirect back with `status=ok|error`. The refresh_token lives
    /// only on the worker (encrypted in KV) — we never see it on-device.
    ///
    /// This is the verified-app / CASA-friendly flow. The prior on-device
    /// PKCE version has been replaced.
    ///
    /// Throws `OAuthError.cancelled` on explicit user decline (caller
    /// disables NSE globally). Throws `OAuthError.consentFailed` on
    /// non-cancel errors (transient network, worker 5xx, scope mismatch).
    ///
    /// Must be called from the main actor (uses ASWebAuthenticationSession).
    func authenticateGoogleMetadataScope(loginHint: String, pushClient: PushClient) async throws {
        let redirectScheme = OAuthConfig.googleRedirectScheme
        guard !redirectScheme.isEmpty else {
            throw OAuthError.notConfigured("GOOGLE_REDIRECT_SCHEME not set")
        }
        // Distinct path on the existing Google redirect scheme. The scheme
        // is already registered in Info.plist for the on-device sign-in
        // flow; reusing it avoids plumbing a second URL type. The path
        // (`metadata-consent`) is what distinguishes callback destinations.
        let iosRedirect = "\(redirectScheme)://metadata-consent"

        let startURL: URL
        do {
            startURL = try await pushClient.initGmailConsentWeb(
                userEmail: loginHint,
                deviceId: PushNotificationService.shared.deviceId,
                iosRedirect: iosRedirect
            )
        } catch {
            BackgroundSyncLogger.logDebug("[MetadataConsent] /init failed: \(error)")
            throw error
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(url: startURL, callback: .customScheme(redirectScheme)) { url, error in
                if let error { continuation.resume(throwing: error) }
                else if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: OAuthError.cancelled) }
            }
            session.prefersEphemeralWebBrowserSession = false
            session.presentationContextProvider = self
            self.currentSession = session
            _ = session.start()
        }

        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let status = items.first(where: { $0.name == "status" })?.value
        let reason = items.first(where: { $0.name == "reason" })?.value

        if status == "ok" {
            return
        }
        if reason == "access_denied" {
            throw OAuthError.cancelled
        }
        BackgroundSyncLogger.logDebug("[MetadataConsent] consent failed: reason=\(reason ?? "unknown")")
        throw OAuthError.consentFailed(reason ?? "unknown")
    }

    // MARK: - Google User Info

    /// `id` is Google's own number for the account: the same for every sign-in with it, also under
    /// another of its addresses. Throws when Google names no address, so `email` is never empty.
    func fetchGoogleUserInfo(accessToken: String) async throws -> (email: String, name: String, id: String?) {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, _) = try await tokenSession.data(for: request)
        let info = try JSONDecoder().decode(GoogleUserInfo.self, from: data)
        guard !info.email.isEmpty else { throw OAuthError.noAddress }
        return (info.email, info.name ?? info.email, info.id)
    }

    // MARK: - Token requests

    /// A POST to an OAuth token endpoint with `fields` as its form body. Every
    /// value is strictly encoded, so a code, verifier or refresh token holding
    /// `+`, `&` or `=` reaches the endpoint unchanged.
    nonisolated static func tokenRequest(url: URL, fields: [(name: String, value: String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = StrictPercentEncoding.formBody(fields)
        return request
    }

    nonisolated static let googleTokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    /// The token request exchanging a Google authorization code.
    nonisolated static func googleCodeExchangeRequest(
        code: String, codeVerifier: String, client: GoogleOAuthClient = .app
    ) -> URLRequest {
        tokenRequest(url: googleTokenURL, fields: [
            ("client_id", client.id),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", "\(client.redirectScheme):/oauthredirect"),
        ])
    }

    /// The token request refreshing a Google access token.
    nonisolated static func googleRefreshRequest(
        refreshToken: String, client: GoogleOAuthClient = .app
    ) -> URLRequest {
        tokenRequest(url: googleTokenURL, fields: [
            ("client_id", client.id),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ])
    }

    // MARK: - PKCE Helpers

    /// Random bytes in one code verifier or one sign-in state: 256 bits.
    nonisolated static let secretByteCount = 32

    /// `count` bytes from `randomFill`. Throws when it reports a failure, so a
    /// code verifier or a state is never built from bytes that were not filled.
    func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return randomFill(buffer.count, base)
        }
        guard status == errSecSuccess else { throw OAuthError.noSecureRandomBytes }
        return Data(bytes)
    }

    /// `data` as base64url without padding (RFC 4648 section 5), the form PKCE
    /// and the sign-in state use.
    nonisolated static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A fresh PKCE code verifier (RFC 7636): `secretByteCount` random bytes,
    /// base64url.
    func generateCodeVerifier() throws -> String {
        Self.base64url(try randomBytes(Self.secretByteCount))
    }

    func generateCodeChallenge(from verifier: String) -> String {
        Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    // MARK: - Sign-in state

    /// A fresh `state` for one sign-in (RFC 6749 section 4.1):
    /// `secretByteCount` random bytes, base64url. The reply must carry it back
    /// (`authorizationCode(from:state:)`).
    func generateState() throws -> String {
        Self.base64url(try randomBytes(Self.secretByteCount))
    }

    /// The authorization code in a sign-in reply. A reply whose `state` is
    /// missing, different from this sign-in's, or given more than once is not
    /// the answer to this sign-in (it may come from another page), so it is
    /// refused before any code from it reaches a token endpoint. The state is
    /// compared byte for byte: Swift's `==` also accepts a different but
    /// canonically equivalent spelling.
    nonisolated static func authorizationCode(from callbackURL: URL, state: String) throws -> String {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let replied = items.filter { $0.name == "state" }.map(\.value)
        guard replied.count == 1, let echoed = replied[0], echoed.utf8.elementsEqual(state.utf8) else {
            throw OAuthError.stateMismatch
        }
        guard let code = items.first(where: { $0.name == "code" })?.value else {
            throw OAuthError.noAuthCode
        }
        return code
    }
}

// MARK: - Response Models

private struct GoogleTokenResponse: Decodable {
    let access_token: String?
    let refresh_token: String?
    let id_token: String?
    let expires_in: Int?
    let error: String?
    let scope: String?
}

private struct GoogleUserInfo: Decodable {
    let id: String?
    let email: String
    let name: String?
}

enum OAuthError: Error {
    case notConfigured(String)
    case cancelled
    case noAuthCode
    /// The sign-in reply did not carry this sign-in's `state`.
    case stateMismatch
    /// The system's secure random generator failed, so no sign-in was started.
    case noSecureRandomBytes
    case tokenExchangeFailed(String)
    case consentFailed(String)
    /// The sign-in worked, but the provider didn't say which address it is for.
    case noAddress
}

// MARK: - Presentation Context

extension OAuthService: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        return ASPresentationAnchor(windowScene: scenes.first!)
    }
}
