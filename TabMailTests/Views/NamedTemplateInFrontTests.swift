/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Open Template in the assistant's answer shows the template over Search and over an email's card, and Done
/// leads back there (#2434). The app's own navigation, mounted.
@Suite("A template the assistant names opens over the screen in front", .serialized, .processGlobalState)
@MainActor
struct NamedTemplateInFrontTests {

    typealias Screen = SignalNotLostTests.Screen
    typealias Front = NamedEmailInFrontTests.Front

    @Test("It opens over the screen in front, once: Done shows that same screen again, and nothing opens when that one closes",
          arguments: Front.allCases)
    func opensInFront(front: Front) async throws {
        try await NamedEmailInFrontTests.withFront(front) { screen, _, below in
            try await Self.withTemplate { id in
                Self.name(id)
                try await screen.wait { Self.showsTemplate(screen) }
                try await ThreadChatTests.settle()
                try #require(Self.showsTemplate(screen), "the template is in front: \(Self.labels(screen))")
                #expect(NamedEmailInFrontTests.top(screen).presentingViewController === below, "over the screen it was named on")
                try await Self.done(screen, to: below)

                switch front {
                case .answer, .answerBesideTheList:
                    // A page of the navigation: it is still open, and Back leads on to the inbox.
                    #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true, "the email it was named in: \(screen.labels)")
                    if front == .answer {
                        try await LinkedEmailBackTests.back(screen)
                        #expect(LinkedEmailBackTests.openEmail(screen) == nil && screen.showsRow, "Back leads to the inbox: \(screen.labels)")
                    }
                    let quiet = try await screen.keeps { NamedEmailInFrontTests.top(screen) === below }
                    #expect(quiet, "nothing opens then: \(Self.labels(screen))")
                    return
                case .search:
                    #expect(HostedAccessibility.activate(labelled: "Done", in: below.view), "control: Search's Done took the tap: \(Self.labels(screen))")
                case .card:
                    try await Self.pullDown(below)
                }
                try await screen.wait { below.viewIfLoaded?.window == nil }
                try #require(below.viewIfLoaded?.window == nil, "control: \(front) is closed: \(Self.labels(screen))")
                let quiet = try await screen.keeps { NamedEmailInFrontTests.top(screen) === screen.window.rootViewController }
                #expect(quiet, "nothing opens over the inbox then: \(Self.labels(screen))")
            }
        }
    }

    @Test("Pulled down instead of Done it stays closed, and a new email asked for in the screen under it opens once",
          arguments: Front.allCases)
    func pulledDown(front: Front) async throws {
        try await NamedEmailInFrontTests.withPanelOpen(front) { screen, _, below in
            try await Self.withTemplate { id in
                Self.name(id)
                try await screen.wait { Self.showsTemplate(screen) }
                try await ThreadChatTests.settle()
                try #require(Self.showsTemplate(screen), "control: the template is in front: \(Self.labels(screen))")
                try await Self.pullDown(NamedEmailInFrontTests.top(screen))
                let closed = try await screen.keeps { NamedEmailInFrontTests.top(screen) === below }
                try #require(closed, "the screen under it is in front, for good: \(Self.labels(screen))")

                // As a tap on an address in the assistant's answer.
                NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: ["email": "john@example.com", "name": "John"])
                try await screen.wait { HostedAccessibility.identifiers(in: NamedEmailInFrontTests.top(screen).view).contains(ChatNewThreadView.backId) }
                try await ThreadChatTests.settle()
                let new = NamedEmailInFrontTests.top(screen)
                try #require(new !== below, "the new email is in front: \(Self.labels(screen))")
                #expect(new.presentingViewController === below, "over the screen it was asked for in")
                #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: new.view), "control: Back took the tap: \(Self.labels(screen))")
                try await screen.wait { NamedEmailInFrontTests.top(screen) === below }
                let stays = try await screen.keeps { NamedEmailInFrontTests.top(screen) === below }
                #expect(stays, "no second new email, and no template: \(Self.labels(screen))")
            }
        }
    }

    @Test("Open Template tapped in the assistant's panel opens it once, and Done shows the open panel again", arguments: Front.allCases)
    func tappedInAnAnswer(front: Front) async throws {
        try await NamedEmailInFrontTests.withPanelOpen(front) { screen, _, below in
            try await Self.withTemplate { id in
                let popover = try await Self.openPill(id, in: below.view, of: front, screen)
                try Self.tapOpenTemplate(in: popover)
                try await screen.wait { Self.showsTemplate(screen) }
                try await ThreadChatTests.settle()
                try #require(Self.showsTemplate(screen), "the template is in front: \(Self.labels(screen))")
                try await Self.done(screen, to: below)
                #expect(HostedAccessibility.identifiers(in: below.view).contains("chatClose"), "the panel is still open: \(Self.labels(screen))")
                #expect(HostedAccessibility.labels(in: below.view).contains { $0.contains("The named one") }, "with its answer: \(Self.labels(screen))")
            }
        }
    }

    @Test("Named with only the inbox there, the app's own sheet shows it, and Done shows the inbox")
    func fromTheInbox() async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            _ = try await LinkedEmailBackTests.twoRows(screen)
            let app = NamedEmailInFrontTests.top(screen)
            try await Self.withTemplate { id in
                Self.name(id)
                try await screen.wait { Self.showsTemplate(screen) }
                try await ThreadChatTests.settle()
                try #require(Self.showsTemplate(screen), "the template is in front: \(Self.labels(screen))")
                try await Self.done(screen, to: app)
            }
        }
    }

    @Test("Deleted while its small card was open, it opens once, as from the inbox", arguments: Front.allCases)
    func deletedMeanwhile(front: Front) async throws {
        try await NamedEmailInFrontTests.withPanelOpen(front) { screen, _, below in
            try await Self.withTemplate { id in
                let popover = try await Self.openPill(id, in: below.view, of: front, screen)
                #expect(PromptStore.shared.deleteTemplate(id: id), "control: the template is deleted")
                try Self.tapOpenTemplate(in: popover)
                try await screen.wait { NamedEmailInFrontTests.top(screen) !== below && NamedEmailInFrontTests.top(screen) !== popover.controller }
                try await ThreadChatTests.settle()
                try #require(HostedAccessibility.element(labelled: "Done", in: NamedEmailInFrontTests.top(screen).view) != nil, "one sheet: \(Self.labels(screen))")
                try await Self.done(screen, to: below)
            }
        }
    }

    enum Second: CaseIterable {
        case email, template, emailAfterAQuestion, templateAfterAQuestion

        var isEmail: Bool { self == .email || self == .emailAfterAQuestion }
        var waits: Bool { self == .emailAfterAQuestion || self == .templateAfterAQuestion }
    }

    @Test("Of an email and a template named one right after the other, the later one opens, alone",
          arguments: Front.allCases, Second.allCases)
    func theLaterOneOpens(front: Front, second: Second) async throws {
        try await NamedEmailInFrontTests.withFront(front) { screen, other, below in
            try await Self.withTemplate { id in
                var question: UIAlertController?
                if second.waits {
                    let alert = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
                    below.present(alert, animated: true)
                    try await screen.wait { NamedEmailInFrontTests.isUp(alert) }
                    try await ThreadChatTests.settle()
                    question = alert
                }
                @MainActor func nameEmail() { NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id]) }
                if second.isEmail {
                    Self.name(id)
                    nameEmail()
                } else {
                    nameEmail()
                    Self.name(id)
                }
                if let question {
                    try await ThreadChatTests.settle()
                    #expect(NamedEmailInFrontTests.top(screen) === question, "the question stays: \(Self.labels(screen))")
                    question.dismiss(animated: true)
                }
                if second.isEmail {
                    try await screen.wait { NamedEmailInFrontTests.namesOnTop(screen).contains("Ben") }
                    try await ThreadChatTests.settle()
                    try #require(NamedEmailInFrontTests.namesOnTop(screen).contains("Ben"), "the email is in front: \(Self.labels(screen))")
                    #expect(NamedEmailInFrontTests.top(screen).presentingViewController === below, "over the screen it was named on")
                    NamedEmailInFrontTests.back(screen)
                    try await screen.wait { NamedEmailInFrontTests.top(screen) === below }
                    let stays = try await screen.keeps { NamedEmailInFrontTests.top(screen) === below }
                    #expect(stays, "the template does not follow: \(Self.labels(screen))")
                } else {
                    try await screen.wait { Self.showsTemplate(screen) }
                    try await ThreadChatTests.settle()
                    try #require(Self.showsTemplate(screen), "the template is in front: \(Self.labels(screen))")
                    #expect(NamedEmailInFrontTests.top(screen).presentingViewController === below, "over the screen it was named on")
                    try await Self.done(screen, to: below)
                }
            }
        }
    }

    @Test("Named in a reply card's own chat it opens nothing over that card, as before")
    func namedOverAReplyCard() async throws {
        try await NamedEmailInFrontTests.withFront(.card) { screen, _, below in
            try await Self.withTemplate { id in
                let router = AgentToolRouter.shared
                let request = try await LinkedEmailBackTests.askForACard(screen, on: .email)
                defer { request.cancel() }
                try await screen.wait { router.composePresentationCount == 1 && NamedEmailInFrontTests.top(screen) !== below }
                try await ThreadChatTests.settle()
                let card = NamedEmailInFrontTests.top(screen)
                try #require(router.composePresentationCount == 1 && card !== below, "control: the reply card is up: \(Self.labels(screen))")
                Self.name(id)
                let stays = try await screen.keeps { NamedEmailInFrontTests.top(screen) === card }
                #expect(stays, "the reply card stays in front: \(Self.labels(screen))")
                try await NamedEmailInFrontTests.discard(screen)
                try await screen.wait { router.composePresentationCount == 0 && NamedEmailInFrontTests.top(screen) !== card }
                let quiet = try await screen.keeps { !Self.showsTemplate(screen) }
                #expect(quiet, "nothing opens over the email's card afterwards: \(Self.labels(screen))")
            }
        }
    }

    // MARK: - The finger's part

    private static let templateName = "Weekly report"

    /// One template in the store, only for `body`.
    private static func withTemplate(_ body: @MainActor (String) async throws -> Void) async throws {
        let store = PromptStore.shared
        let saved = store.templates
        let id = "tmpl-in-front-\(UUID().uuidString)"
        store.applySyncedTemplates([ReplyTemplate(id: id, name: templateName, instructions: ["Be brief"])])
        defer { store.applySyncedTemplates(saved) }
        try await body(id)
    }

    /// As the template's small card says it.
    private static func name(_ id: String) {
        NotificationCenter.default.post(name: .templatePillOpenTapped, object: nil, userInfo: ["templateId": id])
    }

    private struct Popover {
        let controller: UIViewController
        let view: UIView
    }

    /// The assistant's answer names the template, and its pill is tapped: the small card it shows.
    private static func openPill(_ id: String, in view: UIView, of front: Front, _ screen: Screen) async throws -> Popover {
        let number = await ChatIdTranslator.shared.toNumericId(id)
        let email = Front.answers.contains(front) ? NamedEmailInFrontTests.answersEmail() : screen.email
        let session = ChatPillState.shared.session(for: ChatThreadKey.key(for: email))
        session.chatMessages = [
            ChatMessage(role: .agent, content: "It is [\u{1F4DD} The named one](tabmail://template/\(number)).", timestamp: Date()),
        ]
        session.lastChatActivity = Date()
        try await screen.wait { HostedAccessibility.labels(in: view).contains { $0.contains("The named one") } }
        let pill = try #require(HostedAccessibility.elements(under: view).last {
            $0.accessibilityLabel?.contains("The named one") == true && $0.accessibilityTraits.contains(.button)
        }, "control: the answer has its pill: \(HostedAccessibility.labels(in: view))")
        #expect(pill.accessibilityActivate(), "control: the pill takes a tap")
        try await screen.wait { LinkedEmailBackTests.popover(screen).map { HostedAccessibility.labels(in: $0).contains("Open Template") } == true }
        try await ThreadChatTests.settle()
        let shown = try #require(LinkedEmailBackTests.popover(screen), "control: the pill's small card is open: \(labels(screen))")
        return Popover(controller: NamedEmailInFrontTests.top(screen), view: shown)
    }

    private static func tapOpenTemplate(in popover: Popover) throws {
        #expect(HostedAccessibility.activate(labelled: "Open Template", in: popover.view), "control: Open Template takes a tap: \(HostedAccessibility.labels(in: popover.view))")
    }

    /// Done, and the screen under the template is in front, for good.
    private static func done(_ screen: Screen, to below: UIViewController) async throws {
        #expect(HostedAccessibility.activate(labelled: "Done", in: NamedEmailInFrontTests.top(screen).view), "control: Done took the tap: \(labels(screen))")
        try await screen.wait { NamedEmailInFrontTests.top(screen) === below }
        let stays = try await screen.keeps { NamedEmailInFrontTests.top(screen) === below }
        #expect(stays, "Done leads to the screen under it, and nothing opens then: \(labels(screen))")
    }

    /// Closed by a pull: UIKit takes the sheet away and SwiftUI hears of it afterwards.
    private static func pullDown(_ sheet: UIViewController) async throws {
        let presentation = try #require(sheet.presentationController, "control: it is a sheet")
        presentation.delegate?.presentationControllerWillDismiss?(presentation)
        await withCheckedContinuation { continuation in
            sheet.dismiss(animated: true) { continuation.resume() }
        }
        presentation.delegate?.presentationControllerDidDismiss?(presentation)
        try await ThreadChatTests.settle()
    }

    /// The template's own screen is in front: its name stands in a field.
    private static func showsTemplate(_ screen: Screen) -> Bool {
        func fields(_ view: UIView) -> [UITextField] { ((view as? UITextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        return fields(NamedEmailInFrontTests.top(screen).view).contains { $0.text == templateName }
    }

    private static func labels(_ screen: Screen) -> String { NamedEmailInFrontTests.labelsOnTop(screen) }
}
