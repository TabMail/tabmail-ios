/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The screens (ADR-IOS-115 part 2): a gesture on a row a screen read before its
/// folder's UIDVALIDITY reset never reaches the email the resync re-seated at that
/// id, and the screen shows the true state afterwards (a refused move's row
/// returns; a refused read, flag or tag leaves nothing flipped). Same fixture and
/// wire oracle as the rest of this suite: the real reset reaction, a different
/// email at the shown UID under the new epoch, the oracle on the email shown.
extension FolderResetGenerationTests {

    /// Every gesture the inbox list records on a row.
    enum ListGesture: String, CaseIterable, CustomStringConvertible {
        case archive, delete, move, archiveThread, deleteThread, moveThread
        case toggleRead, markRead, toggleFlag, applyManualTag
        var description: String { rawValue }
        var isMove: Bool {
            switch self {
            case .archive, .delete, .move, .archiveThread, .deleteThread, .moveThread: return true
            case .toggleRead, .markRead, .toggleFlag, .applyManualTag: return false
            }
        }
    }

    private func inboxFolder(_ env: Env) async throws -> Folder {
        try #require(try await env.pool.read { try Folder.fetchOne($0, key: env.inboxFolderId) })
    }

    /// Runs `gesture` on the list row `id`; returns whether the list recorded it
    /// (false or skipped ids mean InboxView shows the row again at once).
    private func perform(_ gesture: ListGesture, on vm: InboxViewModel, id: String, env: Env, stamp: UInt64? = nil) async -> Bool {
        switch gesture {
        case .archive: return vm.archive(id)
        case .delete: return await vm.delete(id)
        case .move: return vm.move(id, toFolderPath: "Archive", stamp: stamp)
        case .archiveThread: return vm.archiveThread([id]).isEmpty
        case .deleteThread: return await vm.deleteThread([id]).isEmpty
        case .moveThread:
            return vm.moveThread([id], toFolderPath: "Archive", accountId: env.accountId, stamp: stamp).isEmpty
        case .toggleRead: vm.toggleRead(id)
        case .markRead: vm.markRead([id])
        case .toggleFlag: vm.toggleFlag(id)
        case .applyManualTag: vm.applyManualTag(id, tag: .reply)
        }
        return true
    }

    /// The row the database holds at the shown id, as the fields a gesture writes.
    private struct RowState: Equatable {
        let folderPath: String
        let isRead: Bool
        let isFlagged: Bool
        let actionTag: ActionTag?
    }

    private func rowState(_ env: Env) async throws -> RowState? {
        try await row(env).map {
            RowState(folderPath: $0.folderPath, isRead: $0.isRead, isFlagged: $0.isFlagged, actionTag: $0.actionTag)
        }
    }

    private func inboxFlags(_ env: Env) -> Set<String> {
        env.server.snapshotMessagesWithFlags(in: "INBOX").first { $0.message.uid == Self.uid }?.flags ?? []
    }

    // MARK: - T1 / T3: the inbox list

    @Test("""
    A list gesture on a row shown before its folder's reset, with no list reload between, never \
    mutates the email re-seated at that id; a refused move is reported so its row returns, and a \
    refused read, flag or tag posts the per-row change that refreshes the row; after a reload the \
    same gesture acts
    """, arguments: ListGesture.allCases, [true, false])
    func listGestureOnAStaleRowNeverMutatesTheReplacement(gesture: ListGesture, reloadedAfterReset: Bool) async throws {
        try await withEnv(accountId: "frg-list-\(gesture)-\(reloadedAfterReset)") { env in
            UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let vm = InboxViewModel(folders: [try await inboxFolder(env)])
            #expect(vm.loadedMessages.contains { $0.id == env.headerId }, "fixture: the list does not show the row")

            try await runReset(env)
            try await expectReseated(env)
            if reloadedAfterReset { await vm.reloadMessages() }
            let before = try #require(try await rowState(env))
            let flagsBefore = inboxFlags(env)
            let tap = MoveRefusalTap(watching: [env.headerId])
            defer { tap.stop() }
            let rowChanges = Mutex<Set<String>>([])
            let observer = NotificationCenter.default.addObserver(
                forName: .messageDataDidChange, object: nil, queue: nil
            ) { note in
                if let id = note.object as? String { rowChanges.withLock { _ = $0.insert(id) } }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            env.server.expectMutation(rfc822MessageId: reloadedAfterReset ? Self.replacementRfc : Self.shownRfc)
            let recorded = await perform(gesture, on: vm, id: env.headerId, env: env)
            try await drainToWire(env)
            for _ in 0..<200 where !reloadedAfterReset && tap.snapshot.isEmpty && rowChanges.withLock({ $0.isEmpty }) {
                await Task.yield()
            }

            #expect(env.server.wrongMessageViolations().isEmpty,
                    "\(gesture): a command reached the wrong email: \(env.server.wrongMessageViolations())")
            let after = try await rowState(env)
            if reloadedAfterReset {
                // Control: the row the list read after the reset is the replacement,
                // and the gesture acts on it, so the refusals below are not a
                // gesture that never ran.
                #expect(recorded, "control: \(gesture) was not recorded")
                #expect(after != before || inboxFlags(env) != flagsBefore,
                        "control: \(gesture) on the row read after the reset changed nothing")
            } else {
                #expect(after == before, "\(gesture): the replacement's row changed: \(String(describing: after))")
                #expect(inboxFlags(env) == flagsBefore && inboxUids(env).contains(Self.uid),
                        "\(gesture): the replacement changed on the server")
                #expect(try await ops(env).isEmpty, "\(gesture): a durable operation was queued for the replacement")
                if gesture.isMove {
                    // T3: reported, so the row InboxView hid at the gesture returns.
                    var dismissed: Set<String> = recorded ? [env.headerId] : []
                    var fading: Set<String> = []
                    MoveRefusalReceiver.apply(tap.snapshot, dismissedMessages: &dismissed, swipeFadingMessages: &fading)
                    #expect(!dismissed.contains(env.headerId), "\(gesture): the refused move's row stays hidden")
                } else if gesture != .markRead {
                    #expect(rowChanges.withLock { $0.contains(env.headerId) },
                            "\(gesture): the refusal posted no per-row change, so the flipped row never refreshes")
                }
            }
        }
    }

    // MARK: - T7: the list's stamp is taken before its read

    @Test("""
    The list's stamp is taken before its full read: a reset that lands during the read refuses the \
    rows that read returned; with no reset there the same gesture is admitted
    """, arguments: [true, false])
    func listStampIsTakenBeforeTheRead(resetDuringRead: Bool) async throws {
        try await withEnv(accountId: "frg-list-read-\(resetDuringRead)") { env in
            UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let vm = InboxViewModel(folders: [try await inboxFolder(env)])
            let folderId = env.inboxFolderId
            InboxViewModel.afterStampBeforeFullReadForTesting = {
                if resetDuringRead { FolderResetGeneration.recordReset(folderId: folderId) }
            }
            defer { InboxViewModel.afterStampBeforeFullReadForTesting = nil }
            await vm.reloadMessages()
            InboxViewModel.afterStampBeforeFullReadForTesting = nil
            #expect(vm.loadedMessages.contains { $0.id == env.headerId }, "fixture: the reload dropped the row")

            #expect(vm.archive(env.headerId), "fixture: the list did not record the archive")
            await AccountManager.shared.awaitWriteQueueDrain()
            let moves = try await ops(env).filter { $0.type == .move }
            if resetDuringRead {
                #expect(moves.isEmpty, "a row read after the stamp but before a reset was admitted")
            } else {
                #expect(!moves.isEmpty, "control: with no reset the archive was refused")
            }
        }
    }

    // MARK: - T2: surfaces that outlive a list reload

    /// A surface held open across the reset.
    enum HeldSurface: String, CaseIterable, CustomStringConvertible {
        case detailArchive, detailMove, detailToggleRead, detailTag, detailMarkReadOnOpen
        case chatSetRead, chatArchive, cardArchive
        case moveSheet, moveSheetThread, labelSheetFromList, labelSheetFromDetail
        var description: String { rawValue }
    }

    @Test("""
    A surface opened before its folder's reset (the email view, the chat, its cards, the Move \
    sheet, the label sheet) never mutates the email re-seated at its id and leaves its own screen \
    as it was; opened after the reset, the same gesture acts
    """, arguments: HeldSurface.allCases, [true, false])
    func heldSurfaceOpenedBeforeTheResetNeverMutatesTheReplacement(surface: HeldSurface, openedBeforeReset: Bool) async throws {
        try await withEnv(accountId: "frg-held-\(surface)-\(openedBeforeReset)") { env in
            UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let label = UserLabel(accountId: env.accountId, providerLabelId: "lbl-held", name: "Held", isSystem: false)
            try await env.pool.write { try label.insert($0) }

            if !openedBeforeReset {
                try await runReset(env)
                try await expectReseated(env)
            }
            // Open the surface: the detail view model takes its stamp at creation;
            // the list's sheets take the list's stamp when they open.
            let shown = try #require(try await row(env))
            let detail = MessageDetailViewModel(messageId: env.headerId, dbPool: env.pool, fetchBodyOverride: { _ in })
            detail._testSeedMessage(shown)
            detail.threadMessages = [shown]
            let list = InboxViewModel(folders: [try await inboxFolder(env)])
            let sheetStamp = list.displayStamp
            let labelModel = UserLabelMenuModel(
                messageSnapshot: MessageSnapshot(from: shown),
                resetStamp: surface == .labelSheetFromDetail ? detail.openStamp : sheetStamp)

            if openedBeforeReset {
                try await runReset(env)
                try await expectReseated(env)
                // The list behind reloads: its later stamp must not reach a sheet
                // opened before.
                await list.reloadMessages()
            }
            let before = try #require(try await rowState(env))
            let flagsBefore = inboxFlags(env)
            env.server.expectMutation(rfc822MessageId: openedBeforeReset ? Self.shownRfc : Self.replacementRfc)

            var recorded = true
            switch surface {
            case .detailArchive: recorded = detail.archive()
            case .detailMove: recorded = detail.move(toFolderPath: "Archive")
            case .detailToggleRead: detail.toggleRead()
            case .detailTag: detail.applyManualTag(shown, tag: .reply)
            case .detailMarkReadOnOpen: await detail.markReadOnOpenIfNeeded()
            case .chatSetRead: detail.setRead([shown], isRead: true)
            case .chatArchive: recorded = !detail.archiveChat([shown]).isEmpty
            case .cardArchive: recorded = detail.archiveMessage(shown)
            case .moveSheet: recorded = list.move(env.headerId, toFolderPath: "Archive", stamp: sheetStamp)
            case .moveSheetThread:
                recorded = list.moveThread([env.headerId], toFolderPath: "Archive", accountId: env.accountId, stamp: sheetStamp).isEmpty
            case .labelSheetFromList, .labelSheetFromDetail: recorded = await labelModel.applyLabel(label)
            }
            try await drainToWire(env)

            #expect(env.server.wrongMessageViolations().isEmpty,
                    "\(surface): a command reached the wrong email: \(env.server.wrongMessageViolations())")
            let labelled = try await env.pool.read {
                try MessageUserLabel.filter(Column("messageId") == env.headerId).fetchCount($0)
            }
            let after = try await rowState(env)
            if openedBeforeReset {
                #expect(after == before, "\(surface): the replacement's row changed: \(String(describing: after))")
                #expect(inboxFlags(env) == flagsBefore && inboxUids(env).contains(Self.uid),
                        "\(surface): the replacement changed on the server")
                #expect(labelled == 0, "\(surface): the replacement was labelled")
                #expect(try await ops(env).isEmpty, "\(surface): a durable operation was queued for the replacement")
                switch surface {
                case .detailArchive, .detailMove, .chatArchive, .cardArchive, .labelSheetFromList, .labelSheetFromDetail:
                    // Refused before anything was shown: the view does not close,
                    // the label's checkmark is reconciled from the database.
                    #expect(!recorded, "\(surface): the refused gesture was reported as done")
                default: break
                }
                // The email screen still shows the email as it was.
                #expect(detail.message?.isRead == shown.isRead && detail.message?.actionTag == shown.actionTag,
                        "\(surface): the email view shows a flip that never happened")
                #expect(detail.threadMessages.first?.folderPath == shown.folderPath
                        && detail.threadMessages.first?.isRead == shown.isRead,
                        "\(surface): the chat shows a card change that never happened")
            } else {
                #expect(recorded, "control: \(surface) was not recorded")
                #expect(after != before || inboxFlags(env) != flagsBefore || labelled > 0,
                        "control: \(surface) opened after the reset changed nothing")
            }
        }
    }

    // MARK: - T3: a card whose queued move a reset refuses goes back

    @Test("""
    A card archived in the chat whose queued move is refused by a reset that lands before it runs \
    goes back to where it was; with no reset the card stays in the archive
    """, arguments: [true, false])
    func refusedCardMoveRestoresTheCard(resetBeforeItRuns: Bool) async throws {
        try await withEnv(accountId: "frg-card-restore-\(resetBeforeItRuns)") { env in
            UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let shown = try #require(try await row(env))
            #expect(!shown.isRead, "fixture: the card must start unread to show the read flip")
            let detail = MessageDetailViewModel(
                messageId: env.headerId, dbPool: env.pool, fetchBodyOverride: { _ in }, observeNotifications: true)
            detail.threadMessages = [shown]

            // Hold the queue so the move runs only after the reset below.
            let (gateStream, gate) = AsyncStream<Void>.makeStream()
            await AccountManager.shared.enqueueWrite {
                var iterator = gateStream.makeAsyncIterator()
                _ = await iterator.next()
            }
            defer { gate.finish() }
            #expect(detail.archiveMessage(shown), "fixture: the card archive was not recorded")
            #expect(detail.threadMessages.first?.folderPath == "Archive" && detail.threadMessages.first?.isRead == true,
                    "fixture: the card was not relabelled at the gesture")
            if resetBeforeItRuns { FolderResetGeneration.recordReset(folderId: env.inboxFolderId) }
            gate.finish()
            await AccountManager.shared.awaitWriteQueueDrain()
            for _ in 0..<200 where resetBeforeItRuns && detail.threadMessages.first?.folderPath != "INBOX" {
                await Task.yield()
            }

            let card = try #require(detail.threadMessages.first)
            let queuedMoves = try await ops(env).filter { $0.type == .move }.count
            if resetBeforeItRuns {
                #expect(card.folderPath == "INBOX" && card.isInInbox && !card.isRead,
                        "the refused card still shows the archive: \(card.folderPath) read=\(card.isRead)")
                #expect(queuedMoves == 0, "the refused move was queued")
            } else {
                #expect(card.folderPath == "Archive", "control: the admitted archive put the card back")
                #expect(queuedMoves > 0, "control: the archive was not queued")
            }
        }
    }
}
