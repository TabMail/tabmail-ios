import Testing
@testable import TabMail

/// `which_ones` of the calendar edit and delete tools: what each value means to the queue and the
/// calendars, and that anything unclear is never taken for every occurrence.
@Suite("Which occurrences the user means: which_ones becomes the scope")
struct CalendarWhichOnesTests {

    private func scope(_ arguments: [String: JSONValue], repeats: Bool = true) -> String? {
        CalendarToolHelpers.stringArgOpt(
            CalendarWhichOnes(arguments).scoping(arguments, key: "edit_scope", repeats: repeats), "edit_scope")
    }

    @Test("Each value means its scope, in any case, and is told back by its own name",
          arguments: [("one", "this_only"), ("from_a_date_on", "this_and_following"), ("every_one", "all")])
    func valueToScope(value: String, expected: String) {
        #expect(scope(["which_ones": .string(value)]) == expected)
        #expect(scope(["which_ones": .string(value.uppercased())]) == expected)
        #expect(CalendarWhichOnes.value(forScope: expected) == value)
    }

    @Test("Missing, null, unknown or of another type: the user did not say, and there is no scope")
    func unclearIsNotSaid() {
        let unclear: [[String: JSONValue]] = [
            [:], ["which_ones": .null], ["which_ones": .string("")], ["which_ones": .string("all")],
            ["which_ones": .string("this_only")], ["which_ones": .bool(true)], ["which_ones": .int(1)],
            ["which_ones": .string("not_said")],
            // The scope of an earlier version is not an answer either, and does not get through.
            ["edit_scope": .string("all")], ["edit_scope": .string("all"), "which_ones": .string("not_said")],
        ]
        for arguments in unclear {
            #expect(CalendarWhichOnes(arguments) == .notSaid, "\(arguments)")
            #expect(scope(arguments) == nil, "\(arguments)")
        }
    }

    @Test("The scope replaces which_ones, and the other arguments stay")
    func otherArgumentsStay() {
        let scoped = CalendarWhichOnes.one.scoping(
            ["which_ones": .string("one"), "edit_scope": .string("all"), "recurrence_id": .string("r"), "title": .string("t")],
            key: "edit_scope", repeats: true)
        #expect(Set(scoped.keys) == ["edit_scope", "recurrence_id", "title"])
        #expect(CalendarToolHelpers.stringArgOpt(scoped, "edit_scope") == "this_only")
    }

    @Test("An event that does not repeat gets no scope and no recurrence_id", arguments: CalendarWhichOnes.allCases)
    func singleEventHasNone(_ which: CalendarWhichOnes) {
        let scoped = which.scoping(
            ["which_ones": .string(which.rawValue), "edit_scope": .string("all"), "recurrence_id": .string("r"), "title": .string("t")],
            key: "edit_scope", repeats: false)
        #expect(Set(scoped.keys) == ["title"])
    }
}
