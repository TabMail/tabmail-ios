/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
@testable import TabMail

/// Holds every read of one draft's files until `release()`, and tells on which thread it ran. A read
/// on the main thread is only noted, never held: it would stop the test itself.
final class HeldDraftFileRead: Sendable {
    private struct Seen {
        var begun = false
        var onMain = false
    }

    private static let longestHoldSeconds: TimeInterval = 60
    private let seen = Mutex(Seen())
    private let gate = DispatchSemaphore(value: 0)

    init(dirName: String) {
        DraftAttachmentStorage.readHookForTesting.withLock { hook in
            hook = { [self] name in
                guard name == dirName else { return }
                let main = Thread.isMainThread
                seen.withLock {
                    $0.begun = true
                    if main { $0.onMain = true }
                }
                guard !main else { return }
                _ = gate.wait(timeout: .now() + Self.longestHoldSeconds)
                gate.signal()
            }
        }
    }

    var hasBegun: Bool { seen.withLock { $0.begun } }
    var ranOnMain: Bool { seen.withLock { $0.onMain } }

    /// Lets this read and every later one through.
    func release() { gate.signal() }

    /// Releases and takes the hook away. Call it in a `defer`.
    func finish() {
        release()
        DraftAttachmentStorage.readHookForTesting.withLock { $0 = nil }
    }
}
