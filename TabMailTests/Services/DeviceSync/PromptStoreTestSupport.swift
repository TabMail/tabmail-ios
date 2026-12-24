/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
@testable import TabMail

/// Holds the prompt store's semaphore from a task of its own until `end()`, as a slow caller would.
@MainActor
final class PromptStoreHolder {
    private let task: Task<Void, Error>
    private let release: AsyncStream<Void>.Continuation

    init(_ store: PromptStore) async {
        let (released, release) = AsyncStream<Void>.makeStream()
        let (taken, took) = AsyncStream<Void>.makeStream()
        self.release = release
        task = Task { @MainActor in
            defer { took.finish() }
            try await store.withPromptStore("test holder") { _ in
                took.yield()
                for await _ in released { break }
            }
        }
        for await _ in taken { break }
    }

    func end() async throws {
        release.yield()
        try await task.value
    }
}

/// What the tests leave in the prompt store of the test host, removed again: every bullet whose text
/// carries the test's tag, deleted by the labels the store shows for it (DS-DISPLAYED).
@MainActor
enum PromptStoreTestCleanup {
    static func remove(tag: String, from store: PromptStore) async {
        for section in PromptSection.allCases {
            for shown in store.shown(section) where shown.text.contains(tag) {
                _ = await store.edit("test cleanup") { try $0.deleteShown(shown, from: section) }
            }
        }
    }

    /// A tag no other test's text carries.
    /// Letters only: the privacy filter hides a tag that is all digits.
    static func tag() -> String {
        "fx-" + String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
    }
}

/// A `bullet_state` message from a peer the store has never seen, carrying one KB bullet.
enum ForeignBulletMessage {
    nonisolated(unsafe) private static var sequence = 0

    @MainActor
    static func kb(_ text: String) -> String {
        sequence += 1
        let name = String(format: "f0f0%04x%08x", Int.random(in: 0...0xFFFF), sequence)
        let sender = String(format: "e1e1%04x%08x", Int.random(in: 0...0xFFFF), sequence)
        let snap = String(format: "%016x", sequence)
        return #"{"type":"bullet_state","v":1,"field":"kb","sender":"\#(sender)","snap":"\#(snap)","part":1,"parts":1,"bullets":[["","\#(text)","\#(name)",1]],"seen":{"\#(name)":1}}"#
    }

    /// One part of a snapshot of two bullets (texts `first` and `second`): part 1 holds the first bullet,
    /// part 2 the second. `sender` and `snap` are 16 lowercase hex digits; the bullets' names derive from
    /// `snap`, so both parts agree on them and on the seen map.
    static func kbPart(_ part: Int, first: String, second: String, sender: String, snap: String) -> String {
        let one = "a1a1" + snap.suffix(12)
        let two = "a2a2" + snap.suffix(12)
        let text = part == 1 ? first : second
        let name = part == 1 ? one : two
        return #"{"type":"bullet_state","v":1,"field":"kb","sender":"\#(sender)","snap":"\#(snap)","part":\#(part),"parts":2,"bullets":[["","\#(text)","\#(name)",1]],"seen":{"\#(one)":1,"\#(two)":1}}"#
    }
}

/// Holds a database pool's only reader until `release()`, so a build that reads the database after that waits there:
/// a reminder build part-way through while a test switches the demo. The pool must be made with
/// `maximumReaderCount = 1`. The wait is not under the reminder map's lock, which a switch takes.
final class DatabaseReaderGate: Sendable {
    private final class Progress: Sendable {
        let value = Mutex((held: false, finished: false, timedOut: false))
    }

    private let progress = Progress()
    private let gate = DispatchSemaphore(value: 0)

    init(_ pool: DatabasePool) {
        DispatchQueue.global().async { [progress, gate] in
            try? pool.read { _ in
                progress.value.withLock { $0.held = true }
                let timedOut = gate.wait(timeout: .now() + 30) == .timedOut
                progress.value.withLock { $0.timedOut = timedOut }
            }
            progress.value.withLock { $0.finished = true }
        }
    }

    /// True once the reader is taken.
    func waitUntilHeld() async -> Bool { await poll { $0.held } }

    /// True when the 30 s limit, not `release()`, let the reader go: something
    /// waited on the held reader that long (a main-thread read, for one).
    var timedOut: Bool { progress.value.withLock { $0.timedOut } }

    func release() async {
        gate.signal()
        _ = await poll { $0.finished }
    }

    private func poll(_ done: ((held: Bool, finished: Bool, timedOut: Bool)) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if progress.value.withLock({ done($0) }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
