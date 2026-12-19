/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Security
import Synchronization

/// Each TabMail account's privacy key (`PrivacyKey`), in the Keychain the app and the notification extension share,
/// stored under the account id. The app creates it; the extension only reads it, so an extension that finds none
/// sends no AI request (`PrivacyFilterError.noKey`). Signing in to another account reads that account's key. Device
/// Sync replaces a key with an older one (`adopt`). Never logged.
struct PrivacyKeyStore: Sendable {
    /// A key and when it was first made, in milliseconds since 1970: the oldest key of an account wins on every device,
    /// and a device that adopts one keeps its `created`.
    struct Stored: Codable, Equatable, Sendable {
        let key: Data
        let created: Int64

        var privacyKey: PrivacyKey? { PrivacyKey(bytes: key) }
    }

    static let shared = PrivacyKeyStore(service: "ai.tabmail.ios.privacy-key")

    let service: String
    static let accessGroup = BodyAssetConfig.appGroup

    /// The signed-in account's key (`resolve`). The unit-test host signs nobody in: there every request uses the
    /// process key.
    static func current() throws -> PrivacyKey {
        if isUnitTestHost { return processKey }
        return try current(session: TabMailSessionStore.shared.loadActiveSession()?.data, isExtension: isExtension, store: shared)
    }

    /// The key for the stored session `session` (a `TabMailSession`'s JSON; nil or unreadable is no account), in demo
    /// mode as `demoActive` says now.
    static func current(session: Data?, isExtension: Bool, store: PrivacyKeyStore) throws -> PrivacyKey {
        let userId = session.flatMap { try? JSONDecoder().decode(TabMailSession.self, from: $0) }?.userId
        return try resolve(userId: userId, isExtension: isExtension, demo: demoActive.withLock { $0 }, store: store)
    }

    /// The key a request uses. In demo mode, signed in or not, the process key: a demo stores nothing it would need
    /// later and syncs no key, so its key is never stored. Otherwise the account's: in the app a missing key is made,
    /// once, and stored; the extension never makes one. No account, or a key that cannot be read or stored, is `noKey`.
    static func resolve(userId: String?, isExtension: Bool, demo: Bool, store: PrivacyKeyStore) throws -> PrivacyKey {
        if demo { return processKey }
        return try store.key(userId: userId, creating: !isExtension)
    }

    /// Whether demo mode is on: set only by the app's demo mode state (`DemoModeStore.isActive`), read by `current`.
    static let demoActive = Mutex(false)

    /// `userId`'s key, made and stored first when `creating` and it has none. No account, or no key to read, is `noKey`.
    func key(userId: String?, creating: Bool) throws -> PrivacyKey {
        guard let userId, !userId.isEmpty else { throw PrivacyFilterError.noKey }
        let stored = creating ? loadOrCreate(userId: userId) : load(userId: userId)
        guard let key = stored?.privacyKey else { throw PrivacyFilterError.noKey }
        return key
    }

    /// Whether this process is the unit-test host, as `NetworkMonitor` and `ReminderBuilder` tell it.
    static var isUnitTestHost: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }
    /// The key of the unit-test host and of demo mode: random for each process, never stored.
    static let processKey = PrivacyKey.generate()

    /// Whether this process is an app extension (the notification extension), which only reads keys.
    static var isExtension: Bool { Bundle.main.bundleURL.pathExtension == "appex" }

    func load(userId: String) -> Stored? {
        var query = baseQuery(userId: userId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.privacyKey != nil else { return nil }
        return stored
    }

    /// The account's key, made and stored first when it has none. Two callers that race both end on the key stored
    /// first: an add that finds one already there reads it.
    func loadOrCreate(userId: String, now: Date = Date()) -> Stored? {
        if let stored = load(userId: userId) { return stored }
        let made = Stored(key: PrivacyKey.generate().data, created: Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
        guard let data = try? JSONEncoder().encode(made) else { return nil }
        var item = baseQuery(userId: userId)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return made
        case errSecDuplicateItem: return load(userId: userId)
        default: return nil
        }
    }

    /// Replaces the account's key with `stored` (a winning key from another device). False when it is not written.
    @discardableResult
    func replace(userId: String, with stored: Stored) -> Bool {
        guard stored.privacyKey != nil, let data = try? JSONEncoder().encode(stored) else { return false }
        let attributes: [String: Any] = [kSecValueData as String: data]
        switch SecItemUpdate(baseQuery(userId: userId) as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound:
            var item = baseQuery(userId: userId)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        default: return false
        }
    }

    /// Removes the account's key: tests only.
    func delete(userId: String) {
        SecItemDelete(baseQuery(userId: userId) as CFDictionary)
    }

    private func baseQuery(userId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: userId,
            kSecAttrAccessGroup as String: Self.accessGroup,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
