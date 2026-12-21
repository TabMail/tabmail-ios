/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The message of Settings' Remove Account alert: what removing the account deletes from this
/// iPhone, with the saved calendar files (#718) and the unsent Outbox emails (#864) it would take.
@MainActor
enum AccountRemovalAlertText {
    static func message(email: String, savedFiles: Int, unsentEmails: Int) -> String {
        let removal = savedFiles > 0
            ? SavedPutBackFilesWarning.accountRemovalMessage(savedFiles, email: email)
            : "This will remove \(email) and all its local data."
        guard unsentEmails > 0 else { return removal }
        return removal + " " + unsentEmailsLine(unsentEmails)
    }

    static func unsentEmailsLine(_ count: Int) -> String {
        count == 1
            ? "1 unsent email in your Outbox, with its attachments, will be deleted and cannot be sent."
            : "\(count) unsent emails in your Outbox, with their attachments, will be deleted and cannot be sent."
    }
}
