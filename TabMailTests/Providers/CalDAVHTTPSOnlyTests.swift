/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A calendar server is reached only over https: no request, and so no password, goes to an http address, whether the
/// user typed it, it was saved by an earlier version, or the server answered or redirected with it.
@Suite("Calendar servers are reached over https only")
struct CalDAVHTTPSOnlyTests {

    /// Whether `error` is the refusal of a server that is not on https.
    static func isRefusal(_ error: (any Error)?) -> Bool {
        guard case CalDAVError.unencryptedServer? = error else { return false }
        return true
    }

    /// What `body` threw, if anything.
    static func thrown(_ body: () async throws -> Void) async -> (any Error)? {
        do { try await body() } catch { return error }
        return nil
    }

    private static func multistatus(_ property: String, href: String) -> FakeHTTP.CannedResponse {
        .raw(statusCode: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
              <d:response>
                <d:href>/</d:href>
                <d:propstat>
                  <d:prop><\(property)><d:href>\(href)</d:href></\(property)></d:prop>
                  <d:status>HTTP/1.1 200 OK</d:status>
                </d:propstat>
              </d:response>
            </d:multistatus>
            """.utf8))
    }

    /// A server that answers discovery with `principal` and `home` as the addresses.
    private static func server(principal: String, home: String) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/", method: "PROPFIND", response: multistatus("d:current-user-principal", href: principal))
        http.register(path: "/principals/", method: "PROPFIND", response: multistatus("c:calendar-home-set", href: home))
        return http
    }

    private static func client(_ http: FakeHTTP.Scenario) -> CalDAVClient {
        CalDAVClient(username: "user@example.com", password: "fixture", session: http.session)
    }

    // MARK: - The typed address

    @Test("A typed http address is refused", arguments: ["http://caldav.example.com", "HTTP://192.0.2.10:5232", "Http://nas.local"])
    func typedHTTPIsRefused(_ typed: String) async {
        let error = await Self.thrown { _ = try CalDAVDiscovery.serverAddress(typed: typed) }
        #expect(Self.isRefusal(error), "\(String(describing: error))")
    }

    @Test("A typed https address is kept, and one with no scheme gets https", arguments: [
        ("https://caldav.example.com/dav", "https://caldav.example.com/dav"),
        ("HTTPS://caldav.example.com", "HTTPS://caldav.example.com"),
        ("caldav.example.com:8443", "https://caldav.example.com:8443"),
        ("http.example.com", "https://http.example.com"),
    ])
    func typedAddress(_ typed: String, _ expected: String) throws {
        #expect(try CalDAVDiscovery.serverAddress(typed: typed) == expected)
    }

    // MARK: - The wire

    @Test("No request of any kind is sent to an http address",
          arguments: ["http://caldav.example.com/calendars/a/", "HTTP://192.0.2.10:5232/a/", "http://127.0.0.1:5232/a/"])
    func noRequestToAnHTTPAddress(_ address: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let client = Self.client(http)
        let url = try #require(URL(string: address))
        let requests: [(name: String, send: () async throws -> Void)] = [
            ("PROPFIND", { _ = try await client.propfind(url: url, body: "", depth: 0) }),
            ("REPORT", { _ = try await client.report(url: url, body: "") }),
            ("GET", { _ = try await client.get(url: url) }),
            ("PUT", { _ = try await client.put(url: url, body: "", precondition: .unconditional) }),
            ("DELETE", { _ = try await client.delete(url: url) }),
        ]
        for request in requests {
            let error = await Self.thrown(request.send)
            #expect(Self.isRefusal(error), "\(request.name): \(String(describing: error))")
        }
        #expect(http.recordedCalls().isEmpty)
    }

    @Test("A redirect to an http address is not followed", arguments: [301, 302, 307, 308])
    func redirectToHTTPIsNotFollowed(_ status: Int) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/calendars/", method: "PROPFIND",
                      response: .redirect(to: "http://other.example.com/landed/", statusCode: status))
        let url = try #require(URL(string: "https://caldav.example.com/calendars/a/"))

        let error = await Self.thrown { _ = try await Self.client(http).propfind(url: url, body: "", depth: 0) }

        // The redirect itself is the answer: a server error, which a queued change waits out.
        guard case CalDAVError.httpError(status, _)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(http.recordedCalls().map(\.url) == [url.absoluteString])
    }

    @Test("An address typed as HTTPS:// is used")
    func uppercaseHTTPSIsUsed() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/calendars/", method: "PROPFIND", response: .status(207))
        let url = try #require(URL(string: "HTTPS://caldav.example.com/calendars/a/"))

        let (_, response) = try await Self.client(http).propfind(url: url, body: "", depth: 0)

        #expect(response.statusCode == 207)
    }

    @Test("A redirect to another https host is still followed, as iCloud needs")
    func redirectToHTTPSIsFollowed() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/calendars/", method: "PROPFIND", response: .redirect(to: "https://p01.example.com/landed/"))
        http.register(path: "/landed/", method: "PROPFIND", response: .status(207))
        let url = try #require(URL(string: "https://caldav.example.com/calendars/a/"))

        let (_, response) = try await Self.client(http).propfind(url: url, body: "", depth: 0)

        #expect(response.url?.absoluteString == "https://p01.example.com/landed/")
    }

    @Test("A server that answers with an http address gets no request there", arguments: [
        ("http://caldav.example.com/principals/a/", "/calendars/a/"),
        ("http://192.0.2.10/principals/a/", "/calendars/a/"),
    ])
    func httpPrincipalIsRefused(_ principal: String, _ home: String) async throws {
        let http = Self.server(principal: principal, home: home)
        defer { http.close() }
        let server = try #require(URL(string: "https://caldav.example.com"))

        let error = await Self.thrown { _ = try await CalDAVDiscovery.discover(serverURL: server, client: Self.client(http)) }

        #expect(Self.isRefusal(error), "\(String(describing: error))")
        #expect(!http.recordedCalls().isEmpty)
        #expect(http.recordedCalls().allSatisfy { $0.url.hasPrefix("https://") })
    }

    @Test("A server whose calendars are at an http address is refused when it is set up")
    func httpCalendarHomeIsRefused() async throws {
        let http = Self.server(principal: "/principals/a/", home: "http://caldav.example.com/calendars/a/")
        defer { http.close() }
        let server = try #require(URL(string: "https://caldav.example.com"))

        let error = await Self.thrown { _ = try await CalDAVDiscovery.discover(serverURL: server, client: Self.client(http)) }

        #expect(Self.isRefusal(error), "\(String(describing: error))")
        #expect(http.recordedCalls().allSatisfy { $0.url.hasPrefix("https://") })
    }

    // MARK: - What the user reads

    @Test("Only the https refusal has the https sentence; every other calendar error keeps its own text")
    func otherErrorsKeepTheirText() {
        let others: [CalDAVError] = [.authFailed, .notFound, .preconditionFailed, .httpError(503, nil),
                                     .discoveryFailed("no principal"), .parseError("not XML"), .noWritableCalendar]
        for error in others {
            #expect(error.errorDescription == nil, "\(error)")
            #expect(error.localizedDescription != CalDAVError.unencryptedServer.localizedDescription, "\(error)")
        }
    }

    @Test("The password alert says why a calendar that is not on https can't be updated")
    func passwordAlertNamesTheCause() {
        #expect(AccountReauthAlert.passwordUpdateLine(for: CalDAVError.unencryptedServer, host: "")
                == CalDAVError.unencryptedServer.localizedDescription)
    }
}

/// A calendar saved with an http address by an earlier version: the calendar screen says what to do, and the account,
/// its settings and its password stay.
@Suite("A saved http calendar is kept and explained", .serialized, .processGlobalState)
struct SavedHTTPCalendarTests {

    @MainActor
    @Test("The calendar screen shows the https sentence, and nothing saved is removed")
    func savedHTTPCalendarIsExplainedAndKept() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        var account = Account(emailAddress: "saved-http@example.com", displayName: "Saved", provider: .caldav)
        account.calendarOnly = true
        // Port 1 on the loopback address refuses at once, so a request that is sent fails without leaving the machine.
        var config = CalDAVConfig(accountId: account.id, serverURL: "http://127.0.0.1:1", username: "saved-http@example.com")
        config.principalURL = "http://127.0.0.1:1/principals/a/"
        config.calendarHomeURL = "http://127.0.0.1:1/calendars/a/"
        let (storedAccount, storedConfig) = (account, config)
        try await pool.write { db in
            try storedAccount.insert(db)
            try storedConfig.insert(db)
        }
        let passwordKey = "caldav_password_\(config.id)"
        try KeychainHelper.save("fixture", for: passwordKey)
        defer { KeychainHelper.delete(key: passwordKey) }

        let provider = try #require(try await AccountManager.shared.createCalDAVProvider(for: storedAccount))
        let suiteName = "saved-http-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = CalendarPickerModel(defaults: defaults, resolveBackends: { [(provider: provider, account: storedAccount)] })
        await model.loadData()

        let row = try #require(model.accounts.first)
        #expect(row.errorMessage == "This calendar's server uses an unencrypted connection, http://, so TabMail no longer connects to it. "
                + "Add the calendar again with its https:// address, then remove this account.")
        #expect(!row.needsReauth)
        let kept = try await pool.read { db in
            (account: try Account.fetchOne(db, key: storedAccount.id), config: try CalDAVConfig.fetchOne(db, key: storedConfig.id))
        }
        #expect(kept.account != nil)
        #expect(kept.config?.serverURL == "http://127.0.0.1:1")
        #expect(KeychainHelper.loadString(key: passwordKey) == "fixture")
    }
}
