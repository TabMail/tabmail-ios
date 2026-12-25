/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import OSLog
import SwiftMail
import Testing
@testable import TabMail

/// With debug logging on, text a user or a model wrote never reaches the log
/// file: the code under test runs with a marker in that text, and the whole log
/// is then read back. Each test also checks its own log line was written, so a
/// line that moved or stopped logging cannot pass for one that logs no text.
/// The source fence (`DebugLogsNoUserTextFenceTests`) covers every log call by
/// reading it; these run the paths where the text sits in a local or a list the
/// fence's names cannot see on their own.
@Suite("Debug logs keep no user or model text, at run time", .serialized, .processGlobalState)
struct DebugLogsNoUserTextBehaviourTests {

    private static func marker() -> String { "quillfeather\(UUID().uuidString.prefix(8).lowercased())" }

    private func withDebugLog(_ body: () async throws -> Void) async rethrows -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("textlog_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = url }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: url)
        }
        try await body()
        return AppLogStore.read()
    }

    @Test("A keyword search logs its arguments by count, never the query")
    func searchLogsNoQuery() async throws {
        // The search reads year shards; one indexed header makes sure one exists,
        // whatever ran before this test.
        let hid = "test_debuglog_search:INBOX:1"
        let record = FTSHeaderRecord(contentKey: ContentKey(rawValue: hid), headerId: hid,
                                     messageId: "<debuglog1@example.com>", subject: "Quarterly report",
                                     from: "alice@example.com", to: "bob@example.com",
                                     dateMs: Int64(Date().timeIntervalSince1970 * 1000))
        _ = try await SearchIndex.shared.indexHeaders([record])

        let marker = Self.marker()
        let log = try await withDebugLog {
            _ = try await SearchIndex.shared.keywordSearch(query: marker)
        }
        try await SearchIndex.shared.removeMessages(contentKeys: [ContentKey(rawValue: hid)])
        #expect(log.contains("[SearchIndex] FTS-only args="), "the search's own line was not written: \(log)")
        #expect(!log.contains(marker), "the search query reached the log")
    }

    @Test("Indexing a chat turn logs its length, never its text")
    func chatTurnLogsNoText() async throws {
        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.prepareDatabase { db in
            if let sqliteConn = db.sqliteConnection {
                _ = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(sqliteConn))
            }
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }
        let pool = try DatabasePool(path: dir.appendingPathComponent("memory.db").path, configuration: config)
        try await MemoryIndex.shared._testInstallPool(pool)

        let marker = Self.marker()
        let text = "please remember \(marker) for later"
        let log = await withDebugLog {
            await MemoryIndex.shared.indexTurn(chatHistoryId: "turn-1", sessionId: "s1", role: "user",
                                               dateMs: Int64(Date().timeIntervalSince1970 * 1000), text: text)
        }
        // Torn down here, awaited, while this suite still holds the process-global lock.
        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        TestDatabaseTeardown.retire(pool: pool, directory: dir)

        #expect(log.contains("indexTurn WRITE id=turn-1"), "the turn's own line was not written: \(log)")
        #expect(log.contains("chars=\(text.count)"))
        #expect(!log.contains(marker), "the chat turn's text reached the log")
    }

    @Test("Removing a KB entry logs its length, never its text")
    func kbRemovalLogsNoText() async throws {
        let marker = Self.marker()
        let entry = "My code word is \(marker)."
        let log = await withDebugLog {
            let result = KBPatchApplier.applyKBPatch(content: "- I prefer formal emails.\n- \(entry)",
                                                     patchText: "DEL\n\(entry)")
            #expect(result?.contains(marker) == false, "the entry was not removed")
        }
        #expect(log.contains("Successfully removed content (len="), "the removal's own line was not written: \(log)")
        #expect(!log.contains(marker), "the KB entry reached the log")
    }

    @Test("A Google Calendar event search logs the query's length, never the query")
    func calendarSearchLogsNoQuery() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/events?", method: "GET", response: .json(raw: #"{"items": []}"#))
        let provider = GoogleCalendarProvider(accessToken: { _ in "fake-access-token" }, session: http.session)
        let marker = Self.marker()

        let log = try await withDebugLog {
            _ = try await provider.listEvents(calendarId: "primary", query: marker)
        }
        #expect(http.recordedCalls().count == 1, "the search request really went out")
        #expect(log.contains("queryLen=\(marker.count)"), "the search's own line was not written: \(log)")
        #expect(!log.contains(marker), "the calendar search query reached the log")
    }
    /// The errors a mail server's refusal of a recipient arrives as; each one's text names the address.
    private static func refusals(of address: String) -> [any Error] {
        [
            SMTPSendError(phase: .rcptTo, acceptance: .notAccepted,
                          reason: .reply(SMTPResponse(code: 550, message: "<\(address)> user unknown")),
                          rejectedRecipient: EmailAddress(address: address)),
            SMTPError.unexpectedResponse(SMTPResponse(code: 550, message: "<\(address)> user unknown")),
            SMTPError.invalidEmailAddress("Sam <\(address)>"),
        ]
    }

    @Test("A refused send logs the failure's kind and reply code, never the recipient; the Outbox row says it in plain words",
          arguments: 0..<3)
    func refusedSendLogsNoRecipient(which: Int) async throws {
        let address = "\(Self.marker())@example.com"
        let refusals = Self.refusals(of: address)
        try #require(refusals.indices.contains(which))
        let refusal = refusals[which]
        try #require(String(describing: refusal).contains(address), "the error no longer names the address")

        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "outbox-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        var message = OutboxMessage(
            accountId: account.id, draft: DraftMessage(to: [address], subject: "Hello", body: "Hello."))
        message.holdUntil = Date().addingTimeInterval(-60)
        let seeded = message
        try await pool.write { db in try seeded.insert(db) }
        let provider = MockEmailProvider()
        await provider.setSendThrows(refusal)

        // At most three drains end the row as failed; the one after them lists it as stuck.
        let log = try await withDebugLog {
            try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: provider) {
                for _ in 0..<4 {
                    try #require(await OutboxDrainLatch.waitForClear(), "an earlier drain still owns the outbox")
                    await AccountManager.shared.drainOutbox()
                }
                try #require(await OutboxDrainLatch.waitForClear(), "the last drain never let the outbox go")
            }
        }
        let row = try await pool.read { db in try OutboxMessage.fetchOne(db, key: seeded.id) }
        #expect(row?.status == OutboxStatus.failed.rawValue)
        #expect(row?.errorMessage == AccountManager.failedSendLine(refusal), "the Outbox row shows another line than this failure's")
        #expect(log.contains("Send failed for \(seeded.id): \(refusal.textFreeSummary)"), "the always-on line")
        #expect(log.contains("[Outbox] Send failed for \(seeded.id)"), "the debug line")
        #expect(log.contains("[Outbox] Stuck message: id=\(seeded.id)"), "the stuck line")
        #expect(!log.contains(address), "the recipient reached the log")
    }

    @Test("The log form of an error names its kind and the server's code, and holds none of its text")
    func textFreeSummaries() {
        let text = Self.marker()
        let reply = SMTPResponse(code: 550, message: text)
        func send(_ reason: SMTPSendError.Reason) -> SMTPSendError {
            SMTPSendError(phase: .data, acceptance: .notAccepted, reason: reason)
        }
        let cases: [(error: any Error, kind: String)] = [
            (send(.reply(reply)), "reply 550"), (send(.cancelled), "cancelled"), (send(.timedOut), "timedOut"),
            (send(.connectionLost), "connectionLost"), (send(.transport(text)), "transport"),
            (SMTPError.connectionFailed(text), "connectionFailed"), (SMTPError.invalidResponse(text), "invalidResponse"),
            (SMTPError.sendFailed(text), "sendFailed"), (SMTPError.authenticationFailed(text), "authenticationFailed"),
            (SMTPError.commandFailed(text), "commandFailed"), (SMTPError.invalidEmailAddress(text), "invalidEmailAddress"),
            (SMTPError.tlsFailed(text), "tlsFailed"),
            (SMTPError.messageTooLarge(messageSizeOctets: 2, maximumMessageSizeOctets: 1), "messageTooLarge"),
            (SMTPError.unexpectedResponse(reply), "unexpectedResponse 550"),
            (ProviderError.networkError(underlying: HTTPError.networkError(statusCode: 403)), "HTTP 403"),
            (ProviderError.networkError(underlying: HTTPError.networkErrorWithBody(statusCode: 400, body: Data(text.utf8))), "HTTP 400"),
            (HTTPError.invalidURL(text), "HTTPError"),
            (GoogleCalendarError.httpError(403, Data(text.utf8)), "HTTP 403"),
            (ExchangeCalendarError.httpError(404, Data(text.utf8)), "HTTP 404"),
            (CalDAVError.httpError(412, Data(text.utf8)), "HTTP 412"),
            (IMAPError.commandFailed(text), "IMAPError"), (Self.unsentRequest(text), "NSURLErrorDomain -1001"),
            (NSError(domain: "Example", code: 7, userInfo: [NSLocalizedDescriptionKey: text]), "Example 7"),
        ]
        for (error, kind) in cases {
            let summary = error.textFreeSummary
            #expect(summary.contains(kind), "\(kind): \(summary)")
            #expect(!summary.contains(text), "\(kind) carries the error's text")
        }
    }

    @Test("A calendar change the server refuses logs the failure's kind, never the server's words; the row keeps the status alone")
    func refusedCalendarChangeLogsNoServerText() async throws {
        let marker = Self.marker()
        let refusal = FakeHTTP.CannedResponse.json(
            raw: #"{"error":{"code":400,"message":"Invalid value \#(marker)"}}"#, statusCode: 400)
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        for method in ["GET", "DELETE"] { http.register(path: "/events", method: method, response: refusal) }
        let provider = GoogleCalendarProvider(accessToken: { _ in "fake-access-token" }, session: http.session)

        var rows: [PendingCalendarOperation] = []
        let log = try await withDebugLog {
            rows = try await drainCalendarOperation(
                type: .delete, accountId: "refused-calendar-log", eventId: "event1", calendarId: "primary",
                arguments: [:], provider: provider)
        }
        #expect(rows.count == 1 && rows.first?.status == PendingStatus.failed.rawValue)
        #expect(rows.first?.failureReason == "Google Calendar HTTP 400", "the assistant gets this reason: \(rows.first?.failureReason ?? "")")
        #expect(log.contains("TERMINAL") && log.contains(": refused reasonLen="), "the retirement's own line was not written")
        #expect(!log.contains(marker), "the server's words reached the log")
    }
    /// A request that never reached the server: its `URLError` prints the URL, search words included.
    private static func unsentRequest(_ text: String) -> URLError {
        URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://example.com/messages?q=\(text)") as Any])
    }

    @Test("A mail search that fails on the network logs the kind of failure, never the search in its URL")
    func failedMailSearchLogsNoQuery() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages", method: "GET", response: .transportError(.timedOut))
        let provider = GmailProvider(
            userEmail: "me@example.com", accessToken: { _ in "fake-access-token" }, session: http.session)
        let marker = Self.marker()

        let log = await withDebugLog {
            _ = await SearchView.remoteResults(
                accountId: "acc", accountEmail: "me@example.com", folderPath: "INBOX",
                fetch: { try await provider.search(
                    query: marker, folder: "INBOX", after: nil, before: nil, from: nil, to: nil) })
        }
        #expect(http.recordedCalls().contains { $0.url.contains(marker) }, "the search never went out")
        #expect(log.contains("[Search] Error searching me@example.com: "), "the failure's own line was not written: \(log)")
        #expect(!log.contains(marker), "the search reached the log")
    }

    @Test("A calendar search that fails on the network logs the kind of failure, never the search in its URL")
    func failedCalendarSearchLogsNoQuery() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/calendarList", method: "GET", response: .json(
            raw: #"{"items": [{"id": "primary", "summary": "Work", "primary": true, "selected": true, "accessRole": "owner"}]}"#))
        http.register(path: "/events", method: "GET", response: .transportError(.timedOut))
        let provider = GoogleCalendarProvider(accessToken: { _ in "fake-access-token" }, session: http.session)
        let account = Account(emailAddress: "me@example.com", displayName: "Me", provider: .gmail)
        let marker = Self.marker()

        let log = await withDebugLog {
            _ = await CalendarToolHelpers.fetchEventsFromAllCalendars(
                backends: [(provider: provider, account: account)], timeMin: .distantPast, timeMax: .distantFuture, timeZone: .gmt, query: marker)
        }
        #expect(http.recordedCalls().contains { $0.url.contains(marker) }, "the search never went out")
        #expect(log.contains("listEvents FAILED for calendar main=true "), "the failure's own line was not written: \(log)")
        #expect(!log.contains(marker), "the calendar search reached the log")
    }

    private struct FailingTool: AgentTool {
        let name = "failing_tool"
        let error: any Error
        func execute(arguments: [String: JSONValue]) async throws -> String { throw error }
    }

    @Test("An assistant tool that fails logs the kind of failure, never the error's text")
    func failedToolLogsNoErrorText() async {
        let marker = Self.marker()
        let registry = ToolRegistry()
        await registry.register(FailingTool(error: Self.unsentRequest(marker)))
        let log = await withDebugLog {
            let result = await registry.execute(name: "failing_tool", arguments: [:])
            #expect(!result.ok)
        }
        #expect(log.contains("Tool 'failing_tool' failed: \(NSURLErrorDomain) \(NSURLErrorTimedOut)"), "\(log)")
        #expect(!log.contains(marker), "the tool's error text reached the log")
    }
    // MARK: - Refused logins

    /// A refused login with two markers in the server's text.
    private struct Refusal {
        let first = DebugLogsNoUserTextBehaviourTests.marker()
        let second = DebugLogsNoUserTextBehaviourTests.marker()
        func message(code: String) -> String { "\(code) refused \(first) \(second)" }
        func isAbsent(from log: String) -> Bool { !log.contains(first) && !log.contains(second) }
    }

    /// Until `condition` holds, or `seconds` pass.
    private func eventually(seconds: Double = 10, _ condition: () async -> Bool) async throws -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    private func withIMAPServer(_ body: (FakeIMAPServer, IMAPProvider) async throws -> Void) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": []])
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        do { try await body(server, provider) } catch {
            await provider.stopIdle()
            try? await provider.disconnect()
            throw error
        }
        await provider.stopIdle()
        try? await provider.disconnect()
    }

    @Test("A refused login is logged by its code, by the login and by a later line that prints the error",
          arguments: ["[UNAVAILABLE]", "[AUTHENTICATIONFAILED]", ""])
    func refusedLoginLogsItsCode(code: String) async throws {
        let refusal = Refusal()
        let name = code.isEmpty ? "no code" : String(code.dropFirst().dropLast())
        try await withIMAPServer { server, provider in
            server.failNextCommand(containing: "LOGIN", message: refusal.message(code: code))
            let log = await withDebugLog {
                do {
                    try await provider.connect()
                    Issue.record("the refusal never reached the caller")
                } catch {
                    // The caller still has the server's words; only the log leaves them out.
                    #expect(String(describing: error).contains(refusal.first))
                    BackgroundSyncLogger.logDebug("[Sync] Error: \(error) — retrying")
                    BackgroundSyncLogger.logError("Sync failed: \(error.localizedDescription)", source: "sync")
                }
            }
            #expect(log.contains(code == "[UNAVAILABLE]" ? "login refused for now: \(name)" : "login refused (credentials): \(name)"), "\(log)")
            #expect(log.contains("[Sync] Error: Login failed: \(name)"), "\(log)")
            #expect(log.contains("Sync failed: Login failed: \(name)"), "\(log)")
            #expect(refusal.isAbsent(from: log), "the server's words reached the log")
        }
    }

    @Test("IDLE logs a refused login by its code, at its own login and at one repeated inside a command", arguments: [false, true])
    func refusedIdleLoginLogsItsCode(insideACommand: Bool) async throws {
        let refusal = Refusal()
        try await withIMAPServer { server, provider in
            if insideACommand {
                await provider.setIdleLaunchPlantRaceTestHookForTesting {
                    server.failNextCommand(containing: "LOGIN", message: refusal.message(code: "[UNAVAILABLE]"))
                    server.dropLastLoggedInSession()
                    // Long enough for the client to see the connection closed.
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } else {
                server.failNextCommand(containing: "LOGIN", message: refusal.message(code: "[UNAVAILABLE]"))
            }
            let line = insideACommand ? "[IMAP:IDLE] Error: " : "[IMAP:IDLE] Error creating IDLE connection: "
            let log = try await withDebugLog {
                await provider.startIdle { _, _ in }
                let written = try await eventually { AppLogStore.read().contains(line) }
                #expect(written, "IDLE never logged the refusal")
                await provider.stopIdle()
            }
            await provider.setIdleLaunchPlantRaceTestHookForTesting(nil)
            #expect(server.consumedInjectedFailureCount() >= 1, "the server never refused a login")
            #expect(log.contains("\(line)Login failed: UNAVAILABLE"), "\(log)")
            #expect(refusal.isAbsent(from: log), "the server's words reached the log")
        }
    }

    /// Runs `body` with the extension's log file on, and returns that file and what the
    /// extension wrote to the system log, once that holds `line`.
    private func extensionLogs(
        until line: String, _ body: () async throws -> Void
    ) async throws -> (file: String, system: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nselog_\(UUID().uuidString).log")
        NSELogStore._resetForTesting()
        NSELogStore.fileURLOverride.withLock { $0 = url }
        NSELogStore.enabledOverride.withLock { $0 = true }
        defer {
            NSELogStore._resetForTesting()
            try? FileManager.default.removeItem(at: url)
        }
        let start = Date()
        try await body()
        let file = NSELogStore.read()
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        func systemLog() throws -> String {
            try store.getEntries(at: store.position(date: start.addingTimeInterval(-1)),
                                 matching: NSPredicate(format: "subsystem == %@", "ai.tabmail.ios.NotificationService"))
                .map(\.composedMessage).joined(separator: "\n")
        }
        let written = try await eventually { (try? systemLog().contains(line)) ?? false }
        #expect(written, "the line never reached the system log")
        return (file, try systemLog())
    }

    @Test("The notification extension logs a refused login by its code, in the system log and in its own file")
    func refusedExtensionLoginLogsItsCode() async throws {
        let refusal = Refusal()
        let server = FakeIMAPServer(mailboxes: ["INBOX": []])
        try server.start()
        defer { server.stop() }
        server.failNextCommand(containing: "LOGIN", message: refusal.message(code: "[AUTHENTICATIONFAILED]"))
        let line = "NSE IMAP login failed — auth rejected or server error: Login failed: AUTHENTICATIONFAILED"
        let logs = try await extensionLogs(until: line) {
            let fetched = await NSEIMAPConnection.fetchFromPlainTextTestServer(
                accountId: "acc", host: "127.0.0.1", port: server.port,
                username: server.username, password: server.password, rfc822MessageId: "<one@example.com>")
            #expect(fetched == nil)
        }
        #expect(logs.file.contains(line), "\(logs.file)")
        #expect(refusal.isAbsent(from: logs.file), "the server's words reached the extension's file")
        #expect(refusal.isAbsent(from: logs.system), "the server's words reached the system log")
    }

    @Test("An error line of the notification extension names a refused login by its code, in the system log and in its own file")
    func extensionErrorLineLogsTheCode() async throws {
        let refusal = Refusal()
        let line = "Database error: Login failed: AUTHENTICATIONFAILED"
        let logs = try await extensionLogs(until: line) {
            NSELog.error("Database error: Login failed: no(\(refusal.message(code: "[AUTHENTICATIONFAILED]")))")
        }
        #expect(logs.file.contains(line), "\(logs.file)")
        #expect(refusal.isAbsent(from: logs.file), "the server's words reached the extension's file")
        #expect(refusal.isAbsent(from: logs.system), "the server's words reached the system log")
    }

    /// `text` as the mail library prints the bytes of an answer it cannot read.
    private static func hex(_ text: String) -> String { text.utf8.map { String(format: "%02x", $0) }.joined() }

    @Test("A mail answer the app cannot read is logged by its length")
    func unreadableAnswerLogsItsLength() async throws {
        let marker = Self.marker()
        try await withIMAPServer { server, provider in
            server.answerNextCommandUndecodable(containing: "LOGIN", uid: marker)
            let log = await withDebugLog {
                do {
                    try await provider.connect()
                    Issue.record("the unreadable answer never reached the caller")
                } catch {
                    // The caller still has the whole error; only the log leaves the bytes out.
                    #expect(String(describing: error).contains(Self.hex(marker)))
                    BackgroundSyncLogger.logDebug("[Sync] Error: \(error)")
                    BackgroundSyncLogger.logError("Sync failed: \(error)", source: "sync")
                }
            }
            for line in ["[Sync] Error: ", "Sync failed: "] {
                let written = log.components(separatedBy: "\n").first { $0.contains(line) } ?? ""
                #expect(written.contains("IMAPDecoderError(parserError: ") && written.contains(" bytes)"), "\(log)")
            }
            #expect(!log.lowercased().contains(marker) && !log.contains(Self.hex(marker)), "the answer's bytes reached the log")
        }
    }

    @Test("The notification extension logs an unreadable mail answer by its length, in the system log and in its own file")
    func unreadableExtensionAnswerLogsItsLength() async throws {
        let marker = Self.marker()
        let message = FakeIMAPServer.makeMessage(uid: 1, rfc822Text: """
            From: alice@example.com
            To: bob@example.com
            Subject: Hello
            Date: \(EmailDateParsing.rfc2822.string(from: Date()))
            Message-ID: <one@example.com>

            Hello.
            """)
        let server = FakeIMAPServer(mailboxes: ["INBOX": [message]])
        try server.start()
        defer { server.stop() }
        server.answerNextCommandUndecodable(containing: "UID FETCH", uid: marker)
        let line = "NSE IMAP SEARCH (bracketed) failed: "
        let logs = try await extensionLogs(until: line) {
            _ = await NSEIMAPConnection.fetchFromPlainTextTestServer(
                accountId: "acc", host: "127.0.0.1", port: server.port,
                username: server.username, password: server.password, rfc822MessageId: "<one@example.com>")
        }
        #expect(server.malformedAnswersSent() == 1, "the server never sent the unreadable answer")
        for log in [logs.file, logs.system] {
            let written = log.components(separatedBy: "\n").first { $0.contains(line) } ?? ""
            #expect(written.contains("IMAPDecoderError(parserError: ") && written.contains(" bytes)"), "\(log)")
            #expect(!log.lowercased().contains(marker) && !log.contains(Self.hex(marker)), "the answer's bytes reached the log")
        }
    }

    @Test("The notification extension shortens the account address in the system log and keeps it in its own file")
    func extensionShortensTheAccountAddress() async throws {
        let name = Self.marker()
        let address = "\(name)@example.com"
        let logs = try await extensionLogs(until: "for \(name.prefix(1))…@example.com again") {
            NSELog.step("NSE FAIL: no accountId for \(address) again", account: address)
            NSELog.step("NSE step0: no address")
        }
        #expect(logs.file.contains("NSE FAIL: no accountId for \(address) again"), "\(logs.file)")
        #expect(logs.system.contains("NSE step0: no address"), "\(logs.system)")
        #expect(!logs.system.contains(name), "the address reached the system log")
        for (address, short) in [("a@example.com", "a…@example.com"), ("@example.com", "…"), ("name", "…"), ("", "…")] {
            #expect(NSELog.shortAddress(address) == short)
        }
    }

    @Test("A login refused by the sending server is logged by kind, in the Outbox and in a line that prints the error")
    func refusedSendLoginLogsItsKind() async throws {
        let refusal = Refusal()
        let error = SMTPError.authenticationFailed("PLAIN: 5.7.8 \(refusal.message(code: ""))")
        #expect(error.textFreeSummary == "SMTPError authenticationFailed")
        let log = await withDebugLog {
            BackgroundSyncLogger.logDebug("[Outbox] later line: \(error)")
            BackgroundSyncLogger.logError("wrapped: \(ProviderError.networkError(underlying: error))", source: "outbox")
        }
        #expect(log.contains("[Outbox] later line: SMTP authentication failed: no code"), "\(log)")
        #expect(log.contains("wrapped: "), "\(log)")
        #expect(refusal.isAbsent(from: log), "the server's words reached the log")
    }

    @Test("A line with no server text is written as it is")
    func otherLinesAreUnchanged() {
        for line in ["[IMAP] SELECT failed: Command failed: no([TRYCREATE] x)", "NSE IMAP login failed — server unreachable: timed out",
                     "[IMAP] login failed: timed out, 3 accounts left", "Authentication failed. Please check your credentials.",
                     "login failed", "[Body] fetched [INBOX] part [1.2] (4096 bytes)", "[Body] stored (12 bytes) hint: none", ""] {
            #expect(IMAPResponseText.withoutServerText(line) == line)
        }
        #expect(IMAPResponseText.withoutServerText("a Login failed: bad([LIMIT] x) b Authentication failed: y")
                == "a Login failed: LIMIT")
        #expect(IMAPResponseText.withoutServerText(
            #"IMAPDecoderError(parserError: P.ParserError(hint: "found \"x\", y", file: "P/G.swift", line: 9), buffer: [2a20...0d0a](97 bytes)) [](0 bytes)"#)
            == #"IMAPDecoderError(parserError: P.ParserError(file: "P/G.swift", line: 9), buffer: (97 bytes)) (0 bytes)"#)
    }
}
