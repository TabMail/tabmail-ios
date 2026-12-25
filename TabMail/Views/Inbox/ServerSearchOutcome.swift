/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// How the server searches of one submitted query went, its "Search older emails" steps included, so
/// that a search nobody could answer isn't shown as "No Results".
struct ServerSearchOutcome: Equatable {
    /// Accounts with at least one search that failed or ran out of time. An IMAP account searches
    /// folder by folder and counts as failed when one folder did.
    private(set) var failedAccountIds: Set<String> = []
    /// Whether any search was answered, by any account.
    private(set) var isAnswered = false

    mutating func record(accountId: String, failed: Bool) {
        if failed {
            failedAccountIds.insert(accountId)
        } else {
            isAnswered = true
        }
    }

    /// "Couldn't search sam@example.com and alex@example.com"; nil when no search failed. Two accounts
    /// may share an address, which is then named once.
    func title(accounts: [Account]) -> String? {
        var addresses: [String] = []
        for account in accounts where failedAccountIds.contains(account.id) && !addresses.contains(account.emailAddress) {
            addresses.append(account.emailAddress)
        }
        return ChatNewDraft.joinedNames(addresses).map { "Couldn't search \($0)" }
    }

    /// The line under the title when there are no results at all. It is only said when it is true: the
    /// search on this iPhone ran to its end and no server answered.
    func note(searchedThisDevice: Bool) -> String? {
        searchedThisDevice && !isAnswered ? "Only emails on this iPhone were searched." : nil
    }
}
