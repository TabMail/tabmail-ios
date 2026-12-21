/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// `ComposeDraftGuards.Recipients` keeps each role's recipients in their own
/// field (ComposeRecipientsTests), but ComposeView chooses the role at each
/// place it calls it, and a hosted SwiftUI view cannot be driven from a unit
/// test. These checks read ComposeView's source and pin each of those places to
/// its own role, so a Bcc recipient can never be passed on as To or Cc there.
@Suite("Compose view passes each recipient field its own role")
struct ComposeRecipientWiringTests {
    /// ComposeView's source with every run of whitespace made one space, so a
    /// line break or indent change does not matter.
    private static func source(_ path: String = "TabMail/Views/Compose/ComposeView.swift") throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("Each recipient field is built for its own role, and every change makes the field's write")
    func fieldsUseTheirRole() throws {
        let text = try Self.source()
        for role in ["to", "cc", "bcc"] {
            #expect(Self.count("recipientTokenField(.\(role))", in: text) == 1, "\(role) field")
        }
        let start = try #require(text.range(of: "private func recipientTokenField("))
        let end = try #require(text[start.upperBound...].range(of: "private "))
        let builder = String(text[start.lowerBound..<end.lowerBound])
        // The field itself is hosted and driven in TokenFieldBehaviourTests.
        #expect(builder.contains("RecipientTokenField( role: role, recipients: $recipients, showCc: $showCc,"))
        #expect(builder.contains(
            "searchResults: activeField == .recipient(role) ? contactSearch.search(ComposeDraftGuards.typedEntry(recipients[role].input)) : [],"))
        #expect(builder.contains("onFocus: { activeField = .recipient(role) },"))
        // Every other change (prefill, reopened draft, AI edit, Send) makes the
        // same write the field makes.
        #expect(text.contains(
            "private func setRecipients(_ new: ComposeDraftGuards.Recipients) { recipients.replace(with: new, showCc: &showCc) }"))
        for literal in [".to", ".cc", ".bcc", "recipients.to", "recipients.cc", "recipients.bcc"] {
            #expect(!builder.contains(literal + ")") && !builder.contains(literal + "."), "builder names \(literal)")
        }
    }

    /// A SwiftUI callback cannot be driven from a unit test, so this pins that
    /// the input line's change handler splits a typed or pasted separator
    /// (`inputToSplit`, tested in RecipientEntryTests) into recipients, except
    /// the one change a tap on a rejected entry makes, which puts that entry's
    /// text back for editing.
    @Test("Typing or pasting a separator in a recipient field splits it into recipients")
    func inputChangeSplits() throws {
        let text = try Self.source()
        #expect(Self.count(
            ".onChange(of: input) { old, text in if editingRejectedText { editingRejectedText = false return } if let split = ComposeDraftGuards.inputToSplit(was: old, now: text) { commit(split.text, split.typing) } }",
            in: text) == 1)
    }

    /// The recipient field's own controls: a suggested contact's button passes
    /// that contact on, a tap on a rejected entry moves it to the input line,
    /// and its remove button removes only that entry.
    @Test("A contact tap, a rejected entry's tap and its remove button reach the field")
    func fieldControlsReachTheField() throws {
        let text = try Self.source()
        #expect(Self.count("Button { onSelectContact(contact) }", in: text) == 1)
        #expect(Self.count(".onTapGesture { editingRejectedText = true onEditRejected(index) isFocused = true }", in: text) == 1)
        #expect(Self.count("Button { if rejected.indices.contains(index) { rejected.remove(at: index) } }", in: text) == 1)
        #expect(Self.count("case .rejected(let index): rejectedChip(index)", in: text) == 1)
        #expect(text.contains("private var chips: [Chip] { tokens.map(Chip.token) + rejected.indices.map(Chip.rejected) }"))
    }

    /// The agent's autosave runs right after `applyInlineEdit` returns, so an AI
    /// recipient edit applied only after the text fade would be saved without it.
    @Test("An AI recipient edit is applied before the text fade, not after it")
    func aiEditAppliedAtOnce() throws {
        let text = try Self.source()
        let start = try #require(text.range(of: "private func applyInlineEdit("))
        let body = text[start.upperBound...]
        let apply = try #require(body.range(of: "setRecipients(recipients.applying(to: toDelta, cc: ccDelta, bcc: bccDelta))"))
        let save = try #require(body.range(of: "await Self.writeCachedReplyToDB(storedValue, values: values, replacing: previous, replyTo: reply, db: dbPool)"))
        let fade = try #require(body.range(of: "withAnimation(.easeOut(duration: 0.4)) {"))
        #expect(apply.lowerBound < save.lowerBound && save.lowerBound < fade.lowerBound)
    }

    @Test("A reopened draft, a prefill and an AI edit fill each field from its own role")
    func fillsUseTheirRole() throws {
        let text = try Self.source()
        #expect(text.contains(
            "to: RecipientEntry(draft.toArray), cc: RecipientEntry(draft.ccArray), bcc: RecipientEntry(draft.bccArray)"))
        #expect(text.contains(
            "to: prefillTo.map { RecipientEntry($0) }, cc: prefillCc.map { RecipientEntry($0) }, bcc: prefillBcc.map { RecipientEntry($0) }"))
        #expect(text.contains(
            "onDraftUpdate: { newSubject, newBody, toDelta, ccDelta, bccDelta, textMessage, changeCommand, stored in await applyInlineEdit( subject: newSubject, body: newBody, toDelta: toDelta, ccDelta: ccDelta, bccDelta: bccDelta, textMessage: textMessage, changeCommand: changeCommand, stored: stored)"))
        #expect(text.contains("recipients.applying(to: toDelta, cc: ccDelta, bcc: bccDelta)"))
    }

    @Test("Send, Save and the agent's autosave take each field's recipients whole")
    func sendAndSaveUseTheirRole() throws {
        let text = try Self.source()
        #expect(text.contains("case .send(let to, let cc, let bcc): (finalTo, finalCc, finalBcc) = (to, cc, bcc)"))
        #expect(Self.count("to: finalTo, cc: finalCc, bcc: finalBcc,", in: text) == 2)
        #expect(Self.count("finalBcc", in: text) == 4)
        #expect(text.contains("let (capTo, capCc, capBcc) = recipients.stored"))
        // Save hands the captured recipients, each in its own role, to the shared writer
        // `ComposeDraftSave.run`, whose own mapping into the row `ComposeDraftSaveTests` pins; it
        // builds the row in `ComposeDraftGuards.draftToSave`, which writes each field from its own
        // role on both branches.
        #expect(text.contains("ComposeDraftSave.Fields( to: capTo, cc: capCc, bcc: capBcc,"),
                "Save passes To, Cc and Bcc each in its own role")
        #expect(Self.count("capBcc", in: text) == 2)
        #expect(text.contains(
            "e.toJSON = Draft.encodeStringArray(recipients.to) e.ccJSON = Draft.encodeStringArray(recipients.cc) e.bccJSON = Draft.encodeStringArray(recipients.bcc)"))
        #expect(text.contains(
            "toJSON: Draft.encodeStringArray(recipients.to), ccJSON: Draft.encodeStringArray(recipients.cc), bccJSON: Draft.encodeStringArray(recipients.bcc),"))
        #expect(text.contains("composeRecipients: { recipients.stored },"))
    }

    /// The recompute control's action, which `AITextMessageCallerTests` cannot reach: it asks
    /// through the shared service. The tests there drive `ComposeView.recomputedReply` itself
    /// (the stored reply and text message, a filtered sender, the snippet, a replaced email).
    @Test("The recompute control asks for a new reply and shows it, keeping the old one when none comes")
    func recomputeControlRunsTheRecompute() throws {
        let text = try Self.source()
        #expect(Self.count("Button { recomputeReply() }", in: text) == 1, "the control runs the action")
        let start = try #require(text.range(of: "private func recomputeReply() {"))
        let end = try #require(text[start.upperBound...].range(of: "// MARK: - "))
        let action = String(text[start.upperBound..<end.lowerBound])
        #expect(Self.count("guard !Task.isCancelled else { return } shownSuggestion = result writtenEmail = result }", in: action) == 1,
                "the new reply replaces the suggestion, and is the email written in the card; no reply keeps both")
        #expect(Self.count("shownSuggestion", in: action) == 1, "nothing else changes the suggestion")
        #expect(Self.count("isRecomputing = true", in: action) == 1)
        #expect(Self.count("isRecomputing = false", in: action) == 1)
        // Recompute and an inline edit are admitted through one fence: one runs at a time.
        #expect(Self.count("agentSendFence.beginAgent() else { return }", in: action) == 1)
        #expect(Self.count("defer { fence.finishAgent() }", in: action) == 1)
        // A reply only to the people chosen in the chat's Reply to: the new reply is written for the
        // card's people from the card's own context (identity-checked), and the stored path, which
        // writes for everyone and stores, never runs for it.
        let chosen = try #require(action.range(of: "if onlyToChosen {"))
        let context = try #require(action.range(of: "if let context = await composeEditContextForRequest() {"))
        let written = try #require(action.range(
            of: "recomputed = await Self.recomputedReplyForChosen( context: context, composeEdit: EmailReplyTool.chatComposeEdit)"))
        let stored = try #require(action.range(of: "} else { recomputed = await Self.recomputedReply("))
        #expect(chosen.upperBound <= context.lowerBound && context.upperBound <= written.lowerBound
                    && written.upperBound <= stored.lowerBound,
                "the chosen people's branch reads the card's context and writes for it before the stored path's else")
        #expect(Self.count("recomputedReplyForChosen(", in: action) == 1 && Self.count("Self.recomputedReply(", in: action) == 1,
                "one call each: the chosen people's recompute and the stored one")
        // The chosen people's recompute stores nothing: the action itself never writes a suggestion
        // (the stored path's write lives inside `recomputedReply`).
        for write in ["writeCachedReplyToDB", "storeSuggestion", "replaceSuggestion", "dbPool"] {
            #expect(Self.count(write, in: String(action[chosen.lowerBound..<stored.lowerBound])) == 0,
                    "the chosen people's branch writes nothing: \(write)")
        }
        #expect(Self.count("writeCachedReplyToDB", in: action) == 0, "the action never stores a suggestion itself")
        // Its context is the card's own: its recipients now and its From account, with the body
        // through the identity-checked read.
        let builder = try #require(text.range(of: "private func buildComposeEditContext(related: MessageHeader?, relatedBodyText bodyText: String?) -> ComposeEditContext {"))
        let builderBody = String(text[builder.upperBound...].prefix(600))
        #expect(builderBody.contains("ComposeEditContext.make( recipients: recipients, account: resolvedAccount,"),
                "the card's recipients and From account: \(builderBody)")
        let reader = try #require(text.range(of: "private func composeEditContextForRequest() async -> ComposeEditContext? {"))
        // The reader's body ends where the next declaration's doc comment starts.
        let readerEnd = try #require(text.range(of: "///", range: reader.upperBound..<text.endIndex))
        let readerBody = String(text[reader.upperBound..<readerEnd.lowerBound])
        // A draft whose email no longer resolves (`.blocked`) refuses: its else-arm returns nil
        // and builds no context, so no new-message edit runs in its place (ios#1672).
        let refusal = try #require(readerBody.range(of: "guard case .send = sendReplyTarget else {"))
        let refusalEnd = try #require(readerBody.range(of: "}", range: refusal.upperBound..<readerBody.endIndex))
        let refusalArm = String(readerBody[refusal.upperBound..<refusalEnd.lowerBound])
        #expect(refusalArm.contains("return nil") && !refusalArm.contains("ComposeEditContext"),
                "the unresolved draft's arm refuses and builds nothing: \(refusalArm)")
        #expect(refusal.upperBound <= (readerBody.range(of: "ComposeEditContext.requestContext(")?.lowerBound ?? readerBody.startIndex),
                "the refusal comes before any context is built")
        #expect(readerBody.contains("ComposeEditContext.relatedBodyText(of: reply, db: db)")
                    && readerBody.contains("ComposeEditContext.requestContext( recipients: recipients, account: resolvedAccount,"),
                "the body through the identity-checked read, into the card's context: \(readerBody)")
    }

    /// Send now carries each recipient's name (#1031); the Undo Send toast and
    /// the Outbox row still list addresses, through the formatters
    /// SendRecipientNamesTests checks with named recipients.
    @Test("The Undo Send toast and the Outbox row show what Send sent as addresses")
    func shownRecipientsAreAddresses() throws {
        let compose = try Self.source()
        #expect(Self.count("ComposeDraftGuards.undoSendSummary(to: snapshot.to, cc: snapshot.cc)", in: compose) == 1)
        let outbox = try Self.source("TabMail/Views/Outbox/OutboxView.swift")
        #expect(Self.count("Text(Self.recipientLine(message.to))", in: outbox) == 1)
    }
}
