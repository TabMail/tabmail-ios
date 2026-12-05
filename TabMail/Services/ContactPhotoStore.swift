/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Foundation
import Observation
import UIKit

/// A person's photo from the user's Contacts, for the chat's avatars (`ChatAvatar`): the photo of
/// the contact the address belongs to, as Apple Mail shows it.
///
/// - Read only while Contacts access is ALREADY granted (full or limited). Nothing here asks for
///   access, so opening a chat never shows the permission prompt; without access every avatar keeps
///   its initials and nothing is looked up.
/// - Each photo is decoded once at `ChatViewLayout.contactPhotoPixelSide`, enough for the largest
///   avatar, so the memory per photo is bounded whatever the contact's thumbnail size.
/// - The photos live in memory only, keyed by the lowercased address, an address with no photo
///   included, and are dropped when Contacts change (`CNContactStoreDidChange`). Nothing is stored
///   and nothing reads the database.
/// - A lookup runs off the main thread, so an avatar shows its initials first and the photo swaps in.
///   Only the device's Contacts are read; there is no network source.
@MainActor @Observable
final class ContactPhotoStore {
    static let shared = ContactPhotoStore()

    /// Bumped when Contacts change; an avatar keyed on it looks its photo up again.
    private(set) var generation = 0

    /// What a lookup found for an address: its photo, or nil for no photo.
    private struct Found {
        let image: UIImage?
    }

    @ObservationIgnored private var found: [String: Found] = [:]
    @ObservationIgnored private var inFlight: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private let isAuthorized: @Sendable () -> Bool
    @ObservationIgnored private let lookup: @Sendable (String) -> Data?
    @ObservationIgnored private let cacheLimit: Int
    @ObservationIgnored private var changeObserver: (any NSObjectProtocol)?
    /// Held for the store's lifetime only so that `CNContactStoreDidChange` is posted: Contacts is
    /// reported (not documented by Apple) to post it only to a process that keeps a `CNContactStore` alive, and `CNContactStoreHelper` makes
    /// a new one per call and keeps none. Nothing is read through it.
    @ObservationIgnored private let changeSource = CNContactStore()

    init(
        isAuthorized: @escaping @Sendable () -> Bool = ContactPhotoStore.accessGranted,
        lookup: @escaping @Sendable (String) -> Data? = CNContactStoreHelper.thumbnailImageData(forEmail:),
        cacheLimit: Int = ChatViewConfig.contactPhotoCacheLimit,
        notificationCenter: NotificationCenter = .default
    ) {
        self.isAuthorized = isAuthorized
        self.lookup = lookup
        self.cacheLimit = cacheLimit
        changeObserver = notificationCenter.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.contactsChanged() }
        }
    }

    /// Contacts access the user has already given: full or limited. Reading the status never asks.
    nonisolated static func accessGranted() -> Bool {
        isGranted(CNContactStore.authorizationStatus(for: .contacts))
    }

    nonisolated static func isGranted(_ status: CNAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited
    }

    /// The photo already found for `address`, for an avatar's first frame. Nil when there is none
    /// or it has not been looked up yet.
    func cachedPhoto(for address: String) -> UIImage? {
        found[Self.key(address)]?.image
    }

    /// The photo of the contact `address` belongs to, or nil (no access, no such contact, or a
    /// contact with no photo). Looked up once per address until Contacts change.
    func photo(for address: String) async -> UIImage? {
        let key = Self.key(address)
        guard !key.isEmpty, isAuthorized() else { return nil }
        if let hit = found[key] { return hit.image }
        if let running = inFlight[key] { return await running.value }
        let lookup = lookup
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            guard let data = lookup(key) else { return nil }
            let side = ChatViewLayout.contactPhotoPixelSide
            return await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: side, height: side))
        }
        inFlight[key] = task
        let started = generation
        let image = await task.value
        // A change of Contacts while it ran made its answer old: it is not kept.
        guard generation == started else { return image }
        inFlight[key] = nil
        if found.count >= cacheLimit { found.removeAll() }
        found[key] = Found(image: image)
        return image
    }

    /// Contacts changed: every photo is looked up again.
    func contactsChanged() {
        found.removeAll()
        inFlight.removeAll()
        generation += 1
    }

    private static func key(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
