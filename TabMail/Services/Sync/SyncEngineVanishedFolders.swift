/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// What `SyncEngine.applyFolderList` did with a complete folder list.
struct FolderListApplied: Sendable {
    /// The paths whose fetch the full sync may skip (MODSEQ-unchanged).
    var skippable: Set<String>
    /// The folders the list no longer holds. The caller removes their rows
    /// (`removeVanishedFolders`) and, after its pass's reads, their mail.
    var vanished: [VanishedFolder]
}

/// A folder the server's complete folder list no longer holds: deleted on the
/// server, or renamed by another client (a Gmail label removed, for Gmail).
struct VanishedFolder: Sendable, Equatable {
    let id: String
    let path: String
    let role: FolderRole
}

extension SyncEngine {

    /// Removes the rows of folders a complete folder list dropped, the chat's links into them
    /// first. A folder made again at the same path numbers its mail afresh, and an old link
    /// would then open another email (#941). A stop between the two steps leaves a folder row
    /// with no links, which the next complete list removes; the other order would leave links
    /// nothing drops. Both callers run it straight after `applyFolderList`'s write; with no
    /// folder dropped it does nothing.
    func removeVanishedFolders(_ folders: [VanishedFolder], accountId: String) async throws {
        guard !folders.isEmpty else { return }
        await dropChatLinks(into: folders, accountId: accountId)
        try await dbPool.write { db in try Self.deleteFolderRows(folders, accountId: accountId, db: db) }
    }

    private func dropChatLinks(into folders: [VanishedFolder], accountId: String) async {
        for folder in folders {
            await ChatIdTranslator.shared.purgeMappingsForFolder(accountId: accountId, folderPath: folder.path)
        }
    }

    /// Deletes the folder rows. Their headers stay (`messageHeader` has no foreign key to
    /// `folder`) until `purgeVanishedFolders`.
    nonisolated static func deleteFolderRows(_ folders: [VanishedFolder], accountId: String, db: Database) throws {
        for folder in folders {
            try Folder.deleteOne(db, key: folder.id)
            // A re-created path numbers its mail afresh, so a different email can
            // take either end of an address link into or out of this folder, the
            // same reason a UIDVALIDITY reset forgets them (#1139, #1513). A
            // rolled-back write leaves them forgotten, which only drops a
            // short-lived bridge.
            MessageHeaderRekey.forgetAddressHandoffs(accountId: accountId, folderPath: folder.path)
        }
    }

    /// Purges the mail of folders a complete folder list dropped (#1067). Their
    /// folder rows are already deleted (`removeVanishedFolders`), and `messageHeader`
    /// has no foreign key to `folder`, so without this their rows would stay:
    /// out of every folder view, but still found by search.
    ///
    /// Both callers run it after their own reads (the full sync after its
    /// listings, the change apply after its folders' writes), so that pass's new
    /// mail is never behind it. It runs inside the pass, in the account's turn: a
    /// trigger arriving meanwhile sets the follow-up flag as for any pass.
    ///
    /// Every row goes through the one server-confirmed removal path
    /// (`deleteConfirmedGhostHeadersReportingProtected`) with its protections: a
    /// queued action naming the folder, a just-completed action, an in-flight
    /// send. One write per `SyncConfig.sqlChunkSize` ids, so other writers get in
    /// between. A row a protection keeps, or one a failed write leaves, stays:
    /// fail closed (`IOS-SEARCH-006`). The
    /// re-created-path guard in `applyFolderList` (`recreatedHoldsRows`) keeps
    /// such a row from being taken into a new folder's numbering.
    ///
    /// Each delete is scoped to the vanished folder's `folderId`, so a removed
    /// Gmail label drops only that label's rows and the message stays under its
    /// other labels. `idsAreUniqueInAccount: false` only turns off the
    /// account-wide queued-action shield: a queued action naming the message
    /// under another label does not keep this folder's row, which the server no
    /// longer has.
    func purgeVanishedFolders(_ folders: [VanishedFolder], accountId: String) async {
        for folder in folders {
            do {
                // Index-only (`messageHeader_folderId_messageId`); only for a folder
                // the server's list dropped.
                let ids = try await dbPool.read { db in
                    try String.fetchAll(db, sql: "SELECT messageId FROM messageHeader WHERE folderId = ?",
                                        arguments: [folder.id])
                }
                var removed: [String] = []
                var kept = 0
                for start in stride(from: 0, to: ids.count, by: SyncConfig.sqlChunkSize) {
                    let chunk = Array(ids[start..<min(start + SyncConfig.sqlChunkSize, ids.count)])
                    let result = try await dbPool.write { db in
                        // Read inside the deleting write, as every caller of the
                        // removal path does (issue #106).
                        try Self.deleteConfirmedGhostHeadersReportingProtected(
                            folderId: folder.id, folderPath: folder.path, accountId: accountId,
                            folderRole: folder.role, ids: chunk, idsAreUniqueInAccount: false,
                            recentlyCompleted: AccountManager.shared.liveRecentlyCompleted(), db: db)
                    }
                    removed += result.deleted.map(\.id)
                    // After each write: a later one that fails must not leave this one's content behind (#1445).
                    removeHeadersFromFTS(result.deleted.map(\.id))
                    kept += result.protectedMessageIds.count
                }
                // Recount after removing rows, as the shared removal path
                // (`deleteServerConfirmedDeletions`) does.
                if !removed.isEmpty { await UnreadCountManager.shared.requestRecount(folderId: folder.id) }
                BackgroundSyncLogger.logDebug("[VanishedFolder] \(folder.role) folder: purged \(removed.count) of \(ids.count) rows, \(kept) kept by a protection")
            } catch {
                BackgroundSyncLogger.logDebug("[VanishedFolder] \(folder.role) folder: purge failed, its rows stay: \(error)")
            }
        }
        // Again, now that the mail is gone: until here a search could still find it, and a
        // chat could make a new link to it.
        await dropChatLinks(into: folders, accountId: accountId)
    }
}
