/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Changes "Use Dev Servers", the one setting that picks both the servers and the sign-in project
/// (`BackendConfig.authProject`). A session belongs to the project that issued it, so a change made while signed in
/// signs out first, at the project the session came from; when the sign-out cannot clear the session, the setting is
/// not changed. Locking the debug menu turns dev off, so it goes through here too.
@MainActor
enum DevServersSwitch {
    /// Sets the setting to `on`. Returns false, changing nothing, when the sign-out could not clear the session.
    static func set(_ on: Bool,
                    isSignedIn: () -> Bool = { TabMailAuthService.getSession() != nil },
                    signOut: () async -> Bool = { await TabMailAuthService.signOut() }) async -> Bool {
        guard BackendConfig.useDevServers != on else { return true }
        if isSignedIn(), !(await signOut()) { return false }
        BackendConfig.useDevServers = on
        // The extension reads the servers from the App Group: its project, push worker and sync relay.
        NSEDataBridge.mirrorBackendConfig()
        return true
    }
}
