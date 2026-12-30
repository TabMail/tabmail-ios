/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A change to the sidebar's folder set while the real inbox (`InboxView`) applies a reload (ios#1935).
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A reload's diff is applied whole: a folder-set change that lands in the same main-actor turn as
///     the diff never replaces the list under it. (SwiftUI can run a pending `.onChange` synchronously
///     inside an observed write; an `.onChange` of the sidebar's folder set that reset the list did so
///     inside the diff, and the diff's removal pass trapped with an index out of range.)
///  2. The list's folders follow the database, not the sidebar's copy: after that change, the next
///     reload still shows the rows of the folders the database holds.
///  3. A folder the database gains reaches the list on its own (the view model's folder observation),
///     with no other path.
@Suite("Inbox folder change during a reload", .serialized, .processGlobalState)
@MainActor
struct InboxFolderChangeDuringReloadTests {
    nonisolated private static let account = "acc-folder-change-reload"
    nonisolated private static let otherAccount = "acc-folder-change-other"

    @Test("A folder-set change during a reload's diff leaves the diff whole, the list follows the database's folders, and a new folder reaches the list")
    func folderChangeDuringTheDiff() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        try await HostedAccessibility.withAutomation { try await body() }
    }

    private func body() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            InboxViewModel.beforeReloadDiffForTesting = nil
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        // Six rows, newest first; the three oldest leave before the reload, so its diff removes the
        // list's LAST three positions.
        let subjects = (1...6).map { "Folder change row \($0)" }
        var ids: [String] = []
        for (index, subject) in subjects.enumerated() {
            ids.append(try await Self.insertMail(subject, messageId: "fcr-\(index + 1)", account: Self.account,
                                                  date: Date().addingTimeInterval(-Double(index) * 60), pool: pool))
        }
        let folder = try #require(try await pool.read { db in
            try Folder.filter(Column("accountId") == Self.account && Column("role") == FolderRole.inbox.rawValue).fetchOne(db)
        })

        // The seam takes the list on the screen from the first diff, the appear's own, and looks at no other list: one left
        // over from an earlier test hears the same notifications. It counts that list's reload diffs; it changes the
        // sidebar's folders only once armed, after the delete, so the diff it acts in has read after the delete.
        let seam = Seam()
        let store = NavigationStore()
        InboxViewModel.beforeReloadDiffForTesting = { vm in
            if seam.vm == nil { seam.vm = vm }
            guard vm === seam.vm else { return }
            seam.diffs += 1
            guard seam.armed, !seam.hasActed else { return }
            seam.hasActed = true
            store.folders = []
        }
        store.folders = [folder]
        let root = NavigationStack {
            InboxView(title: "Inbox", folders: [folder], selection: .unified(.inbox),
                      selectedMessageId: .constant(nil), pushedMessageId: .constant(nil), replyStartId: .constant(nil))
        }
        .environment(store)
        .environment(\.hasTabMailSession, true)
        let controller = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func shown() -> String { HostedAccessibility.labels(in: controller.view).joined(separator: "\n") }
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await waitUntil { subjects.allSatisfy { shown().contains($0) } }
        try #require(subjects.allSatisfy { shown().contains($0) }, "control: the inbox shows all six rows: \(shown().prefix(600))")

        // The three oldest rows leave; the reload that removes them runs its diff right after the
        // sidebar's folder set changes in the same main-actor turn.
        let leaving = Array(ids.suffix(3))
        let staying = Array(ids.prefix(3))
        // Wait for the appear's own reload diff, so no diff that read before the delete is still due.
        try await waitUntil { seam.diffs > 0 }
        let vm = try #require(seam.vm, "control: the appear's reload reached its diff")
        _ = try await pool.write { db in try MessageHeader.deleteAll(db, keys: leaving) }
        let left = try await pool.read { db in try MessageHeader.filter(keys: leaving).fetchCount(db) }
        try #require(left == 0, "control: the three oldest rows left the database")
        seam.armed = true
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil,
                                        userInfo: [Notification.Name.inboxReloadImmediateKey: true])
        func listed() -> [String] { vm.loadedMessages.map(\.id) }
        try await waitUntil { seam.hasActed && listed() == staying }
        try #require(seam.hasActed, "control: the reload reached its diff")
        #expect(listed() == staying, "the diff is applied whole: the three newest rows, in order: \(listed())")

        // The database still holds the folder: the next reload keeps its rows, whatever the sidebar holds.
        let diffsBefore = seam.diffs
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil,
                                        userInfo: [Notification.Name.inboxReloadImmediateKey: true])
        try await waitUntil { seam.diffs > diffsBefore }
        #expect(seam.diffs > diffsBefore, "control: the next reload reached its diff")
        #expect(vm.folders.map(\.id) == [folder.id], "the list's folders are the database's, not the sidebar's: \(vm.folders.map(\.id))")
        #expect(listed() == staying, "after the next reload the list still shows its folder's rows: \(listed())")

        // A folder the database gains reaches the list through the folder observation alone.
        // The folder and its row land in one write, so the folder's arrival alone must bring the row.
        _ = try FolderEpochTestFixture.makeAccount(id: Self.otherAccount, provider: .gmail, pool: pool)
        let otherSubject = "Folder change other account row"
        let otherRow = Self.mail(otherSubject, messageId: "fcr-other", account: Self.otherAccount, date: Date())
        try await pool.write { db in
            let otherFolder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.otherAccount)
            try otherFolder.insertWithListingCounters(db)
            try otherRow.insert(db)
        }
        try await waitUntil { listed().contains(otherRow.id) }
        #expect(listed().contains(otherRow.id), "the new account's inbox reaches the unified inbox: \(listed())")
        #expect(Set(vm.folders.map(\.accountId)) == [Self.account, Self.otherAccount], "the list's folders gained the new account's inbox")
        try await waitUntil { shown().contains(otherSubject) }
        #expect(shown().contains(otherSubject), "the new account's email is on the screen: \(shown().prefix(600))")
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    private final class Seam {
        var vm: InboxViewModel?
        var diffs = 0
        var armed = false
        var hasActed = false
    }

    private static func insertMail(_ subject: String, messageId: String, account: String, date: Date, pool: DatabasePool) async throws -> String {
        let row = mail(subject, messageId: messageId, account: account, date: date)
        try await pool.write { db in try row.insert(db) }
        return row.id
    }

    private static func mail(_ subject: String, messageId: String, account: String, date: Date) -> MessageHeader {
        var header = MessageHeader(
            messageId: messageId, subject: subject, from: "Sender", fromAddress: "sender@example.com",
            to: "me@example.com", date: date, snippet: "Snippet",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<\(messageId)@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        return header
    }
}
