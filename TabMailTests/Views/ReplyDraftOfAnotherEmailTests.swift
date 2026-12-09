/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

// INVARIANT: a reply or forward never opens a saved draft that replies to another email
// (ios#1602). An email without a Message-ID is keyed by its UID, so after a UIDVALIDITY
// reset a different email can take the old email's draft key. When the saved row's stored
// parent is proven to be another email, the compose takes a key of its own and the saved
// row stays as it was, in Drafts. A row that is this email's own (the same address, an
// unknown stored address, or the same email after a move under its Message-ID) keeps
// opening under the email's key.

@Suite("A reply never opens another email's saved draft")
struct ReplyDraftOfAnotherEmailTests {

    private static let accountId = "acc1"

    private static func header(uid: String, epoch: Int?, rfc: String? = nil) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Hello", from: "sender@example.com", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date(), snippet: "", folderId: "\(accountId):INBOX",
            accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc
        header.observedUidValidity = epoch
        return header
    }

    /// A database holding one IMAP account and a saved draft at `reply`'s per-email key,
    /// whose stored parent is `claimUid` under `claimEpoch`.
    private static func seeded(reply: MessageHeader, isForward: Bool, claimUid: String?, claimEpoch: Int?) throws -> (db: DatabaseQueue, perEmail: String) {
        let db = try TestDatabase.make()
        _ = try TestDatabase.insertAccount(db, id: accountId, email: "user@example.com", provider: .imap)
        let perEmail = Draft.draftKey(replyTo: ComposeDraftKey.parentKey(of: reply), isForward: isForward, newId: nil)
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: perEmail, accountId: accountId,
            toJSON: "[\"sender@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Re: Hello", body: "the words written to the first email", replyToId: nil,
            isForward: isForward, editHistoryJSON: nil,
            createdAt: now, updatedAt: now)
        draft.replyToProviderMessageId = claimUid
        draft.replyToUidValidity = claimEpoch
        let row = draft
        try db.write { db in try row.insert(db) }
        return (db, perEmail)
    }

    private static func resolve(_ db: DatabaseQueue, reply: MessageHeader, isForward: Bool) throws -> String {
        try db.read { db in try ComposeDraftKey.resolve(reply: reply, isForward: isForward, db: db) }
    }

    @Test("After a reset puts another email at the UID, Reply and Forward take a key of their own and the old draft stays",
          arguments: [false, true])
    func anotherEmailAtTheUidGetsAKeyOfItsOwn(isForward: Bool) throws {
        let newEmail = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: newEmail, isForward: isForward, claimUid: "42", claimEpoch: 7)

        let key = try Self.resolve(s.db, reply: newEmail, isForward: isForward)

        #expect(key != s.perEmail, "the new email opened the old email's saved draft")
        #expect(key.hasPrefix(isForward ? Draft.freshForwardPrefix : Draft.freshReplyPrefix))
        let parent = Draft.replyKeyParent(draftKey: key, isForward: isForward)
        #expect(parent?.accountId == Self.accountId && parent?.stableId == "42",
                "the key of its own still names the email replied to")
        let saved = try s.db.read { db in try Draft.fetchOne(db, key: s.perEmail) }
        #expect(saved?.body == "the words written to the first email", "the old draft must stay in Drafts as it was")
    }

    @Test("The email's own saved draft still opens under its key")
    func ownDraftReopens() throws {
        let email = Self.header(uid: "42", epoch: 7)
        let s = try Self.seeded(reply: email, isForward: false, claimUid: "42", claimEpoch: 7)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("A draft whose stored epoch is unknown is no proof of another email and keeps the key")
    func unknownStoredEpochKeepsTheKey() throws {
        let email = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: email, isForward: false, claimUid: "42", claimEpoch: nil)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("A draft with no stored parent keeps the key")
    func noStoredParentKeepsTheKey() throws {
        let email = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: email, isForward: false, claimUid: nil, claimEpoch: nil)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("An email keyed by its Message-ID that moved to another UID and epoch still opens its draft")
    func movedEmailWithAMessageIdKeepsItsDraft() throws {
        let moved = Self.header(uid: "55", epoch: 12, rfc: "<moved@example.com>")
        let s = try Self.seeded(reply: moved, isForward: false, claimUid: "42", claimEpoch: 7)
        #expect(try Self.resolve(s.db, reply: moved, isForward: false) == s.perEmail)
    }
}
