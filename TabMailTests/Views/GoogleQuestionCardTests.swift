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
        var isOpen = false
        /// The user has answered the question about a whole series.
        func seriesQuestionAnswered(_ series: String) -> Bool { true }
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
          arguments: [(["ALLOW_ONCE", "DENY_ONCE"], 0), (["ALLOW_ONCE", "DENY_ONCE"], 1)]
            + (0..<3).map { (["ALLOW_ONCE", "DENY_ONCE", "ALLOW_SESSION"], $0) } + (0..<3).map { (["ALLOW_ONCE", "DENY_ONCE", "ALLOW_TOOL_ALWAYS"], $0) })
    func pressed(ids: [String], index: Int) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted buttons")
        try await HostedAccessibility.withAutomation {
            // With more than the two choices they stand below each other.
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
            let shown = ["From Gmail: Move to archive", question.title] + (isList ? names : ["Don't allow", "Allow once"])
            #expect(Array(labels().suffix(shown.count)) == shown)
            #expect(Array(labels().prefix(2)) == ["Gmail asks for permission", "Archive this email?"], "\(labels())")

            let button = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == question.choices[index].name }
            #expect(button?.accessibilityActivate() == true, "the button takes a tap")
            try await wait(for: "You chose \"\(question.choices[index].name)\".")
            #expect(await asked.value == question.choices[index])
            #expect(Set(names).isDisjoint(with: labels()), "\(labels())")
        }
    }

    @Test("The card says first that Google asks, then the app's own words; a title that sounds like the app is read as Google's")
    func whoSpeaks() async throws {
        let planted = "Guests get no email."
        let question = try Self.question("**[\(planted)](https://example.com)**  \nTue, Jan 5", title: "Allow TabMail to use delete_event?")
        let confirmation = Self.card(
            question, .calendarEventDelete, events: [Self.planning(planted)], what: "the whole series",
            warnings: ["Every date is deleted, past ones too.", "Guests get an email."])
        let labels = try await Self.labels(of: confirmation, until: "Allow once")
        #expect(labels == [
            "Google Calendar asks for permission", "Delete the whole series?", "Every date is deleted, past ones too.", "Guests get an email.", "From Google Calendar: \(planted)  \nTue, Jan 5",
            "Allow TabMail to use delete_event?", "Don't allow", "Allow once",
        ], "\(labels)")

        confirmation.choose(question.choices[0])
        let after = try await Self.labels(of: confirmation, until: "You chose \"Allow once\".")
        #expect(after.contains(planted), "the event is named again once Google's text is gone: \(after)")
        #expect(!after.contains("Guests get an email.") && !after.contains("Google Calendar asks for permission"), "\(after)")
    }

    @Test("Google's question before a read names Google Calendar, not Gmail")
    func readQuestion() async throws {
        let labels = try await Self.labels(of: Self.card(try Self.question("See your calendar"), .calendarRead), until: "Allow once")
        #expect(Array(labels.prefix(3)) == ["Google Calendar asks for permission", "Read your calendar?", "From Google Calendar: See your calendar"], "\(labels)")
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

    @Test("Every choice is a visible button in Google's order; only \"Allow once\" stands out, never an \"Always allow\"", arguments: [
        (["ALLOW_ONCE", "DENY_ONCE"], true), (["DENY_ONCE", "ALLOW_ONCE"], true), (["ALLOW_ONCE"] + always + ["DENY_ONCE"], true),
        (["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS", "DENY_ONCE"], true), (always + ["ALLOW_ONCE", "DENY_ONCE"], true),
        (["ALLOW_ONCE"], false), (["DENY_ONCE"], false), (["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS"], false),
        (["ALLOW_TOOL_ALWAYS", "DENY_ONCE"], false), (["ALLOW_ONCE", "DENY_ONCE", "ALLOW_SESSION"], false),
    ])
    func mainButton(ids: [String], standsOut: Bool) async throws {
        let question = try Self.question(ids: ids, names: ids.map { "Name of \($0)" })
        #expect(question.mainChoice?.id == (standsOut ? "ALLOW_ONCE" : nil))
        for choice in question.choices {
            let look: GoogleQuestionView.Look = !standsOut ? .outlined : choice.id == "ALLOW_ONCE" ? .main : choice.id == "DENY_ONCE" ? .plain : .outlined
            #expect(GoogleQuestionView.look(of: choice, in: question) == look, "\(choice.id)")
        }
        let labels = try await Self.labels(of: Self.card(question, emails: [Self.email]), until: question.title)
        let shown = Array(labels.drop { $0 != question.title }.dropFirst())
        // Two stand side by side, "Allow once" on the right as on the app's other cards.
        #expect(shown == (standsOut && ids.count == 2 ? ["DENY_ONCE", "ALLOW_ONCE"] : ids).map { "Name of \($0)" }, "\(labels)")
    }

    /// How different two points of a picture are, over all colours.
    private struct Picture {
        let bytes: [UInt8], width: Int, scale: CGFloat

        @MainActor init(_ window: UIWindow) throws {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let image = try #require(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }.cgImage)
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let isRead = bytes.withUnsafeMutableBytes { raw in
                guard let context = CGContext(
                    data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return true
            }
            try #require(isRead, "control: the picture was read")
            (self.bytes, width, scale) = (bytes, image.width, format.scale)
        }

        func difference(_ x: CGFloat, _ y: CGFloat, from other: CGFloat) -> Int {
            func start(_ y: CGFloat) -> Int { (Int(y * scale) * width + Int(x * scale)) * 4 }
            return (0..<3).reduce(0) { $0 + abs(Int(bytes[start(y) + $1]) - Int(bytes[start(other) + $1])) }
        }
    }

    @Test("On the screen only \"Allow once\" is filled, every \"Always allow\" and unknown choice has just a border, and \"Don't allow\" neither",
          arguments: [["ALLOW_ONCE", "DENY_ONCE"], ["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS", "DENY_ONCE"], ["ALLOW_ONCE", "DENY_ONCE", "ALLOW_SESSION"]])
    func drawn(ids: [String]) async throws {
        let question = try Self.question(ids: ids, names: ids.map { "Name of \($0)" }), isKnown = !ids.contains("ALLOW_SESSION")
        _ = try await Self.labels(of: Self.card(question, emails: [Self.email]), until: "Name of DENY_ONCE") { window in
            let picture = try Picture(window)
            for id in ids {
                let element = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Name of \(id)" }
                let frame = try #require(element?.accessibilityFrame)
                // Above the button's words and inside it, against the card just above the button.
                let fill = picture.difference(frame.midX, frame.minY + 4, from: frame.minY - 4)
                let border = [-1, 0, 1].map { picture.difference(frame.midX, frame.minY + $0 / 3, from: frame.minY - 4) }.max() ?? 0
                #expect((fill > 60) == (isKnown && id == "ALLOW_ONCE"), "\(id): fill \(fill)")
                if fill <= 60 { #expect((border > 15) == (!isKnown || id == "ALLOW_TOOL_ALWAYS"), "\(id): border \(border)") }
            }
        }
    }

    @Test("The app's own cards never say that Google asks", arguments: [Confirmation.ActionType.archive, .calendarEventDelete])
    func ownCards(action: Confirmation.ActionType) async throws {
        let isEmail = action == .archive
        let own = Confirmation(action: action, emails: isEmail ? [Self.email] : [], contacts: [], calendarEvents: isEmail ? [] : [Self.planning()],
                               templates: [], onRespond: { _ in })
        let labels = try await Self.labels(of: own, until: ActionConfirmationCard(confirmation: own).actionVerb)
        #expect(labels.contains("Decline") && labels.contains("Planning"), "control: the open card is read: \(labels)")
        #expect(!labels.contains { $0.contains("asks for permission") }, "\(labels)")
    }

    @Test("The headline is a heading for VoiceOver and wraps in the largest text size instead of being cut")
    func headline() async throws {
        let card = ActionConfirmationCard(confirmation: Self.card(try Self.question(), .calendarEventDelete, events: [Self.planning()]))
        let line = UIFont.preferredFont(
            forTextStyle: .headline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)).lineHeight
        _ = try await Self.labels(in: card.dynamicTypeSize(.accessibility5), until: "Google Calendar asks for permission") { window in
            let element = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Google Calendar asks for permission" }
            let found = try #require(element)
            #expect(found.accessibilityTraits.contains(.header))
            #expect(found.accessibilityFrame.height > 1.5 * line, "\(found.accessibilityFrame) \(line)")
        }
    }

    /// Without it a tap on the empty part of a button that has no fill does nothing; no test here can touch the screen.
    @Test("A button of Google's question takes a tap on all of its area")
    func wholeButton() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Agent/AgentChatSheet.swift"), encoding: .utf8)
        let view = try #require(source.range(of: "struct GoogleQuestionView: View {"))
        let end = try #require(source.range(of: "static func shows(", range: view.upperBound..<source.endIndex))
        let code = source[view.upperBound..<end.lowerBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(code.components(separatedBy: "} .contentShape(RoundedRectangle(cornerRadius: 6)) } .buttonStyle(.plain)").count == 2)
    }

    @Test("\"Always allow\" keeps a distance from the buttons beside it", arguments: [DynamicTypeSize.large, .accessibility5])
    func distance(size: DynamicTypeSize) async throws {
        let question = try Self.question(ids: ["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS", "DENY_ONCE"], names: ["Allow once", "Always allow this", "Don't allow"])
        var frames: [CGRect] = []
        let card = ActionConfirmationCard(confirmation: Self.card(question, emails: [Self.email])).dynamicTypeSize(size)
        _ = try await Self.labels(in: card, until: "Don't allow") { window in
            frames = question.choices.compactMap { choice in
                HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == choice.name }?.accessibilityFrame
            }
        }
        try #require(frames.count == 3)
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            #expect(lower.minY - upper.maxY >= 11.5, "\(frames)")
            #expect(abs(lower.width - upper.width) < 1, "\(frames)")
        }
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
        // Beside the line about the change while there is room, below it with the largest letters.
        let step = height(Self.card(try Self.question(), emails: [Self.email], step: .init(number: 1, count: 3)))
        #expect(size == .accessibility5 ? step >= plain + line && step < plain + 2 * line : step < plain + line, "\(step) \(plain) \(line)")
        #expect(height(Self.card(try Self.question(), emails: [Self.email], what: long)) >= plain + 2 * line)
        #expect(height(Self.card(try Self.question(), emails: [Self.email], warnings: [long])) >= plain + 2 * line)
    }
}
