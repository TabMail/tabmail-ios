/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The sign-in project a session belongs to: its host and its publishable key. Both are public (the key only
/// names the project; what a caller may do is decided by its session). Production signs in at `auth.tabmail.ai`;
/// the dev servers sign in at the dev project's own host, since a sign-in name on the dev domain would need a
/// paid add-on. The app picks one from "Use Dev Servers" (`BackendConfig.authProject`); the notification
/// extension reads the app's mirrored choice (`NSEState.getAuthProject`).
struct TabMailAuthProject: Sendable, Equatable {
    let baseURL: String
    let publishableKey: String

    static let production = TabMailAuthProject(
        baseURL: "https://auth.tabmail.ai",
        publishableKey: "sb_publishable_1mtT87g-94P0yxFgM19Itw_P3ih9PUD")

    static let development = TabMailAuthProject(
        baseURL: "https://oyvjfhhkhsbgqwsgtrzd.supabase.co",
        publishableKey: "sb_publishable_orr_g_XrZXc2BC6GCmA3Ww_XDzqzUXi")

    static func forDevServers(_ useDevServers: Bool) -> TabMailAuthProject {
        useDevServers ? .development : .production
    }

    var host: String? { URL(string: baseURL)?.host()?.lowercased() }
}
