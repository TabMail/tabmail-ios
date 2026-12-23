import Foundation
import Testing
@testable import TabMail

/// When the chat holds the user's answer about every occurrence of a series: read from its rows,
/// and nothing less than the app's line, the assistant's question and the user's message counts.
@Suite("The question before every occurrence of a series is changed: what counts as answered")
@MainActor
struct CalendarSeriesQuestionTests {

    private static let series = "acc-1:standup"
    private static let other = "acc-1:retro"
    private static let question = "Just this one, or all of them, past ones too?"

    private func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text, timestamp: Date()) }
    private func assistant(_ text: String) -> ChatMessage { ChatMessage(role: .agent, content: text, timestamp: Date()) }
    private func line(_ series: String...) -> ChatMessage {
        ChatMessage(role: .agent, content: CalendarSeriesQuestion.chatLine, timestamp: Date(), asksAboutSeries: Set(series))
    }
    private func card(_ series: String?) -> ChatMessage {
        ChatMessage(role: .agent, content: "", timestamp: Date(), actionConfirmation: AgentToolRouter.ActionConfirmation(
            action: .calendarEventEdit, emails: [], contacts: [],
            calendarEvents: [.init(eventId: "e", calendarId: "c", title: "Standup", startDate: Date(), endDate: Date(),
                                   isAllDay: false, changes: [], attendees: [], timeZoneId: "UTC", notes: nil, series: series)],
            templates: [], onRespond: { _ in }))
    }
    private func answered(_ rows: [ChatMessage], _ series: String = series) -> Bool {
        CalendarSeriesQuestion.isAnswered(series, in: rows)
    }

    @Test("The line, the assistant's question and the user's message, in this order, are the answer")
    func answeredInOrder() {
        #expect(answered([user("move all standups"), line(Self.series), assistant(Self.question), user("all of them")]))
    }

    @Test("Each part missing or out of order is no answer: the first request never is, however clear it was")
    func nothingLess() {
        let asked = user("move all of them, past ones too")
        let cases: [(String, [ChatMessage])] = [
            ("empty chat", []),
            ("only the request", [asked]),
            ("no line", [asked, assistant(Self.question), user("all")]),
            ("the line alone", [asked, line(Self.series)]),
            ("not asked yet", [asked, line(Self.series), user("all")]),
            ("asked, not answered", [asked, line(Self.series), assistant(Self.question)]),
            ("said, not asked", [asked, line(Self.series), assistant("I will change all of them."), user("ok")]),
            ("asked by the user, not by the assistant", [asked, line(Self.series), user("all of them?")]),
            ("said, then asked by the user", [asked, line(Self.series), assistant("I will change all of them."), user("ok?")]),
            ("said with a semicolon", [asked, line(Self.series), assistant("Nothing is changed yet; I will move all of them."), user("ok")]),
            ("question before the line", [asked, assistant(Self.question), line(Self.series), user("all")]),
            ("message before the question", [asked, line(Self.series), user("hello"), assistant(Self.question)]),
        ]
        for (name, rows) in cases { #expect(!answered(rows), "\(name)") }
    }

    @Test("A question mark of another script counts", arguments: ["？", "؟", "՞", "፧"])
    func otherQuestionMarks(mark: String) {
        #expect(answered([line(Self.series), assistant("x" + mark), user("y")]))
    }

    @Test("Greek writes its question mark as a semicolon, typed as either character", arguments: [";", "\u{037E}"])
    func greekQuestionMark(mark: String) {
        #expect(answered([line(Self.series), assistant("Μόνο αυτή ή όλες" + mark), user("όλες")]))
        #expect(!answered([line(Self.series), assistant("Θα τις αλλάξω όλες."), user("ναι")]))
    }

    @Test("The answer about one series does not open another, and each of two in one chat needs its own")
    func eachSeriesItsOwn() {
        let first = [line(Self.series), assistant(Self.question), user("all")]
        #expect(!answered(first, Self.other))
        let second = first + [line(Self.other), assistant(Self.question)]
        #expect(answered(second) && !answered(second, Self.other))
        #expect(answered(second + [user("all")], Self.other))
        // One line for both, asked and answered once.
        let both = [line(Self.series, Self.other), assistant(Self.question), user("all")]
        #expect(answered(both) && answered(both, Self.other))
    }

    @Test("A card for the series uses its answer up; a card for another event does not")
    func cardUsesItUp() {
        let rows = [line(Self.series), assistant(Self.question), user("all")]
        #expect(!answered(rows + [card(Self.series)]))
        #expect(!answered(rows + [card(Self.series), assistant("Done. Anything else?"), user("again")]))
        #expect(answered(rows + [card(Self.other)]) && answered(rows + [card(nil)]))
        // The next change of the same series is asked about and answered on its own.
        #expect(answered(rows + [card(Self.series), line(Self.series), assistant(Self.question), user("all")]))
    }

    @Test("Only the newest line counts: asked again, it is open again")
    func newestLineCounts() {
        let rows = [line(Self.series), assistant(Self.question), user("all"), line(Self.series)]
        #expect(!answered(rows))
        #expect(answered(rows + [assistant(Self.question), user("all")]))
    }

    @Test("A rewind to the answer, the question or the line takes the answer away")
    func rewindTakesItAway() {
        let rows = [user("move all"), line(Self.series), assistant(Self.question), user("all")]
        #expect(answered(rows))
        for kept in 0..<rows.count { #expect(!answered(Array(rows.prefix(kept))), "kept \(kept)") }
    }

    @Test("In the chat it is one line, also when it is asked about several series in a row")
    func oneLine() {
        let session = ChatPillState.Session()
        let sink = SessionUISink(session: session)
        sink.deliverSeriesQuestion(Self.series)
        sink.deliverSeriesQuestion(Self.series)
        sink.deliverSeriesQuestion(Self.other)
        #expect(session.chatMessages.map(\.content) == [CalendarSeriesQuestion.chatLine])
        #expect(session.chatMessages.first?.asksAboutSeries == [Self.series, Self.other])
        #expect(!sink.seriesQuestionAnswered(Self.series))
        session.chatMessages += [assistant(Self.question), user("all")]
        #expect(sink.seriesQuestionAnswered(Self.series) && sink.seriesQuestionAnswered(Self.other))
        // A new chat, or the app started again, has no rows.
        #expect(!SessionUISink(session: ChatPillState.Session()).seriesQuestionAnswered(Self.series))
        sink.deliverSeriesQuestion(Self.series)
        #expect(session.chatMessages.count == 4)
    }

    private func event(id: String, recurrence: [String]? = nil, series: String? = nil) -> GCalEvent {
        GCalEvent(id: id, summary: "Standup", location: nil, description: nil, start: nil, end: nil,
                  attendees: nil, organizer: nil, recurrence: recurrence, transparency: nil, status: nil,
                  htmlLink: nil, created: nil, updated: nil, recurringEventId: series)
    }

    @Test("A series and each of its occurrences are one series, per account; a single event is none")
    func seriesOfAnEvent() {
        let rule = ["RRULE:FREQ=WEEKLY"]
        let whole = CalendarSeriesQuestion(event: event(id: "s", recurrence: rule), eventId: "s", accountId: "a")
        #expect(whole != nil)
        #expect(CalendarSeriesQuestion(event: event(id: "s_1", series: "s"), eventId: "s_1", accountId: "a") == whole)
        #expect(CalendarSeriesQuestion(event: event(id: "s", recurrence: rule), eventId: "s", accountId: "b") != whole)
        #expect(CalendarSeriesQuestion(event: event(id: "x"), eventId: "x", accountId: "a") == nil)
        #expect(CalendarSeriesQuestion(event: event(id: "x", recurrence: [], series: ""), eventId: "x", accountId: "a") == nil)
    }
}
