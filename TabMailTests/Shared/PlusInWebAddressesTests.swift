/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// What the app puts into a web address reaches the server as it was, also with the characters a server reads as
/// syntax: "+" (a space to a form reader), "&", "=" and "#" (ios#528, ios#529).
@Suite("Values in web addresses arrive as typed")
struct PlusInWebAddressesTests {
    static let typed = "C++ & a=b #1 50%"

    /// The query fields of the one request a server on this Mac received while `send` ran, read as a form reader does.
    private static func received(
        answering body: String = "{}", _ send: @Sendable (_ server: URL) async throws -> Void
    ) async throws -> [String: [String]] {
        let server = try LoopbackHTTPServer()
        server.response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        let port = try await server.start()
        defer { server.stop() }
        try await send(try #require(URL(string: "http://127.0.0.1:\(port)")))
        #expect(server.requestCount == 1)
        let target = try #require(server.lastRequest?.target)
        let query = target.split(separator: "?", maxSplits: 1).dropFirst().first ?? ""
        return FormDecoding.fields(String(query))
    }

    /// `page` at `server` instead of its own host, with everything after the host as the app wrote it.
    private static func moved(_ page: URL, to server: URL) throws -> URL {
        let parts = try #require(URLComponents(url: page, resolvingAgainstBaseURL: false))
        return try #require(URL(string: server.absoluteString + parts.percentEncodedPath + "?" + (parts.percentEncodedQuery ?? "")))
    }

    enum SignIn: CaseIterable, Sendable {
        case google, googleAssistant, microsoft

        @MainActor
        func start(_ service: OAuthService, _ address: String) async throws {
            switch self {
            case .google: _ = try await service.authenticateGoogle(loginHint: address)
            case .googleAssistant: _ = try await service.authenticateGoogleAssistant(loginHint: address)
            case .microsoft: _ = try await service.authenticateMicrosoft(loginHint: address)
            }
        }
    }

    /// The page the app opens to sign `address` in.
    @MainActor
    private static func opened(_ signIn: SignIn, _ address: String) async throws -> URL {
        let http = OAuthSignInStateTests.tokenEndpoint()
        defer { http.close() }
        let opened = Mutex<URL?>(nil)
        let service = OAuthService(
            tokenSession: http.session,
            signInBrowser: { page, _ in
                opened.withLock { $0 = page }
                throw OAuthError.cancelled
            },
            assistantClient: AssistantGoogleSignInTests.client)
        await #expect(throws: OAuthError.self) { try await signIn.start(service, address) }
        return try #require(opened.withLock { $0 })
    }

    @Test("The sign-in page gets the account's address", arguments: SignIn.allCases)
    @MainActor
    func signInPage(_ signIn: SignIn) async throws {
        let page = try await Self.opened(signIn, "name+tag@example.com")
        let fields = try await Self.received { server in
            _ = try await URLSession.shared.data(from: try Self.moved(page, to: server))
        }
        #expect(fields["login_hint"] == ["name+tag@example.com"])
        let scope = try #require(fields["scope"]?.first)
        #expect(scope.contains("openid") || scope.contains("https://"), "control: the other fields arrive too")
        #expect(fields["response_type"] == ["code"])
    }

    @Test("The template screens' search")
    func templateScreens() async throws {
        let answer = #"{"templates":[],"pagination":{"limit":20,"offset":0,"total":0,"has_more":false}}"#
        let fields = try await Self.received(answering: answer) { server in
            let client = TemplateMarketplaceClient(validToken: { .success("token") }, server: { server })
            _ = try await client.listTemplates(search: Self.typed)
        }
        #expect(fields == ["sort": ["popular"], "limit": ["20"], "offset": ["0"], "search": [Self.typed]])
    }

    @Test("The assistant's template search")
    func assistantTemplateSearch() async throws {
        let items = TemplateSearchTool.marketplaceQueryItems(
            arguments: ["query": .string(Self.typed), "category": .string("R&D + sales"), "sort": .string("popular")],
            invocation: .noninteractive)
        let fields = try await Self.received { server in
            _ = try await URLSession.shared.data(from: try #require(TemplateMarketplaceClient.listURL(server: server, items)))
        }
        #expect(fields == ["limit": ["10"], "search": [Self.typed], "category": ["R&D + sales"], "sort": ["popular"]])
    }

    @Test("Device Sync's pass")
    func deviceSyncPass() throws {
        let address = try #require(DeviceSyncService.socketURL(webSocketBase: "wss://example.com/ws", pass: "a+b/=&c d"))
        let query = try #require(address.query(percentEncoded: true))
        #expect(FormDecoding.fields(query) == ["pass": ["a+b/=&c d"]])
    }

    // MARK: - An address without "+" is the same, byte for byte, as before #529

    /// `address` with its query set as it was before: through `URLComponents.queryItems` alone.
    private static func asBefore(_ address: URL) throws -> String {
        var parts = try #require(URLComponents(url: address, resolvingAgainstBaseURL: false))
        let items = try #require(parts.queryItems)
        parts.queryItems = items
        return try #require(parts.string)
    }

    @Test("The sign-in page's address, with its scopes and its return address", arguments: SignIn.allCases)
    @MainActor
    func signInPageUnchanged(_ signIn: SignIn) async throws {
        let page = try await Self.opened(signIn, "name@example.com")
        let names = try #require(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems).map(\.name)
        #expect(Set(names).isSuperset(of: ["scope", "redirect_uri", "state", "code_challenge", "login_hint"]), "control")
        let before = try Self.asBefore(page)
        #expect(page.absoluteString == before)
        let withPlus = try await Self.opened(signIn, "name+tag@example.com")
        let withPlusBefore = try Self.asBefore(withPlus)
        #expect(withPlus.absoluteString != withPlusBefore, "control: the comparison sees a changed byte")
    }

    @Test("The other addresses with a query, and every character but \"+\"")
    func otherAddressesUnchanged() throws {
        let server = try #require(URL(string: "https://example.com"))
        let search = [URLQueryItem(name: "sort", value: "popular"), URLQueryItem(name: "search", value: "R&D: a=b/50% #1, who?")]
        for address in [
            try #require(TemplateMarketplaceClient.listURL(server: server, search)),
            try #require(DeviceSyncService.socketURL(webSocketBase: "wss://example.com/ws", pass: "aB3_-.~/=")),
            PushClient.unregisterDeviceAccountURL(baseURL: server, deviceId: "device-1", accountEmail: "name@example.com"),
        ] {
            let before = try Self.asBefore(address)
            #expect(address.absoluteString == before)
        }
        for scalar in (UInt32(0)..<0x250).compactMap({ Unicode.Scalar($0) }) where scalar != "+" {
            let items = [URLQueryItem(name: "a", value: "x\(Character(scalar))y"), URLQueryItem(name: "b", value: nil)]
            var before = URLComponents(), now = URLComponents()
            before.queryItems = items
            now.setQuery(items)
            #expect(now.string == before.string, "character \(scalar.value)")
        }
    }

    @Test("Gmail's lists and Google Calendar's list of calendars, for a label id and a page token of plain characters")
    func googleListsUnchanged() async throws {
        let http = Self.pages("/messages", first: "{}")
        defer { http.close() }
        let before = Date(timeIntervalSince1970: 200)
        for list in GmailList.allCases { try await list.read(Self.gmail(http), label: "Label_12-a", token: "0987.a_B~", before: before) }
        #expect(http.recordedCalls().map { $0.url.components(separatedBy: "/users/me").last } == [
            "/messages?labelIds=Label_12-a&maxResults=5",
            "/messages?labelIds=Label_12-a&maxResults=5&q=before:200",
            "/messages?labelIds=Label_12-a&maxResults=5&q=before:200",
            "/messages?labelIds=Label_12-a&maxResults=5&pageToken=0987.a_B~",
            "/messages?labelIds=Label_12-a&maxResults=5&q=after:1%20before:2&pageToken=0987.a_B~",
        ])

        let calendars = Self.pages("/calendarList", first: #"{"items":[],"nextPageToken":"0987.a_B~"}"#)
        defer { calendars.close() }
        _ = try await GoogleCalendarProvider(accessToken: { _ in "token" }, session: calendars.session).listCalendars()
        #expect(calendars.recordedCalls().map { $0.url.components(separatedBy: "/users/me").last } == [
            "/calendarList?maxResults=250", "/calendarList?maxResults=250&pageToken=0987.a_B~",
        ])
    }

    @Test("Every address the app builds takes its query the one shared way")
    func oneWayToSetAQuery() throws {
        let root = DiagnosticPrintGateTests.repositoryRoot()
        let shared = try ["Shared", "TabMailNotificationService"].flatMap { folder in
            try FileManager.default.subpathsOfDirectory(atPath: root.appending(path: folder).path)
                .filter { $0.hasSuffix(".swift") }
                .map { try String(contentsOf: root.appending(path: folder).appending(path: $0), encoding: .utf8) }
        }
        #expect(shared.count > 1, "control: the search reads the other folders")
        let sources = (try DiagnosticPrintGateTests.appTargetSources().map(\.source) + shared).map { DiagnosticPrintGateTests.codeOnly($0) }
        func count(_ code: String) -> Int { sources.reduce(0) { $0 + $1.components(separatedBy: code).count - 1 } }
        #expect(count(".setQuery(") > 0, "control: the search reads the app's code")
        #expect(count(".queryItems = ") == 0)
        #expect(count(".queryItems?.append(") == 0)
        #expect(count(".queryItems!.append(") == 0)
    }

    // MARK: - Values the server gives

    /// A page token and a label id with such characters. Google promises no alphabet for either.
    static let token = "pg+2/=&x y"
    static let label = "Label+1&x=y"

    /// Answers `path` with a first page that names `token`, and with an empty last page for any token.
    private static func pages(_ path: String, first: String) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: path, method: "GET") { request in
            let fields = FormDecoding.fields(request.url.query(percentEncoded: true) ?? "")
            return .json(raw: fields["pageToken"] == nil ? first : "{}")
        }
        return http
    }

    private static func queries(_ http: FakeHTTP.Scenario) -> [[String: [String]]] {
        http.recordedCalls().map { FormDecoding.fields(URL(string: $0.url)?.query(percentEncoded: true) ?? "") }
    }

    enum GmailList: CaseIterable, Sendable {
        case newest, older, olderIds, page, windowPage

        func read(
            _ provider: GmailProvider, label folder: String = PlusInWebAddressesTests.label,
            token: String = PlusInWebAddressesTests.token, before: Date = Date()
        ) async throws {
            switch self {
            case .newest: _ = try await provider.fetchMessagesWithObservedEpoch(folder: folder, limit: 5, offset: 0)
            case .older: _ = try await provider.fetchOlderMessagesWithCoverage(folder: folder, before: before, limit: 5)
            case .olderIds: _ = try await provider.listOlderMessageIds(folder: folder, before: before, limit: 5)
            case .page:
                _ = try await provider.listMessageIdsPage(folder: folder, pageToken: token, pageSize: 5)
            case .windowPage:
                _ = try await provider.listMessageIdsPage(
                    folder: folder, pageToken: token, pageSize: 5, window: .init(after: 1, before: 2))
            }
        }

        var hasToken: Bool { self == .page || self == .windowPage }
    }

    private static func gmail(_ http: FakeHTTP.Scenario) -> GmailProvider {
        GmailProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
    }

    @Test("A Gmail folder's lists name its label and page token", arguments: GmailList.allCases)
    func gmailLists(_ list: GmailList) async throws {
        let http = Self.pages("/messages", first: "{}")
        defer { http.close() }
        try await list.read(Self.gmail(http))
        let queries = Self.queries(http)
        #expect(queries.count == 1)
        let query = try #require(queries.first)
        #expect(query["labelIds"] == [Self.label])
        #expect(query["pageToken"] == (list.hasToken ? [Self.token] : nil))
    }

    @Test("The look in Sent names its label and reads the second page")
    func gmailSentLook() async throws {
        let http = Self.pages("/messages", first: #"{"messages":[],"nextPageToken":"pg+2/=&x y"}"#)
        defer { http.close() }
        let look = try await Self.gmail(http).lookInSent(
            messageId: "<sent@example.com>", sentFolderPath: Self.label, queuedAt: Date())
        #expect(look == .missing)
        let queries = Self.queries(http)
        #expect(queries.map { $0["labelIds"] } == [[Self.label], [Self.label]])
        #expect(queries.map { $0["pageToken"] } == [nil, [Self.token]])
    }

    @Test("An account-wide Gmail list names its page token")
    func gmailAccountList() throws {
        let path = GmailProvider.accountMessageListPath(
            search: "in:anywhere", window: .init(after: 1, before: 2), pageToken: Self.token, pageSize: 5)
        let query = try #require(path.split(separator: "?", maxSplits: 1).last)
        #expect(FormDecoding.fields(String(query))["pageToken"] == [Self.token])
    }

    @Test("Google Calendar's list of calendars reads the second page")
    func googleCalendars() async throws {
        let http = Self.pages("/calendarList", first: #"{"items":[],"nextPageToken":"pg+2/=&x y"}"#)
        defer { http.close() }
        let provider = GoogleCalendarProvider(accessToken: { _ in "token" }, session: http.session)
        _ = try await provider.listCalendars()
        #expect(Self.queries(http).map { $0["pageToken"] } == [nil, [Self.token]])
    }
}
