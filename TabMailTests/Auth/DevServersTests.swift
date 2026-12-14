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
            if let dev { defaults.set(dev, forKey: "debug_use_dev_servers_dev_project") } else { defaults.removeObject(forKey: "debug_use_dev_servers_dev_project") }
            NSEDataBridge.mirrorBackendConfig()
            let suite = UserDefaults(suiteName: "group.ai.tabmail")
            if let mirrored { suite?.set(mirrored, forKey: "nse.useDevServers") } else { suite?.removeObject(forKey: "nse.useDevServers") }
        }
    }

    static func devServers(_ on: Bool, unlocked: Bool = true) -> Setting {
        let defaults = UserDefaults.standard
        let setting = Setting(unlock: defaults.object(forKey: "debug_mode_unlocked"),
                              dev: defaults.object(forKey: "debug_use_dev_servers_dev_project"),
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
    @Test("The setting stored before it picked the sign-in project is not read: an install that had it on starts on production")
    func earlierSettingIsNotRead() {
        let setting = Self.devServers(false)
        let earlier = UserDefaults.standard.object(forKey: "debug_use_dev_servers")
        defer {
            if let earlier { UserDefaults.standard.set(earlier, forKey: "debug_use_dev_servers") } else { UserDefaults.standard.removeObject(forKey: "debug_use_dev_servers") }
            setting.restore()
        }
        UserDefaults.standard.removeObject(forKey: "debug_use_dev_servers_dev_project")
        UserDefaults.standard.set(true, forKey: "debug_use_dev_servers")
        #expect(Self.configured() == Self.productionHosts)
        #expect(BackendConfig.authProject == .production)
    }

    /// Records each sign-out the switch asks for, with the sign-in project at that moment.
    @MainActor
    final class SignOutRecorder {
        var projects: [TabMailAuthProject] = []
        let clears: Bool
        init(clears: Bool) { self.clears = clears }
        func signOut() async -> Bool {
            projects.append(BackendConfig.authProject)
            return clears
        }
    }

    @MainActor
    @Test("Switching while signed in signs out first, at the project the session came from, then switches", arguments: [true, false])
    func switchSignsOutFirst(on: Bool) async {
        let setting = Self.devServers(!on)
        defer { setting.restore() }
        let recorder = SignOutRecorder(clears: true)
        let switched = await DevServersSwitch.set(on, isSignedIn: { true }, signOut: { await recorder.signOut() })
        #expect(switched)
        #expect(recorder.projects == [on ? .production : .development])
        #expect(BackendConfig.useDevServers == on)
        #expect(NSEState.getAuthProject() == (on ? .development : .production))
        let suite = UserDefaults(suiteName: "group.ai.tabmail")
        #expect(suite?.string(forKey: "nse.pushWorkerURL") == (on ? "https://push.tabmail.dev" : "https://push.tabmail.ai"))
        #expect(suite?.string(forKey: "nse.syncBaseURL") == (on ? "https://sync.tabmail.dev" : "https://sync.tabmail.ai"))
    }

    /// Answers every push worker request with a 200 and records the host it went to.
    final class PushHostRecorder: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var recorded: [String] = []
        static func reset() { lock.withLock { recorded = [] } }
        static var hosts: [String] { lock.withLock { recorded } }
        override class func canInit(with request: URLRequest) -> Bool {
            ["push.tabmail.ai", "push.tabmail.dev"].contains(request.url?.host ?? "")
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.withLock { Self.recorded.append(request.url?.host ?? "") }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("The app's push client sends each request to the push worker the setting names when it is sent, not when the client was made")
    func pushRequestFollowsTheSetting() async {
        let setting = Self.devServers(false)
        defer { setting.restore() }
        PushHostRecorder.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushHostRecorder.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = PushClient(session: session, authTokenProvider: { "push-test-token" })
        try? await client.unregisterDevice(deviceId: "push-test-device")
        BackendConfig.useDevServers = true
        try? await client.unregisterDevice(deviceId: "push-test-device")
        #expect(PushHostRecorder.hosts == ["push.tabmail.ai", "push.tabmail.dev"])
    }

    /// Records the switch Lock asks for, with debug mode's state and the setting at that moment.
    @MainActor
    final class LockSwitchRecorder {
        var seen: [(unlocked: Bool, dev: Bool)] = []
        let clears: Bool
        init(clears: Bool) { self.clears = clears }
        func switchOff() async -> Bool {
            seen.append((DebugModeManager.shared.isUnlocked, BackendConfig.useDevServers))
            if clears { BackendConfig.useDevServers = false }
            return clears
        }
    }

    @MainActor
    @Test("Locking debug mode switches Use Dev Servers off first, and stays unlocked when that switch is refused", arguments: [true, false])
    func lockSwitchesServersOffFirst(clears: Bool) async {
        let setting = Self.devServers(true)
        let wasUnlocked = DebugModeManager.shared.isUnlocked
        defer {
            DebugModeManager.shared.isUnlocked = wasUnlocked
            setting.restore()
        }
        DebugModeManager.shared.isUnlocked = true
        let recorder = LockSwitchRecorder(clears: clears)
        let locked = await DebugModeManager.shared.lock(switchServersOff: { await recorder.switchOff() })
        #expect(locked == clears)
        #expect(recorder.seen.count == 1)
        #expect(recorder.seen.first?.unlocked == true)
        #expect(recorder.seen.first?.dev == true)
        #expect(DebugModeManager.shared.isUnlocked == !clears)
        #expect(BackendConfig.useDevServers == !clears)
    }

    @MainActor
    @Test("A switch whose sign-out cannot clear the session is not made", arguments: [true, false])
    func refusedSignOutKeepsTheSetting(on: Bool) async {
        let setting = Self.devServers(!on)
        defer { setting.restore() }
        NSEDataBridge.mirrorBackendConfig()
        let recorder = SignOutRecorder(clears: false)
        let switched = await DevServersSwitch.set(on, isSignedIn: { true }, signOut: { await recorder.signOut() })
        #expect(!switched)
        #expect(recorder.projects.count == 1)
        #expect(BackendConfig.useDevServers == !on)
        #expect(NSEState.getAuthProject() == (on ? .production : .development))
    }

    @MainActor
    @Test("Signed out, or asked for the setting it already has, the switch signs nothing out")
    func noSignOutWhenNothingToSignOut() async {
        let setting = Self.devServers(false)
        defer { setting.restore() }
        let recorder = SignOutRecorder(clears: true)
        #expect(await DevServersSwitch.set(false, isSignedIn: { true }, signOut: { await recorder.signOut() }))
        #expect(await DevServersSwitch.set(true, isSignedIn: { false }, signOut: { await recorder.signOut() }))
        #expect(recorder.projects.isEmpty)
        #expect(BackendConfig.useDevServers)
    }

    /// Records the sign-in requests and refuses each with a 400, so nothing is written.
    final class RefusingAuthServer: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { recorded } }
        func refuse(_ request: URLRequest) throws -> (Data, URLResponse) {
            lock.withLock { recorded.append(request) }
            return (Data(#"{"msg":"test refusal"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
    }

    @MainActor
    @Test("The email code is sent and verified at the sign-in project the setting names, with that project's key", arguments: [false, true])
    func emailCodeFollowsTheSetting(useDevServers: Bool) async {
        let setting = Self.devServers(useDevServers)
        defer { setting.restore() }
        let server = RefusingAuthServer()
        TabMailAuthService._setSignInTransportForTesting { try server.refuse($0) }
        defer { TabMailAuthService._setSignInTransportForTesting(nil) }
        let service = TabMailAuthService()
        _ = try? await service.sendEmailOTP(email: "user@example.com")
        _ = try? await service.verifyEmailOTP(email: "user@example.com", code: "123456")
        let project: TabMailAuthProject = useDevServers ? .development : .production
        let requests = server.requests
        #expect(requests.map { $0.url?.absoluteString } == [project.baseURL + "/auth/v1/otp", project.baseURL + "/auth/v1/verify"])
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "apikey") == project.publishableKey)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + project.publishableKey)
        }
    }

    @MainActor
    @Test("The user metadata update goes to the sign-in project the setting names, with that project's key", arguments: [false, true])
    func userMetadataFollowsTheSetting(useDevServers: Bool) async throws {
        let setting = Self.devServers(useDevServers)
        let previousSession = TabMailSessionStore.shared.loadActiveSession()?.data
        let server = RefusingAuthServer()
        TabMailAuthService._setSignInTransportForTesting { try server.refuse($0) }
        defer {
            TabMailAuthService._setSignInTransportForTesting(nil)
            TabMailAuthService.completeSession(mode: .deactivate, notify: false)
            if let previousSession { _ = try? TabMailSessionStore.shared.installNewSession(previousSession) }
            setting.restore()
        }
        _ = try TabMailSessionStore.shared.installNewSession(CredentialTestHarness.sessionData(access: "metadata-access", refresh: "metadata-refresh", expired: false))
        _ = try? await TabMailAuthService.updateUserMetadata(["test": true])
        let project: TabMailAuthProject = useDevServers ? .development : .production
        let requests = server.requests
        #expect(requests.map { $0.url?.absoluteString } == [project.baseURL + "/auth/v1/user"])
        guard requests.count == 1 else { return }
        #expect(requests[0].value(forHTTPHeaderField: "apikey") == project.publishableKey)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer metadata-access")
    }

    @MainActor
    @Test("The user metadata update goes to the project the setting named at its start, even when the setting changes while it waits for its token", arguments: [false, true])
    func userMetadataUsesTheSettingAtItsStart(useDevServers: Bool) async {
        let setting = Self.devServers(useDevServers)
        defer { setting.restore() }
        let server = RefusingAuthServer()
        TabMailAuthService._setSignInTransportForTesting { try server.refuse($0) }
        defer { TabMailAuthService._setSignInTransportForTesting(nil) }
        _ = try? await TabMailAuthService.updateUserMetadata(["test": true], validToken: {
            BackendConfig.useDevServers = !useDevServers
            return .success("metadata-access")
        })
        let project: TabMailAuthProject = useDevServers ? .development : .production
        let requests = server.requests
        #expect(requests.map { $0.url?.absoluteString } == [project.baseURL + "/auth/v1/user"])
        guard requests.count == 1 else { return }
        #expect(requests[0].value(forHTTPHeaderField: "apikey") == project.publishableKey)
    }

    @MainActor
    @Test("The logout goes to the project it is built for, with that project's key", arguments: [
        TabMailAuthProject.production, .development,
    ])
    func logoutFollowsTheProject(project: TabMailAuthProject) {
        let request = TabMailAuthService.logoutRequest(accessToken: "test-access", project: project)
        #expect(request.url?.absoluteString == project.baseURL + "/auth/v1/logout?scope=local")
        #expect(request.value(forHTTPHeaderField: "apikey") == project.publishableKey)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-access")
    }
}
