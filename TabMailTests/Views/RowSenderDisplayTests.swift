import Foundation
import Testing
@testable import TabMail

/// The sender line of a message row (#1217): in Drafts and Sent the list rows and the Triage rows both show the
/// recipients, since the sender is always the user.
struct RowSenderDisplayTests {

    @Test("A user-authored folder shows the recipients; elsewhere the sender")
    func senderOrRecipients() {
        #expect(MessageRowView.senderDisplay(from: "Me", to: "Ann <ann@example.com>", showsRecipient: true)
                == "To: Ann <ann@example.com>")
        #expect(MessageRowView.senderDisplay(from: "Me", to: "  ", showsRecipient: true) == "(No recipient)")
        #expect(MessageRowView.senderDisplay(from: "Bob", to: "Me <me@example.com>", showsRecipient: false) == "Bob")
    }

    private static let projectRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        let raw = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("The Triage row's sender line goes through the shared display, never the bare sender")
    func triageRowUsesSharedDisplay() throws {
        let text = try Self.source("TabMail/Views/Inbox/TriageCardView.swift")
        #expect(Self.count("Text(MessageRowView.senderDisplay(from: message.from, to: message.to, showsRecipient: showsRecipientInsteadOfSender))", in: text) == 1)
        #expect(Self.count("Text(message.from)", in: text) == 0)
    }

    @Test("The inbox gives the list rows and the Triage rows the same user-authored-folder flag")
    func bothRowsGetTheFolderFlag() throws {
        let text = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        #expect(Self.count("showsRecipientInsteadOfSender: isUserAuthoredFolder", in: text) == 2)
    }
}
