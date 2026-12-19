/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The account key's store, on a Keychain service of the test's own so the app's key is never touched.
@Suite(.serialized)
struct PrivacyKeyStoreTests {
    static func store() -> PrivacyKeyStore {
        PrivacyKeyStore(service: "ai.tabmail.ios.privacy-key.tests-\(UUID().uuidString)")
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
