import Foundation
import Testing
@testable import TabMail

/// The sender line of a message row (#1217): in Drafts and Sent the list rows and the Triage rows both show the
/// recipients, since the sender is always the user.
struct RowSenderDisplayTests {

    @Test("A user-authored folder shows the recipients; elsewhere the sender")
    @MainActor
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

    @Test("The list row's sender line goes through the shared display")
    func listRowUsesSharedDisplay() throws {
        let text = try Self.source("TabMail/Views/Inbox/MessageRowView.swift")
        #expect(Self.count("return Self.senderDisplay(from: message.from, to: message.to, showsRecipient: showsRecipientInsteadOfSender)", in: text) == 1)
        #expect(Self.count("Text(senderDisplay)", in: text) == 1)
    }

    @Test("Drafts and Sent, as a folder or across accounts, are the user-authored folders; nothing else is")
    func userAuthoredFoldersAreDraftsAndSent() throws {
        let text = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        let predicate = "private var isUserAuthoredFolder: Bool { switch selection { case .unified(let role): return role == .drafts || role == .sent case .folder(let f): return f.role == .drafts || f.role == .sent default: return false } }"
        #expect(Self.count(predicate, in: text) == 1)
    }

    @Test("The inbox gives the list rows, a thread's rows and the Triage rows the same user-authored-folder flag")
    func everyRowGetsTheFolderFlag() throws {
        let text = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        #expect(Self.count("showsRecipientInsteadOfSender: isUserAuthoredFolder", in: text) == 3)
        #expect(Self.count("showsRecipientInsteadOfSender: isUserAuthoredFolder, isDraftsFolder: isDraftsContext)", in: text) == 1, "an open thread's rows")
        #expect(Self.count("group.displayInfo(showsRecipients: isUserAuthoredFolder)", in: text) == 1, "the closed thread's row")
    }

    /// ios#2002: an open thread in Sent showed the user's own name on every row.
    @Test("An open thread's row shows the recipients in Drafts and Sent, the sender elsewhere, and a draft's missing subject",
          arguments: [true, false])
    @MainActor
    func threadChildRow(isAuthored: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted row")
        let header = MessageHeader(
            messageId: "1", subject: "(no subject)", from: "Me Myself", fromAddress: "me@example.com",
            to: "ann@example.com", date: Date(), snippet: "", folderId: "acc1:Drafts", accountId: "acc1",
            folderPath: "Drafts", isInInbox: false)
        try await HostedAccessibility.withAutomation {
            try await ThreadChatTests.mount(ThreadChildCardView(
                message: MessageSnapshot(from: header), showsRecipientInsteadOfSender: isAuthored, isDraftsFolder: isAuthored)) { view in
                try await ChatReplyRecoveryTests.waitUntil { !HostedAccessibility.labels(in: view).isEmpty }
                let said = HostedAccessibility.labels(in: view).joined(separator: "|")
                #expect(said.contains("To: ann@example.com") == isAuthored, "\(said)")
                #expect(said.contains("Me Myself") == !isAuthored, "\(said)")
                #expect(said.contains(MessageRowView.draftWithoutSubject) == isAuthored, "\(said)")
            }
        }
    }
}
