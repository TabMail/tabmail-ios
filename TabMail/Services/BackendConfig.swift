/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Centralized backend URL configuration.
/// ALL builds default to production endpoints — dev servers are an explicit
/// opt-in via Settings > Debug > "Use Dev Servers" toggle, persisted in
/// UserDefaults. Changing the toggle requires an app restart to take effect
/// for all services (Device Sync reconnects automatically).
///
/// The dev servers are the production names on the dev domain (`tabmail.dev`), and they sign in at the dev
/// project (`authProject`). The one exception is the Apple sandbox purchase receiver, which stays a production
/// deployment on `tabmail.ai` (`appleWebhookBaseURL`).
enum BackendConfig {
    /// Not the earlier `debug_use_dev_servers`: the setting now also picks the sign-in project, and an install that had
    /// it on holds a production session. A new key starts every install on production once, and turning it on signs
    /// out first (`DevServersSwitch`), so that session never reaches the dev servers.
    private static let devOverrideKey = "debug_use_dev_servers_dev_project"

    /// Whether dev servers are active. Requires debug mode to be unlocked.
    /// When debug mode is locked, always returns false (production servers).
    ///
    /// The default is PROD even for DEBUG builds: unlocking the debug menu
    /// used to silently flip DEBUG builds to dev (`#if DEBUG` default-true),
    /// which broke `/demo/start` the moment the operator unlocked the menu to
    /// use demo recording — the dev environment's auth gate rejects the
    /// unauthenticated demo mint. Dev is now toggle-only (2026-07-02).
    static var useDevServers: Bool {
        get {
            guard UserDefaults.standard.bool(forKey: "debug_mode_unlocked") else { return false }
            return UserDefaults.standard.object(forKey: devOverrideKey) as? Bool ?? false
        }
        set {
            UserDefaults.standard.set(newValue, forKey: devOverrideKey)
        }
    }

    static var apiBaseURL: URL {
        useDevServers
            ? URL(string: "https://api.tabmail.dev")!
            : URL(string: "https://api.tabmail.ai")!
    }

    /// Device Sync's HTTPS base and socket address from one read of the setting. A connect takes
    /// both from one snapshot, so it asks for its pass at the host its socket then opens.
    static var syncEndpoints: (base: String, webSocket: String) {
        useDevServers
            ? ("https://sync.tabmail.dev", "wss://sync.tabmail.dev/ws")
            : ("https://sync.tabmail.ai", "wss://sync.tabmail.ai/ws")
    }

    static var syncBaseURL: String { syncEndpoints.base }

    static var templatesBaseURL: URL {
        useDevServers
            ? URL(string: "https://templates.tabmail.dev")!
            : URL(string: "https://templates.tabmail.ai")!
    }

    static var billingBaseURL: URL {
        useDevServers
            ? URL(string: "https://billing.tabmail.dev")!
            : URL(string: "https://billing.tabmail.ai")!
    }

    /// The forms worker's public, anonymous trial-feedback endpoint (`TrialFeedback`).
    static var trialFeedbackURL: URL {
        useDevServers
            ? URL(string: "https://forms.tabmail.dev/feedback/trial")!
            : URL(string: "https://forms.tabmail.ai/feedback/trial")!
    }

    /// The push worker. Read once when `PushNotificationService` builds its client, so a toggle change
    /// takes effect at the next launch.
    static var pushBaseURL: String {
        useDevServers ? "https://push.tabmail.dev" : "https://push.tabmail.ai"
    }

    /// The sign-in project. A session refreshes and signs out at the project that issued it, so switching
    /// the toggle while signed in leaves a session the other project refuses: sign out first.
    static var authProject: TabMailAuthProject {
        TabMailAuthProject.forDevServers(useDevServers)
    }

    static var appleWebhookBaseURL: URL {
        useDevServers
            ? URL(string: "https://apple-webhook-dev.tabmail.ai")!
            : URL(string: "https://apple-webhook.tabmail.ai")!
    }
}
