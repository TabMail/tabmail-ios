/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import GRDB
import PhotosUI
import UniformTypeIdentifiers

/// Completion boundary for every asynchronous attachment preparation path.
/// Send, explicit Save and agent autosave all wait here before they snapshot the
/// compose attachment list, so none of them can persist an in-flight prefix. Only
/// the save made when the user leaves the app or compose is taken away does, and it saves again once the
/// rest is in (`ComposeLeaveSave`, ADR-IOS-074 decision 11).
@MainActor @Observable
final class ComposeAttachmentCarryGate {
    private var items: [(id: Int, attachment: ComposeLoadingAttachment)] = []
    private(set) var hasUnacknowledgedFailure = false
    @ObservationIgnored
    private var lastId = 0
    @ObservationIgnored
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var outstanding: Int { items.count }
    /// What is still loading, in the order it was added.
    var loading: [ComposeLoadingAttachment] { items.map(\.attachment) }

    /// Counts `attachments` in and returns an id for each, to complete it by.
    @discardableResult
    func begin(_ attachments: [ComposeLoadingAttachment]) -> [Int] {
        attachments.map { attachment in
            lastId += 1
            items.append((lastId, attachment))
            return lastId
        }
    }

    @discardableResult
    func begin(_ count: Int) -> [Int] {
        begin(Array(repeating: .photo, count: count))
    }

    /// False once the attachment has settled or was left out (`leaveOutLoading`): one that lands
    /// after that does not join the email.
    func isLoading(_ id: Int) -> Bool { items.contains { $0.id == id } }

    func complete(_ id: Int, succeeded: Bool) {
        guard isLoading(id) else { return }
        if !succeeded { hasUnacknowledgedFailure = true }
        items.removeAll { $0.id == id }
        resumeWaitersIfSettled()
    }

    func completeOne(succeeded: Bool) {
        guard let first = items.first else { return }
        complete(first.id, succeeded: succeeded)
    }

    /// The user chose to go on without what is still loading (#2125).
    func leaveOutLoading() {
        items.removeAll()
        resumeWaitersIfSettled()
    }

    private func resumeWaitersIfSettled() {
        guard outstanding == 0 else { return }
        let settled = waiters
        waiters.removeAll()
        for waiter in settled { waiter.resume() }
    }

    /// Whether everything has landed or failed within `seconds`. A photo fetched from iCloud can
    /// take minutes, or never land.
    func settles(within seconds: TimeInterval) async -> Bool {
        guard outstanding > 0 else { return true }
        try? await withTimeout(seconds: seconds) { await self.waitUntilSettled() }
        return outstanding == 0
    }

    /// Record a synchronous or already-settled preparation failure. Unlike
    /// `completeOne`, this does not consume an outstanding async operation.
    func recordSettledFailure() {
        hasUnacknowledgedFailure = true
    }

    func waitUntilSettled() async {
        guard outstanding > 0 else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func acknowledgeFailures() {
        guard outstanding == 0 else { return }
        hasUnacknowledgedFailure = false
    }
}

/// PORT — the v2final `ComposeDraftGuards` fail-closed family
/// (`v2final:TabMail/Views/Compose/ComposeView.swift`), carrying the decisions
/// this forward-port's compose load / save / send / close paths exercise.
///
/// Pure, testable decision seams: deliberately free of any SwiftUI or DB
/// dependency so the reopen / save / send / close fail-closed invariants can be
/// pinned without the live compose UI (Testing Rule 12).
enum ComposeDraftGuards {
    struct SuggestionState: Equatable {
        var messageBody: String
        var showingSuggestion: Bool
        var currentSuggestion: String?
    }

    /// The single state transition behind every explicit "Use Suggestion"
    /// gesture. Explicit Save uses the same transition before taking its durable
    /// draft snapshot, so the text on screen and the text persisted cannot drift.
    static func acceptingVisibleSuggestion(_ state: SuggestionState) -> SuggestionState {
        guard state.showingSuggestion,
              let suggestion = state.currentSuggestion,
              !suggestion.isEmpty else {
            return state
        }
        return SuggestionState(
            messageBody: suggestion,
            showingSuggestion: false,
            currentSuggestion: suggestion)
    }

    /// The suggestion a freshly prepopulated compose offers, as one value. The
    /// suggestion the caller hands the card (`given`, `ComposeView.givenSuggestion`:
    /// the reply the user tapped, or an agent's text) always wins; only without one
    /// does a reply read the email row's current suggestion, which protects against
    /// caller-side staleness when background AI, P2P sync, or a prior in-place edit
    /// updated the row after the caller's snapshot. `onlyToChosen`: a reply only to the people
    /// chosen in the chat's Reply to never reads it: the stored suggestion was written for the
    /// email's whole Reply All audience (ADR-IOS-114 decision 11). Nor does a card that sends from
    /// another account than the email's own (`sendingAccountId`, `replyAccountId`): the stored
    /// suggestion is signed as the email's own account, and an email is signed as the account it is
    /// sent from (#1902). A caller passes the stored suggestion only to a card sending from the email's own
    /// account (`ChatReplyField.shown`, `EmailReplyTool.reply`); one the chat's field writes
    /// (`ChatFieldCompose`) is written for the card's own sender. A card whose email's account is gone
    /// (no sending account, #1622) shows none, a given one included: it is signed as the account that
    /// is gone, and the card goes out from the one the user picks.
    static func suggestionToShow(
        given: ReplyResult?, isReply: Bool, onlyToChosen: Bool, sendingAccountId: String?, replyAccountId: String?,
        freshSuggestion: () -> ReplyResult?
    ) -> ReplyResult? {
        if sendingAccountId == nil, replyAccountId != nil { return nil }
        if let given { return given }
        return isReply && !onlyToChosen && sendingAccountId == replyAccountId ? freshSuggestion() : nil
    }

    /// The card's suggestion after its From changes from `old` to `new` (#1902). Every suggestion a
    /// card shows is signed as the account it sent from when it was written (the stored one only
    /// opens in a card sending from the email's own account, `suggestionToShow`; Recompute and the
    /// card's edits write as the card's From), so a change from one account to another drops it:
    /// the card shows none, and Send never sends it signed as another account. The From set as the
    /// card opens (`old` nil) keeps it. The stored suggestion is never touched.
    static func suggestionAfterFromChange(_ shown: ReplyResult?, from old: String?, to new: String?) -> ReplyResult? {
        old == nil || old == new ? shown : nil
    }

    /// The row explicit Save persists: the existing row with the authored fields
    /// and the account (From) replaced, or, when the key holds no row yet, a new row stamped with the
    /// reply target's address. `existing` must be the row read under `id`.
    static func draftToSave(
        existing: Draft?, id: String, accountId: String,
        recipients: (to: [String], cc: [String], bcc: [String]),
        subject: String, body: String, replyTo: MessageHeader?,
        isForward: Bool, isReplyAll: Bool, attachmentsDirName: String?, now: Double
    ) -> Draft {
        if var e = existing {
            e.accountId = accountId
            e.isReplyAll = isReplyAll
            e.toJSON = Draft.encodeStringArray(recipients.to)
            e.ccJSON = Draft.encodeStringArray(recipients.cc)
            e.bccJSON = Draft.encodeStringArray(recipients.bcc)
            e.subject = subject
            e.body = body
            e.updatedAt = now
            e.attachmentsDirName = attachmentsDirName
            return e
        }
        var d = Draft(
            id: id,
            accountId: accountId,
            toJSON: Draft.encodeStringArray(recipients.to),
            ccJSON: Draft.encodeStringArray(recipients.cc),
            bccJSON: Draft.encodeStringArray(recipients.bcc),
            subject: subject,
            body: body,
            replyToId: replyTo?.id,
            isForward: isForward,
            editHistoryJSON: nil,
            createdAt: now,
            updatedAt: now
        )
        d.isReplyAll = isReplyAll
        d.attachmentsDirName = attachmentsDirName
        // T5.8 — stamp the reply target's ADDRESS beside its (mutable) PK, from
        // the SAME header `replyToId` was taken from one line above. Written only
        // on the INSERT branch: the `existing` branch above carries the original
        // stamp forward untouched, which is correct — the address the user
        // actually replied to is decided once, at creation, and never re-derived
        // from whatever happens to sit at that PK later.
        d.replyToProviderMessageId = replyTo?.messageId
        d.replyToUidValidity = replyTo?.observedUidValidity
        return d
    }

    /// The row whose server copy the sent email replaces: the row Send read before its save, or none
    /// when that save moved the draft to the account it is sent from (ios#2134). The save already
    /// queued the old copy's removal on its own account; named again here, the sending account would
    /// be asked to delete another account's address, which on IMAP can be another draft there.
    static func serverCopyReplacedBySend(_ row: Draft?, sendingAccountId: String) -> Draft? {
        row?.accountId == sendingAccountId ? row : nil
    }

    /// What a tap on Send does (#384, ADR-IOS-100). The suggestion bubble and the
    /// body editor are mutually exclusive, so a visible suggestion always sits
    /// over an empty body; sending then means sending that suggestion.
    enum SendTap: Equatable {
        /// A prepared draft is still hydrating (#309); the tap does nothing.
        case ignore
        /// Empty body, nothing to accept: ask before sending an empty message.
        case promptEmptyBody
        /// Empty body with a visible suggestion: accept it, then send, no prompt.
        case sendAcceptingSuggestion
        /// Typed body: send it as is. A suggestion is never merged into typed text.
        case sendAsTyped
    }

    /// The single decision behind the Send button. A suggestion that is only
    /// whitespace does not count as one: Send must never ship an empty email
    /// without the prompt.
    static func sendTap(_ state: SuggestionState, isHydratingPreparedDraft: Bool) -> SendTap {
        if isHydratingPreparedDraft { return .ignore }
        if !isBlank(state.messageBody) { return .sendAsTyped }
        if state.showingSuggestion,
           let suggestion = state.currentSuggestion,
           !isBlank(suggestion) {
            return .sendAcceptingSuggestion
        }
        return .promptEmptyBody
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The text version a send carries (ADR-IOS-114 decision 10): the one written with the body a
    /// writer put in the card (`written`), only while the body sent is still exactly that body. A
    /// body edited by hand, or written with no text version, has none, and its email is summarized.
    static func sentTextVersion(authoredBody: String, written: ReplyResult?) -> String? {
        guard let written, written.body == authoredBody,
              let text = written.textMessage, !isBlank(text) else { return nil }
        return text
    }

    enum AttachmentSnapshotProducer: CaseIterable, Sendable {
        case send
        case explicitSave
        case autoSave
    }

    enum AttachmentSnapshotGate: Equatable {
        case ready
        case wait
        case blockedByFailure
    }

    /// One decision shared by every attachment snapshot producer. Keeping the
    /// producer in the API makes the caller census explicit and testable even
    /// though all three intentionally take the same result.
    static func attachmentSnapshotGate(
        producer: AttachmentSnapshotProducer,
        outstandingCarryCount: Int,
        hasUnacknowledgedFailure: Bool = false
    ) -> AttachmentSnapshotGate {
        switch producer {
        case .send, .explicitSave, .autoSave:
            if outstandingCarryCount > 0 { return .wait }
            return hasUnacknowledgedFailure ? .blockedByFailure : .ready
        }
    }

    /// Adopt the copy-on-write attachment snapshot without changing any authored
    /// or provider-linkage field on the draft. Used by both autosave branches.
    static func applyingAttachmentSnapshotDirectory(
        _ dirName: String?, to draft: Draft
    ) -> Draft {
        var updated = draft
        updated.attachmentsDirName = dirName
        return updated
    }

    /// PORT — `v2final:ComposeDraftGuards.ReadState`.
    ///
    /// Outcome of a `Draft.fetchOne` on a compose path. A THROWN read (DB
    /// suspended on foreground / lock contention) is `.error` — categorically
    /// distinct from a genuine `.notFound` (nil) — and blocks EVERY mutation (no
    /// delete, no overwrite, no insert): the real draft merely failed to load and
    /// must never be deleted or clobbered because of it. **A thrown read is NOT
    /// absence.**
    enum ReadState: Equatable { case loaded, notFound, error }

    /// Generic over the record read so the SAME three-way distinction covers every
    /// compose-path read that must not conflate "we could not look" with "there is
    /// nothing there" — the `Draft` reads on load / save / discard / send, and (as
    /// of the reply-target fix) the GUARDED reply-target resolution in
    /// `DraftComposePresenter`, whose thrown read previously returned a nil target
    /// that the presenter rendered as an authoritative "this draft has no reply
    /// parent".
    static func readState<Record>(_ result: Result<Record?, Error>) -> ReadState {
        switch result {
        case .failure: return .error
        case .success(let record): return record == nil ? .notFound : .loaded
        }
    }

    /// PORT — `v2final:ComposeDraftGuards.effectiveMutationState`. The STICKY
    /// firewall: a failed INITIAL load (the compose never saw the existing draft)
    /// blocks every later mutation regardless of a later successful per-op read.
    static func effectiveMutationState(initialLoad: ReadState, perOp: ReadState) -> ReadState {
        initialLoad == .error || perOp == .error ? .error : perOp
    }

    /// PORT — `v2final:ComposeDraftGuards.hasContent`.
    ///
    /// Whether the compose holds ANY user content. Counts Cc/Bcc (not just To)
    /// AND the uncommitted in-progress recipient inputs, so a bodyless draft whose
    /// only content is a Cc address, a Bcc address, or a half-typed recipient is
    /// NOT read as empty and silently deleted on close.
    static func hasContent(
        subject: String, body: String,
        to: [String], cc: [String], bcc: [String],
        toInput: String, ccInput: String, bccInput: String,
        hasAttachments: Bool
    ) -> Bool {
        if !subject.isEmpty || !body.isEmpty || hasAttachments { return true }
        return !to.isEmpty || !cc.isEmpty || !bcc.isEmpty
            || !toInput.trimmingCharacters(in: .whitespaces).isEmpty
            || !ccInput.trimmingCharacters(in: .whitespaces).isEmpty
            || !bccInput.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// What a compose held when it opened, compared at Close to decide whether
    /// anything changed. Attachments are a cheap fingerprint (count + filename +
    /// size per attachment), not the data.
    struct Baseline: Equatable {
        var subject: String
        var body: String
        var to: [String]
        var cc: [String]
        var bcc: [String]
        var attachmentsFingerprint: [String]
        /// The account picked in From: Save moves the draft to it, so a pick is a change.
        var fromAccountId: String? = nil

        static let empty = Baseline(subject: "", body: "", to: [], cc: [], bcc: [], attachmentsFingerprint: [])
    }

    /// What the compose holds when the user presses Close.
    struct CloseState: Equatable {
        var readState: ReadState
        /// The fields as they were when the compose finished loading or
        /// prefilling.
        var loaded: Baseline
        /// The fields now.
        var current: Baseline
        /// The loaded content counts as unsaved, so Close asks to save it even
        /// when nothing was typed: the compose reopened by Undo Send when its
        /// save back to Drafts did not land, and the prefill callers that ask
        /// for it.
        var loadedIsUnsaved: Bool
        var hasContent: Bool
        /// Work Close must not drop silently: an attachment still being
        /// prepared, or a visible suggestion.
        var hasUnsettledWork: Bool
    }

    /// The action Close takes for `state`.
    static func closeDecision(_ state: CloseState) -> CloseAction {
        let baseline = state.loadedIsUnsaved ? Baseline.empty : state.loaded
        let hasChanges = state.current != baseline || state.hasUnsettledWork
        return closeAction(readState: state.readState, hasContent: state.hasContent, hasChanges: hasChanges)
    }

    /// PORT — `v2final:ComposeDraftGuards.CloseAction`.
    enum CloseAction: Equatable {
        case promptSave        // unsaved changes → Save/Discard/Cancel prompt
        case dismiss           // nothing to persist / read-error → dismiss, no mutation
        case deleteThenDismiss // brand-new / absent empty draft → safe to delete on close
        case promptDelete      // loaded EXISTING draft cleared to nothing → confirm before delete
        /// ⚑ NO REFERENCE — INVENTED. A read-error compose that nonetheless holds
        /// unsaved authored edits: confirm the DISCARD, with **no Save option**.
        /// Distinct from `.promptSave` because saving here would overwrite a draft
        /// row we failed to read, and distinct from `.dismiss` because dropping a
        /// user's edits without asking is what every other content-bearing close
        /// path in this view refuses to do.
        case promptDiscardEdits
    }

    /// Whether a close decision authorizes any WRITE — a save, an overwrite or a
    /// delete. This is the property the read-error firewall is actually about, so
    /// tests pin THIS rather than an exact case: a decision may be added or
    /// renamed, but `.error` must never reach one that writes.
    static func closeActionWrites(_ action: CloseAction) -> Bool {
        switch action {
        case .promptSave, .deleteThenDismiss, .promptDelete: return true
        case .dismiss, .promptDiscardEdits: return false
        }
    }

    /// PORT — `v2final:ComposeDraftGuards.closeAction`.
    static func closeAction(readState: ReadState, hasContent: Bool, hasChanges: Bool) -> CloseAction {
        // .error blocks EVERY mutation — never delete/overwrite a draft that
        // merely failed to load. Dismiss, leaving the row intact.
        //
        // …but "no mutation" is not the same as "no confirmation". A compose that
        // holds unsaved authored edits must ASK before those edits are dropped,
        // and it must ask WITHOUT offering Save: saving would write a snapshot
        // built from a read that never saw the row, which is the exact overwrite
        // the shipped release performed (`loadDraftOrPrepopulate`: read failure ⇒
        // `prepopulate()` ⇒ clobber). Both halves are load-bearing — `.error` never
        // writes, AND a close that would drop authored edits always asks first.
        if readState == .error {
            return hasContent && hasChanges ? .promptDiscardEdits : .dismiss
        }
        if hasContent && hasChanges { return .promptSave }
        if !hasContent {
            // Emptied to nothing: a LOADED existing row must PROMPT before delete
            // (never silently vanish a "clear everything" edit); a genuinely
            // absent / new draft is delete-eligible.
            return readState == .loaded ? .promptDelete : .deleteThenDismiss
        }
        return .dismiss // hasContent && !hasChanges
    }

    /// The account an explicit SAVE writes the draft against, or a refusal.
    ///
    /// ⚑ NO REFERENCE — INVENTED **shape**; the CONTRACT is the sibling
    /// `sendReplyTarget`'s, and the BEHAVIOUR is `ComposeView.send`'s, which
    /// already refuses a nil account by surfacing a `problem` and returning
    /// **without dismissing**.
    ///
    /// `saveDraftAndDismiss` dismissed instead — before committing the pending
    /// recipient input and before writing the `Draft`, its header, its body or the
    /// durable `.saveDraft` operation. The authored text had therefore entered no
    /// store at all and was unrecoverable, on the one gesture whose entire purpose
    /// is to keep it. Reachable whenever `navigationStore.accounts` is empty at
    /// `prepopulate()` time and via `MessageDetailView`'s bare `ComposeView()`.
    enum SaveAccount {
        /// Write the draft against this account.
        case save(Account)
        /// BLOCK the save. Surface the reason and keep the compose OPEN — this is
        /// a refusal, never a completed save, so it must never reach `dismiss()`.
        case blocked
    }

    static func saveAccount(resolved: Account?) -> SaveAccount {
        guard let resolved else { return .blocked }
        return .save(resolved)
    }

    /// PORT — `v2final:ComposeDraftGuards.saveMayMutate`.
    ///
    /// Save-path preflight. `false` = FAIL CLOSED: a thrown read means the current
    /// on-disk state is unknown, so perform NO attachment-dir mutation and NO
    /// save-merge (which would clobber stored edit history / server linkage with a
    /// snapshot built from a read that never saw them). A genuine nil (absent) or a
    /// successful read may proceed — so an ordinary save the user asked for is
    /// never blocked by this guard.
    static func saveMayMutate(readState: ReadState) -> Bool {
        readState != .error
    }

    /// PORT — `v2final:ComposeDraftGuards.discardMayDelete`.
    ///
    /// Whether the discard path may delete the local draft. A THROWN metadata read
    /// means we cannot recover the server-draft identity for the remote cleanup;
    /// deleting locally anyway would leave the server copy to RE-SYNC and reappear.
    /// So on `.error` DEFER the discard (do not delete); a genuine nil / loaded row
    /// may proceed.
    static func discardMayDelete(readState: ReadState) -> Bool {
        readState != .error
    }

    /// What a Discard covers (#254). `.unsavedEdits` is the Discard of the
    /// "Save Draft?" prompt: it drops this session's unsaved edits. `.wholeDraft`
    /// is the confirmed delete of a loaded draft cleared to nothing.
    enum DiscardScope: Equatable {
        case unsavedEdits
        case wholeDraft
    }

    /// What Discard does to the draft row it read.
    enum DiscardDisposition: Equatable {
        /// The draft stays as last saved, on the device and on the server; only
        /// the compose closes.
        case keepDraft
        /// Queue the server copy's delete, which then deletes the local row.
        case deleteServerDraft
        /// Delete the local row; no server copy exists.
        case deleteLocalDraft
    }

    /// Owner 2026-10-22 (#254): Discard on a draft that already exists on the
    /// server drops only this session's unsaved edits and leaves the draft as it
    /// was; deleting it stays an explicit action. Compose writes the row only on
    /// Save, Send, agent autosave, and when the user leaves the app or compose is taken away; what leaving saved is
    /// taken back first (`ComposeLeaveSave.takeBack`), so closing leaves exactly
    /// the last saved copy. A draft that never reached the server is deleted, as
    /// before.
    static func discardDisposition(scope: DiscardScope, serverDraftId: String?) -> DiscardDisposition {
        guard serverDraftId != nil else { return .deleteLocalDraft }
        return scope == .unsavedEdits ? .keepDraft : .deleteServerDraft
    }

    /// PORT — `v2final:ComposeDraftGuards.committedRecipients`.
    ///
    /// The recipients a draft PERSISTS for one field: its addresses, each under
    /// its display name (`namedTokens`, #1031), then each
    /// rejected entry as written, one element each, then any text still in its
    /// input line (only the whitespace around it trimmed), so close / save never
    /// drop or change what the user typed. Reopening the draft reads each element
    /// on its own (`fieldState`), so a rejected entry returns as a rejected chip,
    /// never joined to another or read as a recipient (ADR-IOS-092), and each
    /// address returns under its name.
    static func committedRecipients(_ field: RecipientField) -> [String] {
        let typed = field.input.trimmingCharacters(in: .whitespacesAndNewlines)
        return field.namedTokens + field.rejected + (typed.isEmpty ? [] : [typed])
    }

    /// Whether a character ends one entry of an input line.
    static func isSeparator(_ character: Character) -> Bool {
        character == "," || character == ";" || character.isNewline
    }

    /// Addresses over the recipient cap as the input line holds them: each ended
    /// by ", ", then the text still being typed. Each is a whole mailbox, so the
    /// separator keeps it and the next entry apart (ADR-IOS-092).
    static func inputLine(_ leftovers: [String], typing: String = "") -> String {
        (leftovers.isEmpty ? "" : leftovers.joined(separator: ", ") + ", ") + typing
    }

    /// An input line without the whitespace and separators around its text.
    static func trimmedInput(_ input: String) -> String {
        input.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
    }

    /// The entry being typed: the text after the input line's last separator
    /// outside quotes (`RecipientEntry.splitAtLastSeparator`), which is what
    /// contact suggestions match.
    static func typedEntry(_ input: String) -> String {
        guard let split = RecipientEntry.splitAtLastSeparator(input) else { return input }
        return split.rest.trimmingCharacters(in: .whitespaces)
    }

    /// One recipient field: its addresses, their display names, the entries
    /// that name no address TabMail can send to, and the text in its input line.
    struct RecipientField: Equatable {
        var tokens: [String] = []
        var displayNames: [String: String] = [:]
        /// Entries that name no sendable address, each exactly as written, shown
        /// as red chips. Each stays apart from every other entry and is never
        /// read again until the user edits it, so two of them can never join into
        /// an address. Send refuses while any is left (ADR-IOS-092).
        var rejected: [String] = []
        var input = ""
    }

    /// A field filled from outside the input line (a reopened draft, a prefill, a
    /// reply): the addresses the texts name, and the rest as rejected entries (ADR-IOS-092).
    static func fieldState(_ entry: RecipientEntry) -> RecipientField {
        var field = RecipientField(tokens: entry.addresses, rejected: entry.leftovers)
        for recipient in entry.recipients {
            if let name = recipient.name, !name.isEmpty { field.displayNames[recipient.address] = name }
        }
        return field
    }

    /// Adds the addresses `text` names to `field`, as the user types a separator,
    /// pastes, presses Return, leaves the field or picks a contact (ADR-IOS-092).
    /// An address already in the field moves to the end. At most `room` new
    /// addresses are added; the rest, then `typing` (text the user is still
    /// typing, never split), become the field's input. Each entry that names no
    /// address becomes a rejected entry, as written. Returns nil when `text`
    /// holds no entry, so the input line is left exactly as it is.
    static func committing(
        _ text: String, typing: String = "", to field: RecipientField, room: Int
    ) -> RecipientField? {
        let entry = RecipientEntry(text)
        var result = field
        var room = room
        var kept: [String] = []
        var added = !entry.leftovers.isEmpty
        result.rejected += entry.leftovers
        for recipient in entry.recipients {
            let key = recipient.address.lowercased()
            let isMove = result.tokens.contains { $0.lowercased() == key }
            guard isMove || room > 0 else {
                kept.append(RecipientEntry.text(name: recipient.name, address: recipient.address))
                continue
            }
            if !isMove { room -= 1 }
            result.tokens.removeAll { $0.lowercased() == key }
            result.tokens.append(recipient.address)
            if let name = recipient.name, !name.isEmpty { result.displayNames[recipient.address] = name }
            added = true
        }
        guard added || !kept.isEmpty else { return nil }
        result.input = inputLine(kept, typing: String(typing.drop { $0.isWhitespace }))
        return result
    }

    /// Which part of an edited input line to split (ADR-IOS-092). The edit's
    /// inserted text is what differs between the two lines once their common
    /// start and end are set aside. A paste (more than one character inserted
    /// at once, over a selection or not) is split whole, whatever separates its
    /// addresses: the field has already turned a pasted column's line breaks into
    /// spaces, which `RecipientEntry` reads as separators after an address. While
    /// typing, only a keystroke that inserts a `,`, `;` or line break splits: the
    /// text up to the last one outside quotes (`RecipientEntry.splitAtLastSeparator`) is
    /// split and the text after it is still being typed, so `bob, carol@example.c`
    /// never adds a half-typed address and `"Doe, J` is never cut at its comma.
    /// Nil when typing has inserted no such separator, so text being fixed where
    /// it is never commits half-fixed.
    static func inputToSplit(was old: String, now text: String) -> (text: String, typing: String)? {
        let before = Array(old)
        let after = Array(text)
        var start = 0
        while start < before.count, start < after.count, before[start] == after[start] { start += 1 }
        var end = 0
        while end < before.count - start, end < after.count - start,
              before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        let inserted = after[start..<(after.count - end)]
        if inserted.count > 1 { return (text, "") }
        guard inserted.contains(where: isSeparator),
              let split = RecipientEntry.splitAtLastSeparator(text) else { return nil }
        return (split.finished, split.rest)
    }

    /// A field with the addresses in its input line committed, as close, save
    /// and Send do. No cap: Send checks the total, and a save keeps what was typed.
    static func pendingCommitted(_ field: RecipientField) -> RecipientField {
        committing(field.input, to: field, room: .max) ?? field
    }

    /// A tapped rejected entry goes back to the input line for editing. Text
    /// already in the input line is committed first, so the entry is never
    /// joined to it; the entry is placed last, so nothing follows it.
    static func editingRejected(at index: Int, in field: RecipientField, room: Int) -> RecipientField {
        guard field.rejected.indices.contains(index) else { return field }
        // Committing only appends rejected entries, so `index` still names the tapped one.
        var result = committing(field.input, to: field, room: room) ?? field
        let text = result.rejected.remove(at: index)
        let before = trimmedInput(result.input)
        result.input = before.isEmpty ? text : inputLine([before], typing: text)
        return result
    }

    /// A picked contact replaces the entry being typed: the text before that
    /// entry and the contact's email text are committed like typed text, so the
    /// email text is split first (a contact's email value can hold a list).
    /// Only when it names exactly one mailbox does the contact's name go with
    /// it, rendered as a mailbox that reads back as the same one. Text TabMail
    /// cannot send to becomes a rejected entry, so the user sees it and Send
    /// names it, instead of the tap doing nothing.
    static func picking(
        _ address: String, name: String?, to field: RecipientField, room: Int
    ) -> RecipientField {
        let before = RecipientEntry.splitAtLastSeparator(field.input)?.finished ?? ""
        let picked = RecipientEntry(address)
        var text = address
        if picked.recipients.count == 1, picked.leftovers.isEmpty {
            let mailbox = picked.recipients[0]
            text = RecipientEntry.text(name: name.flatMap { $0.isEmpty ? nil : $0 } ?? mailbox.name, address: mailbox.address)
        }
        return committing(before + text, to: field, room: room) ?? field
    }

    /// A field after an AI recipient edit: removes first (or a clear of the
    /// whole field), then the adds, already split like typed text (ADR-IOS-092).
    /// Their addresses become recipients, under any name the AI gave, and
    /// entries that name none become rejected entries. An address in the input
    /// line (one over the recipient cap, or one typed) is a recipient Send would
    /// add, so a clear empties the input line and the rejected entries too, and a
    /// removal also removes it there; the input line's other entries become
    /// recipients' text again or rejected entries, never joined into new text.
    static func applying(_ delta: RecipientDelta, to field: RecipientField) -> RecipientField {
        var value = field
        if delta.clearsField {
            value.tokens = []
            value.rejected = []
            value.input = ""
        } else if !delta.removes.isEmpty {
            let removeSet = Set(delta.removes.map { $0.lowercased() })
            value.tokens = value.tokens.filter { !removeSet.contains($0.lowercased()) }
            let pending = RecipientEntry(value.input)
            if pending.addresses.contains(where: { removeSet.contains($0.lowercased()) }) {
                let kept = pending.recipients
                    .filter { !removeSet.contains($0.address.lowercased()) }
                    .map { RecipientEntry.text(name: $0.name, address: $0.address) }
                value.rejected += pending.leftovers
                value.input = inputLine(kept)
            }
        }
        for recipient in delta.adds.recipients {
            // An address the field holds in any case keeps its token, and the name goes under that
            // token, where the chip and the card read it (ios#1179).
            let key = recipient.address.lowercased()
            let token: String
            if let held = value.tokens.first(where: { $0.lowercased() == key }) {
                token = held
            } else {
                token = recipient.address
                value.tokens.append(token)
            }
            if let name = recipient.name, !name.isEmpty { value.displayNames[token] = name }
        }
        value.rejected += delta.adds.leftovers
        return value
    }

    enum SendRecipients: Equatable {
        case send(to: [String], cc: [String], bcc: [String])
        /// Why Send is refused: a field still holds an entry that names no
        /// address (a rejected entry or input text), which is never sent (ADR-IOS-092).
        case refused(String)
    }

    /// The Undo Send toast's recipient line for what Send sent: the first two To
    /// addresses and how many more, or the first Cc address when To is empty. It
    /// names the addresses, as it did before Send carried the display names (#1031).
    static func undoSendSummary(to: [String], cc: [String]) -> String {
        let shownTo = RecipientEntry.shownAddresses(to)
        let shownCc = RecipientEntry.shownAddresses(cc)
        if shownTo.isEmpty {
            return shownCc.isEmpty ? "" : "Cc: \(shownCc.first ?? "")"
        }
        let head = shownTo.prefix(2).joined(separator: ", ")
        let tail = shownTo.count > 2 ? " +\(shownTo.count - 2)" : ""
        return "To: \(head)\(tail)"
    }

    /// What Send sends, given fields whose input lines are already committed
    /// (`pendingCommitted`): each field's addresses under their display names
    /// (`namedTokens`, #1031), or a refusal naming the first
    /// field that still holds a rejected entry or input text, or, when the fields hold more
    /// than the recipient cap (reply-all prefill can exceed it), the cap.
    static func sendRecipients(to: RecipientField, cc: RecipientField, bcc: RecipientField) -> SendRecipients {
        for (label, field) in [("To", to), ("Cc", cc), ("Bcc", bcc)] {
            let text = field.rejected.first ?? trimmedInput(field.input)
            if !text.isEmpty {
                return .refused("\u{201C}\(text)\u{201D} in \(label) is not an email address. Fix or remove it before sending.")
            }
        }
        if to.tokens.count + cc.tokens.count + bcc.tokens.count > SyncConfig.outboxMaxRecipients {
            return .refused("Too many recipients. Limit is \(SyncConfig.outboxMaxRecipients) total across To, Cc, and Bcc.")
        }
        return .send(to: to.namedTokens, cc: cc.namedTokens, bcc: bcc.namedTokens)
    }

    /// PORT — `v2final:ComposeDraftGuards.runCheckedLocalDeleteThenDismiss` (R5).
    ///
    /// The CHECKED "local delete then dismiss" contract shared by every draft-close
    /// delete path. The local delete is CHECKED — `dismiss` runs ONLY when the
    /// delete SUCCEEDS. On a THROWN delete (DB busy / suspended) `onDeleteFailure`
    /// surfaces the error and the compose is KEPT OPEN: never dismiss-and-lose a
    /// draft that merely failed to delete locally.
    @MainActor
    static func runCheckedLocalDeleteThenDismiss(
        delete: () async throws -> Void,
        dismiss: () -> Void,
        onDeleteFailure: (Error) -> Void
    ) async {
        do {
            try await delete()
            dismiss()
        } catch {
            onDeleteFailure(error)
        }
    }

    /// ⚑ NO REFERENCE — INVENTED **shape**; the CONTRACT is the sibling
    /// `runCheckedLocalDeleteThenDismiss`'s (R5), applied to the durable draft-queue
    /// producer, whose verdict is a `Bool` rather than a throw.
    ///
    /// `AccountManager.queueDraftSave` mints the visible Drafts-folder
    /// `MessageHeader`, the `MessageBody` AND the durable `.saveDraft`
    /// `PendingOperation` in ONE write transaction, so any result but `.queued` (a thrown
    /// transaction, a missing draft / empty `instanceEpoch`, or no Drafts folder) means the user's
    /// authored text committed to `Draft` but gained NO route back to it: drafts
    /// open header-led, and `DraftStore.loadAll()` has zero production callers, so a
    /// header-less row is unreachable by the user.
    /// **Retained is not reachable** — the row surviving is not recovery.
    ///
    /// So `dismiss` runs ONLY on `.queued`; otherwise `onAdmissionFailure` surfaces the
    /// error and the compose is KEPT OPEN, which is the user's last chance to retry
    /// with the text still on screen (`../CLAUDE.md` § *Never Drop User Intention*
    /// point 1 — *"If persistence fails, the UI shows an error and does NOT
    /// dismiss."*).
    @MainActor
    static func runCheckedDurableSaveThenDismiss(
        save: () async -> AccountManager.DraftQueueing,
        dismiss: () -> Void,
        onAdmissionFailure: (_ message: String) -> Void
    ) async {
        switch await save() {
        case .queued: dismiss()
        case .noDraftsFolder: onAdmissionFailure(noDraftsFolderMessage)
        case .refused: onAdmissionFailure(draftNotQueuedMessage)
        }
    }

    /// Save queued nothing because the account has no Drafts folder (#1201). Saving again does not
    /// help until the user picks one, so it says where.
    static let noDraftsFolderMessage =
        "This account has no Drafts folder, so the draft can't be saved there. "
        + "Choose one in the account's settings, under Folder Roles. Your message is still here."
    static let storageFullMessage = "Your iPhone is out of storage. Free up some space, then try again."
    static let draftNotQueuedMessage =
        "This draft couldn't be saved to your Drafts folder. Your message is still here — tap Save to try again."

    /// ⚑ NO REFERENCE — INVENTED **shape**; the CONTRACT is the sibling
    /// `runCheckedDurableSaveThenDismiss`'s (directly above), applied to the one
    /// authored-content path that has NOTHING TO DISMISS.
    ///
    /// The agent-chat compose surface auto-saves after every compose-edit turn
    /// (`DynamicIslandChat.autoSaveDraft`) and then simply carries on: the sheet was
    /// already open and stays open either way, so there is no acknowledgement to
    /// gate. Passing the sibling an empty `dismiss` closure would say the opposite
    /// of the truth — that this path deliberately declines to close — which is why
    /// this is a separate two-parameter guard rather than a reuse.
    ///
    /// 🚨 WHAT IS ACTUALLY AT STAKE HERE IS VISIBILITY, NOT DISMISSAL.
    /// `AccountManager.queueDraftSave` mints the visible Drafts-folder
    /// `MessageHeader`, the `MessageBody` AND the durable `.saveDraft`
    /// `PendingOperation` in ONE write transaction, so any other result means the user's
    /// authored text committed to `Draft` but gained NO route back to it — drafts
    /// open header-led, and `DraftStore.loadAll()` has zero production callers.
    /// **Retained is not reachable.**
    /// Until R14-F3 the chat path discarded the verdict entirely
    /// (`await AccountManager.shared.queueDraftSave(…)` as a bare statement, the
    /// producer being `@discardableResult`), which made that outcome
    /// indistinguishable from a successful save: the user closes the sheet
    /// believing the draft is in Drafts, and it is not. Nothing later contradicts
    /// them — no sync pass recreates a header for a row it cannot see — so this is
    /// not a recoverable edge, it is a dropped intention.
    ///
    /// ⚠️ **NOT A ROLLBACK, and that is the mirror image.** The local `Draft` row
    /// stays exactly as saved. Deleting it on a refused admission would destroy the
    /// very text this guard exists to protect, and would turn a recoverable
    /// "unreachable but present" state into an unrecoverable one. The disposition
    /// is: keep the content, tell the user, and let ONE ordinary gesture — tapping
    /// Save in the still-open compose sheet, which runs
    /// `runCheckedDurableSaveThenDismiss` above — retry it.
    @MainActor
    static func runCheckedDurableAutoSave(
        save: () async -> AccountManager.DraftQueueing,
        onAdmissionFailure: (AutoSaveExit) -> Void
    ) async {
        switch await save() {
        case .queued: break
        case .noDraftsFolder: onAdmissionFailure(.noDraftsFolder)
        case .refused: onAdmissionFailure(.durableAdmissionRefused)
        }
    }

    /// ⚑ NO REFERENCE — INVENTED. R15-FIX-1.
    ///
    /// EXHAUSTIVE roster of the ways `DynamicIslandChat.autoSaveDraft` can return
    /// **without** the compose-edit turn's authored text having reached the durable
    /// Drafts route. R14-F3 wired `runCheckedDurableAutoSave` above at the LAST of
    /// them (`.durableAdmissionRefused`) and left every earlier one returning
    /// silently — so the *more likely* failure modes stranded the user's text with
    /// no signal at all. That is `MIS-006`: the instance was fixed and the class was
    /// not. This enum exists so the class is enumerated in one place and a new exit
    /// cannot be added without classifying it.
    ///
    /// 🚨 THE COUNTERFACTUAL — this is the whole point, and it is why the roster is
    /// split rather than blanket-warned:
    /// > Do not warn merely because `cursor.admit` returns a non-applied CAS result —
    /// > a newer generation may already have durably won, and warning there would
    /// > report a false failure. The correct opposite direction is to surface actual
    /// > read/write/account-resolution failures while retaining the silent
    /// > newer-generation no-op.
    ///
    /// So the two `guard result == .applied` sites are **CAS no-ops and MUST stay
    /// silent**: another, newer save of the same draft already landed, the user's
    /// text is durable, and a warning there is a lie that trains the user to ignore
    /// the channel. The mirror image of R14-F3's own bug is a warning after every
    /// successful agent turn.
    enum AutoSaveExit: String, CaseIterable, Sendable {
        /// The entry guard — no `composeContext`, no `ComposeGenerationCursor`, no
        /// `composeRecipients`, or `composeMutationAllowed == false`.
        case composeUnavailable
        /// `DraftStore.load` THREW reading the predecessor row.
        case predecessorReadFailed
        /// Update branch: `cursor.admit` returned a non-`.applied` CAS result.
        case updateLostGeneration
        /// Update branch: the admitted `saveAsync` THREW.
        case updateSaveFailed
        /// First-save branch: the row's owning account could not be resolved.
        case noAccountForFirstSave
        /// First-save branch: `cursor.admit` returned a non-`.applied` CAS result.
        case firstSaveLostGeneration
        /// First-save branch: the admitted `saveAsync` THREW.
        case firstSaveFailed
        /// The original forward carry settled with at least one missing file, so
        /// no attachment-bearing draft snapshot was attempted.
        case attachmentCarryIncomplete
        /// `AccountManager.queueDraftSave` refused the durable admission (R14-F3).
        case durableAdmissionRefused
        /// The account has no Drafts folder, so nothing was queued (#1201).
        case noDraftsFolder
    }

    /// Whether an `AutoSaveExit` must produce a user-visible warning.
    ///
    /// THE INVARIANT: *a durable auto-save that fails for a reason other than losing
    /// a generation CAS produces a user-visible warning.* A thrown read, a thrown
    /// write and an unresolvable account are all "we could not determine / could not
    /// do it" — never provider-authoritative success — and on this surface nothing
    /// else can tell the user, because there is no dismissal to withhold and the
    /// compose sheet looks identical either way (the sibling argument recorded on
    /// `runCheckedDurableAutoSave`).
    ///
    /// `.composeUnavailable` is SILENT and is not an oversight: `autoSaveDraft` has
    /// exactly one caller, inside `sendComposeEdit`, which already returns early with
    /// its own dedicated warning ("This draft did not finish loading. Close and
    /// reopen it before editing.") on the same `composeMutationAllowed` /
    /// `composeContext` conditions. Warning again would double-report one cause.
    static func autoSaveExitWarnsUser(_ exit: AutoSaveExit) -> Bool {
        switch exit {
        case .composeUnavailable,
             .updateLostGeneration,
             .firstSaveLostGeneration:
            return false
        case .predecessorReadFailed,
             .updateSaveFailed,
             .noAccountForFirstSave,
             .firstSaveFailed,
             .attachmentCarryIncomplete,
             .durableAdmissionRefused,
             .noDraftsFolder:
            return true
        }
    }

    /// What, if anything, a compose-edit turn may publish on the GLOBAL
    /// cross-view channel (`ActiveAgentTracker.setPendingResponse`).
    ///
    /// Three outcomes, because two is what caused R17-5.
    enum ComposeEditSignal: Equatable {
        /// The edit is saved in a draft that tapping the toast can open.
        case durableDraftAvailable
        /// A save was attempted and provably left no durable row — warn.
        case autoSaveDidNotLand
        /// Neither can be said: no save was attempted, or a newer save of the draft won (#2326). That one may be the
        /// user's own, made while the edit still ran: the draft is fine, but the edit isn't in it.
        case none
    }

    /// 🚨 **R17-5 — "NO SAVE WAS ATTEMPTED" IS NOT "THE SAVE LANDED".** The call
    /// site read `let landed = !autoSaveAttempted || (exit.map(…) ?? true)`, so
    /// the two collapsed into one and the turn published *"Draft updated — tap to
    /// review"* on the branch that never wrote anything. Tapping it reached
    /// `DraftComposePresenter`'s `case .notFound:` arm and dismissed instantly —
    /// the same symptom R16-3 fixed, re-created through a different door.
    ///
    /// The comment that licensed the collapse claimed *"the caller that set
    /// `skipDraftAutoSave` owns the save"*. There is exactly one such caller
    /// (`ComposeView`, `skipDraftAutoSave: showingSuggestion`) and it owns NO
    /// automatic save in any of its three modes for this purpose:
    /// `applyInlineEdit` writes the suggestion only `if replyTo != nil && !isForward`, so new-message
    /// and forward have no durable writer at all, and that write stores
    /// `messageHeader.cachedReply` — not the `Draft` row the toast's tap resolves.
    /// The other half of `!autoSaveAttempted` is `draftId == nil`, where no
    /// durable draft exists by construction.
    ///
    /// ⚠️ THE MIRROR IMAGE IS NOT TO AUTO-SAVE THE SUGGESTION (`MIS-005`). The
    /// suggestion bubble is ephemeral by design and adopting it requires an
    /// explicit user gesture. Explicit Save is now such a gesture, but it is a
    /// separate later disposition — persisting during the agent edit merely to
    /// make the toast true would be the inverse error. `.none` is the honest
    /// answer: an absence of evidence is not a positive result (never-drop clause 2).
    ///
    /// A `nil` exit with `autoSaveAttempted == true` is the SUCCESS path —
    /// `autoSaveDraft` returns nil only when every guard passed and the durable
    /// row landed.
    static func composeEditGlobalSignal(
        autoSaveAttempted: Bool,
        autoSaveExit: AutoSaveExit?
    ) -> ComposeEditSignal {
        guard autoSaveAttempted else { return .none }
        switch autoSaveExit {
        case nil:
            return .durableDraftAvailable
        case .updateLostGeneration, .firstSaveLostGeneration:
            return .none
        case .composeUnavailable,
             .predecessorReadFailed,
             .updateSaveFailed,
             .noAccountForFirstSave,
             .firstSaveFailed,
             .attachmentCarryIncomplete,
             .durableAdmissionRefused,
             .noDraftsFolder:
            return .autoSaveDidNotLand
        }
    }

    /// PORT — `v2final:ServerDraftOpen.mayBindPersistedDraft` (commits `a8eb813b5`,
    /// `69a9bae88`), relocated here because this forward-port has no
    /// `ServerDraftOpen` enum.
    ///
    /// A successfully loaded persisted `Draft` may bind ONLY to the exact account
    /// that owns that row. There is no accounts-first, reply-derived or
    /// caller-snapshot fallback: binding a draft to a foreign account would send
    /// from the wrong address and queue the server draft into the wrong mailbox.
    static func mayBindPersistedDraft(draftAccountId: String, resolvedAccountId: String?) -> Bool {
        resolvedAccountId == draftAccountId
    }

    /// PORT — `v2final:ComposeDraftGuards.outboundQuoteBody(confirmedBodyHTML:capturedSnippet:)`
    /// (its C-FIX-1).
    ///
    /// The OUTBOUND quote body for a reply/forward. ONLY a positively
    /// identity-confirmed body (from `Draft.resolveReplyQuote`) may populate it.
    /// When there is no confirmed body the quote is OMITTED — the captured
    /// `MessageHeader.snippet` must NEVER enter the outbound message, because it is
    /// a *cached preview of whatever row the PK pointed at* and so bypasses the
    /// impostor guard entirely. The snippet is accepted as a parameter precisely to
    /// make its NON-use explicit and testable rather than invisible.
    static func outboundQuoteBody(confirmedBodyHTML: String?, capturedSnippet: String) -> String? {
        confirmedBodyHTML
    }

    /// The inline editor's mode: a forward, a reply to the related email (`ComposeView.aiReplyEmail`), else a
    /// new message (a forward with no email to forward keeps the forward mode).
    static func editorMode(related: MessageHeader?, isForward: Bool) -> String {
        if isForward { return "edit_forward" }
        return related != nil ? "edit_reply" : "edit_new"
    }

    /// ⚑ NO REFERENCE — INVENTED. What the PERSISTED `Draft` row says about this
    /// compose's reply/forward parent, once the GUARDED resolver
    /// (`Draft.resolveReplyQuote`, i.e. `Draft.resolveReplyToHeader` plus its body)
    /// has run over the row's own stored claim.
    ///
    /// The ROW — not `ComposeView.replyTo` — is the authority whenever a row
    /// exists. The parameter is absent on the paths that reopen a stored draft:
    /// `UndoReopenCompose.composeView(for:)` constructs
    /// `ComposeView(account:prefillDraftId:retainedDraftAuthority:)` and passes NO
    /// `replyTo`, while the row it reopens still carries `replyToId` (preserved by
    /// `ComposeView.send`'s `snapshot.replyToHeaderId ?? draftRecord?.replyToId`
    /// and by `saveDraftAndDismiss`'s `existing` branch). Deriving the send's
    /// parent from the parameter there shipped the reply as a BRAND-NEW message:
    /// `ThreadUtils.outgoingThreadHeaders(replyTo: nil)` returns `.none`, so no
    /// `In-Reply-To` and no `References`, and the queued row named no original, so
    /// the send's completion (`AccountManager.deleteCompletedSendAtomic`) skipped
    /// the parent's `isReplied`/`isForwarded` write and the Reply action-tag clear.
    enum PersistedReplyTargetClaim: Equatable {
        /// The row names no reply/forward parent AND none could be established from
        /// its key either. Deliberately NOT spelled `none`: a bare `.none` in a
        /// `switch` over this type is ambiguous with `Optional.none` (a repeat trap
        /// in this codebase).
        case noClaim
        /// The row's claim resolved, through the guard, to exactly this header.
        /// Reached either by the guarded PK hit or by the draft key's RFC identity
        /// proven unique within the account — so it also covers the folder move
        /// that re-keys the stored PK.
        case resolved(MessageHeader)
        /// The row CLAIMS a reply/forward parent (`replyToId != nil`) that resolved
        /// to NOTHING — refused by the impostor / cardinality guard, or unreadable.
        /// No physical message is proven, so none may be threaded against and none
        /// may be marked replied/forwarded.
        case unresolved
    }

    /// Map the GUARDED resolver's outcome over a PERSISTED row into that row's
    /// claim. `rowClaimsTarget` is the row's own `isReplyOrForward`; `resolved` is
    /// what the guarded resolver returned (nil = refused, or the read failed).
    static func persistedReplyTargetClaim(
        rowClaimsTarget: Bool, resolved: MessageHeader?
    ) -> PersistedReplyTargetClaim {
        if let resolved { return .resolved(resolved) }
        return rowClaimsTarget ? .unresolved : .noClaim
    }

    /// The reply/forward parent a SEND may use.
    enum SendReplyTarget: Equatable {
        /// Send against this parent. `nil` is a genuinely unthreaded new message,
        /// not an unknown one.
        case send(MessageHeader?)
        /// BLOCK the send. The draft names a reply/forward parent that no longer
        /// resolves to exactly one message, so threading against it is impossible
        /// and marking it replied/forwarded would risk the WRONG message (C3).
        /// Blocks the SEND only — the local draft stays openable, editable,
        /// savable and discardable, which is what preserves the user's agency over
        /// the text they authored.
        case blocked
    }

    /// THE PREDICATE for the send's reply/forward parent.
    ///
    /// - A persisted row exists ⇒ that row's guarded resolution is the target.
    /// - No persisted row ⇒ `composeParameter` — the header the user LITERALLY
    ///   tapped on a fresh reply/forward — is the target.
    ///
    /// The parameter is not consulted when a row exists, deliberately: the row is
    /// the durable record of what this draft replies to, and the two only diverge
    /// on paths where the parameter is the weaker of the two (absent on the Undo
    /// reopen; a pre-captured snapshot elsewhere). No production path can present a
    /// row that claims NOTHING together with a non-nil parameter — every writer of
    /// a `reply:`/`forward:`-keyed row takes `replyToId` from the same non-nil
    /// header the parameter came from (`ComposeView.saveDraftAndDismiss`'s INSERT
    /// branch, `ComposeView.send`'s `ownedDraft`, `DynamicIslandChat`'s
    /// `draftReplyToId`), and the update paths preserve it.
    static func sendReplyTarget(
        composeParameter: MessageHeader?,
        persistedRowClaim: PersistedReplyTargetClaim?
    ) -> SendReplyTarget {
        guard let persistedRowClaim else { return .send(composeParameter) }
        switch persistedRowClaim {
        case .noClaim: return .send(nil)
        case .resolved(let header): return .send(header)
        case .unresolved: return .blocked
        }
    }

    /// `email` after the re-keys of its row posted while the card is open, in the order they were
    /// posted (`ComposeView.followAIReplyEmail`), as every holder of a shown email follows them
    /// (`MailPointerMoves`). A record names the row it moved from, so a chain of re-keys is followed
    /// to its last row and a record of another row changes nothing.
    static func following(_ email: MessageHeader, rekeys: [HeaderRekeyRecord]) -> MessageHeader {
        var email = email
        for record in rekeys where record.oldHeaderId == email.id {
            email.follow(record)
        }
        return email
    }

    /// The email a send names as its original, after the re-keys posted while the card is open that
    /// a send's link follows (`HeaderRekeyRecord.sendsFollow`): the ones a queued send and a saved
    /// draft follow in the database. Past any other re-key it stays where it is, so the send marks no
    /// email that only a Message-ID match names (#1577).
    static func sendOriginal(_ email: MessageHeader, rekeys: [HeaderRekeyRecord]) -> MessageHeader {
        following(email, rekeys: rekeys.filter(\.sendsFollow))
    }

    /// The account a card opens on when it was given none and picked none. A new email: the first
    /// account. A reply or forward (`replyAccountId`): only the account of the email it answers, never
    /// another one; nil when that account is gone, and the user chooses (#1622).
    static func openingAccount(resolved: Account?, replyAccountId: String?, accounts: [Account]) -> Account? {
        if let resolved { return resolved }
        guard let replyAccountId else { return accounts.first }
        return accounts.first { $0.id == replyAccountId }
    }

    /// ⚑ NO REFERENCE — INVENTED **shape**; the BEHAVIOUR is a PORT of
    /// `v2final:ComposeView.saveDraftAndDismiss`'s post-commit `switch saveResult`
    /// (F0d), which consumed `v2final:DraftStore.SaveResult.applied(previousDir:)`.
    ///
    /// This forward-port's `DraftStore.SaveResult` is a bare `.applied` /
    /// `.notApplied` and `DraftStore` is outside this change's scope, so the
    /// superseded directory is carried by the CALLER (read fail-closed from the row
    /// before the save) instead of being returned from inside the write
    /// transaction, and the disposition is decided by this pure function.
    ///
    /// The invariant is identical to the reference's: files are destroyed ONLY
    /// after the database has durably committed, and the directory destroyed is
    /// never the one the durable row now points at.
    enum AttachmentDisposition: Equatable {
        /// The save COMMITTED and the row now points at the staging dir (or at nil
        /// for a drop-all). The SUPERSEDED dir may be destroyed. Never emitted when
        /// it equals the dir the row adopted.
        case deleteSuperseded(dirName: String)
        /// The save did NOT adopt our snapshot (a newer snapshot won, or the write
        /// threw/rolled back). Destroy ONLY our own orphaned staging dir — NEVER
        /// the live dir, which the winner is still using.
        case deleteStaging(dirName: String)
        /// Nothing to destroy. Deliberately NOT spelled `none`: a bare `.none` in a
        /// `switch` over this type is ambiguous with `Optional.none` (a repeat trap
        /// in this codebase).
        case noCleanup
    }

    /// The post-save attachment-directory disposition. `stagingDir` is the fresh
    /// copy-on-write dir this save wrote (nil when the save carries no
    /// attachments); `previousDir` is the dir the row held BEFORE the save.
    static func attachmentDisposition(
        saveApplied: Bool, stagingDir: String?, previousDir: String?
    ) -> AttachmentDisposition {
        guard saveApplied else {
            // Not adopted: our staging dir is an orphan; the live dir is untouched.
            guard let stagingDir else { return .noCleanup }
            return .deleteStaging(dirName: stagingDir)
        }
        // Committed: the row now points at `stagingDir` (or nil). Anything the row
        // held before is superseded — unless it IS what the row now points at,
        // which `newStagingDirName()`'s fresh UUID makes impossible but which is
        // checked anyway so this can never destroy the live dir.
        guard let previousDir, previousDir != stagingDir else { return .noCleanup }
        return .deleteSuperseded(dirName: previousDir)
    }
}

struct ComposeView: View {
    static let sendButtonId = "composeSend"
    /// Immutable authored values captured in one MainActor turn immediately
    /// before the agent-vs-Send claim. No live compose field is read afterward.
    private struct AuthoredSendSnapshot {
        let account: Account
        let draftId: String
        let instanceEpoch: String
        let to: [String]
        let cc: [String]
        let bcc: [String]
        let subject: String
        let authoredBody: String
        let attachments: [DraftAttachment]
        let replyToHeaderId: String?
        /// T5.8 — the reply target's PROVIDER id and observed UIDVALIDITY, captured
        /// in the SAME MainActor turn as `replyToHeaderId` so the durable address
        /// stamp can never describe a different message than the PK beside it.
        let replyToProviderMessageId: String?
        let replyToUidValidity: Int?
        /// The reply/forward PARENT this send threads against and marks
        /// replied/forwarded — `ComposeDraftGuards.sendReplyTarget`'s answer,
        /// captured in the same MainActor turn as everything else here.
        ///
        /// Distinct from the three fields above ON PURPOSE. Those carry the DRAFT
        /// ROW's stamp forward across the save-before-send (`snapshot
        /// .replyToHeaderId ?? draftRecord?.replyToId`, branch for branch) so the
        /// address the user replied to stays decided-once-at-creation. This one is
        /// the parent the OUTBOUND message threads against, which on a reopened
        /// draft is the row's guarded resolution — and after a folder move that is
        /// the parent's CURRENT primary key, which is what
        /// `AccountManager.persistQueuedSend` needs to find the row it marks
        /// replied.
        let resolvedReplyTarget: MessageHeader?
        let isForward: Bool
        /// The reply was opened as Reply All (#915).
        let isReplyAll: Bool
        /// The guided tutorial's practice reply: sent with no undo hold.
        let isTutorialPracticeReply: Bool
        /// Undo shows on the chat's "Sending" bubble, not the toast
        /// (`PendingSendService.sendHasBubbleUndo`), from the setting read at the Send tap and the
        /// screen this compose was opened on (`openedOn`).
        let sendHasBubbleUndo: Bool
        let outbound: DraftMessage
    }
    @State private var recipients = ComposeDraftGuards.Recipients()
    /// Identifies the chip currently revealing its full email address, as
    /// "<field>:<token>" (e.g. "to:alice@example.com"). nil means no chip is
    /// revealed. Shared across To/Cc/Bcc so only one chip reveals at a time;
    /// cleared when any text field is tapped so tap-anywhere-else hides it.
    @State private var revealedChipKey: String?
    /// Whom the AI added without the user asking, named under the header until the user closes the row
    /// or removes them (ADR-IOS-130). In memory only.
    @State private var addedRecipients: [AddedRecipients.Entry] = []
    /// The one recipient of a new email or forward To shows by address, not by the AI's name for it.
    @State private var shownInFull: String?
    /// The user's words that led to this draft, and their edits of it since.
    @State private var ownWords = ChatOwnWords()
    @State private var subject = ""
    @State private var messageBody = ""
    @State private var showCc = false
    @State private var isSending = false
    @State private var problem: ComposeProblem?
    /// Filenames `carryForwardAttachments` could not download, published ONLY once every fetch in
    /// the batch has settled. Non-empty means the user is about to forward a message WITHOUT
    /// attachments they have every reason to think are attached, so this must be surfaced, not
    /// logged. See the alert below and that function's own comment.
    @State private var carryForwardFailures: [String] = []
    /// Failures collected so far, and how many fetches are still outstanding. These exist because
    /// the batch needs a real COMPLETION BOUNDARY: publishing straight into
    /// `carryForwardFailures` as each failure lands presents the alert on the FIRST one, and
    /// `AccountManager.fetchAttachment`'s address guard awaits a `dbPool.read`, so the fetches
    /// genuinely interleave rather than all failing within one run loop turn. Without this counter
    /// the alert could list one file out of five, or present with `blockedByMove` advice derived
    /// from a different file's cause. (Found by audit — an earlier version of this repair claimed
    /// same-turn accumulation, and the suspending read disproves it.)
    @State private var carryForwardCollected: [String] = []
    /// User-selected Photos, Files or Camera items that could not be converted
    /// into a `DraftAttachment`. Kept separate from forward-carry failures so the
    /// alert can give recovery advice appropriate to each source.
    @State private var attachmentImportFailures: [String] = []
    @State private var attachmentImportCollected: [String] = []
    @State private var attachmentCarryGate = ComposeAttachmentCarryGate()
    /// Saves the unfinished email when the user leaves the app (#2290).
    @State private var leaveSave = ComposeLeaveSave()
    /// Asks whether to go on without the attachments still loading (#2125).
    @State private var loadingQuestion: ComposeLoadingQuestion?
    /// True when at least one of those failures was `ProviderError.addressPendingMove` — the
    /// message's address is mid-move, so the advice names the recovery that actually works
    /// (discard this draft, reopen the message from the list, forward again) rather than "attach
    /// them manually". Two audit rounds corrected this: "try the forward again shortly" ignored the
    /// stale captured header, and "close this draft and forward it again" ignored that Close OFFERS
    /// TO SAVE. See the `message` builder below.
    @State private var carryForwardBlockedByMove = false
    @State private var contactSearch = ContactSearchService()
    @State private var activeField: ComposeField?
    @State private var chatExpanded = false
    @State private var quotedAttribution: String?
    @State private var quotedHTML: String?
    /// The original email can't be under this reply or forward (#2334): its text couldn't be loaded, it was left out, or it
    /// can't be told from another email (IOS-DRAFT-009). Said on the screen only, never in the email, the draft or what
    /// the assistant reads.
    @State private var originalIsMissing = false
    @State private var selectedAccount: Account?
    /// The replied email's account is gone, so nothing is in From until the user picks: the From row
    /// shows even with one account left (#1622).
    @State private var asksForFrom = false
    @State private var currentSignature = ""
    @State private var attachments: [DraftAttachment] = []
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var showCamera = false
    @State private var showingSuggestion = false
    /// The AI Suggestion the card shows, as one value (body, text version, change command) from
    /// where it came: the stored suggestion, a recompute, an edit.
    @State private var shownSuggestion: ReplyResult?
    private var currentSuggestion: String? { shownSuggestion?.body }
    /// The re-keys of the AI email's row posted while the card is open, in order
    /// (`followAIReplyEmail`); `aiReplyEmail` follows them.
    @State private var aiReplyEmailRekeys: [HeaderRekeyRecord] = []
    /// The email a writer last put in this card, with the text version written with it: the
    /// suggestion it opened with (the chat's field composition, the AI Suggestion), a recompute, an
    /// edit; or, reopened by Undo, the undone send's. Sent with exactly that body, its text version
    /// is kept as the user's words, which the chat's bubbles show; the summary is made all the same
    /// (`ComposeDraftGuards.sentTextVersion`, `SentEmailSummary`).
    @State private var writtenEmail: ReplyResult?
    @State private var isRecomputing = false
    /// The card's running recompute: only the card closing cancels it (`cardClosed`); the compose
    /// agent fence admits one Recompute or edit at a time.
    @State private var recomputeTask: Task<Void, Never>?
    @State private var isApplyingEdit = false
    @State private var aiWorking = false
    @State private var agentToast: String?
    @State private var agentToastDismiss: Task<Void, Never>?
    @State private var bodyBlink = false
    @State private var draftId: String = UUID().uuidString
    /// PORT — every save entry point in this compose instance shares one
    /// predecessor cursor (v2final `ComposeGenerationCursor`).
    @State private var admissionCursor = ComposeGenerationCursor(
        newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
    /// ⚑ NO REFERENCE — INVENTED minimum agent-vs-Send fence.
    @State private var agentSendFence = ComposeAgentSendFence()
    /// Per-instance identity token for diagnosing the black-screen-on-second-edit
    /// bug: a genuinely NEW SwiftUI identity gets a fresh token (a persisted
    /// `@State` default only "sticks" on first attach for that identity); a
    /// re-render of the SAME identity keeps the same token. Correlate with the
    /// onAppear/onDisappear pairs in logmain.log to distinguish "recreated struct,
    /// same identity" from "SwiftUI tore down and recreated the identity" (e.g.
    /// from a drafts-folder header rekey while this ComposeView is on-screen).
    @State private var instanceToken = String(UUID().uuidString.prefix(6))
    /// Cancelled/replaced whenever `isApplyingEdit` flips; detects a fade-in that
    /// never completes (the black-screen symptom: `isApplyingEdit` stuck `true`
    /// keeps the editor at opacity 0 indefinitely). Logging only.
    @State private var stuckFadeWatchTask: Task<Void, Never>?
    @State private var showDiscardPrompt = false
    /// PORT — v2final `ComposeView.showClearedDraftDeletePrompt` (N2), the
    /// confirmation for `ComposeDraftGuards.CloseAction.promptDelete`: a LOADED
    /// existing draft the user emptied to nothing. Closing must never make that row
    /// silently vanish — the user is asked first.
    @State private var showClearedDraftDeletePrompt = false
    /// Confirmation for `ComposeDraftGuards.CloseAction.promptDiscardEdits`: the
    /// draft row could not be read AND the compose holds unsaved authored edits.
    /// Confirming DISMISSES ONLY — it writes nothing, so the unread row on disk is
    /// left exactly as it was.
    @State private var showErrorDiscardEditsPrompt = false
    @State private var showEmptyBodyPrompt = false
    @State private var isSavingDraft = false
    /// The user's Discard is under way.
    @State private var isDiscarding = false
    @State private var loadedDraft = false
    /// #217: true while a saved draft reloads its server copy before it opens
    /// (`ExternalDraftAdoption.refreshBeforeOpen`). The editor is covered
    /// meanwhile, so nothing typed can be replaced when the draft then loads.
    @State private var isCheckingServerCopy = false
    /// True until `loadDraftOrPrepopulate` has bound the row (attachments, change
    /// baselines, generation cursor). Every open sets it while the draft's files are
    /// read (#1219), and two opens start with it set:
    /// - #309, a prepared open: the fields already show the draft, but they take no
    ///   edits, and Close writes nothing: a save now would carry the not-yet-loaded
    ///   attachments as none and delete the saved files.
    /// - #1684, a reply or forward opened without an explicit draft: its key is not
    ///   final until the load has asked whether an Outbox row holds the per-email row,
    ///   or whether the row there replies to another email (#1602)
    ///   (`ComposeDraftKey.resolve`), so nothing may be typed, saved or sent under it.
    ///   When that read fails it stays set: the compose shows the error and only closes.
    /// While set, the fields and the attachment controls are disabled, and for #1684
    /// also the Edit pill.
    @State private var isHydratingPreparedDraft = false
    /// True while any saved draft's open (`prefillDraftId`) has not finished `loadDraftOrPrepopulate`;
    /// the open that needs it is the Undo Send reopen, which carries no caller email and hydrates no
    /// prepared draft. Until the load binds the row, the email it replies to is unknown
    /// (`persistedReplyTargetClaim`), so the Edit pill takes no request: one admitted now would run
    /// as a new message's edit (ios#1661). The fields stay editable until the draft's files are read
    /// (`isHydratingPreparedDraft`). Close waits for it when the email is in no Drafts list.
    @State private var isLoadingSavedDraft = false
    /// Debug logging only: when this card's onAppear ran, for the bodyBranch log's timing.
    @State private var debugAppearedAt: ContinuousClock.Instant?
    /// PORT — sticky initial-read state from v2final ComposeDraftGuards.
    /// `.error` is never reinterpreted as genuine absence later in this view.
    @State private var draftReadState: ComposeDraftGuards.ReadState = .notFound
    /// PORT — v2final `ComposeView.attachmentLoadFailed` (B1, commit `d2f0c96a3`).
    /// Set when the draft's attachments could not be loaded (fail-closed loader).
    /// While true, Send and save-to-server are BLOCKED so we never send/persist a
    /// silent subset of the user's attachments, and close never DELETES the row.
    /// Cleared only by a successful reload (reopen), never by proceeding with a
    /// partial set.
    @State private var attachmentLoadFailed = false
    /// What the PERSISTED `Draft` row this compose opened says about its
    /// reply/forward parent, after the guarded resolver ran at load time. `nil`
    /// means NO persisted row was loaded (a fresh compose / reply / forward), which
    /// is the only state in which the `replyTo` PARAMETER is the send's authority.
    /// See `ComposeDraftGuards.sendReplyTarget`.
    @State private var persistedReplyTargetClaim: ComposeDraftGuards.PersistedReplyTargetClaim?
    /// Snapshot of draft state at load time — used to detect actual changes for "Save?" prompt
    @State private var loadedBaseline = ComposeDraftGuards.Baseline.empty
    @FocusState private var bodyFocused: Bool
    /// This Close came from the chat's line that names TabMail Account, which opens once the compose has closed.
    @State private var closeOpensAccount = false
    @State private var accountLineTaps = 0
    /// The screen under this compose when that has to close for TabMail Account too: a new email's chat, or Search.
    @Environment(\.accountLineTaps) private var accountLineTapsBelow
    @Environment(\.dismiss) private var dismiss
    @Environment(NavigationStore.self) private var navigationStore
    @Environment(\.hasTabMailSession) private var hasTabMailSession

    var replyTo: MessageHeader?
    var suggestedBody: String?
    /// The reply's stored AI Suggestion as it showed (the chat's ghost), as one value; it wins over
    /// `suggestedBody`, a body alone (the agent's).
    var suggestion: ReplyResult?
    /// Whether a reply opened with no suggestion reads the email's stored AI Suggestion into its
    /// box. The chat's cards pass false: they show the suggestion the chat showed, or none (the
    /// chat hides it on the user's turn and while the reply goes only to some of the people).
    var offersStoredSuggestion: Bool = true
    var account: Account?
    var isForward: Bool = false
    /// Opened as Reply All (#915). Persisted on the draft row and the outbox row
    /// so the original is marked reply-all on the providers that record it.
    var isReplyAll: Bool = false
    /// A reply only to the people chosen in the chat's Reply to (the agent's reply carries the
    /// field's choice, `ComposeRequest.fieldReply`). Its words are written for them: the card never
    /// offers the email's stored AI Suggestion, written for the whole Reply All audience, and
    /// Recompute writes for the card's people and stores nothing (ADR-IOS-114 decision 11).
    var onlyToChosen: Bool = false
    var prefillTo: [String]?
    var prefillCc: [String]?
    var prefillBcc: [String]?
    var prefillSubject: String?
    var prefillBody: String?
    /// Pre-seeded attachments. Used by the Undo-Send reopen path
    /// (PendingSendService.undo) to restore attachments the user had when
    /// they tapped Send.
    var prefillAttachments: [DraftAttachment]?
    /// Picked before the card opened (the chat's paperclip), on a card with a draft key of its own:
    /// added after the fields' starting state is recorded, so Close asks before losing it.
    var attachmentPick: ComposeAttachmentPick?
    /// When true, the initial-state snapshot is taken BEFORE prefill values
    /// are applied, so any prefilled content counts as "unsaved changes" in
    /// closeCompose. This makes the Undo-Send reopen flow naturally ask the
    /// user to save the draft on close — they just undid a send and likely
    /// want to either re-edit or discard, not silently lose content.
    var prefillTreatAsUnsavedChanges: Bool = false
    /// When set, uses this draftId instead of generating a new one.
    /// Used by DraftComposeLoader to reopen an existing draft.
    var prefillDraftId: String?
    /// Exact locally-authored server-draft authority carried through loader and
    /// presenter. The inner compose repeats it after its own Draft read.
    var openAuthority: LocallyAuthoredDraftOpenAuthority?
    /// #309: the row `DraftOpenPreparation` read for `prefillDraftId` after it had
    /// already reloaded the server copy. The fields start from it, so the first
    /// frame shows the draft instead of empty fields, and the open does not read
    /// the server again. The guarded load still re-reads the row and binds it.
    var preparedDraft: Draft?
    /// PORT — process-local Undo reopens only the retained exact Draft
    /// owner/generation reconstructed before confirmed Outbox cancellation.
    var retainedDraftAuthority: PendingSendService.RetainedDraftAuthority?
    /// The compose is the whole of a cover and brings the navigation stack for it; false where it is a page of the stack
    /// it is in (`DraftComposePresenter.presentedAsCover`): SwiftUI takes a stack pushed inside a stack off again (#2491).
    private let inOwnStack: Bool
    /// The screen this compose was opened on, given as it opens and kept for its whole presentation
    /// (nil: a screen that names none, or a chat that does not show this compose's send). State, so
    /// a screen that builds the compose again while it is open (a chat whose emails changed, a merge
    /// bringing in or taking out the email it answers) never changes it: the first value stays. Read
    /// at Send to decide who offers the send's Undo (`PendingSendService.sendHasBubbleUndo`).
    @State private var openedOn: ComposeScreen?
    /// Fires when the user sends (a Send that could not be queued is no outcome: the card stays
    /// open), saves, discards or dismisses —
    /// exactly once per compose session, via `ComposeOutcomeState.tryResolve`
    /// upstream. Non-agent compose entry points leave this `nil` and the
    /// calls below become no-ops.
    var onAgentOutcome: (@MainActor (ComposeOutcome) -> Void)? = nil
    /// The chat whose field asked for this card (`ComposeOutcomeState.fieldWordsKey`); nil: none.
    var fieldWordsKey: String?
    /// Who the chat's agent added to this draft and the user's words that led to it; nil: none.
    var addedByAI: AddedRecipients.Opening?

    /// Custom init purely to log struct construction (diagnostic for the
    /// black-screen-on-second-edit bug — distinguishes "SwiftUI reconstructed the
    /// value struct" from "SwiftUI recreated the identity", the latter visible via
    /// a fresh `instanceToken` at the next `.onAppear`). Mirrors the compiler-
    /// synthesized memberwise init exactly (same params/defaults as the stored
    /// properties above); every `@State` property below keeps its own default.
    init(
        replyTo: MessageHeader? = nil,
        suggestedBody: String? = nil,
        suggestion: ReplyResult? = nil,
        offersStoredSuggestion: Bool = true,
        account: Account? = nil,
        isForward: Bool = false,
        isReplyAll: Bool = false,
        onlyToChosen: Bool = false,
        prefillTo: [String]? = nil,
        prefillCc: [String]? = nil,
        prefillBcc: [String]? = nil,
        prefillSubject: String? = nil,
        prefillBody: String? = nil,
        prefillAttachments: [DraftAttachment]? = nil,
        attachmentPick: ComposeAttachmentPick? = nil,
        prefillTreatAsUnsavedChanges: Bool = false,
        prefillDraftId: String? = nil,
        openAuthority: LocallyAuthoredDraftOpenAuthority? = nil,
        preparedDraft: Draft? = nil,
        retainedDraftAuthority: PendingSendService.RetainedDraftAuthority? = nil,
        openedOn: ComposeScreen? = nil,
        writtenEmail: ReplyResult? = nil,
        inOwnStack: Bool = true,
        onAgentOutcome: (@MainActor (ComposeOutcome) -> Void)? = nil
    ) {
        self.inOwnStack = inOwnStack
        self.replyTo = replyTo
        self.suggestedBody = suggestedBody
        self.suggestion = suggestion
        self.offersStoredSuggestion = offersStoredSuggestion
        self.account = account
        self.isForward = isForward
        self.isReplyAll = isReplyAll
        self.onlyToChosen = onlyToChosen
        self.prefillTo = prefillTo
        self.prefillCc = prefillCc
        self.prefillBcc = prefillBcc
        self.prefillSubject = prefillSubject
        self.prefillBody = prefillBody
        self.prefillAttachments = prefillAttachments
        self.attachmentPick = attachmentPick
        self.prefillTreatAsUnsavedChanges = prefillTreatAsUnsavedChanges
        self.prefillDraftId = prefillDraftId
        self.openAuthority = openAuthority
        self.preparedDraft = preparedDraft
        self.retainedDraftAuthority = retainedDraftAuthority
        _openedOn = State(initialValue: openedOn)
        _writtenEmail = State(initialValue: writtenEmail)
        self.onAgentOutcome = onAgentOutcome
        if let preparedDraft {
            var recipients = ComposeDraftGuards.Recipients()
            var showCc = false
            recipients.replace(with: recipients.filling(
                to: RecipientEntry(preparedDraft.toArray), cc: RecipientEntry(preparedDraft.ccArray),
                bcc: RecipientEntry(preparedDraft.bccArray)), showCc: &showCc)
            _recipients = State(initialValue: recipients)
            _showCc = State(initialValue: showCc)
            _subject = State(initialValue: preparedDraft.subject)
            _messageBody = State(initialValue: preparedDraft.body)
            _currentSignature = State(initialValue: account?.signature ?? "")
            _isHydratingPreparedDraft = State(initialValue: true)
        }
        if prefillDraftId == nil, replyTo != nil {
            _isHydratingPreparedDraft = State(initialValue: true)
        }
        if prefillDraftId != nil {
            _isLoadingSavedDraft = State(initialValue: true)
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] init: prefillDraftId=\(prefillDraftId ?? "nil") replyTo=\(replyTo?.stableId ?? "nil") isForward=\(isForward)")
        }
    }

    /// Defense against any path that destroys the view without firing
    /// `.onDisappear` — SwiftUI doesn't formally guarantee `.onDisappear`
    /// fires in every edge case (memory-pressure view reclamation,
    /// unexpected hierarchy tear-downs). If the tracker's `deinit` runs
    /// without `.onDisappear` having cleared the flag, the fallback fires
    /// `.cancelled` + `composePresentationDidEnd()` on the MainActor so the
    /// agent continuation never hangs. Always safe — `tryResolve` + the
    /// `didEndPresentationScope` flag make duplicate calls no-ops.
    @State private var lifecycleTracker = ComposeLifecycleTracker()

    private var dbPool: PrioritizedDatabase { AppDatabase.dbPool }

    private enum ComposeField: Equatable {
        case recipient(ComposeDraftGuards.RecipientRole), body
    }

    private var resolvedAccount: Account? {
        if let selected = selectedAccount { return selected }
        if let acct = account { return acct }
        if let replyTo {
            return try? dbPool.read { db in try Account.fetchOne(db, key: replyTo.accountId) }
        }
        return nil
    }

    /// The reply/forward parent this compose SENDS against, and whether the send is
    /// admissible at all. See `ComposeDraftGuards.sendReplyTarget`.
    private var sendReplyTarget: ComposeDraftGuards.SendReplyTarget {
        ComposeDraftGuards.sendReplyTarget(
            composeParameter: replyTo, persistedRowClaim: persistedReplyTargetClaim)
    }

    /// True when the loaded draft row names a reply/forward parent that no longer
    /// resolves to exactly one message. Blocks SEND only — deliberately NOT the
    /// save, close or discard paths, so the user can always recover, edit or bin
    /// the text they authored. (`attachmentLoadFailed`, whose idiom this follows,
    /// DOES additionally block save-to-server, because saving there would destroy
    /// attachments; nothing is destroyed here.)
    private var replyTargetBlocksSend: Bool { sendReplyTarget == .blocked }

    /// Shown when `replyTargetBlocksSend`. States the block, states that the
    /// authored text is safe, and names the two ways out.
    private static let unresolvedReplyTargetMessage =
        "The message this draft replies to can no longer be identified, so it can't be sent. "
        + "Your text is safe — save or discard this draft, or start again from the original message."

    /// Shown when an explicit Save cannot resolve an account to write the draft
    /// against. States the block and, crucially, that the text is still here —
    /// the compose stays open, which is the user's only remaining copy of it.
    private static let noSaveAccountMessage =
        "There's no account chosen to save this draft to. "
        + "Your text is still here — choose or add an account, or copy it out before closing."

    /// Shown as a reply or forward opens when the account of the email it answers is gone (#1622).
    private static let replyAccountGoneMessage =
        "The account that received this email is no longer in TabMail. "
        + "Choose the account to send from."

    // MARK: - Recipient cap
    /// Total recipients across To + Cc + Bcc. Tokens only; pending input text
    /// is NOT counted (still unresolved).
    private var totalRecipients: Int { recipients.total }
    private var canAddRecipient: Bool { recipients.canAddMore }

    /// Replaces the recipient fields (ADR-IOS-092).
    private func setRecipients(_ new: ComposeDraftGuards.Recipients) {
        recipients.replace(with: new, showCc: &showCc)
    }

    private func recipientTokenField(_ role: ComposeDraftGuards.RecipientRole) -> some View {
        RecipientTokenField(
            role: role,
            recipients: $recipients,
            showCc: $showCc,
            searchResults: activeField == .recipient(role)
                ? contactSearch.search(ComposeDraftGuards.typedEntry(recipients[role].input)) : [],
            onFocus: { activeField = .recipient(role) },
            revealedChipKey: $revealedChipKey,
            shownInFull: role == .to ? shownInFull : nil)
    }

    /// Shown next to the Cc/Bcc button: "N/50" when ≥ 45, orange at cap.
    /// Extracted from body to keep the view expression inside SwiftUI's
    /// type-checker budget.
    @ViewBuilder
    private var recipientCounter: some View {
        if totalRecipients >= SyncConfig.outboxMaxRecipientsWarnThreshold {
            Text("\(totalRecipients)/\(SyncConfig.outboxMaxRecipients)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(canAddRecipient ? Color.secondary : Color.orange)
        }
    }

    /// The Close/Send bar's height; the opening spinner's bar matches it (#326).
    static let headerHeight: CGFloat = 66

    /// The guided tutorial's practice reply to Priya (lesson 2).
    private var isTutorialPracticeReply: Bool {
        TutorialCoordinator.shared.isRunning
            && replyTo?.accountId == DemoSeed.demoAccountId
            && replyTo?.messageId == DemoSeed.TutorialFixture.priyaOffsite
    }
    @State private var pillAppeared = false

    var body: some View {
        ComposeStack(isOwn: inOwnStack) {
            ZStack(alignment: .top) {
                // Layer 1: Fields content with header spacer
                VStack(spacing: 0) {
                    Spacer().frame(height: Self.headerHeight)
                    Divider()

                    if !addedRecipients.isEmpty {
                        AddedRecipientsRow(added: $addedRecipients)
                        Divider()
                    }

                    // Demo notice — mock provider keeps the message local.
                    // Surface this so the user knows
                    // tapping send won't actually email anyone.
                    if DemoModeStore.shared.isActive {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                            Text("Demo inbox — sending stays on your device, no email is delivered.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Theme.accent.opacity(0.06))
                        Divider()
                    }
                    if isTutorialPracticeReply {
                        TutorialCoachView(host: .compose(showingSuggestion: showingSuggestion))
                            // The cover does not re-run this card when the edit
                            // lands (measured: only the inbox card did), while
                            // compose itself redraws: a new card per stage.
                            .id([TutorialCoordinator.shared.replyEdited, TutorialCoordinator.shared.sendAsIsTapped])
                            .padding(.vertical, 8)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            // From field (only when multiple accounts, or when the user must pick one)
                            if navigationStore.accounts.count > 1 || asksForFrom {
                                HStack(spacing: 4) {
                                    Text("From:")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    // No From change while the AI writes: its answer is for the account
                                    // it was asked from, and would land signed as that one (#1904).
                                    fromPickerButton
                                        .disabled(aiWorking || isRecomputing)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                Divider().padding(.leading, 40)
                            }

                            // To field + Cc toggle
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("To:")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                recipientTokenField(.to)
                                recipientCounter
                                Button {
                                    withAnimation { showCc.toggle() }
                                } label: {
                                    Text("Cc/Bcc")
                                        .font(.caption)
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            Divider().padding(.leading, 40)

                            // Cc field
                            if showCc {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("Cc:")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    recipientTokenField(.cc)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                Divider().padding(.leading, 40)

                                // Bcc field
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("Bcc:")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    recipientTokenField(.bcc)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                Divider().padding(.leading, 40)
                            }

                            // Subject field
                            HStack(spacing: 4) {
                                Text("Subject:")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                TextField("", text: $subject)
                                    .onTapGesture {
                                        activeField = nil
                                        revealedChipKey = nil
                                    }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)

                            Divider()

                            // Body + suggestion bubble + signature + quoted original
                            if showingSuggestion, let suggested = currentSuggestion, !suggested.isEmpty {
                                suggestionBubble(text: suggested)
                                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                                    .onAppear { logSuggestionBubble("appeared") }
                                    .onDisappear { logSuggestionBubble("disappeared") }
                            } else {
                                TextEditor(text: $messageBody)
                                    .growsWithText(messageBody)
                                    .scrollContentBackground(.hidden)
                                    .frame(minHeight: 60)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 4)
                                    .focused($bodyFocused)
                                    .onTapGesture {
                                        activeField = .body
                                        revealedChipKey = nil
                                    }
                                    .opacity(isApplyingEdit ? 0 : (bodyBlink ? 0.35 : 1))

                            }

                            // Signature above quote (default)
                            if !currentSignature.isEmpty && !sigBelowQuote {
                                signatureView
                            }

                            // Quoted original message with blockquote styling
                            if let attribution = quotedAttribution, let html = quotedHTML {
                                Text(attribution)
                                    .font(.caption)
                                    .foregroundStyle(Color.blue.opacity(0.55))
                                    .padding(.horizontal, 16)
                                    .padding(.top, 20)

                                HStack(alignment: .top, spacing: 0) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color.blue.opacity(0.55))
                                        .frame(width: 3)
                                    // P1d / ADR-IOS-076 decision 5 — THE EXPLICIT CHOICE for this
                                    // call site is "local assets are unavailable":
                                    // `bodyContentKey` is deliberately nil, so no
                                    // `BodyAssetSchemeHandler` is registered and any
                                    // `tabmail-asset://` ref in the quote fails closed.
                                    //
                                    // ⚠️ That is NOT a P1d regression. `quotedHTML` is the
                                    // persisted parent `MessageBody.htmlContent`, into which
                                    // `BodyRenderer` bakes `tabmail-asset://` URLs whenever an
                                    // `inlineImageWriter` is supplied — and this call site has
                                    // passed no headerId since long before this work, so no
                                    // handler was registered here on shipped code either.
                                    // Inline images in a quoted reply are ALREADY broken today.
                                    // Registered separately as `IOS-ASSET-001`;
                                    // do not attribute it to the render-hardening phases, and
                                    // do not "fix" it by handing this view an unrestricted
                                    // asset lookup — that is what C5 forbids.
                                    AutoSizingHTMLView(html: html, backdrop: Palette.previewPaneBg)
                                        .padding(.leading, 4)
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 4)
                                .padding(.bottom, 20)
                            } else if originalIsMissing {
                                Text("The original email couldn't be included.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 20)
                                    .padding(.bottom, 20)
                            }

                            // Signature below quote
                            if !currentSignature.isEmpty && sigBelowQuote {
                                signatureView
                            }
                        }
                        .background(DisableAutoScrollToVisible())
                    }
                    .scrollDismissesKeyboard(.immediately)

                    // Attachment chips — one per row, X on the left (so the
                    // floating paperclip bubble at bottom-right can't occlude
                    // the delete target). Middle-truncate filenames so the chip
                    // never exceeds the available width.
                    if !attachments.isEmpty {
                        Divider()
                        VStack(spacing: 6) {
                            ForEach(Array(attachments.enumerated()), id: \.offset) { index, attachment in
                                HStack(spacing: 6) {
                                    Button {
                                        attachments.remove(at: index)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    Image(systemName: "doc")
                                        .font(.caption2)
                                    // The LABEL. A forwarded attachment carries
                                    // the SENDER's raw MIME filename
                                    // (`carryForwardAttachments` copies it
                                    // unchecked), so a bidi override in it would
                                    // make this chip claim a type the bytes do not
                                    // have — and this chip is what the user checks
                                    // before sending it on. A chip reading
                                    // `AttachmentFilename.unsupportedLabel` is also
                                    // the one that will make the save and the send
                                    // throw, so the chip is the warning.
                                    Text(AttachmentFilename.displayLabel(attachment.filename))
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color(.systemGray5))
                                .clipShape(Capsule())
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 80) // clear the floating paperclip bubble
                        .padding(.vertical, 6)
                    }
                }
                .disabled(isHydratingPreparedDraft)

                // Layer 2: Close/Send — below chat when expanded
                HStack {
                    Button("Close") {
                        closeOpensAccount = false
                        Task { await closeCompose() }
                    }
                        .font(.subheadline)
                    Spacer()
                    if attachmentCarryGate.outstanding > 0 {
                        ComposePreparingAttachments {
                            loadingQuestion = .init(purpose: .send, loading: attachmentCarryGate.loading)
                        }
                    } else if isSending {
                        ProgressView()
                    } else {
                        Button("Send") { trySend() }
                            .accessibilityIdentifier(Self.sendButtonId)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            // B1: block Send while attachments failed to load —
                            // never send a silent subset of the user's files.
                            // …and while the draft names a reply/forward parent
                            // that no longer resolves — never ship a reply as an
                            // untethered new message, and never mark a message
                            // replied that we have not identified.
                            .disabled(
                                recipients.to.tokens.isEmpty || subject.isEmpty || attachmentLoadFailed
                                || replyTargetBlocksSend
                                || ComposeDraftGuards.attachmentSnapshotGate(
                                    producer: .send,
                                    outstandingCarryCount: attachmentCarryGate.outstanding,
                                    hasUnacknowledgedFailure:
                                        attachmentCarryGate.hasUnacknowledgedFailure) != .ready)
                            .overlay {
                                // Guided tutorial: Send is the practice reply's last step, and
                                // after the edit its Send that sends nothing.
                                if isTutorialPracticeReply
                                    && (!showingSuggestion || TutorialCoordinator.shared.practiceSendIsNoOp) {
                                    TutorialPulseRing(shape: Capsule(), outset: 8)
                                }
                            }
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: Self.headerHeight, alignment: .center)
                .animation(nil, value: chatExpanded)

                // Layer 3: Floating attachment bubble (bottom-right, persistent)
                if !chatExpanded {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Menu {
                                Button { showPhotoPicker = true } label: {
                                    Label("Photos", systemImage: "photo")
                                }
                                Button { showFilePicker = true } label: {
                                    Label("Files", systemImage: "folder")
                                }
                                if CameraPickerView.isAvailable {
                                    Button { showCamera = true } label: {
                                        Label("Camera", systemImage: "camera")
                                    }
                                }
                            } label: {
                                Image(systemName: "paperclip")
                                    .font(.title3)
                                    .fontWeight(.medium)
                                    .foregroundStyle(.primary)
                                    .frame(width: 56, height: 56)
                                    .contentShape(Circle())
                                    .glassEffect(.regular.interactive(), in: .circle)
                            }
                            .tint(.primary)
                            // #309: an attachment added before the prepared row is bound
                            // would be replaced by its saved attachments, or dropped by Close.
                            .disabled(isHydratingPreparedDraft)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 16)
                    }
                }

                // Layer 4: Scrim when chat expanded
                if chatExpanded {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                chatExpanded = false
                            }
                        }
                        .transition(.opacity)
                }

                // Layer 5: DynamicIslandChat — on top when expanded, ignores keyboard
                VStack(spacing: 0) {
                    DynamicIslandChat(
                        draftSubject: subject.isEmpty ? "New Message" : subject,
                        // Bubble visible → edit the suggestion; otherwise edit the body.
                        draftBody: showingSuggestion ? (currentSuggestion ?? "") : messageBody,
                        draftSuggestion: showingSuggestion ? shownSuggestion : nil,
                        composeContext: buildComposeEditContext(related: aiReplyEmail, relatedBodyText: nil),
                        composeEditContext: { await composeEditContextForRequest() },
                        draftId: draftId,
                        draftReplyToId: draftOriginal?.id,
                        draftIsReplyAll: isReplyAll,
                        // T5.8 — the reply target's ADDRESS travels with its PK, from
                        // the SAME header, so a Draft row first created by the agent's
                        // auto-save is stamped exactly like one created by Save/Send.
                        draftReplyToProviderMessageId: draftOriginal?.messageId,
                        draftReplyToUidValidity: draftOriginal?.observedUidValidity,
                        composeGenerationCursor: admissionCursor,
                        composeAgentSendFence: agentSendFence,
                        composeAttachments: $attachments,
                        composeRecipients: {
                            recipients.stored
                        },
                        composeOwnWords: ownWords,
                        composeAttachmentCarryGate: attachmentCarryGate,
                        composeMutationAllowed: draftReadState != .error && !isHydratingPreparedDraft && !isLoadingSavedDraft,
                        // Bubble showing → suggestion stays out of agent auto-save;
                        // only Use Suggestion or explicit Save adopts it as body text.
                        // Reply mode additionally persists edits to cachedReply.
                        skipDraftAutoSave: showingSuggestion,
                        isExpanded: $chatExpanded,
                        isWorking: $aiWorking,
                        onDraftUpdate: { newSubject, newBody, toDelta, ccDelta, bccDelta, textMessage, changeCommand, stored in
                            await applyInlineEdit(
                                subject: newSubject, body: newBody, toDelta: toDelta, ccDelta: ccDelta, bccDelta: bccDelta,
                                textMessage: textMessage, changeCommand: changeCommand, stored: stored)
                        },
                        onAgentReply: { reply in
                            showAgentToast(reply)
                        }
                    )
                    // The account page behind an open compose would sign out, which closes it without asking.
                    .environment(\.accountLineTaps, $accountLineTaps)
                    .onChange(of: accountLineTaps) {
                        closeOpensAccount = true
                        Task { await closeCompose() }
                    }
                    // The pill reads and keeps its chat and edit history under
                    // `draftId`, and restores them only when it expands. Until the load
                    // has bound the row, a reply or forward opened without an explicit
                    // draft has a key that may name another message's row (an Outbox
                    // row may hold it, #1684), so its pill stays closed. A prepared
                    // open (#309) already has its own key and keeps its pill.
                    .disabled(isHydratingPreparedDraft && prefillDraftId == nil)
                    .padding(.top, chatExpanded ? 0 : (Self.headerHeight - 56) / 2)
                    .scaleEffect(pillAppeared ? 1 : 0.6)
                    .opacity(pillAppeared ? 1 : 0)

                    if chatExpanded { Spacer() }
                }

                // Layer 6: Agent reply toast (bottom, undo-toast style)
                if let toast = agentToast, !chatExpanded {
                    VStack {
                        Spacer()
                        Button {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                chatExpanded = true
                            }
                            dismissAgentToast()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text(toast)
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "xmark")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(
                                Capsule()
                                    .fill(Color(hex: 0x323232))
                                    .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
                            )
                            .padding(.horizontal, 16)
                        }
                        .buttonStyle(.plain)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, 8)
                    }
                }
            }
            .background(Palette.previewPaneBg)
            .toolbar(.hidden, for: .navigationBar)
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: chatExpanded)
            .onChange(of: chatExpanded) { _, expanded in handleChatExpandedChange(expanded) }
            // Pulse driver — hoisted off the editor so it runs while the bubble is up too.
            .onChange(of: aiWorking) { _, working in handleAIWorkingChange(working) }
            .onChange(of: isSavingDraft) { _, saving in handleSavingDraftChange(saving) }
            .onChange(of: recipients) { _, now in
                addedRecipients = AddedRecipients.stillHeld(addedRecipients, in: now)
            }
            // Stuck-fade detector: `isApplyingEdit` is the black-screen suspect —
            // it drives the editor's opacity to 0 during applyInlineEdit's fade-out
            // and should flip back to false ~0.65s later. If it doesn't, the editor
            // stays invisible forever. Logging only — never force-resets state.
            .onChange(of: isApplyingEdit) { _, applying in handleApplyingEditChange(applying) }
            .overlay {
                if isSavingDraft {
                    Color.black.opacity(0.7)
                        .ignoresSafeArea()
                        .overlay {
                            VStack(spacing: 12) {
                                ProgressView()
                                    .tint(.white)
                                    .scaleEffect(1.2)
                                Text("Saving draft...")
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                            }
                        }
                        .transition(.opacity)
                }
            }
            .alert(problem?.about.heading ?? "", isPresented: Binding(
                get: { problem != nil },
                set: { if !$0 { problem = nil } }
            )) {
                Button("OK") { problem = nil }
            } message: {
                Text(problem?.message ?? "")
            }
            // The forward carried fewer attachments than the original had — surfaced, never
            // silent. In a `ViewModifier` for the reason `DiscardUnsavedEditsAlert` documents:
            // this body's alert chain is at the type-checker's budget, and adding one more inline
            // `.alert` here fails with "unable to type-check this expression in reasonable time"
            // (it did — and the compiler blamed the PRE-EXISTING `problem` binding, not the new
            // alert, which is why the budget has to be respected rather than rediscovered).
            .modifier(AttachmentPreparationFailureAlert(
                carryFailures: carryForwardFailures,
                importFailures: attachmentImportFailures,
                blockedByMove: carryForwardBlockedByMove,
                onDismiss: clearAttachmentPreparationFailures
            ))
            .modifier(ComposeLoadingQuestionAlert(
                question: $loadingQuestion, outstanding: attachmentCarryGate.outstanding,
                leaveOut: leaveOutLoadingAttachments, settled: closeLoadingQuestion,
                closed: publishAttachmentPreparationFailuresIfSettled))
            .alert("Save Draft?", isPresented: $showDiscardPrompt) {
                Button("Save") { Task { await saveDraftAndDismiss() } }
                Button("Discard", role: .destructive) { Task { await discardDraftAndDismiss(.unsavedEdits) } }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("You have unsaved changes. Save as draft?")
            }
            // PORT — v2final `ComposeView.showClearedDraftDeletePrompt` (N2). A
            // LOADED existing draft emptied to nothing: CONFIRM before deleting.
            // Cancel leaves the compose open and the row intact.
            .alert("Delete Draft?", isPresented: $showClearedDraftDeletePrompt) {
                Button("Delete", role: .destructive) { Task { await deleteClearedDraftAndDismiss() } }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This draft is now empty. Delete it?")
            }
            .modifier(DiscardUnsavedEditsAlert(
                isPresented: $showErrorDiscardEditsPrompt,
                onDiscard: { leave() }))
            .overlay { if isCheckingServerCopy { ServerCopyCheckCover() } }
            .alert("Empty Body", isPresented: $showEmptyBodyPrompt) {
                Button("Send Anyway") { startSend() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("The message body is empty. Send anyway?")
            }
            .onAppear { performInitialAppear() }
            // ADR-IOS-030: Track ComposeView lifecycle so AgentToolRouter's FIFO queue
            // knows when the compose UI is busy. Counts every presentation path
            // (manual New, contact, reply, replyAll, forward, agent compose, agent draft).
            .onAppear { performLifecycleAppear() }
            .onDisappear { performDisappear() }
            .modifier(OnLeavingTheApp { await leaveSave.leave(files: attachmentCarryGate) { leaveWish } })
            .onChange(of: showingSuggestion) { old, new in logShowingSuggestionChange(old, new) }
            // The AI follows its email to a new row. The name's type is spelled out: the implicit
            // `.mailPointersMoved` can take a long chain past the type checker's limit (memory 163).
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name.mailPointersMoved)) { followAIReplyEmail($0) }
            .onChange(of: DebugModeManager.isLoggingEnabled() ? bodyBranchKey : "", initial: true) { _, key in logBodyBranch(key) }
            .onChange(of: selectedAccount) { old, new in
                currentSignature = new?.signature ?? ""
                fromChanged(from: old?.id, to: new?.id)
            }
            .onChange(of: photoPickerItems) { _, items in handlePhotoPickerItemsChange(items) }
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoPickerItems, matching: .any(of: [.images, .videos]))
            .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                handleFileImport(result)
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPickerView { image in addCameraPhoto(image) }
            }
            .dismissKeyboardOnTap()
        }
    }

    // MARK: - Lifecycle / onChange handlers
    //
    // COMPILE REPAIR (build gate): the bodies below were multi-statement closures
    // inline in `body`'s modifier chain. Under SE-0326 a multi-statement closure is
    // type-checked as PART OF its enclosing expression, so every statement here was
    // spending `body`'s single solver budget. Once this file grew, that budget ran
    // out and the compiler reported "unable to type-check this expression in
    // reasonable time" — landing on whichever statement happened to cross the line
    // (it migrated from `.onAppear` to `.onDisappear` as each was moved out). Calling
    // a method takes the statements out of that constraint system. Every body below
    // is its original text, verbatim and in order; no statement was added, removed,
    // reordered or altered, and each is still invoked from the same modifier.

    private func handleChatExpandedChange(_ expanded: Bool) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] chatExpanded -> \(expanded) instance=\(instanceToken) draftId=\(draftId)")
        }
        if expanded {
            bodyFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
    }

    private func handleAIWorkingChange(_ working: Bool) {
        if working {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                bodyBlink = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.3)) {
                bodyBlink = false
            }
        }
    }

    private func handleSavingDraftChange(_ saving: Bool) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] isSavingDraft -> \(saving) instance=\(instanceToken) draftId=\(draftId)")
        }
    }

    private func handleApplyingEditChange(_ applying: Bool) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] isApplyingEdit -> \(applying) instance=\(instanceToken) draftId=\(draftId) chatExpanded=\(chatExpanded) isSavingDraft=\(isSavingDraft)")
        }
        stuckFadeWatchTask?.cancel()
        stuckFadeWatchTask = nil
        guard applying else { return }
        stuckFadeWatchTask = Task { @MainActor in
            var elapsedSeconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                elapsedSeconds += 3
                guard isApplyingEdit else { return }
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ComposeView] ⚠ STUCK FADE: isApplyingEdit still true after \(elapsedSeconds)s — editor invisible; chatExpanded=\(chatExpanded) isSavingDraft=\(isSavingDraft) instance=\(instanceToken) draftId=\(draftId)")
                }
            }
        }
    }

    private func handlePhotoPickerItemsChange(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        // Before they load: the picker hands over its whole selection each time, so a pick made
        // meanwhile would bring these again (#2178).
        photoPickerItems = []
        addPickedPhotos(items, load: { item in
            (try await item.loadTransferable(type: Data.self), item.supportedContentTypes.first)
        })
    }

    /// ADR-IOS-030: Track ComposeView lifecycle so AgentToolRouter's FIFO queue
    /// knows when the compose UI is busy. Counts every presentation path
    /// (manual New, contact, reply, replyAll, forward, agent compose, agent draft).
    private func performLifecycleAppear() {
        AgentToolRouter.shared.composePresentationDidBegin()
        // Arm the deinit fallback with the compose-scope outcome
        // closure. Captured by value so it stays alive even if
        // `onAgentOutcome` is later nil'd by the view graph.
        let outcomeAtAppear = onAgentOutcome
        lifecycleTracker.armFallback {
            // Deinit runs on the thread that releases the tracker.
            // Dispatch to MainActor for router + closure access.
            Task { @MainActor in
                AgentToolRouter.shared.composePresentationDidEnd()
                outcomeAtAppear?(.cancelled)
            }
        }
    }

    /// Debug-gated: the suggestion bubble entering or leaving the card.
    /// Debug-gated diagnostics: every input of the body's bubble-or-editor branch, in one value.
    private var bodyBranchKey: String {
        "showing=\(showingSuggestion) suggestionLen=\(currentSuggestion?.count ?? -1) read=\(draftReadState) "
            + "hydrating=\(isHydratingPreparedDraft) checkingServer=\(isCheckingServerCopy) quoted=\(quotedHTML != nil)"
    }

    private func logBodyBranch(_ key: String) {
        if DebugModeManager.isLoggingEnabled() {
            let bubble = showingSuggestion && !(currentSuggestion ?? "").isEmpty
            let sinceAppear = debugAppearedAt.map { "\(($0.duration(to: .now) / .milliseconds(1)).rounded())" } ?? "beforeAppear"
            BackgroundSyncLogger.logDebug("[ComposeView] bodyBranch instance=\(instanceToken) branch=\(bubble ? "bubble" : "editor") msSinceAppear=\(sinceAppear) key=\(key)")
        }
    }

    private func logShowingSuggestionChange(_ old: Bool, _ new: Bool) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] showingSuggestion \(old)->\(new) instance=\(instanceToken) suggestionLen=\(currentSuggestion?.count ?? -1)")
        }
    }

    private func logSuggestionBubble(_ event: String) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] suggestion bubble \(event) instance=\(instanceToken) showing=\(showingSuggestion)")
        }
    }

    private func performDisappear() {
        Self.cardClosed(recompute: recomputeTask)
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] onDisappear instance=\(instanceToken) draftId=\(draftId)")
        }
        // PORT — this compose closed; it is no longer marked open (refcounted, so
        // another registration of the same id stays protected; a reply or
        // forward whose per-email row the Outbox holds has a key of its own,
        // `ComposeDraftKey.resolve`). A
        // missed `.onDisappear` over-RETAINS, which is the safe direction, and
        // self-heals at launch when the registry starts empty.
        if leaveSave.isDecided {
            endOpenMark()
        } else {
            // Taken away, not closed by the user: marked open until its words are saved (#2326). An attachment's
            // preview over compose ends up here too: the words are saved then as well, because covered and gone
            // can't be told apart reliably here. The mark stays under a preview, as compose comes back.
            keepUndecided {
                if lifecycleTracker.hasDisappeared, !AttachmentQuickLook.isShowing { endOpenMark() }
            }
        }
        // Normal teardown path: mark the tracker so its deinit
        // fallback is a no-op, then fire the hook directly
        // (synchronous — faster than the deinit path).
        lifecycleTracker.markDisappearedNormally()
        AgentToolRouter.shared.composePresentationDidEnd()
        reportClosedIfGone()
    }

    /// Tells the agent that asked for this card that it closed, once the card is gone and no Send, Save or Discard
    /// runs that may still end otherwise. A no-op after one of them told its end (`ComposeOutcomeState.tryResolve`
    /// takes the first word only). Each of the three calls this as it ends: in a card that is gone nobody can try
    /// again (#2335). A Save that waits for a file in a card that is gone is told only when it ends, at most a few
    /// seconds later (`settledAttachmentSnapshot`): until then neither "saved" nor "closed" is true.
    ///
    /// Under an attachment's preview SwiftUI reports the card as gone although it comes back, so this looks once no
    /// preview shows: a card that comes back has appeared again by then.
    private func reportClosedIfGone() {
        AttachmentQuickLook.whenNoneShows {
            guard lifecycleTracker.hasDisappeared, !isSending, !isSavingDraft, !isDiscarding else { return }
            onAgentOutcome?(.cancelled)
        }
    }

    private func endOpenMark() {
        guard leaveSave.isMarkedOpen else { return }
        leaveSave.isMarkedOpen = false
        DraftSessionRegistry.shared.unregister(draftId)
    }

    /// Saves an email whose compose is gone and which the user has not decided about (`ComposeLeaveSave.close`).
    private func keepUndecided(_ saved: @escaping () -> Void = {}) {
        leaveSave.close(
            draftId, cursor: admissionCursor, files: attachmentCarryGate, wish: { leaveWish }, saved: saved)
    }

    /// A Save or Send that ended without keeping the email, in a compose taken away meanwhile: nobody sees what it
    /// said, so the email is saved as if it had been taken away now.
    private func keepIfGone() {
        if lifecycleTracker.hasDisappeared, !leaveSave.isDecided { keepUndecided() }
    }

    /// What closing the card does to its Recompute still waiting: it is cancelled, so it stores
    /// nothing (`recomputedReply` checks before its write) and the closed card shows nothing.
    /// Internal for testability.
    static func cardClosed(recompute: Task<Void, Never>?) {
        recompute?.cancel()
    }

    /// COMPILE REPAIR (build gate): this is the FIRST `.onAppear` closure body,
    /// moved out of `body` verbatim. Under SE-0326 a multi-statement closure is
    /// type-checked as part of its enclosing expression, so these statements were
    /// spending `body`'s solver budget; once this file grew, the budget ran out and
    /// the compiler reported "unable to type-check this expression in reasonable
    /// time" on whichever statement happened to cross the line. Calling a method
    /// takes the statements out of that constraint system. Behaviour is unchanged:
    /// same statements, same order, still on `.onAppear`, still on the MainActor.
    private func performInitialAppear() {
        // Use prefillDraftId if provided (reopening an existing draft).
        if let prefillDraftId {
            draftId = prefillDraftId
        } else if let reply = replyTo, !loadedDraft {
            // The per-email key for reply/forward (new compose keeps UUID). Uses
            // stableId (rfc822MessageId for IMAP, messageId for Gmail/Exchange) so the
            // draft key survives IMAP folder moves. It is provisional: the load asks
            // whether an Outbox row holds that row, or whether the row there replies to
            // another email (#1602), and if so moves this compose to a key of its own,
            // or to the key of a draft saved before the email moved (#1569)
            // (`resolveDraftKeyBeforeLoad`). Once the load has started,
            // a repeated appear keeps the key it has.
            draftId = Draft.draftKey(replyTo: ComposeDraftKey.parentKey(of: reply), isForward: isForward, newId: nil)
        }
        // PORT — mark this compose OPEN so background maintenance (the
        // clean-up of chat turns without a draft) never deletes its
        // authored chat turns while it is on screen. Refcounted; balanced by
        // the `.onDisappear` unregister. Registered AFTER `draftId` is set
        // above. `draftId` is reassigned in one other place only, the key
        // move in `resolveDraftKeyBeforeLoad`, which registers the new id and
        // unregisters the old one in the same main-actor step, so the registry
        // always names the id this compose binds. A repeated appear finds the mark still there.
        admissionCursor.goneSince = nil
        if !leaveSave.isMarkedOpen {
            leaveSave.isMarkedOpen = true
            DraftSessionRegistry.shared.register(draftId)
        }
        if DebugModeManager.isLoggingEnabled() {
            debugAppearedAt = ContinuousClock.now
            BackgroundSyncLogger.logDebug("[ComposeView] onAppear instance=\(instanceToken) draftId=\(draftId)")
        }
        contactSearch.requestAccess()
        Task { await loadDraftOrPrepopulate() }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.7).delay(0.15)) {
            pillAppeared = true
        }
    }

    // MARK: - Signature

    private var sigBelowQuote: Bool {
        resolvedAccount?.signatureBelowQuote ?? false
    }

    private var signatureView: some View {
        Text("-- \n" + currentSignature)
            .font(.body)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
    }

    // MARK: - Suggestion Bubble

    private func suggestionBubble(text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header label
            HStack(spacing: 4) {
                Image(systemName: "wand.and.sparkles")
                    .font(.caption2)
                    .foregroundStyle(Theme.accent)
                Text("AI Suggestion")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.textSecondary)
            }

            // Same opacity formula as the body editor — pulse + apply-edit fade.
            Text(text)
                .font(.body)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .opacity(isApplyingEdit ? 0 : (bodyBlink ? 0.35 : 1))

            // Recompute (reply mode only) + Dismiss / Use Suggestion (bottom-right)
            HStack(spacing: 12) {
                if replyTo != nil && !isForward {
                    Button {
                        recomputeReply()
                    } label: {
                        if isRecomputing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.trianglehead.2.counterclockwise")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isRecomputing)
                    .accessibilityLabel("Recompute")
                    .accessibilityIdentifier("composeRecompute")
                }

                Spacer()

                Button {
                    guard TutorialCoordinator.shared.admits(.other) else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        showingSuggestion = false
                    }
                } label: {
                    Text("Dismiss")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)

                Button {
                    // Guided tutorial: after the edit step, not before it.
                    guard TutorialCoordinator.shared.admits(
                        .useSuggestion, accountId: replyTo?.accountId, messageId: replyTo?.messageId) else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        acceptVisibleSuggestionIfOffered()
                    }
                } label: {
                    Text("Use Suggestion")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            if isTutorialPracticeReply && TutorialCoordinator.shared.replyEdited
                                && TutorialCoordinator.shared.sendAsIsTapped {
                                TutorialPulseRing(shape: RoundedRectangle(cornerRadius: 8), lineWidth: 2, outset: 3)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Theme.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Theme.accent.opacity(0.2), lineWidth: 1)
        )
        .reportConcern(contentType: .suggestedReply, content: text)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    /// The card's From changed: a suggestion written for the account it sent from before is no
    /// longer shown (`ComposeDraftGuards.suggestionAfterFromChange`, #1902).
    private func fromChanged(from old: String?, to new: String?) {
        guard shownSuggestion != nil,
              ComposeDraftGuards.suggestionAfterFromChange(shownSuggestion, from: old, to: new) == nil else { return }
        BackgroundSyncLogger.logDebug("[ComposeView] From changed: the suggestion written for the previous account is dropped")
        shownSuggestion = nil
        showingSuggestion = false
    }

    // MARK: - Recompute reply

    /// Admitted through the compose agent fence, as an inline edit is: one of the two runs at a
    /// time, so the last gesture admitted lands last and neither replaces the other's newer value.
    /// In a reply only to the people chosen (`onlyToChosen`) the new reply is written for the
    /// card's people and stored nowhere (`recomputedReplyForChosen`).
    private func recomputeReply() {
        // Signed out, nothing is asked: the chat panel opens, whose bar says to sign in.
        guard !ChatPillState.shared.aiService.isSignedOut else {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) { chatExpanded = true }
            return
        }
        guard let reply = aiReplyEmail, let account = resolvedAccount, agentSendFence.beginAgent() else { return }
        isRecomputing = true

        let fence = agentSendFence
        recomputeTask = Task {
            defer { fence.finishAgent() }
            let recomputed: ReplyResult?
            if onlyToChosen {
                // The card's people and From account as the recompute starts, with the email's body
                // through the one identity-checked read; nil (another email at its address) asks nothing.
                if let context = await composeEditContextForRequest() {
                    recomputed = await Self.recomputedReplyForChosen(
                        context: context, composeEdit: EmailReplyTool.chatComposeEdit)
                } else {
                    recomputed = nil
                }
            } else {
                recomputed = await Self.recomputedReply(
                    for: reply, account: account,
                    kbText: PromptStore.shared.kbText(),
                    compositionPrompt: PromptStore.shared.compositionMarkdown(),
                    aiService: ChatPillState.shared.aiService, dbPool: dbPool)
            }
            if let result = recomputed {
                // The card closed meanwhile.
                guard !Task.isCancelled else { return }
                shownSuggestion = result
                writtenEmail = result
            }
            guard !Task.isCancelled else { return }
            isRecomputing = false
        }
    }

    // MARK: - Agent Toast

    private func showAgentToast(_ text: String) {
        agentToastDismiss?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            agentToast = text
        }
        agentToastDismiss = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            dismissAgentToast()
        }
    }

    private func dismissAgentToast() {
        agentToastDismiss?.cancel()
        agentToastDismiss = nil
        withAnimation(.easeOut(duration: 0.25)) {
            agentToast = nil
        }
    }

    // MARK: - Inline Edit

    /// The email this compose's AI work answers (the inline editor, Recompute and the stores of their
    /// answers): `sendReplyTarget`'s, the one its Send threads against, so the AI and the Send never
    /// work on two different emails. A saved draft's row wins: the email it resolved to at open
    /// (`Draft.resolveReplyQuote`), also when compose reopens it with no caller email (Undo Send).
    /// Without a row, the email compose was opened for. Nil: a new message, or a draft whose email no
    /// longer resolves (`.blocked`: its Send is blocked and every AI request is refused).
    ///
    /// The email's row as it is now: a re-key posted while the card is open (a provider move's
    /// finish, the sync's UID repair after a renumbering) moves the AI with the email to its new row
    /// (`aiReplyEmailRekeys`), as every other holder of a shown email follows it. The Send follows only
    /// the re-keys a send's link follows (`ComposeDraftGuards.sendOriginal`); this is the same email.
    /// Each read and write still checks the row it names is that email (`AIWriteTarget.stillHolds`), so an email that took the old
    /// number is never read or written.
    private var aiReplyEmail: MessageHeader? {
        guard case .send(let email?) = sendReplyTarget else { return nil }
        return ComposeDraftGuards.following(email, rekeys: aiReplyEmailRekeys)
    }

    /// The email this compose was opened to reply to or forward, as its draft and its send store it:
    /// at its row now, when a send's link follows the move (`ComposeDraftGuards.sendOriginal`).
    private var draftOriginal: MessageHeader? {
        replyTo.map { ComposeDraftGuards.sendOriginal($0, rekeys: aiReplyEmailRekeys) }
    }

    /// A posted pointer move (`.mailPointersMoved`) that re-keys the AI email's row is kept, so
    /// `aiReplyEmail`, and the Send's original (`draftOriginal`), follow it. Moves of other rows are
    /// ignored.
    private func followAIReplyEmail(_ notification: Notification) {
        guard let moves = MailPointerMoves.posted(in: notification), let email = aiReplyEmail,
              let record = moves.row(movedFrom: email.id) else { return }
        aiReplyEmailRekeys.append(record)
    }

    /// The compose edit context for the DynamicIslandChat inline editor, with `relatedBodyText` as
    /// the email's body. Built at render without a read (it tells the pill it edits a draft, and
    /// from which sender); a request's own context comes from `composeEditContextForRequest`.
    private func buildComposeEditContext(related: MessageHeader?, relatedBodyText bodyText: String?) -> ComposeEditContext {
        ComposeEditContext.make(
            recipients: recipients, account: resolvedAccount,
            mode: ComposeDraftGuards.editorMode(related: related, isForward: isForward), related: related,
            relatedBodyText: bodyText, compositionPrompt: PromptStore.shared.compositionMarkdown(),
            kbText: PromptStore.shared.kbText())
    }

    /// A compose edit request's context, read after the request is admitted: the email replied to
    /// or forwarded (`aiReplyEmail`, taken once, at its row as it is now) with its body, through the
    /// one identity-checked read (`ComposeEditContext.relatedBodyText`); that same email is the one
    /// the context names. Nil refuses the request: the draft's email no longer resolves, another
    /// email is seated at its address, or the read failed, so no other email's body is ever sent
    /// with this draft.
    ///
    /// Everything else the context names (recipients, From account, mode and the composition and
    /// knowledge-base settings) is taken as the request starts, before the read can suspend
    /// (`ComposeEditContext.requestContext`): a change made during the read reaches the next request.
    private func composeEditContextForRequest() async -> ComposeEditContext? {
        guard case .send = sendReplyTarget else {
            BackgroundSyncLogger.logDebug("[ComposeView] compose edit refused: the draft's email no longer resolves")
            return nil
        }
        let reply = aiReplyEmail
        let context = await ComposeEditContext.requestContext(
            recipients: recipients, account: resolvedAccount,
            mode: ComposeDraftGuards.editorMode(related: reply, isForward: isForward), related: reply,
            compositionPrompt: PromptStore.shared.compositionMarkdown(), kbText: PromptStore.shared.kbText()
        ) { reply in
            try? await ComposeEditContext.loadPage(of: reply, ToolContext.loadBody)
            return try? await dbPool.read { db in try ComposeEditContext.relatedBodyText(of: reply, db: db) }
        }
        if context == nil, let reply {
            BackgroundSyncLogger.logDebug("[ComposeView] compose edit refused: the row is no longer \(reply.messageId)")
        }
        return context
    }

    /// Apply an inline edit result, or a resend's or rewind's restore, as one operation awaited by
    /// its caller under the compose agent fence it holds: the draft (subject, body or shown
    /// suggestion, recipients) changes at once, then the suggestion's write is awaited, so the next
    /// request admitted reads this state and an edit's result never compares against a value the
    /// restore was about to replace. The fade is presentation only: the new text is hidden at once
    /// and dissolves in, and nothing in it changes the draft.
    /// Recipient deltas (to/cc/bcc) are `nil` when the edit's `add_*`/`remove_*` lists for that
    /// field are empty (keep current). Non-nil deltas are applied as: removes → adds (deduped).
    /// A delta whose `clearsField` is true wipes the field before adding.
    private func applyInlineEdit(
        subject newSubject: String?,
        body newBody: String?,
        toDelta: RecipientDelta?,
        ccDelta: RecipientDelta?,
        bccDelta: RecipientDelta?,
        textMessage: String?,
        changeCommand: String?,
        stored: PrivacyEncodedText?
    ) async {
        func desc(_ d: RecipientDelta?) -> String {
            guard let d else { return "nil" }
            return "+\(d.adds.recipients.count)/-\(d.removes.count)\(d.clearsField ? "*" : "")"
        }
        BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: subjectLen=\((newSubject?.count).map(String.init) ?? "nil") bodyLen=\(newBody?.count ?? 0) to=\(desc(toDelta)) cc=\(desc(ccDelta)) bcc=\(desc(bccDelta))")
        // Hidden at once: the new text never shows before its dissolve.
        isApplyingEdit = true
        let before = recipients
        setRecipients(recipients.applying(to: toDelta, cc: ccDelta, bcc: bccDelta))
        let after = recipients
        // An edit of the suggestion is stored over the suggestion it edited: the one shown when it
        // started. The stored AI Suggestion is the Reply All draft (the chat's ghost). Only an edit
        // of a reply whose envelope is still that one replaces it; an edit for another audience or
        // subject stays in this card and its draft. Compose has no source message, and forward
        // would write to the email being forwarded.
        let previous = shownSuggestion
        let edit = Self.suggestionEdit(
            body: newBody, textMessage: textMessage, changeCommand: changeCommand,
            showingSuggestion: showingSuggestion, isForward: isForward, onlyToChosen: onlyToChosen, replyTo: aiReplyEmail,
            recipients: recipients.pendingCommitted, subject: newSubject ?? subject,
            accountId: selectedAccount?.id, accounts: navigationStore.accounts)
        if let s = newSubject {
            BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: updating subject (len=\(s.count))")
            subject = s
        }
        if let b = newBody {
            if showingSuggestion {
                BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: updating suggestion (len=\(b.count))")
                shownSuggestion = edit.edited
            } else {
                BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: updating body (len=\(b.count))")
                messageBody = b
            }
            // The edit wrote this body, with the text version it returned (none: summarized at Send).
            writtenEmail = edit.edited
        }
        // Under the compose agent fence, so Send cannot run before the draft names them.
        if after != before {
            let added = await AddedRecipients.find(
                in: after, since: .draft(before), words: ownWords.messages, contacts: UserContacts.load)
            addedRecipients = AddedRecipients.adding(added.named, to: addedRecipients, in: recipients)
        }
        if let value = edit.edited, let reply = edit.target, let (storedValue, values) = Self.storedEdit(value, answer: stored) {
            await Self.writeCachedReplyToDB(storedValue, values: values, replacing: previous, replyTo: reply, db: dbPool)
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: mutation applied instance=\(instanceToken) draftId=\(draftId)")
        }
        // The new text dissolves in (presentation only).
        withAnimation(.easeOut(duration: 0.4)) {
            isApplyingEdit = false
        }
        BackgroundSyncLogger.logDebug("[ComposeView] applyInlineEdit: done, isApplyingEdit=false")
    }

    /// What a card's inline edit makes of its result: the edited suggestion, whole (body, text
    /// message and change command, as the edit returned them), and the email whose stored AI
    /// Suggestion it replaces (`suggestionEditTarget`), nil when the edit stays in the card.
    /// `applyInlineEdit` shows `edited` and stores it over the suggestion shown before; internal
    /// for testability.
    struct SuggestionEdit {
        let edited: ReplyResult?
        let target: MessageHeader?
    }

    /// `onlyToChosen`: the card replies only to the people chosen in the chat's reply field. Its
    /// words were written for them, never as the email's Reply All suggestion, so no edit of them
    /// is stored as that suggestion for the card's whole life, even after its recipients are put
    /// back to everyone and its shown value equals the stored one (ADR-IOS-114 decision 11).
    static func suggestionEdit(
        body newBody: String?, textMessage: String?, changeCommand: String?,
        showingSuggestion: Bool, isForward: Bool, onlyToChosen: Bool, replyTo: MessageHeader?,
        recipients: ComposeDraftGuards.Recipients, subject: String, accountId: String?, accounts: [Account]
    ) -> SuggestionEdit {
        let edited = newBody.map { ReplyResult(body: $0, textMessage: textMessage, changeCommand: changeCommand) }
        guard edited != nil else { return SuggestionEdit(edited: nil, target: nil) }
        guard !onlyToChosen else { return SuggestionEdit(edited: edited, target: nil) }
        let target = suggestionEditTarget(
            showingSuggestion: showingSuggestion, isForward: isForward, replyTo: replyTo,
            recipients: recipients, subject: subject, accountId: accountId, accounts: accounts)
        return SuggestionEdit(edited: edited, target: target)
    }

    /// The AI Suggestion an edit stores: `shown` in its stored form, each hidden value its token, with the entries
    /// for them, read from the edit's stored answer. An edit whose request hid nothing (no `answer`) stores as shown. Nil
    /// when the stored answer is not the edit JSON: nothing is stored.
    static func storedEdit(_ shown: ReplyResult, answer: PrivacyEncodedText?) -> (ReplyResult, PrivacyValues)? {
        guard let answer else { return (shown, .empty) }
        guard let parsed = AIService.parseInlineEditResponse(answer.text), let body = parsed.body else {
            BackgroundSyncLogger.logDebug("[ComposeView] storedEdit: stored answer is not the edit JSON (\(answer.text.count) chars), not stored")
            return nil
        }
        return (ReplyResult(body: body, textMessage: parsed.textMessage, changeCommand: parsed.changeCommand), answer.values)
    }

    /// The suggestion a caller hands the card, as the card shows it and later compares its edit
    /// against (`shownSuggestion`): the stored value when given whole, else a bare body (the
    /// agent's own draft, never stored). Nil when neither is given.
    static func givenSuggestion(_ suggestion: ReplyResult?, suggestedBody: String?) -> ReplyResult? {
        if let suggestion, !suggestion.body.isEmpty { return suggestion }
        if let suggestedBody, !suggestedBody.isEmpty { return ReplyResult(body: suggestedBody, textMessage: nil) }
        return nil
    }

    /// The email whose AI Suggestion a card's edit replaces, or nil when the edit stays in the card:
    /// only an edit of the shown suggestion in a reply (not a forward) whose draft is still the AI
    /// Suggestion's envelope for that email (`ChatReplyCompose.suggestionEnvelope`, the one builder):
    /// same sender (`accountId`, nil: the email's own), subject and audience. Internal for testability.
    static func suggestionEditTarget(
        showingSuggestion: Bool, isForward: Bool, replyTo: MessageHeader?,
        recipients: ComposeDraftGuards.Recipients, subject: String, accountId: String?, accounts: [Account]
    ) -> MessageHeader? {
        guard showingSuggestion, let reply = replyTo, !isForward else { return nil }
        let envelope = ChatReplyCompose.suggestionEnvelope(for: reply, accounts: accounts)
        let holds = envelope.holds(
            recipients: recipients, subject: subject, accountId: accountId ?? reply.accountId, of: reply)
        return holds ? reply : nil
    }

    /// Stores `value` as the AI Suggestion of `reply`, the email compose opened for, only over
    /// `expected` (`AccountManager.storeSuggestion`, the one writer). Internal for testability.
    ///
    /// `reply`'s id is an address, not an identity: a UIDVALIDITY reset can purge the email while
    /// compose is open and a resync can seat a different one at the same address. The value is
    /// stored only while the row at that address is still the email compose opened for
    /// (`AIWriteTarget` captured from `reply`, one transaction); on any doubt nothing is written.
    /// `expected` is the suggestion the writer started from (the card's shown suggestion, the
    /// field's, a recompute's read): a newer one stored meanwhile wins, even one that changed only
    /// the text or command. Production goes through the prioritized writer (`PrioritizedDatabase`).
    @discardableResult
    static func writeCachedReplyToDB(
        _ value: ReplyResult, values: PrivacyValues, replacing expected: ReplyResult?, replyTo reply: MessageHeader,
        db: PrioritizedDatabase
    ) async -> AIWriteOutcome {
        await storeSuggestion(value, values: values, replacing: expected, replyTo: reply) { body in try await db.write(body) }
    }

    /// The same write into a plain writer, for tests' own databases.
    @discardableResult
    static func writeCachedReplyToDB(
        _ value: ReplyResult, values: PrivacyValues, replacing expected: ReplyResult?, replyTo reply: MessageHeader,
        db: any DatabaseWriter
    ) async -> AIWriteOutcome {
        await storeSuggestion(value, values: values, replacing: expected, replyTo: reply) { body in try await db.write(body) }
    }

    private static func storeSuggestion(
        _ value: ReplyResult, values: PrivacyValues, replacing expected: ReplyResult?, replyTo reply: MessageHeader,
        write: (@escaping @Sendable (Database) throws -> AIWriteOutcome) async throws -> AIWriteOutcome
    ) async -> AIWriteOutcome {
        let outcome = (try? await write { db in
            guard let target = try AIWriteTarget.capture(message: reply, db: db) else { return .dropped }
            return try AccountManager.storeSuggestion(value, values: values, replacing: expected, target: target, db: db)
        }) ?? .dropped
        // An open chat shows the row's AI Suggestion: it reloads the row, as after the AI's own writes.
        if outcome == .written { await postMessageDataDidChange(reply.id) }
        return outcome
    }

    /// Tells open views the row at `id` changed, on the main actor as the AI queue's writers do.
    private static func postMessageDataDidChange(_ id: MessageHeader.ID) async {
        await MainActor.run { NotificationCenter.default.post(name: .messageDataDidChange, object: id) }
    }

    /// What `recomputeReply` does, without the view: ask for a new reply to `reply` and store
    /// it with its text message and change command. Returns the reply for the suggestion, or nil
    /// when there is none or the card closed meanwhile. A reply whose store was refused is still
    /// returned, so the card shows the user's Recompute (#1719). Internal for testability.
    ///
    /// The email's identity is checked with the read, before the AI is asked: a row now holding
    /// another email is never sent. A recompute from another sender than the email's own account
    /// stays in this card: the stored suggestion is the email's own account's Reply All draft. Such a card
    /// shows a bubble only for a suggestion written for its own sender (the chat field's reply under a From
    /// pick, an agent's `email_reply` with a request), never the stored one (#1902).
    nonisolated static func recomputedReply(
        for reply: MessageHeader, account: Account, kbText: PrivacyEncodedText, compositionPrompt: PrivacyEncodedText,
        aiService: AIService, dbPool: PrioritizedDatabase
    ) async -> ReplyResult? {
        // The email's body, and the suggestion this recompute replaces, read together as it starts.
        let read = try? await dbPool.read { db -> (MessageBody?, ReplyResult?)? in
            guard try AIWriteTarget.stillHolds(reply, db: db) else { return nil }
            return (try MessageBody.fetchOne(db, key: reply.id), try MessageHeader.fetchOne(db, key: reply.id)?.suggestionAsShown)
        }
        guard let read = read.flatMap({ $0 }) else {
            BackgroundSyncLogger.logDebug("[Compose] Recompute skipped: the row is no longer \(reply.messageId)")
            return nil
        }
        let body = read.0
        let bodyText: String
        if let html = body?.htmlContent, !html.isEmpty {
            // Strip embedded .eml sections so the reply context is only the
            // primary message body, not forwarded-as-attachment emails.
            bodyText = EmailFilter.htmlToPlainText(EmailFilter.stripEmbeddedEmlSections(html))
        } else if let ftsBody = try? await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: reply.id)),
                  !ftsBody.isEmpty,
                  // The FTS body whole, as the reply job reads it, only while the row is still this email.
                  (try? await dbPool.read({ db in try AIWriteTarget.stillHolds(reply, db: db) })) == true {
            bodyText = ftsBody
        } else {
            bodyText = reply.snippet
        }

        do {
            let answered = try await aiService.processReply(
                messageId: reply.messageId,
                rfc822MessageId: reply.rfc822MessageId,
                accountEmail: account.emailAddress,
                subject: reply.subject,
                from: reply.from,
                fromAddress: reply.fromAddress,
                to: reply.to,
                cc: reply.cc,
                date: reply.date,
                bodyText: bodyText,
                htmlContent: body?.htmlContent,
                userName: account.displayName,
                kbText: kbText,
                compositionPrompt: compositionPrompt,
                // A peer's stored reply is the one written for the email's account, not for another
                // sender: another sender's card asks the model for its own (ios#1670).
                askPeer: account.id == reply.accountId
            )
            // Shown restored; stored as answered, each hidden value its token, with its entries.
            if let answered, !answered.shown.body.isEmpty {
                let result = answered.shown
                // The row at `reply.id` can hold a different email by now (a UIDVALIDITY
                // reset reuses the address), so the result is stored only while that row
                // is still the email being replied to, and only over the suggestion this
                // recompute started from: a newer one (a later recompute that finished first)
                // wins. A recompute its card cancelled stores and shows nothing. A refused store
                // still shows the answer in this card, as an answer for another sender does: the
                // user asked for it (#1719); it is simply not kept for the chat or a reopen.
                guard account.id == reply.accountId else { return result }
                var outcome = AIWriteOutcome.dropped
                if !Task.isCancelled {
                    outcome = await writeCachedReplyToDB(
                        answered.stored, values: answered.values, replacing: read.1, replyTo: reply, db: dbPool)
                }
                BackgroundSyncLogger.logDebug("[Compose] Recomputed reply for \(reply.messageId), stored: \(outcome == .written)")
                return Task.isCancelled ? nil : result
            }
            BackgroundSyncLogger.logDebug("[Compose] Recompute returned nil/empty for \(reply.messageId)")
        } catch {
            BackgroundSyncLogger.logDebug("[Compose] Recompute reply failed: \(error)")
        }
        return nil
    }

    /// What `recomputeReply` does in a reply only to the people chosen in the chat's Reply to
    /// (`onlyToChosen`): a new reply written as the agent's reply tool writes one asked for with
    /// no request (`EmailReplyTool`): the compose edit with an empty draft and an empty request, in
    /// `context`, the card's (its people, its From account, the email's body). It is never stored:
    /// the email's AI Suggestion is the one written for its whole Reply All audience. Nil when
    /// none was written. Internal for testability.
    nonisolated static func recomputedReplyForChosen(
        context: ComposeEditContext, composeEdit: EmailReplyTool.ComposeEdit
    ) async -> ReplyResult? {
        do {
            let result = try await composeEdit(context, "", "", "")
            if let body = result.body, !body.isEmpty {
                return ReplyResult(body: body, textMessage: result.textMessage, changeCommand: result.changeCommand)
            }
            BackgroundSyncLogger.logDebug("[Compose] Recompute for the people chosen returned no body")
        } catch {
            BackgroundSyncLogger.logDebug("[Compose] Recompute for the people chosen failed: \(error)")
        }
        return nil
    }

    // MARK: - From picker

    /// The shared From picker (`AccountFromPicker`), labelled with the address as compose shows it.
    private var fromPickerButton: some View {
        AccountFromPicker(accounts: navigationStore.accounts, selection: $selectedAccount) {
            HStack {
                Text(selectedAccount?.emailAddress ?? (asksForFrom ? "Choose an account" : ""))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Draft Load / Resume

    private enum DraftKeyResolution {
        /// `draftId` is final: the per-email key, or a key of its own when an Outbox
        /// row holds the per-email row or the row there replies to another email (#1602).
        case resolved
        /// The compose closed while the Outbox was being read: nothing was moved.
        case closedBeforeResolution
        /// The Outbox or the saved row could not be read. Fail closed, never guess.
        case readFailed
    }

    /// #1684: a reply or forward opened without an explicit draft never binds a draft
    /// row an Outbox row holds (`ComposeDraftKey.resolve`). The per-email key was set
    /// and registered on appear; when the Outbox holds that row, or the row saved there
    /// replies to another email (#1602), this compose moves to a key of its own; when the
    /// draft was saved before the email moved (#1569), it moves to that draft's key,
    /// registering the new id and unregistering the old one in the same main-actor step.
    private func resolveDraftKeyBeforeLoad(reply: MessageHeader) async -> DraftKeyResolution {
        let forward = isForward
        let resolved: String
        do {
            resolved = try await AppDatabase.dbPool.read { db in
                try ComposeDraftKey.resolve(reply: reply, isForward: forward, db: db)
            }
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ComposeView] draft key: Outbox or draft read failed, not binding: \(error)")
            }
            // A compose that closed meanwhile resets like the success path below, so a
            // later appear of the same view reads again instead of keeping the error.
            return lifecycleTracker.hasDisappeared ? .closedBeforeResolution : .readFailed
        }
        // `performDisappear` gives back the mark of a compose that is gone; moving now
        // would leave the new id registered.
        guard !lifecycleTracker.hasDisappeared else { return .closedBeforeResolution }
        if resolved != draftId {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ComposeView] draft key: not the per-email key (held, another email's, or saved before a move)")
            }
            DraftSessionRegistry.shared.register(resolved)
            DraftSessionRegistry.shared.unregister(draftId)
            draftId = resolved
        }
        return .resolved
    }

    /// Load existing draft from GRDB if available, otherwise fall back to normal prepopulate.
    /// For reply/forward: if a draft exists, restore its subject/body (skip AI suggestion).
    private func loadDraftOrPrepopulate() async {
        guard !loadedDraft else { return }
        loadedDraft = true
        if prefillDraftId == nil, let reply = replyTo {
            switch await resolveDraftKeyBeforeLoad(reply: reply) {
            case .resolved:
                break
            case .closedBeforeResolution:
                // Nothing was registered or read for this compose. A same-identity
                // appear runs the whole load again; until then the gate stays on.
                loadedDraft = false
                return
            case .readFailed:
                // The gate stays on: the key was never confirmed, so nothing may be
                // typed under it. Close dismisses without writing.
                draftReadState = .error
                problem = .init(.opening, "This draft did not finish loading. Close and reopen it to try again.")
                return
            }
        }
        // Every exit below has bound the row or failed closed (`draftReadState`).
        defer { isHydratingPreparedDraft = false }
        defer { isLoadingSavedDraft = false }

        // A card opened with a pick has a draft key of its own (`Draft.separateReplyKey`), so no row
        // can be there: nothing is read, and no failed read can lose the pick (#1240).
        if attachmentPick != nil {
            prepopulate()
            addAttachmentPick()
            return
        }

        // Try loading persisted draft
        await ComposeLeaveSave.closed(draftId)
        BackgroundSyncLogger.logDebug("[ComposeView] loadDraftOrPrepopulate: draftId=\(draftId) prefillDraftId=\(prefillDraftId ?? "nil")")
        let draftKey = draftId
        // #217 (ADR-IOS-091): every open of a saved draft, from any screen, first
        // reloads a Gmail or Outlook row with no unsent edits from its server copy.
        // A prepared open (#309) already did, before this compose was shown.
        let openCheck: ExternalDraftAdoption.OpenCheck
        if preparedDraft?.id == draftKey {
            openCheck = .open
        } else {
            openCheck = await ExternalDraftAdoption.refreshBeforeOpen(
                draftId: draftKey,
                openHere: 1,
                willReadServer: { isCheckingServerCopy = true })
            isCheckingServerCopy = false
        }
        // The server copy holds an attachment TabMail cannot carry (#241): editing
        // the local row would let its save overwrite the server's version.
        switch openCheck {
        case .open, .goneFromServer:
            // Gone from the server: its row went too, so the read below finds none and Reply starts empty.
            break
        case .unsupportedAttachment:
            draftReadState = .error
            problem = .init(.opening, DraftReadConfig.unsupportedAttachmentMessage)
            return
        case .replacedElsewhere:
            draftReadState = .error
            problem = .init(.opening, "This draft changed while it was opening. Close and reopen it to try again.")
            return
        }
        let readResult: Result<Draft?, Error>
        do {
            readResult = .success(try await AppDatabase.dbPool.read { db in
                try Draft.fetchOne(db, key: draftKey)
            })
        } catch {
            readResult = .failure(error)
        }
        // The files are read here, before the row counts as loaded (#1219). Meanwhile the compose is
        // locked as for a prepared draft, also for an open that leaves the fields editable: what was
        // typed now would be replaced by the draft.
        var savedFiles: Result<[DraftAttachment], any Error> = .success([])
        if let row = try? readResult.get(), row.attachmentsDirName != nil {
            isHydratingPreparedDraft = true
            savedFiles = await DraftAttachmentStorage.attachments(of: row)
        }
        draftReadState = ComposeDraftGuards.readState(readResult)
        if DebugModeManager.isLoggingEnabled() {
            let row = try? readResult.get()
            BackgroundSyncLogger.logDebug("[ComposeView] draft read instance=\(instanceToken) draftId=\(draftId) state=\(draftReadState) bodyLen=\(row?.body.count ?? -1) suggestedBodyLen=\(suggestedBody?.count ?? -1)")
        }
        guard case .success(let loaded) = readResult else {
            draftReadState = .error
            problem = .init(.opening, "This draft did not finish loading. Close and reopen it to try again.")
            return
        }
        if let draft = loaded {
            if let retainedDraftAuthority {
                guard retainedDraftAuthority.draftId == draftId,
                      retainedDraftAuthority.matches(draft) else {
                    draftReadState = .error
                    problem = .init(.opening, "This draft changed while it was opening. Close and reopen it to try again.")
                    return
                }
                // The retained row is the authority on the reply/forward MODE too, and
                // `UndoReopenCompose.composeView(for:)` reads that row to supply the
                // `isForward` argument. A THROWN read there silently supplies `false`,
                // which is exactly how an undone-and-resent forward came to be recorded
                // as a reply — the compose still QUOTES from `draft.isForward` while
                // `send()` captures this VIEW property. So a disagreement here is "we
                // could not read the mode", never a fact about it: fail closed and let
                // one reopen re-run both reads, rather than send under a mode the row
                // contradicts. Scoped to this path deliberately — a row whose
                // `isForward` was already flipped by the superseded bug must still open
                // normally everywhere else.
                // Same for Reply All (#915): the retained row's `isReplyAll` is the
                // mode the resend is recorded under.
                guard draft.isForward == isForward, draft.isReplyAll == isReplyAll else {
                    draftReadState = .error
                    problem = .init(.opening, "This draft did not finish loading. Close and reopen it to try again.")
                    return
                }
            }
            if let openAuthority {
                guard openAuthority.draftId == draftId,
                      let runtimeKind = await AccountManager.shared.draftRuntimeIdentityKind(
                          accountId: openAuthority.accountId),
                      openAuthority.matches(draft, runtimeKind: runtimeKind) else {
                    draftReadState = .error
                    problem = .init(.opening, "This draft changed while it was opening. Close and reopen it to try again.")
                    return
                }
            }
            // PORT — v2final `loadDraftOrPrepopulate`'s persisted-draft account bind
            // (`ServerDraftOpen.mayBindPersistedDraft`, commits `a8eb813b5` /
            // `69a9bae88`). The presenter and this inner view are SEPARATE SwiftUI
            // handoffs, so the binding is repeated here against the row this view
            // actually read. `resolvedAccount` is deliberately NOT authority here:
            // it derives from the mutable From picker, the reply parent's account,
            // or a caller snapshot, and the two `resolvedAccount ??
            // navigationStore.accounts.first` assignments this branch used to make
            // could land on an ARBITRARY account — which for a persisted draft means
            // composing, saving and SENDING from an address that does not own the
            // row. An unresolvable owner FAILS CLOSED: the row is left completely
            // untouched and the user retries by reopening.
            let persistedDraftAccount = account?.id == draft.accountId
                ? account
                : navigationStore.accounts.first(where: { $0.id == draft.accountId })
            guard ComposeDraftGuards.mayBindPersistedDraft(
                draftAccountId: draft.accountId,
                resolvedAccountId: persistedDraftAccount?.id
            ), let persistedDraftAccount else {
                draftReadState = .error
                problem = .init(.opening, "This draft's account couldn't be verified. Close and reopen it to try again.")
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ComposeView] ⚠ Persisted-draft account bind FAILED for draftId=\(draftId) accountId=\(draft.accountId.prefix(20)) — failing closed, binding nothing")
                }
                return
            }
            selectedAccount = persistedDraftAccount
            currentSignature = persistedDraftAccount.signature ?? ""
            let observed = draft.instanceEpoch.flatMap { $0.isEmpty ? nil : $0 }
            let epoch = observed ?? UUID().uuidString
            admissionCursor = ComposeGenerationCursor(
                newEpoch: epoch, initialExpectedPredecessor: observed)
            BackgroundSyncLogger.logDebug("[ComposeView] Found draft: subjectLen=\(draft.subject.count) editHistoryLen=\((draft.editHistoryJSON?.count).map(String.init) ?? "nil")")
            // Restore draft state
            subject = draft.subject
            messageBody = draft.body
            // A saved list may hold text that names no address (kept so nothing
            // typed is lost); each returns as a rejected entry (ADR-IOS-092).
            setRecipients(recipients.filling(
                to: RecipientEntry(draft.toArray), cc: RecipientEntry(draft.ccArray), bcc: RecipientEntry(draft.bccArray)))
            // The attachments read above (saveDraftAndDismiss writes them via
            // DraftAttachmentStorage.saveAttachments; reopen restores them so
            // user sees what was saved). B1: the loader FAILS CLOSED — if a
            // referenced attachment is unreadable/missing (or the dir is gone) it
            // THROWS rather than returning a silent subset. On failure we DO NOT
            // open compose with a partial set: enter the blocking state that
            // disables Send + save-to-server until the user resolves it (discard,
            // or reopen to retry the load). A nil dirName is the only clean
            // attachment-less case and returns [] without throwing.
            switch savedFiles {
            case .success(let files):
                attachments = files
            case .failure(let error):
                attachmentLoadFailed = true
                problem = .init(.attachments, "Some attachments couldn't be loaded, so this draft can't be sent or saved to the server. Close and reopen the draft to retry, or discard it.")
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ComposeView] ⚠ Draft attachment load FAILED for draftId=\(draftId) — blocking Send/save-to-server: \(error)")
                }
            }

            // For reply/forward: set up quoted text and attribution (but NOT AI suggestion).
            //
            // T5.8: resolve the reply header AND fetch its quoted body in ONE DB
            // snapshot through the GUARDED resolver, keyed on the draft's own stored
            // reply-target ADDRESS (`replyToProviderMessageId` + `replyToUidValidity`,
            // v80) and the RFC baseline encoded in the draft KEY. The superseded code
            // did three unsafe things at once: it preferred the pre-captured `replyTo`
            // param (which may be STALE — the reference's own call sites say "do NOT
            // trust" it), it accepted the `replyToId` PK hit UNCONDITIONALLY, and it
            // then read the body in a SECOND, independent `dbPool.read` that a
            // concurrent purge-and-resync could interleave with. Any of the three can
            // quote a different correspondent's mail into the user's outgoing reply.
            // Hoisted into locals so the `@Sendable` read closure captures plain
            // values instead of `self`.
            let quoteDraftKey = draftId
            let quoteReplyToId = draft.replyToId
            let quoteIsForward = draft.isForward
            let quoteExpectedProviderMessageId = draft.replyToProviderMessageId
            let quoteExpectedUidValidity = draft.replyToUidValidity
            let readQuote: @Sendable (Database) throws -> Draft.ReplyQuote? = { db in
                try Draft.resolveReplyQuote(
                    draftKey: quoteDraftKey, replyToId: quoteReplyToId,
                    isForward: quoteIsForward,
                    expectedProviderMessageId: quoteExpectedProviderMessageId,
                    expectedUidValidity: quoteExpectedUidValidity,
                    db: db)
            }
            let quoteResult: Result<Draft.ReplyQuote?, Error>
            do {
                quoteResult = .success(try await AppDatabase.dbPool.read(readQuote))
            } catch {
                quoteResult = .failure(error)
            }
            // This read now GATES the send (see the row claim just below), so a `try?`
            // here is the never-drop clause-2 conflation: a THROWN read — a GRDB
            // suspension on a foreground boundary, `SQLITE_BUSY` behind a contended
            // writer — and a genuine identity REFUSAL arrive as the same nil, and the
            // user is told "the message this draft replies to can no longer be
            // identified", an assertion about identity the database never made.
            // "We could not look" is not an answer: classify it with the SAME guard
            // the draft-row read three statements above uses, and take the SAME arm —
            // block every mutation, say the load did not finish, and let one reopen
            // re-run the read. The draft row is left completely untouched.
            guard ComposeDraftGuards.readState(quoteResult) != .error,
                  case .success(let quote) = quoteResult else {
                draftReadState = .error
                problem = .init(.opening, "This draft did not finish loading. Close and reopen it to try again.")
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ComposeView] ⚠ Reply-target read THREW for draftId=\(draftId) — retryable, NOT an identity refusal; blocking all mutation until reopen")
                }
                return
            }
            // D8: the From account is ALREADY bound above, to the exact owner of the
            // row this view read. The two `resolvedAccount ?? navigationStore
            // .accounts.first` assignments that stood here are deliberately gone —
            // for a persisted draft they could silently REBIND the compose to an
            // arbitrary account (the fallback fires whenever `account`, the picker
            // and the reply parent all fail to resolve), which is the exact
            // wrong-account send this item exists to prevent.
            // THE ROW IS THE AUTHORITY on this compose's reply/forward parent, for
            // the QUOTE (above) and — as of this change — for the SEND as well. The
            // resolver already ran; record its verdict so `send()` threads against
            // the SAME header the quote came from instead of the `replyTo`
            // parameter, which the Undo-Send reopen does not carry at all. A
            // CLAIMED-but-unresolved parent blocks Send; it blocks nothing else, so
            // the draft stays editable, savable and discardable.
            let rowClaim = ComposeDraftGuards.persistedReplyTargetClaim(
                rowClaimsTarget: draft.isReplyOrForward, resolved: quote?.header)
            persistedReplyTargetClaim = rowClaim
            if rowClaim == .unresolved {
                problem = .init(.unsendable, Self.unresolvedReplyTargetMessage)
            }
            // #217: a draft adopted from another mail app already carries that
            // app's own quote in its body; adding ours would quote twice. The
            // parent still threads the send (`persistedReplyTargetClaim` above).
            if let quote, !ExternalDraftAdoption.isAdoptedKey(draftId) {
                let reply = quote.header
                let resolvedForward = replyTo != nil ? isForward : draft.isForward
                let dateStr = FixedDateFormat.localized(dateStyle: .medium, timeStyle: .short, timeZone: .current).string(from: reply.date)
                if resolvedForward {
                    quotedAttribution = "---------- Forwarded message ----------\nFrom: \(reply.from)\nDate: \(dateStr)\nSubject: \(reply.subject)"
                } else {
                    quotedAttribution = "On \(dateStr), \(reply.from) wrote:"
                }
                // ONLY an identity-confirmed body may populate the OUTBOUND quote. The
                // superseded `else if !reply.snippet.isEmpty` snippet fallback is
                // deliberately gone: a snippet is a cached preview of whatever row the
                // PK named, so it re-opens the exact hole the guard just closed.
                showOriginal(quote)
                // Its files were settled when the draft was written (IOS-COMPOSE-001): only the text is loaded.
                if quote.body == nil {
                    loadOriginal(reply, isForward: resolvedForward, carryingFiles: false, readQuote)
                }
            } else if quote == nil, draft.isReplyOrForward, DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ComposeView] ⚠ T5.8: reply target for draftId=\(draftId) could not be identity-confirmed — quote OMITTED and SEND BLOCKED (authored body untouched; save/discard unaffected)")
            }

            BackgroundSyncLogger.logDebug("[ComposeView] Loaded draft: id=\(draftId) subjectLen=\(subject.count)")
            snapshotInitialState()
            return
        }

        // No draft found — normal prepopulate
        if openAuthority != nil || retainedDraftAuthority != nil {
            draftReadState = .error
            problem = .init(.opening, "This draft changed while it was opening. Close and reopen it to try again.")
            return
        }
        BackgroundSyncLogger.logDebug("[ComposeView] No draft found for draftId=\(draftId), falling back to prepopulate")
        prepopulate()
    }

    /// Record the fields as loaded or prefilled, for Close to compare against
    /// (`ComposeDraftGuards.closeDecision`).
    private func snapshotInitialState() {
        loadedBaseline = currentBaseline()
    }

    private func currentBaseline() -> ComposeDraftGuards.Baseline {
        let (to, cc, bcc) = recipients.stored
        return ComposeDraftGuards.Baseline(
            subject: subject, body: messageBody, to: to, cc: cc, bcc: bcc,
            attachmentsFingerprint: attachmentsFingerprint(attachments), fromAccountId: selectedAccount?.id)
    }

    @discardableResult
    private func saveThroughGeneration(_ draft: Draft, forSend: Bool = false) async throws -> DraftStore.SaveResult {
        try await admissionCursor.admit { newEpoch, expectedPredecessor in
            try await DraftStore.shared.saveAsync(
                draft,
                epoch: newEpoch,
                expectedPredecessor: expectedPredecessor,
                forSend: forSend)
        }
    }

    /// Cheap summary used to detect attachment changes without comparing raw
    /// Data blobs. Two attachment lists are equal iff their fingerprints match.
    private func attachmentsFingerprint(_ list: [DraftAttachment]) -> [String] {
        list.map { "\($0.filename)|\($0.data.count)|\($0.mimeType)|\($0.isAlternative)" }
    }

    /// What leaving the app does with the email (#2290). Nothing while Save or Send has it, while it is
    /// still loading, and when the draft or its files could not be read. A Save that waits for files has
    /// written nothing yet, and may give up and ask (`settledAttachmentSnapshot`), so leaving saves then too.
    private var leaveWish: ComposeLeaveSave.Wish {
        guard !isSending, !isSavingDraft || attachmentCarryGate.outstanding > 0, !isLoadingSavedDraft,
              !isHydratingPreparedDraft, !attachmentLoadFailed else { return .nothing }
        let current = currentBaseline()
        switch ComposeLeaveSave.decision(
            current, loaded: loadedBaseline, loadedIsUnsaved: prefillTreatAsUnsavedChanges, readState: draftReadState) {
        case .promptSave:
            guard case .save(let account) = ComposeDraftGuards.saveAccount(resolved: resolvedAccount) else { return .nothing }
            return .keep(.init(
                draftId: draftId, cursor: admissionCursor, accountId: account.id, content: current,
                attachments: attachments, replyTo: draftOriginal, isForward: isForward, isReplyAll: isReplyAll))
        case .dismiss, .deleteThenDismiss:
            return draftReadState == .error ? .nothing : .takeBack
        case .promptDelete, .promptDiscardEdits:
            return .nothing
        }
    }

    // MARK: - Close / Discard

    /// PORT — v2final `ComposeView.commitPendingRecipientInput` (F3).
    ///
    /// Commit the addresses in any uncommitted recipient text (each field's input
    /// line), as `send()` does, so close / save also SEE them (`hasChanges`)
    /// and PERSIST them. An entry that names no address becomes a rejected entry
    /// and is persisted beside the addresses (`committedRecipients`), never as a
    /// recipient (ADR-IOS-092).
    private func commitPendingRecipientInput() {
        setRecipients(recipients.pendingCommitted)
    }

    /// Apply exactly the suggestion the UI is actively offering, using the same
    /// state transition for the bubble, Send prompt, and explicit Save. Dismissed
    /// suggestions deliberately remain cached but hidden and therefore cannot
    /// replace authored body text later.
    private func acceptVisibleSuggestionIfOffered() {
        let accepted = ComposeDraftGuards.acceptingVisibleSuggestion(.init(
            messageBody: messageBody,
            showingSuggestion: showingSuggestion,
            currentSuggestion: currentSuggestion))
        messageBody = accepted.messageBody
        showingSuggestion = accepted.showingSuggestion
    }

    /// PORT — v2final `ComposeView.closeCompose` + `applyCloseDecision`, routed
    /// through `ComposeDraftGuards.hasContent` / `.closeAction` instead of the
    /// inline emptiness test this forward-port carried.
    ///
    /// Handle close button: prompt Save/Discard/Cancel when there are actual
    /// changes. Draft is saved BEFORE dismiss (persist before acknowledge).
    private func closeCompose() async {
        await leaveSave.settled()
        // A durable disposition owns the compose across its suspensions. Do not
        // let Close race Save/Send, or dismiss while an agent edit is still
        // computing an authored replacement.
        guard !isSavingDraft else { return }
        guard !isSending else { return }
        // An Undo Send whose email did not get back to Drafts: no list shows it, so leaving before it
        // has loaded would lose it unasked. A tap on Close does nothing until then; a later one asks to save.
        if isLoadingSavedDraft, prefillTreatAsUnsavedChanges { return }
        // #309: the prepared draft is not bound yet and took no edits, so the
        // saved row is exactly what the user opened: leave it as it is.
        if isHydratingPreparedDraft {
            leave()
            return
        }
        guard agentSendFence.claimExclusiveDisposition() else {
            problem = .init(.closing, "Wait for the draft edit to finish before closing.")
            return
        }
        defer { agentSendFence.releaseExclusiveDisposition() }
        // F3: commit any pending in-progress recipient BEFORE the emptiness /
        // changes checks, so it is seen (hasChanges) and later persisted (save).
        commitPendingRecipientInput()
        // B1: an attachment-load failure leaves `attachments` EMPTY in memory, so a
        // draft whose only content WAS its attachments would read as empty and be
        // routed to a delete — destroying the very files we failed to read. The row
        // genuinely HAS attachments; we merely could not read them, so report
        // `hasAttachments: true` and let the unchanged-content branch dismiss with
        // the row intact.
        // Attachment preparation is also authored content even before it becomes
        // a realized chip. Do not let Close take the unchanged / empty dismissal
        // path while a selected forward, Photos, Files, or Camera attachment is
        // still being prepared. Prompting leaves the user an explicit choice:
        // Save waits at the attachment boundary, Discard drops the work, and
        // Cancel keeps the compose open without wedging Close on a slow provider.
        // A saved draft never holds the original's text, so nothing is lost by closing while that loads (#2334).
        let unsettled = attachmentCarryGate.loading.filter { draftReadState != .loaded || $0 != .original }
        let attachmentPreparationIsUnsettled = !unsettled.isEmpty || attachmentCarryGate.hasUnacknowledgedFailure
        let offeredSuggestion = ComposeDraftGuards.SuggestionState(
            messageBody: messageBody,
            showingSuggestion: showingSuggestion,
            currentSuggestion: currentSuggestion)
        let acceptedSuggestion = ComposeDraftGuards.acceptingVisibleSuggestion(offeredSuggestion)
        let hasVisibleSuggestion = acceptedSuggestion != offeredSuggestion
        let hasContent = ComposeDraftGuards.hasContent(
            subject: subject, body: acceptedSuggestion.messageBody,
            to: recipients.to.tokens + recipients.to.rejected, cc: recipients.cc.tokens + recipients.cc.rejected,
            bcc: recipients.bcc.tokens + recipients.bcc.rejected,
            toInput: recipients.to.input, ccInput: recipients.cc.input, bccInput: recipients.bcc.input,
            hasAttachments: !attachments.isEmpty || attachmentLoadFailed || attachmentPreparationIsUnsettled)
        switch ComposeDraftGuards.closeDecision(ComposeDraftGuards.CloseState(
            readState: draftReadState,
            loaded: loadedBaseline,
            current: currentBaseline(),
            loadedIsUnsaved: prefillTreatAsUnsavedChanges,
            hasContent: hasContent,
            hasUnsettledWork: attachmentPreparationIsUnsettled || hasVisibleSuggestion
        )) {
        case .promptSave:
            showDiscardPrompt = true
        case .promptDelete:
            // A LOADED existing draft cleared to nothing — confirm before delete.
            showClearedDraftDeletePrompt = true
        case .promptDiscardEdits:
            // S5: read-error AND unsaved authored edits. Ask before dropping
            // them — and offer NO Save, because a save here would overwrite a row
            // we failed to read.
            showErrorDiscardEditsPrompt = true
        case .deleteThenDismiss:
            // Brand-new / absent empty draft — safe to delete on close. R5: the
            // delete is CHECKED and `dismiss` runs only after it lands. `false`
            // (no row under this generation — the ordinary "opened New, typed
            // nothing, closed" case) is not a failure: there is nothing to lose,
            // so dismiss. Only a THROWN delete keeps the compose open.
            await ComposeDraftGuards.runCheckedLocalDeleteThenDismiss(
                delete: {
                    // First what leaving the app saved, whose files only it knows.
                    _ = await leaveSave.takeBack()
                    _ = try await DraftStore.shared.deleteAsync(
                        id: draftId, expectedInstanceEpoch: admissionCursor.newEpoch)
                },
                dismiss: { leave() },
                onDeleteFailure: { error in
                    problem = .init(.discarding, "The draft could not be deleted: \(error.localizedDescription)")
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[ComposeView] R5: deleteAsync failed on close for draftId=\(draftId): \(error)")
                    }
                })
        case .dismiss:
            // Nothing to persist, no changes, OR a read-error (every mutation
            // blocked) — dismiss, leaving any on-disk draft intact, but for what
            // leaving the app saved into it before the email was changed back.
            if let refusal = await leaveSave.takeBack() {
                problem = .init(.discarding, refusal)
            } else {
                leave()
            }
        }
    }

    /// PORT — v2final `ComposeView.deleteClearedDraftAndDismiss` (N2/F5).
    ///
    /// The confirmed-delete arm of the "cleared draft" prompt. Routed through the
    /// SAME safe path as an explicit Discard: a cleared LOADED draft may already
    /// have been pushed to the server, so the durable row must be read fail-closed
    /// and the remote server-draft cleanup queued. A local-only delete would let
    /// the server copy re-sync and REAPPEAR.
    private func deleteClearedDraftAndDismiss() async {
        await discardDraftAndDismiss(.wholeDraft)
    }

    private func saveDraftAndDismiss() async {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] saveDraftAndDismiss instance=\(instanceToken) draftId=\(draftId) bodyLen=\(messageBody.count)")
        }
        // B1: refuse to save-to-server while attachments failed to load. Saving
        // here would (a) queue a push of a partial set to the server draft and
        // (b) rewrite the on-disk attachments dir from the empty in-memory list
        // (the deleteAttachments+saveAttachments below), turning a recoverable
        // read failure into permanent loss. Keep compose open and surface the
        // block; the user can discard, or reopen to retry the load.
        guard !attachmentLoadFailed else {
            problem = .init(.saving, "Some attachments couldn't be loaded, so this draft can't be saved to the server. Reopen the draft to retry, or discard it.")
            return
        }
        guard draftReadState != .error else {
            problem = .init(.saving, "This draft did not finish loading. Close and reopen it before saving.")
            return
        }
        // S4: a save that cannot resolve an account is a BLOCKED save, not a
        // completed one. Surfacing and returning — rather than dismissing — is
        // exactly what `send()` two screens down already does, and what the two
        // guards immediately above do. Dismissing here destroyed the user's text
        // before a single byte of it had been written anywhere.
        let account: Account
        switch ComposeDraftGuards.saveAccount(resolved: resolvedAccount) {
        case .blocked:
            problem = .init(.saving, Self.noSaveAccountMessage)
            return
        case .save(let resolved):
            account = resolved
        }
        // Claim the compose and its shared agent/disposition fence BEFORE the first
        // attachment settlement suspension. Otherwise an agent edit or terminal
        // action can overtake this older Save snapshot.
        guard !isSavingDraft else { return }
        guard !isSending else { return }
        guard agentSendFence.claimExclusiveDisposition() else {
            problem = .init(.saving, "Wait for the draft edit or send to finish before saving.")
            return
        }
        defer { agentSendFence.releaseExclusiveDisposition() }
        // Tapping Save is an explicit adoption gesture. Apply the exact visible
        // suggestion after claiming the disposition fence and before the first
        // suspension, so an agent edit cannot overtake the persisted snapshot.
        acceptVisibleSuggestionIfOffered()
        withAnimation(.easeIn(duration: 0.15)) { isSavingDraft = true }
        defer {
            isSavingDraft = false
            keepIfGone()
            reportClosedIfGone()
        }
        // F3: commit any pending in-progress recipient so it is PERSISTED (not
        // dropped) by this save. Reached directly from the close prompt's "Save",
        // which does not go back through `closeCompose`.
        commitPendingRecipientInput()
        // IOS-COMPOSE-001: a close can race the unstructured carry tasks even
        // though the header replaces Send with a progress label. Wait before
        // capturing ANY field so this save is one coherent MainActor snapshot.
        // A carry failure publishes its dedicated alert and blocks this attempt;
        // after the user acknowledges it they may attach the file manually and
        // retry Save, or discard and restart the forward.
        guard let capAttachments = await settledAttachmentSnapshot(
            for: .explicitSave) else { return }
        await leaveSave.settled()
        let now = Date().timeIntervalSince1970
        // Capture MainActor-isolated properties before entering Sendable closure
        let capDraftId = draftId
        let (capTo, capCc, capBcc) = recipients.stored
        let capSubject = subject
        let capBody = messageBody
        let original = draftOriginal
        var rowBefore: Draft?

        // The write itself, in compose's order (fail-closed read, staging, the save
        // through this compose's generation, cleanup after commit), is
        // `ComposeDraftSave.run`, shared with the chat view's new email.
        let written = await ComposeDraftSave.run(
            draftId: capDraftId, accountId: account.id, attachments: capAttachments, now: now,
            fields: { row in
                rowBefore = row
                return ComposeDraftSave.Fields(
                    to: capTo, cc: capCc, bcc: capBcc,
                    subject: capSubject, body: capBody, replyTo: original,
                    isForward: isForward, isReplyAll: isReplyAll)
            },
            admit: { draft in try await saveThroughGeneration(draft) })
        let rowAccountId: String
        switch written {
        case .committed(let previousPushStatus, let accountId):
            rowAccountId = accountId
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ComposeView] Saved draft on cancel: id=\(draftId) prevStatus=\(previousPushStatus ?? "nil")")
            }
        case .readFailed:
            problem = .init(.saving, "Couldn't save this draft — the database was busy. Try again in a moment.")
            return
        case .noDraftsFolder:
            problem = .init(.saving, ComposeDraftGuards.noDraftsFolderMessage)
            return
        case .attachmentsNotStaged(let reason):
            problem = .init(.saving, "Failed to save attachments: \(reason)")
            return
        case .saveFailed(let reason):
            problem = .init(.saving, "Failed to save draft: \(reason)")
            return
        case .storageFull:
            problem = .init(.saving, ComposeDraftGuards.storageFullMessage)
            return
        case .superseded:
            problem = .init(.saving, "Failed to save draft: \(DraftStore.DraftEpochAdmissionError.staleOrReserved.localizedDescription)")
            return
        }
        // POST-COMMIT (outside the staging-cleanup catch). A throw here must NOT
        // reach any attachment-dir delete. Queue server push via PendingOperation
        // (crash-safe, retries on failure); queueDraftSave also refreshes the
        // Drafts-folder MessageHeader's snippet so the row preview reflects the body.
        //
        // CONSUME THE VERDICT — never dismiss on failure. `queueDraftSave` returns
        // `.queued` only when the durable producer admitted the save; any other result leaves the
        // authored text committed to `Draft` but unreachable (see
        // `ComposeDraftGuards.runCheckedDurableSaveThenDismiss` for why retained is
        // not reachable here). Same disposition as this function's three sibling
        // failure arms above, and as `send()`'s queueSend catch: clear the spinner,
        // surface the error, stay open so one ordinary gesture retries.
        //
        // Saved: a chat whose card this is goes on without what it handed the card, now kept in
        // this draft (`ChatNewThreadView`); the `.cancelled` that `.onDisappear` reports next is
        // then a no-op (`tryResolve`).
        await ComposeDraftGuards.runCheckedDurableSaveThenDismiss(
            save: {
                DraftSessionRegistry.shared.releaseUpload(draftId)
                return await AccountManager.shared.queueDraftSave(
                    draftId: draftId, accountId: rowAccountId)
            },
            dismiss: {
                onAgentOutcome?(.savedDraft)
                leave()
            },
            onAdmissionFailure: {
                leaveSave.savedInVain(over: rowBefore, savedAt: now)
                problem = .init(.saving, $0)
            })
    }

    private func discardDraftAndDismiss(_ scope: ComposeDraftGuards.DiscardScope) async {
        isDiscarding = true
        defer {
            isDiscarding = false
            reportClosedIfGone()
        }
        await leaveSave.settled()
        // From here on leaving saves nothing, or it would bring back what this takes away.
        leaveSave.isDecided = true
        switch await ComposeDraftDiscard.run(
            scope, draftId: draftId, epoch: admissionCursor.newEpoch,
            readState: draftReadState, isSavingDraft: isSavingDraft,
            isSending: isSending, agentSendFence: agentSendFence, putBack: leaveSave.takeBack) {
        case .ignored:
            leaveSave.isDecided = false
        case .refused(let message):
            problem = .init(.discarding, message)
            leaveSave.isDecided = false
        case .dismiss:
            // A chat whose card this is drops what it handed the card (`ChatNewThreadView`); the
            // `.cancelled` that `.onDisappear` reports next is then a no-op (`tryResolve`).
            onAgentOutcome?(.discarded)
            leave()
        }
    }

    /// Closes the compose once Close or its question has settled what happens to the email. A send does not come here.
    private func leave() {
        leaveSave.isDecided = true
        dismiss()
        if closeOpensAccount { AccountLine.tapped(in: accountLineTapsBelow) }
    }

    // MARK: - Prepopulate

    /// The AI Suggestion a reply card shows at open when the caller gave none (`prepopulate`'s
    /// `freshSuggestion`): the row's own, read only while the row is still the email replied to.
    /// When nothing proves it is (the row is gone, another email sits at its address after a
    /// UIDVALIDITY reset, or the email has nothing to prove it by), the suggestion the held header
    /// carries, which is the email's own as the caller captured it (#1718). Another email seated at
    /// its address never lends the card its suggestion. Internal for testability.
    nonisolated static func storedSuggestionAtOpen(for reply: MessageHeader, db: Database) throws -> ReplyResult? {
        guard try AIWriteTarget.stillHolds(reply, db: db) else { return reply.suggestionAsShown }
        // Shown decoded; the card passes it back as the `expected` of its stores.
        return try MessageHeader.fetchOne(db, key: reply.id)?.suggestionAsShown
    }

    private func prepopulate() {
        // Set initial From account
        if selectedAccount == nil {
            selectedAccount = ComposeDraftGuards.openingAccount(
                resolved: resolvedAccount, replyAccountId: replyTo?.accountId, accounts: navigationStore.accounts)
            if selectedAccount == nil, replyTo != nil {
                asksForFrom = true
                problem = .init(.account, Self.replyAccountGoneMessage)
            }
        }

        // Apply prefill overrides (from agent tools)
        setRecipients(recipients.filling(
            to: prefillTo.map { RecipientEntry($0) },
            cc: prefillCc.map { RecipientEntry($0) },
            bcc: prefillBcc.map { RecipientEntry($0) }))
        if let addedByAI {
            addedRecipients = addedByAI.added.named
            shownInFull = addedByAI.added.shownInFull
            ownWords.start(with: addedByAI.ownWords)
        }
        if let prefillSubject { subject = prefillSubject }
        if let prefillBody { messageBody = prefillBody }
        if let prefillAttachments, !prefillAttachments.isEmpty {
            attachments = prefillAttachments
        }

        if let reply = replyTo {
            if isForward {
                // Forward mode: empty To (unless prefilled), "Fwd:" subject, quoted body
                if prefillTo == nil { recipients.to.tokens = [] }
                if prefillSubject == nil {
                    subject = ThreadUtils.forwardSubject(for: reply.subject)
                }
            } else {
                // Reply mode: To = reply address, "Re:" subject
                if prefillTo == nil { setRecipients(recipients.filling(to: RecipientEntry.reply(to: reply))) }
                if prefillSubject == nil {
                    subject = ThreadUtils.replySubject(for: reply.subject)
                }
            }

            // Signature displayed separately below TextEditor
            currentSignature = resolvedAccount?.signature ?? ""

            // Quote shown separately below TextEditor
            let dateStr = FixedDateFormat.localized(dateStyle: .medium, timeStyle: .short, timeZone: .current).string(from: reply.date)
            if isForward {
                quotedAttribution = "---------- Forwarded message ----------\nFrom: \(reply.from)\nDate: \(dateStr)\nSubject: \(reply.subject)"
            } else {
                quotedAttribution = "On \(dateStr), \(reply.from) wrote:"
            }

            // T5.8: fetch the quote body (and any forward attachments) through the
            // GUARDED atomic resolver, NOT a direct PK body fetch on the MUTABLE
            // `reply.id`. On a fresh compose the in-hand `reply` IS the user's
            // intent, so it supplies the expected address; a re-key or
            // purge-and-resync that has since put a different physical message at
            // that PK is then a positive mismatch and the body is DROPPED.
            let (quoteDraftKey, quoteIsForward) = (draftId, isForward)
            let readQuote: @Sendable (Database) throws -> Draft.ReplyQuote? = { db in
                try Draft.resolveReplyQuote(
                    draftKey: quoteDraftKey, replyToId: reply.id, isForward: quoteIsForward,
                    expectedProviderMessageId: reply.messageId,
                    expectedUidValidity: reply.observedUidValidity,
                    db: db)
            }
            let quote: Draft.ReplyQuote? = try? dbPool.read(readQuote)
            // ONLY a positively identity-confirmed body may populate the OUTBOUND
            // quote. The superseded `else` branch rendered `reply.snippet` — a cached
            // preview of whatever row the PK named — which bypasses the guard, so it
            // is deliberately gone. No confirmed body ⇒ no quote (`quotedHTML` stays
            // nil ⇒ `buildSendBody` emits the plain authored body), and the screen says so.
            if let quote {
                showOriginal(quote)
                if quote.body == nil {
                    loadOriginal(quote.header, isForward: isForward, carryingFiles: isForward, readQuote)
                }
            } else {
                originalIsMissing = true
            }

            // Forward: carry original attachments over. Users expect Forward to include
            // the original attachments (not just .eml — PDFs, images, anything). An
            // inline image the body shows is not in `attachmentsJSON`; one it does not
            // show is listed there (#831), so a forward carries it as a file, as the
            // recipient of the original saw it.
            // FILTER OUT nested attachments (parentEmlSection != nil): those live
            // inside a `.eml` that we're ALSO carrying, so re-attaching them would
            // duplicate (recipient gets the PDF standalone AND inside the .eml).
            //
            // T5.8: the metadata AND the fetch target both come from the CONFIRMED
            // `quote`, never from the captured `reply` whose PK may now name an
            // impostor — attaching the old occupant's FILES to an outgoing forward is
            // the same leak as quoting its body, one step worse.
            if isForward, let quote { carryFiles(of: quote) }
        } else {
            // New message — signature displayed separately
            currentSignature = resolvedAccount?.signature ?? ""
        }

        // Unified suggestion-bubble setup. The caller's suggestion, else its suggestedBody (agent
        // paths) always wins. For reply mode, fall back to fresh cachedReply
        // from DB — protects against caller-side staleness when background AI,
        // P2P sync, or a prior in-place edit updated cachedReply after the
        // caller's snapshot was captured. A chat card reads nothing (`offersStoredSuggestion`).
        let suggestionToShow = ComposeDraftGuards.suggestionToShow(
            given: Self.givenSuggestion(suggestion, suggestedBody: suggestedBody), isReply: replyTo != nil && !isForward,
            onlyToChosen: onlyToChosen, sendingAccountId: selectedAccount?.id, replyAccountId: replyTo?.accountId,
            freshSuggestion: {
                guard offersStoredSuggestion, let reply = replyTo else { return nil }
                return try? dbPool.read { db -> ReplyResult? in try Self.storedSuggestionAtOpen(for: reply, db: db) }
            })
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] suggestion instance=\(instanceToken) draftId=\(draftId) suggestionLen=\(suggestionToShow?.body.count ?? -1)")
            BackgroundSyncLogger.logDebug("[ComposeView] prepopulate: suggestion \(suggestionToShow.map { "shown, \($0.body.count) chars" } ?? "none") (given \(suggestion != nil), body given \(suggestedBody != nil), reply \(replyTo != nil), forward \(isForward))")
        }
        if let suggested = suggestionToShow, !suggested.body.isEmpty {
            shownSuggestion = suggested
            writtenEmail = suggested
            withAnimation(.easeInOut(duration: 0.3)) {
                showingSuggestion = true
            }
        }

        snapshotInitialState()
    }

    /// Download and re-attach the original message's attachments. Runs asynchronously; chips
    /// appear in the attachment list as downloads complete.
    ///
    /// 🚨 **A FAILURE HERE IS REPORTED, NOT SWALLOWED.** This function used to log every failure
    /// and skip it, on the reasoning that the user could always attach files manually. That
    /// reasoning fails in exactly the case it matters: the user does not KNOW an attachment is
    /// missing, so "they can attach it manually" is not a recovery — it is a silent, permanent
    /// omission from an outbound message the user believes is complete. Nothing re-runs this
    /// function, so there is no later gesture that repairs it either. That makes it a dropped
    /// user intention, which is never acceptable.
    ///
    /// The trigger that exposed it: `AccountManager.fetchAttachment` now refuses while the source
    /// message's address is mid-move (`ProviderError.addressPendingMove`, see `BodyAddressGate`),
    /// which turned an occasional network flake into a deterministic refusal. But the defect was
    /// never specific to that cause — a dropped connection did the same thing — so every failure
    /// is surfaced, not just the address refusal. (Found by audit.)
    ///
    private func clearAttachmentPreparationFailures() {
        carryForwardFailures = []
        carryForwardBlockedByMove = false
        carryForwardCollected = []
        attachmentImportFailures = []
        attachmentImportCollected = []
        attachmentCarryGate.acknowledgeFailures()
    }

    private func recordAttachmentPreparationFailure(_ label: String) {
        attachmentImportCollected.append(label)
        attachmentCarryGate.recordSettledFailure()
    }

    /// Publish only after every overlapping forward/picker batch has settled, so
    /// the user sees one complete failure census and every attachment snapshot
    /// producer remains blocked until that census is acknowledged.
    private func publishAttachmentPreparationFailuresIfSettled() {
        // While the loading question is open the failures wait for its answer. SwiftUI held a second
        // alert back by itself when tried, but nothing documents that, and an alert asked for while
        // another is closing closes the whole card (#2125).
        guard attachmentCarryGate.outstanding == 0, loadingQuestion == nil else { return }
        if !carryForwardCollected.isEmpty {
            carryForwardFailures = carryForwardCollected
        }
        if !attachmentImportCollected.isEmpty {
            attachmentImportFailures = attachmentImportCollected
        }
    }

    /// One task per attachment, matching the concurrency this function has always had. An audit
    /// round corrected an earlier version of this repair that serialized the loop "because the
    /// fetches serialize in the account work queue anyway" — **that premise is false.**
    /// `ProviderWorkQueue` is bounded-concurrent, not serial (10 slots for Gmail, 10 for Outlook,
    /// 20 for IMAP/iCloud), and Gmail/Graph attachment fetches are independent HTTP requests with
    /// no further gate, so serializing made an N-attachment forward on those providers roughly N×
    /// slower instead of ~N/10. Only IMAP converges later, on the single reserved action
    /// connection. Concurrency restored.
    ///
    /// Failures are collected into `carryForwardCollected` and published to the alert-driving
    /// `carryForwardFailures` only when `attachmentCarryGate.outstanding` reaches zero — a real completion
    /// boundary. A second audit round killed the version that published on each failure: the
    /// address guard inside `AccountManager.fetchAttachment` awaits a `dbPool.read`, so the fetches
    /// interleave and the "they all fail in the same run loop turn" reasoning that version relied
    /// on was simply untrue. Concurrency and one complete, correctly-attributed alert are not in
    /// tension; they just need the counter.
    private func carryForwardAttachments(from reply: MessageHeader, attachments atts: [AttachmentInfo]) {
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeForward] Carrying over \(atts.count) attachment(s) from \(DebugModeManager.escapedForLogLine(reply.id))")
        }
        guard !atts.isEmpty else { return }
        let ids = attachmentCarryGate.begin(atts.map { .file($0.filename) })
        for (id, att) in zip(ids, atts) {
            Task { @MainActor in
                var succeeded = false
                do {
                    let data = try await AccountManager.shared.fetchAttachment(
                        for: reply, section: att.section, among: atts, encoding: att.encoding
                    )
                    // Left out meanwhile (`leaveOutLoadingAttachments`): it no longer joins.
                    guard self.attachmentCarryGate.isLoading(id) else { return }
                    let draftAtt = DraftAttachment(
                        filename: att.filename,
                        mimeType: att.contentType,
                        data: data
                    )
                    self.attachments.append(draftAtt)
                    succeeded = true
                    // `att.filename` is the raw, unchecked sender-authored MIME
                    // `filename` parameter — the same value
                    // `AttachmentFilename.isSafeFileComponent` judges before it
                    // may become a path component — and `print` is a
                    // line-oriented sink. See `DebugModeManager.escapedForLogLine`.
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[ComposeForward] Attached \(DebugModeManager.escapedForLogLine(att.filename)) (\(data.count) bytes)")
                    }
                } catch {
                    guard self.attachmentCarryGate.isLoading(id) else { return }
                    if DebugModeManager.isLoggingEnabled() {
                        BackgroundSyncLogger.logDebug("[ComposeForward] Failed to carry \(DebugModeManager.escapedForLogLine(att.filename)): \(DebugModeManager.escapedForLogLine(String(describing: error)))")
                    }
                    if case ProviderError.addressPendingMove = error {
                        self.carryForwardBlockedByMove = true
                    }
                    self.carryForwardCollected.append(att.filename)
                }
                self.attachmentCarryGate.complete(id, succeeded: succeeded)
                self.publishAttachmentPreparationFailuresIfSettled()
            }
        }
    }

    /// Puts the original's text below the user's words. Embedded .eml sections are stripped so a reply or forward
    /// quotes only the primary body: nested attached emails should not leak into the quote (the recipients' copies
    /// won't have our hide-CSS).
    private func showOriginal(_ quote: Draft.ReplyQuote) {
        guard let html = ComposeDraftGuards.outboundQuoteBody(
            confirmedBodyHTML: quote.bodyHTML, capturedSnippet: quote.header.snippet) else { return }
        quotedHTML = EmailFilter.stripEmbeddedEmlSections(html)
    }

    /// Carries the original's files over, without those inside an attached `.eml`, which goes along whole.
    private func carryFiles(of quote: Draft.ReplyQuote) {
        let topLevel = (quote.body?.attachments ?? []).filter { $0.parentEmlSection == nil }
        if !topLevel.isEmpty { carryForwardAttachments(from: quote.header, attachments: topLevel) }
    }

    /// The original's text isn't on the phone: it is loaded as opening that email loads it, while the user writes, and
    /// put below their words (#2334). Afterwards `readQuote` is asked again, so an email that moved or was replaced
    /// meanwhile is refused as it is when compose opens (IOS-DRAFT-009). When the text doesn't come, the screen says so.
    ///
    /// A forward's Send, Save and assistant wait for it as they wait for its files. Those are only known now, and are
    /// counted in before the original is counted out: Send is never free in between.
    private func loadOriginal(
        _ original: MessageHeader, isForward: Bool, carryingFiles: Bool,
        _ readQuote: @escaping @Sendable (Database) throws -> Draft.ReplyQuote?
    ) {
        let id = isForward ? attachmentCarryGate.begin([.original]).first : nil
        Task { @MainActor in
            do {
                try await AccountManager.shared.fetchBodyWithRetry(for: original)
            } catch {
                if DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[ComposeView] Original's text not loaded: \(DebugModeManager.escapedForLogLine(String(describing: error)))")
                }
            }
            let quote = try? await AppDatabase.dbPool.read(readQuote)
            defer {
                if let id {
                    attachmentCarryGate.complete(id, succeeded: true)
                    publishAttachmentPreparationFailuresIfSettled()
                }
            }
            // Left out meanwhile (`leaveOutLoadingAttachments`): it no longer joins.
            if let id, !attachmentCarryGate.isLoading(id) { return }
            // A load that ended well has stored a body, also for an email without text.
            guard let quote, quote.body != nil else {
                originalIsMissing = true
                return
            }
            showOriginal(quote)
            if carryingFiles, !leaveSave.isDecided { carryFiles(of: quote) }
        }
    }

    /// The single capture boundary shared by send and explicit save. The agent
    /// autosave calls the same gate through `DynamicIslandChat` before reading its
    /// binding to this attachment array. A Save waits only so long, then asks and
    /// ends (nil): the answer starts it again (#2125).
    private func settledAttachmentSnapshot(
        for producer: ComposeDraftGuards.AttachmentSnapshotProducer
    ) async -> [DraftAttachment]? {
        var decision = ComposeDraftGuards.attachmentSnapshotGate(
            producer: producer,
            outstandingCarryCount: attachmentCarryGate.outstanding,
            hasUnacknowledgedFailure: attachmentCarryGate.hasUnacknowledgedFailure)
        if decision == .wait {
            if producer == .explicitSave {
                guard await attachmentCarryGate.settles(within: ChatViewConfig.newEmailPhotoWaitSeconds) else {
                    loadingQuestion = .init(purpose: .save, loading: attachmentCarryGate.loading)
                    return nil
                }
            } else {
                await attachmentCarryGate.waitUntilSettled()
            }
            decision = ComposeDraftGuards.attachmentSnapshotGate(
                producer: producer,
                outstandingCarryCount: attachmentCarryGate.outstanding,
                hasUnacknowledgedFailure: attachmentCarryGate.hasUnacknowledgedFailure)
        }
        return decision == .ready ? attachments : nil
    }

    /// "Save without them" or "Remove them": what is still loading does not join the email. A Save
    /// goes on; a Send only gets its button back. An original the question named goes also when its text has landed since:
    /// otherwise the email would keep the text and lose its files, which the question didn't name.
    private func leaveOutLoadingAttachments(_ asked: ComposeLoadingQuestion) {
        loadingQuestion = nil
        if asked.loading.contains(.original) {
            quotedHTML = nil
            originalIsMissing = true
        }
        attachmentCarryGate.leaveOutLoading()
        if asked.purpose == .save { Task { await saveDraftAndDismiss() } }
    }

    /// Everything landed while the question was open: it closes and compose goes on as if it had
    /// not been asked. When something failed, it stays open, and the failure is reported once it has
    /// been answered (`publishAttachmentPreparationFailuresIfSettled`).
    private func closeLoadingQuestion() {
        guard let asked = loadingQuestion, !attachmentCarryGate.hasUnacknowledgedFailure else { return }
        loadingQuestion = nil
        guard asked.purpose == .save else { return }
        Task {
            // A Save can fail at once, and its alert over an alert that is still closing closes
            // the whole card, and the email with it.
            await ComposeLoadingQuestionAlert.waitUntilOffScreen()
            await saveDraftAndDismiss()
        }
    }

    // MARK: - Build send body

    private func buildSendBody() -> (body: String, isHTML: Bool) {
        // RFC 3676 §4.3: signature separator is "-- \r\n" (CRLF for wire, \n for local)
        let sigText = currentSignature.isEmpty ? "" : "\n\n-- \n\(currentSignature)"

        guard let attribution = quotedAttribution, let html = quotedHTML else {
            // No quote — plain text with signature
            return (messageBody + sigText, false)
        }

        func escapeHTML(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\n", with: "<br>")
        }

        let aboveSig = sigBelowQuote ? "" : sigText
        let belowSig = sigBelowQuote ? sigText : ""

        func signatureHTML(_ sig: String) -> String {
            guard !sig.isEmpty else { return "" }
            let escapedSig = escapeHTML(currentSignature)
            return "<div class=\"signature\">-- <br>\(escapedSig)</div>"
        }

        let userText = escapeHTML(messageBody)
        let escapedAttribution = escapeHTML(attribution)
        let aboveSigHTML = sigBelowQuote ? "" : signatureHTML(aboveSig)
        let belowSigHTML = sigBelowQuote ? signatureHTML(belowSig) : ""

        return ("""
        <div style="font-family: -apple-system, sans-serif; font-size: 16px; line-height: 1.5;">
        \(userText)
        </div>
        \(aboveSigHTML)
        <br>
        <div style="font-size: 13px; color: #888;">\(escapedAttribution)</div>
        <blockquote style="border-left: 3px solid #ccc; margin: 8px 0 0 0; padding: 0 0 0 12px;">
        \(html)
        </blockquote>
        \(belowSigHTML)
        """, true)
    }

    // MARK: - Camera, and what was picked before opening

    /// The camera's photo, as the card's Camera button adds it.
    private func addCameraPhoto(_ image: UIImage) {
        guard let attachment = DraftAttachmentImport.cameraAttachment(
            image, existingCount: attachments.count) else {
            recordAttachmentPreparationFailure(DraftAttachmentImport.cameraFailureLabel)
            publishAttachmentPreparationFailuresIfSettled()
            return
        }
        attachments.append(attachment)
    }

    /// What was picked before the card opened (`attachmentPick`), added as the card's own
    /// Photos, Camera or Files button adds it. Called once, after the fields' starting state was
    /// recorded, so Close asks before losing it.
    private func addAttachmentPick() {
        guard let attachmentPick else { return }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ComposeView] adding the pick made before opening instance=\(instanceToken) draftId=\(draftId)")
        }
        switch attachmentPick {
        case .photos(let providers): addPickedPhotos(providers, load: { try await DraftAttachmentImport.providedItem($0) })
        case .camera(let image): addCameraPhoto(image)
        case .files(let urls): handleFileImport(.success(urls))
        }
    }

    /// Photos and videos picked, with the card's own Photos button or with the chat's paperclip
    /// before it opened: all counted into the carry gate at once, so Send waits for them, then
    /// loaded one after another through the shared loader; each one settles the gate whether it
    /// loaded or not, and one that did not is reported. Each pick loads by itself, so a photo that
    /// never lands holds up no other pick.
    /// Items left out meanwhile (`leaveOutLoadingAttachments`) are neither added nor reported, and
    /// those not started yet are not loaded.
    private func addPickedPhotos<Item>(
        _ items: [Item],
        load: @escaping @MainActor (Item) async throws -> (data: Data?, type: UTType?)
    ) {
        guard !items.isEmpty else { return }
        let ids = attachmentCarryGate.begin(items.count)
        Task { @MainActor in
            var settledCount = 0
            await DraftAttachmentImport.loadPicked(
                items,
                load: { item in
                    guard attachmentCarryGate.isLoading(ids[settledCount]) else { throw CancellationError() }
                    return try await load(item)
                },
                existingCount: { attachments.count },
                add: { if attachmentCarryGate.isLoading(ids[settledCount]) { attachments.append($0) } },
                fail: { if attachmentCarryGate.isLoading(ids[settledCount]) { recordAttachmentPreparationFailure($0) } },
                settled: { succeeded in
                    attachmentCarryGate.complete(ids[settledCount], succeeded: succeeded)
                    settledCount += 1
                    publishAttachmentPreparationFailuresIfSettled()
                })
        }
    }

    // MARK: - File Import

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let imported = DraftAttachmentImport.importFiles(urls)
            attachments.append(contentsOf: imported.attachments)
            for label in imported.failures {
                recordAttachmentPreparationFailure(label)
            }
            publishAttachmentPreparationFailuresIfSettled()
        case .failure(let error):
            problem = .init(.files, "Failed to import files: \(error.localizedDescription)")
        }
    }

    // MARK: - Send

    private func trySend() {
        switch ComposeDraftGuards.sendTap(
            .init(messageBody: messageBody,
                  showingSuggestion: showingSuggestion,
                  currentSuggestion: currentSuggestion),
            // #309: before the empty-body prompt, which would otherwise answer first.
            isHydratingPreparedDraft: isHydratingPreparedDraft
        ) {
        case .ignore:
            return
        case .promptEmptyBody:
            showEmptyBodyPrompt = true
        case .sendAcceptingSuggestion:
            // Guided tutorial: after the scripted edit, the practice reply's first Send only shows
            // that Send sends the suggestion as it is. Nothing is sent and no undo window opens;
            // the card moves on to Use Suggestion.
            if isTutorialPracticeReply && TutorialCoordinator.shared.practiceSendIsNoOp {
                TutorialCoordinator.shared.practiceSendAsIsTapped()
                return
            }
            // Same gate as the card's Use Suggestion: the guided tutorial
            // unlocks it only after the scripted edit and that Send.
            guard TutorialCoordinator.shared.admits(
                .useSuggestion, accountId: replyTo?.accountId, messageId: replyTo?.messageId) else { return }
            acceptVisibleSuggestionIfOffered()
            startSend()
        case .sendAsTyped:
            startSend()
        }
    }

    /// Starts this compose's send, for every way the user sends it: Send, Send with the shown
    /// suggestion, and the Empty Body alert's Send Anyway. The chat view setting is read here, at
    /// the tap, before anything suspends (snapshot settings at operation start).
    private func startSend() {
        let chatViewActive = ChatViewConfig.isActive
        Task { await send(chatViewActive: chatViewActive) }
    }

    /// `chatViewActive` is the chat view setting read at the Send tap, before anything suspends
    /// (snapshot settings at operation start); with `openedOn`, given as this compose opened, it
    /// decides who offers this send's Undo.
    private func send(chatViewActive: Bool) async {
        // An explicit Save may be suspended while settling forwarded attachments.
        // Sending concurrently would race two durable dispositions of one compose.
        guard !isSavingDraft else { return }
        // Reentrancy / double-send guard. Once we commit to sending we flip
        // `isSending` (swaps the Send button for a spinner), so a second tap
        // cannot fire a second send during the now-SUSPENDING async persistence.
        // Before the async conversion, the synchronous writes blocked the main
        // thread, which implicitly prevented a second tap; suspending the main
        // actor reopens that window, so the guard is mandatory. The persistence
        // firewall (queueSend dedups on draftId) is the backstop. `isSending` is
        // reset on every early-return / error path below so the user can retry.
        guard !isSending else { return }
        // B1 defense-in-depth: the Send button is disabled while
        // `attachmentLoadFailed`, but guard the action too so no alternate path
        // (e.g. the empty-body prompt) can send a silent subset of attachments.
        guard !attachmentLoadFailed else {
            problem = .init(.sending, "Some attachments couldn't be loaded. Reopen the draft to retry, or discard it, before sending.")
            return
        }
        guard draftReadState != .error else {
            problem = .init(.sending, "This draft did not finish loading. Close and reopen it before sending.")
            return
        }
        // The reply/forward PARENT this send threads against. When a persisted
        // `Draft` row owns this compose, the row's GUARDED resolution is the target
        // and the `replyTo` parameter is not consulted; the parameter is authority
        // only for a fresh reply/forward with no row. Defense-in-depth twin of the
        // `.disabled` on Send, so no alternate path (the empty-body prompt) can
        // send a draft whose claimed parent resolved to nothing — that would ship
        // the reply UNTHREADED and queue a parent id the send's completion
        // (`deleteCompletedSendAtomic`) cannot verify.
        // Blocks the SEND only: save, close and discard are untouched.
        let sendTarget: MessageHeader?
        switch sendReplyTarget {
        case .blocked:
            problem = .init(.sending, Self.unresolvedReplyTargetMessage)
            return
        case .send(let header):
            sendTarget = header.map { ComposeDraftGuards.sendOriginal($0, rekeys: aiReplyEmailRekeys) }
        }
        guard let account = resolvedAccount else {
            problem = .init(.sending, "No account available to send from.")
            return
        }
        // Claim before attachment settlement, not after snapshot construction:
        // otherwise an agent edit or another terminal action can overtake the
        // suspended Send and leave its older snapshot to win later.
        guard agentSendFence.claimExclusiveDisposition() else {
            problem = .init(.sending, "Wait for the draft edit or other draft action to finish before sending.")
            return
        }
        var sendWasAdmitted = false
        isSending = true
        defer {
            if !sendWasAdmitted {
                isSending = false
                agentSendFence.releaseExclusiveDisposition()
                keepIfGone()
                reportClosedIfGone()
            }
        }
        // Defense-in-depth for every alternate send entry (including the empty-
        // body alert): do not capture an in-flight prefix. A failed carry blocks
        // this attempt until its alert is acknowledged and the user chooses how
        // to replace/retry the missing file.
        guard let settledAttachments = await settledAttachmentSnapshot(
            for: .send) else { return }
        await leaveSave.settled()

        // Commit the addresses in any pending input. An entry that names no
        // address is never sent: it stays a rejected entry and Send says so (ADR-IOS-092).
        commitPendingRecipientInput()
        let finalTo: [String], finalCc: [String], finalBcc: [String]
        switch recipients.sendRecipients {
        case .refused(let message):
            problem = .init(.sending, message)
            return
        case .send(let to, let cc, let bcc):
            (finalTo, finalCc, finalBcc) = (to, cc, bcc)
        }

        let (sendBody, isHTML) = buildSendBody()
        let isPracticeReply = isTutorialPracticeReply
        if isPracticeReply {
            // The template made from this reply uses the text as written.
            TutorialCoordinator.shared.practiceReplyAuthored(messageBody)
        }
        // Threading headers for reply / reply-all / forward. Single source of
        // truth (ThreadUtils) builds the In-Reply-To + full References chain and,
        // for Gmail, the conversation threadId (guarded by account + subject
        // match). Forward threads like reply per Gmail convention, but carries no
        // In-Reply-To (#1483). See ADR-IOS-043.
        let threadHeaders = ThreadUtils.outgoingThreadHeaders(
            replyTo: sendTarget,
            isForward: isForward,
            sendAccountId: account.id,
            sendSubject: subject,
            providerKind: account.provider
        )
        let outbound = DraftMessage(
            to: finalTo,
            cc: finalCc,
            bcc: finalBcc,
            subject: subject,
            body: sendBody,
            isHTML: isHTML,
            inReplyTo: threadHeaders.inReplyTo,
            references: threadHeaders.references,
            attachments: settledAttachments,
            threadId: threadHeaders.threadId
        )
        let original = draftOriginal
        let snapshot = AuthoredSendSnapshot(
            account: account,
            draftId: draftId,
            instanceEpoch: admissionCursor.newEpoch,
            to: finalTo,
            cc: finalCc,
            bcc: finalBcc,
            subject: subject,
            authoredBody: messageBody,
            attachments: settledAttachments,
            replyToHeaderId: original?.id,
            replyToProviderMessageId: original?.messageId,
            replyToUidValidity: original?.observedUidValidity,
            resolvedReplyTarget: sendTarget,
            isForward: isForward,
            isReplyAll: isReplyAll,
            isTutorialPracticeReply: isPracticeReply,
            sendHasBubbleUndo: PendingSendService.sendHasBubbleUndo(
                chatViewActive: chatViewActive, openedOn: openedOn,
                parent: isForward ? outbound.references.last : outbound.inReplyTo),
            outbound: outbound)
        // Read with the body above, in the same turn: the text version only of the body sent.
        let textVersion = ComposeDraftGuards.sentTextVersion(authoredBody: snapshot.authoredBody, written: writtenEmail)

        // Capture existing draft (server-side metadata preserved through save-before-send).
        // Async read so the main actor isn't blocked behind a busy writer. `draftId`
        // (MainActor-isolated) is captured into a local for the @Sendable closure.
        let sendReadResult: Result<Draft?, Error>
        do {
            sendReadResult = .success(try await AppDatabase.dbPool.read { db in
                try Draft.fetchOne(db, key: snapshot.draftId)
            })
        } catch {
            sendReadResult = .failure(error)
        }
        let sendReadState = ComposeDraftGuards.effectiveMutationState(
            initialLoad: draftReadState,
            perOp: ComposeDraftGuards.readState(sendReadResult))
        guard sendReadState != .error else {
            isSending = false
            problem = .init(.sending, "The draft could not be verified before sending.")
            return
        }
        let draftRecord: Draft?
        if case .success(let value) = sendReadResult {
            draftRecord = value
        } else {
            draftRecord = nil
        }

        // Save-before-send — uses the existing draft infra so Undo-Send can
        // reopen compose with the exact contents (subject, body, recipients,
        // attachments). Flow: user hits Send → save draft → queue send.
        // The local draft is deleted on send COMPLETION
        // (AccountManager.finalizeOutboxMessage), NOT at claim time —
        // transient SMTP failures leave the draft available for retry/edit.
        // PORT — v2final `send()`'s F0d COPY-ON-WRITE staging. The superseded form
        // wrote into `draftRecord?.attachmentsDirName ?? snapshot.draftId`: the LIVE
        // directory, so a save that then failed left the row pointing at files this
        // write had already overwritten, and the `?? snapshot.draftId` fallback used
        // a raw draftId as a path component — a `reply:<acct>:<Message-ID>` key or an
        // Exchange base64 id may contain `/`, which `appendingPathComponent` treats
        // as a SEPARATOR, nesting the "directory" outside its intended slot. The
        // staging name is now an opaque UUID (no separators; see
        // `DraftAttachmentStorage.newStagingDirName()`), written fresh, adopted only
        // by a committed save.
        //
        // The SEND itself never depends on this directory: the outbound attachment
        // bytes travel in `snapshot.outbound` and `AccountManagerOutbox
        // .persistQueuedSend` stages its OWN outbox copy. This staging exists solely
        // so an Undo-Send reopen finds the attachments on the retained Draft row.
        let previousDirName = draftRecord?.attachmentsDirName
        let stagingDirName: String?
        if snapshot.attachments.isEmpty {
            stagingDirName = nil
        } else {
            let staging = DraftAttachmentStorage.newStagingDirName()
            do {
                try DraftAttachmentStorage.saveAttachments(
                    snapshot.attachments, dirName: staging)
            } catch {
                // Nothing durable changed; the live dir is UNTOUCHED.
                DraftAttachmentStorage.deleteAttachments(dirName: staging)
                isSending = false
                problem = .init(.sending, "The draft could not be saved before sending: \(error.localizedDescription)")
                return
            }
            stagingDirName = staging
        }
        let nowEpoch = Date().timeIntervalSince1970
        do {
            var ownedDraft = Draft(
                id: snapshot.draftId,
                accountId: snapshot.account.id,
                toJSON: Draft.encodeStringArray(snapshot.to),
                ccJSON: Draft.encodeStringArray(snapshot.cc),
                bccJSON: Draft.encodeStringArray(snapshot.bcc),
                subject: snapshot.subject,
                body: snapshot.authoredBody,
                replyToId: snapshot.replyToHeaderId ?? draftRecord?.replyToId,
                isForward: snapshot.isForward,
                editHistoryJSON: draftRecord?.editHistoryJSON,
                createdAt: draftRecord?.createdAt ?? nowEpoch,
                updatedAt: nowEpoch
            )
            ownedDraft.isReplyAll = snapshot.isReplyAll
            // Preserve v24 server-sync fields if present.
            ownedDraft.serverDraftId = draftRecord?.serverDraftId
            ownedDraft.serverPushStatus = draftRecord?.serverPushStatus
            ownedDraft.rfc822MessageId = draftRecord?.rfc822MessageId
            // …and v72's epoch, which travels with `serverDraftId` and is meaningless
            // apart from it. Carrying the address forward while dropping the numbering
            // it belongs to would leave a UID nothing can trust, so every later delete
            // of this draft would REFUSE (`actionIdentityResolutionFailed`) and the
            // server copy would outlive the local one. (Corrected 2026-08-06: this used
            // to say such a delete was "silently demot[ed] to the Message-ID-search
            // arm" — v3 has no such arm; `IMAPProvider.deleteDraft` accepts only a
            // typed `.imap(folder, uidValidity, uid)` address, per ADR-IOS-068/D4.)
            ownedDraft.serverDraftUidValidity = draftRecord?.serverDraftUidValidity
            ownedDraft.serverDraftFolderPath = draftRecord?.serverDraftFolderPath
            ownedDraft.serverDraftMessageId = draftRecord?.serverDraftMessageId
            // T5.8 — the reply-target ADDRESS stamp must be taken from the SAME
            // source that supplied `replyToId` just above, branch for branch. An
            // independent `snapshot.x ?? draftRecord?.x` coalesce could pair the
            // snapshot's PK with the stored row's stamp (or the reverse), i.e. an
            // address describing a DIFFERENT message than the PK beside it — which
            // silently disarms the guard instead of tightening it.
            if snapshot.replyToHeaderId != nil {
                ownedDraft.replyToProviderMessageId = snapshot.replyToProviderMessageId
                ownedDraft.replyToUidValidity = snapshot.replyToUidValidity
            } else {
                ownedDraft.replyToProviderMessageId = draftRecord?.replyToProviderMessageId
                ownedDraft.replyToUidValidity = draftRecord?.replyToUidValidity
            }
            // N→0 leaves this nil and the superseded dir is destroyed post-commit.
            ownedDraft.attachmentsDirName = stagingDirName

            // Sent from another account than it was saved in, the draft moves there with this save. Its
            // upload waits as an AI edit's does, so none starts before the email is in the Outbox.
            if let draftRecord, draftRecord.accountId != snapshot.account.id {
                DraftSessionRegistry.shared.holdUploadWhileOpen(snapshot.draftId)
            }
            guard try await saveThroughGeneration(ownedDraft, forSend: true) == .applied else {
                throw DraftStore.DraftEpochAdmissionError.staleOrReserved
            }
            // Disposition-driven cleanup, AFTER the durable commit
            // (persist-before-destroy). `.applied` ⇒ the row now points at the
            // staging dir (or nil), so the SUPERSEDED dir is safe to destroy and can
            // never be the live one.
            if case .deleteSuperseded(let dir) = ComposeDraftGuards.attachmentDisposition(
                saveApplied: true, stagingDir: stagingDirName, previousDir: previousDirName) {
                DraftAttachmentStorage.deleteAttachments(dirName: dir)
            }
        } catch {
            // The save threw / was not adopted — nothing durable references our
            // staging dir. Destroy ONLY it; the live dir is UNTOUCHED.
            if case .deleteStaging(let dir) = ComposeDraftGuards.attachmentDisposition(
                saveApplied: false, stagingDir: stagingDirName, previousDir: previousDirName) {
                DraftAttachmentStorage.deleteAttachments(dirName: dir)
            }
            isSending = false
            problem = .init(.sending, "The draft could not be saved before sending: \(error.localizedDescription)")
            return
        }

        // The field's kept words go in the write that queues the email: whenever the app ends, exactly
        // one of the two is there (ADR-IOS-117 decision 3).
        var sentWordsKey: String?
        if let fieldWordsKey, await ChatFieldWords.shared.keepsSentWords(in: fieldWordsKey) { sentWordsKey = fieldWordsKey }

        let replacedCopy = ComposeDraftGuards.serverCopyReplacedBySend(draftRecord, sendingAccountId: snapshot.account.id)
        // Queue to outbox (persists to GRDB + disk, then drains async).
        // If persistence fails, show error — do NOT dismiss or the message is lost.
        let queued: (outboxId: String, holdUntil: Date?)
        do {
            queued = try await AccountManager.shared.queueSend(
                draft: snapshot.outbound,
                from: snapshot.account,
                // The RESOLVED parent, not the raw parameter: `persistQueuedSend`
                // uses this id to mark the parent isReplied/isForwarded and to
                // clear its Reply action tag, so it must name the message this send
                // actually threads against. On the Undo-Send reopen the parameter
                // is nil while the row's resolution is the real parent — that path
                // previously skipped the parent bookkeeping entirely.
                replyToHeaderId: snapshot.resolvedReplyTarget?.id,
                isForward: snapshot.isForward,
                isReplyAll: snapshot.isReplyAll,
                serverDraftId: replacedCopy?.serverDraftId,
                draftUidValidity: replacedCopy?.serverDraftUidValidity,
                draftServerFolderPath: replacedCopy?.serverDraftFolderPath,
                serverDraftGmailMessageId: {
                    guard replacedCopy != nil,
                          case .gmail(_, let containedMessageId)? = openAuthority?.address else {
                        return nil
                    }
                    return containedMessageId
                }(),
                draftId: snapshot.draftId,
                instanceEpoch: snapshot.instanceEpoch,
                // The tutorial's practice reply goes out at once (owner 2026-10-21).
                holdsForUndo: !snapshot.isTutorialPracticeReply,
                textVersion: textVersion,
                sentWordsKey: sentWordsKey
            )
        } catch {
            // Persistence failed — the message is NOT queued. Re-enable Send so the
            // user can retry (their last chance to preserve the message; never
            // dismiss on failure — Outbox Reliability Rule 1).
            isSending = false
            leaveSave.savedInVain(over: draftRecord, savedAt: nowEpoch)
            problem = .notQueued(error)
            // Not the card's outcome: it is still open, and what the user does next is
            // (Send again, Discard, Save or close). The refused write left its words kept.
            return
        }
        // Present the Gmail-style undo-send toast. Shown at RootView scope, so
        // it persists after this compose view dismisses.
        let toSummary = ComposeDraftGuards.undoSendSummary(to: snapshot.to, cc: snapshot.cc)
        // `holdUntil` travels with the id: it is anchored at persist START, so by
        // the time this line runs the whole persist latency has already elapsed
        // against it. Bounding the Undo affordance by anything else — including
        // `Date()` right here — is what let the button outlive the hold (#76).
        PendingSendService.shared.present(
            outboxId: queued.outboxId,
            draftId: snapshot.draftId,
            instanceEpoch: snapshot.instanceEpoch,
            toSummary: toSummary,
            holdUntil: queued.holdUntil,
            owner: snapshot.sendHasBubbleUndo ? .bubble : .toast
        )
        sendWasAdmitted = true

        // Report success to the agent tool (if any) before dismissing. Fires
        // at outbox-persistence granularity, not SMTP — this is the trade-off
        // for the durable, persist-latency-shortened Undo window.
        // `isSending` stays set, so `reportClosedIfGone` says nothing after it.
        onAgentOutcome?(.sent)

        leaveSave.isDecided = true
        dismiss()
    }

}

/// Runs `action` when the user leaves the app. A `ViewModifier` for the reason `DiscardUnsavedEditsAlert` gives.
private struct OnLeavingTheApp: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let action: () async -> Void

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase) { _, phase in
            if phase == .background { Task { await action() } }
        }
    }
}

// MARK: - Discard-unsaved-edits confirmation

/// S5. The draft row could not be READ, so no Save is offered — saving would
/// overwrite a row we never saw. But the compose holds unsaved authored edits,
/// so closing must ask before dropping them. Confirming dismisses and writes
/// NOTHING; Cancel keeps the compose open.
///
/// This lives in its own `ViewModifier` rather than inline in `ComposeView.body`
/// because the body's alert chain is already at the type-checker's budget:
/// adding one more inline `.alert` there fails to compile with "unable to
/// type-check this expression in reasonable time". A modifier's body is checked
/// independently, so the cost does not land on the chain.
private struct DiscardUnsavedEditsAlert: ViewModifier {
    @Binding var isPresented: Bool
    let onDiscard: () -> Void

    func body(content: Content) -> some View {
        content.alert("Discard Changes?", isPresented: $isPresented) {
            Button("Discard Changes", role: .destructive) { onDiscard() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This draft didn't finish loading, so your changes can't be saved to it. Closing now discards them.")
        }
    }
}

/// Covers the compose while a saved draft reloads its server copy.
private struct ServerCopyCheckCover: View {
    var body: some View {
        Color(.systemBackground)
            .ignoresSafeArea()
            .overlay { ProgressView("Loading draft...") }
    }
}

/// Tells the user that a forward could not carry some of the original's attachments.
///
/// Its own `ViewModifier` for the reason `DiscardUnsavedEditsAlert` above documents: the compose
/// body's alert chain is at the type-checker's budget.
///
/// 🚨 **Why this alert exists at all.** `carryForwardAttachments` used to log failures and skip
/// them. The user is then one tap away from sending a forward missing documents they believe are
/// attached, with nothing on screen saying so and no later gesture that re-runs the carry — a
/// silent, permanent dropped intention. The mid-move refusal made that deterministic; the defect
/// predated it. (Found by audit.)
private struct AttachmentPreparationFailureAlert: ViewModifier {
    let carryFailures: [String]
    let importFailures: [String]
    let blockedByMove: Bool
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        let presented = Binding(
            get: { !carryFailures.isEmpty || !importFailures.isEmpty },
            set: { if !$0 { onDismiss() } }
        )
        return content.alert(title, isPresented: presented) {
            Button("OK") { onDismiss() }
        } message: {
            Text(message)
        }
    }

    private var title: String {
        if importFailures.isEmpty { return "Attachments Not Carried Over" }
        if carryFailures.isEmpty { return "Attachments Not Added" }
        return "Attachments Incomplete"
    }

    /// The mid-move case gets different advice because it is transient — but the advice must name a
    /// gesture that actually completes, not merely a plausible one. It took two rounds to get here.
    ///
    /// Closing this draft does not rebuild the underlying `MessageDetailView`, so its
    /// `activeMessage` can still be the pre-move `(destination folder, SOURCE UID)` header
    /// (`BodyAddressGate`'s stale-open-view closure: `publishMoveFinish` never pushes the re-keyed row
    /// into a live view model). A fresh `ComposeView` does re-resolve through
    /// `Draft.resolveReplyToHeader`, so a repeat Forward is not useless: after the drain, Strategy 1
    /// misses on the deleted old key and Strategy 2 finds the re-keyed row by
    /// `(accountId, rfc822MessageId)` — which is why this usually works. It is not GUARANTEED,
    /// because Strategy 2 fails closed on a message with no Message-ID and on duplicate RFC matches,
    /// and a failed resolve produces a forward with no quote and no attachments at all. Reopening
    /// from the message list restores Strategy 1's direct primary-key hit, so it is the instruction
    /// worth giving. (This string promised a bare "forward the message again" until an audit round
    /// traced the resolver.)
    ///
    /// ⚠️ **And it must say DISCARD, not "close".** A saved,
    /// unsent forward keeps the per-email key (`forward:<accountId>:<stableId>`; only a row an
    /// Outbox row holds, or one that forwards another email, makes a Forward take a key of its own, `ComposeDraftKey.resolve`), and `snapshotInitialState()` runs
    /// synchronously at the end of `prepopulate()`, BEFORE any carry task lands. So in the mixed
    /// case this alert is most likely to describe — some attachments carried, others refused — the
    /// arrived ones make `hasChanges` true and Close prompts Save. Saving persists the INCOMPLETE
    /// set under that same per-email key, and the next Forward then takes
    /// `loadDraftOrPrepopulate`'s existing-draft branch: it restores the saved attachments,
    /// resolves from the persisted `draft.replyToId`, and never calls `carryForwardAttachments`
    /// again (`IOS-COMPOSE-001`). The advice would have routed the user straight back into the
    /// missing set it was warning them about. Discarding deletes the row, so the reopened Forward
    /// re-runs `prepopulate` and carries cleanly.
    private var message: String {
        if carryFailures.isEmpty { return importFailureMessage }
        if importFailures.isEmpty { return carryFailureMessage }
        return "\(carryFailureMessage)\n\nAlso, \(importFailureMessage)"
    }

    private var carryFailureMessage: String {
        let names = carryFailures.joined(separator: ", ")
        let subject = carryFailures.count == 1
            ? "This attachment could not be carried over"
            : "These attachments could not be carried over"
        if blockedByMove {
            return "\(subject) because the original message is still being moved: \(names).\n\nDiscard this draft (choose Discard if you're asked to save), then open the message again from the message list and forward it. Or attach the files manually before sending."
        }
        return "\(subject): \(names).\n\nAttach them manually before sending, or discard this draft (choose Discard if you're asked to save) and forward the message again."
    }

    private var importFailureMessage: String {
        let names = importFailures.joined(separator: ", ")
        let subject = importFailures.count == 1
            ? "This selected attachment could not be added"
            : "These selected attachments could not be added"
        return "\(subject): \(names).\n\nSelect the item again or attach it another way before saving or sending."
    }
}

// MARK: - Token Field (email chips with search dropdown)

/// One recipient field: its chips and the input line (ADR-IOS-092).
struct TokenField: View {
    @Binding var tokens: [String]
    /// Entries that name no sendable address, shown as red chips (ADR-IOS-092).
    @Binding var rejected: [String]
    @Binding var input: String
    let displayNames: [String: String]
    let searchResults: [ContactResult]
    let onFocus: () -> Void
    let onSelectContact: (ContactResult) -> Void
    /// Adds the addresses the given text names to this field, makes each entry
    /// that names none a rejected entry, and leaves the still-typed text in the
    /// input line (ADR-IOS-092).
    let commit: (_ text: String, _ typing: String) -> Void
    /// Moves the tapped rejected entry back to the input line for editing.
    let onEditRejected: (_ index: Int) -> Void
    /// Closure that returns whether the combined To+Cc+Bcc recipient count is
    /// under the hard cap (outboxMaxRecipients). When false, TextField is
    /// disabled — user must delete a chip to add another. The cap on what a
    /// commit adds is `ComposeDraftGuards.committing`'s room. Passed in from ComposeView so it sees the combined count
    /// across all three fields, not just this TokenField's tokens.
    let canAddMore: () -> Bool
    /// Shared across To/Cc/Bcc so only one chip reveals its full address at a
    /// time. Set to "<fieldKey>:<token>" on tap; nil to hide.
    @Binding var revealedChipKey: String?
    /// The address that always shows whole in place of its name (`AddedRecipients.shownInFull`).
    var shownInFull: String?
    /// Field identifier used to namespace `revealedChipKey` (e.g. "to", "cc",
    /// "bcc") so the same email appearing in multiple fields is unambiguous.
    let fieldKey: String
    @FocusState private var isFocused: Bool
    /// Set when a rejected entry is moved to the input line, so that change is
    /// not read as a paste and split straight back into a chip.
    @State private var editingRejectedText = false

    /// A chip: an address, or a rejected entry by its index.
    private enum Chip: Hashable {
        case token(String)
        case rejected(Int)
    }

    private var chips: [Chip] { tokens.map(Chip.token) + rejected.indices.map(Chip.rejected) }

    @ViewBuilder
    private func chipView(_ chip: Chip) -> some View {
        switch chip {
        case .token(let token): tokenChip(token)
        case .rejected(let index): rejectedChip(index)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Chips + inline input
            VStack(alignment: .leading, spacing: 4) {
                // All chips except the last — each on its own line
                if chips.count > 1 {
                    ForEach(chips.dropLast(), id: \.self) { chip in
                        chipView(chip)
                    }
                }

                // Last chip + inline TextField on the same line
                HStack(spacing: 4) {
                    if let lastChip = chips.last {
                        chipView(lastChip)
                    }
                    TextField("", text: $input)
                        // UI tests read a field's addresses by role here: its chips
                        // are not in the accessibility tree while the compose is disabled.
                        .accessibilityIdentifier("recipientInput-\(fieldKey)")
                        .accessibilityLabel(Self.debugAddresses(tokens))
                        .font(.subheadline)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($isFocused)
                        .disabled(!canAddMore())
                        // A field is a list, never free text: a typed or pasted
                        // separator splits what is there into recipients.
                        .onChange(of: input) { old, text in
                            if editingRejectedText {
                                editingRejectedText = false
                                return
                            }
                            if let split = ComposeDraftGuards.inputToSplit(was: old, now: text) {
                                commit(split.text, split.typing)
                            }
                        }
                        .onChange(of: isFocused) { _, focused in
                            if focused {
                                onFocus()
                                revealedChipKey = nil
                            }
                            // Return ends editing too, so this commits on Return as well.
                            if !focused { commitInput() }
                        }
                }
            }

            // Contact search dropdown — scrollable
            if !searchResults.isEmpty && isFocused {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(searchResults.prefix(5)) { contact in
                            Button {
                                onSelectContact(contact)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    if !contact.name.isEmpty {
                                        Text(contact.name)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                    }
                                    Text(contact.email)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                            }
                            if contact.id != searchResults.prefix(5).last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
                .background(Color(.systemGray6))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The chips, the input and the suggestion list are the field's own box: a chip's remove or a
        // picked suggestion keeps the keyboard. Marked after the frame, whose height is the content's,
        // so with the list hidden the box ends at the input line and claims no space below it.
        .textInputBox()
    }

    /// The field's addresses in debug builds; in release the empty label the field had.
    private static func debugAddresses(_ tokens: [String]) -> String {
        #if DEBUG
        tokens.joined(separator: ", ")
        #else
        ""
        #endif
    }

    private func tokenChip(_ token: String) -> some View {
        let key = "\(fieldKey):\(token)"
        let isWhole = shownInFull?.lowercased() == token.lowercased()
        let isRevealed = isWhole || revealedChipKey == key
        let displayText = isRevealed ? token : (displayNames[token] ?? token)
        let shape = isWhole ? AnyShape(RoundedRectangle(cornerRadius: 14)) : AnyShape(Capsule())
        return HStack(spacing: 4) {
            if isWhole {
                // It wraps: the domain is never cut off.
                AddressText(text: AddedRecipients.shownAddress(token), style: .subheadline)
            } else {
                Text(displayText)
                    .font(.subheadline)
                    // Never a fixed width: at the accessibility text sizes even a short name can be
                    // wider than the screen, and would push Close and Send off it (#2151). The chip's
                    // layout priority shows one that fits whole.
                    .lineLimit(1)
            }
            Button {
                tokens.removeAll { $0 == token }
                revealedChipKey = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Remove \(displayText)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isRevealed ? Theme.accent.opacity(0.18) : Color(.systemGray5))
        .clipShape(shape)
        .layoutPriority(1)
        .contentShape(Capsule())
        .onTapGesture {
            revealedChipKey = isRevealed ? nil : key
        }
        .contentShape(.contextMenuPreview, Capsule())
        .copyAddressMenu(AddressCopy.recipient(token, displayNames: displayNames))
    }

    /// An entry that names no address TabMail can send to: red, removable, and
    /// tapped to edit it in the input line.
    private func rejectedChip(_ index: Int) -> some View {
        let text = rejected.indices.contains(index) ? rejected[index] : ""
        return HStack(spacing: 4) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.red)
                .lineLimit(1)
                .accessibilityLabel("\(text), not an email address")
                .accessibilityHint("Double-tap to edit")
                .accessibilityAddTraits(.isButton)
            Button {
                if rejected.indices.contains(index) { rejected.remove(at: index) }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.7))
            }
            .accessibilityLabel("Remove \(text)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.red.opacity(0.12))
        .clipShape(Capsule())
        .layoutPriority(1)
        .contentShape(Capsule())
        .onTapGesture {
            editingRejectedText = true
            onEditRejected(index)
            isFocused = true
        }
    }

    private func commitInput() {
        guard !input.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        commit(input, "")
    }
}

// MARK: - Smart UIScrollView auto-scroll override

/// Rewrites `scrollRectToVisible(_:animated:)` of one scroll view to be
/// caret-aware, keyboard-aware, and smoothly animated.
///
/// **Problem:** When a UIKit `UITextView` (the backing view for SwiftUI `TextEditor`) has
/// `isScrollEnabled = false` (SwiftUI's `.scrollDisabled(true)`), UIKit propagates
/// scroll-to-cursor requests to the enclosing `UIScrollView` by calling
/// `scrollRectToVisible`. The rect it passes is the **whole text view frame** — often
/// hundreds of points tall, so the default behavior performs large, wrong-direction scrolls that
/// leave the cursor near/behind the keyboard. `adjustedContentInset` normally includes the
/// keyboard, but not always (#2170).
///
/// **Fix:**
/// 1. Track the current keyboard frame via `UIResponder.keyboardWillChangeFrameNotification`.
/// 2. Compute the real visible area by subtracting the keyboard intersection.
/// 3. If the incoming rect is larger than the visible area, substitute the caret rect
///    of the first-responder UITextView inside this scroll view.
/// 4. If the caret is already fully visible (in the real, keyboard-aware visible area),
///    do nothing — no scroll at all.
/// 5. Otherwise, pad the caret rect with comfortable breathing room and animate the
///    scroll with a `UIViewPropertyAnimator` for a smoother feel than the default.
///
/// **Only that one method changes** (`install(on:)`): the scroll view gets a runtime subclass
/// of the class it already has. SwiftUI's own scroll view class builds the accessibility tree
/// of the rows inside it, so replacing that class took every row, the AI Suggestion box
/// included, away from VoiceOver (ios#1124).
@MainActor
enum CaretAwareScroll {
    /// Current on-screen keyboard frame (in screen coordinates), or `.zero` if hidden.
    /// Exposed as `internal` so tests can simulate keyboard frames without
    /// posting real UIKit notifications.
    static var currentKeyboardFrame: CGRect = .zero
    private static var keyboardObservers: [NSObjectProtocol] = []

    private static let selector = #selector(UIScrollView.scrollRectToVisible(_:animated:))
    private static let implementation: IMP = {
        let block: @convention(block) @MainActor (UIScrollView, CGRect, Bool) -> Void = { scrollView, rect, _ in
            scroll(scrollView, toShow: rect)
        }
        return imp_implementationWithBlock(block)
    }()

    /// Makes `scrollView` scroll to the caret, and changes nothing else about it. The subclass is
    /// made once for each class and adds no storage, as `object_setClass` requires. A scroll view
    /// that already has it is left alone, also when a class was put on top of it since (KVO).
    static func install(on scrollView: UIScrollView) {
        guard let current = object_getClass(scrollView),
              class_getMethodImplementation(current, selector) != implementation else { return }
        let name = "TabMailCaretAware_" + NSStringFromClass(current)
        if let made = objc_lookUpClass(name) {
            object_setClass(scrollView, made)
            return
        }
        guard let method = class_getInstanceMethod(current, selector),
              let made = objc_allocateClassPair(current, name, 0) else { return }
        class_addMethod(made, selector, implementation, method_getTypeEncoding(method))
        objc_registerClassPair(made)
        object_setClass(scrollView, made)
    }

    private static func ensureKeyboardObservation() {
        guard keyboardObservers.isEmpty else { return }
        let center = NotificationCenter.default
        keyboardObservers.append(
            center.addObserver(
                forName: UIResponder.keyboardWillChangeFrameNotification,
                object: nil,
                queue: .main
            ) { notification in
                // Extract the Sendable CGRect outside the MainActor block so we don't
                // need to send the non-Sendable Notification across the isolation boundary.
                let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                // queue: .main guarantees execution on the main thread; the assumeIsolated
                // call lets us mutate main-actor-isolated static state from a @Sendable closure.
                MainActor.assumeIsolated {
                    if let frame {
                        currentKeyboardFrame = frame
                    }
                }
            }
        )
        keyboardObservers.append(
            center.addObserver(
                forName: UIResponder.keyboardWillHideNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    currentKeyboardFrame = .zero
                }
            }
        )
    }

    private static func scroll(_ scrollView: UIScrollView, toShow rect: CGRect) {
        ensureKeyboardObservation()

        let visibleRect = visibleAreaAboveKeyboard(of: scrollView)
        let firstResponderTextView = findFirstResponderTextView(in: scrollView)

        // If the incoming rect is taller than the visible area, it's the whole TextEditor
        // frame rather than a caret. Substitute the caret rect of the first-responder
        // UITextView inside this scroll view so we scroll minimally to the cursor.
        let focusRect: CGRect
        if rect.height > visibleRect.height, let textView = firstResponderTextView {
            let position = textView.selectedTextRange?.start ?? textView.beginningOfDocument
            let caretRect = textView.caretRect(for: position)
            if !caretRect.isNull && !caretRect.isInfinite {
                focusRect = scrollView.convert(caretRect, from: textView)
            } else {
                focusRect = rect
            }
        } else {
            focusRect = rect
        }

        // If the focus rect is already fully inside the real visible area (above the
        // keyboard), do nothing. This is the main guard against unnecessary jumps.
        if visibleRect.contains(focusRect) {
            return
        }

        // Pad the focus rect so the cursor lands with comfortable breathing room,
        // not right at the edge of the keyboard. ~80pt ≈ 4 lines of body text.
        let paddedRect = focusRect.insetBy(dx: 0, dy: -80)

        // What is hidden at the bottom: the inset, which normally holds the keyboard, or the
        // keyboard itself where the inset lacks it. Never both.
        var insets = scrollView.adjustedContentInset
        insets.bottom = max(insets.bottom, scrollView.bounds.maxY - visibleRect.maxY)

        // Compute the target content offset manually so we can drive the animation
        // ourselves via a UIViewPropertyAnimator (smoother than UIKit's default curve).
        let targetOffset = contentOffsetThatShows(
            target: paddedRect,
            within: visibleRect,
            currentOffset: scrollView.contentOffset,
            contentSize: scrollView.contentSize,
            boundsHeight: scrollView.bounds.height,
            insets: insets
        )

        // A scroll still running is left to end: stopped during a turn of the phone, it also stopped
        // the page's change to its new size half way, and it stayed beside the screen (ios#2475).
        let animator = UIViewPropertyAnimator(duration: 0.28, dampingRatio: 0.9) { [weak scrollView] in
            scrollView?.contentOffset = targetOffset
        }
        animator.startAnimation()
    }

    /// Computes the scroll view's visible content area, subtracting any intersecting
    /// keyboard (tracked via `currentKeyboardFrame`). `internal` for testability.
    static func visibleAreaAboveKeyboard(of scrollView: UIScrollView) -> CGRect {
        var rect = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
        guard currentKeyboardFrame != .zero, scrollView.window != nil else {
            return rect
        }
        // Keyboard frame is in window/screen coordinates; convert into the scroll view's.
        let keyboard = scrollView.convert(currentKeyboardFrame, from: nil)
        if keyboard.minY > rect.minY && keyboard.minY < rect.maxY {
            rect.size.height = keyboard.minY - rect.minY
        }
        return rect
    }

    /// Pure math: compute the content offset that brings `target` into the `visible`
    /// area while clamping to the valid scroll range. Takes all dependencies as
    /// parameters so it can be unit-tested without constructing a UIScrollView.
    static func contentOffsetThatShows(
        target: CGRect,
        within visible: CGRect,
        currentOffset: CGPoint,
        contentSize: CGSize,
        boundsHeight: CGFloat,
        insets: UIEdgeInsets
    ) -> CGPoint {
        var offset = currentOffset
        if target.minY < visible.minY {
            offset.y -= (visible.minY - target.minY)
        } else if target.maxY > visible.maxY {
            offset.y += (target.maxY - visible.maxY)
        }
        // Clamp to the valid scroll range.
        let maxOffset = max(-insets.top, contentSize.height + insets.bottom - boundsHeight)
        let minOffset = -insets.top
        offset.y = max(minOffset, min(offset.y, maxOffset))
        return offset
    }

    private static func findFirstResponderTextView(in view: UIView) -> UITextView? {
        if let tv = view as? UITextView, tv.isFirstResponder {
            return tv
        }
        for sub in view.subviews {
            if let found = findFirstResponderTextView(in: sub) {
                return found
            }
        }
        return nil
    }
}

/// Invisible SwiftUI view that walks the UIKit view hierarchy to find the enclosing
/// `UIScrollView` and makes it scroll to the caret (`CaretAwareScroll.install`).
/// Use as a `.background` on the content of a SwiftUI `ScrollView`.
private struct DisableAutoScrollToVisible: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            guard let scrollView = uiView.enclosingUIScrollView() else { return }
            CaretAwareScroll.install(on: scrollView)
        }
    }
}

extension UIView {
    /// Walks up the superview chain to find the first enclosing `UIScrollView`.
    /// Returns nil if no scroll view ancestor exists.
    func enclosingUIScrollView() -> UIScrollView? {
        var current: UIView? = self.superview
        while let view = current {
            if let scroll = view as? UIScrollView {
                return scroll
            }
            current = view.superview
        }
        return nil
    }
}

// MARK: - Lifecycle Tracker (agent-outcome fallback)

/// Tracks the ComposeView's lifetime via ARC so agent-tool continuations
/// cannot hang if `.onDisappear` misfires. On `deinit` (view released), if
/// `.onDisappear` didn't mark the tracker, runs the fallback on MainActor —
/// `composePresentationDidEnd()` + `onAgentOutcome?(.cancelled)`. Always
/// safe: the outcome's `ComposeOutcomeState.tryResolve` de-duplicates, and
/// `didEndPresentationScope` guards the router hook.
///
/// NSLock on the flag because deinit may run on any thread (ARC) while
/// `.onDisappear` always runs on MainActor.
final class ComposeLifecycleTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _disappearedNormally = false
    private var _fallback: (@Sendable () -> Void)?

    /// Called from `.onAppear` with a closure that fires the agent
    /// cancellation outcome + `composePresentationDidEnd` on MainActor.
    /// Multiple `armFallback` calls are allowed — only the latest survives
    /// (SwiftUI may re-fire `.onAppear` if the view is hidden + re-shown).
    func armFallback(_ fallback: @escaping @Sendable () -> Void) {
        lock.withLock {
            _disappearedNormally = false  // reset on each appearance
            _fallback = fallback
        }
    }

    /// Called from `.onDisappear`. Marks the tracker so its deinit skips the
    /// fallback — the synchronous path fires the router hook and tells the outcome (`reportClosedIfGone`).
    func markDisappearedNormally() {
        lock.withLock {
            _disappearedNormally = true
        }
    }

    /// Whether `.onDisappear` ran since the latest appearance.
    var hasDisappeared: Bool {
        lock.withLock { _disappearedNormally }
    }

    deinit {
        let shouldFire: Bool
        let fallback: (@Sendable () -> Void)?
        (shouldFire, fallback) = lock.withLock {
            (!_disappearedNormally, _fallback)
        }
        if shouldFire, let fallback {
            fallback()
        }
    }
}

/// The navigation stack a compose brings, or nothing where it is a page of one.
private struct ComposeStack<Content: View>: View {
    let isOwn: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if isOwn { NavigationStack(root: content) } else { content() }
    }
}
