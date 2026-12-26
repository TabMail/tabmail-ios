/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// However often an email's AI request has failed, the queue waits before it asks again (ios#2254).
@Suite("The pause between an email's AI tries", .serialized, .processGlobalState)
struct ActiveAIQueueRetryPauseTests {
    @Test("1, 2, 4, 8 and 16 seconds, then 30 after each of 200 failures in a row", .timeLimit(.minutes(1)))
    func everyFailureKeepsThePause() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        _ = try FolderEpochTestFixture.makeAccount(id: "retry-pause", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "retry-pause", path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "retry-pause-1", subject: "Plans", from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "retry-pause:INBOX",
            accountId: "retry-pause", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<retry-pause-1@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        let email = header
        try await pool.write { try email.insert($0) }

        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        await queue.enqueue(headerId: email.id, accountId: email.accountId, windowExempt: true)
        let first: [TimeInterval] = [1, 2, 4, 8, 16]
        var wrong: [String] = []
        for failure in 1...200 {
            let jobs = await queue.takePendingIntoFlightForTesting()
            let summary = try #require(jobs.first { $0.jobType == .summary }, "the email was dropped after \(failure - 1) failures")
            let before = Date()
            for job in jobs { await queue.finishInFlightWithNotificationsOffForTesting(job) }  // nothing written: it failed
            let next = await queue.nextTryForTesting(summary)
            let pause = next?.timeIntervalSince(before) ?? -1
            let expected = failure <= first.count ? first[failure - 1] : 30
            if pause < expected || pause > expected + 5 { wrong.append("\(failure): \(pause)") }
        }
        #expect(wrong.isEmpty, "failure and its pause: \(wrong.prefix(5)), \(wrong.count) in all")
        await queue.cancelAllInFlight()
        await queue.clearForTesting()
    }
}
