/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// What the "Reply to" sheet holds: the newest email's people, all ticked for Reply
/// All, and anyone added, ticked. Done turns it into the chat's `ChatReplyTarget`.
struct ChatReplyToChoice: Equatable {
    private(set) var people: [ChatThread.Person]
    private(set) var ticked: Set<String>

    init(replyPeople: [ChatThread.Person], target: ChatReplyTarget) {
        let known = Set(replyPeople.map(\.address))
        people = replyPeople + (target.only ?? []).filter { !known.contains($0.address) }
        ticked = Set((target.only ?? replyPeople).map(\.address))
    }

    func isTicked(_ person: ChatThread.Person) -> Bool { ticked.contains(person.address) }

    mutating func toggle(_ person: ChatThread.Person) {
        if ticked.remove(person.address) == nil { ticked.insert(person.address) }
    }

    /// Adds the address in `text` (a contact pick, or a typed address), ticked; one of the user's
    /// own addresses too, as asked (a note to self). Nothing for text that names no address. Returns
    /// whether someone was added or ticked.
    @discardableResult
    mutating func add(_ text: String, name: String? = nil) -> Bool {
        guard let recipient = RecipientEntry(text).recipients.first else { return false }
        let address = recipient.address.lowercased()
        if !people.contains(where: { $0.address == address }) {
            let shownName = [name, recipient.name].compactMap { $0 }.first { !$0.isEmpty }
            people.append(ChatThread.Person(address: address, name: shownName ?? ChatThread.fallbackName(address)))
        }
        ticked.insert(address)
        return true
    }

    /// The people of `recent` not in the list yet: the ones a Recent row offers to add.
    func unlisted(_ recent: [ChatThread.Person]) -> [ChatThread.Person] {
        let listed = Set(people.map(\.address))
        return recent.filter { !listed.contains($0.address) }
    }

    /// Done needs someone to reply to.
    var canFinish: Bool { !ticked.isEmpty }

    func target(replyPeople: [ChatThread.Person]) -> ChatReplyTarget {
        ChatReplyTarget.chosen(people.filter { ticked.contains($0.address) }, replyPeople: replyPeople)
    }
}

/// The "Reply to" sheet of a chat that may not know yet who a reply goes to: a spinner until it does
/// (`ChatThreadView.knowsReplyAudience`), then `content`, which takes its people as it is first
/// built. Once shown, `content` stays, with what the user picked in it, whatever a later read says.
struct ChatReplyToLoader<Content: View>: View {
    let isReady: Bool
    @ViewBuilder let content: () -> Content

    @State private var wasReady = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if isReady || wasReady {
            content().onAppear { wasReady = true }
        } else {
            NavigationStack {
                ProgressView()
                    .accessibilityIdentifier(ChatReplyToSheet.loadingId)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { dismiss() }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

/// Who the chat's email goes to, from the bottom when the chat header's names are tapped; a new
/// email's chat opens it from Add recipient, starting with the people already picked (none at
/// first), with a Recent section of the people the user recently sent email to. It has no title:
/// its From and To sections say what it is. From is the account the chat's emails are sent from,
/// which the compose picker (`AccountFromPicker`) changes when the user has more than one mail
/// account. Done hands back both; Cancel changes neither.
struct ChatReplyToSheet: View {
    let replyPeople: [ChatThread.Person]
    /// The user's mail accounts, as compose's From lists them (`NavigationStore.accounts`).
    let accounts: [Account]
    /// The recent people, read as the sheet opens (`ChatRecentPeople`); nil: no Recent section.
    let recentPeople: (@MainActor () async -> [ChatThread.Person])?
    /// The contacts matching what is typed; nil: the user's contacts (`ContactSearchService`).
    let searchContacts: (@MainActor (String) -> [ContactResult])?
    let onDone: (ChatReplyTarget, Account?) -> Void

    @State private var choice: ChatReplyToChoice
    @State private var sender: Account?
    @State private var recent: [ChatThread.Person] = []
    @State private var query = ""
    @State private var contactSearch = ContactSearchService()
    @FocusState private var queryFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.defaultMinListRowHeight) private var minRowHeight

    /// The new email's button and header that open the sheet.
    static let addRecipientTitle = "Add recipient"
    static let recentTitle = "Recent"
    static let fromTitle = "From"
    static let toTitle = "To"
    static let addSomeoneTitle = "Add someone"
    /// The From row, as tests find it.
    static let senderId = "chatReplyToSender"
    /// A row of the list, and a Recent row, as tests find them.
    static let personId = "chatReplyToPerson"
    static let recentId = "chatRecentPerson"
    /// The spinner before the chat knows who a reply goes to (`ChatReplyToLoader`), as tests find it.
    static let loadingId = "chatReplyToLoading"
    /// A contact result's spacing, inside its button: the row inset the inset grouped list shows on iPhone (seen on the
    /// simulator; Apple documents no default), so the result lines up with the field above it while the whole row is the
    /// button and its keyboard-keeping box.
    static let resultRowInsets = EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20)

    /// `sender`: the account the chat sends from now (the one chosen here before, else its default);
    /// nil shows no From row.
    init(replyPeople: [ChatThread.Person], target: ChatReplyTarget, sender: Account? = nil, accounts: [Account] = [],
         recentPeople: (@MainActor () async -> [ChatThread.Person])? = nil,
         searchContacts: (@MainActor (String) -> [ContactResult])? = nil,
         onDone: @escaping (ChatReplyTarget, Account?) -> Void) {
        self.replyPeople = replyPeople
        self.accounts = accounts
        self.recentPeople = recentPeople
        self.searchContacts = searchContacts
        self.onDone = onDone
        self._choice = State(initialValue: ChatReplyToChoice(replyPeople: replyPeople, target: target))
        self._sender = State(initialValue: sender)
    }

    var body: some View {
        NavigationStack {
            List {
                if let shown = sender {
                    Section(Self.fromTitle) {
                        if accounts.count > 1 {
                            AccountFromPicker(accounts: accounts, selection: $sender) {
                                senderRow(shown, picks: true)
                            }
                            .accessibilityIdentifier(Self.senderId)
                        } else {
                            senderRow(shown, picks: false)
                                .accessibilityIdentifier(Self.senderId)
                        }
                    }
                }
                if !choice.people.isEmpty {
                    Section(Self.toTitle) {
                        ForEach(choice.people, id: \.address) { person in
                            Button { choice.toggle(person) } label: { row(person) }
                                .buttonStyle(.plain)
                                .copyAddressMenu(AddressCopy.person(person))
                                .accessibilityAddTraits(choice.isTicked(person) ? .isSelected : [])
                                .accessibilityIdentifier(Self.personId)
                        }
                    }
                }
                Section(Self.addSomeoneTitle) {
                    TextField("Name or email", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)
                        .focused($queryFocused)
                        .onSubmit { addTyped() }
                    ForEach(searchContacts?(query) ?? contactSearch.search(query)) { contact in
                        Button { pick(contact.email, name: contact.name) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(contact.name.isEmpty ? contact.email : contact.name)
                                    .foregroundStyle(Theme.textPrimary)
                                if !contact.name.isEmpty {
                                    Text(contact.email).font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .padding(Self.resultRowInsets)
                            .frame(maxWidth: .infinity, minHeight: minRowHeight, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        // A result counts as the field it completes, as compose's suggestion list
                        // does: the tap picks it with the keyboard kept, never closing the keyboard
                        // first, which moved the list under the finger and lost the pick. The row's
                        // inset is inside the button, so a tap anywhere on the row is inside the box.
                        .textInputBox()
                        .listRowInsets(EdgeInsets())
                        .copyAddressMenu(AddressCopy.named(contact.name, address: contact.email))
                    }
                }
                // Someone recent who is not in the list yet: a tap adds them there, ticked, as a
                // search result does.
                let recentToAdd = choice.unlisted(recent)
                if !recentToAdd.isEmpty {
                    Section(Self.recentTitle) {
                        ForEach(recentToAdd, id: \.address) { person in
                            Button { pick(person.address, name: person.name) } label: { row(person) }
                                .buttonStyle(.plain)
                                .copyAddressMenu(AddressCopy.person(person))
                                .accessibilityIdentifier(Self.recentId)
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        addTyped()
                        guard choice.canFinish else { return }
                        onDone(choice.target(replyPeople: replyPeople), sender)
                        dismiss()
                    }
                    .disabled(!choice.canFinish && query.isEmpty)
                }
            }
            .task {
                if let recentPeople { recent = await recentPeople() }
            }
            .onAppear { if searchContacts == nil { contactSearch.requestAccess() } }
        }
        .dismissKeyboardOnTap()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func addTyped() {
        if choice.add(query) { query = "" }
    }

    /// A search result or a Recent row: added, ticked, and the search cleared, so Done does not
    /// add the typed text as well.
    private func pick(_ address: String, name: String) {
        choice.add(address, name: name)
        query = ""
    }

    /// The sending account, as the people rows show a person; with a picker, the compose From's
    /// up-down chevron in place of the tick.
    private func senderRow(_ account: Account, picks: Bool) -> some View {
        let person = ChatThread.Person(
            address: account.emailAddress.lowercased(),
            name: account.displayName.isEmpty ? ChatThread.fallbackName(account.emailAddress) : account.displayName)
        return HStack(spacing: 12) {
            ChatAvatar(person: person, size: ChatViewLayout.avatarSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).foregroundStyle(Theme.textPrimary)
                Text(account.emailAddress).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            if picks {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func row(_ person: ChatThread.Person) -> some View {
        HStack(spacing: 12) {
            ChatAvatar(person: person, size: ChatViewLayout.avatarSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).foregroundStyle(Theme.textPrimary)
                Text(person.address).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            Image(systemName: choice.isTicked(person) ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(choice.isTicked(person) ? Theme.accent : Theme.textSecondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The full list behind a "+N" (the "Replying only to" chips, a "replied only to" label).
struct ChatPeopleList: View {
    let title: String
    let names: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                Text(name).font(.subheadline)
            }
        }
        .padding()
        .presentationCompactAdaptation(.popover)
    }
}
