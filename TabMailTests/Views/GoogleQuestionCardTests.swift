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
        names: [String] = ["Allow once", "Don't allow"]
    ) throws -> GoogleQuestion {
        let ids = ["ALLOW_ONCE", "DENY_ONCE", "ALLOW_TOOL_ALWAYS", "ALLOW_AUDIENCE_ALWAYS"].prefix(names.count)
        return try #require(GoogleQuestion(.dictionary(["approval_choice": .dictionary(["params": .dictionary([
            "message": .string(message),
            "requestedSchema": .dictionary(["properties": .dictionary(["approval_choice": .dictionary([
                "title": .string(title), "enum": .array(ids.map { .string($0) }), "enumNames": .array(names.map { .string($0) }),
            ])])]),
        ])])])))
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

    @Test("The card names Google, shows its choices in its order, and a tap on one is that answer; then the buttons are gone",
          arguments: [0, 1])
    func pressed(index: Int) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        try await HostedAccessibility.withAutomation {
            let question = try Self.question(), chat = Chat()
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
            #expect(labels().suffix(5) == ["Google asks:", "Move to archive", question.title, "Allow once", "Don't allow"])

            let button = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == question.choices[index].name }
            #expect(button?.accessibilityActivate() == true, "the button takes a tap")
            try await wait(for: "You chose \"\(question.choices[index].name)\".")
            #expect(await asked.value == question.choices[index])
            #expect(!labels().contains("Allow once") && !labels().contains("Don't allow"), "\(labels())")
        }
    }

    @Test("A question about an event names the event")
    func event() async throws {
        let question = try Self.question(), chat = Chat()
        chat.onCard = { $0.choose(question.choices[0]) }
        let planning = Confirmation.CalendarEventDetail(
            eventId: "event-1", calendarId: "", title: "Planning", startDate: Date(), endDate: Date().addingTimeInterval(1_800),
            isAllDay: false, changes: [])
        _ = await Confirmation.askGoogle(question, action: .calendarEventCreate, calendarEvents: [planning], via: chat)
        let confirmation = try #require(chat.cards.first)
        #expect(confirmation.calendarEvents.map(\.title) == ["Planning"])
        #expect(ActionConfirmationCard(confirmation: confirmation).headerText == "Create this event?")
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
    @Test("A long text, a long title and every choice show in full")
    func everythingShows() throws {
        func height(_ question: GoogleQuestion) -> CGFloat {
            let card = ActionConfirmationCard(confirmation: Confirmation(
                action: .archive, emails: [Self.email], contacts: [], calendarEvents: [], templates: [],
                onRespond: { _ in }, question: question))
            return UIHostingController(rootView: card)
                .sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let line = UIFont.preferredFont(forTextStyle: .caption1).lineHeight
        let long = String(repeating: "Quarterly report ", count: 12)
        let plain = try height(Self.question())
        #expect(try height(Self.question(long)) >= plain + 2 * line)
        #expect(try height(Self.question(title: long)) >= plain + 2 * line)
        #expect(try height(Self.question(names: ["Allow once", "Don't allow", "Always allow this tool"])) >= plain + line)
    }
}
