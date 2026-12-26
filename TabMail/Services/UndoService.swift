/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import GRDB

// MARK: - Undoable Action Types

enum UndoableActionType {
    case move(fromPath: String, toPath: String)
}

enum UndoInvocationSource: String, Sendable {
    case compactToast
    case shakeAlert
    case programmatic
}

/// PORT — the reference's command/member Undo shape, adapted from hybrid
/// identity to the one native provider address plus its source epoch.
struct UndoMember: Sendable, Equatable {
    /// The message's address in the folder it is CURRENTLY in. On IMAP a move
    /// changes that address, so this is re-pointed by `rekey` when the drain
    /// finishes the move — it is not a stable identifier and never was.
    private(set) var providerMessageId: String
    let sourceFolderId: String
    let sourceFolderPath: String
    private(set) var sourceObservedUidValidity: Int?
    let sourceIsInInbox: Bool
    let sourceActionTag: ActionTag?
    let sourceTagSortOrder: Int
    /// UI-local only. It authenticates the exact still-present optimistic row;
    /// it is never used as provider identity and is never resurrected. It is
    /// the row's PRIMARY KEY, which the drain's re-key changes — hence `rekey`.
    private(set) var originalHeaderId: String
    /// 🚨 THE CONTENT WITNESS — the only field here that names the MESSAGE
    /// rather than an address, and the only thing that can tell an undo target
    /// apart from an impostor that inherited its address.
    ///
    /// Every other predicate `AccountManager.undoMove` authenticates a member
    /// with — the primary key, `accountId`, `messageId`, `folderPath`,
    /// `folderId` — describes the ADDRESS, and on IMAP the address is a
    /// per-folder UID a UIDVALIDITY turnover reassigns. The reset reaction
    /// purges the folder and step 6 resyncs it, so a DIFFERENT physical message
    /// can legitimately occupy the exact composite id this member names while
    /// the undo stack (in-memory, unaffected by the reaction) still holds it.
    /// All five address predicates then PASS, and the epoch guard passes too
    /// because the impostor's epoch is the FRESH one. Undo would move a message
    /// the user never touched (C3).
    ///
    /// ⚑ REFUSE-ONLY, never a lookup key — this is not the banned mechanism.
    /// ADR-IOS-068/D4 forbids resolving an undo target BY Message-ID (`v2final`'s
    /// `UndoMember.memberIdentity` did exactly that, and `IOS-IMAP-002` records
    /// what a Message-ID `SEARCH` does: it returns every copy and mutates all of
    /// them). The target here is still selected by the recorded address; the
    /// witness can only refuse it.
    ///
    /// `nil` for mail with no usable `Message-ID` — see
    /// `ExpectedMessageIdentity`'s doc for why that population fails OPEN.
    let sourceRfc822MessageId: String?

    /// The epoch under which `originalHeaderId` was proven — the address this
    /// member names NOW, so it follows `rekey`. It is the witness for a member
    /// with no usable Message-ID (`ExpectedMessageIdentity`'s epoch arm): a
    /// UIDVALIDITY turnover that re-seats a different message under that id
    /// gives it a different epoch, and Undo refuses it. Unlike
    /// `sourceObservedUidValidity` it describes where the message IS, not
    /// where it came from.
    private(set) var addressObservedUidValidity: Int?

    /// The archive or delete itself marked this email read (it was unread and
    /// "mark as read on archive & delete" was on), so its Undo marks it unread
    /// again. False for an email already read, for the setting off, and for a
    /// move to a chosen folder: Undo leaves their read state alone.
    let wasMarkedRead: Bool

    /// `marksRead` is the gesture's own snapshot of the setting, the one its
    /// `markReadBeforeRoleMove` uses; `header` is the row as shown before it.
    init(header: MessageHeader, marksRead: Bool = false) {
        wasMarkedRead = marksRead && !header.isRead
        providerMessageId = header.messageId
        sourceFolderId = header.folderId
        sourceFolderPath = header.folderPath
        sourceObservedUidValidity = header.observedUidValidity
        sourceIsInInbox = header.isInInbox
        sourceActionTag = header.actionTag
        sourceTagSortOrder = header.tagSortOrder
        originalHeaderId = header.id
        sourceRfc822MessageId = header.rfc822MessageId
        // The row's epoch proves the address `(folderPath, messageId)`; it is
        // this member's address witness only when `id` names exactly that
        // address. A snapshot whose id was already moved elsewhere carries a
        // source epoch that says nothing about `id`, so it gives no witness.
        addressObservedUidValidity = header.id == MessageIdentity.headerId(
            accountId: header.accountId, folderPath: header.folderPath,
            messageId: header.messageId) ? header.observedUidValidity : nil
    }

    /// Follow the row this member names to the destination address the drain
    /// proved for it. **Only the two ADDRESS fields move.** Everything else on
    /// this member describes where the message came FROM — the folder, epoch,
    /// inbox flag and tag to restore — and undoing the move must still restore
    /// exactly those, so re-keying must not touch them.
    ///
    /// `sourceRfc822MessageId` is deliberately NOT re-keyed either, and for a
    /// stronger reason than the rest: a move changes a message's address, never
    /// its identity. The whole point of the witness is that it is invariant
    /// across exactly the re-addressing this method performs — re-keying it would
    /// make it agree with whatever now sits at the new address, i.e. destroy it.
    mutating func rekey(
        accountId: String,
        newHeaderId: String,
        newProviderMessageId: String,
        newObservedUidValidity: Int?
    ) {
        originalHeaderId = newHeaderId
        providerMessageId = newProviderMessageId
        addressObservedUidValidity = newObservedUidValidity
        // An optimistic inverse deliberately clears the row epoch while it
        // waits for the provider to assign its source-folder UID. When that
        // exact inverse later re-keys back into the command's original source,
        // adopt the corroborated epoch so a subsequent Undo can authenticate
        // the newly-addressed row. A forward re-key into any other folder must
        // never rewrite the source witness.
        let sourceHeaderId = MessageIdentity.headerId(
            accountId: accountId,
            folderPath: sourceFolderPath,
            messageId: newProviderMessageId)
        if sourceObservedUidValidity == nil,
           newHeaderId == sourceHeaderId,
           let newObservedUidValidity,
           newObservedUidValidity > 0 {
            sourceObservedUidValidity = newObservedUidValidity
        }
    }
}

struct UndoAccountCommand: Sendable, Equatable {
    let accountId: String
    let forwardDestinationPath: String
    var members: [UndoMember]
}

struct UndoableAction {
    /// Stable identity for the exact undo state presented to the user. A safe
    /// provider re-key keeps this id; pruning an unsafe member replaces it so a
    /// button captured before the prune can never fall through to altered or
    /// older work.
    var id: UUID
    let type: UndoableActionType
    /// The captured snapshot. Not the undo path's identity — `commands` is —
    /// but `SyncEngine.scheduleMaintenanceInBackground` and
    /// `SyncScheduler` derive `undoProtectedBodyIds` from these ids, so they
    /// have to follow the drain's re-key too or the prune protection silently
    /// starts naming a row that no longer exists.
    var messages: [MessageHeader]
    let originalFolderId: String
    let originalFolderPath: String
    let accountId: String
    let timestamp: Date
    var commands: [UndoAccountCommand]

    init(
        id: UUID = UUID(),
        type: UndoableActionType,
        messages: [MessageHeader],
        originalFolderId: String,
        originalFolderPath: String,
        accountId: String,
        timestamp: Date,
        destinationPaths: [String: String] = [:],
        marksRead: Bool = false
    ) {
        self.id = id
        self.type = type
        self.messages = messages
        self.originalFolderId = originalFolderId
        self.originalFolderPath = originalFolderPath
        self.accountId = accountId
        self.timestamp = timestamp
        switch type {
        case .move(_, let destinationPath):
            // One command per source folder and epoch: `AccountManager.undoMove` moves a command's
            // members back to ONE source, so a move from several folders (a whole chat) undoes as
            // one entry whose commands each restore their own folder. A source folder belongs to
            // one account, so each command names its members' account and, from
            // `destinationPaths` (by account; a move across accounts sends each email to its own
            // account's folder), where they went.
            var commands: [UndoAccountCommand] = []
            var commandIndex: [String: Int] = [:]
            for header in messages {
                let member = UndoMember(header: header, marksRead: marksRead)
                let key = "\(member.sourceFolderId)|\(member.sourceObservedUidValidity.map(String.init) ?? "-")"
                if let index = commandIndex[key] {
                    commands[index].members.append(member)
                } else {
                    commandIndex[key] = commands.count
                    commands.append(UndoAccountCommand(
                        accountId: header.accountId,
                        forwardDestinationPath: destinationPaths[header.accountId] ?? destinationPath,
                        members: [member]))
                }
            }
            self.commands = commands
        }
    }

    /// One undo entry for a gesture whose members went to different folders:
    /// a thread can span accounts, each account's members going to that
    /// account's own folder, and its members can come from different source
    /// folders. `AccountManager.undoMove` restores one account, one
    /// destination and one source folder and epoch at a time, so each such
    /// group is its own command, as `AccountManager.move` gives each its own
    /// operation.
    /// Commands keep the members' first-appearance order. `nil` when there is
    /// nothing to undo.
    init?(
        id: UUID = UUID(),
        moves: [(message: MessageHeader, destinationPath: String)],
        timestamp: Date,
        marksRead: Bool = false
    ) {
        guard let first = moves.first else { return nil }
        self.id = id
        self.type = .move(fromPath: first.message.folderPath, toPath: first.destinationPath)
        self.messages = moves.map(\.message)
        self.originalFolderId = first.message.folderId
        self.originalFolderPath = first.message.folderPath
        self.accountId = first.message.accountId
        self.timestamp = timestamp
        var commands: [UndoAccountCommand] = []
        for move in moves {
            let member = UndoMember(header: move.message, marksRead: marksRead)
            if let index = commands.firstIndex(where: {
                $0.accountId == move.message.accountId
                    && $0.forwardDestinationPath == move.destinationPath
                    && $0.members.first?.sourceFolderId == member.sourceFolderId
                    && $0.members.first?.sourceObservedUidValidity == member.sourceObservedUidValidity
            }) {
                commands[index].members.append(member)
            } else {
                commands.append(UndoAccountCommand(
                    accountId: move.message.accountId,
                    forwardDestinationPath: move.destinationPath,
                    members: [member]))
            }
        }
        self.commands = commands
    }

    var label: String {
        let count = messages.count
        let noun = count == 1 ? "message" : "messages"
        switch type {
        case .move:
            return "Moved \(count) \(noun)"
        }
    }
}

/// A move of emails that can span accounts (a chat, a unified-inbox thread): each account's emails
/// go to that account's folder, and the whole move is ONE undo entry (memory 061). The one place
/// both view models group a move by account and build its undo entry.
extension UndoableAction {
    /// One account's share of a move: its emails and the folder path in that account they go to.
    struct AccountShare {
        let messages: [MessageHeader]
        let toPath: String
    }

    /// `messages` by account, in the order the accounts first appear, each email once.
    static func byAccount(_ messages: [MessageHeader]) -> [[MessageHeader]] {
        var seen = Set<String>()
        var accounts: [String] = []
        var members: [String: [MessageHeader]] = [:]
        for message in messages where seen.insert(message.id).inserted {
            if members[message.accountId] == nil { accounts.append(message.accountId) }
            members[message.accountId, default: []].append(message)
        }
        return accounts.compactMap { members[$0] }
    }

    /// The one undo entry for a move of every share: Undo puts each email back from its own
    /// account's folder to its own source folder. Nil when no share has an email.
    static func move(_ shares: [AccountShare], marksRead: Bool = false) -> UndoableAction? {
        let messages = shares.flatMap(\.messages)
        guard let first = messages.first, let firstPath = shares.first(where: { !$0.messages.isEmpty })?.toPath else { return nil }
        return UndoableAction(
            type: .move(fromPath: first.folderPath, toPath: firstPath), messages: messages,
            originalFolderId: first.folderId,
            originalFolderPath: first.folderPath,
            accountId: first.accountId, timestamp: Date(),
            destinationPaths: Dictionary(
                shares.compactMap { share in share.messages.first.map { ($0.accountId, share.toPath) } },
                uniquingKeysWith: { kept, _ in kept }),
            marksRead: marksRead)
    }
}

// MARK: - Undo Service

@Observable
@MainActor
final class UndoService {
    static let shared = UndoService()

    /// Non-expiring undo stack. Newest at end. Bounded by SyncConfig.undoStackMaxSize.
    private(set) var undoStack: [UndoableAction] = []

    /// The most recent undoable action (top of stack).
    var currentAction: UndoableAction? { undoStack.last }

    /// Whether the undo toast is currently visible. Auto-dismisses after 5s but stack persists.
    /// Shake gesture re-shows the toast and walks back one action.
    private(set) var showToast = false

    private var dismissTask: Task<Void, Never>?
    /// Prevents two controls from consuming the same exact top-of-stack offer
    /// during the short local admission pass. Provider work is never awaited.
    /// The popped action remains reachable until every local inverse admission
    /// finishes. A provider re-key can land in that short window; keeping the
    /// command here lets `applyRekeys` update the exact in-progress address
    /// instead of leaving the queued closure with a deleted primary key.
    private var undoInProgressAction: UndoableAction?
    private var undoInProgressRemainingCommands = 0
    /// Whether any command of the in-progress action moved its members back,
    /// and whether any was refused. An action can hold several commands (a
    /// thread spanning accounts or folders), and `undoMove` restores or refuses
    /// each command whole, so the notice is decided once, after the last one.
    private var undoInProgressRestoredAny = false
    private var undoInProgressRefusedAny = false

    /// Set when `AccountManager.undoMove` refused a move Undo, or a part of
    /// one, whatever the reason, or when one that waited behind its move could
    /// not run (`reportLostUndo`): the refused messages stay where the move put
    /// them. RootView shows it as one short "Couldn't undo" notice;
    /// `dismissUndoFailure()` clears it.
    private(set) var undoFailureMessage: String? {
        didSet {
            BackgroundSyncLogger.logDebug(
                "[UndoNotice] move notice \(oldValue ?? "nil") -> \(undoFailureMessage ?? "nil")")
        }
    }

    static let moveUndoRefusedMessage = "Nothing was moved back."
    /// An Undo that moved some members back and was refused for others.
    static let moveUndoPartlyRefusedMessage = "Some messages were not moved back."

    /// An Undo that waited behind its move, and was shown as taking, could not run after the move
    /// finished: its emails stay where the move put them. The count is this move's own; other
    /// parts of the same Undo may have moved back.
    func reportLostUndo(emailCount: Int) {
        undoFailureMessage = Self.lostUndoMessage(emailCount: emailCount)
    }

    static func lostUndoMessage(emailCount: Int) -> String {
        emailCount == 1 ? "1 email was not moved back." : "\(emailCount) emails were not moved back."
    }

    func dismissUndoFailure() {
        undoFailureMessage = nil
    }
    private var dbPool: PrioritizedDatabase { AppDatabase.dbPool }

    private init() {}

    func push(_ action: UndoableAction) {
        // Development rule 12 — the three `map`s are EAGER, so gating only the
        // `print` would still walk `action.messages` three times and build the
        // interpolated line on every archive, delete and move in a shipping build
        // where the output goes nowhere. The gate has to enclose the arguments.
        if DebugModeManager.isLoggingEnabled() {
            let msgIds = action.messages.map(\.messageId)
            let msgFolderIds = action.messages.map(\.folderId)
            let msgCompositeIds = action.messages.map(\.id)
            BackgroundSyncLogger.logDebug("[UndoStack] PUSH type=\(action.type) msgIds=\(msgIds) folderId=\(msgFolderIds) compositeIds=\(msgCompositeIds) originalFolderId=\(action.originalFolderId) originalFolderPath=\(action.originalFolderPath) accountId=\(action.accountId) stackSize=\(undoStack.count)→\(undoStack.count + 1)")
        }
        undoStack.append(action)
        // Evict oldest if over limit
        if undoStack.count > SyncConfig.undoStackMaxSize {
            let evictCount = undoStack.count - SyncConfig.undoStackMaxSize
            BackgroundSyncLogger.logDebug("[UndoStack] EVICT oldest \(evictCount) actions (stack overflow)")
            undoStack.removeFirst(evictCount)
        }
        // Show toast with auto-dismiss timer
        showToastWithTimer()
        // Dump current DB state for the affected messages.
        //
        // Log-only helper: gate the WHOLE body, not just the emission — the same
        // principle `AccountManagerQueue.logStuckOpDiagnostic` records. What this
        // guard skips is not a `print`, it is one main-actor `dbPool.read` PER
        // MEMBER (200 of them on a bulk archive) plus an unbounded `fetchAll` over
        // every `PendingOperation` row for the account, all of it performed to
        // render output a shipping build cannot show. Gating only the `print`s
        // would leave every one of those reads in place.
        //
        // Nothing below feeds control flow, state or UI: `rows` and `pendingOps`
        // each terminate in a `print`, and the `Task` is discarded. So skipping the
        // whole block is observably identical in production.
        guard DebugModeManager.isLoggingEnabled() else { return }
        let msgIds = action.messages.map(\.messageId)
        Task { @MainActor in
            for msgId in msgIds {
                let rows = try? dbPool.read { db in
                    try MessageHeader
                        .filter(Column("messageId") == msgId && Column("accountId") == action.accountId)
                        .fetchAll(db)
                }
                let rowSummary = rows?.map { "id=\($0.id) folderId=\($0.folderId) folderPath=\($0.folderPath)" } ?? ["<fetch failed>"]
                BackgroundSyncLogger.logDebug("[UndoStack] DB state after push — msgId=\(msgId) rows=[\(rowSummary.joined(separator: ", "))]")
            }
            let pendingOps = try? dbPool.read { db in
                try PendingOperation
                    .filter(Column("accountId") == action.accountId)
                    .fetchAll(db)
            }
            let opsSummary = pendingOps?.map { "id=\($0.id.prefix(8)) type=\($0.type.rawValue) status=\($0.status) msgIds=\($0.messageIds)" } ?? ["<fetch failed>"]
            BackgroundSyncLogger.logDebug("[UndoStack] PendingOps after push — [\(opsSummary.joined(separator: ", "))]")
        }
    }

    /// Follow every stacked member whose row the drain just re-addressed.
    ///
    /// THE ADDRESS PROBLEM, from the undo stack's side: `originalHeaderId` IS
    /// the row's primary key and `providerMessageId` IS its UID, so finishing a
    /// move locally invalidates both for every member of that move. Without
    /// this, `undoMove`'s member authentication looks up a key that no longer
    /// exists and refuses the whole command — the re-key would BREAK undo
    /// instead of enabling it.
    ///
    /// In memory, deliberately: the undo stack is itself in-memory and dies
    /// with the process, so a durable pairing table would outlive the only
    /// thing that consumes it. Nothing here is persisted, and nothing here is
    /// authority for a mutation — `undoMove` re-authenticates the row against
    /// the database before touching anything.
    ///
    /// `preservedIds` is the one ordering exception: an Undo that has already
    /// entered the local FIFO may need its old key long enough to cancel a
    /// deferred successor still stored under that key. Only the in-progress
    /// action is preserved; every stacked action follows the rekey normally.
    func applyRekeys(
        _ moves: MailPointerMoves,
        preservingInProgressMemberIds preservedIds: Set<String> = []
    ) {
        guard !moves.isEmpty else { return }
        for actionIndex in undoStack.indices {
            for messageIndex in undoStack[actionIndex].messages.indices {
                guard let record = moves.row(movedFrom: undoStack[actionIndex].messages[messageIndex].id)
                else { continue }
                undoStack[actionIndex].messages[messageIndex].id = record.newHeaderId
                undoStack[actionIndex].messages[messageIndex].messageId = record.newProviderMessageId
            }
            for commandIndex in undoStack[actionIndex].commands.indices {
                for memberIndex in undoStack[actionIndex].commands[commandIndex].members.indices {
                    let member = undoStack[actionIndex].commands[commandIndex].members[memberIndex]
                    guard let record = moves.row(movedFrom: member.originalHeaderId) else { continue }
                    undoStack[actionIndex].commands[commandIndex].members[memberIndex].rekey(
                        accountId: undoStack[actionIndex].commands[commandIndex].accountId,
                        newHeaderId: record.newHeaderId,
                        newProviderMessageId: record.newProviderMessageId,
                        newObservedUidValidity: record.newObservedUidValidity)
                    // Debug-gated: this witnesses the ordinary drain SUCCESS path
                    // (`AccountManager.publishMoveFinish`), so it fires once per
                    // re-keyed member on every drained move an undo entry names.
                    // `../CLAUDE.md` rule 12 — a new diagnostic must be a no-op in
                    // production. It claims no observability exception: the three
                    // `UNGATED BY DECISION` prints in `AccountManagerQueue` sit on
                    // C3 refusal paths, and that carve-out does not reach a success.
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[UndoStack] REKEY member \(record.oldHeaderId) → \(record.newHeaderId)")
                    }
                }
            }
        }
        if var action = undoInProgressAction {
            for messageIndex in action.messages.indices {
                guard !preservedIds.contains(action.messages[messageIndex].id) else { continue }
                guard let record = moves.row(movedFrom: action.messages[messageIndex].id)
                else { continue }
                action.messages[messageIndex].id = record.newHeaderId
                action.messages[messageIndex].messageId = record.newProviderMessageId
            }
            for commandIndex in action.commands.indices {
                for memberIndex in action.commands[commandIndex].members.indices {
                    let member = action.commands[commandIndex].members[memberIndex]
                    guard !preservedIds.contains(member.originalHeaderId) else { continue }
                    guard let record = moves.row(movedFrom: member.originalHeaderId) else { continue }
                    action.commands[commandIndex].members[memberIndex].rekey(
                        accountId: action.commands[commandIndex].accountId,
                        newHeaderId: record.newHeaderId,
                        newProviderMessageId: record.newProviderMessageId,
                        newObservedUidValidity: record.newObservedUidValidity)
                }
            }
            undoInProgressAction = action
        }
    }

    /// Remove only undo members whose successful forward move changed their
    /// provider address without leaving a safe destination address to target.
    /// Other members in the same command and other actions remain undoable.
    func discardMembers(namedByOldHeaderIds oldHeaderIds: [String]) {
        let discarded = Set(oldHeaderIds)
        guard !discarded.isEmpty, !undoStack.isEmpty else { return }

        // The toast is an offer to undo one exact action state. If pruning
        // changes that state (or removes it), hide the offer instead of letting
        // SwiftUI transparently retarget the same button to an older action.
        let displayedActionID = showToast ? currentAction?.id : nil

        for actionIndex in undoStack.indices {
            let memberCountBefore = undoStack[actionIndex].commands.reduce(0) {
                $0 + $1.members.count
            }
            undoStack[actionIndex].messages.removeAll { discarded.contains($0.id) }
            for commandIndex in undoStack[actionIndex].commands.indices {
                undoStack[actionIndex].commands[commandIndex].members.removeAll {
                    discarded.contains($0.originalHeaderId)
                }
            }
            undoStack[actionIndex].commands.removeAll { $0.members.isEmpty }
            let memberCountAfter = undoStack[actionIndex].commands.reduce(0) {
                $0 + $1.members.count
            }
            if memberCountAfter != memberCountBefore, memberCountAfter > 0 {
                // This is now a different, smaller undo offer. Keep it in the
                // stack for a later shake, but invalidate any captured button.
                undoStack[actionIndex].id = UUID()
            }
        }
        undoStack.removeAll { $0.commands.isEmpty }
        if let displayedActionID, currentAction?.id != displayedActionID {
            hideToast()
        } else if undoStack.isEmpty {
            hideToast()
        }
    }

    func undo(
        expectedActionID: UUID? = nil,
        source: UndoInvocationSource = .programmatic
    ) async {
        guard let top = undoStack.last else {
            BackgroundSyncLogger.logDebug("[UndoStack] UNDO called but stack is empty")
            return
        }
        if DebugModeManager.isLoggingEnabled() {
            let ageMilliseconds = max(
                0,
                Int(Date().timeIntervalSince(top.timestamp) * 1_000)
            )
            let expectedDescription = expectedActionID?.uuidString ?? "nil"
            BackgroundSyncLogger.logDebug(
                "[UndoStack] UNDO invoked source=\(source.rawValue) "
                    + "expected=\(expectedDescription) "
                    + "top=\(top.id.uuidString) ageMs=\(ageMilliseconds)"
            )
        }
        // A tap refused here (a stale control, or another Undo still running)
        // raises no "Couldn't undo" notice. On a double-tap the second tap lands
        // here while the first one is moving the message back, so a notice
        // saying nothing was moved back would be false.
        if let expectedActionID, top.id != expectedActionID {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[UndoStack] Refusing stale Undo control — displayed action changed")
            }
            hideToast()
            return
        }
        // No notice here either: see the comment above.
        guard undoInProgressAction == nil else { return }
        let actionID = top.id

        // Pop the exact action the control displayed BEFORE any suspension.
        // This is the 1.6.38 behaviour: Undo is an immediate latest-stack
        // gesture, never a provider-drain waiter that can fall through to an
        // older action while the newest move is still on the wire.
        guard let action = undoStack.popLast(), action.id == actionID else {
            hideToast()
            return
        }
        undoInProgressAction = action
        undoInProgressRemainingCommands = action.commands.count
        undoInProgressRestoredAny = false
        undoInProgressRefusedAny = false
        if action.commands.isEmpty {
            undoInProgressAction = nil
            return
        }

        let manager = AccountManager.shared
        let originalIds = action.commands.flatMap { $0.members.map(\.originalHeaderId) }
        for command in action.commands {
            for member in command.members {
                manager.retainOverlayEntry(id: member.originalHeaderId)
                manager.registerMutation(
                    id: member.originalHeaderId,
                    mutation: .init(
                        isRead: member.wasMarkedRead ? false : nil,
                        folderId: member.sourceFolderId,
                        folderPath: member.sourceFolderPath,
                        isInInbox: member.sourceIsInInbox,
                        actionTag: .some(member.sourceActionTag)
                    )
                )
                // Counts from the tap, not from the queued work below (#1021).
                if member.wasMarkedRead { UserUnread.note(member.originalHeaderId) }
                BackgroundSyncLogger.logInbox(
                    "[RoleActionTrace] undo phase=overlayRecorded "
                        + "action=\(actionID.uuidString) "
                        + "id=\(member.originalHeaderId) "
                        + "source=\(member.sourceFolderPath) "
                        + manager.roleActionOverlayDiagnostic(
                            id: member.originalHeaderId))
            }
        }
        if !originalIds.isEmpty {
            NotificationCenter.default.post(name: .messagesUndone, object: originalIds)
        }

        for (commandIndex, initialCommand) in action.commands.enumerated() {
            // Append behind the gesture's already-admitted local write, but do
            // not wait for that write or any provider operation to finish.
            await manager.enqueueWriteAfterPriorAdmissions { [manager] in
                let inProgress: @Sendable () async -> UndoAccountCommand? = {
                    await MainActor.run {
                        UndoService.shared.inProgressCommand(
                            actionID: actionID,
                            commandIndex: commandIndex)
                    }
                }
                // Unread BEFORE the move back, as the forward's read went
                // before its move: a move changes the address the change names.
                var markedUnread: [String] = []
                if let command = await inProgress() {
                    markedUnread = await manager.markUnreadBeforeUndoMove(command.members)
                }
                // Read after it: a provider re-key can land while it runs.
                guard let command = await inProgress() else {
                    await MainActor.run {
                        UndoService.shared.finishInProgressCommand(
                            actionID: actionID, restored: nil)
                    }
                    return
                }
                for member in command.members {
                    BackgroundSyncLogger.logInbox(
                        "[RoleActionTrace] undo phase=queuedClosure.begin "
                            + "action=\(actionID.uuidString) "
                            + "id=\(member.originalHeaderId) "
                            + "forwardDestination=\(command.forwardDestinationPath) "
                            + manager.roleActionOverlayDiagnostic(
                                id: member.originalHeaderId))
                }
                let restoredIds = await manager.undoMove(
                    accountId: command.accountId,
                    forwardDestinationPath: command.forwardDestinationPath,
                    members: command.members)
                for member in command.members {
                    BackgroundSyncLogger.logInbox(
                        "[RoleActionTrace] undo phase=undoMove.returned "
                            + "action=\(actionID.uuidString) "
                            + "id=\(member.originalHeaderId) "
                            + "restored=\(restoredIds.contains(member.originalHeaderId)) "
                            + manager.roleActionOverlayDiagnostic(
                                id: member.originalHeaderId))
                }
                for member in initialCommand.members {
                    // An in-flight IMAP outcome took its own extra retain
                    // before returning. Every other outcome has committed or
                    // refused, so this release exposes durable state.
                    manager.releaseOverlayEntry(id: member.originalHeaderId)
                    BackgroundSyncLogger.logInbox(
                        "[RoleActionTrace] undo phase=initialRetainReleased "
                            + "action=\(actionID.uuidString) "
                            + "id=\(member.originalHeaderId) "
                            + manager.roleActionOverlayDiagnostic(
                                id: member.originalHeaderId))
                }
                if restoredIds.isEmpty {
                    // Refused: the emails stay where the move put them, read.
                    if !markedUnread.isEmpty {
                        await manager.markRead(await manager.resolveHeadersForAction(ids: markedUnread))
                    }
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .inboxDataDidChange,
                            object: command.members.map(\.originalHeaderId))
                    }
                }
                await MainActor.run {
                    UndoService.shared.finishInProgressCommand(
                        actionID: actionID, restored: !restoredIds.isEmpty)
                }
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[UndoStack] UNDO admitted action=\(actionID) restored=\(restoredIds.count)")
                }
            }
        }

        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[UndoStack] UNDO displayed action=\(actionID) remainingStack=\(undoStack.count)")
        }

        // If more items on the stack, refresh the toast timer
        if !undoStack.isEmpty {
            showToastWithTimer()
        } else {
            hideToast()
        }
    }

    private func inProgressCommand(
        actionID: UUID,
        commandIndex: Int
    ) -> UndoAccountCommand? {
        guard let action = undoInProgressAction,
              action.id == actionID,
              action.commands.indices.contains(commandIndex)
        else { return nil }
        return action.commands[commandIndex]
    }

    /// `restored` is whether `undoMove` moved this command's members back
    /// (`nil` when the command was gone and nothing was asked). After the last
    /// command, a refusal raises one notice: "nothing" when no command moved
    /// anything back, "some" when others did.
    private func finishInProgressCommand(actionID: UUID, restored: Bool?) {
        guard undoInProgressAction?.id == actionID else { return }
        switch restored {
        case true?: undoInProgressRestoredAny = true
        case false?: undoInProgressRefusedAny = true
        case nil: break
        }
        undoInProgressRemainingCommands -= 1
        if undoInProgressRemainingCommands <= 0 {
            if undoInProgressRefusedAny {
                undoFailureMessage = undoInProgressRestoredAny
                    ? Self.moveUndoPartlyRefusedMessage
                    : Self.moveUndoRefusedMessage
            }
            undoInProgressRemainingCommands = 0
            undoInProgressAction = nil
        }
    }

    /// Dismiss the undo toast only (stack persists for shake-to-undo).
    func dismissToast() {
        hideToast()
    }

    /// Dismiss the undo toast AND clear the entire stack.
    func dismissAll() {
        BackgroundSyncLogger.logDebug("[UndoStack] DISMISS ALL — clearing \(undoStack.count) actions")
        undoStack.removeAll()
        hideToast()
    }

    // MARK: - Private

    private func showToastWithTimer() {
        withAnimation(.easeInOut(duration: 0.25)) {
            showToast = true
        }
        dismissTask?.cancel()
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            hideToast()
        }
    }

    private func hideToast() {
        dismissTask?.cancel()
        dismissTask = nil
        withAnimation(.easeInOut(duration: 0.25)) {
            showToast = false
        }
    }
}
