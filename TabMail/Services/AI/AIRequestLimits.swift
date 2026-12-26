/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import CryptoKit
import Foundation
import Synchronization

/// The limits every AI request of this process obeys, whichever `BackendClient` sends it (ios#1969). In memory only.
///
/// - A bring-your-own-key tier config (provider, model and key) the provider rejected (`byok_key_rejected`): an
///   automatic request whose bundle carries it is not sent (an entry of `BackfillAIQueue` only when it runs on that
///   config), and the AI queue holds its jobs, until the key or the model changes, the same config is answered again without the rejection, or the user leaves Settings > API Keys. A
///   request the user starts is still sent, and shows its own error. Only a digest of the config is kept, never the key.
/// - The provider's own limit on such a config, or no credit left (`byok_rate_limited`, ios#1984): no automatic request
///   goes out with it before the wait the provider named has passed, or, when it named none, `BackfillAIQueue`'s
///   doubling wait. After the wait ONE automatic request goes first; the others follow once the provider answers one
///   with that config without an error. It counts by the clock and belongs to the config, so another key, model or
///   provider, or TabMail's own models, is never held.
/// - The backend's rate limit: after a 429, no automatic request is sent before its `Retry-After` has passed
///   (`SyncConfig.llmRateLimitFallbackSeconds` when it names none).
final class AIRequestLimits: Sendable {
    static let shared = AIRequestLimits()

    /// Set only around an AI queue job's body (`ActiveAIQueue.executeJob`) and an entry of `BackfillAIQueue` (`dispatch`):
    /// the automatic requests. Only such a request is refused with a held key or under the provider's limit, waits out
    /// another request's 429, and gives up on its own first-round 429 (`BackendClient.sendCompletions` / `sendCompletionsWithTools`). Every other request is one the
    /// user started (opening a message or its summary's Retry, Compose's recompute, the summary of a sent email), so a
    /// path nobody listed is never refused. A task-local reaches the job's structured children and its `Task {}`s but
    /// not a `Task.detached`; no job sends from one.
    @TaskLocal static var queueJob = false
    /// The tier config (`BYOKConfig`) the backend runs the current automatic request on. Background unless the job says
    /// otherwise (`ActiveAIQueue.AIJob.JobType.byokTier`, the one place that does).
    @TaskLocal static var queueTier = "background"

    private struct State {
        var rejectedConfigs: Set<String> = []
        var rateLimitedUntil: Date = .distantPast
        /// By config digest.
        var providerLimits: [String: ProviderLimit] = [:]
    }

    private struct ProviderLimit {
        var until: Date
        /// When the newest wait began: an answer to a request sent before it says nothing about the limit.
        var since: Date
        /// How many waits in a row the provider named no time for; it only makes the next one longer.
        var unnamedWaits = 0
        /// The one request that goes first after the wait is out.
        var trying = false
    }

    /// Where an automatic request with some bundle stands under the provider's own limit.
    enum ProviderTurn: Equatable {
        case open
        /// Not before this time; nil while the one request that goes first is out.
        case held(until: Date?)
        /// The wait has passed: one request may go.
        case firstTry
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
    /// go of a rejected key, only in the config of the tier it names. An answer naming no BYOK tier
    /// (TabMail's own models answered) proves nothing about a key and lets nothing go. A `byok_rate_limited` starts or
    /// extends the provider's limit on the same configs, `retryAfter` being the wait it named, in seconds; only an answer without
    /// an error (`error`, `errorCode`), to a request sent (`sentAt`) after the wait began, ends that limit: the backend
    /// names the tier also when it could not reach the provider, or the provider failed.
    func noteAnswer(error: String? = nil, errorCode: String?, tier: String?, byok: BYOKConfig?, retryAfter: Int? = nil,
                    sentAt: Date = Date(), now: Date = Date()) {
        guard let byok else { return }
        let named = Self.config(of: byok, tier: tier)
        if Self.queueJob, let tier, tier != Self.queueTier {
            BackgroundSyncLogger.logAIProcessing("[AILimits] automatic request answered on tier \(tier), expected \(Self.queueTier): JobType.byokTier is out of date")
        }
        if errorCode == "byok_rate_limited" {
            for digest in (named.map { [$0] } ?? Self.configs(of: byok)).map(Self.digest) {
                noteProviderLimit(digest, retryAfter: retryAfter, now: now)
            }
        } else if let named, errorCode == nil, (error ?? "").isEmpty {
            let digest = Self.digest(named)
            state.withLock { state in
                guard let limit = state.providerLimits[digest], limit.since <= sentAt else { return }
                state.providerLimits[digest] = nil
            }
        }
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

    /// Whether the provider rejected the key of a tier config `byok` carries: `tier`'s, or with no tier any of them. No
    /// config (TabMail's own models answer) never is.
    func isRejected(_ byok: BYOKConfig?, tier: String? = nil) -> Bool {
        guard let byok else { return false }
        let held = state.withLock { $0.rejectedConfigs }
        guard !held.isEmpty else { return false }
        let configs = tier.map { [Self.config(of: byok, tier: $0)].compactMap(\.self) } ?? Self.configs(of: byok)
        return configs.contains { held.contains(Self.digest($0)) }
    }

    /// Whether any config is held: a cheap check before reading the current bundle from the keychain.
    var hasRejectedBYOK: Bool { state.withLock { !$0.rejectedConfigs.isEmpty } }

    /// Lets every held config go: the user has been to Settings > API Keys (a re-saved key, or a fix at the provider).
    func clearBYOKRejections() {
        state.withLock { $0.rejectedConfigs.removeAll() }
    }

    private func noteProviderLimit(_ digest: String, retryAfter: Int?, now: Date) {
        let wait = state.withLock { state -> TimeInterval in
            var limit = state.providerLimits[digest] ?? ProviderLimit(until: .distantPast, since: now)
            if let retryAfter {
                limit.until = max(limit.until, now.addingTimeInterval(TimeInterval(retryAfter)))
            } else if limit.until <= now {
                // Requests sent before the wait began are answered during it: together they count once.
                limit.until = now.addingTimeInterval(BackfillAIQueue.delay(limit.unnamedWaits))
                limit.unnamedWaits += 1
            }
            limit.since = now
            state.providerLimits[digest] = limit
            return limit.until.timeIntervalSince(now)
        }
        BackgroundSyncLogger.logAIProcessing("[AILimits] BYOK provider limit: automatic AI waits \(String(format: "%.1f", wait))s")
    }

    /// The identity of the config `tier` runs on; nil when the bundle has none, so TabMail's own models answer.
    static func digest(of byok: BYOKConfig?, tier: String) -> String? {
        byok.flatMap { config(of: $0, tier: tier) }.map(digest)
    }

    private static func turn(_ limit: ProviderLimit?, now: Date) -> ProviderTurn {
        guard let limit else { return .open }
        if limit.until > now { return .held(until: limit.until) }
        return limit.trying ? .held(until: nil) : .firstTry
    }

    /// Whether any provider limit is on: a cheap check before reading the current bundle from the keychain.
    var hasProviderLimit: Bool { state.withLock { !$0.providerLimits.isEmpty } }

    func providerTurn(_ byok: BYOKConfig?, tier: String = queueTier, now: Date = Date()) -> ProviderTurn {
        guard let digest = Self.digest(of: byok, tier: tier) else { return .open }
        return Self.turn(state.withLock { $0.providerLimits[digest] }, now: now)
    }

    /// Lets an automatic request go out with `byok`, or refuses it under the provider's limit. True when it is the one
    /// that goes first: it then calls `endFirstTry` when it is over, answered or not.
    func takeProviderTurn(_ byok: BYOKConfig?, tier: String = queueTier, now: Date = Date()) throws -> Bool {
        guard let digest = Self.digest(of: byok, tier: tier) else { return false }
        return try state.withLock { state in
            switch Self.turn(state.providerLimits[digest], now: now) {
            case .open: return false
            case .held(let until): throw BYOKRateLimitedError(until: until)
            case .firstTry:
                state.providerLimits[digest]?.trying = true
                return true
            }
        }
    }

    func endFirstTry(_ byok: BYOKConfig?, tier: String = queueTier) {
        guard let digest = Self.digest(of: byok, tier: tier) else { return }
        state.withLock { $0.providerLimits[digest]?.trying = false }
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

/// An automatic AI request not sent, or answered, under the provider's own limit on the bundle's key.
struct BYOKRateLimitedError: Error, LocalizedError {
    /// When the wait the provider named, or the shared limit's, ends; nil when not known.
    let until: Date?
    var errorDescription: String? { "Your API key's provider is limiting requests" }
}

extension CompletionsResponse {
    /// Why the provider of the user's own key refused this request, when the key or its limit is the reason: nothing
    /// the asking job did.
    var ownKeyRefusal: (any Error)? {
        switch error_code {
        case "byok_key_rejected": BYOKKeyRejectedError()
        case "byok_rate_limited":
            BYOKRateLimitedError(until: retry_after_seconds.map { Date().addingTimeInterval(TimeInterval($0)) })
        default: nil
        }
    }
}
