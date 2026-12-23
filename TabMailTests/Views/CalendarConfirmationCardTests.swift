import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The calendar confirmation card shows the whole event: the user confirms what it shows. Measured
/// as laid out, since a cut line keeps its whole text for VoiceOver.
@Suite("Calendar confirmation card shows the whole event")
@MainActor
struct CalendarConfirmationCardTests {
    typealias Action = AgentToolRouter.ActionConfirmation.ActionType

    private static let width: CGFloat = 320

    private static func height(
        _ action: Action, title: String = "Planning", attendees: [String] = [], changes: [String] = [], notes: String? = nil,
        allDay: Bool = false, zone: String? = nil, textSize: DynamicTypeSize = .large
    ) -> CGFloat {
        let event = AgentToolRouter.ActionConfirmation.CalendarEventDetail(
            eventId: "", calendarId: "", title: title, startDate: Date(), endDate: Date().addingTimeInterval(3_600),
            isAllDay: allDay, changes: changes, attendees: attendees, timeZoneId: zone, notes: notes)
        let confirmation = AgentToolRouter.ActionConfirmation(
            action: action, emails: [], contacts: [], calendarEvents: [event], templates: [], onRespond: { _ in })
        let controller = UIHostingController(rootView: ActionConfirmationCard(confirmation: confirmation).dynamicTypeSize(textSize))
        return controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// The height one more line of the card's small text takes, at the least.
    private static let line = UIFont.preferredFont(forTextStyle: .caption2).lineHeight

    @Test("Every guest has a row of their own, a repeated one too", arguments: [6, 20])
    func everyGuestShows(count: Int) {
        let guests = (1...count).map { "Guest \($0) <guest\($0)@example.com>" }
        let five = Self.height(.calendarEventCreate, attendees: Array(guests.prefix(5)))
        let all = Self.height(.calendarEventCreate, attendees: guests)
        #expect(all >= five + CGFloat(count - 5) * Self.line, "\(count) guests: \(all), five: \(five)")
        let repeated = Self.height(.calendarEventCreate, attendees: Array(repeating: guests[0], count: count))
        #expect(repeated >= five + CGFloat(count - 5) * Self.line, "\(count) times one guest: \(repeated), five: \(five)")
    }

    @Test("A guest longer than the card is wide wraps, on the create and the edit card")
    func longGuestWraps() {
        let short = "Guest <guest@example.com>"
        let long = String(repeating: "Guest ", count: 30) + "<guest@example.com>"
        let create = Self.height(.calendarEventCreate, attendees: [long]) - Self.height(.calendarEventCreate, attendees: [short])
        #expect(create >= 2 * Self.line, "the create card grew by \(create)")
        let edit = Self.height(.calendarEventEdit, changes: ["attendees + \(long)"])
            - Self.height(.calendarEventEdit, changes: ["attendees + \(short)"])
        #expect(edit >= 2 * Self.line, "the edit card grew by \(edit)")
    }

    @Test("Line breaks in the title and in a change, such as a new place, make no line of their own",
          arguments: [Action.calendarEventCreate, .calendarEventEdit, .calendarEventDelete])
    func lineBreaksMakeNoLines(action: Action) {
        for lineBreak in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{B}", String(repeating: " ", count: 400), String(repeating: "\u{3000}", count: 400)] {
            let (broken, plain) = ("Lunch\(lineBreak)1 guest\(lineBreak)Ana", "Lunch 1 guest Ana")
            #expect(Self.height(action, title: broken) == Self.height(action, title: plain), "title, \(lineBreak.debugDescription)")
            #expect(Self.height(action, changes: ["location: \(broken)"]) == Self.height(action, changes: ["location: \(plain)"]),
                    "change, \(lineBreak.debugDescription)")
        }
    }

    @Test("A title longer than the card is wide wraps, and two equal changes both show")
    func longTitleWraps() {
        let title = Self.height(.calendarEventDelete, title: String(repeating: "Planning ", count: 30)) - Self.height(.calendarEventDelete)
        #expect(title >= 2 * Self.line, "the card grew by \(title)")
        let twice = Self.height(.calendarEventEdit, changes: ["start → x", "start → x"]) - Self.height(.calendarEventEdit, changes: ["start → x"])
        #expect(twice >= Self.line, "the card grew by \(twice)")
    }

    @Test("A card's line keeps the text, and a run of spaces, line breaks and direction marks is one space")
    func cardLineKeepsTheText() {
        #expect(CalendarToolHelpers.cardLine("a\nb\r\nc\u{2028}d\u{2029}e\u{85}f\u{202E}g\u{1}h\t") == "a b c d e f g h")
        for space in [" ", "\u{3000}", "\u{A0}", "\t", "\u{FEFF}"] {
            let run = String(repeating: space, count: 400)
            #expect(CalendarToolHelpers.cardLine("\(run)Ana\(run)Bo\(run)") == "Ana Bo", "\(space.debugDescription)")
            #expect(CalendarToolHelpers.cardGuest(email: "cy@example.com", name: "Ana\(run)Bo") == "Ana Bo <cy@example.com>", "\(space.debugDescription)")
        }
        let address = "\u{202E}cy@example.com\nbo@example.com"
        #expect(CalendarToolHelpers.cardGuest(email: address, name: nil) == "cy@example.com bo@example.com")
        #expect(CalendarToolHelpers.cardGuest(email: address, name: "Ana") == "Ana <cy@example.com bo@example.com>")
        #expect(CalendarToolHelpers.cardGuest(email: "cy@example.com", name: " \n ") == "cy@example.com")
        #expect(CalendarToolHelpers.cardLine("Lunch <br> **b** 👩‍👩‍👧 日本 café") == "Lunch <br> **b** 👩‍👩‍👧 日本 café")
    }

    /// Six lines, so the event being deleted stays on the screen above them.
    @Test("A delete card shows six lines of the event's description")
    func deleteCardKeepsTheDescriptionShort() {
        func notes(_ lines: Int) -> String { (1...lines).map { "Agenda line \($0)" }.joined(separator: "\n") }
        let six = Self.height(.calendarEventDelete, notes: notes(6))
        #expect(Self.height(.calendarEventDelete, notes: notes(40)) == six)
        #expect(six > Self.height(.calendarEventDelete, notes: notes(5)), "six lines: \(six)")
    }

    /// Cut to one line each, a timed event's row and an all-day one's would be the same height.
    @Test("The times and the time zone wrap at a large text size")
    func timesAndZoneWrap() {
        let size = DynamicTypeSize.accessibility5
        let times = Self.height(.calendarEventCreate, textSize: size) - Self.height(.calendarEventCreate, allDay: true, textSize: size)
        #expect(times >= 2 * Self.line, "the times added \(times)")
        let zone = Self.height(.calendarEventCreate, zone: "America/Argentina/ComodRivadavia", textSize: size)
            - Self.height(.calendarEventCreate, textSize: size)
        let lineAtSize = UIFont.preferredFont(
            forTextStyle: .caption2, compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)).lineHeight
        #expect(zone >= 1.8 * lineAtSize, "the zone added \(zone), a line is \(lineAtSize)")
    }

    @Test("The whole description shows, on the create and the edit card", arguments: [Action.calendarEventCreate, .calendarEventEdit])
    func wholeDescriptionShows(action: Action) {
        func notes(_ lines: Int) -> String { (1...lines).map { "Agenda line \($0)" }.joined(separator: "\n") }
        let six = Self.height(action, notes: notes(6))
        let forty = Self.height(action, notes: notes(40))
        // The lines are drawn to whole pixels, a little under the font's line height: together they lack
        // less than one line, so a single line cut would show.
        #expect(forty > six + 33 * Self.line, "40 lines: \(forty), six: \(six)")
    }
}
