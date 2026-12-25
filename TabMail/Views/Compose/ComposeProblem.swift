/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

/// What compose tells the user in its one alert: what didn't work, as its heading, and why.
struct ComposeProblem: Equatable {
    enum About: CaseIterable {
        /// The draft didn't open.
        case opening
        /// The draft is open, without its attachments.
        case attachments
        /// The draft is open and can't be sent: the email it answers isn't found.
        case unsendable
        /// The account a reply would be sent from is gone; the user chooses another.
        case account
        case saving
        case closing
        case discarding
        /// Picked files that could not be read.
        case files
        case sending
        /// An earlier send of the same email isn't over yet.
        case stillSending

        var heading: String {
            switch self {
            case .opening: "Can't open the draft"
            case .attachments: "Can't load the attachments"
            case .unsendable: "Can't send this draft"
            case .account: "Choose an account"
            case .saving: "Can't save the draft"
            case .closing: "Can't close yet"
            case .discarding: "Can't discard the draft"
            case .files: "Attachments Not Added"
            case .sending: "Send Failed"
            case .stillSending: "TabMail is still sending this email"
            }
        }
    }

    let about: About
    let message: String

    init(_ about: About, _ message: String) {
        self.about = about
        self.message = message
    }

    /// Send could not put the email into the Outbox.
    static func notQueued(_ error: Error) -> ComposeProblem {
        if case OutboxAdmissionError.stillSending = error { return .init(.stillSending, "You can find it in the Outbox.") }
        return .init(.sending, "Failed to save message to outbox: \(error.localizedDescription)")
    }
}
