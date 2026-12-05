/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// ios#1757: an open's body is not slower now that the thread's read starts with it, measured on the
/// mail-sized proof store (`DBProof.prepareBase`, 105k headers), median of `opens` opens each.
///
/// Measured from the open's start, on the main actor, where the screens read them:
/// - the email screen: the body (`messageBody`), the email (`message`), the thread's emails
///   (`hasLoadedThread`), for an open as `MessageDetailView` makes it;
/// - the chat read before the slide (`ChatThreadOpened.read`) and the body after it: the chat shows
///   its body once both are in.
///
/// Runs only with `TEST_RUNNER_TABMAIL_DB_PROOF_DIR` set; the report is `<dir>/chat-open-body-timing.txt`.
/// Uses only code that predates the change, so the same file measures the code before it.
@Suite("Open timing on the proof store (ios#1757)", .serialized, .processGlobalState,
       .enabled(if: DBProof.outputDirectory != nil))
@MainActor
struct ChatOpenBodyTimingProofTests {
    nonisolated private static let opens = 10
    /// Other emails added to each opened email's thread.
    nonisolated private static let threadSize = 4
    /// A body the size of an ordinary HTML email.
    nonisolated private static let bodyHTML = "<p>" + String(repeating: "Lorem ipsum dolor sit amet. ", count: 700) + "</p>"

    private static func ms(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private static func line(_ label: String, _ values: [Double]) -> String {
        let samples = values.map { String(format: "%.1f", $0) }.joined(separator: " ")
        return String(format: "%@: median %.1f ms (min %.1f, max %.1f) [%@]",
                      label, median(values), values.min() ?? .nan, values.max() ?? .nan, samples)
    }

    /// Waits for `condition` on the main actor, as a view observing it would see it change.
    private static func until(_ condition: @escaping @MainActor () -> Bool) async {
        for await met in Observations({ @MainActor in condition() }) where met { break }
    }

    @Test("Tap to body on the email screen and in the chat, median of the opens")
    func openTiming() async throws {
        let root = try #require(DBProof.outputDirectory)
        let databaseDirectory = root.appendingPathComponent("chat-open-body-timing-db", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        let base = try DBProof.prepareBase(in: databaseDirectory)
        // The installed store is a copy in a test fixture directory of its own (a direct child of
        // the temporary directory, as the teardown requires); the base stays for the next run.
        let installDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: installDirectory, withIntermediateDirectories: true)
        let installed = installDirectory.appendingPathComponent("t.sqlite")
        try FileManager.default.copyItem(at: base, to: installed)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: installed.path, configuration: config)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDatabase; return prev
        }
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: installDirectory) }

        // The emails to open: inbox emails with their bodies, spread over the inbox, each given a
        // thread of its neighbours (replies to it).
        let count = Self.opens * 2 + 1
        let ids: [String] = try await pool.write { db in
            let inbox = try String.fetchAll(db, sql: """
                SELECT id FROM messageHeader
                WHERE isInInbox = 1 AND headerComplete = 1 AND bodyComplete = 1 AND rfc822MessageId IS NOT NULL
                ORDER BY date DESC
                """)
            let stride = max(1, inbox.count / (count * (Self.threadSize + 1)))
            var chosen: [String] = []
            var index = 0
            while chosen.count < count, index + Self.threadSize < inbox.count {
                let opened = inbox[index]
                chosen.append(opened)
                let rfc = try String.fetchOne(db, sql: "SELECT rfc822MessageId FROM messageHeader WHERE id = ?",
                                              arguments: [opened])
                for member in inbox[(index + 1)...(index + Self.threadSize)] {
                    try db.execute(sql: "UPDATE messageHeader SET inReplyTo = ? WHERE id = ?", arguments: [rfc, member])
                }
                try MessageBody(contentKey: ContentKey(rawValue: opened), htmlContent: Self.bodyHTML).insert(db)
                index += stride * (Self.threadSize + 1)
            }
            return chosen
        }
        try #require(ids.count == count, "control: \(count) emails to open, found \(ids.count)")
        guard ids.count == count else { return }

        // One open first, not counted: the first read of the store warms its pages.
        let warm = MessageDetailViewModel(messageId: ids[0])
        await warm.loadBody()

        var screenMessage: [Double] = []
        var screenBody: [Double] = []
        var screenThread: [Double] = []
        for id in ids[1...Self.opens] {
            let viewModel = MessageDetailViewModel(messageId: id)
            let start = ContinuousClock.now
            let load = Task { await viewModel.loadBody() }
            await Self.until { viewModel.message != nil }
            screenMessage.append(Self.ms(since: start))
            await Self.until { viewModel.messageBody != nil }
            screenBody.append(Self.ms(since: start))
            await Self.until { viewModel.hasLoadedThread }
            screenThread.append(Self.ms(since: start))
            await load.value
        }

        var chatSlide: [Double] = []
        var chatBody: [Double] = []
        for id in ids[(Self.opens + 1)...] {
            let start = ContinuousClock.now
            let opened = await ChatThreadOpened.read(messageId: id)
            chatSlide.append(Self.ms(since: start))
            await Self.until { opened.viewModel.messageBody != nil }
            chatBody.append(Self.ms(since: start))
        }

        let report = [
            "ios#1757 open timing, proof store (\(Self.opens) opens each, thread of \(Self.threadSize + 1) emails, body \(Self.bodyHTML.utf8.count) bytes)",
            Self.line("email screen: email", screenMessage),
            Self.line("email screen: body", screenBody),
            Self.line("email screen: thread's emails", screenThread),
            Self.line("chat: read before the slide ends", chatSlide),
            Self.line("chat: body in (shown once the read has ended too)", chatBody),
        ].joined(separator: "\n")
        try report.write(to: root.appendingPathComponent("chat-open-body-timing.txt"), atomically: true, encoding: .utf8)
        print(report)
    }
}
