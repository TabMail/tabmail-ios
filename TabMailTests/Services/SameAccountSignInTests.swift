/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// A made-up Google and Microsoft for signing in to an existing account again: the browser answers every
/// sign-in page, the token endpoint gives `access` and `refresh`, and the profile says whose sign-in it is.
final class SignInAgainServer: Sendable {
    let http = FakeHTTP.Scenario()
    private let opened = Mutex<[URL]>([])
    private let whileAway: @Sendable () async -> Void

    /// `scope` is the permissions the token endpoint names, `nil` for none at all. `whileAway` runs while the
    /// user is at the provider, `whileAsked` while the address is asked for.
    init(
        access: String = "new-access", refresh: String = "new-refresh", scope: String? = nil,
        profile: FakeHTTP.CannedResponse,
        whileAway: @escaping @Sendable () async -> Void = {},
        whileAsked: (@Sendable () async -> Void)? = nil
    ) {
        self.whileAway = whileAway
        let named = scope.map { #","scope":"\#($0)""# } ?? ""
        http.register(path: "token", method: "POST", response: .json(
            raw: #"{"access_token":"\#(access)","refresh_token":"\#(refresh)","expires_in":3600\#(named)}"#))
        for path in ["/oauth2/v2/userinfo", "/v1.0/me"] {
            http.register(path: path, method: "GET") { request in
                guard request.header("Authorization") == "Bearer \(access)" else {
                    return .json(raw: #"{"error":"another token"}"#, statusCode: 401)
                }
                guard let whileAsked else { return profile }
                return .parked {
                    let done = DispatchSemaphore(value: 0)
                    Task { await whileAsked(); done.signal() }
                    done.wait()
                    return profile
                }
            }
        }
    }

    /// A profile holding `address`, in the provider's own form.
    static func profile(outlook: Bool, _ address: String) -> FakeHTTP.CannedResponse {
        .json(raw: outlook ? #"{"mail":"\#(address)","displayName":"Sam"}"# : #"{"email":"\#(address)","id":"1001"}"#)
    }

    @MainActor
    func service(outlook: Bool) -> OAuthService {
        OAuthService(tokenSession: http.session, signInBrowser: { [self] page, _ in
            opened.withLock { $0.append(page) }
            await whileAway()
            let sent = OAuthSignInStateTests.states(in: page).compactMap { $0 }.first ?? ""
            return OAuthSignInStateTests.reply(to: outlook ? .microsoft : .google, code: "code-1", states: [sent])
        })
    }

    /// The addresses the sign-in pages were opened for.
    var hints: [String?] { opened.withLock { $0 }.flatMap { OAuthSignInStateTests.items(in: $0, named: "login_hint") } }
}

@Suite("Signing in again is for the same account", .serialized, .processGlobalState, .timeLimit(.minutes(3)))
struct SameAccountSignInTests {
    private static let own = "sam@example.com"
    private static let other = "alex@example.com"

    private struct Outcome {
        var error: (any Error)?
        /// Whether the installed sign-in is still the old one, untouched.
        var keptTheOld: Bool
        var access: String?
        var reconnects: Int
        /// The addresses the user was asked about.
        var asked: [String]
        var hints: [String?]
        /// The account's address in the database afterwards.
        var stored: String?
        /// Whether "sign in again", up before the sign-in, is still up.
        var warned: Bool
        /// Whether the provider was asked whose sign-in it is.
        var askedForTheAddress: Bool
    }

    /// Signs in again to an account stored under `address`. `answer` is what the user says when asked,
    /// `others` are further accounts in the app, `prepare` changes the database before the sign-in.
    private static func signInAgain(
        outlook: Bool, address: String = own, calendarOnly: Bool = false, others: [Account] = [],
        answer: @escaping @Sendable (Account) async -> Bool = { _ in false },
        prepare: @escaping @Sendable (Database) throws -> Void = { _ in },
        reconnectFailure: (any Error)? = nil, withoutSignIn: Bool = false,
        left: @escaping @Sendable (Database) throws -> Void = { _ in },
        server: (Account) -> SignInAgainServer
    ) async throws -> Outcome {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("same-account-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path)
        let database = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = database
            return old
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        var row = Account(emailAddress: address, displayName: "Sam", provider: outlook ? .outlook : .gmail)
        row.calendarOnly = calendarOnly
        let account = row
        try await pool.write { db in
            try account.insert(db)
            for other in others { try other.insert(db) }
        }
        try await pool.writeWithoutTransaction { db in try prepare(db) }

        let store = ProviderCredentialStore.shared
        defer { try? store.remove(accountId: account.id) }
        try await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
            accessToken: "old-access", refreshToken: "old-refresh", expiresAt: nil, idToken: nil))
        let old = try #require(store.activation(accountId: account.id))
        if withoutSignIn { try store.remove(accountId: account.id) }
        await AccountManager.shared.markAuthFailed(account.id)
        let server = server(account)
        defer { server.http.close() }
        let service = await server.service(outlook: outlook)
        let reconnects = Mutex(0), asked = Mutex<[String]>([])
        let reconnect: @Sendable (Account) async throws -> Void = { _ in
            reconnects.withLock { $0 += 1 }
            if let reconnectFailure { throw reconnectFailure }
        }
        let isSameMailbox: AccountManager.SameMailboxCheck = { address in
            asked.withLock { $0.append(address) }
            return await answer(account)
        }
        var thrown: (any Error)?
        do {
            if outlook {
                try await AccountManager.shared.reauthenticateMicrosoft(
                    for: account, isSameMailbox: isSameMailbox, service: service, reconnect: reconnect)
            } else {
                try await AccountManager.shared.reauthenticateGmail(
                    for: account, isSameMailbox: isSameMailbox, service: service, reconnect: reconnect)
            }
        } catch { thrown = error }
        let stored = try? await pool.read { db in try Account.fetchOne(db, key: account.id)?.emailAddress }
        try await pool.read { db in try left(db) }
        let warned = await AccountManager.shared.authFailedAccounts.contains(account.id)
        await AccountManager.shared.clearAuthFailed(account.id)
        let addressRequests = server.http.recordedCalls().filter { !$0.url.hasSuffix("token") }
        return Outcome(
            error: thrown, keptTheOld: store.activation(accountId: account.id) == old,
            access: store.current(accountId: account.id)?.accessToken, reconnects: reconnects.withLock { $0 },
            asked: asked.withLock { $0 }, hints: server.hints, stored: stored, warned: warned,
            askedForTheAddress: !addressRequests.isEmpty)
    }

    private static func expectRefused(_ outcome: Outcome, _ what: String = "") {
        #expect(outcome.error != nil, "\(what)")
        #expect(outcome.keptTheOld, "\(what)")
        #expect(outcome.warned, "\(what): the old sign-in is still the refused one")
        #expect(outcome.access == "old-access", "\(what)")
        #expect(outcome.reconnects == 0, "\(what)")
    }

    // MARK: - The account's own address

    @Test("The account's own address, in any letter case, signs in without a question, and the page opens with it",
          arguments: [false, true], [own, "Sam@Example.COM"])
    func sameAddress(outlook: Bool, answered: String) async throws {
        let result = try await Self.signInAgain(outlook: outlook) { _ in
            SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, answered))
        }
        #expect(result.error == nil)
        #expect(result.access == "new-access")
        #expect(result.reconnects == 1)
        #expect(result.asked.isEmpty)
        #expect(result.hints == [Self.own])
    }

    /// As after moving to another iPhone (#2481).
    @Test("An account without a stored sign-in gets the new one and keeps its emails and its draft", arguments: [false, true])
    func withoutAStoredSignIn(outlook: Bool) async throws {
        let result = try await Self.signInAgain(outlook: outlook, prepare: { db in
            let id = try #require(try Account.fetchOne(db)?.id)
            let folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: id)
            try folder.insert(db)
            try MessageHeader(
                messageId: "100", subject: "Here", from: "a@example.com", fromAddress: "a@example.com", to: Self.own, date: Date(),
                snippet: "", folderId: folder.id, accountId: id, folderPath: "INBOX", isInInbox: true).insert(db)
            try Draft(
                id: "left", accountId: id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]", subject: "Left", body: "Words", replyToId: nil,
                isForward: false, editHistoryJSON: nil, createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970).insert(db)
        }, withoutSignIn: true, left: { db in
            let accounts = try Account.fetchCount(db), emails = try MessageHeader.fetchCount(db)
            let words = try Draft.fetchOne(db, key: "left")?.body
            #expect(accounts == 1)
            #expect(emails == 1)
            #expect(words == "Words")
        }) { _ in SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.own)) }
        #expect(result.error == nil)
        #expect(result.access == "new-access")
        #expect(result.reconnects == 1)
        #expect(result.asked.isEmpty)
    }

    @Test("Without a stored sign-in another address is still asked about, and another account's is still refused",
          arguments: [false, true], [false, true])
    func anotherAddressWithoutAStoredSignIn(outlook: Bool, inTheApp: Bool) async throws {
        let second = Account(emailAddress: Self.other, displayName: "Alex", provider: outlook ? .outlook : .gmail)
        let result = try await Self.signInAgain(outlook: outlook, others: inTheApp ? [second] : [], withoutSignIn: true) { _ in
            SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other))
        }
        #expect(result.error as? ReauthenticationError == (inTheApp ? .differentAccount : .notConfirmed))
        #expect(result.asked == (inTheApp ? [] : [Self.other]))
        #expect(result.access == nil, "nothing is stored")
        #expect(result.warned)
        #expect(result.reconnects == 0)
    }

    /// The account is in the database before its first sign-in is saved (#2481).
    @Test("A request while a new account's first sign-in is being saved asks nobody to sign in again; when the saving failed, the next one does")
    @MainActor
    func firstSignInBeingSaved() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let request: @Sendable (String) async -> Bool = { id in
            let accessor = await AccountManager.shared.makeOAuthAccessor(accountId: id, email: Self.own) { _ in
                throw URLError(.notConnectedToInternet)
            }
            _ = try? await accessor(false)
            return await AccountManager.shared.authFailedAccounts.contains(id)
        }
        let seen = Mutex<(id: String, asked: Bool)?>(nil)
        let observer = NotificationCenter.default.addObserver(forName: .backgroundDataDidChange, object: nil, queue: nil) { _ in
            guard seen.withLock({ $0 == nil }),
                  let id = try? pool.read({ db in try Account.fetchOne(db)?.id }) else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let asked = await request(id)
                seen.withLock { $0 = (id, asked) }
                // The sign-in can't be saved over this, so the test never connects to Gmail.
                try? KeychainHelper.save(Data("damaged".utf8), for: ProviderCredentialStore.pointerPrefix + id)
                done.signal()
            }
            done.wait()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let server = SignInAgainServer(profile: SignInAgainServer.profile(outlook: false, Self.own))
        defer { server.http.close() }
        var tokens = OAuthTokens(accessToken: "new-access", refreshToken: "new-refresh", expiresAt: nil, idToken: nil)
        tokens.scope = Self.scopes.first { $0.1 }?.0
        var thrown: (any Error)?
        do {
            _ = try await AccountManager.shared.addGmailAccountWithTokens(tokens, service: server.service(outlook: false))
        } catch { thrown = error }
        #expect(thrown != nil, "control: the sign-in was not saved")
        let (id, asked) = try #require(seen.withLock { $0 })
        #expect(!asked)
        KeychainHelper.delete(key: ProviderCredentialStore.pointerPrefix + id)
        #expect(await request(id), "the account is there without a sign-in")
        await AccountManager.shared.clearAuthFailed(id)
    }

    @Test("An Outlook account is recognised by its mailbox address and by its sign-in name")
    func bothOutlookAddresses() async throws {
        // Also while its other address is an account of its own in the app.
        for others in [[], [Account(emailAddress: Self.other, displayName: "Alex", provider: .outlook)]] {
            for (mail, name) in [(Self.own, Self.other), (Self.other, Self.own)] {
                let result = try await Self.signInAgain(outlook: true, others: others) { _ in
                    SignInAgainServer(profile: .json(raw: #"{"mail":"\#(mail)","userPrincipalName":"\#(name)"}"#))
                }
                #expect(result.error == nil, "mail \(mail)")
                #expect(result.access == "new-access", "mail \(mail)")
                #expect(result.asked.isEmpty, "mail \(mail)")
            }
        }
    }

    @Test("A new sign-in takes the warning down, also when the reconnect after it fails", arguments: [false, true])
    func warningGoesWithTheOldSignIn(outlook: Bool) async throws {
        for failure in [nil, URLError(.timedOut)] {
            let result = try await Self.signInAgain(outlook: outlook, reconnectFailure: failure) { _ in
                SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.own))
            }
            #expect((result.error as? URLError)?.code == failure?.code)
            #expect(result.access == "new-access")
            #expect(result.reconnects == 1)
            #expect(!result.warned, "reconnect failed: \(failure != nil)")
        }
    }

    @Test("A sign-in that can't be saved leaves the old one and its warning")
    func failedInstall() async throws {
        let account = Account(emailAddress: Self.own, displayName: "Sam", provider: .gmail)
        let store = ProviderCredentialStore.shared
        defer { try? store.remove(accountId: account.id) }
        func tokens(_ access: String) -> OAuthTokens {
            OAuthTokens(accessToken: access, refreshToken: access + "-refresh", expiresAt: nil, idToken: nil)
        }
        try await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: tokens("old"))
        let old = try #require(store.activation(accountId: account.id))
        await AccountManager.shared.markAuthFailed(account.id)
        await #expect(throws: (any Error).self) {
            try await AccountManager.shared.installOAuthCredentials(
                accountId: account.id, tokens: tokens("new"), expectedGeneration: "another")
        }
        let warned = await AccountManager.shared.authFailedAccounts.contains(account.id)
        await AccountManager.shared.clearAuthFailed(account.id)
        #expect(warned)
        #expect(store.activation(accountId: account.id) == old)
        #expect(store.current(accountId: account.id)?.accessToken == "old")
    }

    // MARK: - The Gmail permission

    private static let modify = "https://www.googleapis.com/auth/gmail.modify"
    private static let send = "https://www.googleapis.com/auth/gmail.send"
    private static let calendar = "https://www.googleapis.com/auth/calendar"

    /// The permissions Google names for a sign-in, and whether an account with mail can use it.
    static let scopes: [(scope: String?, mail: Bool)] = [
        ([modify, send, calendar, "openid"].joined(separator: " "), true),
        ([calendar, modify].joined(separator: " "), true),
        // Without the calendar, as before.
        ([modify, send].joined(separator: " "), true),
        (modify, true),
        // None named: every one that was asked for (RFC 6749, section 5.1).
        (nil, true),
        ([send, calendar, "openid"].joined(separator: " "), false),
        (calendar, false),
        ("", false),
        (modify + ".extra", false),
        ("https://www.googleapis.com/auth/gmail.readonly", false),
        ("gmail.modify", false),
    ]

    @Test("Signing in again without the Gmail permission keeps the old sign-in and its warning, except for a calendar-only account",
          arguments: Array(scopes.indices), [false, true])
    func signInAgainNeedsTheGmailPermission(index: Int, calendarOnly: Bool) async throws {
        let (scope, mail) = Self.scopes[index]
        // The address is another one: the user must not be asked about a sign-in that can't be used.
        let result = try await Self.signInAgain(outlook: false, calendarOnly: calendarOnly, answer: { _ in true }) { _ in
            SignInAgainServer(scope: scope, profile: SignInAgainServer.profile(outlook: false, Self.other))
        }
        if mail || calendarOnly {
            #expect(result.error == nil)
            #expect(result.access == "new-access")
            #expect(result.asked == [Self.other])
            #expect(!result.warned)
        } else {
            Self.expectRefused(result, scope ?? "none named")
            #expect(result.error is GmailPermissionMissing)
            #expect(result.asked.isEmpty)
            #expect(!result.askedForTheAddress)
        }
    }

    /// What the app already has for the address that is added.
    enum Known: CaseIterable, Sendable { case nothing, mail, calendarOnly }

    @Test("Adding a Gmail account without the Gmail permission makes no account and changes none",
          arguments: Array(scopes.indices), Known.allCases)
    @MainActor
    func addingNeedsTheGmailPermission(index: Int, known: Known) async throws {
        let (scope, mail) = Self.scopes[index]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("add-gmail-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path)
        let database = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = database
            return old
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        var row = Account(emailAddress: Self.own, displayName: "Sam", provider: .gmail)
        row.calendarOnly = known == .calendarOnly
        let account = row
        let store = ProviderCredentialStore.shared
        defer { try? store.remove(accountId: account.id) }
        if known != .nothing {
            try await pool.write { db in try account.insert(db) }
            try await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
                accessToken: "old-access", refreshToken: "old-refresh", expiresAt: nil, idToken: nil))
        }
        let old = store.activation(accountId: account.id)
        // Google refuses to say whose sign-in it is, so a sign-in that passes the check ends there and
        // the test never connects to Gmail.
        let server = SignInAgainServer(profile: .json(raw: #"{"error":{"code":401}}"#, statusCode: 401))
        defer { server.http.close() }
        var tokens = OAuthTokens(accessToken: "new-access", refreshToken: "new-refresh", expiresAt: nil, idToken: nil)
        tokens.scope = scope
        var thrown: (any Error)?
        do {
            _ = try await AccountManager.shared.addGmailAccountWithTokens(tokens, service: server.service(outlook: false))
        } catch { thrown = error }
        #expect(thrown != nil)
        #expect((thrown is GmailPermissionMissing) == !mail)
        #expect(server.http.recordedCalls().isEmpty == !mail, "only a sign-in with the permission goes on")
        let rows = try await pool.read { db in try Account.fetchAll(db) }
        #expect(rows.map(\.id) == (known == .nothing ? [] : [account.id]))
        #expect(rows.allSatisfy { $0.calendarOnly == (known == .calendarOnly) })
        #expect(store.activation(accountId: account.id) == old)
    }

    @Test("Every place that stores a Google sign-in for mail checks the permission, and the screens say what to do")
    func gmailPermissionPlaces() throws {
        let sources = try DiagnosticPrintGateTests.appTargetSources().map { DiagnosticPrintGateTests.codeOnly($0.source) }
        func count(_ code: String) -> Int { sources.reduce(0) { $0 + $1.components(separatedBy: code).count - 1 } }
        #expect(count("authenticateGoogle(") == 5, "its declaration, adding (two ways), signing in again, and the calendar-only account")
        #expect(count("GmailPermissionMissing.check(tokens)") == 2, "adding, and signing in again")
        #expect(count("addGmailAccountWithTokens(") == 3, "its declaration and the two ways to add")
        #expect(count("installOAuthCredentials(") == 6, "a new caller has to decide whether it needs the check")
        let line = "TabMail can't get your mail without the Gmail permission. Sign in again with the Gmail box checked."
        #expect(AccountReauthAlert.oauthLine(for: GmailPermissionMissing(), address: Self.own) == line)
        #expect(GmailPermissionMissing().userFacingDescription == line)
        #expect(ConnectErrorClassifier.classify(GmailPermissionMissing()) == .showError(message: line))
    }

    // MARK: - Another address

    @Test("Another address is stored only after Same Mailbox, and the account keeps its own address",
          arguments: [false, true], [own, ""])
    func anotherAddressConfirmed(outlook: Bool, address: String) async throws {
        let result = try await Self.signInAgain(outlook: outlook, address: address, answer: { account in
            // Nothing is stored while the question is open.
            ProviderCredentialStore.shared.current(accountId: account.id)?.accessToken == "old-access"
        }) { _ in SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other)) }
        #expect(result.error == nil)
        #expect(result.asked == [Self.other])
        #expect(result.access == "new-access")
        #expect(result.reconnects == 1)
        #expect(result.stored == address)
    }

    @Test("Another address with Cancel keeps the old sign-in", arguments: [false, true], [own, ""])
    func anotherAddressCancelled(outlook: Bool, address: String) async throws {
        let result = try await Self.signInAgain(outlook: outlook, address: address) { _ in
            SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other))
        }
        Self.expectRefused(result)
        #expect(result.error as? ReauthenticationError == .notConfirmed)
        #expect(result.asked == [Self.other])
        #expect(result.stored == address)
    }

    @Test("The Outlook question names the mailbox address, or the sign-in name when there is none")
    func outlookQuestionNamesTheMailbox() async throws {
        let name = "sign-in@example.com"
        for (mail, expected) in [(Self.other, Self.other), ("", name)] {
            let result = try await Self.signInAgain(outlook: true) { _ in
                SignInAgainServer(profile: .json(raw: #"{"mail":"\#(mail)","userPrincipalName":"\#(name)"}"#))
            }
            #expect(result.asked == [expected])
        }
    }

    @Test("The address of another account in the app is refused without a question",
          arguments: [false, true], [own, ""])
    func addressOfAnotherAccountInTheApp(outlook: Bool, address: String) async throws {
        let second = Account(emailAddress: "Alex@Example.com", displayName: "Alex", provider: outlook ? .outlook : .gmail)
        let result = try await Self.signInAgain(outlook: outlook, address: address, others: [second], answer: { _ in true }) { _ in
            SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other))
        }
        Self.expectRefused(result)
        #expect(result.error as? ReauthenticationError == .differentAccount)
        #expect(result.asked.isEmpty)
    }

    @Test("An Outlook sign-in name of another account in the app is refused too")
    func signInNameOfAnotherAccountInTheApp() async throws {
        let second = Account(emailAddress: Self.other, displayName: "Alex", provider: .outlook)
        let result = try await Self.signInAgain(outlook: true, others: [second], answer: { _ in true }) { _ in
            SignInAgainServer(profile: .json(raw: #"{"mail":"new@example.com","userPrincipalName":"\#(Self.other)"}"#))
        }
        Self.expectRefused(result)
        #expect(result.error as? ReauthenticationError == .differentAccount)
        #expect(result.asked.isEmpty)
    }

    @Test("An account of another kind with that address does not count: the user is asked")
    func addressOfAnotherProvidersAccount() async throws {
        let second = Account(emailAddress: Self.other, displayName: "Alex", provider: .imap)
        let result = try await Self.signInAgain(outlook: false, others: [second], answer: { _ in true }) { _ in
            SignInAgainServer(profile: SignInAgainServer.profile(outlook: false, Self.other))
        }
        #expect(result.asked == [Self.other])
        #expect(result.access == "new-access")
    }

    @Test("An address the user just typed in Settings and that isn't saved yet: the stored one is this account's, not another's",
          arguments: [false, true])
    func addressEditNotSavedYet(outlook: Bool) async throws {
        // The screen has the new address, the database still the old one, and the user signs in with the old one.
        let result = try await Self.signInAgain(outlook: outlook, answer: { _ in true }, prepare: { db in
            try db.execute(sql: "UPDATE account SET emailAddress = ?", arguments: [Self.other])
        }) { _ in SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other)) }
        #expect(result.error == nil)
        #expect(result.asked == [Self.other])
        #expect(result.access == "new-access")
    }

    @Test("When the app's accounts can't be read, nothing is stored and nobody is asked", arguments: [false, true])
    func failedLookup(outlook: Bool) async throws {
        let result = try await Self.signInAgain(outlook: outlook, answer: { _ in true }, prepare: { db in
            try db.execute(sql: "ALTER TABLE account RENAME TO accountGone")
        }) { _ in SignInAgainServer(profile: SignInAgainServer.profile(outlook: outlook, Self.other)) }
        Self.expectRefused(result)
        #expect(result.asked.isEmpty)
    }

    // MARK: - No address

    /// Profile answers that name no address.
    static let unknown: [(what: String, outlook: Bool, answer: FakeHTTP.CannedResponse)] = [
        ("Google, no address", false, .json(raw: #"{"id":"1001"}"#)),
        ("Google, an empty address", false, .json(raw: #"{"email":"","id":"1001"}"#)),
        ("Google, refused", false, .json(raw: #"{"error":{"code":401}}"#, statusCode: 401)),
        ("Outlook, no address", true, .json(raw: #"{"displayName":"Sam"}"#)),
        ("Outlook, empty addresses", true, .json(raw: #"{"mail":"","userPrincipalName":""}"#)),
        ("Outlook, refused", true, .json(raw: #"{"error":{"code":"InvalidAuthenticationToken"}}"#, statusCode: 401)),
        ("Outlook, refused with the right address", true, .json(raw: #"{"mail":"sam@example.com"}"#, statusCode: 503)),
    ]

    @Test("Without an address from the provider nothing is stored and nobody is asked, also for an account stored without one",
          arguments: Array(unknown.indices), [own, ""])
    func unknownAddress(index: Int, address: String) async throws {
        let (what, outlook, answer) = Self.unknown[index]
        let result = try await Self.signInAgain(outlook: outlook, address: address, answer: { _ in true }) { _ in
            SignInAgainServer(profile: answer)
        }
        Self.expectRefused(result, what)
        #expect(result.asked.isEmpty, "\(what)")
        #expect(result.error as? ReauthenticationError == nil, "\(what): it isn't known to be another account")
    }

    @Test("Adding an account needs an address: a profile without one never returns an empty address")
    @MainActor
    func noAccountWithoutAnAddress() async throws {
        for answer in Self.unknown {
            let server = SignInAgainServer(profile: answer.answer)
            defer { server.http.close() }
            let service = server.service(outlook: answer.outlook)
            let email = answer.outlook
                ? (try? await service.fetchMicrosoftUserInfo(accessToken: "new-access").email)
                : (try? await service.fetchGoogleUserInfo(accessToken: "new-access").email)
            #expect(email == nil, "\(answer.what)")
        }
    }

    // MARK: - Something else happens meanwhile

    /// What the sign-in waits for when the account changes: the provider's answer, or the user's.
    enum Moment: CaseIterable, Sendable { case address, question }

    private static func whileWaiting(
        _ moment: Moment, outlook: Bool, _ change: @escaping @Sendable (Account) async -> Void
    ) async throws -> Outcome {
        try await signInAgain(outlook: outlook, answer: { account in
            if moment == .question { await change(account) }
            return true
        }, server: { account in
            SignInAgainServer(
                profile: SignInAgainServer.profile(outlook: outlook, moment == .question ? other : own),
                whileAsked: { if moment == .address { await change(account) } })
        })
    }

    @Test("An account removed during the address request or the question gets no sign-in",
          arguments: [false, true], Moment.allCases)
    func removedMeanwhile(outlook: Bool, moment: Moment) async throws {
        let result = try await Self.whileWaiting(moment, outlook: outlook) { account in
            await AccountManager.shared.disconnectAccount(account, deletingCredentials: [])
        }
        #expect(result.error != nil)
        #expect(result.access == nil)
        #expect(result.reconnects == 0)
        #expect(result.asked.count == (moment == .question ? 1 : 0))
    }

    @Test("A newer sign-in finished during the address request or the question stays",
          arguments: [false, true], Moment.allCases)
    func newerSignInMeanwhile(outlook: Bool, moment: Moment) async throws {
        let result = try await Self.whileWaiting(moment, outlook: outlook) { account in
            try? await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
                accessToken: "newer-access", refreshToken: "newer-refresh", expiresAt: nil, idToken: nil))
        }
        #expect(result.error != nil)
        #expect(result.access == "newer-access")
        #expect(result.reconnects == 0)
    }

    // MARK: - The question on the screen

    /// Waits for `condition`, which another task on the main actor makes true.
    @MainActor
    private static func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    @Test("The question shows both addresses, and only Same Mailbox is a yes")
    @MainActor
    func questionAnswers() async {
        let question = SameAccountQuestion()
        question.signInStarted()
        for isSame in [true, false] {
            let answer = Task { await question.ask(account: Self.own, signedInAs: Self.other) }
            await Self.until { question.shown != nil }
            #expect(question.shown == "This account is sam@example.com, but you signed in as alex@example.com. "
                    + "Continue only if both are the same mailbox.")
            question.answer(isSame)
            #expect(await answer.value == isSame)
            #expect(question.shown == nil)
        }
        #expect(SameAccountQuestion.text(account: "", signedInAs: Self.other)
                == "You signed in as alex@example.com. Continue only if that is this account's mailbox.")
    }

    @Test("Leaving the screen is a no, and a screen that is gone is never asked")
    @MainActor
    func questionWithoutAScreen() async {
        let question = SameAccountQuestion()
        #expect(await question.ask(account: Self.own, signedInAs: Self.other) == false)
        question.signInStarted()
        let open = Task { await question.ask(account: Self.own, signedInAs: Self.other) }
        await Self.until { question.shown != nil }
        question.screenClosed()
        #expect(await open.value == false)
        #expect(question.shown == nil)
        #expect(await question.ask(account: Self.own, signedInAs: Self.other) == false)
        #expect(question.shown == nil)
    }

    /// A screen that can show the question, as the two in Settings do.
    private struct Screen: View {
        let question: SameAccountQuestion
        let appeared: () -> Void
        var body: some View { Text("Settings").onAppear(perform: appeared).asks(question) }
    }

    /// The question's alert in `controller`, once it is up.
    @MainActor
    private static func alert(in controller: UIViewController) async throws -> UIAlertController {
        for _ in 0..<50 where !(controller.presentedViewController is UIAlertController) {
            try await Task.sleep(for: .milliseconds(100))
        }
        return try #require(controller.presentedViewController as? UIAlertController, "the question shows")
    }

    /// Presses `title` as the user does (`ChatAISummariesNoticeHostedTests.pressOK`).
    @MainActor
    static func press(_ title: String, on alert: UIAlertController, then done: @escaping () -> Void = {}) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try #require(alert.actions.first { $0.title == title })
        try #require(action.responds(to: NSSelectorFromString("handler")))
        let block = try #require(action.value(forKey: "handler") as AnyObject?)
        let handler = unsafeBitCast(block, to: Handler.self)
        alert.dismiss(animated: false) {
            handler(action)
            done()
        }
    }

    /// `body` with a screen that shows and on which a sign-in was started. Each question gets its own: one asked in the
    /// moment another is answered isn't shown, as the screen never sees that the first has ended. In the app a whole
    /// sign-in lies between two questions.
    @MainActor
    private static func withScreen(
        _ body: @MainActor (SameAccountQuestion, UIHostingController<AnyView>) async throws -> Void
    ) async throws {
        let question = SameAccountQuestion()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        var isUp = false
        let controller = UIHostingController(rootView: AnyView(Screen(question: question) { isUp = true }))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        for _ in 0..<50 where !isUp { try await Task.sleep(for: .milliseconds(100)) }
        try #require(isUp, "control: the screen shows")
        question.signInStarted()
        try await body(question, controller)
    }

    @Test("On the screen: Cancel is the default and a no, Same Mailbox is a yes",
          arguments: [("Cancel", false), ("Same Mailbox", true)])
    @MainActor
    func questionOnTheScreen(title: String, isSame: Bool) async throws {
        try await Self.withScreen { question, controller in
            let answer = Task { await question.ask(account: Self.own, signedInAs: Self.other) }
            let alert = try await Self.alert(in: controller)
            #expect(alert.title == "Is this the same account?")
            #expect(alert.message == SameAccountQuestion.text(account: Self.own, signedInAs: Self.other))
            #expect(alert.actions.compactMap(\.title).sorted() == ["Cancel", "Same Mailbox"])
            #expect(alert.preferredAction?.title == "Cancel")
            try Self.press(title, on: alert)
            #expect(await answer.value == isSame)
        }
    }

    @Test("Leaving the screen while it asks is a no")
    @MainActor
    func leavingTheAskingScreen() async throws {
        try await Self.withScreen { question, controller in
            let open = Task { await question.ask(account: Self.own, signedInAs: Self.other) }
            _ = try await Self.alert(in: controller)
            controller.rootView = AnyView(Text("Another screen"))
            for _ in 0..<50 where question.shown != nil { try await Task.sleep(for: .milliseconds(100)) }
            #expect(question.shown == nil, "leaving the screen ends the question")
            question.answer(true)
            #expect(await open.value == false)
        }
    }

    /// The app's own sign-in opens a browser, so nothing here can start it from a button. This reads the code between
    /// the two buttons and the check: every way to sign in again asks through the question of the screen it is on.
    @Test("Both screens show the question, and every sign-in from them asks it")
    func everySignInAsks() throws {
        let sources = try DiagnosticPrintGateTests.appTargetSources().map { DiagnosticPrintGateTests.codeOnly($0.source) }
        func count(_ code: String) -> Int { sources.reduce(0) { $0 + $1.components(separatedBy: code).count - 1 } }
        // One way in, which hands the question on for both providers.
        #expect(count("reauthenticateGmail(") == 2, "its declaration and one call")
        #expect(count("reauthenticateMicrosoft(") == 2, "its declaration and one call")
        #expect(count("case .gmail: try await reauthenticateGmail(for: account, isSameMailbox: isSameMailbox)") == 1)
        #expect(count("case .outlook: try await reauthenticateMicrosoft(for: account, isSameMailbox: isSameMailbox)") == 1)
        #expect(count(".reauthenticateOAuth(") == 2, "the two screens")
        // The calendar settings (`grantAccessAsks` covers the rest).
        #expect(count("= { @MainActor in try await AccountManager.shared.reauthenticateOAuth(for: $0, isSameMailbox: $1) }") == 1)
        #expect(count(".asks(model.sameAccount)") == 1)
        #expect(count("get: { model.reauthError != nil }") == 1)
        // The account's page.
        #expect(count(".asks(sameAccount)") == 1)
        let page = try #require(sources.first { $0.contains("struct AccountDetailView: View") })
        let start = try #require(page.range(of: "private func reauthenticateOAuth() {"))
        let body = page[start.upperBound...].prefix(600)
        let screen = try #require(body.range(of: "sameAccount.signInStarted()"))
        let signIn = try #require(body.range(of: "manager.reauthenticateOAuth(for: account) { [sameAccount, address = account.emailAddress] in"))
        #expect(screen.lowerBound < signIn.lowerBound)
        #expect(body[signIn.upperBound...].drop { $0.isWhitespace }
            .hasPrefix("await sameAccount.ask(account: address, signedInAs: $0)"))
        // Both ways to sign in again on that page: they sync after it, and show a failed sign-in.
        for (function, steps) in [
            ("private func updatePassword(_ password: String, for promptAccount: Account) {", [
                "signIn: { try await manager.updatePassword(password, for: promptAccount) }",
                "sync: { try await manager.syncAccount(promptAccount) }",
                "failed: { AccountReauthAlert.passwordUpdateLine(for: $0, host: promptAccount.imapHost ?? \"\") }",
                ") { reauthError = line }",
            ]),
            ("private func reauthenticateOAuth() {", [
                "sync: { try await manager.syncAccount(account) }",
                "failed: { AccountReauthAlert.oauthLine(for: $0, address: account.emailAddress) }",
                ") { reauthError = line }",
            ]),
        ] {
            var rest = page[try #require(page.range(of: function)).upperBound...]
            for step in steps {
                let found = try #require(rest.prefix(900).range(of: step), "\(function) \(step)")
                rest = rest[found.upperBound...]
            }
        }
    }

    @Test("Settings names the account to sign in with, never the other one, and says nothing after Cancel")
    func settingsLine() {
        #expect(AccountReauthAlert.oauthLine(for: ReauthenticationError.differentAccount, address: Self.own)
                == "You signed in with a different account. Please sign in with sam@example.com.")
        #expect(AccountReauthAlert.oauthLine(for: ReauthenticationError.differentAccount, address: "")
                == "You signed in with a different account. Please try again.")
        #expect(AccountReauthAlert.oauthLine(for: OAuthError.noAddress, address: Self.own) == AccountReauthAlert.oauthLine)
        #expect(AccountReauthAlert.oauthLine(for: ReauthenticationError.notConfirmed, address: Self.own) == nil)
    }

    private static let cancelled = NSError(domain: ConnectErrorClassifier.asWebAuthSessionDomain,
                                           code: ConnectErrorClassifier.asWebAuthCanceledLoginCode)

    @Test("Settings says nothing when the user closed the sign-in page")
    func settingsAfterClosingThePage() {
        #expect(AccountReauthAlert.oauthLine(for: Self.cancelled, address: Self.own) == nil)
        #expect(AccountReauthAlert.oauthLine(for: CancellationError(), address: Self.own) == nil)
    }

    @Test("Only a failed sign-in is shown as one: the sync after it runs, and its failure isn't")
    @MainActor
    func syncAfterTheSignIn() async {
        for (signInFails, syncFails) in [(false, false), (false, true), (true, false)] {
            var steps: [String] = []
            let line = await AccountReauthAlert.line(
                signIn: {
                    steps.append("sign-in")
                    if signInFails { throw OAuthError.noAddress }
                },
                sync: {
                    steps.append("sync")
                    if syncFails { throw ProviderError.authenticationFailed }
                },
                failed: { AccountReauthAlert.oauthLine(for: $0, address: Self.own) })
            #expect(line == (signInFails ? AccountReauthAlert.oauthLine : nil), "sync fails: \(syncFails)")
            #expect(steps == (signInFails ? ["sign-in"] : ["sign-in", "sync"]))
        }
    }

    // MARK: - Grant Access in the calendar settings

    @MainActor
    static func picker(loads: @escaping @Sendable () -> Void = {}) -> CalendarPickerModel {
        CalendarPickerModel(defaults: UserDefaults(suiteName: "grant-access-\(UUID().uuidString)")!) {
            loads()
            return []
        }
    }

    @Test("Grant Access shows why it failed, stays silent when the user cancelled, and loads again when it worked")
    @MainActor
    func grantAccess() async {
        let loads = Mutex(0)
        let model = Self.picker { loads.withLock { $0 += 1 } }
        let account = Account(emailAddress: Self.own, displayName: "Sam", provider: .gmail)
        let cases: [(any Error, String?)] = [
            (ReauthenticationError.differentAccount, AccountReauthAlert.differentAccountLine(address: Self.own)),
            (OAuthError.noAddress, AccountReauthAlert.oauthLine),
            (GmailPermissionMissing(), GmailPermissionMissing.line),
            (ReauthenticationError.notConfirmed, nil),
            (Self.cancelled, nil),
        ]
        for (error, line) in cases {
            model.reauthError = nil
            await model.grantCalendarAccess(account: account) { _, _ in
                #expect(model.reauthingAccountId == account.id)
                throw error
            }
            #expect(model.reauthError == line, "\(error)")
            #expect(model.reauthingAccountId == nil, "\(error)")
        }
        #expect(loads.withLock { $0 } == 0)

        await model.grantCalendarAccess(account: account) { _, _ in }
        #expect(model.reauthError == nil)
        #expect(loads.withLock { $0 } == 1)
    }

    @Test("Grant Access asks on its own screen, and leaving it is a no")
    @MainActor
    func grantAccessAsks() async {
        let model = Self.picker()
        let account = Account(emailAddress: Self.own, displayName: "Sam", provider: .gmail)
        for isSame in [true, false] {
            let answers = Mutex<[Bool]>([])
            let grant = Task {
                await model.grantCalendarAccess(account: account) { _, isSameMailbox in
                    let answer = await isSameMailbox(Self.other)
                    answers.withLock { $0.append(answer) }
                }
            }
            await Self.until { model.sameAccount.shown != nil }
            #expect(model.sameAccount.shown == SameAccountQuestion.text(account: Self.own, signedInAs: Self.other))
            if isSame { model.sameAccount.answer(true) } else { model.sameAccount.screenClosed() }
            await grant.value
            #expect(answers.withLock { $0 } == [isSame])
        }
    }
}
