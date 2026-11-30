/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A folder listing fetches its window by sequence number right after SELECT. A message expunged in
/// between leaves the window's top number invalid, and the server refuses the FETCH: Dovecot with
/// "Invalid messageset", iCloud with "Invalid message number". THE PROPERTY: such a refusal is no
/// failure of the refresh. The listing proves nothing this pass (unproven coverage, nothing listed,
/// so nothing is removed) and the next pass lists the folder again. 1.11.8 showed "Unable to refresh
/// mail" for iCloud's wording.
@Suite("A listing that races an expunge is unproven, not a failure", .serialized)
struct ListingExpungeRaceTests {

    static let refusals = [
        "Invalid messageset",            // Dovecot
        "Invalid message number",        // iCloud
    ]

    static func message(uid: Int) -> FakeIMAPServer.Message {
        let text = [
            "From: sender@example.com",
            "To: reader@example.com",
            "Subject: Listing \(uid)",
            "Date: Mon, 1 Jan 2099 10:00:00 +0000",
            "Message-ID: <listing-\(uid)@example.com>",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Body \(uid)",
            "",
        ].joined(separator: "\r\n")
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: text)
    }

    @Test("the listing's FETCH refused for an expunged sequence number gives unproven coverage and no error",
          arguments: refusals)
    func refusedWindowFetchIsUnproven(refusal: String) async throws {
        let server = FakeIMAPServer(messages: [Self.message(uid: 1), Self.message(uid: 2), Self.message(uid: 3)])
        try server.start()
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port,
            username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        do {
            try await provider.connect()
            server.failNextCommand(containing: "FETCH", message: refusal)
            let listed = try await provider.fetchMessagesWithObservedEpoch(folder: "INBOX", limit: 10, offset: 0)
            #expect(listed.messages.isEmpty, "a refused window lists nothing, so nothing is read as gone")
            let coverage = listed.coverage
            #expect(coverage == FetchCoverage.unproven)
            try? await provider.disconnect()
            server.stop()
        } catch {
            try? await provider.disconnect()
            server.stop()
            throw error
        }
    }
}
