/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
import UIKit
@testable import TabMail

/// Who can reach the assistant's own way to change emails, and the sync that follows a change.
@Suite("The assistant's changes: who can start one, and the sync after it", .serialized, .processGlobalState)
struct AssistantMailRouteTests {
    typealias O = OneSyncAtATimeTests

    static let loop = "TabMail/Services/AI/Tools/AssistantMailChange.swift"
    static let google = "TabMail/Providers/GoogleAssistantMail.swift"
    static let connection = "TabMail/Providers/GoogleAssistantConnection.swift"
    static let support = "TabMail/Services/Account/AssistantMailSupport.swift"

    private static var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// How often each production file names `token`, comment lines left out. Reads the working tree at run time.
    private static func hits(_ token: String) throws -> [String: Int] {
        var found: [String: Int] = [:]
        for folder in ["TabMail", "TabMailNotificationService", "Shared"] {
            let walker = try #require(FileManager.default.enumerator(
                at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in walker where url.pathExtension == "swift" {
                let count = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .reduce(0) { $0 + $1.components(separatedBy: token).count - 1 }
                if count > 0 { found[String(url.path.dropFirst(root.path.count + 1))] = count }
            }
        }
        return found
    }

    @Test("Only the chat's archive and delete start a change this way; the user's own actions never do")
    func onlyTheTwoTools() throws {
        #expect(try Self.hits("AssistantMailChange.take(") == [
            "TabMail/Services/AI/Tools/EmailArchiveTool.swift": 1, "TabMail/Services/AI/Tools/EmailDeleteTool.swift": 1,
        ])
        for tool in [".updateMessageLabels", ".trashMessage", ".getMessage"] {
            #expect(Set(try Self.hits(tool).keys) == [Self.google, Self.connection], "\(tool)")
        }
    }

    @Test("Only a Google account in a build with the client ID goes this way, also when it isn't connected; without the ID no account is read")
    func whichAccounts() async throws {
        let manager = AccountManager.shared, before = manager.assistantClientId
        defer { manager.assistantClientId = before }
        manager.assistantClientId = ""
        #expect(AssistantMailSupport.live.mail == nil)

        manager.assistantClientId = "client.example.com"
        let way = try #require(AssistantMailSupport.live.mail)
        for provider in [AccountProvider.outlook, .icloud, .imap] {
            #expect(await way(Account(emailAddress: "ann@example.com", displayName: "Ann", provider: provider)) == nil)
        }
        let account = Account(emailAddress: "ann@example.com", displayName: "Ann", provider: .gmail)
        let mail = try #require(await way(account) as? GoogleAssistantMail)
        #expect(mail.accountId == account.id)

        // Signed in counts only with the permission for mail.
        defer { try? ProviderCredentialStore.shared.remove(accountId: account.id) }
        #expect(await mail.signIn() == nil)
        try await AssistantSignInRequestTests.install(account, scope: GoogleAssistantPermission.calendar.rawValue)
        #expect(await mail.signIn() == nil)
        try await AssistantSignInRequestTests.install(account, scope: GoogleAssistantPermission.mail.rawValue)
        let first = await mail.signIn()
        #expect(first != nil)
        try await AssistantSignInRequestTests.install(account, scope: GoogleAssistantPermission.mail.rawValue)
        #expect(await mail.signIn() != first, "a new sign-in is another one")
    }

    @Test("Only the notice's button takes a change back: no tool and no answer reaches it")
    func onlyTheButtonUndoes() throws {
        #expect(try Self.hits("undoAssistantChange(") == [Self.support: 2])
        #expect(try Self.hits("support.undo(") == [Self.loop: 1])
        #expect(try Self.hits("responseState.undo") == ["TabMail/Views/Agent/AgentChatSheet.swift": 1])
    }

    /// Google's question and its state as they come over the wire. RED if any of it reached the assistant, a row or the
    /// tool's arguments, if an answer the assistant brings along were taken for the user's, or if the account's own mail
    /// connection were asked for anything.
    @Test("Google's question and the user's answer stay in memory, only a tap answers, and the account's own connection stays silent",
          arguments: [AssistantMailAction.archive, .trash], [true, false])
    @MainActor
    func staysInMemory(action: AssistantMailAction, allows: Bool) async throws {
        typealias Wire = GoogleAssistantConnectionTests
        typealias Chat = AssistantMailChangeTests.Chat
        let db = try TestDatabase.make(), id = "assistant-mail-\(UUID().uuidString)"
        let account = try TestDatabase.insertAccount(db, id: id, email: "ann@example.com")
        try TestDatabase.insertFolder(db, accountId: id)
        let header = try TestDatabase.insertMessageHeader(
            db, messageId: "m1", subject: "Lunch", folderId: "\(id):INBOX", accountId: id, isRead: true)
        let translator = MockChatIdTranslator()
        await translator.seed(1, realId: header.id)
        try AssistantSignInRequestTests.install(account, scope: GoogleAssistantPermission.mail.rawValue)
        defer { try? ProviderCredentialStore.shared.remove(accountId: id) }
        let own = MockEmailProvider()
        await AccountManager.shared.registerProviderForTesting(accountId: id, provider: own)

        let server = Wire.Server { $0 == 1 ? Wire.question() : Wire.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        let chat = Chat(), connection = server.connection
        var sentBeforeTheTap: Int?
        chat.onCard = { card, _ in
            sentBeforeTheTap = server.sent.count
            if allows { Chat.allow(card) } else { Chat.refuse(card) }
        }
        let context = ToolContext(db: db, translator: translator, assistantMail: AssistantMailSupport(
            mail: { GoogleAssistantMail(accountId: $0.id, connection: connection) },
            askToSignIn: { _, _ in false }, isActive: { true }, sync: { _ in }, undo: { _ in .failed }, readingPause: .zero))
        let arguments: [String: JSONValue] = [
            "unique_ids": .array([.int(1)]), "requestState": .string("brought-along"),
            "approval_choice": .string("ALLOW_ONCE"),
            "inputResponses": .dictionary(["approval_choice": .string("ALLOW_ONCE")]),
        ]
        let invocation = ToolInvocation(uiSink: chat)
        let output: String
        do {
            output = action == .archive
                ? try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: invocation)
                : try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: invocation)
        } catch let declined as ToolDeclinedError {
            output = declined.output
        }

        #expect(chat.cards.count == 1)
        #expect(chat.cards.first?.question?.message == "**Planning**", "control: Google's text is on the card")
        #expect(sentBeforeTheTap == 1)
        // A no is told to Google beside the request, so that the next card doesn't wait for it.
        #expect(await O.eventually { server.sent.count == 2 }, "Google never heard the answer")
        let sent = try server.sent.map { try Wire.params($0) }
        #expect(sent.count == 2)
        #expect(sent.first?["inputResponses"] == nil && sent.first?["requestState"] == nil)
        #expect(sent.last?["requestState"] as? String == "state-1")
        let answered = String(describing: sent.last?["inputResponses"]), choice = allows ? "ALLOW_ONCE" : "DENY_ONCE"
        #expect(answered.contains(choice), "\(answered)")

        let rows = try await db.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND sql NOT LIKE '%VIRTUAL%'")
                .map { table in try Row.fetchAll(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier)").description }
                .joined(separator: "\n")
        }
        #expect(rows.contains("Lunch"), "control: the rows are read")
        for text in ["**Planning**", "state-1", "ALLOW_ONCE", "DENY_ONCE", "Allow once", "Don't allow", "brought-along"] {
            #expect(!output.contains(text), "\(text)")
            #expect(!rows.contains(text), "\(text)")
            #expect(!chat.notes.joined().contains(text), "\(text)")
        }
        #expect(await own.callLog.isEmpty, "the account's own connection was used")
        await AccountManager.shared.unregisterProviderForTesting(accountId: id)
    }

    @Test("The log gets counts and an error without its text, nothing of an email or of Google's question")
    func logs() throws {
        for (file, count) in [(Self.loop, 1), (Self.support, 1), (Self.google, 0), (Self.connection, 0)] {
            let text = try Self.source(file)
            #expect(text.components(separatedBy: "Logger").count - 1 == count, "\(file)")
            #expect(!text.contains("print(") && !text.contains("NSLog"), "\(file)")
        }
        let line = try #require(try Self.source(Self.loop).components(separatedBy: "logDebug(").last?.components(separatedBy: "\n").dropFirst().first)
        let values = line.components(separatedBy: "\\(").dropFirst().compactMap { $0.components(separatedBy: ")").first }
        #expect(values.count == 5 && values.allSatisfy { $0.hasPrefix("report.") && $0.hasSuffix(".count") }, "\(values)")
        #expect(try Self.source(Self.support).contains("Undo failed: \\(error.textFreeSummary)"))
    }

    /// RED if a change waited for the account's turn (the calls would not return), started a pass beside the running
    /// one, or was dropped (no follow-up wanted).
    @Test("Ten changes while another pass runs wait for nothing and leave one follow-up wanted; an account that is off gets none")
    @MainActor
    func tenChangesOneFollowUp() async throws {
        try #require(UIApplication.shared.applicationState == .active)
        var account = Account(emailAddress: "ann@example.com", displayName: "Ann", provider: .gmail)
        account.id = "assistant-mail-sync-\(UUID().uuidString)"
        let id = account.id
        await AccountManager.shared.connectProviderForTesting(account: account, provider: MockEmailProvider())
        let engine = await AccountManager.shared.syncEngine
        let release = AsyncStream<Void>.makeStream(), log = O.PassLog()
        let holder = O.heldPass(engine: engine, accountId: id, name: "held", log: log, release: release.stream)
        #expect(await O.eventually { log.snapshot == ["start held"] }, "precondition: the turn is held")

        var off = account
        off.isActive = false
        await AccountManager.shared.syncAfterAssistantChange(off)
        #expect(await !engine.syncFollowUpWanted.contains(id))

        let calls = Task { [account] in
            for _ in 0..<10 { await AccountManager.shared.syncAfterAssistantChange(account) }
            log.append("ten")
        }
        #expect(await O.eventually(seconds: 5) { log.snapshot == ["start held", "ten"] }, "a change waited for the turn")
        #expect(await engine.syncFollowUpWanted.contains(id), "the change's sync was dropped")
        #expect(await (engine.syncPassWaiters[id]?.count ?? 0) <= 1, "more than one follow-up")

        await AccountManager.shared.disconnectProviderForTesting(accountId: id)
        await engine.remove(accountId: id)
        release.continuation.finish()
        await holder.value
        await calls.value
    }

    @Test("An Undo that moved the email back asks for one sync, one that failed for none")
    @MainActor
    func undoSyncs() async throws {
        try #require(UIApplication.shared.applicationState == .active)
        var account = Account(emailAddress: "ann@example.com", displayName: "Ann", provider: .gmail)
        account.id = "assistant-mail-undo-\(UUID().uuidString)"
        let id = account.id, provider = MockEmailProvider()
        await AccountManager.shared.connectProviderForTesting(account: account, provider: provider)
        let engine = await AccountManager.shared.syncEngine
        let release = AsyncStream<Void>.makeStream(), log = O.PassLog()
        let holder = O.heldPass(engine: engine, accountId: id, name: "held", log: log, release: release.stream)
        #expect(await O.eventually { log.snapshot == ["start held"] }, "precondition: the turn is held")

        let undo = AssistantMailUndo(account: account, messageId: "m1", from: "TRASH", to: "INBOX", marksUnread: false)
        await provider.setMoveThrows(URLError(.timedOut))
        #expect(await AccountManager.shared.undoAssistantChange(undo) == .failed)
        #expect(await !O.eventually(seconds: 0.3) { await engine.syncFollowUpWanted.contains(id) })
        await provider.setMoveThrows(nil)
        #expect(await AccountManager.shared.undoAssistantChange(undo) == .done)
        #expect(await O.eventually(seconds: 5) { await engine.syncFollowUpWanted.contains(id) }, "the Undo's sync was dropped")

        await AccountManager.shared.disconnectProviderForTesting(accountId: id)
        await engine.remove(accountId: id)
        release.continuation.finish()
        await holder.value
    }
}
