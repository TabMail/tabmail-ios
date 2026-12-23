/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// MARK: - #891: user labels changed while the change history was expired
//
// An expired Gmail history leaves the changes in its gap to the listing and the
// catch-up, and neither replaces a stored row's user labels. So the refusal puts
// every labelled row of the account on its folder's re-read list
// (`SyncEngine.applyChangeRefusal`), and the re-reads bring the server's labels.

extension GmailDeltaApplyInvariantTests.World {

    /// Give a stored row a user label, as a sync that read it would have.
    func label(_ header: MessageHeader, _ providerLabelId: String = GmailDeltaApplyInvariantTests.userLabelId) throws {
        try pool.write { db in
            let label = UserLabel(accountId: header.accountId, providerLabelId: providerLabelId, name: providerLabelId, isSystem: false)
            try label.insert(db, onConflict: .ignore)
            try MessageUserLabel(messageId: header.id, userLabelId: label.id).insert(db, onConflict: .ignore)
        }
    }

    func rereadList(of folder: Folder) throws -> [String] {
        try pool.read { db in
            FolderChangeState(raw: try Folder.fetchOne(db, key: folder.id)?.changeState).recheck
        }
    }
}

extension GmailDeltaApplyInvariantTests {

    @Test("#891: a label removed on the server while the history was expired leaves the phone, on an old row no listing reaches")
    func labelRemovedDuringExpiryLeaves() async throws {
        try await Self.withWorld(seeds: [
            Self.seed("p891-gone", labels: ["INBOX", Self.userLabelId], date: Self.daysAgo(400)),
            Self.seed("p891-kept", labels: ["INBOX", Self.userLabelId], date: Self.daysAgo(400)),
        ]) { w in
            let gone = try w.insertRow("p891-gone", in: w.inbox, date: Self.daysAgo(400), isRead: true)
            let kept = try w.insertRow("p891-kept", in: w.inbox, date: Self.daysAgo(400), isRead: true)
            try w.label(gone)
            try w.label(kept)
            w.server.applyLabelChange(providerMessageId: "p891-gone", remove: [Self.userLabelId])
            w.server.expireHistory()

            let refused = try await w.delta()
            #expect(refused.succeeded == false, "precondition: the expired history is refused")
            // The refusal lists every labelled row (`refusalListsLabelledRows`), and the same pass reads them again (#917).
            #expect(try w.userLabels(ofHeader: gone.id).isEmpty, "the refused pass itself reads the listed rows again")
            #expect(try w.rereadList(of: w.inbox).isEmpty, "and takes both off the list")

            try await w.foregroundPassWithFullSyncDue()
            try await w.completedDelta()

            #expect(try w.userLabels(ofHeader: gone.id).isEmpty, "the label removed in the gap is gone from the phone")
            #expect(try w.userLabels(ofHeader: kept.id) == [Self.userLabelId], "a label still on the server stays")
            #expect(try w.rereadList(of: w.inbox).isEmpty, "both answers settled their ids")
        }
    }

    @Test("#891: the user's own queued label change still wins over the re-read after an expiry")
    func queuedLabelChangeWinsAfterExpiry() async throws {
        try await Self.withWorld(seeds: [
            Self.seed("p891-held", labels: ["INBOX", Self.userLabelId], date: Self.daysAgo(400)),
        ]) { w in
            let held = try w.insertRow("p891-held", in: w.inbox, date: Self.daysAgo(400), isRead: true)
            try w.label(held)
            try await w.pool.write { db in
                var op = PendingOperation(
                    type: .addUserLabel, messageIds: ["p891-held"], accountId: w.accountId,
                    folderPath: w.inbox.path, userLabelId: Self.userLabelId)
                try op.insert(db)
            }
            w.server.applyLabelChange(providerMessageId: "p891-held", remove: [Self.userLabelId])
            w.server.expireHistory()

            _ = try await w.delta()
            try await w.foregroundPassWithFullSyncDue()
            try await w.completedDelta()

            #expect(try w.userLabels(ofHeader: held.id) == [Self.userLabelId],
                    "the user's queued label is kept until it drains")
            #expect(try w.rereadList(of: w.inbox) == ["p891-held"], "and the row stays listed for a later read")
        }
    }

    @Test("#891: the refusal lists exactly the account's labelled rows that name a server message, in each row's own folder, keeping what was listed")
    func refusalListsLabelledRows() async throws {
        try await Self.withWorld(seeds: []) { w in
            let inInbox = try w.insertRow("p891-inbox", in: w.inbox)
            let inLabel = try w.insertRow("p891-inbox", in: w.label)
            let twoLabels = try w.insertRow("p891-two", in: w.inbox)
            try w.insertRow("p891-plain", in: w.inbox)
            let placeholder = try w.insertRow("sent-\(UUID().uuidString)", in: w.sent)
            try w.label(inInbox)
            try w.label(inLabel)
            try w.label(twoLabels)
            try w.label(twoLabels, "Label_2")
            try w.label(placeholder)
            // Another account's labelled row, under the same label name.
            let other = Account(emailAddress: "other@example.com", displayName: "Other", provider: .gmail)
            let otherInbox = Folder(name: "Inbox", path: "INBOX", role: .inbox, accountId: other.id)
            try await w.pool.write { db in
                try other.insert(db)
                try otherInbox.insert(db)
            }
            var otherRow = MessageHeader(
                messageId: "p891-other", subject: "Other", from: "Fixture", fromAddress: "sender@example.com",
                to: "recipient@example.com", date: Self.daysAgo(3), snippet: "", folderId: otherInbox.id,
                accountId: other.id, folderPath: "INBOX", isInInbox: true, providerDate: Self.daysAgo(3))
            otherRow.headerComplete = true
            let otherToInsert = otherRow
            try await w.pool.write { db in try otherToInsert.insert(db) }
            try w.label(otherRow)
            // A list the folder already holds, with a labelled id on it.
            try await w.pool.write { db in
                var state = FolderChangeState()
                state.tracking = true
                state.recheck = ["p891-earlier", "p891-two"]
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE id = ?", arguments: [state.encoded, w.inbox.id])
            }

            try await w.pool.write { db in try SyncEngine.applyChangeRefusal(accountId: w.accountId, db: db) }

            let inbox = try w.rereadList(of: w.inbox)
            #expect(Array(inbox.prefix(2)) == ["p891-earlier", "p891-two"], "what was listed stays, first")
            #expect(Set(inbox) == ["p891-earlier", "p891-two", "p891-inbox"], "the inbox's labelled rows, each once")
            #expect(inbox.count == 3, "a row with two labels is listed once")
            #expect(try w.rereadList(of: w.label) == ["p891-inbox"], "a row is listed on its own folder's list")
            #expect(try w.rereadList(of: w.sent).isEmpty, "a local placeholder is never asked of the server")
            let otherList = try await w.pool.read { db in
                FolderChangeState(raw: try Folder.fetchOne(db, key: otherInbox.id)?.changeState).recheck
            }
            #expect(otherList.isEmpty, "another account's rows are not listed")
            let inboxState = try await w.pool.read { db in
                FolderChangeState(raw: try Folder.fetchOne(db, key: w.inbox.id)?.changeState)
            }
            #expect(inboxState.tracking == false, "the folder is untracked, as before")
        }
    }

    @Test("#891: every labelled row is put on the list, however many there are")
    func refusalKeepsEveryLabelledRow() async throws {
        try await Self.withWorld(seeds: []) { w in
            let count = 250
            for index in 0..<count {
                try w.label(try w.insertRow("p891-many-\(index)", in: w.label))
            }
            try await w.pool.write { db in try SyncEngine.applyChangeRefusal(accountId: w.accountId, db: db) }
            #expect(try w.rereadList(of: w.label).count == count)
        }
    }

    @Test("#891: the labelled-row query seeks from the account's labels, never scanning the mail tables")
    func labelledRowsQuerySeeks() async throws {
        try await Self.withWorld(seeds: []) { w in
            let plan = try await w.pool.read { db in
                try DatabaseIndexTests.queryPlans(db, SyncEngine.labelledRowsSQL).flatMap { $0.rows.map(\.detail) }
            }
            #expect(plan.contains { $0.contains("idx_messageUserLabel_userLabelId") }, "\(plan)")
            #expect(!plan.contains { $0.hasPrefix("SCAN mul") || $0.hasPrefix("SCAN mh") }, "\(plan)")
            #expect(plan.contains { $0.hasPrefix("SEARCH mh") }, "\(plan)")
        }
    }
}
