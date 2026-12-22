/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

enum TabMailSessionRefresh {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    struct Result: Sendable {
        let session: TabMailSession
        let generation: String?
        let persisted: Bool
    }

    private struct Refusal: Decodable {
        let errorCode: String
        enum CodingKeys: String, CodingKey { case errorCode = "error_code" }
    }

    /// `project` is the sign-in project the caller captured at the start of its operation (the app's
    /// "Use Dev Servers" choice, or the extension's mirror of it). A change of that setting signs out first
    /// (`DevServersSwitch`), so the project it names is the one that issued the session.
    static func token(record: TabMailSessionStore.ActiveSession, force: Bool = false, project: TabMailAuthProject,
                      store: TabMailSessionStore, transport: Transport) async throws -> Result {
        try Task.checkCancellation()
        let session = try JSONDecoder().decode(TabMailSession.self, from: record.data)
        guard !session.accessToken.isEmpty, !session.userId.isEmpty else {
            throw CredentialRefreshError.unavailable
        }
        if !force && session.expiresAt > Int(Date().timeIntervalSince1970) + 60 {
            CredentialRefreshGate.diagnostic?("stage=lookup outcome=cached_usable")
            return Result(session: session, generation: record.generation, persisted: true)
        }
        guard record.generation != nil, !session.refreshToken.isEmpty else {
            throw CredentialRefreshError.requiresAuthorization
        }
        let completed = try await store.refreshCapturedSession(record) { data in
            let captured = try JSONDecoder().decode(TabMailSession.self, from: data)
            let publicKey = project.publishableKey
            var request = URLRequest(url: URL(string: "\(project.baseURL)/auth/v1/token?grant_type=refresh_token")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(publicKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(publicKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["refresh_token": captured.refreshToken])
            let (responseData, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { throw CredentialRefreshError.unavailable }
            // The sign-in service refuses a session with a 400 that carries an `error_code`. Any other failed
            // answer (a proxy page, a refused public key, a rate limit) says nothing about the session: keep it.
            if http.statusCode == 400, (try? JSONDecoder().decode(Refusal.self, from: responseData)) != nil {
                throw CredentialRefreshError.rejected
            }
            guard http.statusCode == 200 else { throw CredentialRefreshError.unavailable }
            let refreshed = try JSONDecoder().decode(TabMailSession.self, from: responseData)
            guard !refreshed.accessToken.isEmpty, !refreshed.refreshToken.isEmpty,
                  refreshed.userId == captured.userId,
                  refreshed.expiresAt > Int(Date().timeIntervalSince1970) else {
                throw CredentialRefreshError.unavailable
            }
            return try JSONEncoder().encode(refreshed)
        }
        return Result(session: try JSONDecoder().decode(TabMailSession.self, from: completed.data),
                      generation: record.generation, persisted: completed.persisted)
    }
}
