/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

// INVARIANT: Reply and Forward open the draft saved for their email, also when the email's
// id changed since (ios#1569), and never a draft of another email, one the Outbox holds or
// one that is open in a compose. `FinishTheMoveLocallyGraphTests` runs the real move.

/// `.processGlobalState`: `openInACompose` registers on the shared `DraftSessionRegistry`.
@Suite("A saved reply is found after its email moved", .serialized, .processGlobalState)
struct SavedReplyAfterAMoveTests {

    private static let accountId = "acc-moved"
    private static let otherAccountId = "acc-other"

    private static func header(id: String, folder: String = "Archive", epoch: Int? = nil, rfc: String? = nil) -> MessageHeader {
        var header = MessageHeader(
            messageId: id, subject: "Hello", from: "sender@example.com", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date(), snippet: "", folderId: "\(accountId):\(folder)",
            accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = rfc
        header.observedUidValidity = epoch
        return header
    }

    private static func database(_ provider: AccountProvider = .outlook) throws -> DatabaseQueue {
        let db = try TestDatabase.make()
        _ = try TestDatabase.insertAccount(db, id: accountId, email: "user@example.com", provider: provider)
        _ = try TestDatabase.insertAccount(db, id: otherAccountId, email: "other@example.com", provider: .gmail)
        return db
    }

    /// Saves a draft at `key` whose stored parent is `parent`, as a finished move leaves it.
    private static func save(
        _ db: DatabaseQueue, key: String, parent: MessageHeader, body: String = "saved", isForward: Bool = false,
        from account: String = Self.accountId, epoch: Int?? = nil, age: TimeInterval = 0
    ) throws {
        let time = Date().timeIntervalSince1970 - age
        var draft = Draft(
            id: key, accountId: account, toJSON: "[\"sender@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Re: Hello", body: body, replyToId: parent.id, isForward: isForward, editHistoryJSON: nil,
            createdAt: time, updatedAt: time)
        draft.replyToProviderMessageId = parent.messageId
        draft.replyToUidValidity = epoch ?? parent.observedUidValidity
        let row = draft
        try db.write { db in try row.insert(db) }
    }

    private static func resolve(_ db: DatabaseQueue, _ reply: MessageHeader, isForward: Bool = false) throws -> String {
        try db.read { db in try ComposeDraftKey.resolve(reply: reply, isForward: isForward, db: db) }
    }

    private static func perEmail(_ reply: MessageHeader) -> String { "reply:\(accountId):\(reply.stableId)" }

    @Test("Of several drafts saved before a move this email's newest opens, and the others stay as they were")
    func newestOfSeveral() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        try Self.save(db, key: "reply:\(Self.accountId):graph-a", parent: email, body: "older", age: 60)
        try Self.save(db, key: "reply:\(Self.accountId):graph-b", parent: email, body: "newer")
        try Self.save(db, key: "reply:\(Self.accountId):graph-c", parent: email, body: "oldest", age: 120)
        try Self.save(db, key: "reply:\(Self.accountId):graph-d", parent: Self.header(id: "graph-other"), body: "another email's", age: -60)

        #expect(try Self.resolve(db, email) == "reply:\(Self.accountId):graph-b")
        let bodies = try db.read { db in try Draft.fetchAll(db).map(\.body).sorted() }
        #expect(bodies == ["another email's", "newer", "older", "oldest"])
    }

    @Test("A draft saved under the email's present id opens before an older one")
    func presentKeyFirst() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        try Self.save(db, key: "reply:\(Self.accountId):graph-old", parent: email)
        try Self.save(db, key: Self.perEmail(email), parent: email, age: 60)
        #expect(try Self.resolve(db, email) == Self.perEmail(email))
    }

    @Test("A draft whose sending account was changed is still found")
    func otherSendingAccount() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        let key = "reply:\(Self.accountId):graph-old"
        try Self.save(db, key: key, parent: email, from: Self.otherAccountId)
        #expect(try Self.resolve(db, email) == key)
    }

    @Test("Only a usual reply draft of this email is taken: not another email's, a separate or fresh reply, or a forward")
    func onlyThisEmailsReply() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        let other = Self.header(id: "graph-other")
        try Self.save(db, key: "reply:\(Self.accountId):graph-old", parent: other)
        try Self.save(db, key: "reply-new:\(UUID().uuidString):\(Self.accountId):graph-old", parent: email)
        try Self.save(db, key: "reply+\(UUID().uuidString):\(Self.accountId):graph-old", parent: email)
        try Self.save(db, key: "forward:\(Self.accountId):graph-old", parent: email, isForward: true)
        #expect(try Self.resolve(db, email) == Self.perEmail(email))
        #expect(try Self.resolve(db, email, isForward: true) == "forward:\(Self.accountId):graph-old", "control: the forward is there")
    }

    @Test("A draft the Outbox holds is not opened again")
    func heldByTheOutbox() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        let key = "reply:\(Self.accountId):graph-old"
        try Self.save(db, key: key, parent: email)
        #expect(try Self.resolve(db, email) == key, "control: not held, it opens")
        var send = OutboxMessage(
            accountId: Self.accountId, draft: DraftMessage(to: ["sender@example.com"], subject: "Re: Hello", body: "saved"))
        send.draftId = key
        let held = send
        try db.write { db in try held.insert(db) }
        #expect(try Self.resolve(db, email) == Self.perEmail(email))
    }

    @Test("A draft that is open in a compose now is not opened a second time")
    func openInACompose() throws {
        let db = try Self.database()
        let email = Self.header(id: "graph-new")
        let key = "reply:\(Self.accountId):graph-\(UUID().uuidString)"
        try Self.save(db, key: key, parent: email)
        DraftSessionRegistry.shared.register(key)
        let whileOpen = Result { try Self.resolve(db, email) }
        DraftSessionRegistry.shared.unregister(key)
        #expect(try whileOpen.get() == Self.perEmail(email))
        #expect(try Self.resolve(db, email) == key, "closed again, it opens")
    }

    @Test("On a mail server, the draft of an email without a Message-ID is found at its new number")
    func movedOnAMailServer() throws {
        let db = try Self.database(.imap)
        let email = Self.header(id: "77", epoch: 9)
        let key = "reply:\(Self.accountId):42"
        try Self.save(db, key: key, parent: email)
        #expect(try Self.resolve(db, email) == key)
    }

    /// The draft names the header id, but another email took that number after a reset.
    @Test("On a mail server, another email at the number a draft names doesn't open that draft",
          arguments: ["42", "<first@example.com>"], [Int?.some(7), nil])
    func anotherEmailAtTheNumber(keyTail: String, storedEpoch: Int?) throws {
        let db = try Self.database(.imap)
        let email = Self.header(id: "77", epoch: 9)
        try Self.save(db, key: "reply:\(Self.accountId):\(keyTail)", parent: email, epoch: .some(storedEpoch))
        #expect(try Self.resolve(db, email) == Self.perEmail(email))
    }

    @Test("A draft kept under another email's Message-ID isn't opened, even at the same number and numbering")
    func anotherMessageID() throws {
        let db = try Self.database(.imap)
        let email = Self.header(id: "77", epoch: 9)
        try Self.save(db, key: "reply:\(Self.accountId):<first@example.com>", parent: email)
        #expect(try Self.resolve(db, email) == Self.perEmail(email))
    }
}
