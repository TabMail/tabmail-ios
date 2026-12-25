/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// How many calls the assistant sent to Google for one account on this phone, for the calendar and for mail apart
/// (ADR-IOS-134). All users of the app share one daily number at Google, so a phone that keeps asking must end
/// some time. Normal use stays far below `limit`.
///
/// It keeps one small number for each of the last `days` days in the app's settings, and nothing about the calls.
struct GoogleAssistantCalls: Sendable {
    let accountId: String
    var now: @Sendable () -> Date = { Date() }

    static let limit = 4_000
    /// Kept back for what is under way at the limit, whose reading would otherwise go on without an end at a server
    /// that keeps failing.
    static let reserve = 100
    static let days = 7
    /// Google's day ends at midnight there.
    private static let zone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
    private static let secondsPerDay = 86_400
    /// Two calls at once must not count as one.
    private static let counting = Mutex(())

    /// Called for every request, whatever comes back: Google counts failed ones too.
    func add(_ kind: GoogleAssistantPermission) {
        Self.counting.withLock { _ in
            var counts = recent(kind)
            counts[today, default: 0] += 1
            let stored = Dictionary(uniqueKeysWithValues: counts.map { (String($0), $1) })
            UserDefaults.standard.set(stored, forKey: Self.key(kind, accountId))
        }
    }

    /// The day enough old calls have dropped out for something new (its start in GMT), or nil when calls are left now:
    /// for something new, or with `finishing` for what is under way.
    func usedUpUntil(_ kind: GoogleAssistantPermission, finishing: Bool = false) -> Date? {
        let counts = recent(kind)
        var left = counts.values.reduce(0, +)
        guard left >= Self.limit + (finishing ? Self.reserve : 0) else { return nil }
        for (day, count) in counts.sorted(by: { $0.key < $1.key }) {
            left -= count
            if left < Self.limit { return Date(timeIntervalSince1970: TimeInterval((day + Self.days) * Self.secondsPerDay)) }
        }
        return nil
    }

    static func forget(accountId: String) {
        for kind in GoogleAssistantPermission.allCases { UserDefaults.standard.removeObject(forKey: key(kind, accountId)) }
    }

    /// The last days' numbers by day. A day after today comes from a clock that was wrong, and would count for too long.
    private func recent(_ kind: GoogleAssistantPermission) -> [Int: Int] {
        let today = today
        let stored = UserDefaults.standard.dictionary(forKey: Self.key(kind, accountId)) as? [String: Int] ?? [:]
        return stored.reduce(into: [:]) { counts, entry in
            guard let day = Int(entry.key), day > today - Self.days, day <= today else { return }
            counts[day] = entry.value
        }
    }

    /// Google's day now, as the number of days since 1970.
    private var today: Int {
        let now = now()
        return Int(((now.timeIntervalSince1970 + Double(Self.zone.secondsFromGMT(for: now))) / Double(Self.secondsPerDay)).rounded(.down))
    }

    private static func key(_ kind: GoogleAssistantPermission, _ accountId: String) -> String {
        "assistantCalls.\(kind.rawValue).\(accountId)"
    }
}
