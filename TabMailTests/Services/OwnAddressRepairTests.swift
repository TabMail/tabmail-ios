/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An account of Google or Microsoft stored under another address than the mailbox's own (#2203).
@Suite("The mailbox's own address is put back at a connect", .serialized, .processGlobalState, .timeLimit(.minutes(3)))
@MainActor
struct OwnAddressRepairTests {
    private nonisolated static let own = "sam@example.com"
    private nonisolated static let typed = "alias@example.com"

    /// What the provider and the sign-in function answer, by request.
    private struct Answers: Sendable {
        /// Gmail's profile, and Google's user info.
        var google: (profile: String, userInfo: String)
        /// Microsoft's one profile, read by both.
        var microsoft: String

        static func address(_ address: String) -> Answers {
            Answers(google: (#"{"emailAddress":"\#(address)","historyId":"1"}"#, #"{"email":"\#(address)","id":"1001"}"#),
                    microsoft: #"{"mail":"\#(address)","displayName":"Sam"}"#)
        }
    }

    private struct Outcome {
        /// The account's address afterwards.
        var stored: String?
        /// Every other account's.
        var others: [String]
        /// The addresses push was registered under.
        var registered: [String]
        /// How often the sign-in function was asked.
        var asked: Int
        var updates: Int
        /// Every update came in the transaction that read all accounts just before.
        var checkedInTheWrite: Bool
        /// The screens were told to read the accounts again once the new address was stored.
        var screensTold: Bool
        /// An email from the mailbox's own address counts as the user's own.
        var ownCounts: Bool
    }

    /// Connects an account stored under `address` and puts its own address back. `meanwhile` runs while the
    /// provider is asked for the address, `between` before each connect but the first. `firstAskFails`: the
    /// provider refuses the first question.
    private func connect(
        outlook: Bool, address: String = typed, answers: Answers = .address(own), others: [Account] = [],
        connects: Bool = true, times: Int = 1, signedIn: Bool = true, firstAskFails: Bool = false,
        meanwhile: @escaping @Sendable (Account, DatabasePool) async -> Void = { _, _ in },
        between: @escaping @Sendable (Account, FakeHTTP.Scenario) async throws -> Void = { _, _ in }
    ) async throws -> Outcome {
        let account = Account(emailAddress: address, displayName: "Sam", provider: outlook ? .outlook : .gmail)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("own-address-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let updates = Mutex((count: 0, unchecked: 0))
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // Whether this connection has read all accounts since its transaction began.
            let hasRead = Mutex(false)
            db.trace { event in
                let sql = "\(event)"
                if sql.contains("BEGIN") { hasRead.withLock { $0 = false } }
                if sql.contains("SELECT * FROM \"account\""), !sql.contains("WHERE") { hasRead.withLock { $0 = true } }
                guard sql.contains("UPDATE account SET emailAddress") else { return }
                let checked = hasRead.withLock { $0 }
                updates.withLock { $0.count += 1; $0.unchecked += checked ? 0 : 1 }
            }
        }
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let database = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = database
            return old
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        try await pool.write { db in
            try account.insert(db)
            for other in others { try other.insert(db) }
        }
        let mirrored = SharedNSEData.suite.string(forKey: SharedNSEData.accountMapKey)
        defer { SharedNSEData.suite.set(mirrored, forKey: SharedNSEData.accountMapKey) }
        // The app has already asked once who the user is, so the answer is in memory.
        EmailFilter.invalidateUserEmailCache()
        defer { EmailFilter.invalidateUserEmailCache() }
        #expect(EmailFilter.isSelfSent(address), "control: the stored address counts as the user's")
        let screensTold = Mutex(false)
        let observer = NotificationCenter.default.addObserver(forName: .backgroundDataDidChange, object: nil, queue: nil) { _ in
            let stored = try? pool.read { db in try Account.fetchOne(db, key: account.id)?.emailAddress }
            if stored == Self.own, address != Self.own { screensTold.withLock { $0 = true } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let store = ProviderCredentialStore.shared
        defer { try? store.remove(accountId: account.id) }
        try await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
            accessToken: "old-access", refreshToken: "old-refresh", expiresAt: nil, idToken: nil))

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let asked = Mutex(0)
        http.register(path: "token", method: "POST", response: .json(
            raw: #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#))
        http.register(path: "/gmail/v1/users/me/profile", method: "GET", response: .json(raw: answers.google.profile))
        for path in ["/oauth2/v2/userinfo", "/v1.0/me"] {
            http.register(path: path, method: "GET") { request in
                // The provider's own connect sends "connect-access"; the sign-in function the refreshed token.
                guard request.header("Authorization") == "Bearer new-access" else { return .json(raw: answers.microsoft) }
                let count = asked.withLock { $0 += 1; return $0 }
                if firstAskFails, count == 1 { return .json(raw: "{}", statusCode: 503) }
                return .parked {
                    let done = DispatchSemaphore(value: 0)
                    Task { await meanwhile(account, pool); done.signal() }
                    done.wait()
                    return .json(raw: outlook ? answers.microsoft : answers.google.userInfo)
                }
            }
        }
        let provider: any EmailProvider = outlook
            ? ExchangeProvider(userEmail: address, accessToken: { _ in "connect-access" }, session: http.session)
            : GmailProvider(userEmail: address, accessToken: { _ in "connect-access" }, session: http.session)
        let registered = Mutex<[(address: String, mapped: String?)]>([])
        let run: @MainActor @Sendable () async throws -> Void = {
            if signedIn { try SignedInUserForTesting.signIn("own-address-user", token: "session") }
            await AccountManager.shared.setOAuthServiceForTesting(OAuthService(tokenSession: http.session))
            for time in 0..<times {
                if time > 0 { try await between(account, http) }
                if connects { try await provider.connect() }
                await AccountManager.shared.storeOwnAddress(of: account, connected: provider) { stored in
                    let json = SharedNSEData.suite.string(forKey: SharedNSEData.accountMapKey) ?? "{}"
                    let map = (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
                    registered.withLock { $0.append((stored.emailAddress, map[stored.emailAddress])) }
                }
            }
            await AccountManager.shared.setOAuthServiceForTesting(nil)
        }
        try await SignedInUserForTesting.withNobody(run)
        let after = try await pool.read { db in try Account.fetchAll(db) }
        let notes = registered.withLock { $0 }
        #expect(notes.allSatisfy { $0.mapped == account.id }, "the extension knows the account by then")
        return Outcome(
            stored: after.first { $0.id == account.id }?.emailAddress,
            others: after.filter { $0.id != account.id }.map(\.emailAddress),
            registered: notes.map(\.address),
            asked: asked.withLock { $0 }, updates: updates.withLock { $0.count },
            checkedInTheWrite: updates.withLock { $0.unchecked == 0 },
            screensTold: screensTold.withLock { $0 }, ownCounts: EmailFilter.isSelfSent(Self.own))
    }

    @Test("An account stored under another address gets the mailbox's own, and push is registered under it",
          arguments: [false, true])
    func putsTheOwnAddressBack(outlook: Bool) async throws {
        let outcome = try await connect(outlook: outlook)
        #expect(outcome.stored == Self.own)
        #expect(outcome.registered == [Self.own])
        #expect(outcome.asked == 1)
        #expect(outcome.updates == 1)
        #expect(outcome.checkedInTheWrite, "two accounts of one mailbox can connect side by side")
        #expect(outcome.screensTold)
        #expect(outcome.ownCounts, "without a restart")
    }

    /// Mail sync starts from `liveProviderConnected`, so nothing here may come before it or hold it up.
    @Test("A connect hands its provider on first, and does not wait for the address")
    func connectDoesNotWait() throws {
        let code = try DiagnosticPrintGateTests.appTargetSources().map { DiagnosticPrintGateTests.codeOnly($0.source) }
        #expect(code.reduce(0) { $0 + $1.components(separatedBy: "storeOwnAddress(of:").count - 1 } == 1, "one caller")
        let caller = try #require(code.first { $0.contains("storeOwnAddress(of:") })
        let call = try #require(caller.range(of: "Task { await storeOwnAddress(of: account, connected: provider) }"))
        #expect(caller[..<call.lowerBound].reversed().drop { $0.isWhitespace }
            .starts(with: "liveProviderConnected(account)".reversed()))
    }

    /// The other tests note the registration instead of sending it.
    @Test("In the app, push is registered under the stored address by the app's own registration")
    func registersPushItself() throws {
        let code = try DiagnosticPrintGateTests.appTargetSources().map { DiagnosticPrintGateTests.codeOnly($0.source) }
        let file = try #require(code.first { $0.contains("func storeOwnAddress(") })
        let words = file.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(words.contains(
            "register: @Sendable (Account) async -> Void = { await PushNotificationService.shared.subscribeAccount($0) }"))
        #expect(words.contains("await register(stored)"))
    }

    @Test("An address that differs only in letter case, or not at all, costs no request and no write",
          arguments: [false, true], [own, "Sam@Example.COM"])
    func sameAddressStays(outlook: Bool, stored: String) async throws {
        let outcome = try await connect(outlook: outlook, address: stored)
        #expect(outcome.stored == stored)
        #expect(outcome.asked == 0)
        #expect(outcome.updates == 0)
        #expect(outcome.registered.isEmpty)
    }

    private nonisolated static let twoNames =
        #"{"mail":"sam@example.com","userPrincipalName":"sam@tenant.example.com","displayName":"Sam"}"#

    @Test("A Microsoft account stored under either of its two addresses keeps it", arguments: [own, "sam@tenant.example.com"])
    func eitherMicrosoftAddressStays(stored: String) async throws {
        var answers = Answers.address(Self.own)
        answers.microsoft = Self.twoNames
        let outcome = try await connect(outlook: true, address: stored, answers: answers)
        #expect(outcome.stored == stored)
        #expect(outcome.updates == 0)
    }

    @Test("A Microsoft account with two addresses gets the one that adding it would store")
    func microsoftTakesTheMailboxesAddress() async throws {
        var answers = Answers.address(Self.own)
        answers.microsoft = Self.twoNames
        #expect(try await connect(outlook: true, answers: answers).stored == Self.own)
    }

    @Test("A Google account goes by the address of the sign-in, not by the profile's other name for the mailbox")
    func googleGoesByTheSignIn() async throws {
        var answers = Answers.address(Self.own)
        answers.google.profile = #"{"emailAddress":"sam@mail.example.com","historyId":"1"}"#
        let kept = try await connect(outlook: false, address: Self.own, answers: answers)
        #expect(kept.stored == Self.own)
        #expect(kept.updates == 0)
        #expect(try await connect(outlook: false, answers: answers).stored == Self.own)
    }

    @Test("A mailbox with two names for good is asked about once, however often it connects")
    func twoNamesAskOnce() async throws {
        var answers = Answers.address(Self.own)
        answers.google.profile = #"{"emailAddress":"sam@mail.example.com","historyId":"1"}"#
        let outcome = try await connect(outlook: false, address: Self.own, answers: answers, times: 3)
        #expect(outcome.asked == 1)
        #expect(outcome.stored == Self.own)
    }

    @Test("After a question that failed, the same difference is asked about again only once the account is signed in again",
          arguments: [false, true], [false, true])
    func asksAgainAfterANewSignIn(outlook: Bool, signsInAgain: Bool) async throws {
        let outcome = try await connect(outlook: outlook, times: 2, firstAskFails: true, between: { account, _ in
            guard signsInAgain else { return }
            try await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
                accessToken: "second-access", refreshToken: "second-refresh", expiresAt: nil, idToken: nil))
        })
        #expect(outcome.asked == (signsInAgain ? 2 : 1))
        #expect(outcome.stored == (signsInAgain ? Self.own : Self.typed))
        #expect(outcome.registered == (signsInAgain ? [Self.own] : []))
    }

    @Test("Another difference is asked about again")
    func anotherDifferenceIsAskedAbout() async throws {
        var answers = Answers.address(Self.own)
        answers.google.profile = #"{"emailAddress":"sam@mail.example.com","historyId":"1"}"#
        let outcome = try await connect(outlook: false, address: Self.own, answers: answers, times: 2, between: { _, http in
            // The longer path wins over the first answer's.
            http.register(path: "googleapis.com/gmail/v1/users/me/profile", method: "GET",
                          response: .json(raw: #"{"emailAddress":"sam@post.example.com","historyId":"1"}"#))
        })
        #expect(outcome.asked == 2)
        #expect(outcome.stored == Self.own)
    }

    @Test("A profile without an address changes nothing", arguments: [false, true], ["", "{}"])
    func noAddressChangesNothing(outlook: Bool, empty: String) async throws {
        var answers = Answers.address("")
        if !empty.isEmpty { answers = Answers(google: (empty, empty), microsoft: empty) }
        let outcome = try await connect(outlook: outlook, answers: answers)
        #expect(outcome.stored == Self.typed)
        #expect(outcome.asked == 0)
    }

    @Test("A sign-in function that names no address changes nothing")
    func signInWithoutAddressChangesNothing() async throws {
        var answers = Answers.address(Self.own)
        answers.google.userInfo = "{}"
        let outcome = try await connect(outlook: false, answers: answers)
        #expect(outcome.stored == Self.typed)
        #expect(outcome.registered.isEmpty)
    }

    @Test("Before a connect nothing is known, and nothing changes", arguments: [false, true])
    func nothingWithoutAConnect(outlook: Bool) async throws {
        let outcome = try await connect(outlook: outlook, connects: false)
        #expect(outcome.stored == Self.typed)
        #expect(outcome.asked == 0)
    }

    @Test("An address another account in the app has, of any provider and in any letter case, is not taken",
          arguments: [false, true], [AccountProvider.gmail, .outlook, .imap])
    func takenAddressStays(outlook: Bool, provider: AccountProvider) async throws {
        let other = Account(emailAddress: "SAM@example.com", displayName: "Other", provider: provider)
        let outcome = try await connect(outlook: outlook, others: [other])
        #expect(outcome.stored == Self.typed)
        #expect(outcome.others == ["SAM@example.com"])
        #expect(outcome.registered.isEmpty)
    }

    /// What happens to the account while the provider is asked.
    enum Meanwhile: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case removed, edited, signedInAgain, signedOut, addressTaken
        var testDescription: String { rawValue }
    }

    @Test("Nothing is written for an account that changed while the provider was asked",
          arguments: [false, true], Meanwhile.allCases)
    func changedMeanwhile(outlook: Bool, change: Meanwhile) async throws {
        let outcome = try await connect(outlook: outlook) { account, pool in
            switch change {
            case .removed: _ = try? await pool.write { db in try Account.deleteOne(db, key: account.id) }
            case .edited:
                try? await pool.write { db in
                    try db.execute(sql: "UPDATE account SET emailAddress = 'edited@example.com' WHERE id = ?", arguments: [account.id])
                }
            case .signedInAgain:
                try? await AccountManager.shared.installOAuthCredentials(accountId: account.id, tokens: OAuthTokens(
                    accessToken: "third-access", refreshToken: "third-refresh", expiresAt: nil, idToken: nil))
            case .signedOut:
                _ = await MainActor.run { TabMailAuthService.completeSession(mode: .deactivate, notify: false) }
            case .addressTaken:
                try? await pool.write { db in
                    try Account(emailAddress: Self.own, displayName: "Other", provider: .imap).insert(db)
                }
            }
        }
        switch change {
        case .removed: #expect(outcome.stored == nil)
        case .edited: #expect(outcome.stored == "edited@example.com")
        case .signedInAgain, .signedOut, .addressTaken: #expect(outcome.stored == Self.typed)
        }
        #expect(outcome.asked == 1, "control: the change came while the provider was asked")
        #expect(outcome.registered.isEmpty)
    }

    @Test("With nobody signed in to TabMail nothing is asked or written")
    func nothingSignedOut() async throws {
        let outcome = try await connect(outlook: false, signedIn: false)
        #expect(outcome.stored == Self.typed)
        #expect(outcome.asked == 0)
    }

    @Test("A provider without a profile names no address")
    func noProfileNoAddress() async {
        let provider = DemoProvider(accountId: "demo")
        #expect(await provider.ownAddresses().isEmpty)
    }
}
