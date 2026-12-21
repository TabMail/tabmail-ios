/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A read or flag made while an IMAP move is pending (#939). Until the move is answered, the moved
/// row in its new folder still carries its source UID and no epoch, so action admission
/// (`admittedOrdinaryActionTargets`) refuses it: that UID may name a different email there. The
/// change is not dropped: the row is shown as the user set it, and the change is held in memory,
/// tied to that email (`heldFlagChanges`, keyed by the row's id), until the move's COPYUID proves
/// the email's new address. It is then sent through the ordinary path, ahead of any move held
/// behind the same move (read-then-move order). Never sent to an unproven address, and never to a
/// row that is not the email it was made on (checked by Message-ID when it is used). Not covered:
/// a server that names no new address, the app ending before the move is answered, and an email
/// with no Message-ID (its change is not held, as before); the read or flag is then not sent, and
/// the folder shows the server's state at its next listing.
extension AccountManager {
    /// The members of `msgs` admission refused that wait for their move's new address: the row
    /// sits in a folder other than the one its id names (an optimistic IMAP move keeps the source
    /// id until the move re-keys it), with no epoch, and has a Message-ID to tie the change to. A
    /// change held on a row no move retires is never sent.
    nonisolated static func waitingForMoveAddress(
        _ msgs: [MessageHeader], admitted: [MessageHeader]
    ) -> [MessageHeader] {
        let admittedIds = Set(admitted.map(\.id))
        return msgs.filter { message in
            !admittedIds.contains(message.id)
                && message.observedUidValidity == nil
                && ExpectedMessageIdentity(header: message) != nil
                && message.id != MessageIdentity.headerId(
                    accountId: message.accountId, folderPath: message.folderPath,
                    messageId: message.messageId)
        }
    }

    /// Holds the read or flag just set on `messages` until their moves prove the new addresses,
    /// tied to each email. A later change of the same kind on the same email replaces an earlier
    /// one: the latest gesture wins. A change held for a different email at that id is replaced.
    func holdUntilMoveAddressed(_ messages: [MessageHeader], read: Bool? = nil, flagged: Bool? = nil) {
        for message in messages {
            guard let identity = ExpectedMessageIdentity(header: message) else { continue }
            var change = heldFlagChanges[message.id].flatMap { $0.identity == identity ? $0 : nil }
                ?? HeldFlagChange(identity: identity)
            if let read { change.read = read }
            if let flagged { change.flagged = flagged }
            heldFlagChanges[message.id] = change
            BackgroundSyncLogger.logInbox(
                "[RoleActionTrace] manager held.flag id=\(message.id) "
                    + "read=\(change.read.map(String.init) ?? "-") flagged=\(change.flagged.map(String.init) ?? "-")")
        }
    }

    /// An ordinary read or flag on `ids` was just queued: an older held change of the same kind
    /// there would undo it when sent, so it is forgotten.
    func forgetHeld(_ ids: [String], read: Bool = false, flagged: Bool = false) {
        guard !heldFlagChanges.isEmpty else { return }
        for id in ids {
            guard var change = heldFlagChanges[id] else { continue }
            if read { change.read = nil }
            if flagged { change.flagged = nil }
            heldFlagChanges[id] = change.read == nil && change.flagged == nil ? nil : change
        }
    }

    /// The drain's step after a move retired with `result`: the held reads and flags first, so a
    /// read reaches the email before a move held behind the same move takes it elsewhere, then
    /// those held moves.
    func publishMoveFollowers(after retired: PendingOperation, result: MoveFinishResult) async {
        await sendHeldFlagChanges(after: retired, result: result)
        await materializeDeferredMoveSuccessors(after: retired, result: result)
    }

    /// The drain's step after a move left the queue with no result: the moves held behind it are
    /// dropped, and the held reads and flags go to wherever its emails are now.
    func releaseMoveFollowers(of op: PendingOperation) async {
        dropDeferredMoveSuccessors(for: op.id)
        await sendHeldFlagChanges(after: op, result: .empty)
    }

    /// `retired`, a move, has left the queue: sends the changes held on its members. A member the
    /// move re-keyed with a provider-proven address (`result.applied`) gets its change at that
    /// address, checked as `materializeDeferredMoveSuccessors` checks it; any other member gets it
    /// at whatever address its row has now (back in the source after a move retired with no
    /// result), and is dropped if admission still refuses it. Queued behind every earlier
    /// admission, and called before the deferred successors are, so a held read reaches the
    /// email before a move held behind the same move takes it elsewhere.
    func sendHeldFlagChanges(after retired: PendingOperation, result: MoveFinishResult) async {
        // Every move kind: archive and delete are moves too.
        guard [.archive, .delete, .move].contains(retired.type), !heldFlagChanges.isEmpty else { return }
        var held: [(id: String, change: HeldFlagChange)] = []
        for providerId in retired.messageIds {
            let id = MessageIdentity.headerId(
                accountId: retired.accountId, folderPath: retired.folderPath, messageId: providerId)
            if let change = heldFlagChanges.removeValue(forKey: id) { held.append((id, change)) }
        }
        guard !held.isEmpty else { return }
        let proven = Dictionary(
            result.applied.filter(\.carriesProviderAuthority).map { ($0.oldHeaderId, $0) },
            uniquingKeysWith: { first, _ in first })
        let destinationPath = retired.destinationPath
        // No reset-generation stamp, as for the deferred successors: the address is the one the
        // provider just proved, not a row someone was shown.
        await FolderResetGeneration.$gestureStamp.withValue(nil) {
            await enqueueWriteAfterPriorAdmissions { [self, held, proven, destinationPath] in
                await sendHeld(held, proven: proven, destinationPath: destinationPath)
            }
        }
    }

    /// After a move or an Undo touched `ids`: a held change on a row it put back where it came
    /// from (a cancelled queued move) is sent now, through the ordinary path. A row still waiting
    /// for its move's address is held again.
    func resendHeldFlagChanges(ofHeaderIds ids: [String]) async {
        var held: [(id: String, change: HeldFlagChange)] = []
        for id in ids {
            if let change = heldFlagChanges.removeValue(forKey: id) { held.append((id, change)) }
        }
        guard !held.isEmpty else { return }
        let rows = Dictionary(
            await resolveHeadersForAction(ids: held.map(\.id)).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for (id, change) in held {
            guard let row = rows[id], change.identity.matches(row) else {
                BackgroundSyncLogger.logInbox("[RoleActionTrace] manager held.flag.refused id=\(id)")
                continue
            }
            await apply(change, to: row, holdingDuringMove: true)
        }
    }

    private func sendHeld(
        _ held: [(id: String, change: HeldFlagChange)],
        proven: [String: HeaderRekeyRecord], destinationPath: String?
    ) async {
        let targetIds = held.map { proven[$0.id]?.newHeaderId ?? $0.id }
        let rows = Dictionary(
            await resolveHeadersForAction(ids: targetIds).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for (id, change) in held {
            if let record = proven[id] {
                guard let row = rows[record.newHeaderId],
                      change.identity.matches(row),
                      row.folderPath == destinationPath,
                      row.messageId == record.newProviderMessageId,
                      // The address the provider proved, not a different email an id reset has
                      // since re-seated at that id.
                      row.observedUidValidity == record.newObservedUidValidity
                else {
                    BackgroundSyncLogger.logInbox("[RoleActionTrace] manager held.flag.refused id=\(id)")
                    continue
                }
                await apply(change, to: row, holdingDuringMove: false)
            } else if let row = rows[id], change.identity.matches(row) {
                await apply(change, to: row, holdingDuringMove: false)
            } else {
                BackgroundSyncLogger.logInbox("[RoleActionTrace] manager held.flag.refused id=\(id)")
            }
        }
    }

    private func apply(_ change: HeldFlagChange, to row: MessageHeader, holdingDuringMove: Bool) async {
        BackgroundSyncLogger.logInbox(
            "[RoleActionTrace] manager held.flag.send id=\(row.id) "
                + "read=\(change.read.map(String.init) ?? "-") flagged=\(change.flagged.map(String.init) ?? "-")")
        if let read = change.read {
            if read {
                await markRead([row], holdingDuringMove: holdingDuringMove)
            } else {
                await markUnread([row], holdingDuringMove: holdingDuringMove)
            }
        }
        if let flagged = change.flagged {
            await markFlagged([row], flagged: flagged, holdingDuringMove: holdingDuringMove)
        }
    }

    #if DEBUG
    func heldFlagChangesForTesting() -> [String: HeldFlagChange] { heldFlagChanges }

    func clearHeldFlagChangesForTesting() { heldFlagChanges.removeAll() }
    #endif
}
