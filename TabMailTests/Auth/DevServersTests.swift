/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// "Use Dev Servers" moves every TabMail server to the dev domain and signs in at the dev project; the Apple
/// sandbox purchase receiver alone stays on production's domain. The notification extension follows the app's
/// mirrored choice.
@Suite("Use Dev Servers: hosts and sign-in project", .serialized, .processGlobalState)
struct DevServersTests {

    /// Sets the debug unlock and the dev setting; `restore()` puts back what was there.
    struct Setting {
        let unlock: Any?
        let dev: Any?
        let mirrored: Any?
        func restore() {
            let defaults = UserDefaults.standard
            if let unlock { defaults.set(unlock, forKey: "debug_mode_unlocked") } else { defaults.removeObject(forKey: "debug_mode_unlocked") }
            if let dev { defaults.set(dev, forKey: "debug_use_dev_servers") } else { defaults.removeObject(forKey: "debug_use_dev_servers") }
            NSEDataBridge.mirrorBackendConfig()
            let suite = UserDefaults(suiteName: "group.ai.tabmail")
            if let mirrored { suite?.set(mirrored, forKey: "nse.useDevServers") } else { suite?.removeObject(forKey: "nse.useDevServers") }
        }
    }

    static func devServers(_ on: Bool, unlocked: Bool = true) -> Setting {
        let defaults = UserDefaults.standard
        let setting = Setting(unlock: defaults.object(forKey: "debug_mode_unlocked"),
                              dev: defaults.object(forKey: "debug_use_dev_servers"),
                              mirrored: UserDefaults(suiteName: "group.ai.tabmail")?.object(forKey: "nse.useDevServers"))
        defaults.set(unlocked, forKey: "debug_mode_unlocked")
        BackendConfig.useDevServers = on
        return setting
    }

    static let productionHosts: [String: String] = [
        "api": "https://api.tabmail.ai", "sync": "https://sync.tabmail.ai", "socket": "wss://sync.tabmail.ai/ws",
        "templates": "https://templates.tabmail.ai", "billing": "https://billing.tabmail.ai",
        "forms": "https://forms.tabmail.ai/feedback/trial", "push": "https://push.tabmail.ai",
        "auth": "https://auth.tabmail.ai", "apple": "https://apple-webhook.tabmail.ai",
    ]

    static func configured() -> [String: String] {
        [
            "api": BackendConfig.apiBaseURL.absoluteString, "sync": BackendConfig.syncEndpoints.base,
            "socket": BackendConfig.syncEndpoints.webSocket, "templates": BackendConfig.templatesBaseURL.absoluteString,
            "billing": BackendConfig.billingBaseURL.absoluteString, "forms": BackendConfig.trialFeedbackURL.absoluteString,
            "push": PushConfig.baseURL, "auth": BackendConfig.authProject.baseURL,
            "apple": BackendConfig.appleWebhookBaseURL.absoluteString,
        ]
    }

    @Test("Each setting names its own servers; only the Apple sandbox receiver stays on tabmail.ai")
    func everyEndpointFollowsTheSetting() {
        let setting = Self.devServers(true)
        defer { setting.restore() }
        let dev = Self.configured()
        #expect(dev == [
            "api": "https://api.tabmail.dev", "sync": "https://sync.tabmail.dev", "socket": "wss://sync.tabmail.dev/ws",
            "templates": "https://templates.tabmail.dev", "billing": "https://billing.tabmail.dev",
            "forms": "https://forms.tabmail.dev/feedback/trial", "push": "https://push.tabmail.dev",
            "auth": "https://oyvjfhhkhsbgqwsgtrzd.supabase.co", "apple": "https://apple-webhook-dev.tabmail.ai",
        ])
        #expect(BackendConfig.authProject == .development)

        BackendConfig.useDevServers = false
        #expect(Self.configured() == Self.productionHosts)
        #expect(BackendConfig.authProject == .production)
    }

    @Test("A locked debug menu keeps every server and the sign-in project on production, whatever the dev setting says")
    func lockedMeansProduction() {
        let setting = Self.devServers(true, unlocked: false)
        defer { setting.restore() }
        #expect(Self.configured() == Self.productionHosts)
        #expect(BackendConfig.authProject == .production)
    }

    @Test("The two sign-in projects differ in host and key, and only production's host is on a TabMail domain")
    func projectsAreDistinct() {
        #expect(TabMailAuthProject.production.host == "auth.tabmail.ai")
        #expect(TabMailAuthProject.development.host == "oyvjfhhkhsbgqwsgtrzd.supabase.co")
        #expect(TabMailAuthProject.production.publishableKey != TabMailAuthProject.development.publishableKey)
        for project in [TabMailAuthProject.production, .development] {
            #expect(project.publishableKey.hasPrefix("sb_publishable_"), "only a publishable key ships in the app")
        }
        #expect(TabMailAuthProject.forDevServers(true) == .development)
        #expect(TabMailAuthProject.forDevServers(false) == .production)
    }

    @Test("Every TabMail endpoint the app is configured with is one of its own servers, on either setting",
          .serialized, arguments: [false, true])
    func configuredEndpointsAreOwn(useDevServers: Bool) throws {
        let setting = Self.devServers(useDevServers)
        defer { setting.restore() }
        var endpoints = [BackendConfig.apiBaseURL, BackendConfig.templatesBaseURL, BackendConfig.billingBaseURL,
                         BackendConfig.trialFeedbackURL, BackendConfig.appleWebhookBaseURL]
        for address in [BackendConfig.syncEndpoints.base, BackendConfig.syncEndpoints.webSocket, PushConfig.baseURL,
                        BackendConfig.authProject.baseURL] {
            let url = try #require(URL(string: address))
            endpoints.append(url)
        }
        #expect(endpoints.count == 9)
        for url in endpoints {
            let own = OwnServerRedirectPolicy.isTabMailServer(url)
            #expect(own, "\(url)")
        }
    }

    @MainActor
    @Test("The ID token exchange goes to the project it is built for, with that project's key", arguments: [
        TabMailAuthProject.production, .development,
    ])
    func idTokenGrantFollowsTheProject(project: TabMailAuthProject) throws {
        let request = try TabMailAuthService.idTokenGrantRequest(provider: .google, idToken: "test-id-token", nonce: nil,
                                                                 project: project)
        #expect(request.url?.absoluteString == project.baseURL + "/auth/v1/token?grant_type=id_token")
        #expect(request.value(forHTTPHeaderField: "apikey") == project.publishableKey)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + project.publishableKey)
    }

    /// Records each request a refresh sends and answers it with a fresh session.
    final class RefreshRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { recorded } }
        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            lock.withLock { recorded.append(request) }
            return (try CredentialTestHarness.sessionData(access: "fresh", refresh: "rotated", expired: false),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func expectRefresh(_ requests: [URLRequest], at project: TabMailAuthProject) {
        #expect(requests.count == 1)
        guard requests.count == 1 else { return }
        #expect(requests[0].url?.absoluteString == project.baseURL + "/auth/v1/token?grant_type=refresh_token")
        #expect(requests[0].value(forHTTPHeaderField: "apikey") == project.publishableKey)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer " + project.publishableKey)
    }

    @MainActor
    @Test("A session refresh goes to the project it is given, with that project's key", arguments: [
        TabMailAuthProject.production, .development,
    ])
    func refreshFollowsTheProject(project: TabMailAuthProject) async throws {
        let h = CredentialTestHarness(), recorder = RefreshRecorder()
        try h.sessions.installNewSession(CredentialTestHarness.sessionData())
        let record = try #require(h.sessions.loadActiveSession())
        let result = try await TabMailSessionRefresh.token(record: record, project: project, store: h.sessions) {
            try recorder.answer($0)
        }
        #expect(result.session.accessToken == "fresh")
        Self.expectRefresh(recorder.requests, at: project)
    }

    @MainActor
    @Test("The app refreshes its session at the sign-in project the setting names", arguments: [false, true])
    func appRefreshFollowsTheSetting(useDevServers: Bool) async throws {
        let setting = Self.devServers(useDevServers)
        defer { setting.restore() }
        let h = CredentialTestHarness(), recorder = RefreshRecorder()
        try h.sessions.installNewSession(CredentialTestHarness.sessionData())
        let coordinator = TabMailTokenCoordinator(sessionStore: h.sessions) { try recorder.answer($0) }
        guard case .success(let token) = await coordinator.validToken() else {
            Issue.record("the refresh must succeed"); return
        }
        #expect(token == "fresh")
        Self.expectRefresh(recorder.requests, at: useDevServers ? .development : .production)
    }

    @MainActor
    @Test("The extension refreshes at the sign-in project the app mirrored, and production when nothing was mirrored",
          arguments: [Optional(false), true, nil])
    func extensionRefreshFollowsTheMirror(mirrored: Bool?) async throws {
        let setting = Self.devServers(mirrored ?? false)
        defer { setting.restore() }
        NSEDataBridge.mirrorBackendConfig()
        let suite = try #require(UserDefaults(suiteName: "group.ai.tabmail"))
        if mirrored == nil { suite.removeObject(forKey: "nse.useDevServers") }
        let expected: TabMailAuthProject = mirrored == true ? .development : .production
        #expect(NSEState.getAuthProject() == expected)
        #expect(NSEState.getPushWorkerURL() == (mirrored == true ? "https://push.tabmail.dev" : "https://push.tabmail.ai"))

        let h = CredentialTestHarness(), recorder = RefreshRecorder()
        try h.sessions.installNewSession(CredentialTestHarness.sessionData())
        let token = await NSETokenManager.validAccessToken(sessionStore: h.sessions) { try recorder.answer($0) }
        #expect(token == "fresh")
        Self.expectRefresh(recorder.requests, at: expected)
    }
}
