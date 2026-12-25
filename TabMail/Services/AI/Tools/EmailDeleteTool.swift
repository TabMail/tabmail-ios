/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Client-side `email_delete` tool matching TB addon's `email_delete.js`.
/// Resolves numeric IDs to real messages, shows confirmation card, then deletes
/// via AccountManager's optimistic UI + pending operation queue.
struct EmailDeleteTool: AgentTool, Sendable {
    let name = "email_delete"
    private let ctx: ToolContext

    init(context: ToolContext? = nil) {
        self.ctx = context ?? ToolContext()
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    /// ADR-IOS-053: real entry point — delivers the confirmation card to the
    /// invoking session via `invocation.uiSink` (nil sink → declined fast-fail).
    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // Parse unique_ids array (numeric IDs from ChatIdTranslator)
        let numericIds = Self.parseUniqueIds(arguments)
        guard !numericIds.isEmpty else {
            return #"{"error": "missing or empty unique_ids array"}"#
        }

        // Stamped BEFORE the reads whose headers the confirmation card shows;
        // the move below runs under it, so if the rows' folder finishes a
        // UIDVALIDITY reset after this point (the wait for the user is
        // unbounded) the move is refused instead of acting on a different email
        // re-seated at the same id.
        let cardStamp = FolderResetGeneration.current()

        // Resolve numeric IDs to MessageHeaders
        let translator = ctx.translator
        var resolved: [MessageHeader] = []
        /// Parallel to `resolved` — the agent-facing numeric id for each resolved
        /// header, so the per-id dispositions below can be reported back in the
        /// same vocabulary the agent used (T4.V8).
        var resolvedNumericIds: [Int] = []
        var emailDetails: [AgentToolRouter.ActionConfirmation.EmailDetail] = []
        var failedIds: [Int] = []

        for numericId in numericIds {
            guard let realId = await translator.toRealId(numericId) else {
                failedIds.append(numericId)
                continue
            }
            let header: MessageHeader? = try await ctx.db.read { db in
                try MessageHeader.fetchOne(db, key: realId)
            }
            // Demo boundary (ADR-IOS-038): headerAccessible blocks acting on a
            // real email from demo (and vice versa) via stale translator IDs.
            if let header, DemoToolGuard.headerAccessible(header) {
                resolved.append(header)
                resolvedNumericIds.append(numericId)
                emailDetails.append(.init(
                    numericId: numericId,
                    subject: header.subject.isEmpty ? "(No subject)" : header.subject,
                    from: header.from,
                    date: header.date
                ))
            } else {
                failedIds.append(numericId)
            }
        }

        if resolved.isEmpty {
            return #"{"error": "none of the specified emails could be found"}"#
        }

        // Emails the assistant changes on a server of its own leave the lists here; the rest is unchanged for the
        // others. A no to their card ends the whole request.
        let direct = try await AssistantMailChange.take(
            .trash, headers: &resolved, numericIds: &resolvedNumericIds, details: &emailDetails,
            context: ctx, sink: invocation.uiSink)
        if resolved.isEmpty {
            let report = await direct.run()
            var result: [String: Any] = [:]
            report.add(to: &result, verb: "deleted")
            if !failedIds.isEmpty {
                result["success"] = false
                result["failed_ids"] = failedIds
                result["warning"] = "\(failedIds.count) email(s) could not be found"
            }
            guard report.isCancelled else { return ToolJSON.string(from: result) }
            result["cancelled"] = true
            throw ToolDeclinedError(output: ToolJSON.string(from: result))
        }

        // Suspend until user confirms or declines (cancellation-safe).
        let (confirmed, card) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            action: .delete,
            emails: emailDetails,
            via: invocation.uiSink
        )

        guard confirmed else {
            BackgroundSyncLogger.logDebug("[EmailDeleteTool] User declined to delete \(resolved.count) emails")
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": "User declined to delete. This likely means the wrong emails were selected. Use inbox_read to verify the correct emails before retrying.",
            ] as [String: Any]))
        }

        // Perform delete via the coordinated overlay + FIFO write-queue path
        // (ADR-IOS-057 vicinity): re-resolves fresh headers INSIDE the queued
        // closure so the write acts on row truth at execution time, not this
        // `resolved` snapshot — which may have gone stale during the
        // unbounded confirmation wait above. `resolved` is still used for the
        // confirmation card display and the response payload below.
        //
        // 🚨 THE RE-RESOLVE NEEDS A WITNESS — see the identical note in
        // `EmailArchiveTool.execute`. TabMail never permanently deletes (`.trash`
        // is a move to the Trash folder), so the failure mode here is not lost
        // mail; it is the user's confirmed delete landing on a message they were
        // never shown, which is the same C3 misattribution and is exactly as
        // forbidden. `ExpectedMessageIdentity.map` reads the witness off the
        // headers already rendered on the confirmation card — zero extra I/O.
        let admission = await FolderResetGeneration.$gestureStamp.withValue(cardStamp) {
            await AccountManager.shared.performCoordinatedRoleMove(
                ids: resolved.map(\.id), role: .trash,
                expectedIdentities: ExpectedMessageIdentity.map(resolved))
        }
        // T4.V8 (PORT of `v2final:EmailDeleteTool.execute`, commit `b1c89ad4a`):
        // report only DURABLY ADMITTED work as deleted. This call previously
        // reported `"success": true` with `deleted_count == resolved.count`
        // unconditionally, so a refused admission, a rolled-back write, or a
        // vanished row all read to the agent exactly like a completed delete.
        let actedHeaderIds = admission.admittedIds
        // A PENDING id is still outstanding and its outcome is unconfirmed — it
        // must never be reported as `failed`, or the agent may retry it itself
        // and act twice.
        let pendingHeaderIds = admission.pendingIds
        // What was asked for holds for an email that was there before: neither done now nor failed.
        let alreadyThereIds = zip(resolvedNumericIds, resolved)
            .filter { admission.alreadyThereIds.contains($0.1.id) }
            .map(\.0)
        let terminalHeaderIds = admission.failedIds.subtracting(admission.alreadyThereIds)
        let acted = zip(resolvedNumericIds, resolved).filter { actedHeaderIds.contains($0.1.id) }
        let pendingIds = zip(resolvedNumericIds, resolved)
            .filter { pendingHeaderIds.contains($0.1.id) }
            .map(\.0)
        let terminalResolvedIds = zip(resolvedNumericIds, resolved)
            .filter { terminalHeaderIds.contains($0.1.id) }
            .map(\.0)
        failedIds.append(contentsOf: terminalResolvedIds)
        await EmailDeleteTool.tell(card, about: resolved.map(\.id), admission, action: "Delete", done: "deleted")

        let subjects = acted.map { $0.1.subject.isEmpty ? "(No subject)" : $0.1.subject }
        let complete = acted.count + alreadyThereIds.count == resolved.count
            && failedIds.isEmpty
            && pendingIds.isEmpty
        var result: [String: Any] = [
            "success": complete,
            "deleted_count": acted.count,
            "deleted_subjects": subjects,
        ]
        if !alreadyThereIds.isEmpty {
            result["already_there_ids"] = alreadyThereIds
            result["already_there_message"] = "\(alreadyThereIds.count) email(s) were already in the trash"
        }
        if !pendingIds.isEmpty {
            result["pending_ids"] = pendingIds
            result["pending_message"] =
                "\(pendingIds.count) email action(s) are still outstanding — their outcome could not be confirmed. Do not repeat the action."
        }
        if !failedIds.isEmpty {
            result["failed_ids"] = failedIds
            result["warning"] = "\(failedIds.count) email(s) could not be deleted"
        }
        // See `EmailArchiveTool.execute`'s identical block: a content-identity
        // refusal is not retryable under the same id, so it gets its own line
        // instead of being folded into the generic failure count.
        let identityChangedIds = zip(resolvedNumericIds, resolved)
            .filter { admission.identityRefusedIds.contains($0.1.id) }
            .map(\.0)
        if !identityChangedIds.isEmpty {
            result["identity_changed_ids"] = identityChangedIds
            result["identity_changed_message"] =
                "\(identityChangedIds.count) email(s) were NOT deleted: the message at that id is no longer the one shown on the confirmation card, so acting on it would have hit the wrong email. Use inbox_read to re-read the mailbox and confirm again with the new ids."
        }

        if !direct.emails.isEmpty { await direct.run().add(to: &result, verb: "deleted") }

        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[EmailDeleteTool] Admitted \(acted.count), pending \(pendingIds.count), terminal \(failedIds.count)")
        }

        return ToolJSON.string(from: result)
    }

    // MARK: - Helpers

    /// Says on the card what became of its emails, unless all are where the user wanted them: then the card's own words
    /// are true. An email that was there before counts as done. "Not confirmed" is every answer that leaves the email open
    /// (`pendingIds`): a read or write that failed, no such folder known yet, an unknown epoch, or a move that still waits
    /// for an earlier one.
    @MainActor
    static func tell(
        _ card: AgentToolRouter.ActionConfirmation.ResponseState, about ids: [String], _ admission: RoleMoveAdmission,
        action: String, done: String
    ) {
        let there = ids.filter { admission.admittedIds.contains($0) || admission.alreadyThereIds.contains($0) }.count
        let refused = ids.filter { admission.failedIds.contains($0) && !admission.alreadyThereIds.contains($0) }.count
        let open = ids.count - there - refused
        if there == ids.count { return }
        if refused == ids.count {
            card.end(refused == 1 ? "The email was not moved." : "The emails were not moved.", isMade: false)
            return
        }
        if open == ids.count {
            tellNotConfirmed(card, count: open, action: action)
            return
        }
        card.heading = there > 0 ? "\(done.capitalized) \(there) of \(ids.count) emails" : "\(action) not confirmed"
        card.outcome = counted(
            of: ids.count, "emails",
            (there, "was \(done)", "were \(done)"), (refused, "was not moved", "were not moved"),
            (open, "couldn't be confirmed", "couldn't be confirmed"))
    }

    /// Says on the card that nobody will know whether the emails were moved.
    @MainActor
    static func tellNotConfirmed(_ card: AgentToolRouter.ActionConfirmation.ResponseState, count: Int, action: String) {
        card.heading = "\(action) not confirmed"
        card.outcome = "TabMail couldn't confirm that the \(count == 1 ? "email was" : "emails were") moved."
    }

    /// "1 of 3 emails was deleted. 2 were not moved.": each group that has any, the first one with the whole count.
    static func counted(of all: Int, _ items: String, _ groups: (count: Int, one: String, more: String)...) -> String {
        groups.filter { $0.count > 0 }.enumerated().map { place, group in
            "\(group.count)\(place == 0 ? " of \(all) \(items)" : "") \(group.count == 1 ? group.one : group.more)."
        }.joined(separator: " ")
    }

    /// Parse unique_ids from arguments — handles array of ints, strings, or mixed.
    static func parseUniqueIds(_ arguments: [String: JSONValue]) -> [Int] {
        if case .array(let arr) = arguments["unique_ids"] {
            return arr.compactMap { item -> Int? in
                if case .string(let s) = item { return Int(s) }
                return item.wholeNumber
            }
        }
        // Also accept a single unique_id for convenience
        if let n = arguments["unique_id"]?.wholeNumber {
            return [n]
        }
        if case .string(let s) = arguments["unique_id"], let n = Int(s) {
            return [n]
        }
        return []
    }
}
