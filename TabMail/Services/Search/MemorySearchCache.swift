/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Per-user-turn pagination cache for `MemorySearchTool`.
/// Mirrors TB `memory_search.js:9-41` `searchSessions` map.
///
/// Reset at the start of each user message (top of
/// `AIService.sendChatMessage` / `AIChat.swift:23`) so paginated calls within
/// one turn reuse the cached hit list, but a new turn starts fresh.
actor MemorySearchCache {
    static let shared = MemorySearchCache()

    private var sessions: [String: [MemoryHit]] = [:]

    /// How many resets there have been. A search reads it before it looks in the cache and stores
    /// its hits only if no reset came since, so a search still running from an earlier turn (one
    /// canceled when demo mode started, say) can't fill the next turn's cache with what it found.
    private(set) var generation = 0

    /// Look up cached hits for a normalized-args JSON key.
    func get(_ key: String) -> [MemoryHit]? {
        sessions[key]
    }

    /// Store hits for a normalized-args JSON key, unless the cache was reset since `generation`
    /// was read.
    func set(_ key: String, _ hits: [MemoryHit], generation: Int) {
        guard generation == self.generation else { return }
        sessions[key] = hits
    }

    /// Reset all caches. Called from `AIService.sendChatMessage` top, and by
    /// `DemoModeService.exit` once demo turns are purged, so none stays readable.
    func reset() {
        sessions.removeAll()
        generation += 1
    }

    /// Build the cache key the way TB does in `memory_search.js:27-30`:
    /// JSON-encoded normalized args (query / from_date / to_date), plus the demo
    /// scope the search ran in (ADR-IOS-038: memory_search never crosses modes, so
    /// hits found in one mode are never served in the other). TB has no demo mode.
    static func makeKey(query: String, ids: [String] = [], fromDate: String?, toDate: String?, demoActive: Bool) -> String {
        // Sort-order-stable JSON via explicit key layout (matches TB's JSON.stringify
        // on its object, with the demo scope last). The ids are lower-case letters and digits.
        let q = escape(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let f = escape(fromDate ?? "")
        let t = escape(toDate ?? "")
        let i = ids.map { "\"\(escape($0))\"" }.joined(separator: ",")
        return "{\"query\":\"\(q)\",\"from_date\":\"\(f)\",\"to_date\":\"\(t)\",\"ids\":[\(i)],\"demo\":\(demoActive)}"
    }

    /// JSON string escape — backslashes and double quotes. Enough for the three
    /// string fields we encode; tool args are user-entered text, not untrusted JSON.
    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Test hooks

extension MemorySearchCache {
    /// Returns the number of cached keys. Used by tests to assert reset cleared state.
    func _testKeyCount() -> Int { sessions.count }
}
