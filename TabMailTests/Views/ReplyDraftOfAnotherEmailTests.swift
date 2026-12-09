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
// parent is proven to be another email (another UID or epoch, or, for a UID, another
// folder), the compose takes a key of its own and the saved row stays as it was, in Drafts.
// A row that is this email's own (the same address, an unknown stored address or epoch, the
// same email after a move under its Message-ID, or a Gmail message under another label) keeps
// opening under the email's key.

@Suite("A reply never opens another email's saved draft")
struct ReplyDraftOfAnotherEmailTests {

    private static let accountId = "acc1"

    private static func header(uid: String, epoch: Int?, rfc: String? = nil, folder: String = "INBOX") -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Hello", from: "sender@example.com", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date(), snippet: "", folderId: "\(accountId):\(folder)",
            accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = rfc
        header.observedUidValidity = epoch
        return header
    }

    /// A database holding one account of `provider` and a saved draft at `reply`'s per-email
    /// key, whose stored parent is the header `claimHeaderId` at `claimUid` under `claimEpoch`
    /// (the three are written together, as every production writer does).
    private static func seeded(reply: MessageHeader, isForward: Bool, claimHeaderId: String?, claimUid: String?, claimEpoch: Int?,
                               provider: AccountProvider = .imap) throws -> (db: DatabaseQueue, perEmail: String) {
        let db = try TestDatabase.make()
        _ = try TestDatabase.insertAccount(db, id: accountId, email: "user@example.com", provider: provider)
        let perEmail = Draft.draftKey(replyTo: ComposeDraftKey.parentKey(of: reply), isForward: isForward, newId: nil)
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: perEmail, accountId: accountId,
            toJSON: "[\"sender@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Re: Hello", body: "the words written to the first email", replyToId: claimHeaderId,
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
        let s = try Self.seeded(reply: newEmail, isForward: isForward, claimHeaderId: newEmail.id, claimUid: "42", claimEpoch: 7)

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
        let s = try Self.seeded(reply: email, isForward: false, claimHeaderId: email.id, claimUid: "42", claimEpoch: 7)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("A draft whose stored epoch is unknown is no proof of another email and keeps the key")
    func unknownStoredEpochKeepsTheKey() throws {
        let email = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: email, isForward: false, claimHeaderId: email.id, claimUid: "42", claimEpoch: nil)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("A draft with no stored parent keeps the key")
    func noStoredParentKeepsTheKey() throws {
        let email = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: email, isForward: false, claimHeaderId: nil, claimUid: nil, claimEpoch: nil)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("An email keyed by its Message-ID that moved to another UID and epoch still opens its draft")
    func movedEmailWithAMessageIdKeepsItsDraft() throws {
        let moved = Self.header(uid: "55", epoch: 12, rfc: "<moved@example.com>", folder: "Archive")
        let before = Self.header(uid: "42", epoch: 7, rfc: "<moved@example.com>")
        let s = try Self.seeded(reply: moved, isForward: false, claimHeaderId: before.id, claimUid: "42", claimEpoch: 7)
        #expect(try Self.resolve(s.db, reply: moved, isForward: false) == s.perEmail)
    }

    @Test("Another email at the same UID and epoch in another folder takes a key of its own",
          arguments: [false, true])
    func sameUidAndEpochInAnotherFolderGetsAKeyOfItsOwn(isForward: Bool) throws {
        let inInbox = Self.header(uid: "42", epoch: 7)
        let inArchive = Self.header(uid: "42", epoch: 7, folder: "Archive")
        let s = try Self.seeded(reply: inArchive, isForward: isForward, claimHeaderId: inInbox.id, claimUid: "42", claimEpoch: 7)

        let key = try Self.resolve(s.db, reply: inArchive, isForward: isForward)

        #expect(key != s.perEmail, "an email in another folder opened the INBOX email's saved draft")
        #expect(key.hasPrefix(isForward ? Draft.freshForwardPrefix : Draft.freshReplyPrefix))
    }

    /// The folder rule does not lean on the stamp: where an epoch or the stored address is
    /// unknown the verdict is `.unverifiable`, and the other folder alone is the proof.
    @Test("Another email at the same UID in another folder takes a key of its own when an epoch or the stored address is unknown",
          arguments: [(Int?.none, Int?.some(7), String?.some("42")),
                      (Int?.some(7), Int?.none, String?.some("42")),
                      (Int?.none, Int?.none, String?.none)])
    func sameUidInAnotherFolderWithAnUnknownStampGetsAKeyOfItsOwn(replyEpoch: Int?, claimEpoch: Int?, claimUid: String?) throws {
        let inInbox = Self.header(uid: "42", epoch: 7)
        let inArchive = Self.header(uid: "42", epoch: replyEpoch, folder: "Archive")
        let s = try Self.seeded(reply: inArchive, isForward: false, claimHeaderId: inInbox.id, claimUid: claimUid, claimEpoch: claimEpoch)

        let key = try Self.resolve(s.db, reply: inArchive, isForward: false)

        #expect(key != s.perEmail, "an email in another folder opened the INBOX email's saved draft")
        #expect(key.hasPrefix(Draft.freshReplyPrefix))
    }

    @Test("A draft whose email moved to another UID (re-keyed by the move) is not opened by the email now at its old UID")
    func reKeyedDraftIsNotOpenedByTheEmailAtItsOldUid() throws {
        // The first email moved INBOX/42 -> Archive/77; the move re-keyed its draft's parent
        // claim and left the draft at `reply:acc1:42`. Another email now sits at Archive/42.
        let other = Self.header(uid: "42", epoch: 9, folder: "Archive")
        let moved = Self.header(uid: "77", epoch: 9, folder: "Archive")
        let s = try Self.seeded(reply: other, isForward: false, claimHeaderId: moved.id, claimUid: "77", claimEpoch: 9)

        let key = try Self.resolve(s.db, reply: other, isForward: false)

        #expect(key != s.perEmail, "the email at the old UID opened the moved email's saved draft")
    }

    @Test("A provider-id mismatch alone, at the same header id, takes a key of its own")
    func providerIdMismatchAloneGetsAKeyOfItsOwn() throws {
        // A pair no production writer leaves (the header id names this email, the stamp
        // another UID), written to isolate the verdict's provider-id check from the folder rule.
        let email = Self.header(uid: "42", epoch: 9)
        let s = try Self.seeded(reply: email, isForward: false, claimHeaderId: email.id, claimUid: "77", claimEpoch: 9)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) != s.perEmail)
    }

    @Test("An email whose own epoch is unknown is no proof of another email and keeps the key")
    func unknownEmailEpochKeepsTheKey() throws {
        let email = Self.header(uid: "42", epoch: nil)
        let s = try Self.seeded(reply: email, isForward: false, claimHeaderId: email.id, claimUid: "42", claimEpoch: 7)
        #expect(try Self.resolve(s.db, reply: email, isForward: false) == s.perEmail)
    }

    @Test("A Gmail message reached under another label keeps its draft")
    func gmailMessageUnderAnotherLabelKeepsItsDraft() throws {
        let underInbox = Self.header(uid: "18c2f0a1b2c3d4e5", epoch: nil)
        let underLabel = Self.header(uid: "18c2f0a1b2c3d4e5", epoch: nil, folder: "Label_7")
        let s = try Self.seeded(reply: underLabel, isForward: false, claimHeaderId: underInbox.id,
                                claimUid: "18c2f0a1b2c3d4e5", claimEpoch: nil, provider: .gmail)
        #expect(try Self.resolve(s.db, reply: underLabel, isForward: false) == s.perEmail)
    }
}
