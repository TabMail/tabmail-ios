/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Fires ONE `DraftSessionRegistry.register` from inside the eviction write
/// transaction, by hooking SQLite's statement trace on the pool's own connections.
///
/// This reproduces the real interleaving the fix closes: a ComposeView opening
/// AFTER the clean-up read the registry but BEFORE its write commits. Nothing else in the suite can express it — every other test registers
/// before the sweep starts, which both the pre-fix and post-fix code handle.
///
/// It is armed explicitly, so the fixture's own `chatTurn` inserts (which run on
/// the same traced connections) cannot trip it early, and it fires at most once.
final class LateComposeRegistrationHook: Sendable {
    /// WHICH window inside the transaction the change lands in. They are NOT
    /// interchangeable: the earlier one is caught by the live check at each session, the
    /// later one only by the generation guard.
    enum Trigger: Sendable {
        /// The clean-up's FIRST statement inside its write: the read of the orphaned
        /// sessions, ahead of every per-session check.
        case firstChatTurnStatement
        /// The clean-up's own `DELETE FROM chatTurn`: by then a session's check has
        /// already passed and its deletion is staged in the open transaction.
        case chatTurnDelete
    }

    private let armed = Mutex<Bool>(false)
    private let fired = Mutex<Bool>(false)
    private let draftId: String
    private let trigger: Trigger
    private let closes: Bool

    /// `closes`: the open compose closes at the trigger, instead of a closed one opening.
    init(draftId: String, trigger: Trigger = .firstChatTurnStatement, closes: Bool = false) {
        self.draftId = draftId
        self.trigger = trigger
        self.closes = closes
    }

    /// Arm after fixture setup, immediately before the sweep.
    func arm() { armed.withLock { $0 = true } }

    /// Disarm, so a second sweep in the same test runs without the interleaving.
    func disarm() { armed.withLock { $0 = false } }

    /// True once the registration actually landed — the test asserts this so a
    /// hook that silently never fired cannot make the invariant pass vacuously.
    var didFire: Bool { fired.withLock { $0 } }

    func observe(_ sql: String) {
        let matches: Bool
        switch trigger {
        case .firstChatTurnStatement:
            matches = sql.contains("chatTurn")
        case .chatTurnDelete:
            matches = sql.contains("DELETE") && sql.contains("chatTurn")
        }
        guard matches else { return }
        let shouldFire = armed.withLock { flag -> Bool in
            guard flag else { return false }
            flag = false
            return true
        }
        guard shouldFire else { return }
        if closes {
            DraftSessionRegistry.shared.unregister(draftId)
        } else {
            DraftSessionRegistry.shared.register(draftId)
        }
        fired.withLock { $0 = true }
    }
}

/// T4.D4 — background maintenance must never delete an OPEN compose's authored `ChatTurn`s
/// (`DraftStore.deleteOrphanedComposeSessions`), with an unregistered control so no assertion can
/// pass vacuously. It deletes no draft at all: `MaintenanceKeepsDraftsTests`.
///
/// `.processGlobalState` because `DraftSessionRegistry.shared` is a process-wide
/// singleton; every registration below is balanced by a `defer` unregister.
@Suite("Draft session registry", .serialized, .processGlobalState)
struct DraftSessionRegistryTests {

    // MARK: - Fixture

    private func makePool() throws -> (pool: DatabasePool, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-session-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: configuration)
        try AppDatabase.runMigrations(on: pool)
        try pool.write { db in
            var account = Account(
                emailAddress: "acc1@example.com", displayName: "Test", provider: .outlook)
            account.id = "acc1"
            try account.insert(db)
        }
        return (pool, directory)
    }

    /// Same fixture as `makePool()`, plus a statement trace that lets `hook` fire a
    /// registration from inside the eviction transaction.
    private func makeHookedPool(
        hook: LateComposeRegistrationHook
    ) throws -> (pool: DatabasePool, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-session-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { db in
            db.trace(options: .statement) { event in
                hook.observe(event.description)
            }
        }
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: configuration)
        try AppDatabase.runMigrations(on: pool)
        try pool.write { db in
            var account = Account(
                emailAddress: "acc1@example.com", displayName: "Test", provider: .outlook)
            account.id = "acc1"
            try account.insert(db)
        }
        return (pool, directory)
    }

    private func turn(id: String, sessionId: String, text: String) -> ChatTurn {
        ChatTurn(
            id: id, timestamp: 1, role: "user", content: "compose_edit",
            userMessage: text, type: "normal", chars: text.count,
            renderedContent: nil, sessionId: sessionId, remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil)
    }

    // MARK: - Refcount

    @Test("Two ComposeViews on one draftId stay protected until the last one closes")
    func refcountedRegistration() {
        let registry = DraftSessionRegistry.shared
        let draftId = "reply:acc1:shared@example.com"
        registry.register(draftId)
        registry.register(draftId)
        defer { registry.unregister(draftId) }

        #expect(registry.isActive(draftId))
        registry.unregister(draftId)
        // One view closed; the sibling still has it open.
        #expect(registry.isActive(draftId))
        #expect(registry.snapshot().contains(draftId))
        #expect(registry.activeComposeSessionIds().contains("compose:\(draftId)"))
        #expect(registry.activeComposeSessionIds().contains("demo:compose:\(draftId)"))

        registry.unregister(draftId)
        #expect(!registry.isActive(draftId))
        #expect(!registry.snapshot().contains(draftId))
        #expect(!registry.activeComposeSessionIds().contains("compose:\(draftId)"))
    }

    @Test("A spurious unregister never drives the refcount negative")
    func spuriousUnregisterIsANoOp() {
        let registry = DraftSessionRegistry.shared
        let draftId = "new:never-registered-\(UUID().uuidString)"
        registry.unregister(draftId)
        #expect(!registry.isActive(draftId))

        // A single register must still fully protect the id — proof the stray
        // unregister above did not push the count to -1.
        registry.register(draftId)
        #expect(registry.isActive(draftId))
        registry.unregister(draftId)
        #expect(!registry.isActive(draftId))
    }

    // MARK: - The clean-up of sessions without a draft

    @Test("An open compose's chat turns survive before its first draft save")
    func orphanSweepSkipsOpenCompose() throws {
        let fixture = try makePool()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        // A brand-new compose has chat turns BEFORE its first Draft row exists, so
        // the orphan-session sweep sees it as unowned.
        let openId = "new:unsaved-open-compose"
        let abandonedId = "new:abandoned-compose"
        try fixture.pool.write { db in
            try turn(
                id: "unsaved-open-turn", sessionId: "compose:\(openId)",
                text: "Typed before the first save").insert(db)
            try turn(
                id: "abandoned-turn", sessionId: "compose:\(abandonedId)",
                text: "Nobody has this open").insert(db)
        }

        let registry = DraftSessionRegistry.shared
        registry.register(openId)
        defer { registry.unregister(openId) }

        let deleted = try DraftStore.deleteOrphanedComposeSessions(dbPool: PrioritizedDatabase(pool: fixture.pool))
        #expect(deleted == 1)

        let state = try fixture.pool.read { db in
            (openTurn: try ChatTurn.fetchOne(db, key: "unsaved-open-turn"),
             abandonedTurn: try ChatTurn.fetchOne(db, key: "abandoned-turn"))
        }
        #expect(state.openTurn?.userMessage == "Typed before the first save")
        // Control: an orphan session nobody has open is still reclaimed.
        #expect(state.abandonedTurn == nil)
    }

    // MARK: - The register-vs-commit interleaving

    /// Two sessions without a draft, in a pool whose statements `hook` sees.
    private func twoSessions(
        _ hook: LateComposeRegistrationHook, first: String, second: String
    ) throws -> (pool: DatabasePool, directory: URL) {
        let fixture = try makeHookedPool(hook: hook)
        try fixture.pool.write { db in
            try turn(id: "first-turn", sessionId: "compose:\(first)", text: "first").insert(db)
            try turn(id: "second-turn", sessionId: "compose:\(second)", text: "second").insert(db)
        }
        return fixture
    }

    private func turns(_ pool: DatabasePool) throws -> Set<String> {
        try pool.read { try Set(String.fetchAll($0, sql: "SELECT id FROM chatTurn")) }
    }

    /// The compose is NOT open when the clean-up starts and opens inside its write: ahead of every
    /// session's check, or once a session's deletion is already staged. Either way nothing is deleted.
    @Test("A compose that opens while the clean-up runs keeps its chat turns",
          arguments: [LateComposeRegistrationHook.Trigger.firstChatTurnStatement, .chatTurnDelete])
    func composeOpeningInsideTheWriteKeepsItsTurns(trigger: LateComposeRegistrationHook.Trigger) throws {
        let opening = "new:a-opens-meanwhile"
        let hook = LateComposeRegistrationHook(draftId: opening, trigger: trigger)
        let fixture = try twoSessions(hook, first: opening, second: "new:b-never-opened")
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        defer { DraftSessionRegistry.shared.unregister(opening) }
        #expect(!DraftSessionRegistry.shared.isActive(opening), "precondition: not open when the clean-up starts")
        hook.arm()

        let deleted = try DraftStore.deleteOrphanedComposeSessions(dbPool: PrioritizedDatabase(pool: fixture.pool))

        #expect(hook.didFire, "the compose must have opened inside the write")
        #expect(deleted == 0, "a rolled-back clean-up reports nothing")
        #expect(try turns(fixture.pool) == ["first-turn", "second-turn"], "the whole write is rolled back")

        // An open compose must not stop later passes: only an opening does.
        hook.disarm()
        let second = try DraftStore.deleteOrphanedComposeSessions(dbPool: PrioritizedDatabase(pool: fixture.pool))
        #expect(second == 1)
        #expect(try turns(fixture.pool) == ["first-turn"], "the open compose keeps its turns; the other session goes")
    }

    /// Closing saves the draft behind this write, so its turns must still be there when it lands.
    @Test("A compose that closes while the clean-up runs keeps its chat turns")
    func composeClosingInsideTheWriteKeepsItsTurns() throws {
        let closing = "new:a-closes-meanwhile"
        let hook = LateComposeRegistrationHook(draftId: closing, closes: true)
        let fixture = try twoSessions(hook, first: closing, second: "new:b-never-opened")
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        DraftSessionRegistry.shared.register(closing)
        hook.arm()

        let deleted = try DraftStore.deleteOrphanedComposeSessions(dbPool: PrioritizedDatabase(pool: fixture.pool))

        #expect(hook.didFire && !DraftSessionRegistry.shared.isActive(closing), "it closed inside the write")
        #expect(deleted == 1)
        #expect(try turns(fixture.pool) == ["first-turn"])
    }

    // MARK: - The generation counter's own contract

    /// The starvation guard, asserted directly on the counter rather than only
    /// through a sweep: **only `register` moves it.** If `unregister` or any read
    /// bumped it, a steady state with one compose open would trip every eviction
    /// forever.
    @Test("Only register advances the registration generation")
    func onlyRegisterAdvancesTheGeneration() {
        let registry = DraftSessionRegistry.shared
        let draftId = "new:generation-probe-\(UUID().uuidString)"

        let start = registry.registrationGeneration()
        _ = registry.isActive(draftId)
        _ = registry.snapshot()
        _ = registry.activeComposeSessionIds()
        registry.unregister(draftId)          // spurious, id not present
        #expect(registry.registrationGeneration() == start,
                "reads and unregisters must not advance the generation, or eviction starves")

        registry.register(draftId)
        let afterRegister = registry.registrationGeneration()
        #expect(afterRegister != start, "a compose opening must be observable to an in-flight sweep")

        registry.unregister(draftId)
        #expect(registry.registrationGeneration() == afterRegister,
                "closing a compose must not advance the generation")
    }
}
