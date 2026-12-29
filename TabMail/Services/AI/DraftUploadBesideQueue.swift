/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Synchronization

/// A draft with a big file can take minutes to upload on a slow line (#2317). The action queue waits for it only as
/// long as for any action (`SyncConfig.pendingOperationTimeoutSeconds`); the upload goes on to its end by itself, as a
/// slow send does. Its action stays queued until a later round finds the draft uploaded.
enum DraftUploadBesideQueue {
    /// The accounts with a running upload. One at a time: Outlook takes four requests at once per mailbox, and several
    /// slow drafts could keep all of them from the sync.
    private static let accounts = Mutex<Set<String>>([])

    static func isRunning(for accountId: String) -> Bool { accounts.withLock { $0.contains(accountId) } }

    /// Runs `upload` and waits for it. A caller that is cancelled stops waiting and leaves the upload alone.
    static func run<Result: Sendable>(
        for accountId: String, _ upload: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        accounts.withLock { _ = $0.insert(accountId) }
        let (waiting, ended) = AsyncStream<Void>.makeStream()
        let running = Task {
            defer {
                accounts.withLock { _ = $0.remove(accountId) }
                ended.finish()
            }
            // The caller's moment to have an answer by doesn't bind an upload that outlives its wait.
            return try await HTTPDeadline.$current.withValue(nil) { try await upload() }
        }
        for await _ in waiting {}
        guard Task.isCancelled else { return try await running.value }
        // Its action and the account's other drafts go on at once. After a failure they wait for the next round:
        // started from here, a line that keeps breaking would be sent the same file without end. The deadline of the
        // round that asked for the upload is long over, and doesn't bind the new one.
        Task {
            guard (try? await running.value) != nil else { return }
            await HTTPDeadline.$current.withValue(nil) { await AccountManager.shared.drainPendingQueue() }
        }
        throw CancellationError()
    }
}
