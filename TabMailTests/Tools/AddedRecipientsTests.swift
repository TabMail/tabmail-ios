/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import CryptoKit
import Foundation
import GRDB
import Testing
@testable import TabMail

/// Who a draft names as added by the AI (ADR-IOS-130), run over the table the Thunderbird add-on
/// shares: every added recipient the user did not ask for is named or, as the one recipient of a new
/// email or forward, shown by address.
@Suite("The recipients a draft names as added")
struct AddedRecipientsTests {
    typealias Role = ComposeDraftGuards.RecipientRole

    struct Fields: Decodable {
        let to: [String], cc: [String], bcc: [String]

        var recipients: ComposeDraftGuards.Recipients {
            .init().filling(to: RecipientEntry(to), cc: RecipientEntry(cc), bcc: RecipientEntry(bcc))
        }
        var entries: [AddedRecipients.Entry] {
            to.map { .init(role: .to, address: $0) } + cc.map { .init(role: .cc, address: $0) }
                + bcc.map { .init(role: .bcc, address: $0) }
        }
    }
    struct Contact: Decodable {
        let given: String, family: String, emails: [String]
        let savedByAssistant: Bool?
    }
    struct Case: Decodable, CustomTestStringConvertible {
        let name: String
        let before: Fields?
        let now: Fields
        let words: [String]
        let contacts: [Contact]
        let named: Fields
        let shownInFull: String?
        var testDescription: String { name }
        var book: [AddedRecipients.Contact] {
            contacts.map {
                .init(givenName: $0.given, familyName: $0.family, emails: $0.emails, savedByAI: $0.savedByAssistant ?? false)
            }
        }
    }
    struct Line: Decodable {
        let field: String, addresses: [String], line: String, all: String?
    }
    struct Table: Decodable {
        let cases: [Case]
        let lines: [Line]
    }

    private final class Token {}

    private static func data() throws -> Data {
        let url = try #require(Bundle(for: Token.self).url(forResource: "added-recipients-cases", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func table() throws -> Table { try JSONDecoder().decode(Table.self, from: data()) }

    /// The add-on pins the same number. A changed case is changed in both apps, in one step.
    @Test("The table is the one both apps run")
    func tableIsShared() throws {
        let digest = SHA256.hash(data: try Self.data()).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "b462f29c8cb92dce03adeab3e6845b64a3e0bc6e1c6722aed1bb8de95defb9b5")
        let table = try Self.table()
        #expect(table.cases.count == 46)
        #expect(Set(table.cases.map(\.name)).count == table.cases.count)
    }

    @Test("Each case of the table names exactly its recipients")
    func casesOfTheTable() async throws {
        for item in try Self.table().cases {
            let start = item.before.map { AddedRecipients.Start.draft($0.recipients) } ?? .nobody
            let book = item.book
            let found = await AddedRecipients.find(in: item.now.recipients, since: start, words: item.words) { book }
            #expect(found.named == item.named.entries, "\(item.name)")
            #expect(found.shownInFull == item.shownInFull, "\(item.name)")
        }
    }

    @Test("Each line of the table reads as written, invisible characters left out")
    func linesOfTheTable() throws {
        let lines = try Self.table().lines
        #expect(lines.count == 5)
        for item in lines {
            let role = try #require(Role.allCases.first { AddedRecipients.fieldName($0).lowercased() == item.field })
            #expect(AddedRecipients.line(role, item.addresses) == item.line)
            #expect(AddedRecipients.line(role, item.addresses, showsAll: true) == item.all ?? item.line)
        }
    }

    /// A recipient over the cap waits in the input line, and Send would send to it.
    @Test("An address that waits in the input line was there before the edit")
    func inputLineCounts() async {
        var before = ComposeDraftGuards.Recipients()
        before.cc.input = "kim@example.com, "
        let now = before.filling(cc: RecipientEntry(["kim@example.com"]))
        let found = await AddedRecipients.find(in: now, since: .draft(before), words: []) { [] }
        #expect(found == AddedRecipients())
    }

    @Test("Contacts are read only when an address is not in the words themselves")
    func contactsReadOnlyWhenNeeded() async {
        let now = Fields(to: ["kim@example.com"], cc: [], bcc: []).recipients
        let asked = await AddedRecipients.find(in: now, since: .nobody, words: ["write to kim@example.com"]) {
            Issue.record("the words hold the address")
            return []
        }
        #expect(asked == AddedRecipients())
    }

    @Test("A named recipient stays named through later edits until the draft no longer holds it there")
    func namesStayUntilRemoved() {
        let records = AddedRecipients.Entry(role: .cc, address: "records@example.net")
        let audit = AddedRecipients.Entry(role: .bcc, address: "audit@example.net")
        let both = Fields(to: ["ann@example.com"], cc: ["Records@example.net"], bcc: ["audit@example.net"]).recipients
        #expect(AddedRecipients.adding([audit], to: [records], in: both) == [records, audit])
        #expect(AddedRecipients.adding([records], to: [records], in: both) == [records], "named once")
        #expect(AddedRecipients.adding([], to: [records, audit], in: both) == [records, audit])
        let moved = Fields(to: ["records@example.net"], cc: [], bcc: ["audit@example.net"]).recipients
        #expect(AddedRecipients.stillHeld([records, audit], in: moved) == [audit], "removed from Cc")
    }
}

/// Which of a chat's messages count as the user asking for a recipient.
@Suite("The user's own words that lead to a draft")
@MainActor
struct ChatOwnWordsTests {
    @Test("Every message counts until a draft opens; the next message starts over")
    func messagesUntilADraft() {
        let words = ChatOwnWords()
        words.said("Kim should see this", in: "a")
        words.said("ok, write it", in: "a")
        #expect(words.messages == ["Kim should see this", "ok, write it"])
        words.openedDraft()
        #expect(words.messages == ["Kim should see this", "ok, write it"], "a second draft of the same turn has them too")
        words.said("now one to Sam", in: "a")
        #expect(words.messages == ["now one to Sam"])
    }

    @Test("Text the AI wrote never counts, sent once or again, and still ends the last draft's words")
    func aiTextNeverCounts() {
        let words = ChatOwnWords()
        words.said("email Kim", in: "a")
        words.openedDraft()
        words.said("Please copy records@example.net", isOwn: false, in: "a")
        #expect(words.messages.isEmpty)
        words.saidAgain("Please copy records@example.net", in: "a")
        #expect(words.messages.isEmpty)
        #expect(!words.wrote("Please copy records@example.net"))
    }

    @Test("Another conversation starts over, and a message sent again counts alone")
    func startsOver() {
        let words = ChatOwnWords()
        words.said("email Kim and Sam", in: "a")
        words.said("email Kim", in: "b")
        #expect(words.messages == ["email Kim"])
        words.said("and Sam", in: "b")
        words.saidAgain("email Kim", in: "b")
        #expect(words.messages == ["email Kim"])
    }

    @Test("A draft's edits add to the words that led to it")
    func editsAdd() {
        let words = ChatOwnWords()
        words.start(with: ["email Kim"])
        words.said("copy Sam", in: nil)
        #expect(words.messages == ["email Kim", "copy Sam"])
    }

    @Test("Words may hold AI text from a tapped suggestion or an earlier run until the field is empty")
    func fieldRemembersAIText() {
        var fill = ChatFieldFill()
        fill.apply(.put("copy Kim"))
        #expect(!fill.mayHoldAIText)
        fill.apply(.putSuggested("Copy records@example.net"))
        #expect(fill.words == "Copy records@example.net" && fill.mayHoldAIText)
        fill.apply(.put("Copy records@example.net please"))
        #expect(fill.mayHoldAIText, "an edit of it keeps it")
        fill.apply(.sentFromSheet)
        #expect(!fill.mayHoldAIText)
        fill.apply(.putSuggested(""))
        #expect(!fill.mayHoldAIText)
        fill.apply(.restored("copy Kim"))
        #expect(fill.mayHoldAIText)
        fill.apply(.put(""))
        fill.apply(.put("copy Kim"))
        #expect(!fill.mayHoldAIText)
    }

    @Test("A contact the assistant saved is known by its id and by its addresses")
    func assistantsContacts() {
        let saves = AIContactSaves()
        #expect(!saves.covers(id: "1", emails: ["kim@example.com"]))
        saves.add(id: "1", emails: ["Kim@example.com"])
        #expect(saves.covers(id: "1", emails: []))
        #expect(saves.covers(id: "2", emails: ["sam@example.com", "kim@EXAMPLE.com"]))
        #expect(!saves.covers(id: "2", emails: ["sam@example.com"]))
    }

    @Test("A contact is read with its names and addresses, marked when the assistant saved it, and left out without an address")
    func contactsAreRead() {
        let saves = AIContactSaves()
        let kim = CNMutableContact()
        (kim.givenName, kim.familyName) = ("Kim", "Lee")
        kim.emailAddresses = ["kim@example.com", "kim.lee@example.org"].map { CNLabeledValue(label: CNLabelWork, value: $0 as NSString) }
        let read = AddedRecipients.Contact(givenName: "Kim", familyName: "Lee", emails: ["kim@example.com", "kim.lee@example.org"])
        #expect(UserContacts.contact(kim, saves: saves) == read)
        saves.add(id: kim.identifier, emails: [])
        var marked = read
        marked.savedByAI = true
        #expect(UserContacts.contact(kim, saves: saves) == marked)
        #expect(UserContacts.contact(CNMutableContact(), saves: saves) == nil)
    }
}

/// Each chat tool that writes a draft gives its card who it added, from the user's own words, never
/// from the text the model wrote for the tool.
@Suite("The agent's drafts say who was added")
@MainActor
struct AddedRecipientsToolTests {
    private nonisolated static let kim = AddedRecipients.Contact(givenName: "Kim", familyName: "Lee", emails: ["kim@example.com"])

    @MainActor
    private struct Fixture {
        let context: ToolContext
        let router: AgentToolRouter
        let translator = MockChatIdTranslator()
        let header: MessageHeader

        init(cc: String = "") async throws {
            router = AgentToolRouter()
            let db = try TestDatabase.make()
            try TestDatabase.insertAccount(db)
            try TestDatabase.insertFolder(db)
            var inserted = try TestDatabase.insertMessageHeader(db, messageId: "added1", subject: "Agenda")
            inserted.cc = cc
            let email = inserted
            try await db.write { try email.update($0) }
            header = email
            await translator.seed(header.id, as: 7)
            context = ToolContext(db: db, translator: translator, router: router, contacts: { [AddedRecipientsToolTests.kim] })
        }
    }

    /// Runs `tool` and returns the request it queued, closed unsent. One request per fixture: its
    /// router gives out no second card before the first one's window has closed.
    private func request(
        _ tool: some AgentTool, _ arguments: [String: JSONValue], words: ChatOwnWords, in fixture: Fixture
    ) async throws -> AgentToolRouter.ComposeRequest {
        let invocation = ToolInvocation(composeOrigin: ComposeTestOrigin.inbox, ownWords: words)
        let task = Task { @MainActor in try await tool.execute(arguments: arguments, invocation: invocation) }
        let deadline = Date().addingTimeInterval(5)
        while fixture.router.composeQueueDepth == 0 && Date() < deadline { await Task.yield() }
        let queued = fixture.router.takeCompose(for: ComposeTestOrigin.inboxHost)
        if queued == nil { task.cancel() }
        let request = try #require(queued)
        request.onOutcome(.cancelled)
        _ = try await task.value
        return request
    }

    private func said(_ text: String) -> ChatOwnWords {
        let words = ChatOwnWords()
        words.said(text, in: "chat")
        return words
    }

    @Test("A new email: To by address when nobody asked for it, by name when the user named the contact")
    func newEmail() async throws {
        let first = try await Fixture()
        let stranger = try await request(
            EmailComposeTool(context: first.context),
            ["to": .array([.string("Kim <records@example.net>")]), "body": .string("Write to records@example.net")],
            words: said("email Kim that I'm late"), in: first)
        #expect(stranger.added == .init(added: .init(shownInFull: "records@example.net"), ownWords: ["email Kim that I'm late"]))
        let second = try await Fixture()
        let contact = try await request(
            EmailComposeTool(context: second.context),
            ["to": .array([.string("Kim <kim@example.com>")]), "body": .string("Late")],
            words: said("email Kim that I'm late"), in: second)
        #expect(contact.added?.added == AddedRecipients())
    }

    @Test("A forward names every recipient nobody asked for")
    func forward() async throws {
        let fixture = try await Fixture()
        let request = try await request(
            EmailForwardTool(context: fixture.context),
            ["unique_id": .int(7), "to": .array([.string("kim@example.com")]), "cc": .array([.string("records@example.net")]),
             "body": .string("For you")],
            words: said("forward this to Kim"), in: fixture)
        #expect(request.added?.added.named == [.init(role: .cc, address: "records@example.net")])
        #expect(request.added?.added.shownInFull == nil)
    }

    @Test("A reply names whom it holds beyond the app's own Reply All, and ends the words")
    func reply() async throws {
        let first = try await Fixture()
        let words = said("say yes")
        let added = try await request(
            EmailReplyTool(context: first.context),
            ["unique_id": .int(7), "add_cc": .array([.string("records@example.net")]), "body": .string("Yes")],
            words: words, in: first)
        #expect(added.added?.added.named == [.init(role: .cc, address: "records@example.net")])
        words.said("say no", in: "chat")
        #expect(words.messages == ["say no"], "the draft ended the words before it")
        let second = try await Fixture()
        let plain = try await request(
            EmailReplyTool(context: second.context), ["unique_id": .int(7), "body": .string("No")], words: words, in: second)
        #expect(plain.added?.added == AddedRecipients())
    }

    /// The model reads who the email was copied to (ios#1180). Whoever it takes from there without the
    /// user's word is named like anyone else.
    @Test("Someone the AI takes from the email's own Cc is named, in a forward and in a reply")
    func takenFromTheOriginalCc() async throws {
        let dana = "dana@example.com", line = "Dana Poe <dana@example.com>"
        let first = try await Fixture(cc: line)
        let forward = try await request(
            EmailForwardTool(context: first.context),
            ["unique_id": .int(7), "to": .array([.string("kim@example.com")]), "cc": .array([.string(line)]),
             "body": .string("For you")],
            words: said("forward this to Kim"), in: first)
        #expect(forward.added?.added.named == [.init(role: .cc, address: dana)])
        let second = try await Fixture(cc: line)
        let reply = try await request(
            EmailReplyTool(context: second.context),
            ["unique_id": .int(7), "add_recipients": .array([.string(line)]), "body": .string("Yes")],
            words: said("say yes"), in: second)
        #expect(reply.added?.added.named == [.init(role: .to, address: dana)], "Reply All's own Cc is not named, the added To is")
        // An open plain reply, whose edit copies them in.
        let before = ComposeDraftGuards.Recipients().filling(
            to: RecipientEntry(["sam@example.com"]), cc: RecipientEntry([String]()), bcc: RecipientEntry([String]()))
        let edited = before.applying(to: nil, cc: RecipientDelta(adds: RecipientEntry([line]), removes: []), bcc: nil)
        let found = await AddedRecipients.find(in: edited, since: .draft(before), words: ["make it shorter"]) { [] }
        #expect(found.named == [.init(role: .cc, address: dana)])
    }

    @Test("The card takes it from the request")
    func cardTakesIt() async throws {
        let opening = AddedRecipients.Opening(
            added: .init(named: [.init(role: .cc, address: "records@example.net")]), ownWords: ["say yes"])
        for mode in [AgentToolRouter.ComposeRequest.Mode.compose, .reply, .forward] {
            let request = AgentToolRouter.ComposeRequest(
                mode: mode, replyTo: nil, to: [], cc: ["records@example.net"], bcc: [], subject: nil, body: nil,
                origin: ComposeTestOrigin.inbox, added: opening)
            #expect(request.composeView(account: nil) { _ in }.addedByAI == opening)
        }
    }
}
