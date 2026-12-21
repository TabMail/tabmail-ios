/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
@testable import TabMail

/// The Remove Account alert names the unsent Outbox emails the removal deletes (#864), with or
/// without saved calendar files, and says nothing of them when there are none.
@Suite("Remove Account alert text")
@MainActor
struct AccountRemovalAlertTextTests {
    @Test("no unsent email: the alert is as before")
    func noUnsentEmails() {
        #expect(AccountRemovalAlertText.message(email: "a@example.com", savedFiles: 0, unsentEmails: 0)
            == "This will remove a@example.com and all its local data.")
        #expect(AccountRemovalAlertText.message(email: "a@example.com", savedFiles: 2, unsentEmails: 0)
            == SavedPutBackFilesWarning.accountRemovalMessage(2, email: "a@example.com"))
    }

    @Test("unsent emails: the alert says how many will be deleted and never sent")
    func unsentEmails() {
        #expect(AccountRemovalAlertText.message(email: "a@example.com", savedFiles: 0, unsentEmails: 1)
            == "This will remove a@example.com and all its local data. 1 unsent email in your Outbox, with its attachments, will be deleted and cannot be sent.")
        #expect(AccountRemovalAlertText.message(email: "a@example.com", savedFiles: 0, unsentEmails: 3)
            == "This will remove a@example.com and all its local data. 3 unsent emails in your Outbox, with their attachments, will be deleted and cannot be sent.")
        #expect(AccountRemovalAlertText.message(email: "a@example.com", savedFiles: 2, unsentEmails: 1)
            == SavedPutBackFilesWarning.accountRemovalMessage(2, email: "a@example.com")
                + " 1 unsent email in your Outbox, with its attachments, will be deleted and cannot be sent.")
    }
}
