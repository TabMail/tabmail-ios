import Foundation
@testable import TabMail

/// The arguments the assistant sends the calendar tools for a scope a test names as the queue reads
/// it: `edit_scope` or `delete_scope` out, the `which_ones` that means it in. An edit that names no
/// scope means the occurrence its `recurrence_id` gives, else every occurrence; a delete that names
/// none says nothing. A test that gives `which_ones` itself is left as it is.
enum WhichOnesArguments {
    static func edit(_ arguments: [String: JSONValue]) -> [String: JSONValue] {
        translated(arguments, key: "edit_scope",
                   unnamed: CalendarToolHelpers.stringArgOpt(arguments, "recurrence_id") == nil ? .everyOne : .one)
    }

    static func delete(_ arguments: [String: JSONValue]) -> [String: JSONValue] {
        translated(arguments, key: "delete_scope", unnamed: nil)
    }

    private static func translated(_ arguments: [String: JSONValue], key: String,
                                   unnamed: CalendarWhichOnes?) -> [String: JSONValue] {
        guard arguments[CalendarWhichOnes.argument] == nil else { return arguments }
        var sent = arguments
        let named = CalendarToolHelpers.stringArgOpt(sent, key).map { CalendarWhichOnes.value(forScope: $0) }
        sent.removeValue(forKey: key)
        if let value = named ?? unnamed?.rawValue { sent[CalendarWhichOnes.argument] = .string(value) }
        return sent
    }
}
