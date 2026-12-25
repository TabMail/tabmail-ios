/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Describes the current phase of a foreground sync for UI feedback.
enum SyncPhase: Equatable {
    case checking
    case downloading(Int)

    var displayText: String {
        switch self {
        case .checking: return "Checking for mail..."
        case .downloading(let count): return "Downloading \(count) email\(count == 1 ? "" : "s")..."
        }
    }

    /// Phase ordering for aggregation: highest phase wins across concurrent accounts.
    var priority: Int {
        switch self {
        case .checking: return 1
        case .downloading: return 2
        }
    }
}

/// Thin @Observable shell for SwiftUI views.
/// Holds only the properties that SwiftUI needs to observe.
/// AccountManager publishes to this when state changes.
@Observable
@MainActor
final class AccountManagerState {
    static let shared = AccountManagerState()

    /// Account IDs that failed authentication (shown in Settings auth error badges).
    var authFailedAccounts: Set<String> = []

    /// Per-account backfill progress for progress bars. Throttled to 1Hz.
    var backfillProgressByAccount: [String: BackfillProgress] = [:]

    /// User-requested fast sync mode (not persisted — resets on app restart).
    var fastSyncModeActive = false

    /// True when ActiveBodyQueue has pending items. Drives sidebar indexing indicator.
    var isBodyFetchActive = false

    /// Aggregated sync phase across all accounts for UI display. Nil when not syncing.
    /// Derived from per-account phases: highest phase wins, download counts sum.
    var syncPhase: SyncPhase?

    /// Per-account sync phases (internal, drives the aggregated syncPhase).
    private var accountSyncPhases: [String: SyncPhase] = [:]

    /// Update sync phase for a specific account and recompute aggregate.
    func setSyncPhase(_ phase: SyncPhase?, forAccount accountId: String) {
        // Only the enum is captured before the mutation; the `split` and
        // `String(describing:)` render inside `logDebug`'s autoclosure, so a
        // locked gate pays nothing on this main-actor, per-transition path (#72).
        let oldPhase = syncPhase
        if let phase {
            accountSyncPhases[accountId] = phase
        } else {
            accountSyncPhases.removeValue(forKey: accountId)
        }
        recomputeSyncPhase()
        BackgroundSyncLogger.logDebug("[SyncPhaseMut] setSyncPhase(\(Self.describe(phase))) acct=\(accountId.split(separator: "@").first.map(String.init) ?? accountId) → agg \(Self.describe(oldPhase))→\(Self.describe(syncPhase)) (perAccount=\(accountSyncPhases.count))")
    }

    /// Clear all per-account phases (called when sync cycle ends).
    func clearSyncPhases() {
        let oldPhase = syncPhase
        let perAccount = accountSyncPhases.count
        accountSyncPhases.removeAll()
        syncPhase = nil
        BackgroundSyncLogger.logDebug("[SyncPhaseMut] clearSyncPhases() → agg \(Self.describe(oldPhase))→nil (cleared \(perAccount) per-account)")
    }

    private static func describe(_ phase: SyncPhase?) -> String {
        phase.map { String(describing: $0) } ?? "nil"
    }

    private func recomputeSyncPhase() {
        guard !accountSyncPhases.isEmpty else {
            syncPhase = nil
            return
        }
        // Sum download counts across all accounts in downloading phase
        let totalDownloads = accountSyncPhases.values.reduce(0) { sum, phase in
            if case .downloading(let count) = phase { return sum + count }
            return sum
        }
        // Highest priority phase wins
        let maxPriority = accountSyncPhases.values.map(\.priority).max() ?? 0
        if maxPriority == 2 {
            syncPhase = .downloading(totalDownloads)
        } else {
            syncPhase = .checking
        }
    }

    /// Timestamp of the last successful header sync. Nil if no sync has completed yet.
    /// This is the source of the inbox "Updated … ago" subtitle — marking it in the
    /// boot timeline shows EXACTLY when the freshness indicator resets vs. stays stale.
    var lastSyncCompletedAt: Date? {
        didSet {
            BackgroundSyncLogger.logDebug("[SyncPhaseMut] lastSyncCompletedAt = \(lastSyncCompletedAt.map { "\(Int(Date().timeIntervalSince($0)))s ago" } ?? "nil")")
            BootProfiler.mark("✓ 'Updated … ago' RESET (lastSyncCompletedAt = now)")
        }
    }

    /// True when the most recent sync attempt failed (connectivity, timeout, etc.).
    /// Reset to false on next successful sync.
    var lastSyncFailed = false {
        didSet {
            BackgroundSyncLogger.logDebug("[SyncPhaseMut] lastSyncFailed = \(lastSyncFailed)")
            BootProfiler.mark("'Last updated' subtitle: lastSyncFailed = \(lastSyncFailed)")
        }
    }

    /// The inbox-wide sync failure banner line, or `nil`. Only ever one of
    /// `InboxErrorBanner`'s fixed lines; never text derived from an error.
    var syncErrorBanner: String?

    /// What the generic inbox banner means, stated once for its only two writers
    /// (`finishSyncRun` and `failRefresh`):
    ///
    /// The generic banner (any of its fixed lines) is raised only by a user-started refresh that failed
    /// with an error that counts (`InboxErrorBanner.countsAsFailure`). A failed
    /// refresh never clears it. It is cleared only by a run that covered every
    /// active account and had no counted failure; scheduler and background polls
    /// clear it this way too, so recovery heals it without a gesture, and they
    /// never raise it. Sign-in errors (a refused credential, a failed token
    /// refresh) never count, for raising or for clearing: the sign-in mark and
    /// its own "Sign in again" banner carry them. Polls, which know each failing
    /// account, also do not count any failure of an account marked
    /// sign-in-needed; a refresh judges each account's error by its kind alone,
    /// so a marked account's other (non-sign-in) error on a refresh still raises.
    ///
    /// A run that did not fail as a whole (every poll, and a refresh that
    /// succeeded) ends here. It never raises.
    /// - `coverage`: whether the run covered every active account.
    /// - `countedFailure`: an account in the run failed with an error that
    ///   counts, not being marked sign-in-needed (`InboxErrorBanner.countsAsFailure`).
    /// - `completed`: whether this run advances `lastSyncCompletedAt`.
    func finishSyncRun(coverage: SyncRunCoverage, countedFailure: Bool, completed: Bool) {
        if coverage == .full && !countedFailure {
            syncErrorBanner = nil
        }
        if completed {
            lastSyncCompletedAt = Date()
        }
    }

    /// A user-started refresh failed. It raises the banner with `line` (one of
    /// `InboxErrorBanner.allLines`) when its error counts, `nil` when it does
    /// not, and never clears it (see `finishSyncRun` for the banner's meaning).
    func failRefresh(line: String?) {
        if let line {
            syncErrorBanner = line
        }
    }

    private init() {}
}

/// Whether a sync run covered every active account (`full`) or only some
/// (`partial`: one account, or the folders of some accounts).
enum SyncRunCoverage: Sendable, Equatable {
    case full
    case partial
}

/// The inbox error banner's copy and the decision of which errors raise it.
///
/// The banner shows only fixed plain lines, never text derived from an error.
/// An error's description is developer text (library renderings, errno dumps,
/// server prose); it stays in the debug-gated logs. This replaces the earlier
/// rule that showed the raw text when debug logging was unlocked.
enum InboxErrorBanner {
    /// The line the banner shows for most failures. Every inbox list carries
    /// `.refreshable`, so pull-to-refresh is genuinely the recovery gesture.
    static let genericMessage = "Unable to refresh mail. Pull to retry."

    /// The line for a mail server that refuses an encrypted connection
    /// (`IMAPTransportSecurityError`: it offers no encryption on the account's
    /// port, or only an outdated one). Pulling again cannot change that, so the
    /// line says where to look instead.
    static let encryptionMessage =
        "TabMail could not open an encrypted connection to your mail server. Check the server and port in Settings."

    /// Every line the banner can show. Tests assert membership in this set.
    static let allLines: Set<String> = [genericMessage, encryptionMessage]

    /// Whether an account's failure counts for the banner
    /// (`AccountManagerState.finishSyncRun`). It does not count when the account
    /// is marked sign-in-needed, when it is a sign-in error, or when it is
    /// temporary (cancellation, a database suspension, `SyncEngine.isTransientError`).
    nonisolated static func countsAsFailure(_ error: Error, accountMarkedSignInNeeded: Bool) -> Bool {
        if accountMarkedSignInNeeded { return false }
        if isSignInError(error) { return false }
        if error is CancellationError { return false }
        if error.isDatabaseSuspensionAbort { return false }
        if SyncEngine.isTransientError(error) { return false }
        return true
    }

    /// A sign-in error: the server refused the credentials, or a token could not
    /// be refreshed. The sign-in mark and its own banner carry these, never the
    /// generic banner; the kind alone decides, with no account lookup.
    nonisolated static func isSignInError(_ error: Error) -> Bool {
        if case ProviderError.authenticationFailed = error { return true }
        if case AuthError.refreshFailed = error { return true }
        if let classified = error as? any ProviderClassifiedError, classified.isSignInRefusal { return true }
        return false
    }

    /// The banner line a sync or page-load failure raises, or `nil` for none.
    ///
    /// - `nil` for cancellation, a database suspension, a transient refusal
    ///   (HTTP 5xx/429, a temporary IMAP login refusal), and a connection error
    ///   (offline shows no banner).
    /// - `nil` for `AuthError.refreshFailed`: a refused sign-in is told by the
    ///   per-account "sign in again" banner, which reads `authFailedAccounts`.
    /// - `encryptionMessage` for a server that refuses an encrypted connection.
    /// - `genericMessage` for every other error.
    nonisolated static func text(for error: Error) -> String? {
        if error is CancellationError { return nil }
        if error.isDatabaseSuspensionAbort { return nil }
        if error is IMAPTransportSecurityError { return encryptionMessage }
        if case AuthError.refreshFailed = error { return nil }
        if SyncEngine.isTransientError(error) { return nil }
        if SyncEngine.isConnectionError(error) { return nil }
        return genericMessage
    }

    /// The one line for a refresh in which these accounts failed, or `nil` for none. The
    /// encryption line comes first: pulling again cannot change what it is about.
    nonisolated static func line(forRefreshFailures errors: [any Error]) -> String? {
        let lines = errors.filter { countsAsFailure($0, accountMarkedSignInNeeded: false) }.compactMap(text(for:))
        return lines.contains(encryptionMessage) ? encryptionMessage : lines.first
    }
}
