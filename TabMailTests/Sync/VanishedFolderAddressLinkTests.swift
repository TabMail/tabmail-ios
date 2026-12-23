/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

// INVARIANT: no address link (`MessageHeaderRekey.addressHandoffs`) survives with an end in a
// folder whose numbering may start again. A folder another client deletes and re-creates at the
// same path numbers its mail afresh, as a UIDVALIDITY reset does, so a link into or out of it
// could join two different messages. When the folder list no longer holds a folder, every link
// with an end in it is forgotten; links elsewhere, and in other accounts, stay (ios#1513).

@Suite("A folder that vanishes from the folder list forgets its address links")
struct VanishedFolderAddressLinkTests {

    private func folder(_ path: String, _ role: FolderRole = .custom) -> FolderInfo {
        FolderInfo(name: path, path: path, role: role, unreadCount: 0, totalCount: 0)
    }

    @Test("Every link that starts or ends in the vanished folder is forgotten, and only those")
    func vanishedFolderForgetsItsLinksOnly() throws {
        let accountId = "vanished-links-\(UUID().uuidString.prefix(8))"
        let otherAccountId = "vanished-links-other-\(UUID().uuidString.prefix(8))"
        let db = try TestDatabase.make()
        let account = try TestDatabase.insertAccount(
            db, id: accountId, email: "\(accountId)@example.com", provider: .imap)
        try TestDatabase.insertFolder(db, name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId)
        try TestDatabase.insertFolder(db, name: "Projects", path: "Projects", role: .custom, accountId: accountId)
        try TestDatabase.insertFolder(db, name: "Archive", path: "Archive", role: .archive, accountId: accountId)

        func id(_ account: String, _ folderPath: String, _ uid: String) -> String {
            MessageIdentity.headerId(accountId: account, folderPath: folderPath, messageId: uid)
        }
        // Moved INTO the folder that will vanish, and OUT of it.
        let intoOld = id(accountId, "INBOX", "101"), intoNew = id(accountId, "Projects", "201")
        let outOfOld = id(accountId, "Projects", "202"), outOfNew = id(accountId, "INBOX", "102")
        // Controls: a link elsewhere in the account, and one in another account's folder of that path.
        let elsewhereOld = id(accountId, "INBOX", "103"), elsewhereNew = id(accountId, "Archive", "301")
        let otherOld = id(otherAccountId, "INBOX", "104"), otherNew = id(otherAccountId, "Projects", "203")
        try db.write { db in
            MessageHeaderRekey.publishAddressHandoffsAfterCommit([
                HeaderRekeyRecord(oldHeaderId: intoOld, newHeaderId: intoNew, newProviderMessageId: "201"),
                HeaderRekeyRecord(oldHeaderId: outOfOld, newHeaderId: outOfNew, newProviderMessageId: "102"),
                HeaderRekeyRecord(oldHeaderId: elsewhereOld, newHeaderId: elsewhereNew, newProviderMessageId: "301"),
                HeaderRekeyRecord(oldHeaderId: otherOld, newHeaderId: otherNew, newProviderMessageId: "203"),
            ], in: db)
        }
        let seededInto = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: intoOld)
        let seededOutOf = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: outOfOld)
        try #require(seededInto == intoNew && seededOutOf == outOfNew,
                     "precondition: both links exist before the folder vanishes, so their absence below is not vacuous")

        // Another client deleted Projects: the folder list no longer holds it.
        try db.write { db in
            let applied = try SyncEngine.applyFolderList(
                [folder("INBOX", .inbox), folder("Archive", .archive)], account: account, db: db)
            try SyncEngine.deleteFolderRows(applied.vanished, accountId: accountId, db: db)
        }

        let intoAfter = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: intoOld)
        let outOfAfter = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: outOfOld)
        #expect(intoAfter == intoOld, "the link into the vanished folder still leads to \(intoAfter)")
        #expect(outOfAfter == outOfOld, "the link out of the vanished folder still leads to \(outOfAfter)")
        let elsewhereAfter = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: elsewhereOld)
        let otherAfter = MessageHeaderRekey.currentHeaderId(afterHandoffFrom: otherOld)
        #expect(elsewhereAfter == elsewhereNew, "a link outside the vanished folder was forgotten")
        #expect(otherAfter == otherNew, "another account's link was forgotten")
    }
}
