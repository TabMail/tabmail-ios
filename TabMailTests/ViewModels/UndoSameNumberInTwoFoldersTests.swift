/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// INVARIANT: Undo takes back its own move while another email's waits, also when the mail server
/// gave both emails the same number, each in its own folder (#1281). Brought about the way a user
/// does it: every email comes from a sync against a mail server, every move from a list's own
/// action, and nothing is written into the database by the test.
///
/// `.serialized` / `.processGlobalState`: swaps `AppDatabase.shared`, binds a listening socket and
/// uses `UndoService.shared`, the network state and the `AccountManager.shared` queue.
@Suite("Undo beside another email's waiting move, from a sync on", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
@MainActor
struct UndoSameNumberInTwoFoldersTests {

    /// Why the first email's move still waits when the second one is undone.
    enum Waiting: String, CaseIterable, Sendable { case slowServer, offline }
    /// What the second email, which has the first one's number in its own folder, goes through.
    enum Second: String, CaseIterable, Sendable { case archivedFromProjects, deletedFromArchive }

    private struct World {
        let pool: DatabasePool
        let accountId: String
        let server: FakeIMAPServer

        func folder(_ path: String) async throws -> Folder {
            try #require(try await pool.read { db in try Folder.fetchOne(db, key: "\(accountId):\(path)") })
        }

        /// Where the iPhone shows the email with this Message-ID.
        func place(_ rfc822MessageId: String) async throws -> [String] {
            try await pool.read { db in
                try MessageHeader.filter(Column("rfc822MessageId") == rfc822MessageId).fetchAll(db).map(\.folderPath)
            }
        }

        /// The moves the server hasn't confirmed, in order: from, to and the numbers.
        func waitingMoves() async throws -> [String] {
            try await pool.read { db in
                try PendingOperation.filter(Column("type") == OperationType.move.rawValue)
                    .filter(Column("status") != PendingStatus.cancelled.rawValue)
                    .order(Column("queuePosition")).fetchAll(db)
                    .map { "\($0.folderPath) > \($0.destinationPath ?? "-") \($0.messageIds.joined(separator: ","))" }
            }
        }

        func id(_ rfc822MessageId: String) async throws -> String {
            let ids = try await pool.read { db in
                try MessageHeader.filter(Column("rfc822MessageId") == rfc822MessageId).fetchAll(db).map(\.id)
            }
            #expect(ids.count == 1, "the sync brought \(rfc822MessageId) once")
            return try #require(ids.first)
        }
    }

    private static let first = "first@example.com"
    private static let second = "second@example.com"
    /// Both emails' number, each in its own folder.
    private static let number = 7

    private static func message(uid: Int, id: String, hoursAgo: Double) -> FakeIMAPServer.Message {
        let date = FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss Z", timeZone: .gmt)
            .string(from: Date().addingTimeInterval(-hoursAgo * 3_600))
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
            From: Sender <sender@example.com>\r
            To: Recipient <recipient@example.com>\r
            Subject: About \(id)\r
            Date: \(date)\r
            Message-ID: <\(id)>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            At noon.\r

            """)
    }

    /// An account whose emails came from a full sync against `server`.
    private func withSyncedAccount(
        inbox: [FakeIMAPServer.Message], projects: [FakeIMAPServer.Message], archive: [FakeIMAPServer.Message],
        _ body: (World) async throws -> Void
    ) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": inbox, "Projects": projects, "Archive": archive, "Trash": []])
        for mailbox in ["INBOX", "Projects", "Archive", "Trash"] { server.setUidValidity(41, for: mailbox) }
        server.setSpecialUse("\\Archive", for: "Archive", onPlainList: true)
        server.setSpecialUse("\\Trash", for: "Trash", onPlainList: true)
        try server.start()
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            clearSharedState()
            NetworkMonitor.setConnectedForTesting(wasConnected)
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        clearSharedState()
        let accountId = "same-number-\(UUID().uuidString.prefix(8))"
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        let result: Result<Void, any Error>
        do {
            try await Self.fullSync(account, provider)
            let world = World(pool: pool, accountId: accountId, server: server)
            // As when a person opens the folder: a full sync lists only the ones it keeps current.
            _ = await AccountManager.shared.syncFolders([try await world.folder("Projects")], connecting: [])
            result = .success(try await body(world))
        } catch {
            result = .failure(error)
        }
        server.releaseHeldCommand(containing: "UID MOVE")
        NetworkMonitor.setConnectedForTesting(true)
        await AccountManager.shared.drainPendingQueue()
        try? await EscapedDrainTransport.awaitPendingQueueSettled(pool: pool)
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        try? await provider.disconnect()
        server.stop()
        try result.get()
    }

    private nonisolated static func fullSync(_ account: Account, _ provider: IMAPProvider) async throws {
        let engine = await AccountManager.shared.syncEngine
        _ = try await engine.oneSyncAtATime(accountId: account.id) {
            try await engine.fullSync(account: account, provider: provider)
        }
    }

    private func clearSharedState() {
        AccountManager.shared.removeOverlayEntries(ids: Array(AccountManager.shared.snapshotOverlay().keys))
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        UndoService.shared.dismissAll()
        UndoService.shared.dismissUndoFailure()
    }

    /// The folder's list once it shows exactly these emails: a person can only tap what it shows, and
    /// it shows an email once its header is indexed after the sync.
    private func list(_ path: String, showing ids: Set<String>, in world: World) async throws -> InboxViewModel {
        let folder = try await world.folder(path)
        let list = InboxViewModel(folders: [folder], selection: folder.role == .inbox ? .unified(.inbox) : .folder(folder))
        for _ in 0..<1_000 {
            await list.reloadMessages()
            if Set(list.loadedMessages.map(\.id)) == ids { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(Set(list.loadedMessages.map(\.id)) == ids, "control: \(path) shows it")
        return list
    }

    @Test("Two emails with the same number in their folders are moved, and the last move is undone while the first still waits",
          arguments: Waiting.allCases, Second.allCases)
    func undoTakesBackItsOwn(waiting: Waiting, second: Second) async throws {
        let mail = Self.message(uid: Self.number, id: Self.second, hoursAgo: 5)
        try await withSyncedAccount(
            inbox: [Self.message(uid: Self.number, id: Self.first, hoursAgo: 2)],
            projects: second == .archivedFromProjects ? [mail] : [],
            archive: second == .deletedFromArchive ? [mail] : []
        ) { world in
            let firstId = try await world.id(Self.first), secondId = try await world.id(Self.second)
            let inbox = try await list("INBOX", showing: [firstId], in: world)
            switch waiting {
            case .slowServer: world.server.holdNextCommand(containing: "UID MOVE")
            case .offline: NetworkMonitor.setConnectedForTesting(false)
            }
            #expect(inbox.archive(firstId, stamp: inbox.displayStamp))
            await AccountManager.shared.awaitWriteQueueDrain()
            if waiting == .slowServer {
                for _ in 0..<1_000 where !world.server.isHoldingCommand(containing: "UID MOVE") {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(world.server.isHoldingCommand(containing: "UID MOVE"), "control: the server hasn't answered the first move")
            }

            let from = second == .archivedFromProjects ? "Projects" : "Archive"
            let shown: Set<String> = second == .archivedFromProjects ? [secondId] : [firstId, secondId]
            let folder = try await list(from, showing: shown, in: world)
            switch second {
            case .archivedFromProjects: #expect(folder.archive(secondId, stamp: folder.displayStamp))
            case .deletedFromArchive: #expect(await folder.delete(secondId, stamp: folder.displayStamp))
            }
            await AccountManager.shared.awaitWriteQueueDrain()
            let went = second == .archivedFromProjects ? "Archive" : "Trash"
            #expect(try await world.place(Self.second) == [went], "control: the second email has moved")
            #expect(try await world.waitingMoves() == ["INBOX > Archive 7", "\(from) > \(went) 7"], "control: both moves wait, with one number")

            await UndoService.shared.undo()
            await AccountManager.shared.awaitWriteQueueDrain()

            #expect(try await world.place(Self.second) == [from], "Undo left the second email where it went")
            #expect(try await world.place(Self.first) == ["Archive"], "the first email's move stays")
            #expect(try await world.waitingMoves() == ["INBOX > Archive 7"])
            #expect(UndoService.shared.undoFailureMessage == nil)
        }
    }
}
