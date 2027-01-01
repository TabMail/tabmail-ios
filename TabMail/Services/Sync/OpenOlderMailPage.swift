/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Synchronization

/// A page of a folder's older mail that is on its way: listed, downloaded email by email and stored at its end, outside
/// the account's sync turn. A change read can take one of its emails out of the folder meanwhile. There is no row to
/// remove yet, so the page has to leave that email out when it is stored (#998).
///
/// In memory only: a page that dies with the app is listed afresh.
final class OpenOlderMailPage: Sendable {
    private let folderId: String
    private let gone = Mutex<Set<String>>([])
    private static let open = Mutex<[OpenOlderMailPage]>([])

    private init(folderId: String) { self.folderId = folderId }

    /// Call right before the page's list is asked for, and `close` however the page ends.
    static func begin(folderId: String) -> OpenOlderMailPage {
        let page = OpenOlderMailPage(folderId: folderId)
        open.withLock { $0.append(page) }
        return page
    }

    func close() {
        Self.open.withLock { $0.removeAll { $0 === self } }
    }

    /// The emails to leave out. Read inside the write that stores the page: a change read applies in a write of its own,
    /// so each is either noted here before or finds the stored row after.
    var emailsGone: Set<String> { gone.withLock { $0 } }

    /// What a change read says of a folder, inside the write that applies it. An email that came back is stored again.
    static func note(folderId: String, gone removed: [String], present: [String]) {
        for page in open.withLock({ $0.filter { $0.folderId == folderId } }) {
            page.gone.withLock { $0.formUnion(removed); $0.subtract(present) }
        }
    }

    #if DEBUG
    static func openCountForTesting(folderId: String) -> Int {
        open.withLock { $0.count { $0.folderId == folderId } }
    }
    #endif
}
