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
        #expect(resolver.contains("try ComposeDraftKey.resolve(parentKey: parentKey, isForward: forward, db: db)"))
        #expect(Self.count("ComposeDraftKey.resolve(", in: text) == 1, "the view's one production call")
        #expect(resolver.contains("} catch {"))
        #expect(resolver.contains("return .readFailed"))
        let load = try Self.body(after: "private func loadDraftOrPrepopulate() async {", in: text)
        let failed = try #require(load.range(of: "case .readFailed:"))
        let afterFailed = String(load[failed.upperBound...])
        let failedBranch = try #require(afterFailed.range(of: "return"))
        let branch = String(afterFailed[..<failedBranch.upperBound])
        #expect(branch.contains("draftReadState = .error"), "a failed read leaves the compose unable to save or send")
    }

    @Test("A key move registers the new id, unregisters the old one, then rebinds, in one step and only if still open")
    func keyMoveKeepsTheRegistryOnTheBoundId() throws {
        let text = try Self.source()
        let resolver = try Self.body(after: "private func resolveDraftKeyBeforeLoad(reply: MessageHeader) async -> DraftKeyResolution {", in: text)
        let openCheck = try #require(resolver.range(of: "guard !lifecycleTracker.hasDisappeared else { return .closedBeforeResolution }"))
        let move = "DraftSessionRegistry.shared.register(resolved) DraftSessionRegistry.shared.unregister(draftId) draftId = resolved"
        let moveRange = try #require(resolver.range(of: move), "register, unregister and rebind are adjacent, with no suspension between")
        #expect(openCheck.upperBound <= moveRange.lowerBound, "a compose that closed during the read moves nothing")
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

    @Test("A repeated appear keeps the key the load has already resolved")
    func repeatedAppearKeepsTheKey() throws {
        let text = try Self.source()
        let appear = try Self.body(after: "private func performInitialAppear() {", in: text)
        #expect(appear.contains("} else if let reply = replyTo, !loadedDraft {"))
        #expect(appear.contains("draftId = Draft.draftKey(replyTo: Self.parentKey(of: reply), isForward: isForward, newId: nil)"))
        let assign = try #require(appear.range(of: "draftId = Draft.draftKey("))
        let register = try #require(appear.range(of: "DraftSessionRegistry.shared.register(draftId)"))
        #expect(assign.upperBound <= register.lowerBound, "the appear registers the key it set")
    }
}
