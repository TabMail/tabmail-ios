/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import AuthenticationServices
import Foundation
import Synchronization
import Testing
@testable import TabMail

/// Fixtures shaped like the app's access token: a header, a base64url payload with no padding, a signature.
private enum RevokedCheckTokens {
    static let header = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"

    static func token(_ claims: [String: Any]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let payload = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(header).\(payload).test-signature"
    }

    /// GoTrue's `amr` shape: one object per method, `{"method": …, "timestamp": …}`.
    static func amr(_ methods: [String]) -> [[String: Any]] {
        methods.map { ["method": $0, "timestamp": Int(Date.now.timeIntervalSince1970)] }
    }

    /// The claims of a session: `user_metadata` carries the latest provider sign-in's issuer and subject.
    static func claims(iss: String?, sub: String?, amr methods: [String]) -> [String: Any] {
        var metadata: [String: Any] = ["email": "person@example.com"]
        if let iss { metadata["iss"] = iss }
        if let sub { metadata["sub"] = sub }
        return ["sub": "user-1", "user_metadata": metadata, "amr": amr(methods)]
    }

    static func appleSession(sub: String, iss: String = "https://appleid.apple.com") throws -> String {
        try token(claims(iss: iss, sub: sub, amr: ["oauth"]))
    }
}

@Suite("Sign in with Apple revoked: the Apple user id in the access token")
struct AppleUserIDClaimTests {
    @Test("Each Apple issuer with an oauth sign-in gives user_metadata.sub", arguments: [
        "https://appleid.apple.com", "https://account.apple.com",
    ])
    func appleIssuers(iss: String) throws {
        let token = try RevokedCheckTokens.appleSession(sub: "001234.apple-subject.0001", iss: iss)
        #expect(AppleIDSignIn.appleUserID(accessToken: token) == "001234.apple-subject.0001")
    }

    @Test("oauth beside other methods still counts; the method is read from each amr object")
    func oauthAmongMethods() throws {
        let token = try RevokedCheckTokens.token(
            RevokedCheckTokens.claims(iss: "https://appleid.apple.com", sub: "apple-sub", amr: ["otp", "oauth"]))
        #expect(AppleIDSignIn.appleUserID(accessToken: token) == "apple-sub")
    }

    @Test("Another issuer, no issuer, an email-code session, no amr, or amr not in GoTrue's shape gives nil")
    func notAnAppleSession() throws {
        let apple = "https://appleid.apple.com"
        var noAmr = RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: [])
        noAmr["amr"] = nil
        var amrStrings = RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: [])
        amrStrings["amr"] = ["oauth"]
        var amrWrongKey = RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: [])
        amrWrongKey["amr"] = [["provider": "oauth"]]
        let cases: [[String: Any]] = [
            RevokedCheckTokens.claims(iss: "https://accounts.google.com", sub: "google-sub", amr: ["oauth"]),
            RevokedCheckTokens.claims(iss: "https://appleid.apple.com.example.com", sub: "apple-sub", amr: ["oauth"]),
            RevokedCheckTokens.claims(iss: nil, sub: "apple-sub", amr: ["oauth"]),
            RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: ["otp"]),
            RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: ["password"]),
            RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: []),
            noAmr, amrStrings, amrWrongKey,
        ]
        for claims in cases {
            let token = try RevokedCheckTokens.token(claims)
            #expect(AppleIDSignIn.appleUserID(accessToken: token) == nil, "\(claims)")
        }
    }

    @Test("No user_metadata, no sub, an empty sub, or a sub that is not text gives nil")
    func noSubject() throws {
        let apple = "https://appleid.apple.com"
        var noMetadata = RevokedCheckTokens.claims(iss: apple, sub: "apple-sub", amr: ["oauth"])
        noMetadata["user_metadata"] = nil
        var numericSub = RevokedCheckTokens.claims(iss: apple, sub: nil, amr: ["oauth"])
        numericSub["user_metadata"] = ["iss": apple, "sub": 42]
        let cases: [[String: Any]] = [
            noMetadata,
            RevokedCheckTokens.claims(iss: apple, sub: nil, amr: ["oauth"]),
            RevokedCheckTokens.claims(iss: apple, sub: "", amr: ["oauth"]),
            numericSub,
        ]
        for claims in cases {
            let token = try RevokedCheckTokens.token(claims)
            #expect(AppleIDSignIn.appleUserID(accessToken: token) == nil, "\(claims)")
        }
    }

    @Test("No token, or one that is not three segments of base64url JSON, gives nil")
    func malformedTokens() throws {
        let valid = try RevokedCheckTokens.appleSession(sub: "apple-sub")
        let payload = valid.split(separator: ".")[1]
        let header = RevokedCheckTokens.header
        let tokens: [String?] = [
            nil, "", "not-a-token", "\(header).\(payload)", "\(header).\(payload).sig.extra", "\(header)..sig",
            "\(header).!!!.sig", "\(header).\(Data("[1,2]".utf8).base64EncodedString()).sig",
            "\(header).\(Data("not json".utf8).base64EncodedString()).sig",
        ]
        for token in tokens {
            #expect(AppleIDSignIn.appleUserID(accessToken: token) == nil, "\(String(describing: token))")
        }
        #expect(AppleIDSignIn.appleUserID(accessToken: valid) == "apple-sub", "the control decodes")
    }
}

private struct AppleUnavailable: Error {}

/// An error from Apple whose text carries an identifier, so a log line that interpolated the error would show it.
private struct AppleErrorNamingTheAccount: LocalizedError, CustomStringConvertible {
    let text: String
    var description: String { text }
    var errorDescription: String? { text }
}

/// A stand-in for Apple's provider, the session slot and the sign-out, recording what the check asked and did.
/// `holdApple` and `holdSignOut` make the next answer or sign-out wait until the test releases it.
@MainActor
private final class RevokedCheckHarness {
    var session: (userId: String, accessToken: String)?
    var answer: Result<AppleCredentialRevokedCheck.CredentialState, Error> = .success(.revoked)
    var asked: [String] = []
    var signOuts = 0
    var holdApple = false
    var holdSignOut = false
    private var appleWaiters: [CheckedContinuation<Void, Never>] = []
    private var signOutWaiters: [CheckedContinuation<Void, Never>] = []
    /// Runs while Apple is answering, after the check read the session (a sign-in elsewhere in the app).
    var whileAppleAnswers: (@MainActor () -> Void)?

    init(session: (userId: String, accessToken: String)?) {
        self.session = session
    }

    var appleIsWaiting: Bool { !appleWaiters.isEmpty }
    var signOutIsWaiting: Bool { !signOutWaiters.isEmpty }

    func makeCheck() -> AppleCredentialRevokedCheck {
        AppleCredentialRevokedCheck(
            askApple: { [self] appleUserID in
                asked.append(appleUserID)
                whileAppleAnswers?()
                if holdApple {
                    await withCheckedContinuation { appleWaiters.append($0) }
                }
                return try answer.get()
            },
            readSession: { [self] in session },
            signOut: { [self] in
                signOuts += 1
                if holdSignOut {
                    await withCheckedContinuation { signOutWaiters.append($0) }
                }
                session = nil
            }
        )
    }

    /// Opens the gate: the waiting answer goes on, and any later one does not wait.
    func releaseApple() {
        holdApple = false
        let waiters = appleWaiters
        appleWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Opens the gate: the waiting sign-out goes on, and any later one does not wait.
    func releaseSignOut() {
        holdSignOut = false
        let waiters = signOutWaiters
        signOutWaiters = []
        waiters.forEach { $0.resume() }
    }

    func settle(until condition: () -> Bool) async {
        var turns = 0
        while !condition() && turns < 1_000 {
            await Task.yield()
            turns += 1
        }
    }
}

/// `.processGlobalState`: these checks write `[AppleRevokedCheck]` lines through the process-wide log, so they never
/// run while the log suite has debug logging on and reads that log.
@Suite("Sign in with Apple revoked: the check", .processGlobalState)
@MainActor
struct AppleCredentialRevokedCheckTests {
    private static func appleSession(user: String = "user-1", sub: String = "apple-sub-1") throws
        -> (userId: String, accessToken: String) {
        (userId: user, accessToken: try RevokedCheckTokens.appleSession(sub: sub))
    }

    @Test("Revoked: Apple is asked about the token's Apple user id, and the person is signed out once")
    func revokedSignsOut() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession(sub: "apple-sub-7"))
        let check = harness.makeCheck()
        let task = try #require(check.start())
        await task.value
        #expect(harness.asked == ["apple-sub-7"])
        #expect(harness.signOuts == 1)
    }

    @Test("Authorized, not found and transferred change nothing", arguments: [
        AppleCredentialRevokedCheck.CredentialState.authorized, .notFound, .transferred,
    ])
    func otherStatesDoNothing(state: AppleCredentialRevokedCheck.CredentialState) async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.answer = .success(state)
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.asked.count == 1)
        #expect(harness.signOuts == 0)
    }

    @Test("An error from Apple changes nothing")
    func errorDoesNothing() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.answer = .failure(AppleUnavailable())
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.asked.count == 1)
        #expect(harness.signOuts == 0)
    }

    @Test("No one signed in: Apple is never asked")
    func noSession() async throws {
        let harness = RevokedCheckHarness(session: nil)
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.asked.isEmpty)
        #expect(harness.signOuts == 0)
    }

    @Test("A session that did not come from Sign in with Apple: Apple is never asked")
    func notAnAppleSession() async throws {
        let emailCode = try RevokedCheckTokens.token(
            RevokedCheckTokens.claims(iss: "https://appleid.apple.com", sub: "apple-sub", amr: ["otp"]))
        let google = try RevokedCheckTokens.token(
            RevokedCheckTokens.claims(iss: "https://accounts.google.com", sub: "google-sub", amr: ["oauth"]))
        for token in [emailCode, google, "not-a-token"] {
            let harness = RevokedCheckHarness(session: (userId: "user-1", accessToken: token))
            let task = try #require(harness.makeCheck().start())
            await task.value
            #expect(harness.asked.isEmpty, "\(token)")
            #expect(harness.signOuts == 0, "\(token)")
        }
    }

    @Test("A session that moved to another user while Apple answered is not signed out")
    func userChangedWhileAppleAnswered() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession(user: "user-1"))
        let next = try Self.appleSession(user: "user-2", sub: "apple-sub-2")
        harness.whileAppleAnswers = { harness.session = next }
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.asked == ["apple-sub-1"])
        #expect(harness.signOuts == 0)
        #expect(harness.session?.userId == "user-2")
    }

    @Test("The same user signed in again by email code while Apple answered: that session is not signed out")
    func emailCodeSessionWhileAppleAnswered() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession(user: "user-1"))
        let emailCode = try RevokedCheckTokens.token(
            RevokedCheckTokens.claims(iss: "https://appleid.apple.com", sub: "apple-sub-1", amr: ["otp"]))
        harness.whileAppleAnswers = { harness.session = (userId: "user-1", accessToken: emailCode) }
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.asked == ["apple-sub-1"])
        #expect(harness.signOuts == 0)
        #expect(harness.session?.accessToken == emailCode)
    }

    @Test("Each half of the identity check holds alone: another user with the same Apple id, or the same user with another Apple id, while Apple answered, is not signed out")
    func eachIdentityHalfWhileAppleAnswered() async throws {
        let sameAppleIDOtherUser = try Self.appleSession(user: "user-2", sub: "apple-sub-1")
        let sameUserOtherAppleID = try Self.appleSession(user: "user-1", sub: "apple-sub-9")
        for replacement in [sameAppleIDOtherUser, sameUserOtherAppleID] {
            let harness = RevokedCheckHarness(session: try Self.appleSession(user: "user-1", sub: "apple-sub-1"))
            harness.whileAppleAnswers = { harness.session = replacement }
            let task = try #require(harness.makeCheck().start())
            await task.value
            #expect(harness.asked == ["apple-sub-1"], "\(replacement.userId)")
            #expect(harness.signOuts == 0, "\(replacement.userId)")
            #expect(harness.session?.accessToken == replacement.accessToken, "\(replacement.userId)")
        }
    }

    @Test("A refreshed token of the same Apple session while Apple answered: still signed out")
    func refreshedTokenWhileAppleAnswered() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession(user: "user-1", sub: "apple-sub-1"))
        let refreshed = try RevokedCheckTokens.appleSession(sub: "apple-sub-1", iss: "https://account.apple.com")
        harness.whileAppleAnswers = { harness.session = (userId: "user-1", accessToken: refreshed) }
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.signOuts == 1)
    }

    @Test("A sign-out elsewhere while Apple answered: no second sign-out")
    func signedOutWhileAppleAnswered() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.whileAppleAnswers = { harness.session = nil }
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.signOuts == 0)
    }

    @Test("Triggers while Apple answers and during the sign-out it causes are absorbed: one sign-out")
    func triggersDuringOneCheckSignOutOnce() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.holdApple = true
        harness.holdSignOut = true
        let check = harness.makeCheck()
        let task = try #require(check.start())
        await harness.settle { harness.appleIsWaiting }
        #expect(harness.appleIsWaiting)
        let duringApple = check.start()
        #expect(duringApple == nil, "a trigger while Apple answers is absorbed")
        harness.releaseApple()
        await harness.settle { harness.signOutIsWaiting }
        #expect(harness.signOutIsWaiting)
        let duringSignOut = check.start()
        #expect(duringSignOut == nil, "a trigger during the sign-out handshake is absorbed")
        harness.releaseSignOut()
        await task.value
        await duringApple?.value
        await duringSignOut?.value
        #expect(harness.asked.count == 1)
        #expect(harness.signOuts == 1)
        // Once the sign-out has returned, the next sign-in's trigger runs a new check.
        harness.session = try Self.appleSession(user: "user-2", sub: "apple-sub-2")
        let next = try #require(check.start(), "the flag cleared once the sign-out returned")
        await next.value
        #expect(harness.asked == ["apple-sub-1", "apple-sub-2"])
        #expect(harness.signOuts == 2)
    }

    @Test("Once a check ends, the next trigger runs a new one")
    func nextTriggerAfterACheckRuns() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.answer = .success(.authorized)
        let check = harness.makeCheck()
        let first = try #require(check.start())
        await first.value
        harness.answer = .success(.revoked)
        let second = try #require(check.start(), "the flag cleared when the first check ended")
        await second.value
        #expect(harness.asked.count == 2)
        #expect(harness.signOuts == 1)
    }

    @Test("start() returns while Apple has not answered: nothing waits on the check")
    func startReturnsAtOnce() async throws {
        let harness = RevokedCheckHarness(session: try Self.appleSession())
        harness.holdApple = true
        let task = try #require(harness.makeCheck().start())
        await harness.settle { harness.appleIsWaiting }
        #expect(harness.appleIsWaiting)
        #expect(harness.signOuts == 0)
        harness.releaseApple()
        await task.value
        #expect(harness.signOuts == 1)
    }
}

@Suite("Sign in with Apple revoked: logs", .serialized, .processGlobalState)
@MainActor
struct AppleCredentialRevokedCheckLogTests {
    @Test("With debug logging on, no log line carries the Apple user id or the token")
    func noIdentifiersLogged() async throws {
        let sub = "apple-sub-\(UUID().uuidString)"
        let token = try RevokedCheckTokens.appleSession(sub: sub)
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("applerevoked_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = logURL }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logURL)
        }
        let errorText = "apple-error-\(UUID().uuidString)"
        let answers: [Result<AppleCredentialRevokedCheck.CredentialState, Error>] = [
            .success(.authorized), .failure(AppleErrorNamingTheAccount(text: errorText)), .success(.revoked),
        ]
        for answer in answers {
            let harness = RevokedCheckHarness(session: (userId: "user-1", accessToken: token))
            harness.answer = answer
            let task = try #require(harness.makeCheck().start())
            await task.value
        }
        let replacement = "apple-sub-\(UUID().uuidString)"
        let replacementToken = try RevokedCheckTokens.appleSession(sub: replacement)
        let changed = RevokedCheckHarness(session: (userId: "user-1", accessToken: token))
        changed.whileAppleAnswers = { changed.session = (userId: "user-2", accessToken: replacementToken) }
        let changedTask = try #require(changed.makeCheck().start())
        await changedTask.value
        #expect(changed.signOuts == 0)
        let emailCodeSub = "apple-sub-\(UUID().uuidString)"
        let emailCodeToken = try RevokedCheckTokens.token(
            RevokedCheckTokens.claims(iss: "https://appleid.apple.com", sub: emailCodeSub, amr: ["otp"]))
        let emailCode = RevokedCheckHarness(session: (userId: "user-1", accessToken: emailCodeToken))
        let emailCodeTask = try #require(emailCode.makeCheck().start())
        await emailCodeTask.value
        #expect(emailCode.asked.isEmpty)
        let log = AppLogStore.read()
        #expect(log.contains("[AppleRevokedCheck] Apple credential state: authorized"), "debug logging was on")
        #expect(log.contains("[AppleRevokedCheck] Apple gave no credential state"), "the error branch ran")
        #expect(log.contains("[AppleRevokedCheck] Revoked: signing out"), "debug logging was on")
        #expect(log.contains("[AppleRevokedCheck] The session changed while Apple answered"), "debug logging was on")
        #expect(log.contains("[AppleRevokedCheck] Skipped: the session did not come from Sign in with Apple"), "the skip branch ran")
        for secret in [sub, token, replacement, replacementToken, errorText, emailCodeSub, emailCodeToken] {
            #expect(!log.contains(secret), "no log line carries an Apple user id or a token")
        }
    }

    @Test("With debug logging off, the check writes no line")
    func nothingLoggedWhenOff() async throws {
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("applerevoked_off_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = logURL }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = false }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logURL)
        }
        let harness = RevokedCheckHarness(session: (userId: "user-1", accessToken: try RevokedCheckTokens.appleSession(sub: "apple-sub-off")))
        let task = try #require(harness.makeCheck().start())
        await task.value
        #expect(harness.signOuts == 1, "the check ran")
        #expect(!AppLogStore.read().contains("[AppleRevokedCheck]"))
    }
}

/// The ready Group cannot be hosted in a unit test with its environment, so this is a scoped source fence over
/// the two triggers.
@Suite("Sign in with Apple revoked: wiring")
struct AppleCredentialRevokedCheckWiringTests {
    private static func source(_ path: String) throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The ready Group and its modifiers: from `else if startup.isReady {` to the outer `else if startup.isMigrating`.
    private static func readyGroup() throws -> String {
        let text = try source("TabMail/App/TabMailApp.swift")
        let start = try #require(text.range(of: "} else if startup.isReady { Group {"))
        let end = try #require(text[start.upperBound...].range(of: "} else if startup.isMigrating {")).lowerBound
        return String(text[start.upperBound..<end])
    }

    /// The modifiers applied to the ready Group itself: everything after its conditional children close
    /// (`#else RootView() #endif }`). A trigger inside a DEBUG-only scene would sit before that point.
    private static func readyGroupModifiers() throws -> String {
        let group = try readyGroup()
        let childrenEnd = "#else RootView() #endif }"
        #expect(count(childrenEnd, in: group) == 1, "the Group's children close once")
        let end = try #require(group.range(of: childrenEnd)).upperBound
        return String(group[end...])
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private static let observer = [
        ".onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)",
        ".receive(on: DispatchQueue.main)) { _ in AppleCredentialRevokedCheck.shared.start() }",
    ].joined()
    private static let activeCheck = [
        ".onChange(of: scenePhase, initial: true) { _, newPhase in ",
        "if newPhase == .active { AppleCredentialRevokedCheck.shared.start() } }",
    ].joined()
    private static let cleanup = [
        ".onChange(of: scenePhase) { _, newPhase in if newPhase == .active { ",
        "Task { await NotificationCleanupService.sweepOnForeground() } } }",
    ].joined()

    @Test("The ready Group observes Apple's notice and checks on every .active, including the initial one")
    func triggersInTheReadyGroup() throws {
        let group = try Self.readyGroup()
        #expect(group.contains("RootView()"), "the fence reads the Group that mounts RootView")
        #expect(Self.count(Self.observer, in: group) == 1)
        #expect(Self.count(Self.activeCheck, in: group) == 1)
        #expect(Self.count(Self.cleanup, in: group) == 1, "the existing cleanup handler is unchanged")
    }

    @Test("Both triggers are modifiers of the ready Group itself, so every build has them, not a DEBUG-only scene")
    func triggersOnTheGroupItself() throws {
        let modifiers = try Self.readyGroupModifiers()
        let trimmed = modifiers.trimmingCharacters(in: .whitespaces)
        #expect(trimmed.hasPrefix(".environment(navigationStore)"), "the slice starts at the Group's own modifiers")
        #expect(Self.count(Self.observer, in: modifiers) == 1)
        #expect(Self.count(Self.activeCheck, in: modifiers) == 1)
    }

    @Test("The check is started in exactly those two places, never awaited, and not from AppDelegate")
    func startedOnlyThereAndNeverAwaited() throws {
        let app = try Self.source("TabMail/App/TabMailApp.swift")
        #expect(Self.count("AppleCredentialRevokedCheck", in: app) == 2)
        #expect(Self.count("AppleCredentialRevokedCheck.shared.start()", in: app) == 2)
        #expect(!app.contains("start()?.value"))
        #expect(!app.contains("await AppleCredentialRevokedCheck"))
        let delegate = try Self.source("TabMail/App/AppDelegate.swift")
        #expect(!delegate.contains("AppleCredentialRevokedCheck"))
        #expect(!delegate.contains("credentialRevokedNotification"))
    }

    @Test("The production check asks Apple, reads the Keychain session and signs out through the ordinary sign-out")
    func productionDependencies() throws {
        let text = try Self.source("TabMail/Services/AppleCredentialRevokedCheck.swift")
        #expect(text.contains("try await ASAuthorizationAppleIDProvider().credentialState(forUserID: appleUserID)"))
        #expect(text.contains("TabMailAuthService.getSession().map { (userId: $0.userId, accessToken: $0.accessToken) }"))
        #expect(text.contains("signOut: { await TabMailAuthService.signOut() }"))
    }
}
