/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// PORT — v2final's strong IMAP tuple behavior, with every RFC-only prior-copy
/// matrix SUBTRACTED. A stale tuple skips cleanup but never skips the APPEND.
@Suite("IMAP draft save uses one exact native prior tuple", .serialized)
struct IMAPSaveDraftIdentityTests {
    private enum PriorMismatch: Sendable { case staleEpoch, mailbox }

    private static func message(_ uid: Int, _ id: String) -> FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
        From: Sender <sender@example.com>\r
        To: Recipient <recipient@example.com>\r
        Subject: draft\r
        Message-ID: <\(id)>\r
        Content-Type: text/plain\r
        \r
        body\r

        """)
    }

    private static func provider(_ server: FakeIMAPServer) -> IMAPProvider {
        IMAPProvider(
            host: "127.0.0.1", port: server.port,
            username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
    }

    private static func draft(_ id: String) -> DraftMessage {
        var draft = DraftMessage(to: ["recipient@example.com"], subject: "Edited", body: "fresh")
        draft.messageId = id
        return draft
    }

    @Test("A draft read never returns another draft when the mailbox is recreated after its UIDVALIDITY check")
    func draftReadUnderTheCheckedSelection() async throws {
        let mine = "mine-\(UUID().uuidString)@example.com"
        let other = "other-\(UUID().uuidString)@example.com"
        let epoch = 73_001
        let server = FakeIMAPServer(mailboxes: ["Drafts": [Self.message(5, mine)]])
        server.setUidValidity(epoch, for: "Drafts")
        // Right after the read of the draft's summary, the mailbox is recreated
        // and another draft takes the same UID.
        server.resetMailboxAfterNextSuccessfulResponse(
            containing: "ENVELOPE", mailbox: "Drafts", uidValidity: epoch + 1,
            messages: [Self.message(5, other)])
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let copy = try await provider.fetchDraftCopy(
            identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 5))

        let id = copy?.header.rfc822MessageId ?? ""
        #expect(!id.contains(other), "the copy must be the draft the checked selection named, never another")
        #expect(copy == nil || id.contains(mine))
    }

    /// A Drafts mailbox under `epoch` holding one draft at UID 5: a text part whose
    /// Content-Type parameters are `textParameters` (BODYSTRUCTURE form), and a
    /// `notes.txt` attachment holding `attachment`.
    private static func multipartDraftServer(
        mine: String, epoch: Int, text: Data, textParameters: String, attachment: Data,
        serveText: Bool = true
    ) -> FakeIMAPServer {
        let attachmentOnWire = Data(attachment.base64EncodedString().utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let date = formatter.string(from: Date())
        formatter.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        let internalDate = formatter.string(from: Date())
        let header = """
        From: Sender <sender@example.com>\r
        To: Recipient <recipient@example.com>\r
        Subject: draft\r
        Date: \(date)\r
        Message-ID: <\(mine)>\r
        Content-Type: multipart/mixed; boundary="b1"\r
        \r

        """
        let raw = header + """
        --b1\r
        Content-Type: text/plain\r
        \r
        \(String(decoding: text, as: UTF8.self))\r
        --b1\r
        Content-Type: text/plain; name="notes.txt"\r
        Content-Disposition: attachment; filename="notes.txt"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(attachment.base64EncodedString())\r
        --b1--\r

        """
        let bodystructure = """
        (("TEXT" "PLAIN" (\(textParameters)) NIL NIL "7BIT" \(text.count) 1)("TEXT" "PLAIN" ("NAME" "notes.txt") NIL NIL "BASE64" \(attachmentOnWire.count) 1 NIL ("attachment" ("filename" "notes.txt"))) "MIXED")
        """
        let server = FakeIMAPServer(mailboxes: ["Drafts": [FakeIMAPServer.makeMultipartMessage(
            uid: 5, subject: "draft", from: "Sender <sender@example.com>",
            to: "Recipient <recipient@example.com>", date: date, internalDate: internalDate,
            messageID: "<\(mine)>", rawHeader: header, fullMessage: Data(raw.utf8),
            bodystructure: bodystructure,
            partBodies: serveText ? ["1": text, "2": attachmentOnWire] : ["2": attachmentOnWire])]])
        server.setUidValidity(epoch, for: "Drafts")
        return server
    }

    @Test("A draft read carries the attachment bytes of that same read, so adoption never fetches them again")
    func draftReadCarriesItsAttachmentBytes() async throws {
        let epoch = 73_002
        let attachment = Data("attached notes".utf8)
        let server = Self.multipartDraftServer(
            mine: "mine-\(UUID().uuidString)@example.com", epoch: epoch, text: Data("body".utf8),
            textParameters: "\"CHARSET\" \"UTF-8\"", attachment: attachment)
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let copy = try #require(try await provider.fetchDraftCopy(
            identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 5)))

        let info = try #require(copy.attachments.first { $0.filename == "notes.txt" })
        #expect(copy.attachmentData?[info.section] == attachment,
                "adoption would fetch the file again by UID, outside the proven UIDVALIDITY")
    }

    @Test("A draft read whose text part comes back without bytes fails, never reads as an empty draft")
    func draftReadWithoutTextBytesThrows() async throws {
        let epoch = 73_006
        let server = Self.multipartDraftServer(
            mine: "mine-\(UUID().uuidString)@example.com", epoch: epoch, text: Data("body".utf8),
            textParameters: "\"CHARSET\" \"UTF-8\"", attachment: Data("notes".utf8), serveText: false)
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        await #expect(throws: IMAPProvider.IMAPDraftCopyIncomplete.self) {
            try await provider.fetchDraftCopy(identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 5))
        }
    }

    /// #238: Thunderbird and Apple Mail write a plain-text draft as `format=flowed`,
    /// soft-breaking long lines with a trailing space; with an attachment the text
    /// is a part of its own, so only that part's BODYSTRUCTURE parameters say so.
    @Test("A format=flowed draft with an attachment opens with its soft line breaks joined")
    func flowedDraftOpensJoined() async throws {
        let epoch = 73_005
        let server = Self.multipartDraftServer(
            mine: "flowed-\(UUID().uuidString)@example.com", epoch: epoch,
            text: Data("Thanks for the long \r\nexplanation.\r\n\r\nAlice".utf8),
            textParameters: "\"CHARSET\" \"UTF-8\" \"FORMAT\" \"flowed\"", attachment: Data("notes".utf8))
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let copy = try #require(try await provider.fetchDraftCopy(
            identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 5)))

        #expect(ExternalDraftAdoption.editableBody(
            text: copy.textBody, html: copy.htmlBody, bodyEmptyConfirmed: false, hasAttachments: true)
                == "Thanks for the long explanation.\n\nAlice")
    }

    @Test("A draft saved over IMAP reads back as exactly the text and subject that were typed",
          arguments: ["", "(no subject)"])
    func savedDraftReadsBackAsTyped(subject: String) async throws {
        let epoch = 73_003
        let server = FakeIMAPServer(mailboxes: ["Drafts": []])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }
        let typed = "Hi Bob,\n\n  indented line \n> quoted\n\n\nAlice"
        var draft = DraftMessage(to: ["recipient@example.com"], subject: subject, body: typed)
        draft.messageId = "typed-\(UUID().uuidString)@example.com"

        let outcome = try await provider.saveDraft(draft, existingIdentity: nil, draftsFolderPath: "Drafts")
        guard case .created(.imap(let folder, let uidValidity, let uid)) = outcome else {
            Issue.record("fixture: the save produced no IMAP address (\(outcome))")
            return
        }
        let copy = try #require(try await provider.fetchDraftCopy(
            identity: .imap(folder: folder, uidValidity: uidValidity, uid: uid)))

        #expect(ExternalDraftAdoption.editableBody(
            text: copy.textBody, html: copy.htmlBody, bodyEmptyConfirmed: false, hasAttachments: false) == typed,
                "a save and reopen changed the spacing or line breaks")
        #expect(copy.header.subject == subject, "a save and reopen changed the subject")
    }

    @Test("Another app's IMAP draft with no Subject header reads back with an empty subject")
    func draftWithoutASubjectHeaderReadsBackEmpty() async throws {
        let epoch = 73_005
        let id = "no-subject-\(UUID().uuidString)@example.com"
        var message = FakeIMAPServer.makeMessage(uid: 5, rfc822Text: """
        From: Sender <sender@example.com>\r
        To: Recipient <recipient@example.com>\r
        Message-ID: <\(id)>\r
        Content-Type: text/plain\r
        \r
        body\r

        """)
        // An absent Subject header is a NIL envelope subject (RFC 3501 §7.4.2);
        // the fake's own envelope writes every subject as a string.
        let sender = #"(("Sender" NIL "sender" "example.com"))"#
        message.customEnvelope = #"(NIL NIL \#(sender) \#(sender) \#(sender) (("Recipient" NIL "recipient" "example.com")) NIL NIL NIL "<\#(id)>")"#
        let server = FakeIMAPServer(mailboxes: ["Drafts": [message]])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let copy = try #require(try await provider.fetchDraftCopy(
            identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 5)))

        #expect(copy.header.subject == "", "a draft with no subject read back with the list placeholder")
        #expect(ExternalDraftAdoption.editableBody(
            text: copy.textBody, html: copy.htmlBody, bodyEmptyConfirmed: false, hasAttachments: false) == "body",
                "the draft's body was not read")
    }

    @Test("A draft read that cannot prove it names the same message returns nothing or throws",
          arguments: ["epoch changed", "uid absent", "mailbox absent"])
    func draftReadFailsClosed(change: String) async throws {
        let epoch = 73_004
        let server = FakeIMAPServer(mailboxes: ["Drafts": [Self.message(5, "kept-\(UUID().uuidString)@example.com")]])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }
        let identity: DraftDeleteIdentity = switch change {
        case "epoch changed": .imap(folder: "Drafts", uidValidity: epoch - 1, uid: 5)
        case "uid absent": .imap(folder: "Drafts", uidValidity: epoch, uid: 9)
        default: .imap(folder: "Gone", uidValidity: epoch, uid: 5)
        }

        #expect(try await provider.fetchDraftCopy(identity: identity) == nil,
                "a proven-gone draft reads as gone; it must never read another message (\(change))")
    }

    @Test("An unusable draft address is refused before any read")
    func unusableIdentityThrows() async throws {
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: "u", password: "p",
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        for identity in [DraftDeleteIdentity.imap(folder: "Drafts", uidValidity: 0, uid: 5),
                         .imap(folder: "Drafts", uidValidity: 1, uid: 0), .outlook(graphId: "g1")] {
            await #expect(throws: ProviderError.self) { try await provider.fetchDraftCopy(identity: identity) }
        }
    }

    @Test("Saving over an earlier copy only adds the new one; removing the earlier copy then takes only its UID, and a same-RFC sibling survives")
    func livePriorTuple() async throws {
        let shared = "shared-\(UUID().uuidString)@example.com"
        let fresh = "fresh-\(UUID().uuidString)@example.com"
        let epoch = 71_001
        let server = FakeIMAPServer(mailboxes: [
            "Drafts": [Self.message(3, shared), Self.message(4, shared)],
        ])
        server.setUidValidity(epoch, for: "Drafts")
        server.expectMutation(rfc822MessageId: shared)
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        _ = try await provider.saveDraft(
            Self.draft(fresh),
            existingIdentity: .imap(folder: "Drafts", uidValidity: epoch, uid: 3),
            draftsFolderPath: "Drafts")
        #expect(server.messageIDs(in: "Drafts").count == 3, "the save itself removes nothing")
        try await provider.deleteDraft(identity: .imap(folder: "Drafts", uidValidity: epoch, uid: 3))

        let ids = server.messageIDs(in: "Drafts")
        let uids = server.snapshotMessagesWithFlags(in: "Drafts").map { $0.message.uid }
        #expect(ids.filter { $0 == "<\(shared)>" }.count == 1)
        #expect(ids.contains("<\(fresh)>"))
        #expect(!uids.contains(3))
        #expect(uids.contains(4))
        #expect(server.wrongMessageViolations().isEmpty)
    }

    @Test(
        "A stale or mailbox-mismatched prior IMAP tuple deletes nothing and still APPENDs",
        arguments: [PriorMismatch.staleEpoch, .mailbox])
    private func mismatchedPriorTuple(_ mismatch: PriorMismatch) async throws {
        let prior = "prior-\(UUID().uuidString)@example.com"
        let fresh = "fresh-\(UUID().uuidString)@example.com"
        let epoch = 72_001
        let server = FakeIMAPServer(mailboxes: ["Drafts": [Self.message(7, prior)]])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let identity: DraftDeleteIdentity
        switch mismatch {
        case .staleEpoch:
            identity = .imap(folder: "Drafts", uidValidity: epoch - 1, uid: 7)
        case .mailbox:
            identity = .imap(folder: "Other", uidValidity: epoch, uid: 7)
        }
        _ = try await provider.saveDraft(
            Self.draft(fresh), existingIdentity: identity, draftsFolderPath: "Drafts")

        let ids = server.messageIDs(in: "Drafts")
        #expect(ids.contains("<\(prior)>"))
        #expect(ids.contains("<\(fresh)>"))
    }

    @Test("UIDPLUS APPENDUID identifies the new copy without searching an existing exact same-ID sibling")
    func uidPlusAppendUidWinsOverExistingExactSibling() async throws {
        let fresh = "fresh-\(UUID().uuidString)@example.com"
        let epoch = 72_501
        let server = FakeIMAPServer(mailboxes: [
            "Drafts": [Self.message(21, fresh)],
        ])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let outcome = try await provider.saveDraft(
            Self.draft(fresh), existingIdentity: nil, draftsFolderPath: "Drafts")
        guard case .created(.imap(let folder, let validity, let uid)) = outcome else {
            Issue.record("expected APPENDUID-backed IMAP address")
            return
        }
        let snapshot = server.snapshotMessagesWithFlags(in: "Drafts")
        #expect(folder == "Drafts")
        #expect(validity == epoch)
        #expect(uid == 22)
        #expect(snapshot.contains { $0.message.uid == 21 })
        #expect(snapshot.contains { $0.message.uid == uid })
        #expect(snapshot.filter { $0.message.messageID == "<\(fresh)>" }.count == 2)
        #expect(!server.recordedCommands().contains { $0.contains("UID SEARCH") })
    }

    /// ⚠️ RE-SCOPED (B1, ADR-IOS-068/D4). Previous display name:
    /// *"Non-UIDPLUS APPEND exact-verifies one fresh match and returns its typed
    /// IMAP address"*. It asserted the opposite of what D4 requires — that the
    /// sole exact `SEARCH` survivor's UID becomes this draft's mutation address —
    /// and so BLESSED the defect this test now pins. The fixture is unchanged
    /// (uid 31 is a substring decoy the exact-verify used to reject, uid 32 the
    /// appended copy); only the expected outcome moved, because no `SEARCH`
    /// result may become a mutation target however well verified.
    ///
    /// This is the "the guards would all have passed" cell: the appended copy IS
    /// present and IS the unique exact match, so cardinality, exact-verify and a
    /// positive epoch all succeed — and the address is still refused, because
    /// nothing correlates any hit with THIS attempt.
    @Test("Without APPENDUID no address is minted, even when exactly one exact match would verify")
    func noAppendUidRefusesTheUniqueExactMatch() async throws {
        let fresh = "fresh-\(UUID().uuidString)@example.com"
        let epoch = 73_001
        let server = FakeIMAPServer(
            capabilities: FakeIMAPServer.defaultCapabilities.filter { $0 != "UIDPLUS" },
            mailboxes: ["Drafts": [Self.message(31, "prefix-\(fresh)-suffix")]])
        server.setUidValidity(epoch, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let outcome = try await provider.saveDraft(
            Self.draft(fresh), existingIdentity: nil, draftsFolderPath: "Drafts")

        #expect(outcome == .unaddressable)
        // The user's content still reached the server — failing closed withholds
        // the ADDRESS, never the draft.
        #expect(server.snapshotMessagesWithFlags(in: "Drafts").contains {
            $0.message.uid == 32 && $0.message.messageID == "<\(fresh)>"
        })
        // D4's stated property, asserted on the wire: nothing searches.
        #expect(!server.recordedCommands().contains { $0.contains("UID SEARCH") })
    }

    /// ⚠️ RE-SCOPED (`IOS-TEST-005`). **Previous display name: *"Non-UIDPLUS APPEND
    /// with duplicate exact matches returns unaddressable"*.** That name named
    /// duplicate-match CARDINALITY as the operative condition, which stopped being
    /// true at B1: absence of `APPENDUID` alone now produces `.unaddressable`, and
    /// the match count no longer participates in the decision at all. The body has
    /// carried a comment saying exactly that since B1; the display name did not, and
    /// a name is what a later reader searches and cites. Same class as
    /// `IOS-ROUND3-D5` and `IOS-TEST-004` — a name claiming more than its assertions
    /// check. The sibling immediately above,
    /// `noAppendUidRefusesTheUniqueExactMatch`, is the one-match cell of the same
    /// closure; this is the duplicate-sibling cell.
    @Test("Without APPENDUID no address is minted, and duplicate exact matches do not change that")
    func nonUidPlusDuplicateExactMatch() async throws {
        let fresh = "fresh-\(UUID().uuidString)@example.com"
        let server = FakeIMAPServer(
            capabilities: FakeIMAPServer.defaultCapabilities.filter { $0 != "UIDPLUS" },
            mailboxes: ["Drafts": [Self.message(41, fresh)]])
        server.setUidValidity(74_001, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let outcome = try await provider.saveDraft(
            Self.draft(fresh), existingIdentity: nil, draftsFolderPath: "Drafts")
        // B1 — this outcome is now UNCONDITIONAL on the no-APPENDUID arm; the
        // match count no longer participates in it. Kept as the duplicate-sibling
        // cell of that closure, not as evidence that cardinality is what decides.
        #expect(outcome == .unaddressable)
        #expect(server.messageIDs(in: "Drafts").filter { $0 == "<\(fresh)>" }.count == 2)
    }

    /// **The C3 pin (B1, ADR-IOS-068/D4).** The invariant: *no mutation may land
    /// on a message whose identity differs from the one this attempt created.*
    ///
    /// The reachable wrong-message path, on a CONFORMANT server: the mailbox is
    /// one RFC 4315 §3 exempts from `APPENDUID` (`UIDNOTSTICKY`, or
    /// APPEND-but-not-SELECT) while UIDPLUS — and therefore `UID EXPUNGE` — stays
    /// available. Between the APPEND's tagged OK and the next command another
    /// IMAP actor removes the appended copy, leaving exactly one same-Message-ID
    /// sibling. Every guard the old arm relied on then passes ON THE SIBLING:
    /// one `SEARCH` candidate, one exact Message-ID match, a positive epoch, a
    /// positive UID. Its address is minted as this draft's, and production's very
    /// next step on a draft address — `deleteDraft` → `deleteDraftStrong` →
    /// STORE `\Deleted` → `expungeScopedToTargets` → `UID EXPUNGE` — destroys it.
    /// That is the one delete in this app that is not a move to Trash.
    ///
    /// ⚠️ The RFC-keyed `wrongMessageViolations()` oracle is STRUCTURALLY BLIND
    /// here and is asserted only as a non-regression: the bystander and the draft
    /// share one Message-ID by construction (that IS the defect), so an oracle
    /// that discriminates by Message-ID cannot tell them apart. The load-bearing
    /// assertions are therefore the physical wire state and the command log.
    @Test("A same-Message-ID bystander is never adopted or mutated when APPENDUID is withheld")
    func withheldAppendUidNeverAdoptsASameMessageIdBystander() async throws {
        let shared = "shared-\(UUID().uuidString)@example.com"
        let epoch = 75_001
        let server = FakeIMAPServer(mailboxes: ["Drafts": [Self.message(51, shared)]])
        server.setUidValidity(epoch, for: "Drafts")
        server.withholdAppendUID(in: "Drafts")
        server.vanishAppendedMessages(in: "Drafts")
        server.expectMutation(rfc822MessageId: shared)
        try server.start()
        defer { server.stop() }
        let provider = Self.provider(server)
        try await provider.connect()
        defer { Task { try? await provider.disconnect() } }

        let outcome = try await provider.saveDraft(
            Self.draft(shared), existingIdentity: nil, draftsFolderPath: "Drafts")

        // 1. No identity is minted from anything this attempt did not create.
        #expect(outcome == .unaddressable)

        // 2. If one ever is again, make the cost visible rather than latent:
        //    drive the exact next call production makes on a draft address.
        if case .created(.imap(let folder, let validity, let uid)) = outcome {
            try? await provider.deleteDraft(
                identity: .imap(folder: folder, uidValidity: validity, uid: uid))
        }

        // 3. The bystander is untouched ON THE WIRE — present, and not even
        //    soft-deleted.
        let survivors = server.snapshotMessagesWithFlags(in: "Drafts")
        #expect(survivors.contains { $0.message.uid == 51 })
        #expect(survivors.first { $0.message.uid == 51 }?.flags.contains("\\Deleted") != true)

        // 4. No command capable of mutating it was ever issued, and nothing
        //    searched for it in the first place.
        let commands = server.recordedCommands()
        #expect(!commands.contains { $0.contains("UID SEARCH") })
        #expect(!commands.contains { $0.contains("UID STORE") })
        #expect(!commands.contains { $0.contains("EXPUNGE") })
        #expect(server.wrongMessageViolations().isEmpty)
    }
}
