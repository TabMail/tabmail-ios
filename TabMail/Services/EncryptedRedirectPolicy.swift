/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Calendar servers and the pages the AI web tool reads are reached only over https. Their requests carry this
/// policy, so a redirect to an address that is not https is never followed: the 3xx response is handed back as the
/// answer, before anything (a calendar password above all) goes to that address. `refusedRedirect` tells the caller
/// that this happened. A redirect to an https address keeps `OwnServerRedirectPolicy`'s handling.
final class EncryptedRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {

    static let shared = EncryptedRedirectPolicy()

    static func isEncrypted(_ url: URL?) -> Bool { url?.scheme?.lowercased() == "https" }

    /// Whether `response` is a redirect this policy did not follow because it leads to an address that is not https.
    static func refusedRedirect(_ response: HTTPURLResponse) -> Bool {
        guard (300...399).contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"),
              let target = URL(string: location, relativeTo: response.url)?.absoluteURL else { return false }
        return !isEncrypted(target)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard Self.isEncrypted(request.url) else {
            completionHandler(nil)
            return
        }
        OwnServerRedirectPolicy.shared.urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: request,
            completionHandler: completionHandler)
    }
}
