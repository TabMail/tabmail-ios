/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
import UserNotifications
@testable import TabMail

/// The extension reads a peer's probe answer in the shape the relay sends and the app reads (`AICacheResult`): the
/// summary's texts as stored with their entries inside it (`values`), and the action. Every shared probe vector's
/// answer goes through the extension's reader and must give the record the app keeps for it (the summary fields the
/// extension stages); the cached reply is not staged by the extension, so an answer with only a reply is no hit.
@Suite("NSE AI-cache probe reads the relay's answer shape")
struct NSEAICacheProbeAnswerTests {
    nonisolated static let probeIDs: [String] = DeviceSyncSharedFiles.probeCases.map { $0["id"] as! String }
    static let key = "acc1:INBOX:m1@example.com"
    /// An address as the peer's AI answered it, a backslash before each bracket, and as the email has it.
    static let answered = #"https://en.example.org/wiki/Name_\(city\)"#
    static let exact = "https://en.example.org/wiki/Name_(city)"

    private static func staged(_ queue: DatabaseQueue, id: String) throws -> NSEDataBridge.StagedMessage {
        let row = try #require(try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM nse_processed_message WHERE id = ?", arguments: [id])
        })
        return NSEDataBridge.StagedMessage(row: row)
    }

    private static func body(_ answer: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["results": [key: answer]])
    }

    @Test("Every shared probe vector reads as the app keeps it", arguments: probeIDs)
    func vector(id: String) throws {
        let vector = try #require(DeviceSyncSharedFiles.probeCases.first { $0["id"] as? String == id })
        let answer = try #require(vector["answer"] as? [String: Any])
        let kept = try #require(vector["kept"] as? [String: Any])
        let hit = NSEAICacheProbe.hit(in: try Self.body(answer), key: Self.key)
        guard let expected = kept["summary"] as? [String: Any] else {
            // No summary and (in the shared vectors) no action: nothing for the extension to stage.
            #expect(hit == nil)
            return
        }
        let read = try #require(hit)
        let reminder = expected["reminder"] as? [String: Any]
        #expect(read.summaryBlurb == expected["blurb"] as? String, "blurb")
        #expect(read.summaryTodos == expected["todos"] as? String, "todos")
        #expect(read.reminderDate == reminder?["dueDate"] as? String, "reminder date")
        #expect(read.reminderTime == reminder?["dueTime"] as? String, "reminder time")
        #expect(read.reminderContent == reminder?["content"] as? String, "reminder content")
        #expect(read.values == PrivacyValues(parsed: expected["values"]), "values")
        #expect(read.actionTag == nil, "action")
    }

    @Test("The action is read from `action`, with or without a summary")
    func action() throws {
        let alone = try #require(NSEAICacheProbe.hit(in: try Self.body(["action": "reply"]), key: Self.key))
        #expect(alone.actionTag == "reply")
        #expect(alone.summaryBlurb == nil)
        let both = try #require(NSEAICacheProbe.hit(
            in: try Self.body(["summary": ["blurb": "A plain summary.", "values": []], "action": "none"]), key: Self.key))
        #expect(both.actionTag == "none")
        #expect(both.summaryBlurb == "A plain summary.")
    }

    @Test("No answer for the key, or an answer with neither a summary nor an action, is no hit")
    func noHit() throws {
        #expect(NSEAICacheProbe.hit(in: try JSONSerialization.data(withJSONObject: ["results": [:]]), key: Self.key) == nil)
        #expect(NSEAICacheProbe.hit(in: try Self.body(["reply": "A plain reply.", "replyValues": []]), key: Self.key) == nil)
        #expect(NSEAICacheProbe.hit(in: Data("not json".utf8), key: Self.key) == nil)
    }

    @Test("The banner shows the summary with its hidden values; the staged text keeps the tokens")
    func bannerShowsValues() throws {
        let vector = try #require(DeviceSyncSharedFiles.probeCases.first { $0["id"] as? String == "summary-with-entries" })
        let answer = try #require(vector["answer"])
        let hit = try #require(NSEAICacheProbe.hit(in: try Self.body(answer), key: Self.key))
        #expect(hit.summaryBlurb == "Your code is [CODE_a1b2c3d4e5].")
        #expect(hit.shown(hit.summaryBlurb) == "Your code is 482193.")
        #expect(PrivacyValues(json: hit.values.json) == hit.values)
    }

    /// The whole extension path: a Gmail push through `NotificationService.didReceive` with Device Sync on, a peer
    /// that has the message's summary and action, and what the user sees and the merge reads. The probe asks by the
    /// bare Message-ID (the key every peer answers by), the banner shows the summary (or its reminder, with its due
    /// date and time) with the hidden values, a reply action rings and a missing action stays quiet as for the
    /// extension's own run, the staged row keeps the stored texts with their entries and is complete only with both
    /// a summary and an action, and no AI request is sent.
    @MainActor
    @Test("A peer's answer reaches the banner decoded and the staged row as stored, with no AI request",
          arguments: ["reply", "reply-with-reminder", "summary-only"])
    func peerHitThroughTheExtension(answerCase: String) async throws {
        let withReminder = answerCase == "reply-with-reminder"
        let action: String? = answerCase == "summary-only" ? nil : "reply"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stagingPath = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: stagingPath))
        let queue = try DatabaseQueue(path: stagingPath)
        // The extension opens its own connection to the staging file, owned by work this test
        // cannot close; the directory goes once every connection to it is gone.
        defer { TestDatabaseTeardown.registerForProcessExit(pools: [], queues: [queue], directory: dir) }
        let accountId = "nse-peer-" + UUID().uuidString
        let suiteName = "nse-peer." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let store = ProviderCredentialStore.shared
        let h = CredentialTestHarness()
        let http = FakeHTTP.Scenario()
        defer {
            http.close()
            try? store.remove(accountId: accountId)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        try store.install(accountId: accountId, tokens: .init(accessToken: "synthetic-access",
            refreshToken: "synthetic-refresh", expiresAt: Date().addingTimeInterval(3600)))
        try h.sessions.installNewSession(CredentialTestHarness.sessionData(access: "synthetic-backend", expired: false))
        defaults.set("{\"user@example.com\":\"\(accountId)\"}", forKey: SharedNSEData.accountMapKey)
        defaults.set(true, forKey: SharedNSEData.deviceSyncEnabledKey)
        AIConsentPolicy.recordChoice(aiEnabled: true, in: defaults)

        let body = Data("Your code is 482913.".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let message = """
        {"id": "synthetic-message", "threadId": "synthetic-thread",
         "internalDate": "\(Int(Date().timeIntervalSince1970 * 1000))", "labelIds": ["INBOX", "UNREAD"],
         "snippet": "Your code",
         "payload": {"mimeType": "text/plain",
           "headers": [{"name": "Subject", "value": "Code"}, {"name": "From", "value": "Sender <sender@example.com>"},
                       {"name": "To", "value": "user@example.com"}, {"name": "Message-ID", "value": "<code-1@example.com>"}],
           "body": {"size": 20, "data": "\(body)"}}}
        """
        http.register(path: "/messages/synthetic-message", response: .json(raw: message))

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dueDate = formatter.string(from: Date().addingTimeInterval(3 * 86_400))
        let values = PrivacyValues([NSEStoredSummaryValuesTests.code])
        var summary: [String: Any] = [
            "blurb": "Your code is [CODE_k3m9q2x7wd]. \(Self.answered)", "todos": "- Enter [CODE_k3m9q2x7wd]",
            "values": [["kind": "CODE", "id": "k3m9q2x7wd", "value": "482913"]],
        ]
        if withReminder {
            summary["reminderDate"] = dueDate
            summary["reminderTime"] = "14:30"
            summary["reminderContent"] = "Enter [CODE_k3m9q2x7wd] by then. \(Self.answered)"
        }
        var hit: [String: Any] = ["summary": summary]
        if let action { hit["action"] = action }
        let answer = try JSONSerialization.data(withJSONObject: ["results": ["code-1@example.com": hit]])
        let probedKeys = Mutex<[[String]]>([])
        let probe: NSEAICacheProbe.Transport = { request in
            let sent = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            probedKeys.withLock { $0.append(sent?["keys"] as? [String] ?? []) }
            return (answer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let aiRequests = Mutex(0)
        let backend: NSETokenManager.DataForRequest = { request in
            aiRequests.withLock { $0 += 1 }
            throw URLError(.notConnectedToInternet)
        }
        let refresh: NSEAuthSource.Transport = { _ in throw URLError(.notConnectedToInternet) }

        let delivered = CredentialTestLatch()
        let shown = Mutex<String?>(nil)
        let rang = Mutex<(level: UNNotificationInterruptionLevel, sound: Bool)?>(nil)
        let service = NotificationService()
        let content = UNMutableNotificationContent()
        content.title = "New Email"
        content.userInfo = ["provider": "gmail", "accountEmail": "user@example.com", "messageId": "synthetic-message"]
        await SharedNSEData.$suiteOverride.withValue(.init(defaults: defaults)) {
            await NSETokenManager.$storeOverride.withValue(h.sessions) {
                await AuthedHTTP.$sessionOverride.withValue(http.session) {
                    await NSEAuthSource.$transport.withValue(refresh) {
                        await BackendNSEClient.$transport.withValue(backend) {
                            await NSEAICacheProbe.$transport.withValue(probe) {
                                await NotificationService.$stagingPathOverride.withValue(stagingPath) {
                                    await NotificationService.$visualCapability.withValue({ true }) {
                                        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { @Sendable result in
                                            let text = result.body
                                            let delivery = (level: result.interruptionLevel, sound: result.sound != nil)
                                            shown.withLock { $0 = text }
                                            rang.withLock { $0 = delivery }
                                            Task { await delivered.signal() }
                                        }
                                        await delivered.wait()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        service.serviceExtensionTimeWillExpire()

        #expect(probedKeys.withLock { $0 } == [["code-1@example.com"]], "the probe asks by the bare Message-ID")
        #expect(aiRequests.withLock { $0 } == 0, "a peer hit sends no AI request")
        let banner = try #require(shown.withLock { $0 })
        if withReminder {
            #expect(banner.hasSuffix(" at 14:30 \u{2014} Enter 482913 by then. \(Self.exact)"), "banner: \(banner)")
        } else {
            #expect(banner == "Your code is 482913. \(Self.exact)")
        }
        #expect(!banner.contains("[CODE_"))
        let delivery = try #require(rang.withLock { $0 })
        #expect(delivery.level == (action == "reply" ? .active : .passive), "a reply rings; no action stays quiet")
        #expect(delivery.sound == (action == "reply"))
        let staged = try Self.staged(queue, id: "\(accountId):synthetic-message")
        #expect(staged.summaryBlurb == "Your code is [CODE_k3m9q2x7wd]. \(Self.answered)")
        #expect(staged.summaryTodos == "- Enter [CODE_k3m9q2x7wd]")
        #expect(staged.reminderContent == (withReminder ? "Enter [CODE_k3m9q2x7wd] by then. \(Self.answered)" : nil))
        #expect(staged.reminderDate == (withReminder ? dueDate : nil))
        #expect(staged.reminderTime == (withReminder ? "14:30" : nil))
        #expect(staged.actionTag == action)
        #expect(staged.aiCompleted == (action != nil), "complete only with both a summary and an action")
        #expect(staged.notified == (action == "reply"), "notified records the ring")
        #expect(PrivacyValues(json: staged.privacyValues) == values)
    }
}
