/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Dispatch

/// The timing of one query function, shared by `QueryTiming` (the app's queries) and
/// `SharedQueryTiming` (this folder's queries).
enum QueryTimer {
    /// Runs `body` once and passes its value or error through. When `isOpen` answers true, it
    /// then writes one line: the function, its milliseconds and, for a collection, its row count.
    /// When it answers false, the clock is never read.
    static func run<T>(
        _ owner: Any.Type, _ name: StaticString,
        isOpen: () -> Bool, now: () -> UInt64, write: (String) -> Void,
        _ body: () throws -> T
    ) rethrows -> T {
        guard isOpen() else { return try body() }
        let start = now()
        var rows = ""
        defer {
            let tenths = (now() - start) / 100_000
            write("[Query] \(owner).\(name) \(tenths / 10).\(tenths % 10) ms\(rows)")
        }
        let value = try body()
        if let collection = value as? any Collection { rows = " rows=\(collection.count)" }
        return value
    }
}

/// Times a query function of this folder in debug builds, on the console only.
enum SharedQueryTiming {
    static func measure<T>(_ owner: Any.Type, _ name: StaticString, _ body: () throws -> T) rethrows -> T {
        #if DEBUG
        return try QueryTimer.run(
            owner, name, isOpen: { true }, now: { DispatchTime.now().uptimeNanoseconds },
            write: { print($0) }, body)
        #else
        return try body()
        #endif
    }
}
