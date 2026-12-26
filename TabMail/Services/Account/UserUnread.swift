/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Synchronization

/// The emails the user has set to Unread, in the order of the taps, so that a screen's automatic mark
/// as read never undoes a tap made after the screen was opened (#1021). A screen keeps `current()`
/// from when it was opened and asks `wasSet(_:after:)` before it marks an email read by itself.
///
/// In memory only: a running number and an entry per email id, gone when a tap on Read or a screen's own
/// mark reads the email, or when the app ends. Another way of reading it, such as archiving, leaves the
/// entry, which is harmless: a screen opened later starts at a higher number.
enum UserUnread {
    private struct State {
        var count: UInt64 = 0
        var last: [String: UInt64] = [:]
    }
    private static let state = Mutex(State())

    static func current() -> UInt64 {
        state.withLock { $0.count }
    }

    /// The user set this email to Unread.
    static func note(_ headerId: String) {
        state.withLock { state in
            state.count += 1
            state.last[headerId] = state.count
        }
    }

    /// The email is read again.
    static func forget(_ headerId: String) {
        state.withLock { _ = $0.last.removeValue(forKey: headerId) }
    }

    static func wasSet(_ headerId: String, after count: UInt64) -> Bool {
        state.withLock { ($0.last[headerId] ?? 0) > count }
    }

    /// A stored move gave the emails new ids (`MailPointerMoves.publish`). The old ids
    /// stay, which is harmless.
    static func follow(_ records: [HeaderRekeyRecord]) {
        state.withLock { state in
            for record in records {
                if let count = state.last[record.oldHeaderId] { state.last[record.newHeaderId] = count }
            }
        }
    }
}
