/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One change the queue gave up on because the mail server refused it: every time
/// (`AccountOperationExecutor.settleProviderFailure` at the retry limit, ios#946), or a move once
/// for good (`MoveOutcome.refusedByServer`, ios#2089). One queued operation, on one email or several.
struct RefusedMailChange: Equatable, Sendable {
    /// The gesture, in words: "archive", "mark as read".
    let action: String
    /// The email's subject when the change was on one email the device still holds; else empty.
    let subject: String
    /// How many emails the change was on.
    let emailCount: Int

    /// The change's line: the gesture and the email, or how many emails.
    var line: String {
        if emailCount > 1 { return "\(action) on \(emailCount) emails" }
        return subject.isEmpty ? action : "\(action) on \u{201C}\(subject)\u{201D}"
    }
}

/// The refused changes of one account, shown as one inbox banner with one line per change.
struct RefusedMailChanges: Identifiable, Equatable, Sendable {
    /// The account id.
    let id: String
    var changes: [RefusedMailChange]

    /// The banner's text. `email` is the account's address.
    func bannerText(email: String) -> String {
        guard changes.count > 1 else {
            return "A mail change couldn't be made: \(changes.first?.line ?? ""). The mail server refused the change."
        }
        return (["Mail changes couldn't be made in \(email). The mail server refused them:"]
                + changes.map { "\u{2022} \($0.line)" }).joined(separator: "\n")
    }
}

/// The email changes the inbox shows as refused, kept in memory only (the owner's ruling on
/// ios#946: a warning need not survive a relaunch, and the next sync shows the server's state
/// again anyway). One banner per account; Dismiss clears it.
@MainActor
@Observable
final class RefusedMailChangeStore {
    static let shared = RefusedMailChangeStore()

    /// The accounts with refused changes, in the order their first change was refused.
    private(set) var accounts: [RefusedMailChanges] = []
    /// By account, the subjects shown in its banner, by email id: a later change of the same email
    /// can name a row the device never held (`AccountOperationExecutor.warnRefused`).
    @ObservationIgnored private var shownSubjects: [String: [String: String]] = [:]

    init() {}

    /// The gesture a refused operation of `type` stands for, or nil for one that is no gesture on
    /// an email (a replied or forwarded mark follows a send; a draft is saved or deleted by the
    /// compose screen).
    /// A move says "move" only: its destination path is a provider's folder id on Gmail and
    /// Outlook, not a name the user knows.
    nonisolated static func action(for type: OperationType) -> String? {
        switch type {
        case .archive: return "archive"
        case .delete: return "delete"
        case .move: return "move"
        case .markRead: return "mark as read"
        case .markUnread: return "mark as unread"
        case .markFlagged: return "flag"
        case .markUnflagged: return "unflag"
        case .setTag: return "tag"
        case .removeTag: return "remove tag"
        case .addUserLabel: return "add label"
        case .removeUserLabel: return "remove label"
        case .markReplied, .markForwarded, .saveDraft, .deleteDraft: return nil
        }
    }

    /// Adds one refused change: `subjects` are those of the operation's emails the device still
    /// holds, `emailCount` how many emails it was on, `emailId` the id of a single email where an
    /// id names it in every folder.
    func record(accountId: String, action: String, subjects: [String], emailCount: Int, emailId: String? = nil) {
        guard emailCount > 0 else { return }
        var subject = ""
        if emailCount == 1 {
            subject = subjects.first ?? emailId.flatMap { shownSubjects[accountId]?[$0] } ?? ""
            if let emailId, !subject.isEmpty { shownSubjects[accountId, default: [:]][emailId] = subject }
        }
        let change = RefusedMailChange(action: action, subject: subject, emailCount: emailCount)
        if let index = accounts.firstIndex(where: { $0.id == accountId }) {
            accounts[index].changes.append(change)
        } else {
            accounts.append(RefusedMailChanges(id: accountId, changes: [change]))
        }
    }

    /// Dismiss: the account's banner goes.
    func dismiss(_ entry: RefusedMailChanges) {
        accounts.removeAll { $0.id == entry.id }
        shownSubjects[entry.id] = nil
    }

    func removeAllForTesting() {
        accounts.removeAll()
        shownSubjects.removeAll()
    }
}
