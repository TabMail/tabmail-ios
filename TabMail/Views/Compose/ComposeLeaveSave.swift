/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Keeps an unfinished email in Drafts when the user leaves the app, so iOS ending the app in the
/// background loses nothing (#2290). It writes what Close would ask to save, through compose's own save
/// (`ComposeDraftSave`), silently: the user sees no message for a save they did not ask for, and the next
/// leave tries a failed one again. The upload waits until the user saves or closes, as after an AI edit
/// (ADR-IOS-126).
///
/// The user has not decided yet, so Close still asks, and its Discard takes the save back (`takeBack`).
///
/// The same save runs when compose is taken away before the user decided, as a tapped notification does when it
/// opens another email (`close`, #2326). Then its upload starts, as after any close.
@MainActor
final class ComposeLeaveSave {
    /// The email as compose holds it now.
    struct Email {
        let draftId: String
        let cursor: ComposeGenerationCursor
        /// The account a new draft is saved under. A row already written stays under its own account: a
        /// From picked since counts only at Save or Send, since moving the draft removes its server copy.
        let accountId: String
        let content: ComposeDraftGuards.Baseline
        let attachments: [DraftAttachment]
        let replyTo: MessageHeader?
        let isForward: Bool
        let isReplyAll: Bool
        /// When these words were taken: a save made since is newer and stays (`DraftStore.applySave`).
        var takenAt = Date().timeIntervalSince1970
    }

    enum Wish {
        case keep(Email)
        /// The email is as it was opened: a save made by leaving goes.
        case takeBack
        case nothing
    }

    /// The row as it was before leaving first wrote it, with its files, which that save replaced.
    private struct Before {
        let row: Draft
        let files: [DraftAttachment]
    }

    /// The last save made by leaving. It is the row on disk only while `isRow` says so: an AI edit saved
    /// since is a newer version, which stays (ADR-IOS-096).
    private struct Kept {
        let email: Email
        let savedAt: Double
        /// nil when there was no row.
        let before: Before?
        /// What that save holds; nil after a Save or Send in vain, whose save holds the words of then.
        let content: ComposeDraftGuards.Baseline?
        /// False when the save is in no list and has no upload yet, because queueing it failed.
        var isQueued: Bool

        func isRow(_ row: Draft?) -> Bool {
            row?.instanceEpoch == email.cursor.newEpoch && row?.updatedAt == savedAt
        }
    }

    private var kept: Kept?
    private var inFlight: Task<Void, Never>?
    /// Save, Send, Discard or Close has settled what happens to the email, or Discard is doing so: nothing is saved
    /// any more, also not when a file arrives late.
    var isDecided = false
    /// Compose holds its one mark in `DraftSessionRegistry`. One never given back only delays the upload to the next
    /// start of the app, where no mark is left.
    var isMarkedOpen = false
    /// The words being saved for composes that were taken away, by draft.
    private static var closing: [String: Task<Void, Never>] = [:]

    /// What leaving does: Close's own decision, without the AI suggestion still on offer and without
    /// files still loading, neither of which is in the email yet.
    static func decision(
        _ current: ComposeDraftGuards.Baseline, loaded: ComposeDraftGuards.Baseline,
        loadedIsUnsaved: Bool, readState: ComposeDraftGuards.ReadState
    ) -> ComposeDraftGuards.CloseAction {
        ComposeDraftGuards.closeDecision(.init(
            readState: readState, loaded: loaded, current: current, loadedIsUnsaved: loadedIsUnsaved,
            hasContent: ComposeDraftGuards.hasContent(
                subject: current.subject, body: current.body, to: current.to, cc: current.cc, bcc: current.bcc,
                toInput: "", ccInput: "", bccInput: "", hasAttachments: !current.attachmentsFingerprint.isEmpty),
            hasUnsettledWork: false))
    }

    /// The user left the app: the words and the files that are in are saved at once, since the app may be
    /// ended while a file still loads, and the rest once it has arrived, also when it does while the first
    /// save still runs. An email that is the same then isn't written again.
    func leave(files: ComposeAttachmentCarryGate, wish: () -> Wish) async {
        await carryOut(wish)
        await files.waitUntilSettled()
        await carryOut(wish, late: true)
    }

    /// Compose was taken away and the user had not decided: the words and the files that are in are saved, `saved`
    /// runs, and then the rest is saved once it has arrived, unless the email was opened again (`DraftStore.admitSave`).
    /// A file that never arrives holds up nothing.
    func close(
        _ draftId: String, cursor: ComposeGenerationCursor, files: ComposeAttachmentCarryGate,
        wish: @escaping () -> Wish, saved: @escaping () -> Void
    ) {
        // Gone already when a Save or Send that still ran has ended in vain.
        let wasGone = cursor.goneSince != nil
        if !wasGone { cursor.goneSince = DraftSessionRegistry.shared.registrationGeneration() }
        // Behind an earlier compose of the same draft: this one may have been taken away while it waited in `closed`.
        let earlier = Self.closing[draftId]
        let words = Task { @MainActor in
            await earlier?.value
            await carryOut(wish, late: wasGone)
            saved()
        }
        Self.closing[draftId] = words
        Task { @MainActor in
            await words.value
            if Self.closing[draftId] == words { Self.closing[draftId] = nil }
            await files.waitUntilSettled()
            await carryOut(wish, late: true)
        }
    }

    /// Reply opens the same draft again: it reads the draft only once the words of the compose before it are in,
    /// or it would start empty and its own Save would be refused as an older one. Nothing in that save waits for the
    /// network, and one that fails ends too: then Reply starts empty.
    static func closed(_ draftId: String) async {
        await closing[draftId]?.value
    }

    /// Save, Send, Close and Discard wait for a save under way, so none decides over a half-written row.
    func settled() async {
        while let running = inFlight { await running.value }
    }

    /// Save or Send wrote the draft over leaving's save (`row` is the draft before it) and then could not queue it.
    /// Compose stays open and the user has still not decided, so Discard takes that save back too.
    func savedInVain(over row: Draft?, savedAt: Double) {
        guard let kept, kept.isRow(row) else { return }
        self.kept = Kept(email: kept.email, savedAt: savedAt, before: kept.before, content: nil, isQueued: kept.isQueued)
    }

    /// `late`: this saves what came in after compose had gone. Only that gives way to a compose opened since: one
    /// opened while the words are being saved waits for them (`closed`).
    private func carryOut(_ wish: () -> Wish, late: Bool = false) async {
        await settled()
        guard !isDecided else { return }
        // No suspension from here to `inFlight`, so no two saves overlap.
        let wish = wish()
        if case .nothing = wish { return }
        let task = Task { @MainActor in
            switch wish {
            case .keep(let email): await keep(email, goneSince: late ? email.cursor.goneSince : nil)
            // Nothing that comes in late takes the words back that were saved as compose went.
            case .takeBack where late && kept?.email.cursor.goneSince != nil: break
            case .takeBack: _ = await takeBack()
            case .nothing: break
            }
            inFlight = nil
        }
        inFlight = task
        await task.value
    }

    private func keep(_ email: Email, goneSince: UInt64?) async {
        // Before the row is read: an upload already queued sends the row as it is then.
        DraftSessionRegistry.shared.holdUploadWhileOpen(email.draftId)
        let row: Draft?
        do { row = try await ComposeDraftSave.readRow(email.draftId) } catch { return }
        let before: Before?
        if let kept, kept.isRow(row) {
            guard kept.content != email.content else {
                if !kept.isQueued, let row {
                    self.kept?.isQueued = await Self.queue(email.draftId, accountId: row.accountId)
                }
                return
            }
            before = kept.before
        } else if let row {
            guard case .success(let files) = await DraftAttachmentStorage.attachments(of: row) else { return }
            before = Before(row: row, files: files)
        } else {
            before = nil
        }
        guard await Self.write(
            email, accountId: row?.accountId ?? email.accountId, attachments: email.attachments, now: email.takenAt,
            fields: .init(
                to: email.content.to, cc: email.content.cc, bcc: email.content.bcc, subject: email.content.subject,
                body: email.content.body, replyTo: email.replyTo, isForward: email.isForward,
                isReplyAll: email.isReplyAll),
            goneSince: goneSince) else { return }
        kept = Kept(
            email: email, savedAt: email.takenAt, before: before, content: email.content,
            isQueued: await Self.queue(email.draftId, accountId: row?.accountId ?? email.accountId))
    }

    /// Puts the draft back as it was before leaving saved it, files included: a draft leaving created
    /// goes. Nothing happens when leaving saved nothing, or when the row has been saved since. Returns why
    /// it could not, and then the saved words stay.
    func takeBack() async -> String? {
        guard let kept else { return nil }
        let email = kept.email
        let row: Draft?
        do { row = try await ComposeDraftSave.readRow(email.draftId) } catch {
            return "The draft could not be verified, so it was not discarded."
        }
        guard let row, kept.isRow(row) else {
            self.kept = nil
            return nil
        }
        if let before = kept.before {
            guard await Self.write(
                email, accountId: row.accountId, attachments: before.files, now: Date().timeIntervalSince1970,
                fields: .init(
                    to: before.row.toArray, cc: before.row.ccArray, bcc: before.row.bccArray,
                    subject: before.row.subject, body: before.row.body, replyTo: nil,
                    isForward: before.row.isForward, isReplyAll: before.row.isReplyAll),
                puttingBack: before.row) else {
                return "The draft could not be put back as it was, so nothing was discarded."
            }
            _ = await Self.queue(email.draftId, accountId: row.accountId)
        } else {
            do {
                try await email.cursor.deleteOwnRow { epoch in
                    try await DraftStore.shared.deleteAsync(id: email.draftId, expectedInstanceEpoch: epoch)
                }
            } catch {
                return "The draft could not be discarded: \(error.localizedDescription)"
            }
            if let dir = row.attachmentsDirName { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        }
        self.kept = nil
        return nil
    }

    /// One save of the draft, or of what it was before (`puttingBack`).
    private static func write(
        _ email: Email, accountId: String, attachments: [DraftAttachment], now: Double, fields: ComposeDraftSave.Fields,
        puttingBack before: Draft? = nil, goneSince: UInt64? = nil
    ) async -> Bool {
        let outcome = await ComposeDraftSave.run(
            draftId: email.draftId, accountId: accountId, attachments: attachments, now: now,
            fields: { _ in fields },
            admit: { draft in
                try await email.cursor.admit { epoch, predecessor in
                    guard let before else {
                        return try await DraftStore.shared.saveAsync(
                            draft, epoch: epoch, expectedPredecessor: predecessor, goneSince: goneSince)
                    }
                    return try await DraftStore.shared.putBackAsync(
                        draft, before: before, epoch: epoch, expectedPredecessor: predecessor)
                }
            })
        guard case .committed = outcome else {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ComposeLeaveSave] not saved for draftId=\(email.draftId): \(outcome)")
            }
            return false
        }
        return true
    }

    /// The draft's place in the Drafts list and its upload, which waits (`holdUploadWhileOpen`).
    private static func queue(_ draftId: String, accountId: String) async -> Bool {
        await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: accountId) == .queued
    }
}
