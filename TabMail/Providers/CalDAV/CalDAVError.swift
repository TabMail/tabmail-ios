/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

enum CalDAVError: Error {
    case authFailed
    case httpError(Int, Data?)
    case notFound
    case preconditionFailed
    case discoveryFailed(String)
    case parseError(String)
    case noWritableCalendar
    /// The address to send to, typed, saved or named in the server's answer, is not https. Nothing was sent there.
    case unencryptedServer
}

extension CalDAVError: LocalizedError {
    /// Only `unencryptedServer` has words of its own, for a calendar that is already set up (Settings > Calendar and
    /// the calendar tools show it); nil keeps the system's text for the others.
    var errorDescription: String? {
        guard case .unencryptedServer = self else { return nil }
        return "This calendar's server uses an unencrypted connection, http://, so TabMail no longer connects to it. "
            + "Add the calendar again with its https:// address, then remove this account."
    }
}
