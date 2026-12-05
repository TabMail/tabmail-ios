/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Foundation
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// The chat's avatars show the sender's Contacts photo (ios#1737).
///
/// THE SYSTEM PROPERTIES pinned here:
/// - Without Contacts access already granted, nothing is looked up and nothing asks for access: the
///   avatar keeps its initials and opening a chat never shows the permission prompt. Full and limited
///   access both count as granted.
/// - A photo is found by the sender's address, matched case- and space-insensitively, once per
///   address (an address with no photo included) until Contacts change; a change looks every photo up
///   again, and an answer that was running during the change is not kept.
/// - The memory is bounded by the config.
@Suite("Chat avatars: Contacts photos")
@MainActor
struct ChatContactPhotoAvatarTests {
    /// Every address a store looked up, in order.
    final class LookupLog: Sendable {
        private let calls = Mutex<[String]>([])
        func record(_ address: String) { calls.withLock { $0.append(address) } }
        var all: [String] { calls.withLock { $0 } }
    }

    nonisolated private static func photoData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    private static func store(
        authorized: Bool = true,
        log: LookupLog,
        photos: [String: Data],
        cacheLimit: Int = ChatViewConfig.contactPhotoCacheLimit,
        center: NotificationCenter = NotificationCenter()
    ) -> ContactPhotoStore {
        ContactPhotoStore(
            isAuthorized: { authorized },
            lookup: { address in
                log.record(address)
                return photos[address]
            },
            cacheLimit: cacheLimit,
            notificationCenter: center
        )
    }

    @Test("Without Contacts access, nothing is looked up and the avatar keeps its initials")
    func noAccessNoLookup() async {
        let log = LookupLog()
        let store = Self.store(authorized: false, log: log, photos: ["alex@example.com": Self.photoData()])
        let photo = await store.photo(for: "alex@example.com")
        #expect(photo == nil)
        #expect(log.all.isEmpty, "no Contacts read without access: \(log.all)")
        #expect(store.cachedPhoto(for: "alex@example.com") == nil)
    }

    @Test("Full and limited access count as granted; denied, restricted and not asked yet do not",
          arguments: [
            (CNAuthorizationStatus.authorized, true), (.limited, true),
            (.denied, false), (.restricted, false), (.notDetermined, false),
          ])
    func accessStatuses(status: CNAuthorizationStatus, granted: Bool) {
        let result = ContactPhotoStore.isGranted(status)
        #expect(result == granted)
    }

    @Test("A photo is found by the sender's address, case- and space-insensitively, and looked up once")
    func addressMatch() async {
        let log = LookupLog()
        let store = Self.store(log: log, photos: ["alex@example.com": Self.photoData()])
        let first = await store.photo(for: "  Alex@Example.COM ")
        #expect(first != nil, "the contact's photo for its address")
        let again = await store.photo(for: "alex@example.com")
        #expect(again != nil)
        #expect(log.all == ["alex@example.com"], "one lookup, by the lowercased address: \(log.all)")
        #expect(store.cachedPhoto(for: "ALEX@example.com") != nil, "the first frame finds it")
        let other = await store.photo(for: "sam@example.com")
        #expect(other == nil, "another address is not given Alex's photo")
        #expect(log.all == ["alex@example.com", "sam@example.com"])
    }

    @Test("An address with no photo shows initials and is not looked up again")
    func noPhotoRemembered() async {
        let log = LookupLog()
        let store = Self.store(log: log, photos: [:])
        let first = await store.photo(for: "sam@example.com")
        let second = await store.photo(for: "sam@example.com")
        #expect(first == nil)
        #expect(second == nil)
        #expect(log.all == ["sam@example.com"])
    }

    @Test("A change in Contacts looks every photo up again")
    func contactsChangeLooksUpAgain() async throws {
        let log = LookupLog()
        let center = NotificationCenter()
        let store = Self.store(log: log, photos: ["alex@example.com": Self.photoData()], center: center)
        _ = await store.photo(for: "alex@example.com")
        let before = store.generation
        center.post(name: .CNContactStoreDidChange, object: nil)
        for _ in 0..<100 where store.generation == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.generation == before + 1, "the avatars restart their lookups")
        #expect(store.cachedPhoto(for: "alex@example.com") == nil)
        let photo = await store.photo(for: "alex@example.com")
        #expect(photo != nil)
        #expect(log.all == ["alex@example.com", "alex@example.com"])
    }

    @Test("An answer running while Contacts change is not kept")
    func answerFromBeforeAChangeIsNotKept() async throws {
        let log = LookupLog()
        let release = DispatchSemaphore(value: 0)
        let data = Self.photoData()
        let store = ContactPhotoStore(
            isAuthorized: { true },
            lookup: { address in
                log.record(address)
                if log.all.count == 1 { release.wait() }
                return data
            },
            notificationCenter: NotificationCenter()
        )
        let running = Task { await store.photo(for: "alex@example.com") }
        for _ in 0..<100 where log.all.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(log.all.count == 1, "control: the first lookup is running")
        store.contactsChanged()
        release.signal()
        _ = await running.value
        #expect(store.cachedPhoto(for: "alex@example.com") == nil, "the old answer is not kept")
        _ = await store.photo(for: "alex@example.com")
        #expect(log.all.count == 2, "looked up again after the change: \(log.all)")
    }

    @Test("Avatars asking for one address while its lookup runs share that one lookup")
    func concurrentAsksShareOneLookup() async throws {
        let log = LookupLog()
        let release = DispatchSemaphore(value: 0)
        let data = Self.photoData()
        let store = ContactPhotoStore(
            isAuthorized: { true },
            lookup: { address in
                log.record(address)
                if log.all.count == 1 { release.wait() }
                return data
            },
            notificationCenter: NotificationCenter()
        )
        let first = Task { await store.photo(for: "alex@example.com") }
        for _ in 0..<100 where log.all.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(log.all.count == 1, "control: the first lookup is running")
        let second = Task { await store.photo(for: "alex@example.com") }
        // The second ask runs on the main actor while the first lookup is held.
        try await Task.sleep(for: .milliseconds(50))
        release.signal()
        let firstPhoto = await first.value
        let secondPhoto = await second.value
        #expect(firstPhoto != nil)
        #expect(secondPhoto != nil)
        #expect(log.all.count == 1, "one lookup for both asks: \(log.all)")
    }

    @Test("An empty address is not looked up", arguments: ["", "   "])
    func emptyAddressNotLookedUp(address: String) async {
        let log = LookupLog()
        let store = Self.store(log: log, photos: ["": Self.photoData()])
        let photo = await store.photo(for: address)
        #expect(photo == nil)
        #expect(log.all.isEmpty)
    }

    @Test("A Contacts change posted to the app's notification center clears the photos")
    func realChangeNotificationClears() async throws {
        let log = LookupLog()
        let data = Self.photoData()
        // Built as the app builds it: the default notification center, not one passed in.
        let store = ContactPhotoStore(
            isAuthorized: { true },
            lookup: { address in
                log.record(address)
                return address == "alex@example.com" ? data : nil
            }
        )
        _ = await store.photo(for: "alex@example.com")
        #expect(store.cachedPhoto(for: "alex@example.com") != nil, "control: the photo is kept")
        let before = store.generation
        NotificationCenter.default.post(name: .CNContactStoreDidChange, object: nil)
        for _ in 0..<100 where store.generation == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.cachedPhoto(for: "alex@example.com") == nil, "the change cleared it")
        #expect(store.generation == before + 1)
    }

    @Test("A large Contacts photo is decoded at the config's size, not its own")
    func decodedAtConfiguredSize() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let big = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: format).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        }
        let log = LookupLog()
        let store = Self.store(log: log, photos: ["alex@example.com": big])
        let found = await store.photo(for: "alex@example.com")
        let photo = try #require(found)
        let pixels = max(photo.size.width, photo.size.height) * photo.scale
        #expect(pixels <= ChatViewLayout.contactPhotoPixelSide, "decoded at \(pixels) px")
    }

    @Test("The decode size covers the largest avatar: the name line's at the biggest accessibility text size, at 3x")
    func decodeSizeCoversTheLargestAvatar() {
        let biggest = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let points = UIFontMetrics(forTextStyle: .footnote)
            .scaledValue(for: ChatViewLayout.nameLineAvatarSize, compatibleWith: biggest)
        let needed = max(points, ChatViewLayout.headerAvatarSize) * 3
        #expect(ChatViewLayout.contactPhotoPixelSide >= needed, "needs \(needed) px")
    }

    @Test("The memory holds at most the config's number of addresses")
    func memoryIsBounded() async {
        let log = LookupLog()
        let data = Self.photoData()
        let store = Self.store(
            log: log, photos: ["a@example.com": data, "b@example.com": data, "c@example.com": data],
            cacheLimit: 2)
        _ = await store.photo(for: "a@example.com")
        _ = await store.photo(for: "b@example.com")
        _ = await store.photo(for: "c@example.com")
        #expect(store.cachedPhoto(for: "c@example.com") != nil)
        #expect(store.cachedPhoto(for: "a@example.com") == nil, "reaching the limit starts the memory over")
    }

    @Test("Source fence: the avatar reads the store; nothing on the path asks for access, stores, or reads the network")
    func sourceFence() throws {
        let avatar = try Self.source("TabMail/Views/Chat/ChatAvatar.swift")
        let store = try Self.source("TabMail/Services/ContactPhotoStore.swift")
        let helper = try Self.source("TabMail/Services/CNContactStoreHelper.swift")
        #expect(avatar.contains("await ContactPhotoStore.shared.photo(for: address)"))
        #expect(avatar.contains("ContactPhotoStore.shared.cachedPhoto(for: person.address)"))
        #expect(avatar.contains("generation: ContactPhotoStore.shared.generation"))
        for (name, text) in [("ChatAvatar", avatar), ("ContactPhotoStore", store)] {
            for banned in ["requestAccess", "URLSession", "UserDefaults", "dbPool", "FileManager"] {
                #expect(!text.contains(banned), "\(name) uses \(banned)")
            }
        }
        #expect(store.contains("CNContactStore.authorizationStatus(for: .contacts)"))
        // The shipped store's gate is the real access status, not an always-yes seam.
        #expect(store.contains("isAuthorized: @escaping @Sendable () -> Bool = ContactPhotoStore.accessGranted,"))
        #expect(store.contains("guard !key.isEmpty, isAuthorized() else { return nil }"))
        // A reused view shows a photo only for the address it was found for.
        #expect(avatar.contains("if let loaded, loaded.address == person.address { return loaded.image }"))
        #expect(store.contains("lookup: @escaping @Sendable (String) -> Data? = CNContactStoreHelper.thumbnailImageData(forEmail:)"))
        #expect(store.contains("Task.detached(priority: .utility)"))
        // The store keeps a CNContactStore alive so that Contacts posts its change notification.
        #expect(store.contains("@ObservationIgnored private let changeSource = CNContactStore()"))
        #expect(store.contains("notificationCenter: NotificationCenter = .default"))
        #expect(store.contains("let side = ChatViewLayout.contactPhotoPixelSide"))
        // A cancelled lookup never writes its answer, and the photo swap does not restart the task.
        #expect(avatar.contains("guard !Task.isCancelled else { return }\n            loaded = Loaded(address: address, image: image)"))
        #expect(avatar.contains("ZStack {"))
        #expect(!avatar.contains("Group {"))
        #expect(helper.contains("CNContact.predicateForContacts(matchingEmailAddress: address)"))
        #expect(helper.contains("keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor]"))
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Views
            .deletingLastPathComponent() // TabMailTests
            .deletingLastPathComponent() // repo root
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
