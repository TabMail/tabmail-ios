/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import UIKit

/// The calendars as the assistant's tools get them. The accounts are chosen exactly as for everybody else; an
/// account the assistant reaches through a server of its own (`AccountManager.assistantCalendars`) then gives that
/// calendar, never its own one instead. The tools use only these functions.
extension CalendarProviderDispatch {

    /// The calendar a new event goes to.
    static func resolve(
        for invocation: ToolInvocation, change: Bool, db: (any DatabaseReader & Sendable)? = nil
    ) async throws -> (provider: any CalendarProvider, account: Account)? {
        guard let found = await resolve(db: db) else { return nil }
        return (try await assistantCalendar(found.provider, accountId: found.account.id, for: invocation, change: change), found.account)
    }

    /// The calendar of an event the assistant names.
    static func provider(
        accountId: String, for invocation: ToolInvocation, change: Bool
    ) async throws -> (any CalendarProvider)? {
        guard let own = await AccountManager.shared.calendarProviders[accountId] else { return nil }
        return try await assistantCalendar(own, accountId: accountId, for: invocation, change: change)
    }

    /// Every connected calendar, for reading. One without a sign-in stays in the list, so that the result names it
    /// as not read.
    static func resolveAll(for invocation: ToolInvocation) async throws -> [(provider: any CalendarProvider, account: Account)] {
        var calendars = await resolveAll()
        for index in calendars.indices {
            calendars[index].provider = try await assistantCalendar(
                calendars[index].provider, accountId: calendars[index].account.id, for: invocation, change: false)
        }
        return calendars
    }

    /// The assistant's calendar where the account has one, with its sign-in asked for first when that is missing.
    /// A change without the sign-in ends here, before anything is read or shown.
    private static func assistantCalendar(
        _ own: any CalendarProvider, accountId: String, for invocation: ToolInvocation, change: Bool
    ) async throws -> any CalendarProvider {
        guard let assistant = await AccountManager.shared.assistantCalendars[accountId] else { return own }
        let isReady = await AssistantSignInRequest.shared.ensure(
            .calendar, account: assistant.account, forChange: change, via: invocation.uiSink)
        guard isReady || !change else {
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": AssistantSignInRequest.notConnected(.calendar, forChange: true)
                    + " Tell the user that. They can also sign in under Settings, in the account.",
            ] as [String: Any]))
        }
        let sink = invocation.uiSink
        return assistant.provider.asking { question in
            await AgentToolRouter.ActionConfirmation.askGoogle(question, action: .calendarRead, via: sink).choice?.id
        }
    }
}

/// A change the assistant was asked for, from its first card to its end. The user has confirmed it on the app's own
/// card; Google may want to ask as well, and its question then comes on a card of its own, one change at a time, and
/// the change is sent once more with the answer. A delete of the user's own meeting goes to Google first, which
/// always asks about one: its question is then the only card (`delete`, ADR-IOS-132).
struct ConfirmedCalendarChange {
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    let action: Confirmation.ActionType
    /// The app's own card.
    let card: Confirmation.ResponseState
    let invocation: ToolInvocation

    /// What the app's card says from the user's tap until the tool knows how the change ended, where Google may still
    /// ask: nothing is changed yet. Nil for every other account, whose card keeps its own words.
    static func underWay(accountId: String) async -> String? {
        await AccountManager.shared.assistantCalendars[accountId] == nil ? nil : askingGoogle
    }

    static let askingGoogle = "Asking Google…"
    static let googleAsksToo = "Google asks too."
    static let nothingChanged = "Nothing was changed."
    static let signInChanged = "Nothing was changed, because the assistant's Google sign-in has changed. Please ask again."

    /// Makes `changes`, each with what its card shows, and returns how each ended, in their order: never `asks`.
    func make(_ changes: [(op: PendingCalendarOperation, event: Confirmation.CalendarEventDetail)]) async throws -> [CalendarOpOutcome] {
        let manager = AccountManager.shared
        let signIns = Dictionary(
            Set(changes.map(\.op.accountId)).map { ($0, manager.assistantSignIn(accountId: $0)) }, uniquingKeysWith: { $1 })
        var outcomes: [CalendarOpOutcome]
        do {
            outcomes = try await manager.makeCalendarChanges(
                changes.map(\.op), timeoutSeconds: CalendarToolHelpers.outcomeWaitSeconds)
        } catch {
            // They couldn't be queued, so nothing was sent.
            await MainActor.run { if card.outcome != nil { card.end(Self.nothingChanged, isMade: false) } }
            throw error
        }
        let asked = outcomes.indices.filter { outcomes[$0].asksTheUser }
        if !asked.isEmpty {
            await MainActor.run { card.outcome = Self.googleAsksToo }
            var isStopped = false
            for (place, index) in asked.enumerated() {
                guard case .asks(let open) = outcomes[index] else { continue }
                guard !isStopped else {
                    outcomes[index] = .declined
                    continue
                }
                let change = changes[index]
                (outcomes[index], isStopped) = await Self.ask(
                    open, action: action, about: change.op, event: change.event, signIn: signIns[change.op.accountId] ?? nil,
                    step: Self.step(place, of: asked.count), invocation: invocation)
            }
        }
        // Made: the card says it in its own words. Otherwise the tool puts its reason on the card, and until then
        // the card must not say that the change was made.
        let areMade = outcomes.allSatisfy(\.isMade), areDeclined = outcomes.allSatisfy(\.isDeclined)
        await MainActor.run {
            if areMade { card.outcome = nil } else if areDeclined { card.end(Self.nothingChanged, isMade: false) }
        }
        return outcomes
    }

    private static func step(_ index: Int, of count: Int) -> Confirmation.Step? {
        count > 1 ? .init(number: index + 1, count: count) : nil
    }

    /// Shows Google's question and sends the change once more with the choice. `isStopped`: the user wants no more of
    /// this request, so nothing is asked after it.
    private static func ask(
        _ open: GoogleAssistantConnection.OpenQuestion, action: Confirmation.ActionType, about op: PendingCalendarOperation,
        event: Confirmation.CalendarEventDetail, signIn: AccountManager.AssistantSignIn?,
        what: String? = nil, warnings: [String] = [], step: Confirmation.Step?, invocation: ToolInvocation
    ) async -> (outcome: CalendarOpOutcome, isStopped: Bool) {
        let manager = AccountManager.shared
        let (choice, state) = await Confirmation.askGoogle(
            open.question, action: action, calendarEvents: [event], what: what, warnings: warnings, step: step,
            via: invocation.uiSink)
        guard let choice else { return (.declined, true) }
        if choice.id == GoogleQuestion.declineId {
            await MainActor.run { state.end(nothingChanged, isMade: false) }
            // Whatever Google says to a no, it is one, so nobody waits for it.
            if let connection = await manager.assistantCalendars[op.accountId]?.provider.connection {
                Task { await connection.decline(open) }
            }
            return (.declined, false)
        }
        // The question may have been open for hours.
        guard !Task.isCancelled else {
            await MainActor.run { state.end(nothingChanged, isMade: false) }
            return (.declined, true)
        }
        guard let signIn, manager.assistantSignIn(accountId: op.accountId)?.id == signIn.id else {
            await MainActor.run { state.end(signInChanged, isMade: false) }
            return (.permanentFailure(reason: signInChanged), true)
        }
        var again = op
        again.id = UUID().uuidString
        again.createdAt = Date()
        let sent = again
        // In a task of its own: the user's Stop ends what comes after this change, never the change halfway.
        let outcome = try? await Task {
            try await manager.makeCalendarChanges(
                [sent], timeoutSeconds: CalendarToolHelpers.outcomeWaitSeconds, send: .answer(open, choice: choice.id))[0]
        }.value
        // It couldn't be queued, so it wasn't sent.
        guard let outcome else {
            await MainActor.run { state.end(nothingChanged, isMade: false) }
            return (.permanentFailure(reason: nothingChanged), true)
        }
        let (said, isMade): (String, Bool?) = switch outcome {
        case .success: (done(action), true)
        case .permanentFailure, .declined, .asks: (nothingChanged, false)
        case .unknown(let reason): (reason, nil)
        case .stillQueued, .timedOut: (AccountManager.cantTellReason, nil)
        }
        await MainActor.run { state.end(said, isMade: isMade) }
        return (outcome.asksTheUser ? .declined : outcome, false)
    }

    private static func done(_ action: Confirmation.ActionType) -> String {
        switch action {
        case .calendarEventCreate: "The event was created."
        case .calendarEventDelete: "The event was deleted."
        default: "The event was changed."
        }
    }

    /// What a tool answers when the user said no to Google's question.
    static var declined: ToolDeclinedError {
        ToolDeclinedError(output: ToolJSON.string(from: [
            "cancelled": true,
            "message": "The user said no to Google's question, or gave no answer. Nothing was changed.",
        ] as [String: Any]))
    }
}

// MARK: - Deletes

extension ConfirmedCalendarChange {
    /// One event to delete: the queued delete, the event as it was just read, and what its card shows.
    struct Deletion {
        let op: PendingCalendarOperation
        let event: GCalEvent
        let card: Confirmation.CalendarEventDetail
    }

    /// How deletes ended, in their order, never `asks`; and the app's own card, if there was one. The others say
    /// themselves how it ended. The app's card is about the last `onCard` of them.
    typealias Deleted = (outcomes: [CalendarOpOutcome], card: Confirmation.ResponseState?, onCard: Int)

    static let notTried = "It wasn't tried, because the one before it didn't end."

    /// Deletes `deletions`, one after the other. Google asks about each delete, so its question is the only card where
    /// `goesToGoogleFirst` says so. From the first one where it doesn't, the app's own card asks about all that are left.
    /// Nil: the user said no on that card before anything was deleted.
    static func delete(_ deletions: [Deletion], invocation: ToolInvocation) async throws -> Deleted? {
        var outcomes: [CalendarOpOutcome] = []
        while outcomes.count < deletions.count, await goesToGoogleFirst(deletions[outcomes.count], invocation: invocation) {
            let (outcome, isStopped) = await deleteAtGoogle(
                deletions[outcomes.count], step: step(outcomes.count, of: deletions.count), invocation: invocation)
            outcomes.append(outcome)
            guard !isStopped else {
                let rest: CalendarOpOutcome = outcome.isDeclined ? .declined : .permanentFailure(reason: notTried)
                return (outcomes + Array(repeating: rest, count: deletions.count - outcomes.count), nil, 0)
            }
        }
        let left = Array(deletions[outcomes.count...])
        guard let first = left.first else { return (outcomes, nil, 0) }
        let (confirmed, card) = await Confirmation.awaitConfirmation(
            action: .calendarEventDelete, calendarEvents: left.map(\.card),
            underWay: await underWay(accountId: first.op.accountId), via: invocation.uiSink)
        guard confirmed else {
            return outcomes.isEmpty ? nil : (outcomes + Array(repeating: .declined, count: left.count), nil, 0)
        }
        let change = ConfirmedCalendarChange(action: .calendarEventDelete, card: card, invocation: invocation)
        let changes = left.map { (op: $0.op, event: $0.card) }
        // What was deleted before is told, also when the rest couldn't be queued.
        guard !outcomes.isEmpty else { return (try await change.make(changes), card, left.count) }
        let made = try? await change.make(changes)
        return (outcomes + (made ?? Array(repeating: .permanentFailure(reason: nothingChanged), count: left.count)), card, left.count)
    }

    /// Says on the app's `card` how its deletes ended where they didn't all end the same way: a count, as on the mail
    /// cards (`EmailDeleteTool.tell`). A no is no failure. All of them deleted, or none after the user's no: `make` has
    /// said it.
    @MainActor
    static func tell(_ card: Confirmation.ResponseState, _ outcomes: [CalendarOpOutcome]) {
        let count = outcomes.count
        let there = outcomes.filter(\.isMade).count, declined = outcomes.filter(\.isDeclined).count
        var refused = 0
        // The calendar's own no. Beside a count only this one fits: the other reasons say that nothing was changed.
        var refusals: [String] = [], reasons: [String] = []
        for case .permanentFailure(let reason, _, let onCard) in outcomes {
            refused += 1
            if let onCard, !refusals.contains(onCard) { refusals.append(onCard) }
            if !reasons.contains(onCard ?? reason) { reasons.append(onCard ?? reason) }
        }
        let open = count - there - declined - refused
        guard there < count, declined < count else { return }
        if open == count {
            // The app looks again later and says how it ended.
            card.outcome = if case .unknown(let reason)? = outcomes.last { reason } else { AccountManager.cantTellReason }
            return
        }
        if refused == count {
            card.failureReason = reasons.joined(separator: " ")
            return
        }
        guard there > 0 || open > 0 else {
            card.end((["The events were not deleted."] + refusals).joined(separator: " "), isMade: false)
            return
        }
        card.heading = there > 0 ? "Deleted \(there) of \(count) events" : "Delete not confirmed"
        card.outcome = ([EmailDeleteTool.counted(
            of: count, "events",
            (there, "was deleted", "were deleted"), (declined + refused, "was not deleted", "were not deleted"),
            (open, "couldn't be confirmed", "couldn't be confirmed"))] + refusals).joined(separator: " ")
    }

    /// Whether Google surely asks about this delete, and the user is there to answer.
    private static func goesToGoogleFirst(_ deletion: Deletion, invocation: ToolInvocation) async -> Bool {
        let accountId = deletion.op.accountId
        guard !Task.isCancelled, let sink = invocation.uiSink, await isInFront(sink),
              !AssistantAsksFirst.holds(.calendar, accountId: accountId),
              let calendar = await AccountManager.shared.assistantCalendars[accountId]?.provider else { return false }
        return await calendar.isOwnMeeting(deletion.event, calendarId: deletion.op.calendarId)
    }

    @MainActor
    static func isInFront(_ sink: any AgentUISink, app: UIApplication.State = UIApplication.shared.applicationState) -> Bool {
        sink.isOpen && app != .background
    }

    private static func deleteAtGoogle(
        _ deletion: Deletion, step: Confirmation.Step?, invocation: ToolInvocation
    ) async -> (outcome: CalendarOpOutcome, isStopped: Bool) {
        let manager = AccountManager.shared, op = deletion.op
        let signIn = manager.assistantSignIn(accountId: op.accountId)
        // It couldn't be queued, so it wasn't sent.
        let outcome = (try? await manager.makeCalendarChanges(
            [op], timeoutSeconds: CalendarToolHelpers.outcomeWaitSeconds, send: .unasked))?[0] ?? .permanentFailure(reason: nothingChanged)
        if case .asks(let open) = outcome {
            return await ask(
                open, action: .calendarEventDelete, about: op, event: deletion.card, signIn: signIn,
                what: isSeries(deletion.event, deletedBy: open) ? "the whole series" : nil,
                warnings: warnings(deletion.event, deletedBy: open), step: step, invocation: invocation)
        }
        // Google didn't ask, so there is no card yet.
        let state = Confirmation.ResponseState()
        let hasGuests = !guests(of: deletion.event).isEmpty
        await MainActor.run {
            state.responded = true
            switch outcome {
            case .success:
                state.end("Google deleted \"\(deletion.card.title)\" without asking you."
                    + (hasGuests ? " Its guests may have been emailed." : ""), isMade: true)
            case .permanentFailure(let reason, _, let onCard):
                // A failed card shows its reason only as one that was said yes to.
                state.accepted = true
                state.failureReason = onCard ?? reason
            case .unknown(let reason): state.outcome = reason
            case .asks, .declined, .stillQueued, .timedOut: state.outcome = AccountManager.cantTellReason
            }
            invocation.uiSink?.deliverConfirmation(Confirmation(
                action: .calendarEventDelete, emails: [], contacts: [], calendarEvents: [deletion.card], templates: [],
                onRespond: { _ in }, responseState: state, step: step))
        }
        return (outcome, !outcome.isMade)
    }

    /// What Google's text doesn't say about the call `open` waits with.
    private static func warnings(_ event: GCalEvent, deletedBy open: GoogleAssistantConnection.OpenQuestion) -> [String] {
        var lines: [String] = []
        if isSeries(event, deletedBy: open) {
            lines.append("Every date is deleted, past ones too.")
        } else if event.recurringEventId?.isEmpty == false {
            lines.append("Only this date is deleted. The rest of the series stays.")
        }
        if open.emailsGuests, !guests(of: event).isEmpty { lines.append("Guests get an email.") }
        return lines
    }

    private static func isSeries(_ event: GCalEvent, deletedBy open: GoogleAssistantConnection.OpenQuestion) -> Bool {
        open.eventId == event.id && event.recurringEventId?.isEmpty != false && event.recurrence?.isEmpty == false
    }

    /// The people invited beside the user. Rooms are listed as guests too.
    private static func guests(of event: GCalEvent) -> [GCalAttendee] {
        let own = event.organizer?.email?.lowercased()
        return (event.attendees ?? []).filter {
            $0.`self` != true && $0.organizer != true && $0.email?.lowercased() != own
                && $0.email?.lowercased().hasSuffix("@resource.calendar.google.com") != true
        }
    }
}

/// Google once made a change of this kind without asking the user (`fromNowOn`). From then on the app's own card comes
/// first on this account. Set once and never cleared while the account is here: at worst it costs a tap more.
enum AssistantAsksFirst {
    private static func key(_ kind: GoogleAssistantPermission, _ accountId: String) -> String {
        "assistantAsksFirst.\(kind.rawValue).\(accountId)"
    }

    static func holds(_ kind: GoogleAssistantPermission, accountId: String) -> Bool {
        UserDefaults.standard.bool(forKey: key(kind, accountId))
    }

    static func fromNowOn(_ kind: GoogleAssistantPermission, accountId: String) {
        UserDefaults.standard.set(true, forKey: key(kind, accountId))
    }

    static func forget(accountId: String) {
        for kind in GoogleAssistantPermission.allCases { UserDefaults.standard.removeObject(forKey: key(kind, accountId)) }
    }
}

extension CalendarOpOutcome {
    var asksTheUser: Bool { if case .asks = self { true } else { false } }
    var isMade: Bool { if case .success = self { true } else { false } }
    var isDeclined: Bool { if case .declined = self { true } else { false } }
}
