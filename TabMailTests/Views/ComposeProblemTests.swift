/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Compose's one alert names what didn't work: only a send that failed says "Send Failed".
@Suite("Compose's alert has the heading of what didn't work")
struct ComposeProblemTests {
    /// The start of each message as `ComposeView` writes it, and the heading over it.
    static let places: [(message: String, heading: String)] = [
        (#""This draft did not finish loading. Close and reopen it to try again.""#, "Can't open the draft"),
        (#""This draft changed while it was opening."#, "Can't open the draft"),
        (#""This draft's account couldn't be verified."#, "Can't open the draft"),
        ("DraftReadConfig.unsupportedAttachmentMessage", "Can't open the draft"),
        (#""Some attachments couldn't be loaded, so this draft can't be sent or saved"#, "Can't load the attachments"),
        ("Self.replyAccountGoneMessage", "Choose an account"),
        (#""Some attachments couldn't be loaded, so this draft can't be saved to the server."#, "Can't save the draft"),
        (#""This draft did not finish loading. Close and reopen it before saving.""#, "Can't save the draft"),
        ("Self.noSaveAccountMessage", "Can't save the draft"),
        ("ComposeDraftGuards.noDraftsFolderMessage", "Can't save the draft"),
        ("ComposeDraftGuards.storageFullMessage", "Can't save the draft"),
        (#""Wait for the draft edit or send to finish before saving.""#, "Can't save the draft"),
        (#""Couldn't save this draft"#, "Can't save the draft"),
        (#""Failed to save attachments: "#, "Can't save the draft"),
        (#""Failed to save draft: "#, "Can't save the draft"),
        ("$0)", "Can't save the draft"),
        (#""Wait for the draft edit to finish before closing.""#, "Can't close yet"),
        (#""The draft could not be deleted: "#, "Can't discard the draft"),
        (#""Failed to import files: "#, "Attachments Not Added"),
        (#""Some attachments couldn't be loaded. Reopen the draft to retry, or discard it, before sending.""#, "Send Failed"),
        (#""This draft did not finish loading. Close and reopen it before sending.""#, "Send Failed"),
        (#""No account available to send from.""#, "Send Failed"),
        (#""Wait for the draft edit or other draft action to finish before sending.""#, "Send Failed"),
        (#""The draft could not be verified before sending.""#, "Send Failed"),
        (#""The draft could not be saved before sending: "#, "Send Failed"),
    ]

    private static func source() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"), encoding: .utf8)
    }

    /// Every place that sets the alert: which kind it names, and the message after it.
    private static func calls() throws -> [(about: String, message: String)] {
        try source().components(separatedBy: "problem = .init(.").dropFirst().compactMap { rest in
            guard let comma = rest.range(of: ", ") else { return nil }
            return (String(rest[..<comma.lowerBound]), String(rest[comma.upperBound...].prefix { $0 != "\n" }))
        }
    }

    @Test("Each message stands under the heading that fits it", arguments: places)
    func heading(message: String, heading: String) throws {
        let kinds = Dictionary(uniqueKeysWithValues: ComposeProblem.About.allCases.map { ("\($0)", $0.heading) })
        let found = try Self.calls().filter { $0.message.hasPrefix(message) }
        #expect(!found.isEmpty, "compose no longer says \(message)")
        #expect(found.allSatisfy { kinds[$0.about] == heading }, "\(found.map(\.about))")
    }

    /// The same sentence stands in two places: after the draft opened, and after Send.
    @Test("A reply whose email can't be found: opened it can't be sent, and Send failed")
    func unresolvedReply() throws {
        let found = try Self.calls().filter { $0.message.hasPrefix("Self.unresolvedReplyTargetMessage") }.map(\.about)
        #expect(found.sorted() == ["sending", "unsendable"])
        #expect(ComposeProblem.About.unsendable.heading == "Can't send this draft")
    }

    /// These two messages come from the check that refused, so the list above can't name them.
    @Test("A refused discard and refused recipients stand under their own headings", arguments: [
        ("switch await ComposeDraftDiscard.run(", "discarding", "Can't discard the draft"),
        ("switch recipients.sendRecipients {", "sending", "Send Failed"),
    ])
    func refused(check: String, kind: String, heading: String) throws {
        let parts = try Self.source().components(separatedBy: check)
        #expect(parts.count == 2, "compose no longer has this check once")
        let refusal = parts.last?.components(separatedBy: "case .refused(let message):").dropFirst().first
        let line = refusal?.split(separator: "\n").first?.trimmingCharacters(in: .whitespaces)
        #expect(line == "problem = .init(.\(kind), message)")
        let about = ComposeProblem.About.allCases.first { "\($0)" == kind }
        #expect(about?.heading == heading)
    }

    @Test("No place sets the alert without a heading")
    func allPlaces() throws {
        let kinds = Set(ComposeProblem.About.allCases.map { "\($0)" })
        let calls = try Self.calls()
        #expect(calls.count > Self.places.count)
        #expect(calls.allSatisfy { kinds.contains($0.about) })
        #expect(Set(calls.map(\.about) + ["stillSending"]) == kinds, "a heading nobody uses")
    }

    @Test("Sending an email that is still being sent says so, and not that it failed")
    func stillSending() {
        let still = ComposeProblem.notQueued(OutboxAdmissionError.stillSending(draftId: "draft-1"))
        #expect([still.about.heading, still.message] == ["TabMail is still sending this email", "You can find it in the Outbox."])
        let changed = ComposeProblem.notQueued(OutboxAdmissionError.draftMissing("draft-1"))
        #expect(changed.about.heading == "Send Failed")
        #expect(changed.message == "Failed to save message to outbox: This draft changed while Send was being prepared. Close and reopen it before sending.")
    }
}
