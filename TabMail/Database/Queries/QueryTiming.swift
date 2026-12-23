/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Dispatch

/// Times a query function of this folder while debug logging is on.
///
/// The line goes to the console only: it is often written inside a write, and a line in the log
/// file would stay after a rollback.
enum QueryTiming {
    static func measure<T>(_ owner: Any.Type, _ name: StaticString, _ body: () throws -> T) rethrows -> T {
        try QueryTimer.run(
            owner, name, isOpen: { DebugModeManager.isLoggingEnabled() },
            now: { DispatchTime.now().uptimeNanoseconds },
            write: { line in
                if DebugModeManager.isLoggingEnabled() {
                    print(line)
                }
            }, body)
    }
}
