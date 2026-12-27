/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Where one text of a Gmail email is read from. `SeveralTextsTests` has the whole emails, through both readers.
@Suite("GmailTextPart")
struct GmailTextPartTests {
    private func text(_ body: [String: Any], mimeType: String = "text/html") async throws -> String? {
        let email = GmailTextPart(["mimeType": "multipart/mixed", "parts": [["mimeType": mimeType, "body": body]]])
        return try await email.ownText("text/html") { Data("loaded \($0)".utf8) }
    }

    @Test("A text in the answer itself isn't loaded again")
    func inTheAnswer() async throws {
        let read1 = try await text(["data": "PHA-aGk8L3A-", "attachmentId": "a1"])
        #expect(read1 == "<p>hi</p>")
    }

    @Test("A large text is loaded, also when the answer has an empty one beside its id")
    func large() async throws {
        let read2 = try await text(["attachmentId": "a1", "size": 2_000_000])
        #expect(read2 == "loaded a1")
        let read3 = try await text(["data": "", "attachmentId": "a1"])
        #expect(read3 == "loaded a1")
    }

    @Test("A text with nothing in it and nowhere to load it from is empty")
    func empty() async throws {
        let read4 = try await text(["attachmentId": ""])
        #expect(read4?.isEmpty == true)
        let read5 = try await text(["size": 0])
        #expect(read5?.isEmpty == true)
    }

    @Test("A text of no bytes isn't loaded, and doesn't hide the version with words")
    func noBytes() async throws {
        let nothing: [String: Any] = ["attachmentId": "a1", "size": 0]
        let read8 = try await text(nothing)
        #expect(read8?.isEmpty == true)
        let versions = GmailTextPart(["mimeType": "multipart/alternative", "parts": [
            ["mimeType": "text/html", "body": nothing], ["mimeType": "text/html", "body": ["data": "aGk"]]]])
        let read9 = try await versions.ownText("text/html") { Data("loaded \($0)".utf8) }
        #expect(read9 == "hi")
    }

    @Test("An email without a text of the type has none")
    func none() async throws {
        let read6 = try await text(["data": "aGk"], mimeType: "text/plain")
        #expect(read6 == nil)
        let read7 = try await text(["data": "aGk"], mimeType: "Text/HTML")
        #expect(read7 == "hi")
    }
}
