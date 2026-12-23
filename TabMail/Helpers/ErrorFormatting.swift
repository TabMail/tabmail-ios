/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail

extension Error {
    /// Returns a user-friendly error description.
    /// In debug mode, returns the full `localizedDescription`.
    /// In production, strips parenthesized technical details (error domains, codes)
    /// like "(com.apple.AuthenticationServices.WebAuthenticationSession error 1.)".
    var userFacingDescription: String {
        let full = localizedDescription
        if DebugModeManager.isLoggingEnabled() {
            return full
        }
        // Strip parenthesized technical details containing dot-separated domains
        // e.g. "(com.apple.AuthenticationServices... error 1.)" or "(NSURLErrorDomain error -1009.)"
        let stripped = full.replacingOccurrences(
            of: #"\s*\([^)]*\.[^)]*\)"#,
            with: "",
            options: .regularExpression
        )
        let result = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? full : result
    }

    /// What a failed send, search or assistant tool writes to a log: the kind of
    /// failure and the server's code, never the error's text. The text can quote
    /// what the user wrote: a refused recipient, or a search in the failed
    /// request's URL, which a `URLError` prints. A failed Outbox
    /// row shows the user a plain line instead (`AccountManager.failedSendLine`).
    var textFreeSummary: String {
        if let failure = self as? SMTPSendError {
            let kind = switch failure.reason {
            case .reply(let response): "reply \(response.code)"
            case .cancelled: "cancelled"
            case .timedOut: "timedOut"
            case .connectionLost: "connectionLost"
            case .transport: "transport"
            }
            return "SMTPSendError \(kind) during \(failure.phase) (\(failure.acceptance))"
        }
        if let failure = self as? SMTPError {
            let kind = switch failure {
            case .connectionFailed: "connectionFailed"
            case .invalidResponse: "invalidResponse"
            case .sendFailed: "sendFailed"
            case .authenticationFailed: "authenticationFailed"
            case .commandFailed: "commandFailed"
            case .invalidEmailAddress: "invalidEmailAddress"
            case .tlsFailed: "tlsFailed"
            case .messageTooLarge: "messageTooLarge"
            case .unexpectedResponse(let response): "unexpectedResponse \(response.code)"
            }
            return "SMTPError \(kind)"
        }
        // An error pattern matches a value of type `any Error`, not `Self`.
        let error: any Error = self
        switch error {
        case ProviderError.networkError(let underlying):
            return "networkError: \(underlying.textFreeSummary)"
        case HTTPError.networkError(let statusCode), HTTPError.networkErrorWithBody(let statusCode, _),
             GoogleCalendarError.httpError(let statusCode, _), ExchangeCalendarError.httpError(let statusCode, _),
             CalDAVError.httpError(let statusCode, _):
            return "HTTP \(statusCode)"
        default:
            let failure = self as NSError
            return "\(failure.domain) \(failure.code)"
        }
    }
}
