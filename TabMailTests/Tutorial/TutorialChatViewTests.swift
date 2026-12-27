/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import UIKit
import GRDB
import Testing
@testable import TabMail

// The guided tutorial in the chat view (ADR-IOS-114 decision 13): its cards, the reply field's moves,
// the seeded chats it opens, and a run from Part 2 to the Chat View switch.

@Suite("Tutorial in the chat view — cards and moves")
struct TutorialChatViewContentTests {
    typealias Step = TutorialCoordinator.Step

    private static let allSteps: [Step] = [
        .starting, .archiveReceipt, .receiptArchived, .retagDailyTech, .actOnEmailDone,
        .replyToPriya, .makeTemplate, .reuseReplyDone, .askFlights, .askAnythingDone, .moreToAsk,
        .chatViewSwitch, .finished,
    ]
    private static let hosts: [TutorialCoachHost] = [
        .inbox, .compose(showingSuggestion: true), .compose(showingSuggestion: false), .chat, .chatPanel,
        .actionRules, .chatViewSwitch,
    ]

    private func card(
        _ step: Step, _ lesson: TutorialLesson, _ host: TutorialCoachHost,
        flightsAsked: Bool = false, replyEdited: Bool = false, sendAsIsTapped: Bool = false,
        isSending: Bool = false, templateAsked: Bool = false
    ) -> TutorialCoachContent? {
        TutorialCoachContent.make(
            step: step, lesson: lesson, host: host, flightsAsked: flightsAsked, replyEdited: replyEdited,
            sendAsIsTapped: sendAsIsTapped, isSending: isSending, templateAsked: templateAsked)
    }

    @Test("Each chat-view card shows where its step happens: part 2 in Priya's chat and its panel, part 3's answer in Jordan's chat, then the switch")
    func cardsWhereTheStepHappens() throws {
        // Part 2: open Priya's email, then the ready reply in her chat.
        let open = try #require(card(.replyToPriya, .reuseReply, .inbox))
        #expect(open.title.contains("Open Priya"))
        let ready = try #require(card(.replyToPriya, .reuseReply, .chat))
        #expect(ready.message.contains("Tap the AI Suggestion") && !ready.message.contains("Tap Send"))
        #expect(card(.replyToPriya, .reuseReply, .chatPanel) == nil, "the reply is written from the ghost, not the panel")
        // Sent: the chat's card asks for the drag up; the field writes to Priya.
        let drag = try #require(card(.makeTemplate, .reuseReply, .chat))
        #expect(drag.title == "Sent. Now ask TabMail.")
        #expect(drag.message.contains("drag the field up") && !drag.message.lowercased().contains("tap send"))
        #expect(card(.makeTemplate, .reuseReply, .inbox) != nil, "back in the inbox the card says where to go")
        // The panel: the request, then Create on its answer.
        let ask = try #require(card(.makeTemplate, .reuseReply, .chatPanel))
        #expect(ask.title == "Ask TabMail to keep it.")
        #expect(ask.message.contains("Tap Send"))
        let create = try #require(card(.makeTemplate, .reuseReply, .chatPanel, templateAsked: true))
        #expect(create.title == "Tap Create to keep it.")
        #expect(create.message.contains("A template is a reply TabMail reuses"))
        // Saved: the same card in the panel, the chat and the inbox, with See template and Next.
        for host in [TutorialCoachHost.chatPanel, .chat, .inbox] {
            let saved = try #require(card(.reuseReplyDone, .reuseReply, host))
            #expect(saved.title == "Template saved.")
            #expect(saved.message.contains("Reply Templates"))
            #expect(saved.progressLine.hasSuffix("· done"))
            #expect(saved.buttons.map(\.action) == [.seeTemplate, .nextLesson])
        }
        // Part 3: the answer, in Jordan's chat, goes on to what else to ask.
        let answer = try #require(card(.askAnythingDone, .askAnything, .chat))
        #expect(answer.buttons.map(\.action) == [.showMoreToAsk])
        // The panel holds part 2's cards only.
        for lesson in TutorialLesson.allCases {
            for step in Self.allSteps where ![.makeTemplate, .reuseReplyDone].contains(step) {
                for flightsAsked in [false, true] {
                    #expect(card(step, lesson, .chatPanel, flightsAsked: flightsAsked) == nil, "\(step)")
                }
            }
        }
        // Last step: the switch, after the three parts, closes with Finish.
        let last = try #require(card(.chatViewSwitch, .askAnything, .chatViewSwitch))
        #expect(last.progressLine == "Last step")
        #expect(last.message.contains("Chat View"))
        #expect(last.buttons.map(\.action) == [.finishChatViewSwitch])
        // Sending waits out in the chat as it does in the inbox.
        #expect(try #require(card(.replyToPriya, .reuseReply, .chat, isSending: true)).showsProgress)
        #expect(try #require(card(.replyToPriya, .reuseReply, .inbox, isSending: true)).showsProgress)
    }

    @Test("In the chat view, compose asks for the Edit, then a Send that sends nothing, then Use Suggestion, then Send")
    func composeInTheChatView() throws {
        let first = try #require(card(.replyToPriya, .reuseReply, .compose(showingSuggestion: true)))
        #expect(first.message.contains("Edit"))
        let edited = try #require(card(.replyToPriya, .reuseReply, .compose(showingSuggestion: true), replyEdited: true))
        #expect(edited.message.contains("tap Send") && !edited.message.contains("Use Suggestion"))
        let tried = try #require(card(.replyToPriya, .reuseReply, .compose(showingSuggestion: true),
                                      replyEdited: true, sendAsIsTapped: true))
        #expect(tried.message.contains("Use Suggestion"))
        let send = try #require(card(.replyToPriya, .reuseReply, .compose(showingSuggestion: false),
                                     replyEdited: true, sendAsIsTapped: true))
        #expect(send.title.contains("Send"))
    }

    @Test("Part 2 is \"Reply like a message\"; every part card says n of 3 and none says lesson")
    func progressLines() {
        #expect(TutorialLesson.reuseReply.title == "Reply like a message")
        for lesson in TutorialLesson.allCases {
            for step in Self.allSteps where step != .chatViewSwitch {
                for host in Self.hosts {
                    for templateAsked in [false, true] {
                        guard let c = card(step, lesson, host, templateAsked: templateAsked) else { continue }
                        #expect(c.progressLine.hasPrefix(
                            "\(lesson.rawValue) of \(TutorialLesson.allCases.count) · \(lesson.title)"))
                        let text = ([c.progressLine, c.title, c.message] + c.buttons.map(\.label)).joined(separator: " ")
                        #expect(!text.lowercased().contains("lesson"), "\(step) on \(host)")
                    }
                }
            }
        }
    }

    /// The panel has a Send; the chat's own field sends nothing in the tutorial, and the inbox,
    /// the rules sheet and the switch have none.
    @Test("A card asks for Send only on a screen that has a Send button")
    func sendOnlyWhereItExists() {
        for lesson in TutorialLesson.allCases {
            for step in Self.allSteps {
                for flightsAsked in [false, true] {
                    for host in [TutorialCoachHost.inbox, .chat, .actionRules, .chatViewSwitch] {
                        guard let c = card(step, lesson, host, flightsAsked: flightsAsked) else { continue }
                        #expect(!(c.title + " " + c.message).lowercased().contains("tap send"), "\(step) on \(host)")
                    }
                }
            }
        }
    }

    @Test("The reply field moves only in Priya's chat: a tap on the AI Suggestion, then a drag up")
    func fieldMoves() {
        typealias C = TutorialCoordinator
        for step in Self.allSteps.map(Optional.some) + [nil] {
            for practice in [false, true] {
                let move = C.fieldMove(for: step, inPracticeChat: practice)
                let expected: C.FieldMove?
                switch step {
                case .replyToPriya where practice: expected = .tapSuggestion
                case .makeTemplate where practice: expected = .dragUp
                default: expected = nil
                }
                #expect(move == expected, "\(String(describing: step)) practice=\(practice)")
            }
        }
    }

    @Test("The template is asked for in the panel of Priya's chat until it is sent, never in the inbox chat")
    func panelAndInboxChatPrompts() {
        typealias C = TutorialCoordinator
        for step in Self.allSteps.map(Optional.some) + [nil] {
            for practice in [false, true] {
                for asked in [false, true] {
                    let prompt = C.panelPrompt(for: step, inPracticeChat: practice, templateAsked: asked)
                    let expected: C.ChatPrompt? = step == .makeTemplate && practice && !asked ? .saveReplyAsTemplate : nil
                    #expect(prompt == expected, "\(String(describing: step)) practice=\(practice) asked=\(asked)")
                }
            }
            #expect(C.chatPrompt(for: step, flightsAsked: false) != .saveReplyAsTemplate, "\(String(describing: step))")
        }
        #expect(C.ChatPrompt.saveReplyAsTemplate.rawValue == "Save this as my template.")
        #expect(C.chatPrompt(for: .askFlights, flightsAsked: false) == .flights)
        #expect(C.chatPrompt(for: .moreToAsk, flightsAsked: true) == .whatCanYouDo)
        #expect(C.ChatPrompt.saveReplyAsTemplate.workingStatus == "Saving template")
        for prompt in C.ChatPrompt.allCases where prompt != .saveReplyAsTemplate {
            #expect(prompt.workingStatus == nil)
        }
    }

    @MainActor
    @Test("The closed field holds the drag-up hint only at the drag-up step")
    func dragHint() {
        typealias C = TutorialCoordinator
        let moves: [C.FieldMove?] = [nil, .tapSuggestion, .dragUp]
        for move in moves {
            let hint = DynamicIslandChat.tutorialDragHint(ChatReplyField(tutorialMove: move))
            #expect(hint == (move == .dragUp ? "Drag up to ask TabMail" : nil), "\(String(describing: move))")
        }
    }

    @Test("A chat shows the card only for its own part: Priya's for part 2, Jordan's for part 3's answer")
    func chatCards() {
        for step in Self.allSteps.map(Optional.some) + [nil] {
            for practice in [false, true] {
                for source in [false, true] {
                    let shows = TutorialCoordinator.chatShowsCard(
                        step: step, holdsPracticeEmail: practice, holdsSourceEmail: source)
                    let expected: Bool
                    switch step {
                    case .replyToPriya, .makeTemplate, .reuseReplyDone: expected = practice
                    case .askAnythingDone: expected = source
                    default: expected = false
                    }
                    #expect(shows == expected, "\(String(describing: step)) p=\(practice) s=\(source)")
                }
            }
        }
    }

    /// The Sent bubble shows the AI Suggestion's text message, so the scripted edit must not
    /// turn the reply into something else.
    @MainActor
    @Test("The practice edit keeps the reply a yes, as its Sent bubble says")
    func editKeepsTheMeaning() {
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "’", with: "'").lowercased() }
        #expect(TutorialCoordinator.editPrompt == "Make it shorter")
        #expect(TutorialChatScript.editedReply.body == TutorialChatScript.shorterReply)
        #expect(plain(TutorialChatScript.editedReply.body).contains("i'm in"))
    }

    @MainActor
    @Test("The welcome and the recap name the chat view's reply, its templates and its switch")
    func welcomeAndRecap() {
        #expect(TutorialFinishView.thingsToTry == [
            "Tap a tag to act. Hold it to change.",
            "Tap the AI Suggestion to reply.",
            "Drag the field up to ask TabMail anything, like saving a reply as a template.",
            "Turn Chat View on or off in TabMail Settings.",
        ])
    }
}

// MARK: - The script and the seed

@Suite("Tutorial in the chat view — the scripted request and the seeded chats", .serialized, .processGlobalState)
struct TutorialChatViewSeedTests {
    @MainActor
    final class RecordingSink: AgentUISink {
        private(set) var delivered: [AgentToolRouter.ActionConfirmation] = []
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            delivered.append(confirmation)
            confirmation.onRespond(false)
        }
    }

    @MainActor
    @Test("The field's request shows the real Create card for the reply as written, and never reaches the model")
    func requestShowsTheCreateCard() async throws {
        let sink = RecordingSink()
        var modelCalls = 0
        let response = try await TutorialChatScript.response(
            for: .saveReplyAsTemplate, invocation: ToolInvocation(uiSink: sink)
        ) {
            modelCalls += 1
            return nil
        }
        #expect(modelCalls == 0)
        #expect(response?.text.contains("No template made") == true, "Cancel saves nothing")
        try #require(sink.delivered.count == 1)
        #expect(sink.delivered[0].action == .templateCreate)
        try #require(sink.delivered[0].templates.count == 1)
        #expect(sink.delivered[0].templates[0].name == TutorialChatScript.templateName)

        let reply = "Count me in for the offsite."
        let sink2 = RecordingSink()
        _ = await TutorialChatScript.answer(.saveReplyAsTemplate, practiceReply: reply, invocation: ToolInvocation(uiSink: sink2))
        try #require(sink2.delivered.count == 1)
        try #require(sink2.delivered[0].templates.count == 1)
        #expect(sink2.delivered[0].templates[0].exampleReplyPreview.contains("Count me in"))
    }

    private func install() throws -> (DatabasePool, URL, AppDatabase?) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tutorial-chat-seed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        return (pool, directory, previous)
    }

    private func chat(_ messageId: String, pool: DatabasePool) throws -> ChatThread {
        let opened = try #require(try pool.read { db in
            try MessageHeader
                .filter(Column("accountId") == DemoSeed.demoAccountId && Column("messageId") == messageId)
                .fetchOne(db)
        })
        let related = try ThreadDetection.related(to: opened, in: pool).messages
        let account = DemoSeed.demoAccountId
        return ChatThread(
            members: [opened] + related,
            replyAddresses: { [$0.fromAddress] },
            ownAddresses: [DemoSeed.demoEmail],
            draftFolderIds: ["\(account):DRAFTS"],
            sentFolderIds: ["\(account):SENT"],
            unreadAtOpen: [],
            preferredId: opened.id)
    }

    @Test("Priya's and Jordan's chats hold a conversation, every bubble has its text, and Priya's AI Suggestion is ready")
    func seededChats() throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try DemoSeed.seed()
        let pool = fixture.0

        let priya = try chat(DemoSeed.TutorialFixture.priyaOffsite, pool: pool)
        #expect(priya.items.map(\.header.messageId) == ["demo-msg-14", DemoSeed.TutorialFixture.priyaOffsite],
                "Sam's email, then Priya's")
        #expect(priya.items.allSatisfy { $0.textMessage != nil })
        let newest = try #require(priya.newest)
        #expect(newest.messageId == DemoSeed.TutorialFixture.priyaOffsite)
        let ready = try #require(ChatReplyField.shown(newest: newest, usersTurn: false, onlyTo: nil, sendingAccountId: nil)?.textMessage, "the AI Suggestion is ready")
        #expect(ready.contains("I'm in"))

        let jordan = try chat(DemoSeed.TutorialFixture.jordanFlights, pool: pool)
        #expect(jordan.items.map(\.header.messageId) == ["demo-msg-15", "demo-msg-16", DemoSeed.TutorialFixture.jordanFlights])
        #expect(jordan.items.map(\.isOwn) == [false, true, false], "Alex's answer is a blue bubble")
        #expect(jordan.items.allSatisfy { $0.textMessage != nil })

        // The inbox shows each thread as one row: Priya's with Sam's email, Jordan's alone.
        let inbox = try pool.read { db in
            try MessageHeader.filter(Column("folderId") == "\(DemoSeed.demoAccountId):INBOX").fetchAll(db)
        }
        let groups = ThreadGroupBuilder.buildDisplayGroups(from: inbox.map { MessageSnapshot(from: $0) })
        let priyaRow = try #require(groups.first { $0.representative.messageId == DemoSeed.TutorialFixture.priyaOffsite })
        #expect(priyaRow.memberCount == 2)
        let jordanRow = try #require(groups.first { $0.representative.messageId == DemoSeed.TutorialFixture.jordanFlights })
        #expect(jordanRow.memberCount == 1)
    }

    @Test("Every seeded email outside Drafts has a text message, and an AI Suggestion text exactly when it has a reply")
    func everyEmailHasItsText() throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try DemoSeed.seed()
        let headers = try fixture.0.read { db in
            try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId).fetchAll(db)
        }
        #expect(headers.count >= 16)
        for header in headers where header.folderPath != "DRAFTS" {
            #expect(!(header.summaryTextMessage ?? "").isEmpty, "\(header.messageId) has no text message")
            #expect((header.replyTextMessage != nil) == !(header.cachedReply ?? "").isEmpty, "\(header.messageId)")
        }
    }
}

// MARK: - A run in the chat view

@Suite("Tutorial in the chat view — a run from Part 2 to the switch", .serialized, .processGlobalState)
@MainActor
struct TutorialChatViewRunTests {
    @MainActor
    final class AcceptingSink: AgentUISink {
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            confirmation.onRespond(true)
        }
    }

    private func install() throws -> (DatabasePool, URL, AppDatabase?) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tutorial-chat-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        return (pool, directory, previous)
    }

    private func waitFor(_ step: TutorialCoordinator.Step) async throws {
        for _ in 0..<200 {
            if TutorialCoordinator.shared.step == step { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("the tutorial never reached \(step); it is at \(String(describing: TutorialCoordinator.shared.step))")
    }

    /// Runs `body` with the Chat View setting and the AI setting as given (the AI choice made,
    /// opted out or not; or, with `aiChoiceMade` false, no AI choice yet), then puts both back,
    /// with the subscription gate as it was found (`AIGateTestState`: its open state, its checked
    /// bit and both stored values).
    private func withSettings(chatView: Bool, optedOut: Bool = false, aiChoiceMade: Bool = true,
                              _ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let savedChat = defaults.object(forKey: ChatViewConfig.enabledKey)
        let restoreAISetting = AITestSetting.save()
        let progressKeys = ["tutorial.version", "tutorial.completedLessons", "tutorial.discoveries"]
        let savedProgress = progressKeys.map { defaults.object(forKey: $0) }
        let gate = AISubscriptionGate.shared
        let gateState = AIGateTestState()
        defer {
            defaults.set(savedChat, forKey: ChatViewConfig.enabledKey)
            restoreAISetting()
            for (key, value) in zip(progressKeys, savedProgress) { defaults.set(value, forKey: key) }
            gateState.restore()
            DemoModeStore.shared._resetForTests()
        }
        defaults.set(chatView, forKey: ChatViewConfig.enabledKey)
        if aiChoiceMade { AITestSetting.set(aiOff: optedOut) } else { AITestSetting.clear() }
        for key in progressKeys { defaults.removeObject(forKey: key) }
        DemoModeStore.shared._resetForTests()
        gate.closeGate()
        try await body()
    }

    @Test("While the tutorial runs no screen takes a mail link from outside; the link is still there after it")
    func linkWaitsForTheTutorial() async throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        _ = PendingMailtoStore.consume()
        defer { _ = PendingMailtoStore.consume() }
        let link = MailtoRequest(to: ["Maria Lee <maria@example.com>"], subject: "Lunch")
        let announced = Notification(name: .contactPillComposeTapped)
        try await TestHostRoot.setAside {
            try await withSettings(chatView: true) {
                try await whileRunning(.reuseReply) {
                    PendingMailtoStore.open(link)
                    #expect(ChatNewEmailCover.request(from: announced) == nil, "the made-up mail opens no new email")
                    #expect(PendingMailtoStore.isWaiting)
                }
            }
            #expect(ChatNewEmailCover.request(from: announced) == link, "taken once the tutorial is over")
        }
    }

    @Test("With Chat View on or off, the run teaches in the chat view from its start to the switch, whatever the setting does meanwhile",
          arguments: [true, false])
    func chatViewRun(chatView: Bool) async throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: chatView) {
            let coordinator = TutorialCoordinator.shared
            let pool = fixture.0
            try await whileRunning(.reuseReply) {
                #expect(coordinator.step == .replyToPriya)
                #expect(ChatViewConfig.opensInChat, "the run's chats open as chats")
                // The setting changes mid-run: the run still teaches in the chat view.
                UserDefaults.standard.set(!chatView, forKey: ChatViewConfig.enabledKey)
                #expect(ChatViewConfig.opensInChat)

                // Part 2: the AI Suggestion waits in Priya's chat; the inbox chat has nothing to send.
                #expect(coordinator.fieldMove(inPracticeChat: true) == .tapSuggestion)
                #expect(coordinator.fieldMove(inPracticeChat: false) == nil)
                #expect(coordinator.chatPrompt == nil)
                // The edit keeps the reply a yes.
                #expect(coordinator.composeEditPrompt == TutorialCoordinator.editPrompt)
                var edited: ReplyResult?
                await coordinator.runPracticeReplyEdit { edited = $0 }
                #expect(edited?.body == TutorialChatScript.shorterReply)

                // The practice reply goes out, as compose sends it.
                let reply = TutorialChatScript.shorterReply
                coordinator.practiceReplyAuthored(reply)
                try await Task.sleep(for: .seconds(1))
                let draftId = "tutorial-practice-\(UUID().uuidString)"
                try await pool.write { db in
                    var draft = Draft(
                        id: draftId, accountId: DemoSeed.demoAccountId,
                        toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                        subject: "Re: Engineering offsite", body: reply, replyToId: nil,
                        isForward: false, editHistoryJSON: nil,
                        createdAt: Date().timeIntervalSince1970,
                        updatedAt: Date().timeIntervalSince1970)
                    draft.instanceEpoch = "E1"
                    try draft.insert(db)
                }
                let account = try #require(try await pool.read { try Account.fetchOne($0, key: DemoSeed.demoAccountId) })
                let priya = try #require(try await pool.read { db in
                    try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                        && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                })
                // Linked to Priya's email, as compose links a reply.
                let queued = try await AccountManager.shared.queueSend(
                    draft: DraftMessage(to: ["priya@company.com"], subject: "Re: Engineering offsite", body: reply,
                                        inReplyTo: priya.rfc822MessageId),
                    from: account, replyToHeaderId: priya.id, draftId: draftId, instanceEpoch: "E1", holdsForUndo: false)
                try await waitFor(.makeTemplate)

                // Its Sent copy joins Priya's chat as the user's own bubble, with its own words: the
                // tutorial makes no AI call, so nothing else would ever write its text message.
                var sentCopy: MessageHeader?
                for _ in 0..<80 {
                    sentCopy = try await pool.read { db in
                        try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                            && Column("messageId") == "sent-\(queued.outboxId)").fetchOne(db)
                    }
                    if sentCopy?.summaryTextMessage != nil { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let sent = try #require(sentCopy, "the demo provider files the Sent copy")
                #expect(sent.summaryTextMessage == reply)
                let related = try ThreadDetection.related(to: priya, in: pool).messages
                #expect(related.contains { $0.id == sent.id }, "the sent reply is in Priya's chat")
                let chat = ChatThread(
                    members: [priya] + related, replyAddresses: { [$0.fromAddress] },
                    ownAddresses: [DemoSeed.demoEmail.lowercased()], draftFolderIds: [],
                    sentFolderIds: [sent.folderId], unreadAtOpen: [], preferredId: priya.id)
                let bubble = try #require(chat.items.first { $0.id == sent.id })
                #expect(bubble.isOwn)
                #expect(bubble.textMessage == reply, "its own words, never Summarizing")

                // The drag up opens the panel, which holds the request until it is sent; then Create.
                #expect(coordinator.fieldMove(inPracticeChat: true) == .dragUp)
                #expect(coordinator.panelPrompt(inPracticeChat: true) == .saveReplyAsTemplate)
                #expect(coordinator.panelPrompt(inPracticeChat: false) == nil, "only Priya's panel asks")
                #expect(coordinator.chatPrompt == nil, "the request is in the panel of Priya's chat, not the inbox chat")
                coordinator.chatPromptSent(.saveReplyAsTemplate)
                #expect(coordinator.templateAsked)
                #expect(coordinator.panelPrompt(inPracticeChat: true) == nil, "the request is sent once")
                #expect(coordinator.highlightsTemplateCreate)
                _ = await TutorialChatScript.answer(
                    .saveReplyAsTemplate, practiceReply: coordinator.practiceReplyText,
                    invocation: ToolInvocation(uiSink: AcceptingSink()))
                try await waitFor(.reuseReplyDone)
                let templateId = try #require(coordinator.savedTemplateId)
                let template = try #require(PromptStore.shared.templates.first { $0.id == templateId })
                #expect(template.name == TutorialChatScript.templateName)
                #expect(template.exampleReply == reply)
                #expect(!coordinator.highlightsChatClose, "the panel holds its own card, Next included")

                // Part 3: the answer opens Jordan's chat at his email.
                coordinator.nextLesson()
                #expect(coordinator.chatPrompt == .flights)
                coordinator.chatPromptSent(.flights)
                coordinator.messageOpened(accountId: DemoSeed.demoAccountId, messageId: DemoSeed.TutorialFixture.jordanFlights)
                #expect(coordinator.step == .askAnythingDone)
                coordinator.showMoreToAsk()
                coordinator.chatPromptSent(.whatCanYouDo)

                // The switch step, then the recap.
                #expect(!coordinator.highlightsChatViewSwitch)
                coordinator.finishChatViewSwitch()
                #expect(coordinator.step == .moreToAsk, "Finish on the switch counts only at the switch")
                coordinator.showRecap()
                #expect(coordinator.step == .chatViewSwitch)
                #expect(coordinator.highlightsChatViewSwitch)
                coordinator.showRecap()
                #expect(coordinator.step == .chatViewSwitch, "the recap's Finish runs once")
                coordinator.finishChatViewSwitch()
                #expect(coordinator.step == .finished)

                await coordinator.end()
                #expect(!coordinator.templateAsked, "an ended run keeps nothing of its own")
                #expect(!coordinator.highlightsChatViewSwitch)
            }
        }
    }

    private static func scrollViews(_ view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews($0) }
    }

    private static func switches(in view: UIView) -> [UISwitch] {
        (view as? UISwitch).map { [$0] } ?? view.subviews.flatMap { switches(in: $0) }
    }

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 8, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// Starts `lesson`, runs `body`, and ends the run on every way out. The cleanup boundary
    /// encloses the start itself: once the coordinator claims the run, a throw anywhere after (the
    /// demo's setup included) still ends it here, before `withSettings` resets the demo store.
    private func whileRunning(_ lesson: TutorialLesson, _ body: () async throws -> Void) async throws {
        let coordinator = TutorialCoordinator.shared
        try #require(!coordinator.isRunning, "control: no run is live before this one")
        do {
            await coordinator.start(lesson, hasTabMailSession: false)
            try await DemoModeService.shared.completeSetup()
            coordinator.seedingFinished()
            try await body()
        } catch {
            await coordinator.end()
            throw error
        }
        await coordinator.end()
    }

    /// Priya's email from the demo seed, as an inbox row shows it, with its two lines: the chat
    /// style's text message and today's snippet, which differ.
    private func priyaRow(_ pool: DatabasePool) async throws -> (row: MessageSnapshot, textMessage: String, snippet: String) {
        let found = try await pool.read { db in
            try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
        }
        let priya = try #require(found, "the demo seed has Priya's email")
        let row = MessageSnapshot(from: priya)
        let textMessage = try #require(row.summaryTextMessage, "Priya's email has its text message")
        let snippet = row.snippet
        #expect(!snippet.isEmpty, "control: the row has a snippet")
        #expect(textMessage != snippet, "control: the chat-style line and the classic one differ")
        return (row, textMessage, snippet)
    }

    /// An inbox row and the Enable Chat View switch, each hosted in its own window as the inbox and
    /// Settings host them. They stay on screen until `close`, so a check after a change of the run
    /// or of a setting sees the same views repaint.
    @MainActor
    private final class HostedRowAndSwitch {
        let rowController: UIViewController
        let switchController: UIViewController
        private let windows: [UIWindow]

        init(row: MessageSnapshot) throws {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try #require(scenes.first, "a window scene hosts the row and the switch")
            rowController = UIHostingController(rootView: MessageRowView(message: row))
            switchController = UIHostingController(rootView: Form { ChatViewToggleRow() })
            let rowWindow = UIWindow(windowScene: scene)
            rowWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
            rowWindow.rootViewController = rowController
            let switchWindow = UIWindow(windowScene: scene)
            switchWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
            switchWindow.rootViewController = switchController
            windows = [rowWindow, switchWindow]
            for window in windows { window.makeKeyAndVisible() }
        }

        func close() {
            for window in windows {
                window.isHidden = true
                window.rootViewController = nil
            }
        }

        /// The row's labels, for a failure message.
        func rowLabels() -> [String] { HostedAccessibility.labels(in: rowController.view) }

        func rowShows(_ line: String) -> Bool { rowLabels().contains(line) }

        func theSwitch() -> UISwitch? {
            let found = TutorialChatViewRunTests.switches(in: switchController.view)
            return found.count == 1 ? found[0] : nil
        }
    }

    // A first-launch tour starts before the AI choice and teaches the chat view. Its inbox rows and
    // its Chat View switch follow the run, as its opens do: chat-style rows and a switch that works.
    // The switch changes only the Chat View setting; the AI choice stays unmade. Once the run ends,
    // still before the choice, AI is off: the rows are classic and the switch is grayed out. Both
    // views stay on screen across the run's end, so they must repaint when the run state changes.
    @Test("Before the AI choice, a chat-view run shows chat-style rows and a working switch that records no AI choice; after it, classic rows and a grayed-out switch")
    func runBeforeTheAIChoice() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted row")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: true, aiChoiceMade: false) {
            let coordinator = TutorialCoordinator.shared
            let store = AIService.optOutStore
            let defaults = UserDefaults.standard
            #expect(AIService.isAIOff, "control: no AI choice yet, so AI is off")
            try await whileRunning(.reuseReply) {
                #expect(ChatViewConfig.opensInChat, "control: the run teaches in the chat view")
                let (row, textMessage, snippet) = try await priyaRow(fixture.0)
                try await HostedAccessibility.withAutomation {
                    let hosted = try HostedRowAndSwitch(row: row)
                    defer { hosted.close() }

                    // (1) The run: chat-style rows and a switch that works.
                    let chatRow = await Self.waitUntil { hosted.rowShows(textMessage) }
                    let runLabels = hosted.rowLabels()
                    #expect(chatRow, "the run's row shows the text message: \(runLabels)")
                    let runShowsSnippet = hosted.rowShows(snippet)
                    #expect(!runShowsSnippet, "the run's row does not show the snippet")
                    _ = await Self.waitUntil { hosted.theSwitch() != nil }
                    let rendered = hosted.theSwitch()
                    let control = try #require(rendered, "the switch renders")
                    #expect(control.isEnabled, "the run's switch can be used before the AI choice")
                    #expect(control.isOn, "it shows Chat View on")

                    // The switch changes the Chat View setting and nothing else: no AI choice is recorded.
                    control.setOn(false, animated: false)
                    control.sendActions(for: .valueChanged)
                    let off = await Self.waitUntil { defaults.object(forKey: ChatViewConfig.enabledKey) as? Bool == false }
                    #expect(off, "flipping the switch stores Chat View off")
                    #expect(store.object(forKey: AIService.aiChoiceMadeKey) == nil, "the switch records no AI choice")
                    #expect(store.object(forKey: AIService.optOutAllAIKey) == nil, "the switch writes no opt-out")
                    #expect(AIService.isAIOff, "AI stays off: the choice is still to be made")
                    control.setOn(true, animated: false)
                    control.sendActions(for: .valueChanged)
                    let on = await Self.waitUntil { defaults.object(forKey: ChatViewConfig.enabledKey) as? Bool == true }
                    #expect(on, "flipping it back stores Chat View on")
                    #expect(store.object(forKey: AIService.aiChoiceMadeKey) == nil, "still no AI choice")

                    // (2) The run ends, still before the AI choice: classic rows and a grayed-out switch.
                    await coordinator.end()
                    #expect(!coordinator.isRunning, "control: the run ended")
                    #expect(ChatViewConfig.isEnabledByUser, "control: Chat View is still on")
                    #expect(AIService.isAIOff, "control: still no AI choice")
                    let classicRow = await Self.waitUntil { hosted.rowShows(snippet) }
                    let afterLabels = hosted.rowLabels()
                    #expect(classicRow, "after the run the row shows the snippet: \(afterLabels)")
                    let afterShowsText = hosted.rowShows(textMessage)
                    #expect(!afterShowsText, "after the run the row does not show the text message")
                    let grayed = await Self.waitUntil { hosted.theSwitch()?.isEnabled == false }
                    #expect(grayed, "after the run the switch is grayed out")
                }
            }
        }
    }

    // A first-launch tour starts before the AI choice and teaches the chat view, so its sample email
    // opens as a chat: a real open (`MessageOpenView`, routed as its body routes it, then hosted on
    // screen as a navigation stack shows it) made during the run shows the chat. Neither the tour,
    // its demo setup nor the open, routed or on screen, records an AI choice or an opt-out on the
    // device: both values stay absent throughout. Once the run has ended, still before the choice,
    // an open of a real email (the tour's sample is removed with the demo) goes to today's detail:
    // outside a tour, AI is off until the choice is made.
    @Test("Before the AI choice, the tour opens its sample email as a chat and records no AI choice; after the tour, still before the choice, an open of a real email is today's detail")
    func openBeforeTheAIChoice() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted open")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        /// The device AI values (the AI choice and Opt Out of AI) that are stored.
        func storedAIValues() -> [String] {
            [AIService.aiChoiceMadeKey, AIService.optOutAllAIKey].filter { AIService.optOutStore.object(forKey: $0) != nil }
        }
        try await withSettings(chatView: true, aiChoiceMade: false) {
            let coordinator = TutorialCoordinator.shared
            let database = PrioritizedDatabase(pool: fixture.0)
            #expect(AIService.isAIOff, "control: no AI choice yet, so AI is off")
            let beforeRun = storedAIValues()
            #expect(beforeRun.isEmpty, "before the tour no AI value is stored: \(beforeRun)")
            try await whileRunning(.reuseReply) {
                #expect(ChatViewConfig.opensInChat, "control: the run teaches in the chat view")
                let found = try await fixture.0.read { db in
                    try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                        && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                }
                let priya = try #require(found, "the demo seed has Priya's email")
                let beforeOpen = storedAIValues()
                #expect(beforeOpen.isEmpty, "the tour's setup stores no AI value: \(beforeOpen)")
                let route = MessageOpenView(messageId: priya.id).route(pool: database)
                #expect(route == .chat, "the tour opens its sample email as a chat before the AI choice")
                let afterOpen = storedAIValues()
                #expect(afterOpen.isEmpty, "the routed open stores no AI value: \(afterOpen)")

                // The same open on screen: the chat shows its bubbles, and still no AI value is stored.
                try await HostedAccessibility.withAutomation {
                    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let window = UIWindow(windowScene: scene)
                    let controller = UIHostingController(rootView: NavigationStack { MessageOpenView(messageId: priya.id) }
                        .environment(NavigationStore()))
                    window.rootViewController = controller
                    window.makeKeyAndVisible()
                    defer {
                        window.isHidden = true
                        window.rootViewController = nil
                    }
                    @MainActor func bubbleLabels() -> [String] {
                        HostedAccessibility.labels(in: controller.view).filter { $0.contains(" said: ") }
                    }
                    @MainActor func showsDetail() -> Bool {
                        HostedAccessibility.identifiers(in: controller.view).contains("replyMenu")
                    }
                    for _ in 0..<80 where bubbleLabels().isEmpty && !showsDetail() { try await Task.sleep(for: .milliseconds(100)) }
                    let bubbles = bubbleLabels()
                    #expect(!bubbles.isEmpty, "the sample email opens on screen as a chat, with its bubbles")
                    let detail = showsDetail()
                    #expect(!detail, "no detail reply menu")
                    let afterShown = storedAIValues()
                    #expect(afterShown.isEmpty, "the open on screen stores no AI value: \(afterShown)")
                }
            }
            #expect(!coordinator.isRunning, "control: the run ended")
            #expect(ChatViewConfig.isEnabledByUser, "control: Chat View is still on")
            #expect(AIService.isAIOff, "control: still no AI choice")
            let afterRun = storedAIValues()
            #expect(afterRun.isEmpty, "the tour's end stores no AI value: \(afterRun)")

            // A real email, outside the demo, in a real account's inbox.
            let accountId = "after-tour"
            _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: fixture.0)
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: fixture.0)
            let real = MessageHeader(
                messageId: "1", subject: "Plans", from: "Alex", fromAddress: "alex@example.com",
                to: "\(accountId)@example.com", date: Date(), snippet: "Lunch moves to noon",
                folderId: MessageIdentity.folderId(accountId: accountId, folderPath: "INBOX"),
                accountId: accountId, folderPath: "INBOX", isInInbox: true)
            try await fixture.0.write { db in try real.insert(db) }
            let stored = try await fixture.0.read { db in try MessageHeader.fetchOne(db, key: real.id) }
            #expect(stored?.accountId == accountId, "control: the real email is stored, outside the demo account")
            #expect(accountId != DemoSeed.demoAccountId, "control: the account is not the demo's")
            let after = MessageOpenView(messageId: real.id).route(pool: database)
            #expect(after == .detail, "outside the tour, before the AI choice, an open is today's detail")
            let afterRealOpen = storedAIValues()
            #expect(afterRealOpen.isEmpty, "the open after the tour stores no AI value: \(afterRealOpen)")
        }
    }

    // Every run teaches in the chat view, even with Chat View turned off: the rows show the text
    // message and the switch works through the run's last moment, checked over a span, not once.
    // Once the run ends, the same hosted views follow the app's own setting again: Chat View is off,
    // so the rows show the snippet (the control that the live values do say today's view). The
    // switch stays usable then too, since AI is on.
    @Test("With Chat View off, a run shows chat-style rows and a working switch until it ends; then the rows follow the setting")
    func runWithChatViewOffShowsTheChatView() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted row")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: false) {
            let coordinator = TutorialCoordinator.shared
            try await whileRunning(.reuseReply) {
                let (row, textMessage, snippet) = try await priyaRow(fixture.0)
                AISubscriptionGate.shared.openGate()
                #expect(!AIService.isAIOff, "control: the AI choice is made and AI is on")
                let liveSaysChat = ChatViewConfig.isActive
                #expect(!liveSaysChat, "control: the live chat view is off")
                try await HostedAccessibility.withAutomation {
                    let hosted = try HostedRowAndSwitch(row: row)
                    defer { hosted.close() }
                    _ = await Self.waitUntil { hosted.theSwitch() != nil && hosted.rowShows(textMessage) }
                    // Through the run: the chat view on the row, checked over a span, not once.
                    for _ in 0..<5 {
                        let showsText = hosted.rowShows(textMessage)
                        let showsSnippet = hosted.rowShows(snippet)
                        let enabled = hosted.theSwitch()?.isEnabled
                        let labels = hosted.rowLabels()
                        #expect(showsText, "the run's row shows the text message: \(labels)")
                        #expect(!showsSnippet, "the run's row does not show the snippet")
                        #expect(enabled == true, "the run's switch can be used")
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(coordinator.isRunning, "control: the run was live for every check above")

                    // Once the run ends the same views follow the live setting: today's view.
                    await coordinator.end()
                    let classicRow = await Self.waitUntil { hosted.rowShows(snippet) }
                    let afterLabels = hosted.rowLabels()
                    #expect(classicRow, "after the run the row shows the snippet: \(afterLabels)")
                    let afterShowsText = hosted.rowShows(textMessage)
                    #expect(!afterShowsText, "after the run the row does not show the text message")
                }
            }
        }
    }

    /// Runs `body` with a TabMail session and the age and terms consent in place (the summary at
    /// Send's other inputs), then puts both back.
    private func withSessionAndConsent(_ body: () async throws -> Void) async throws {
        let standard = UserDefaults.standard
        let consentBefore = standard.object(forKey: AgeAndTermsConsent.completedKey)
        let previousSession = TabMailSessionStore.shared.loadActiveSession()?.data
        defer {
            _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
            if let previousSession { _ = try? TabMailSessionStore.shared.installNewSession(previousSession) }
            if let consentBefore { standard.set(consentBefore, forKey: AgeAndTermsConsent.completedKey) } else {
                standard.removeObject(forKey: AgeAndTermsConsent.completedKey)
            }
        }
        standard.set(true, forKey: AgeAndTermsConsent.completedKey)
        let sessionData = try JSONSerialization.data(withJSONObject: [
            "access_token": "synthetic-worker-token", "refresh_token": "synthetic-refresh-token",
            "expires_at": Int(Date().addingTimeInterval(86400).timeIntervalSince1970),
            "user": ["id": "11111111-1111-4111-8111-111111111111", "email": "user@example.com"],
        ])
        _ = try TabMailSessionStore.shared.installNewSession(sessionData)
        try await body()
    }

    // The summary at Send follows the run, as the run's opens do: with its other inputs met (a
    // session, consent, a plan, AI on), a run allows it whether Chat View was on or off when it
    // started and whatever the live setting says meanwhile. The run's own practice send is
    // scripted: it is summarized on the device and sends no AI request.
    @Test("The summary at Send follows the run whatever the Chat View setting says; the run's practice send sends no AI request",
          arguments: [true, false])
    func summaryAtSendFollowsTheRun(chatViewRun: Bool) async throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: chatViewRun) {
            try await withSessionAndConsent {
                let coordinator = TutorialCoordinator.shared
                try await whileRunning(.reuseReply) {
                    #expect(coordinator.isRunning, "control: the run is live")
                    // The live toggle flips from what the run started with; every other input is met.
                    UserDefaults.standard.set(!chatViewRun, forKey: ChatViewConfig.enabledKey)
                    AISubscriptionGate.shared.openGate()
                    let liveActive = ChatViewConfig.isActive
                    #expect(liveActive == !chatViewRun, "control: the live chat view flipped")
                    #expect(TabMailAuthService.hasSession(), "control: signed in")
                    let mayRun = SentEmailSummary.mayRun()
                    #expect(mayRun, "the summary at Send follows the run, not the live setting")

                    // The run's practice send, with a summary service that records every request.
                    let http = FakeHTTP.Scenario()
                    defer { http.close() }
                    http.register(path: "/completions/chat", method: "POST", response: .status(500))
                    let recording = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                    let pool = fixture.0
                    let reply = TutorialChatScript.shorterReply
                    let draftId = "tutorial-practice-\(UUID().uuidString)"
                    try await pool.write { db in
                        var draft = Draft(
                            id: draftId, accountId: DemoSeed.demoAccountId,
                            toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                            subject: "Re: Engineering offsite", body: reply, replyToId: nil,
                            isForward: false, editHistoryJSON: nil,
                            createdAt: Date().timeIntervalSince1970,
                            updatedAt: Date().timeIntervalSince1970)
                        draft.instanceEpoch = "E1"
                        try draft.insert(db)
                    }
                    let demoAccount = try await pool.read { try Account.fetchOne($0, key: DemoSeed.demoAccountId) }
                    let account = try #require(demoAccount, "the demo account is set up")
                    let found = try await pool.read { db in
                        try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                            && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                    }
                    let priya = try #require(found, "the demo seed has Priya's email")
                    // Linked to Priya's email, as compose links the practice reply.
                    let queued = try await AccountManager.shared.queueSend(
                        draft: DraftMessage(to: ["priya@company.com"], subject: "Re: Engineering offsite", body: reply,
                                            inReplyTo: priya.rfc822MessageId),
                        from: account, replyToHeaderId: priya.id, draftId: draftId, instanceEpoch: "E1", holdsForUndo: false,
                        summaryService: recording)
                    // Its Sent copy carries its own words as its text message: the local summary ran.
                    var sentCopy: MessageHeader?
                    for _ in 0..<80 {
                        sentCopy = try await pool.read { db in
                            try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                                && Column("messageId") == "sent-\(queued.outboxId)").fetchOne(db)
                        }
                        if sentCopy?.summaryTextMessage != nil { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    let sentText = sentCopy?.summaryTextMessage
                    #expect(sentText == reply, "the practice send is summarized on the device, in its own words")
                    let requests = http.recordedCalls().count
                    #expect(requests == 0, "the practice send sends no AI request")
                }
            }
        }
    }

    // The coach card is part of the chat's top bar: while it shows, no bubble sits under it; once
    // the run moves on and it goes, no bubble sits under the subject.
    // The run moves on rather than ending: ending exits the demo, which takes the chat away.
    @Test("In Priya's chat the coach card sits in the top bar above the bubbles, and goes when the run moves on")
    func chatCardHoldsItsRoom() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: true) {
            let coordinator = TutorialCoordinator.shared
            try await whileRunning(.reuseReply) {
                #expect(coordinator.step == .replyToPriya)
                let priya = try #require(try await fixture.0.read { db in
                    try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                        && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                })
                try await HostedAccessibility.withAutomation {
                    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let window = UIWindow(windowScene: scene)
                    let controller = UIHostingController(rootView: NavigationStack { ChatThreadView(messageId: priya.id) }
                        .environment(NavigationStore()))
                    window.rootViewController = controller
                    window.makeKeyAndVisible()
                    defer {
                        window.isHidden = true
                        window.rootViewController = nil
                    }
                    @MainActor func coach() -> CGRect? {
                        HostedAccessibility.elements(under: controller.view)
                            .first { HostedAccessibility.identifier(of: $0) == "tutorial-coach" }?.accessibilityFrame
                    }
                    // The top of the first bubble: Priya's chat is short, so it sits at the bottom (its
                    // default anchor) and SwiftUI fills the space above it into the safe area. The room
                    // the card takes is therefore not readable from the scroll view here; what is
                    // readable, and what the bar must keep, is that nothing it holds covers a bubble.
                    @MainActor func firstBubbleTop() -> CGFloat? {
                        HostedAccessibility.elements(under: controller.view)
                            .filter { $0.accessibilityLabel?.contains(" said: ") == true }
                            .map(\.accessibilityFrame.minY).min()
                    }
                    @MainActor func subject() -> CGRect? {
                        HostedAccessibility.elements(under: controller.view)
                            .first { $0.accessibilityLabel == priya.subject && $0.accessibilityHint == nil }?.accessibilityFrame
                    }
                    for _ in 0..<80 where coach() == nil || firstBubbleTop() == nil { try await Task.sleep(for: .milliseconds(100)) }
                    try await Task.sleep(for: .milliseconds(500))
                    let card = try #require(coach(), "the coach card shows: \(HostedAccessibility.identifiers(in: controller.view))")
                    #expect(card.height > 0)
                    let withCard = try #require(firstBubbleTop(), "Priya's bubbles show")
                    #expect(withCard >= card.maxY - 0.5, "the first bubble \(withCard) sits below the card \(card)")

                    // Part 3 starts in the inbox: Priya's chat holds no card for it. The demo, and so the
                    // chat, stays.
                    coordinator.nextLesson()
                    #expect(coordinator.step != .replyToPriya, "control: the run moved on")
                    for _ in 0..<80 where coach() != nil { try await Task.sleep(for: .milliseconds(100)) }
                    try await Task.sleep(for: .milliseconds(500))
                    #expect(coach() == nil, "the card goes once the run moves on")
                    let line = try #require(subject(), "the subject line shows: \(HostedAccessibility.labels(in: controller.view).prefix(20))")
                    let without = try #require(firstBubbleTop())
                    #expect(without >= line.maxY - 0.5, "the first bubble \(without) sits below the subject \(line)")
                }
            }
        }
    }

    // Part 2 opens Priya's chat at its bottom, the AI Suggestion its last row, with the coach card
    // in the top bar: nothing is below, so the button that jumps to the newest email does not show.
    @Test("In Priya's chat at its bottom, with the coach card and the AI Suggestion, no jump-to-newest button shows")
    func chatAtItsBottomShowsNoJumpButton() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: true) {
            try await whileRunning(.reuseReply) {
                #expect(TutorialCoordinator.shared.step == .replyToPriya)
                let priya = try #require(try await fixture.0.read { db in
                    try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                        && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                })
                try await HostedAccessibility.withAutomation {
                    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let window = UIWindow(windowScene: scene)
                    let controller = UIHostingController(rootView: NavigationStack { ChatThreadView(messageId: priya.id) }
                        .environment(NavigationStore()))
                    window.rootViewController = controller
                    window.makeKeyAndVisible()
                    defer {
                        window.isHidden = true
                        window.rootViewController = nil
                    }
                    @MainActor func shows(_ id: String) -> Bool {
                        HostedAccessibility.identifiers(in: controller.view).contains(id)
                    }
                    @MainActor func ready() -> Bool {
                        shows("tutorial-coach") && shows(ChatSuggestionBubble.bubbleId)
                    }
                    for _ in 0..<80 where !ready() { try await Task.sleep(for: .milliseconds(100)) }
                    let cardAndGhost = ready()
                    #expect(cardAndGhost, "control: the coach card and the AI Suggestion show: \(HostedAccessibility.identifiers(in: controller.view))")
                    // Past the button's fade and the landing's re-pins.
                    try await Task.sleep(for: .seconds(1))
                    // The chat's scroll view, as UIKit holds it: at its bottom, nothing lies below the
                    // visible area (the bottom inset is the field's room).
                    let tallest = Self.scrollViews(in: controller.view).max { $0.contentSize.height < $1.contentSize.height }
                    let scroll = try #require(tallest, "the chat's scroll view")
                    let below = scroll.contentSize.height + scroll.adjustedContentInset.bottom
                        - (scroll.contentOffset.y + scroll.bounds.height)
                    let geometry = "offset \(scroll.contentOffset.y), content \(scroll.contentSize.height), bounds \(scroll.bounds.height), "
                        + "inset top \(scroll.adjustedContentInset.top) bottom \(scroll.adjustedContentInset.bottom), "
                        + "contentInset top \(scroll.contentInset.top) bottom \(scroll.contentInset.bottom), "
                        + "safe area top \(scroll.safeAreaInsets.top) bottom \(scroll.safeAreaInsets.bottom)"
                    #expect(abs(below) < 1, "control: the chat is at its bottom: \(below) below; \(geometry)")
                    let jump = HostedAccessibility.labels(in: controller.view).contains("Jump to the newest email")
                    #expect(!jump, "no jump-to-newest button at the bottom; \(geometry)")
                }
            }
        }
    }

    @MainActor
    private static func scrollViews(in view: UIView) -> [UIScrollView] {
        let own: [UIScrollView] = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    @Test("With Chat View off, or AI opted out, the run still teaches in the chat view and its recap goes to the switch step")
    func runWhateverTheSetting() async throws {
        for (chatView, optedOut) in [(false, false), (true, true)] {
            let fixture = try install()
            defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
            try await withSettings(chatView: chatView, optedOut: optedOut) {
                let coordinator = TutorialCoordinator.shared
                #expect(!ChatViewConfig.opensInChat, "control: outside a run, opens go to today's view")
                try await whileRunning(.askAnything) {
                    #expect(ChatViewConfig.opensInChat, "the run's emails open as chats")
                    #expect(coordinator.fieldMove(inPracticeChat: true) == nil, "part 3 has no move in Priya's field")
                    coordinator.chatPromptSent(.flights)
                    coordinator.messageOpened(accountId: DemoSeed.demoAccountId, messageId: DemoSeed.TutorialFixture.jordanFlights)
                    coordinator.showMoreToAsk()
                    coordinator.showRecap()
                    #expect(coordinator.step == .chatViewSwitch, "every run ends at the switch step")
                }
                #expect(!ChatViewConfig.opensInChat, "after the run, opens follow the app's own setting again")
            }
        }
    }
}

// MARK: - The practice reply's edit, then Discard

/// The bug this guards (a release blocker): in the chat view's Part 2 the user taps the AI
/// Suggestion, asks "Make it shorter" on the compose card, then discards the card. The edit was
/// stored without a text version, so the chat had no AI Suggestion left while its card still said
/// "Tap the AI Suggestion": nothing to tap, and the coach waited forever.
/// THE SYSTEM PROPERTY: on that path the practice chat always has the move its card asks for.
extension TutorialChatViewRunTests {
    @Test("After the practice edit and a discarded card, the practice chat still shows the AI Suggestion its card points at")
    func editThenDiscardLeavesTheSuggestionToTap() async throws {
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        try await withSettings(chatView: true) {
            let coordinator = TutorialCoordinator.shared
            let pool = fixture.0
            try await whileRunning(.reuseReply) {
                #expect(coordinator.step == .replyToPriya)
                func priya() async throws -> MessageHeader {
                    try #require(try await pool.read { db in
                        try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                            && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                    })
                }
                func ghost(_ header: MessageHeader) -> String? {
                    ChatReplyField.shown(newest: header, usersTurn: false, onlyTo: nil, sendingAccountId: nil)?.textMessage
                }
                let opened = try await priya()
                #expect(ghost(opened) != nil, "control: the seeded AI Suggestion shows")

                // "Make it shorter" on the card: the scripted edit reaches compose's own writer, as the
                // card's edit of the visible suggestion does (`applyInlineEdit`, `writeCachedReplyToDB`).
                var edited: ReplyResult?
                await coordinator.runPracticeReplyEdit { edited = $0 }
                let edit = try #require(edited)
                await ComposeView.writeOverCurrent(ReplyResult(body: edit.body, textMessage: edit.textMessage, changeCommand: nil), replyTo: opened, db: pool)
                #expect(coordinator.replyEdited)

                // Discard: the card closes, nothing is sent, and the step is still the reply.
                #expect(coordinator.step == .replyToPriya)
                let after = try await priya()
                #expect(after.cachedReply == TutorialChatScript.shorterReply)
                #expect(ghost(after) != nil, "the edited reply still shows as the AI Suggestion")
                #expect(TutorialCoordinator.chatShowsCard(
                    step: coordinator.step, holdsPracticeEmail: true, holdsSourceEmail: false))
                let card = try #require(TutorialCoachContent.make(
                    step: .replyToPriya, lesson: .reuseReply, host: .chat, flightsAsked: false,
                    replyEdited: coordinator.replyEdited, isSending: false))
                #expect(card.message.contains("Tap the AI Suggestion"))
                #expect(coordinator.fieldMove(inPracticeChat: true) == .tapSuggestion, "the tap the card asks for is the chat's move")
                // The tap reopens the card, where Send sends nothing and turns the page, and then
                // Use Suggestion is admitted, so the run goes on.
                #expect(coordinator.practiceSendIsNoOp)
                coordinator.practiceSendAsIsTapped()
                #expect(coordinator.step == .replyToPriya)
                #expect(coordinator.admits(.useSuggestion, accountId: DemoSeed.demoAccountId,
                                           messageId: DemoSeed.TutorialFixture.priyaOffsite))
            }
        }
    }
}

// MARK: - The reply-is-ready step, on a first run and on a redo

/// Reported from a simulator check: at Part 2's "Your reply is ready" the AI Suggestion did not show
/// in Priya's chat, possibly on a redo of the tutorial. THE SYSTEM PROPERTY: whenever Part 2's card
/// says "Tap the AI Suggestion" in Priya's chat, the chat shows it, on the first run in the app
/// and on every run after one that sent its practice reply and was skipped.
extension TutorialChatViewRunTests {
    @Test("Priya's chat shows the AI Suggestion at Part 2 on the first run, and again on a redo after a run that sent and was skipped")
    func replyIsReadyOnFirstRunAndRedo() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        let fixture = try install()
        defer { InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1) }
        let pool = fixture.0
        try await withSettings(chatView: true) {
            let coordinator = TutorialCoordinator.shared
            let workingBefore = ActiveAgentTracker.shared.workingSessions
            for run in 1...2 {
                try #require(!coordinator.isRunning, "control: no run is live before run \(run)")
                // As the welcome's Start does: Part 1 first, then its Next.
                await coordinator.start(.actOnEmail, hasTabMailSession: false)
                do {
                    try await DemoModeService.shared.completeSetup()
                    coordinator.seedingFinished()
                    #expect(coordinator.step == .archiveReceipt, "control: run \(run) starts at Part 1")
                    coordinator.nextLesson()
                    #expect(coordinator.step == .replyToPriya, "control: run \(run) is at Part 2")
                    let priya = try #require(try await pool.read { db in
                        try MessageHeader.filter(Column("accountId") == DemoSeed.demoAccountId
                            && Column("messageId") == DemoSeed.TutorialFixture.priyaOffsite).fetchOne(db)
                    })
                    try await Self.expectGhostInPriyasChat(priya, run: run, pool: pool)
                    if run == 1 {
                        try await sendPracticeReply(to: priya, pool: pool)
                        try await waitFor(.makeTemplate)
                        // The template request is asked and its Create card waits: the run is
                        // skipped while TabMail works on it.
                        try await Self.askForTheTemplateInPriyasChat(priya)
                    }
                } catch {
                    await coordinator.end()
                    throw error
                }
                // Skip tutorial.
                await coordinator.end()
                let stillWorking = ActiveAgentTracker.shared.workingSessions.subtracting(workingBefore)
                #expect(stillWorking.isEmpty, "run \(run): once the run ends, no chat still shows TabMail working; \(stillWorking)")
            }
        }
    }

    /// In Priya's chat at the template step: opens the panel as the field's drag up does (through
    /// its VoiceOver action), taps the panel's Send and waits for the template's Create card, which
    /// holds the request open until it is answered.
    private static func askForTheTemplateInPriyasChat(_ priya: MessageHeader) async throws {
        try await HostedAccessibility.withAutomation {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            // As the root view gives the demo: the tutorial's chat is scripted, so it counts as a
            // TabMail session and the panel shows its input, not the sign-in bar.
            let demoHasSession = DemoModeStore.shared.isActive && !DemoModeStore.shared.hidesAIContent
            try #require(demoHasSession, "control: the tutorial's demo counts as a TabMail session")
            let controller = UIHostingController(rootView: NavigationStack { ChatThreadView(messageId: priya.id) }
                .environment(NavigationStore())
                .environment(\.hasTabMailSession, demoHasSession))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            @MainActor func labels() -> [String] { HostedAccessibility.labels(in: controller.view) }
            for _ in 0..<80 where !labels().contains(DynamicIslandChat.tutorialDragHintText) {
                try await Task.sleep(for: .milliseconds(100))
            }
            let hint = labels().contains(DynamicIslandChat.tutorialDragHintText)
            try #require(hint, "control: the closed field says to drag up; labels=\(labels().prefix(30))")
            let actions = HostedAccessibility.actionNames(in: controller.view)
            let opened = HostedAccessibility.perform(ChatViewConfig.showChatActionName, in: controller.view)
            try #require(opened, "control: the field's drag up opens the panel; actions=\(actions)")
            let prompt = TutorialCoordinator.ChatPrompt.saveReplyAsTemplate.rawValue
            @MainActor func panelAsks() -> Bool {
                HostedAccessibility.identifiers(in: controller.view).contains("tutorial-chat-send") && labels().contains(prompt)
            }
            for _ in 0..<80 where !panelAsks() {
                try await Task.sleep(for: .milliseconds(100))
            }
            let asks = panelAsks()
            let ids = HostedAccessibility.identifiers(in: controller.view)
            try #require(asks, "control: the panel holds the request and its Send; ids=\(ids)")
            let sent = HostedAccessibility.activate("tutorial-chat-send", in: controller.view)
            try #require(sent, "control: the panel's Send takes the tap; ids=\(ids)")
            @MainActor func cardWaits() -> Bool {
                HostedAccessibility.labels(in: controller.view).contains("Create")
            }
            for _ in 0..<80 where !cardWaits() {
                try await Task.sleep(for: .milliseconds(100))
            }
            let waits = cardWaits()
            let labels = HostedAccessibility.labels(in: controller.view).prefix(30)
            try #require(waits, "control: the template's Create card waits in Priya's chat; labels=\(labels)")
            let working = !ActiveAgentTracker.shared.workingSessions.isEmpty
            try #require(working, "control: TabMail is working on the request")
        }
    }

    /// The practice reply as compose queues it: the scripted edit's reply, linked to Priya's email.
    private func sendPracticeReply(to priya: MessageHeader, pool: DatabasePool) async throws {
        let reply = TutorialChatScript.shorterReply
        TutorialCoordinator.shared.practiceReplyAuthored(reply)
        let draftId = "tutorial-practice-\(UUID().uuidString)"
        try await pool.write { db in
            var draft = Draft(
                id: draftId, accountId: DemoSeed.demoAccountId,
                toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                subject: "Re: Engineering offsite", body: reply, replyToId: nil,
                isForward: false, editHistoryJSON: nil,
                createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970)
            draft.instanceEpoch = "E1"
            try draft.insert(db)
        }
        let account = try #require(try await pool.read { try Account.fetchOne($0, key: DemoSeed.demoAccountId) })
        _ = try await AccountManager.shared.queueSend(
            draft: DraftMessage(to: ["priya@company.com"], subject: "Re: Engineering offsite", body: reply,
                                inReplyTo: priya.rfc822MessageId),
            from: account, replyToHeaderId: priya.id, draftId: draftId, instanceEpoch: "E1", holdsForUndo: false)
    }

    /// Hosts Priya's chat as the inbox opens it and expects the coach card and the AI Suggestion; on a
    /// miss, says what the chat and the database held.
    private static func expectGhostInPriyasChat(_ priya: MessageHeader, run: Int, pool: DatabasePool) async throws {
        try await HostedAccessibility.withAutomation {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: NavigationStack { ChatThreadView(messageId: priya.id) }
                .environment(NavigationStore()))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            @MainActor func shows(_ id: String) -> Bool {
                HostedAccessibility.identifiers(in: controller.view).contains(id)
            }
            for _ in 0..<80 where !(shows("tutorial-coach") && shows(ChatSuggestionBubble.bubbleId)) {
                try await Task.sleep(for: .milliseconds(100))
            }
            let coach = shows("tutorial-coach")
            let ghost = shows(ChatSuggestionBubble.bubbleId)
            var facts = ""
            if !(coach && ghost) {
                let held = try await pool.read { db -> String in
                    let header = try MessageHeader.fetchOne(db, key: priya.id)
                    let outbox = try OutboxMessage.filter(Column("accountId") == DemoSeed.demoAccountId).fetchCount(db)
                    let sent = try String.fetchAll(db, sql: "SELECT messageId FROM messageHeader WHERE folderId = ?",
                                                   arguments: ["\(DemoSeed.demoAccountId):SENT"])
                    return "suggestion=\(String(describing: header?.suggestion)) outbox=\(outbox) sent=\(sent)"
                }
                facts = "\(held); ids=\(HostedAccessibility.identifiers(in: controller.view)); "
                    + "labels=\(HostedAccessibility.labels(in: controller.view).prefix(30))"
            }
            #expect(coach, "run \(run): the coach card shows in Priya's chat; \(facts)")
            #expect(ghost, "run \(run): the AI Suggestion shows in Priya's chat; \(facts)")
        }
    }
}

extension TutorialChatViewContentTests {
    /// Every state Part 2 can be in, in Priya's chat: the card shown there asks for a move the
    /// chat offers. With the reply edited or not, that move is the tap on the AI Suggestion, and
    /// the edited reply the tap needs carries the text version the AI Suggestion shows.
    @Test("In Priya's chat every Part 2 card asks for a move the chat offers")
    @MainActor
    func practiceChatCardsHaveTheirMove() throws {
        for replyEdited in [false, true] {
            let card = try #require(TutorialCoachContent.make(
                step: .replyToPriya, lesson: .reuseReply, host: .chat, flightsAsked: false,
                replyEdited: replyEdited, isSending: false))
            #expect(card.message.contains("Tap the AI Suggestion"), "replyEdited=\(replyEdited)")
            #expect(TutorialCoordinator.fieldMove(for: .replyToPriya, inPracticeChat: true)
                    == .tapSuggestion, "replyEdited=\(replyEdited)")
        }
        // The card while sending asks for nothing.
        let sending = try #require(TutorialCoachContent.make(
            step: .replyToPriya, lesson: .reuseReply, host: .chat, flightsAsked: false,
            replyEdited: true, isSending: true))
        #expect(sending.showsProgress && sending.buttons.isEmpty)
        // The scripted edit is a whole compose result: an email and its text version.
        let edit = TutorialChatScript.editedReply
        #expect(!edit.body.isEmpty)
        #expect(!(edit.textMessage ?? "").isEmpty)
        let header = MessageHeader(
            messageId: "1", subject: "Offsite", from: "Priya", fromAddress: "priya@company.com",
            to: "me@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX", accountId: "acc1",
            folderPath: "INBOX", isInInbox: true)
        var edited = header
        edited.cachedReply = edit.body
        edited.replyTextMessage = edit.textMessage
        #expect(ChatReplyField.shown(newest: edited, usersTurn: false, onlyTo: nil, sendingAccountId: nil)?.textMessage != nil)
    }
}

// MARK: - The views' wiring

@Suite("Tutorial in the chat view — the views' wiring")
@MainActor
struct TutorialChatViewWiringTests {
    /// The source with whitespace collapsed, so a move or a re-indent changes nothing checked.
    private static func source(_ path: String) throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("The ghost's tap opens compose in its step only; the field sends nothing and its drag up opens the panel, whose Send takes the request to the scripted agent")
    func fieldAndPanelWiring() throws {
        let field = try Self.source("TabMail/Views/Inbox/DynamicIslandChat+ReplyField.swift")
        #expect(Self.count("TutorialChatInputBar( prompt: nil, isWorking: isWorking, dragHint: Self.tutorialDragHint(field), showChat: isExpanded ? nil : field.showChat, send: {})", in: field) == 1,
                "in the tutorial the field sends nothing; its hint offers the drag's VoiceOver action")
        #expect(Self.count("sendAgentChat(", in: field) == 0, "no field path into the agent")
        let pill = try Self.source("TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        #expect(Self.count("if let status = script?.workingStatus { enqueueStatus(status) }", in: pill) == 1, "Saving template shows while it works")
        #expect(Self.count("if isInboxChat && TutorialCoordinator.shared.highlightsChatClose {", in: pill) == 1,
                "only the inbox chat rings its close; Priya's panel holds its own card")
        #expect(Self.count("if TutorialCoordinator.shared.isRunning, let cardAction = replyField?.tutorialPanelCard {", in: pill) == 1)
        #expect(Self.count("TutorialCoachView(host: .chatPanel, onAction: cardAction)", in: pill) == 1, "the open panel shows the step's card")
        // At the panel's top, under the email card: never over the conversation or the Create card's buttons.
        let emailCard = try #require(pill.range(of: ".accessibilityIdentifier(\"chatEmailCard\")"))
        let panelCard = try #require(pill.range(of: "TutorialCoachView(host: .chatPanel, onAction: cardAction)"))
        let conversation = try #require(pill.range(of: "chatMessagesView .transition(.opacity)"))
        #expect(emailCard.lowerBound < panelCard.lowerBound && panelCard.lowerBound < conversation.lowerBound,
                "the panel's card sits between the email card and the conversation")
        #expect(Self.count("if replyField?.tutorialPanelCard != nil { return TutorialCoordinator.shared.panelPrompt(inPracticeChat: true) }", in: pill) == 1,
                "the panel of Priya's chat holds the step's request")
        #expect(Self.count("TutorialCoordinator.shared.chatPromptSent(prompt) sendAgentChat(prompt.rawValue, script: prompt)", in: pill) == 1)
        let chat = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(Self.count("TutorialCoordinator.shared.fieldMove(inPracticeChat: holdsTutorialEmail(thread).practice)", in: chat) == 1)
        #expect(Self.count("let opensPanel = !chatExpanded && (!TutorialCoordinator.shared.isRunning || move == .dragUp)", in: chat) == 1,
                "in the tutorial the field opens the panel only at the step that asks for it")
        #expect(Self.count("showChat: opensPanel ? {", in: chat) == 1)
        #expect(Self.count(".gesture(ChatFieldPan(isEnabled: opensPanel,", in: chat) == 1)
        #expect(Self.count("tutorialPanelCard: tutorialPanelCard(thread),", in: chat) == 1)
        #expect(Self.count("guard action == .nextLesson else { return } withAnimation(Self.pillSpring) { chatExpanded = false } dismiss()", in: chat) == 1,
                "the card's Next closes the panel and the chat")
        #expect(Self.count("ChatSuggestionBubble(text: text, pulses: move == .tapSuggestion, alternative: alternativeLink(shown: shown, on: newest)) { if let shown { openSuggestion(shown, on: newest, tutorialMove: move) } }", in: chat) == 1)
        #expect(Self.count("if TutorialCoordinator.shared.isRunning, tutorialMove != .tapSuggestion { _ = TutorialCoordinator.shared.admits(.other) return }", in: chat) == 1,
                "in the tutorial only the step that asks for it opens the card")
        #expect(Self.count("TutorialCoordinator.shared.messageOpened(accountId: opened.accountId, messageId: opened.messageId)", in: chat) == 1,
                "the chat opened at Jordan's email completes part 3")
    }

    @Test("After the edit, compose's first Send on the practice reply sends nothing and turns the page; then Use Suggestion, then Send")
    func composeSendAsIsWiring() throws {
        let compose = try Self.source("TabMail/Views/Compose/ComposeView.swift")
        let trySend = try #require(compose.range(of: "private func trySend() {"))
        let accepting = try #require(compose.range(of: "case .sendAcceptingSuggestion:", range: trySend.upperBound..<compose.endIndex))
        let noOp = "if isTutorialPracticeReply && TutorialCoordinator.shared.practiceSendIsNoOp { TutorialCoordinator.shared.practiceSendAsIsTapped() return }"
        #expect(Self.count(noOp, in: compose) == 1, "the practice tap only turns the page: nothing is sent, no undo window")
        let tap = try #require(compose.range(of: noOp))
        let gate = try #require(compose.range(
            of: ".useSuggestion, accountId: replyTo?.accountId, messageId: replyTo?.messageId) else { return } acceptVisibleSuggestionIfOffered() startSend()"))
        let typed = try #require(compose.range(of: "case .sendAsTyped:", range: accepting.upperBound..<compose.endIndex))
        #expect(accepting.lowerBound < tap.lowerBound && tap.lowerBound < gate.lowerBound && gate.lowerBound < typed.lowerBound,
                "in Send with the suggestion shown: the practice tap first, then the Use Suggestion gate and the send")
        // The rings and the card follow the stage.
        #expect(Self.count("if isTutorialPracticeReply && (!showingSuggestion || TutorialCoordinator.shared.practiceSendIsNoOp) {", in: compose) == 1,
                "Send rings at the practice tap and at the real Send")
        #expect(Self.count("if isTutorialPracticeReply && TutorialCoordinator.shared.replyEdited && TutorialCoordinator.shared.sendAsIsTapped {", in: compose) == 1,
                "Use Suggestion rings after the practice tap")
        #expect(Self.count(".id([TutorialCoordinator.shared.replyEdited, TutorialCoordinator.shared.sendAsIsTapped])", in: compose) == 1,
                "a new card per stage")
        let card = try Self.source("TabMail/Views/Tutorial/TutorialCoachCard.swift")
        #expect(Self.count("replyEdited: tutorial.replyEdited, sendAsIsTapped: tutorial.sendAsIsTapped,", in: card) == 1)
    }

    @Test("The switch step's sheet, the Reply tag and the reference's highlight are wired")
    func screenWiring() throws {
        let navigation = try Self.source("TabMail/Views/MailNavigationView.swift")
        #expect(Self.count(".sheet(isPresented: Binding( get: { TutorialCoordinator.shared.highlightsChatViewSwitch }, set: { _ in })) {", in: navigation) == 1)
        #expect(Self.count("TutorialChatViewSwitchSheet()", in: navigation) == 1)
        #expect(Self.count("MessageDetailResolvedContent(messageId: messageId, opensWithSkeletonDwell: true, highlightsMessage: true)", in: navigation) == 1,
                "an email opened from a reference highlights its text")
        let hosts = try Self.source("TabMail/Views/Tutorial/TutorialHostModifiers.swift")
        #expect(Self.count("ChatViewToggleRow() .overlay {", in: hosts) == 1, "the sheet's switch is Settings' own")
        #expect(Self.count(".interactiveDismissDisabled()", in: hosts) == 1)
        let settings = try Self.source("TabMail/Views/Settings/TabMailSettingsView.swift")
        #expect(Self.count("ChatViewToggleRow()", in: settings) == 1)

        // In the chat view the Reply tag opens the chat, before today's compose.
        let inbox = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        let tagged = try #require(inbox.range(of: "private func executeTaggedAction("))
        let reply = try #require(inbox.range(of: "case .reply:", range: tagged.upperBound..<inbox.endIndex))
        let opens = try #require(inbox.range(of: "ChatOpenPreparation.shared.open(id) { replyStartId = id selectedMessageId = id } break }", range: reply.upperBound..<inbox.endIndex))
        let markRead = try #require(inbox.range(of: "Mark as read", range: reply.upperBound..<inbox.endIndex))
        #expect(opens.lowerBound < markRead.lowerBound)
    }
}
