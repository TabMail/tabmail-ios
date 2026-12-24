/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Synchronization

@MainActor
@Observable
final class ContactSearchService {
    private let store = CNContactStore()
    private var authorized = false
    /// In-memory snapshot of every contact that has at least one email. Built
    /// once on `requestAccess()` so search can do case-insensitive substring
    /// matching on names AND email local parts — `CNContact.predicateForContacts`
    /// supports only exact email match, which is why e.g. "jdoe2" used to
    /// miss "jdoe23@example.com".
    private var cache: [CachedContact] = []
    private var cacheLoaded = false

    private struct CachedContact: Sendable {
        let name: String
        let emails: [String]
    }

    func requestAccess() {
        // Skip in screenshot mode to avoid permission dialog on erased simulator
        guard !ScreenshotMode.isActive else { return }
        #if DEBUG
        // The chat swipe UI tests' fixture never asks for contacts: no prompt can cover the card.
        guard !ProcessInfo.processInfo.arguments.contains("--chat-swipe-ui-test") else { return }
        #endif
        // No permission prompt during the guided tutorial (sample mail only).
        guard !TutorialCoordinator.shared.isRunning else { return }
        Task {
            authorized = (try? await store.requestAccess(for: .contacts)) ?? false
            if authorized { await loadCache() }
        }
    }

    private func loadCache() async {
        self.cache = await UserContacts.readAll().map { contact in
            CachedContact(
                name: [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " "),
                emails: contact.emails)
        }
        self.cacheLoaded = true
    }

    func search(_ query: String) -> [ContactResult] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard authorized, !trimmed.isEmpty, cacheLoaded else { return [] }
        let terms = trimmed.lowercased()
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }

        var results: [ContactResult] = []
        var seenEmails: Set<String> = []
        for c in cache {
            let nameLower = c.name.lowercased()
            for email in c.emails {
                let emailLower = email.lowercased()
                // Every whitespace-separated term in the query must appear as a
                // case-insensitive substring in either the name or the email.
                let allMatch = terms.allSatisfy { term in
                    nameLower.contains(term) || emailLower.contains(term)
                }
                guard allMatch else { continue }
                guard seenEmails.insert(emailLower).inserted else { continue }
                results.append(ContactResult(name: c.name, email: email))
            }
        }
        return results
    }
}

/// Every contact of the user's that has an address, read off the main thread.
enum UserContacts {
    /// The contacts when the user already gave access; none otherwise. Never asks for access.
    @Sendable static func load() async -> [AddedRecipients.Contact] {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: await readAll()
        default: []
        }
    }

    static func readAll() async -> [AddedRecipients.Contact] {
        await Task.detached { () -> [AddedRecipients.Contact] in
            let keys: [CNKeyDescriptor] = [
                CNContactIdentifierKey as CNKeyDescriptor,
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactEmailAddressesKey as CNKeyDescriptor,
            ]
            var contacts: [AddedRecipients.Contact] = []
            do {
                try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                    if let read = Self.contact(contact, saves: .shared) { contacts.append(read) }
                }
            } catch {
                return []
            }
            return contacts
        }.value
    }

    /// `contact` as the rule reads it; nil when it has no address.
    static func contact(_ contact: CNContact, saves: AIContactSaves) -> AddedRecipients.Contact? {
        let emails = contact.emailAddresses.map { $0.value as String }
        guard !emails.isEmpty else { return nil }
        return AddedRecipients.Contact(
            givenName: contact.givenName, familyName: contact.familyName, emails: emails,
            savedByAI: saves.covers(id: contact.identifier, emails: emails))
    }
}

/// The contacts the assistant saved or changed while the app runs (`AddedRecipients.Contact.savedByAI`),
/// by id and by address: iOS may join a new contact to an older one, whose id it then has.
final class AIContactSaves: Sendable {
    static let shared = AIContactSaves()

    private struct Saved {
        var ids: Set<String> = []
        var emails: Set<String> = []
    }
    private let saved = Mutex(Saved())

    func add(id: String, emails: [String]) {
        saved.withLock {
            $0.ids.insert(id)
            $0.emails.formUnion(emails.map { $0.lowercased() })
        }
    }

    func covers(id: String, emails: [String]) -> Bool {
        saved.withLock { saved in
            saved.ids.contains(id) || emails.contains { saved.emails.contains($0.lowercased()) }
        }
    }
}

struct ContactResult: Identifiable, Hashable {
    let name: String
    let email: String
    var id: String { email }

    var displayString: String {
        name.isEmpty ? email : "\(name) <\(email)>"
    }
}
