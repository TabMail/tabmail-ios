/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
#if TABMAIL_TESTS
@testable import TabMail
#endif

/// Probes connected DeviceSync peers (TB addon, other iOS devices) for existing AI results
/// via the sync server's REST endpoint. Avoids redundant LLM calls when another device
/// already processed the message.
enum NSEAICacheProbe {

    /// Sends the probe request. Test seam: tests bind a fake with `$transport.withValue`.
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    @TaskLocal static var transport: Transport = { try await URLSession.shared.data(for: $0, delegate: OwnServerRedirectPolicy.shared) }

    /// A peer's answer for one message, in the shape the relay sends and the app reads (`AICacheResult`): the summary's
    /// texts as the peer stored them (stored AI text, each hidden value its `[KIND_id]` token) with their entries
    /// (`values`, read by the shared rule), and the action. A cached reply is not staged by the extension and is not
    /// read here.
    struct CacheHit: Equatable {
        let summaryBlurb: String?
        let summaryTodos: String?
        let reminderDate: String?
        let reminderTime: String?
        let reminderContent: String?
        let values: PrivacyValues
        let actionTag: String?

        /// `text` as the banner shows it: each token with an entry becomes its value.
        func shown(_ text: String?) -> String? {
            text.map { PrivacyStoredText.decode($0, values: values) }
        }
    }

    /// The hit for `key` in a probe response body (`{"results": {key: {"summary": {...}, "action": ...}}}`), or nil
    /// when there is none, or neither a summary nor an action.
    static func hit(in data: Data, key: String) -> CacheHit? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any],
              let answer = results[key] as? [String: Any] else { return nil }
        let summary = answer["summary"] as? [String: Any]
        let summaryBlurb = summary?["blurb"] as? String
        let actionTag = answer["action"] as? String
        // Only a real hit if it holds a summary or an action.
        guard summaryBlurb != nil || actionTag != nil else { return nil }
        return CacheHit(
            summaryBlurb: summaryBlurb,
            summaryTodos: summary?["todos"] as? String,
            reminderDate: summary?["reminderDate"] as? String,
            reminderTime: summary?["reminderTime"] as? String,
            reminderContent: summary?["reminderContent"] as? String,
            values: PrivacyValues(parsed: summary?["values"]),
            actionTag: actionTag
        )
    }

    /// Probe connected peers for cached AI results.
    /// Returns a CacheHit if any peer has results, nil otherwise.
    /// Respects the user's Device Sync enabled setting.
    static func probe(rfc822MessageId: String) async -> CacheHit? {
        // Respect user's Device Sync setting
        guard NSEState.isDeviceSyncEnabled() else {
            NSELog.step("NSE probe: Device Sync disabled — skipping")
            return nil
        }

        guard let authToken = await NSETokenManager.validAccessToken() else {
            NSELog.step("NSE probe: no auth token — skipping")
            return nil
        }

        let baseURL = NSEState.getSyncBaseURL()
        guard let url = URL(string: "\(baseURL)/ai-cache/probe") else { return nil }

        // Peers answer by the bare Message-ID, as the app probes (each device's own account and folder ids differ).
        let key = EmailFilter.normalizeMessageId(rfc822MessageId)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["keys": [key]])
        request.timeoutInterval = 3 // Fast timeout — peers should respond quickly

        guard let (data, response) = try? await transport(request),
              let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            NSELog.step("NSE probe: request failed or non-200")
            return nil
        }

        guard let hit = hit(in: data, key: key) else {
            NSELog.step("NSE probe: no hits")
            return nil
        }
        NSELog.step("NSE probe: HIT from peer — action=\(hit.actionTag ?? "nil")")
        return hit
    }
}
