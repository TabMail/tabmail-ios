/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

actor BackendClient {
    // MARK: - LLM Semaphore (concurrency limiter for backend AI calls)

    /// Internal semaphore limiting concurrent LLM API calls.
    /// Matches TB's `_llmSemaphore` in llm.js — counter + FIFO waiter queue.
    /// All `sendCompletions` / `sendCompletionsWithTools` acquire a slot before the HTTP call.
    /// "Direct" variants bypass the semaphore for user-initiated calls (agent chat, inline edit).
    private let llmSemaphore = LLMSemaphore()
    static let clientVersion = Bundle.main.infoDictionary?["TabMailProtocolVersion"] as? String ?? "1.0.0"

    private var baseURL: URL { BackendConfig.apiBaseURL }

    // HTTP calls use sharedEphemeralSession (defined in HTTPProviderRequest.swift).
    // Recreated on session start via resetHTTPSession() to clear stale connections.

    /// Dedicated URLSession for LLM completions with timeoutIntervalForResource.
    /// timeoutIntervalForResource caps the TOTAL request time regardless of bytes received,
    /// preventing stalled connections from holding semaphore slots for 5-16 minutes.
    /// The shared ephemeral session doesn't have this because it serves all HTTP traffic.
    private let llmSession: URLSession

    /// Test seam: inject a mock `URLSession` (e.g. `FakeHTTP.makeSession()`) to drive
    /// the streaming/tool-loop path in unit tests. Production passes nil → the default
    /// ephemeral session with the LLM resource timeout. All other state keeps its
    /// inline defaults, so `BackendClient()` continues to work unchanged.
    /// Maintenance-class LLM session (manual action-rules compaction): same as
    /// llmSession but with the long-op resource cap — a single compaction of a
    /// large user_action.md can legitimately run for minutes. Stall detection
    /// remains the SSE heartbeat watchdog.
    private lazy var llmLongOpSession: URLSession = {
        if let longOpSessionOverride { return longOpSessionOverride }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = SyncConfig.llmLongOpResourceTimeoutSeconds
        return URLSession(configuration: config)
    }()

    /// The injected session also serves the maintenance-class calls, so a manual compaction is testable.
    private let longOpSessionOverride: URLSession?

    /// Whether AI is turned off (Settings → Opt Out of AI), read right before each AI
    /// request is sent (`refuseIfAIOff`). Test seam: production reads the setting itself.
    private let isAIOff: @Sendable () -> Bool

    /// Whether an AI request needs a sign-in to be sent (`refuseWithoutSignIn`). Always in production. Test seam:
    /// a client over an injected session sends without one unless the test asks for the check.
    private let needsSignIn: Bool

    /// The limits every AI request of the process obeys (`AIRequestLimits`). Test seam: production shares one.
    let limits: AIRequestLimits

    /// Where the session's token comes from. Test seam: production shares one.
    private let tokens: TabMailTokenCoordinator

    init(llmSession: URLSession? = nil, isAIOff: @escaping @Sendable () -> Bool = { AIService.isAIOff },
         limits: AIRequestLimits = .shared, needsSignIn: Bool? = nil, tokens: TabMailTokenCoordinator = .shared) {
        self.limits = limits
        self.tokens = tokens
        self.needsSignIn = needsSignIn ?? (llmSession == nil)
        self.llmSession = llmSession ?? {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = SyncConfig.llmResourceTimeoutSeconds
            return URLSession(configuration: config)
        }()
        longOpSessionOverride = llmSession
        self.isAIOff = isAIOff
    }

    // MARK: - AI request dispatch

    /// Every AI request leaves through `aiBytes` or `aiData`, the only users of the LLM
    /// sessions. Each checks the sign-in (`refuseWithoutSignIn`) and the AI setting right before the send, after every wait the
    /// request had (a free slot, the auth token, a rate-limit back-off, the client tools of
    /// the round before), so turning AI off stops an operation at its next request: a
    /// retry, a tool round, a queued job, a dictation chunk. A request already sent is not
    /// recalled, and its answer is used.
    private func refuseIfAIOff() throws {
        guard isAIOff() else { return }
        BackgroundSyncLogger.logAIProcessing("[HTTP] request not sent: AI is turned off")
        throw AIOffError()
    }

    /// An AI request without a token is not sent, whoever asked for it. Read on the request itself: its token is the one
    /// `aiRequestToken` found for it. Signed out, it ends as the server's own refusal would. Signed in, or in the demo, a
    /// token that can't be had now (offline, the sign-in service busy) is a connection failure, which the caller can try again.
    private func refuseWithoutSignIn(_ request: URLRequest) throws {
        guard needsSignIn, request.value(forHTTPHeaderField: "Authorization") == nil else { return }
        let signedOut = isSignedOut
        BackgroundSyncLogger.logAIProcessing("[HTTP] request not sent: \(signedOut ? "nobody is signed in" : "no token now")")
        throw signedOut ? BackendError.unauthorized : URLError(.notConnectedToInternet)
    }

    /// Whether an AI request would be refused for want of a sign-in. The demo has a token of its own.
    nonisolated var isSignedOut: Bool {
        needsSignIn && !DemoModeStore.isDemoActive && TabMailAuthService.signedInUser() == .nobody
    }

    /// A streamed AI request (completions). `session` nil is the default LLM session. Like every AI
    /// request, it never follows a redirect from TabMail's servers (`OwnServerRedirectPolicy`).
    private func aiBytes(for request: URLRequest, session: URLSession? = nil) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try refuseIfAIOff()
        try refuseWithoutSignIn(request)
        return try await (session ?? llmSession).bytes(for: request, delegate: OwnServerRedirectPolicy.shared)
    }

    /// A plain AI request (dictation transcription and its warm-up).
    private func aiData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try refuseIfAIOff()
        try refuseWithoutSignIn(request)
        return try await llmSession.data(for: request, delegate: OwnServerRedirectPolicy.shared)
    }

    // 403 exponential backoff state — shared across all completions requests.
    // When the backend returns 403 (unauthorized/dev-access-denied), we back off
    // exponentially (1s → 2s → 4s → ... → 5min cap) to avoid hammering the server.
    private var forbiddenBackoffUntil: Date = .distantPast
    private var forbiddenBackoffDelay: TimeInterval = 0

    private static let forbiddenInitialDelay: TimeInterval = 1
    private static let forbiddenMaxDelay: TimeInterval = 300 // 5 minutes

    /// Check if we're in a 403 backoff window. Throws `.forbidden` if so.
    private func checkForbiddenBackoff() throws {
        let now = Date()
        if now < forbiddenBackoffUntil {
            let remaining = forbiddenBackoffUntil.timeIntervalSince(now)
            BackgroundSyncLogger.logDebug("[BackendClient] 403 backoff active — \(String(format: "%.0f", remaining))s remaining, skipping request")
            throw BackendError.forbidden
        }
    }

    /// Record a 403 response — escalate the backoff delay.
    private func recordForbidden() {
        if forbiddenBackoffDelay == 0 {
            forbiddenBackoffDelay = Self.forbiddenInitialDelay
        } else {
            forbiddenBackoffDelay = min(forbiddenBackoffDelay * 2, Self.forbiddenMaxDelay)
        }
        forbiddenBackoffUntil = Date().addingTimeInterval(forbiddenBackoffDelay)
        BackgroundSyncLogger.logDebug("[BackendClient] 403 received — backing off for \(String(format: "%.0f", forbiddenBackoffDelay))s")
    }

    /// Reset 403 backoff on any successful response.
    private func resetForbiddenBackoff() {
        if forbiddenBackoffDelay > 0 {
            BackgroundSyncLogger.logDebug("[BackendClient] Resetting 403 backoff after successful response")
            forbiddenBackoffDelay = 0
            forbiddenBackoffUntil = .distantPast
        }
    }

    /// Fresh auth token, refreshing via shared coordinator if expired.
    /// In demo mode, pulls the demo JWT from `DemoTokenManager` instead of
    /// the Supabase session — the demo flow never has a Supabase user, so
    /// the production coordinator returns `.noSession` and chat 401s.
    private func currentAuthToken() async -> String? {
        guard case .success(let token) = await currentSession() else { return nil }
        return token
    }

    /// `currentAuthToken`, with the reason when there is none.
    private func currentSession() async -> TabMailTokenCoordinator.RefreshResult {
        let (inDemo, inTutorial) = await MainActor.run {
            (DemoModeStore.shared.isActive, DemoModeStore.shared.isTutorialPractice)
        }
        // The guided tutorial is scripted and sends nothing anywhere
        // (ADR-IOS-038 amendment 2026-10-21): no token, and no demo token is
        // minted for it. Builders that would send without one refuse instead
        // (`refuseDuringTutorial`).
        if inTutorial {
            BackgroundSyncLogger.logDebug("[BackendClient] Tutorial practice: no auth token, request not sent")
            return .noSession
        }
        if inDemo {
            switch await DemoTokenManager.shared.validToken() {
            case .success(let token):
                return .success(token)
            case .configMissing:
                return .noSession
            case .transientFailure:
                return .transientFailure
            }
        }
        return await tokens.validToken()
    }

    /// The token of an AI request about to be built, nil when there is none now (`refuseWithoutSignIn` then refuses the
    /// request). A sign-in that the sign-in service has ended is no connection failure: trying again can't help.
    private func aiRequestToken() async throws -> String? {
        switch await currentSession() {
        case .success(let token): return token
        case .transientFailure, .noSession: return nil
        case .permanentFailure:
            guard needsSignIn else { return nil }
            try refuseIfAIOff()
            BackgroundSyncLogger.logAIProcessing("[HTTP] request not sent: the sign-in has ended")
            throw SignInEndedError()
        }
    }

    /// Throws while the guided tutorial runs, before a request that would be
    /// sent without a token is built (see `currentAuthToken`).
    private func refuseDuringTutorial() async throws {
        guard await MainActor.run(body: { DemoModeStore.shared.isTutorialPractice }) else { return }
        BackgroundSyncLogger.logDebug("[BackendClient] Tutorial practice: request refused")
        throw BackendError.unauthorized
    }
}

// MARK: - Report Concern

extension BackendClient {
    /// Submit a content concern report to the backend.
    func reportConcern(contentType: String, content: String, category: String?, reason: String?) async -> Bool {
        guard let token = await currentAuthToken() else { return false }

        let url = baseURL.appending(path: "/report-concern")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")

        var body: [String: String] = [
            "content_type": contentType,
            "content": String(content.prefix(5000))
        ]
        if let category {
            body["category"] = category
        }
        if let reason {
            body["reason"] = String(reason.prefix(500))
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (_, response) = try await sharedEphemeralSession.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 201
        } catch {
            BackgroundSyncLogger.logDebug("[BackendClient] reportConcern failed: \(error)")
            return false
        }
    }
}

// MARK: - Dictation

extension BackendClient {
    /// Transcribes one dictation recording (16 kHz mono FLAC) via `POST /dictation/transcribe`
    /// (OpenRouter speech-to-text behind it; the backend stores neither audio nor text).
    /// Same request as TabMail Voice's `TranscriptionClient`. `language` (ISO-639-1) picks the
    /// backend's speech-to-text model (backend ADR-024); nil sends none (the default model).
    /// `prepared`: the dictation's words to spell as given (the user's dictionary and the terms of what
    /// the dictation is about, ADR-IOS-086; backend ADR-025; none sends none) and, with Smart Dictation
    /// on, the cleanup prompt's variables; the backend then cleans up the transcript in the same
    /// request (backend ADR-027) and answers `cleaned_text` too. Both are filtered here, with a fresh
    /// privacy context, as the last step before encoding (`DictationCleanup.filtered`); the request is
    /// flagged when its cleanup carries a placeholder.
    func transcribeDictation(flac: Data, language: String?, prepared: DictationCleanup.Prepared) async throws -> DictationTranscription {
        try await refuseDuringTutorial()
        let (filtered, privacy) = try await Self.filtered(prepared)
        var request = URLRequest(url: baseURL.appending(path: DictationConfig.transcribePath))
        request.httpMethod = "POST"
        request.timeoutInterval = DictationConfig.transcriptionRequestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")
        do {
            if let token = try await aiRequestToken() {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        } catch is SignInEndedError {
            throw DictationError.unauthorized
        }
        request.httpBody = try JSONEncoder().encode(TranscriptionBody(
            audio: flac.base64EncodedString(), format: "flac", language: language,
            vocabulary: filtered.vocabulary.isEmpty ? nil : filtered.vocabulary, cleanup: filtered.cleanup,
            redacted_placeholders: filtered.sent.flagged ? true : nil
        ))

        let data: Data, response: URLResponse
        do {
            (data, response) = try await aiData(for: request)
        } catch BackendError.unauthorized {
            throw DictationError.unauthorized
        }
        guard let http = response as? HTTPURLResponse else { throw DictationError.invalidResponse }
        guard http.statusCode == 200 else {
            throw DictationError(status: http.statusCode, code: (try? JSONDecoder().decode(TranscriptionErrorBody.self, from: data))?.error)
        }
        guard let result = try? JSONDecoder().decode(TranscriptionResult.self, from: data) else {
            throw DictationError.invalidResponse
        }
        return DictationTranscription(
            text: result.text, cleanedText: DictationCleanup.cleanedText(result.cleaned_text, sent: filtered.sent, by: privacy))
    }

    /// The dictation's request inputs filtered with a fresh context, off this actor.
    @concurrent
    private nonisolated static func filtered(_ prepared: DictationCleanup.Prepared) async throws -> (DictationCleanup.Filtered, PrivacyExchange) {
        let privacy = try PrivacyExchange.fresh(.text, scanOnly: prepared.scanOnly)
        return (try DictationCleanup.filtered(prepared, by: privacy), privacy)
    }

    /// Warms the dictation's path to the backend when the mic is tapped (TabMail Voice
    /// ADR-DESK-039): `GET /whoami` over the session the transcription uses, so its connection is
    /// open, with the signed-in session's token, fetched (refreshed if due) now rather than after
    /// the recording, so the backend's sign-in and entitlement caches are warm. Best effort: the
    /// answer is not read, and without a session nothing is sent.
    func warmUpDictation() async {
        guard let token = await currentAuthToken() else { return }
        var request = URLRequest(url: baseURL.appending(path: DictationConfig.warmUpPath))
        request.httpMethod = "GET"
        request.timeoutInterval = DictationConfig.warmUpRequestTimeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")
        do {
            let (_, response) = try await aiData(for: request)
            BackgroundSyncLogger.logDebug("[Dictation] warm-up answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        } catch {
            BackgroundSyncLogger.logDebug("[Dictation] warm-up failed: \(type(of: error))")
        }
    }

    private struct TranscriptionBody: Encodable {
        let audio: String
        let format: String
        /// Left out when nil.
        let language: String?
        /// Left out when nil.
        let vocabulary: [String]?
        /// Left out when nil.
        let cleanup: [String: String]?
        /// `true` when the cleanup carries a placeholder; left out otherwise. The backend passes it on to the
        /// cleanup's own request.
        let redacted_placeholders: Bool?
    }

    private struct TranscriptionResult: Decodable {
        let text: String
        /// Only with `cleanup`, from a backend that runs it (ADR-027); `""` when the cleanup failed.
        let cleaned_text: String?
    }

    private struct TranscriptionErrorBody: Decodable {
        let error: String?
    }
}

// MARK: - Completions API (summary/action generation)

/// Flexible coding key for dynamic JSON encoding.
struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(_ string: String) { self.stringValue = string; self.intValue = nil }
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { return nil }
}

/// A JSON value that can be String, Bool, Int, Double, Array, or Dictionary — for encoding template variables.
enum JSONValue: Sendable, Codable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)
    case array([JSONValue])
    case dictionary([String: JSONValue])
    case null
    /// A stored AI text with its entries, put in a request's variables by the code that builds it (directly, or
    /// by `fromAny` from a `PrivacyEncodedText`); decoding never makes it. It never encodes: the privacy filter turns it into `.string`
    /// (`CompletionsRequest.filtered(by:)`), so a request that skipped the filter sends nothing. A switch over this type
    /// handles it on its own, never as its text: read as plain, its tokens would go out unmarked.
    case encoded(PrivacyEncodedText)

    /// A request text as a variable: a fresh text as `.string`, an encoded one (stored AI text with its entries) as
    /// `.encoded`.
    static func request(_ text: PrivacyRequestText) -> JSONValue {
        switch text {
        case .fresh(let text): return .string(text)
        case .encoded(let encoded): return .encoded(encoded)
        }
    }

    /// The whole number this value holds: an `.int`, or a `.double` with no
    /// fractional part that fits in `Int`. nil for anything else.
    ///
    /// Tool arguments read integers through here, so a fraction or a number
    /// outside `Int`'s range is refused rather than truncated or rounded. Both
    /// argument decoders (`BackendClient.jsonValueFromAny` for live calls and
    /// `PendingCalendarOperation.arguments` for stored ones) give such a number
    /// as `.double`.
    var wholeNumber: Int? {
        switch self {
        case .int(let n): return n
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    /// Decodes arbitrary JSON into the opaque value tree. Order matters: `Bool`
    /// before the numeric cases (Foundation's JSONDecoder only matches a JSON
    /// boolean to `Bool`, never a number), and the containers last. Used so
    /// provider passthrough blobs (e.g. Gemini's `extra_content`) survive a
    /// decode→re-encode round-trip without any field being interpreted.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int.self) {
            self = .int(v)
        } else if let v = try? container.decode(Double.self) {
            self = .double(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([JSONValue].self) {
            self = .array(v)
        } else if let v = try? container.decode([String: JSONValue].self) {
            self = .dictionary(v)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value in opaque passthrough"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .dictionary(let v): try container.encode(v)
        case .null: try container.encodeNil()
        case .encoded: throw Self.unfiltered(container.codingPath)
        }
    }

    func encode(to container: inout KeyedEncodingContainer<DynamicCodingKey>, forKey key: DynamicCodingKey) throws {
        switch self {
        case .string(let v): try container.encode(v, forKey: key)
        case .bool(let v): try container.encode(v, forKey: key)
        case .int(let v): try container.encode(v, forKey: key)
        case .double(let v): try container.encode(v, forKey: key)
        case .array(let v): try container.encode(v, forKey: key)
        case .dictionary(let v): try container.encode(v, forKey: key)
        case .null: try container.encodeNil(forKey: key)
        case .encoded: throw Self.unfiltered(container.codingPath + [key])
        }
    }

    /// The error an `.encoded` value throws when a request is encoded without the privacy filter.
    static func unfiltered(_ path: [any CodingKey]) -> EncodingError {
        EncodingError.invalidValue(
            "stored AI text", EncodingError.Context(codingPath: path, debugDescription: "stored AI text sent unfiltered"))
    }

    /// Convert an `Any` produced by `Shared/AI/PromptVariables` into a JSONValue for
    /// serialization. Supports the primitive set the builder emits: String, Bool,
    /// Int, Double, and a stored AI text (`.encoded`). Falls back to string description for anything unexpected.
    static func fromAny(_ value: Any) -> JSONValue {
        switch value {
        case let s as String: return .string(s)
        case let e as PrivacyEncodedText: return .encoded(e)
        case let b as Bool: return .bool(b)
        case let i as Int: return .int(i)
        case let d as Double: return .double(d)
        default: return .string(String(describing: value))
        }
    }
}

/// A completions message with arbitrary extra variables for prompt expansion.
/// Variables are flattened into top-level JSON keys alongside `role` and `content`.
struct CompletionsMessage: Encodable, Sendable {
    let role: String
    let content: String
    let vars: [String: JSONValue]
    /// Set when `content` is a stored AI text (an earlier answer the chat resends): the entries for its tokens.
    /// Never sent: the privacy filter sends `content` with its tokens carried and clears this
    /// (`PrivacyToolLoop.first`). A message encoded with it still set throws, so a request that skipped the filter
    /// sends nothing. Nil: `content` is fresh text or a prompt alias.
    var contentValues: PrivacyValues? = nil

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        if contentValues != nil { throw JSONValue.unfiltered(container.codingPath + [DynamicCodingKey("content")]) }
        try container.encode(role, forKey: DynamicCodingKey("role"))
        try container.encode(content, forKey: DynamicCodingKey("content"))
        for (key, value) in vars {
            try value.encode(to: &container, forKey: DynamicCodingKey(key))
        }
    }
}

struct CompletionsRequest: Encodable, Sendable {
    private(set) var messages: [CompletionsMessage]
    let client_timestamp_ms: Int  // TB sends Date.now() — required for time-relative reasoning
    let client_timezone: String?
    let disable_tools: Bool?
    let web_search_enabled: Bool?
    let conversation_state: ConversationState?
    // BYOK per-tier override. Nil → omitted from JSON, backend routes via our pool
    // (byte-identical to pre-BYOK behavior).
    let byok: BYOKConfig?
    /// Set only by the privacy filter, when the request carries a placeholder it wrote (`filtered(by:)`).
    private(set) var redacted_placeholders: Bool?

    init(
        messages: [CompletionsMessage],
        client_timezone: String?,
        disable_tools: Bool?,
        web_search_enabled: Bool? = nil,
        conversation_state: ConversationState? = nil,
        byok: BYOKConfig? = nil
    ) {
        self.messages = messages
        self.client_timestamp_ms = Int(Date().timeIntervalSince1970 * 1000)
        self.client_timezone = client_timezone
        self.disable_tools = disable_tools
        self.web_search_enabled = web_search_enabled
        self.conversation_state = conversation_state
        self.byok = byok
    }

    // Custom encoder uses encodeIfPresent for every Optional so nil fields are
    // *omitted* (not emitted as null). Required for the byte-identical guarantee:
    // a request with no `byok` must produce the same wire bytes as a pre-BYOK
    // client. Same reasoning applies to web_search_enabled / etc.
    enum CodingKeys: String, CodingKey {
        case messages, client_timestamp_ms, client_timezone, disable_tools
        case web_search_enabled, conversation_state, byok, redacted_placeholders
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(messages, forKey: .messages)
        try c.encode(client_timestamp_ms, forKey: .client_timestamp_ms)
        try c.encodeIfPresent(client_timezone, forKey: .client_timezone)
        try c.encodeIfPresent(disable_tools, forKey: .disable_tools)
        try c.encodeIfPresent(web_search_enabled, forKey: .web_search_enabled)
        try c.encodeIfPresent(conversation_state, forKey: .conversation_state)
        try c.encodeIfPresent(byok, forKey: .byok)
        try c.encodeIfPresent(redacted_placeholders, forKey: .redacted_placeholders)
    }

    /// This request with every message's string variables filtered by `exchange` (structural keys untouched), flagged
    /// when it carries a placeholder. The last step before the request is encoded.
    func filtered(by exchange: PrivacyExchange) throws -> (request: CompletionsRequest, sent: PrivacyExchange.Sent) {
        // A stored text (`.encoded`) goes with its tokens carried; filtered, every text is `.string` again.
        let (variables, sent) = try exchange.filter(
            messages: messages.map(\.vars),
            text: { value -> PrivacyRequestText? in
                switch value {
                case .string(let text): return .fresh(text)
                case .encoded(let stored): return .encoded(stored)
                default: return nil
                }
            },
            value: { .string($0) })
        var copy = self
        copy.messages = zip(messages, variables).map { CompletionsMessage(role: $0.role, content: $0.content, vars: $1) }
        copy.redacted_placeholders = sent.flagged ? true : nil
        return (copy, sent)
    }

    /// This request with `messages` in place of its own (a tool loop's first round, filtered).
    func replacingMessages(_ messages: [CompletionsMessage]) -> CompletionsRequest {
        var copy = self
        copy.messages = messages
        return copy
    }

    /// This request with the privacy flag set (`true`) or omitted, as its chain is flagged.
    func flagged(_ flagged: Bool) -> CompletionsRequest {
        var copy = self
        copy.redacted_placeholders = flagged ? true : nil
        return copy
    }
}

struct CompletionsResponse: Decodable, Sendable {
    let assistant: String?
    let token_usage: TokenUsage?
    let error: String?
    let refined_kb: String? // KB refine orchestrator returns refined KB here (system_prompt_kb_refine)
    let thinking: String?   // Extended thinking / reasoning content from the LLM
    // BYOK response flags. Emitted ONLY when the
    // request's resolved BYOK tier had an entry; otherwise all nil and the
    // response stays byte-identical to pre-BYOK behavior.
    let byok_routed: Bool?
    let byok_provider: String?      // "openai" | "anthropic" | "google"
    let byok_tier: String?          // "autocomplete" | "background" | "interactive"
    let byok_skip_reason: String?   // "tier_entry_invalid" | "demo_not_allowed"
    // BYOK provider-error envelope. Populated when
    // the provider rejected the request and we mapped its 4xx/5xx to a code.
    let error_code: String?         // "byok_key_rejected" | "byok_rate_limited" | "byok_provider_down" | "byok_other"
    let error_detail: String?
    let retry_after_seconds: Int?
    /// A flagged answer's stored form, set by `BackendClient.restored`; never read from the wire. Nil when the request
    /// hid nothing: the answer is then stored as it came, with no entries.
    var privacyEncoded: PrivacyEncodedAnswer?

    private enum CodingKeys: String, CodingKey {
        case assistant, token_usage, error, refined_kb, thinking, byok_routed, byok_provider, byok_tier, byok_skip_reason,
             error_code, error_detail, retry_after_seconds
    }

    /// A new field is also passed through in `BackendClient.restored`, which rebuilds a flagged answer field by field.
    init(
        assistant: String?,
        token_usage: TokenUsage?,
        error: String?,
        refined_kb: String? = nil,
        thinking: String? = nil,
        byok_routed: Bool? = nil,
        byok_provider: String? = nil,
        byok_tier: String? = nil,
        byok_skip_reason: String? = nil,
        error_code: String? = nil,
        error_detail: String? = nil,
        retry_after_seconds: Int? = nil
    ) {
        self.assistant = assistant
        self.token_usage = token_usage
        self.error = error
        self.refined_kb = refined_kb
        self.thinking = thinking
        self.byok_routed = byok_routed
        self.byok_provider = byok_provider
        self.byok_tier = byok_tier
        self.byok_skip_reason = byok_skip_reason
        self.error_code = error_code
        self.error_detail = error_detail
        self.retry_after_seconds = retry_after_seconds
    }
}

/// The stored form of a flagged answer's stored fields (`CompletionsResponse.privacyEncoded`).
struct PrivacyEncodedAnswer: Sendable {
    let assistant: PrivacyEncodedText?
    let refinedKB: PrivacyEncodedText?
    /// A tool loop's reasoning, set by `PrivacyToolLoop.restored` even when its shown form was dropped as unresolved.
    var thinking: PrivacyEncodedText? = nil
}

// MARK: - BYOK wire types

/// Per-tier override for `CompletionsRequest.byok`. iOS only ever populates
/// `background` and `interactive` — autocomplete tier is TB-only.
struct BYOKConfig: Codable, Sendable {
    let background: BYOKTierConfig?
    let interactive: BYOKTierConfig?

    init(background: BYOKTierConfig? = nil, interactive: BYOKTierConfig? = nil) {
        self.background = background
        self.interactive = interactive
    }

    /// True iff at least one tier carries a non-pool provider. Used by the
    /// AIService resolver to avoid sending an empty `byok: {}` payload.
    var hasAnyOverride: Bool {
        background != nil || interactive != nil
    }

    enum CodingKeys: String, CodingKey { case background, interactive }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(background, forKey: .background)
        try c.encodeIfPresent(interactive, forKey: .interactive)
    }
}

struct BYOKTierConfig: Codable, Sendable {
    let provider: String   // "openai" | "anthropic" | "google" — pool sentinel "tabmail" is filtered before encode
    let api_key: String
    let model: String
}

/// 3-level catalog returned by `GET /byok/models`: provider → tier → [model].
typealias BYOKModelCatalog = [String: [String: [String]]]

/// Response shape of `POST /byok/list-models` — the model IDs the user's key
/// can actually access at the provider. `ok=false` carries a mapped error_code
/// (byok_key_rejected / byok_rate_limited / byok_provider_down / byok_other) +
/// a key-redacted detail.
struct BYOKListModelsResult: Decodable, Sendable {
    let ok: Bool
    let models: [String]?
    let error_code: String?
    let error_detail: String?
    let retry_after_seconds: Int?
}

/// One of the smoke profiles exercised by `runBYOKSmoke`. Each profile picks a
/// real production system prompt + a deterministic user message that forces a
/// specific tool sequence, so per-(tier, model, profile) coverage walks several
/// distinct code paths through the BYOK pipeline.
///
/// The chosen system prompts already live in `systemPromptTiers.json` with
/// their allow-listed tools — no new prompts shipped just for the smoke.
/// `byokTierFor()` on the backend determines which BYOK tier each system
/// prompt resolves to; `appliesTo(tier:)` mirrors that gate so the runner
/// doesn't issue requests that'd route to the wrong tier. Chat, agent and
/// compose run on the user's Interactive key; background jobs (summary) run on
/// the Background key (owner 2026-10-28).
enum BYOKSmokeProfile: String, CaseIterable, Sendable {
    /// Single server-tool call (`date_to_day`) via
    /// `system_prompt_compose_interactive`, which allows `date_to_day`.
    /// Interactive tier only: compose requests use the user's Interactive key,
    /// so a Background model is never routed through compose.
    case compose

    /// Single server-tool call (`time_delta`) via `system_prompt_summary`.
    /// Different tool, different prompt — exercises a separate allow-list and
    /// arithmetic codepath. Background tier only (system_prompt_summary is
    /// declared BYOK tier: background).
    case summary

    /// Multi-tool sequence — `date_to_day` then `time_delta` via
    /// `system_prompt_agent`. Exercises the multi-turn tool loop end-to-end
    /// (two server-tool round-trips inside a single chat). Interactive tier
    /// only (system_prompt_agent is declared BYOK tier: interactive).
    case agentMultiTool

    var displayName: String {
        switch self {
        case .compose:        return "Compose tool"
        case .summary:        return "Summary tool"
        case .agentMultiTool: return "Agent multi-tool"
        }
    }

    func systemPromptName(tier: String) -> String {
        switch self {
        case .compose:
            return "system_prompt_compose_interactive"
        case .summary:
            return "system_prompt_summary"
        case .agentMultiTool:
            return "system_prompt_agent"
        }
    }

    /// Whether this profile maps to the requested BYOK tier via byokTierFor.
    /// Issuing a profile against the wrong tier would route the request to the
    /// other tier's BYOK config — defeating the test's purpose. The runner
    /// must gate on this.
    func appliesTo(tier: String) -> Bool {
        switch self {
        case .compose:        return tier == "interactive"
        case .summary:        return tier == "background"
        case .agentMultiTool: return tier == "interactive"
        }
    }

    /// The checks the Settings runner executes for a model of `tier`, in declaration order.
    static func profiles(forTier tier: String) -> [BYOKSmokeProfile] {
        allCases.filter { $0.appliesTo(tier: tier) }
    }

    /// The user message for this profile, built around a `BYOKSmokeFixture`.
    ///
    /// compose/agent are tool-calling prompts (per the prompt catalog), so they
    /// use an arbitrary FUTURE date the model can't guess + an explicit "you
    /// MUST call the tool" instruction — the only way to produce the expected
    /// fragment is to actually call the tool.
    ///
    /// summary is a SUMMARIZATION prompt (catalog: only time_delta, not its
    /// purpose). It does NO tool check — a "call this tool" instruction in a
    /// summarization context reads like a prompt-injection attack and gets
    /// refused (observed live with Claude Sonnet 2026-05-26). Instead it's a
    /// clean summarization task with a distinctive codename the summary must
    /// retain — verifying the BYOK summary path end-to-end without forcing tools.
    func userMessage(_ f: BYOKSmokeFixture) -> String {
        switch self {
        case .compose:
            return "Connectivity self-test. You MUST call the date_to_day tool with date \"\(f.date)\" — do NOT compute or guess the day yourself. After the tool result arrives, reply with exactly one short sentence stating the day of the week, using the exact day name from the tool result. Nothing else."
        case .summary:
            return "Summarize the following note in one short sentence, and keep the project codename exactly as written: \"The \(Self.summaryCodename) migration is on track; the team will finalize the rollout plan and budget next week.\""
        case .agentMultiTool:
            return "Connectivity self-test. You MUST use the tools (do NOT compute anything yourself). Do BOTH: (1) call date_to_day with date \"\(f.date)\". (2) call time_delta with reference \"\(f.date)\" and delta {\"days\": \(f.deltaDays)}. After both tool results arrive, reply with exactly one short sentence containing BOTH the day-of-the-week from (1) and the resulting YYYY-MM-DD date from (2). Nothing else."
        }
    }

    /// Distinctive token the summary task asks the model to retain — used as the
    /// summary profile's text fragment to confirm a real (non-refusal) summary.
    static let summaryCodename = "Zephyr-9"

    /// Tool name(s) that MUST appear in `tool_started` + `tool_completed` events.
    /// EMPTY for summary — per the prompt catalog it's a summarization prompt,
    /// not a tool-calling one, so the runner does no tool check for it (tool
    /// checks live on compose + agent only). Order-insensitive.
    var expectedTools: Set<String> {
        switch self {
        case .compose:        return ["date_to_day"]
        case .summary:        return []
        case .agentMultiTool: return ["date_to_day", "time_delta"]
        }
    }

    /// Case-insensitive substring(s) that MUST appear in the final assistant
    /// text. compose/agent use the fixture date(s) — proving the tool result was
    /// used. summary uses the codename — proving a real summary (not a refusal).
    func expectedTextFragments(_ f: BYOKSmokeFixture) -> [String] {
        switch self {
        case .compose:        return [f.dayName]
        case .summary:        return [Self.summaryCodename]
        case .agentMultiTool: return [f.dayName, f.deltaResultDate]
        }
    }
}

/// Deterministic inputs for a smoke run. Built around an arbitrary FUTURE date
/// (so the model can't memorize the day-of-week) with the expected day and
/// time-delta result computed in UTC to match the server tools exactly
/// (`date_to_day` uses `getUTCDay`; `time_delta` does UTC calendar arithmetic).
struct BYOKSmokeFixture: Sendable {
    let date: String            // e.g. "2031-07-19"
    let dayName: String         // e.g. "Saturday" (UTC weekday of `date`)
    let deltaDays: Int          // e.g. 7
    let deltaResultDate: String // e.g. "2031-07-26" (date + deltaDays, UTC)

    /// Build a fixture from an arbitrary date a few years in the future. The
    /// exact date doesn't matter — only that it's far enough out that the model
    /// won't reliably know its weekday, and that day/result are computed the
    /// same way the server tools compute them (UTC, Gregorian).
    static func make(deltaDays: Int = 7) -> BYOKSmokeFixture {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let nowYear = cal.component(.year, from: Date())
        // Arbitrary future date: ~5 years out, mid-July, 19th.
        var comps = DateComponents()
        comps.year = nowYear + 5
        comps.month = 7
        comps.day = 19
        let start = cal.date(from: comps)!
        let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let weekdayIdx = cal.component(.weekday, from: start) - 1 // Calendar: 1=Sun…7=Sat
        let result = cal.date(byAdding: .day, value: deltaDays, to: start)!
        let fmt = FixedDateFormat.formatter("yyyy-MM-dd", timeZone: cal.timeZone)
        return BYOKSmokeFixture(
            date: fmt.string(from: start),
            dayName: weekdayNames[weekdayIdx],
            deltaDays: deltaDays,
            deltaResultDate: fmt.string(from: result)
        )
    }
}

/// A single stage of the in-app BYOK smoke test (see `BackendClient.runBYOKSmoke`).
/// Stages are evaluated client-side from the SSE stream of a real multi-turn
/// conversation routed through `/completions/chat` with the user's BYOK key —
/// there is no dedicated test endpoint.
struct BYOKSmokeStage: Sendable {
    let name: String
    let ok: Bool
    let detail: String?
    /// Fatal stages gate the overall `ok`. Non-fatal (informational) stages —
    /// e.g. "model called the tool" — are surfaced but DON'T fail the smoke:
    /// a capable model can answer correctly without calling a tool, which is
    /// still a successful BYOK round-trip. (Tool execution is also server-side
    /// and provider-independent.)
    var fatal: Bool = true
}

/// Verdict from `BackendClient.runBYOKSmoke`. `ok=true` iff every stage passed
/// AND no transport / backend / provider error surfaced. Detail fields are for
/// surfacing in the UI; the smoke is fail-loud on purpose so we surface every
/// distinguishable failure mode rather than collapsing them into a single bit.
struct BYOKSmokeResult: Sendable {
    let ok: Bool
    let stages: [BYOKSmokeStage]
    let latencyMs: Int
    let errorCode: String?
    let errorDetail: String?
    let finalText: String?
    let byokRouted: Bool?
    let byokProvider: String?
    let byokTier: String?
}

/// Cross-isolation SSE-event aggregator for `runBYOKSmoke`. The handler closure
/// is `@Sendable` and fires on a background URLSession thread; we accumulate
/// into a `Mutex`-protected snapshot and read it once after the call returns.
/// Kept here (not nested in `BackendClient`) so the assemble-from-snapshot
/// helper in tests can construct one without going through a real session.
///
/// Optionally emits per-event diagnostic logs through
/// `BackgroundSyncLogger.logAIProcessing` (debug-gated; safe in production
/// builds because the logger no-ops when DebugMode logging is disabled).
/// Pass a non-empty `logContext` (e.g. `"openai/gpt-5.5/interactive/compose"`)
/// to trace what each event belongs to when reading the log later.
final class BYOKSmokeObserver: Sendable {
    struct Snapshot: Sendable {
        var sawAnyEvent: Bool = false
        var toolStartedNames: Set<String> = []
        var toolCompletedNames: Set<String> = []
        var toolFailedNames: Set<String> = []
        var backendError: String? = nil
        var finalAssistant: String? = nil
        var eventCount: Int = 0
    }

    private let state = Mutex(Snapshot())
    private let logContext: String

    init(logContext: String = "") {
        self.logContext = logContext
    }

    private func log(_ msg: String) {
        guard !logContext.isEmpty else { return }
        BackgroundSyncLogger.logAIProcessing("[BYOK_SMOKE \(logContext)] \(msg)")
    }

    func record(_ event: CompletionsSSEEvent) {
        state.withLock { s in
            s.sawAnyEvent = true
            s.eventCount += 1
            switch event {
            case .keepalive:
                break
            case .toolStarted(let e):
                if let name = e.tool_name {
                    s.toolStartedNames.insert(name)
                    log("tool_started name=\(name) call_id=\(e.call_id ?? "-")")
                } else {
                    log("tool_started name=<missing>")
                }
            case .toolCompleted(let e):
                if let name = e.tool_name {
                    s.toolCompletedNames.insert(name)
                    let preview = (e.result ?? "").prefix(200)
                    log("tool_completed name=\(name) success=\(e.success ?? false) elapsed=\(e.elapsed_ms ?? -1)ms result=\(preview)")
                } else {
                    log("tool_completed name=<missing>")
                }
            case .toolFailed(let e):
                if let name = e.tool_name {
                    s.toolFailedNames.insert(name)
                    log("tool_failed name=\(name) error=\(e.error ?? "?")")
                } else {
                    log("tool_failed name=<missing>")
                }
            case .final(let f):
                s.finalAssistant = f.assistant
                let assistantLen = f.assistant?.count ?? 0
                let toolCallCount = f.tool_calls?.count ?? 0
                let preview = (f.assistant ?? "").prefix(300)
                log("final assistant_len=\(assistantLen) tool_calls=\(toolCallCount) text=\(preview)")
            case .error(let msg):
                s.backendError = msg
                log("error event: \(msg)")
            case .throttled:
                log("throttled")
            case .throttleEnded:
                log("throttle_ended")
            }
        }
    }

    func snapshot() -> Snapshot {
        state.withLock { $0 }
    }
}

struct TokenUsage: Decodable, Sendable {
    let input_tokens: Int
    let output_tokens: Int
    let total_tokens: Int
}

extension BackendClient {
    /// Stamp request-wide defaults sourced from app-level state (single source of truth).
    ///
    /// Currently augments `web_search_enabled` from `AIService.shared.webSearchEnabled`
    /// when the caller did not set it explicitly. This is the **only** place where
    /// the user's global web-search toggle is applied to outgoing completions
    /// requests — call sites must NOT pass `web_search_enabled` themselves.
    ///
    /// Idempotent: a non-nil value on the request is preserved as-is. This matters
    /// for the streaming tool loop, which forwards `request.web_search_enabled`
    /// across continuation rounds — the augmentation runs once on the first round
    /// and subsequent rounds see a non-nil value.
    nonisolated static func augmentRequestWithDefaults(_ request: CompletionsRequest) -> CompletionsRequest {
        // Idempotent for BOTH augmentations: a non-nil value on the request is
        // preserved as-is. The streaming tool loop reuses the augmented request
        // across continuation rounds and we don't want each round to re-read
        // (or re-decide) the user's state.
        if request.web_search_enabled != nil && request.byok != nil { return request }

        let webSearchEnabled = request.web_search_enabled ?? (AIService.shared.webSearchEnabled ? true : nil)
        let byok = request.byok ?? AIService.shared.byokBundle
        // The privacy flag a tool loop's chain set stays (`PrivacyToolLoop.flagged`).
        return CompletionsRequest(
            messages: request.messages,
            client_timezone: request.client_timezone,
            disable_tools: request.disable_tools,
            web_search_enabled: webSearchEnabled,
            conversation_state: request.conversation_state,
            byok: byok
        ).flagged(request.redacted_placeholders == true)
    }

    /// `privacy` is the request's own filter and restore, made fresh by the caller (nil only for the requests the
    /// filter does not cover yet, named at their call).
    func sendCompletions(_ request: CompletionsRequest, privacy: PrivacyExchange?) async throws -> CompletionsResponse {
        let request = Self.augmentRequestWithDefaults(request)
        let goesFirst = try await acquireSlot(for: request)
        defer {
            llmSemaphore.release()
            if goesFirst { limits.endFirstTry(request.byok) }
        }
        return try await sendCompletionsInternal(request, privacy: privacy)
    }

    /// Takes an LLM slot for `request` (its defaults, the bring-your-own-key bundle among them, already attached). An AI
    /// queue job's request (`AIRequestLimits.queueJob`, ios#1969) is refused when the provider rejected the key it
    /// runs on, and waits out the backend's rate limit holding no slot: a rejection or a 429 that came while it waited
    /// for its slot is checked again once it has one, and a rate limit gives the slot back and waits again. Under the
    /// provider's own limit it is refused, not kept waiting: that wait can be longer than a job lives. Any other
    /// request through these entry points is the user's and takes its slot as it is. True when the request is the one
    /// that goes first after the provider's wait (`AIRequestLimits.takeProviderTurn`).
    private func acquireSlot(for request: CompletionsRequest) async throws -> Bool {
        guard AIRequestLimits.queueJob else {
            await llmSemaphore.acquire()
            return false
        }
        while true {
            try refuseIfKeyRejected(request)
            if case .held(let until) = limits.providerTurn(request.byok) { throw BYOKRateLimitedError(until: until) }
            try await limits.waitOutRateLimit()
            await llmSemaphore.acquire()
            do {
                try refuseIfKeyRejected(request)
                if limits.rateLimitWait() <= 0 { return try limits.takeProviderTurn(request.byok) }
            } catch {
                llmSemaphore.release()
                throw error
            }
            llmSemaphore.release()
        }
    }

    /// Only for the config the request runs on (`AIRequestLimits.queueTier`): a rejected key does not stop what runs on
    /// the user's other one.
    private func refuseIfKeyRejected(_ request: CompletionsRequest) throws {
        guard limits.isRejected(request.byok) else { return }
        BackgroundSyncLogger.logAIProcessing("[HTTP] request not sent: the BYOK key was rejected")
        throw BYOKKeyRejectedError()
    }

    /// Direct variant — bypasses the LLM semaphore. Use for user-initiated calls
    /// (agent chat, inline edit, KB refinement) that should not wait behind background AI.
    /// `longTimeout` opts into the maintenance-class resource cap (see llmLongOpSession)
    /// for calls that legitimately run for minutes (manual action-rules compaction). An entry of `BackfillAIQueue`
    /// (`AIRequestLimits.queueJob`) also sends here, and is refused with a rejected key or under the provider's limit.
    func sendCompletionsDirect(_ request: CompletionsRequest, longTimeout: Bool = false, privacy: PrivacyExchange?) async throws -> CompletionsResponse {
        guard AIRequestLimits.queueJob else {
            return try await sendCompletionsInternal(request, longTimeout: longTimeout, privacy: privacy)
        }
        let request = Self.augmentRequestWithDefaults(request)
        try refuseIfKeyRejected(request)
        let goesFirst = try limits.takeProviderTurn(request.byok)
        defer { if goesFirst { limits.endFirstTry(request.byok) } }
        return try await sendCompletionsInternal(request, longTimeout: longTimeout, privacy: privacy)
    }

    /// Shared implementation for both semaphore-gated and direct completions calls.
    /// Uses incremental SSE reader with heartbeat watchdog for stall detection.
    private func sendCompletionsInternal(_ request: CompletionsRequest, longTimeout: Bool = false, privacy: PrivacyExchange?) async throws -> CompletionsResponse {
        try checkForbiddenBackoff()
        let request = Self.augmentRequestWithDefaults(request)

        let (urlRequest, body, sent) = try await makeCompletionsRequest(request, privacy: privacy)
        BackgroundSyncLogger.logDebug("[BackendClient] completions request: \(body.count) bytes")
        BackgroundSyncLogger.logAIProcessing("[HTTP] request START (completions, \(body.count) bytes)")

        let sentAt = Date()
        let jsonData = try await readSSEStreamIncremental(urlRequest, onSSEEvent: nil, session: longTimeout ? llmLongOpSession : nil)

        do {
            var response = try JSONDecoder().decode(CompletionsResponse.self, from: jsonData)
            limits.noteAnswer(error: response.error, errorCode: response.error_code, tier: response.byok_tier, byok: request.byok,
                              retryAfter: response.retry_after_seconds, sentAt: sentAt)
            // The first step after decoding: a flagged request's answer gets its real values back.
            if let privacy, let sent, sent.flagged {
                response = try Self.restored(response, privacy: privacy, sent: sent)
            }
            #if DEBUG
            let assistantLen = response.assistant?.count ?? 0
            let thinkingLen = response.thinking?.count ?? 0
            let tokenInfo = response.token_usage.map { "in=\($0.input_tokens) out=\($0.output_tokens) total=\($0.total_tokens)" } ?? "nil"
            BackgroundSyncLogger.logDebug("[BackendClient] completions response: assistant=\(assistantLen) chars, thinking=\(thinkingLen) chars, tokens=\(tokenInfo)")
            #endif
            return response
        } catch let error as PrivacyFilterError {
            throw error
        } catch {
            BackgroundSyncLogger.logDebug("[BackendClient] Failed to decode completions response (\(jsonData.count) bytes): \(error)")
            throw error
        }
    }

    // MARK: - Incremental SSE Reader with Heartbeat Watchdog

    /// A flagged request's answer with its real values back, the first step after decoding: `assistant` as the
    /// caller reads it, `refined_kb` as text, both an error when unresolved. The side fields no single request's
    /// caller shows (`thinking`, `error`, `error_detail`) are restored for display, and dropped when unresolved.
    static func restored(_ response: CompletionsResponse, privacy: PrivacyExchange, sent: PrivacyExchange.Sent) throws -> CompletionsResponse {
        try restored(response, answer: { try privacy.resolve(answer: $0, sent: sent) },
                     text: { try privacy.resolve(text: $0, sent: sent) })
    }

    /// `restored(_:privacy:sent:)` with the restore given as its two reads: `answer` as the caller reads the answer,
    /// `text` for every other field. A tool loop's answer comes here too (`PrivacyToolLoop.restored`). The answer and
    /// the refined KB, the fields a caller stores, also carry their stored form (`privacyEncoded`).
    static func restored(_ response: CompletionsResponse, answer: (String) throws -> PrivacyRestore.Resolution?,
                         text: (String) throws -> PrivacyRestore.Resolution) throws -> CompletionsResponse {
        func side(_ value: String?) -> String? { value.flatMap { try? text($0).restored } }
        let assistant = try response.assistant.flatMap { try answer($0) }
        let refinedKB = try response.refined_kb.map { try text($0) }
        var restored = CompletionsResponse(
            // An answer its reader can't decode is an empty text, not no answer (`refuseUnreadable`).
            assistant: response.assistant == nil ? nil : assistant?.restored ?? "",
            token_usage: response.token_usage,
            error: side(response.error),
            refined_kb: refinedKB?.restored,
            thinking: side(response.thinking),
            byok_routed: response.byok_routed,
            byok_provider: response.byok_provider,
            byok_tier: response.byok_tier,
            byok_skip_reason: response.byok_skip_reason,
            error_code: response.error_code,
            error_detail: side(response.error_detail),
            retry_after_seconds: response.retry_after_seconds
        )
        restored.privacyEncoded = PrivacyEncodedAnswer(assistant: assistant?.encoded, refinedKB: refinedKB?.encoded)
        return restored
    }

    /// `request` filtered off this actor: one filter can take a noticeable time on hostile input (the context's whole
    /// rewrite), and the actor serves every AI request.
    @concurrent
    private nonisolated static func filtered(_ request: CompletionsRequest, by privacy: PrivacyExchange) async throws -> (CompletionsRequest, PrivacyExchange.Sent) {
        try request.filtered(by: privacy)
    }

    /// Build a URLRequest for the completions endpoint with standard headers. With `privacy`, the request's string
    /// variables are filtered as the last step before encoding, and what it sent is returned for the restore.
    private func makeCompletionsRequest(_ request: CompletionsRequest, privacy: PrivacyExchange?) async throws -> (URLRequest, Data, PrivacyExchange.Sent?) {
        try await refuseDuringTutorial()
        var request = Self.augmentRequestWithDefaults(request)
        var sent: PrivacyExchange.Sent?
        if let privacy {
            let filtered = try await Self.filtered(request, by: privacy)
            request = filtered.0
            sent = filtered.1
            #if DEBUG
            BackgroundSyncLogger.logDebug("[PrivacyFilter] request: \(sent?.carried.placeholders.count ?? 0) placeholders, flagged=\(sent?.flagged ?? false)")
            #endif
        }
        var urlRequest = URLRequest(url: baseURL.appending(path: "/completions/chat"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 120
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        urlRequest.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")
        if let token = try await aiRequestToken() {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let body = try JSONEncoder().encode(request)
        urlRequest.httpBody = body
        return (urlRequest, body, sent)
    }

    /// Incremental SSE reader using URLSession.bytes + AsyncLineSequence.
    /// Parses events as they arrive and enforces a heartbeat watchdog:
    /// if no SSE event arrives within `SyncConfig.sseHeartbeatTimeoutSeconds`,
    /// the connection is considered stalled and a retriable error is thrown.
    ///
    /// Returns the data payload from the `event: final` SSE event.
    /// Calls `onSSEEvent` for intermediate events (keepalive, tool_started, etc.).
    private func readSSEStreamIncremental(
        _ urlRequest: URLRequest,
        onSSEEvent: SSEEventHandler?,
        session: URLSession? = nil
    ) async throws -> Data {
        let httpT0 = CFAbsoluteTimeGetCurrent()

        let (bytes, response) = try await aiBytes(for: urlRequest, session: session)
        guard let httpResponse = response as? HTTPURLResponse else {
            BackgroundSyncLogger.logAIProcessing("[HTTP] SSE response — not HTTPURLResponse")
            throw BackendError.requestFailed(statusCode: 0)
        }

        let status = httpResponse.statusCode
        if status == 401 { throw BackendError.unauthorized }
        if status == 402 { throw BackendError.requestFailed(statusCode: 402) }
        if status == 403 {
            recordForbidden()
            throw BackendError.forbidden
        }
        if status == 429 { limits.noteRateLimited(retryAfter: retryAfterSeconds(response)) }
        guard 200..<300 ~= status else {
            BackgroundSyncLogger.logAIProcessing("[HTTP] SSE response status=\(status)")
            throw BackendError.requestFailed(statusCode: status)
        }
        resetForbiddenBackoff()

        BackgroundSyncLogger.logAIProcessing("[HTTP] SSE stream opened (status=\(status))")

        return try await Self.parseSSELines(
            lines: bytes.lines,
            heartbeatTimeout: SyncConfig.sseHeartbeatTimeoutSeconds,
            httpT0: httpT0,
            onSSEEvent: onSSEEvent,
            log: { BackgroundSyncLogger.logAIProcessing($0) }
        )
    }

    /// Core SSE stream parser. Generic over any `AsyncSequence` of `String` lines
    /// so it can be unit-tested with a mock stream without hitting the network.
    /// Enforces a heartbeat watchdog (throws retriable error on stall) and flushes
    /// events on: empty-line boundaries, new `event:` lines (handles missing empty
    /// lines between consecutive events), and end-of-stream.
    static func parseSSELines<S: AsyncSequence>(
        lines: S,
        heartbeatTimeout: TimeInterval,
        httpT0: CFAbsoluteTime,
        onSSEEvent: SSEEventHandler?,
        log: (String) -> Void
    ) async throws -> Data where S.Element == String {
        // SSE parser state
        var currentEvent: String?
        var currentDataLines: [String] = []
        var finalData: Data?
        var lastEventAt = CFAbsoluteTimeGetCurrent()
        var eventCount = 0

        var heartbeatCount = 0

        // Dispatch a complete SSE event. Called on empty-line boundaries, when
        // a new `event:` arrives (flushing any previous event), and at stream end.
        // URLSession.AsyncBytes.lines has been observed not to yield empty lines
        // between consecutive SSE events, so we can't rely on the empty-line
        // boundary alone — we also flush on event-boundary and end-of-stream.
        func flushEvent() {
            guard let eventType = currentEvent else { return }
            eventCount += 1
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - httpT0) * 1000)

            switch eventType {
            case "keepalive":
                heartbeatCount += 1
                log("[SSE] heartbeat #\(heartbeatCount) received (elapsed=\(elapsedMs)ms)")
                onSSEEvent?(.keepalive)

            case "tool_started":
                let dataStr = currentDataLines.joined(separator: "\n")
                log("[SSE] tool_started (elapsed=\(elapsedMs)ms)")
                if let dataBytes = dataStr.data(using: .utf8),
                   let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                    onSSEEvent?(.toolStarted(status))
                }

            case "tool_completed":
                let dataStr = currentDataLines.joined(separator: "\n")
                log("[SSE] tool_completed (elapsed=\(elapsedMs)ms)")
                if let dataBytes = dataStr.data(using: .utf8),
                   let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                    onSSEEvent?(.toolCompleted(status))
                }

            case "tool_failed":
                let dataStr = currentDataLines.joined(separator: "\n")
                log("[SSE] tool_failed (elapsed=\(elapsedMs)ms)")
                if let dataBytes = dataStr.data(using: .utf8),
                   let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                    onSSEEvent?(.toolFailed(status))
                }

            case "error":
                let errorStr = currentDataLines.joined(separator: "\n").trimmingCharacters(in: .whitespaces)
                log("[SSE] error event (elapsed=\(elapsedMs)ms)")
                onSSEEvent?(.error(errorStr))

            case "final":
                let joined = currentDataLines.joined(separator: "\n")
                finalData = joined.data(using: .utf8)
                log("[SSE] final event received (elapsed=\(elapsedMs)ms, bytes=\(finalData?.count ?? 0))")
                if let data = finalData, let event = try? JSONDecoder().decode(CompletionsFinalEvent.self, from: data) {
                    onSSEEvent?(.final(event))
                }

            default:
                break
            }

            currentEvent = nil
            currentDataLines.removeAll()
        }

        for try await line in lines {
            // Heartbeat watchdog: check time since last line activity.
            // Update lastEventAt on ANY incoming line (not just complete events)
            // so late-arriving bursts from network/edge buffering don't false-positive.
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEventAt > heartbeatTimeout {
                let elapsed = Int((now - httpT0) * 1000)
                log("[SSE] heartbeat timeout — no line for \(Int(now - lastEventAt))s (elapsed=\(elapsed)ms, events=\(eventCount))")
                throw BackendError.requestFailed(statusCode: 0) // retriable
            }
            lastEventAt = now

            // SSE comment lines (prefix `:`) are valid per spec and must be ignored.
            // Backend sends a ≥512-byte `:` primer at stream start to cross iOS
            // URLSession's initial-batch buffer.
            if line.hasPrefix(":") {
                continue
            }

            if line.hasPrefix("event: ") {
                // Flush any previous event before starting a new one. This handles
                // cases where AsyncBytes.lines doesn't yield the empty line between
                // consecutive events.
                flushEvent()
                currentEvent = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data: ") {
                currentDataLines.append(String(line.dropFirst(6)))
            } else if line.isEmpty {
                // End of event block — flush (no-op if currentEvent is nil).
                flushEvent()
            }
        }

        // Handle stream ending without a trailing empty line for the last event.
        flushEvent()

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - httpT0) * 1000)
        guard let result = finalData else {
            log("[SSE] stream ended without final event (events=\(eventCount), heartbeats=\(heartbeatCount), elapsed=\(elapsed)ms)")
            throw BackendError.requestFailed(statusCode: 0)
        }

        log("[HTTP] SSE complete (events=\(eventCount), heartbeats=\(heartbeatCount), bytes=\(result.count), elapsed=\(elapsed)ms)")
        return result
    }

    /// Parse SSE text and extract the JSON data from the "event: final" event.
    /// SSE format: "event: <name>\ndata: <json>\n\n"
    func extractSSEFinalData(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        var currentEvent: String?
        var finalDataLines: [String] = []

        for line in lines {
            if line.hasPrefix("event: ") {
                currentEvent = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data: "), currentEvent == "final" {
                // SSE spec: multi-line data is split across multiple "data:" lines.
                // Concatenate all data lines in the final event (joined with newlines).
                finalDataLines.append(String(line.dropFirst(6)))
            } else if line.isEmpty {
                // Empty line = end of event block
                if currentEvent == "final" && !finalDataLines.isEmpty {
                    return finalDataLines.joined(separator: "\n")
                }
                currentEvent = nil
            }
        }
        // Handle case where stream ends without trailing empty line
        if currentEvent == "final" && !finalDataLines.isEmpty {
            return finalDataLines.joined(separator: "\n")
        }
        return nil
    }
}

// MARK: - Streaming Completions with Tool Execution Loop

extension BackendClient {
    /// Callback for SSE events during streaming completions.
    /// Allows callers to observe server-side tool progress (for UI updates, logging, etc.).
    typealias SSEEventHandler = @Sendable (CompletionsSSEEvent) -> Void

    /// Send completions with full SSE streaming and multi-turn tool execution loop.
    /// Matches TB's `sendChatCompletions()` + `onToolExecution` pattern in `llm.js`/`converse.js`.
    ///
    /// Flow:
    /// 1. Send initial request
    /// 2. Parse SSE stream for server-side tool events + final response
    /// 3. If `final` contains `tool_calls`: execute client-side tools via `ToolRegistry`
    /// 4. Append tool results to `conversation_state.harmony_messages`
    /// 5. Recursive call with updated `conversation_state` (increment `current_round`)
    /// 6. Repeat until `final` has no `tool_calls` (pure assistant response)
    ///
    /// Returns the final `CompletionsResponse` after all tool rounds complete.
    /// `privacy` is the chain's filter and restore, made by the caller from its context's owner (`PrivacyLoopScope`).
    func sendCompletionsWithTools(
        _ request: CompletionsRequest,
        privacy: PrivacyToolLoop,
        onSSEEvent: SSEEventHandler? = nil,
        invocation: ToolInvocation = .noninteractive
    ) async throws -> CompletionsResponse {
        let request = Self.augmentRequestWithDefaults(request)
        let goesFirst = try await acquireSlot(for: request)
        defer {
            llmSemaphore.release()
            if goesFirst { limits.endFirstTry(request.byok) }
        }
        return try await sendCompletionsWithToolsInternal(request, privacy: privacy, onSSEEvent: onSSEEvent, invocation: invocation, automatic: AIRequestLimits.queueJob)
    }

    /// Direct variant — bypasses the LLM semaphore. Use for user-initiated calls
    /// (agent chat, inline edit) that should not wait behind background AI.
    func sendCompletionsWithToolsDirect(
        _ request: CompletionsRequest,
        privacy: PrivacyToolLoop,
        onSSEEvent: SSEEventHandler? = nil,
        invocation: ToolInvocation = .noninteractive
    ) async throws -> CompletionsResponse {
        return try await sendCompletionsWithToolsInternal(request, privacy: privacy, onSSEEvent: onSSEEvent, invocation: invocation)
    }

    /// Build the terminal `CompletionsResponse` from a tool-loop `finalEvent`,
    /// carrying through the BYOK envelope fields (error_code/error_detail/
    /// retry_after_seconds + byok_routed/provider/tier/skip_reason). Without
    /// this the tool-loop path silently dropped them — so BYOK error codes
    /// never reached the client on the agent/compose paths (fixed 2026-05-22).
    static func responseFromFinalEvent(_ finalEvent: CompletionsFinalEvent) -> CompletionsResponse {
        CompletionsResponse(
            assistant: finalEvent.assistant,
            token_usage: finalEvent.token_usage,
            error: finalEvent.error,
            thinking: finalEvent.thinking,
            byok_routed: finalEvent.byok_routed,
            byok_provider: finalEvent.byok_provider,
            byok_tier: finalEvent.byok_tier,
            byok_skip_reason: finalEvent.byok_skip_reason,
            error_code: finalEvent.error_code,
            error_detail: finalEvent.error_detail,
            retry_after_seconds: finalEvent.retry_after_seconds
        )
    }

    /// Shared implementation for both semaphore-gated and direct tool-loop completions calls.
    /// Privacy: the request's own texts are filtered once, in the first round; a request the loop is given again (a
    /// resume) was filtered when it was first sent, and only the chain's check runs. A 429 retry runs the check too.
    /// Each round's tool calls are prepared against what the chain carried (`PrivacyToolCall`), and its outputs are
    /// filtered in one call after the ID translator, before any is appended. A filter failure throws before the
    /// round is sent, and no retry here catches it. The answer and the texts the stream shows are restored.
    private func sendCompletionsWithToolsInternal(
        _ request: CompletionsRequest,
        privacy: PrivacyToolLoop,
        onSSEEvent: SSEEventHandler?,
        invocation: ToolInvocation = .noninteractive,
        automatic: Bool = false
    ) async throws -> CompletionsResponse {
        let onSSEEvent = privacy.restoring(onSSEEvent)
        // Stamp app-level defaults (e.g., user's global web-search toggle) once on
        // the entry request. The tool loop's continuation rounds rebuild
        // `currentRequest` from `request.web_search_enabled`, so the augmentation
        // here also covers every subsequent round. See augmentRequestWithDefaults.
        var request = Self.augmentRequestWithDefaults(request)
        if privacy.started {
            try privacy.check()
        } else {
            request = try await Self.filteredFirstRound(request, privacy: privacy)
        }

        var currentRequest = request
        var round = 0

        while true {
            try Task.checkCancellation()
            round += 1

            BackgroundSyncLogger.logDebug("[BackendClient] Tool round \(round) starting...")

            // 429 throttle retry loop (matches TB's throttle loop in llm.js)
            var throttleAttempt = 0
            var wasThrottled = false
            let finalEvent: CompletionsFinalEvent
            while true {
                try Task.checkCancellation()
                do {
                    let sentAt = Date()
                    finalEvent = try await sendStreamingCompletions(currentRequest.flagged(privacy.flagged), onSSEEvent: onSSEEvent)
                    limits.noteAnswer(error: finalEvent.error, errorCode: finalEvent.error_code, tier: finalEvent.byok_tier, byok: request.byok,
                                      retryAfter: finalEvent.retry_after_seconds, sentAt: sentAt)
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // 429 throttle → retry the same round (preserves conversation_state).
                    if case BackendError.requestFailed(statusCode: 429) = error {
                        // An automatic request's first round is not retried here, holding its slot: its job is
                        // asked again later, after the rate limit, holding none (`acquireSlot`, ios#1969). AI turned
                        // off while the request was out ends it as AI off, as the retry's own check would have. A later
                        // round is retried in place below: ending the job there would throw away the rounds already
                        // answered and ask them again.
                        if automatic && round == 1 {
                            try refuseIfAIOff()
                            throw error
                        }
                        wasThrottled = true
                        throttleAttempt += 1
                        if throttleAttempt == 1 {
                            onSSEEvent?(.throttled)
                        }
                        let backoff = min(1.5 * pow(1.5, Double(throttleAttempt - 1)) + Double.random(in: 0...0.5), 5.0)
                        BackgroundSyncLogger.logDebug("[BackendClient] Throttled (429), retry #\(throttleAttempt) after \(String(format: "%.1f", backoff))s")
                        try await Task.sleep(for: .seconds(backoff))
                        // At least the wait the backend asked for after this request's own 429 (`AIRequestLimits`).
                        try await limits.waitOutRateLimit()
                        try privacy.check()
                        continue
                    }
                    // Connection-lost class — a truncated final, a stall / no-final
                    // (requestFailed 0), OR a mid-stream network drop (airplane mode,
                    // signal loss → URLError). Surface as a resumable error carrying
                    // THIS round's input (the last good conversation_state), so the
                    // caller's manual "tap to retry" resumes instead of restarting;
                    // all prior rounds' completed tools/thinking are preserved.
                    if Self.isConnectionLost(error) {
                        throw ChatConnectionLostError(resumeRequest: currentRequest, privacy: privacy)
                    }
                    throw error
                }
            }
            if wasThrottled {
                onSSEEvent?(.throttleEnded)
            }

            // If no tool_calls in the final event, we're done — return the response
            guard let toolCalls = finalEvent.tool_calls, !toolCalls.isEmpty else {
                BackgroundSyncLogger.logDebug("[BackendClient] Round \(round): no tool_calls — done")
                return try privacy.restored(Self.responseFromFinalEvent(finalEvent))
            }

            // Execute client-side tools
            guard var conversationState = finalEvent.conversation_state else {
                BackgroundSyncLogger.logDebug("[BackendClient] tool_calls received but no conversation_state — returning as-is")
                return try privacy.restored(Self.responseFromFinalEvent(finalEvent))
            }

            BackgroundSyncLogger.logDebug("[BackendClient] Round \(round): \(toolCalls.count) tool_calls, harmony_messages=\(conversationState.harmony_messages.count)")

            let toolRegistry = ToolRegistry.shared
            // Lazy boot: register the client-side tool set on first use instead of
            // at launch (idempotent). This is the "block the first tool call, not
            // boot" point — registration is moved off the cold-launch CPU burst.
            await toolRegistry.ensureDefaultToolsRegistered()
            var toolResults: [ToolResult] = []
            // The round's recorder, on the invocation every call of the round gets: a tool that cuts or excerpts
            // records the text there and writes its handle (`PrivacyToolRound`).
            let recorder = privacy.recorder()
            let roundInvocation = invocation.with(privacyRound: privacy.roundScope(recorder))
            var outputs: [String] = []

            for toolCall in toolCalls {
                try Task.checkCancellation()

                let toolName = toolCall.function.name
                BackgroundSyncLogger.logDebug("[AIChatDebug] Executing client-side tool: \(toolName) (call_id=\(toolCall.id.prefix(8)))")
                BackgroundSyncLogger.logDebug("[AIChatDebug]   args: \(toolCall.function.arguments.utf8.count) bytes")

                // Fire tool-started event for client-side tools (matching server-side SSE events)
                onSSEEvent?(.toolStarted(ToolStatusEvent(
                    execution_id: nil, call_id: toolCall.id,
                    display_label: ToolRegistry.activityLabel(for: toolName), tool_name: toolName,
                    success: nil, elapsed_ms: nil, error: nil, result: nil
                )))

                let result: ToolExecutionResult
                switch Self.preparedCall(toolName, arguments: toolCall.function.arguments, privacy: privacy) {
                case .refused(let refusal):
                    BackgroundSyncLogger.logDebug("[PrivacyFilter] tool call \(toolName) not run: \(refusal)")
                    result = ToolExecutionResult(output: privacy.toolCalls.result(refusal), ok: false)
                case .run(let prepared):
                    // A call that does not return normally drops what it recorded: the round judges only calls
                    // that returned.
                    let registered = recorder.registrationCount
                    result = await toolRegistry.execute(
                        name: toolName, arguments: prepared.arguments, invocation: roundInvocation.with(forwardedArguments: prepared.forwarded, stored: prepared.stored))
                    if !result.ok { recorder.drop(from: registered) }
                }
                toolResults.append(ToolResult(call_id: toolCall.id, output: result.output, ok: result.ok))

                // Fire tool-completed event for client-side tools
                onSSEEvent?(.toolCompleted(ToolStatusEvent(
                    execution_id: nil, call_id: toolCall.id,
                    display_label: ToolRegistry.activityLabel(for: toolName), tool_name: toolName,
                    success: result.ok, elapsed_ms: nil, error: nil, result: nil
                )))

                // Translate real IDs → numeric IDs in tool output (matching TB's processStringTBtoLLM)
                outputs.append(await ChatIdTranslator.shared.processToolOutputForLLM(result.output))
            }

            // Every output of the round filtered in one call, then appended (matching TB's pattern).
            let filteredOutputs = try await Self.filteredToolRound(outputs, recorder: recorder, privacy: privacy)
            for (toolCall, output) in zip(toolCalls, filteredOutputs) {
                conversationState.harmony_messages.append(HarmonyMessage(
                    role: "tool",
                    content: output,
                    thinking: nil,
                    tool_calls: nil,
                    tool_call_id: toolCall.id
                ))
            }

            conversationState.current_round = round

            // Continue to next round with updated conversation state
            currentRequest = CompletionsRequest(
                messages: request.messages,
                client_timezone: request.client_timezone,
                disable_tools: request.disable_tools,
                web_search_enabled: request.web_search_enabled,
                conversation_state: conversationState,
                byok: request.byok
            )

            BackgroundSyncLogger.logDebug("[BackendClient] Tool round \(round) complete (\(toolResults.count) tools, harmony_messages=\(conversationState.harmony_messages.count))")
        }
    }

    /// A tool call ready to run, or refused. A flagged chain's call goes through `PrivacyToolCall` (its arguments
    /// restored on a copy, the ones it forwards to a third party kept as the model wrote them); empty argument text is
    /// the empty object, as the backend reads it. An unflagged chain's call runs with its arguments as written, an
    /// undecodable set as none, as before the filter.
    static func preparedCall(_ tool: String, arguments: String, privacy: PrivacyToolLoop) -> PreparedToolCall {
        guard privacy.flagged else {
            let object = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
            return .run((object.compactMapValues(jsonValueFromAny), nil, nil))
        }
        let text = arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : arguments
        switch privacy.toolCalls.prepare(tool: tool, arguments: text, carried: privacy.carried) {
        case .refused(let refusal):
            return .refused(refusal)
        case .run(let prepared):
            return .run((prepared.arguments.compactMapValues(jsonValueFromAny), prepared.forwarded.compactMapValues(jsonValueFromAny), prepared.stored))
        }
    }

    enum PreparedToolCall {
        case run((arguments: [String: JSONValue], forwarded: [String: JSONValue]?, stored: [String: PrivacyEncodedText]?))
        case refused(PrivacyToolCall.Refusal)
    }

    /// The chain's first round filtered off this actor, as a single request is (`filtered(_:by:)`).
    @concurrent
    private nonisolated static func filteredFirstRound(_ request: CompletionsRequest, privacy: PrivacyToolLoop) async throws -> CompletionsRequest {
        let filtered = try privacy.first(request)
        #if DEBUG
        BackgroundSyncLogger.logDebug("[PrivacyFilter] tool loop first round: \(privacy.carried.placeholders.count) placeholders, flagged=\(privacy.flagged)")
        #endif
        return filtered
    }

    /// A round's tool outputs filtered off this actor: a large page can hold the context's lock for a while.
    @concurrent
    private nonisolated static func filteredToolRound(_ outputs: [String], recorder: PrivacyToolRound, privacy: PrivacyToolLoop) async throws -> [String] {
        let filtered = try privacy.round(outputs: outputs, recorder: recorder)
        #if DEBUG
        BackgroundSyncLogger.logDebug("[PrivacyFilter] tool round: \(outputs.count) outputs, \(privacy.carried.placeholders.count) placeholders")
        #endif
        return filtered
    }

    /// Recursively convert `Any` from JSONSerialization to `JSONValue`.
    static func jsonValueFromAny(_ value: Any) -> JSONValue? {
        if let s = value as? String { return .string(s) }
        // Check Bool before Int/Double — JSON bools deserialize as NSNumber.
        // CFBooleanGetTypeID() distinguishes true booleans from numeric NSNumbers.
        if let n = value as? NSNumber, CFBooleanGetTypeID() == CFGetTypeID(n) {
            return .bool(n.boolValue)
        }
        if let i = value as? Int { return .int(i) }
        if let d = value as? Double { return .double(d) }
        if let arr = value as? [Any] { return .array(arr.compactMap { jsonValueFromAny($0) }) }
        if let dict = value as? [String: Any] { return .dictionary(dict.compactMapValues { jsonValueFromAny($0) }) }
        return nil
    }

    /// Send a single completions request and parse the SSE stream incrementally.
    /// Returns the `CompletionsFinalEvent` from the `event: final` SSE event.
    /// Calls `onSSEEvent` for intermediate events (tool_started, tool_completed, etc.).
    /// Uses heartbeat watchdog for stall detection.
    private func sendStreamingCompletions(
        _ request: CompletionsRequest,
        onSSEEvent: SSEEventHandler?
    ) async throws -> CompletionsFinalEvent {
        try checkForbiddenBackoff()

        // Filtered by the tool loop's chain before it gets here (`PrivacyToolLoop`).
        let (urlRequest, body, _) = try await makeCompletionsRequest(request, privacy: nil)
        BackgroundSyncLogger.logDebug("[BackendClient] completions (streaming) request: \(body.count) bytes")
        BackgroundSyncLogger.logAIProcessing("[HTTP] request START (streaming, \(body.count) bytes)")

        let finalData = try await readSSEStreamIncremental(urlRequest, onSSEEvent: onSSEEvent)
        return try Self.decodeFinalEvent(finalData)
    }

    /// Decode the SSE `final` event body, distinguishing a TRUNCATED stream (cut in
    /// transit → non-parseable JSON → `BackendError.streamTruncated`, resumable) from
    /// a genuine CONTRACT decode error (well-formed JSON, wrong shape → rethrown so a
    /// real bug surfaces instead of being silently retried). The backend always emits
    /// the final via JSON.stringify, so a body that doesn't even parse as JSON means
    /// the tail was cut in transit.
    static func decodeFinalEvent(_ finalData: Data) throws -> CompletionsFinalEvent {
        do {
            return try JSONDecoder().decode(CompletionsFinalEvent.self, from: finalData)
        } catch {
            let isWellFormedJSON = (try? JSONSerialization.jsonObject(with: finalData)) != nil
            #if DEBUG
            BackgroundSyncLogger.logDebug("[BackendClient] final decode failed (wellFormedJSON=\(isWellFormedJSON), \(finalData.count) bytes): \(error)")
            #endif
            if isWellFormedJSON {
                throw error  // complete but wrong shape → surface the real decode error
            }
            throw BackendError.streamTruncated  // cut in transit → resumable
        }
    }

    /// Classify an error as a transient CONNECTION LOSS that the agent-chat tool
    /// loop should surface as a resumable `ChatConnectionLostError`:
    /// - a truncated `final` (`streamTruncated`),
    /// - a stall / stream-ended-without-final / non-HTTP response (`requestFailed 0`),
    /// - a mid-stream network drop — airplane mode, signal loss, no connectivity,
    ///   timeout, host/DNS failure (the `URLError` network codes).
    /// Excludes `URLError.cancelled` (a user-initiated stop, not a connection loss)
    /// and genuine server/client errors (4xx/5xx/auth) — those still surface normally.
    static func isConnectionLost(_ error: Error) -> Bool {
        if case BackendError.streamTruncated = error { return true }
        if case BackendError.requestFailed(statusCode: 0) = error { return true }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .networkConnectionLost, .notConnectedToInternet, .timedOut,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed,
                 .resourceUnavailable:
                return true
            default:
                return false  // .cancelled (user stop) and everything else
            }
        }
        return false
    }

    /// Parse a full SSE text into structured events, calling the handler for each.
    /// Returns the final event. Matches TB's `readSSEStream()` in `llm.js`.
    func parseSSEStream(
        _ text: String,
        onSSEEvent: SSEEventHandler?
    ) throws -> CompletionsFinalEvent {
        let lines = text.components(separatedBy: "\n")
        var currentEvent: String?
        var currentDataLines: [String] = []
        var finalEvent: CompletionsFinalEvent?

        for line in lines {
            if line.hasPrefix("event: ") {
                currentEvent = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                currentDataLines.removeAll()
            } else if line.hasPrefix("data: "), let eventType = currentEvent {
                let dataStr = String(line.dropFirst(6))
                // SSE spec: multi-line data is split across multiple "data:" lines.
                // Accumulate all data lines for the current event.
                currentDataLines.append(dataStr)

                // For non-final events, process immediately (they're single-line).
                // Final event is processed on the empty-line boundary to collect all data lines.
                switch eventType {
                case "keepalive":
                    onSSEEvent?(.keepalive)

                case "tool_started":
                    let dataBytes = dataStr.data(using: .utf8) ?? Data()
                    if let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                        BackgroundSyncLogger.logDebug("[AIChatDebug] SSE tool_started: \(status.display_label ?? status.tool_name ?? "unknown")")
                        onSSEEvent?(.toolStarted(status))
                    }

                case "tool_completed":
                    let dataBytes = dataStr.data(using: .utf8) ?? Data()
                    if let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                        BackgroundSyncLogger.logDebug("[AIChatDebug] SSE tool_completed: \(status.display_label ?? status.tool_name ?? "unknown") success=\(status.success ?? true)")
                        onSSEEvent?(.toolCompleted(status))
                    }

                case "tool_failed":
                    let dataBytes = dataStr.data(using: .utf8) ?? Data()
                    if let status = try? JSONDecoder().decode(ToolStatusEvent.self, from: dataBytes) {
                        onSSEEvent?(.toolFailed(status))
                    }

                case "error":
                    let errorStr = dataStr.trimmingCharacters(in: .whitespaces)
                    onSSEEvent?(.error(errorStr))

                default:
                    break
                }
            } else if line.isEmpty {
                // Empty line = end of event block.
                // Process accumulated multi-line data for final events.
                if currentEvent == "final" && !currentDataLines.isEmpty {
                    let joined = currentDataLines.joined(separator: "\n")
                    let dataBytes = joined.data(using: .utf8) ?? Data()
                    let event = try JSONDecoder().decode(CompletionsFinalEvent.self, from: dataBytes)
                    onSSEEvent?(.final(event))
                    finalEvent = event
                }
                currentEvent = nil
                currentDataLines.removeAll()
            }
        }

        // Handle stream ending without trailing empty line
        if currentEvent == "final" && !currentDataLines.isEmpty {
            let joined = currentDataLines.joined(separator: "\n")
            let dataBytes = joined.data(using: .utf8) ?? Data()
            let event = try JSONDecoder().decode(CompletionsFinalEvent.self, from: dataBytes)
            onSSEEvent?(.final(event))
            finalEvent = event
        }

        guard let result = finalEvent else {
            BackgroundSyncLogger.logChatError("SSE stream ended without final event (no result parsed)")
            throw BackendError.requestFailed(statusCode: 0)
        }
        return result
    }
}

// MARK: - Sync Relay: HTTPS AI Cache Probe

extension BackendClient {
    /// HTTPS-based AI cache probe for background tasks (BGProcessingTask).
    /// Bridges HTTP → WSS via the sync relay Durable Object.
    /// Used when WebSocket isn't available (app in background).
    private static var relayBaseURL: String { BackendConfig.syncBaseURL }

    func probeAICacheHTTPS(keys: [String]) async -> [String: AICacheResult]? {
        guard !keys.isEmpty else { return nil }

        guard let token = await currentAuthToken() else {
            BackgroundSyncLogger.logDebug("[BackendClient] HTTPS probe skipped — no auth token")
            return nil
        }

        guard let url = URL(string: "\(Self.relayBaseURL)/ai-cache/probe") else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 2 // 2s to match TB's probe timeout
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["keys": keys])

        do {
            let (data, response) = try await sharedEphemeralSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  200..<300 ~= httpResponse.statusCode else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                BackgroundSyncLogger.logDebug("[BackendClient] HTTPS probe HTTP \(code)")
                return nil
            }

            struct ProbeResponse: Decodable {
                let results: [String: AICacheResult]
            }
            let probeResponse = try JSONDecoder().decode(ProbeResponse.self, from: data)
            let hitCount = probeResponse.results.count
            BackgroundSyncLogger.logDebug("[BackendClient] HTTPS probe: \(hitCount) hit(s) for \(keys.count) key(s)")
            return probeResponse.results.isEmpty ? nil : probeResponse.results
        } catch {
            BackgroundSyncLogger.logDebug("[BackendClient] HTTPS probe error: \(error)")
            return nil
        }
    }

    /// A one-time pass for one Device Sync connect, from `relayBaseURL` (the connect's own snapshot of
    /// the relay, `BackendConfig.syncEndpoints`). Device Sync's socket does not send the sign-in token:
    /// the token goes only in the Authorization header of this HTTPS request, and the socket opens
    /// with the pass (`DeviceSyncService.socketURL`). The pass is good for one connect, for a few
    /// seconds. nil on any failure: the caller retries through its own reconnect.
    static func requestSyncConnectPass(
        token: String,
        relayBaseURL: String,
        session: URLSession = sharedEphemeralSession
    ) async -> String? {
        guard let url = URL(string: "\(relayBaseURL)/ws/pass") else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await session.data(for: request, delegate: OwnServerRedirectPolicy.shared)
            guard let httpResponse = response as? HTTPURLResponse,
                  200..<300 ~= httpResponse.statusCode else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                BackgroundSyncLogger.logDebug("[BackendClient] Sync connect pass HTTP \(code)")
                return nil
            }

            struct PassResponse: Decodable {
                let pass: String
            }
            let pass = try JSONDecoder().decode(PassResponse.self, from: data).pass
            return pass.isEmpty ? nil : pass
        } catch {
            BackgroundSyncLogger.logDebug("[BackendClient] Sync connect pass error: \(error)")
            return nil
        }
    }
}

// MARK: - Account & Usage API

extension BackendClient {
    func fetchAccountInfo() async throws -> AccountInfo {
        guard let token = await currentAuthToken() else {
            throw BackendError.unauthorized
        }

        var request = URLRequest(url: baseURL.appending(path: "/whoami"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")

        let (data, response) = try await sharedEphemeralSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              200..<300 ~= httpResponse.statusCode else {
            throw BackendError.requestFailed(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0
            )
        }

        let info = try JSONDecoder().decode(AccountInfo.self, from: data)
        if !info.loggedIn {
            throw BackendError.accountGone
        }
        return info
    }

    func fetchUsageStats() async throws -> UsageStats {
        guard let token = await currentAuthToken() else {
            throw BackendError.unauthorized
        }

        var request = URLRequest(url: baseURL.appending(path: "/usage/stats"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")

        let (data, response) = try await sharedEphemeralSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              200..<300 ~= httpResponse.statusCode else {
            throw BackendError.requestFailed(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0
            )
        }

        return try JSONDecoder().decode(UsageStats.self, from: data)
    }

    // MARK: - BYOK endpoints

    /// `GET /byok/models` — returns the 3-level allow-list catalog (provider → tier → [model]).
    /// Backend sets Cache-Control 24h; the iOS-side cache decision is up to the caller.
    func fetchBYOKModels() async throws -> BYOKModelCatalog {
        guard let token = await currentAuthToken() else {
            throw BackendError.unauthorized
        }

        var request = URLRequest(url: baseURL.appending(path: "/byok/models"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")

        let (data, response) = try await sharedEphemeralSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              200..<300 ~= httpResponse.statusCode else {
            throw BackendError.requestFailed(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0
            )
        }

        return try JSONDecoder().decode(BYOKModelCatalog.self, from: data)
    }

    /// `POST /byok/list-models` — list the model IDs the user's key can actually
    /// access at the provider. Diagnostic for "why does my BYOK smoke 404": the
    /// caller cross-references this against the catalog to show which models the
    /// key is entitled to. Relays the key through the backend (relay-not-store).
    /// Never throws on provider errors — returns a `BYOKListModelsResult` with
    /// `ok=false` + an error_code so callers can render the reason.
    /// `session` is the sign-in; tests pass their own.
    func listBYOKModels(
        provider: String, apiKey: String, session: TabMailTokenCoordinator.RefreshResult? = nil
    ) async -> BYOKListModelsResult {
        let current = if let session { session } else { await currentSession() }
        let token: String
        switch current {
        case .success(let t): token = t
        case .transientFailure:
            return BYOKListModelsResult(ok: false, models: nil, error_code: "transport_error", error_detail: TabMailTokenCoordinator.RefreshResult.retryLaterText, retry_after_seconds: nil)
        case .permanentFailure, .noSession:
            return BYOKListModelsResult(ok: false, models: nil, error_code: "unauthorized", error_detail: "Not signed in", retry_after_seconds: nil)
        }
        var request = URLRequest(url: baseURL.appending(path: "/byok/list-models"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Client-Version")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["provider": provider, "api_key": apiKey])

        do {
            let (data, response) = try await sharedEphemeralSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return BYOKListModelsResult(ok: false, models: nil, error_code: "transport_error", error_detail: "No HTTP response", retry_after_seconds: nil)
            }
            if http.statusCode == 401 {
                return BYOKListModelsResult(ok: false, models: nil, error_code: "unauthorized", error_detail: "Authorization failed", retry_after_seconds: nil)
            }
            // 200 (ok=true) and 200-with-ok=false both decode the same shape.
            return try JSONDecoder().decode(BYOKListModelsResult.self, from: data)
        } catch {
            return BYOKListModelsResult(ok: false, models: nil, error_code: "transport_error", error_detail: error.localizedDescription, retry_after_seconds: nil)
        }
    }

    /// BYOK smoke test — drives a real production conversation through the
    /// normal `/completions/chat` endpoint with the user's BYOK key attached
    /// for the chosen tier. Validates the entire pipeline end-to-end: auth
    /// gateway → BYOK routing fork → provider adapter → SSE stream →
    /// server-side tool execution → final response.
    ///
    /// The exact conversation, tools, and validation pass are determined by
    /// `profile` — see `BYOKSmokeProfile`. Callers should run multiple profiles
    /// per (provider, tier, model) to cover divergent code paths.
    ///
    /// Never throws: any error is surfaced inside the returned `BYOKSmokeResult`
    /// (`ok=false`, populated `errorCode` + `errorDetail`). Callers render the
    /// stage list as a checklist.
    ///
    /// Cost: a single real LLM round-trip on the user's BYOK provider per
    /// profile (multi-tool profiles do TWO internal round-trips because of the
    /// tool loop, charged to the user's key).
    func runBYOKSmoke(
        tier: String,
        provider: String,
        model: String,
        apiKey: String,
        profile: BYOKSmokeProfile = .compose
    ) async -> BYOKSmokeResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let systemPromptName = profile.systemPromptName(tier: tier)
        let logCtx = "\(provider)/\(model)/\(tier)/\(profile.rawValue)"
        // Arbitrary future date so the model can't guess the day-of-week from
        // memory — the only way to produce the expected fragment is to call
        // the tool. Day/result computed in UTC to match the server tools.
        let fixture = BYOKSmokeFixture.make()
        let expectedFragments = profile.expectedTextFragments(fixture)

        // Don't ever log the apiKey itself — but everything else about the
        // request is useful for post-mortem debugging if a smoke fails.
        BackgroundSyncLogger.logAIProcessing(
            "[BYOK_SMOKE \(logCtx)] START prompt=\(systemPromptName) date=\(fixture.date) " +
            "expected_tools=\(profile.expectedTools.sorted().joined(separator: ",")) " +
            "expected_fragments=\(expectedFragments.joined(separator: ",")) " +
            "key_prefix=\(String(apiKey.prefix(7)))…"
        )

        let systemMessage = CompletionsMessage(
            role: "system",
            content: systemPromptName,
            vars: [:]
        )
        let userMessage = CompletionsMessage(
            role: "user",
            content: profile.userMessage(fixture),
            vars: [:]
        )

        let bundle = BYOKConfig(
            background: tier == "background" ? BYOKTierConfig(provider: provider, api_key: apiKey, model: model) : nil,
            interactive: tier == "interactive" ? BYOKTierConfig(provider: provider, api_key: apiKey, model: model) : nil
        )

        let request = CompletionsRequest(
            messages: [systemMessage, userMessage],
            client_timezone: TimeZone.current.identifier,
            disable_tools: false,
            web_search_enabled: false,
            conversation_state: nil,
            byok: bundle
        )

        let observer = BYOKSmokeObserver(logContext: logCtx)
        let handler: SSEEventHandler = { event in
            observer.record(event)
        }

        var response: CompletionsResponse?
        var transportError: Error?
        do {
            response = try await sendCompletionsWithToolsDirect(
                request, privacy: try PrivacyToolLoop(.text, scope: .single()), onSSEEvent: handler)
        } catch {
            transportError = error
            BackgroundSyncLogger.logAIProcessing(
                "[BYOK_SMOKE \(logCtx)] TRANSPORT_ERROR type=\(type(of: error)) " +
                "desc=\(error.localizedDescription)"
            )
        }

        let latencyMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let snap = observer.snapshot()

        // Pre-assembly snapshot dump — useful when stages later report
        // "missing tool X" so we can see which tools actually fired.
        BackgroundSyncLogger.logAIProcessing(
            "[BYOK_SMOKE \(logCtx)] PRE_ASSEMBLE " +
            "events=\(snap.eventCount) " +
            "tool_started=[\(snap.toolStartedNames.sorted().joined(separator: ","))] " +
            "tool_completed=[\(snap.toolCompletedNames.sorted().joined(separator: ","))] " +
            "tool_failed=[\(snap.toolFailedNames.sorted().joined(separator: ","))] " +
            "backend_error=\(snap.backendError ?? "-") " +
            "byok_routed=\(response?.byok_routed.map(String.init(describing:)) ?? "nil") " +
            "byok_provider=\(response?.byok_provider ?? "-") " +
            "byok_tier=\(response?.byok_tier ?? "-") " +
            "byok_skip_reason=\(response?.byok_skip_reason ?? "-") " +
            "response_error_code=\(response?.error_code ?? "-") " +
            "response_error=\(response?.error ?? "-") " +
            "assistant_len=\(response?.assistant?.count ?? 0)"
        )

        let result = Self.assembleSmokeResult(
            response: response,
            transportError: transportError,
            snapshot: snap,
            latencyMs: latencyMs,
            profile: profile,
            expectedFragments: expectedFragments
        )

        let stageLine = result.stages.map {
            "\($0.ok ? "+" : "-")\($0.name)\($0.detail.map { " (\($0))" } ?? "")"
        }.joined(separator: " | ")
        BackgroundSyncLogger.logAIProcessing(
            "[BYOK_SMOKE \(logCtx)] DONE ok=\(result.ok) latency=\(latencyMs)ms " +
            "stages: \(stageLine)"
        )

        return result
    }

    /// Pure assembly logic — kept separate so tests can feed in synthetic
    /// `BYOKSmokeObserver.Snapshot` + `CompletionsResponse` and assert the
    /// stage list, without spinning up URLSession.
    static func assembleSmokeResult(
        response: CompletionsResponse?,
        transportError: Error?,
        snapshot snap: BYOKSmokeObserver.Snapshot,
        latencyMs: Int,
        profile: BYOKSmokeProfile,
        expectedFragments: [String]
    ) -> BYOKSmokeResult {
        var stages: [BYOKSmokeStage] = []
        let expectedTools = profile.expectedTools
        let expectedToolsList = expectedTools.sorted().joined(separator: ", ")

        // Stage 1 — backend stream opened.
        let streamOpened = snap.sawAnyEvent || response != nil
        stages.append(BYOKSmokeStage(
            name: "Backend stream opened",
            ok: streamOpened,
            detail: streamOpened ? nil : "no events received before transport failure"
        ))

        // Stages 2 & 3 — tool call + execution. ONLY for tool-calling profiles
        // (compose, agent). Summary is a summarization prompt per the catalog —
        // it does no tool check (forcing one reads as prompt injection and gets
        // refused). When expectedTools is empty, skip both stages entirely.
        if !expectedTools.isEmpty {
            // Stage 2 — model invoked every expected tool (multi-tool profiles
            // require both). Surface which expected tools the model skipped and
            // which unexpected tools (if any) it called instead.
            let missingStarted = expectedTools.subtracting(snap.toolStartedNames)
            let extraStarted = snap.toolStartedNames.subtracting(expectedTools).sorted()
            let toolCalled = missingStarted.isEmpty
            let toolCalledDetail: String?
            if toolCalled {
                toolCalledDetail = "called \(expectedToolsList)"
            } else if snap.toolStartedNames.isEmpty {
                toolCalledDetail = "model returned without invoking any tool"
            } else if extraStarted.isEmpty {
                toolCalledDetail = "missing: \(missingStarted.sorted().joined(separator: ", "))"
            } else {
                toolCalledDetail = "missing: \(missingStarted.sorted().joined(separator: ", "))" +
                    "; unexpected: \(extraStarted.joined(separator: ", "))"
            }
            stages.append(BYOKSmokeStage(
                name: "Model called \(expectedToolsList)",
                ok: toolCalled,
                // Keep the specific reason (no tool / missing X / unexpected Y) — it's
                // useful for debugging. The stage is non-fatal (`fatal: false`), so it
                // never fails the smoke; a capable model answering directly is fine.
                detail: toolCalledDetail,
                fatal: false
            ))

            // Stage 3 — server executed every expected tool successfully. Any tool
            // in expected ∩ failed counts as a failure for stage 3.
            let missingCompleted = expectedTools.subtracting(snap.toolCompletedNames)
            let anyFailed = !expectedTools.intersection(snap.toolFailedNames).isEmpty
            let toolCompleted = missingCompleted.isEmpty && !anyFailed
            let toolCompletedDetail: String?
            if toolCompleted {
                toolCompletedDetail = nil
            } else if anyFailed {
                let failed = expectedTools.intersection(snap.toolFailedNames).sorted().joined(separator: ", ")
                toolCompletedDetail = "tool_failed for: \(failed)"
            } else if !missingStarted.isEmpty {
                toolCompletedDetail = "tools were never invoked"
            } else {
                toolCompletedDetail = "tool_started but no completion for: \(missingCompleted.sorted().joined(separator: ", "))"
            }
            stages.append(BYOKSmokeStage(
                name: "Server executed \(expectedToolsList)",
                ok: toolCompleted,
                detail: toolCompletedDetail,
                fatal: false
            ))
        }

        // Stage 4 — backend flagged the response as BYOK-routed. If false, the
        // request fell through to the TabMail pool.
        let byokRouted = response?.byok_routed ?? false
        let byokRoutedDetail: String?
        if byokRouted {
            byokRoutedDetail = "tier=\(response?.byok_tier ?? "?") provider=\(response?.byok_provider ?? "?")"
        } else if let skip = response?.byok_skip_reason {
            byokRoutedDetail = "skipped: \(skip)"
        } else {
            byokRoutedDetail = "backend did not set byok_routed=true"
        }
        stages.append(BYOKSmokeStage(
            name: "BYOK routing confirmed",
            ok: byokRouted,
            detail: byokRoutedDetail
        ))

        // Stage 5 — final response received with assistant text.
        let finalText = response?.assistant
        let hasFinal = !(finalText?.isEmpty ?? true)
        stages.append(BYOKSmokeStage(
            name: "Final response received",
            ok: hasFinal,
            detail: hasFinal ? String(finalText!.prefix(200)) : "no assistant text in final event"
        ))

        // Stage 6 — response contains every expected text fragment (case-
        // insensitive). For multi-tool profiles every fragment must appear.
        let fragments = expectedFragments
        let missingFragments = fragments.filter { frag in
            finalText?.range(of: frag, options: .caseInsensitive) == nil
        }
        let fragmentsOk = missingFragments.isEmpty && hasFinal
        let fragsLabel = fragments.joined(separator: " + ")
        stages.append(BYOKSmokeStage(
            name: "Response mentions \(fragsLabel)",
            ok: fragmentsOk,
            detail: fragmentsOk ? nil : "missing: \(missingFragments.joined(separator: ", "))"
        ))

        // Resolve a single error_code / error_detail. Priority order:
        //   1. Backend BYOK provider-error envelope (4xx/5xx mapped by gateway)
        //   2. Transport / HTTP error (auth, network)
        //   3. SSE `error` event (backend-internal failure mid-stream)
        var errorCode: String? = response?.error_code
        var errorDetail: String? = response?.error_detail ?? response?.error
        if errorCode == nil, let te = transportError {
            switch te {
            case BackendError.unauthorized, is SignInEndedError: errorCode = "unauthorized"
            case BackendError.forbidden: errorCode = "forbidden"
            case BackendError.requestFailed(let st): errorCode = "http_\(st)"
            default: errorCode = "transport_error"
            }
            errorDetail = te.localizedDescription
        }
        if errorCode == nil, let backendErr = snap.backendError {
            errorCode = "backend_error"
            errorDetail = backendErr
        }

        // Only FATAL stages gate the verdict. Non-fatal (informational) stages —
        // model-called-tool / server-executed-tool — are surfaced but don't fail
        // the smoke (a capable model answering correctly without a tool is still
        // a successful BYOK round-trip).
        let allOk = stages.allSatisfy { $0.fatal ? $0.ok : true } && errorCode == nil

        return BYOKSmokeResult(
            ok: allOk,
            stages: stages,
            latencyMs: latencyMs,
            errorCode: errorCode,
            errorDetail: errorDetail,
            finalText: finalText,
            byokRouted: response?.byok_routed,
            byokProvider: response?.byok_provider,
            byokTier: response?.byok_tier
        )
    }
}

enum BackendError: Error, LocalizedError {
    case requestFailed(statusCode: Int)
    case unauthorized
    case accountGone  // `/whoami` answered that the access token is not signed in (refused or expired)
    case forbidden    // 403 — dev access denied or feature disabled; exponential backoff active
    /// The SSE stream reached a clean end-of-stream but the `final` event body
    /// was incomplete — i.e. the response was cut in transit (flush/close race,
    /// edge or device buffering) and `JSONDecoder` saw truncated, non-parseable
    /// JSON. Distinct from `requestFailed(0)` (a thrown network/stall error) and
    /// from a contract `typeMismatch` (well-formed JSON, wrong shape). On the
    /// agent-chat tool loop this is converted to a resumable `ChatConnectionLostError`
    /// (the failed round is re-runnable from the last good conversation_state).
    case streamTruncated

    /// Whether this error is retriable (network errors, timeouts, 429, 5xx).
    var isRetriable: Bool {
        switch self {
        case .unauthorized, .accountGone, .forbidden: return false
        // Not auto-retried: the tool-loop path converts it to a resumable
        // ChatConnectionLostError surfaced as a manual "tap to retry" affordance.
        case .streamTruncated: return false
        case .requestFailed(let code):
            // Retry: 0 (network failure), 408 (timeout), 429 (rate limit), 5xx (server error)
            // Don't retry: other 4xx (client error — our request is wrong)
            return code == 0 || code == 408 || code == 429 || (500...599).contains(code)
        }
    }

    var errorDescription: String? {
        switch self {
        case .requestFailed(let code): return "Request failed: \(code)"
        case .unauthorized: return "Unauthorized (401)"
        case .accountGone: return "Account no longer exists"
        case .forbidden: return "Forbidden (403) — backing off"
        case .streamTruncated: return "Response was cut off in transit"
        }
    }
}

/// Thrown by the agent-chat tool loop when a round's streamed `final` event was
/// truncated in transit (`BackendError.streamTruncated`). Carries the request
/// needed to RESUME the interrupted turn from the last good `conversation_state`
/// — re-running ONLY the failed round, so completed tool calls and prior thinking
/// are preserved and never re-executed.
///
/// This is deliberately a DISTINCT type from the fork/resend pathways (which
/// restart from a user message). Resume continues an in-flight turn; it does not
/// re-send anything the user typed.
struct ChatConnectionLostError: Error, LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    /// The failed round's input request (already carries the accumulated
    /// `conversation_state`). Re-enter the tool loop with this to resume.
    let resumeRequest: CompletionsRequest
    /// The chain the request belongs to: a resume sends the request as it was filtered, with the chain's check, and
    /// restores against everything the chain carried.
    let privacy: PrivacyToolLoop

    /// The agent-chat path intercepts this by type (for the resume affordance),
    /// but the tool loop is shared with non-chat callers (inline edit, reply
    /// precompute, task eval) that surface `localizedDescription`. Conform to
    /// LocalizedError so those show a clean message, not the Swift default
    /// "The operation couldn't be completed. (… error 1.)".
    var errorDescription: String? { "Connection lost. Please try again." }

    /// Content-free, like the other errors' log text: log lines interpolate errors
    /// (`\(error)`), and the default description would print every stored
    /// property, the whole `resumeRequest` included. Fixed, whatever the request.
    var description: String { "ChatConnectionLostError: connection lost, the round can be resumed" }
    var debugDescription: String { description }
}

/// An AI request the client did not send because the sign-in service has ended the user's session
/// (`TabMailTokenCoordinator.RefreshResult.permanentFailure`): only a new sign-in helps. Apart from
/// `BackendError.unauthorized`, which our server's 401 is too: that doesn't say that the sign-in has ended.
struct SignInEndedError: Error, LocalizedError {
    var errorDescription: String? { "You've been signed out. Go to TabMail Account to sign in again." }
}

/// An AI request the client did not send because AI is turned off (Settings → Opt Out of
/// AI), checked right before each request goes out (`BackendClient.refuseIfAIOff`). It is
/// not a network or server failure, so no retry, resume or refund rule matches it: the
/// operation ends at once, and each AI entry point ends the way it does when AI is
/// already off at its start.
struct AIOffError: Error, LocalizedError {
    var errorDescription: String? { "AI is turned off in Settings." }
}
