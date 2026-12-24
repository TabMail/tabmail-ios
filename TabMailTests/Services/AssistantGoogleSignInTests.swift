/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// The assistant's own Google sign-in: which account it is accepted for, where it is kept, and that it and
/// the account's own never stand in for each other.
@Suite("The assistant's own Google sign-in", .serialized, .processGlobalState)
struct AssistantGoogleSignInTests {

    static let client = GoogleOAuthClient(assistantId: "example-assistant.apps.googleusercontent.com")
    static let calendar = GoogleAssistantPermission.calendar.rawValue
    static let mail = GoogleAssistantPermission.mail.rawValue

    /// Google as the app sees it: a sign-in page, the token endpoint and the account page.
    @MainActor
    final class Google {
        nonisolated let http = FakeHTTP.Scenario()
        private(set) var pages: [URL] = []
        private(set) var schemes: [String] = []
        /// Runs while the user is at Google.
        var whileAway: @MainActor () async -> Void = {}

        /// `mailUser` and `assistantUser` are the account numbers the two tokens belong to.
        init(tokens: String, mailUser: String? = "1001", assistantUser: String? = "1001") {
            http.register(path: "/token", method: "POST", response: .json(raw: tokens))
            http.register(path: "userinfo", method: "GET") { request in
                let user = request.header("Authorization") == "Bearer mail-access" ? mailUser : assistantUser
                let id = user.map { #","id":"\#($0)""# } ?? ""
                return .json(raw: #"{"email":"user@example.com"\#(id)}"#)
            }
        }

        var service: OAuthService {
            OAuthService(tokenSession: http.session, signInBrowser: { [self] page, scheme in
                pages.append(page)
                schemes.append(scheme)
                await whileAway()
                let state = OAuthSignInStateTests.states(in: page).compactMap { $0 }.first ?? ""
                return URL(string: "\(scheme):/oauthredirect?code=code-1&state=\(state)")!
            }, assistantClient: AssistantGoogleSignInTests.client)
        }
    }

    static func tokens(scope: String?, refresh: String? = "assistant-refresh") -> String {
        var fields = [#""access_token":"assistant-access""#, #""expires_in":3600"#]
        if let refresh { fields.append(#""refresh_token":"\#(refresh)""#) }
        if let scope { fields.append(#""scope":"\#(scope)""#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    static func account(_ provider: AccountProvider = .gmail) -> Account {
        Account(emailAddress: "user@example.com", displayName: "Test", provider: provider)
    }

    static func future() -> Date { Date().addingTimeInterval(3600) }

    /// A store that already holds the account's own sign-in.
    static func store(_ harness: CredentialTestHarness, for account: Account) throws -> ProviderCredentialStore {
        let store = harness.provider
        try store.install(accountId: account.id, tokens: .init(
            accessToken: "mail-access", refreshToken: "mail-refresh", expiresAt: future()))
        return store
    }

    static func installAssistant(
        _ store: ProviderCredentialStore, _ account: Account, scope: String? = nil, expiresAt: Date? = nil
    ) throws {
        try store.install(accountId: ProviderCredentialStore.assistantEntry(account.id), tokens: .init(
            accessToken: "assistant-access", refreshToken: "assistant-refresh", expiresAt: expiresAt ?? future(), scope: scope))
    }

    static func assistantTokens(_ store: ProviderCredentialStore, _ account: Account) -> ProviderCredentialStore.Tokens? {
        store.current(accountId: ProviderCredentialStore.assistantEntry(account.id))
    }

    // MARK: - Signing in

    @Test("The page is the assistant client's, for this account, and never asks to send")
    @MainActor
    func page() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        let google = Google(tokens: Self.tokens(scope: "openid \(Self.mail) \(Self.calendar)"))
        defer { google.http.close() }

        let granted = try await AccountManager.shared.signInAssistant(
            for: account, service: google.service, store: store, mailToken: { "mail-access" })

        #expect(granted == [.calendar, .mail])
        #expect(google.schemes == ["com.googleusercontent.apps.example-assistant"])
        let page = try #require(google.pages.first)
        #expect(google.pages.count == 1)
        func value(_ name: String) -> [String?] { OAuthSignInStateTests.items(in: page, named: name) }
        #expect(value("client_id") == ["example-assistant.apps.googleusercontent.com"])
        #expect(value("redirect_uri") == ["com.googleusercontent.apps.example-assistant:/oauthredirect"])
        #expect(value("login_hint") == ["user@example.com"])
        #expect(value("access_type") == ["offline"])
        #expect(value("prompt") == ["consent"])
        #expect(value("include_granted_scopes").isEmpty)
        let scopes = Set((value("scope").first ?? nil)?.split(separator: " ").map(String.init) ?? [])
        #expect(scopes == ["openid", "email", Self.calendar, Self.mail])

        let exchange = try #require(google.http.recordedCalls().first { $0.method == "POST" })
        let form = exchange.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let sent = Set(form.split(separator: "&").map { $0.removingPercentEncoding ?? "" })
        #expect(sent.contains("client_id=example-assistant.apps.googleusercontent.com"))
        #expect(sent.contains("redirect_uri=com.googleusercontent.apps.example-assistant:/oauthredirect"))

        let kept = Self.assistantTokens(store, account)
        #expect(kept?.accessToken == "assistant-access")
        #expect(kept?.refreshToken == "assistant-refresh")
        #expect(kept?.scope == "openid \(Self.mail) \(Self.calendar)")
        #expect(store.current(accountId: account.id)?.accessToken == "mail-access")
        #expect(store.current(accountId: account.id)?.refreshToken == "mail-refresh")
    }

    @Test("What the user left out is not granted; an answer that names nothing gave all")
    @MainActor
    func partialGrant() async throws {
        let cases: [(scope: String?, granted: Set<GoogleAssistantPermission>)] = [
            (Self.calendar, [.calendar]), ("openid \(Self.mail)", [.mail]), (nil, [.calendar, .mail]),
        ]
        for (scope, expected) in cases {
            let h = CredentialTestHarness(), account = Self.account()
            let store = try Self.store(h, for: account)
            let google = Google(tokens: Self.tokens(scope: scope))
            defer { google.http.close() }
            let granted = try await AccountManager.shared.signInAssistant(
                for: account, service: google.service, store: store, mailToken: { "mail-access" })
            #expect(granted == expected, "\(scope ?? "no scope")")
        }
    }

    /// A sign-in that must not be kept.
    enum Refused: String, CaseIterable, Sendable {
        case otherAccount, accountNotNamed, noRefreshToken, nothingAllowed

        var error: GoogleAssistantError {
            switch self {
            case .otherAccount: .wrongAccount
            case .accountNotNamed, .noRefreshToken: .signInIncomplete
            case .nothingAllowed: .permissionMissing(.calendar)
            }
        }

        @MainActor var google: Google {
            let all = "\(AssistantGoogleSignInTests.calendar) \(AssistantGoogleSignInTests.mail)"
            return switch self {
            case .otherAccount: Google(tokens: AssistantGoogleSignInTests.tokens(scope: all), assistantUser: "2002")
            case .accountNotNamed: Google(tokens: AssistantGoogleSignInTests.tokens(scope: all), assistantUser: nil)
            case .noRefreshToken: Google(tokens: AssistantGoogleSignInTests.tokens(scope: all, refresh: nil))
            case .nothingAllowed: Google(tokens: AssistantGoogleSignInTests.tokens(scope: "openid email"))
            }
        }
    }

    @Test("A refused sign-in leaves the earlier one in place and ends nothing at Google", arguments: Refused.allCases)
    @MainActor
    func refused(_ refused: Refused) async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let before = store.activation(accountId: ProviderCredentialStore.assistantEntry(account.id))
        let google = refused.google
        defer { google.http.close() }

        await #expect(throws: refused.error) {
            try await AccountManager.shared.signInAssistant(
                for: account, service: google.service, store: store, mailToken: { "mail-access" })
        }

        #expect(store.activation(accountId: ProviderCredentialStore.assistantEntry(account.id)) == before)
        #expect(store.current(accountId: account.id)?.accessToken == "mail-access")
        #expect(google.http.recordedCalls().allSatisfy { $0.url.contains("/token") || $0.url.contains("userinfo") })
    }

    @Test("The user isn't sent to Google when the account's own number can't be read")
    @MainActor
    func noNumberNoPage() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        let google = Google(tokens: Self.tokens(scope: Self.calendar), mailUser: nil)
        defer { google.http.close() }
        await #expect(throws: GoogleAssistantError.signInIncomplete) {
            try await AccountManager.shared.signInAssistant(
                for: account, service: google.service, store: store, mailToken: { "mail-access" })
        }
        #expect(google.pages.isEmpty)
        #expect(Self.assistantTokens(store, account) == nil)
    }

    @Test("Only a Gmail account has this sign-in", arguments: [AccountProvider.outlook, .imap])
    @MainActor
    func gmailOnly(provider: AccountProvider) async throws {
        let h = CredentialTestHarness(), account = Self.account(provider)
        let google = Google(tokens: Self.tokens(scope: Self.calendar))
        defer { google.http.close() }
        await #expect(throws: ReauthenticationError.signInMethodMismatch) {
            try await AccountManager.shared.signInAssistant(
                for: account, service: google.service, store: h.provider, mailToken: { "mail-access" })
        }
        #expect(google.pages.isEmpty)
        #expect(google.http.recordedCalls().isEmpty)
    }

    @Test("An account removed while the user is at Google keeps no sign-in")
    @MainActor
    func removedMeanwhile() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        let google = Google(tokens: Self.tokens(scope: Self.calendar))
        defer { google.http.close() }
        google.whileAway = { await AccountManager.shared.disconnectAccount(account, deletingCredentials: []) }
        await #expect(throws: ProviderError.self) {
            try await AccountManager.shared.signInAssistant(
                for: account, service: google.service, store: store, mailToken: { "mail-access" })
        }
        #expect(google.pages.count == 1)
        #expect(Self.assistantTokens(store, account) == nil)
    }

    @Test("The app's own sign-in service uses the assistant's client from the build")
    @MainActor
    func builtInClient() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "GOOGLE_ASSISTANT_CLIENT_ID") is String)
        #expect(OAuthService().assistantClient == .assistant)
        #expect(GoogleOAuthClient.assistant != .app, "control: the two clients differ in this build")
    }

    @Test("A build without a client for the assistant opens no page and keeps nothing")
    @MainActor
    func noClient() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        let http = Google(tokens: Self.tokens(scope: Self.calendar)).http
        defer { http.close() }
        var pages = 0
        let service = OAuthService(tokenSession: http.session, signInBrowser: { _, _ in
            pages += 1
            throw OAuthError.noAuthCode
        }, assistantClient: GoogleOAuthClient(assistantId: ""))
        do {
            _ = try await AccountManager.shared.signInAssistant(
                for: account, service: service, store: store, mailToken: { "mail-access" })
            Issue.record("signed in without a client")
        } catch OAuthError.notConfigured {
        } catch {
            Issue.record("another error: \(error)")
        }
        #expect(pages == 0)
        #expect(Self.assistantTokens(store, account) == nil)
        #expect(store.current(accountId: account.id)?.accessToken == "mail-access")
    }

    // MARK: - Using it

    @Test("The assistant's sign-in is renewed as the assistant's client")
    @MainActor
    func renewalNamesTheClient() async throws {
        let google = Google(tokens: Self.tokens(scope: Self.calendar))
        defer { google.http.close() }
        _ = try await google.service.refreshGoogleAssistantToken(refreshToken: "assistant-refresh")
        let calls = google.http.recordedCalls()
        #expect(calls.count == 1)
        let form = (calls.first?.body).map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(Set(form.split(separator: "&")) == [
            "client_id=example-assistant.apps.googleusercontent.com", "refresh_token=assistant-refresh", "grant_type=refresh_token",
        ])
    }

    @Test("A removed account gets no token, also while its sign-in still waits to be deleted")
    @MainActor
    func removedAccountGetsNone() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            Issue.record("renewed for a removed account")
            throw OAuthError.noAuthCode
        }
        #expect(try await accessor(.calendar, false) == "assistant-access")
        await AccountManager.shared.disconnectAccount(account, deletingCredentials: [])
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await accessor(.calendar, false) }
        #expect(Self.assistantTokens(store, account) != nil)
    }

    @Test("A valid token is used as it is; the account's own is never used instead")
    func currentToken() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            Issue.record("renewed without need")
            throw OAuthError.noAuthCode
        }
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await accessor(.calendar, false) }
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await accessor(.calendar, true) }

        try Self.installAssistant(store, account)
        #expect(try await accessor(.calendar, false) == "assistant-access")
        #expect(try await accessor(.mail, false) == "assistant-access")
    }

    @Test("A permission the user left out is named, before anything is renewed")
    func missingPermission() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account, scope: Self.calendar)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            Issue.record("renewed without need")
            throw OAuthError.noAuthCode
        }
        await #expect(throws: GoogleAssistantError.permissionMissing(.mail)) { try await accessor(.mail, true) }
        #expect(try await accessor(.calendar, false) == "assistant-access")
    }

    @Test("An old token is renewed with the assistant's own grant, and the permissions stay", arguments: [false, true])
    func renewal(forced: Bool) async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(
            store, account, scope: Self.calendar, expiresAt: Date().addingTimeInterval(forced ? 3600 : -60))
        let used = Mutex<[String]>([])
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { refresh in
            used.withLock { $0.append(refresh) }
            return OAuthTokens(accessToken: "assistant-2", refreshToken: nil, expiresAt: Self.future(), idToken: nil)
        }
        #expect(try await accessor(.calendar, forced) == "assistant-2")
        #expect(used.withLock { $0 } == ["assistant-refresh"])
        let kept = Self.assistantTokens(store, account)
        #expect(kept?.accessToken == "assistant-2")
        #expect(kept?.refreshToken == "assistant-refresh")
        #expect(kept?.scope == Self.calendar)
        #expect(store.current(accountId: account.id)?.accessToken == "mail-access")
    }

    @Test("A sign-in Google refuses is forgotten; the account's own stays and is not marked")
    func refusedRenewal() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            throw OAuthError.tokenExchangeFailed("invalid_grant")
        }
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await accessor(.calendar, true) }
        #expect(Self.assistantTokens(store, account) == nil)
        #expect(store.current(accountId: account.id)?.refreshToken == "mail-refresh")
        let marked = await MainActor.run { AccountManagerState.shared.authFailedAccounts.contains(account.id) }
        #expect(!marked)
    }

    @Test("An outage at Google keeps the sign-in")
    func outage() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            throw OAuthError.tokenExchangeFailed("temporarily_unavailable")
        }
        await #expect(throws: OAuthError.self) { try await accessor(.calendar, true) }
        #expect(Self.assistantTokens(store, account)?.refreshToken == "assistant-refresh")
    }

    @Test("A refusal of the old sign-in doesn't delete one the user has made since")
    func refusalAfterNewSignIn() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            try store.install(accountId: ProviderCredentialStore.assistantEntry(account.id), tokens: .init(
                accessToken: "newer-access", refreshToken: "newer-refresh", expiresAt: Self.future()))
            throw OAuthError.tokenExchangeFailed("invalid_grant")
        }
        _ = try? await accessor(.calendar, true)
        #expect(Self.assistantTokens(store, account)?.refreshToken == "newer-refresh")
    }

    @Test("An account removed while its sign-in is being renewed gets none back")
    func removedDuringRenewal() async throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        let accessor = AccountManager.shared.makeAssistantAccessor(accountId: account.id, store: store) { _ in
            try store.remove(accountId: account.id)
            return OAuthTokens(accessToken: "late", refreshToken: "late-refresh", expiresAt: Self.future(), idToken: nil)
        }
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await accessor(.calendar, true) }
        #expect(Self.assistantTokens(store, account) == nil)
        #expect(store.current(accountId: account.id) == nil)
    }

    /// The assistant's refusals must not read as the account's own: the calendar queue retires waiting
    /// changes and asks for a new sign-in on those.
    @Test("No assistant error counts as the account's sign-in failing")
    func notTheAccounts() {
        let errors: [GoogleAssistantError] = [
            .signInNeeded, .permissionMissing(.calendar), .permissionMissing(.mail), .wrongAccount, .signInIncomplete,
            .refused(401), .refused(403), .refused(404), .toolFailed, .declined, .cannotAsk, .unreadableAnswer,
        ]
        for error in errors {
            #expect(!AccountManager.isCalendarAuthError(error), "\(error)")
            #expect(!AccountManager.isCalendarOAuthReauthRequired(error), "\(error)")
        }
    }

    // MARK: - Removing it

    @Test("Removing an account removes both sign-ins, each also when the other can't be removed", arguments: [nil, "mail", "assistant"])
    func removal(stuck: String?) throws {
        let h = CredentialTestHarness(), account = Self.account(), other = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        try Self.installAssistant(store, other)
        let entry = ProviderCredentialStore.assistantEntry(account.id)
        let stuckEntry = stuck.map { $0 == "mail" ? account.id : entry }
        var stuckItem: Data?
        if let stuckEntry, case .success(let items) = h.backend.enumerateServiceItems() {
            stuckItem = items.first { $0.account == ProviderCredentialStore.pointerPrefix + stuckEntry }?.persistentReference
            h.backend.failDelete(reference: try #require(stuckItem))
        }

        if stuck == nil {
            try store.remove(accountId: account.id)
        } else {
            #expect(throws: (any Error).self) { try store.remove(accountId: account.id) }
        }

        #expect((store.activation(accountId: account.id) == nil) == (stuck != "mail"))
        #expect((store.activation(accountId: entry) == nil) == (stuck != "assistant"))
        #expect(Self.assistantTokens(store, other)?.accessToken == "assistant-access")

        if let stuckItem {
            h.backend.allowDelete(reference: stuckItem)
            try store.remove(accountId: account.id)
            #expect(store.activation(accountId: account.id) == nil)
            #expect(store.activation(accountId: entry) == nil)
        }
    }

    @Test("A new mail sign-in keeps the assistant's, and the other way round")
    func newSignInKeepsTheOther() throws {
        let h = CredentialTestHarness(), account = Self.account()
        let store = try Self.store(h, for: account)
        try Self.installAssistant(store, account)
        try store.install(accountId: account.id, tokens: .init(
            accessToken: "mail-2", refreshToken: "mail-refresh-2", expiresAt: Self.future()))
        #expect(Self.assistantTokens(store, account)?.refreshToken == "assistant-refresh")
        try Self.installAssistant(store, account)
        #expect(store.current(accountId: account.id)?.refreshToken == "mail-refresh-2")
        #expect(h.provider.current(accountId: account.id)?.accessToken == "mail-2")
    }

    /// Ending the assistant's sign-in at Google would end the account's own too.
    @Test("No shipped source calls Google's address for ending a sign-in")
    func neverRevoked() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var read = 0
        for folder in ["TabMail", "Shared", "TabMailNotificationService"] {
            let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                read += 1
                #expect(!source.contains("googleapis.com/revoke") && !source.contains("oauth2/revoke"), "\(file.lastPathComponent)")
            }
        }
        #expect(read > 100)
    }
}
