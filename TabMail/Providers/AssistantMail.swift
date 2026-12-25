/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The two changes the assistant can make to an email from the chat.
enum AssistantMailAction: Sendable {
    case archive
    case trash
}

/// What came of a request for one of them.
enum AssistantMailAnswer: Sendable {
    case done
    /// Nothing is changed yet: the server wants the user's answer first.
    case asks(AssistantMailQuestion)
    /// Nothing was changed, for certain: the request never left the device, or the server refused it.
    case refused(AssistantMailRefusal)
    /// The change may have been made.
    case unclear
}

enum AssistantMailRefusal: Sendable, Equatable {
    case noConnection
    case tooManyRequests
    case signInNeeded
    /// This phone has sent as many calls as it may. The app's own words for why, and when it works again.
    case usedUp(String)
    /// Any other refusal, and a question the app can't show.
    case other
}

/// An open question of the server's. What the server wants back with the answer stays inside the two closures.
struct AssistantMailQuestion: Sendable {
    let question: GoogleQuestion
    /// Sends the user's choice, once.
    let answer: @Sendable (GoogleQuestion.Choice) async -> AssistantMailAnswer
    /// Tells the server that the user said no.
    let decline: @Sendable () async -> Void
}

/// Where the server has an email.
enum AssistantMailPlace: Sendable {
    case inbox
    case trash
    /// In neither, which is what archived means.
    case elsewhere
}

/// The assistant's own way to change an account's emails, for an account whose mail service has a server for
/// assistants. No change made this way touches the mail queue, and nothing the user does goes this way.
protocol AssistantMail: Sendable {
    var inboxPath: String { get }
    /// Where an email is after the change.
    func folderPath(after action: AssistantMailAction) -> String

    /// Which sign-in the assistant has for this account's mail, another value after each new one. Nil without one.
    func signIn() async -> String?
    /// `marksRead` counts for an archive only: it is part of the same request.
    func request(_ action: AssistantMailAction, messageId: String, marksRead: Bool) async -> AssistantMailAnswer
    /// A failure leaves the email unread and is not reported.
    func markRead(messageId: String) async
    /// Nil when the server gave no clear answer.
    func place(of messageId: String) async -> AssistantMailPlace?
}
