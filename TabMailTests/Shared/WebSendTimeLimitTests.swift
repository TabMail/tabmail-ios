/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// How long a web request may take (#2169).
///
/// THE SYSTEM PROPERTY: an email that is still going out over a slow connection is never ended by a limit on the whole
/// request; one whose connection stands still is. No other request gets more time than before.
@Suite("Web sends: a slow upload that moves is never cut off")
struct WebSendTimeLimitTests {
    // MARK: - A real connection, with short stand-in limits

    /// Takes a request's body in pieces with a pause before each, then answers 200; or takes nothing and says nothing.
    private final class SlowServer: Sendable {
        let port: UInt16
        private let listener: Int32

        init(pieces: Int, pause: TimeInterval, answers: Bool) throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let isUp = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, length) == 0 && listen(listener, 5) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            guard isUp else { throw POSIXError(.EADDRNOTAVAIL) }
            self.listener = listener
            port = UInt16(bigEndian: address.sin_port)
            DispatchQueue.global().async {
                while case let client = accept(listener, nil, nil), client >= 0 {
                    var noSignal: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
                    Self.serve(client, pieces: pieces, pause: pause, answers: answers)
                    close(client)
                }
            }
        }

        private static func serve(_ client: Int32, pieces: Int, pause: TimeInterval, answers: Bool) {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let piece = WebSendTimeLimitTests.bodySize / pieces
            var head = Data(), received = 0, pausedAt = 0
            guard answers else {
                // Holds the connection open until the client gives up.
                while recv(client, &chunk, chunk.count, 0) > 0 {}
                return
            }
            while received < WebSendTimeLimitTests.bodySize {
                let count = recv(client, &chunk, chunk.count, 0)
                guard count > 0 else { return }
                if received == 0 {
                    head.append(contentsOf: chunk[..<count])
                    guard let end = head.range(of: Data("\r\n\r\n".utf8)) else { continue }
                    received = head.count - end.upperBound
                } else {
                    received += count
                }
                if received / piece > pausedAt {
                    pausedAt = received / piece
                    Thread.sleep(forTimeInterval: pause)
                }
            }
            let answer = Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
            _ = Darwin.send(client, answer, answer.count, 0)
        }

        func stop() { close(listener) }
    }

    private static let bodySize = 8_000_000

    private static func send(on session: URLSession, port: UInt16) async throws -> Int {
        try await performHTTPRequest(
            url: "http://127.0.0.1:\(port)/send", method: "POST", body: Data(count: bodySize), token: "t", session: session
        ).statusCode
    }

    private static func session(total: TimeInterval, idle: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = total
        config.timeoutIntervalForRequest = idle
        return URLSession(configuration: config)
    }

    @Test("An upload that moves slowly past the limit on the whole request is cut off with it, and arrives without it")
    func slowUploadArrives() async throws {
        let server = try SlowServer(pieces: 8, pause: 0.4, answers: true)
        defer { server.stop() }
        let limited = Self.session(total: 1, idle: 60)
        defer { limited.invalidateAndCancel() }
        let error = await #expect(throws: URLError.self, "control: the total limit ends it") {
            _ = try await Self.send(on: limited, port: server.port)
        }
        #expect(error?.code == .timedOut)

        let unlimited = withoutTotalLimit(limited)
        defer { unlimited.invalidateAndCancel() }
        let started = Date()
        #expect(try await Self.send(on: unlimited, port: server.port) == 200)
        #expect(Date().timeIntervalSince(started) > 1, "control: it took longer than the limit it doesn't have")
    }

    @Test("A connection that stands still still ends")
    func stillConnectionEnds() async throws {
        let server = try SlowServer(pieces: 1, pause: 0, answers: false)
        defer { server.stop() }
        let limited = Self.session(total: 60, idle: 1)
        let unlimited = withoutTotalLimit(limited)
        defer { unlimited.invalidateAndCancel(); limited.invalidateAndCancel() }
        let error = await #expect(throws: URLError.self) { _ = try await Self.send(on: unlimited, port: server.port) }
        #expect(error?.code == .timedOut)
    }

    @Test("The longer wait of a send beats the session's own shorter one", arguments: [true, false])
    func longerWait(sends: Bool) async throws {
        let server = try SlowServer(pieces: 1, pause: 3, answers: true)
        defer { server.stop() }
        let impatient = Self.session(total: 60, idle: 1)
        defer { impatient.invalidateAndCancel() }
        let status = await AuthedHTTP.$sendsEmail.withValue(sends) {
            try? await Self.send(on: impatient, port: server.port)
        }
        #expect(status == (sends ? 200 : nil))
    }

    /// Production gives its requests no session, so this is what a user's send goes out on.
    @Test("Without a session of its own a send goes out on the one without the total limit, any other request on the shared one",
          arguments: [true, false])
    func goesOutOn(sends: Bool) async throws {
        let server = try SlowServer(pieces: 1, pause: 0, answers: false)
        defer { server.stop() }
        let http = AuthedHTTP(
            auth: AccountAuthSource(accountId: "user@example.com", accessToken: { _ in "token" }), retry: .gmail)
        let url = "http://127.0.0.1:\(server.port)/send"
        let request = AuthedHTTP.$sendsEmail.withValue(sends) { Task { try await http.post(url, body: Data("{}".utf8)) } }
        func isOn(_ session: URLSession) async -> Bool {
            await session.allTasks.contains { $0.originalRequest?.url?.absoluteString == url }
        }
        let (expected, other) = sends
            ? (sendingEphemeralSession, sharedEphemeralSession) : (sharedEphemeralSession, sendingEphemeralSession)
        let end = Date().addingTimeInterval(10)
        var isThere = await isOn(expected)
        while !isThere, Date() < end {
            try await Task.sleep(for: .milliseconds(20))
            isThere = await isOn(expected)
        }
        let isOnOther = await isOn(other)
        #expect(isThere)
        #expect(!isOnOther)
        request.cancel()
        _ = await request.result
    }

    // MARK: - Which session and limits a request gets

    @Test("The session for sends has the shared one's settings, except for the limit on the whole request")
    func sessionSettings() {
        let shared = sharedEphemeralSession.configuration, sending = sendingEphemeralSession.configuration
        #expect(shared.timeoutIntervalForResource == HTTPConfig.sharedResourceTimeoutSeconds)
        #expect(sending.timeoutIntervalForResource > 24 * 60 * 60)
        #expect(sending.timeoutIntervalForRequest == shared.timeoutIntervalForRequest)
        #expect(sending.waitsForConnectivity == shared.waitsForConnectivity)
        #expect(sending.urlCache === shared.urlCache)
        #expect(sending.httpCookieStorage === shared.httpCookieStorage)
        #expect(sending.urlCredentialStorage === shared.urlCredentialStorage)
        #expect(HTTPConfig.sendIdleTimeoutSeconds == 180)
    }

    @Test("Only a request with a body inside a send gets that session and the longer wait",
          arguments: [(true, true), (true, false), (false, true), (false, false)])
    func choice(sends: Bool, hasBody: Bool) throws {
        var request = URLRequest(url: try #require(URL(string: "https://example.com")))
        // An empty body counts: Outlook's last request of a send has one.
        request.httpBody = hasBody ? Data() : nil
        let usual = request.timeoutInterval
        let chosen = AuthedHTTP.$sendsEmail.withValue(sends) { sessionForRequest(&request, given: nil) }
        let isSend = sends && hasBody
        let expected = isSend ? sendingEphemeralSession : sharedEphemeralSession
        #expect(chosen === expected)
        #expect(request.timeoutInterval == (isSend ? HTTPConfig.sendIdleTimeoutSeconds : usual))
    }

    // MARK: - The providers' requests

    private final class Limits: Sendable {
        private let seen = Mutex<[String: Set<TimeInterval>]>([:])
        func note(_ step: String, _ request: FakeHTTP.Request) {
            seen.withLock { _ = $0[step, default: []].insert(request.timeout) }
        }
        var all: [String: Set<TimeInterval>] { seen.withLock { $0 } }
    }

    private static let usual: Set<TimeInterval> = [60]
    private static let ofASend: Set<TimeInterval> = [HTTPConfig.sendIdleTimeoutSeconds]

    /// A mailbox that takes a draft, its files (one of them in ranges) and the send, or refuses the send.
    private static func outlook(
        _ http: FakeHTTP.Scenario, limits: Limits, sendStatus: Int = 202, ownSession: Bool = true
    ) -> ExchangeProvider {
        func register(_ step: String, _ path: String, _ method: String, _ answer: FakeHTTP.CannedResponse) {
            http.register(path: path, method: method) { limits.note(step, $0); return answer }
        }
        register("send", "/sendMail", "POST", .raw(statusCode: sendStatus))
        register("create", "/mailFolders/drafts/messages", "POST", .json(raw: #"{"id":"g1"}"#, statusCode: 201))
        register("list", "/messages/g1/attachments", "GET", .json(raw: #"{"value":[]}"#))
        register("file", "/messages/g1/attachments", "POST", .json(raw: #"{"id":"a1"}"#, statusCode: 201))
        register("session", "/messages/g1/attachments/createUploadSession", "POST",
                 .json(raw: #"{"uploadUrl":"https://outlook.office.com/upload/1"}"#, statusCode: 201))
        http.register(path: "/upload/1", method: "PUT") { request in
            limits.note("range", request)
            let range = request.header("Content-Range")?.dropFirst("bytes ".count).split(whereSeparator: { "-/".contains($0) }) ?? []
            let isLast = range.count == 3 && Int(range[1]).map { $0 + 1 } == Int(range[2])
            return .json(raw: "{}", statusCode: isLast ? 201 : 200)
        }
        register("send", "/messages/g1/send", "POST", .raw(statusCode: sendStatus))
        register("cleanup", "/messages/g1", "DELETE", .status(204))
        return ExchangeProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: ownSession ? http.session : nil)
    }

    private static func draft(files: Bool) -> DraftMessage {
        let large = max(ExchangeDraftConfig.singlePostAttachmentLimitBytes, ExchangeDraftConfig.uploadChunkBytes) + 1
        return DraftMessage(to: ["recipient@example.com"], subject: "Slow", body: "Body", attachments: files ? [
            DraftAttachment(filename: "small.txt", mimeType: "text/plain", data: Data("small".utf8)),
            DraftAttachment(filename: "large.bin", mimeType: "application/octet-stream", data: Data(count: large)),
        ] : [])
    }

    // Without a session of its own, as in production, each request's session is chosen where it goes out.
    @Test("Outlook: every request that carries the email or its files gets the limits of a send; the rest keep theirs",
          arguments: [true, false])
    func outlookSend(ownSession: Bool) async throws {
        let http = FakeHTTP.Scenario(), limits = Limits()
        defer { http.close() }
        _ = try await AuthedHTTP.$sessionOverride.withValue(ownSession ? nil : http.session) {
            try await Self.outlook(http, limits: limits, ownSession: ownSession).send(draft: Self.draft(files: true))
        }
        #expect(limits.all == [
            "create": Self.ofASend, "file": Self.ofASend, "session": Self.ofASend, "range": Self.ofASend,
            "send": Self.ofASend, "list": Self.usual,
        ])
    }

    @Test("Outlook: a send without files gets them; removing the copy of a refused send doesn't", arguments: [false, true])
    func outlookOtherSends(refusedWithFiles: Bool) async throws {
        let http = FakeHTTP.Scenario(), limits = Limits()
        defer { http.close() }
        let provider = Self.outlook(http, limits: limits, sendStatus: refusedWithFiles ? 400 : 202)
        if refusedWithFiles {
            await #expect(throws: ProviderError.self) { _ = try await provider.send(draft: Self.draft(files: true)) }
            #expect(limits.all["cleanup"] == Self.usual)
        } else {
            _ = try await provider.send(draft: Self.draft(files: false))
        }
        #expect(limits.all["send"] == Self.ofASend)
    }

    @Test("Outlook: saving a draft with the same files gets the limits of a send, also when it is saved again")
    func outlookDraft() async throws {
        let http = FakeHTTP.Scenario(), limits = Limits()
        defer { http.close() }
        http.register(path: "/messages/g1", method: "PATCH") {
            limits.note("change", $0)
            return .json(raw: #"{"id":"g1"}"#)
        }
        let provider = Self.outlook(http, limits: limits)
        _ = try await provider.saveDraft(Self.draft(files: true), existingIdentity: nil, draftsFolderPath: "Drafts")
        let first = limits.all
        #expect(first == [
            "create": Self.ofASend, "file": Self.ofASend, "session": Self.ofASend, "range": Self.ofASend, "list": Self.usual,
        ])
        _ = try await provider.saveDraft(
            Self.draft(files: true), existingIdentity: .outlook(graphId: "g1"), draftsFolderPath: "Drafts")
        #expect(limits.all == first.merging(["change": Self.ofASend]) { old, _ in old })
    }

    @Test("Gmail: the send and saving a draft get the limits of a send")
    func gmail() async throws {
        let http = FakeHTTP.Scenario(), limits = Limits()
        defer { http.close() }
        http.register(path: "/messages/send", method: "POST") {
            limits.note("send", $0)
            return .json(raw: #"{"id":"m-1","threadId":"t-1"}"#)
        }
        http.register(path: "/drafts", method: "POST") {
            limits.note("draft", $0)
            return .json(raw: #"{"id":"d-1","message":{"id":"m-2"}}"#)
        }
        http.register(path: "/drafts/d-1", method: "PUT") {
            limits.note("change", $0)
            return .json(raw: #"{"id":"d-1","message":{"id":"m-3"}}"#)
        }
        let provider = GmailProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
        _ = try await provider.send(draft: Self.draft(files: false))
        _ = try await provider.saveDraft(Self.draft(files: false), existingIdentity: nil, draftsFolderPath: "DRAFT")
        _ = try await provider.saveDraft(
            Self.draft(files: false), existingIdentity: .gmail(resourceId: "d-1"), draftsFolderPath: "DRAFT")
        #expect(limits.all == ["send": Self.ofASend, "draft": Self.ofASend, "change": Self.ofASend])
    }
}
