/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Why the calendar queue retired a change for good: one case per terminal arm of
/// `AccountManager.drainCalendarQueue`. Stored with the retired row
/// (`PendingCalendarOperation.failureKindKey`), so the inbox can say it in plain words.
enum CalendarFailureKind: String, Sendable, CaseIterable {
    /// The event is gone from the calendar.
    case notFound
    /// The account has not granted calendar access.
    case missingPermission
    /// The calendar account's sign-in was refused.
    case signInFailed
    /// This calendar can't make this change.
    case unsupported
    /// The calendar refused the request as malformed.
    case refused
    /// An edit of every occurrence wrote the series but could not put back everything the write
    /// reset (`CalendarProviderError.seriesPutBackIncomplete`, #718).
    case putBackIncomplete
    /// Not sent: no connection, or an earlier change of the account didn't go through.
    case notSent
    /// The calendar refused the change for now (too many requests, or locked).
    case busy
    /// The mailbox is over its storage quota (`ExchangeCalendarError.mailboxFull`).
    case mailboxFull
    /// It was not known whether the change was made, and the calendar doesn't show it.
    case notShown
    /// It was not known whether the change was made, and the calendar can't be asked.
    case unclear
    /// No failure: it was not known whether the change was made, and it was.
    case made

    /// The plain line the inbox shows for this kind. The stored `failureReason` is text for
    /// the assistant and is never shown, but for `putBackIncomplete`, whose reason is written for
    /// the user (`LateCalendarFailure.outcome`).
    var userReason: String {
        switch self {
        case .notFound: return "The event no longer exists."
        case .missingPermission: return "TabMail doesn't have permission to change this calendar."
        case .signInFailed: return "The calendar account needs you to sign in again."
        case .unsupported: return "This calendar can't make this kind of change."
        case .refused: return "The calendar refused the change."
        case .putBackIncomplete: return "The series was changed, but not everything it had could be restored. Check it in your calendar."
        case .notSent: return "Please ask again."
        case .busy: return "The calendar is busy. Please ask again in a few minutes."
        case .mailboxFull: return "Your Outlook mailbox is full. Please free up space and ask again."
        case .notShown: return "Your calendar doesn't show this change. Please ask again if you still want it."
        case .unclear: return "TabMail couldn't find out whether this was changed. Please look in your calendar."
        case .made: return "It was made."
        }
    }

    /// What the card says of a change that ended so while its tool was waiting, where the reason is the server's code or
    /// the app's own word for the assistant. Nil: the reason is said as it is.
    func cardReason(isCreate: Bool) -> String? {
        switch self {
        case .refused: userReason
        // Nothing is there yet to be gone: the calendar itself wasn't found.
        case .notFound: isCreate ? Self.refused.userReason : userReason
        default: nil
        }
    }
}

/// Why a calendar change is still queued, when the user can do something about it: written on the
/// queued row by the drain's transient arm (`PendingCalendarOperation.waitReasonKey`), so the inbox
/// can say it. The change is still made once the cause is gone (#865).
enum CalendarWaitReason: String, Sendable, CaseIterable {
    /// The mailbox is over its storage quota (`ExchangeCalendarError.mailboxFull`).
    case mailboxFull

    /// The plain line the inbox shows for this reason.
    var userReason: String {
        switch self {
        case .mailboxFull: return "Your Outlook mailbox is full. Free up space and it will go through."
        }
    }
}

/// A queued calendar change waiting for a reason the user can act on.
struct WaitingCalendarChange: Identifiable, Equatable, Sendable {
    /// The `PendingCalendarOperation.id` of the queued operation.
    let id: String
    let title: String
    let reason: CalendarWaitReason

    /// The inbox banner's line.
    var bannerText: String {
        "A calendar change is waiting: \(title). \(reason.userReason)"
    }
}

/// A queued calendar change that failed for good where nobody saw it: after the chat turn
/// that queued it had ended, or in a drain no chat turn started.
struct LateCalendarFailure: Identifiable, Equatable, Sendable {
    /// The `PendingCalendarOperation.id` of the retired operation.
    let id: String
    let title: String
    let kind: CalendarFailureKind
    /// The files of changed occurrences the change saved on this device and could not attach
    /// again (#718, `CalendarPutBackFiles.held`): kept with the row until the user saves or
    /// dismisses them. Empty for any other failure.
    var heldFiles: [PutBackFile] = []
    /// What an edit of every occurrence did not put back after writing the series
    /// (`CalendarFailureKind.putBackIncomplete`): the stored reason, written for the user (which
    /// occurrences and files, a file too large for Outlook). Nil for any other failure.
    var outcome: String?

    /// Whether the change went out before anybody was asked (`PendingCalendarOperation.isUnasked`).
    var isUnasked = false

    /// Whether the row holds saved files, so dismissing it deletes them.
    var holdsFiles: Bool { !heldFiles.isEmpty }

    /// The inbox banner's line.
    var bannerText: String {
        switch kind {
        case .made where isUnasked:
            return "Google deleted \"\(title)\" without asking you. If it had guests, they may have been emailed."
        case .made: return "Your change to \(title) was made."
        case .notShown:
            let line = "Your calendar doesn't show your change to \(title). Please ask again if you still want it."
            return holdsFiles ? "\(line) \(PutBackFile.mayBeMissingMessage(heldFiles.count))" : line
        case .unclear: return "TabMail couldn't find out whether your change to \(title) was made. Please look in your calendar."
        default: break
        }
        if let outcome { return "A calendar change wasn't finished: \(title). \(outcome)" }
        guard holdsFiles else { return "A calendar change couldn't be made: \(title). \(kind.userReason)" }
        return "A calendar change wasn't finished: \(title). \(PutBackFile.notRestoredMessage(heldFiles.count))"
    }
}

/// The calendar changes the inbox shows as failed, read from the database.
///
/// The database is the whole state: a `pendingCalendarOperation` row with status
/// `failed`, a failure kind and no seen mark is a failure nobody has seen. The drain
/// marks a failure the queueing tool's card already showed as seen
/// (`AccountManager.retireAndAnnounce`), so every row shown here is shown once, after a
/// relaunch too, until the user dismisses it. Dismiss deletes the row. Nothing is
/// retried. A row retired by an app version that recorded no kind is not shown.
///
/// It also reads the changes still queued with a wait reason (`waiting`): a queued or in-flight
/// row whose last attempt gave a reason the user can act on, such as a full mailbox (#865).
@MainActor
@Observable
final class LateCalendarFailureStore {
    static let shared = LateCalendarFailureStore()

    /// The failures to show, oldest first.
    private(set) var failures: [LateCalendarFailure] = []

    /// The changes still queued for a reason the user can act on, oldest first. Each goes when its
    /// change is made or fails for good; there is nothing to dismiss.
    private(set) var waiting: [WaitingCalendarChange] = []

    /// Counts reloads, so an older read that finishes last does not overwrite a newer one.
    private var reloadGeneration = 0

    init() {}

    /// Read the failures again from the database.
    func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        let rows: [PendingCalendarOperation]
        let queued: [PendingCalendarOperation]
        do {
            (rows, queued) = try await AppDatabase.dbPool.read { db in
                let failed = try PendingCalendarOperationQueries.failedRows(db)
                let pending = try PendingCalendarOperationQueries.waitingRows(db)
                return (failed, pending)
            }
        } catch {
            BackgroundSyncLogger.logError(
                "[CalendarQueue] could not read failed calendar changes for the inbox: \(error)",
                source: "CalendarQueue")
            return
        }
        guard generation == reloadGeneration else { return }
        failures = rows.compactMap { row in
            // A row holding saved files is shown until the user dismisses it, seen or not: its
            // files are the only copy (#718).
            let held = CalendarPutBackFiles.held(row)
            guard let kind = row.failureKind, !row.failureSeen || !held.isEmpty else { return nil }
            let outcome = kind == .putBackIncomplete ? row.failureReason.flatMap { $0.isEmpty ? nil : $0 } : nil
            return LateCalendarFailure(id: row.id, title: row.eventTitle ?? "(No title)", kind: kind, heldFiles: held, outcome: outcome, isUnasked: row.isUnasked)
        }
        waiting = queued.compactMap { row in
            guard let reason = row.waitReason else { return nil }
            return WaitingCalendarChange(id: row.id, title: row.eventTitle ?? "(No title)", reason: reason)
        }
    }

    /// Dismiss a failure: its row is deleted, so it is not shown again. When the delete
    /// fails the banner stays and the user can dismiss it again. A failure holding saved files
    /// (`holdsFiles`) is dismissed only after the user was warned (the banner's confirmation);
    /// its files are deleted once the row's deletion committed (#718).
    func dismiss(_ failure: LateCalendarFailure) async {
        do {
            try await AppDatabase.dbPool.write { db in
                try PendingCalendarOperationQueries.deleteFailedRow(db, id: failure.id)
            }
        } catch {
            BackgroundSyncLogger.logError(
                "[CalendarQueue] could not dismiss failed calendar change \(failure.id): \(error)",
                source: "CalendarQueue")
            return
        }
        if failure.holdsFiles { CalendarPutBackFiles.remove(opId: failure.id) }
        failures.removeAll { $0.id == failure.id }
    }

    /// The saved files of one calendar operation (#718).
    struct HeldFiles: Sendable {
        let opId: String
        let files: [PutBackFile]
    }

    /// The saved files of every calendar operation of the account `accountId`, whatever its
    /// status: what removing the account deletes. Empty when none, or when the rows can't be read.
    nonisolated static func heldFiles(accountId: String) async -> [HeldFiles] {
        (try? await AppDatabase.dbPool.read { db in try heldFiles(db, accountId: accountId) }) ?? []
    }

    /// `heldFiles(accountId:)` read in `db`, so account removal counts them in its own transaction.
    nonisolated static func heldFiles(_ db: Database, accountId: String) throws -> [HeldFiles] {
        guard !CalendarPutBackFiles.heldOperationIds().isEmpty else { return [] }
        let rows = try PendingCalendarOperationQueries.rowsOfAccount(db, accountId: accountId)
        return rows.compactMap { row in
            let files = CalendarPutBackFiles.held(row)
            return files.isEmpty ? nil : HeldFiles(opId: row.id, files: files)
        }
    }

    /// The number of files `held` names: what the user is warned of, and what account removal
    /// counts again (`AccountManager.removeAccount`).
    nonisolated static func heldFileCount(_ held: [HeldFiles]) -> Int {
        held.reduce(0) { $0 + $1.files.count }
    }

    /// Copies of the saved files `held` under their own names, for the share sheet.
    nonisolated static func exportFiles(_ held: [HeldFiles]) throws -> [URL] {
        try held.flatMap { try CalendarPutBackFiles.exportCopies(of: $0.files, opId: $0.opId) }
    }

    /// Copies of a failure's saved files under their own names, for the share sheet ("Save
    /// File"). Throws when a copy can't be read or written.
    func exportFiles(of failure: LateCalendarFailure) throws -> [URL] {
        try CalendarPutBackFiles.exportCopies(of: failure.heldFiles, opId: failure.id)
    }
}
