/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// A stored AI text keeps each hidden value as its token, and the row keeps the entries for exactly the tokens its AI
/// texts hold: the request's entries joined to the row's own, cut to the ids standing in the texts after the write.
@Suite("Stored AI text: each row keeps the entries for the tokens it holds")
struct StoredPrivacyValuesTests {
    private let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    private let link = PrivacyValue(kind: "LINK", id: "w9e3tu6p1z", value: "https://example.com/s/Hq72Lm?t=4kT9")
    private let spare = PrivacyValue(kind: "CODE", id: "p4n8v2r6xa", value: "771204")

    private func entry(_ db: DatabaseQueue, _ messageId: String) throws -> MessageAICache? {
        let key = MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: messageId)
        return try db.read { try MessageAICache.filter(Column("key") == key).fetchOne($0) }
    }

    private func write(_ db: DatabaseQueue, blurb: String? = nil, reply: ReplyResult? = nil, actionTag: ActionTag? = nil,
                       values: [PrivacyValue] = []) throws {
        try db.write {
            try MessageAICache.writeThrough(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: "m@example.com",
                                            summaryBlurb: blurb, actionTag: actionTag, reply: reply,
                                            values: PrivacyValues(values), db: $0)
        }
    }

    @Test("a summary stored with a token keeps that token's entry, and only entries whose token it holds")
    func summaryKeepsItsEntries() throws {
        let db = try TestDatabase.make()
        try write(db, blurb: "Your sign-in code is [CODE_k3m9q2x7wd].", values: [code, spare])
        let stored = try #require(try entry(db, "m@example.com"))
        #expect(stored.summaryBlurb == "Your sign-in code is [CODE_k3m9q2x7wd].")
        #expect(stored.storedPrivacyValues == PrivacyValues([code]))
    }

    @Test("a reply written after a summary keeps the summary's entries and adds its own")
    func laterWriteKeepsEarlierEntries() throws {
        let db = try TestDatabase.make()
        try write(db, blurb: "Your sign-in code is [CODE_k3m9q2x7wd].", values: [code])
        try write(db, reply: ReplyResult(body: "Open [LINK_w9e3tu6p1z example.com] to confirm.", textMessage: nil, changeCommand: nil),
                  values: [link])
        #expect(try entry(db, "m@example.com")?.storedPrivacyValues == PrivacyValues([code, link]))
    }

    @Test("a write that changes no AI text keeps the row's entries")
    func tagWriteKeepsEntries() throws {
        let db = try TestDatabase.make()
        try write(db, blurb: "Your sign-in code is [CODE_k3m9q2x7wd].", values: [code])
        try write(db, actionTag: .reply)
        #expect(try entry(db, "m@example.com")?.storedPrivacyValues == PrivacyValues([code]))
    }

    @Test("a rewrite that drops a token drops its entry, and a row with no token stores no entries")
    func rewriteDropsStaleEntries() throws {
        let db = try TestDatabase.make()
        try write(db, blurb: "Your sign-in code is [CODE_k3m9q2x7wd].", values: [code])
        try write(db, blurb: "A sign-in code arrived.")
        let stored = try #require(try entry(db, "m@example.com"))
        #expect(stored.storedPrivacyValues.isEmpty)
        #expect(stored.privacyValues == nil)
    }

    @Test("a token the model wrote in upper case keeps its entry")
    func tokenInAnyCaseKeepsEntry() throws {
        let db = try TestDatabase.make()
        try write(db, blurb: "Your code: [CODE_K3M9Q2X7WD]", values: [code])
        #expect(try entry(db, "m@example.com")?.storedPrivacyValues == PrivacyValues([code]))
    }

    @Test("the header keeps the same rule over the same AI fields")
    func headerUsesTheSameRule() throws {
        var header = MessageHeader(messageId: "100", subject: "Test", from: "sender@example.com",
                                   fromAddress: "sender@example.com", to: "recipient@example.com", date: Date(),
                                   snippet: "", folderId: "acc1:INBOX", accountId: "acc1", folderPath: "INBOX",
                                   isInInbox: true)
        header.summaryBlurb = "Your sign-in code is [CODE_k3m9q2x7wd]."
        header.cachedReply = "Open [LINK_w9e3tu6p1z] to confirm."
        header.keepValues(adding: PrivacyValues([code, link, spare]), patterns: try MessageHeader.storedPatterns())
        #expect(header.storedPrivacyValues == PrivacyValues([code, link]))
        header.cachedReply = "Confirmed."
        header.keepValues(adding: .empty, patterns: try MessageHeader.storedPatterns())
        #expect(header.storedPrivacyValues == PrivacyValues([code]))
    }
}
