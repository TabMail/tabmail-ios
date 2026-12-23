/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// Retry after a failed chat send, tapped in a real pill, its requests going to a fake backend (#829).
///
/// THE SYSTEM PROPERTY: however often a message is tried, the model reads it once, the chat shows it once,
/// and the chat's history holds it once, with what a chat's first turn holds (its email, its reminders).
@Suite("Retry after a failed chat send", .serialized, .processGlobalState)
@MainActor
struct ChatRetryRuntimeTests {
    typealias Loop = PrivacyToolLoopTests

    @Test("A message retried after failed sends is sent, shown and stored once",
          arguments: [false, true], [false, true])
    func retryKeepsTheMessageOnce(aboutAnEmail: Bool, afterAnAnswer: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let (pool, directory, previous) = try ThreadChatTests.install()
        let http = FakeHTTP.Scenario()
        let fails = Mutex(false)
        http.register(path: "/completions/chat", method: "POST") { _ in
            fails.withLock { $0 } ? .status(500) : Loop.stream(["assistant": "Noted."])
        }
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        saved.setChatView(on: true)
        ChatPillState.shared.removeAllSessions()
        ChatPillState.shared.aiService = AIService(
            backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
        ChatFieldWords.shared = ChatFieldWords()
        defer {
            ChatPillState.shared.aiService = .shared
            ChatPillState.shared.removeAllSessions()
            ChatFieldWords.shared = ChatFieldWords()
            http.close()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }

        var email: MessageHeader?
        if aboutAnEmail {
            let header = ThreadChatTests.header(
                "829", from: "Ann Example", rfc: "retry-\(afterAnAnswer)@example.com",
                thread: "retry-thread-\(afterAnAnswer)", minutesAgo: 30)
            try ThreadChatTests.insert(header, pool: pool)
            email = header
        }
        let earlier = "What is on Monday", words = "Move the lunch to Friday"

        try await HostedAccessibility.withAutomation {
            try await ThreadChatTests.withPill(email) { host, view in
                host.expanded = true
                try await Task.sleep(for: .milliseconds(600))
                let session = ChatPillState.shared.session(for: email.map(ChatThreadKey.key(for:)) ?? "inbox")
                var requests = 0
                if afterAnAnswer {
                    try await ChatPrivacyRuntimeTests.send(earlier, in: view)
                    requests += 1
                    try await ChatPrivacyRuntimeTests.settled(http, count: requests)
                }

                // The send fails, and its first retry too; the second retry is answered.
                fails.withLock { $0 = true }
                try await ChatPrivacyRuntimeTests.send(words, in: view)
                requests += 1
                try await ChatPrivacyRuntimeTests.settled(http, count: requests)
                for attempt in 1...2 {
                    try await ChatReplyRecoveryTests.waitUntil { session.lastFailedSend != nil }
                    #expect(session.lastFailedSend?.text == words, "control: the failed send can be retried")
                    fails.withLock { $0 = attempt == 1 }
                    try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.identifiers(in: view).contains("chatRetry") }
                    #expect(HostedAccessibility.activate("chatRetry", in: view),
                            "control: Retry takes a tap: \(HostedAccessibility.identifiers(in: view))")
                    requests += 1
                    try await ChatPrivacyRuntimeTests.settled(http, count: requests)
                }
                try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.content == "Noted." }

                // Sent once: the last request holds the words in one message.
                let last = try #require(http.recordedCalls().last)
                let sent = try Loop.messages(last.body).map(ThreadChatTests.text)
                #expect(sent.filter { $0.contains(words) }.count == 1, "the model reads the message once: \(sent)")
                #expect(sent.filter { $0.contains(earlier) }.count == (afterAnAnswer ? 1 : 0), "earlier turns stay: \(sent)")

                // Shown once.
                let shown = (afterAnAnswer ? [earlier, "Noted."] : []) + [words, "Noted."]
                #expect(session.chatMessages.map(\.content) == shown)

                // Stored once, in the chat and in the chat history.
                let userTurns = { try await pool.read { db in
                    try ChatTurn.filter(Column("role") == "user").order(Column("timestamp")).fetchAll(db)
                } }
                try await ChatReplyRecoveryTests.waitUntil { try await userTurns().count == (afterAnAnswer ? 2 : 1) }
                let stored = try await userTurns()
                #expect(stored.filter { ($0.userMessage ?? "").contains(words) }.count == 1, "stored: \(stored.map(\.userMessage))")
                #expect(stored.count == (afterAnAnswer ? 2 : 1))
                let history = try await pool.read { db in
                    try ChatHistoryTurn.filter(Column("role") == "user").fetchAll(db).filter { ($0.userMessage ?? "").contains(words) }
                }
                #expect(history.count == 1)

                // The chat's first turn still holds its email, or in the inbox its reminders.
                let first = try #require(stored.first)
                if let email {
                    let context = try #require(first.emailContextJSON, "the chat's first turn names its email")
                    #expect(ChatStore.decodeEmailContext(context)?.messageHeaderId == email.id)
                } else {
                    #expect(first.remindersSnapshot != nil, "the chat's first turn holds its reminders")
                }
            }
        }
    }
}
