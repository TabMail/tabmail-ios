/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The assistant's archive and trash on Google's server for assistants. It can take an email out of the inbox, mark it
/// as read and move it to the Trash, and nothing else: no label is ever added.
struct GoogleAssistantMail: AssistantMail {
    let accountId: String
    let connection: GoogleAssistantConnection

    let inboxPath = "INBOX"

    func folderPath(after action: AssistantMailAction) -> String {
        action == .archive ? GmailProvider.archivePath : "TRASH"
    }

    func signIn() async -> String? {
        guard let signIn = AccountManager.shared.assistantSignIn(accountId: accountId),
              signIn.permissions.contains(.mail) else { return nil }
        return signIn.id
    }

    func request(_ action: AssistantMailAction, messageId: String, marksRead: Bool) async -> AssistantMailAnswer {
        await Self.answer {
            let reply = switch action {
            case .archive:
                try await connection.start(.updateMessageLabels, arguments: Self.removing(
                    marksRead ? ["INBOX", "UNREAD"] : ["INBOX"], from: messageId))
            case .trash:
                try await connection.start(.trashMessage, arguments: ["messageId": .string(messageId)])
            }
            guard case .asks(let open) = reply else { return .done }
            return .asks(AssistantMailQuestion(
                question: open.question,
                answer: { choice in
                    await Self.answer {
                        _ = try await connection.answer(open, choice: choice.id)
                        return .done
                    }
                },
                decline: { await connection.decline(open) }))
        }
    }

    /// The end of a delete that is made, so it still goes out at the phone's own limit.
    func markRead(messageId: String) async {
        _ = try? await connection.finishing().start(.updateMessageLabels, arguments: Self.removing(["UNREAD"], from: messageId))
    }

    /// Reads nothing but the labels, also at the phone's own limit: it finds out how a sent change ended. A question
    /// about the reading is no answer.
    func place(of messageId: String) async -> AssistantMailPlace? {
        guard case .completed(let message) = try? await connection.finishing().start(.getMessage, arguments: [
            "messageId": .string(messageId), "messageFormat": .string("METADATA_ONLY"),
        ]), case .dictionary(let fields) = message.value, case .string(messageId) = fields["id"] else { return nil }
        // An email without labels can come without the field.
        var labels: [String] = []
        if case .array(let names) = fields["labelIds"] {
            labels = names.compactMap { if case .string(let name) = $0 { name } else { nil } }
        }
        if labels.contains("TRASH") { return .trash }
        return labels.contains(inboxPath) ? .inbox : .elsewhere
    }

    private static func removing(_ labels: [String], from messageId: String) -> [String: JSONValue] {
        ["messageId": .string(messageId), "removeLabelIds": .array(labels.map { .string($0) })]
    }

    /// Only what proves that nothing was changed is a refusal; everything else is unclear.
    private static func answer(_ request: () async throws -> AssistantMailAnswer) async -> AssistantMailAnswer {
        do {
            return try await request()
        } catch let error as GoogleAssistantError where error.provesNothingChanged {
            switch error {
            case .signInNeeded, .permissionMissing, .wrongAccount, .signInIncomplete: return .refused(.signInNeeded)
            case .refused(429): return .refused(.tooManyRequests)
            case .usedUp: return .refused(error.errorDescription.map(AssistantMailRefusal.usedUp) ?? .other)
            default: return .refused(.other)
            }
        } catch let error as URLError where error.madeNoConnection {
            return .refused(.noConnection)
        } catch {
            return .unclear
        }
    }
}
