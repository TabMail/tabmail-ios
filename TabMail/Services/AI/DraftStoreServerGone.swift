/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

extension Draft {
    /// Whether the row is still the version `other` was read from: same generation, same conflict version, same
    /// status and same server address. A newer save (another compose, the agent) changes one of them.
    func isSameVersion(as other: Draft) -> Bool {
        id == other.id
            && accountId == other.accountId
            && instanceEpoch == other.instanceEpoch
            && pushAttemptVersion == other.pushAttemptVersion
            && serverPushStatus == other.serverPushStatus
            && hasSameServerAddress(as: other)
    }

    func hasSameServerAddress(as other: Draft) -> Bool {
        serverDraftId == other.serverDraftId
            && serverDraftFolderPath == other.serverDraftFolderPath
            && serverDraftMessageId == other.serverDraftMessageId
            && serverDraftUidValidity == other.serverDraftUidValidity
    }
}

/// A draft that is gone from the mail server, sent or deleted in another app, is removed on the phone too (#1685).
///
/// Only a draft whose words are all on the server (`"pushed"`) is ever removed here, so nothing the user wrote can
/// be lost by it: were the server's answer wrong, its copy would come back with the next sync and open from there.
/// A draft that never reached the server, or holds newer words, stays until it is uploaded, sent or discarded. So
/// does one that is open, and one an email in the Outbox still needs.
extension DraftStore {

    /// Whether `entry`, a row of the Drafts list, is the server copy this draft records. A Gmail entry is keyed by
    /// the copy's message id, an Outlook one by the draft's id; an IMAP UID names it only under its UIDVALIDITY.
    static func isServerCopy(_ entry: MessageHeader, of draft: Draft) -> Bool {
        guard entry.accountId == draft.accountId, let serverId = draft.serverDraftId, !serverId.isEmpty else { return false }
        if let folderPath = draft.serverDraftFolderPath {
            return entry.folderPath == folderPath && entry.messageId == serverId
                && draft.serverDraftUidValidity != nil && entry.observedUidValidity == draft.serverDraftUidValidity
        }
        return entry.messageId == draft.serverDraftMessageId ?? serverId
    }

    /// Whether the Outbox still holds the draft behind `entry`, a row of the Drafts list: Undo Send and Move to
    /// Drafts bring it back from there, so it isn't deleted meanwhile (#1696).
    static func outboxHoldsDraft(of entry: MessageHeader, among drafts: [Draft], db: Database) throws -> Bool {
        try drafts.contains { draft in
            let isPlaceholder = PendingOperation.draftPlaceholderMessageId(
                draftId: draft.id, instanceEpoch: draft.instanceEpoch) == entry.messageId
            guard isPlaceholder || isServerCopy(entry, of: draft) else { return false }
            return try AccountManager.draftHeldByOutbox(draftId: draft.id, db: db)
        }
    }

    /// After a sync removed `entries` from the Drafts list because the server no longer lists them: asks the server
    /// about each draft behind them, and removes those that are gone. Runs outside the sync's own turn. Whatever
    /// fails here leaves the draft, and its next opening asks again (`ExternalDraftAdoption.refreshBeforeOpen`).
    static func removeDraftsGoneFromServer(
        entries: [MessageHeader], accountId: String, dbPool: PrioritizedDatabase
    ) async {
        guard !entries.isEmpty else { return }
        do {
            let drafts = try await dbPool.read { db in
                try Draft.filter(Column("accountId") == accountId).fetchAll(db)
            }.filter { draft in
                draft.serverPushStatus == "pushed" && entries.contains { isServerCopy($0, of: draft) }
            }
            guard !drafts.isEmpty, let provider = await AccountManager.shared.provider(accountId: accountId) else { return }
            let runtimeKind = AccountManager.draftRuntimeIdentityKind(for: provider)
            for draft in drafts {
                do {
                    guard let identity = priorIdentity(for: draft, runtimeKind: runtimeKind) else { continue }
                    switch try await provider.draftOnServer(identity: identity) {
                    case .gone:
                        _ = try await removeGoneFromServer(draft, dbPool: dbPool)
                    case .held(let messageId?) where messageId != draft.serverDraftMessageId:
                        try await recordServerCopy(messageId, of: draft, dbPool: dbPool)
                    case .held:
                        break
                    }
                } catch {
                    BackgroundSyncLogger.logDebug("[DraftStore] A draft whose entry is gone stays: \(error)")
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[DraftStore] Drafts gone from the server not looked up: \(error)")
        }
    }

    /// Another app saved the draft: remembers the message that holds it now, so that the draft is found again when
    /// that entry goes. The row's time stays: a save older than it is skipped (`applySave`), and an open compose
    /// may be about to write one. So the next opening brings the new words and still shows the old time.
    static func recordServerCopy(
        _ messageId: String, of decided: Draft, dbPool: PrioritizedDatabase
    ) async throws {
        try await dbPool.write { db in
            guard var current = try Draft.fetchOne(db, key: decided.id), current.isSameVersion(as: decided) else { return }
            current.serverDraftMessageId = messageId
            try current.update(db)
        }
    }

    /// Removes `decided`, which the server no longer has, with its chat and its files. False when it
    /// stays: its row changed since `decided` was read, it holds words the server doesn't have, the Outbox needs
    /// it, or it is open (`openHere`: how many of its open composes are the caller's own, still empty). A compose
    /// that opens during the write rolls it back, as in `deleteOrphanedComposeSessions`.
    static func removeGoneFromServer(
        _ decided: Draft, openHere: Int = 0, dbPool: PrioritizedDatabase
    ) async throws -> Bool {
        guard decided.serverPushStatus == "pushed", let epoch = decided.instanceEpoch else { return false }
        let registrationsAtStart = DraftSessionRegistry.shared.registrationGeneration()
        do {
            let removed = try await dbPool.write { db -> Bool in
                guard DraftSessionRegistry.shared.openCount(decided.id) <= openHere,
                      try !AccountManager.draftHeldByOutbox(draftId: decided.id, db: db) else { return false }
                try applyDelete(id: decided.id, expectedInstanceEpoch: epoch, unchangedSince: decided, db: db)
                guard DraftSessionRegistry.shared.registrationGeneration() == registrationsAtStart else {
                    throw ComposeRegisteredDuringEviction()
                }
                return true
            }
            guard removed else { return false }
        } catch is ComposeRegisteredDuringEviction {
            return false
        } catch DraftEpochAdmissionError.staleOrReserved {
            return false
        }
        // A draft taken over from another app keeps its files in a directory of its own.
        for dirName in Set([decided.id, decided.attachmentsDirName ?? decided.id]) {
            DraftAttachmentStorage.deleteAttachments(dirName: dirName)
        }
        BackgroundSyncLogger.logDebug("[DraftStore] Removed a draft that is gone from the server")
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        return true
    }
}
