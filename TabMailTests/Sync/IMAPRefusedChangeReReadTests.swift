/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// ios#946: a read or flag change the server refuses every time, in a folder read
/// through changes (IMAP with QRESYNC, tracked).
///
/// THE SYSTEM PROPERTY pinned here: once the queue gives the change up (the retry
/// limit), the device does not keep showing a state the server never took. The next
/// change pass shows the server's state again, although the server's copy never
/// changed and so its change report never names the email. The server is never told
/// anything (the change is given up, not retried), and nothing reaches another
/// message. The inbox warns the user once, naming the gesture and the email.
@Suite("A change the server refused for good is read again", .serialized, .processGlobalState)
struct IMAPRefusedChangeReReadTests {
    typealias W = IMAPMoveIntoTrackedFolderTests

    static let caps = FakeIMAPServer.defaultCapabilities + W.qresync

    /// The ids on INBOX's re-read list.
    static func reReadList(_ w: W.World) throws -> [String] {
        FolderChangeState(raw: try w.folder("INBOX").changeState).recheck
    }

    @Test("A read or flag the server refused every time is shown as the server holds it after the next change pass",
          arguments: ["read", "flag"])
    @MainActor
    func refusedChangeIsReadAgain(change: String) async throws {
        try await W.withWorld("refused-\(change)", capabilities: Self.caps,
                              archive: [], local: [:], tracked: ["INBOX"]) { server in
            for _ in 0..<SyncConfig.pendingOperationServerRefusalRetryLimit {
                server.failNextCommand(containing: "UID STORE", message: "Server busy")
            }
        } _: { w in
            let seeded = try w.seeded()
            #expect(!seeded.isRead && !seeded.isFlagged, "setup: the email is unread and not flagged")
            #expect(try Self.reReadList(w).isEmpty, "setup: nothing is listed to read again")
            RefusedMailChangeStore.shared.removeAllForTesting()
            // The store is the app's own: leave no warning for the live test host's inbox.
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            if change == "read" {
                await AccountManager.shared.markRead([seeded])
            } else {
                await AccountManager.shared.markFlagged([seeded], flagged: true)
            }
            try await w.drain()
            let given = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(given == 0, "setup: the queue gave the change up")
            #expect(w.server.flags(in: "INBOX", uid: 88).isDisjoint(with: ["\\Seen", "\\Flagged"]),
                    "setup: the server never took the change")
            let shown = try w.seeded()
            #expect(change == "read" ? shown.isRead : shown.isFlagged, "setup: the device still shows the change")
            #expect(try Self.reReadList(w) == ["88"], "the given-up change's email is listed to read again")
            let warned = RefusedMailChangeStore.shared.accounts
            let action = change == "read" ? "mark as read" : "flag"
            #expect(warned == [RefusedMailChanges(id: w.accountId, changes: [
                RefusedMailChange(action: action, subject: "tracked move 88", emailCount: 1)])],
                    "the inbox warns once, for this account, with the gesture and the subject")

            try await w.changePass()
            let after = try w.seeded()
            #expect(!after.isRead && !after.isFlagged, "after the next change pass the device shows the server's state")
            #expect(try Self.reReadList(w).isEmpty, "the list is answered")
            #expect(w.server.flags(in: "INBOX", uid: 88).isDisjoint(with: ["\\Seen", "\\Flagged"]),
                    "the server is never told the given-up change")
            #expect(w.server.wrongMessageViolations().isEmpty)
        }
    }

    @Test("A change on several emails warns once, with how many emails, held or not")
    @MainActor
    func refusedChangeOnSeveralEmailsWarnsOnce() async throws {
        try await W.withWorld("refused-several", capabilities: Self.caps,
                              archive: [], local: ["INBOX": [89]], tracked: ["INBOX"], inbox: [89]) { server in
            for _ in 0..<SyncConfig.pendingOperationServerRefusalRetryLimit {
                server.failNextCommand(containing: "UID STORE", message: "Server busy")
            }
        } _: { w in
            let seeded = try w.seeded()
            let otherId = MessageIdentity.headerId(accountId: w.accountId, folderPath: "INBOX", messageId: "89")
            // Stamped with the folder's numbering, as a read stores it, so the gesture admits it.
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = ? WHERE id = ?", arguments: [W.epoch, otherId])
            }
            let other = try #require(try await w.pool.read { db in try MessageHeader.fetchOne(db, key: otherId) })
            RefusedMailChangeStore.shared.removeAllForTesting()
            // The store is the app's own: leave no warning for the live test host's inbox.
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.markRead([seeded, other])
            let members = try await w.pool.read { db in try PendingOperation.fetchAll(db).map(\.messageIds.count) }
            #expect(members == [2], "setup: one change on both emails")
            // One of the two is no longer held when the change is given up.
            _ = try await w.pool.write { db in try MessageHeader.deleteOne(db, key: otherId) }
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            try await w.drain()
            let given = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(given == 0, "setup: the queue gave the change up")
            #expect(RefusedMailChangeStore.shared.accounts == [RefusedMailChanges(id: w.accountId, changes: [
                RefusedMailChange(action: "mark as read", subject: "", emailCount: 2)])],
                    "one line for the one change, counting both emails")
        }
    }

    /// An IMAP number names an email only within its folder: the warning for one folder's email never
    /// takes the subject of another folder's email with the same number.
    @Test("A refused change on an email the device no longer holds never names another folder's email with the same number")
    @MainActor
    func refusedChangeNeverNamesAnotherFoldersEmail() async throws {
        try await W.withWorld("refused-same-number", capabilities: Self.caps,
                              archive: [88], local: ["Archive": [88]], tracked: []) { server in
            for _ in 0..<(2 * SyncConfig.pendingOperationServerRefusalRetryLimit) {
                server.failNextCommand(containing: "UID STORE", message: "Server busy")
            }
        } _: { w in
            let inInbox = try w.seeded()
            let archivedId = MessageIdentity.headerId(accountId: w.accountId, folderPath: "Archive", messageId: inInbox.messageId)
            // Stamped with the folder's numbering, as a read stores it, so the gesture admits it.
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = ? WHERE id = ?", arguments: [W.epoch, archivedId])
            }
            let archived = try #require(try await w.pool.read { db in try MessageHeader.fetchOne(db, key: archivedId) })
            RefusedMailChangeStore.shared.removeAllForTesting()
            // The store is the app's own: leave no warning for the live test host's inbox.
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            await AccountManager.shared.markRead([inInbox])
            try await w.drain()
            let first = RefusedMailChange(action: "mark as read", subject: "tracked move 88", emailCount: 1)
            #expect(RefusedMailChangeStore.shared.accounts == [RefusedMailChanges(id: w.accountId, changes: [first])],
                    "setup: the change in INBOX was given up and names its email")

            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.markRead([archived])
            let queued = try await w.pool.read { db in try PendingOperation.fetchAll(db).map { "\($0.folderPath)/\($0.messageIds)" } }
            #expect(queued == ["Archive/[\"88\"]"], "setup: a change on the email numbered 88 in Archive")
            // Another client moved it meanwhile and a sync removed its row.
            _ = try await w.pool.write { db in try MessageHeader.deleteOne(db, key: archivedId) }
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            try await w.drain()
            let given = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(given == 0, "setup: the queue gave the change up")
            #expect(RefusedMailChangeStore.shared.accounts == [RefusedMailChanges(id: w.accountId, changes: [
                first, RefusedMailChange(action: "mark as read", subject: "", emailCount: 1)])],
                    "the second line names no email")
        }
    }
}
