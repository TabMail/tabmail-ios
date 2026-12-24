/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Google's own question about a change, shown inside the app's confirmation card.
@Suite("Google's question in the confirmation card")
@MainActor
struct GoogleQuestionCardTests {
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    @MainActor
    final class Chat: AgentUISink {
        var cards: [Confirmation] = []
        var onCard: (Confirmation) -> Void = { _ in }
        func deliverConfirmation(_ confirmation: Confirmation) {
            cards.append(confirmation)
            onCard(confirmation)
        }
    }

    private static func question(
        _ message: String = "Move to archive", title: String = "Allow TabMail to change this message?",
        ids: [String] = ["ALLOW_ONCE", "DENY_ONCE"], names: [String] = ["Allow once", "Don't allow"]
    ) throws -> GoogleQuestion {
        return try #require(GoogleQuestion(.dictionary(["approval_choice": .dictionary(["params": .dictionary([
            "message": .string(message),
            "requestedSchema": .dictionary(["properties": .dictionary(["approval_choice": .dictionary([
                "title": .string(title), "enum": .array(ids.map { .string($0) }), "enumNames": .array(names.map { .string($0) }),
            ])])]),
        ])])])))
    }

    nonisolated private static let always = ["ALLOW_TOOL_ALWAYS", "ALLOW_AUDIENCE_ALWAYS", "ALLOW_RESOURCE_ALWAYS", "ALLOW_OWNER_ALWAYS"]
    private static func planning(_ title: String = "Planning") -> Confirmation.CalendarEventDetail {
        .init(eventId: "event-1", calendarId: "", title: title, startDate: Date(), endDate: Date().addingTimeInterval(1_800),
              isAllDay: false)
    }
    private static func card(
        _ question: GoogleQuestion, _ action: Confirmation.ActionType = .archive, emails: [Confirmation.EmailDetail] = [],
        events: [Confirmation.CalendarEventDetail] = [], what: String? = nil, warnings: [String] = [], step: Confirmation.Step? = nil
    ) -> Confirmation {
        Confirmation(action: action, emails: emails, contacts: [], calendarEvents: events, templates: [], onRespond: { _ in },
                     question: question, what: what, warnings: warnings, step: step)
    }

    /// What the card reads aloud from top to bottom, once `last` is there.
    private static func labels(of confirmation: Confirmation, until last: String, then: (UIWindow) async throws -> Void = { _ in }) async throws -> [String] {
        try await labels(in: ActionConfirmationCard(confirmation: confirmation), until: last, then: then)
    }

    private static func labels(in view: some View, until last: String, then: (UIWindow) async throws -> Void) async throws -> [String] {
        try #require(HostedAccessibility.isAvailable, "control: the test can read the hosted card")
        return try await HostedAccessibility.withAutomation {
            let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            for _ in 0..<200 where !HostedAccessibility.labels(in: window).contains(last) { try await Task.sleep(for: .milliseconds(20)) }
            let labels = HostedAccessibility.labels(in: window)
            try #require(labels.contains(last), "\(last) does not show: \(labels)")
            try await then(window)
            return labels
        }
    }

    private static let email = Confirmation.EmailDetail(numericId: 1, subject: "Planning", from: "Ann", date: nil)

    @Test("The caller gets the choice the user tapped, and the card shows it without saying that anything changed",
          arguments: [0, 1])
    func tapped(index: Int) async throws {
        let question = try Self.question(), chat = Chat()
        chat.onCard = { $0.choose(question.choices[index]) }
        let (choice, state) = await Confirmation.askGoogle(question, action: .archive, emails: [Self.email], via: chat)

        #expect(choice == question.choices[index])
        let confirmation = try #require(chat.cards.first)
        #expect(chat.cards.count == 1)
        #expect(confirmation.question == question)
        #expect(confirmation.emails.map(\.subject) == ["Planning"])
        let card = ActionConfirmationCard(confirmation: confirmation)
        #expect(card.headerText == "Archive this email?")
        #expect(card.resultText == "You chose \"\(question.choices[index].name)\".")

        state.outcome = "Archived in Gmail"
        #expect(card.headerText == "Archive this email?")
        #expect(card.resultText == "Archived in Gmail")
    }

    @Test("Once it is known how the change ended, the first line says so instead of asking",
          arguments: [(Confirmation.ActionType.calendarEventDelete, nil, "Delete this event?", "Deleted this event", "Not deleted"),
                      (.calendarEventDelete, "the whole series", "Delete the whole series?", "Deleted the whole series", "Not deleted"),
                      (.calendarEventCreate, nil, "Create this event?", "Created this event", "Not created"),
                      (.calendarEventEdit, nil, "Edit this event?", "Edited this event", "Not edited"),
                      (.archive, nil, "Archive this email?", "Archived this email", "Not archived")] as [(Confirmation.ActionType, String?, String, String, String)])
    func howItEnded(_ action: Confirmation.ActionType, what: String?, asks: String, made: String, notMade: String) throws {
        let question = try Self.question()
        let confirmation = Self.card(
            question, action, emails: action == .archive ? [Self.email] : [], events: action == .archive ? [] : [Self.planning()], what: what)
        let card = ActionConfirmationCard(confirmation: confirmation)
        #expect(card.headerText == asks)
        confirmation.choose(question.choices[0])
        #expect(card.headerText == asks, "the tap is not yet a change")
        confirmation.responseState.isMade = true
        #expect(card.headerText == made)
        confirmation.responseState.isMade = false
        #expect(card.headerText == notMade)
    }

    @Test("The app's own card about several emails counts them, before the tap and after it")
    func severalOfItsOwn() {
        let state = Confirmation.ResponseState()
        let card = ActionConfirmationCard(confirmation: Confirmation(
            action: .archive, emails: [Self.email, .init(numericId: 2, subject: "Lunch", from: "Kim", date: nil)], contacts: [],
            calendarEvents: [], templates: [], onRespond: { _ in }, responseState: state))
        #expect(card.headerText == "Archive 2 emails?")
        state.responded = true
        state.accepted = true
        #expect(card.headerText == "Archived 2 emails")
    }

    @Test("The card names Google, shows its choices in its order, and a tap on one is that answer; then the buttons are gone",
          arguments: [(["ALLOW_ONCE", "DENY_ONCE"], 0), (["ALLOW_ONCE", "DENY_ONCE"], 1)] + (0..<3).map { (["ALLOW_ONCE", "DENY_ONCE", "ALLOW_SESSION"], $0) })
    func pressed(ids: [String], index: Int) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        try await HostedAccessibility.withAutomation {
            // With a choice the app doesn't know, they stand in a plain list.
            let isList = ids.count > 2, names = ["Allow once", "Don't allow", "Allow for now"]
            let question = try Self.question(ids: ids, names: Array(names.prefix(ids.count))), chat = Chat()
            let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            @MainActor func labels() -> [String] { HostedAccessibility.labels(in: window) }
            @MainActor func wait(for label: String) async throws {
                for _ in 0..<200 where !labels().contains(label) { try await Task.sleep(for: .milliseconds(20)) }
                try #require(labels().contains(label), "\(label) does not show: \(labels())")
            }
            chat.onCard = { window.rootViewController = UIHostingController(rootView: ActionConfirmationCard(confirmation: $0)) }
            let asked = Task { await Confirmation.askGoogle(question, action: .archive, emails: [Self.email], via: chat).choice }
            try await wait(for: "Don't allow")
            let shown = ["Gmail asks:", "Move to archive", question.title] + (isList ? names : ["Don't allow", "Allow once"])
            #expect(Array(labels().suffix(shown.count)) == shown)

            let button = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == question.choices[index].name }
            #expect(button?.accessibilityActivate() == true, "the button takes a tap")
            try await wait(for: "You chose \"\(question.choices[index].name)\".")
            #expect(await asked.value == question.choices[index])
            #expect(Set(names).isDisjoint(with: labels()), "\(labels())")
        }
    }

    @Test("The card starts with the app's own words, then says that Google asks; a title that sounds like the app stays below that")
    func whoSpeaks() async throws {
        let planted = "Guests get no email."
        let question = try Self.question("**[\(planted)](https://example.com)**  \nTue, Jan 5", title: "Allow TabMail to use delete_event?")
        let confirmation = Self.card(
            question, .calendarEventDelete, events: [Self.planning(planted)], what: "the whole series",
            warnings: ["Every date is deleted, past ones too.", "Guests get an email."])
        let labels = try await Self.labels(of: confirmation, until: "Allow once")
        #expect(Array(labels.suffix(8)) == [
            "Delete the whole series?", "Every date is deleted, past ones too.", "Guests get an email.", "Google Calendar asks:", "\(planted)  \nTue, Jan 5",
            "Allow TabMail to use delete_event?", "Don't allow", "Allow once",
        ], "\(labels)")

        confirmation.choose(question.choices[0])
        let after = try await Self.labels(of: confirmation, until: "You chose \"Allow once\".")
        #expect(after.contains(planted), "the event is named again once Google's text is gone: \(after)")
        #expect(!after.contains("Guests get an email.") && !after.contains("Google Calendar asks:"), "\(after)")
    }

    @Test("The app's own line about the event or email goes only while Google's text names it", arguments: [
        ("**[Planning](https://example.com/e)**  \nTue, Jan 5", "Planning", true),
        ("**Subject:** Planning  \n**Snippet:** \"Hi\"", "Planning", true),
        ("**Q1 \\* plan**\nTue, Jan 5", "Q1  * plan", true),
        ("**For ann＠example.\u{2060}com**\nTue, Jan 5", "For ann@example.com", true),
        ("**Planning the summer**\nTue, Jan 5", "Planning", false),
        ("**Quarterly pl…**\nTue, Jan 5", "Quarterly planning", false),
        ("Tue, Jan 5", "Planning", false),
        ("**(No title)**\n\nTue, Jan 5", "", false),
        ("**(No title)**\n\u{2060} \nTue, Jan 5", "", false),
    ])
    func namedOnce(message: String, name: String, isNamed: Bool) throws {
        let question = try Self.question(message)
        let event = Self.card(question, .calendarEventDelete, events: [Self.planning(name)])
        let email = Self.card(question, emails: [.init(numericId: 1, subject: name, from: "Ann", date: nil)])
        for confirmation in [event, email] {
            #expect(ActionConfirmationCard(confirmation: confirmation).showsItems == !isNamed)
            confirmation.choose(question.choices[1])
            #expect(ActionConfirmationCard(confirmation: confirmation).showsItems)
        }
        let two = Self.card(question, .calendarEventDelete, events: [Self.planning(name), Self.planning("Another")])
        #expect(ActionConfirmationCard(confirmation: two).showsItems)
    }

    @Test("Only \"Allow once\" beside \"Don't allow\" stands out, and never an \"Always allow\"", arguments: [
        (["ALLOW_ONCE", "DENY_ONCE"], true), (["DENY_ONCE", "ALLOW_ONCE"], true), (["ALLOW_ONCE"] + always + ["DENY_ONCE"], true),
        (always + ["ALLOW_ONCE", "DENY_ONCE"], true),
        (["ALLOW_ONCE"], false), (["DENY_ONCE"], false), (["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS"], false),
        (["ALLOW_TOOL_ALWAYS", "DENY_ONCE"], false), (["ALLOW_ONCE", "DENY_ONCE", "ALLOW_SESSION"], false),
    ])
    func mainButton(ids: [String], isSplit: Bool) async throws {
        let question = try Self.question(ids: ids, names: ids.map { "Name of \($0)" })
        let buttons = question.asTwoButtons
        #expect((buttons != nil) == isSplit)
        if let buttons {
            #expect(buttons.allow.id == "ALLOW_ONCE" && buttons.decline.id == "DENY_ONCE")
            #expect(buttons.always.map(\.id) == ids.filter { $0.contains("ALWAYS") }, "in Google's order")
        }
        let labels = try await Self.labels(of: Self.card(question, emails: [Self.email]), until: question.title)
        let shown = labels.drop { $0 != question.title }.dropFirst()
        let expected = isSplit
            ? ["Name of DENY_ONCE", "Name of ALLOW_ONCE"] + (ids.count > 2 ? ["More choices"] : [])
            : ids.map { "Name of \($0)" }
        #expect(Array(shown) == expected, "\(labels)")
    }

    @Test("The menu beside \"Allow once\" lists every \"Always allow\" in Google's order, and a tap on one is that answer")
    func alwaysMenu() async throws {
        let choices = Self.always.map { GoogleQuestion.Choice(id: $0, name: "Name of \($0)") }
        try #require(choices.count == 4)
        var chosen: [String] = []
        let menu = VStack { GoogleAlwaysChoices(choices: choices) { chosen.append($0.id) } }
        let labels = try await Self.labels(in: menu, until: choices[3].name) { window in
            for choice in choices {
                #expect(HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == choice.name }?.accessibilityActivate() == true)
            }
        }
        #expect(labels.filter { $0.hasPrefix("Name of ") } == choices.map(\.name))
        #expect(chosen == Self.always)

        // No test can open a menu, so the source shows that the card's menu holds all of them and gives back the one tapped.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Agent/AgentChatSheet.swift"), encoding: .utf8)
        let text = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(text.contains("Menu { GoogleAlwaysChoices(choices: always, onChoose: onChoose) } label:"))
        #expect(text.contains("allow(buttons.allow, always: buttons.always)"))
    }

    @Test("With several items the card says which one it is, and Stop ends the request without an answer")
    func stopButton() async throws {
        let question = try Self.question(), chat = Chat()
        chat.onCard = { $0.stop() }
        let (choice, state) = await Confirmation.askGoogle(
            question, action: .archive, emails: [Self.email], step: .init(number: 1, count: 3), via: chat)
        #expect(choice == nil && state.stopped && state.choice == nil)
        #expect(ActionConfirmationCard(confirmation: try #require(chat.cards.first)).resultText == "Nothing was changed.")

        let stop = "Stop, ask about no more"
        let several = Self.card(question, emails: [Self.email], step: .init(number: 2, count: 3))
        let labels = try await Self.labels(of: several, until: stop) { window in
            #expect(HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == stop }?.accessibilityActivate() == true)
        }
        #expect(labels.contains("2 of 3"))
        #expect(several.responseState.stopped)
        several.choose(question.choices[0])
        #expect(several.responseState.choice == nil, "a tap after Stop is no answer")

        let answered = Self.card(question, emails: [Self.email], step: .init(number: 2, count: 3))
        answered.choose(question.choices[0])
        answered.stop()
        #expect(!answered.responseState.stopped && answered.responseState.choice == question.choices[0])
        let after = try await Self.labels(of: answered, until: "You chose \"Allow once\".")
        #expect(after.contains("2 of 3") && !after.contains(stop), "\(after)")
        let single = try await Self.labels(of: Self.card(question, emails: [Self.email], step: .init(number: 1, count: 1)), until: "Allow once")
        #expect(!single.contains(stop) && !single.contains("1 of 1"))
    }

    @Test("A question about an event names the event, and the caller's words reach the card")
    func event() async throws {
        let question = try Self.question(), chat = Chat()
        chat.onCard = { $0.choose(question.choices[0]) }
        _ = await Confirmation.askGoogle(question, action: .calendarEventCreate, calendarEvents: [Self.planning()], via: chat)
        _ = await Confirmation.askGoogle(
            question, action: .calendarEventDelete, calendarEvents: [Self.planning()], what: "the whole series", warnings: ["One"],
            step: .init(number: 1, count: 2), via: chat)
        try #require(chat.cards.count == 2)
        #expect(chat.cards[0].calendarEvents.map(\.title) == ["Planning"])
        #expect(ActionConfirmationCard(confirmation: chat.cards[0]).headerText == "Create this event?")
        #expect(chat.cards[0].warnings.isEmpty && chat.cards[0].step == nil)
        #expect(ActionConfirmationCard(confirmation: chat.cards[1]).headerText == "Delete the whole series?")
        #expect(chat.cards[1].warnings == ["One"] && chat.cards[1].step == .init(number: 1, count: 2))
    }

    @Test("Only the first tap counts")
    func secondTap() async throws {
        let question = try Self.question(), chat = Chat()
        chat.onCard = {
            $0.choose(question.choices[1])
            $0.choose(question.choices[0])
        }
        let (choice, state) = await Confirmation.askGoogle(question, action: .archive, emails: [Self.email], via: chat)
        #expect(choice?.id == "DENY_ONCE")
        #expect(state.choice?.id == "DENY_ONCE")
    }

    @Test("Stopping the request closes the card, and a later tap does nothing")
    func stopped() async throws {
        let question = try Self.question(), chat = Chat()
        let shown = AsyncStream<Void>.makeStream()
        chat.onCard = { _ in shown.continuation.yield() }
        let task = Task { await Confirmation.askGoogle(question, action: .archive, emails: [Self.email], via: chat) }
        for await _ in shown.stream { break }
        task.cancel()
        let (choice, state) = await task.value

        #expect(choice == nil)
        let confirmation = try #require(chat.cards.first)
        confirmation.choose(question.choices[0])
        #expect(state.choice == nil)
        #expect(state.responded)
        #expect(ActionConfirmationCard(confirmation: confirmation).resultText == "Nothing was changed.")
        #expect(ActionConfirmationCard(confirmation: confirmation).headerText == "Not archived")
    }

    @Test("Without a chat to ask in there is no answer")
    func noChat() async throws {
        let (choice, _) = await Confirmation.askGoogle(try Self.question(), action: .archive, emails: [Self.email], via: nil)
        #expect(choice == nil)
    }

    @Test("Google's text opens no link and loads no picture, and HTML stays text")
    func plantedText() {
        let text = GoogleQuestionView.formatted(
            "**Planning** \n[Join](https://evil.example.com) ![map](https://evil.example.com/a.png) <b>now</b> https://evil.example.com/b")
        #expect(String(text.characters) == "Planning \nJoin map <b>now</b> https://evil.example.com/b")
        for run in text.runs {
            #expect(run.link == nil)
            #expect(run.imageURL == nil)
        }
        #expect(text.runs.first?.inlinePresentationIntent == .stronglyEmphasized)
    }

    /// Measured as laid out, since a cut line keeps its whole text for VoiceOver.
    @Test("A long text, title, headline, warning and choice show in full, also in the largest text size",
          arguments: [DynamicTypeSize.large, .accessibility5])
    func everythingShows(size: DynamicTypeSize) throws {
        func height(_ confirmation: Confirmation) -> CGFloat {
            let host = UIHostingController(rootView: ActionConfirmationCard(confirmation: confirmation).dynamicTypeSize(size))
            return host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)).height
        }
        func height(_ question: GoogleQuestion) -> CGFloat { height(Self.card(question, emails: [Self.email])) }
        let line = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))).lineHeight
        let long = String(repeating: "Quarterly report ", count: 12)
        let plain = try height(Self.question())
        if size == .accessibility5 {
            let normal = UIHostingController(rootView: ActionConfirmationCard(confirmation: Self.card(try Self.question(), emails: [Self.email])).dynamicTypeSize(.large))
            #expect(plain > normal.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)).height, "control: the size is applied")
        }
        #expect(try height(Self.question(long)) >= plain + 2 * line)
        #expect(try height(Self.question(title: long)) >= plain + 2 * line)
        #expect(try height(Self.question(names: [long, "Don't allow"])) >= plain + 2 * line)
        #expect(try height(Self.question(names: ["Allow once", long])) >= plain + 2 * line)
        let ids = ["ALLOW_ONCE", "DENY_ONCE", "OTHER"]
        let list = try height(Self.question(ids: ids, names: ["Allow once", "Don't allow", "Other"]))
        #expect(list >= plain + line)
        #expect(try height(Self.question(ids: ids, names: ["Allow once", "Don't allow", long])) >= list + 2 * line)
        // Beside the headline while there is room, below it with the largest letters.
        let step = height(Self.card(try Self.question(), emails: [Self.email], step: .init(number: 1, count: 3)))
        #expect(size == .accessibility5 ? step >= plain + line && step < plain + 2 * line : step < plain + line, "\(step) \(plain) \(line)")
        #expect(height(Self.card(try Self.question(), emails: [Self.email], what: long)) >= plain + 2 * line)
        #expect(height(Self.card(try Self.question(), emails: [Self.email], warnings: [long])) >= plain + 2 * line)
    }
}
