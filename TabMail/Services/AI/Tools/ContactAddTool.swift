/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Contacts

/// Client-side `contacts_add` tool matching TB addon's `contacts_add.js`.
/// Creates a new contact in the device's default address book, once the user confirms it on a card (ADR-IOS-024).
struct ContactAddTool: AgentTool, Sendable {
    let name = "contacts_add"
    private let ctx: ToolContext
    /// The device's address book; a test puts its own here.
    var requestAccess: @Sendable () async -> Bool = { await CNContactStoreHelper.requestAccess() }
    var save: @Sendable (CNMutableContact, String?) throws -> Void = { try CNContactStoreHelper.addContact($0, toContainerWithIdentifier: $1) }
    var books: @Sendable () -> [CNContactStoreHelper.ContactContainer] = { (try? CNContactStoreHelper.availableContainers()) ?? [] }
    var savedBookId: @Sendable (String) -> String? = { CNContactStoreHelper.containerIdentifier(forContactIdentifier: $0) }

    init(context: ToolContext? = nil) {
        self.ctx = context ?? ToolContext()
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        // Demo boundary (ADR-IOS-038): device contacts / real app settings
        // are outside the demo sandbox — block with a relayable error.
        if DemoModeStore.isDemoActive { return DemoToolGuard.blockedMessage }
        let displayName = stringArg(arguments, "name")
        let email = stringArg(arguments, "email")
        let secondEmail = stringArg(arguments, "second_email")
        let firstName = stringArg(arguments, "first_name")
        let lastName = stringArg(arguments, "last_name")
        let nickname = stringArg(arguments, "nickname")
        let rawAddressbookId = stringArg(arguments, "addressbook_id")

        // LLM sends numeric IDs (translated by processToolOutputForLLM) — resolve back to real container ID
        let addressbookId: String
        if !rawAddressbookId.isEmpty, let numericId = Int(rawAddressbookId),
           let realId = await ctx.translator.toRealId(numericId) {
            addressbookId = realId
            BackgroundSyncLogger.logDebug("[ContactAddTool] Resolved addressbook numeric id \(numericId) → \(realId.prefix(40))...")
        } else {
            addressbookId = rawAddressbookId
        }

        guard !displayName.isEmpty || !email.isEmpty || !firstName.isEmpty || !lastName.isEmpty else {
            return #"{"error": "Provide at least a name or an email to add a contact."}"#
        }

        guard await requestAccess() else {
            return #"{"error": "contacts access not granted"}"#
        }

        let contact = CNMutableContact()
        if !firstName.isEmpty { contact.givenName = firstName }
        if !lastName.isEmpty { contact.familyName = lastName }
        if !nickname.isEmpty { contact.nickname = nickname }

        // If no first/last provided, split display name
        if firstName.isEmpty && lastName.isEmpty && !displayName.isEmpty {
            let parts = displayName.split(separator: " ", maxSplits: 1)
            contact.givenName = String(parts.first ?? "")
            if parts.count > 1 { contact.familyName = String(parts[1]) }
        }

        var emails: [CNLabeledValue<NSString>] = []
        if !email.isEmpty {
            emails.append(CNLabeledValue(label: CNLabelHome, value: email as NSString))
        }
        if !secondEmail.isEmpty {
            emails.append(CNLabeledValue(label: CNLabelOther, value: secondEmail as NSString))
        }
        if !emails.isEmpty {
            contact.emailAddresses = emails
        }

        let (confirmed, card) = await AgentToolRouter.ActionConfirmation.awaitConfirmation(
            action: .contactCreate, contacts: [cardDetail(contact, addressbookId: addressbookId)], via: invocation.uiSink)
        guard confirmed else {
            BackgroundSyncLogger.logDebug("[ContactAddTool] User declined")
            throw ToolDeclinedError(output: ToolJSON.string(from: [
                "cancelled": true,
                "message": "User declined to add this contact.",
            ] as [String: Any]))
        }
        // The demo may have started while the card waited.
        if DemoModeStore.isDemoActive {
            await MainActor.run { card.failureReason = "The contact was not saved." }
            return DemoToolGuard.blockedMessage
        }

        do {
            try save(contact, addressbookId.isEmpty ? nil : addressbookId)
            AIContactSaves.shared.add(id: contact.identifier, emails: contact.emailAddresses.map { $0.value as String })
            let contactName = CNContactStoreHelper.displayName(contact)
            let contactEmail = CNContactStoreHelper.primaryEmail(contact)
            let containerId = savedBookId(contact.identifier) ?? ""
            BackgroundSyncLogger.logDebug("[ContactAddTool] Created contact (name len=\(contact.givenName.count + contact.familyName.count)) id=\(contact.identifier.prefix(20))")
            // Return contact_id so processToolOutputForLLM creates a numeric mapping for pills
            return [
                "Contact created successfully.",
                "name: \(contactName)",
                "email: \(contactEmail)",
                "contact_id: \(contact.identifier)",
                "addressbook_id: \(containerId)",
            ].joined(separator: "\n")
        } catch {
            await MainActor.run { card.failureReason = "The contact was not saved: \(error.localizedDescription)" }
            return ToolJSON.string(from: ["error": "Failed to create contact: \(error.localizedDescription)"])
        }
    }

    /// Every field of the contact about to be saved, read from the contact itself.
    private func cardDetail(_ contact: CNContact, addressbookId: String) -> AgentToolRouter.ActionConfirmation.ContactDetail {
        let name = CNContactStoreHelper.displayName(contact)
        var fields: [String] = []
        if !contact.nickname.isEmpty { fields.append("nickname: \(contact.nickname)") }
        fields += contact.emailAddresses.dropFirst().map { "other email: \($0.value as String)" }
        if !addressbookId.isEmpty,
           let book = books().first(where: { $0.id == addressbookId }) {
            fields.append("address book: \(book.displayName)")
        }
        return .init(contactId: contact.identifier, name: name.isEmpty ? "(No name)" : name,
                     email: CNContactStoreHelper.primaryEmail(contact), changes: fields)
    }

    /// A field as it is saved: the one line its card shows.
    private func stringArg(_ args: [String: JSONValue], _ key: String) -> String {
        if case .string(let s) = args[key] { return PatchApplierUtils.oneLine(s) }
        return ""
    }
}
