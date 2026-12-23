/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// What a listing of Sent or Drafts keeps. Every email the server lists has its
/// own row, two that carry one Message-ID included (#525); and an uploaded draft
/// that the page does not reach keeps its row after an edit on the phone (#545).
///
/// `.serialized, .processGlobalState`: these tests replace `AppDatabase.shared`.
@Suite("Rows a Sent or Drafts listing keeps", .serialized, .processGlobalState)
struct SentDraftsListedRowTests {

    static let sharedMessageId = "shared@example.com"
    static let pageLimit = 50

    static func daysAgo(_ days: Double) -> Date { Date().addingTimeInterval(-days * 86_400) }

    static func info(_ id: String, rfc822: String?, date: Date) -> MessageHeaderInfo {
        MessageHeaderInfo(
            messageId: id, rfc822MessageId: rfc822, inReplyTo: nil, references: [],
            threadId: nil, subject: "Copy \(id)", from: "User",
            fromAddress: "user@example.com", to: "recipient@example.com",
            cc: "", bcc: "", replyTo: nil,
            date: date, snippet: "copy",
            isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil)
    }

    struct World: Sendable {
        let pool: DatabasePool
        let accountId: String
        let path: String
        let windowMode: StaleWindowMode

        var folderId: String { "\(accountId):\(path)" }

        func folder() throws -> Folder {
            try #require(try FolderEpochTestFixture.readFolder(accountId: accountId, path: path, pool: pool))
        }

        func list(_ page: [MessageHeaderInfo], limit: Int = SentDraftsListedRowTests.pageLimit) async throws {
            let provider = MockEmailProvider(staleWindowMode: windowMode)
            await provider.setFetchMessagesResult(page)
            _ = try await SyncEngine.runListing(
                for: try folder(), provider: provider, limit: limit,
                dbPool: PrioritizedDatabase(pool: pool)).requireResult()
        }

        func rowIds() throws -> Set<String> {
            try pool.read { db in
                Set(try MessageHeader.filter(Column("folderId") == folderId).fetchAll(db).map(\.messageId))
            }
        }

        func row(_ messageId: String) throws -> MessageHeader? {
            try pool.read { db in
                try MessageHeader.filter(Column("folderId") == folderId && Column("messageId") == messageId).fetchOne(db)
            }
        }

        func insertRow(_ messageId: String, rfc822: String?, date: Date, providerDate: Date? = nil) throws {
            var header = MessageHeader(
                messageId: messageId, subject: "Held \(messageId)", from: "User",
                fromAddress: "user@example.com", to: "recipient@example.com", date: date,
                snippet: "held", folderId: folderId, accountId: accountId, folderPath: path,
                isInInbox: false, providerDate: providerDate ?? date)
            header.rfc822MessageId = rfc822
            header.headerComplete = true
            let toInsert = header
            try pool.write { db in try toInsert.insert(db) }
        }
    }

    static func withWorld(
        role: FolderRole, provider: AccountProvider = .outlook, _ body: (World) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let accountId = "listed-\(UUID().uuidString.prefix(8).lowercased())"
        let path = role == .sent ? "Sent" : "Drafts"
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: provider, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: role, pool: pool)
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        try await body(World(pool: pool, accountId: accountId, path: path,
                             windowMode: provider == .imap ? .uid : .date))
    }

    // MARK: - Two emails under one Message-ID (#525)

    @Test("Two emails the server holds under one Message-ID are two rows, listed together or one after the other",
          arguments: [FolderRole.sent, .drafts], [true, false])
    func twoServerCopiesStayTwoRows(role: FolderRole, together: Bool) async throws {
        try await Self.withWorld(role: role) { w in
            let first = Self.info("srv-1", rfc822: Self.sharedMessageId, date: Self.daysAgo(2))
            let second = Self.info("srv-2", rfc822: Self.sharedMessageId, date: Self.daysAgo(1))
            if !together { try await w.list([first]) }
            try await w.list([second, first])
            #expect(try w.rowIds() == ["srv-1", "srv-2"])
            try await w.list([second, first])
            #expect(try w.rowIds() == ["srv-1", "srv-2"], "the next listing keeps both")
        }
    }

    @Test("A placeholder gives way to the first of two copies listed together, and the second gets its own row",
          arguments: [FolderRole.sent, .drafts])
    func placeholderGivesWayToOneOfTwoCopies(role: FolderRole) async throws {
        try await Self.withWorld(role: role) { w in
            let placeholder = role == .sent ? "sent-outbox-1" : "draft-local-1"
            try w.insertRow(placeholder, rfc822: Self.sharedMessageId, date: Date())
            try await w.list([
                Self.info("srv-2", rfc822: Self.sharedMessageId, date: Self.daysAgo(1)),
                Self.info("srv-1", rfc822: Self.sharedMessageId, date: Self.daysAgo(2)),
            ])
            #expect(try w.rowIds() == ["srv-1", "srv-2"])
        }
    }

    /// The older-mail and catch-up inserts store a copy without looking for its
    /// placeholder, so the two can stand side by side. The second real copy is
    /// still its own row. The placeholder left over is a separate, older fault.
    @Test("With a placeholder left beside a real copy, a second real copy still gets its own row")
    func secondCopyBesideALeftoverPlaceholder() async throws {
        try await Self.withWorld(role: .sent, provider: .imap) { w in
            try w.insertRow("sent-outbox-1", rfc822: Self.sharedMessageId, date: Date())
            let first = Self.info("101", rfc822: Self.sharedMessageId, date: Self.daysAgo(2))
            _ = await SyncEngine().insertFetchedBackfillMessages([first], bodies: [:], folder: try w.folder())
            #expect(try w.rowIds() == ["101", "sent-outbox-1"], "setup: the copy landed beside its placeholder")

            let second = Self.info("102", rfc822: Self.sharedMessageId, date: Self.daysAgo(1))
            try await w.list([second, first], limit: 2)
            #expect(try w.rowIds().isSuperset(of: ["101", "102"]))
        }
    }

    // MARK: - An uploaded draft below the page (#545)

    /// A full page of drafts, all newer on the server than ten days ago.
    static func pageOfNewerDrafts() -> [MessageHeaderInfo] {
        (0..<pageLimit).map { info("newer-\($0)", rfc822: nil, date: daysAgo(9).addingTimeInterval(Double($0) * 60)) }
    }

    @Test("An uploaded draft edited on the phone goes to the top of the list at once and keeps its row when a page of newer drafts does not reach it")
    func editedUploadedDraftKeepsItsRow() async throws {
        try await Self.withWorld(role: .drafts) { w in
            let uploaded = Self.daysAgo(10)
            let edited = Date().addingTimeInterval(-60)
            try w.insertRow("graph-draft", rfc822: nil, date: uploaded)
            var draft = Draft(
                id: UUID().uuidString, accountId: w.accountId,
                toJSON: "[\"recipient@example.com\"]", ccJSON: "[]", bccJSON: "[]",
                subject: "Edited on the phone", body: "Draft body, edited",
                replyToId: nil, isForward: false, editHistoryJSON: nil,
                createdAt: uploaded.timeIntervalSince1970, updatedAt: edited.timeIntervalSince1970,
                serverDraftId: "graph-draft", serverPushStatus: "dirty",
                rfc822MessageId: nil, attachmentsDirName: nil)
            draft.instanceEpoch = "E-\(UUID().uuidString)"
            let stored = draft
            try await w.pool.write { db in try stored.insert(db) }

            #expect(await AccountManager.shared.queueDraftSave(draftId: stored.id, accountId: w.accountId) == .queued)
            #expect(try w.rowIds() == ["graph-draft"], "setup: the edit is saved into the uploaded copy's row")
            let shown = try #require(try w.row("graph-draft"))
            #expect(abs(shown.date.timeIntervalSince(edited)) < 1, "the list shows the edit's time at once")

            // The save reached the server: nothing queued protects the row.
            try await w.pool.write { db in
                _ = try PendingOperation.deleteAll(db)
                _ = try Draft.updateAll(db, Column("serverPushStatus").set(to: "pushed"))
            }
            try await w.list(Self.pageOfNewerDrafts())
            #expect(try w.row("graph-draft") != nil, "the page does not reach this draft, so its absence says nothing")
        }
    }

    @Test("A listed draft takes the server's order date, so a later page that does not reach it keeps its row; the shown date stays")
    func listedDraftTakesTheServersOrderDate() async throws {
        try await Self.withWorld(role: .drafts) { w in
            let phoneTime = Date()
            let serverTime = Self.daysAgo(10)
            try w.insertRow("graph-draft", rfc822: nil, date: phoneTime)
            try await w.list([Self.info("graph-draft", rfc822: nil, date: serverTime)])
            let listed = try #require(try w.row("graph-draft"))
            #expect(abs(listed.providerDate.timeIntervalSince(serverTime)) < 1)
            #expect(abs(listed.date.timeIntervalSince(phoneTime)) < 1, "the shown date is the last save's")
            try await w.list(Self.pageOfNewerDrafts())
            #expect(try w.row("graph-draft") != nil)
        }
    }
}
