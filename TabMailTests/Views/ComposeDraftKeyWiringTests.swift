/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A reply or forward opened without an explicit draft asks `ComposeDraftKey.resolve`
/// which key to bind before it loads anything, so it never binds a draft row an Outbox
/// row holds (#1684). The resolver itself is exercised against a real database in
/// `SecondReplyWhileQueuedTests`; a hosted SwiftUI view cannot be driven from a unit
/// test, so these checks read ComposeView's source and pin how the view calls it: the
/// load resolves first, a key move keeps the open-compose registry naming the bound id,
/// a compose that closed mid-read moves nothing, and a repeated appear keeps the key.
@Suite("Compose view resolves a reply or forward key before it loads")
struct ComposeDraftKeyWiringTests {
    /// ComposeView's source with every run of whitespace made one space, so a line
    /// break or indent change does not matter.
    private static func source() throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(
            contentsOf: projectRoot.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"),
            encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A file of the app target with every run of whitespace made one space.
    private static func appSource(_ path: String) throws -> String {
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

    /// The body of the function declared by `header`, up to the next `private func`
    /// (or `func`, for the last function before a plain declaration).
    private static func body(after header: String, in text: String) throws -> String {
        let start = try #require(text.range(of: header))
        let end = try #require(text[start.upperBound...].range(of: "private func "))
        return String(text[start.lowerBound..<end.lowerBound])
    }

    @Test("The load resolves the key before anything reads the draft, for a reply or forward with no explicit draft")
    func loadResolvesBeforeReading() throws {
        let text = try Self.source()
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: text)
        let gate = try #require(load.range(of: "if prefillDraftId == nil, let reply = replyTo { switch await resolveDraftKeyBeforeLoad(reply: reply) {"))
        let firstRead = try #require(load.range(of: "let draftKey = draftId"))
        let hydrationDefer = try #require(load.range(of: "defer { isHydratingPreparedDraft = false }"))
        #expect(gate.upperBound <= firstRead.lowerBound, "the key is resolved before the load captures it")
        #expect(gate.upperBound <= hydrationDefer.lowerBound, "the gate stays on until the key is final")
        #expect(Self.count("resolveDraftKeyBeforeLoad(reply:", in: text) == 2, "one declaration and one call")
    }

    @Test("The resolver reads the Outbox through ComposeDraftKey.resolve and fails closed when the read throws")
    func resolverCallsTheSharedRule() throws {
        let text = try Self.source()
        let resolver = try Self.body(after: "private func resolveDraftKeyBeforeLoad(reply: MessageHeader) async -> DraftKeyResolution {", in: text)
        #expect(resolver.contains("let forward = isForward let resolved: String"),
                "the resolver asks about this compose's own kind")
        #expect(resolver.contains("try ComposeDraftKey.resolve(reply: reply, isForward: forward, db: db)"),
                "and about this compose's own parent")
        #expect(Self.count("ComposeDraftKey.resolve(", in: text) == 1, "the view's one production call")
        #expect(resolver.contains("} catch {"))
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: text)
        let failed = try #require(load.range(of: "case .readFailed:"))
        let afterFailed = String(load[failed.upperBound...])
        let failedBranch = try #require(afterFailed.range(of: "return"))
        let branch = String(afterFailed[..<failedBranch.upperBound])
        #expect(branch.contains("draftReadState = .error"), "a failed read leaves the compose unable to save or send")
        #expect(!branch.contains("isHydratingPreparedDraft = false"), "nothing may be typed under a key that was never confirmed")
        #expect(branch.contains("problem = .init(.opening, \"This draft did not finish loading. Close and reopen it to try again.\")"),
                "the person is told why the compose takes no input")
    }

    @Test("A key move registers the new id, unregisters the old one, then rebinds, in one step and only if still open")
    func keyMoveKeepsTheRegistryOnTheBoundId() throws {
        let text = try Self.source()
        let resolver = try Self.body(after: "private func resolveDraftKeyBeforeLoad(reply: MessageHeader) async -> DraftKeyResolution {", in: text)
        let openCheck = try #require(resolver.range(of: "guard !lifecycleTracker.hasDisappeared else { return .closedBeforeResolution }"))
        let move = "if resolved != draftId { if DebugModeManager.isLoggingEnabled() {"
        let moveGuard = try #require(resolver.range(of: move), "the key moves only when the resolved key differs")
        let steps = "DraftSessionRegistry.shared.register(resolved) DraftSessionRegistry.shared.unregister(draftId) draftId = resolved"
        let moveRange = try #require(resolver.range(of: steps), "register, unregister and rebind are adjacent, with no suspension between")
        #expect(openCheck.upperBound <= moveGuard.lowerBound, "a compose that closed during the read moves nothing")
        #expect(moveGuard.upperBound <= moveRange.lowerBound)
        let afterCheck = String(resolver[openCheck.upperBound..<moveRange.upperBound])
        #expect(!afterCheck.contains("await"), "nothing suspends between the close check and the move")
        #expect(Self.count("draftId = resolved", in: text) == 1)
    }

    @Test("A compose that closed during the read resets the load so a later appear runs it again")
    func closedReadResetsTheLoad() throws {
        let text = try Self.source()
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: text)
        let closed = try #require(load.range(of: "case .closedBeforeResolution:"))
        let afterClosed = String(load[closed.upperBound...])
        let closedReturn = try #require(afterClosed.range(of: "return"))
        let branch = String(afterClosed[..<closedReturn.upperBound])
        #expect(branch.contains("loadedDraft = false"))
        #expect(!branch.contains("isHydratingPreparedDraft = false"), "the gate stays on until a load binds the row")
    }

    @Test("A reply or forward with no explicit draft starts with the gate on, and the first appear starts the load")
    func gateStartsOnAndAppearStartsTheLoad() throws {
        let text = try Self.source()
        #expect(text.contains("if prefillDraftId == nil, replyTo != nil { _isHydratingPreparedDraft = State(initialValue: true) }"))
        let appear = try Self.body(after: "private func performInitialAppear() {", in: text)
        let register = try #require(appear.range(of: "DraftSessionRegistry.shared.register(draftId)"))
        let launch = try #require(appear.range(of: "Task { await loadDraftOrPrepopulate() }"))
        #expect(register.upperBound <= launch.lowerBound, "the load starts after the key is registered")
    }

    /// #1685: the compose has registered its own draft by the time it asks the server, and an open draft is
    /// never removed. Without its own count left out, a reply would show the words of a draft that is gone.
    @Test("The load leaves its own registration out when it asks whether the draft is gone, and binds what is left")
    func loadLeavesItsOwnRegistrationOut() throws {
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: try Self.source())
        let check = try #require(load.range(
            of: "ExternalDraftAdoption.refreshBeforeOpen( draftId: draftKey, openHere: 1, willReadServer:"))
        let read = try #require(load.range(of: "try Draft.fetchOne(db, key: draftKey)"))
        #expect(check.upperBound <= read.lowerBound, "the row is read after a gone draft was removed")
    }

    /// ios#1661: a saved draft reopened with no caller email (Undo Send) learns the email it replies
    /// to only when its load binds the row. Until then the Edit pill takes no request, so none is
    /// sent as a new message's edit. The hosted card's pill cannot be driven from a unit test.
    @Test("A saved draft's open takes no Edit request until its load has bound the row")
    func savedDraftOpenRefusesEditsUntilLoaded() throws {
        let text = try Self.source()
        #expect(text.contains("if prefillDraftId != nil { _isLoadingSavedDraft = State(initialValue: true) }"),
                "every saved draft's open starts with the gate on")
        #expect(text.contains("composeMutationAllowed: draftReadState != .error && !isHydratingPreparedDraft && !isLoadingSavedDraft,"),
                "the pill takes no request while the gate is on")
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: text)
        let firstRead = try #require(load.range(of: "let draftKey = draftId"))
        let gateOff = try #require(load.range(of: "defer { isLoadingSavedDraft = false }"))
        #expect(gateOff.upperBound <= firstRead.lowerBound, "every exit of the load ends the gate, its failures included")
        let once = try #require(load.range(of: "guard !loadedDraft else { return }"))
        #expect(once.upperBound <= gateOff.lowerBound, "a repeated appear's early return never ends the gate")
        let keyGate = try #require(load.range(of: "if prefillDraftId == nil, let reply = replyTo { switch await resolveDraftKeyBeforeLoad(reply: reply) {"))
        #expect(keyGate.upperBound <= gateOff.lowerBound, "a load that returns before binding the row leaves the gate on")
        #expect(Self.count("isLoadingSavedDraft = false", in: text) == 2,
                "its declared start value and the load's end: nothing else turns it off")
        #expect(Self.count("isLoadingSavedDraft", in: text) == 6,
                "declared, set at open, read by the pill, by Close and by leaving the app, cleared by the load")
    }

    @Test("The resolver asks whether the compose closed only after the Outbox read returns, on both outcomes")
    func closedCheckFollowsTheRead() throws {
        let text = try Self.source()
        let resolver = try Self.body(after: "private func resolveDraftKeyBeforeLoad(reply: MessageHeader) async -> DraftKeyResolution {", in: text)
        let read = try #require(resolver.range(of: "resolved = try await AppDatabase.dbPool.read {"))
        let failedCheck = try #require(resolver.range(of: "return lifecycleTracker.hasDisappeared ? .closedBeforeResolution : .readFailed"))
        let resolvedCheck = try #require(resolver.range(of: "guard !lifecycleTracker.hasDisappeared else { return .closedBeforeResolution }"))
        #expect(read.upperBound <= failedCheck.lowerBound)
        #expect(read.upperBound <= resolvedCheck.lowerBound)
        #expect(Self.count("lifecycleTracker.hasDisappeared", in: resolver) == 2)
    }

    @Test("The Edit pill of a reply or forward with no explicit draft stays closed while the gate is on")
    func pillStaysClosedWhileGated() throws {
        let text = try Self.source()
        let pill = try #require(text.range(of: "DynamicIslandChat( draftSubject:"))
        let nextLayer = try #require(text[pill.upperBound...].range(of: "// Layer 6:"))
        let pillLayer = String(text[pill.lowerBound..<nextLayer.lowerBound])
        #expect(pillLayer.contains(".disabled(isHydratingPreparedDraft && prefillDraftId == nil) .padding(.top, chatExpanded ? 0 : (Self.headerHeight - 56) / 2)"))
    }

    @Test("The view's appear and disappear hooks keep the registry and the close report in step")
    func lifecycleHooksAreWired() throws {
        let text = try Self.source()
        #expect(text.contains(".onAppear { performInitialAppear() }"))
        #expect(text.contains(".onAppear { performLifecycleAppear() } .onDisappear { performDisappear() }"))
        let lifecycleAppear = try Self.body(after: "private func performLifecycleAppear() {", in: text)
        #expect(lifecycleAppear.contains("lifecycleTracker.armFallback {"), "each appear clears the close report")
        let disappear = try Self.body(after: "private func performDisappear() {", in: text)
        let release = try #require(disappear.range(of: "endOpenMark()"))
        let endOpenMark = try Self.body(after: "private func endOpenMark() {", in: text)
        #expect(endOpenMark.contains("DraftSessionRegistry.shared.unregister(draftId)"))
        let mark = try #require(disappear.range(of: "lifecycleTracker.markDisappearedNormally()"))
        #expect(release.upperBound <= mark.lowerBound, "the current id is released, then the close is reported")
    }

    @Test("A Drafts open asks the Outbox before the reload acts on the row, and a held draft offers Close only")
    func draftsOpenAsksTheOutboxFirst() throws {
        let preparation = try Self.appSource("TabMail/Views/Compose/DraftOpenPreparation.swift")
        let held = try #require(preparation.range(of: "try AccountManager.draftHeldByOutbox(draftId: draftId, db: db)"))
        let reload = try #require(preparation.range(of: "await ExternalDraftAdoption.refreshBeforeOpen(draftId: draftId"))
        #expect(held.upperBound <= reload.lowerBound)
        let presenter = try Self.appSource("TabMail/Views/Compose/DraftComposePresenter.swift")
        let inOutbox = try #require(presenter.range(of: "case .inOutbox:"))
        let branch = String(presenter[inOutbox.upperBound...].prefix(400))
        let nextCase = branch.range(of: "case .") ?? branch.range(of: "} }")
        let body = nextCase.map { String(branch[..<$0.lowerBound]) } ?? branch
        #expect(body.contains("unavailable(systemImage: \"tray.and.arrow.up\", message: \"This draft is in the Outbox. Cancel it or move it to Drafts there to edit it.\")"))
        #expect(!body.contains("retryable("), "Try Again cannot succeed until the person acts in the Outbox")
    }

    @Test("A repeated appear keeps the key the load has already resolved")
    func repeatedAppearKeepsTheKey() throws {
        let text = try Self.source()
        let appear = try Self.body(after: "private func performInitialAppear() {", in: text)
        #expect(appear.contains("} else if let reply = replyTo, !loadedDraft {"))
        #expect(appear.contains("draftId = Draft.draftKey(replyTo: ComposeDraftKey.parentKey(of: reply), isForward: isForward, newId: nil)"))
        let assign = try #require(appear.range(of: "draftId = Draft.draftKey("))
        let register = try #require(appear.range(of: "DraftSessionRegistry.shared.register(draftId)"))
        #expect(assign.upperBound <= register.lowerBound, "the appear registers the key it set")
    }
}

/// `ComposeView` asks the tracker whether its compose closed while the Outbox was
/// being read; a stale answer either moves the key for a compose that is gone or
/// leaves a reappeared compose unable to load.
@Suite("Compose lifecycle tracker reports a close until the next appear")
struct ComposeLifecycleDisappearanceTests {
    @Test("A close is reported after the disappear and cleared by the next appear")
    func disappearanceIsReportedUntilTheNextAppear() {
        let tracker = ComposeLifecycleTracker()
        tracker.armFallback {}
        #expect(!tracker.hasDisappeared, "an open compose has not closed")
        tracker.markDisappearedNormally()
        #expect(tracker.hasDisappeared)
        tracker.armFallback {}
        #expect(!tracker.hasDisappeared, "a reappeared compose loads again")
    }
}

/// The parent tail of every reply and forward key a compose builds.
@Suite("Compose parent key")
@MainActor
struct ComposeParentKeyTests {
    @Test("A reply's parent key is the email's account and stable identity")
    func parentKeyIsAccountAndStableId() {
        let header = MessageHeader(
            messageId: "42", subject: "Hello", from: "someone@example.com", fromAddress: "someone@example.com",
            to: "user@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
            accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        let key = ComposeDraftKey.parentKey(of: header)
        let expected = "acc1:\(header.stableId)"
        #expect(key == expected)
        let parent = Draft.replyKeyParent(draftKey: Draft.draftKey(replyTo: key, isForward: false, newId: nil), isForward: false)
        #expect(parent?.accountId == "acc1")
        #expect(parent?.stableId == header.stableId)
    }
}
