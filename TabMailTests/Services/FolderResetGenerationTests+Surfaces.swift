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

    /// When the list read the row the gesture acts on, against the reset.
    enum ListView: String, CaseIterable, CustomStringConvertible {
        /// Read before the reset; the gesture runs with no list reload between.
        case shownBeforeReset
        /// Read before the reset; InboxView defers the gesture (`Task { @MainActor in }`
        /// after its animation) and a reload publishes the re-seated row first. The
        /// gesture carries the stamp InboxView read with the row it rendered, never
        /// the list's newer one.
        case deferredAcrossReload
        /// Read after the reset: the row is the re-seated email, and the gesture acts.
        case shownAfterReset
        var description: String { rawValue }
    }

    /// Runs `gesture` on the list row `id` under `stamp`, the stamp the view read
    /// with that row; returns whether the list recorded it (false or skipped ids
    /// mean InboxView shows the row again at once).
    private func perform(_ gesture: ListGesture, on vm: InboxViewModel, id: String, env: Env, stamp: UInt64) async -> Bool {
        switch gesture {
        case .archive: return vm.archive(id, stamp: stamp)
        case .delete: return await vm.delete(id, stamp: stamp)
        case .move: return vm.move(id, toFolderPath: "Archive", stamp: stamp)
        case .archiveThread: return vm.archiveThread([id], stamp: stamp).isEmpty
        case .deleteThread: return await vm.deleteThread([id], stamp: stamp).isEmpty
        case .moveThread:
            return vm.moveThread([id], toFolderPath: "Archive", accountId: env.accountId, stamp: stamp).isEmpty
        case .toggleRead: vm.toggleRead(id, stamp: stamp)
        case .markRead: vm.markRead([id], stamp: stamp)
        case .toggleFlag: vm.toggleFlag(id, stamp: stamp)
        case .applyManualTag: vm.applyManualTag(id, tag: .reply, stamp: stamp)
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
    A list gesture on a row shown before its folder's reset never mutates the email re-seated at \
    that id, also when InboxView defers it past a reload that shows the re-seated email; a refused \
    move is reported so its row returns, and a refused read, flag or tag posts the per-row change \
    that refreshes the row; on a row shown after the reset the same gesture acts
    """, arguments: ListGesture.allCases, ListView.allCases)
    func listGestureOnAStaleRowNeverMutatesTheReplacement(gesture: ListGesture, view: ListView) async throws {
        try await withEnv(accountId: "frg-list-\(gesture)-\(view)") { env in
            UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let vm = InboxViewModel(folders: [try await inboxFolder(env)])
            #expect(vm.loadedMessages.contains { $0.id == env.headerId }, "fixture: the list does not show the row")
            // What InboxView reads in the body evaluation that renders the row.
            let renderedStamp = vm.displayStamp

            try await runReset(env)
            try await expectReseated(env)
            let reloadedAfterReset = view != .shownBeforeReset
            if reloadedAfterReset {
                await vm.reloadMessages()
                #expect(vm.displayStamp != renderedStamp, "fixture: the reload did not take a newer stamp")
            }
            let stamp = view == .shownAfterReset ? vm.displayStamp : renderedStamp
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

            let acts = view == .shownAfterReset
            env.server.expectMutation(rfc822MessageId: acts ? Self.replacementRfc : Self.shownRfc)
            let recorded = await perform(gesture, on: vm, id: env.headerId, env: env, stamp: stamp)
            try await drainToWire(env)
            for _ in 0..<200 where !acts && tap.snapshot.isEmpty && rowChanges.withLock({ $0.isEmpty }) {
                await Task.yield()
            }

            #expect(env.server.wrongMessageViolations().isEmpty,
                    "\(gesture): a command reached the wrong email: \(env.server.wrongMessageViolations())")
            let after = try await rowState(env)
            if acts {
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

            #expect(vm.archive(env.headerId, stamp: vm.displayStamp), "fixture: the list did not record the archive")
            await AccountManager.shared.awaitWriteQueueDrain()
            let moves = try await ops(env).filter { $0.type == .move }
            if resetDuringRead {
                #expect(moves.isEmpty, "a row read after the stamp but before a reset was admitted")
            } else {
                #expect(!moves.isEmpty, "control: with no reset the archive was refused")
            }
        }
    }

    @Test("""
    The list's stamp is the one its last applied full read took, never a max: an older read applied \
    after a newer one lowers it, so the rows that read returned refuse
    """)
    func anOlderReadAppliedLastLowersTheListStamp() async throws {
        try await withEnv(accountId: "frg-list-never-max") { env in
            UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            let vm = InboxViewModel(folders: [try await inboxFolder(env)])
            let folderId = env.inboxFolderId
            let olderStamp = FolderResetGeneration.current()
            // The reload takes its stamp; during its read a reset lands and a
            // synchronous full read (resetMessages) applies the newer stamp first.
            InboxViewModel.afterStampBeforeFullReadForTesting = {
                FolderResetGeneration.recordReset(folderId: folderId)
                vm.resetMessages()
            }
            defer { InboxViewModel.afterStampBeforeFullReadForTesting = nil }
            await vm.reloadMessages()
            InboxViewModel.afterStampBeforeFullReadForTesting = nil
            #expect(vm.loadedMessages.contains { $0.id == env.headerId }, "fixture: the reload dropped the row")
            #expect(vm.displayStamp == olderStamp, "the list kept the newer stamp after applying the older read")

            #expect(vm.archive(env.headerId, stamp: vm.displayStamp), "fixture: the list did not record the archive")
            await AccountManager.shared.awaitWriteQueueDrain()
            let moves = try await ops(env).filter { $0.type == .move }
            #expect(moves.isEmpty, "a row from a read stamped before the reset was admitted")
        }
    }

    // MARK: - T2: surfaces that outlive a list reload

    /// A surface held open across the reset.
    enum HeldSurface: String, CaseIterable, CustomStringConvertible {
        case detailArchive, detailMove, detailToggleRead, detailTag, detailMarkReadOnOpen
        /// The open's mark-as-read before the email view has its row: it reads it.
        case detailMarkReadOnOpenResolved
        case chatSetRead, chatArchive, cardArchive, cardToggleRead
        case moveSheet, moveSheetThread, labelSheetFromList, labelSheetFromDetail
        var description: String { rawValue }
        /// A gesture on one of the chat's cards: the chat is opened on another email
        /// and shows the row as a thread card, as a thread load leaves it (the
        /// opened email is never also a card). Every other surface shows the row as
        /// the opened email.
        var isCard: Bool {
            switch self {
            case .chatSetRead, .chatArchive, .cardArchive, .cardToggleRead: return true
            default: return false
            }
        }
    }

    /// An id in a folder that never resets, with no row: the email a chat is opened on
    /// when the gesture is on one of its cards.
    private func openedElsewhereId(_ env: Env) -> String {
        MessageIdentity.headerId(accountId: env.accountId, folderPath: "Archive", messageId: "77")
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
            // the list's sheets take the stamp the list read with the row.
            let shown = try #require(try await row(env))
            let detail = MessageDetailViewModel(
                messageId: surface.isCard ? openedElsewhereId(env) : env.headerId,
                dbPool: env.pool, fetchBodyOverride: { _ in })
            if surface.isCard {
                detail.threadMessages = [shown]
            } else if surface != .detailMarkReadOnOpenResolved {
                detail._testSeedMessage(shown)
            }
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
            let shownCard = detail.threadMessages.first?.id
            #expect(!surface.isCard || shownCard == env.headerId, "fixture: the chat does not show the card")
            let before = try #require(try await rowState(env))
            let flagsBefore = inboxFlags(env)
            env.server.expectMutation(rfc822MessageId: openedBeforeReset ? Self.shownRfc : Self.replacementRfc)

            var recorded = true
            switch surface {
            case .detailArchive: recorded = detail.archive()
            case .detailMove: recorded = detail.move(toFolderPath: "Archive")
            case .detailToggleRead: detail.toggleRead()
            case .detailTag: detail.applyManualTag(shown, tag: .reply)
            case .detailMarkReadOnOpen, .detailMarkReadOnOpenResolved: await detail.markReadOnOpenIfNeeded()
            case .chatSetRead: detail.setRead([shown], isRead: true)
            case .chatArchive: recorded = !detail.archiveChat([shown]).isEmpty
            case .cardArchive: recorded = detail.archiveMessage(shown)
            case .cardToggleRead: detail.toggleReadForThread(shown)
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
                // The screen still shows the email as it was: the opened email, or the card.
                let opened = detail.message ?? shown
                let card = detail.threadMessages.first ?? shown
                #expect(opened.isRead == shown.isRead && opened.actionTag == shown.actionTag,
                        "\(surface): the email view shows a flip that never happened")
                #expect(card.folderPath == shown.folderPath && card.isRead == shown.isRead,
                        "\(surface): the chat shows a card change that never happened")
            } else {
                #expect(recorded, "control: \(surface) was not recorded")
                #expect(after != before || inboxFlags(env) != flagsBefore || labelled > 0,
                        "control: \(surface) opened after the reset changed nothing")
            }
        }
    }

    // MARK: - A copy in a reset folder keeps its read state

    @Test("""
    Reading an email the email view opened in a folder that never reset leaves its copy in a \
    folder reset since the view opened as it was on screen, and never reaches the email re-seated \
    at the copy's id; with no reset the copy is read with it
    """, arguments: [true, false])
    func aCopyInAResetFolderKeepsItsReadState(copyFolderWasReset: Bool) async throws {
        let archiveUid = 7
        try await withEnv(
            accountId: "frg-copy-\(copyFolderWasReset)",
            archive: [FakeIMAPServer.makeMessage(uid: archiveUid, rfc822Text: Self.rfc822(messageId: Self.shownRfc))]
        ) { env in
            clearOverlay()
            // The same email delivered twice: the opened one in Archive, its copy the shown INBOX row.
            var opened = MessageHeader(
                messageId: String(archiveUid), subject: "shown", from: "Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com",
                date: Date(), snippet: "shown",
                folderId: "\(env.accountId):Archive", accountId: env.accountId, folderPath: "Archive",
                isInInbox: false)
            opened.rfc822MessageId = "<\(Self.shownRfc)>"
            opened.headerComplete = true
            opened.observedUidValidity = Self.newEpoch
            let toInsert = opened
            try await env.pool.write { try toInsert.insert($0) }
            let copy = try #require(try await row(env))
            #expect(!opened.isRead && !copy.isRead, "fixture: both start unread")

            let detail = MessageDetailViewModel(messageId: opened.id, dbPool: env.pool, fetchBodyOverride: { _ in })
            detail._testSeedMessage(opened)
            detail._testSeedThreadCopies([copy])
            if copyFolderWasReset {
                try await runReset(env)
                try await expectReseated(env)
            }
            let before = try #require(try await rowState(env))
            let flagsBefore = inboxFlags(env)
            env.server.expectMutation(rfc822MessageId: Self.shownRfc)

            detail.toggleRead()
            if copyFolderWasReset {
                try await drainToWire(env)
            } else {
                // No reset: the copy's row still carries the epoch the server no
                // longer has, so only the screen is checked.
                await AccountManager.shared.awaitWriteQueueDrain()
            }

            #expect(detail.message?.isRead == true, "fixture: the opened email was not read")
            let shownCopy = try #require(detail.threadCopies.first)
            if copyFolderWasReset {
                #expect(!shownCopy.isRead, "the copy in the reset folder shows a read that never reached it")
                #expect(env.server.wrongMessageViolations().isEmpty,
                        "a command reached the wrong email: \(env.server.wrongMessageViolations())")
                #expect(try await rowState(env) == before && inboxFlags(env) == flagsBefore,
                        "the email re-seated at the copy's id changed")
            } else {
                #expect(shownCopy.isRead, "control: the copy was not read with the opened email")
            }
        }
    }

    // MARK: - T3: a move whose queued write a reset refuses goes back

    /// What the email view shows the moved email as.
    enum RefusedMoveView: String, CaseIterable, CustomStringConvertible {
        /// A thread card in the chat: it goes back to its folder, tag and read state.
        case card
        /// The opened email: its mark-as-read on archive flips back.
        case openedEmail
        /// A card while a preview (Quick Look) is open: it goes back when the preview closes.
        case cardUnderPreview
        var description: String { rawValue }
    }

    @Test("""
    An archive in the email view whose queued move is refused by a reset that lands before it runs \
    puts back what the view showed (a card's folder and read state, the opened email's read state), \
    after an open preview closes; with no reset the archive stands
    """, arguments: RefusedMoveView.allCases, [true, false])
    func refusedMoveRestoresWhatTheViewShows(view: RefusedMoveView, resetBeforeItRuns: Bool) async throws {
        try await withEnv(accountId: "frg-restore-\(view)-\(resetBeforeItRuns)") { env in
            UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            defer { PreviewFreezeGate.shared.end() }
            var shown = try #require(try await row(env))
            #expect(!shown.isRead, "fixture: the email must start unread to show the read flip")
            if view != .openedEmail {
                // A tagged card, so the archive's tag clear shows and must go back.
                shown.actionTag = .reply
                shown.tagSortOrder = ActionTag.reply.sortOrder
            }
            let detail = MessageDetailViewModel(
                messageId: view == .openedEmail ? env.headerId : openedElsewhereId(env),
                dbPool: env.pool, fetchBodyOverride: { _ in }, observeNotifications: true)
            if view == .openedEmail {
                detail._testSeedMessage(shown)
            } else {
                detail.threadMessages = [shown]
            }
            /// The row the view shows for the moved email.
            @MainActor func shownRow() -> MessageHeader? {
                view == .openedEmail ? detail.message : detail.threadMessages.first
            }

            // Hold the queue so the move runs only after the reset below.
            let (gateStream, gate) = AsyncStream<Void>.makeStream()
            await AccountManager.shared.enqueueWrite {
                var iterator = gateStream.makeAsyncIterator()
                _ = await iterator.next()
            }
            defer { gate.finish() }
            let recorded = view == .openedEmail ? detail.archive() : detail.archiveMessage(shown)
            #expect(recorded, "fixture: the archive was not recorded")
            let atGesture = try #require(shownRow())
            #expect(atGesture.isRead, "fixture: the archive did not mark the email read on screen")
            if view != .openedEmail {
                #expect(atGesture.folderPath == "Archive" && atGesture.actionTag == nil,
                        "fixture: the card was not relabelled at the gesture")
            }
            if view == .cardUnderPreview { PreviewFreezeGate.shared.begin() }
            if resetBeforeItRuns { FolderResetGeneration.recordReset(folderId: env.inboxFolderId) }
            gate.finish()
            await AccountManager.shared.awaitWriteQueueDrain()
            if view == .cardUnderPreview {
                for _ in 0..<50 { await Task.yield() }
                let duringPreview = shownRow()
                #expect(duringPreview == atGesture, "the card changed while the preview was open")
                PreviewFreezeGate.shared.end()
            }
            for _ in 0..<200 where resetBeforeItRuns && shownRow()?.isRead != false {
                await Task.yield()
            }

            let after = shownRow()
            let queuedMoves = try await ops(env).filter { $0.type == .move }.count
            if resetBeforeItRuns {
                let shownAfter = try #require(after, "the view lost the email")
                #expect(!shownAfter.isRead, "the refused archive's read flip stays on screen")
                if view != .openedEmail {
                    #expect(shownAfter.folderPath == "INBOX" && shownAfter.isInInbox,
                            "the refused card still shows the archive: \(shownAfter.folderPath)")
                    #expect(shownAfter.actionTag == .reply && shownAfter.tagSortOrder == ActionTag.reply.sortOrder,
                            "the refused card lost its tag")
                }
                #expect(queuedMoves == 0, "the refused move was queued")
            } else {
                // The opened email's row moves with the admitted archive, so only
                // a card is checked on screen.
                if view != .openedEmail {
                    let card = try #require(after, "control: the chat lost the card")
                    #expect(card.folderPath == "Archive" && card.isRead,
                            "control: the admitted archive put the card back")
                }
                #expect(queuedMoves > 0, "control: the archive was not queued")
            }
        }
    }

    @Test("""
    Two pending moves of one card keep the row from before the first: a refusal puts that row \
    back, at once and when an open preview closes
    """, arguments: [false, true])
    func twoPendingMovesOfOneCardPutBackTheFirstRow(underPreview: Bool) async throws {
        try await withEnv(accountId: "frg-two-moves-\(underPreview)") { env in
            UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)
            clearOverlay()
            defer { PreviewFreezeGate.shared.end() }
            let shown = try #require(try await row(env))
            #expect(!shown.isRead && shown.folderPath == "INBOX", "fixture: the card must start unread in the inbox")
            let detail = MessageDetailViewModel(
                messageId: openedElsewhereId(env), dbPool: env.pool, fetchBodyOverride: { _ in },
                observeNotifications: true)
            detail.threadMessages = [shown]

            // Hold the queue: both moves stay pending while the refusals arrive.
            let (gateStream, gate) = AsyncStream<Void>.makeStream()
            await AccountManager.shared.enqueueWrite {
                var iterator = gateStream.makeAsyncIterator()
                _ = await iterator.next()
            }
            defer { gate.finish() }
            #expect(detail.archiveMessage(shown), "fixture: the archive was not recorded")
            let archived = try #require(detail.threadMessages.first)
            #expect(archived.folderPath == "Archive" && archived.isRead, "fixture: the card was not relabelled")
            if underPreview {
                // The archive's refusal arrives under the preview and waits for it.
                PreviewFreezeGate.shared.begin()
                detail.restoreRefusedMoves([env.headerId])
            }
            #expect(detail.deleteMessage(archived), "fixture: the second move was not recorded")
            detail.restoreRefusedMoves([env.headerId])
            if underPreview {
                PreviewFreezeGate.shared.end()
                for _ in 0..<200 where detail.threadMessages.first?.folderPath != "INBOX" {
                    await Task.yield()
                }
            }

            let card = try #require(detail.threadMessages.first)
            #expect(card.folderPath == "INBOX" && !card.isRead,
                    "the card shows a row from after the first move: \(card.folderPath) read=\(card.isRead)")

            // Let the held moves run before the environment is torn down.
            FolderResetGeneration.recordReset(folderId: env.inboxFolderId)
            gate.finish()
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }
}
