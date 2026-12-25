/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The privacy filter as each single-request caller reaches it: every entry point sends its request filtered and
/// reads the answer as it parses it, the rule update scans the email its stored summary was written from, the queue
/// retires a refused action, and the extension's summary loop stops on a refusal.
///
/// The reader canary is a password holding `"` and `\`: read as JSON first, the answer comes back with the exact
/// value; filled as plain text, the raw quote breaks the JSON the caller parses, so nothing it stores holds the value.
@MainActor
@Suite("Privacy filter, single-request callers", .serialized, .processGlobalState)
struct PrivacySingleShotCallerTests {
    typealias Shot = PrivacySingleShotTests
    let store = PromptStore.shared

    static let password = #"Xk7"mQ2\p"#
    static let passwordText = "Password: \(password)"

    /// The request's first message, or nil (read on the fake transport's thread, so no test expectation here).
    nonisolated static func message(_ body: Data?) -> [String: Any]? {
        guard let body, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (object["messages"] as? [[String: Any]])?.first
    }

    /// A backend that answers each request with `answer(placeholder)`, `placeholder` the first one in any of the
    /// request's string variables, in key order ("" when none).
    nonisolated static func echoing(_ answer: @escaping @Sendable (String) -> [String: Any]) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { request in
            let message = Self.message(request.body) ?? [:]
            let placeholder = message.keys.sorted().lazy
                .compactMap { (message[$0] as? String).flatMap { Shot.placeholders(in: $0).first } }.first ?? ""
            return Shot.finalEvent(answer(placeholder))
        }
        return http
    }

    /// Every string variable the requests sent, decoded (a raw body escapes `"` and `\`).
    static func sentText(_ http: FakeHTTP.Scenario) -> String {
        http.recordedCalls().flatMap { call in
            (message(call.body) ?? [:]).values.compactMap { $0 as? String }
        }.joined(separator: "\n")
    }

    static func flagged(_ http: FakeHTTP.Scenario) throws -> Bool {
        let body = http.recordedCalls().first?.body
        let object = try Shot.object(body)
        return object["redacted_placeholders"] as? Bool == true
    }

    private func persisted() -> String {
        UserDefaults.standard.string(forKey: UserDefaultsBulletStore.renderedKeys[.action] ?? "") ?? ""
    }

    /// The action rules as a person sees them: the stored text decoded with its entries.
    private func shownRules() -> String {
        let stored = PromptStore.storedSnapshot(.action)
        return PrivacyStoredText.decode(stored.text, values: stored.values)
    }

    /// Device Sync off for the test; returns the restore.
    private func quiet() -> () -> Void {
        let key = "device_sync_auto_enabled"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        DeviceSyncService.shared.disconnect()
        return { UserDefaults.standard.set(saved, forKey: key) }
    }

    /// A rule tag of letters only, so no digit run in it reads as a code.
    static func tag() -> String {
        "fx" + String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
    }

    /// A header for the search index and the queue, in `folder` of the account `id`.
    static func header(_ id: String, folder: String = "Archive") -> MessageHeader {
        var email = MessageHeader(
            messageId: id, subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "\(id):\(folder)",
            accountId: id, folderPath: folder, isInInbox: folder == "INBOX")
        email.rfc822MessageId = "<\(id)@example.com>"
        email.headerComplete = true
        email.bodyComplete = true
        return email
    }

    /// AI on for `body`; on the main actor, so a closure reading this suite's state never crosses an isolation boundary.
    private func withAIOn<T>(_ body: () async throws -> T) async rethrows -> T {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        return try await body()
    }

    static func service(_ http: FakeHTTP.Scenario) -> AIService {
        AIService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
    }

    // MARK: - Each caller

    @Test("The summary call reads its answer as JSON first and returns it in its stored form: each field keeps the token, and its entry decodes to the password exactly, quote and backslash included")
    func summaryCallerReadsJSON() async throws {
        let http = Self.echoing { p in
            ["assistant": #"{"summary": "Password \#(p).", "todos": ["Use \#(p)"], "reminder": null, "text_message": "\#(p)"}"#]
        }
        defer { http.close() }
        let service = Self.service(http)
        let result = try await withAIOn {
            try await service.generateSummary(subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
                                              date: Date(), bodyText: Self.passwordText, htmlContent: nil, userName: "Recipient", kbText: "")
        }
        #expect(!Self.sentText(http).contains(Self.password))
        // Stored as answered: the token stays, and the result's entries decode it.
        let token = try #require(Shot.placeholders(in: result.blurb ?? "").first)
        #expect(result.blurb == "Password \(token).")
        #expect(result.todos == "• Use \(token)")
        #expect(result.textMessage == token)
        #expect(PrivacyStoredText.decode(result.blurb ?? "", values: result.values) == "Password \(Self.password).")
        #expect(PrivacyStoredText.decode(result.textMessage ?? "", values: result.values) == Self.password)
    }

    @Test("The action vote sends its email filtered and flagged")
    func actionCallerIsFiltered() async throws {
        let http = Self.echoing { _ in ["assistant": #"{"action": "archive"}"#] }
        defer { http.close() }
        let service = Self.service(http)
        _ = try await withAIOn {
            try await service.classifyAction(
                subject: "Sign in", from: "Sender", fromAddress: "sender@example.com", bodyText: Shot.codeText, htmlContent: nil,
                summary: SummaryResult(blurb: "Code \(Shot.code).", todos: nil, reminderDate: nil, reminderTime: nil,
                                       reminderContent: nil, textMessage: nil, values: .empty),
                userName: "Recipient", actionPrompt: "", recipientStatus: "")
        }
        #expect(http.recordedCalls().count == 1)
        #expect(!Self.sentText(http).contains(Shot.code), "the code leaves in the clear")
        let isFlagged = try Self.flagged(http)
        #expect(isFlagged)
    }

    @Test("The action vote sends a stored summary in its stored form: its token goes out as written, never as a literal, and the value never leaves")
    func actionCallerCarriesTheStoredSummary() async throws {
        let http = Self.echoing { _ in ["assistant": #"{"action": "archive"}"#] }
        defer { http.close() }
        let service = Self.service(http)
        let token = "[CODE_k3m9q2x7wd]"
        let stored = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: Shot.code)])
        _ = try await withAIOn {
            try await service.classifyAction(
                subject: "Sign in", from: "Sender", fromAddress: "sender@example.com", bodyText: "Nothing to hide here.",
                htmlContent: nil,
                summary: SummaryResult(blurb: "Code \(token).", todos: "Use \(token)", reminderDate: nil, reminderTime: nil,
                                       reminderContent: nil, textMessage: nil, values: stored),
                userName: "Recipient", actionPrompt: "", recipientStatus: "")
        }
        let sent = Self.sentText(http)
        #expect(sent.contains("Code \(token)."), "the stored summary's token is carried as written")
        #expect(sent.contains("Use \(token)"), "the stored to-dos' token is carried as written")
        #expect(!sent.contains(Shot.code))
        let isFlagged = try Self.flagged(http)
        #expect(isFlagged)
    }

    @Test("The knowledge base refine sends its chat filtered and stores nothing from an unresolved answer")
    func knowledgeBaseCallerIsFiltered() async throws {
        let restore = quiet()
        defer { restore() }
        let http = Self.echoing { _ in ["refined_kb": "- Door code [CODE_zz9zzq4r7t]"] }
        defer { http.close() }
        let before = store.rawKB
        try await withAIOn {
            let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }))
            func turn(_ role: String) -> ChatTurn {
                ChatTurn(id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000, role: role,
                         content: Shot.codeText, userMessage: role == "user" ? Shot.codeText : nil, type: "normal", chars: 4,
                         renderedContent: nil, sessionId: nil, remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: role == "user" ? nil : "[]")
            }
            try await service.refineKB(sessionTurns: [turn("user"), turn("assistant"), turn("user"), turn("assistant"), turn("user"), turn("assistant")])
        }
        #expect(http.recordedCalls().count == 1)
        #expect(!Self.sentText(http).contains(Shot.code), "the code leaves in the clear")
        #expect(store.rawKB == before, "an unresolved answer stores nothing")
    }

    @Test("A tag change's snapshot carries the email's content key, minted as the content store mints it")
    func tagSnapshotCarriesTheContentKey() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: "privacy-imap", provider: .imap, pool: pool)
        var email = MessageHeader(
            messageId: "4021", subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "privacy-imap:INBOX",
            accountId: "privacy-imap", folderPath: "INBOX", isInInbox: true)
        email.rfc822MessageId = "<privacy-imap@example.com>"
        let captured = try await pool.read { [email] in try MessageContentStore.capture(email, db: $0) }
        let expected = try #require(captured).contentKey.rawValue
        let snapshot = ActionRefineSnapshot(tagged: email, space: AccountProvider.imap.contentKeySpace,
                                            originalAction: "archive", userManualTag: "delete")
        #expect(snapshot.contentKey == expected)

        // It survives the pending row, and a row queued before the field existed reads none, under the same key.
        let row = try PendingAIRefinement.make(snapshot, now: 0)
        let decoded = try row.decodeActionRefine()
        #expect(decoded.contentKey == expected)
        let older = #"{"messageStableId": "m1", "accountId": "a1", "subject": "s", "from": "f", "originalAction": "archive", "userManualTag": "delete"}"#
        let old = try PendingAIRefinement(dedupKey: "old", jobType: .actionRefine, payloadJSON: older, createdAt: 0).decodeActionRefine()
        #expect(old.contentKey == nil)
        #expect(old.dedupKey == "actionRefine:m1:delete")
    }

    @Test("A manual tag change queues its rule update with the email's content key")
    func tagGestureQueuesTheContentKey() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: "privacy-tag", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "privacy-tag", path: "INBOX", role: .inbox, pool: pool)
        var email = MessageHeader(
            messageId: "4022", subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "privacy-tag:INBOX",
            accountId: "privacy-tag", folderPath: "INBOX", isInInbox: true)
        email.rfc822MessageId = "<privacy-tag@example.com>"
        email.summaryBlurb = "Planning notes."
        email.setActionTag(.archive)
        try await pool.write { [email] in try email.insert($0) }
        let captured = try await pool.read { [email] in try MessageContentStore.capture(email, db: $0) }
        let expected = try #require(captured).contentKey.rawValue

        // The queue drains its row soon after the insert, so the row is read as it is committed.
        let queued = Mutex<[ActionRefineSnapshot]>([])
        let observation = DatabaseRegionObservation(tracking: Table("pendingAIRefinement")).start(
            in: pool, onError: { Issue.record("observation failed: \($0)") },
            onChange: { db in
                let rows = (try? PendingAIRefinement.fetchAll(db)) ?? []
                let snapshots = rows.filter { $0.jobType == BackfillAIJobType.actionRefine.rawValue }.compactMap { try? $0.decodeActionRefine() }
                queued.withLock { $0.append(contentsOf: snapshots) }
            })
        defer { observation.cancel() }
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: true)
        SignedInUserForTesting.set(.user("user-a"))
        defer { SignedInUserForTesting.set(nil) }
        await AccountManager.shared.applyManualTag(email, tag: .delete)
        for _ in 0..<400 where !queued.withLock({ $0.contains { $0.messageStableId == email.stableId } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let snapshot = queued.withLock { $0.first { $0.messageStableId == email.stableId } }
        #expect(snapshot?.contentKey == expected)
        try? await pool.write { try $0.execute(sql: "DELETE FROM pendingAIRefinement") }
    }

    @Test("The rule update, drained from its row, hides a value the stored summary repeats without its label, cued by the email's body")
    func ruleUpdateScansTheEmail() async throws {
        let restore = quiet()
        defer { restore() }
        var email = Self.header("privacy-rule")
        email.summaryBlurb = "Sign in with \(Self.password); change it after login."
        let key = ContentKey(rawValue: try #require(
            ActionRefineSnapshot(tagged: email, space: .stableProviderId, originalAction: "archive", userManualTag: "delete").contentKey))
        try await ChatSummaryExecutionTests.index(email, body: Self.passwordText)
        let tag = Self.tag()
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) seeded", to: .archiveRules) } == .saved)

        let http = Self.echoing { p in ["assistant": #"{"patch": "ADD\ndelete\n\#(tag) welcome \#(p)"}"#] }
        defer { http.close() }
        let row = try PendingAIRefinement.make(
            ActionRefineSnapshot(tagged: email, space: .stableProviderId, originalAction: "archive", userManualTag: "delete"), now: 0)
        try await withAIOn {
            try await BackfillAIQueue(ai: Self.service(http)).dispatch(row, jobType: .actionRefine)
        }
        #expect(http.recordedCalls().count == 1)
        #expect(Self.sentText(http).contains("Sign in with"), "control: the stored summary is sent")
        #expect(!Self.sentText(http).contains(Self.password), "the stored summary's password leaves in the clear")
        #expect(!Self.sentText(http).contains("Password:"), "the email's body is scanned, never sent")
        let isFlagged = try Self.flagged(http)
        #expect(isFlagged)
        // Stored AI text: the rules keep the model's form, the password as its id, and its entry holds the exact value.
        #expect(shownRules().contains("\(tag) welcome \(Self.password)"), "the patch is read as JSON and shown with the exact value")
        let welcome = persisted().split(separator: "\n").first { $0.contains("\(tag) welcome") }.map(String.init) ?? ""
        #expect(welcome.contains("\(tag) welcome ["), "control: the stored rule holds the id: \(welcome)")
        #expect(!welcome.contains(Self.password), "the stored rule text holds no value")

        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        try? await SearchIndex.shared.removeMessages(contentKeys: [key])
    }

    @Test("A tag change's rule update, drained from its row, sends the stored summary with its entries: the id as written, the value never")
    func ruleUpdateCarriesTheStoredSummary() async throws {
        let restore = quiet()
        defer { restore() }
        let id = "[CODE_k3m9q2x7wd]"
        var email = Self.header("privacy-rule-carried")
        email.summaryBlurb = "Your code is \(id)."
        email.privacyValues = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")]).json
        let tag = Self.tag()
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) seeded", to: .archiveRules) } == .saved)

        let http = Self.echoing { p in ["assistant": #"{"patch": "ADD\ndelete\n\#(tag) code \#(p)"}"#] }
        defer { http.close() }
        let row = try PendingAIRefinement.make(
            ActionRefineSnapshot(tagged: email, space: .stableProviderId, originalAction: "archive", userManualTag: "delete"), now: 0)
        try await withAIOn {
            try await BackfillAIQueue(ai: Self.service(http)).dispatch(row, jobType: .actionRefine)
        }
        #expect(http.recordedCalls().count == 1)
        let sent = Self.sentText(http)
        #expect(sent.contains("Your code is \(id)."), "the stored summary's id is carried as written: \(sent)")
        #expect(!sent.contains("482913"))
        // Stored AI text: the rule keeps the model's form, the code as its id, and its entry holds the value.
        #expect(shownRules().contains("\(tag) code 482913"), "the rule the answer adds shows the value")
        let added = persisted().split(separator: "\n").first { $0.contains("\(tag) code") }.map(String.init) ?? ""
        #expect(added.contains("\(tag) code ["), "control: the stored rule holds the id: \(added)")
        #expect(!added.contains("482913"), "the stored rule text holds no value")

        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A chat's knowledge base refine, kept as its queued row and drained, sends the stored answers with their entries: the id as written, the value never")
    func knowledgeBaseRefineCarriesTheStoredAnswers() async throws {
        let restore = quiet()
        defer { restore() }
        let id = "[CODE_k3m9q2x7wd]"
        let values = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")]).json
        func turn(_ role: String) -> ChatTurn {
            ChatTurn(id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000, role: role,
                     content: role == "user" ? "chat_converse" : "Your door code is \(id).",
                     userMessage: role == "user" ? "What is the door code?" : nil, type: "normal", chars: 4,
                     renderedContent: nil, sessionId: "kb-carried", remindersSnapshot: nil, emailContextJSON: nil,
                     thinkingContent: nil, privacyValues: role == "user" ? nil : values)
        }
        let turns = [turn("user"), turn("assistant"), turn("user"), turn("assistant"), turn("user"), turn("assistant")]
        // The session-end hook's snapshot, kept as its queued row and read back by the drain.
        let row = try PendingAIRefinement.make(
            KBRefineSnapshot(sessionId: "kb-carried", enqueuedAt: 0, turns: turns.map(KBRefineSnapshot.Turn.from)), now: 0)
        let drained = try row.decodeKBRefine().toChatTurns()

        let tag = Self.tag()
        let before = store.rawKB
        let http = Self.echoing { p in ["refined_kb": before + "\n- \(tag) door code \(p)\n"] }
        defer { http.close() }
        try await withAIOn {
            let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }))
            try await service.refineKB(sessionTurns: drained)
        }
        #expect(http.recordedCalls().count == 1)
        let sent = Self.sentText(http)
        #expect(sent.contains("Your door code is \(id)."), "the stored answers' id is carried as written: \(sent)")
        #expect(!sent.contains("482913"))
        // Stored AI text: the knowledge base keeps the model's form, the code as its id, and its entry holds the value.
        let kb = PromptStore.storedSnapshot(.kb)
        #expect(PrivacyStoredText.decode(kb.text, values: kb.values).contains("\(tag) door code 482913"),
                "the refined line shows the value")
        let refined = kb.text.split(separator: "\n").first { $0.contains("\(tag) door code") }.map(String.init) ?? ""
        #expect(refined.contains("\(tag) door code ["), "control: the stored line holds the id: \(refined)")
        #expect(!refined.contains("482913"), "the stored line holds no value")

        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("The rule compaction sends its rules filtered, reads the patch as JSON, and keeps the rules on an unresolved answer")
    func compactionCallerIsFiltered() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = Self.tag()
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) \(Self.passwordText)", to: .deleteRules) } == .saved)
        let http = Self.echoing { p in ["assistant": #"{"patch": "ADD\ndelete\n\#(tag) merged \#(p)", "reason": "merged"}"#] }
        defer { http.close() }
        let result = await withAIOn { await Self.service(http).compactActionRulesNow() }
        guard case .applied = result else {
            Issue.record("not applied: \(result)")
            await PromptStoreTestCleanup.remove(tag: tag, from: store)
            return
        }
        #expect(!Self.sentText(http).contains(Self.password), "the rules leave with the password in the clear")
        #expect(shownRules().contains("\(tag) merged \(Self.password)"), "the merged rule shows the exact value")
        let merged = persisted().split(separator: "\n").first { $0.contains("\(tag) merged") }.map(String.init) ?? ""
        #expect(merged.contains("\(tag) merged ["), "control: the stored rule holds the id: \(merged)")
        #expect(!merged.contains(Self.password), "the stored rule text holds no value")

        let before = persisted()
        let bad = Self.echoing { _ in ["assistant": #"{"patch": "ADD\ndelete\n\#(tag) wrong [PASSWORD_zz9zzq4r7t]"}"#] }
        defer { bad.close() }
        let refused = await withAIOn { await Self.service(bad).compactActionRulesNow() }
        if case .applied = refused { Issue.record("an unresolved patch was applied") }
        #expect(persisted() == before, "the rules are unchanged")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    // MARK: - One call for every variable

    @Test("A value cued only in a variable that sorts after its bare repeat is hidden in both")
    func cueInALaterVariableHidesAnEarlierRepeat() async throws {
        let http = Self.echoing { _ in ["assistant": "ok"] }
        defer { http.close() }
        let client = BackendClient(llmSession: http.session, isAIOff: { false })
        _ = try await client.sendCompletions(Shot.request([
            "body": .string("Enter \(Shot.code) on the page."),
            "subject": .string(Shot.codeText),
        ]), privacy: try PrivacyExchange.fresh(.text))
        let message = try #require(Self.message(http.recordedCalls().first?.body))
        let body = try #require(message["body"] as? String)
        #expect(!body.contains(Shot.code), "the bare repeat in body is sent: \(body)")
    }

    // MARK: - The notification extension

    @Test("An extension request with nothing to hide is not flagged, and its answer comes back untouched")
    nonisolated func extensionUnflaggedRequestIsUntouched() async throws {
        let (answer, requests) = try await Shot.withExtensionBackend({ _ in "See [CODE_zz9zzq4r7t]." }) {
            try await BackendNSEClient.sendCompletions(
                promptAlias: "system_prompt_action", variables: BackendNSEClient.Vars(["body": "See you at lunch."]),
                authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(.text))
        }
        #expect(answer?.assistant == "See [CODE_zz9zzq4r7t].")
        let object = try Shot.object(requests.first)
        #expect(object["redacted_placeholders"] == nil)
    }

    /// The extension's source, read as text: its summary loop has no seam short of a whole push run.
    static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("The extension's summary loop ends at a privacy refusal instead of asking again")
    func extensionSummaryLoopStopsOnRefusal() throws {
        let source = try Self.source("TabMailNotificationService/NotificationService.swift")
        let found = source.range(of: "privacy: try PrivacyExchange.fresh(.json")
        let call = try #require(found, "control: the summary call is found")
        let rest = source[call.upperBound...]
        let catchStart = try #require(rest.range(of: "} catch {"))
        let block = rest[catchStart.upperBound...].prefix { $0 != "}" }
        #expect(block.contains("break"), "the refusal ends the loop")
        #expect(!block.contains("continue"))
    }

    @Test("The filter's debug lines log counts and the flag only, never a value, placeholder or map")
    func debugLinesHoldCountsOnly() throws {
        let lines = try ["TabMail/Services/BackendClient.swift", "TabMailNotificationService/BackendNSEClient.swift"]
            .flatMap { try Self.source($0).components(separatedBy: "\n") }
            .filter { $0.contains("[PrivacyFilter] request:") || $0.contains("NSE privacy filter:") }
        #expect(lines.count == 2, "control: both lines are found")
        let regex = try NSRegularExpression(pattern: #"\\\(([^()]*(?:\([^()]*\))?[^()]*)\)"#)
        for line in lines {
            let interpolations = regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap {
                Range($0.range(at: 1), in: line).map { String(line[$0]) }
            }
            #expect(!interpolations.isEmpty)
            for item in interpolations {
                let countOrFlag = item.contains("placeholders.count") || item.contains("flagged")
                #expect(countOrFlag, "\(item) is logged")
            }
        }
    }

    // MARK: - One body, both renderings

    @Test("The extension's body and the search index's body hide the same values")
    func bothRenderingsHideTheSameValues() async throws {
        let html = "<div>Temporary password</div><div>\(Self.password)</div><p>\(Shot.codeText)</p>"
            + #"<p><a href="https://example.com/reset?token=Qm4vT8wL2xR9">Reset</a></p>"#
        let rendered = await BodyRenderer.render(ingredients: RawBodyIngredients(rawHTML: html, rawText: nil, attachments: [], inlineImages: [], icsData: nil))
        let extensionBody = try #require(rendered.textContent)
        let indexBody = try #require(EmailFilter.extractPlainText(htmlBody: html, textBody: nil))
        func hidden(_ text: String) throws -> [String] {
            let exchange = try PrivacyExchange.fresh(.text)
            let (texts, _) = try exchange.filter(texts: [text])
            let sent = try #require(texts.first)
            #expect(!sent.contains(Self.password) && !sent.contains(Shot.code))
            return Shot.placeholders(in: sent).map { String($0.prefix { $0 != "_" }) }
        }
        let fromExtension = try hidden(extensionBody)
        let fromIndex = try hidden(indexBody)
        #expect(fromExtension == fromIndex)
        #expect(fromExtension.count >= 2)
    }

    // MARK: - The queue

    @Test("An email whose action answer the filter refuses costs one model call per process; AI re-enable asks once more")
    func refusedActionIsAskedOncePerProcess() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: "privacy-action", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "privacy-action", path: "INBOX", role: .inbox, pool: pool)
        // An Inbox email: an action job runs only there.
        var email = Self.header("privacy-action", folder: "INBOX")
        email.summaryBlurb = "Code \(Shot.code)."
        // A stored reply: the drain's repopulation then asks for nothing but the action.
        email.cachedReply = ""
        try await pool.write { [email] in try email.insert($0) }
        let keys = [ContentKey(rawValue: email.id)]
        try await ChatSummaryExecutionTests.index(email, body: Shot.codeText)

        // Every answer holds a placeholder the request did not carry.
        let http = Self.echoing { _ in ["assistant": "[CODE_zz9zzq4r7t]"] }
        defer { http.close() }
        let job = ActiveAIQueue.AIJob(headerId: email.id, accountId: email.accountId, jobType: .action, windowExempt: true)
        try await withAIOn {
            let service = AIService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            func askAndDrain() async {
                await queue.enqueueChatJobs([job], origin: "test")
                for job in await queue.takePendingIntoFlightForTesting() {
                    await queue.executeWholeJobForTesting(job, aiService: service)
                    await queue.finishInFlightWithNotificationsOffForTesting(job)
                }
            }
            for _ in 0..<3 { await askAndDrain() }
            let written = try await pool.read { [email] in try MessageHeader.fetchOne($0, key: email.id) }
            #expect(written?.actionTag == nil, "nothing is written")
            #expect(http.recordedCalls().count == 1, "one model call in this process: \(http.recordedCalls().count)")

            // No chat view: the re-enable walk adds no chat jobs.
            await queue.aiReenabled(chatViewActive: false)
            for _ in 0..<3 { await askAndDrain() }
            #expect(http.recordedCalls().count == 2, "one more call after AI re-enable: \(http.recordedCalls().count)")
        }
        try? await SearchIndex.shared.removeMessages(contentKeys: keys)
    }
}
