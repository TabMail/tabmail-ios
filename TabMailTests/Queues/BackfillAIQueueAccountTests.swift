/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// What a person's use teaches the AI belongs to the TabMail account that was signed in: an entry of `BackfillAIQueue` is
/// made only while somebody is, carries that account, goes out only for it, and is dropped at a real sign-out. While
/// signed in, a failed entry stays and is tried again within the queue's limits.
@MainActor
@Suite("BackfillAIQueue: an entry belongs to its TabMail account", .serialized, .processGlobalState)
struct BackfillAIQueueAccountTests {
    enum Kind: String, CaseIterable, Sendable { case action, notes }

    /// Who is signed in, as a test changes it.
    private final class SignIn: Sendable {
        private let user: Mutex<TabMailAuthService.SignedInUser>
        init(_ user: TabMailAuthService.SignedInUser) { self.user = Mutex(user) }
        var now: TabMailAuthService.SignedInUser { user.withLock { $0 } }
        func set(_ value: TabMailAuthService.SignedInUser) { user.withLock { $0 = value } }
    }

    private struct Env: Sendable {
        let pool: DatabasePool
        let http: FakeHTTP.Scenario
        let signIn: SignIn
        let queue: BackfillAIQueue
        /// How the backend fails, while it does.
        let failing: Failing

        func rows() async throws -> Int { try await pool.read { try PendingAIRefinement.fetchCount($0) } }
        var requests: Int { http.recordedCalls().count }
    }

    enum Failure: String, CaseIterable, Sendable {
        case status
        /// An `error` in its answer.
        case answer
        /// The connection drops inside the answer.
        case cutOff
    }

    private final class Failing: Sendable {
        private let how = Mutex<Failure?>(nil)
        var now: Failure? { how.withLock { $0 } }
        func set(_ value: Failure?) { how.withLock { $0 = value } }
    }

    /// `needsSignIn`: the backend client asks for a token, as the app's own does. `clientAIOff`: AI is turned off by the time a
    /// request goes out. `unresolved`: the answer holds a hidden value nobody sent.
    private func withQueue(_ user: TabMailAuthService.SignedInUser, needsSignIn: Bool = false, clientAIOff: Bool = false,
                           unresolved: Bool = false, tokens: TabMailTokenCoordinator = .shared,
                           _ body: @MainActor @Sendable (Env) async throws -> Void) async throws {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        let connected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        defer { NetworkMonitor.setConnectedForTesting(connected) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backfill-account-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }

        // A finished answer that changes nothing: an empty patch, the notes as they are.
        let answer = try JSONSerialization.data(withJSONObject: unresolved
            ? ["assistant": #"{"patch": "ADD\ndelete\n[CODE_zz9zzq4r7t]"}"#, "refined_kb": "- [CODE_zz9zzq4r7t]"]
            : ["assistant": #"{"patch": ""}"#, "refined_kb": PromptStore.shared.rawKB])
        let failing = Failing()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { _ in
            switch failing.now {
            case .status: return .status(503)
            case .answer: return .bytes(Data((#"event: final\#ndata: {"error":"busy"}"# + "\n\n").utf8), contentType: "text/event-stream")
            case .cutOff: return .bytes(Data(#"event: final\#ndata: {"assistant":"{\"pat"#.utf8), contentType: "text/event-stream")
            case nil: return .bytes(Data("event: final\ndata: ".utf8) + answer + Data("\n\n".utf8), contentType: "text/event-stream")
            }
        }
        let backend = BackendClient(llmSession: http.session, isAIOff: { clientAIOff }, limits: AIRequestLimits(),
                                    needsSignIn: needsSignIn, tokens: tokens)
        let signIn = SignIn(user)
        let queue = BackfillAIQueue(ai: AIService(backendClient: backend), kbRefiner: KBRefinementService(backendClient: backend),
                                    signedInUser: { signIn.now })
        let env = Env(pool: pool, http: http, signIn: signIn, queue: queue, failing: failing)
        let restoreAISetting = AITestSetting.save()
        defer { restoreAISetting() }
        AITestSetting.set(aiOff: false)
        try await body(env)
        await queue.cancelAllInFlight()
    }

    private static func key(_ kind: Kind) -> String { kind == .action ? "actionRefine:msg-1:delete" : "kbRefine:chat-1" }

    private static func action(_ owner: String? = nil, _ text: String = "Planning notes.") -> ActionRefineSnapshot {
        ActionRefineSnapshot(messageStableId: "msg-1", accountId: "acc-1", subject: "Quarterly planning", from: "sender@example.com",
                             summaryBlurb: text, summaryTodos: nil, originalAction: "archive", userManualTag: "delete",
                             tabMailUserId: owner)
    }

    private static func notes(_ owner: String? = nil, _ text: String = "question") -> KBRefineSnapshot {
        let turns = (0..<3).flatMap { _ in
            [KBRefineSnapshot.Turn(role: "user", type: "normal", text: text),
             KBRefineSnapshot.Turn(role: "assistant", type: "normal", text: "answer", values: "[]")]
        }
        return KBRefineSnapshot(sessionId: "chat-1", enqueuedAt: 0, turns: turns, tabMailUserId: owner)
    }

    /// `text`: the summary, or the chat's questions.
    private func store(_ kind: Kind, owner: String?, text: String? = nil, _ env: Env) async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let row = kind == .action ? try PendingAIRefinement.make(text.map { Self.action(owner, $0) } ?? Self.action(owner), now: now)
            : try PendingAIRefinement.make(text.map { Self.notes(owner, $0) } ?? Self.notes(owner), now: now)
        try await env.pool.write { try row.insert($0) }
    }

    private func enqueue(_ kind: Kind, _ env: Env) async {
        switch kind {
        case .action: await env.queue.enqueueActionRefine(Self.action())
        case .notes: await env.queue.enqueueKBRefine(Self.notes())
        }
    }

    // MARK: - Making an entry

    @Test("An entry is made only while somebody is signed in, and carries that account", arguments: Kind.allCases)
    func madeOnlySignedIn(kind: Kind) async throws {
        try await withQueue(.nobody) { env in
            // Offline, so an entry made here stays to be read.
            NetworkMonitor.setConnectedForTesting(false)
            await enqueue(kind, env)
            #expect(try await env.rows() == 0, "none is made signed out")

            env.signIn.set(.user("user-a"))
            await enqueue(kind, env)
            let rows = try await env.pool.read { try PendingAIRefinement.fetchAll($0) }
            #expect(rows.map(\.dedupKey) == [Self.key(kind)])
            #expect(rows.map(\.tabMailUserId) == ["user-a"])
        }
    }

    // MARK: - Taking one up

    @Test("An entry goes out for the account that made it, and is then deleted", arguments: Kind.allCases)
    func goesOutForItsAccount(kind: Kind) async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(kind, owner: "user-a", env)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 1)
            #expect(try await env.rows() == 0)
        }
    }

    enum NotTheirs: String, CaseIterable, Sendable {
        /// Another account is signed in on the same phone.
        case anotherAccount
        /// The entry was made before an entry named its account.
        case noAccountInIt
        case signedOut
    }

    @Test("Under another account, with no account in it, or signed out, an entry is deleted and never sent",
          arguments: Kind.allCases, NotTheirs.allCases)
    func neverSentForAnother(kind: Kind, why: NotTheirs) async throws {
        try await withQueue(why == .signedOut ? .nobody : .user("user-b")) { env in
            try await store(kind, owner: why == .noAccountInIt ? nil : "user-a", env)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 0)
            #expect(try await env.rows() == 0)
        }
    }

    @Test("A sign-in that can't be read is no sign-out: the entry waits, unsent, and goes out once it can", arguments: Kind.allCases)
    func waitsWhileTheSignInIsUnreadable(kind: Kind) async throws {
        try await withQueue(.unknown) { env in
            try await store(kind, owner: "user-a", env)
            for _ in 0..<(SyncConfig.maxQueueRetries + 3) { await env.queue.processOne(dedupKey: Self.key(kind)) }
            #expect(env.requests == 0)
            #expect(try await env.rows() == 1)

            env.signIn.set(.user("user-a"))
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 1)
            #expect(try await env.rows() == 0)
        }
    }

    // MARK: - Sign-out

    @Test("At sign-out every waiting entry is deleted at once and none is sent, offline and in a back-off too",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func droppedAtSignOut(connected: Bool) async throws {
        try await withQueue(.user("user-a")) { env in
            for kind in Kind.allCases { try await store(kind, owner: "user-a", env) }
            env.failing.set(.status)
            await env.queue.processOne(dedupKey: Self.key(.action))
            #expect(env.requests == 1)
            #expect(try await env.rows() == 2, "control: the failed entry waits for its next try")
            env.failing.set(nil)

            env.signIn.set(.nobody)
            NetworkMonitor.setConnectedForTesting(connected)
            await env.queue.retryNow()
            await env.queue.awaitDrain()
            #expect(try await env.rows() == 0)
            #expect(env.requests == 1, "nothing more is sent")
        }
    }

    @Test("The root's sign-out receiver drops them")
    func theRootDropsThem() throws {
        let text = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TabMail/Views/RootView.swift"), encoding: .utf8)
        let receiver = try #require(text.range(of: ".onSignal(.tabMailDidSignOut)"))
        let alert = try #require(text.range(of: ".alert(\"Signed Out\", isPresented: $showSignedOutAlert)"))
        try #require(receiver.upperBound < alert.lowerBound)
        #expect(text[receiver.upperBound..<alert.lowerBound].contains("Task { await BackfillAIQueue.shared.retryNow() }"))
        #expect(text[receiver.upperBound..<alert.lowerBound].contains("ChatPillState.shared.noteSignedOut()"))
    }

    @Test("What a chat held before a sign-out is not learned from, nor an answer that ends after it; what is asked later is")
    func aChatTeachesOnlySinceTheSignOut() throws {
        func turn(_ id: String, _ role: String, _ seconds: Double) -> ChatTurn {
            ChatTurn(id: id, timestamp: seconds * 1000, role: role, content: "text", userMessage: role == "user" ? "text" : nil,
                     type: "normal", chars: 4, renderedContent: nil, sessionId: nil, remindersSnapshot: nil, emailContextJSON: nil,
                     thinkingContent: nil)
        }
        let turns = [turn("q1", "user", 10), turn("a1", "assistant", 11), turn("q2", "user", 20), turn("a2", "assistant", 31),
                     turn("q3", "user", 40), turn("a3", "assistant", 41)]
        let state = ChatPillState()
        #expect(state.turnsToLearnFrom(turns, shown: []).map(\.id) == ["q1", "a1", "q2", "a2", "q3", "a3"])
        state.noteSignedOut(at: Date(timeIntervalSince1970: 30))
        #expect(state.turnsToLearnFrom(turns, shown: []).map(\.id) == ["q3", "a3"])
        #expect(state.turnsToLearnFrom(Array(turns.prefix(4)), shown: []).isEmpty)

        let chat = try String(contentsOf: DiagnosticPrintGateTests.repositoryRoot()
            .appendingPathComponent("TabMail/Views/Inbox/DynamicIslandChatButton.swift"), encoding: .utf8)
        #expect(chat.contains("let expiringTurns = ChatPillState.shared.turnsToLearnFrom(sessionTurns, shown: chatMessages)"))
        #expect(chat.contains("turns: expiringTurns.map(KBRefineSnapshot.Turn.from)"))
    }

    // MARK: - A failed request

    @Test("A failed entry stays and goes out again; after the queue's tries it is deleted", arguments: Kind.allCases, Failure.allCases)
    func aFailedEntryIsTriedAgain(kind: Kind, failure: Failure) async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(kind, owner: "user-a", env)
            env.failing.set(failure)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(try await env.rows() == 1, "a failed request deletes nothing")
            env.failing.set(nil)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 2)
            #expect(try await env.rows() == 0, "sent, it is done")

            try await store(kind, owner: "user-a", env)
            env.failing.set(failure)
            for _ in 0..<SyncConfig.maxQueueRetries { await env.queue.processOne(dedupKey: Self.key(kind)) }
            #expect(try await env.rows() == 1)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 2 + SyncConfig.maxQueueRetries + 1)
            #expect(try await env.rows() == 0, "an entry that never succeeds is not tried without end")
        }
    }

    @Test("Being offline uses up none of an entry's tries", arguments: Kind.allCases)
    func offlineUsesNoTry(kind: Kind) async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(kind, owner: "user-a", env)
            env.failing.set(.status)
            NetworkMonitor.setConnectedForTesting(false)
            for _ in 0..<(SyncConfig.maxQueueRetries + 3) { await env.queue.processOne(dedupKey: Self.key(kind)) }
            #expect(try await env.rows() == 1)
            NetworkMonitor.setConnectedForTesting(true)
            for _ in 0..<SyncConfig.maxQueueRetries { await env.queue.processOne(dedupKey: Self.key(kind)) }
            #expect(try await env.rows() == 1, "all its tries were left")
        }
    }

    @Test("A sign-in that can't be renewed now uses up no try: the entry waits, longer each time, and goes out once there is a token",
          arguments: Kind.allCases)
    func noTokenNowUsesNoTry(kind: Kind) async throws {
        try await SignedInUserForTesting.withNobody {
            SignedInUserForTesting.set(.user("user-a"))
            try await withQueue(.user("user-a"), needsSignIn: true) { env in
                try await store(kind, owner: "user-a", env)
                for n in 0..<(SyncConfig.maxQueueRetries + 5) {
                    await env.queue.processOne(dedupKey: Self.key(kind))
                    let wait = try #require(await env.queue.backoff[Self.key(kind)]).timeIntervalSinceNow
                    let expected = min(SyncConfig.backfillAIBackoffInitial * pow(2, Double(n)), SyncConfig.backfillAIBackoffCap)
                    #expect(wait > expected - 2 && wait <= expected, "wait \(n): \(wait)")
                }
                #expect(env.requests == 0)
                #expect(try await env.rows() == 1)

                try SignedInUserForTesting.signIn("user-a", token: "renewed")
                await env.queue.processOne(dedupKey: Self.key(kind))
                #expect(env.requests == 1)
                #expect(try await env.rows() == 0)
            }
        }
    }

    @Test("After the sign-in has ended an entry is not sent and uses no try; the sign-out that follows drops it", arguments: Kind.allCases)
    func anEndedSignInUsesNoTry(kind: Kind) async throws {
        let signIn = try EndedSignIn(.ended)
        try await withQueue(.user("user-a"), needsSignIn: true, tokens: signIn.tokens) { env in
            try await store(kind, owner: "user-a", env)
            for _ in 0..<(SyncConfig.maxQueueRetries + 3) { await env.queue.processOne(dedupKey: Self.key(kind)) }
            #expect(signIn.requests == SyncConfig.maxQueueRetries + 3, "control: the service was asked each time")
            #expect(env.requests == 0)
            #expect(try await env.rows() == 1)

            // What `RootView` does at a sign-out.
            env.signIn.set(.nobody)
            await env.queue.retryNow()
            await env.queue.awaitDrain()
            #expect(try await env.rows() == 0)
            #expect(env.requests == 0)
        }
    }

    // MARK: - The queue's own runs

    @Test("Left to itself, the queue ends its drain while an entry only waits, and sends it once it can", .timeLimit(.minutes(1)))
    func aWaitingEntryEndsTheDrainAndGoesOutLater() async throws {
        try await withQueue(.unknown) { env in
            try await store(.action, owner: "user-a", env)
            await env.queue.repopulateFromDatabase()
            await env.queue.awaitDrain()
            #expect(try await env.rows() == 1)
            #expect(env.requests == 0)

            env.signIn.set(.user("user-a"))
            while try await env.rows() > 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            #expect(try await env.rows() == 0)
            #expect(env.requests == 1)
        }
    }

    @Test("A failed entry does not hold the drain until its next try", .timeLimit(.minutes(1)))
    func aFailedEntryEndsTheDrain() async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(.action, owner: "user-a", env)
            env.failing.set(.status)
            await env.queue.repopulateFromDatabase()
            await env.queue.awaitDrain()
            #expect(env.requests == 1)
            #expect(try await env.rows() == 1)
        }
    }

    @Test("The drain goes on while an entry is ready, though another one only waits", .timeLimit(.minutes(1)))
    func aReadyEntryKeepsTheDrainGoing() async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(.action, owner: "user-a", env)
            env.failing.set(.status)
            await env.queue.processOne(dedupKey: Self.key(.action))
            #expect(await env.queue.backoff[Self.key(.action)] != nil, "control: the failed entry waits")
            env.failing.set(nil)

            try await store(.notes, owner: "user-a", env)
            await env.queue.repopulateFromDatabase()
            await env.queue.awaitDrain()
            let left = try await env.pool.read { try PendingAIRefinement.fetchAll($0).map(\.dedupKey) }
            #expect(!left.contains(Self.key(.notes)), "the ready entry went out before the drain ended")
        }
    }

    // MARK: - What another try can't mend

    @Test("AI turned off while the request waited to go out ends the entry", arguments: Kind.allCases)
    func aiOffAtTheSendEndsIt(kind: Kind) async throws {
        try await withQueue(.user("user-a"), clientAIOff: true) { env in
            try await store(kind, owner: "user-a", env)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 0)
            #expect(try await env.rows() == 0)
        }
    }

    @Test("An answer the privacy filter refuses ends the entry and stores nothing", arguments: Kind.allCases)
    func aRefusedAnswerEndsIt(kind: Kind) async throws {
        let before = [PromptStore.shared.rawKB, PromptStore.shared.rawAction]
        try await withQueue(.user("user-a"), unresolved: true) { env in
            // Only an answer to a request that hid something can be refused.
            try await store(kind, owner: "user-a", text: "Your verification code is 482913.", env)
            await env.queue.processOne(dedupKey: Self.key(kind))
            let body = String(decoding: env.http.recordedCalls().first?.body ?? Data(), as: UTF8.self)
            #expect(body.contains("redacted_placeholders") && !body.contains("482913"), "control: the code is hidden")
            #expect(env.requests == 1)
            #expect(try await env.rows() == 0)
        }
        #expect([PromptStore.shared.rawKB, PromptStore.shared.rawAction] == before)
    }

    @Test("AI turned off ends an entry, as before", arguments: Kind.allCases)
    func aiOffEndsIt(kind: Kind) async throws {
        try await withQueue(.user("user-a")) { env in
            try await store(kind, owner: "user-a", env)
            AITestSetting.set(aiOff: true)
            await env.queue.processOne(dedupKey: Self.key(kind))
            #expect(env.requests == 0)
            #expect(try await env.rows() == 0)
        }
    }
}
