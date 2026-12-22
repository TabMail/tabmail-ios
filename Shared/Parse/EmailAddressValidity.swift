/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail

/// Check whether a string looks like a valid email address (has `@` with non-empty local and domain parts)
/// that SwiftMail reads as a single mailbox — the parser that sends it (`IMAPProvider.buildEmail`).
/// Filters out entries like `undisclosed-recipients:;`, group syntax, and other non-address header artifacts,
/// including the invalid entries an IMAP address field keeps for display (`IMAPFetchMapping.addressStrings`).
func isValidEmailAddress(_ address: String) -> Bool {
    let parts = address.split(separator: "@", maxSplits: 1)
    guard parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") else { return false }
    guard case .mailbox? = AddressListEntry(address) else { return false }
    return true
}
