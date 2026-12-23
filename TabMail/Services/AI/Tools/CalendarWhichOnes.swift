/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Which occurrences of a repeating event the user's words mean, as the assistant sorted them:
/// `which_ones` of `calendar_event_edit` and `calendar_event_delete` (protocol 2.0.2). The one
/// place it becomes the scope the tools, the queue and the calendars work with (`edit_scope`,
/// `delete_scope`).
enum CalendarWhichOnes: String, CaseIterable {
    case one
    case fromADateOn = "from_a_date_on"
    case everyOne = "every_one"
    /// The user did not say, or the assistant left it out or gave anything else: nothing is
    /// changed and the user is asked (`CalendarSeriesQuestion`). Never taken for "every_one".
    case notSaid = "not_said"

    static let argument = "which_ones"

    init(_ arguments: [String: JSONValue]) {
        self = CalendarToolHelpers.stringArgOpt(arguments, Self.argument)
            .flatMap { Self(rawValue: $0.lowercased()) } ?? .notSaid
    }

    /// The scope, nil when the user did not say.
    var scope: String? {
        switch self {
        case .one: "this_only"
        case .fromADateOn: "this_and_following"
        case .everyOne: "all"
        case .notSaid: nil
        }
    }

    /// The value a scope is told to the assistant with.
    static func value(forScope scope: String) -> String {
        allCases.first { $0.scope == scope }?.rawValue ?? scope
    }

    /// `arguments` for a tool to go on with: `which_ones` out, and the scope it means under `key`.
    /// An event that does not repeat has no occurrences: it gets no scope and no `recurrence_id`,
    /// whatever was given. A scope the assistant gave itself is dropped.
    func scoping(_ arguments: [String: JSONValue], key: String, repeats: Bool) -> [String: JSONValue] {
        var scoped = arguments
        scoped.removeValue(forKey: Self.argument)
        scoped[key] = repeats ? scope.map { .string($0) } : nil
        if !repeats { scoped.removeValue(forKey: "recurrence_id") }
        return scoped
    }

    /// What the assistant is told when it means one occurrence and names none.
    static let needsOccurrence =
        "which_ones 'one' needs recurrence_id: the occurrence's start_iso as calendar_event_read shows it"
}
