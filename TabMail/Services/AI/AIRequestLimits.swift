/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import CryptoKit
import Foundation
import Synchronization

/// The limits every AI request of this process obeys, whichever `BackendClient` sends it (ios#1969). In memory only.
///
/// - A bring-your-own-key tier config (provider, model and key) the provider rejected (`byok_key_rejected`): an
///   automatic request whose bundle carries it is not sent, and the AI queue holds its jobs, until the key or the model
///   changes, the same config is answered again without the rejection, or the user leaves Settings > API Keys. A
///   request the user starts is still sent, and shows its own error. Only a digest of the config is kept, never the key.
/// - The backend's rate limit: after a 429, no automatic request is sent before its `Retry-After` has passed
///   (`SyncConfig.llmRateLimitFallbackSeconds` when it names none).
final class AIRequestLimits: Sendable {
    static let shared = AIRequestLimits()

    /// Set only around an AI queue job's body (`ActiveAIQueue.executeJob`): the one source of automatic requests.
    /// Only such a request is refused with a held key, waits out another request's 429, and gives up on its own
    /// first-round 429 (`BackendClient.sendCompletions` / `sendCompletionsWithTools`). Every other request is one the
    /// user started (opening a message or its summary's Retry, Compose's recompute, the summary of a sent email), so a
    /// path nobody listed is never refused. A task-local reaches the job's structured children and its `Task {}`s but
    /// not a `Task.detached`; no job sends from one.
    @TaskLocal static var queueJob = false

    private struct State {
        var rejectedConfigs: Set<String> = []
        var rateLimitedUntil: Date = .distantPast
    }

    private let state = Mutex(State())

    /// A tier config's identity without its key: SHA-256 of the provider, model and key.
    static func digest(_ config: BYOKTierConfig) -> String {
        let bytes = Data([config.provider, config.model, config.api_key].joined(separator: "\u{0}").utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// The tier config of the tier an answer names (`byok_tier`); nil when it names none of the bundle's tiers.
    private static func config(of byok: BYOKConfig, tier: String?) -> BYOKTierConfig? {
        switch tier {
        case "background": return byok.background
        case "interactive": return byok.interactive
        default: return nil
        }
    }

    /// Every tier config `byok` carries.
    private static func configs(of byok: BYOKConfig) -> [BYOKTierConfig] {
        [byok.background, byok.interactive].compactMap { $0 }
    }

    /// Records an answer to a request that carried `byok`. A `byok_key_rejected` holds the config of the tier the
    /// answer names, or every config the bundle carries when it names none of them (fail closed). Any other answer lets
    /// go only the config of the tier it names: the provider answered with that key. An answer naming no BYOK tier
    /// (TabMail's own models answered) proves nothing about a key and lets nothing go.
    func noteAnswer(errorCode: String?, tier: String?, byok: BYOKConfig?) {
        guard let byok else { return }
        let named = Self.config(of: byok, tier: tier)
        if errorCode == "byok_key_rejected" {
            let digests = (named.map { [$0] } ?? Self.configs(of: byok)).map(Self.digest)
            guard !digests.isEmpty else { return }
            state.withLock { $0.rejectedConfigs.formUnion(digests) }
            BackgroundSyncLogger.logAIProcessing("[AILimits] BYOK key rejected: automatic AI held until the key or model changes")
        } else if let named {
            let digest = Self.digest(named)
            let released = state.withLock { $0.rejectedConfigs.remove(digest) != nil }
            if released { BackgroundSyncLogger.logAIProcessing("[AILimits] BYOK key answered again: automatic AI resumes") }
        }
    }

    /// Whether `byok` carries a tier config whose key the provider rejected. No bundle (TabMail's models) never does.
    func isRejected(_ byok: BYOKConfig?) -> Bool {
        guard let byok else { return false }
        let held = state.withLock { $0.rejectedConfigs }
        guard !held.isEmpty else { return false }
        return Self.configs(of: byok).contains { held.contains(Self.digest($0)) }
    }

    /// Whether any config is held: a cheap check before reading the current bundle from the keychain.
    var hasRejectedBYOK: Bool { state.withLock { !$0.rejectedConfigs.isEmpty } }

    /// Lets every held config go: the user has been to Settings > API Keys (a re-saved key, or a fix at the provider).
    func clearBYOKRejections() {
        state.withLock { $0.rejectedConfigs.removeAll() }
    }

    /// The backend answered 429; `retryAfter` is its `Retry-After` in seconds, when it named one.
    func noteRateLimited(retryAfter: TimeInterval?, now: Date = Date()) {
        let until = now.addingTimeInterval(retryAfter ?? SyncConfig.llmRateLimitFallbackSeconds)
        state.withLock { $0.rateLimitedUntil = max($0.rateLimitedUntil, until) }
        BackgroundSyncLogger.logAIProcessing("[AILimits] 429: automatic AI requests wait \(String(format: "%.1f", until.timeIntervalSince(now)))s")
    }

    /// How long a request must still wait for the backend's rate limit, 0 when it may be sent.
    func rateLimitWait(now: Date = Date()) -> TimeInterval {
        max(0, state.withLock { $0.rateLimitedUntil }.timeIntervalSince(now))
    }

    /// Waits until a request may be sent under the backend's rate limit.
    func waitOutRateLimit() async throws {
        while true {
            let wait = rateLimitWait()
            guard wait > 0 else { return }
            try await Task.sleep(for: .seconds(wait))
        }
    }
}

/// An automatic AI request not sent: the provider rejected the key of the bring-your-own-key bundle it would carry.
struct BYOKKeyRejectedError: Error, LocalizedError {
    var errorDescription: String? { "Your API key was rejected by its provider" }
}
