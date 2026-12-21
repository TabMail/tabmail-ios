/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One email change the queue gave up on because the mail server refused it every time
/// (`AccountOperationExecutor.settleProviderFailure` at the retry limit, ios#946).
struct RefusedMailChange: Equatable, Sendable {
    /// The gesture, in words: "archive", "mark as read".
    let action: String
    /// The email's subject; empty when the email is no longer held.
    let subject: String
}

/// The refused changes of one account, shown as one inbox banner: the change itself when
/// there is one, a count when several failed together.
struct RefusedMailChanges: Identifiable, Equatable, Sendable {
    /// The account id.
    let id: String
    var changes: [RefusedMailChange]

    /// The banner's line. `email` is the account's address.
    func bannerText(email: String) -> String {
        guard changes.count == 1, let change = changes.first else {
            return "\(changes.count) mail changes couldn't be made in \(email). The mail server refused them."
        }
        let what = change.subject.isEmpty ? change.action : "\(change.action) on \u{201C}\(change.subject)\u{201D}"
        return "A mail change couldn't be made: \(what). The mail server refused the change."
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

    init() {}

    /// The gesture a refused operation of `type` stands for, or nil for one that is no gesture on
    /// an email (a replied or forwarded mark follows a send; a draft is saved or deleted by the
    /// compose screen).
    nonisolated static func action(for type: OperationType, destinationPath: String?) -> String? {
        switch type {
        case .archive: return "archive"
        case .delete: return "delete"
        case .move: return destinationPath.map { "move to \($0)" } ?? "move"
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

    /// Adds one refused change per email of the operation (`subjects`, one per email the
    /// device still holds; an email it no longer holds counts with no subject).
    func record(accountId: String, action: String, subjects: [String], emailCount: Int) {
        guard emailCount > 0 else { return }
        let named = subjects.prefix(emailCount).map { RefusedMailChange(action: action, subject: $0) }
        let unnamed = Array(repeating: RefusedMailChange(action: action, subject: ""),
                            count: emailCount - named.count)
        let changes = named + unnamed
        if let index = accounts.firstIndex(where: { $0.id == accountId }) {
            accounts[index].changes.append(contentsOf: changes)
        } else {
            accounts.append(RefusedMailChanges(id: accountId, changes: changes))
        }
    }

    /// Dismiss: the account's banner goes.
    func dismiss(_ entry: RefusedMailChanges) {
        accounts.removeAll { $0.id == entry.id }
    }

    func removeAllForTesting() {
        accounts.removeAll()
    }
}
