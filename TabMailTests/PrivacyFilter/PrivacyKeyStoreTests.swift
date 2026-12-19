/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Security
import Synchronization
import Testing
@testable import TabMail

/// The account key's store, on a Keychain service of the test's own so the app's key is never touched.
@Suite(.serialized, .processGlobalState)
struct PrivacyKeyStoreTests {
    static func store() -> PrivacyKeyStore {
        PrivacyKeyStore(service: "ai.tabmail.ios.privacy-key.tests-\(UUID().uuidString)")
    }

    /// The item's accessibility class and whether it syncs, read from the Keychain.
    static func attributes(_ store: PrivacyKeyStore, userId: String) -> (accessible: String?, synchronizable: Bool?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: userId,
            kSecAttrAccessGroup as String: PrivacyKeyStore.accessGroup,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let item = result as? [String: Any] else {
            return (nil, nil)
        }
        return (item[kSecAttrAccessible as String] as? String, (item[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue)
    }

    /// A key stays on this device: readable after the first unlock, never synced, whether it was made here or written
    /// by `replace` (an added item and an updated one).
    @Test func theKeyStaysOnThisDevice() throws {
        let store = Self.store()
        defer { store.delete(userId: "user-made"); store.delete(userId: "user-adopted") }
        let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        _ = try #require(store.loadOrCreate(userId: "user-made"))
        let made = Self.attributes(store, userId: "user-made")
        #expect(made.accessible == thisDeviceOnly)
        #expect(made.synchronizable == false)

        let older = PrivacyKeyStore.Stored(key: PrivacyKey.generate().data, created: 1_000)
        #expect(store.replace(userId: "user-adopted", with: older))
        let added = Self.attributes(store, userId: "user-adopted")
        #expect(added.accessible == thisDeviceOnly)
        #expect(added.synchronizable == false)
        #expect(store.replace(userId: "user-adopted", with: PrivacyKeyStore.Stored(key: PrivacyKey.generate().data, created: 500)))
        let updated = Self.attributes(store, userId: "user-adopted")
        #expect(updated.accessible == thisDeviceOnly)
        #expect(updated.synchronizable == false)
    }

    /// Callers racing to make a fresh account's key (the first launch after an update: several AI requests at once)
    /// all get the one key stored.
    @Test func racingCreatorsAllGetTheStoredKey() throws {
        let store = Self.store()
        defer { store.delete(userId: "user-race") }
        let results = Mutex<[PrivacyKey?]>([])
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            let key = try? store.key(userId: "user-race", creating: true)
            results.withLock { $0.append(key) }
        }
        let stored = try #require(store.load(userId: "user-race")?.privacyKey)
        let keys = results.withLock { $0 }
        let allStored = keys.count == 32 && keys.allSatisfy { $0 == stored }
        #expect(allStored)
    }

    /// The app's test host runs as the app, not as an extension (so `current()` makes keys there), and every request
    /// in it uses the process key: it signs nobody in.
    @Test func theTestHostIsTheAppWithTheProcessKey() throws {
        #expect(PrivacyKeyStore.isUnitTestHost)
        #expect(!PrivacyKeyStore.isExtension)
        #expect(try PrivacyKeyStore.current() == PrivacyKeyStore.processKey)
    }

    /// No account, or an account with no key where none may be made (the extension), sends nothing.
    @Test func noAccountOrNoKeyIsNoKey() throws {
        let store = Self.store()
        #expect(throws: PrivacyFilterError.noKey) { _ = try store.key(userId: nil, creating: true) }
        #expect(throws: PrivacyFilterError.noKey) { _ = try store.key(userId: "", creating: true) }
        #expect(throws: PrivacyFilterError.noKey) { _ = try store.key(userId: "user-a", creating: false) }
        // The read that may not make a key made none.
        #expect(store.load(userId: "user-a") == nil)
    }

    /// The key a request uses: in demo mode the process key, signed in or not, with nothing stored; otherwise the
    /// account's, made by the app and only read by the extension; no account is `noKey`.
    @Test func aRequestUsesTheDemoKeyInDemoModeAndTheAccountsKeyOtherwise() throws {
        let store = Self.store()
        defer { store.delete(userId: "user-a") }
        let demoKey = PrivacyKeyStore.processKey
        #expect(try PrivacyKeyStore.resolve(userId: nil, isExtension: false, demo: true, store: store) == demoKey)
        #expect(try PrivacyKeyStore.resolve(userId: "user-a", isExtension: false, demo: true, store: store) == demoKey)
        #expect(store.load(userId: "user-a") == nil)

        #expect(throws: PrivacyFilterError.noKey) {
            _ = try PrivacyKeyStore.resolve(userId: nil, isExtension: false, demo: false, store: store)
        }
        #expect(throws: PrivacyFilterError.noKey) {
            _ = try PrivacyKeyStore.resolve(userId: "user-a", isExtension: true, demo: false, store: store)
        }
        #expect(store.load(userId: "user-a") == nil)
        let made = try PrivacyKeyStore.resolve(userId: "user-a", isExtension: false, demo: false, store: store)
        #expect(made != demoKey)
        #expect(store.load(userId: "user-a")?.privacyKey == made)
        #expect(try PrivacyKeyStore.resolve(userId: "user-a", isExtension: true, demo: false, store: store) == made)
    }

    /// The key for a stored session: its account's key, made in the app and only read by the extension; no session, or
    /// one that cannot be read, is no account; demo mode (the flag demo mode sets) uses the process key.
    @Test func theStoredSessionsAccountAndDemoModePickTheKey() throws {
        let store = Self.store()
        defer { store.delete(userId: "user-a") }
        let session = Data(#"{"access_token":"a","refresh_token":"r","expires_at":0,"user":{"id":"user-a","email":"a@example.com"}}"#.utf8)

        #expect(throws: PrivacyFilterError.noKey) { _ = try PrivacyKeyStore.current(session: nil, isExtension: false, store: store) }
        #expect(throws: PrivacyFilterError.noKey) {
            _ = try PrivacyKeyStore.current(session: Data("{}".utf8), isExtension: false, store: store)
        }
        #expect(throws: PrivacyFilterError.noKey) { _ = try PrivacyKeyStore.current(session: session, isExtension: true, store: store) }
        let made = try PrivacyKeyStore.current(session: session, isExtension: false, store: store)
        let stored = store.load(userId: "user-a")?.privacyKey
        #expect(stored == made)
        #expect(try PrivacyKeyStore.current(session: session, isExtension: true, store: store) == made)

        PrivacyKeyStore.demoActive.withLock { $0 = true }
        defer { PrivacyKeyStore.demoActive.withLock { $0 = false } }
        let demoKey = PrivacyKeyStore.processKey
        #expect(try PrivacyKeyStore.current(session: nil, isExtension: false, store: store) == demoKey)
        #expect(try PrivacyKeyStore.current(session: session, isExtension: false, store: store) == demoKey)
    }

    /// The app makes an account's key once and reads the same key after; the extension reads that key; another account
    /// has a key of its own.
    @Test func aKeyIsMadeOnceAndReadByBothProcesses() throws {
        let store = Self.store()
        defer { ["user-a", "user-b"].forEach { store.delete(userId: $0) } }
        let made = try store.key(userId: "user-a", creating: true)
        #expect(try store.key(userId: "user-a", creating: true) == made)
        #expect(try store.key(userId: "user-a", creating: false) == made)
        #expect(try store.key(userId: "user-b", creating: true) != made)
    }

    /// A key adopted from another device replaces the account's key and keeps the `created` it came with.
    @Test func anAdoptedKeyReplacesTheAccountsKey() throws {
        let store = Self.store()
        defer { store.delete(userId: "user-a") }
        let first = try #require(store.loadOrCreate(userId: "user-a", now: Date(timeIntervalSince1970: 2_000)))
        #expect(first.created == 2_000_000)
        let winner = PrivacyKeyStore.Stored(key: PrivacyKey.test.data, created: 1_000_000)
        #expect(store.replace(userId: "user-a", with: winner))
        #expect(store.load(userId: "user-a") == winner)
        #expect(try store.key(userId: "user-a", creating: true) == PrivacyKey.test)
        // A stored key of the wrong size is never written.
        #expect(!store.replace(userId: "user-a", with: PrivacyKeyStore.Stored(key: Data(count: 16), created: 1)))
        #expect(store.load(userId: "user-a") == winner)
    }
}
