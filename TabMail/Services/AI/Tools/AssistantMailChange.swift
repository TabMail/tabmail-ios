/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Archives or deletes the assistant's emails of accounts that have an `AssistantMail`: one card and one tap per
/// email, one after the other (ADR-IOS-129).
///
/// It writes nothing about the emails on the device. The next sync takes a changed email out of its list, and one
/// is started after each change.
struct AssistantMailChange: Sendable {
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    struct Email: Sendable {
        let detail: Confirmation.EmailDetail
        let header: MessageHeader
        let account: Account
        let mail: any AssistantMail
    }

    /// The account couldn't be read, so nobody knows which way its emails go. Nothing was changed, and nothing may
    /// go into the mail queue instead.
    struct AccountUnreadable: LocalizedError {
        var errorDescription: String? { "This email's account can't be read. " + AssistantMailChange.nothingChanged }
    }

    let action: AssistantMailAction
    let emails: [Email]
    let context: ToolContext
    let sink: (any AgentUISink)?
    /// The user's setting as the request started.
    let marksRead: Bool

    private var support: AssistantMailSupport { context.assistantMail }

    /// Takes the emails that go this way out of a tool's lists. The way is the account's, so an account that is not
    /// connected right now doesn't fall back to the mail queue.
    static func take(
        _ action: AssistantMailAction, headers: inout [MessageHeader], numericIds: inout [Int],
        details: inout [Confirmation.EmailDetail], context: ToolContext, sink: (any AgentUISink)?
    ) async throws -> AssistantMailChange {
        let marksRead = AccountManager.markReadOnArchiveDeleteEnabled
        var ways: [String: (account: Account, mail: any AssistantMail)] = [:]
        if let mail = context.assistantMail.mail {
            for accountId in Set(headers.map(\.accountId)) {
                guard let account = try? await context.db.read({ db in try Account.fetchOne(db, key: accountId) }) else {
                    await sink?.deliverNote(Self.nothingChanged)
                    throw AccountUnreadable()
                }
                ways[accountId] = await mail(account).map { (account, $0) }
            }
        }
        let all = zip(headers, details).map { ($0, $1) }
        let others = all.filter { ways[$0.0.accountId] == nil }
        headers = others.map(\.0)
        details = others.map(\.1)
        numericIds = others.map(\.1.numericId)
        return AssistantMailChange(
            action: action,
            emails: all.compactMap { header, detail in
                ways[header.accountId].map { Email(detail: detail, header: header, account: $0.account, mail: $0.mail) }
            },
            context: context, sink: sink, marksRead: marksRead)
    }

    // MARK: - All emails

    /// How it ended for one email.
    private enum End {
        case changed
        /// The user said no to this one.
        case declined
        /// Nothing was changed, for this reason. The next email's turn comes.
        case skipped(String)
        /// Nothing was changed, and no further email's turn comes.
        case stopped(String)
        /// Nobody knows yet, so no further email's turn comes.
        case unclear
        /// This email's turn never came either. `isSaid`: a card has told the user that nothing was changed.
        case notAsked(String?, isSaid: Bool)
    }

    /// What the assistant hears: our own words, and the numbers it gave the emails itself.
    struct Report: Sendable {
        var changed: [Confirmation.EmailDetail] = []
        var declined: [Int] = []
        var notChanged: [Int] = []
        var reasons: [String] = []
        var unclear: [Int] = []
        var notAsked: [Int] = []

        var isComplete: Bool { declined.isEmpty && notChanged.isEmpty && unclear.isEmpty && notAsked.isEmpty }
        /// The user said no, or the request ended, before anything happened.
        var isCancelled: Bool { changed.isEmpty && unclear.isEmpty && !(declined.isEmpty && notAsked.isEmpty) }

        fileprivate mutating func add(reason: String) {
            if !reasons.contains(reason) { reasons.append(reason) }
        }
    }

    func run() async -> Report {
        var report = Report()
        for (index, email) in emails.enumerated() {
            let step = Confirmation.Step(number: index + 1, count: emails.count)
            let id = email.detail.numericId
            var ended = true, isSaid = false
            var reason: String?
            switch await change(email, step: step) {
            case .changed:
                report.changed.append(email.detail)
                ended = false
            case .declined:
                report.declined.append(id)
                ended = false
            case .skipped(let why):
                report.notChanged.append(id)
                report.add(reason: why)
                ended = false
            case .stopped(let why):
                report.notChanged.append(id)
                report.add(reason: why)
            case .unclear:
                report.unclear.append(id)
            case .notAsked(let why, let said):
                report.notAsked.append(id)
                reason = why
                isSaid = said
                if let why { report.add(reason: why) }
            }
            if ended {
                report.notAsked += emails.dropFirst(index + 1).map(\.detail.numericId)
                // A line about this one email would say the same again.
                if !(isSaid && emails.count == 1) { await tellNotAsked(report.notAsked.count, reason: reason) }
                break
            }
        }
        BackgroundSyncLogger.logDebug(
            "[AssistantMail] changed \(report.changed.count), declined \(report.declined.count), not changed \(report.notChanged.count), unclear \(report.unclear.count), not asked \(report.notAsked.count)")
        return report
    }

    private func tellNotAsked(_ count: Int, reason: String?) async {
        guard count > 0, let sink else { return }
        let line = emails.count == 1 ? Self.nothingChanged : "\(count) of \(emails.count) emails were not touched."
        await sink.deliverNote([reason, line].compactMap { $0 }.joined(separator: " "))
    }

    // MARK: - One email

    private func change(_ email: Email, step: Confirmation.Step) async -> End {
        guard let sink, await mayGoOn(sink) else { return .notAsked(nil, isSaid: false) }
        guard let signIn = await signIn(email, in: sink) else {
            // The user may have signed in and stopped the request, or left the chat, meanwhile.
            let isMissing = await email.mail.signIn() == nil
            return .notAsked(isMissing ? Self.signInNeeded : nil, isSaid: isMissing)
        }
        if let reason = await obstacle(email, signIn: signIn) {
            await show(email, step: step, in: sink).end(reason, isMade: false)
            return .skipped(reason)
        }

        // The server once made a change on this account without asking: the app asks first from then on.
        var ownCard: Confirmation.ResponseState?
        if AssistantAsksFirst.holds(.mail, accountId: email.header.accountId) {
            let (accepted, state) = await Confirmation.awaitConfirmation(
                action: action.cardAction, emails: [email.detail], step: step, underWay: Self.askingGoogle, via: sink)
            guard accepted, !Task.isCancelled else {
                await MainActor.run {
                    state.responded = true
                    state.end(Self.nothingChanged, isMade: false)
                }
                return await state.stopped || Task.isCancelled ? .stopped(Self.stopped) : .declined
            }
            if let reason = await obstacle(email, signIn: signIn) {
                await state.end(reason, isMade: false)
                return .skipped(reason)
            }
            ownCard = state
        }

        // Every request runs in a task of its own: Stop ends what comes after it, never the request halfway.
        let request = Task {
            await email.mail.request(action, messageId: email.header.messageId, marksRead: marksRead)
        }
        let first = await request.value
        guard case .asks(let open) = first else {
            if let ownCard { return await settle(email, first, on: ownCard, unasked: false) }
            let notice = await show(email, step: step, in: sink)
            return await settle(email, first, on: notice, unasked: true)
        }

        guard await mayGoOn(sink) else {
            await ownCard?.end(Self.nothingChanged, isMade: false)
            return .notAsked(nil, isSaid: ownCard != nil)
        }
        await ownCard?.end(Self.asksToo, isMade: nil)
        let (choice, state) = await Confirmation.askGoogle(
            open.question, action: action.cardAction, emails: [email.detail], step: step, via: sink)
        guard let choice else { return .stopped(Self.stopped) }
        if choice.id == GoogleQuestion.declineId {
            await state.end(Self.nothingChanged, isMade: false)
            Task { await open.decline() }
            return .declined
        }
        if let reason = await obstacle(email, signIn: signIn) {
            await state.end(reason, isMade: false)
            return .skipped(reason)
        }
        guard !Task.isCancelled else {
            await state.end(Self.nothingChanged, isMade: false)
            return .stopped(Self.stopped)
        }
        await state.end(Self.askingGoogle, isMade: nil)
        let answer = Task { await settle(email, open.answer(choice), on: state, unasked: false) }
        return await answer.value
    }

    /// The assistant's sign-in, offered in the chat first if it is missing.
    private func signIn(_ email: Email, in sink: any AgentUISink) async -> String? {
        if let signIn = await email.mail.signIn() { return signIn }
        // Google's sign-in page may still be closing, so the app need not be active again yet.
        guard await support.askToSignIn(email.account, sink), !Task.isCancelled, await sink.isOpen else { return nil }
        return await email.mail.signIn()
    }

    /// The chat is open in front of the user, and nobody pressed Stop.
    @MainActor
    private func mayGoOn(_ sink: any AgentUISink) -> Bool {
        !Task.isCancelled && sink.isOpen && support.isActive()
    }

    /// Why nothing may be sent for this email now. Asked before the first request, and again at the tap.
    private func obstacle(_ email: Email, signIn: String) async -> String? {
        guard await email.mail.signIn() == signIn else { return Self.signInChanged }
        let header = email.header
        let inboxId = MessageIdentity.headerId(
            accountId: header.accountId, folderPath: email.mail.inboxPath, messageId: header.messageId)
        // The folder a row is in decides, not its id: a row moved by hand keeps the id of the folder it came from
        // until a listing renames it. An email found under a label can be in the inbox too, in a row of its own.
        let (ids, folderPath) = action == .archive
            ? ([header.id, inboxId], email.mail.inboxPath) : ([header.id], header.folderPath)
        // The overlay first: a change leaves it only after its row is in the queue.
        guard !AssistantMailSupport.isInOverlay([header.id, inboxId]) else { return Self.userChangeWaits }
        let row = try? await context.db.read { db in
            (isThere: try MessageHeader.fetchAll(db, keys: ids).contains { $0.folderPath == folderPath },
             waits: try PendingOperationSnapshot.load(accountId: header.accountId, db: db).all.contains(header.messageId))
        }
        guard let row else { return Self.nothingChanged }
        guard row.isThere else { return action == .archive ? Self.notInInbox : Self.movedMeanwhile }
        return row.waits ? Self.userChangeWaits : nil
    }

    /// Brings one request to its end and says it on the card. `unasked`: nobody was asked about this change.
    private func settle(
        _ email: Email, _ answer: AssistantMailAnswer, on state: Confirmation.ResponseState, unasked: Bool
    ) async -> End {
        var answer = answer
        if case .unclear = answer {
            await state.end(action.unclear, isMade: nil)
            let reading = Task { await wasMoved(email) }
            if await reading.value { answer = .done }
        }
        switch answer {
        case .done:
            let header = email.header
            if unasked {
                AssistantAsksFirst.fromNowOn(.mail, accountId: header.accountId)
                await offerUndo(email, on: state)
            } else {
                await state.end(action.done, isMade: true)
            }
            Task {
                if action == .trash, marksRead, !header.isRead { await email.mail.markRead(messageId: header.messageId) }
                await support.sync(email.account)
            }
            return .changed
        case .refused(let refusal):
            let reason = Self.sentence(refusal)
            await state.end(reason, isMade: false)
            return .stopped(reason)
        case .asks:
            // It asks again after the answer; the app shows a change's question once.
            await state.end(Self.nothingChanged, isMade: false)
            return .stopped(Self.nothingChanged)
        case .unclear:
            // It isn't looked at again.
            await EmailDeleteTool.tellNotConfirmed(state, count: 1, action: action == .archive ? "Archive" : "Delete")
            return .unclear
        }
    }

    /// Whether the server shows the change. Reads only; the change is never sent again.
    private func wasMoved(_ email: Email) async -> Bool {
        for attempt in 0..<AssistantMailConfig.readings {
            if attempt > 0 { try? await Task.sleep(for: support.readingPause) }
            switch (action, await email.mail.place(of: email.header.messageId)) {
            case (.archive, .elsewhere), (.trash, .trash): return true
            default: continue
            }
        }
        return false
    }

    /// The notice about a change nobody was asked about. Undo is the user's own tap, over the account's own sign-in.
    @MainActor
    private func offerUndo(_ email: Email, on state: Confirmation.ResponseState) {
        let header = email.header
        let undo = AssistantMailUndo(
            account: email.account, messageId: header.messageId,
            from: email.mail.folderPath(after: action), to: action == .archive ? email.mail.inboxPath : header.folderPath,
            marksUnread: marksRead && !header.isRead)
        state.end(action.unasked, isMade: true)
        @MainActor func offer() {
            state.undo = {
                state.undo = nil
                switch await support.undo(undo) {
                case .done: state.end(undo.to == email.mail.inboxPath ? "Moved back to the inbox." : "Moved back.", isMade: false)
                case .userChangeWaits: state.outcome = Self.userChangeWaits
                case .failed:
                    state.outcome = "Not moved back. Check your connection and try again."
                    offer()
                }
            }
        }
        offer()
    }

    /// A card with nothing to tap: the email. The caller says on it what came of it.
    @MainActor
    private func show(_ email: Email, step: Confirmation.Step, in sink: any AgentUISink) -> Confirmation.ResponseState {
        let state = Confirmation.ResponseState()
        state.responded = true
        state.outcome = Self.askingGoogle
        sink.deliverConfirmation(Confirmation(
            action: action.cardAction, emails: [email.detail], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }, responseState: state, step: step))
        return state
    }

    // MARK: - Words

    static let nothingChanged = ConfirmedCalendarChange.nothingChanged
    static let askingGoogle = ConfirmedCalendarChange.askingGoogle
    static let notInInbox = "This email isn't in the inbox, so there is nothing to archive."
    static let movedMeanwhile = "This email was moved in the meantime. Nothing was changed."
    static let userChangeWaits = "Your own change to this email is still waiting. Nothing was changed."
    static let signInNeeded = AssistantSignInRequest.notConnected(.mail, forChange: false)
    static let signInChanged = "The assistant's sign-in changed in the meantime. Nothing was changed."
    static let stopped = "The request was stopped. Nothing was changed."
    static let asksToo = ConfirmedCalendarChange.googleAsksToo

    static func sentence(_ refusal: AssistantMailRefusal) -> String {
        switch refusal {
        case .noConnection: "No connection, so nothing was changed."
        case .tooManyRequests: "Google takes no more requests from TabMail right now. Nothing was changed."
        case .signInNeeded: signInNeeded + " " + nothingChanged
        case .usedUp(let why): why.prefix(1).uppercased() + why.dropFirst() + ". " + nothingChanged
        case .other: nothingChanged
        }
    }
}

private extension AssistantMailAction {
    var cardAction: AgentToolRouter.ActionConfirmation.ActionType { self == .archive ? .archive : .delete }
    var done: String { self == .archive ? "Archived in Gmail" : "Moved to Trash in Gmail" }
    var unasked: String { self == .archive ? "Archived without Google's question" : "Moved to Trash without Google's question" }
    var unclear: String {
        self == .archive ? "I can't tell yet whether this was archived." : "I can't tell yet whether this was moved to Trash."
    }
}

extension AssistantMailChange.Report {
    /// Adds what happened to a tool's own result. `verb` is the tool's: "archived" or "deleted".
    func add(to result: inout [String: Any], verb: String) {
        let count = changed.count + (result["\(verb)_count"] as? Int ?? 0)
        let subjects = (result["\(verb)_subjects"] as? [String] ?? []) + changed.map(\.subject)
        result["success"] = isComplete && (result["success"] as? Bool ?? true)
        result["\(verb)_count"] = count
        result["\(verb)_subjects"] = subjects
        if !declined.isEmpty {
            result["declined_ids"] = declined
            result["declined_message"] = "The user said no to \(declined.count) email(s). They were not changed."
        }
        if !notChanged.isEmpty { result["not_changed_ids"] = notChanged }
        if !reasons.isEmpty { result["not_changed_message"] = reasons.joined(separator: " ") }
        if !unclear.isEmpty {
            result["pending_ids"] = (result["pending_ids"] as? [Int] ?? []) + unclear
            let message = "It is not known yet whether \(unclear.count) email(s) were \(verb). Do not repeat the action."
            result["pending_message"] = [result["pending_message"] as? String, message].compactMap { $0 }.joined(separator: " ")
        }
        if !notAsked.isEmpty {
            result["not_asked_ids"] = notAsked
            result["not_asked_message"] = "The request ended before \(notAsked.count) email(s). They were not changed. Do not go on with them unless the user asks."
        }
    }
}
