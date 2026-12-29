/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// Module config for the shared HTTP layer. Lives here (Shared/) because this
/// file is compiled into BOTH the main app and the NSE and therefore cannot
/// reference the main-target-only `SyncConfig`.
enum HTTPConfig {
    /// Hard ceiling on total transfer time for `sharedEphemeralSession`,
    /// regardless of bytes received. `URLSessionConfiguration.ephemeral`
    /// defaults this to **7 days** — a stalled REST/OAuth/sync call whose
    /// connection trickles partial bytes keeps resetting the 60s per-request
    /// timer (`timeoutIntervalForRequest`) and would otherwise hang for that
    /// long. That is the "hang on boot after long disuse" class: on first
    /// foreground the app refreshes deeply-expired tokens / runs a large sync,
    /// and a slow-trickle endpoint stalls with no effective ceiling. 300s is
    /// generous for large attachment downloads on slow links while bounding any
    /// stall to 5 minutes. The LLM stream uses a SEPARATE session
    /// (`BackendClient.llmSession`, `SyncConfig.llmResourceTimeoutSeconds`) and
    /// is unaffected.
    static let sharedResourceTimeoutSeconds: TimeInterval = 300
    /// How long a request that carries an email being sent or a draft (`AuthedHTTP.sendsEmail`) may stand still before it ends,
    /// the same as a send to a mail server. It has no limit as a whole: any limit ends a slow upload that still
    /// moves, and every new try with it (#2169). Not shorter, because `URLSession` notices an upload's progress only
    /// about every 2 MB (measured 2026-12-24 against a local server): at 25 kB/s its usual 60 s ended an upload that
    /// had never stopped.
    static let sendIdleTimeoutSeconds: TimeInterval = 180
    /// The most one `performHTTPRequestWithRetry` call sleeps across all its
    /// retries, `Retry-After` waits and back-off alike. A retry whose wait would
    /// pass it is not made: the call returns the refusal, and the caller's own
    /// retry (the next sync pass, the queue's next drain) comes later. The
    /// back-off without a header (1 + 2 + 4 s) fits inside it unchanged. It bounds
    /// sleeping only; a caller with a deadline also sets `HTTPDeadline.current`,
    /// which bounds the time the retries take, requests included.
    static let retryWaitBudgetSeconds: TimeInterval = 10
    /// Statuses with which a server says "come back later" rather than "this
    /// request is wrong": 429 Too Many Requests and 503 Service Unavailable
    /// (RFC 9110 §15.6.4, RFC 6585 §4). Read through `HTTPError.asksToRetryLater`.
    static let retryLaterStatusCodes: Set<Int> = [429, 503]
}

/// The moment by which the caller needs an answer, when it has one: the queue
/// sets it to its operation deadline (`SyncConfig.pendingOperationTimeoutSeconds`)
/// around each queued action, except a draft upload that goes on after it
/// (`DraftUploadBesideQueue`). `performHTTPRequestWithRetry` makes a retry only if
/// its wait plus one more request (as long as the one just answered took, slot
/// wait included) ends before it, and otherwise returns the refusal it holds, so
/// a refusal received in time reaches the caller as a refusal rather than being
/// cut off by the caller's timeout, as long as the next request is no slower than
/// the last one. A retry that runs slower, and any request still on the wire when
/// the deadline passes, has an unknown outcome, and the caller's timeout handles it.
/// Nil (sync passes, the notification service extension) leaves only
/// `HTTPConfig.retryWaitBudgetSeconds`.
enum HTTPDeadline {
    @TaskLocal static var current: ContinuousClock.Instant?
}

/// Shared ephemeral URLSession for all HTTP providers (Gmail, Exchange, backend calls).
/// Ephemeral = no persistent connection cache, no cookies, no credential storage.
/// When TCP connections die during iOS suspension, the session creates fresh sockets
/// on the next request — no manual reset needed. Single instance avoids
/// "Cannot allocate memory" from per-request session creation. A redirect that one
/// of TabMail's own servers answers is never followed (`OwnServerRedirectPolicy`).
let sharedEphemeralSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = HTTPConfig.sharedResourceTimeoutSeconds
    return URLSession(configuration: config, delegate: OwnServerRedirectPolicy.shared, delegateQueue: nil)
}()

/// `sharedEphemeralSession` without its limit on the whole transfer, for the requests that carry an email being sent
/// or a draft being uploaded (`AuthedHTTP.sendsEmail`).
let sendingEphemeralSession = withoutTotalLimit(sharedEphemeralSession)

/// A session with `session`'s own settings and the system's limit on the whole transfer (7 days).
func withoutTotalLimit(_ session: URLSession) -> URLSession {
    let config = session.configuration
    config.timeoutIntervalForResource = URLSessionConfiguration.ephemeral.timeoutIntervalForResource
    return URLSession(configuration: config, delegate: OwnServerRedirectPolicy.shared, delegateQueue: nil)
}

/// The session for `request`: `given`, else a test's, else the shared one. A request that carries part of an email
/// being sent, or of a draft, also gets the limits of a send. One without a body uploads nothing and keeps the usual limits.
func sessionForRequest(_ request: inout URLRequest, given: URLSession?) -> URLSession {
    let given = given ?? AuthedHTTP.sessionOverride
    guard AuthedHTTP.sendsEmail, request.httpBody != nil else { return given ?? sharedEphemeralSession }
    request.timeoutInterval = HTTPConfig.sendIdleTimeoutSeconds
    return given ?? sendingEphemeralSession
}

/// Result of an HTTP request — success returns data, failure returns nil data + status code.
struct HTTPRequestResult: Sendable {
    let data: Data?
    let statusCode: Int
    /// Raw response body captured on a non-2xx response, even though `data`
    /// stays nil for failures. Populated so a caller that opts into
    /// `AuthedHTTP.requestPreservingBadRequestBody` can structurally parse a
    /// provider's error payload (e.g. Gmail's invalid-label 400, Graph's
    /// `ErrorInvalidIdMalformed` 400) instead of guessing from status code
    /// alone. `nil` on success (use `data` there) or when the body is empty.
    /// Carries the body **whole** — never truncated: a classifier reads it.
    /// The log line below names only its size.
    /// Defaulted so every pre-existing `HTTPRequestResult(...)` call site
    /// (production and test) keeps compiling unchanged. `var` (not `let`) is
    /// required for a defaulted stored property to appear as an overridable
    /// parameter in the synthesized memberwise initializer at all — a
    /// defaulted `let` is baked in as a fixed constant and cannot be
    /// customized per instance.
    var errorBody: Data? = nil
    /// The response's `Retry-After`, in seconds, when it gives a non-negative
    /// number of seconds (the form Microsoft Graph sends on 429 and 503). `nil`
    /// when the header is absent or is an HTTP date.
    var retryAfter: TimeInterval? = nil
    /// The server's own time at a success (the `Date` header), as sent.
    var serverDate: String? = nil
}

/// `Retry-After` as delta-seconds (RFC 9110, section 10.2.3), or nil.
func retryAfterSeconds(_ response: URLResponse) -> TimeInterval? {
    guard let raw = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
          let seconds = Int(raw.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
    return TimeInterval(seconds)
}

/// The server may have done what the request asked, but didn't say so: the whole request went out and no answer came,
/// or the answer was a server error of its own (`cause` is then the `HTTPError`; see `AuthedHTTP.request`). Only a
/// request made with `reportsLostAnswer` throws it; any other throws `cause` itself.
struct HTTPAnswerLost: Error {
    let cause: any Error
}

/// Whether one request went out whole, in the words of its own metrics: they count a body only when all of it was
/// sent. `requestEndDate` and `didSendBodyData` don't tell: both also call an upload that broke off halfway sent
/// (measured against a local server, #2169).
private final class RequestProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let bodySize: Int64
    private let sentWhole = Mutex(false)

    init(bodySize: Int) { self.bodySize = Int64(bodySize) }

    var wentOut: Bool {
        #if DEBUG
        if let scripted = AuthedHTTP.requestWentOutForTesting { return scripted }
        #endif
        return sentWhole.withLock { $0 }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last else { return }
        sentWhole.withLock { $0 = last.requestStartDate != nil && last.countOfRequestBodyBytesSent >= bodySize }
    }
}

/// Execute an HTTP request with Bearer token authentication.
/// Shared by every REST provider (Gmail, Exchange, Google Calendar, Exchange Calendar, BackendClient).
/// Handles URL construction, headers, Content-Type for JSON body, and optional error logging.
/// With a `gate`, the request holds one of its slots while it is on the wire.
func performHTTPRequest(
    url urlString: String,
    method: String,
    body: Data?,
    token: String,
    extraHeaders: [String: String] = [:],
    session: URLSession? = nil,
    logLabel: String? = nil,
    gate: HTTPConcurrencyGate? = nil,
    reportsLostAnswer: Bool = false
) async throws -> HTTPRequestResult {
    guard let url = URL(string: urlString) else {
        throw HTTPError.invalidURL(urlString)
    }
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    // Timezone header — every shared API call carries this so prompts receive
    // `client_timezone` variable automatically.
    req.setValue(TimeZone.current.identifier, forHTTPHeaderField: "X-Client-Timezone")
    for (key, value) in extraHeaders {
        req.setValue(value, forHTTPHeaderField: key)
    }
    if let body {
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }

    let session = sessionForRequest(&req, given: session)
    let request = req
    let progress = reportsLostAnswer ? RequestProgress(bodySize: body?.count ?? 0) : nil
    let data: Data, response: URLResponse
    do {
        (data, response) = if let gate {
            try await gate.withSlot { try await session.data(for: request, delegate: progress) }
        } else {
            try await session.data(for: request, delegate: progress)
        }
    } catch {
        guard let progress, progress.wentOut else { throw error }
        throw HTTPAnswerLost(cause: error)
    }
    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
    if 200..<300 ~= statusCode {
        return HTTPRequestResult(
            data: data, statusCode: statusCode,
            serverDate: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"))
    }

    // Debug-gated with `#if DEBUG` rather than `DebugModeManager` because
    // `Shared/` also compiles into the NSE, where that type does not exist.
    #if DEBUG
    if let logLabel {
        print("[\(logLabel)] HTTP \(statusCode) \(method) \(LoggableURL.address(url)): errorBodyBytes=\(data.count)")
    }
    #endif

    return HTTPRequestResult(
        data: nil, statusCode: statusCode, errorBody: data.isEmpty ? nil : data,
        retryAfter: retryAfterSeconds(response))
}

/// Execute an HTTP request with automatic retry on rate-limiting status codes,
/// up to `maxAttempts` retries. Each retry waits for the response's `Retry-After`
/// when it has one, as Graph asks ("Wait the number of seconds specified in the
/// Retry-After header"), and otherwise backs off exponentially (initialDelay, 2×,
/// 4×, ...). The sleeps of one call add up to at most
/// `HTTPConfig.retryWaitBudgetSeconds`, and under an `HTTPDeadline` a retry is
/// made only if its wait plus a request as long as the last one ends before the
/// deadline; a retry outside either bound is not made and the refusal is
/// returned. Gmail retries `[429, 403]` (per-user rateLimitExceeded is 403);
/// Graph retries `[429, 503]`.
func performHTTPRequestWithRetry(
    url urlString: String,
    method: String,
    body: Data?,
    token: String,
    extraHeaders: [String: String] = [:],
    retryableStatusCodes: Set<Int> = [429],
    maxAttempts: Int = 3,
    initialDelay: TimeInterval = 1.0,
    session: URLSession? = nil,
    logLabel: String? = nil,
    gate: HTTPConcurrencyGate? = nil,
    reportsLostAnswer: Bool = false
) async throws -> HTTPRequestResult {
    let clock = ContinuousClock()
    var started = clock.now
    var result = try await performHTTPRequest(
        url: urlString, method: method, body: body, token: token,
        extraHeaders: extraHeaders, session: session, logLabel: logLabel, gate: gate,
        reportsLostAnswer: reportsLostAnswer
    )
    // How long the last request took, slot wait included: the estimate of the
    // next one that the deadline check below uses.
    var lastRequest = clock.now - started

    if result.data != nil || !retryableStatusCodes.contains(result.statusCode) {
        return result
    }

    var waited: TimeInterval = 0
    for attempt in 0..<maxAttempts {
        let delay = result.retryAfter ?? initialDelay * Double(1 << attempt)
        guard waited + delay <= HTTPConfig.retryWaitBudgetSeconds else {
            if let logLabel {
                #if DEBUG
                print("[\(logLabel)] HTTP \(result.statusCode): a \(delay)s wait would pass the \(HTTPConfig.retryWaitBudgetSeconds)s retry budget; not retrying now")
                #endif
            }
            return result
        }
        if let deadline = HTTPDeadline.current, clock.now + .seconds(delay) + lastRequest > deadline {
            if let logLabel {
                #if DEBUG
                print("[\(logLabel)] HTTP \(result.statusCode): a retry after \(delay)s would not end before the caller's deadline; not retrying now")
                #endif
            }
            return result
        }
        waited += delay
        if let logLabel {
            #if DEBUG
            print("[\(logLabel)] Rate limited (\(result.statusCode)), retrying in \(delay)s (attempt \(attempt + 1)/\(maxAttempts))")
            #endif
        }
        try await Task.sleep(for: .seconds(delay))
        started = clock.now
        result = try await performHTTPRequest(
            url: urlString, method: method, body: body, token: token,
            extraHeaders: extraHeaders, session: session, logLabel: logLabel, gate: gate,
            reportsLostAnswer: reportsLostAnswer
        )
        lastRequest = clock.now - started
        if result.data != nil { return result }
        if !retryableStatusCodes.contains(result.statusCode) { break }
    }

    return result
}

enum HTTPError: Error, Sendable {
    case invalidURL(String)
    case networkError(statusCode: Int)
    /// Same failure shape as `.networkError`, but additionally carries the raw
    /// response body. Only `AuthedHTTP.requestPreservingBadRequestBody` (an
    /// explicit opt-in used by a handful of action-path call sites) produces
    /// this case, and only for a `400` response — every other failure status,
    /// and every ordinary `request()` call site, still throws the bodyless
    /// `.networkError` unchanged. Exists so a caller can structurally parse a
    /// provider-specific error payload (e.g. Gmail's invalid-label 400,
    /// Graph's `ErrorInvalidIdMalformed` 400) instead of guessing from the
    /// status code alone.
    case networkErrorWithBody(statusCode: Int, body: Data)

    /// The server refused for now and asked to be tried again later (throttled or
    /// temporarily unavailable). Graph and Gmail both document these as retryable
    /// after a delay, so a caller that keeps the work for its own next pass loses
    /// nothing.
    var asksToRetryLater: Bool {
        if case .networkError(let statusCode) = self {
            return HTTPConfig.retryLaterStatusCodes.contains(statusCode)
        }
        return false
    }
}
