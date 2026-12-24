/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The recipients the AI put in a draft that the user's own words do not ask for (ADR-IOS-130). The
/// draft names them ("Added to Cc: records@example.net"); it never removes one and never blocks Send.
/// In memory only: nothing here is stored or leaves the app. The rule is the same in the Thunderbird
/// add-on, and both apps run the cases of `added-recipients-cases.json`.
struct AddedRecipients: Equatable, Sendable {
    typealias Recipients = ComposeDraftGuards.Recipients
    typealias Role = ComposeDraftGuards.RecipientRole

    /// One added recipient: the field it is in, and its address (an entry that names no address, as
    /// it stands).
    struct Entry: Hashable, Sendable {
        let role: Role
        let address: String
    }

    /// A contact of the user's with an address.
    struct Contact: Equatable, Sendable {
        let givenName: String
        let familyName: String
        let emails: [String]
        /// The assistant saved or changed it while the app ran: its name and addresses are not the
        /// user's word for anyone.
        var savedByAI = false
    }

    /// Who the draft went to before the AI.
    enum Start: Sendable {
        /// The draft as it was before the edit, or the reply as the app itself builds it.
        case draft(Recipients)
        /// A new email or a forward: nobody.
        case nobody
    }

    /// What the compose card of a draft the chat wrote opens with: who was added, and the user's words
    /// that led to it, which a later edit of the draft still counts.
    struct Opening: Equatable, Sendable {
        let added: AddedRecipients
        let ownWords: [String]
    }

    /// Named in the draft's line.
    var named: [Entry] = []
    /// The one recipient of a new email or forward, when the user's words do not ask for it: no line,
    /// but To shows the address instead of the name the AI gave.
    var shownInFull: String?

    /// How many addresses of one field the line shows before "and 2 more".
    static let addressesShown = 3

    // MARK: - The rule

    /// Who `now` holds that `start` did not and that `words` do not ask for, field by field, so someone
    /// moved from Bcc to Cc is added to Cc. `contacts` is read only when an address is not in the words
    /// themselves; with no contacts (no access, a failed read) no name asks for anyone.
    static func find(
        in now: Recipients, since start: Start, words: [String],
        contacts: @Sendable () async -> [Contact]
    ) async -> AddedRecipients {
        let before: Recipients
        let startsEmpty: Bool
        switch start {
        case .draft(let recipients): (before, startsEmpty) = (recipients, false)
        case .nobody: (before, startsEmpty) = (Recipients(), true)
        }
        let added = Role.allCases.flatMap { role in
            let held = Set(addresses(before[role]).map { $0.lowercased() })
            return addresses(now[role]).filter { !held.contains($0.lowercased()) }.map { Entry(role: role, address: $0) }
        }
        var unasked = added.filter { entry in !words.contains { holds($0, address: entry.address) } }
        guard !unasked.isEmpty else { return AddedRecipients() }
        let book = await contacts()
        unasked.removeAll { asks(words, byNameFor: $0.address, contacts: book) }
        if startsEmpty, added.count == 1, added[0].role == .to {
            return AddedRecipients(shownInFull: unasked.first?.address)
        }
        return AddedRecipients(named: unasked)
    }

    /// The `entries` still in their field: one the user removed, or moved, is no longer named.
    static func stillHeld(_ entries: [Entry], in now: Recipients) -> [Entry] {
        entries.filter { entry in addresses(now[entry.role]).contains { $0.lowercased() == entry.address.lowercased() } }
    }

    /// The draft's named recipients after an edit: the ones still named, then the edit's, each only
    /// while the draft holds it (`now`, read once the edit's are known).
    static func adding(_ new: [Entry], to named: [Entry], in now: Recipients) -> [Entry] {
        stillHeld(named + new.filter { !named.contains($0) }, in: now)
    }

    /// Everyone a field holds as Send would read it: its addresses, one still in the input line, and
    /// each entry that names no address, as it stands.
    private static func addresses(_ field: ComposeDraftGuards.RecipientField) -> [String] {
        let typed = RecipientEntry(field.input)
        return field.tokens + typed.addresses + field.rejected + typed.leftovers
    }

    /// Whether `text` holds `address` whole: not as the end of a longer local part or the start of a
    /// longer domain.
    static func holds(_ text: String, address: String) -> Bool {
        let text = Array(text.lowercased().unicodeScalars)
        let address = Array(address.lowercased().unicodeScalars)
        guard !address.isEmpty, text.count >= address.count else { return false }
        return (0...(text.count - address.count)).contains { start in
            let end = start + address.count
            guard text[start..<end].elementsEqual(address) else { return false }
            if start > 0, isWordCharacter(text[start - 1]) || localPartMarks.contains(text[start - 1]) { return false }
            let rest = text[end...].drop { $0 == "." }
            guard let next = rest.first else { return true }
            // One dot and then more of a name is a longer domain; a dot and a space ends a sentence.
            return !isWordCharacter(next) && next != "-" && next != "@"
        }
    }

    /// What a local part may hold besides letters and digits (RFC 5322 atext, the dot, and the at sign), but for the
    /// apostrophe, so an address in quotes still counts.
    private static let localPartMarks = Set(".!#$%&*+-/=?^_`{|}~@".unicodeScalars)

    /// Whether the words hold the first or last name of a contact with `address`, as whole words, and
    /// only one contact fits that name. An address in the words asks for itself, not for a name in it.
    private static func asks(_ words: [String], byNameFor address: String, contacts: [Contact]) -> Bool {
        let said = words.map { text in
            nameWords(text.split(whereSeparator: \.isWhitespace).filter { !$0.contains("@") }.joined(separator: " "))
        }
        func names(_ contact: Contact) -> [[String]] {
            [contact.givenName, contact.familyName].map(nameWords).filter { !$0.isEmpty }
        }
        return contacts.contains { contact in
            guard !contact.savedByAI,
                  contact.emails.contains(where: { $0.lowercased() == address.lowercased() }) else { return false }
            return names(contact).contains { name in
                said.contains { isRun(name, in: $0) } && contacts.filter { names($0).contains(name) }.count == 1
            }
        }
    }

    /// A text's words for comparing names: accents and letter case dropped, split at everything that is
    /// neither a letter nor a digit, so "Kim's" holds "Kim". The accents are the marks Latin, Greek and
    /// Cyrillic letters share; another script's marks are part of its words, such as a Hindi vowel sign.
    static func nameWords(_ text: String) -> [String] {
        let folded = text.decomposedStringWithCompatibilityMapping.unicodeScalars
            .filter { !accents.contains($0) }
        return folded.split { !isWordCharacter($0) }.map { String(String.UnicodeScalarView($0)).lowercased() }
    }

    private static let accents: ClosedRange<Unicode.Scalar> = "\u{300}"..."\u{36F}"

    private static func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    private static func isRun(_ name: [String], in words: [String]) -> Bool {
        guard words.count >= name.count else { return false }
        return (0...(words.count - name.count)).contains { words[$0..<($0 + name.count)].elementsEqual(name) }
    }

    // MARK: - The line

    /// The line of one field: "Added to Cc: a@example.com, b@example.com, c@example.com and 2 more".
    static func line(_ role: Role, _ addresses: [String], showsAll: Bool = false) -> String {
        let shown = (showsAll ? addresses : Array(addresses.prefix(addressesShown))).map(shownAddress)
        let more = addresses.count - shown.count
        return "Added to \(fieldName(role)): \(shown.joined(separator: ", "))" + (more > 0 ? " and \(more) more" : "")
    }

    static func fieldName(_ role: Role) -> String {
        switch role {
        case .to: "To"
        case .cc: "Cc"
        case .bcc: "Bcc"
        }
    }

    /// An address as the draft shows it: without control, direction and other invisible characters.
    static func shownAddress(_ address: String) -> String {
        String(String.UnicodeScalarView(address.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: !scalar.properties.isDefaultIgnorableCodePoint
            }
        })).trimmingCharacters(in: .whitespaces)
    }
}

/// What the user typed or said to the agent of one chat that can still lead to a draft: every message
/// since the last draft the chat opened (`AddedRecipients`). Never text the AI wrote. In memory only.
@MainActor
final class ChatOwnWords {
    private(set) var messages: [String] = []
    /// Every message of the user's own in this run: a message sent again counts only if it is one.
    private var everSaid: Set<String> = []
    private var conversation: String?
    private var draftOpened = false

    /// The user sent `text` in `conversation`. The first message after a draft, or in another
    /// conversation, starts over. `isOwn`: they typed or said all of it; other text never counts.
    func said(_ text: String, isOwn: Bool = true, in conversation: String?) {
        if draftOpened || conversation != self.conversation { startOver() }
        self.conversation = conversation
        guard isOwn else { return }
        messages.append(text)
        everSaid.insert(text)
    }

    /// A message of the chat goes out again and everything after it is dropped: only it counts, and
    /// only if the user wrote it.
    func saidAgain(_ text: String, in conversation: String?) {
        startOver()
        self.conversation = conversation
        if everSaid.contains(text) { messages.append(text) }
    }

    func wrote(_ text: String) -> Bool { everSaid.contains(text) }

    /// A draft opened: the words up to it led to it, and the next message starts over.
    func openedDraft() { draftOpened = true }

    /// The words that led to the draft a compose card opens on.
    func start(with words: [String]) {
        startOver()
        messages = words
    }

    private func startOver() {
        messages = []
        draftOpened = false
    }
}

extension AddedRecipients {
    /// The opening of a draft the chat's agent wrote, and the end of the words that led to it.
    static func opening(
        _ now: Recipients, since start: Start, invocation: ToolInvocation,
        contacts: @Sendable () async -> [Contact]
    ) async -> Opening {
        let words = await invocation.ownWords?.messages ?? []
        await invocation.ownWords?.openedDraft()
        return Opening(added: await find(in: now, since: start, words: words, contacts: contacts), ownWords: words)
    }
}
