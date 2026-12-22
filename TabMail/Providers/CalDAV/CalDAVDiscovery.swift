/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Discovers CalDAV principal URL and calendar-home-set for a given server.
/// iCloud: direct PROPFIND on caldav.icloud.com (NOT .well-known — unreliable).
/// Other servers: RFC 6764 .well-known/caldav → follow redirect → PROPFIND.
enum CalDAVDiscovery {

    struct DiscoveryResult {
        let principalURL: URL
        let calendarHomeURL: URL
    }

    /// The server address to use for what the user typed: https:// is added when they left it out, and an http://
    /// address is refused.
    static func serverAddress(typed: String) throws -> String {
        let lowercased = typed.lowercased()
        if lowercased.hasPrefix("http://") { throw CalDAVError.unencryptedServer }
        return lowercased.hasPrefix("https://") ? typed : "https://\(typed)"
    }

    static func discover(serverURL: URL, client: CalDAVClient) async throws -> DiscoveryResult {
        let isICloud = serverURL.host?.contains("icloud.com") == true

        // Step 1: Find principal URL
        let principalURL: URL
        if isICloud {
            principalURL = try await discoverPrincipal(baseURL: serverURL, client: client)
        } else {
            // Try .well-known first
            let wellKnownURL = serverURL.appendingPathComponent(".well-known/caldav")
            do {
                principalURL = try await discoverPrincipal(baseURL: wellKnownURL, client: client)
            } catch {
                // Fall back to direct PROPFIND on server URL
                BackgroundSyncLogger.logDebug("[CalDAVDiscovery] .well-known failed, trying direct PROPFIND: \(error)")
                principalURL = try await discoverPrincipal(baseURL: serverURL, client: client)
            }
        }

        // Step 2: Get calendar-home-set from principal
        let calendarHomeURL = try await discoverCalendarHome(principalURL: principalURL, client: client)
        // Refused here, so setup fails: nothing is requested there until the calendars are read.
        guard EncryptedRedirectPolicy.isEncrypted(calendarHomeURL) else { throw CalDAVError.unencryptedServer }

        BackgroundSyncLogger.logDebug("[CalDAVDiscovery] principal=\(LoggableURL.address(principalURL)), home=\(LoggableURL.address(calendarHomeURL))")
        return DiscoveryResult(principalURL: principalURL, calendarHomeURL: calendarHomeURL)
    }

    /// Every href of the principal's `calendar-user-address-set` (RFC 6638 §2.4.1), in the server's
    /// order: the addresses the server says are the user's. Empty when the server does not have the
    /// property (a 404 propstat, or no such property in the answer).
    static func calendarUserAddresses(principalURL: URL, client: CalDAVClient) async throws -> [String] {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
          <d:prop>
            <c:calendar-user-address-set/>
          </d:prop>
        </d:propfind>
        """

        let (data, _) = try await client.propfind(url: principalURL, body: body, depth: 0)
        return try MultistatusParser.parse(data: data).flatMap { $0.propertyHrefs["calendar-user-address-set"] ?? [] }
    }

    // MARK: - Private

    private static func discoverPrincipal(baseURL: URL, client: CalDAVClient) async throws -> URL {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:current-user-principal/>
          </d:prop>
        </d:propfind>
        """

        let (data, response) = try await client.propfind(url: baseURL, body: body, depth: 0)
        let parsed = try MultistatusParser.parse(data: data)

        for resp in parsed {
            if let principalPath = resp.properties["current-user-principal"] {
                guard let url = URL(string: principalPath, relativeTo: resolveBaseURL(response, originalURL: baseURL)) else {
                    throw CalDAVError.discoveryFailed("Invalid principal URL: \(principalPath)")
                }
                return url.absoluteURL
            }
        }

        throw CalDAVError.discoveryFailed("No current-user-principal found")
    }

    private static func discoverCalendarHome(principalURL: URL, client: CalDAVClient) async throws -> URL {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
          <d:prop>
            <c:calendar-home-set/>
          </d:prop>
        </d:propfind>
        """

        let (data, _) = try await client.propfind(url: principalURL, body: body, depth: 0)
        let parsed = try MultistatusParser.parse(data: data)

        for resp in parsed {
            if let homePath = resp.properties["calendar-home-set"] {
                guard let url = URL(string: homePath, relativeTo: principalURL) else {
                    throw CalDAVError.discoveryFailed("Invalid calendar-home-set URL: \(homePath)")
                }
                return url.absoluteURL
            }
        }

        throw CalDAVError.discoveryFailed("No calendar-home-set found")
    }

    /// Resolve the base URL from the response (handles iCloud redirects).
    private static func resolveBaseURL(_ response: HTTPURLResponse, originalURL: URL) -> URL {
        if let responseURL = response.url {
            // Use the final URL after redirects
            return responseURL
        }
        return originalURL
    }
}
