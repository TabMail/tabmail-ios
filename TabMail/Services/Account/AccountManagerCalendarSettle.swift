/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A calendar change is sent once, right after the user confirmed it, and never later (ADR-IOS-133).
/// It ends in one of three ways: made, nothing changed, or not known (the request left the phone and
/// no answer came). A change whose end is not known is only read from then on: once when the calling
/// tool's wait ends, and once more at the next drain, which decides.
extension AccountManager {

    // MARK: - What the user and the assistant are told

    static let notConnectedReason = "No connection, so nothing was changed. Please ask again when you're connected."
    static let noAnswerReason = "Nothing was changed, because your calendar didn't answer in time. Please ask again."
    static let earlierNotSettledReason = "Nothing was changed, because an earlier change to this calendar didn't go through."
    static let notShownYetReason = "Your calendar doesn't show this change yet. TabMail checks once more and tells you."
    static let cantTellReason = "I can't tell yet whether this was changed. TabMail checks when you're connected again and tells you."

    // MARK: - Making a change

    /// Queue `ops`, which the user has just confirmed, and wait for how each ends, in their order.
    /// Without a connection nothing is written.
    func makeCalendarChanges(
        _ ops: [PendingCalendarOperation], timeoutSeconds: Double, send: CalendarSend = .first
    ) async throws -> [CalendarOpOutcome] {
        guard NetworkMonitor.checkConnected() else {
            return ops.map { _ in .permanentFailure(reason: Self.notConnectedReason) }
        }
        try await queueCalendarOperations(ops, send: send)
        return await withTaskGroup(of: (Int, CalendarOpOutcome).self) { group in
            for (index, op) in ops.enumerated() {
                group.addTask {
                    let outcome = await self.awaitCalendarOpOutcome(opId: op.id, timeoutSeconds: timeoutSeconds)
                    guard case .timedOut = outcome else { return (index, outcome) }
                    return (index, await self.outcomeAfterWait(op))
                }
            }
            var outcomes = [CalendarOpOutcome](repeating: .timedOut, count: ops.count)
            for await (index, outcome) in group { outcomes[index] = outcome }
            return outcomes
        }
    }

    /// How `op` stands when its tool stops waiting. One that was not sent yet is withdrawn.
    private func outcomeAfterWait(_ op: PendingCalendarOperation) async -> CalendarOpOutcome {
        if calendarOpsToSend.removeValue(forKey: op.id) != nil {
            await deleteCalendarOp(op.id)
            return .permanentFailure(reason: NetworkMonitor.checkConnected() ? Self.noAnswerReason : Self.notConnectedReason)
        }
        let row = await storedRow(op.id)
        if let row, let open = Self.unfinished(row) { return open }
        // It ended just before this waiter was there to hear it.
        if let row, let kind = row.failureKind, kind != .made {
            await markCalendarFailureSeen(op.id)
            await LateCalendarFailureStore.shared.reload()
            return Self.outcome(kind: kind, reason: row.failureReason ?? kind.userReason, createdRealId: nil)
        }
        let isMade = row?.failureKind == .made
        guard let provider = calendar(ofChangeTo: op.accountId, neverWaits: true) else { return .unknown(reason: Self.cantTellReason) }
        do {
            let reading = try await readCalendarChange(op, provider: provider)
            guard reading.isThere || isMade else { return .unknown(reason: Self.notShownYetReason) }
            // The write may have landed since the row was read: its record is needed for the put-back.
            if let row = await storedRow(op.id), let open = Self.unfinished(row) { return open }
            if let row { noteIfUnasked(row) }
            await deleteCalendarOp(op.id)
            await LateCalendarFailureStore.shared.reload()
            return .success(createdRealId: reading.createdRealId)
        } catch {
            BackgroundSyncLogger.logDebug("[CalendarQueue] Could not read \(op.operationType) \(op.id) back: \(error.textFreeSummary)")
            return .unknown(reason: Self.cantTellReason)
        }
    }

    private func storedRow(_ id: String) async -> PendingCalendarOperation? {
        try? await dbPool.read { db in try PendingCalendarOperationQueries.row(db, id: id) }
    }

    /// What a tool that stops waiting hears of a change only the queue can finish, nil of any other:
    /// a part is made, or a series' write is out and what it reset may still have to be put back.
    private static func unfinished(_ row: PendingCalendarOperation) -> CalendarOpOutcome? {
        guard row.status != PendingStatus.failed.rawValue else { return nil }
        if row.hasBegun { return .stillQueued }
        return row.seriesWriteIsOpen ? .unknown(reason: cantTellReason) : nil
    }

    /// What a waiting tool hears when the queue ends an operation as `kind`.
    static func outcome(
        kind: CalendarFailureKind, reason: String, createdRealId: String?, earlierTitle: String? = nil, onCard: String? = nil
    ) -> CalendarOpOutcome {
        switch kind {
        case .made: return .success(createdRealId: createdRealId)
        case .notShown, .unclear: return .unknown(reason: reason)
        default: return .permanentFailure(reason: reason, earlierTitle: earlierTitle, onCard: onCard)
        }
    }

    func deleteCalendarOp(_ id: String) async {
        do {
            try await retryWrite(dbPool, label: "CalendarQueue") { db in
                try PendingCalendarOperationQueries.deleteRow(db, id: id)
            }
        } catch {
            // The row is only read from now on, so the change is not made a second time.
            BackgroundSyncLogger.logError("[CalendarQueue] could not delete settled op \(id): \(error)", source: "CalendarQueue")
        }
    }

    // MARK: - At a later drain

    /// Reads a change that is not sent any more and ends it by what the calendar shows; nil when the
    /// calendar gave no answer, and the change stays to be read at the next drain.
    func settleCalendarOp(_ op: PendingCalendarOperation, provider: any CalendarProvider) async -> Bool? {
        do {
            let reading = try await readCalendarChange(op, provider: provider)
            let kind: CalendarFailureKind = reading.isThere ? .made : .notShown
            if reading.isThere { noteIfUnasked(op) }
            await retireAndAnnounce(op, reason: kind.userReason, kind: kind, createdRealId: reading.createdRealId)
            return reading.isThere
        } catch {
            BackgroundSyncLogger.logDebug("[CalendarQueue] Could not read \(op.operationType) \(op.id) back: \(error.textFreeSummary)")
            // The account's later changes wait for this one, so a reading that won't ever succeed ends it.
            if op.retryCount > 0, (error as? GoogleAssistantError)?.isLasting == true {
                await retireAndAnnounce(op, reason: CalendarFailureKind.unclear.userReason, kind: .unclear)
                return false
            }
            if Self.isCalendarOAuthReauthRequired(error) || Self.isCalendarMissingScopeError(error) { markAuthFailed(op.accountId) }
            do {
                try await retryWrite(dbPool, label: "CalendarQueue") { db in
                    guard var row = try PendingCalendarOperationQueries.row(db, id: op.id) else { return }
                    row.status = PendingStatus.queued.rawValue
                    row.retryCount += 1
                    try PendingCalendarOperationQueries.updateForRetry(db, row, argumentsChanged: false)
                }
            } catch {
                BackgroundSyncLogger.logError("[CalendarQueue] could not requeue op \(op.id): \(error)", source: "CalendarQueue")
            }
            return nil
        }
    }

    /// Whether `op` is the same kind of change to the same event as `earlier`, or both are new events.
    static func asksForTheSame(_ op: PendingCalendarOperation, as earlier: PendingCalendarOperation) -> Bool {
        op.accountId == earlier.accountId && op.operationType == earlier.operationType
            && (op.operationType == CalendarOperationType.create.rawValue || op.eventId == earlier.eventId)
    }

    /// Why `new` is not sent. The user reads it on the card, the assistant in its answer.
    static func earlierIsThereReason(for new: PendingCalendarOperation) -> String {
        let isCreate = new.operationType == CalendarOperationType.create.rawValue
        return (isCreate
            ? "The event you asked for earlier is in the calendar after all, so nothing new was created."
            : "Your earlier change to this event was made after all, so nothing new was changed.")
            + " If this one is still wanted too, please ask for it again"
    }

    // MARK: - What an error says

    /// How a change ends on an error no terminal arm claims, or nil when the server may have made it.
    static func nothingChanged(_ error: Error) -> (kind: CalendarFailureKind, reason: String)? {
        if case ExchangeCalendarError.mailboxFull = error {
            return (.mailboxFull, "Nothing was changed. " + CalendarFailureKind.mailboxFull.userReason)
        }
        if let error = error as? GoogleAssistantError {
            guard error.provesNothingChanged else { return nil }
            let why = error.errorDescription.map { ", because \($0)" } ?? ""
            return (error == .refused(429) ? .busy : .notSent, "Nothing was changed\(why).")
        }
        // Another app changed the event between its read and this write, so the write was refused.
        switch error {
        case CalDAVError.preconditionFailed, ExchangeCalendarError.seriesBusy:
            return (.busy, "Nothing was changed, because the event was just changed elsewhere. Please ask again.")
        default: break
        }
        // The server refused it for now: 423 Locked, 425 Too Early, 429 Too Many Requests.
        // 408, 409 and 5xx leave open whether it was made.
        let status: Int? = switch error {
        case GoogleCalendarError.httpError(let code, _): code
        case ExchangeCalendarError.httpError(let code, _): code
        case CalDAVError.httpError(let code, _): code
        default: nil
        }
        if let status, [423, 425, 429].contains(status) {
            return (.busy, "Nothing was changed. " + CalendarFailureKind.busy.userReason)
        }
        if let error = error as? URLError, error.madeNoConnection { return (.notSent, notConnectedReason) }
        return nil
    }

    // MARK: - Reading a change back

    struct CalendarReading: Sendable {
        let isThere: Bool
        /// The id the calendar gave a new event.
        var createdRealId: String?
    }

    /// Whether the calendar shows `op`'s change. Writes nothing. Throws when the calendar gave no
    /// answer; one that can't be read for good counts as not shown.
    func readCalendarChange(_ op: PendingCalendarOperation, provider: any CalendarProvider) async throws -> CalendarReading {
        do {
            return try await readChange(op, provider: provider)
        } catch where Self.isCalendarUnsupportedError(error) || Self.isCalendarNotFoundError(error) || Self.isCalendarBadRequestError(error) {
            return CalendarReading(isThere: false)
        }
    }

    private func readChange(_ op: PendingCalendarOperation, provider: any CalendarProvider) async throws -> CalendarReading {
        guard let type = CalendarOperationType(rawValue: op.operationType), let eventId = op.eventId else {
            return CalendarReading(isThere: false)
        }
        let calendarId: String
        if let id = op.calendarId { calendarId = id } else {
            calendarId = await CalendarProviderDispatch.defaultCalendarIdForCreation(for: provider)
        }
        let args = op.arguments
        switch type {
        case .create:
            let zone = try CalendarToolHelpers.resolveWriteTimeZone(args, consequence: "it did not create the event")
            let start = CalendarToolHelpers.stringArgOpt(args, "start_iso").flatMap {
                CalendarToolHelpers.toolInstant($0, timeZone: zone, allDay: CalendarToolHelpers.boolArg(args, "all_day") == true)
            }
            // As the queue built it for the write.
            var event = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: CalendarToolHelpers.boolArg(args, "all_day"))
            event.id = eventId
            let id = try await provider.createdEventId(
                calendarId: calendarId, event: event, start: start ?? op.createdAt, askedAt: op.createdAt)
            return CalendarReading(isThere: id != nil, createdRealId: id)
        case .delete:
            return CalendarReading(isThere: try await provider.liveEvent(calendarId: calendarId, eventId: eventId) == nil)
        case .edit:
            guard let event = try await editedEvent(eventId: eventId, calendarId: calendarId, args: args, provider: provider) else {
                return CalendarReading(isThere: false)
            }
            return CalendarReading(isThere: try CalendarToolHelpers.shows(event, edit: args))
        }
    }

    /// The event the edit `args` wrote, as the calendar has it now: the series for an edit of every
    /// occurrence, the occurrence for an edit of one. A moved occurrence is looked up at its new start.
    private func editedEvent(
        eventId: String, calendarId: String, args: [String: JSONValue], provider: any CalendarProvider
    ) async throws -> GCalEvent? {
        guard let named = try await provider.liveEvent(calendarId: calendarId, eventId: eventId) else { return nil }
        let recurrenceId = CalendarToolHelpers.stringArgOpt(args, "recurrence_id")
        let scope = CalendarToolHelpers.stringArgOpt(args, "edit_scope")?.lowercased() ?? (recurrenceId == nil ? "all" : "this_only")
        if let seriesId = named.recurringEventId, !seriesId.isEmpty, seriesId != eventId {
            return scope == "all" ? try await provider.liveEvent(calendarId: calendarId, eventId: seriesId) : named
        }
        guard scope == "this_only", let recurrenceId, !(named.recurrence ?? []).isEmpty else { return named }
        let editZone = try CalendarToolHelpers.resolveWriteTimeZone(args, consequence: "it did not change the event")
        var start = recurrenceId, zone = try CalendarToolHelpers.recurrenceIdZone(args, editZone: editZone)
        if let moved = CalendarToolHelpers.stringArgOpt(args, "start_iso").flatMap({ CalendarToolHelpers.toolInstant($0, timeZone: editZone) }) {
            start = FixedDateFormat.formatter("yyyy-MM-dd'T'HH:mm:ss", timeZone: editZone).string(from: moved)
            zone = editZone
        }
        return try await provider.occurrence(calendarId: calendarId, eventId: eventId, recurrenceId: start, recurrenceIdZone: zone)
    }
}

extension CalendarProvider {
    /// The event as the calendar has it now, or nil when the calendar says it is gone.
    func liveEvent(calendarId: String, eventId: String) async throws -> GCalEvent? {
        do {
            let event = try await getEvent(calendarId: calendarId, eventId: eventId)
            return event.status == "cancelled" ? nil : event
        } catch where AccountManager.isCalendarNotFoundError(error) {
            return nil
        } catch GoogleCalendarError.httpError(410, _), ExchangeCalendarError.httpError(410, _), CalDAVError.httpError(410, _) {
            return nil
        }
    }

    func createdEventId(calendarId: String, event: GCalEventInput, start: Date, askedAt: Date) async throws -> String? {
        guard let clientId = event.id else { return nil }
        return try await liveEvent(calendarId: calendarId, eventId: clientId)?.id
    }
}

extension CalendarToolHelpers {
    /// Whether `event` has every value the edit `arguments` asked for. A calendar may store a text
    /// with markup or other spaces (Outlook keeps notes as HTML), so texts are compared without them.
    static func shows(_ event: GCalEvent, edit arguments: [String: JSONValue]) throws -> Bool {
        func plain(_ text: String?) -> String {
            (text ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression).filter { !$0.isWhitespace }
        }
        let isAllDay = event.start?.date != nil
        let asked = try buildGCalEventInput(arguments, isAllDay: isAllDay)
        let zone = try resolveWriteTimeZone(arguments, consequence: "it did not change the event")
        for (value, shown) in [(asked.summary, event.summary), (asked.location, event.location), (asked.description, event.description)] {
            if let value, plain(value) != plain(shown) { return false }
        }
        if let value = asked.transparency, value != event.transparency ?? "opaque" { return false }
        if let value = boolArg(arguments, "all_day"), value != isAllDay { return false }
        for (key, date, shown, instant) in [
            ("start_iso", asked.startDate, event.start?.date, event.startDate), ("end_iso", asked.endDate, event.end?.date, event.endDate),
        ] {
            guard let value = stringArgOpt(arguments, key) else { continue }
            if isAllDay ? date != shown : toolInstant(value, timeZone: zone) != instant { return false }
        }
        guard let change = asked.attendeeChange else { return true }
        let guests = Set((event.attendees ?? []).compactMap { $0.email?.lowercased() })
        let added = Set(change.adds.map { $0.email.lowercased() })
        guard added.isSubset(of: guests), guests.isDisjoint(with: Set(change.removes).subtracting(added)) else { return false }
        let own = Set((event.attendees ?? []).filter { $0.organizer == true || $0.`self` == true }.compactMap { $0.email?.lowercased() }
            + [event.organizer?.email?.lowercased()].compactMap { $0 })
        return !change.clearAll || guests.subtracting(added).isSubset(of: own)
    }
}
