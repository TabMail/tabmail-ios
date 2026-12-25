/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// A web send (Gmail, Outlook) whose answer was lost may already be out (#2169).
///
/// THE SYSTEM PROPERTY: a send is taken for "maybe out" exactly when its whole request went out and no answer came;
/// then the provider can tell from the server's own copies whether it went out.
@Suite("Web sends: a lost answer is told from a broken upload, and the message is found in Sent")
struct WebSendLostAnswerTests {
    // MARK: - Did the whole request go out? (a real connection)

    /// Takes one request's head and a share of its body, then hangs up without an answer.
    private final class HangUpServer: Sendable {
        let port: UInt16
        private let listener: Int32

        init(takesWholeBody: Bool) throws {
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
                    Self.take(client, wholeBody: takesWholeBody)
                    close(client)
                }
            }
        }

        private static func take(_ client: Int32, wholeBody: Bool) {
            var received = Data(), chunk = [UInt8](repeating: 0, count: 65_536), wanted: Int?
            while received.count < wanted ?? .max {
                let count = recv(client, &chunk, chunk.count, 0)
                guard count > 0 else { return }
                received.append(contentsOf: chunk[..<count])
                guard wanted == nil, let end = received.range(of: Data("\r\n\r\n".utf8)) else { continue }
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self).lowercased()
                let line = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                let body = line.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                wanted = end.upperBound + (wholeBody ? body : body / 2)
            }
        }

        func stop() { close(listener) }
    }

    private static func post(bytes: Int, port: UInt16, reportsLostAnswer: Bool = true, throughGate: Bool = false) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        _ = try await performHTTPRequest(
            url: "http://127.0.0.1:\(port)/send", method: "POST", body: bytes == 0 ? nil : Data(count: bytes), token: "t",
            session: session, gate: throughGate ? HTTPConcurrencyGate(limit: 1) : nil, reportsLostAnswer: reportsLostAnswer)
    }

    // Every Outlook request goes through its mailbox's gate, a Gmail request through none.
    @Test("The whole request went out and the connection dropped: the answer is lost",
          arguments: [0, 2_000, 8_000_000], [false, true])
    func wholeRequest(bytes: Int, throughGate: Bool) async throws {
        let server = try HangUpServer(takesWholeBody: true)
        defer { server.stop() }
        let error = await #expect(throws: HTTPAnswerLost.self) {
            try await Self.post(bytes: bytes, port: server.port, throughGate: throughGate)
        }
        #expect(error?.cause is URLError)
    }

    @Test("An upload that broke off halfway was not sent: the connection's own error, as before")
    func brokenUpload() async throws {
        let server = try HangUpServer(takesWholeBody: false)
        defer { server.stop() }
        await #expect(throws: URLError.self) { try await Self.post(bytes: 8_000_000, port: server.port) }
    }

    @Test("A server that can't be reached: the connection's own error, as before")
    func unreachable() async throws {
        let server = try HangUpServer(takesWholeBody: true)
        server.stop()
        await #expect(throws: URLError.self) { try await Self.post(bytes: 0, port: server.port) }
    }

    @Test("Any other request keeps the connection's own error")
    func notASend() async throws {
        let server = try HangUpServer(takesWholeBody: true)
        defer { server.stop() }
        await #expect(throws: URLError.self) {
            try await Self.post(bytes: 2_000, port: server.port, reportsLostAnswer: false)
        }
    }

    // MARK: - The providers' sends

    private static let messageId = "lost-1@example.com"

    private static func draft(files: [DraftAttachment] = []) -> DraftMessage {
        var draft = DraftMessage(to: ["recipient@example.com"], subject: "Lost", body: "Body", attachments: files)
        draft.messageId = messageId
        return draft
    }

    private static let file = DraftAttachment(filename: "notes.txt", mimeType: "text/plain", data: Data("notes".utf8))

    private static func gmail(_ http: FakeHTTP.Scenario) -> GmailProvider {
        GmailProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
    }

    private static func outlook(_ http: FakeHTTP.Scenario) -> ExchangeProvider {
        ExchangeProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
    }

    /// The raw message of a Gmail request body.
    private static func raw(_ body: Data?) throws -> String {
        let bytes = try #require(body)
        let json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let encoded = try #require((json["raw"] ?? (json["message"] as? [String: Any])?["raw"]) as? String)
        let base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64.padding(toLength: (base64.count + 3) / 4 * 4, withPad: "=", startingAt: 0)
        return String(decoding: try #require(Data(base64Encoded: padded)), as: UTF8.self)
    }

    @Test("Gmail: a lost answer to the send is reported; the send carries the line the look reads", arguments: [false, true])
    func gmailSend(withFile: Bool) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/send", method: "POST", response: .transportError(.networkConnectionLost))
        await #expect(throws: HTTPAnswerLost.self) {
            try await AuthedHTTP.$requestWentOutForTesting.withValue(true) {
                _ = try await Self.gmail(http).send(draft: Self.draft(files: withFile ? [Self.file] : []))
            }
        }
        let calls = http.recordedCalls()
        #expect(calls.count == 1)
        let lines = try Self.raw(calls.first?.body).components(separatedBy: "\r\n")
        // Every recipient can read it, so nothing of the account is in it.
        #expect(lines.first == "X-Outgoing-ID: lost-1")
        #expect(lines.contains("Message-ID: <\(Self.messageId)>"))
    }

    @Test("A send repeated after an old sign-in or a request to slow down reports its lost answer too", arguments: [401, 429])
    func repeatedSend(status: Int) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let sends = Mutex(0)
        http.register(path: "/messages/send", method: "POST") { _ in
            sends.withLock { $0 += 1; return $0 } == 1
                ? .raw(statusCode: status, headers: ["Retry-After": "0"]) : .transportError(.networkConnectionLost)
        }
        await #expect(throws: HTTPAnswerLost.self) {
            try await AuthedHTTP.$requestWentOutForTesting.withValue(true) {
                _ = try await Self.gmail(http).send(draft: Self.draft())
            }
        }
        #expect(sends.withLock { $0 } == 2)
    }

    @Test("Gmail: a saved draft doesn't carry the line")
    func gmailDraft() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/drafts", method: "POST", response: .json(raw: #"{"id":"d-1","message":{"id":"m-1"}}"#))
        _ = try await Self.gmail(http).saveDraft(Self.draft(), existingIdentity: nil, draftsFolderPath: "DRAFT")
        #expect(try !Self.raw(http.recordedCalls().first?.body).contains("X-Outgoing-ID"))
    }

    @Test("Gmail: the look reads that line of every message in Sent since the message was queued, page by page",
          arguments: [("m-3", SentCopyLook.found(SentCopyIdentity(providerMessageId: "m-3", threadId: "t-3"))), ("none", .missing)])
    func gmailLook(present: String, expected: SentCopyLook) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages?labelIds=SENT", method: "GET") { request in
            request.url.absoluteString.contains("pageToken=p2")
                ? .json(raw: #"{"messages":[{"id":"m-3","threadId":"t-3"}]}"#)
                : .json(raw: #"{"messages":[{"id":"m-1","threadId":"t-1"},{"id":"m-2","threadId":"t-2"}],"nextPageToken":"p2"}"#)
        }
        for id in ["m-1", "m-2", "m-3"] {
            // "m-1" is another message TabMail sent; "m-2" one from elsewhere, without the line.
            let line = id == present ? "lost-1" : "other-lost-1"
            let headers = id == "m-2" ? "" : #"{"name":"x-outgoing-id","value":"\#(line)"}"#
            http.register(
                path: "/messages/\(id)", method: "GET",
                response: .json(raw: #"{"id":"\#(id)","threadId":"t\#(id.dropFirst())","payload":{"headers":[\#(headers)]}}"#))
        }
        let queuedAt = Date().addingTimeInterval(-3600)
        let look = try await Self.gmail(http).lookInSent(
            messageId: Self.messageId, sentFolderPath: "SENT", queuedAt: queuedAt)
        #expect(look == expected)
        let after = Int(queuedAt.timeIntervalSince1970 - SyncConfig.sentLookClockSlackSeconds)
        let lists = http.recordedCalls().filter { $0.url.contains("labelIds=SENT") }
        #expect(lists.count == 2)
        #expect(lists.allSatisfy { $0.url.contains("q=after:\(after)") })
    }

    @Test("Outlook: a lost answer to the send is reported, with files and without", arguments: [false, true])
    func outlookSend(withFile: Bool) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/sendMail", method: "POST", response: .transportError(.timedOut))
        http.register(path: "/mailFolders/drafts/messages", method: "POST", response: .json(raw: #"{"id":"g1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
        http.register(path: "/messages/g1/attachments", method: "POST", response: .json(raw: #"{"id":"a1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/send", method: "POST", response: .transportError(.timedOut))
        http.register(path: "/messages/g1", method: "DELETE", response: .status(204))
        await #expect(throws: HTTPAnswerLost.self) {
            try await AuthedHTTP.$requestWentOutForTesting.withValue(true) {
                _ = try await Self.outlook(http).send(draft: Self.draft(files: withFile ? [Self.file] : []))
            }
        }
    }

    @Test("Outlook: only the last request of a send with files can have sent it", arguments: ["create", "file"])
    func outlookUpload(step: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let lost = FakeHTTP.CannedResponse.transportError(.networkConnectionLost)
        http.register(path: "/mailFolders/drafts/messages", method: "POST",
                      response: step == "create" ? lost : .json(raw: #"{"id":"g1"}"#, statusCode: 201))
        http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
        http.register(path: "/messages/g1/attachments", method: "POST", response: lost)
        http.register(path: "/messages/g1", method: "DELETE", response: .status(204))
        await #expect(throws: URLError.self) {
            try await AuthedHTTP.$requestWentOutForTesting.withValue(true) {
                _ = try await Self.outlook(http).send(draft: Self.draft(files: [Self.file]))
            }
        }
    }

    @Test("A server error to the send may hide a sent message; a refusal, and Outlook's 503, can't", arguments: [
        (true, 500, true), (true, 502, true), (true, 503, true), (true, 504, true), (true, 400, false), (true, 413, false),
        (false, 500, true), (false, 502, true), (false, 504, true), (false, 503, false), (false, 400, false), (false, 413, false),
    ])
    func serverError(onGmail: Bool, status: Int, mayBeSent: Bool) async throws {
        let fileSets: [[DraftAttachment]] = onGmail ? [[]] : [[], [Self.file]]
        for files in fileSets {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            // A `Retry-After` past the HTTP layer's own patience, so a 503 comes back at once.
            let answer = FakeHTTP.CannedResponse.raw(
                statusCode: status, headers: ["Retry-After": String(Int(HTTPConfig.retryWaitBudgetSeconds) + 1)])
            for path in ["/messages/send", "/sendMail", "/messages/g1/send"] {
                http.register(path: path, method: "POST", response: answer)
            }
            http.register(path: "/mailFolders/drafts/messages", method: "POST", response: .json(raw: #"{"id":"g1"}"#, statusCode: 201))
            http.register(path: "/messages/g1/attachments", method: "GET", response: .json(raw: #"{"value":[]}"#))
            http.register(path: "/messages/g1/attachments", method: "POST", response: .json(raw: #"{"id":"a1"}"#, statusCode: 201))
            http.register(path: "/messages/g1", method: "DELETE", response: .status(204))
            let provider: any EmailProvider = onGmail ? Self.gmail(http) : Self.outlook(http)
            let error = await #expect(throws: (any Error).self) { _ = try await provider.send(draft: Self.draft(files: files)) }
            #expect((error is HTTPAnswerLost) == mayBeSent)
            #expect(http.recordedCalls().filter { $0.url.hasSuffix("/send") || $0.url.hasSuffix("/sendMail") }.count == 1)
            if mayBeSent {
                let cause = try #require((error as? HTTPAnswerLost)?.cause as? HTTPError)
                guard case .networkError(let code) = cause else { Issue.record("another error"); continue }
                #expect(code == status)
            }
        }
    }

    @Test("Outlook: a server error while the files go up sent nothing")
    func uploadServerError() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/mailFolders/drafts/messages", method: "POST", response: .status(500))
        await #expect(throws: ProviderError.self) {
            _ = try await Self.outlook(http).send(draft: Self.draft(files: [Self.file]))
        }
    }

    private static let draftCopy = #"{"id":"d","isDraft":true}"#
    private static let sentCopy = #"{"id":"s","isDraft":false}"#

    /// A mailbox that answers a look with these pages; `nil` for a list that never ends.
    private static func register(pages: [String]?, on http: FakeHTTP.Scenario) {
        http.register(path: "/me/messages?", method: "GET") { request in
            let page = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "$skip" }?.value.flatMap(Int.init) ?? 0
            let isLast = pages.map { page + 1 >= $0.count } ?? false
            let link = isLast ? "" : #","@odata.nextLink":"https://graph.microsoft.com/v1.0/me/messages?$skip=\#(page + 1)""#
            return .json(raw: #"{"value":[\#(pages?[page] ?? draftCopy)]\#(link)}"#)
        }
    }

    @Test("Outlook: the look asks the whole mailbox for exactly this Message-ID, page by page; a draft isn't a sent message", arguments: [
        ([""], SentCopyLook.missing, 1), ([WebSendLostAnswerTests.draftCopy], .missing, 1),
        ([WebSendLostAnswerTests.draftCopy + "," + WebSendLostAnswerTests.sentCopy], .found(nil), 1),
        ([WebSendLostAnswerTests.draftCopy, WebSendLostAnswerTests.sentCopy], .found(nil), 2),
        (["", WebSendLostAnswerTests.sentCopy], .found(nil), 2),
        ([WebSendLostAnswerTests.draftCopy, "", WebSendLostAnswerTests.draftCopy], .missing, 3),
        ([WebSendLostAnswerTests.sentCopy, WebSendLostAnswerTests.draftCopy], .found(nil), 1),
    ])
    func outlookLook(pages: [String], expected: SentCopyLook, requests: Int) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        Self.register(pages: pages, on: http)
        let look = try await Self.outlook(http).lookInSent(
            messageId: "a+b'c@example.com", sentFolderPath: "sent-folder", queuedAt: Date())
        #expect(look == expected)
        #expect(http.recordedCalls().count == requests)
        let url = try #require(http.recordedCalls().first.flatMap { URLComponents(string: $0.url) })
        #expect(url.queryItems?.first { $0.name == "$filter" }?.value == "internetMessageId eq '<a+b''c@example.com>'")
        #expect(url.percentEncodedQuery?.contains("+") == false, "a server reads a plain + as a space")
        #expect(url.queryItems?.first { $0.name == "$top" }?.value == String(GraphAPI.sentLookPageSize))
    }

    @Test("Outlook: a look whose pages never end fails, so nothing is sent again")
    func outlookEndlessLook() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        Self.register(pages: nil, on: http)
        await #expect(throws: ExchangeProvider.GraphSentLookIncomplete.self) {
            _ = try await Self.outlook(http).lookInSent(
                messageId: Self.messageId, sentFolderPath: "sent-folder", queuedAt: Date())
        }
        #expect(http.recordedCalls().count == GraphAPI.maxSentLookPages)
    }

    @Test("Outlook: a look whose second page is refused fails, so nothing is sent again")
    func outlookRefusedPage() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let firstPage = #"{"value":[\#(Self.draftCopy)],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/messages?$skip=1"}"#
        http.register(path: "/me/messages?", method: "GET") { request in
            request.url.query?.contains("$skip=1") == true ? .status(400) : .json(raw: firstPage)
        }
        await #expect(throws: ProviderError.self) {
            _ = try await Self.outlook(http).lookInSent(
                messageId: Self.messageId, sentFolderPath: "sent-folder", queuedAt: Date())
        }
        #expect(http.recordedCalls().count == 2)
    }
}
