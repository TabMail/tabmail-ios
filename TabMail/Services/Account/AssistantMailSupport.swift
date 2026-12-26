/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import UIKit

enum AssistantMailConfig {
    /// How often the app looks where an email is after an unclear answer, and how long it waits in between.
    static let readings = 2
    static let readingPause: Duration = .seconds(2)
}

/// A change to take back: the email by the server's own ID, so it works before any sync has seen the change.
struct AssistantMailUndo: Sendable, Equatable {
    let account: Account
    let messageId: String
    let from: String
    let to: String
    let marksUnread: Bool

    enum End: Sendable {
        case done
        /// The user's own change to this email is just being written. It wins.
        case userChangeWaits
        case failed
    }
}

/// What `AssistantMailChange` needs from the app. Tests give their own.
struct AssistantMailSupport: Sendable {
    /// The way an account has for the assistant's changes; nil: they go through the mail queue. It asks about the
    /// account, never about its mail connection. Nil itself in a build without such a way, which reads no account.
    var mail: (@Sendable (Account) async -> (any AssistantMail)?)?
    /// Offers the missing sign-in in the chat. Returns whether the user signed in.
    var askToSignIn: @Sendable (Account, any AgentUISink) async -> Bool
    var isActive: @MainActor @Sendable () -> Bool
    /// One ordinary sync of the account.
    var sync: @Sendable (Account) async -> Void
    var undo: @Sendable (AssistantMailUndo) async -> AssistantMailUndo.End
    var readingPause: Duration = AssistantMailConfig.readingPause

    static var live: AssistantMailSupport {
        var support = AssistantMailSupport(
            askToSignIn: { await AssistantSignInRequest.shared.ensure(.mail, account: $0, forChange: true, via: $1) },
            isActive: { UIApplication.shared.applicationState == .active },
            sync: { await AccountManager.shared.syncAfterAssistantChange($0) },
            undo: { await AccountManager.shared.undoAssistantChange($0) })
        if !AccountManager.shared.assistantClientId.isEmpty {
            support.mail = { await AccountManager.shared.assistantMail(for: $0) }
        }
        return support
    }

    static func isInOverlay(_ headerIds: [String]) -> Bool {
        let overlay = AccountManager.shared.snapshotOverlay()
        return headerIds.contains {
            AccountManager.shared.snapshotOverlayMutation(forCurrentHeaderId: $0, in: overlay) != nil
        }
    }
}

extension AccountManager {
    /// The assistant's own way to change this account's emails, also while the account isn't connected or the
    /// assistant isn't signed in: its emails never go into the mail queue instead.
    func assistantMail(for account: Account) async -> (any AssistantMail)? {
        guard assistantUsesOwnServer(account) else { return nil }
        return GoogleAssistantMail(
            accountId: account.id,
            connection: assistantConnection(for: account, service: await oauthService))
    }

    /// An ordinary trigger, foreground only: it takes a free turn, or asks for the account's follow-up.
    func syncAfterAssistantChange(_ account: Account) async {
        guard account.isActive,
              await MainActor.run(body: { UIApplication.shared.applicationState == .active }) else { return }
        if await foregroundSyncOne(account).hadChanges { NSEDataBridge.mirrorLastHistoryIds() }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
    }

    /// The user's Undo on the notice about a change they weren't asked about. It uses the account's own sign-in, as
    /// every other action of the user's. Only that button calls it. A change of the user's own that already waits in the
    /// mail queue runs after it and has the last word.
    func undoAssistantChange(_ undo: AssistantMailUndo) async -> AssistantMailUndo.End {
        let ids = [undo.from, undo.to].map {
            MessageIdentity.headerId(accountId: undo.account.id, folderPath: $0, messageId: undo.messageId)
        }
        guard !AssistantMailSupport.isInOverlay(ids) else { return .userChangeWaits }
        guard let provider = provider(accountId: undo.account.id) else { return .failed }
        do {
            try await provider.move(ids: [undo.messageId], from: undo.from, to: undo.to)
        } catch {
            BackgroundSyncLogger.logDebug("[AssistantMail] Undo failed: \(error.textFreeSummary)")
            return .failed
        }
        if undo.marksUnread {
            ids.forEach(UserUnread.note)
            try? await provider.markUnread(ids: [undo.messageId], folder: undo.to)
        }
        Task { await syncAfterAssistantChange(undo.account) }
        return .done
    }
}
