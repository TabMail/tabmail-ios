/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// One scope's map between the values the filter hid and their placeholders: a chat session, a reply or inline-edit
/// job, or a single request. It lives in memory only and is never stored, logged, synced or sent. Its changes are
/// serialized: each filter call runs as one transaction on it.
final class PrivacyFilterContext: Sendable {
    struct Map {
        /// The original as written, by its code units (two spellings that only render alike are two originals), to its
        /// placeholder: the same original always gets the same placeholder in the scope, whichever kind found it first.
        var byOriginal: [[UInt16]: PrivacyPlaceholder] = [:]
        /// A value as read (`PrivacyDetection.spread`) to the placeholder that hides its other whole occurrences.
        var bySpread: [[UInt16]: PrivacyPlaceholder] = [:]
        /// Every id the scope issued. A new original whose id is already here is a different value under the same id:
        /// the call fails closed (`idCollision`).
        var ids: Set<String> = []
        /// A stored text's token whose id is not the one this scope's key gives its value (an id made under another key
        /// before the devices converged, or a site spelled otherwise), to that value: restore fills it, and its id is
        /// in `ids`, so no other value can take it.
        var aliases: [PrivacyPlaceholder: [UInt16]] = [:]
        /// UTF-8 bytes of the spread values the occurrence search is built from (`PrivacyRequestFilter.searchedAgain`),
        /// for the bound: the memory and time of the search follow them. Originals and links are not counted; the
        /// entry bound limits those.
        var bytes = 0
    }

    let bound: PrivacyFilterConfig.Context
    /// The account's key every id of this scope is made with, read once when the scope starts.
    let key: PrivacyKey
    private let map = Mutex(Map())

    init(config: PrivacyFilterConfig, key: PrivacyKey) {
        bound = config.context
        self.key = key
    }

    /// Runs `change` on a copy of the map under the lock and keeps the copy only if `change` returns and the copy is
    /// within the bound, so a failed call leaves the context as it was. The bound limits the map, never the content
    /// that is stored or sent: a call past it sends nothing and fails closed.
    func transaction<Result>(_ change: (inout Map) throws -> sending Result) throws -> sending Result {
        try map.withLock { map in
            var copy = map
            let result = try change(&copy)
            try checkBound(copy)
            map = copy
            return result
        }
    }

    /// Throws when `map` is past the bound: the map a call keeps, every entry counted, checked when its transaction
    /// ends. The values a call's search is built from are held to the same bound earlier, before the search is built
    /// (`PrivacyRequestFilter.checkWorkingMap`).
    func checkBound(_ map: Map) throws {
        guard map.byOriginal.count <= bound.maximumEntries, map.bytes <= bound.maximumBytes else {
            throw PrivacyFilterError.contextBound
        }
    }

    /// A read of the map, for tests and the later restore step.
    var snapshot: Map { map.withLock { $0 } }
}
